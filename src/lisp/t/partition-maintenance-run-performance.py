"""Compare bounded RANGE creation with C DDL, using ready-state RAM measurements."""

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


def configured_sql(kind, parent, count):
    if kind == "bigint":
        return (f"SELECT configure_partition_maintenance('{parent}'::regclass, "
                f"0::bigint, 100::bigint, {count - 1})")
    return (f"SELECT configure_partition_maintenance('{parent}'::regclass, "
            f"{bound(kind, 0)}::{kind}, interval '1 day', {count - 1})")


def run_sql(kind, parent, count):
    as_of = "0::bigint" if kind == "bigint" else f"{bound(kind, 0)}::{kind}"
    return f"SELECT run_partition_maintenance('{parent}'::regclass, {as_of}, {count})"


def leaf_count(client, parent):
    return int(client.query(
        f"SELECT count(*) FROM pg_inherits WHERE inhparent='{parent}'::regclass"
    )[0][0])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", required=True, type=Path)
    parser.add_argument("--counts", nargs="+", type=int, default=[8, 64])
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
                for count in args.counts:
                    c_parent = f"c_{kind}_{count}"
                    l_parent = f"l_{kind}_{count}"
                    c.query(f"CREATE TABLE {c_parent}(k {kind}) PARTITION BY RANGE(k)")
                    l.query(f"CREATE TABLE {l_parent}(k {kind}) PARTITION BY RANGE(k)")
                    assert l.query(configured_sql(kind, l_parent, count)) == [["1"]]
                    c_ready = reference["support"]["rss_status"](c_pid)[1]
                    l_ready = reference["support"]["rss_status"](l_pid)[1]
                    Path(f"/proc/{c_pid}/clear_refs").write_text("5")
                    Path(f"/proc/{l_pid}/clear_refs").write_text("5")

                    def c_batch(client):
                        client.query("BEGIN")
                        for index in range(count):
                            client.query(
                                f"CREATE TABLE {c_parent}_{index} PARTITION OF {c_parent} "
                                f"FOR VALUES FROM ({bound(kind, index)}) "
                                f"TO ({bound(kind, index + 1)})"
                            )
                        client.query("COMMIT")

                    def l_batch(client):
                        assert client.query(run_sql(kind, l_parent, count)) == [[str(count)]]

                    workload = dict(key_type=kind, leaves=count, action="create",
                                    transaction="one bounded batch")
                    c_result = reference["measure_record"](
                        c, c_pid, None, 1, "P18.run", f"{kind}_{count}", c_batch,
                        c_ready, workload,
                    )
                    l_result = reference["measure_record"](
                        l, l_pid, counters, 1, "P18.run", f"{kind}_{count}", l_batch,
                        l_ready, workload,
                    )
                    assert leaf_count(c, c_parent) == leaf_count(l, l_parent) == count
                    print(json.dumps(c_result), flush=True)
                    print(json.dumps(l_result), flush=True)


if __name__ == "__main__":
    main()
