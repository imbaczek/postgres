"""Measure native partition preview CPU, allocation and ready-state RSS on RAM."""

import argparse
from contextlib import closing
from datetime import datetime, timedelta
import json
from pathlib import Path
import runpy

from interop.control_client import ControlClient
from partitioning import Connection, owned_server


HERE = Path(__file__).resolve().parent
reference = runpy.run_path(str(HERE / "workload-reference.py"))


def bound(kind, index):
    if kind == "bigint":
        return str(index * 100)
    value = datetime(2024, 1, 1) + timedelta(days=index)
    return f"'{value:%Y-%m-%d} 00:00:00{'+00' if kind == 'timestamptz' else ''}'"


def preview_sql(kind, parent):
    if kind == "bigint":
        return (f"SELECT * FROM plan_partition_maintenance('{parent}'::regclass, "
                "0::bigint,100::bigint,128,350::bigint)")
    return (f"SELECT * FROM plan_partition_maintenance('{parent}'::regclass, "
            f"{bound(kind, 0)}::{kind}, interval '1 day', 128, "
            f"{bound(kind, 3)}::{kind})")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--queries", type=int, default=32)
    args = parser.parse_args()
    if not __debug__ or args.queries < 1:
        parser.error("assertions must be enabled and queries positive")

    with owned_server() as server, closing(Connection(server.port)) as connection:
        connection.query("SET TIME ZONE 'UTC'")
        [pid], _ = reference["ready_processes"]([connection], server)
        counters = ControlClient(server.control_socket)
        for kind in ("bigint", "timestamp", "timestamptz"):
            parent = f"preview_{kind}"
            connection.query(f"CREATE TABLE {parent}(k {kind}) PARTITION BY RANGE(k)")
            sql = preview_sql(kind, parent)
            previous = 0
            for count in (8, 64, 256):
                for index in range(previous, count):
                    connection.query(
                        f"CREATE TABLE {parent}_{index} PARTITION OF {parent} "
                        f"FOR VALUES FROM ({bound(kind, index)}) TO ({bound(kind, index + 1)})"
                    )
                previous = count
                answer = connection.query(sql)
                assert len(answer) == 129, (kind, count, len(answer))
                connection.query(sql)
                Path(f"/proc/{pid}/clear_refs").write_text("5")
                ready = reference["support"]["rss_status"](pid)[1]

                def run(client):
                    for _ in range(args.queries):
                        assert client.query(sql) == answer

                record = reference["measure_record"](
                    connection, pid, counters, 1, "P18.preview", f"{kind}_{count}",
                    run, ready, dict(key_type=kind, partitions=count,
                                     horizon=128, queries=args.queries,
                                     current="index 3", named_zone="UTC"),
                )
                print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
