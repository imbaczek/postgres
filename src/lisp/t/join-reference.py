"""Measure P05 hash and loop diagnostics against C outside Suite v1."""

import argparse
import json
import os
from pathlib import Path
import runpy

HERE = Path(__file__).resolve().parent
reference = runpy.run_path(str(HERE / "workload-reference.py"))
joins = runpy.run_path(str(HERE / "hash-join-memory.py"))
RUNS = 3
MATCHES = {"P05.probe": 512, "P05.build": 1000000, "P05.wide": 14069,
           "P05.single": 5120000, "P05.loops": 256}


def cases():
    suite = runpy.run_path(str(HERE / "performance-suite.py"))["manifest"]()
    for name, job in suite["jobs"].items():
        tool, *argv = job["command"]
        if tool == "hash-join-memory":
            yield name, joins["options"](argv)


def configuration(name, args, algorithm, budget):
    return dict(algorithm=algorithm, work_mem=budget, build_rows=args.build_rows,
                probe_rows=args.probe_rows, distribution=args.distribution,
                payload=args.payload, matches=MATCHES[name])


def c_algorithms(conn, compare_loops):
    # Compare like algorithms, including the two explicit loop controls.
    conn.query("SET enable_mergejoin = off")
    conn.query("SET enable_nestloop = off")
    yield "hash"
    if compare_loops:
        conn.query("SET enable_nestloop = on")
        conn.query("SET enable_hashjoin = off")
        yield "nested"
        joins["create_join_indexes"](conn)
        yield "parameterized"


def check_plan(summary, config, engine):
    algorithm = config["algorithm"]
    target = "Hash Join" if algorithm == "hash" else "Nested Loop"
    node = summary["Plan"]
    while node["Node Type"] != target and len(node.get("Plans", [])) == 1:
        node = node["Plans"][0]
    if (node["Node Type"] != target or node["Actual Rows"] != config["matches"]
            or node["Actual Loops"] != 1 or len(node.get("Plans", [])) != 2):
        raise ValueError(f"unexpected {algorithm} plan or match count: {node}")
    outer, inner = node["Plans"]
    if algorithm == "parameterized":
        # Lisp omits Index Cond. Require one indexed lookup per unique build key.
        if (outer["Relation Name"] != "hash_build" or outer["Actual Rows"] != config["build_rows"]
                or inner["Node Type"] not in ("Index Scan", "Index Only Scan")
                or inner["Index Name"] != "hash_probe_key" or inner["Actual Rows"] != 1
                or inner["Actual Loops"] != config["build_rows"]
                or (engine == "c" and inner.get("Index Cond") != "(k = b.k)")):
            raise ValueError(f"unexpected parameterized lookup: {node}")
    elif algorithm == "nested":
        if inner["Node Type"] == "Materialize":
            inner, = inner["Plans"]
        if inner["Node Type"] != "Seq Scan":
            raise ValueError(f"unexpected nested inner path: {inner}")


def measure(conn, server, sample, name, args):
    pid = server.process.pid if server else int(conn.query("SELECT pg_backend_pid()")[0][0])
    ready = reference["support"]["rss_status"](pid)[1]
    conn.socket.settimeout(600)
    if not server:
        conn.query("SET max_parallel_workers_per_gather = 0")
        conn.query("SET max_parallel_maintenance_workers = 0")
    query, expected, payload_bytes = joins["prepare_join"](conn, args)
    assert int(expected[0]) == MATCHES[name]
    if server and payload_bytes:
        joins["verify_external_payload"](server, payload_bytes)

    def run(connection):
        rows = connection.query(query)
        assert rows == [expected], (rows, expected)

    paths = (joins["algorithms"](server, conn, args.compare_loops) if server
             else c_algorithms(conn, args.compare_loops))
    for algorithm in paths:
        for budget in args.work_mem:
            config = configuration(name, args, algorithm, budget)
            conn.query(f"SET work_mem = '{budget}'")
            # Warm both engines as in hash-join-memory. RSS growth includes this execution.
            plan = conn.query("EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, FORMAT JSON) " + query)[0][0]
            check_plan(json.loads(plan)[0], config, "lisp" if server else "c")
            record = reference["measure_record"](conn, pid, server, sample, name,
                                                 algorithm + "." + budget, run, ready, config)
            yield dict(record, plan=plan)


def configurations():
    expected = {}
    for name, args in cases():
        for algorithm in (("hash", "nested", "parameterized") if args.compare_loops else ("hash",)):
            for budget in args.work_mem:
                phase = algorithm + "." + budget
                expected[name + "." + phase] = configuration(name, args, algorithm, budget)
    return expected


def report(path):
    expected = configurations()
    phases = {name.split(".", 2)[2] for name in expected}
    results = reference["diagnostic_report"](path, expected, RUNS, phases)
    for name, result in results.items():
        for engine in ("c", "lisp"):
            for plan in result[engine]["plans"].values():
                check_plan(json.loads(plan)[0], expected[name], engine)
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--postgres-bin", type=Path)
    action.add_argument("--report", type=Path, metavar="JSONL")
    args = parser.parse_args()
    if args.report:
        print(json.dumps(report(args.report), indent=2))
        return
    if len(os.sched_getaffinity(0)) != 1 or not __debug__:
        parser.error("pin to one CPU and enable Python assertions")
    for name, options in cases():
        for sample in range(1, RUNS + 1):
            with reference["paired_servers"](args.postgres_bin, sample) as engines:
                records = [row for conns, server in engines
                           for row in measure(conns[0], server, sample, name, options)]
            for record in records:
                print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
