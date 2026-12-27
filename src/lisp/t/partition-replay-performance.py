"""Replay a fixed, already received RANGE workload on two native standbys."""

import argparse
from contextlib import closing, contextmanager
import json
import os
from pathlib import Path
import re
import runpy
import socket
import subprocess
import tempfile

from partitioning import Connection, c_server, fixture, owned_server, wait_for
from control_client import ControlClient


HERE = fixture["LISP"] / "t"
perf = runpy.run_path(str(HERE / "partition-performance.py"))
reference = perf["reference"]
support = reference["support"]
backup = runpy.run_path(str(HERE / "partition-recovery.py"))["backup"]


@contextmanager
def c_standby(binaries, source):
    with tempfile.TemporaryDirectory(prefix="range-replay-") as root:
        data = Path(root) / "standby"
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            port = reservation.getsockname()[1]
        subprocess.run([binaries / "pg_basebackup", "-D", data, "-h", "127.0.0.1", "-p", str(source),
                        "-U", "postgres", "-R", "-X", "stream", "-c", "fast"], check=True)
        cmd = [binaries / "pg_ctl", "-D", data, "-w"]
        try:
            subprocess.run(cmd + ["-l", Path(root) / "pg.log", "-o", f"-p {port} -h 127.0.0.1", "start"],
                           check=True, stdout=subprocess.DEVNULL)
            with closing(Connection(port)) as receiver:
                yield receiver
        finally:
            if subprocess.run(cmd + ["status"], capture_output=True).returncode == 0:
                subprocess.run(cmd + ["stop", "-m", "fast"], check=True, stdout=subprocess.DEVNULL)


def populate(source, key_type, count, rows):
    perf["seed_scans"](source, key_type, count, rows)
    source.query("CREATE UNIQUE INDEX events_idx ON events(k)")


def verify(receiver, key_type, count, rows):
    assert receiver.query("SELECT count(*) FROM events") == [[str(rows)]]
    assert receiver.query("SELECT count(*) FROM pg_inherits WHERE inhparent='events_idx'::regclass") == [[str(count)]]
    key = perf["key_literal"](key_type, rows-1)
    assert receiver.query(f"SELECT tableoid::regclass,payload FROM events WHERE k={key}") == [
        [f"leaf{count-1}", "x" * (127 if key_type == "timestamptz" else 8)]]


def standby_ready(pid):
    """Start a new RSS high-water mark with all input durable and replay paused."""
    Path(f"/proc/{pid}/clear_refs").write_text("5")
    return support["rss_status"](pid)[1]


def measure(receiver, pid, server, sample, key_type, count, rows, ready, input_kind, input_bytes, operation):
    # Native transport files include frame headers; C reports the WAL LSN span.
    record = reference["measure_record"](
        receiver, pid, server, sample, "P17." + key_type, f"redo_{count}", operation, ready,
        dict(key_type=key_type, partitions=count, rows=rows,
             input_kind=input_kind, input_bytes=input_bytes))
    verify(receiver, key_type, count, rows)
    return record


def c_case(binaries, sample, key_type, count, rows):
    with c_server(binaries) as port, closing(Connection(port)) as writer, c_standby(binaries, port) as reader:
        [[pid]] = reader.query("SELECT pid FROM pg_stat_activity WHERE backend_type='startup'")
        reader.query("SELECT pg_wal_replay_pause()")
        writer.query("SELECT pg_create_restore_point('range_ready')")
        wait_for("C replay pause", lambda: reader.query("SELECT pg_get_wal_replay_pause_state()") == [["paused"]])
        [[start]] = writer.query("SELECT pg_current_wal_insert_lsn()")
        populate(writer, key_type, count, rows)
        [[target, size]] = writer.query("SELECT pg_current_wal_flush_lsn(), "
                                       f"pg_wal_lsn_diff(pg_current_wal_flush_lsn(),'{start}')")
        wait_for("C receive", lambda: reader.query(
            f"SELECT pg_last_wal_receive_lsn() >= '{target}'") == [["t"]])
        assert reader.query("SELECT to_regclass('events')") == [[None]]
        ready = standby_ready(pid)

        def resume(connection):
            connection.query("SELECT pg_wal_replay_resume()")
            connection.query(f"WAIT FOR LSN '{target}'")

        return measure(reader, pid, None, sample, key_type, count, rows, ready,
                       "wal_lsn_span", int(size), resume)


def lisp_case(_binaries, sample, key_type, count, rows):
    with owned_server() as source, closing(Connection(source.port)) as writer, backup(source, "redo") as standby:
        for db in (source, standby):
            db.control(f'(load "{HERE / "physical-replay-native.lisp"}")')
        counters = ControlClient(standby.control_socket, timeout=90)
        counters.control("(physical-recovery-enable-streaming)")
        with closing(Connection(standby.port)) as reader:
            [[start]] = reader.query("SELECT pg_last_wal_replay_lsn()::text")
            populate(writer, key_type, count, rows)
            path = source.root / "redo.bin"
            source.control(f'(physical-test-export-wal (parse-replication-lsn "{start}") "{path}")', timeout=60)
            counters.control(f'(physical-test-receive-file "{path}")')
            assert reader.query("SELECT pg_last_wal_replay_lsn() < pg_last_wal_receive_lsn()") == [["t"]]
            assert reader.query("SELECT oid FROM pg_class WHERE relname='events'") == []
            # Discard temporary frame storage from the file transport fixture.
            counters.control("(sb-ext:gc :full t)")
            pid = standby.process.pid
            ready = standby_ready(pid)
            measured = {}

            def resume(_connection):
                # The control thread can exit before the second /proc sample.
                # Use SBCL process CPU around the entire replay command.
                def cpu():
                    reply = counters.control(
                        "(round (* (get-internal-run-time) 1000000000) internal-time-units-per-second)")
                    return int(re.search(r"\n(\d+)\n", reply)[1])

                before = cpu()
                counters.control("(physical-recovery-replay)")
                measured["cpu_ns"] = cpu() - before

            record = measure(reader, pid, counters, sample, key_type, count, rows, ready,
                             "transport_file", path.stat().st_size, resume)
            assert reader.query("SELECT pg_last_wal_replay_lsn() = pg_last_wal_receive_lsn()") == [["t"]]
            record["sampled_cpu_ns"] = record["cpu_ns"]
            record.update(measured)
            return record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--counts", type=int, nargs="+", default=[8, 64, 256])
    parser.add_argument("--types", choices=perf["TYPES"], nargs="+", default=perf["TYPES"])
    parser.add_argument("--rows", type=int, default=65536)
    parser.add_argument("--samples", type=int, default=3)
    args = parser.parse_args()
    if not __debug__ or len(os.sched_getaffinity(0)) != 1:
        parser.error("pin to one CPU and enable assertions")
    if min(*args.counts, args.samples, args.rows) < 1 or any(args.rows % n for n in args.counts):
        parser.error("positive sample and partition counts must cover whole leaves")
    for sample in range(1, args.samples + 1):
        engines = (c_case, lisp_case) if sample % 2 else (lisp_case, c_case)
        for key_type in args.types:
            for count in args.counts:
                records = [run(args.postgres_bin.resolve(), sample, key_type, count, args.rows) for run in engines]
                for record in records:
                    print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
