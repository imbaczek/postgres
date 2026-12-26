"""Pair workload-memory diagnostics with C outside Suite v1."""

import argparse
import contextlib
import io
import json
import os
from pathlib import Path
import re
import runpy
import shutil
from statistics import median
import sys

from performance_report import read_batches, summarize

HERE = Path(__file__).resolve().parent
memory = runpy.run_path(str(HERE / "workload-memory.py"))
view = runpy.run_path(str(HERE / "view-performance.py"))
support = view["support"]
CONCURRENT = memory["CONCURRENT_WORKLOADS"]
CLIENT_COUNT = memory["CLIENT_COUNT"]


def cases(concurrent=False):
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
            if concurrent != (case in CONCURRENT):
                continue
            key = (case, options.rows, options.repeat, options.runs, options.warmup, options.explain_mode)
            if key not in seen:
                seen.add(key)
                yield name, case, options


def configuration(options):
    return dict(rows=options.rows, repeat=options.repeat,
                warmup=options.warmup, explain_mode=options.explain_mode)


def measure_record(connection, pid, server, sample, name, case, operation, ready, workload, **kwargs):
    """Capture the shared runner's JSON until both engines pass their result checks."""
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        support["measure"](connection, pid, server, sample, name, case, operation, True,
                           capture_gc=True, ready_rss_kib=ready, workload=workload, **kwargs)
    return json.loads(output.getvalue())


def copy_rows(connection, rows):
    """Repeat the measured text COPY outside timing and retain one payload per row."""
    connection.send(b"Q", b"COPY (SELECT id,grp,payload FROM items) TO STDOUT\0")
    if connection.receive() != (b"H", b"\x00\x00\x03" + b"\x00\x00" * 3):
        raise ValueError("expected text CopyOutResponse for three columns")
    result = []
    for i in range(rows):
        kind, data = connection.receive()
        if kind != b"d" or not data.endswith(b"\n") or data.count(b"\n") != 1:
            raise ValueError(f"expected one CopyData row at offset {i}")
        result.append(data)
    for frame in ((b"c", b""), (b"C", f"COPY {rows}\0".encode()), (b"Z", b"I")):
        if connection.receive() != frame:
            raise ValueError(f"expected COPY completion frame {frame!r}")
    # The query has no ORDER BY. Compare multisets, including duplicates.
    result.sort()
    return result


def ready_processes(connections, server):
    pids = ([server.process.pid] if server else
            [int(conn.query("SELECT pg_backend_pid()")[0][0]) for conn in connections])
    if len(set(pids)) != len(pids):
        raise ValueError("duplicate backend PID")
    ready = [support["rss_status"](pid)[1] for pid in pids]
    return pids, ready


def measure_processes(connections, server, baseline, sample, name, case, operation, workload, **kwargs):
    """Time one operation on all sessions, keeping each C backend's counters."""
    pids, ready = baseline
    snapshots = []

    def sample_resources(pid):
        if len(pids) == 1:
            return support["resources"](pid)
        # All backends stay alive, so their Linux thread IDs are disjoint.
        cpu, peaks, rss = zip(*(support["resources"](worker) for worker in pids))
        if not all(cpu):
            raise RuntimeError("missing backend CPU counters")
        snapshots.append((cpu, peaks))
        return {tid: value for group in cpu for tid, value in group.items()}, sum(peaks), sum(rss)

    record = measure_record(connections[0], pids[0], server, sample, name, case, operation,
                            sum(ready), workload, sample_resources=sample_resources, **kwargs)
    if len(connections) > 1:
        record["clients"] = len(connections)
        if server is None:
            (before, _), (after, peaks) = snapshots
            record["backends"] = [dict(pid=pid, cpu_ns=support["server_cpu_delta_ns"](a, b),
                                       ready_rss_kib=rss, peak_after_kib=peak)
                                  for pid, a, b, rss, peak in zip(pids, before, after, ready, peaks, strict=True)]
    return record


