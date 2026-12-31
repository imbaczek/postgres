"""Paired server CPU, allocation, GC and Linux peak RSS for the observability demos.

One JSON record per batch. For recorder comparisons use a single warmed SQL
connection, rotating probe order. The C PID is the connection backend. Lisp
samples include the server's persistent threads. Only footprint isolates
a fresh RSS peak per mode. Other modes share one high-water mark from
readiness across all trials for each process. Run on an idle host.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import contextlib
import json
from pathlib import Path
import random
from threading import Barrier, Event
import time

from observability import (PROBE_RANGE, assert_detached, connect, detail_totals, exporter, get, http_exporter,
                           insert_position, lisp_server, load_recorder, metrics, prepare_fixtures,
                           recording, reference, setup_probe, value, wait_for_frames, wait_until)


support = reference["support"]


def ready_rss(pid):
    """Clear the startup peak on an owned process and retain both high-water and resident values."""
    Path(f"/proc/{pid}/clear_refs").write_text("5")
    return support["rss_status"](pid)


def batch_cost(pid, client, ready, count, operation):
    before = support["allocation_and_gc_cpu"](client) if client else None
    cpu, hwm, rss = support["resources"](pid)
    start = time.monotonic_ns()
    for i in range(count):
        operation(i)
    wall_ns = time.monotonic_ns() - start
    cpu_end, peak, end_rss = support["resources"](pid)
    data = dict(count=count, ready_kib=ready,
                hwm_start_kib=hwm, rss_start_kib=rss, process_peak_kib=peak, rss_end_kib=end_rss,
                process_growth_kib=max(0, peak - ready), wall_us=wall_ns / count / 1000,
                cpu_us=support["server_cpu_delta_ns"](cpu, cpu_end) / count / 1000)
    if client:
        allocated, gc = support["allocation_and_gc_cpu"](client)
        data.update(allocated_bytes=(allocated - before[0]) / count,
                    gc_us=(gc - before[1]) / count / 1000)
    return data


def measure(pid, client, ready, mode, workload, trial, count, operation):
    data = batch_cost(pid, client, ready, count, operation)
    print(json.dumps(dict(trial=trial, mode=mode, workload=workload, **data)), flush=True)


def run_sql(db, pid, client, ready, mode, trial, iterations):
    def simple(i):
        assert db.execute("SELECT 17").fetchone() == (17,)

    def point(i):
        key = i % 1024
        row = db.execute("SELECT s FROM probe WHERE k = %s", (key,), prepare=True).fetchone()
        assert row == (f"{key:05d}" + "x" * 122,)

    def covered(i):
        assert db.execute(PROBE_RANGE).fetchall() == [(i,) for i in range(1, 13)]

    def aggregate(i):
        assert db.execute("SELECT sum(k) FROM probe").fetchone() == (523776,)

    def write(i):
        assert db.execute(f"INSERT INTO probe_write VALUES ({i})").rowcount == 1

    for name, operation, divisor in (("simple", simple, 1), ("point", point, 1),
                                     ("covered", covered, 2), ("aggregate", aggregate, 4),
                                     ("write", write, 6)):
        if name == "write":
            db.execute("DROP TABLE IF EXISTS probe_write")
            db.execute("CREATE TABLE probe_write (i int PRIMARY KEY)")
        for i in range(32):
            operation(-i - 1)
        measure(pid, client, ready, mode, name, trial, max(1, iterations // divisor), operation)


def recorder(args):
    with reference["c_server"](args.postgres_bin) as port, connect(port) as c, \
            lisp_server() as (server, client), connect(server.port) as db, connect(server.port) as other:
        c_pid, pid = c.info.backend_pid, server.process.pid
        c_ready, ready = (ready_rss(p)[1] for p in (c_pid, pid))
        setup_probe(c)
        setup_probe(db)
        assert not db.execute("SELECT * FROM pg_lisp_stat_statement_shards").fetchall()
        # Loading is one-way. Repeat both phases before installing any wrappers.
        for mode in ("unloaded", "idle"):
            if mode == "idle":
                load_recorder(client)
            for trial in range(1, args.samples + 1):
                run_sql(db, pid, client, ready, mode, trial, args.iterations)
        modes = ["detached", "other", "minimal", "detailed", "counted", "c"]
        for trial in range(1, args.samples + 1):
            order = modes[trial % len(modes):] + modes[:trial % len(modes)]
            for mode in order:
                if mode == "c":
                    run_sql(c, c_pid, None, c_ready, mode, trial, args.iterations)
                    continue
                if mode == "detached":
                    assert_detached(client)
                    session = contextlib.nullcontext()
                else:
                    options = {"minimal": ":resources nil",
                               "counted": ":resources nil :count-calls :index-only"}.get(mode, "")
                    session = recording(client, other if mode == "other" else db, options)
                with session:
                    run_sql(db, pid, client, ready, mode, trial, args.iterations)
                    if mode != "detached":
                        n = int(value(client, "(getf (flight-recorder-snapshot :limit 0) :captured)"))
                        if mode == "other":
                            assert n == 0
                        else:
                            assert n > args.iterations


def seed(client, size):
    # Feed the real store directly so normalization doesn't merge constants.
    result = value(client, f"""
        (let ((store *statement-statistics-store*)
              (usage (make-statement-resource-usage :relation-reads 3 :clean-cache-hits 5
                                                   :wal-records 1 :wal-bytes 73)))
          (reset-statement-statistics store)
          (loop for i from 1 to {size} do
            (store-statement-statistics-phase store (list 10 16384 t i)
                                              :execution 1.25d0 i "synthetic" usage))
          (loop for shard across store
                sum (hash-table-count (statement-statistics-shard-entries shard))))""")
    assert int(result) == size


def scrape(args):
    with lisp_server(tracking=True) as (server, client), connect(server.port) as db:
        pid = server.process.pid
        _, ready = ready_rss(pid)
        db.execute("SET pg_stat_statements.track TO 'none'")

        def detail(i):
            counts, usage = detail_totals(db)
            assert counts[0] == size and usage[-1] == 73 * size

        def shards(i):
            rows = db.execute("SELECT * FROM pg_catalog.pg_lisp_stat_statement_shards").fetchall()
            assert sum(r[6] for r in rows) == size and sum(r[15] for r in rows) == 73 * size

        def pressure(i):
            rows = db.execute("SELECT * FROM pg_catalog.pg_lisp_stat_statement_pressure").fetchall()
            assert sum(r[1] for r in rows) == size and sum(r[5] for r in rows) == 0

        def collect(i):
            samples = {m.name: m.value for m in exporter["collect"](db)}
            assert samples["retained_calls"] == size and samples["retained_wal_bytes"] == 73 * size

        for size in (16, 256, 4096):
            seed(client, size)
            operations = (detail, shards, pressure, collect)
            for operation in operations:
                operation(0)
            for trial in range(1, args.samples + 1):
                for operation in (operations if trial % 2 else reversed(operations)):
                    measure(pid, client, ready, operation.__name__, str(size), trial,
                            args.reads, operation)


def process_totals(client):
    """Include exporter sessions that start and exit between the endpoints."""
    row = value(client, """(multiple-value-bind (s ns)
                               (sb-unix:clock-gettime sb-unix:clock-process-cputime-id)
                             (list (+ (* s 1000000000) ns) (sb-ext:get-bytes-consed)
                                   (round (* sb-ext:*gc-run-time* 1000000000)
                                          internal-time-units-per-second)))""")
    return tuple(map(int, row.strip("()").split()))


def stress_queries(db, count, start):
    times = []
    start.wait(timeout=10)
    for i in range(count):
        now = time.monotonic_ns()
        if i % 23:
            result = db.execute("SELECT s FROM probe WHERE k = %s", (i % 1024,), prepare=True)
            assert result.fetchone() == (f"{i % 1024:05d}" + "x" * 122,)
        else:
            assert db.execute("SELECT sum(k) FROM probe").fetchone() == (523776,)
        times.append(time.monotonic_ns() - now)
    return times


def stress_http(port, start, done):
    scrapes = []
    start.wait(timeout=10)
    while not done.is_set():
        now = time.monotonic_ns()
        data = metrics(get(port))
        assert data["pg_lisp_up"] == 1
        scrapes.append((time.monotonic_ns() - now) / 1e6)
        done.wait(max(0, 0.1 - scrapes[-1] / 1000))
    return scrapes


def sample_clients(pool, client, clients, iterations, trial, size, mode, ports):
    start = Barrier(len(clients) + len(ports) + 1)
    done = Event()
    workers = [pool.submit(stress_queries, db, iterations, start) for db in clients]
    pollers = [pool.submit(stress_http, port, start, done) for port in ports]
    cpu, alloc, gc = process_totals(client)
    begin = time.monotonic_ns()
    start.wait(timeout=10)
    try:
        batches = [worker.result() for worker in workers]
    finally:
        done.set()
    wall = (time.monotonic_ns() - begin) / 1e9
    scrapes = [ms for poller in pollers for ms in poller.result()]
    end_cpu, end_alloc, end_gc = process_totals(client)
    times = sorted(ns / 1000 for batch in batches for ns in batch)
    n = len(times)
    print(json.dumps(dict(trial=trial, entries=size, mode=mode, clients=len(clients), count=n,
                          cpu_us=(end_cpu - cpu) / n / 1000, allocated_bytes=(end_alloc - alloc) / n,
                          gc_us=(end_gc - gc) / n / 1000, qps=n / wall, p50_us=times[n // 2],
                          p95_us=times[n * 95 // 100], p99_us=times[n * 99 // 100],
                          p999_us=times[n * 999 // 1000], max_us=times[-1], pollers=len(ports),
                          scrapes=len(scrapes), max_scrape_ms=max(scrapes, default=0))), flush=True)


def clients(args):
    """Stress 100x the example poll frequency. Each poller owns an independent exporter."""
    sizes = args.entries or [4096, 65536]
    capacity = max(5000, (max(sizes) * 5 + 3) // 4)
    store = [("pg_stat_statements.max", str(capacity)),
             ("pg_stat_statements.max_text_bytes", str(max(1048576, 64 * capacity)))]
    with lisp_server(True, store) as (server, client), contextlib.ExitStack() as stack, \
            ThreadPoolExecutor(4 + args.pollers) as pool:
        sessions = [stack.enter_context(connect(server.port)) for _ in range(4)]
        client.timeout = 180
        setup_probe(sessions[0])
        load_recorder(client)
        exporters = {}
        for mode in ("scrape", "pressure"):
            exporters[mode] = [stack.enter_context(http_exporter(server.port, pressure_only=mode == "pressure"))
                               for _ in range(args.pollers)]
        for db in sessions:
            stress_queries(db, 100, Barrier(1))
        for size in sizes:
            seed(client, size)
            client.control("(sb-ext:gc :full t)")
            for mode, ports in exporters.items():
                for port in ports:
                    sample = metrics(get(port))
                    assert sample["pg_lisp_statement_entries"] == size
                    assert sample["pg_lisp_statement_totals_collected"] == (mode == "scrape")
            modes = ("baseline", "scrape", "pressure", "recorder")
            for trial in range(1, args.samples + 1):
                k = trial % len(modes)
                for mode in modes[k:] + modes[:k]:
                    scope = recording(client, sessions[0]) if mode == "recorder" else contextlib.nullcontext()
                    with scope:
                        sample_clients(pool, client, sessions, args.iterations, trial, size, mode,
                                       exporters.get(mode, ()))


@contextlib.contextmanager
def fresh_backend(mode, binaries):
    if mode == "c":
        with reference["c_server"](binaries) as port, connect(port) as db:
            yield db, db.info.backend_pid, None
    else:
        with lisp_server() as (server, client), connect(server.port) as db:
            yield db, server.process.pid, client


def footprint(args):
    """Use a fresh high-water mark per mode. Full GCs come after the measured peak."""
    modes = ("unloaded", "idle", "detailed", "c")
    for trial in range(1, args.samples + 1):
        for mode in (modes if trial % 2 else reversed(modes)):
            with fresh_backend(mode, args.postgres_bin) as (db, pid, client):
                initial, ready = ready_rss(pid)
                setup_probe(db)
                if mode in ("idle", "detailed"):
                    load_recorder(client)
                active = mode == "detailed"
                scope = recording(client, db, ":capacity 1024") if active else contextlib.nullcontext()
                with scope:
                    stress_queries(db, args.iterations, Barrier(1))
                    peak, resident = support["rss_status"](pid)
                    data = dict(trial=trial, mode=mode, workload="footprint", count=args.iterations,
                                ready_kib=ready, hwm_start_kib=initial, process_peak_kib=peak,
                                process_growth_kib=max(0, peak - ready), rss_end_kib=resident)
                    if active:
                        count = "(getf (flight-recorder-snapshot :limit 0) :captured)"
                        wait_until(lambda: value(client, f"(>= {count} {args.iterations})"), "T")
                        data["retained_frames"] = min(1024, int(value(client, count)))
                        live = "(progn (sb-ext:gc :full t) (sb-kernel:dynamic-usage))"
                        data["attached_live_bytes"] = int(value(client, live))
                if active:
                    data["detached_live_bytes"] = int(value(client, live))
                print(json.dumps(data), flush=True)


def commit_totals(client, token, frames):
    """Sum a completed, unwrapped ring and return only the scalar totals."""
    # Frame totals cover dispatch time and resources. Commit totals cover only
    # the commit calls within those dispatches.
    wait_for_frames(client, token, frames)
    totals = value(client, f"""
        (let ((frames (getf (flight-recorder-snapshot :id {token} :limit {frames}) :frames)))
          (loop for f in frames for r = (getf f :resources)
                sum (getf f :elapsed-us) into elapsed
                sum (getf r :thread-cpu-us) into cpu
                sum (getf r :commit-calls) into commits
                sum (getf r :commit-us) into duration
                sum (getf (getf r :storage) :wal-bytes) into bytes
                sum (getf r :commit-wal-bytes) into committed
                finally (return (list elapsed cpu commits duration bytes committed))))""")
    keys = ("elapsed_us", "thread_cpu_us", "commit_calls", "commit_us", "storage_bytes", "commit_bytes")
    return dict(zip(keys, map(int, totals.strip("()").split()), strict=True))


def commit_batch(db, client, trial, kind, grouped, process, order="ascending"):
    column, literal = reference["TYPES"][kind]
    seed_rows, inserts = 32, 256
    frames = inserts + (2 if grouped else 0)
    db.execute("DROP TABLE IF EXISTS batch_write")
    db.execute(f"CREATE TABLE batch_write (k {column} PRIMARY KEY) WITH (autovacuum_enabled=false)")
    db.execute("INSERT INTO batch_write VALUES " + ",".join(f"({literal(i)})" for i in range(seed_rows)))
    statements = [f"INSERT INTO batch_write VALUES ({literal(seed_rows + i)})" for i in range(inserts)]
    if order == "shuffled":
        random.Random(trial).shuffle(statements)

    def run(_):
        if grouped:
            db.execute("BEGIN")
        for sql in statements:
            assert db.execute(sql).rowcount == 1
        if grouped:
            db.execute("COMMIT")

    # Exclude setup and LSN queries. Measure the complete batch including
    # BEGIN and COMMIT, either with the recorder or on an unprobed server.
    before = insert_position(db)
    if process:
        data = batch_cost(*process, 1, run)
    elif client:
        with recording(client, db, f":capacity {frames}") as token:
            run(0)
            data = commit_totals(client, token, frames)
    else:
        run(0)
        data = {}
    growth = insert_position(db) - before
    assert growth > 0
    assert db.execute("SELECT count(*) FROM batch_write").fetchone() == (seed_rows + inserts,)
    if client and not process:
        assert data["commit_calls"] == (1 if grouped else inserts)
        assert 0 < data["commit_bytes"] <= data["storage_bytes"]
    print(json.dumps(dict(trial=trial, mode="lisp" if client else "c",
                          workload="publication" if process else "commits", inserts=inserts,
                          kind=kind, grouped=grouped, order=order, lsn_bytes=growth, **data)), flush=True)


def commits(args, *, unprobed=False):
    """Use identical inserts to separate publication work from row processing."""
    with reference["c_server"](args.postgres_bin) as port, connect(port) as c, \
            lisp_server() as (server, client), connect(server.port) as db:
        c_process = lisp_process = None
        if unprobed:
            c_pid, pid = c.info.backend_pid, server.process.pid
            c_process = c_pid, None, ready_rss(c_pid)[1]
            lisp_process = pid, client, ready_rss(pid)[1]
        else:
            load_recorder(client)
        for trial in range(1, args.samples + 1):
            for kind in reference["TYPES"]:
                # Alternate transaction order across trials to limit order bias.
                for grouped in (False, True) if trial % 2 else (True, False):
                    commit_batch(c, None, trial, kind, grouped, c_process, args.order)
                    commit_batch(db, client, trial, kind, grouped, lisp_process, args.order)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    suites = dict(recorder=recorder, scrape=scrape, clients=clients, footprint=footprint,
                  commits=commits, publication=lambda args: commits(args, unprobed=True))
    parser.add_argument("--suite", choices=[*suites, "all"], default="all")
    parser.add_argument("--order", choices=("ascending", "shuffled"), default="ascending",
                        help="insert order in the commits and publication suites")
    parser.add_argument("--entries", action="append", type=int,
                        help="seed this many statement entries in the clients suite (repeatable)")
    parser.add_argument("--pollers", type=int, default=1, help="independent exporters in the clients suite")
    parser.add_argument("--samples", type=int, default=7)
    parser.add_argument("--iterations", type=int, default=1500)
    parser.add_argument("--reads", type=int, default=30)
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions to verify the measured operations")
    if min(args.samples, args.iterations, args.reads, args.pollers, *(args.entries or ())) < 1:
        parser.error("sample, entry, poller and repetition counts must be positive")
    prepare_fixtures()
    for name, run in suites.items():
        if args.suite in (name, "all"):
            run(args)


if __name__ == "__main__":
    main()
