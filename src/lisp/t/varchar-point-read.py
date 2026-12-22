"""Compare warmed serial or pipelined primary-key lookups on pg-lisp and PostgreSQL C."""

import argparse
import base64
import hashlib
import json
import random
import runpy
import struct
import uuid
from itertools import islice
from pathlib import Path


HERE = Path(__file__).resolve().parent
FIXTURE = runpy.run_path(str(HERE / "hash-join-fixed-width.py"))
MEMORY = FIXTURE["MEMORY"]
RESOURCES = runpy.run_path(str(HERE / "foreign-key-performance.py"))
rss_status = RESOURCES["rss_status"]
from parking_wire import WireError

SELECT = "SELECT payload FROM idempotency_keys WHERE k = "
PARAMETER_OIDS = {"varchar(127)": 1043, "text": 25, "int4": 23, "int8": 20, "uuid": 2950}
STATEMENT = b"point_read\0"


def key_for(row, args):
    if args.key_type == "int4":
        return str(row)
    if args.key_type == "int8":
        return str((1 << 62) + row)
    digest = hashlib.shake_256(b"pg-lisp-point-read-v1" + struct.pack("!Q", row)).digest(98)
    if args.key_type == "uuid":
        return str(uuid.UUID(bytes=digest[:8] + struct.pack("!Q", row)))
    length = args.min_length + int.from_bytes(digest[:2], "big") % (args.max_length - args.min_length + 1)
    prefix = base64.urlsafe_b64encode(digest[2:]).decode("ascii")
    marker = "é€😀" if args.multibyte else ""
    return prefix[:length - 16 - len(marker)] + marker + f"{row:016x}"


def frame(kind, body):
    return kind + struct.pack("!I", len(body) + 4) + body


def collect(connection, completion=None):
    rows = []
    error = None
    while True:
        kind, body = connection.receive()
        if kind == b"D":
            rows.append(connection.data_row(body))
        elif kind == b"E":
            error = connection.error_fields(body)
        elif completion is not None and (kind, body) == completion:
            completion = None
        elif kind == b"Z":
            if error is not None:
                raise RuntimeError(error)
            assert completion is None, completion
            return rows


def prepare(connection, key_type):
    query = (SELECT + "$1").encode("ascii") + b"\0"
    parameter_oid = PARAMETER_OIDS[key_type]
    connection.socket.sendall(frame(b"P", STATEMENT + query + struct.pack("!HI", 1, parameter_oid))
                              + frame(b"S", b""))
    assert collect(connection, (b"1", b"")) == []


def operation(key, prepared):
    if not prepared:
        return frame(b"Q", (SELECT + f"'{key}'").encode("utf-8") + b"\0")
    value = key.encode("utf-8")
    bind = b"\0" + STATEMENT + struct.pack("!HHI", 0, 1, len(value)) + value + bytes(2)
    return frame(b"B", bind) + frame(b"E", bytes(5)) + frame(b"S", b"")


def make_reads(args, misses=False, warmup=False):
    rng = random.Random(263821 + 2 * misses + warmup)
    for _ in range(args.reads):
        row = rng.randrange(args.rows) + (args.rows if misses else 0)
        key = key_for(row, args)
        yield operation(key, args.prepared), [] if misses else [[str(row)]]


def read_batches(commands, depth):
    """Keep each Sync and queue one expected reply per lookup, including the final short batch."""
    if depth == 1:
        yield from commands
        return
    commands = iter(commands)
    while batch := list(islice(commands, depth)):
        request = b"".join(data for data, _ in batch)
        for _, expected in batch:
            yield request, expected
            request = None  # The remaining replies are already in flight.


def verify_reads(connection, commands, check_completion=False):
    for request, expected in commands:
        if request is not None:
            connection.socket.sendall(request)
        completion = (b"C", b"SELECT 1\0" if expected else b"SELECT 0\0") if check_completion else None
        actual = collect(connection, completion)
        assert actual == expected, (actual, expected, request)


