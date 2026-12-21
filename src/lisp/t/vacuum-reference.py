"""Pair the four supplemental P03 cleanup groups with C outside Suite v1."""

import argparse
import json
import os
from pathlib import Path
import runpy
from statistics import median

HERE = Path(__file__).resolve().parent
driver = runpy.run_path(str(HERE / "range-reference.py"))
reference = driver["reference"]
populate = runpy.run_path(str(HERE / "vacuum-performance.py"))["populate"]

# Fresh server pairs, repetitions per case within a pair, rows per table.
GROUPS = {
    "bulk": (3, 6, {"int4_index": 100000, "int8_index": 100000, "ascii127_heap": 50000}),
    "holdout": (1, 6, {"int4_index_shuffled": 40000, "int8_index_shuffled": 40000, "ascii127_index": 20000}),
    "single": (1, 12, {"int4_index": 5000}),
    "adjacent": (1, 6, {"int8_index_shuffled": 5000, "ascii127_heap": 5000}),
}
SCAN = "SELECT count(*),sum(id) FROM vacuum_probe"


def phases(group):
    if group == "adjacent":
        yield "scan", SCAN
        yield "analyze", "ANALYZE vacuum_probe"
    yield "loaded", "VACUUM vacuum_probe"
    if group != "adjacent":
        yield "repeat", "VACUUM vacuum_probe"
    yield "deleted", "VACUUM vacuum_probe"
    yield "freeze", "VACUUM (FREEZE) vacuum_probe"


def workload(group, rows, deletion_cost=False):
    config = dict(group=group, rows=rows, single_row=group in ("single", "adjacent"),
                  delete_stride=10, count_after_each_phase=True, repeat_scan=group == "adjacent")
    if deletion_cost:
        config["deletion_cost"] = True
    return config


def session(connections, server):
    conn = connections[0]
    pid = server.process.pid if server else int(conn.query("SELECT pg_backend_pid()")[0][0])
    ready = reference["support"]["rss_status"](pid)[1]
    counters = driver["RangeCounters"](server.control_socket) if server else None
    return conn, pid, counters, ready


def measure(engine, group, case, rows, sample, *, deletion_cost=False):
    conn, pid, counters, ready = engine
    config = workload(group, rows, deletion_cost)
    populate(conn, case, rows, single_row=config["single_row"])
    expected = rows
    stride = config["delete_stride"]

    def scan(connection):
        if connection.query(SCAN) != [[str(rows), str(rows * (rows + 1) // 2)]]:
            raise ValueError(f"{case} aggregate mismatch")

    for phase, sql in phases(group):
        if phase == "deleted":
            delete = f"DELETE FROM vacuum_probe WHERE id % {stride} = 0"
            if deletion_cost:
                yield reference["measure_record"](conn, pid, counters, sample, case, "delete",
                                                  delete, ready, config, capture_io=True, capture_wal=True)
            else:
                conn.query(delete)
            expected -= rows // stride
        record = reference["measure_record"](conn, pid, counters, sample, case, phase,
                                             scan if phase == "scan" else sql, ready, config, capture_io=True,
                                             capture_wal=deletion_cost and phase == "deleted")
        # Preserve the interphase reads from the original four comparisons.
        if phase == "scan":
            scan(conn)
        if conn.query("SELECT count(*) FROM vacuum_probe") != [[str(expected)]]:
            raise ValueError(f"{case} wrong row count after {phase}")
        if not deletion_cost or phase == "deleted":
            yield record
    [[pages, frozen]] = conn.query("SELECT relpages, relallfrozen FROM pg_catalog.pg_class "
                                  "WHERE oid = 'vacuum_probe'::regclass")
    if int(pages) <= 0 or pages != frozen:
        raise ValueError(f"{case} incomplete FREEZE ({frozen}/{pages} pages)")
    conn.query("DROP TABLE vacuum_probe")


def run(binaries, group, *, deletion_cost=False):
    blocks, repeats, cases = GROUPS[group]
    for block in range(blocks):
        with reference["paired_servers"](binaries, block + 1) as servers:
            engines = [session(*server) for server in servers]
            for case, rows in cases.items():
                for i in range(repeats):
                    sample = block * repeats + i + 1
                    records = [record for engine in engines
                               for record in measure(engine, group, case, rows, sample, deletion_cost=deletion_cost)]
                    for record in records:
                        print(json.dumps(record), flush=True)
                    engines.reverse()


def report(path, group, *, deletion_cost=False):
    blocks, repeats, cases = GROUPS[group]
    labels = ("delete", "deleted") if deletion_cost else [phase for phase, _ in phases(group)]
    expected = {case + "." + phase: workload(group, rows, deletion_cost)
                for case, rows in cases.items() for phase in labels}
    results = reference["diagnostic_report"](path, expected, blocks * repeats, set(), wal=deletion_cost)
    io = {}
    for line in path.read_text().splitlines():
        record = json.loads(line)
        name = record["case"] + "." + record["phase"]
        for key in ("syscr", "syscw", "rchar", "wchar", "read_bytes", "write_bytes"):
            value = record["process_io"][key]
            if type(value) is not int or value < 0:
                raise ValueError(f"{name} invalid {key}")
            io.setdefault((name, record["engine"], key), []).append(value)
    for (name, engine, key), samples in io.items():
        scope = "C session backend" if engine == "c" else "Lisp server process"
        results[name][engine].setdefault("process_io", {"scope": scope, "statistic": "median"})[key] = median(samples)
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--group", required=True, choices=GROUPS)
    parser.add_argument("--deletion-cost", action="store_true",
                        help="report only DELETE and the following VACUUM, with WAL insert byte counts")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--postgres-bin", type=Path)
    action.add_argument("--report", type=Path, metavar="JSONL")
    args = parser.parse_args()
    if args.report:
        print(json.dumps(report(args.report, args.group, deletion_cost=args.deletion_cost), indent=2))
    else:
        if len(os.sched_getaffinity(0)) != 1 or not __debug__:
            parser.error("pin to one CPU and enable Python assertions")
        run(args.postgres_bin.resolve(), args.group, deletion_cost=args.deletion_cost)


if __name__ == "__main__":
    main()