def measure(connections, server, sample, name, case, options):
    # Keep the same pre-setup ready baseline as Suite v1. The raw before/after
    # high-water marks also show whether this batch raised the setup peak.
    connection = connections[0]
    clients = connections if len(connections) > 1 else None
    baseline = ready_processes(connections, server)
    memory["prepare"](connection, case, options.rows, reference=server is None)

    def exercise(conn, repeat=options.repeat):
        memory["exercise"](server, conn, case, options.rows, repeat, options.explain_mode,
                           reference=server is None, clients=clients)

    if options.warmup:
        exercise(connection, 1)
    record = measure_processes(connections, server, baseline, sample, name, case, exercise,
                               configuration(options))
    if case in memory["BTREE_RANGE_WORKLOADS"]:
        query, _ = memory["composite_range_query"](options.rows)
        record["plan"] = memory["explain_text"](connection, "EXPLAIN " + query)
    if case in {"heap_insert", "indexed_insert", "delete", "update", "mixed_serial", "mixed", "toast"}:
        return record, connection.query("SELECT id,grp,payload FROM items ORDER BY id")
    if case == "sort":
        return record, connection.query("SELECT payload,id FROM items ORDER BY grp DESC,id")
    if case == "aggregate":
        return record, connection.query("SELECT grp,count(*),sum(id) FROM items GROUP BY grp ORDER BY grp")
    if case == "copy_out":
        return record, copy_rows(connection, options.rows)
    return record, None


@contextlib.contextmanager
def paired_servers(binaries, sample, count=1):
    """Provide fresh C and Lisp sessions in alternating measurement order."""
    with view["c_server"](binaries) as port:
        server = memory["OwnedLisp"]()
        try:
            try:
                server.start()
            except Exception:
                # The fixture directory goes away even on startup failure.
                # Keep diagnostics off the JSONL measurement stream.
                with contextlib.suppress(OSError, ValueError):
                    with (server.root / "server.log").open("rb") as log:
                        size = log.seek(0, os.SEEK_END)
                        log.seek(max(0, size - 8192))
                        print(log.read(8192).decode(errors="replace"), file=sys.stderr)
                raise
            with contextlib.ExitStack() as stack:
                c = [stack.enter_context(contextlib.closing(memory["MeasuredConnection"](port, None)))
                     for _ in range(count)]
                lisp = [stack.enter_context(contextlib.closing(memory["connect"](server))) for _ in range(count)]
                engines = [(c, None), (lisp, server)]
                if sample % 2 == 0:
                    engines.reverse()
                yield engines
        finally:
            server.stop()
            shutil.rmtree(server.root)


def pair(binaries, sample, name, case, options):
    count = CLIENT_COUNT if case in CONCURRENT else 1
    with paired_servers(binaries, sample, count) as engines:
        first, second = [measure(*engine, sample, name, case, options) for engine in engines]
        if first[1] != second[1]:
            raise ValueError(f"{name}/{case} sample {sample} result mismatch")
        for record, _ in (first, second):
            print(json.dumps(record), flush=True)


def check_clients(record, name):
    if record.get("clients") != CLIENT_COUNT:
        raise ValueError(f"{name} expected four clients")
    if record["engine"] != "c":
        return
    workers = record.get("backends")
    if (not isinstance(workers, list) or len(workers) != CLIENT_COUNT
            or any(not isinstance(w, dict) or type(w.get("pid")) is not int or w["pid"] <= 0 for w in workers)
            or len({w["pid"] for w in workers}) != CLIENT_COUNT):
        raise ValueError(f"{name} expected four distinct backends")
    for key in ("cpu_ns", "ready_rss_kib", "peak_after_kib"):
        values = [w.get(key) for w in workers]
        if any(type(n) is not int or n <= 0 for n in values) or sum(values) != record[key]:
            raise ValueError(f"{name} invalid backend {key}")
    if any(w["peak_after_kib"] < w["ready_rss_kib"] for w in workers):
        raise ValueError(f"{name} invalid backend growth")


def ordered_range_plan(plan, engine, index, table, prefix):
    """Lisp reports the access path. C also exposes direction and index conditions."""
    scan = r"Index (?:Only )?Scan Backward" if engine == "c" else "Index Scan"
    if "Sort" in plan or not re.match(r"Limit\b", plan) or not re.search(
            rf"(?m)^\s*(?:->\s*)?{scan} using {index} on {table}\b", plan):
        return False
    return engine != "c" or any(
        line.strip().startswith("Index Cond:") and re.search(rf"\b{prefix} = ", line)
        and re.search(r"\bid >= ", line) and re.search(r"\bid < ", line)
        for line in plan.splitlines())


