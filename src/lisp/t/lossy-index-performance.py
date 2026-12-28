"""Measure lossy index reads, heap rechecks, build and write costs against C."""

import argparse
from datetime import date, datetime, timedelta
import json
from math import gcd
import os
from pathlib import Path
import re
import runpy


HERE = Path(__file__).resolve().parent
matrix = runpy.run_path(str(HERE / "range-reference.py"))
reference = matrix["reference"]


class Workload:
    def __init__(self, connections, server, sample, case, config):
        self.db, = connections
        self.db.socket.settimeout(900)
        self.control = matrix["RangeCounters"](server.control_socket, timeout=120) if server else None
        self.sample, self.case, self.config = sample, case, config
        [self.pid], _ = reference["ready_processes"](connections, server)
        if server:
            self.control.control(f'(load "{HERE / "lossy-index-measurement.lisp"}")')
        else:
            self.db.query("SET max_parallel_workers_per_gather=0")
            self.db.query("SET max_parallel_maintenance_workers=0")
        self.db.query("SET TIME ZONE 'UTC'")
        Path(f"/proc/{self.pid}/clear_refs").write_text("5")
        self.ready = reference["support"]["rss_status"](self.pid)[1]

    def size(self, table):
        [[size]] = self.db.query(f"SELECT pg_relation_size('{table}'::regclass)")
        return int(size)

    def measure(self, phase, sql, *, expected=None, operations=1, runs=1, write=False):
        def run(db):
            for _ in range(runs):
                rows = db.query(sql)
                if expected is not None:
                    assert rows == [[str(expected)]], (phase, rows, expected)

        record = reference["measure_record"](
            self.db, self.pid, self.control, self.sample, self.case, phase, run, self.ready,
            dict(self.config, sql=sql, runs=runs), capture_wal=write)
        record["operations"] = operations * runs
        record["operations_per_second"] = operations * runs * 1e9 / record["wall_ns"]
        return record

    def scan(self, sql, expected):
        if self.control:
            self.control.control("(begin-candidate-measurement)")
        try:
            [[body]] = self.db.query("EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, FORMAT JSON) " + sql)
        finally:
            if self.control:
                reply = self.control.control("(end-candidate-measurement)")
                count, pages = map(int, re.search(r"CANDIDATES=(\d+):(\d+)", reply).groups())
        todo = [json.loads(body)[0]["Plan"]]
        table, index = None, None
        while todo:
            node = todo.pop()
            todo.extend(node.get("Plans", []))
            if node.get("Relation Name") == "events":
                table = node
            if node.get("Index Name"):
                index = node["Index Name"]
        assert table is not None, body[:1000]
        heap = self.size("events") // 8192
        if not index:
            count, pages = self.config["rows"], heap
        elif not self.control:
            count = int(table["Actual Rows"] + table.get("Rows Removed by Index Recheck", 0))
            pages = table["Exact Heap Blocks"] + table["Lossy Heap Blocks"]
        elif table.get("Native Candidate") == "Block Range":
            count = int(table["Actual Rows"])
        else:
            assert count == table["Actual Rows"], (sql, count, table)
        assert count >= expected and 0 < pages <= heap, (sql, expected, count, pages, heap)
        return dict(plan=table["Node Type"], index=index, heap_pages=heap, heap_pages_read=pages,
                    heap_pages_skipped=heap-pages, candidates=count, matches=expected,
                    candidates_per_match=count / expected)

    def query(self, phase, predicate, expected, runs):
        sql = "SELECT count(*) FROM events WHERE " + predicate
        metrics = self.scan(sql, expected)
        record = self.measure(phase, sql, expected=expected, runs=runs)
        return dict(record, **metrics)


