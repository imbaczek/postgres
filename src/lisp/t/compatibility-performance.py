"""Repeat the P36 CPU, RSS, WAL and allocation comparisons on Linux.

Use a separate invocation per workload. The servers own fresh data directories.
Each JSON line records one measurement. Pair by (case, sample) across phases.
Sample 0 warms the case. Use --skip-allocation for timing and RSS. See
BENCHMARKING-compatibility.md for setup and limits.
"""

import argparse
from contextlib import ExitStack, closing
import csv
from dataclasses import dataclass
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import signal
from struct import pack


HERE = Path(__file__).resolve().parent
support = runpy.run_path(str(HERE / "view-performance.py"))
fk = support["support"]
from control_client import ControlClient
from dml_copy import HEADER, TRAILER, binary_row, transfer


@dataclass
class Peer:
    phase: str
    db: object
    pid: int
    counters: ControlClient | None
    ready: int

    def measure(self, sample, label, work):
        capture = not args.skip_allocation
        fk["measure"](self.db, self.pid, self.counters, sample, label, self.phase, work, capture,
                      capture_gc=capture, capture_wal=True, ready_rss_kib=self.ready,
                      workload=args.workload)


def start(stack, phase, factory=None):
    if factory:
        server = factory(parameters=(("autovacuum", "off"),))
        stack.callback(shutil.rmtree, server.root)
        stack.callback(server.stop)
        server.start()
        port = server.port
    else:
        server = None
        port = stack.enter_context(support["c_server"](args.postgres_bin, autovacuum=False))
    db = stack.enter_context(closing(support["Connection"](port)))
    pid = server.process.pid if server else int(db.query("SELECT pg_backend_pid()")[0][0])
    if args.server_cpu is not None:
        for thread in Path(f"/proc/{pid}/task").iterdir():
            try:
                os.sched_setaffinity(int(thread.name), {args.server_cpu})
            except ProcessLookupError:
                pass  # The startup connection may already have exited.
    assert db.query("SHOW autovacuum") == [["off"]]
    # Each snapshot needs just one reply. Avoid launching a control image
    # for every sample, including when driving a historical server.
    counters = ControlClient(server.control_socket) if server else None
    if counters:
        counters.control("(sb-ext:gc :full t)")
    # Reset VmHWM once, after startup. Peaks accumulate across the workload.
    Path(f"/proc/{pid}/clear_refs").write_text("5")
    return Peer(phase, db, pid, counters, fk["rss_status"](pid)[1])


def targets(peers, new=False):
    """P35 could execute the publication DML but lacked several SQL forms."""
    return [p for p in peers if not (new and args.p35 and p.phase == "base")]


def pairs(peers):
    for sample in range(args.samples + 1):
        for peer in reversed(peers) if sample % 2 else peers:
            yield sample, peer


def upsert(peers):
    count = args.upsert_rows
    for label, column, action, seed, index in (
        ("int-nothing", "int", "(id) DO NOTHING", True, ""),
        ("bigint-update", "bigint", "(id) DO UPDATE SET amount=excluded.amount", True, ""),
        ("text-nothing", "varchar(127)", "(id) DO NOTHING", True, ""),
        ("locked-only", "varchar(127)", "(id) DO UPDATE SET amount=excluded.amount WHERE false", True, ""),
        ("targetless", "int", "DO NOTHING", True, ""),
        ("named", "bigint", "ON CONSTRAINT live_pkey DO NOTHING", True, ""),
        ("new-key", "int", "(id) DO NOTHING", False, ""),
        ("insert-control", "int", "", False, ""),
        ("partial", "int", "(id) WHERE amount >= 1 DO NOTHING", True, "id"),
        ("expression", "int", "((id * 2)) WHERE amount > 0 DO UPDATE SET amount=excluded.amount",
         True, "(id * 2)"),
    ):
        group = targets(peers, new=bool(index))
        key = "'" + "v" * 120 + "'||i::text" if column.startswith("varchar") else "i"
        insert = f"INSERT INTO live SELECT {key},{{}} FROM generate_series(1,{count}) t(i)"
        stmt = insert.format(2) + (" WHERE true ON CONFLICT " + action if action else " WHERE true")
        for peer in group:
            primary = "" if index else "PRIMARY KEY"
            peer.db.query(f"CREATE TABLE live(id {column} {primary}, amount int)")
            if index:
                peer.db.query(f"CREATE UNIQUE INDEX live_idx ON live ({index}) WHERE amount > 0")
        for sample, peer in pairs(group):
            peer.db.query("TRUNCATE live")
            if seed:
                peer.db.query(insert.format(1))
            peer.measure(sample, label, stmt)
            unchanged = seed and ("DO NOTHING" in action or label == "locked-only")
            expected = count if unchanged else 2 * count
            assert peer.db.query("SELECT count(*),sum(amount) FROM live") == [[str(count), str(expected)]]
        for peer in group:
            peer.db.query("DROP TABLE live")


