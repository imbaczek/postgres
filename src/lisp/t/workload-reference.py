"""Pair the single-session workload-memory diagnostics with C outside Suite v1."""

import argparse
import contextlib
import io
import json
import os
from pathlib import Path
import runpy
import shutil
from statistics import median

from performance_report import read_batches, summarize

HERE = Path(__file__).resolve().parent
memory = runpy.run_path(str(HERE / "workload-memory.py"))
view = runpy.run_path(str(HERE / "view-performance.py"))
support = view["support"]


def cases():
    """Read counts and modes from the frozen manifest. Measure duplicate cases once."""
    suite = runpy.run_path(str(HERE / "performance-suite.py"))["manifest"]()
    parser = memory["argument_parser"]()
    seen = set()
    for name, job in suite["jobs"].items():
        command, *args = job["command"]
        if command != "workload-memory":
            continue
        options = parser.parse_args(args)
        if options.statement_statistics:
            continue
        for case in options.case or memory["WORKLOADS"]:
            # The C PID only accounts for work done by our one connection.
            if case in memory["CONCURRENT_READ_WORKLOADS"] or case == "mixed":
                continue
            key = (case, options.rows, options.repeat, options.runs, options.warmup, options.explain_mode)
            if key not in seen:
                seen.add(key)
                yield name, case, options


def configuration(options):
    return dict(rows=options.rows, repeat=options.repeat,
                warmup=options.warmup, explain_mode=options.explain_mode)


def measure(connection, pid, server, sample, name, case, options):
    # Keep the same pre-setup ready baseline as Suite v1. The raw before/after
    # high-water marks also show whether this batch raised the setup peak.
    _, ready = support["rss_status"](pid)
    memory["prepare"](connection, case, options.rows, reference=server is None)

    def exercise(conn, repeat=options.repeat):
        memory["exercise"](server, conn, case, options.rows, repeat, options.explain_mode,
                           reference=server is None)

    if options.warmup:
        exercise(connection, 1)
    # Hold the measurement until the two engines' postconditions agree.
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        support["measure"](connection, pid, server, sample, name, case, exercise, True,
                           capture_gc=True, ready_rss_kib=ready,
                           workload=configuration(options))
    record = json.loads(output.getvalue())
    if case in memory["BTREE_RANGE_WORKLOADS"]:
        query, _ = memory["composite_range_query"](options.rows)
        record["plan"] = memory["explain_text"](connection, "EXPLAIN " + query)
    if case in {"heap_insert", "indexed_insert", "delete", "update", "mixed_serial", "toast"}:
        return record, connection.query("SELECT id,grp,payload FROM items ORDER BY id")
    if case == "sort":
        return record, connection.query("SELECT payload,id FROM items ORDER BY grp DESC,id")
    if case == "aggregate":
        return record, connection.query("SELECT grp,count(*),sum(id) FROM items GROUP BY grp ORDER BY grp")
    return record, None


def pair(binaries, sample, name, case, options):
    with view["c_server"](binaries) as port:
        server = memory["OwnedLisp"]()
        try:
            server.start()
            with contextlib.closing(memory["MeasuredConnection"](port, None)) as c, \
                    contextlib.closing(memory["connect"](server)) as lisp:
                engines = [(c, int(c.query("SELECT pg_backend_pid()")[0][0]), None),
                           (lisp, server.process.pid, server)]
                if sample % 2 == 0:
                    engines.reverse()
                first, second = [measure(*engine, sample, name, case, options) for engine in engines]
                if first[1] != second[1]:
                    raise ValueError(f"{name}/{case} sample {sample} result mismatch")
                for record, _ in (first, second):
                    print(json.dumps(record), flush=True)
        finally:
            server.stop()
            shutil.rmtree(server.root)


def report(path):
    """Reject missing pairs and configuration changes before comparing diagnostics."""
    expected = {name + "." + case: options for name, case, options in cases()}
    runs, = {options.runs for options in expected.values()}
    pairs = read_batches(path, dict(command=["workload-memory"], labels=list(expected), batches=runs))
    phases = {name: summarize(samples, runs) for name, samples in pairs.items()}
    counters = {name: {"allocated_bytes": [], "gc_cpu_ns": []} for name in expected}
    for line in path.read_text().splitlines():
        record = json.loads(line)
        name = record["case"] + "." + record["phase"]
        if record["workload"] != configuration(expected[name]):
            raise ValueError(f"{name} configuration differs from the workload")
        engine = phases[name][record["engine"]]
        before = record["peak_before_kib"]
        if type(before) is not int or not record["ready_rss_kib"] <= before <= record["peak_after_kib"]:
            raise ValueError(f"{name} invalid RSS high-water mark")
        increase = record["peak_after_kib"] - before
        engine["max_batch_hwm_increase_kib"] = max(engine.get("max_batch_hwm_increase_kib", 0), increase)
        if record["phase"] in memory["BTREE_RANGE_WORKLOADS"]:
            engine.setdefault("plans", {})[record["sample"]] = record["plan"]
        if record["engine"] == "lisp":
            for key, samples in counters[name].items():
                value = record[key]
                if type(value) is not int or value < 0:
                    raise ValueError(f"{name} invalid {key}")
                samples.append(value)
    for name, metrics in counters.items():
        for key, samples in metrics.items():
            phases[name]["lisp"][key] = median(samples)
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
    for name, case, options in cases():
        for sample in range(1, options.runs + 1):
            pair(args.postgres_bin, sample, name, case, options)


if __name__ == "__main__":
    main()
