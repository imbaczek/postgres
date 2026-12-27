"""Compare automatic temporal RANGE creation with C DDL and ANALYZE on RAM."""

import argparse
from contextlib import closing
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import runpy
import time

from interop.control_client import ControlClient
from partitioning import Connection, c_server, owned_server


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


def wait_for(predicate, timeout=30):
    deadline = time.monotonic() + timeout
    while True:
        if predicate():
            return
        assert time.monotonic() < deadline, "automatic partition work did not finish"
        time.sleep(0.1)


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
                    point = "before-partition-auto-action"
                    marker = l_server.data / "pg_wal" / f"test-paused-{point}"
                    resume = l_server.data / "pg_wal" / f"test-resume-{point}"
                    l_server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
                    l.query(
                        f"SELECT configure_partition_automation('{l_parent}'::regclass, true)"
                    )
                    wait_for(marker.exists)
                    l_server.control("(setf pg::*wal-test-pause-at* nil)")
                    parent_oid = int(l.query(
                        f"SELECT oid FROM pg_class WHERE relname='{l_parent}'"
                    )[0][0])
                    c_ready = reference["support"]["rss_status"](c_pid)[1]
                    l_ready = reference["support"]["rss_status"](l_pid)[1]
                    Path(f"/proc/{c_pid}/clear_refs").write_text("5")
                    Path(f"/proc/{l_pid}/clear_refs").write_text("5")

                    def c_batch(client):
                        for index in (0, 1):
                            create_leaf(client, c_parent, index, kind, day)
                        for index in (0, 1):
                            client.query(f"ANALYZE {c_parent}_{index}")

                    def l_batch(client):
                        resume.touch()
                        def complete():
                            state = l_server.control(
                                  "(pg::with-catalog-read-lock "
                                  "(let* ((db (gethash \"postgres\" "
                                  "(pg::catalog-databases pg::*catalog*))) "
                                  "(parent (loop for table being the hash-values of "
                                  "(pg::database-tables db) "
                                  f"when (eql (pg::pg-class-oid table) {parent_oid}) "
                                  "return table))) "
                                  "(and parent "
                                  "(zerop (pg::partition-auto-pending-analyze-count db parent)) "
                                  "(sb-thread:with-mutex (pg::*partition-auto-lock*) "
                                  "(loop for key being the hash-keys of "
                                  "pg::*partition-auto-entries* using (hash-value entry) "
                                  f"thereis (and (eql (second key) {parent_oid}) "
                                  "(>= (pg::partition-auto-entry-work entry) 2)))))))"
                            )
                            return "T" in state.splitlines()
                        wait_for(complete)

                    workload = dict(key_type=kind, leaves=count, create=2,
                                    analyze=2, indexed_ascii127=args.indexed_payload)
                    c_result = reference["measure_record"](
                        c, c_pid, None, 1, "P18.automation", f"{kind}_{count}_{suffix}",
                        c_batch, c_ready, workload,
                    )
                    l_result = reference["measure_record"](
                        l, l_pid, counters, 1, "P18.automation", f"{kind}_{count}_{suffix}",
                        l_batch, l_ready, workload,
                    )
                    for client, parent in ((c, c_parent), (l, l_parent)):
                        assert client.query(
                            "SELECT count(*) FROM pg_inherits "
                            f"WHERE inhparent='{parent}'::regclass"
                        ) == [[str(count + 2)]]
                    assert l.query(
                        "SELECT count(*) FROM pg_stat_user_tables s "
                        "JOIN pg_inherits i ON s.relid=i.inhrelid "
                        f"WHERE i.inhparent='{l_parent}'::regclass "
                        "AND s.autoanalyze_count > 0"
                    ) == [["2"]]
                    print(json.dumps(c_result), flush=True)
                    print(json.dumps(l_result), flush=True)
                    if count == args.counts[-1]:
                        idle = reference["measure_record"](
                            l, l_pid, counters, 1, "P18.automation.idle",
                            f"{kind}_{count}_{suffix}",
                            lambda client: time.sleep(1.1),
                            reference["support"]["rss_status"](l_pid)[1],
                            dict(key_type=kind, leaves=count,
                                 indexed_ascii127=args.indexed_payload),
                        )
                        print(json.dumps(idle), flush=True)
                    l.query(
                        f"SELECT configure_partition_automation('{l_parent}'::regclass, false)"
                    )


if __name__ == "__main__":
    main()