def check_composite_plan(case, engine, sample, plan):
    if case == "composite_range":
        valid = ordered_range_plan(plan, engine, "items_range", "items", "grp")
    else:
        valid = ("Sort" in plan and "items_range" not in plan
                 and re.search(r"(?m)^\s*(?:->\s*)?Seq Scan on items\b", plan))
    if not valid:
        raise ValueError(f"unexpected {case} plan for {engine} sample {sample}: {plan}")


def report(path, concurrent=False):
    """Reject missing pairs and configuration changes before comparing diagnostics."""
    entries = list(cases(concurrent))
    expected = {name + "." + case: configuration(options) for name, case, options in entries}
    runs, = {options.runs for _, _, options in entries}
    phases = diagnostic_report(path, expected, runs, memory["BTREE_RANGE_WORKLOADS"], concurrent)
    for name, case, _ in entries:
        if case in memory["BTREE_RANGE_WORKLOADS"]:
            for engine in ("c", "lisp"):
                for sample, plan in phases[name + "." + case][engine]["plans"].items():
                    check_composite_plan(case, engine, sample, plan)
    return phases


def diagnostic_report(path, expected, runs, plan_phases, concurrent=False, *, wal=False):
    """Check configuration, plan evidence and Lisp counters for each fresh server pair."""
    pairs = read_batches(path, dict(command=["workload-memory"], labels=list(expected), batches=runs))
    phases = {name: summarize(samples, runs) for name, samples in pairs.items()}
    counters = {name: {"allocated_bytes": [], "gc_cpu_ns": []} for name in expected}
    wal_bytes = {(name, engine): [] for name in expected for engine in ("c", "lisp")} if wal else {}
    for line in path.read_text().splitlines():
        record = json.loads(line)
        name = record["case"] + "." + record["phase"]
        if concurrent:
            check_clients(record, name)
        if record["workload"] != expected[name]:
            raise ValueError(f"{name} configuration differs from the workload")
        engine = phases[name][record["engine"]]
        if wal:
            size = record.get("wal_insert_bytes")
            if type(size) is not int or size <= 0:
                raise ValueError(f"{name} invalid wal_insert_bytes")
            wal_bytes[name, record["engine"]].append(size)
        before = record["peak_before_kib"]
        if type(before) is not int or not record["ready_rss_kib"] <= before <= record["peak_after_kib"]:
            raise ValueError(f"{name} invalid RSS high-water mark")
        increase = record["peak_after_kib"] - before
        engine["max_batch_hwm_increase_kib"] = max(engine.get("max_batch_hwm_increase_kib", 0), increase)
        if record["phase"] in plan_phases:
            if not isinstance(record.get("plan"), str) or not record["plan"].strip():
                raise ValueError(f"{name} missing plan")
            engine.setdefault("plans", {})[record["sample"]] = record["plan"]
        if record["engine"] == "lisp":
            for key, samples in counters[name].items():
                value = record[key]
                if type(value) is not int or value < 0:
                    raise ValueError(f"{name} invalid {key}")
                samples.append(value)
    for (name, engine), samples in wal_bytes.items():
        phases[name][engine]["wal_insert_bytes"] = median(samples)
    for name, metrics in counters.items():
        if concurrent:
            # C backends can share pages and reach their peaks at different times.
            # Keep their measurements but never score the sum as a process peak.
            del phases[name]["rss"]
            phases[name]["c"]["rss_scope"] = "sum of per-backend readings and individual high-water marks"
            phases[name]["cpu"]["scope"] = "C session backends only versus all Lisp server threads"
        for key, samples in metrics.items():
            phases[name]["lisp"][key] = median(samples)
    return phases


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--concurrent", action="store_true", help="measure only four-session workloads")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--postgres-bin", type=Path)
    action.add_argument("--report", type=Path, metavar="JSONL")
    args = parser.parse_args()
    if args.report:
        print(json.dumps(report(args.report, args.concurrent), indent=2))
        return
    if len(os.sched_getaffinity(0)) != 1 or not __debug__:
        parser.error("pin to one CPU and enable Python assertions")
    for name, case, options in cases(args.concurrent):
        for sample in range(1, options.runs + 1):
            pair(args.postgres_bin, sample, name, case, options)


if __name__ == "__main__":
    main()