def foreign_keys(peers):
    for name, columns, keys, parent, child, where, left in fk["cases"]("primary"):
        if name not in ("int4", "int8", "varchar127", "uuid"):
            continue
        for peer in peers:
            peer.db.query(f"CREATE TABLE fkparent ({columns}, PRIMARY KEY ({keys}))")
            peer.db.query("INSERT INTO fkparent VALUES " + parent)
            peer.db.query(f"CREATE TABLE fkchild ({columns}, FOREIGN KEY ({keys}) "
                          "REFERENCES fkparent ON DELETE CASCADE)")
        for sample, peer in pairs(peers):
            peer.db.query("BEGIN")
            peer.measure(sample, name + "-insert", "INSERT INTO fkchild VALUES " + child)
            assert peer.db.query("SELECT count(*) FROM fkchild") == [["1000"]]
            peer.measure(sample, name + "-cascade", "DELETE FROM fkparent WHERE " + where)
            assert peer.db.query("SELECT count(*) FROM fkchild") == [[str(left)]]
            peer.db.query("ROLLBACK")
        for peer in peers:
            peer.db.query("DROP TABLE fkchild")
            peer.db.query("DROP TABLE fkparent")


def copy_bytes(rows, fmt, id_type, value_type):
    """Prepare both directions outside the timed interval, including JSON's text input."""
    if fmt == "binary":
        def field(value, kind):
            if kind in ("int4", "int8"):
                return pack("!i" if kind == "int4" else "!q", value)
            return value.encode()

        data = HEADER + b"".join(binary_row(field(i, id_type), field(v, value_type))
                                 for i, v in rows) + TRAILER
    elif fmt == "csv":
        output = io.StringIO()
        csv.writer(output, lineterminator="\n").writerows(rows)
        data = output.getvalue().encode()
    else:
        data = "".join(f"{i}\t{v}\n" for i, v in rows).encode()
    if fmt == "json":
        return data, "".join(json.dumps(dict(id=i, v=v), ensure_ascii=False, separators=(",", ":")) + "\n"
                             for i, v in rows).encode()
    return data, data


