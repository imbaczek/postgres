"""Measure one bounded RANGE scheduler turn at a time against foreground reads."""

import argparse
from contextlib import closing
import json
from math import ceil
from pathlib import Path
import time

from interop.control_client import ControlClient
from partitioning import Connection, owned_server


HERE = Path(__file__).resolve().parent
PROBE = HERE / "partition-automation-observe.lisp"


def setup(db, parents, origin):
    """Start with an expired witness and an active one per parent, one future cell missing."""
    names = {}
    db.query("BEGIN")
    for number in range(parents):
        name = f"work_{number}"
        db.query(f"CREATE TABLE {name}(k bigint, witness integer) PARTITION BY RANGE(k)")
        for index, suffix in ((-1, "old"), (0, "active")):
            start = origin + index * 3600
            db.query(f"CREATE TABLE {name}_{suffix} PARTITION OF {name} "
                     f"FOR VALUES FROM ({start}) TO ({start + 3600})")
        db.query(f"INSERT INTO {name} VALUES ({origin - 1}, -1), ({origin}, {number})")
        db.query(f"SELECT configure_partition_maintenance("
                 f"'{name}'::regclass, {origin}::bigint, 3600::bigint, 1)")
        db.query(f"SELECT configure_partition_retention('{name}'::regclass, 0, 'detach')")
    db.query("COMMIT")
    for number in range(parents):
        name = f"work_{number}"
        [[oid]] = db.query(f"SELECT '{name}'::regclass::oid")
        names[int(oid)] = name
    [[occupied]] = db.query(
        "SELECT partition_name FROM plan_partition_maintenance("
        f"'work_0'::regclass, {origin}::bigint, 3600::bigint, 1, {origin}::bigint) "
        "WHERE action='create'"
    )
    db.query(f"CREATE TABLE {occupied}(k bigint)")
    return names, occupied


def status(db, name):
    [row] = db.query(
        "SELECT work_performed, pending_analyze, queue_status, retry_count, next_action "
        f"FROM partition_maintenance_status('{name}'::regclass)"
    )
    return row


def verify(db, names, origin):
    for number, name in enumerate(names.values()):
        assert status(db, name) == ["2", "0", "idle", "0", None], name
        assert db.query(f"SELECT witness FROM {name}") == [[str(number)]]
        assert db.query(f"SELECT witness FROM {name}_old") == [["-1"]]
        db.query(f"INSERT INTO {name} VALUES ({origin + 3600}, {number + 1000})")
        assert db.query(f"SELECT witness FROM {name} ORDER BY k") == [
            [str(number)], [str(number + 1000)]]


def percentile(values, pct):
    return sorted(values)[ceil(len(values) * pct / 100) - 1]


def drive(db, foreground, names, occupied, origin, control, period):
    db.query("BEGIN")
    for name in names.values():
        db.query(f"SELECT configure_partition_automation('{name}'::regclass, true)")
    control("(start-partition-observer)")
    try:
        started = time.monotonic()
        db.query("COMMIT")
        samples = []
        released = False
        waiting = set(names.values())
        deadline = started + 10 * len(names) + 35
        while waiting:
            assert time.monotonic() < deadline, sorted(waiting)
            for number, name in enumerate(names.values()):
                before = time.monotonic_ns()
                result = foreground.query(f"SELECT witness FROM {name} WHERE k={origin}")
                samples.append((time.monotonic_ns() - before) / 1e6)
                assert result == [[str(number)]], (name, result)
                time.sleep(period)
            if not released:
                state = status(db, "work_0")
                if state[2] == "paused" and int(status(db, "work_1")[0]) > 0:
                    assert state[3:] == ["1", "name_conflict"], state
                    db.query(f"DROP TABLE {occupied}")
                    released = True
            for name in tuple(waiting):
                if status(db, name) == ["2", "0", "idle", "0", None]:
                    waiting.remove(name)
        elapsed = time.monotonic() - started
        assert released
    finally:
        output = control("(stop-partition-observer)")
    turns = []
    for line in output.splitlines():
        if line.startswith("TURN "):
            _, oid, phase, age, held, count, error = line.split()
            turns.append(dict(parent=names[int(oid)], phase=phase, age_ms=int(age) / 1000,
                              held_ms=int(held) / 1000, work=int(count), error=error))
    return elapsed, samples, turns


def measure(turns, samples, parents):
    first = {}
    successful = []
    failed = []
    for turn in turns:
        first.setdefault(turn["parent"], turn["age_ms"])
        assert turn["work"] <= 1, turn
        if turn["error"] != "-":
            failed.append(turn)
        elif turn["work"]:
            successful.append(turn)
    assert len(first) == parents, first
    assert len(successful) == 2 * parents, turns
    assert all(t["held_ms"] > 0 for t in successful), successful
    assert [(t["parent"], t["error"]) for t in failed] == [("work_0", "42P07")], failed
    return dict(turns=len(turns), successes=len(successful), failures=len(failed),
                max_work=max(t["work"] for t in turns),
                first_turn_p95_ms=percentile(first.values(), 95),
                first_turn_max_ms=max(first.values()),
                longest_gate_ms=max(t["held_ms"] for t in turns),
                foreground_reads=len(samples), foreground_p95_ms=percentile(samples, 95),
                foreground_p99_ms=percentile(samples, 99))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--parents", type=int, default=24)
    parser.add_argument("--period-ms", type=float, default=5)
    args = parser.parse_args()
    if not __debug__ or args.parents < 2 or args.period_ms < 0:
        parser.error("enable assertions and use at least two parents and a nonnegative period")

    with owned_server((("max_worker_processes", "0"),)) as server, \
            closing(Connection(server.port)) as db, closing(Connection(server.port)) as foreground:
        control = ControlClient(server.control_socket).control
        control(f'(load "{PROBE}")')
        origin = int(time.time()) - 300
        names, occupied = setup(db, args.parents, origin)
        catalog = server.data / "global" / "pg_catalog.dat"
        before = catalog.stat().st_size
        elapsed, samples, turns = drive(db, foreground, names, occupied, origin,
                                        control, args.period_ms / 1000)
        after = catalog.stat().st_size
        verify(db, names, origin)
        for turn in turns:
            print(json.dumps(turn))
        print(json.dumps(dict(parents=args.parents, origin_unix_s=origin, interval_s=3600,
                              horizon=1, keep=0, retention="detach", initial_leaves=2,
                              max_worker_processes=0, maintenance_backends=1,
                              period_ms=args.period_ms, catalog_before=before, catalog_after=after,
                              elapsed_s=elapsed, **measure(turns, samples, args.parents))))


if __name__ == "__main__":
    main()
