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


def measure_case(connections, server, sample, key_type, count, rows, queries):
    counters = matrix["RangeCounters"](server.control_socket) if server else None
    [pid], _ = reference["ready_processes"](connections, server)
    # Discard the compiler/startup high-water mark on this owned process.
    # Linux clear_refs mode 5 resets VmHWM to RSS without clearing page flags.
    Path(f"/proc/{pid}/clear_refs").write_text("5")
    ready = reference["support"]["rss_status"](pid)[1]
    connection, = connections
    connection.query("SET TIME ZONE 'UTC'")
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
    parser.add_argument("--queries", type=int, default=16)
    args = parser.parse_args()
    if not __debug__ or len(os.sched_getaffinity(0)) != 1:
        parser.error("pin to one CPU and enable assertions")
    if min(*args.counts, args.samples, args.queries) < 1:
        parser.error("counts, samples and query repetitions must be positive")
    if args.rows and (args.rows < 512 or any(args.rows % n for n in args.counts)):
        parser.error("scan mode requires at least 512 rows, divisible by every partition count")
    for sample in range(1, args.samples + 1):
        for count in args.counts:
            for key_type in args.types:
                with reference["paired_servers"](args.postgres_bin.resolve(), sample) as engines:
                    records = [row for connections, server in engines
                               for row in measure_case(connections, server, sample, key_type, count,
                                                         args.rows, args.queries)]
                for record in records:
                    print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