def copy_case(group, name, rows, fmt, id_type, value_type):
    data, expected = copy_bytes(rows, fmt, id_type, value_type)
    primary = "PRIMARY KEY" if name == "indexed" else ""
    option = f" (FORMAT {fmt})" if fmt != "text" else ""
    for peer in group:
        peer.db.query(f"CREATE TABLE xfer(id {id_type} {primary}, v {value_type})")
    for sample, peer in pairs(group):
        peer.db.query("TRUNCATE xfer")
        commands = []

        def load(db):
            commands.extend(transfer(db, "COPY xfer FROM STDIN" + option, data, step=65000))

        def dump(db):
            commands.extend(transfer(db, "COPY xfer TO STDOUT" + option))

        if fmt == "json":
            commands.extend(transfer(peer.db, "COPY xfer FROM STDIN", data, step=65000))
        else:
            peer.measure(sample, f"{fmt}-in-{name}", load)
        count = len(rows)
        done = (b"C", f"COPY {count}\0".encode())
        assert commands[-2] == done, commands[-2:]
        assert peer.db.query("SELECT count(*),sum(id) FROM xfer") == [[str(count), str(count * (count - 1) // 2)]]
        commands.clear()
        peer.measure(sample, f"{fmt}-out-{name}", dump)
        assert commands[-2] == done, commands[-2:]
        assert b"".join(body for kind, body in commands if kind == b"d") == expected
    for peer in group:
        peer.db.query("DROP TABLE xfer")


def copy(peers):
    for name, id_type, value_type, value in (
        ("int4-int8", "int4", "int8", lambda i: 12345678901234 + i),
        ("int8-varchar127", "int8", "varchar(127)", lambda i: "y" * 120 + str(i)),
        ("unicode", "int4", "text", lambda i: '🙂a,"開"' + str(i)),
        ("wide", "int4", "text", lambda i: "q" * 8190 + str(i)),
        ("indexed", "int8", "int4", lambda i: i - 5000),
    ):
        rows = [(i, value(i)) for i in range(256 if name == "wide" else 4096)]
        for fmt in ("text", "csv", "binary", "json"):
            if name == "wide" and fmt == "csv":
                continue
            copy_case(targets(peers, new=fmt != "text"), name, rows, fmt, id_type, value_type)


def reads(group, label, query, expected, repetitions):
    def work(db):
        sql = query[db] if isinstance(query, dict) else query
        for _ in range(repetitions):
            rows = db.query(sql)
            assert len(rows) == expected, (label, len(rows), expected)

    for sample, peer in pairs(group):
        peer.measure(sample, label, work)


def reflection(peers):
    for peer in peers:
        peer.db.query("BEGIN")
        for i in range(32):
            peer.db.query(f"""CREATE TABLE bench_{i} (id bigint PRIMARY KEY, a int DEFAULT 3,
                b varchar(127) DEFAULT 'v', data numeric(14,3), t text[], x int[], stamp timestamp(2),
                ok bool DEFAULT false, label text NOT NULL, v jsonb, f float8, u uuid UNIQUE)""")
        peer.db.query("INSERT INTO bench_0(id, label) VALUES(1,'ok')")
        peer.db.query("COMMIT")
    views = targets(peers, new=True)
    public = "WHERE table_schema='public' AND table_name='bench_0'"
    for label, sql, count in (
        ("point-table", f"SELECT table_name,table_type FROM information_schema.tables {public}", 1),
        ("point-columns", "SELECT column_name,data_type,column_default,ordinal_position,udt_name "
                          f"FROM information_schema.columns {public} ORDER BY ordinal_position", 12),
        ("miss-columns", "SELECT * FROM information_schema.columns WHERE table_name='bench_absent' "
                         "AND table_schema='public'", 0),
        ("array-lookup", "SELECT * FROM information_schema.element_types WHERE object_schema='public' "
                         "AND object_name='bench_0'", 2),
        ("list-columns", "SELECT table_name,column_name,data_type FROM information_schema.columns "
                         "WHERE table_schema='public' ORDER BY table_name,ordinal_position", 384),
        ("system-columns", "SELECT column_name FROM information_schema.columns "
                           "WHERE table_schema='information_schema' AND table_name='columns'", 44),
        ("keys-join", "SELECT tc.constraint_name,k.column_name,k.ordinal_position "
                      "FROM information_schema.table_constraints tc JOIN information_schema.key_column_usage k "
                      "ON k.table_name=tc.table_name AND k.constraint_schema=tc.constraint_schema "
                      "AND k.constraint_name=tc.constraint_name WHERE tc.table_schema='public' "
                      "AND tc.table_name='bench_0' AND tc.constraint_type='PRIMARY KEY'", 1),
    ):
        reads(views, label, sql, count, 16)
    for label, sql, count in (
        ("attributes", "SELECT attnum,attname,atttypid FROM pg_catalog.pg_attribute "
                       "WHERE attrelid='bench_0'::regclass AND attnum>0 ORDER BY attnum", 12),
        ("class-oid", "SELECT relname,relkind FROM pg_class WHERE oid='bench_0'::regclass", 1),
        ("class-missing", "SELECT relname,relkind FROM pg_class WHERE relname='absent'", 0),
        ("class-all", "SELECT count(*) FROM pg_class", 1),
        ("att-all", "SELECT count(*) FROM pg_attribute", 1),
        ("classes", "SELECT relname,relkind FROM pg_class WHERE relname='bench_0'", 1),
        ("lookup", "SELECT id,a FROM bench_0 WHERE id=1", 1),
    ):
        reads(peers, "control-" + label, sql, count, 16)


def databases(peers):
    for peer in peers:
        for i in range(args.extra_databases):
            peer.db.query(f"CREATE DATABASE app{i}")
        peer.db.query("BEGIN")
        for i in range(32):
            peer.db.query(f"CREATE TABLE d{i} (id bigint PRIMARY KEY, label text NOT NULL, "
                          "stamp timestamp, a int DEFAULT 3)")
        peer.db.query("INSERT INTO d0 SELECT g,'ok' FROM generate_series(1,256) g")
        peer.db.query("COMMIT")
    reads(peers, "trivial", "SELECT 1", 1, 192)
    # P35 assigned the initial database a different OID.
    lookup = {}
    for peer in peers:
        [[oid]] = peer.db.query("SELECT oid FROM pg_database WHERE datname=current_database()")
        lookup[peer.db] = f"SELECT oid,datname FROM pg_database WHERE oid={int(oid)}"
    reads(peers, "db-id", lookup, 1, 192)
    for label, sql, count in (
        ("db-name", "SELECT oid,datname FROM pg_database WHERE datname='postgres'", 1),
        ("db-session", "SELECT datname,datdba,encoding FROM pg_database WHERE datname=current_database()", 1),
        ("db-size", "SELECT count(*) FROM pg_database", 1),
        ("schema-att", "SELECT attnum,attname,atttypid FROM pg_catalog.pg_attribute "
                       "WHERE attrelid='d0'::regclass AND attnum>0 ORDER BY attnum", 4),
        ("read", "SELECT id,label FROM d0 WHERE id=19", 1),
        ("range", "SELECT id,label FROM d0 WHERE id BETWEEN 80 AND 100 ORDER BY id", 21),
    ):
        reads(peers, label, sql, count, 192)

    def create_drop(db):
        db.query("CREATE DATABASE dbadmin")
        db.query("DROP DATABASE dbadmin")

    for sample, peer in pairs(targets(peers, new=True)):
        peer.measure(sample, "sql-create-drop", create_drop)


def publication(peers):
    workloads = (("idle", "int", "int"), ("raw", "int", "int"), ("published", "int", "int"),
                 ("filtered", "int", "int"), ("holdout", "bigint", "varchar(127)"))
    # Install every table before creating the slot. There is no decoding client.
    for case, key, value in workloads:
        for peer in peers:
            peer.db.query("BEGIN")
            for sample in range(args.samples + 1):
                peer.db.query(f"CREATE TABLE {case}_{sample}(id {key} PRIMARY KEY, v {value})")
            peer.db.query("COMMIT")
            if case not in ("idle", "raw"):
                predicate = " WHERE (id > 0)" if case in ("filtered", "holdout") else ""
                members = ",".join(f"{case}_{s}{predicate}" for s in range(args.samples + 1))
                peer.db.query(f"CREATE PUBLICATION {case}_pub FOR TABLE {members}")
    for case, _, _ in workloads:
        if case == "raw":
            for peer in peers:
                peer.db.query("SELECT * FROM pg_create_logical_replication_slot('measure_rf','pgoutput')")
        for sample, peer in pairs(peers):
            table = f"{case}_{sample}"
            payload = "'" + "x" * 127 + "'" if case == "holdout" else "g"
            # Run both peer orders for each direction in every four measured pairs.
            shift = 512 if (sample - 1) % 4 < 2 else -512
            for label, sql, count in (
                ("insert", f"INSERT INTO {table} SELECT g,{payload} FROM generate_series(-255,256) g", 512),
                ("update", f"UPDATE {table} SET id=id+({shift})", 512),
                ("delete", f"DELETE FROM {table}", 0),
            ):
                peer.measure(sample, case + "-" + label, sql)
                assert peer.db.query(f"SELECT count(*) FROM {table}") == [[str(count)]]


def booleans(peers):
    """Check all values before timing plain, grouped and moving transitions."""
    n = 4096
    for peer in peers:
        peer.db.query("CREATE TABLE flags(i int, b bool, j bigint)")
        peer.db.query(f"INSERT INTO flags SELECT i, CASE WHEN i%7=0 THEN NULL ELSE i%509<>0 END, "
                      f"CASE WHEN i%11=0 THEN NULL ELSE i::bigint END FROM generate_series(1,{n}) t(i)")
    for name, sql, count, repeats, new in (
        ("plain-sum", "SELECT sum(i),min(j),max(i),count(b) FROM flags", 1, 24, False),
        ("plain-expr", "SELECT sum(i+7),min(j-3),max(i),count(j%9) FROM flags", 1, 16, False),
        ("group-expr", "SELECT j%23,sum(i+7),min(j-3),max(i),count(*) FROM flags "
                       "GROUP BY j%23 ORDER BY 1", 24, 8, False),
        ("group-neg", "SELECT -i%127,count(j),max(i),min(j) FROM flags "
                      "GROUP BY -i%127 ORDER BY 1 DESC", 127, 8, False),
        ("sort-null", "SELECT j%31,i FROM flags ORDER BY 1 NULLS FIRST,2 DESC", n, 2, False),
        ("sort-wide", "SELECT i%1009,j,i FROM flags ORDER BY 1 DESC,3", n, 2, False),
        ("moving-sum", "SELECT sum(j) OVER w, min(i) OVER w FROM flags "
                       "WINDOW w AS (ORDER BY i RANGE 128 PRECEDING) ORDER BY i", n, 2, False),
        ("plain-bool", "SELECT bool_and(b),bool_or(NOT b),every(j>0) FROM flags", 1, 24, True),
        ("group-bool", "SELECT i/32,bool_and(b),every(i<4000),bool_or(j=13) FROM flags "
                       "GROUP BY i/32 ORDER BY 1", n // 32 + 1, 8, True),
        ("moving-bool", "SELECT bool_and(b) OVER w,bool_or(b) OVER w FROM flags "
                        "WINDOW w AS (ORDER BY i RANGE 128 PRECEDING) ORDER BY i", n, 2, True),
        ("filtered-bool", "SELECT every(j>i-1) FILTER (WHERE i>20) OVER w, "
                          "bool_or(j=511 OR j>4050) OVER w FROM flags "
                          "WINDOW w AS (ORDER BY i RANGE 512 PRECEDING) ORDER BY i", n, 1, True),
    ):
        group = targets(peers, new)
        reference = next(p.db.query(sql) for p in group if p.phase == "c")
        for peer in group:
            assert peer.db.query(sql) == reference, (name, peer.phase)
        reads(group, name, sql, count, repeats)


WORKLOADS = {"booleans": (booleans, 11), "upsert": (upsert, 13), "fk": (foreign_keys, 17), "copy": (copy, 13),
             "reflection": (reflection, 15), "databases": (databases, 17), "publication": (publication, 16)}


def options():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workload", choices=WORKLOADS)
    parser.add_argument("--postgres-bin", type=Path, required=True, help="checkout C bin directory")
    base = parser.add_mutually_exclusive_group()
    base.add_argument("--baseline-lisp", type=Path, help="trusted src/lisp tree for identical workloads")
    base.add_argument("--p35", type=Path, help="trusted P35 src/lisp tree, skip its unsupported SQL")
    parser.add_argument("--server-cpu", type=int, help="pin Lisp servers and C backend to one Linux CPU")
    parser.add_argument("--trial-first", action="store_true", help="reverse Lisp startup order")
    parser.add_argument("--skip-allocation", action="store_true",
                        help="omit control probes after readiness for timing and RSS comparisons")
    parser.add_argument("--samples", type=int, help="measured pairs in addition to the warmup")
    parser.add_argument("--extra-databases", type=int, default=0, help="extra databases for lookup tests")
    parser.add_argument("--upsert-rows", type=int, choices=(1024, 4096, 16384), help="rows per upsert case")
    parsed = parser.parse_args()
    if parsed.samples is None:
        parsed.samples = WORKLOADS[parsed.workload][1]
    if parsed.samples < 1:
        parser.error("--samples must be positive")
    if parsed.extra_databases and (parsed.workload != "databases" or parsed.p35 or parsed.extra_databases < 0):
        parser.error("extra database creation requires the databases workload and P36 or later")
    if parsed.upsert_rows is not None and parsed.workload != "upsert":
        parser.error("--upsert-rows requires the upsert workload")
    if parsed.upsert_rows is None:
        parsed.upsert_rows = 4096
    if not __debug__:
        parser.error("assertions are required for checking the results")
    return parsed


def terminate(signum, frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    args = options()
    signal.signal(signal.SIGTERM, terminate)
    servers = [("trial", support["OwnedLisp"])]
    baseline = args.p35 or args.baseline_lisp
    if baseline:
        factory = runpy.run_path(str(baseline.resolve() / "t" / "command-complete.py"))["OwnedLisp"]
        servers.insert(0, ("base", factory))
        if args.trial_first:
            servers.reverse()
    with ExitStack() as stack:
        peers = [start(stack, phase, factory) for phase, factory in servers]
        peers.append(start(stack, "c"))
        WORKLOADS[args.workload][0](peers)