def verify_prepared_index(connection, server, key):
    if server is None:
        plan = connection.query(f"EXPLAIN EXECUTE point_read('{key}')")
        assert any("Index Scan" in line for row in plan for line in row), plan
        return
    server.control(
        "(defparameter *point-probe-original* "
        "(symbol-function 'open-btree-equal-cursor-unlocked)) "
        "(defparameter *point-probe-observed* nil) "
        "(setf (symbol-function 'open-btree-equal-cursor-unlocked) "
        "(lambda (relation key) "
        "(setf *point-probe-observed* t) "
        "(funcall *point-probe-original* relation key)))")
    try:
        verify_reads(connection, [(operation(key, True), [["0"]])])
        assert "POINT-PROBE-OBSERVED=T" in server.control(
            '(format t "POINT-PROBE-OBSERVED=~a" *point-probe-observed*)')
    finally:
        server.control("(setf (symbol-function 'open-btree-equal-cursor-unlocked) "
                       "*point-probe-original*)")


def seed(connection, args, *, keys=None, batch=500, checkpoint_batches=0):
    connection.query(f"CREATE TABLE idempotency_keys (k {args.key_type} PRIMARY KEY, payload integer NOT NULL)")
    for batch_number, start in enumerate(range(0, args.rows, batch), 1):
        stop = min(args.rows, start + batch)
        values = ",".join(f"('{keys[row] if keys is not None else key_for(row, args)}',{row})"
                          for row in range(start, stop))
        connection.query("INSERT INTO idempotency_keys VALUES " + values)
        if checkpoint_batches and stop < args.rows and batch_number % checkpoint_batches == 0:
            connection.query("CHECKPOINT")
    connection.query("ANALYZE idempotency_keys")
    assert connection.query("SELECT count(*) FROM idempotency_keys") == [[str(args.rows)]]


def verify_constraints(connection, key, key_type):
    failures = [(key, "23505")]
    if key_type == "varchar(127)":
        failures.append(("x" * 128, "22001"))
    for probe, expected in failures:
        try:
            connection.query(f"INSERT INTO idempotency_keys VALUES ('{probe}',-1)")
        except WireError as error:
            assert error.sqlstate == expected, error
        else:
            raise AssertionError(f"expected SQLSTATE {expected}")


