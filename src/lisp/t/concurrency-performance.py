"""Compare concurrent page access with C PostgreSQL outside Suite v1.

Every pair starts fresh. Ready RSS precedes setup, so its growth includes
the fixed dataset. Report C session peaks summed, Lisp process peak, and
cluster CPU for persistent workers on both engines. Collect wait and hold
histograms in separate runs to isolate the cost of the clocks. Counters
include WAL and background work while the window is open.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import runpy
import threading
import time

bench = runpy.run_path(str(Path(__file__).with_name("autoanalyze-performance.py")))
from control_client import control_on_error

reference = bench["reference"]
check = reference["memory"]["check"]
TYPES = bench["TYPES"]
SLOTS = 8
DEFAULT_CASES = ("separate", "shared", "heap", "read", "maintenance")
DELETE_CASES = ("delete", "neighbors")


def finish_observation(counters):
    output = counters.control("""
        (let ((data (shiftf pg::*lock-observation* nil)))
          (format t "~&TICKS=~d~%" internal-time-units-per-second)
          (loop for (kind total waits held holds) in (pg::lock-observation-snapshot data)
                do (if waits
                       (format t "~&LOCK=~a ~d ~{~d~^ ~} ~d ~{~d~^ ~}~%"
                               kind total waits held holds)
                       (format t "~&EVENT=~a ~d~%" kind total))))""")
    locks = {}
    for kind, row in re.findall(r"^LOCK=(\S+) (.+)$", output, re.M):
        values = list(map(int, row.split()))
        width = len(values) // 2
        waits, holds = values[1:width], values[width + 1:]
        check(len(waits) == len(holds) and waits and sum(waits) == sum(holds), (kind, values))
        locks[kind.lower()] = dict(wait_ticks=values[0], wait=waits,
                                   hold_ticks=values[width], hold=holds)
    events = {key.lower(): int(n) for key, n in re.findall(r"^EVENT=(\S+) (\d+)$", output, re.M)}
    check("write" in locks and "smgr" in locks and "page-copies" in events, output)
    return dict(ticks_per_second=int(re.search(r"TICKS=(\d+)", output)[1]), locks=locks, events=events)


OWNER_PROBE = """
        (loop for mutex in (list pg::*write-lock* pg::*catalog-lock* pg::*wal-lock* pg::*smgr-lock*)
              for owner = (sb-thread:mutex-owner mutex)
              collect (list (sb-thread:mutex-name mutex) (when owner (sb-thread:thread-name owner))
                            (when owner (sb-thread:thread-os-tid owner))))"""


def note_owners(error, counters, probe=OWNER_PROBE):
    """Sample owners without taking a measured mutex or hiding a failing query."""
    if counters is not None and hasattr(error, "add_note"):
        control_on_error(error, counters, probe)


def table(case, slot):
    return f"work_{slot}" if case in ("separate", "read", "scan") else "work_0"


def seed(db, case, kind, rows):
    sql_type, expression = TYPES[kind]
    key = "" if case in ("heap", "scan") else " PRIMARY KEY"
    tables = sorted({table(case, slot) for slot in range(SLOTS)})
    for slot, name in enumerate(tables):
        key_type = {"int2": "smallint", "int8": "bigint"}.get(kind, "int") if case == "range" else "int"
        db.query(f"CREATE TABLE {name} (id {key_type}{key}, v int, payload {sql_type}) "
                 "WITH (autovacuum_enabled=false)")
        width = rows // len(tables)
        db.query(f"INSERT INTO {name} SELECT i, 0, {expression} FROM "
                 f"generate_series({slot * width + 1},{(slot + 1) * width}) AS s(i)")
        check(db.commands == [f"INSERT 0 {width}"], db.commands)
        if case in DELETE_CASES:
            db.query(f"VACUUM FREEZE {name}")
        db.query(f"ANALYZE {name}")
        if case == "scan":
            # Set tuple visibility hints on both sides before CHECKPOINT.
            # Otherwise a C heap scan can log a full image of every page.
            check(db.query(f"SELECT count(*) FROM {name}") == [[str(width)]], name)
        if key:
            plan = reference["memory"]["explain_text"](db, f"EXPLAIN SELECT id FROM {name} WHERE id=1")
            check("Index" in plan, plan)
    db.query("CHECKPOINT")
    return tables


def range_reader(db, args):
    """Fetch half the heap while rival transactions update versions in that interval.
    Sorting the equivalent heap expression gives a stable oracle across snapshots.
    Keep the reader and writer latency distributions separate.
    """
    width = args.rows // 2
    sql = f"SELECT payload FROM work_0 WHERE id>=1 AND id<={width} ORDER BY id DESC LIMIT {width}"
    plan = reference["memory"]["explain_text"](db, "EXPLAIN " + sql)
    check("Sort" not in plan and plan.startswith("Limit") and "using work_0_pkey" in plan, plan)
    expected = db.query(f"SELECT payload FROM work_0 WHERE id+0>0 AND id+0<={width} ORDER BY id+0 DESC")
    check(len(expected) == width and db.query(sql) == expected, (width, plan))
    # One long read for each eight short transactions per writer.
    return [(sql, [f"SELECT {width}"], expected)] * ((args.transactions + 7) // 8), plan


def writer_base(case, slot, rows):
    return slot * (rows // (2 * SLOTS if case == "range" else SLOTS))


def requests(case, slot, kind, args):
    """Give each client a disjoint initial range. Inserts exercise the shared tail."""
    name = table(case, slot)
    base = writer_base(case, slot, args.rows)
    for txn in range(args.transactions):
        if case == "scan":
            width = args.rows // SLOTS
            total = width * (2 * base + width + 1) // 2
            yield f"SELECT sum(id) FROM {name}", ["SELECT 1"], [[str(total)]]
            continue
        if case == "read":
            key = base + (txn * 131) % (args.rows // SLOTS) + 1
            yield f"SELECT id FROM {name} WHERE id={key}", ["SELECT 1"], [[str(key)]]
            continue
        if case in DELETE_CASES:
            # One transaction claims a contiguous run of TIDs. Alternate
            # clients by batch for neighbors and by full region for delete.
            first = (base + txn * args.batch if case == "delete" else
                     (txn * SLOTS + slot) * args.batch) + 1
            query = f"DELETE FROM {name} WHERE id>={first} AND id<={first + args.batch - 1}"
            yield query, [f"DELETE {args.batch}"], []
            continue
        sql, tags = ["BEGIN"], ["BEGIN"]
        for n in range(txn * args.batch, (txn + 1) * args.batch):
            delete = base + n * 2 + 1
            new = args.rows + delete
            value = re.sub(r"\bi\b", str(new), TYPES[kind][1])
            sql.append(f"UPDATE {name} SET v=v+1 WHERE id={delete + 1}")
            tags.append("UPDATE 1")
            if case != "range":
                sql.append(f"DELETE FROM {name} WHERE id={delete}")
                tags.append("DELETE 1")
            sql.append(f"INSERT INTO {name} VALUES ({new},2,{value})")
            tags.append("INSERT 0 1")
        yield "; ".join([*sql, "COMMIT"]), [*tags, "COMMIT"], []


def verify(db, tables, case, clients, args):
    expected = dict.fromkeys(range(1, args.rows + 1), 0)
    if case in DELETE_CASES:
        for i in range(args.rows):
            if case == "delete":
                slot, offset = divmod(i, args.rows // SLOTS)
                txn = offset // args.batch
            else:
                txn, slot = divmod(i // args.batch, SLOTS)
            if slot < clients and txn < args.transactions:
                del expected[i + 1]
    elif case not in ("read", "scan"):
        for slot in range(1 if case == "range" else 0, clients):
            base = writer_base(case, slot, args.rows)
            for n in range(args.batch * args.transactions):
                key = base + 2 * n + 1
                if case != "range":
                    del expected[key]
                expected[key + 1] = 1
                expected[args.rows + key] = 2
    rows = []
    for name in tables:
        rows.extend(db.query(f"SELECT id,v,payload FROM {name} ORDER BY id"))
    check(len(rows) == len(expected) and {int(i): int(v) for i, v, _ in rows} == expected,
          (case, clients, len(rows), "unexpected final state"))
    return rows


def run_clients(connections, jobs, counters, range_case=False):
    """Start all clients together. The optional maintenance backend issues two commands."""
    start = threading.Barrier(len(connections), timeout=30)
    first = threading.Event()
    work = []

    def client(index):
        db = connections[index]
        times = []
        start.wait()
        if index == len(jobs):
            check(first.wait(30), "no writer progress before maintenance")
            for sql in ("VACUUM work_0", "CHECKPOINT"):
                began = time.monotonic_ns()
                db.query(sql)
                work.append((sql, began, time.monotonic_ns() - began))
            return times
        for sql, tags, expected in jobs[index]:
            began = time.monotonic_ns()
            result = db.query(sql)
            times.append((began, time.monotonic_ns() - began))
            check(db.commands == tags and result == expected, (sql, db.commands, result[:2]))
            if len(times) == 1:
                first.set()
        return times

    with ThreadPoolExecutor(max_workers=len(connections)) as pool:
        futures = [pool.submit(client, i) for i in range(len(connections))]
        try:
            results = [f.result(timeout=90) for f in futures]
        except Exception as error:
            note_owners(error, counters)
            raise
    samples = [item for times in results for item in times]
    begin = min(when for when, _ in samples)
    end = max(when + duration for when, duration in samples)
    latency = bench["latency"](samples, begin, end)
    if range_case:
        reads, *writers = results
        latency["reader"] = bench["latency"](reads, begin, end)
        if writers:
            writes = [item for times in writers for item in times]
            latency["writers"] = bench["latency"](writes, begin, end)
            latency["writes_during_reads"] = sum(
                any(start <= when + duration < start + elapsed for start, elapsed in reads)
                for when, duration in writes)
    for sql, when, duration in work:
        overlap = any(t < when + duration and when < t + d for t, d in samples)
        window = (bench["latency"](samples, when, when + duration) if overlap else
                  dict(queries=0, qps=0, overlapping=0, overlap_ns=0))
        latency[sql.split()[0].lower()] = dict(wall_ns=duration, **window)
    return dict(transactions=len(samples), tps=len(samples) * 1e9 / (end - begin),
                latency=latency, clients=len(jobs))


def measure(connections, server, sample, case, kind, clients, args):
    baseline = reference["ready_processes"](connections, server)
    leader = server.process.pid if server else int(re.search(
        r"^PPid:\s+(\d+)", Path(f"/proc/{baseline[0][0]}/status").read_text(), re.M)[1])
    counters = bench["matrix"]["RangeCounters"](server.control_socket) if server else None
    for db in connections:
        db.socket.settimeout(30)
        if args.async_commit:
            db.query("SET synchronous_commit=off")
    tables = seed(connections[0], case, kind, args.rows)
    jobs, timing = [], {}
    if case == "range":
        reads, timing["plan"] = range_reader(connections[0], args)
        jobs.append(reads)
    jobs.extend(list(requests(case, slot, kind, args)) for slot in range(len(jobs), clients))

    def execute(_):
        # Exclude the sampler's LSN queries. A fresh snapshot can settle the
        # outstanding commit queue after the last asynchronous acknowledgment.
        if counters and args.observe:
            counters.control("(progn (setf pg::*lock-observation* (pg::make-lock-observation)) t)")
        timing.update(run_clients(connections, jobs, counters, case == "range"))
        if counters and args.observe:
            timing.update(finish_observation(counters))
            if case in DELETE_CASES and "page-content" in timing["locks"]:
                check(sum(timing["locks"]["page-content"]["hold"]) > 0, "no page proposals")

    workload = dict(clients=clients, rows=args.rows, transactions=args.transactions, batch=args.batch,
                    async_commit=args.async_commit, observed=args.observe)
    record = reference["measure_processes"](connections, counters, baseline, sample, kind, case,
                                            execute, workload, capture_wal=True, cluster_pid=leader)
    record.update(timing)
    return record, verify(connections[0], tables, case, clients, args)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--case", choices=(*DEFAULT_CASES, *DELETE_CASES, "scan", "range"), action="append",
                        help="scan sums heaps, range adds a long ordered reader, delete and neighbors remove rows")
    parser.add_argument("--type", choices=TYPES, action="append")
    parser.add_argument("--clients", type=int, choices=(1, 2, 4, 8), action="append")
    parser.add_argument("--samples", type=int, default=1)
    parser.add_argument("--first", type=int, default=1)
    parser.add_argument("--transactions", type=int, default=32)
    parser.add_argument("--batch", type=int, default=2)
    parser.add_argument("--rows", type=int, default=8192)
    parser.add_argument("--async-commit", action="store_true",
                        help="measure asynchronous acknowledgments through the last client reply")
    parser.add_argument("--observe", action="store_true")
    args = parser.parse_args()
    if min(args.samples, args.first, args.batch, args.rows) <= 0 or args.transactions < 2:
        parser.error("use positive counts and at least two transactions")
    if args.rows % SLOTS or args.transactions * args.batch * 2 > args.rows // SLOTS:
        parser.error("rows must divide evenly into eight slots with space for all updates and deletes")
    if "range" in (args.case or ()):
        if args.rows % (2 * SLOTS) or args.transactions * args.batch * 2 > args.rows // (2 * SLOTS):
            parser.error("range needs eight writer slots in the scanned half")
        if "int2" in (args.type or ()) and args.rows * 3 // 2 > 32767:
            parser.error("range smallint keys need room for tail inserts")
    for sample in range(args.first, args.first + args.samples):
        for kind in args.type or ["int4"]:
            for case in args.case or DEFAULT_CASES:
                for clients in args.clients or (1, 2, 4, 8):
                    count = clients + int(case == "maintenance")
                    with reference["paired_servers"](args.postgres_bin, sample, count) as engines:
                        pair = [measure(c, s, sample, case, kind, clients, args) for c, s in engines]
                        check(pair[0][1] == pair[1][1], (sample, case, kind, clients, "payload mismatch"))
                        for record, _ in pair:
                            print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