def gin_seed(rows):
    # A rare key also occurs nested and as an array string. The 128-element
    # arrays and deep objects exercise different token and recheck paths.
    array = json.dumps(list(range(128)), separators=(",", ":"))
    return f"""INSERT INTO events
        SELECT i, CASE WHEN i%10000=0 THEN '{{"common":"yes","ticket":null,"kind":"refund"}}'::jsonb
                       WHEN i%10000=1 THEN '{{"common":"yes","context":{{"ticket":true}}}}'::jsonb
                       WHEN i%10000=2 THEN '{{"common":"yes","path":{{"a":{{"b":{{"rate":42.00}}}}}}}}'::jsonb
                       WHEN i%10000=3 THEN '{{"common":"yes","items":["ticket","a","a"]}}'::jsonb
                       WHEN i%10000=4 THEN '{{"common":"yes","items":[999999,{array}]}}'::jsonb
                        WHEN i%10000=6 THEN '{{"common":"yes","a":{{"path":{{"b":{{"rate":42}}}}}}}}'::jsonb
                        WHEN i%10000=7 THEN '{{"common":"yes","items":[[999999]]}}'::jsonb
                        WHEN i%100=5 THEN '{{"common":"yes","items":{array}}}'::jsonb
                       ELSE '{{"common":"yes","kind":"sale","flags":{{"paid":true}},"ids":[1,2,2]}}'::jsonb END
          FROM generate_series(0,{rows-1}) AS s(i)"""


def varied_seed(rows):
    # Every document has a unique number. Vary UTF-8 keys, nesting, the
    # position of the JSONB attribute and the ratio of false positives.
    return f"""INSERT INTO events
        SELECT i, 'v' || i::text,
            CASE WHEN i%1000=0 THEN jsonb_build_object('serial',i,'é',null,'common',true,'kind',3)
                 WHEN i%500=1 THEN jsonb_build_object('serial',i,'common',true,'labels','["é"]'::jsonb)
                 WHEN i%1000=2 THEN jsonb_build_object('serial',i,'common',true,'path','{{"x":[6.00]}}'::jsonb)
                 WHEN i%1000=3 THEN jsonb_build_object('serial',i,'common',true,'items','[2,0,9]'::jsonb)
                 WHEN i%1000=6 THEN jsonb_build_object('serial',i,'common',true,'x','{{"path":[6]}}'::jsonb)
                 WHEN i%1000=7 THEN jsonb_build_object('serial',i,'common',true,'items','[[9]]'::jsonb)
                 ELSE jsonb_build_object('serial',i,'common',true,'kind',4,'items','[2,4,0]'::jsonb) END
          FROM generate_series(0,{rows-1}) AS s(i)"""


def gin_performance(work, runs):
    rows = work.config["rows"]
    varied = work.case == "P19.varied"
    key = "é" if varied else "ticket"
    rare = rows // (1000 if varied else 10000)
    columns = "id bigint, tag varchar(127), body jsonb" if varied else "id integer, body jsonb"
    work.db.query(f"CREATE TABLE events({columns}) WITH (autovacuum_enabled=false)")
    yield work.measure("load", (varied_seed if varied else gin_seed)(rows), operations=rows, write=True)
    assert work.db.query("SELECT count(*) FROM events") == [[str(rows)]]
    work.db.query("ANALYZE events")
    conditions = [
        ("rare", f"body ? '{key}'", rare),
        ("deep", """body @> '{"path":{"x":[6]}}'""" if varied else
                 """body @> '{"path":{"a":{"b":{"rate":42}}}}'""", rare),
        ("array", """body @> '{"items":[9]}'""" if varied else """body @> '{"items":[999999]}'""", rare),
        ("union", f"body ?| ARRAY['{key}','path']", rare * 2),
        ("intersection", f"body ?& ARRAY['kind','{key}']", rare),
        ("common", "body ? 'common'", rows),
        ("empty", "body @> '{}'", rows),
    ]
    for name, predicate, expected in conditions[:3]:
        yield work.query("sequential-" + name, predicate, expected, 1)
    command = "CREATE INDEX events_idx ON events USING gin(body)"
    if not work.control:
        command += " WITH (fastupdate=off)"
    build = work.measure("build", command, operations=rows, write=True)
    build["index_bytes"] = work.size("events_idx")
    if work.control:
        [[node]] = work.db.query("SELECT relfilenode FROM pg_class WHERE relname='events_idx'")
        result = work.control.control(f'(format t "~&PAYLOAD=~d~%" (gin-posting-payload-bytes {int(node)}))')
        build["posting_bytes"] = int(re.search(r"PAYLOAD=(\d+)", result)[1])
    yield build
    for name, predicate, expected in conditions:
        common = name in ("common", "empty")
        result = work.query(name, predicate, expected, 1 if common else runs)
        if work.control:
            assert result["index"] == (None if common else "events_idx"), result
            if name in ("rare", "deep", "array", "union"):
                assert result["candidates"] > expected, result
        yield result

    # Churn different rows in each command, leaving deleted postings until VACUUM.
    count = rows // 100
    changes = [
        ("insert", f"""INSERT INTO events(id,body) SELECT i,'{{"added":true,"ids":[1,2,3]}}'::jsonb
                         FROM generate_series({rows},{rows+count-1}) s(i)"""),
        ("update", f"""UPDATE events SET body='{{"changed":true,"ids":[1,3]}}'
                         WHERE id<{rows} AND id%100=0"""),
        ("delete", f"DELETE FROM events WHERE id<{rows} AND id%100=1"),
        ("vacuum", "VACUUM events"),
    ]
    for phase, sql in changes:
        record = work.measure(phase, sql, operations=count if phase != "vacuum" else rows, write=True)
        record["index_bytes"] = work.size("events_idx")
        yield record
    assert work.db.query("SELECT count(*) FROM events") == [[str(rows)]]
    for changed in ("added", "changed"):
        assert work.db.query(f"SELECT count(*) FROM events WHERE body ? '{changed}'") == [[str(count)]]
    assert work.db.query(f"SELECT count(*) FROM events WHERE body ? '{key}'") == [["0"]]


