"""Pair statistics refresh with C PostgreSQL outside Suite v1.

Time the common ANALYZE path explicitly to exclude worker polling. Each case
has fresh servers and a pre-setup ready RSS reading, so setup growth and the
extra peak while sampling can be distinguished. The optional sample control
matches the 300-row reservoir. C can still sample fewer heap pages.

Worker mode timestamps indexed lookups while one automatic refresh executes.
The first last_autoanalyze and total_autoanalyze_time delimit that job to
millisecond precision. Count starts for throughput and percentiles, and also
report queries that straddle a boundary so a blocked lookup cannot disappear
from a short window. Linux schedstat counts persistent threads plus the
last observed CPU of the short-lived C worker, a lower bound. The cluster
total includes the observer backend. Worker-mode RSS sums high-water marks
of the same persistent processes measured at ready. Show the transient C
worker separately because it shares pages with those processes. A separate
write stream then checks that repeated automatic jobs drain the backlog.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from decimal import Decimal
import json
import math
import os
from pathlib import Path
import re
import runpy
import threading
import time


HERE = Path(__file__).resolve().parent
probe = runpy.run_path(str(HERE / "autoanalyze.py"))
matrix = runpy.run_path(str(HERE / "range-reference.py"))
reference = matrix["reference"]
support = reference["support"]

TYPES = {
    "int4": ("integer", "i % 997"),
    "int8": ("bigint", "10000000000 + (i % 997)"),
    "uuid": ("uuid", "('01234567-89ab-cdef-0123-' || (100000000000 + (i % 997))::text)::uuid"),
    "ascii127": ("varchar(127)", "'" + "p" * 119 + "' || (10000000 + (i % 997))::text"),
    # Independent distributions, including NULLs and skew.
    "int2": ("smallint", "CASE WHEN i % 4 = 0 THEN NULL ELSE (i % 271)::smallint END"),
    "date": ("date", "date '2024-01-01' + ((i * 137) % 3037)"),
    "float8": ("double precision", "CASE WHEN i % 3 = 0 THEN 0 ELSE i END::float8"),
}
LOOKUP = "SELECT id FROM measured WHERE id=1"


def insert_rows(db, name, first, last):
    expression = TYPES[name][1]
    db.query(f"INSERT INTO measured SELECT i, {expression} FROM generate_series({first},{last}) AS s(i)")


def seed(db, server, name, rows):
    kind = TYPES[name][0]
    db.query(f"CREATE TABLE measured (id integer, k {kind}) WITH (autovacuum_enabled=false, "
             "autovacuum_vacuum_insert_threshold=-1, autovacuum_analyze_threshold=0, "
             "autovacuum_analyze_scale_factor=0)")
    for start in range(1, rows + 1, 2000):
        insert_rows(db, name, start, min(start + 1999, rows))
    probe["flush"](db, server)
    assert probe["activity"](db, "measured") == (rows, 0, 0)
    if name == "ascii127":
        assert db.query("SELECT min(length(k)), max(length(k)) FROM measured") == [["127", "127"]]


def manual_workload(args):
    return dict(rows=args.rows, repeat=args.repeat, sample_control=args.sample_control)


def measure_manual(connections, server, sample, name, args):
    db = connections[0]
    [pid], [ready] = reference["ready_processes"](connections, server)
    counters = matrix["RangeCounters"](server.control_socket) if server else None
    seed(db, server, name, args.rows)
    if not server:
        assert db.query("SHOW default_statistics_target") == [["100"]]
        if args.sample_control:
            db.query("SET default_statistics_target = 1")

    def analyze(connection):
        for _ in range(args.repeat):
            connection.query("ANALYZE measured")

    result = reference["measure_record"](
        db, pid, counters, sample, name, "analyze", analyze, ready, manual_workload(args))
    probe["flush"](db, server)
    assert probe["activity"](db, "measured") == (0, args.repeat, 0)
    estimate = probe["estimate"](db, "measured")
    assert abs(estimate - args.rows) <= args.rows * 0.02, estimate
    return result


def lookup_stream(db, stop, started):
    observations = []
    started.set()
    while not stop.is_set():
        start = time.time_ns()
        assert db.query(LOOKUP) == [["1"]]
        observations.append((start, time.time_ns() - start))
    return observations


def latency(observations, start, end):
    times = sorted(elapsed for when, elapsed in observations if start <= when < end)
    overlap = [(elapsed, min(when + elapsed, end) - max(when, start))
               for when, elapsed in observations if when < end and start < when + elapsed]
    if end <= start or not overlap or any(duration <= 0 for _, duration in overlap):
        raise ValueError(f"no valid foreground overlap for {start}..{end}")
    return dict(queries=len(times), qps=len(times) * 1e9 / (end - start),
                overlapping=len(overlap), overlap_ns=sum(duration for _, duration in overlap),
                max_overlapping_query_ns=max(elapsed for elapsed, _ in overlap),
                **{f"p{q}_ns": times[math.ceil(q / 100 * len(times)) - 1] if times else None
                   for q in (50, 95, 99)})


def verify_lookup_plan(db):
    planner = probe["planner"]
    plan = planner["evaluated_plan"](db, LOOKUP, 1)
    assert any(node.get("Index Name") == "measured_id" for node in planner["plan_nodes"](plan)), plan


def thread_ids(db, server):
    [[pid]] = db.query("SELECT pg_backend_pid()")
    if server:
        output = matrix["RangeCounters"](server.control_socket).control(f"""
          (format t "~&THREADS=~d:~d~%"
                  (sb-thread:thread-os-tid (pg::backend-thread (pg::lookup-backend {pid})))
                  (sb-thread:thread-os-tid (pg::maintenance-scheduler-thread pg::*maintenance-scheduler*)))""")
        foreground, worker = re.search(r"THREADS=(\d+):(\d+)", output).groups()
        return server.process.pid, foreground, worker
    leader = int(re.search(r"^PPid:\s+(\d+)", Path(f"/proc/{pid}/status").read_text(), re.M)[1])
    return leader, pid, None


def automatic_window(observer, server, table, action, leader, initial):
    """Sample C's transient worker while its progress row is visible.

    Look for new children locally between SQL polls. An existing worker
    can also reach this relation, so keep polling the progress view until
    it identifies the worker. Lisp ANALYZE publishes its own elapsed time.
    """
    deadline = time.monotonic() + 40
    worker = None
    worker_cpu = 0
    worker_peak = None
    children = Path(f"/proc/{leader}/task/{leader}/children")
    next_check = next_progress = 0
    while time.monotonic() < deadline:
        if not server:
            if not worker and (time.monotonic() >= next_progress or
                               any(int(pid) not in initial for pid in children.read_text().split())):
                active = observer.query(f"SELECT pid FROM pg_stat_progress_{action} "
                                        f"WHERE relid='{table}'::regclass")
                if active:
                    worker = Path(f"/proc/{active[0][0]}")
                next_progress = time.monotonic() + 0.004
            if worker:
                try:
                    worker_cpu = int((worker / "schedstat").read_text().split()[0])
                    peak = re.search(r"^VmHWM:\s+(\d+)", (worker / "status").read_text(), re.M)
                    if peak:
                        worker_peak = int(peak[1])
                except (FileNotFoundError, ProcessLookupError):
                    break
        if not worker and time.monotonic() >= next_check:
            [[jobs]] = observer.query(f"SELECT auto{action}_count FROM pg_stat_user_tables "
                                      f"WHERE relname='{table}'")
            if int(jobs):
                break
            next_check = time.monotonic() + (0.01 if server else 0.1)
        time.sleep(0.01 if server else 0.001)
    else:
        raise TimeoutError(f"automatic {action} did not finish")
    assert server or (worker_cpu > 0 and worker_peak), "C worker not sampled"
    [[end, elapsed]] = observer.query(
        f"SELECT extract(epoch FROM last_auto{action}), total_auto{action}_time "
        f"FROM pg_stat_user_tables WHERE relname='{table}'")
    end = int(Decimal(end) * 10**9)
    return end - int(Decimal(elapsed) * 10**6), end, worker_cpu, worker_peak, worker and worker.name


def measure_automatic(connections, server, baseline, counters, trigger, observe, read, window_ms):
    """Bracket one verified maintenance job with a continuous foreground stream."""
    db, observer = connections
    pids, ready = baseline
    window = window_ms * 1_000_000
    margin = window_ms * 1.25 / 1000
    started = threading.Event()
    leader, frontend, worker = thread_ids(db, server)
    pid = leader if server else int(frontend)
    stop = threading.Event()
    snapshot = support["server_process_snapshot"]
    if counters:
        allocated, gc = support["allocation_and_gc_cpu"](counters)
    before = snapshot(leader, False)
    with ThreadPoolExecutor(max_workers=1) as pool:
        stream = pool.submit(read, db, stop, started)
        try:
            if not started.wait(10):
                stream.result(timeout=1)
            time.sleep(margin)
            warm = time.time_ns()
            observer.query(trigger)
            probe["flush"](observer, server)
            start, end, worker_cpu, worker_peak, transient = observe(observer, leader, before)
            time.sleep(margin)
        finally:
            stop.set()
        observations = stream.result()
    assert warm <= start < end, (warm, start, end)
    after = snapshot(leader, False)
    peak = sum(support["rss_status"](process)[0] for process in pids)
    cpu = support["server_process_delta"](before, after, False)["cluster_cpu_ns"] + worker_cpu
    foreground_cpu = after[pid][0][frontend] - before[pid][0][frontend]
    if server:
        worker_cpu = after[pid][0][worker] - before[pid][0][worker]
        final_allocated, final_gc = support["allocation_and_gc_cpu"](counters)
    assert cpu >= foreground_cpu + worker_cpu and min(worker_cpu, foreground_cpu) > 0
    return dict(engine="lisp" if server else "c", worker_cpu_ns=worker_cpu,
                leader_pid=leader, frontend_tid=int(frontend), worker_tid=int(worker or transient),
                foreground_cpu_ns=foreground_cpu, cluster_cpu_ns=cpu, queries=len(observations),
                elapsed_ns=end - start, ready_rss_kib=sum(ready), peak_after_kib=peak,
                peak_growth_kib=peak - sum(ready), transient_worker_peak_kib=worker_peak,
                allocated_bytes=final_allocated - allocated if server else None,
                gc_cpu_ns=final_gc - gc if server else None,
                before=latency(observations, warm - window, warm),
                during=latency(observations, start, end),
                after=latency(observations, end, end + window))


def sustained_writes(db, server, name, rows, seconds):
    batch = 100
    peak = batches = 0
    start = time.monotonic()
    while time.monotonic() - start < seconds:
        insert_rows(db, name, rows + 1, rows + batch)
        rows += batch
        batches += 1
        probe["flush"](db, server)
        pending, _, count = probe["activity"](db, "measured")
        peak = max(peak, pending)
        time.sleep(max(0, start + batches * 0.05 - time.monotonic()))
    end = time.monotonic()
    assert count > 1, "no automatic refresh completed during inserts"
    probe["wait_for"](lambda: probe["activity"](db, "measured")[0], 0)
    drained = time.monotonic() - end
    assert db.query("SELECT count(*) FROM measured") == [[str(rows)]]
    return dict(rows=batches * batch, seconds=end - start, target_rows_per_second=2000, refreshes=count - 1,
                peak_pending=peak, drain_seconds=drained)


def measure_worker(connections, server, sample, name, args):
    db, observer = connections
    baseline = reference["ready_processes"](connections, server)
    if not server:
        db.query("ALTER SYSTEM SET autovacuum_naptime = '1s'")
        db.query("SELECT pg_reload_conf()")
    seed(db, server, name, args.rows)
    db.query("CREATE INDEX measured_id ON measured(id)")
    # Finish DDL before the timed stream. One committed change to a different
    # key will trigger the refresh without invalidating the lookup descriptor.
    db.query("ANALYZE measured")
    probe["flush"](db, server)
    assert probe["activity"](db, "measured") == (0, 1, 0)
    db.query("ALTER TABLE measured RESET (autovacuum_enabled)")
    verify_lookup_plan(db)
    counters = matrix["RangeCounters"](server.control_socket) if server else None

    def observe(connection, leader, initial):
        return automatic_window(connection, server, "measured", "analyze", leader, initial)

    result = measure_automatic(connections, server, baseline, counters,
                               "UPDATE measured SET k=k WHERE id=2", observe, lookup_stream, 200)
    assert probe["activity"](observer, "measured") == (0, 1, 1)
    assert abs(probe["estimate"](observer, "measured") - args.rows) <= args.rows * 0.02
    verify_lookup_plan(db)
    return dict(result, sample=sample, case=name, phase="autoanalyze", rows=args.rows,
                writes=sustained_writes(db, server, name, args.rows, args.seconds))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--postgres-bin", type=Path)
    action.add_argument("--report", type=Path, metavar="JSONL", help="validate and summarize a manual run")
    parser.add_argument("--case", choices=TYPES, action="append")
    parser.add_argument("--rows", type=int, default=30000)
    parser.add_argument("--repeat", type=int, default=5)
    parser.add_argument("--samples", type=int, default=3)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--worker", action="store_true")
    mode.add_argument("--sample-control", action="store_true",
                      help="set C default_statistics_target to 1 for manual ANALYZE")
    parser.add_argument("--seconds", type=int, default=12, help="worker mode sustained insert duration")
    args = parser.parse_args()
    if min(args.rows, args.repeat, args.samples) < 1:
        parser.error("rows, repeat and samples must be positive")
    if args.report:
        if args.worker:
            parser.error("--report requires the manual ANALYZE CPU and RSS records")
        expected = {name + ".analyze": manual_workload(args) for name in args.case or TYPES}
        print(json.dumps(reference["diagnostic_report"](args.report, expected, args.samples, set()), indent=2))
        return
    if not __debug__ or len(os.sched_getaffinity(0)) > 4:
        parser.error("enable assertions and pin to at most four CPUs")
    if args.worker and (args.seconds < 7 or args.rows < 30000):
        parser.error("worker mode needs a full 30,000-row C sample for timing and at least seven seconds")
    measure = measure_worker if args.worker else measure_manual
    for sample in range(1, args.samples + 1):
        for name in args.case or TYPES:
            with reference["paired_servers"](args.postgres_bin.resolve(), sample, 2 if args.worker else 1) as engines:
                results = [measure(*engine, sample, name, args) for engine in engines]
                for record in results:
                    print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
