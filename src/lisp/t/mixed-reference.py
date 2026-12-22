"""Compare P01 wire modes or interleaved Repeatable Read transactions outside Suite v1."""

import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import runpy
import select
import signal

HERE = Path(__file__).resolve().parent
reference = runpy.run_path(str(HERE / "workload-reference.py"))
memory = reference["memory"]
OPTIONS, = (args for _, case, args in reference["cases"]() if case == "mixed_serial")
KEY_STRIDE = 16
STEPS = OPTIONS.repeat * 16
NAME = "P01.mixed"
MODES = ("serial", "pipeline", "batch")
RECOVERY_POINTS = ("after-page-images", "after-wal-flush", "acknowledged")
if len(RECOVERY_POINTS) != OPTIONS.runs:
    raise ValueError("P01 mixed requires one recovery point per sample")


def configuration(mode, *, async_commit=False):
    """Workers are logical key partitions visited serially by one connection."""
    workload = dict(rows=OPTIONS.rows, repeat=OPTIONS.repeat, workers=memory["CLIENT_COUNT"], mode=mode)
    if async_commit:
        workload.update(synchronous_commit="off", setup_synchronous_commit="on")
    return workload


def transaction(conn, key, mode, *, await_commit=True):
    statements = ("BEGIN", f"SELECT id FROM items WHERE id={key}",
                  f"UPDATE items SET grp=grp+1 WHERE id={key}", "COMMIT")
    value = str(key).encode()
    responses = [[(b"C", b"BEGIN\0")],
                 [(b"T", None), (b"D", b"\0\1" + len(value).to_bytes(4, "big") + value),
                  (b"C", b"SELECT 1\0")],
                 [(b"C", b"UPDATE 1\0")], [(b"C", b"COMMIT\0")]]
    if mode == "batch":
        statements = (";".join(statements),)
        responses = [[frame for group in responses for frame in group]]
    for group in responses[:-1]:
        group.append((b"Z", b"T"))
    responses[-1].append((b"Z", b"I"))
    if not await_commit:
        # A paused COMMIT withholds the entire final simple-query response.
        responses[-1].clear()

    def receive(group):
        for kind, body in group:
            actual, data = conn.receive()
            # RowDescription includes a server-specific relation OID.
            if actual != kind or (body is not None and data != body):
                raise ValueError(f"{mode} key {key} expected {(kind, body)}, got {(actual, data)}")

    for sql, group in zip(statements, responses, strict=True):
        conn.send(b"Q", sql.encode() + b"\0")
        if mode != "pipeline":
            receive(group)
    if mode == "pipeline":
        for group in responses:
            receive(group)


def measure(conn, server, sample, mode, *, async_commit=False):
    pid = server.process.pid if server else int(conn.query("SELECT pg_backend_pid()")[0][0])
    ready = reference["support"]["rss_status"](pid)[1]
    if conn.query("SHOW synchronous_commit") != [["on"]]:
        raise ValueError("mixed fixture requires synchronous commit")
    memory["prepare"](conn, "mixed_serial", OPTIONS.rows, reference=server is None)
    if async_commit:
        # Keep deferred fixture writes out of the first measured snapshot.
        conn.query("SET synchronous_commit=off")
        if conn.query("SHOW synchronous_commit") != [["off"]]:
            raise ValueError("asynchronous commit was not enabled")

    def exercise(connection):
        for worker in range(memory["CLIENT_COUNT"]):
            for i in range(STEPS):
                transaction(connection, i * KEY_STRIDE + worker, mode)

    record = reference["measure_record"](conn, pid, server, sample, NAME, mode, exercise,
                                         ready, configuration(mode, async_commit=async_commit), capture_wal=True)
    check_table(conn, mode)
    return record


def check_table(conn, mode, extra_updates=0):
    """Check all measured commits and any durable recovery probes on key zero."""
    def expected_row(i):
        step, worker = divmod(i, KEY_STRIDE)
        updated = step < STEPS and worker < memory["CLIENT_COUNT"]
        return [str(i), str(i % 64 + updated + (extra_updates if i == 0 else 0)), "x" * 80]

    expected = [expected_row(i) for i in range(OPTIONS.rows)]
    if conn.query("SELECT id,grp,payload FROM items ORDER BY id") != expected:
        raise ValueError(f"{mode} final table mismatch")