def benchmark(connection, args, server=None):
    engine = "c" if server is None else "lisp"
    connection.socket.settimeout(600)
    connection.query("SET work_mem = '64kB'")
    if server is None:
        connection.query("SET max_parallel_workers_per_gather = 0")
        connection.query("SET jit = off")
        pid = int(connection.query("SELECT pg_backend_pid()")[0][0])
    else:
        pid = server.process.pid
    _, ready_rss_kib = rss_status(pid)
    print(json.dumps(dict(engine=engine, stage="seed", rows=args.rows,
                          checkpoint_batches=args.checkpoint_batches)), flush=True)
    seed(connection, args, checkpoint_batches=args.checkpoint_batches)
    key = key_for(0, args)
    verify_constraints(connection, key, args.key_type)
    plan = connection.query("EXPLAIN " + SELECT + f"'{key}'")
    check_index = args.rows >= 50_000
    if check_index:
        assert any("Index Scan" in line for row in plan for line in row), plan
    if args.prepared:
        prepare(connection, args.key_type)
        if args.key_type == "varchar(127)":
            verify_reads(connection, [(operation("x" * 128, True), [])])
    verify_reads(connection, read_batches(make_reads(args, warmup=True), args.pipeline_depth))
    for misses in (False, True):
        batches = list(read_batches(make_reads(args, misses=misses), args.pipeline_depth))
        verify_reads(connection, batches, check_completion=True)
        for sample in range(args.samples):
            def run():
                verify_reads(connection, batches)

            if server is None or args.skip_allocation:
                # Short C batches span only a few process CPU ticks. Keep the
                # process reading alongside the per-thread scheduler counters.
                before, _, _ = RESOURCES["resources"](pid)
                result = FIXTURE["measure_c"](pid, run)
                after, _, _ = RESOURCES["resources"](pid)
                result["server_cpu_ns"] = RESOURCES["server_cpu_delta_ns"](before, after)
            else:
                profile = args.profile if not misses and sample == 0 else None
                result = MEMORY["measure"](server, run, profile)
            peak_kib, _ = rss_status(pid)
            print(json.dumps(dict(engine=engine, key_type=args.key_type, prepared=args.prepared, misses=misses,
                                  ready_rss_kib=ready_rss_kib, peak_after_kib=peak_kib,
                                  peak_growth_kib=peak_kib - ready_rss_kib,
                                  rows=args.rows, reads=args.reads, sample=sample, pipeline_depth=args.pipeline_depth,
                                  checkpoint_batches=args.checkpoint_batches,
                                  lengths=([args.min_length, args.max_length]
                                           if args.key_type in ("varchar(127)", "text") else None),
                                  multibyte=args.multibyte, literal_plan=plan, **result)),
                  flush=True)
    if args.prepared and check_index:
        # Inspect the warmed statement after recording RSS. The Lisp probe
        # instruments the cursor through a separate control connection.
        verify_prepared_index(connection, server, key)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-bin", type=Path)
    parser.add_argument("--engine", choices=("both", "c", "lisp"), default="both")
    parser.add_argument("--engine-root", type=Path, default=HERE.parents[2])
    parser.add_argument("--key-type", choices=PARAMETER_OIDS, default="varchar(127)")
    parser.add_argument("--rows", type=int, default=1_000_000)
    parser.add_argument("--checkpoint-batches", type=int, default=0,
                        help="checkpoint between groups of this many 500-row seed batches (0 disables)")
    parser.add_argument("--reads", type=int, default=20_000)
    parser.add_argument("--pipeline-depth", type=int, default=1,
                        help="lookups sent before draining replies, each with its own transaction (default 1)")
    parser.add_argument("--samples", type=int, default=5)
    allocation = parser.add_mutually_exclusive_group()
    allocation.add_argument("--profile", type=Path, help="write an allocation profile for the first Lisp hit batch")
    allocation.add_argument("--skip-allocation", action="store_true",
                            help="time both engines without allocation snapshots or forced GC")
    parser.add_argument("--min-length", type=int, default=60)
    parser.add_argument("--max-length", type=int, default=127)
    parser.add_argument("--multibyte", action="store_true",
                        help="include two-, three- and four-byte UTF-8 characters in each string key")
    parser.add_argument("--prepared", action=argparse.BooleanOptionalAction, default=True)
    args = parser.parse_args()
    if args.checkpoint_batches < 0:
        parser.error("checkpoint batch interval must be nonnegative")
    if min(args.rows, args.reads, args.samples) <= 0:
        parser.error("row, read, and sample counts must be positive")
    # Bound outstanding bytes since this blocking client sends the whole batch before reading.
    if not 1 <= args.pipeline_depth <= 128:
        parser.error("pipeline depth must be between 1 and 128")
    if not 16 <= args.min_length <= args.max_length <= 127:
        parser.error("lengths must satisfy 16 <= minimum <= maximum <= 127")
    if args.multibyte and (args.key_type not in ("varchar(127)", "text") or args.min_length < 19):
        parser.error("--multibyte requires varchar(127) or text with at least 19 characters")
    if args.engine != "lisp":
        if args.reference_bin is None:
            parser.error("--reference-bin is required when running PostgreSQL C")
        with FIXTURE["REFERENCE"](args.reference_bin) as connection:
            benchmark(connection, args)
    if args.engine != "c":
        MEMORY["OwnedLisp"].start.__globals__["LISP"] = args.engine_root.resolve() / "src/lisp"
        with FIXTURE["lisp_connection"]() as (server, connection):
            benchmark(connection, args, server)


if __name__ == "__main__":
    main()
