"""Measure server projection, per-grant helper cost and SQL interference on Linux.

Run from src/lisp. Each line is a timing record. Two optional load drivers
renew the same grants outside the SQL process. They share neither the SQL
driver's interpreter nor its event loop.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import json
import os
from pathlib import Path
import resource
import runpy
import select
import subprocess
import sys
from threading import Barrier, Event
import time


HERE = Path(__file__).resolve().parent
BROKER = HERE.parent / "observability" / "agent_views.py"
broker = runpy.run_path(str(BROKER))
grant = broker["grant"]
COMMANDS = {"diagnostician": "conditions", "tuner": "access", "watcher": "replay"}
TUNING_VIEW = "(agent-flight-view *demo-window* :tuner)"


def emit(**fields):
    print(json.dumps(fields), flush=True)


def rotate(items, trial):
    k = trial % len(items)
    return items[k:] + items[:k]


def child_cpu():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return (usage.ru_utime + usage.ru_stime) * 1e6


def time_pipe(role, text, count, trial, repetitions=128):
    """Include validation, pipe creation, complete read and close. Exclude client startup."""
    cpu = time.process_time_ns()
    start = time.monotonic_ns()
    for _ in range(repetitions):
        with broker["single_view"](role, text, COMMANDS[role]) as reader:
            packet = reader.read()
    elapsed = time.monotonic_ns() - start
    spent = time.process_time_ns() - cpu
    assert json.loads(packet)["view"] == COMMANDS[role]
    emit(mode="pipe", role=role, trial=trial, frames=count, repetitions=repetitions,
         cpu_us=spent / repetitions / 1000, wall_us=elapsed / repetitions / 1000, bytes=len(packet))


def time_grant(role, text, count, trial, support):
    """Include process launch and teardown in CPU, exclude the publisher's CPU."""
    start_cpu = child_cpu()
    start = time.monotonic_ns()
    durations = []
    with grant(role, text) as (cap, child):
        ready = time.monotonic_ns()
        peak, rss = support["rss_status"](child.pid)
        cap.settimeout(3)
        query = COMMANDS[role].encode("ascii")
        for i in range(broker["MAX_REQUESTS"]):
            if i == broker["MAX_REQUESTS"] - 1:
                peak = support["rss_status"](child.pid)[0]
            before = time.monotonic_ns()
            cap.send(query if i % 2 == 0 else b"admin")
            answer = cap.recv(2049)
            durations.append((time.monotonic_ns() - before) / 1000)
            assert answer and (answer == broker["DENIED"]) == bool(i % 2)
        assert child.wait(timeout=3) == 0
    emit(mode="grant", role=role, trial=trial, frames=count, start_us=(ready - start) / 1000,
         helper_cpu_us=child_cpu() - start_cpu, ready_kib=rss, peak_before_last_kib=peak,
         allowed_us=durations[::2], denied_us=durations[1::2])


def time_projection(obs, client, role, expression, count, trial, repetitions=256):
    # CPU covers this thread. Allocation includes all server threads.
    # Charge declined attempts to successful captures and report their count.
    result = obs.value(client, f"""
        (let ((bytes (sb-ext:get-bytes-consed))
              (cpu (flight-ticks sb-unix:clock-thread-cputime-id))
              (start (flight-ticks))
              (size 0) (completed 0))
          (dotimes (i {repetitions})
            (let ((text {expression}))
              (when text
                (incf completed)
                (incf size (length text)))))
          (list (flight-microseconds (- (flight-ticks) start))
                (flight-microseconds (- (flight-ticks sb-unix:clock-thread-cputime-id) cpu))
                (- (sb-ext:get-bytes-consed) bytes) size completed))""")
    wall, cpu, allocated, total, completed = map(int, result.strip("()").split())
    assert 0 < completed <= repetitions
    emit(mode="projection", role=role, frames=count, trial=trial, repetitions=repetitions,
         declined=repetitions - completed, wall_us=wall / completed, cpu_us=cpu / completed,
         allocated_bytes=allocated / completed, json_bytes=total / completed)


def samples(obs, demo, client, db, perf, trials):
    watcher = "(agent-replay-view)"
    for trial in range(trials):
        time_projection(obs, client, "watcher", watcher, 0, trial)
        text = demo["projection"](client, watcher)
        time_pipe("watcher", text, 0, trial)
        time_grant("watcher", text, 0, trial, perf["support"])
    for count in (1, 16):
        with obs.recording(client, db, ":capacity 16 :count-calls :index-only") as token:
            demo["mark"](client, token, db, count)
            for _ in range(count):
                assert len(db.execute(obs.PROBE_RANGE).fetchall()) == 12
            obs.wait_for_frames(client, token, count)
            views = {role: f"(agent-flight-view *demo-window* :{role})"
                     for role in ("diagnostician", "tuner")}
            snapshots = {role: demo["projection"](client, expression) for role, expression in views.items()}
            for trial in range(trials):
                for role in rotate(list(views), trial):
                    time_projection(obs, client, role, views[role], count, trial)
                    time_pipe(role, snapshots[role], count, trial)
                    time_grant(role, snapshots[role], count, trial, perf["support"])
    return snapshots