def repeatable_read_configuration(async_commit):
    return dict(rows=OPTIONS.rows, repeat=OPTIONS.repeat, clients=memory["CLIENT_COUNT"],
                synchronous_commit="off" if async_commit else "on", isolation="repeatable read",
                setup_synchronous_commit="on", final_lisp_drain=True)


def measure_repeatable_read(connections, server, sample, async_commit):
    """Interleave four sessions so each group takes its snapshots before any UPDATE."""
    baseline = reference["ready_processes"](connections, server)
    workload = repeatable_read_configuration(async_commit)
    first = connections[0]
    first.query("SET synchronous_commit=on")
    memory["prepare"](first, "mixed_serial", OPTIONS.rows, reference=server is None)
    policy = workload["synchronous_commit"]
    for conn in connections:
        conn.query("SET synchronous_commit=" + policy)
        if conn.query("SHOW synchronous_commit") != [[policy]]:
            raise ValueError("unexpected synchronous_commit setting")

    evidence = {}

    def exercise(_):
        for step in range(STEPS):
            base = step * KEY_STRIDE
            for worker, conn in enumerate(connections):
                key = base + worker
                conn.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
                if conn.query(f"SELECT id FROM items WHERE id={key}") != [[str(key)]]:
                    raise ValueError(f"missing Repeatable Read key {key}")
            for worker, conn in enumerate(connections):
                conn.query(f"UPDATE items SET grp=grp+1 WHERE id={base + worker}")
                conn.query("COMMIT")
        # Charge the final group to the measured interval even if the next
        # snapshot would otherwise settle its pending commits during verification.
        if server:
            response = server.control(
                "(sb-thread:with-mutex (*wal-lock*) "
                "(let ((n (getf (wal-publication-pressure-footprint) :owners))) "
                "(wal-settle-page-publications-under-lock) "
                "(assert (null *wal-pending-page-publication*)) "
                "(format t \"~%drained=~D~%\" n)))")
            match = re.search(r"^drained=(\d+)$", response, re.MULTILINE)
            if not match:
                raise ValueError(f"missing final drain confirmation: {response}")
            evidence["owners_before_final_drain"] = int(match[1])

    record = reference["measure_processes"](connections, server, baseline, sample, NAME,
                                            "repeatable_read", exercise, workload)
    record.update(evidence)
    check_table(first, "repeatable_read")
    return record


def repeatable_read_report(path, async_commit):
    name = NAME + ".repeatable_read"
    expected = {name: repeatable_read_configuration(async_commit)}
    results = reference["diagnostic_report"](path, expected, OPTIONS.runs, set(), concurrent=True)
    counts = []
    for line in path.read_text().splitlines():
        record = json.loads(line)
        if record["engine"] == "lisp":
            count = record.get("owners_before_final_drain")
            if type(count) is not int or count < 0:
                raise ValueError("missing or invalid final publication count")
            counts.append(count)
    results[name]["lisp"]["owners_before_final_drain"] = counts
    return results


class RecoveryWire:
    """Record the untimed probe's actual send and reply boundaries."""

    def __init__(self, conn):
        self.conn = conn
        self.events = ""

    def send(self, kind, body):
        self.conn.send(kind, body)
        self.events += kind.decode()

    def receive(self):
        kind, body = self.conn.receive()
        if kind == b"Z":
            self.events += "Z"
        return kind, body


def crash_in_mode(server, conn, mode, point):
    wire = RecoveryWire(conn)
    if point == "acknowledged":
        transaction(wire, 0, mode)
        server.stop(immediate=True)
    else:
        marker = server.data / f"pg_wal/test-paused-{point}"
        marker.unlink(missing_ok=True)
        server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
        transaction(wire, 0, mode, await_commit=False)
        memory["fixture"]["wait_for_file"](marker, server.process)
        if select.select([conn.socket], [], [], 0.1)[0]:
            raise ValueError(f"{mode} premature final response at {point}")
        server.stop(immediate=True)
        marker.unlink()
    return wire.events


