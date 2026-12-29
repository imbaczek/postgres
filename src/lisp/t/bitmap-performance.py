"""Measure serial bitmap, single-index and sequential scans at equal work_mem."""

import argparse
import json
from math import gcd
import os
from pathlib import Path
import re
import runpy


HERE = Path(__file__).resolve().parent
lossy = runpy.run_path(str(HERE / "lossy-index-performance.py"))
reference = lossy["reference"]
from bitmap import analyze, copy_into, plans


CASES = {"scattered": "int", "clustered": "int", "correlated": "bigint", "wide": "smallint"}
CHOICES = {"auto": ("nil", None), "seq": (":seq-scan", "Seq Scan"),
           "single": (":index-scan", "Index Scan"), "bitmap": (":bitmap-heap-scan", "Bitmap Heap Scan")}


def data_for(case, rows):
    """Cover the Cartesian product exactly at one million independent rows."""
    step = 1 if case == "clustered" else 104729
    assert gcd(step, rows) == 1
    group = rows // 1000
    pad = "\t" + "t" * 127 if case == "wide" else ""
    payload = bytearray()
    for i in range(rows):
        a, position = divmod(i * step % rows, group)
        b = (position * 1000 // group + a) % 1000
        if case == "correlated":
            b = (a + (position % 10 == 9)) % 1000
        payload.extend(f"{i}\t{a}\t{b}{pad}\n".encode())
    # Split the wire frames while keeping one COPY statement. A million
    # wide rows exceed the native frontend message limit.
    chunk = 4 << 20
    return [bytes(payload[start:start + chunk]) for start in range(0, len(payload), chunk)]


def choose(work, mode):
    if work.control:
        work.control.control(f"(bitmap-benchmark-choice {CHOICES[mode][0]})")
    else:
        for name, kind in (("seqscan", "seq"), ("indexscan", "single"), ("bitmapscan", "bitmap")):
            work.db.query(f"SET enable_{name}={'on' if mode in ('auto', kind) else 'off'}")


def single_pages(work, query, index, term):
    if work.control:
        [[node]] = work.db.query("SELECT relfilenode FROM pg_class WHERE relname='events'")
        work.control.control(f"(bitmap-benchmark-pages {int(node)})")
        try:
            work.db.query(query)
        finally:
            result = work.control.control("(bitmap-benchmark-finish-pages)")
        return int(re.search(r"DISTINCT=(\d+)", result).group(1))
    # With no updates each matching live CTID identifies one heap page.
    [[pages]] = work.db.query("SELECT count(DISTINCT (ctid::text::point)[0]) FROM events "
                              f"WHERE {index[-1]}{term}")
    return int(pages)


def observe(work, query, mode, term, budget):
    root = analyze(work.db, query, timing=True)
    nodes = list(plans(root))
    heap, = [node for node in nodes if node.get("Relation Name") == "events"]
    indexes = [node["Index Name"] for node in nodes if "Index Name" in node]
    kind = heap["Node Type"]
    required = CHOICES[mode][1]
    assert not required or kind == required, (mode, query, root)
    total = work.size("events") // 8192
    exact, lossy_pages = heap.get("Exact Heap Blocks"), heap.get("Lossy Heap Blocks")
    charged = heap.get("Native Bitmap Bytes")
    if kind == "Bitmap Heap Scan":
        pages = exact + lossy_pages
        if work.control:
            assert len(indexes) == 2 and 0 <= charged <= budget * 1024, root
            checked = heap["Native Rechecked Rows"]
        else:
            checked = heap["Actual Rows"] + heap.get("Rows Removed by Index Recheck", 0)
            checked += heap.get("Rows Removed by Filter", 0)
    elif kind == "Seq Scan":
        pages, checked = total, work.config["rows"]
    else:
        pages = single_pages(work, query, indexes[0], term)
        checked = heap["Actual Rows"] + heap.get("Rows Removed by Filter", 0)
    assert 0 < pages <= total or (kind == "Bitmap Heap Scan" and pages == 0), (kind, pages, total)
    return dict(plan=kind, indexes=indexes, heap_pages=total, heap_pages_read=pages,
                exact=exact, lossy=lossy_pages, candidate_bytes=charged, candidate_rows=int(checked),
                all_pages=heap.get("Native All Pages"), startup_ms=heap["Actual Startup Time"],
                scan_ms=heap["Actual Total Time"])


def load_events(work, case, data):
    if work.control:
        work.control.control(f'(load "{HERE / "bitmap-measurement.lisp"}")')
    else:
        work.db.query("SET enable_indexonlyscan=off")
    column = CASES[case]
    pad = ", pad varchar(127)" if case == "wide" else ""
    work.db.query(f"CREATE TABLE events(id int, a {column}, b {column}{pad}) WITH (autovacuum_enabled=false)")
    rows = work.config["rows"]

    def ingest(db):
        assert copy_into(db, "events", *data) == f"COPY {rows}\0".encode()

    for phase in ("copy", "index-a", "index-b", "analyze"):
        if phase == "copy":
            yield reference["measure_record"](work.db, work.pid, work.control, work.sample, work.case, phase,
                                              ingest, work.ready, work.config, capture_wal=True)
        else:
            sql = ("ANALYZE events" if phase == "analyze" else
                   f"CREATE INDEX events_{phase[-1]} ON events({phase[-1]})")
            yield work.measure(phase, sql, operations=rows, write=True)


def matrix(work, case, data, args):
    yield from load_events(work, case, data)
    mode_order = ("auto", "seq", "single", "bitmap")
    if work.sample % 2 == 0:
        mode_order = mode_order[::-1]
    for budget in args.budgets:
        work.db.query(f"SET work_mem='{budget}kB'")
        for operator in ("AND", "OR"):
            for term in args.terms:
                condition = f"a{term} {operator} b{term}"
                query = f"SELECT count(*) FROM events WHERE {condition}"
                expected = None
                for mode in mode_order:
                    if mode == "single" and operator == "OR":
                        continue  # No single key covers both arms.
                    choose(work, mode)
                    detail = observe(work, query, mode, term, budget)
                    if work.control:
                        work.control.control("(bitmap-benchmark-check-plan)")
                    [[count]] = work.db.query(query)
                    if work.control:
                        expect = next(kind for kind, name in CHOICES.values() if name == detail["plan"])
                        work.control.control(f"(bitmap-benchmark-check-finished {expect})")
                    if expected is None:
                        expected = int(count)
                    assert int(count) == expected, (work.case, condition, mode, count, expected)
                    if work.control and mode == "auto" and operator == "OR" and term == "<500":
                        assert detail["plan"] == "Seq Scan", detail
                    phase = f"{budget}-{operator}-{term}-{mode}"
                    repeat = args.queries if term != "<500" else max(1, args.queries // 4)
                    record = work.measure(phase, query, expected=expected, runs=repeat)
                    yield dict(record, **detail, predicate=condition, matches=expected,
                               strategy=mode, work_mem_kb=budget)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--rows", type=int, default=1_000_000)
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--queries", type=int, default=5)
    parser.add_argument("--budgets", type=int, nargs="+", default=[4096, 64])
    parser.add_argument("--cases", choices=tuple(CASES), nargs="+", default=list(CASES))
    parser.add_argument("--terms", choices=("=1", "<10", "<50", "<500"), nargs="+",
                        default=["=1", "<10", "<50", "<500"])
    args = parser.parse_args()
    if not __debug__ or len(os.sched_getaffinity(0)) != 1:
        parser.error("pin to one CPU and enable assertions")
    if args.rows < 100000 or args.rows % 100000 or min(args.queries, args.samples) < 1 or min(args.budgets) < 64:
        parser.error("use positive counts, rows in multiples of 100000 and work_mem >= 64 KiB")
    for case in args.cases:
        data = data_for(case, args.rows)
        for sample in range(1, args.samples + 1):
            answers = []
            with reference["paired_servers"](args.postgres_bin.resolve(), sample) as engines:
                for connections, server in engines:
                    work = lossy["Workload"](connections, server, sample, "P26." + case, dict(rows=args.rows))
                    results = {}
                    for row in matrix(work, case, data, args):
                        results[row["phase"]] = row.get("matches")
                        print(json.dumps(row, sort_keys=True), flush=True)
                    answers.append(results)
            assert answers[0] == answers[1], answers


if __name__ == "__main__":
    main()
