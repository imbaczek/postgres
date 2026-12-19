"""Measure P04 index diagnostics on fresh server pairs outside Suite v1."""

import argparse
import json
import os
from pathlib import Path
import random
import re
import runpy

HERE = Path(__file__).resolve().parent
reference = runpy.run_path(str(HERE / "workload-reference.py"))
expression = runpy.run_path(str(HERE / "expression-index-memory.py"))
support = reference["support"]
RUNS = 3


def cases():
    for percentage in (1, 10, 90, 100):
        for variant in ("sequential", "full", "partial"):
            phases = ["lookup", "insert"]
            if variant != "sequential":
                phases.insert(0, "build")
            yield f"P04.expression.{variant}.{percentage}", phases, dict(
                variant=variant, percentage=percentage, rows=10000, writes=1000, lookups=20)
    for concurrent in (False, True):
        variant = "concurrent" if concurrent else "ordinary"
        yield f"P04.external.{variant}", ["build"], dict(rows=1000, concurrent=concurrent)
    for variant in ("distinct_unique", "four_equal_key_groups"):
        yield f"P04.concurrent.{variant}", ["create", "drop"], dict(
            rows=4000, distinct=variant == "distinct_unique")


def expression_case(conn, measure, rows, writes, lookups, percentage, variant):
    conn.query("CREATE TABLE index_workload (id int, key int, bucket int)")
    expression["insert_rows"](conn, 0, rows)
    conn.query("ANALYZE index_workload")
    if variant != "sequential":
        predicate = f" WHERE bucket < {percentage}" if variant == "partial" else ""
        measure("build", "CREATE INDEX workload_index ON index_workload (abs(key))" + predicate)

    def lookup(connection):
        for i in range(lookups):
            key = 100 * (i % (rows // 100))
            assert connection.query(expression["lookup_sql"](key, percentage)) == [[str(key)]]

    query = expression["lookup_sql"](0, percentage)
    plan = reference["memory"]["explain_text"](conn, "EXPLAIN " + query)
    lookup(conn)
    measure("lookup", lookup)["plan"] = plan
    measure("insert", lambda c: expression["insert_rows"](c, rows, writes))
    for key in (rows, rows + writes - 100):
        assert conn.query(expression["lookup_sql"](key, percentage)) == [[str(key)]]
    assert conn.query("SELECT count(*) FROM index_workload") == [[str(rows + writes)]]


def external_case(conn, measure, rows, concurrent):
    conn.query("CREATE TABLE index_workload (id int, bucket int, payload text)")
    conn.query("ALTER TABLE index_workload ALTER COLUMN payload SET STORAGE EXTERNAL")
    payload = "".join(random.Random(19).choices("abcdefghijklmnopqrstuvwxyz0123456789", k=6400))
    for start in range(0, rows, 20):
        values = ",".join(f"({i},{i % 100},'{payload}')" for i in range(start, min(rows, start + 20)))
        conn.query("INSERT INTO index_workload VALUES " + values)
    conn.query("ANALYZE index_workload")
    mode = "CONCURRENTLY " if concurrent else ""
    measure("build", f"CREATE INDEX {mode}workload_index ON index_workload "
                     "((length(payload) + id)) WHERE bucket < 1")
    query = "SELECT id FROM index_workload WHERE length(payload) + id = {} AND bucket < 1"
    assert conn.query(query.format(6400)) == [["0"]]
    assert conn.query(query.format(6401)) == []


def concurrent_case(conn, measure, rows, distinct):
    conn.query("CREATE TABLE index_memory(k int, payload varchar(100))")
    for start in range(0, rows, 250):
        values = ",".join(f"({i if distinct else i % 4},'{96 * 'x'}')"
                          for i in range(start, min(start + 250, rows)))
        conn.query("INSERT INTO index_memory VALUES " + values)
    unique = "UNIQUE " if distinct else ""
    measure("create", f"CREATE {unique}INDEX CONCURRENTLY memory_idx ON index_memory(k)")
    assert conn.query("SELECT count(*) FROM index_memory WHERE k=0") == [
        [str(1 if distinct else (rows + 3) // 4)]]
    measure("drop", "DROP INDEX CONCURRENTLY memory_idx")


def collect(conn, server, sample, name, options):
    pid = server.process.pid if server else int(conn.query("SELECT pg_backend_pid()")[0][0])
    ready = support["rss_status"](pid)[1]
    records = []

    def measure(phase, operation):
        records.append(reference["measure_record"](conn, pid, server, sample, name, phase,
                                                   operation, ready, options))
        return records[-1]

    workload = {"expression": expression_case, "external": external_case,
                "concurrent": concurrent_case}[name.split(".")[1]]
    workload(conn, measure, **options)
    return records


def check_lookup_plan(name, variant, engine, sample, plan):
    """Verify the access path without pinning costs or C's choice of bitmap scan."""
    if variant == "sequential":
        scan = r"Seq Scan on index_workload"
    else:
        scan = r"Index (?:Only )?Scan using workload_index on index_workload"
        if engine == "c" and re.match(r"Bitmap Heap Scan on index_workload\b", plan):
            scan = r"Bitmap Index Scan on workload_index"
    if not re.search(rf"^\s*(?:->\s*)?{scan}\b", plan, re.MULTILINE):
        raise ValueError(f"unexpected lookup plan for {name} {engine} sample {sample}: {plan}")


def report(path):
    expected = {name + "." + phase: options for name, phases, options in cases() for phase in phases}
    phases = reference["diagnostic_report"](path, expected, RUNS, {"lookup"})
    for name, result in phases.items():
        if name.endswith(".lookup"):
            for engine in ("c", "lisp"):
                for sample, plan in result[engine]["plans"].items():
                    check_lookup_plan(name, expected[name]["variant"], engine, sample, plan)
    return phases


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--postgres-bin", type=Path)
    action.add_argument("--report", type=Path)
    args = parser.parse_args()
    if args.report:
        print(json.dumps(report(args.report), indent=2))
        return
    if len(os.sched_getaffinity(0)) != 1 or not __debug__:
        parser.error("pin to one CPU and enable Python assertions")
    for name, phases, options in cases():
        for sample in range(1, RUNS + 1):
            with reference["paired_servers"](args.postgres_bin, sample) as engines:
                pair = [collect(connections[0], server, sample, name, options)
                        for connections, server in engines]
                assert all([row["phase"] for row in records] == phases for records in pair)
                for records in pair:
                    for row in records:
                        print(json.dumps(row), flush=True)


if __name__ == "__main__":
    main()
