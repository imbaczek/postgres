"""Pair P06 ANALYZE, planning and execution batches with C outside Suite v1."""

import argparse
import json
import os
from pathlib import Path
import runpy


HERE = Path(__file__).resolve().parent
reference = runpy.run_path(str(HERE / "workload-reference.py"))
planner = runpy.run_path(str(HERE / "planner-statistics.py"))
RUNS = 3
KINDS = ("integer", "float", "numeric")
GROUPS = (*KINDS, "range-planning", "join-planning", "execution")


def configuration(sample_control=False):
    analyze = {"analyze." + kind: dict(repeats=planner["ANALYZE_REPEATS"], rows=planner["ANALYZE_ROWS"])
               for kind in KINDS}
    if sample_control:
        return {key: dict(config, c_statistics_target=1) for key, config in analyze.items()}
    return {
        **analyze,
        "range-planning.explain": dict(repeats=planner["RANGE_REPEATS"], queries=list(planner["RANGE_PLANS"]),
                                       actual=[sum(i % 9 != 0 for i in range(low, high))
                                               for low, high in ((1024, 1048), (101, planner["RANGE_ROWS"]))]),
        "join-planning.explain": dict(repeats=planner["JOIN_REPEATS"], actual=[6800 * planner["JOIN_COPIES"]**2],
                                      queries=[planner["EXPLAIN"] + planner["JOIN_QUERY"]]),
        **{"execution." + case: dict(repeats=n, query=q, expected=count)
           for case, q, count, n in planner["execution_cases"]()},
    }


def batches(conn, group):
    if group in KINDS:
        yield "analyze", group, None, planner["prepare_analyze"](conn, group)
    elif group == "execution":
        for case, _, nodes, batch in planner["execution_batches"](conn):
            yield group, case, nodes, batch
    else:
        prepare = planner["prepare_range_planning" if group == "range-planning" else "prepare_join_planning"]
        yield group, "explain", None, prepare(conn)


def evidence(conn, name, config, nodes):
    if nodes:
        return nodes
    if name.startswith("analyze."):
        query = "SELECT k FROM measured_analyze WHERE skew = '0'"
        plan = planner["evaluated_plan"](conn, query, config["rows"] * 4 // 5)
        return [plan["Node Type"], plan["Plan Rows"]]
    return [planner["evaluated_plan"](conn, query.removeprefix(planner["EXPLAIN"]), rows)
            for query, rows in zip(config["queries"], config["actual"], strict=True)]


def check_plan(name, plan, config):
    if name.startswith("analyze."):
        # Both engines sample. A majority should match the most common value.
        if plan[0] not in ("Filter", "Seq Scan") or not config["rows"] / 2 < plan[1] < config["rows"]:
            raise ValueError(f"{name} missed 80% skew: {plan}")
    elif name.startswith("execution."):
        expected = "Join" if name.endswith("numeric_join") else "Index"
        if not any(expected in node for node in plan):
            raise ValueError(f"{name} missing {expected}: {plan}")
    elif [root["Actual Rows"] for root in plan] != config["actual"]:
        raise ValueError(f"{name} wrong actual rows")
    elif name.startswith("range-planning."):
        walk = planner["plan_nodes"]
        if (not any(n.get("Index Name") == "measured_range_idx" for n in walk(plan[0]))
                or not any(n["Node Type"] == "Seq Scan" for n in walk(plan[1]))):
            raise ValueError(f"unexpected range plans: {plan}")
    elif "Join" not in plan[0]["Node Type"] or plan[0]["Plan Rows"] <= 0:
        raise ValueError(f"unexpected join plan: {plan}")


def measure(conn, server, group, sample, expected, sample_control):
    pid = server.process.pid if server else int(conn.query("SELECT pg_backend_pid()")[0][0])
    if not server:
        if conn.query("SHOW default_statistics_target") != [["100"]]:
            raise ValueError("expected C default_statistics_target=100")
        if sample_control:
            conn.query("SET default_statistics_target = 1")
        conn.query("SET max_parallel_workers_per_gather = 0")
        conn.query("SET max_parallel_maintenance_workers = 0")
    ready = reference["support"]["rss_status"](pid)[1]
    for case, phase, nodes, batch in batches(conn, group):
        name = case + "." + phase
        config = expected[name]
        batch()
        record = reference["measure_record"](conn, pid, server, sample, case, phase,
                                             lambda _: batch(), ready, config)
        plan = evidence(conn, name, config, nodes)
        check_plan(name, plan, config)
        yield dict(record, plan=json.dumps(plan))


def report(path, sample_control=False):
    expected = configuration(sample_control)
    phases = reference["diagnostic_report"](path, expected, RUNS,
                                            {name.split(".")[1] for name in expected})
    for name, result in phases.items():
        for engine in ("c", "lisp"):
            for plan in result[engine]["plans"].values():
                check_plan(name, json.loads(plan), expected[name])
    return phases


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sample-control", action="store_true",
                        help="only ANALYZE with C statistics target 1 (300 sample rows)")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--postgres-bin", type=Path)
    action.add_argument("--report", type=Path, metavar="JSONL")
    args = parser.parse_args()
    if args.report:
        print(json.dumps(report(args.report, args.sample_control), indent=2))
        return
    if len(os.sched_getaffinity(0)) != 1 or not __debug__:
        parser.error("pin to one CPU and enable Python assertions")
    expected = configuration(args.sample_control)
    for group in KINDS if args.sample_control else GROUPS:
        for sample in range(1, RUNS + 1):
            with reference["paired_servers"](args.postgres_bin, sample) as engines:
                records = [row for conns, server in engines
                           for row in measure(conns[0], server, group, sample, expected, args.sample_control)]
            for record in records:
                print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
