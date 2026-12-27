"""Compare bounded retention against C transactional DDL on a RAM disk."""

import argparse
from contextlib import closing
import json
from pathlib import Path
import runpy

from interop.control_client import ControlClient
from partitioning import Connection, c_server, owned_server


HERE = Path(__file__).resolve().parent
reference = runpy.run_path(str(HERE / "workload-reference.py"))
bound = runpy.run_path(str(HERE / "partition-maintenance-preview-performance.py"))["bound"]


def setup(client, parent, kind, count, indexed_payload=False):
    columns = f"k {kind}, payload varchar(127)" if indexed_payload else f"k {kind}"
    client.query(f"CREATE TABLE {parent}({columns}) PARTITION BY RANGE(k)")
    for index in range(count):
        client.query(
            f"CREATE TABLE {parent}_{index} PARTITION OF {parent} "
            f"FOR VALUES FROM ({bound(kind, index)}) TO ({bound(kind, index + 1)})"
        )
    if indexed_payload:
        client.query(f"CREATE INDEX {parent}_payload_idx ON {parent}(payload)")
        payload = "x" * 127
        for index in range(count):
            client.query(
                f"INSERT INTO {parent} VALUES ({bound(kind, index)}, "
                f"'{payload}')"
            )


def configure(client, parent, kind, action):
    if kind == "bigint":
        client.query(
            f"SELECT configure_partition_maintenance('{parent}'::regclass, "
            "0::bigint, 100::bigint, 0)"
        )
    else:
        client.query(
            f"SELECT configure_partition_maintenance('{parent}'::regclass, "
            f"{bound(kind, 0)}::{kind}, interval '1 day', 0)"
        )
    client.query(
        f"SELECT configure_partition_retention('{parent}'::regclass, 0, '{action}')"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", required=True, type=Path)
    parser.add_argument("--counts", nargs="+", type=int, default=[8, 64, 128])
    parser.add_argument("--indexed-payload", action="store_true")
    args = parser.parse_args()
    if not __debug__ or any(count < 1 or count > 129 for count in args.counts):
        parser.error("assertions must be enabled and counts must be 1..129")

    with c_server(args.postgres_bin.resolve()) as c_port, owned_server() as l_server:
        with closing(Connection(c_port)) as c, closing(Connection(l_server.port)) as l:
            c.query("SET TIME ZONE 'UTC'")
            l.query("SET TIME ZONE 'UTC'")
            [c_pid], _ = reference["ready_processes"]([c], None)
            [l_pid], _ = reference["ready_processes"]([l], l_server)
            counters = ControlClient(l_server.control_socket)
            for kind in ("bigint", "timestamp", "timestamptz"):
                for action in ("detach", "drop"):
                    for count in args.counts:
                        c_parent = f"cr_{kind}_{action}_{count}"
                        l_parent = f"lr_{kind}_{action}_{count}"
                        setup(c, c_parent, kind, count, args.indexed_payload)
                        setup(l, l_parent, kind, count, args.indexed_payload)
                        configure(l, l_parent, kind, action)
                        c_ready = reference["support"]["rss_status"](c_pid)[1]
                        l_ready = reference["support"]["rss_status"](l_pid)[1]
                        Path(f"/proc/{c_pid}/clear_refs").write_text("5")
                        Path(f"/proc/{l_pid}/clear_refs").write_text("5")

                        def c_batch(client):
                            client.query("BEGIN")
                            if action == "detach":
                                for index in range(count):
                                    child = f"{c_parent}_{index}"
                                    client.query(
                                        f"ALTER TABLE {c_parent} DETACH PARTITION {child}"
                                    )
                            else:
                                children = ", ".join(
                                    f"{c_parent}_{index}" for index in range(count)
                                )
                                client.query(f"DROP TABLE {children}")
                            client.query("COMMIT")

                        def l_batch(client):
                            as_of = (f"{count * 100}::bigint" if kind == "bigint"
                                     else f"{bound(kind, count)}::{kind}")
                            rows = client.query(
                                "SELECT child_oid, bound, action "
                                "FROM run_partition_retention("
                                f"'{l_parent}'::regclass, {as_of}, {count})"
                            )
                            assert len(rows) == count, (kind, action, count, rows)

                        workload = dict(key_type=kind, leaves=count, action=action,
                                        payload=("indexed_ascii127" if args.indexed_payload
                                                 else "none"),
                                        transaction="one bounded batch")
                        c_result = reference["measure_record"](
                            c, c_pid, None, 1, "P18.retention", f"{kind}_{action}_{count}",
                            c_batch, c_ready, workload,
                        )
                        l_result = reference["measure_record"](
                            l, l_pid, counters, 1, "P18.retention", f"{kind}_{action}_{count}",
                            l_batch, l_ready, workload,
                        )
                        for client, parent in ((c, c_parent), (l, l_parent)):
                            remaining = int(client.query(
                                "SELECT count(*) FROM pg_inherits "
                                f"WHERE inhparent='{parent}'::regclass"
                            )[0][0])
                            assert remaining == 0, (kind, action, count, parent)
                        print(json.dumps(c_result), flush=True)
                        print(json.dumps(l_result), flush=True)


if __name__ == "__main__":
    main()
