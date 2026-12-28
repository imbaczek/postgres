"""Measure lossy index reads, heap rechecks, build and write costs against C."""

import argparse
import json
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--rows", type=int, default=1_000_000)
    parser.add_argument("--workload", choices=("jsonb", "varied"), default="jsonb")
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--queries", type=int, default=25)
    args = parser.parse_args()
    if not __debug__ or len(os.sched_getaffinity(0)) != 1:
        parser.error("pin to one CPU and enable assertions")
    if min(args.samples, args.queries, args.rows) < 1 or args.rows % 10000:
        parser.error("use positive counts and a multiple of 10000 rows")
    for sample in range(1, args.samples + 1):
        with reference["paired_servers"](args.postgres_bin.resolve(), sample) as engines:
            for connections, server in engines:
                work = Workload(connections, server, sample, "P19." + args.workload, dict(rows=args.rows))
                for record in gin_performance(work, args.queries):
                    print(json.dumps(record, sort_keys=True), flush=True)


if __name__ == "__main__":
    main()
