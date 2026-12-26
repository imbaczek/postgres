"""Pair the million-row P03 range matrix with C outside Suite v1."""

import argparse
import json
import os
from pathlib import Path
import runpy
import socket


HERE = Path(__file__).resolve().parent
reference = runpy.run_path(str(HERE / "workload-reference.py"))
matrix = runpy.run_path(str(HERE / "btree-range-memory.py"))
ROWS = 1_000_000
RUNS = 3


class RangeCounters:
    """Use the shared allocation sampler without launching SBCL before each short probe."""

    def __init__(self, path):
        self.path = path if isinstance(path, tuple) else str(path)

    def control(self, expression):
        family = socket.AF_INET if isinstance(self.path, tuple) else socket.AF_UNIX
        with socket.socket(family) as client:
            client.settimeout(15)
            client.connect(self.path)
            client.sendall((expression + "\n(quit)\n").encode())
            reply = b"".join(iter(lambda: client.recv(4096), b"")).decode()
        if ";; error:" in reply or ";; read error:" in reply or not reply.endswith("\nbye\n"):
            raise ValueError(f"incomplete or failed counter request: {reply!r}")
        return reply


def cases(variant):
    for points in matrix["SELECTIVITIES"]:
        for limit in matrix["LIMITS"]:
            yield f"bp{points}_limit{limit}", dict(
                rows=ROWS, variant=variant, selectivity_basis_points=points, limit=limit,
                lisp_counters="unix-socket")


def check_plan(variant, plan, engine):
    """Lisp reports scan shape. The instrumented matrix separately checks candidate TIDs."""
    indexed = "Index Scan using range_workload_ix" in plan or (
        engine == "c" and any(scan in plan for scan in (
            "Bitmap Index Scan on range_workload_ix", "Index Scan Backward using range_workload_ix",
            "Index Only Scan Backward using range_workload_ix")))
    if variant == "sequential":
        valid = "Seq Scan" in plan and "Sort" in plan
    elif variant == "equality":
        valid = indexed and "Sort" in plan
    else:
        valid = reference["ordered_range_plan"](plan, engine, "range_workload_ix", "range_workload", "tenant")
    if not valid:
        raise ValueError(f"unexpected {variant} plan: {plan}")


def measure_matrix(conn, server, sample):
    counters = RangeCounters(server.control_socket) if server else None
    pid = server.process.pid if server else int(conn.query("SELECT pg_backend_pid()")[0][0])
    ready = reference["support"]["rss_status"](pid)[1]
    if server:
        matrix["install_index_choice"](server)
    else:
        # The C sampler accounts for one backend, excluding parallel workers.
        conn.query("SET max_parallel_workers_per_gather = 0")
    matrix["seed"](conn, ROWS)
    for variant, columns in matrix["VARIANTS"]:
        if columns:
            conn.query(f"CREATE INDEX range_workload_ix ON range_workload({columns})")
            if server:
                server.control("(setf pg::*range-benchmark-force-index* t)")
            else:
                conn.query("SET enable_seqscan = off")
        for phase, config in cases(variant):
            query, expected = matrix["workload"](ROWS, config["selectivity_basis_points"], config["limit"])
            plan = matrix["explain_text"](conn, "EXPLAIN " + query)
            check_plan(variant, plan, "lisp" if server else "c")

            def execute(connection):
                if connection.query(query) != expected:
                    raise ValueError(f"wrong ordered rows for {variant} {phase}")

            execute(conn)
            record = reference["measure_record"](conn, pid, counters, sample, "P03.range." + variant,
                                                 phase, execute, ready, config)
            yield dict(record, plan=plan)
        if columns:
            conn.query("DROP INDEX range_workload_ix")


def report(path):
    expected = {"P03.range." + variant + "." + phase: config
                for variant, _ in matrix["VARIANTS"] for phase, config in cases(variant)}
    phases = reference["diagnostic_report"](path, expected, RUNS,
                                            {name.rsplit(".", 1)[1] for name in expected})
    for name, result in phases.items():
        result["lisp"]["counters"] = expected[name]["lisp_counters"]
        for engine in ("c", "lisp"):
            for plan in result[engine]["plans"].values():
                check_plan(expected[name]["variant"], plan, engine)
    return phases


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
    for sample in range(1, RUNS + 1):
        with reference["paired_servers"](args.postgres_bin, sample) as engines:
            records = [row for connections, server in engines
                       for row in measure_matrix(connections[0], server, sample)]
        for record in records:
            print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