def brin_value(kind, expr, step):
    if kind == "date":
        return f"date '2000-01-01' + ({expr})::int/{step}"
    if kind in ("timestamp", "timestamptz"):
        return f"{kind} '2000-01-01 00:00:00+00' + ({expr}) * interval '1 second'"
    if step != 1:
        return f"({expr})/{step}"
    return expr


def brin_literal(kind, n, step):
    if kind == "date":
        return f"date '{date(2000, 1, 1) + timedelta(days=n // step)}'"
    if kind in ("timestamp", "timestamptz"):
        value = datetime(2000, 1, 1) + timedelta(seconds=n)
        return f"{kind} '{value}+00'"
    return str(n // step)


def brin_seed(rows, order, kind, payload):
    """Use permutations so every predicate has the same cardinality at each order."""
    if order == "sorted":
        ordinal = "i"
    elif order == "partial":
        ordinal = "i/10000*10000 + (i%10000*7919 + 173)%10000"
    else:
        # Coprime step close to the golden-ratio fraction of the table.
        stride = int(rows * 0.6180339887498949)
        while gcd(stride, rows) > 1:
            stride += 1
        ordinal = f"(i::bigint*{stride})%{rows}"
    step = rows // 10000 if kind in ("int2", "date") else 1
    tag = "'" + "x" * 127 + "', " if payload else ""
    return f"INSERT INTO events SELECT i,{tag}{brin_value(kind, ordinal, step)} FROM generate_series(0,{rows-1}) s(i)"


def brin_performance(work, runs):
    rows = work.config["rows"]
    order, kind, payload = (work.config[k] for k in ("order", "kind", "payload"))
    tag = "tag varchar(127), " if payload else ""
    work.db.query(f"CREATE TABLE events(id int, {tag}v {kind}) WITH (autovacuum_enabled=false)")
    yield work.measure("load", brin_seed(rows, order, kind, payload), operations=rows, write=True)
    assert work.db.query("SELECT count(*) FROM events") == [[str(rows)]]
    work.db.query("ANALYZE events")
    step = rows // 10000 if kind in ("int2", "date") else 1

    def literal(n):
        return brin_literal(kind, n, step)

    def predicate(count):
        return f"v>={literal(rows//2)} AND v<{literal(rows//2 + count)}"

    cases = (("narrow", rows // 10000), ("medium", rows // 100), ("broad", rows // 4))
    yield work.query("sequential", predicate(cases[0][1]), cases[0][1], 1)
    heap = work.size("events") // 8192
    for i, width in enumerate(work.config["widths"]):
        if i:
            work.db.query("DROP INDEX events_idx")
        command = f"CREATE INDEX events_idx ON events USING brin(v) WITH (pages_per_range={width})"
        build = work.measure(f"build-{width}", command, operations=rows, write=True)
        index_bytes = work.size("events_idx")
        yield dict(build, pages_per_range=width, index_bytes=index_bytes,
                   bytes_per_million=index_bytes * 1_000_000 / rows)
        for name, count in cases:
            repeat = 1 if order == "random" or name == "broad" else min(runs, 5) if name == "medium" else runs
            record = work.query(f"{name}-{width}", predicate(count), count, repeat)
            if order == "sorted" and heap >= 10 * width:
                assert record["index"] == "events_idx" and record["heap_pages_read"] < heap, record
            yield dict(record, pages_per_range=width, index_bytes=index_bytes)

    # Measure widening and a partially covered append tail with the last width.
    added = rows // 20
    append = (f"INSERT INTO events(id,v) SELECT i,{brin_value(kind, 'i', step)} "
              f"FROM generate_series({rows},{rows+added-1}) s(i)")
    yield work.measure("append", append, operations=added, write=True)
    assert work.db.query("SELECT count(*) FROM events") == [[str(rows + added)]]
    assert work.db.query(f"SELECT count(*) FROM events WHERE v>={literal(rows)}") == [[str(added)]]
    work.db.query("SELECT brin_desummarize_range('events_idx',0)")
    past = work.size("events") // 8192
    ranges = 1 + (past + width - 1) // width - (heap + width - 1) // width
    summarize = "SELECT brin_summarize_new_values('events_idx')"
    record = work.measure("summarize", summarize, expected=ranges, operations=ranges, write=True)
    yield dict(record, pages_per_range=width, index_bytes=work.size("events_idx"))
    assert work.db.query(summarize) == [["0"]]
    moved = rows // 100
    update = f"UPDATE events SET v={literal(-step)} WHERE id>={rows + added - moved}"
    yield work.measure("update", update, operations=moved, write=True)
    assert work.db.query(f"SELECT count(*) FROM events WHERE v<{literal(0)}") == [[str(moved)]]
    yield work.measure("vacuum", "VACUUM events", operations=rows + added, write=True)
    assert work.db.query(f"SELECT count(*) FROM events WHERE v<{literal(0)}") == [[str(moved)]]
    # Repeat from the maps established by VACUUM. The first pass can
    # already inherit visibility bits from C scans and native index builds.
    # The newly appended tail has not had a native index build.
    work.db.query(f"UPDATE events SET v={literal(-2*step)} WHERE id>={rows + added - moved}")
    yield work.measure("repeat-vacuum", "VACUUM events", operations=rows + added, write=True)
    assert work.db.query(f"SELECT count(*) FROM events WHERE v={literal(-2*step)}") == [[str(moved)]]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--rows", type=int, default=1_000_000)
    parser.add_argument("--workload", choices=("jsonb", "varied", "brin"), default="jsonb")
    parser.add_argument("--order", choices=("sorted", "partial", "random"), default="sorted")
    parser.add_argument("--kind", choices=("int2", "int4", "int8", "date", "timestamp", "timestamptz"), default="int8")
    parser.add_argument("--payload", action="store_true", help="place 127 ASCII bytes before the BRIN key")
    parser.add_argument("--widths", type=int, nargs="+", default=[4, 32, 128], help="BRIN pages_per_range sweep")
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--queries", type=int, default=25)
    args = parser.parse_args()
    if not __debug__ or len(os.sched_getaffinity(0)) != 1:
        parser.error("pin to one CPU and enable assertions")
    if min(args.samples, args.queries, args.rows) < 1 or args.rows % 10000:
        parser.error("use positive counts and a multiple of 10000 rows")
    if not all(1 <= n <= 131072 for n in args.widths) or len(set(args.widths)) != len(args.widths):
        parser.error("choose distinct BRIN widths from 1 to 131072")
    case, config, run = "P19." + args.workload, dict(rows=args.rows), gin_performance
    if args.workload == "brin":
        case, run = "P24." + args.kind + "." + args.order, brin_performance
        config.update(order=args.order, kind=args.kind, payload=args.payload, widths=args.widths)
    for sample in range(1, args.samples + 1):
        with reference["paired_servers"](args.postgres_bin.resolve(), sample) as engines:
            for connections, server in engines:
                work = Workload(connections, server, sample, case, config)
                for record in run(work, args.queries):
                    print(json.dumps(record, sort_keys=True), flush=True)


if __name__ == "__main__":
    main()
