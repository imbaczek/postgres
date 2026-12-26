"""Compare single-level RANGE workloads against the pinned C server on Linux."""

import argparse
from datetime import datetime, timedelta
import json
import os
from pathlib import Path
import runpy


HERE = Path(__file__).resolve().parent
matrix = runpy.run_path(str(HERE / "range-reference.py"))
reference = matrix["reference"]
TYPES = ("bigint", "timestamp", "timestamptz")


def key_literal(key_type, offset):
    if key_type == "bigint":
        return str(offset - 10000000000)
    value = datetime(2024, 2, 1) + timedelta(seconds=offset)
    suffix = "+00" if key_type == "timestamptz" else ""
    return f"'{value}{suffix}'"


def create_ranges(connection, key_type, count, width):
    """Use one publication, a parent PK, a toastable column, and matching local indexes."""
    connection.query("BEGIN")
    connection.query(f"CREATE TABLE events (k {key_type} PRIMARY KEY, payload text) PARTITION BY RANGE(k)")
    for i in reversed(range(count)):
        lower = key_literal(key_type, width * i)
        upper = key_literal(key_type, width * (i + 1))
        connection.query(f"CREATE TABLE leaf{i} PARTITION OF events FOR VALUES FROM ({lower}) TO ({upper})")
    connection.query("COMMIT")


def measure_case(connections, server, sample, key_type, count):
    counters = matrix["RangeCounters"](server.control_socket) if server else None
    [pid], _ = reference["ready_processes"](connections, server)
    # Discard the compiler/startup high-water mark on this owned process.
    # Linux clear_refs mode 5 resets VmHWM to RSS without clearing page flags.
    Path(f"/proc/{pid}/clear_refs").write_text("5")
    ready = reference["support"]["rss_status"](pid)[1]
    connection, = connections
    connection.query("SET TIME ZONE 'UTC'")
    workload = dict(key_type=key_type, partitions=count, order="descending", publication="single")
    record = reference["measure_record"](
        connection, pid, counters, sample, "P17." + key_type, f"create_{count}",
        lambda c: create_ranges(c, key_type, count, 1000), ready, workload)
    for name in ("events", "events_pkey"):
        assert connection.query("SELECT count(*) FROM pg_inherits "
                                f"WHERE inhparent='{name}'::regclass") == [[str(count)]]
    yield record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--counts", type=int, nargs="+", default=[8, 64])
    parser.add_argument("--types", choices=TYPES, nargs="+", default=TYPES)
    parser.add_argument("--samples", type=int, default=3)
    args = parser.parse_args()
    if not __debug__ or len(os.sched_getaffinity(0)) != 1:
        parser.error("pin to one CPU and enable assertions")
    if min(*args.counts, args.samples) < 1:
        parser.error("counts and samples must be positive")
    for sample in range(1, args.samples + 1):
        for count in args.counts:
            for key_type in args.types:
                with reference["paired_servers"](args.postgres_bin.resolve(), sample) as engines:
                    records = [row for connections, server in engines
                               for row in measure_case(connections, server, sample, key_type, count)]
                for record in records:
                    print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
