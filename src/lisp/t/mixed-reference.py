"""Compare P01 serial transactions across simple-query message boundaries outside Suite v1."""

import argparse
import json
import os
from pathlib import Path
import runpy

HERE = Path(__file__).resolve().parent
reference = runpy.run_path(str(HERE / "workload-reference.py"))
memory = reference["memory"]
OPTIONS, = (args for _, case, args in reference["cases"]() if case == "mixed_serial")
NAME = "P01.mixed"
MODES = ("serial", "pipeline", "batch")


def configuration(mode):
    """Workers are logical key partitions visited serially by one connection."""
    return dict(rows=OPTIONS.rows, repeat=OPTIONS.repeat, workers=memory["CLIENT_COUNT"], mode=mode)


def transaction(conn, key, mode):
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


def measure(conn, server, sample, mode):
    pid = server.process.pid if server else int(conn.query("SELECT pg_backend_pid()")[0][0])
    ready = reference["support"]["rss_status"](pid)[1]
    memory["prepare"](conn, "mixed_serial", OPTIONS.rows, reference=server is None)

    def exercise(connection):
        for worker in range(memory["CLIENT_COUNT"]):
            for i in range(OPTIONS.repeat * 16):
                transaction(connection, i * 16 + worker, mode)

    record = reference["measure_record"](conn, pid, server, sample, NAME, mode, exercise,
                                         ready, configuration(mode), capture_wal=True)
    # Check the updated partitions independently of the order of execution.
    def expected_row(i):
        step, worker = divmod(i, 16)
        updated = step < OPTIONS.repeat * 16 and worker < memory["CLIENT_COUNT"]
        return [str(i), str(i % 64 + updated), "x" * 80]

    expected = [expected_row(i) for i in range(OPTIONS.rows)]
    if conn.query("SELECT id,grp,payload FROM items ORDER BY id") != expected:
        raise ValueError(f"{mode} final table mismatch")
    return record


def report(path):
    expected = {NAME + "." + mode: configuration(mode) for mode in MODES}
    results = reference["diagnostic_report"](path, expected, OPTIONS.runs, set(), wal=True)
    for result in results.values():
        result["cpu"]["scope"] = "One C session backend versus all Lisp server threads"
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--postgres-bin", type=Path)
    action.add_argument("--report", type=Path, metavar="JSONL")
    args = parser.parse_args()
    if args.report:
        print(json.dumps(report(args.report), indent=2))
        return
    if len(os.sched_getaffinity(0)) != 1 or not __debug__:
        parser.error("pin to one CPU and enable Python assertions")
    for sample in range(1, OPTIONS.runs + 1):
        for mode in MODES:
            with reference["paired_servers"](args.postgres_bin, sample) as engines:
                records = [measure(conns[0], server, sample, mode) for conns, server in engines]
            for record in records:
                print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