def idle_cost(obs, demo, perf, args):
    """Compare fresh processes on the P29 SQL mix, before installing any hooks."""
    for trial in range(args.samples):
        for mode in rotate(["unloaded", "recorder-loaded", "views-loaded", "c"], trial):
            with perf["fresh_backend"](mode, args.postgres_bin) as (db, pid, client):
                _, ready = perf["ready_rss"](pid)
                obs.setup_probe(db)
                if mode == "views-loaded":
                    demo["attach"](client)
                elif mode == "recorder-loaded":
                    obs.load_recorder(client)
                perf["run_sql"](db, pid, client, ready, mode, trial, args.iterations)
                if mode in ("recorder-loaded", "views-loaded"):
                    obs.assert_detached(client)


def publish(obs, client, snapshot, interval, ready, done):
    """Reissue one view. With a control client, also recapture the original window."""
    started = time.monotonic()
    attempts = declined = 0
    while not done.is_set():
        begin = time.monotonic()
        attempts += 1
        text = snapshot
        if client:
            result = obs.value(client, TUNING_VIEW)
            text = None if result == "NIL" else json.loads(result)
        if text is None:
            declined += 1
        else:
            assert text == snapshot
            with broker["single_view"]("tuner", text, "access") as channel:
                assert json.load(channel)["rows"] == [[12, 0, 12]] * 16
        if attempts == 1:
            ready.set()
        done.wait(max(0, interval - (time.monotonic() - begin)))
    return dict(n=attempts, declined=declined, rate=attempts / (time.monotonic() - started))


def publication(obs, demo, perf, server, client, clients, trials):
    """Keep 16 frames resident while the same target continues to publish.

    The prepared mix records several protocol messages per query. Limit
    each batch to 180 queries per client so it fits the 1024-frame ring.
    """
    control = obs.ControlClient(server.control_socket)
    modes = [("record-only", None, 0), ("live-100hz", control, .010),
             ("live-1000hz", control, .001), ("cached-1000hz", None, .001)]
    with ThreadPoolExecutor(len(clients) + 1) as pool:
        for trial in range(trials):
            for mode, source, interval in rotate(modes, trial):
                with obs.recording(client, clients[0], ":capacity 1024 :count-calls :index-only") as token:
                    demo["mark"](client, token, clients[0], 16)
                    for _ in range(16):
                        assert len(clients[0].execute(obs.PROBE_RANGE).fetchall()) == 12
                    obs.wait_for_frames(client, token, 16)
                    text = demo["projection"](client, TUNING_VIEW)
                    ready, done = Event(), Event()
                    if interval:
                        worker = pool.submit(publish, obs, source, text, interval, ready, done)
                    try:
                        if interval:
                            assert ready.wait(timeout=5)
                        perf["sample_clients"](pool, client, clients, 180, trial, 0, mode, [])
                    finally:
                        done.set()
                        if interval:
                            emit(mode="operator", during=mode, trial=trial, **worker.result(timeout=20))
                    assert demo["projection"](client, TUNING_VIEW) == text