def check_restart(server, process, mode, point, extra_updates):
    if process.returncode != -signal.SIGKILL:
        raise RuntimeError(f"{mode} expected immediate stop at {point}, got {process.returncode}")
    server.start()
    with contextlib.closing(memory["connect"](server)) as reader:
        check_table(reader, f"{mode} recovery at {point}", extra_updates)
        query = "SELECT grp FROM items WHERE id=0"
        plan = memory["explain_text"](reader, "EXPLAIN " + query)
        if "Index Scan using items_id on items" not in plan:
            raise ValueError(f"{mode} recovered index probe failed at {point}: {plan}")
        if reader.query(query) != [[str(1 + extra_updates)]]:
            raise ValueError(f"{mode} recovered index returned wrong version at {point}")


def verify_recovery(server, conn, mode, point):
    """Retain the standalone COMMIT check and replay the measured wire pattern."""
    process = server.process
    if point == "acknowledged":
        events = crash_in_mode(server, conn, mode, point)
        check_restart(server, process, mode, point, 1)
    else:
        conn.query("BEGIN")
        if conn.query("UPDATE items SET grp=grp+1 WHERE id=0 RETURNING grp") != [["2"]]:
            raise ValueError(f"{mode} recovery probe missed its row at {point}")
        memory["fixture"]["crash_during_statement"](server, conn, point, "COMMIT")
        durable = int(point == "after-wal-flush")
        check_restart(server, process, mode, point, durable)
        process = server.process
        with contextlib.closing(memory["connect"](server)) as reader:
            events = crash_in_mode(server, reader, mode, point)
        check_restart(server, process, mode, point, 2 * durable)
    process = server.process
    server.stop()
    if process.returncode != 0:
        raise RuntimeError(f"{mode} shutdown after {point} exited {process.returncode}")
    return events


def report(path, *, async_commit=False):
    expected = {NAME + "." + mode: configuration(mode, async_commit=async_commit) for mode in MODES}
    results = reference["diagnostic_report"](path, expected, OPTIONS.runs, set(), wal=True)
    for line in path.read_text().splitlines():
        record = json.loads(line)
        if type(record["sample"]) is not int:
            raise ValueError("mixed sample must be an integer")
        if async_commit:
            if "recovery" in record or "recovery_io" in record:
                raise ValueError("asynchronous sample cannot claim crash recovery")
        elif record["engine"] == "lisp":
            point = RECOVERY_POINTS[record["sample"] - 1]
            if record.get("recovery") != point:
                raise ValueError(f"{record['phase']} missing recovery check for {point}")
            prefix = {"serial": "QZQZQZQ", "pipeline": "QQQQZZZ", "batch": "Q"}[record["phase"]]
            expected_io = prefix + ("Z" if point == "acknowledged" else "")
            if record.get("recovery_io") != expected_io:
                raise ValueError(f"{record['phase']} wrong recovery message boundaries for {point}")
    for result in results.values():
        result["cpu"]["scope"] = "One C session backend versus all Lisp server threads"
        if async_commit:
            result["synchronous_commit"] = "off"
        else:
            result["lisp"]["recovery"] = list(RECOVERY_POINTS)
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--postgres-bin", type=Path)
    action.add_argument("--report", type=Path, metavar="JSONL")
    parser.add_argument("--async-commit", action="store_true",
                        help="measure or report synchronous_commit=off with final row checks only")
    parser.add_argument("--repeatable-read", action="store_true",
                        help="interleave four sessions with final row checks and no crash probes")
    args = parser.parse_args()
    if args.report:
        summarize = repeatable_read_report if args.repeatable_read else report
        print(json.dumps(summarize(args.report, async_commit=args.async_commit), indent=2))
        return
    if len(os.sched_getaffinity(0)) != 1 or not __debug__:
        parser.error("pin to one CPU and enable Python assertions")
    if args.repeatable_read:
        for sample in range(1, OPTIONS.runs + 1):
            with reference["paired_servers"](args.postgres_bin, sample, memory["CLIENT_COUNT"]) as engines:
                records = [measure_repeatable_read(*engine, sample, args.async_commit) for engine in engines]
            for record in records:
                print(json.dumps(record), flush=True)
        return
    for sample, point in enumerate(RECOVERY_POINTS, 1):
        for mode in MODES:
            with reference["paired_servers"](args.postgres_bin, sample) as engines:
                records = [measure(conns[0], server, sample, mode, async_commit=args.async_commit)
                           for conns, server in engines]
                if not args.async_commit:
                    for (conns, server), record in zip(engines, records, strict=True):
                        if server:
                            record["recovery_io"] = verify_recovery(server, conns[0], mode, point)
                            record["recovery"] = point
            for record in records:
                print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
