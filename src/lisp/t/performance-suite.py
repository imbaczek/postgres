"""Frozen P01–P11 qualification (v1). Run serially on one pinned CPU."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
FK = {
    "primary": "int2 int4 int8 uuid varchar127",
    "width": "oid float4 float8 time timetz timestamp timestamptz interval numeric18",
    "work": "bool_reuse varchar_prefix_reverse interval_mixed_reverse date_reverse composite_reverse",
    "holdout": "composite_nullable varchar_alternating_lengths timestamp_fractional",
}
JOINS = """int4_scan mixed_scan int4_projection int4_residual text_join wide_left
typed_skew typed_sparse nested_cross lateral_index parameterized_index int4_right
int4_full int8_rows int8_residual""".split()
KEYS = "int4 int8 float4 float8 date time timestamp timestamptz interval".split()
STORAGE = {
    "P07.catalog": "implicit explicit autocommit rollback constraints",
    "P08.containment": "int4 int8 int2_nullable",
    "P09.rewrite": "int4_int8 text_int4 shuffled_int4_int8",
}


def paired():
    """Yield job name, command, expected case/phase labels, batches, invocations."""
    for group, cases in STORAGE.items():
        for case in cases.split():
            yield (f"{group}.{case}", ["storage-performance", "--postgres-bin", "BIN",
                                       "--case", case, "--samples", "3"],
                   [case + "." + group.split(".")[1]], 3, 1)
    for suite, cases in FK.items():
        for case in cases.split():
            yield (f"P10.{suite}.{case}", ["foreign-key-performance", "--postgres-bin", "BIN",
                                          "--suite", suite, "--case", case, "--samples", "1",
                                          "--skip-allocation"],
                   [case + "." + phase for phase in ("plain", "insert", "cascade")], 1, 3)
    for suite in ("primary", "ordered", "shuffled"):
        phases = ("direct", "view", "nested") if suite == "primary" else ("bounded", "join")
        for key in ("int4", "int8", "uuid", "varchar127"):
            yield (f"P11.{suite}.{key}", ["view-performance", "--postgres-bin", "BIN",
                                         "--suite", "primary" if suite == "primary" else "holdout",
                                         "--case", key, "--rows", "12000", "--samples", "31",
                                         "--skip-allocation"] + (["--shuffled"] if suite == "shuffled" else []),
                   [key + "." + phase for phase in phases], 31, 1)
    for name, options in point_reads():
        yield ("P08.point." + name, ["varchar-point-read", "--reference-bin", "BIN",
                                    "--rows", "50000", "--reads", "3000", "--samples", "3",
                                    "--skip-allocation", *options], ["hit", "miss"], 3, 1)
    for case in JOINS:
        yield ("P05.join." + case, ["performance-suite", "--join", case, "--postgres-bin", "BIN"],
               [case + ".query"], 3, 1)
    for key in KEYS:
        yield ("P05.spill." + key, ["hash-join-fixed-width", "--reference-bin", "BIN",
                                   "--rows", "1000000", "--c-samples", "3", "--lisp-samples", "3",
                                   "--skip-allocation", key], [key + ".spill"], 3, 1)


def point_reads():
    for key in ("int4", "int8", "uuid", "text", "varchar(127)"):
        for mode, flags in (("prepared", []), ("simple", ["--no-prepared"]),
                            ("pipeline32", ["--pipeline-depth", "32"])):
            yield key + "." + mode, ["--key-type", key, *flags]
    yield "short", ["--max-length", "60"]
    yield "full", ["--min-length", "127"]
    yield "text127", ["--key-type", "text", "--min-length", "127"]
    yield "utf8", ["--multibyte"]


def diagnostics():
    # Keep allocation, instrumented plans and Lisp-only checks outside paired ratios.
    yield "P01.statistics", ["statement-statistics"]
    memory = ["workload-memory", "--rows", "2048", "--repeat", "3", "--runs", "3"]
    yield "P01.memory", memory
    for mode in ("off", "on"):
        flags = ["--statement-statistics"] if mode == "on" else []
        yield "P01.tracking." + mode, memory + flags + cases("point_reads scan sort mixed mixed_serial")
        yield "P01.concurrent." + mode, memory + flags + cases("concurrent_point_reads concurrent_scan")
    for mode in ("plain", "rows", "counters", "timing"):
        flags = [] if mode == "plain" else ["--explain-mode", mode]
        yield "P02." + mode, ["workload-memory", "--rows", "2048", "--repeat", "12", "--runs", "3",
                              "--warmup", *flags, *cases("point_reads scan sort join")]
    yield "P03.composite", ["workload-memory", "--rows", "16384", "--repeat", "100", "--runs", "3",
                            "--warmup", *cases("composite_range composite_range_seq")]
    yield "P03.range", ["btree-range-memory", "--rows", "1000000"]
    yield "P03.writer", ["btree-range-memory", "--rows", "1000000", "--writer-only"]
    yield "P04.expression", ["expression-index-memory"]
    yield "P04.external", ["expression-index-memory", "--external"]
    yield "P04.concurrent", ["concurrent-index-memory"]
    yield "P05.probe", ["hash-join-memory", "--probe-rows", "1000000"]
    yield "P05.build", ["hash-join-memory", "--probe-rows", "1000000",
                        "--build-rows", "1000000", "--work-mem", "4MB"]
    yield "P05.wide", ["hash-join-memory", "--distribution", "skew", "--payload", "external"]
    yield "P05.single", ["hash-join-memory", "--distribution", "single"]
    yield "P05.loops", ["hash-join-memory", "--build-rows", "256", "--compare-loops"]
    # C cannot execute a FULL JOIN with only an inequality.
    yield "P05.allocations", ["hash-join-holdout", *JOINS, "nested_full"]
    yield "P06.reference", ["planner-statistics", "--reference-bin", "BIN"]
    for key in ("integer", "float", "numeric"):
        yield "P06.analyze." + key, ["planner-statistics", "--analyze-memory", "--sample-kind", key]
    for mode in ("range-planning", "join-planning", "execution"):
        yield "P06." + mode, ["planner-statistics", "--" + mode + "-memory"]


def cases(names):
    return [arg for name in names.split() for arg in ("--case", name)]


def join_pair(case, binaries):
    fixture = runpy.run_path(str(HERE / "hash-join-fixed-width.py"))
    holdout = runpy.run_path(str(HERE / "hash-join-holdout.py"))
    support = runpy.run_path(str(HERE / "foreign-key-performance.py"))
    with fixture["REFERENCE"](binaries) as c, fixture["lisp_connection"]() as (server, lisp):
        c.query("SET max_parallel_workers_per_gather = 0")
        c.query("SET jit = off")
        runs = []
        for conn, owner in ((c, None), (lisp, server)):
            pid = owner.process.pid if owner else int(conn.query("SELECT pg_backend_pid()")[0][0])
            _, ready = support["rss_status"](pid)
            sql, result, repeats = holdout["prepare"](conn, case)
            conn.query("SET work_mem = '64kB'")
            run = holdout["checked_runner"](conn, case, sql, result)
            run(1)
            plan = conn.query("EXPLAIN " + sql)
            runs.append((conn, pid, owner, ready, run, repeats, plan))
        for sample in range(3):
            for conn, pid, owner, ready, run, repeats, plan in (runs if sample % 2 == 0 else reversed(runs)):
                support["measure"](conn, pid, owner, sample, case, "query",
                                   lambda _: run(repeats), False, ready_rss_kib=ready,
                                   workload={"repeats": repeats, "plan": plan})


def manifest():
    jobs = {}
    for name, cmd, labels, batches, invocations in paired():
        for i in range(invocations):
            jobs[f"{name}.{i}"] = dict(command=cmd, labels=labels, batches=batches)
    for name, cmd in diagnostics():
        jobs[name] = dict(command=cmd, labels=[], batches=0)
    suite = dict(version=1, jobs=jobs)
    encoded = (json.dumps(suite, indent=2) + "\n").encode()
    if hashlib.sha256(encoded).hexdigest() != "d277b04b6352704da9b23b09b004d0fd44023a88eaea7978dc969fc2c8ab4a83":
        raise ValueError("v1 is frozen. Version suite changes and establish a new baseline.")
    return suite


def execute(directory, binaries):
    if len(os.sched_getaffinity(0)) != 1 or not __debug__:
        raise SystemExit("Pin the suite to one CPU and enable Python assertions")
    directory.mkdir(parents=True, exist_ok=False)
    suite = manifest()
    (directory / "manifest.json").write_text(json.dumps(suite, indent=2) + "\n")
    for name, job in suite["jobs"].items():
        tool, *args = job["command"]
        cmd = [sys.executable, str(HERE / (tool + ".py")), *[str(binaries) if a == "BIN" else a for a in args]]
        start = time.monotonic()
        print(name, flush=True)
        with (directory / (name + ".jsonl")).open("w") as out, (directory / (name + ".err")).open("w") as err:
            status = subprocess.run(cmd, stdout=out, stderr=err).returncode
        with (directory / "status.jsonl").open("a") as log:
            print(json.dumps(dict(name=name, status=status, seconds=time.monotonic() - start)), file=log)
    from performance_report import report
    report(directory, suite)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    choice = parser.add_mutually_exclusive_group(required=True)
    choice.add_argument("--output", type=Path)
    choice.add_argument("--join", choices=JOINS)
    options = parser.parse_args()
    if options.join:
        join_pair(options.join, options.postgres_bin.resolve())
    else:
        execute(options.output, options.postgres_bin.resolve())