def renew():
    """Wait for the other drivers before timing the first grant. Run to EOF."""
    role, text, cpus = json.loads(sys.stdin.readline())
    os.sched_setaffinity(0, cpus)
    command = b"access" if role == "tuner" else b"waits"
    launches = []
    reads = []
    print("ready", flush=True)
    if sys.stdin.readline() != "go\n":
        return
    start = time.monotonic()
    while not launches or not select.select([sys.stdin], [], [], 0)[0]:
        begin = time.monotonic_ns()
        with grant(role, text) as (cap, worker):
            launches.append((time.monotonic_ns() - begin) / 1000)
            if len(launches) == 1:
                assert os.sched_getaffinity(worker.pid) == set(cpus)
            cap.settimeout(3)
            for _ in range(broker["MAX_REQUESTS"]):
                begin = time.monotonic_ns()
                cap.send(command)
                reply = cap.recv(2049)
                reads.append((time.monotonic_ns() - begin) / 1000)
                assert reply.startswith(b'{"columns":')
            assert worker.wait(timeout=3) == 0
    elapsed = time.monotonic() - start
    launches.sort()
    reads.sort()
    emit(role=role, seconds=elapsed, grants=len(launches), cpus=cpus, reads=len(reads),
         start_us=launches[len(launches) // 2], p50_us=reads[len(reads) // 2],
         p99_us=reads[len(reads) * 99 // 100], helper_cpu_us=child_cpu())


@contextmanager
def renewals(role, text, trial, mode, cpus):
    process = subprocess.Popen([sys.executable, "-I", "-S", "-B", __file__, "--renew"],
                               cwd="/", env={}, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        print(json.dumps([role, text, cpus]), file=process.stdin, flush=True)
        if not select.select([process.stdout], [], [], 5)[0] or process.stdout.readline() != "ready\n":
            raise RuntimeError("grant driver did not start")
        yield process.stdin
        process.stdin.close()
        if process.wait(timeout=5):
            raise RuntimeError("grant driver failed")
        emit(mode="renewals", during=mode, trial=trial, **json.loads(process.stdout.read()))
    finally:
        if process.poll() is None:
            process.kill()
        process.wait()
        process.stdin.close()
        process.stdout.close()


def placements(extra_cpus):
    """Keep the tuner in place while adding a competing diagnostician."""
    shared = sorted(os.sched_getaffinity(0))
    pair = dict(tuner=shared, diagnostician=shared)
    modes = [("detached", False, {}), ("tuner", False, dict(tuner=shared)),
             ("renewing", False, pair), ("recording", True, {}), ("both", True, pair)]
    if extra_cpus:
        separate = dict(tuner=extra_cpus, diagnostician=extra_cpus)
        pinned = dict(tuner=extra_cpus[:1], diagnostician=extra_cpus[1:])
        modes.extend([("tuner-separate", False, dict(tuner=extra_cpus)),
                      ("separate", False, separate), ("both-separate", True, separate),
                      ("tuner-pinned", False, dict(tuner=pinned["tuner"])),
                      ("pinned", False, pinned)])
    return modes


def pressure(obs, perf, client, clients, views, args, extra_cpus):
    """Rotate the original four-client P29 workload against two detached readers."""
    for db in clients:
        perf["stress_queries"](db, 100, Barrier(1))
    modes = placements(extra_cpus)
    with ThreadPoolExecutor(len(clients)) as pool:
        for trial in range(args.samples):
            for mode, recording, affinity in rotate(modes, trial):
                with ExitStack() as stack:
                    if recording:
                        stack.enter_context(obs.recording(client, clients[0], ":count-calls :index-only"))
                    else:
                        obs.assert_detached(client)
                    drivers = [stack.enter_context(renewals(role, views[role], trial, mode, cpus))
                               for role, cpus in affinity.items()]
                    for driver in drivers:
                        print("go", file=driver, flush=True)
                        stack.callback(driver.close)
                    perf["sample_clients"](pool, client, clients, args.iterations, trial, 0, mode, [])


def main():
    import observability as obs

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--samples", type=int, default=9)
    parser.add_argument("--iterations", type=int, default=1500, help="SQL queries per client and batch")
    parser.add_argument("--postgres-bin", type=Path,
                        help="also measure unloaded and idle modules against these C PostgreSQL binaries")
    parser.add_argument("--split-cpus", action="store_true",
                        help="start on four allowed CPUs and compare sharing the first pair with using the second")
    args = parser.parse_args()
    if args.samples < 1 or args.iterations < 1:
        parser.error("samples and iterations must be positive")
    extra_cpus = []
    if args.split_cpus:
        allowed = sorted(os.sched_getaffinity(0))
        if len(allowed) != 4:
            parser.error("use taskset to choose exactly four CPUs for --split-cpus")
        os.sched_setaffinity(0, allowed[:2])
        extra_cpus = allowed[2:]
    demo = runpy.run_path(str(HERE / "agent-views.py"))
    perf = runpy.run_path(str(HERE / "observability-performance.py"))
    obs.prepare_fixtures()
    if args.postgres_bin:
        idle_cost(obs, demo, perf, args)
    with obs.lisp_server() as (server, client), ExitStack() as stack:
        clients = [stack.enter_context(obs.connect(server.port)) for _ in range(4)]
        obs.setup_probe(clients[0])
        demo["attach"](client)
        views = samples(obs, demo, client, clients[0], perf, args.samples)
        pressure(obs, perf, client, clients, views, args, extra_cpus)
        publication(obs, demo, perf, server, client, clients, args.samples)
        obs.assert_detached(client)


if __name__ == "__main__":
    if sys.argv[1:] == ["--renew"]:
        renew()
    else:
        main()
