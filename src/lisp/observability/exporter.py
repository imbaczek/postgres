"""Read pg-lisp statistics over SQL and expose Prometheus text or StatsD gauges.

Use libpq's PG* environment for the local postgres account. Suppressing
the scrape's own statement samples requires a superuser. Only the operator sets
the target. Neither a request nor a database value supplies a metric name,
label value, SQL fragment or destination. See ../OBSERVABILITY.md.
"""

import argparse
from collections import Counter
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, HTTPServer
import math
import socket
import sys
from threading import Thread
import time

import psycopg


LOOPBACK = "127.0.0.1"
STATES = {
    "active": "active", "idle": "idle", "starting": "starting",
    "idle in transaction": "idle_in_transaction",
    "idle in transaction (aborted)": "idle_aborted",
}
WAIT_TYPES = {"Lock": "lock", "LWLock": "lwlock", "IO": "io", "Client": "client",
              "IPC": "ipc", None: "none"}


@dataclass(frozen=True)
class Metric:
    name: str
    value: int | float
    help: str
    kind: str = "gauge"
    label: tuple[str, str] | None = None


def activity(db):
    """Bound cardinality and exclude the connection performing the scrape."""
    states, waits = Counter(), Counter()
    for state, wait in db.execute(
        "SELECT state, wait_event_type FROM pg_catalog.pg_stat_activity "
        "WHERE pid <> pg_catalog.pg_backend_pid()"
    ):
        states[STATES.get(state, "other")] += 1
        if state == "active":
            waits[WAIT_TYPES.get(wait, "other")] += 1
    for label in (*STATES.values(), "other"):
        yield Metric("sessions", states[label], "Other sessions by current state.",
                     label=("state", label))
    for label in (*WAIT_TYPES.values(), "other"):
        yield Metric("active_sessions", waits[label], "Active sessions by reported wait type.",
                     label=("wait", label))


def wal(db):
    """LSNs include padding. Positions can move backward across changes of timeline."""
    recovery, = db.execute("SELECT pg_catalog.pg_is_in_recovery()").fetchone()
    yield Metric("in_recovery", int(recovery), "Whether recovery is in progress.")
    if recovery:
        receive, replay = db.execute(
            "SELECT pg_catalog.pg_wal_lsn_diff(pg_catalog.pg_last_wal_receive_lsn(), '0/0'::pg_lsn), "
            "pg_catalog.pg_wal_lsn_diff(pg_catalog.pg_last_wal_replay_lsn(), '0/0'::pg_lsn)"
        ).fetchone()
        if replay is not None:
            yield Metric("wal_replay_position_bytes", int(replay), "Replay LSN in bytes.")
        if receive is not None and replay is not None:
            yield Metric("wal_replay_gap_bytes", max(0, int(receive - replay)),
                         "WAL flushed by the receiver and still awaiting replay, when both positions are known.")
    else:
        insert, flush = db.execute(
            "SELECT pg_catalog.pg_wal_lsn_diff(pg_catalog.pg_current_wal_insert_lsn(), '0/0'::pg_lsn), "
            "pg_catalog.pg_wal_lsn_diff(pg_catalog.pg_current_wal_flush_lsn(), '0/0'::pg_lsn)"
        ).fetchone()
        yield Metric("wal_insert_position_bytes", int(insert), "Insert LSN in bytes, including padding.")
        yield Metric("wal_flush_gap_bytes", max(0, int(insert - flush)),
                     "Inserted WAL ahead of flush, sampled at two instants.")


# Totals can decrease on eviction or targeted reset. Do not apply rate() to them.
RETAINED = {
    "calls": "Successful executions",
    "rows": "Rows returned or affected",
    "execution_errors": "Execution failures excluding cancellations",
    "execution_cancellations": "Canceled executions",
    "relation_reads": "Relation pages read",
    "clean_cache_hits": "Clean page cache hits",
    "relation_writes": "Relation pages written",
    "spill_read_bytes": "Spill bytes read",
    "spill_written_bytes": "Spill bytes written",
    "wal_records": "WAL records",
    "wal_bytes": "WAL bytes",
}


def statements(db, pressure_only=False):
    """Report occupancy across all entries and work for retained top-level entries."""
    sql = ("SELECT * FROM pg_catalog.pg_lisp_stat_statement_pressure" if pressure_only else
           "SELECT * FROM pg_catalog.pg_lisp_stat_statement_shards")
    cursor = db.execute(sql)
    rows = cursor.fetchall()
    yield Metric("statements_enabled", int(bool(rows)), "Whether statement collection is enabled.")
    yield Metric("statement_totals_collected", int(bool(rows) and not pressure_only),
                 "Whether this sample includes retained execution totals.")
    if not rows:
        return
    columns = {field.name: values for field, values in zip(cursor.description, zip(*rows))}
    totals = {key: sum(values) for key, values in columns.items()}
    yield Metric("statement_entries", totals["entries"], "Retained statement entries.")
    yield Metric("statement_capacity", totals["capacity"], "Maximum retained statement entries.")
    peak = max(used / limit for used, limit in zip(columns["entries"], columns["capacity"]))
    yield Metric("statement_max_shard_fill_ratio", peak, "Entry occupancy of the fullest shard.")
    yield Metric("statement_text_bytes", totals["text_bytes"], "Charged statement text bytes.")
    yield Metric("statement_text_budget_bytes", totals["text_budget"], "Statement text budget.")
    # A reset can fall between shards, so this sum is not a single resettable counter.
    yield Metric("statement_evictions", totals["evictions"], "Evictions across sampled shards.")
    if pressure_only:
        return
    yield Metric("retained_execution_seconds", totals["total_exec_time"] / 1000,
                 "Execution time of retained top-level statements.")
    for key, help_text in RETAINED.items():
        yield Metric("retained_" + key, totals[key], help_text + " for retained top-level statements.")


