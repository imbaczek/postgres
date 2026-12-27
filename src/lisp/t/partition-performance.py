"""Compare single-level RANGE workloads against the pinned C server on Linux."""

import argparse
from datetime import datetime, timedelta
import json
import os
from pathlib import Path
import runpy


HERE = Path(__file__).resolve().parent
matrix = runpy.run_path(str(HERE / "range-reference.py"))
reference = matrix["reference"]
TYPES = ("bigint", "timestamp", "timestamptz")


def key_literal(key_type, offset):
    if key_type == "bigint":
        return str(offset - 10000000000)
    value = datetime(2024, 2, 1) + timedelta(seconds=offset)
    suffix = "+00" if key_type == "timestamptz" else ""
    return f"'{value}{suffix}'"


def create_ranges(connection, key_type, count, width):
    """Use one publication, a parent PK, a toastable column, and matching local indexes."""
    connection.query("BEGIN")
    connection.query(f"CREATE TABLE events (k {key_type} PRIMARY KEY, payload text) PARTITION BY RANGE(k)")
    for i in reversed(range(count)):
        lower = key_literal(key_type, width * i)
        upper = key_literal(key_type, width * (i + 1))
        connection.query(f"CREATE TABLE leaf{i} PARTITION OF events FOR VALUES FROM ({lower}) TO ({upper})")
    connection.query("COMMIT")


def seed_scans(connection, key_type, count, rows):
    """Populate leaves directly so M2 does not depend on parent INSERT routing."""
    width = rows // count
    key = ("i-10000000000" if key_type == "bigint" else
           f"{key_literal(key_type, 0)}::{key_type} + i * interval '1 second'")
    payload = "x" * (127 if key_type == "timestamptz" else 8)
    connection.query("BEGIN")
    connection.query(f"CREATE TABLE events (k {key_type}, payload varchar(127)) PARTITION BY RANGE(k)")
    for i in reversed(range(count)):
        lo, hi = i * width, (i + 1) * width
        connection.query(f"CREATE TABLE leaf{i} PARTITION OF events FOR VALUES FROM "
                         f"({key_literal(key_type, lo)}) TO ({key_literal(key_type, hi)}) "
                         "WITH (autovacuum_enabled=false)")
        connection.query(f"INSERT INTO leaf{i} SELECT {key},'{payload}' "
                         f"FROM generate_series({lo},{hi-1}) s(i)")
    connection.query("COMMIT")


def scan_shape(connection, query, expected, lisp, count):
    """Count executed leaf scans and their own page accesses, outside the timed queries."""
    [[body]] = connection.query("EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, FORMAT JSON) " + query)
    [doc] = json.loads(body)
    todo, opened, pages = [doc["Plan"]], set(), 0
    reads, hits = (("Native Relation Reads", "Native Clean Cache Hits") if lisp else
                   ("Shared Read Blocks", "Shared Hit Blocks"))
    removed = []
    while todo:
        node = todo.pop()
        todo.extend(node.get("Plans", []))
        if node["Node Type"] == "Append":
            removed.append(node.get("Subplans Removed"))
        if "Relation Name" in node and node["Actual Loops"]:
            opened.add(node["Relation Name"])
            pages += node[reads] + node[hits]
    if lisp:
        assert removed == [count - len(expected)], (query, expected, removed, body[:1000])
    assert opened == expected and pages > 0, (query, expected, opened, body[:1000])
    return dict(planning_ms=doc["Planning Time"], execution_ms=doc["Execution Time"],
                relations=len(opened), page_accesses=pages)


