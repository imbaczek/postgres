"""Measure P08 primary-key loading separately from Suite v1 point reads."""

import argparse
import json
import os
from pathlib import Path
import random
import re
import runpy
from statistics import median
from types import SimpleNamespace

HERE = Path(__file__).resolve().parent
reference = runpy.run_path(str(HERE / "workload-reference.py"))
point = runpy.run_path(str(HERE / "varchar-point-read.py"))
RUNS = 3


def cases():
    """Keep the original shuffled batches and insertion-order controls."""
    for key, rows, batch in (("int4", 260000, 1536), ("int8", 200000, 1408),
                             ("uuid", 150000, 1024), ("varchar(127)", 100000, 768),
                             ("text", 100000, 500)):
        for shuffled in (True, False):
            if not shuffled and key == "text":
                continue
            name = "P08." + ("shuffled." if shuffled else "ordered.") + key
            yield name, dict(key_type=key, rows=rows, batch=batch, seed=4404 if shuffled else None,
                             multibyte=not shuffled and key == "varchar(127)",
                             min_length=127 if key == "text" else 60, max_length=127)


def collect(connection, server, sample, name, options, keys):
    connection.query("SET work_mem = '64kB'")
    if server is None:
        connection.query("SET max_parallel_workers_per_gather = 0")
        connection.query("SET jit = off")
    pid = server.process.pid if server else int(connection.query("SELECT pg_backend_pid()")[0][0])
    _, ready = reference["support"]["rss_status"](pid)
    record = reference["measure_record"](
        connection, pid, server, sample, name, "setup",
        lambda conn: point["seed"](conn, options, keys=keys, batch=options.batch),
        ready, vars(options), capture_wal=True, capture_io=True)
    # Keep constraint errors, prepared probes and plan checks outside the setup window.
    point["verify_constraints"](connection, keys[0], options.key_type)
    record["plan"] = reference["memory"]["explain_text"](
        connection, "EXPLAIN " + point["SELECT"] + f"'{keys[0]}'")
    point["prepare"](connection, options.key_type)
    probes = [(point["operation"](keys[i], True), [[str(i)]])
              for i in (0, options.batch - 1, options.batch, options.rows // 2, options.rows - 1)]
    probes.append((point["operation"](point["key_for"](options.rows, options), True), []))
    point["verify_reads"](connection, probes, check_completion=True)
    point["verify_prepared_index"](connection, server, keys[0])
    return record


def report(path):
    expected = {name + ".setup": config for name, config in cases()}
    phases = reference["diagnostic_report"](path, expected, RUNS, {"setup"}, wal=True)
    writes = {}
    for line in path.read_text().splitlines():
        row = json.loads(line)
        name = row["case"] + ".setup"
        if not re.search(r"^\s*(?:->\s*)?Index Scan using idempotency_keys_pkey on idempotency_keys\b",
                         row["plan"], re.MULTILINE):
            raise ValueError(f"{name} missing primary-key scan")
        size = row["process_io"]["wchar"]
        if type(size) is not int or size <= 0:
            raise ValueError(f"{name} invalid process write count")
        writes.setdefault((name, row["engine"]), []).append(size)
    for (name, engine), values in writes.items():
        phases[name][engine]["wchar"] = median(values)
    return phases


def setup_keys(options):
    keys = [point["key_for"](i, options) for i in range(options.rows)]
    if options.seed is None:
        keys.sort(key=int if options.key_type in ("int4", "int8") else str)
    else:
        random.Random(options.seed).shuffle(keys)
    return keys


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
    for name, config in cases():
        options = SimpleNamespace(**config)
        keys = setup_keys(options)
        for sample in range(1, RUNS + 1):
            with reference["paired_servers"](args.postgres_bin, sample) as engines:
                pair = [collect(connections[0], server, sample, name, options, keys)
                        for connections, server in engines]
            for record in pair:
                print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
