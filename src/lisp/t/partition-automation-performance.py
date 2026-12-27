"""Compare automatic RANGE creation with C DDL and ANALYZE on RAM."""

import argparse
from contextlib import closing
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import runpy
import time

from interop.control_client import ControlClient
from partitioning import (Connection, PARTITION_ACTION_PAUSE, c_server, owned_server,
                          selected_partition_job)


HERE = Path(__file__).resolve().parent
reference = runpy.run_path(str(HERE / "workload-reference.py"))


def bound(kind, day, offset):
    value = day + timedelta(days=offset)
    if kind == "bigint":
        return str(int(value.timestamp()))
    suffix = "+00" if kind == "timestamptz" else ""
    return f"'{value:%Y-%m-%d} 00:00:00{suffix}'"


def create_leaf(client, parent, index, kind, day):
    child = f"{parent}_{'m' + str(-index) if index < 0 else index}"
    client.query(
        f"CREATE TABLE {child} PARTITION OF {parent} "
        f"FOR VALUES FROM ({bound(kind, day, index)}) "
        f"TO ({bound(kind, day, index + 1)})"
    )


def reset_peak(pid):
    """Use a fresh high-water mark for each workload, including idle samples."""
    Path(f"/proc/{pid}/clear_refs").write_text("5")
    return reference["support"]["rss_status"](pid)[1]


class WorkloadMeasurement:
    """Track action windows and growth from ready through each verified result."""

    def __init__(self, client, pid, counters):
        self.client, self.pid, self.counters = client, pid, counters
        self.ready = self.peak = reset_peak(pid)

    def measure(self, name, phase, operation, workload):
        # Keep setup and the preceding idle interval before resetting this window.
        self.peak = max(self.peak, reference["support"]["rss_status"](self.pid)[0])
        return reference["measure_record"](self.client, self.pid, self.counters, 1, name,
                                           phase, operation, reset_peak(self.pid), workload)

    def report(self, record):
        # Close paired records after SQL verification and before the Lisp-only idle sample.
        self.peak = max(self.peak, record["peak_after_kib"],
                        reference["support"]["rss_status"](self.pid)[0])
        record.update(cumulative_ready_rss_kib=self.ready, cumulative_peak_kib=self.peak,
                      cumulative_peak_growth_kib=self.peak - self.ready)
        print(json.dumps(record), flush=True)


def catalog_bounds(client, parent):
    return sorted(client.query(
        "SELECT pg_get_expr(c.relpartbound, c.oid) FROM pg_class c "
        "JOIN pg_inherits i ON i.inhrelid=c.oid "
        f"WHERE i.inhparent='{parent}'::regclass"
    ))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", required=True, type=Path)
    parser.add_argument("--counts", nargs="+", type=int, default=[8, 64, 128])
    parser.add_argument("--indexed-payload", action="store_true")
    args = parser.parse_args()
    if not __debug__ or any(count < 1 for count in args.counts):
        parser.error("assertions must be enabled and counts must be positive")

    day = datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
    with c_server(args.postgres_bin.resolve()) as c_port, owned_server() as l_server:
        with closing(Connection(c_port)) as c, closing(Connection(l_server.port)) as l:
            c.query("SET TIME ZONE 'UTC'")
            l.query("SET TIME ZONE 'UTC'")
            [c_pid], _ = reference["ready_processes"]([c], None)
            [l_pid], _ = reference["ready_processes"]([l], l_server)
            counters = ControlClient(l_server.control_socket)
            counters.control(f'(load "{HERE / "partition-automation-observe.lisp"}")')
            c_run = WorkloadMeasurement(c, c_pid, None)
            lisp_run = WorkloadMeasurement(l, l_pid, counters)
            for kind in ("bigint", "timestamp", "timestamptz"):
                for count in args.counts:
                    suffix = "idx" if args.indexed_payload else "plain"
                    c_parent = f"ca_{kind}_{count}_{suffix}"
                    l_parent = f"la_{kind}_{count}_{suffix}"
                    for client, parent in ((c, c_parent), (l, l_parent)):
                        columns = f"k {kind}, payload varchar(127)"
                        client.query(f"CREATE TABLE {parent}({columns}) PARTITION BY RANGE(k)")
                        for index in range(-count, 0):
                            create_leaf(client, parent, index, kind, day)
                        if args.indexed_payload:
                            client.query(f"CREATE INDEX {parent}_payload_idx ON {parent}(payload)")
                            payload = "x" * 127
                            for index in range(-count, 0):
                                client.query(
                                    f"INSERT INTO {parent} VALUES ({bound(kind, day, index)}, "
                                    f"'{payload}')"
                                )
                    stride = "86400::bigint" if kind == "bigint" else "interval '1 day'"
                    l.query(
                        f"SELECT configure_partition_maintenance('{l_parent}'::regclass, "
                        f"{bound(kind, day, 0)}::{kind}, {stride}, 1)"
                    )
                    resume = l_server.data / "pg_wal" / f"test-resume-{PARTITION_ACTION_PAUSE}"

                    def c_batch(client):
                        for index in (0, 1):
                            create_leaf(client, c_parent, index, kind, day)
                        for index in (0, 1):
                            client.query(f"ANALYZE {c_parent}_{index}")

                    def l_batch(client):
                        resume.touch()
                        reply = counters.control(
                            f'(wait-for-partition-work "{l_parent}" {count} 2)', timeout=35)
                        assert "T" in reply.splitlines(), reply

                    workload = dict(key_type=kind, leaves=count, create=2,
                                    analyze=2, indexed_ascii127=args.indexed_payload)
                    phase = f"{kind}_{count}_{suffix}"
                    with selected_partition_job(l_server, l, l_parent):
                        c_result = c_run.measure("P18.automation", phase, c_batch, workload)
                        l_result = lisp_run.measure("P18.automation", phase, l_batch, workload)
                    expected = catalog_bounds(c, c_parent)
                    assert len(expected) == count + 2
                    assert catalog_bounds(l, l_parent) == expected
                    assert l.query(
                        "SELECT work_performed, pending_analyze "
                        f"FROM partition_maintenance_status('{l_parent}'::regclass)"
                    ) == [["2", "0"]]
                    assert l.query(
                        "SELECT count(*) FROM pg_stat_user_tables s "
                        "JOIN pg_inherits i ON s.relid=i.inhrelid "
                        f"WHERE i.inhparent='{l_parent}'::regclass "
                        "AND s.autoanalyze_count > 0"
                    ) == [["2"]]
                    c_run.report(c_result)
                    lisp_run.report(l_result)
                    if count == args.counts[-1]:
                        idle = lisp_run.measure(
                            "P18.automation.idle", phase, lambda client: time.sleep(1.1),
                            dict(key_type=kind, leaves=count,
                                 indexed_ascii127=args.indexed_payload),
                        )
                        lisp_run.report(idle)
                    l.query(
                        f"SELECT configure_partition_automation('{l_parent}'::regclass, false)"
                    )


if __name__ == "__main__":
    main()
