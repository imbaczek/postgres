"""Pair P07 catalog changes, P08 array scans and P09 rewrites on fresh servers."""

import argparse
import contextlib
from pathlib import Path
import random
import re
import runpy
import shutil


fixture = runpy.run_path(str(Path(__file__).with_name("view-performance.py")))
support = fixture["support"]
Connection = fixture["Connection"]
OwnedLisp = fixture["OwnedLisp"]
c_server = fixture["c_server"]
measure = support["measure"]
rss_status = support["rss_status"]
REWRITE_ROWS = 36000
CATALOGS = ("implicit", "explicit", "autocommit", "rollback", "constraints")
ARRAYS = {"int4": ("integer", 0), "int8": ("bigint", 1 << 62),
          "int2_nullable": ("smallint", -50)}
REWRITES = {"int4_int8": ("integer", "bigint"), "text_int4": ("text", "integer"),
            "shuffled_int4_int8": ("integer", "bigint")}


def catalog_workload(case, cycles):
    """Compare transaction boundaries with the same table, row and index.

    The constraints holdout creates both indexes with the table. Reusing the
    names on each cycle also checks that rollback and drop release them.
    """
    columns = ("k integer CONSTRAINT items_pkey PRIMARY KEY, v bigint CONSTRAINT items_v_key UNIQUE"
               if case == "constraints"
               else "k integer, v bigint")
    statements = [(f"CREATE TABLE items ({columns})", "CREATE TABLE"),
                  ("INSERT INTO items VALUES (7, 4294967296)", "INSERT 0 1")]
    if case != "constraints":
        statements.append(("CREATE INDEX items_idx ON items (k)", "CREATE INDEX"))

    if case == "implicit":
        packets = [("; ".join(sql for sql, _ in statements),
                    [tag for _, tag in statements], b"I", [])]
    elif case == "autocommit":
        packets = [(sql, [tag], b"I", []) for sql, tag in statements]
    else:
        end = "ROLLBACK" if case == "rollback" else "COMMIT"
        packets = [("BEGIN", ["BEGIN"], b"T", [])]
        packets.extend((sql, [tag], b"T", []) for sql, tag in statements)
        packets.append((end, [end], b"I", []))
    if case != "rollback":
        packets.append(("SELECT v FROM items WHERE k = 7", ["SELECT 1"], b"I", [["4294967296"]]))
        packets.append(("DROP TABLE items", ["DROP TABLE"], b"I", []))

    def run(conn):
        for _ in range(cycles):
            for sql, tags, status, expected in packets:
                rows = conn.query(sql)
                assert conn.commands == tags, (sql, conn.commands)
                assert conn.ready_status == status, (sql, conn.ready_status)
                assert rows == expected, (sql, rows)

    return run


def insert(connection, rows):
    for start in range(0, len(rows), 500):
        connection.query("INSERT INTO items VALUES " + ",".join(rows[start:start + 500]))
    connection.query("ANALYZE items")


def array_workload(connection, case, rows, scans):
    kind, base = ARRAYS[case]
    connection.query(f"CREATE TABLE items (id integer, a {kind}[])")
    values = []
    counts = [0] * 101
    for i in range(rows):
        elements = [(i + j * 7) % 101 for j in range(5)]
        if case == "int2_nullable":
            elements = elements[:i % 6] + [None]
        for value in elements:
            if value is not None:
                counts[value] += 1
        literal = ",".join("NULL" if v is None else str(base + v) for v in elements)
        values.append(f"({i},'{{{literal}}}')")
    insert(connection, values)
    queries = [(f"SELECT count(*) FROM items WHERE a @> '{{{base + i}}}'::{kind}[]", [[str(n)]])
               for i, n in enumerate(counts)]
    plan = connection.query("EXPLAIN " + queries[0][0])
    assert any("Seq Scan" in line for row in plan for line in row), plan

    def scan(conn):
        for i in range(scans):
            sql, expected = queries[i % len(queries)]
            actual = conn.query(sql)
            assert actual == expected, (sql, actual, expected)

    scan(connection)
    return scan


