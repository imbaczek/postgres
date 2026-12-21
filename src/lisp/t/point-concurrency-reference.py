"""Reproduce the supplemental P08 four-session prepared reads outside Suite v1."""

import argparse
from contextlib import ExitStack, contextmanager
import json
import multiprocessing
import os
from pathlib import Path
import runpy
from types import SimpleNamespace


HERE = Path(__file__).resolve().parent
point = runpy.run_path(str(HERE / "varchar-point-read.py"))
ranges = runpy.run_path(str(HERE / "range-reference.py"))
reference = ranges["reference"]
TYPES = ("uuid", "int8", "text", "int4", "varchar(127)")
ROUNDS = 5
WORKLOAD = dict(rows=50000, reads=3000, pipeline_depth=32, min_length=60, max_length=127,
                multibyte=False, prepared=True)


def worker(connection, pipe, cpu, batches):
    os.sched_setaffinity(0, {cpu})
    pipe.send("ready")
    while (phase := pipe.recv()) is not None:
        point["verify_reads"](connection, batches[phase], True)
        pipe.send("done")


def wait_for(pipe, expected):
    try:
        if pipe.poll(60) and pipe.recv() == expected:
            return
    except EOFError as exc:
        raise RuntimeError(f"worker exited before reporting {expected}") from exc
    else:
        raise RuntimeError(f"point read worker failed to report {expected}")


@contextmanager
def client(connection, cpu, batches):
    # The worker inherits a prepared socket. Its parent resumes use after join.
    ctx = multiprocessing.get_context("fork")
    parent, child = ctx.Pipe()
    process = ctx.Process(target=worker, args=(connection, child, cpu, batches))
    with parent, child:
        process.start()
        child.close()
        try:
            wait_for(parent, "ready")
            yield parent
            parent.send(None)
            process.join(10)
            if process.exitcode != 0:
                raise RuntimeError(f"point read worker exit code {process.exitcode}")
        finally:
            if process.is_alive():
                process.kill()
            process.join()
            process.close()


def run_type(binaries, workload, typ):
    cpus = workload["client_cpus"]
    args = SimpleNamespace(key_type=typ, **WORKLOAD)
    batches = {phase: list(point["read_batches"](point["make_reads"](args, misses=phase == "miss"),
                                                 args.pipeline_depth)) for phase in ("hit", "miss")}
    key = point["key_for"](0, args)
    records = []
    with reference["paired_servers"](binaries, 1, len(cpus)) as engines:
        with ExitStack() as stack:
            groups = []
            for conns, server in engines:
                baseline = reference["ready_processes"](conns, server)
                for pid in baseline[0]:
                    if sorted(os.sched_getaffinity(pid)) != workload["server_cpus"]:
                        raise RuntimeError(f"unexpected server CPU affinity for {pid}")
                point["seed"](conns[0], args)
                point["verify_constraints"](conns[0], key, typ)
                clients = []
                for conn, cpu in zip(conns, cpus, strict=True):
                    point["prepare"](conn, typ)
                    clients.append(stack.enter_context(client(conn, cpu, batches)))
                counters = ranges["RangeCounters"](server.control_socket) if server else None
                groups.append((conns, counters, baseline, clients))
            for phase in batches:
                for sample in range(ROUNDS + 1):
                    for conns, counters, baseline, clients in (groups if sample % 2 == 0 else reversed(groups)):
                        def exercise(_, pipes=clients, command=phase):
                            for pipe in pipes:
                                pipe.send(command)
                            for pipe in pipes:
                                wait_for(pipe, "done")

                        if sample == 0:
                            exercise(None)
                            continue
                        records.append(reference["measure_processes"](
                            conns, counters, baseline, sample, typ, phase, exercise, workload))
        for conns, server in engines:
            for conn in conns:
                point["verify_prepared_index"](conn, server, key)
    for record in records:
        print(json.dumps(record), flush=True)


def report(path, workload):
    expected = {f"{typ}.{phase}": workload for typ in TYPES for phase in ("hit", "miss")}
    phases = reference["diagnostic_report"](path, expected, ROUNDS, (), concurrent=True)
    records = {}
    for line in path.read_text().splitlines():
        r = json.loads(line)
        # Compare the largest individual C peak and largest individual growth.
        # The two maxima may come from different backends.
        processes = r["backends"] if r["engine"] == "c" else [r]
        records[r["engine"], r["case"], r["phase"], r["sample"]] = dict(
            cpu_ms=r["cpu_ns"] / 1e6, wall_ms=r["wall_ns"] / 1e6,
            ready_kib=max(w["ready_rss_kib"] for w in processes),
            peak_kib=max(w["peak_after_kib"] for w in processes),
            growth_kib=max(w["peak_after_kib"] - w["ready_rss_kib"] for w in processes))
    pairs = [(value, records[("lisp", *key)]) for (engine, *key), value in records.items() if engine == "c"]
    totals = reference["summarize"](pairs, len(expected) * ROUNDS)
    for i, engine in enumerate(("c", "lisp")):
        totals[engine]["max_growth_kib"] = max(pair[i]["growth_kib"] for pair in pairs)
    return dict(workload=workload, phases=phases, totals=totals)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--postgres-bin", type=Path)
    parser.add_argument("--server-cpus", nargs=4, type=int, default=[6, 8, 10, 12])
    parser.add_argument("--client-cpus", nargs=4, type=int, default=[14, 16, 18, 4])
    action.add_argument("--report", type=Path)
    options = parser.parse_args()
    if len(set(options.server_cpus + options.client_cpus)) != 8:
        parser.error("use four distinct server CPUs and four separate client CPUs")
    config = dict(WORKLOAD, server_cpus=sorted(options.server_cpus), client_cpus=options.client_cpus)
    if options.report:
        print(json.dumps(report(options.report, config), indent=2))
    elif not __debug__:
        parser.error("measurement requires enabled assertions")
    else:
        os.sched_setaffinity(0, options.server_cpus)
        for key_type in TYPES:
            run_type(options.postgres_bin, config, key_type)
