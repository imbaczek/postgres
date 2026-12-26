"""Measure indexed queries before, during and after a confirmed automatic VACUUM.

Use the P03 broad bounded range and the automatic ANALYZE type matrix on fresh
C and Lisp servers. Keep Suite v1 unchanged. Repeat a fixed client query and
validate every result. Count starts for throughput and latency, retaining
overlaps for requests that straddle the whole job. C reports a millisecond
duration and the timestamp of completion. The Lisp probe brackets the same
worker entry on each disposable server. Sample persistent threads with Linux
schedstat. C's transient worker CPU is a lower bound at the last live sample.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import runpy
import threading
import time


HERE = Path(__file__).resolve().parent
analyze = runpy.run_path(str(HERE / "autoanalyze-performance.py"))
reference = analyze["reference"]
ranges = analyze["matrix"]
matrix = ranges["matrix"]
probe = analyze["probe"]
TYPES = analyze["TYPES"]


def install_window(counters, table):
    """Retain the most recent completed job without polling the page loop."""
    counters.control(f"""
      (let ((original (symbol-function 'pg::call-with-autovacuum-status)))
        (defparameter pg::*measured-vacuums* 0)
        (defparameter pg::*measured-window* nil)
        (setf (symbol-function 'pg::call-with-autovacuum-status)
              (lambda (job function)
                (let ((start (pg::postgres-current-timestamp)))
                  (multiple-value-prog1 (funcall original job function)
                    (when (equal (pg::pg-class-name (second job)) "{table}")
                      (sb-thread:with-mutex (pg::*autovacuum-status-lock*)
                        (when (eq (getf pg::*autovacuum-last-job* :outcome) :completed)
                          (incf pg::*measured-vacuums*)
                          (setf pg::*measured-window*
                                (list start (pg::postgres-current-timestamp)))))))))))""")


def activity(db, counters, table):
    """Read completed jobs and the remaining insert/dead tuple estimates."""
    if counters:
        response = counters.control(f"""
          (let ((node (pg::with-catalog-read-lock
                        (pg::pg-class-relfilenode
                          (gethash "{table}" (pg::database-tables
                            (gethash "postgres" (pg::catalog-databases pg::*catalog*))))))))
            (sb-thread:with-mutex (pg::*maintenance-counters-lock*)
              (let ((entry (gethash node pg::*maintenance-counters*)))
                (format t "~&BACKLOG=~d:~d~%"
                        (if entry (pg::maintenance-counters-inserted entry) 0)
                        (if entry (pg::maintenance-counters-dead entry) 0))))
            (sb-thread:with-mutex (pg::*autovacuum-status-lock*)
              (format t "~&JOBS=~d~%" pg::*measured-vacuums*)))""")
        count = int(re.search(r"JOBS=(\d+)", response)[1])
        inserted, dead = map(int, re.search(r"BACKLOG=(\d+):(\d+)", response).groups())
        return count, inserted, dead
    [row] = db.query("SELECT autovacuum_count, n_ins_since_vacuum, n_dead_tup "
                     f"FROM pg_stat_user_tables WHERE relname='{table}'")
    return tuple(map(int, row))


def vacuum_window(db, counters, table, leader, initial):
    """Use C's progress view and the Lisp worker probe for the same first job."""
    if not counters:
        return analyze["automatic_window"](db, None, table, "vacuum", leader, initial)
    deadline = time.monotonic() + 40
    while time.monotonic() < deadline:
        response = counters.control("""
          (sb-thread:with-mutex (pg::*autovacuum-status-lock*)
            (when pg::*measured-window*
              (format t "~&WINDOW=~{~d~^:~}~%" pg::*measured-window*)))""")
        match = re.search(r"WINDOW=(\d+):(\d+)", response)
        if match:
            start, end = ((int(t) + 946684800000000) * 1000 for t in match.groups())
            return start, end, 0, None, None
        time.sleep(.015)
    raise TimeoutError("no completed Lisp VACUUM")


def pace_worker(counters, pages):
    """Model the C vacuum delay point outside page and WAL critical sections."""
    counters.control(f"""
      (let ((original (symbol-function 'pg::check-vacuum-stop)))
        (setf (symbol-function 'pg::check-vacuum-stop)
              (lambda (&optional (visited 0))
                (funcall original visited)
                (when (and (plusp visited) (zerop (mod visited {pages})))
                  (sleep 0.002)))))""")


def workload(db, counters, name, rows):
    """Use one extra insert outside the query predicate to cross the strict threshold."""
    options = (f"WITH (autovacuum_enabled=false, autovacuum_vacuum_insert_threshold={rows}, "
               "autovacuum_vacuum_insert_scale_factor=0, autovacuum_analyze_threshold=2147483647, "
               "autovacuum_analyze_scale_factor=0, autovacuum_vacuum_threshold=0, "
               "autovacuum_vacuum_scale_factor=0)")
    if name == "bounded":
        table = "range_workload"
        matrix["seed"](db, rows, options)
        if counters:
            matrix["install_index_choice"](counters)
            counters.control("(setf pg::*range-benchmark-force-index* t)")
        else:
            db.query("SET enable_seqscan = off")
            db.query("SET max_parallel_workers_per_gather = 0")
        db.query("CREATE INDEX range_workload_ix ON range_workload(tenant, id)")
        query, expected = matrix["workload"](rows, 5000, 10000)
        plan = matrix["explain_text"](db, "EXPLAIN " + query)
        ranges["check_plan"]("bounded", plan, "lisp" if counters else "c")
        trigger = f"INSERT INTO range_workload VALUES (1,{rows})"
    else:
        table = "measured"
        db.query(f"CREATE TABLE measured(id integer, k {TYPES[name][0]}) {options}")
        for first in range(1, rows + 1, 2000):
            analyze["insert_rows"](db, name, first, min(first + 1999, rows))
        db.query("CREATE INDEX measured_id ON measured(id)")
        db.query("ANALYZE measured")
        query, expected = analyze["LOOKUP"], [["1"]]
        analyze["verify_lookup_plan"](db)
        trigger = f"INSERT INTO measured VALUES ({rows + 1}, NULL)"
    probe["flush"](db, counters)
    if counters:
        install_window(counters, table)
    db.query(f"ALTER TABLE {table} RESET (autovacuum_enabled)")
    assert db.query(query) == expected
    assert activity(db, counters, table) == (0, rows, 0), activity(db, counters, table)
    return table, query, expected, trigger


def query_stream(db, stop, ready, query, expected):
    """Validate a full result once and compare the identical frames on each repeat.

    The ordinary test client makes three socket reads per row. Doing that
    for 10,000 rows can hide an entire automatic job in client decoding.
    """
    wire = runpy.run_path(str(HERE / "concurrent-index-ddl.py"))
    frame = wire["frame"]
    request = frame(b"Q", query.encode() + b"\0")
    db.socket.sendall(request)
    frames = wire["utility_frames"](db)
    assert [db.data_row(body) for kind, body in frames if kind == b"D"] == expected
    assert frames[-1] == (b"Z", b"I")
    reply = b"".join(frame(kind, body) for kind, body in frames)
    db.socket.settimeout(10)
    observations = []
    ready.set()
    while not stop.is_set():
        start = time.time_ns()
        db.socket.sendall(request)
        rows = db.read_exact(len(reply))
        elapsed = time.time_ns() - start
        assert rows == reply, "wire result changed"
        observations.append((start, elapsed))
    return observations


def sustained_writes(db, writer, counters, name, rows, seconds):
    """Offer 1000 inserts and 1000 updates a second with an indexed reader active."""
    db.query("ALTER TABLE measured SET (autovacuum_vacuum_insert_threshold=0)")
    count, inserted, dead = activity(db, counters, "measured")
    assert (inserted, dead) == (0, 0)
    stop, ready = threading.Event(), threading.Event()
    batch = 100
    batches = peak_inserts = peak_dead = 0
    with ThreadPoolExecutor(max_workers=1) as pool:
        stream = pool.submit(query_stream, db, stop, ready, analyze["LOOKUP"], [["1"]])
        try:
            if not ready.wait(10):
                stream.result(timeout=1)
            start = time.monotonic()
            while time.monotonic() - start < seconds:
                first = rows + 2 + batches * batch
                analyze["insert_rows"](writer, name, first, first + batch - 1)
                low = 2 + batches * batch % (rows - batch)
                writer.query(f"UPDATE measured SET k=k WHERE id>={low} AND id<{low + batch}")
                assert writer.commands == [f"UPDATE {batch}"], writer.commands
                batches += 1
                probe["flush"](writer, counters)
                jobs, inserted, dead = activity(writer, counters, "measured")
                peak_inserts = max(peak_inserts, inserted)
                peak_dead = max(peak_dead, dead)
                time.sleep(max(0, start + batches * .1 - time.monotonic()))
            end = time.monotonic()
        finally:
            stop.set()
        queries = stream.result()
    assert jobs - count >= 2, "no automatic cleanup completed during the write stream"
    deadline = end + 30
    while True:
        completed, inserted, dead = activity(writer, counters, "measured")
        if not (inserted or dead):
            break
        if time.monotonic() > deadline:
            raise TimeoutError((completed, inserted, dead))
        time.sleep(.1)
    drained = time.monotonic() - end
    total = rows + 1 + batches * batch
    assert db.query("SELECT count(*),sum(id) FROM measured") == [[str(total), str(total * (total + 1) // 2)]]
    return dict(inserts=batch * batches, updates=batch * batches, seconds=end - start,
                rows_per_second_each=batch * batches / (end - start),
                automatic_vacuums=jobs - count, peak_inserts=peak_inserts, peak_dead=peak_dead,
                drain_seconds=drained, final_vacuums=completed - count,
                reader=analyze["latency"](queries, queries[0][0], sum(queries[-1])))


def measure(connections, server, sample, name, args):
    db, observer = connections
    db.socket.settimeout(120)
    baseline = reference["ready_processes"](connections, server)
    counters = ranges["RangeCounters"](server.control_socket) if server else None
    if not server:
        db.query("ALTER SYSTEM SET autovacuum_naptime = '1s'")
        db.query("SELECT pg_reload_conf()")
    rows = args.range_rows if name == "bounded" else args.rows
    table, query, expected, trigger = workload(db, counters, name, rows)
    if counters and args.pace_pages:
        pace_worker(counters, args.pace_pages)

    def observe(connection, leader, initial):
        return vacuum_window(connection, counters, table, leader, initial)

    def read(connection, stop, started):
        return query_stream(connection, stop, started, query, expected)

    result = analyze["measure_automatic"](connections, server, baseline, counters, trigger,
                                          observe, read, 300)
    assert activity(observer, counters, table) == (1, 0, 0), activity(observer, counters, table)
    assert probe["activity"](observer, table)[2] == 0
    assert db.query(query) == expected
    # A full scan can set all-visible bits during heap pruning in C.
    # Check widths after the worker so both scans see the inserted pages.
    if name == "ascii127":
        assert db.query("SELECT min(length(k)),max(length(k)) FROM measured") == [["127", "127"]]
    return dict(result, sample=sample, case=name, phase="autovacuum", rows=rows,
                pace_pages=args.pace_pages if server else None,
                writes=(sustained_writes(db, observer, counters, name, rows, args.seconds)
                        if args.seconds and name != "bounded" else None))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--case", choices=["bounded", *TYPES], action="append")
    parser.add_argument("--rows", type=int, default=200000)
    parser.add_argument("--range-rows", type=int, default=ranges["ROWS"])
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--seconds", type=int, default=0,
                        help="also drive a mixed write stream for this many seconds on typed cases")
    parser.add_argument("--pace-pages", type=int, default=0,
                        help="simulate a 2 ms sleep every N scanned pages on the disposable Lisp server")
    args = parser.parse_args()
    if args.pace_pages < 0:
        parser.error("--pace-pages must be nonnegative")
    if args.seconds and args.seconds < 12:
        parser.error("allow at least 12 seconds for two rounds with a five-second retry delay")
    if not __debug__ or len(os.sched_getaffinity(0)) > 4:
        parser.error("enable assertions and pin to at most four CPUs")
    if min(args.rows, args.range_rows) < 30000 or args.samples < 1:
        parser.error("at least 30000 rows and one sample required")
    for sample in range(1, args.samples + 1):
        for name in args.case or ["bounded", *TYPES]:
            with reference["paired_servers"](args.postgres_bin.resolve(), sample, 2) as engines:
                for engine in engines:
                    print(json.dumps(measure(*engine, sample, name, args)), flush=True)


if __name__ == "__main__":
    main()