def rewrite_workload(connection, case, rows):
    source, target = REWRITES[case]
    connection.query(f"CREATE TABLE items (k {source} PRIMARY KEY, payload integer)")
    keys = list(range(rows))
    if case == "shuffled_int4_int8":
        random.Random(37).shuffle(keys)
    insert(connection, [f"('{i}',{rows - i})" for i in keys])
    return f"ALTER TABLE items ALTER COLUMN k TYPE {target} USING k::{target}"


def verify_rewrite(connection, rows):
    assert connection.query("SELECT count(*), sum(k), sum(payload) FROM items") == [
        [str(rows), str(rows * (rows - 1) // 2), str(rows * (rows + 1) // 2)]]
    connection.query("ANALYZE items")
    sql = f"SELECT payload FROM items WHERE k = {rows // 2}"
    plan = connection.query("EXPLAIN " + sql)
    if rows >= REWRITE_ROWS:
        assert any("Index Scan" in line for row in plan for line in row), plan
    assert connection.query(sql) == [[str(rows - rows // 2)]]


def compare(args, sample):
    if args.case in CATALOGS:
        phase = "catalog"
        workload = {"cycles": args.cycles}
    else:
        phase = "containment" if args.case in ARRAYS else "rewrite"
        rows = args.rows or (2048 if phase == "containment" else REWRITE_ROWS)
        workload = {"rows": rows, "scans": args.scans if phase == "containment" else 0}
    server = OwnedLisp()
    try:
        server.start()
        with c_server(args.postgres_bin) as port, \
                contextlib.closing(Connection(port)) as c, \
                contextlib.closing(Connection(server.port)) as lisp:
            engines = ((c, int(c.query("SELECT pg_backend_pid()")[0][0]), None),
                       (lisp, server.process.pid, server))
            for conn, pid, owner in (engines if sample % 2 else reversed(engines)):
                conn.socket.settimeout(600)
                if owner is None:
                    # The backend CPU counter excludes parallel workers.
                    conn.query("SET max_parallel_workers_per_gather = 0")
                    conn.query("SET max_parallel_maintenance_workers = 0")
                _, ready = rss_status(pid)
                cluster_pid = None
                if phase == "catalog":
                    # Preserve the backend CPU series and include persistent
                    # auxiliary processes such as the C WAL writer separately.
                    cluster_pid = pid if owner else int(
                        re.search(r"^PPid:\s+(\d+)", Path(f"/proc/{pid}/status").read_text(), re.M)[1]
                    )
                    operation = catalog_workload(args.case, args.cycles)
                elif phase == "containment":
                    operation = array_workload(conn, args.case, rows, args.scans)
                else:
                    operation = rewrite_workload(conn, args.case, rows)
                measure(conn, pid, owner, sample, args.case, phase, operation,
                        args.allocation, capture_gc=args.allocation, ready_rss_kib=ready,
                        workload=workload, cluster_pid=cluster_pid)
                if phase == "catalog":
                    leftovers = conn.query("SELECT relname FROM pg_class WHERE relname IN "
                                           "('items', 'items_idx', 'items_pkey', 'items_v_key')")
                    assert not leftovers, leftovers
                elif phase == "rewrite":
                    verify_rewrite(conn, rows)
    finally:
        server.stop()
        shutil.rmtree(server.root)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--case", choices=(*CATALOGS, *ARRAYS, *REWRITES), required=True)
    parser.add_argument("--cycles", type=int, default=100)
    parser.add_argument("--rows", type=int)
    parser.add_argument("--scans", type=int, default=400)
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--allocation", action="store_true", help="collect allocations and GC separately")
    args = parser.parse_args()
    if min(args.cycles, args.scans, args.samples) < 1 or (args.rows is not None and args.rows < 1):
        parser.error("cycle, row, scan and sample counts must be positive")
    if args.case in CATALOGS and args.rows is not None:
        parser.error("catalog workloads use --cycles instead of --rows")
    for sample in range(1, args.samples + 1):
        compare(args, sample)


if __name__ == "__main__":
    main()