def collect(db, pressure_only=False):
    db.execute("SET pg_stat_statements.track TO 'none'")
    db.execute("SET statement_timeout = '2s'")
    db.execute("SET search_path TO pg_catalog")
    gc_ms, allocated, heap = db.execute(
        "SELECT gc_cpu_time_ms, allocated_bytes, dynamic_heap_bytes "
        "FROM pg_catalog.pg_lisp_runtime_stats"
    ).fetchone()
    yield Metric("gc_cpu_seconds_total", gc_ms / 1000, "SBCL process GC CPU time.", "counter")
    yield Metric("allocated_bytes_total", allocated, "SBCL process bytes consed.", "counter")
    yield Metric("dynamic_heap_bytes", heap, "Current SBCL dynamic space usage.")
    yield from activity(db)
    yield from wal(db)
    yield from statements(db, pressure_only)


def read_sql(pressure_only=False):
    with psycopg.connect(autocommit=True, application_name="pg_lisp_exporter",
                         connect_timeout=3) as db:
        return list(collect(db, pressure_only))


class Collector:
    """Bound the caller's wait and allow only one SQL collection in flight.

    The HTTP server and push loop both call scrape serially. A timed-out
    worker can still be in libpq. Do not enqueue more work or serve its
    late result. The next request after it exits takes a fresh sample.
    """

    def __init__(self, read, timeout=6):
        self.read = read
        self.timeout = timeout
        self.pending = None

    def read_with_deadline(self):
        if self.pending is not None and self.pending.is_alive():
            raise TimeoutError()

        # Keep this result private to this request. A stalled libpq call must
        # neither block a one-shot command at exit nor replace a newer sample.
        result = None

        def run():
            nonlocal result
            try:
                result = self.read()
            except Exception as error:
                result = error

        self.pending = Thread(target=run, daemon=True)
        self.pending.start()
        self.pending.join(self.timeout)
        if self.pending.is_alive():
            raise TimeoutError()
        if isinstance(result, Exception):
            raise result
        return result

    def scrape(self):
        started = time.monotonic()
        try:
            samples = self.read_with_deadline()
            samples.append(Metric("last_success_timestamp_seconds", time.time(),
                                  "Unix time of the last successful collection."))
            up = 1
        except (psycopg.Error, TimeoutError) as error:
            # libpq diagnostics can contain connection details.
            print(f"pg-lisp scrape failed ({type(error).__name__})", file=sys.stderr)
            samples, up = [], 0
        return [Metric("up", up, "Whether the exporter could read all database statistics."),
                Metric("scrape_duration_seconds", time.monotonic() - started,
                       "Time to connect and collect statistics."), *samples]


def prometheus(samples):
    """Keep HELP, TYPE and all labeled samples of a family together."""
    families = {}
    for sample in samples:
        families.setdefault("pg_lisp_" + sample.name, []).append(sample)
    lines = []
    for name, group in families.items():
        lines.extend((f"# HELP {name} {group[0].help}", f"# TYPE {name} {group[0].kind}"))
        for sample in group:
            label = ""
            if sample.label:
                key, value = sample.label
                label = f'{{{key}="{value}"}}'
            lines.append(f"{name}{label} {sample.value}")
    return ("\n".join(lines) + "\n").encode("ascii")


def push(samples, port):
    """Send absolute readings. StatsD counters would add each snapshot again."""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
        for sample in samples:
            suffix = "." + sample.label[1] if sample.label else ""
            line = f"pg_lisp.{sample.name}{suffix}:{sample.value}|g"
            sender.sendto(line.encode("ascii"), (LOOPBACK, port))


class Handler(BaseHTTPRequestHandler):
    timeout = 5

    def do_GET(self):
        if self.path != "/metrics":
            self.send_error(404)
            return
        body = prometheus(self.server.collector.scrape())
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--serve", type=int, nargs="?", const=9188, metavar="PORT",
                       help="serve /metrics on loopback (default 9188)")
    modes.add_argument("--statsd", type=int, nargs="?", const=8125, metavar="PORT",
                       help="send a gauge snapshot to loopback UDP (default 8125)")
    parser.add_argument("--interval", type=float, help="repeat StatsD pushes every N seconds")
    parser.add_argument("--pressure-only", action="store_true",
                        help="skip the retained statement scan, keeping occupancy and evictions")
    args = parser.parse_args()
    if args.interval is not None and (args.statsd is None or not math.isfinite(args.interval)
                                      or args.interval <= 0):
        parser.error("--interval requires --statsd and a positive finite duration")
    if args.serve is not None and not 0 <= args.serve <= 65535:
        parser.error("invalid listen port")
    if args.statsd is not None and not 1 <= args.statsd <= 65535:
        parser.error("invalid StatsD port")
    collector = Collector(lambda: read_sql(args.pressure_only))
    if args.serve is not None:
        with HTTPServer((LOOPBACK, args.serve), Handler) as http:
            http.collector = collector
            print(f"http://{LOOPBACK}:{http.server_port}/metrics", flush=True)
            http.serve_forever()
            return 0
    while True:
        samples = collector.scrape()
        if args.statsd is None:
            sys.stdout.buffer.write(prometheus(samples))
        else:
            push(samples, args.statsd)
        if args.interval is None:
            return 0 if samples[0].value else 1
        time.sleep(args.interval)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        pass