def measure_scans(connection, pid, counters, sample, key_type, count, rows, queries, ready):
    if not counters:
        connection.query("SET max_parallel_workers_per_gather=0")
    seed_scans(connection, key_type, count, rows)
    width = rows // count
    lo = rows // 2 + 11
    hi = lo + 128
    query = "SELECT count(*) FROM events"
    predicate = f" WHERE k>={key_literal(key_type, lo)} AND k<{key_literal(key_type, hi)}"
    all_leaves = {f"leaf{i}" for i in range(count)}
    window = {f"leaf{i}" for i in range(lo // width, (hi - 1) // width + 1)}
    for phase, condition, pruning, expected in (
        ("pruned", predicate, "on", window),
        ("unpruned", predicate, "off", all_leaves),
        ("all", "", "on", all_leaves),
    ):
        connection.query(f"SET enable_partition_pruning = {pruning}")
        sql = query + condition
        answer = [[str(hi - lo if condition else rows)]]
        assert connection.query(sql) == answer
        shape = scan_shape(connection, sql, expected, counters is not None, count)

        def run(c):
            for _ in range(queries):
                assert c.query(sql) == answer, sql

        record = reference["measure_record"](
            connection, pid, counters, sample, "P17." + key_type, f"{phase}_{count}", run, ready,
            dict(key_type=key_type, partitions=count, rows=rows, queries=queries, sql=sql,
                 pruning=pruning, order="descending", publication="single"))
        yield dict(record, **shape)


def measure_writes(connection, pid, counters, sample, key_type, count, rows, ready, indexed):
    """Time one command at a time. Even keys move to distinct odd keys in reverse order."""
    width = rows * 2 // count
    def key(expression):
        return (f"({expression})-10000000000" if key_type == "bigint" else
                f"{key_literal(key_type, 0)}::{key_type} + ({expression}) * interval '1 second'")

    dtype, value, replacement = {
        "bigint": ("int", "i", "v+1"),
        "timestamp": ("bigint", "i", "v+1"),
        "timestamptz": ("varchar(127)", "'" + "x" * 127 + "'", "'" + "y" * 127 + "'"),
    }[key_type]
    base = key("2*i")
    reverse = key(f"{2*rows-1}-2*i")
    connection.query("BEGIN")
    if not counters:
        connection.query("SET max_parallel_workers_per_gather=0")
    columns = f"(k {key_type}, j {key_type}, v {dtype})"
    connection.query(f"CREATE TABLE stage {columns} WITH (autovacuum_enabled=false)")
    connection.query(f"INSERT INTO stage SELECT {base},{reverse},{value} FROM generate_series(0,{rows-1}) s(i)")
    constraint = " PRIMARY KEY" if indexed else ""
    connection.query(f"CREATE TABLE events(k {key_type}{constraint}, j {key_type}, v {dtype}) "
                     "PARTITION BY RANGE(k)")
    for i in reversed(range(count)):
        connection.query(f"CREATE TABLE leaf{i} PARTITION OF events FOR VALUES FROM "
                         f"({key_literal(key_type, i * width)}) TO ({key_literal(key_type, (i+1) * width)}) "
                         "WITH (autovacuum_enabled=false)")
    connection.query("COMMIT")
    count_sql = "SELECT count(*) FROM events"
    if dtype == "varchar(127)":
        changed = (count_sql + f" WHERE k<>j AND v={replacement}", rows)
    else:
        changed = ("SELECT sum(v) FROM events WHERE k<>j", rows * (rows + 1) // 2)
    for phase, sql, tag, check, expected in (
        ("insert", "INSERT INTO events SELECT * FROM stage", "INSERT 0", count_sql, rows),
        ("update", f"UPDATE events SET v={replacement}", "UPDATE", *changed),
        ("move", "UPDATE events SET k=j", "UPDATE", count_sql + " WHERE k=j", rows),
        ("delete", "DELETE FROM events", "DELETE", count_sql, 0),
    ):
        def run(c):
            c.query(sql)
            assert c.commands == [f"{tag} {rows}"], (sql, c.commands)

        record = reference["measure_record"](
            connection, pid, counters, sample, "P17." + key_type, f"{phase}_{count}", run, ready,
            dict(key_type=key_type, partitions=count, payload=dtype, rows=rows, sql=sql,
                 indexed=indexed, order="descending", publication="single"))
        assert connection.query(check) == [[str(expected)]], check
        if phase == "move":
            for leaf in (0, count - 1):
                assert connection.query(f"SELECT count(*) FROM leaf{leaf}") == [[str(rows // count)]]
        yield record


def blocked_detach(connection):
    """Report a lower bound on wait and the time from COMMIT request to DETACH reply."""
    from concurrent.futures import ThreadPoolExecutor
    from contextlib import closing
    from time import monotonic_ns, sleep
    from partitioning import Connection, wait_on_relation

    port = connection.socket.getpeername()[1]
    pid = connection.query("SELECT pg_backend_pid()")[0][0]
    with closing(Connection(port)) as reader, closing(Connection(port)) as observer, ThreadPoolExecutor(1) as pool:
        reader.query("BEGIN")
        reader.query("SELECT k FROM events LIMIT 1")
        connection.query("BEGIN")
        try:
            pending = pool.submit(connection.query, "ALTER TABLE events DETACH PARTITION leaf0")
            try:
                wait_on_relation(observer, pid, pending, reader_held=True)
                waiting = monotonic_ns()
                sleep(.050)
                assert not pending.done(), pending.result()
            finally:
                release = monotonic_ns()
                reader.query("COMMIT")
            pending.result(10)
            done = monotonic_ns()
            assert connection.commands == ["ALTER TABLE"], connection.commands
            return dict(observed_wait_ns=release - waiting, release_to_reply_ns=done - release)
        finally:
            connection.query("ROLLBACK")


def measure_lifecycle(connection, pid, counters, sample, key_type, count, rows, ready):
    """Attach the same rows twice. The second pass must reuse every primary index."""
    width = rows // count
    key = ("i-10000000000" if key_type == "bigint" else
           f"{key_literal(key_type, 0)}::{key_type} + i * interval '1 second'")
    dtype, value = {"bigint": ("int", "i"), "timestamp": ("bigint", "i"),
                    "timestamptz": ("varchar(127)", "'" + "x" * 127 + "'")}[key_type]
    connection.query("BEGIN")
    if not counters:
        connection.query("SET max_parallel_maintenance_workers=0")
    connection.query(f"CREATE TABLE events (k {key_type} PRIMARY KEY, v {dtype}) PARTITION BY RANGE(k)")
    attach, detach = [], []
    for i in reversed(range(count)):
        lo, hi = i * width, (i + 1) * width
        columns = f"k {key_type} NOT NULL", f"v {dtype}"
        values = key, value
        if i % 2:
            columns, values = columns[::-1], values[::-1]
        connection.query(f"CREATE TABLE leaf{i} ({','.join(columns)}) WITH (autovacuum_enabled=false)")
        connection.query(f"INSERT INTO leaf{i} SELECT {','.join(values)} FROM generate_series({lo},{hi-1}) s(i)")
        attach.append(f"ALTER TABLE events ATTACH PARTITION leaf{i} FOR VALUES FROM "
                      f"({key_literal(key_type, lo)}) TO ({key_literal(key_type, hi)})")
        detach.append(f"ALTER TABLE events DETACH PARTITION leaf{i}")
    connection.query("COMMIT")
    indexes = "SELECT oid,relfilenode FROM pg_class WHERE relname LIKE 'leaf%_pkey' ORDER BY relname"
    identity = None
    for phase, commands, tag, expected in (
        ("build", attach, "ALTER TABLE", rows),
        ("detach", detach, "ALTER TABLE", 0),
        ("reuse", attach, "ALTER TABLE", rows),
        ("index", ["CREATE INDEX byv ON events (v,k)"], "CREATE INDEX", rows),
        ("truncate", ["TRUNCATE events"], "TRUNCATE TABLE", 0),
        ("drop", ["DROP TABLE events"], "DROP TABLE", None),
    ):
        def run(c):
            c.query("BEGIN")
            for sql in commands:
                c.query(sql)
                assert c.commands == [tag], (sql, c.commands)
            c.query("COMMIT")

        record = reference["measure_record"](
            connection, pid, counters, sample, "P17." + key_type, f"{phase}_{count}", run, ready,
            dict(key_type=key_type, partitions=count, payload=dtype, rows=rows, reordered=count // 2,
                 statements=len(commands), order="descending", publication="single"))
        if expected is not None:
            assert connection.query("SELECT count(*) FROM events") == [[str(expected)]], phase
        if phase == "build":
            identity = connection.query(indexes)
            assert len(identity) == count
        elif phase in ("detach", "reuse"):
            assert connection.query(indexes) == identity
        elif phase == "index":
            assert connection.query("SELECT count(*) FROM pg_inherits "
                                    "WHERE inhparent='byv'::regclass") == [[str(count)]]
        elif phase == "drop":
            assert not connection.query(indexes)
        if phase == "reuse":
            record["blocked_detach"] = blocked_detach(connection)
        yield record


def measure_maintenance(connection, pid, counters, sample, key_type, count, rows, ready):
    """Measure parent maintenance over fixed rows and increasing leaf counts."""
    seed_scans(connection, key_type, count, rows)
    for phase, sql in (("vacuum", "VACUUM events"),
                       ("analyze", "ANALYZE events"),
                       ("vacuum_analyze", "VACUUM (ANALYZE) events"),
                       ("analyze_only", "ANALYZE ONLY events")):
        record = reference["measure_record"](
            connection, pid, counters, sample, "P17." + key_type,
            f"{phase}_{count}", lambda c: c.query(sql), ready,
            dict(key_type=key_type, partitions=count, rows=rows, sql=sql,
                 payload=127 if key_type == "timestamptz" else 8))
        if phase != "vacuum":
            assert connection.query("SELECT reltuples::bigint FROM pg_class "
                                    "WHERE oid='events'::regclass") == [[str(rows)]]
        yield record


def measure_case(connections, server, sample, key_type, count, rows, queries, writes,
                 lifecycle=False, maintenance=False):
    counters = matrix["RangeCounters"](server.control_socket) if server else None
    [pid], _ = reference["ready_processes"](connections, server)
    # Discard the compiler/startup high-water mark on this owned process.
    # Linux clear_refs mode 5 resets VmHWM to RSS without clearing page flags.
    Path(f"/proc/{pid}/clear_refs").write_text("5")
    ready = reference["support"]["rss_status"](pid)[1]
    connection, = connections
    connection.query("SET TIME ZONE 'UTC'")
    if maintenance:
        yield from measure_maintenance(connection, pid, counters, sample, key_type, count, rows, ready)
        return
    if lifecycle:
        yield from measure_lifecycle(connection, pid, counters, sample, key_type, count, rows, ready)
        return
    if writes:
        yield from measure_writes(connection, pid, counters, sample, key_type, count, rows, ready,
                                  writes == "indexed")
        return
    if rows:
        yield from measure_scans(connection, pid, counters, sample, key_type, count, rows, queries, ready)
        return
    workload = dict(key_type=key_type, partitions=count, order="descending", publication="single")
    record = reference["measure_record"](
        connection, pid, counters, sample, "P17." + key_type, f"create_{count}",
        lambda c: create_ranges(c, key_type, count, 1000), ready, workload)
    for name in ("events", "events_pkey"):
        assert connection.query("SELECT count(*) FROM pg_inherits "
                                f"WHERE inhparent='{name}'::regclass") == [[str(count)]]
    yield record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--counts", type=int, nargs="+", default=[8, 64])
    parser.add_argument("--types", choices=TYPES, nargs="+", default=TYPES)
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--rows", type=int, default=0,
                        help="Measure parent scans over a fixed population. Zero measures indexed DDL.")
    parser.add_argument("--writes", choices=("heap", "indexed"),
                        help="Measure bulk INSERT, UPDATE, move and DELETE over --rows rows.")
    parser.add_argument("--lifecycle", action="store_true",
                        help="Measure ATTACH, DETACH, reuse, CREATE INDEX, TRUNCATE and DROP.")
    parser.add_argument("--maintenance", action="store_true",
                        help="Measure VACUUM and inherited ANALYZE over --rows rows.")
    parser.add_argument("--queries", type=int, default=16)
    args = parser.parse_args()
    if not __debug__ or len(os.sched_getaffinity(0)) != 1:
        parser.error("pin to one CPU and enable assertions")
    if min(*args.counts, args.samples, args.queries) < 1:
        parser.error("counts, samples and query repetitions must be positive")
    if args.lifecycle and (args.writes or args.maintenance or not args.rows):
        parser.error("lifecycle needs --rows and excludes --writes")
    if args.maintenance and (args.writes or not args.rows):
        parser.error("maintenance needs --rows and excludes --writes")
    if args.writes and (not args.rows or any(n % 2 for n in args.counts)):
        parser.error("writes require --rows and even partition counts for moves")
    if args.rows and (args.rows < 512 or any(args.rows % n for n in args.counts)):
        parser.error("fixture requires at least 512 rows, divisible by every partition count")
    for sample in range(1, args.samples + 1):
        for count in args.counts:
            for key_type in args.types:
                with reference["paired_servers"](args.postgres_bin.resolve(), sample) as engines:
                    records = [row for connections, server in engines
                               for row in measure_case(connections, server, sample, key_type, count,
                                                          args.rows, args.queries, args.writes,
                                                          args.lifecycle, args.maintenance)]
                for record in records:
                    print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
