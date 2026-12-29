"""Measure covering B-trees against heap-index controls at real VM coverage."""

import argparse
import json
import os
from pathlib import Path
import runpy

from bitmap import analyze, copy_into, plans
from index_only import load_scan_hooks, observe_event_scan, scan_counters


HERE = Path(__file__).resolve().parent
lossy = runpy.run_path(str(HERE / "lossy-index-performance.py"))
reference = lossy["reference"]
# Vary the comparison key, identity width and included representation.
CASES = {"int4": ("int", "bigint", "int"), "int8": ("bigint", "int", "bigint"),
         "uuid": ("smallint", "bigint", "uuid"), "numeric": ("int", "int", "numeric"),
         "ascii": ("bigint", "bigint", "varchar(127)")}
QUERIES = {"point": "SELECT id,status FROM events WHERE tenant_id=42",
           "range": "SELECT count(status),min(id) FROM events WHERE tenant_id>=42 AND tenant_id<46"}
MODES = {"auto": ("nil", None), "heap": (":index-scan", "Index Scan"),
         "leaf": (":index-only-scan", "Index Only Scan")}
STRIDE = 16


def status(case, i):
    if case == "ascii":
        return f"{i:0127d}"
    if case == "numeric":
        return f"{i}.0100"
    if case == "uuid":
        return f"7f73dc75-12bb-43ca-9fb9-{i:012d}"
    return str(i + (1 << 35 if case == "int8" else 0))


def batch(case, first, last):
    pad = "v" * (245 if case == "ascii" else 352)
    frames, frame = [], bytearray()
    for i in range(first, last + 1):
        field = r"\N" if i % 19 == 0 else status(case, i)
        frame.extend(f"{i * 17 % 211}\t{i}\t{field}\t{pad}\n".encode())
        if len(frame) >= 4 << 20:
            frames.append(bytes(frame))
            frame.clear()
    if frame:
        frames.append(bytes(frame))
    return last - first + 1, frames


def inventory(work, target=None):
    """Get actual fork coverage independently of the optimizer estimate."""
    db = work.db
    pages = allocated = work.size("events") // 8192
    if work.control:
        [[heap, index]] = db.query("SELECT h.relfilenode,i.relfilenode FROM pg_class h, pg_class i "
                                   "WHERE h.relname='events' AND i.relname='events_idx'")
        result = work.control.control(f"(index-only-benchmark-inventory {int(heap)} {int(index)})")
        info = scan_counters(result)
        assert info["pages"] == pages, (info, pages)
        visible, leaves, height = (info[key] for key in ("visible", "leaves", "height"))
    else:
        # Bulk extension may reserve zero pages. vacuumlazy.c deliberately
        # leaves those out of the VM. Count data pages separately.
        [[pages, visible]] = db.query(
            "SELECT count(*), count(*) FILTER (WHERE all_visible) FROM "
            "(SELECT DISTINCT (ctid::text::point)[0]::bigint AS blkno FROM events) live "
            "JOIN pg_visibility_map('events') USING(blkno)")
        pages = int(pages)
        [[leaves, height]] = db.query("SELECT leaf_pages,tree_level FROM pgstatindex('events_idx')")
        visible, leaves, height = int(visible), int(leaves), int(height)
    coverage = visible * 100 / pages
    if target is not None:
        assert abs(coverage - target) < 1, (work.case, target, visible, pages)
        if target in (0, 100):
            assert visible * 100 == target * pages, (target, visible, pages)
    return dict(allocated_pages=allocated, heap_pages=pages, all_visible=visible, coverage=coverage, leaf_pages=leaves,
                index_level=height, index_bytes=work.size("events_idx"))


def choose(work, mode):
    work.db.query("SET enable_indexonlyscan=" + ("off" if mode == "heap" else "on"))
    if work.control:
        work.control.control(f"(bitmap-benchmark-choice {MODES[mode][0]})")
    else:
        for name in ("seqscan", "bitmapscan"):
            work.db.query(f"SET enable_{name}=" + ("on" if mode == "auto" else "off"))


def check_scan(work, query, mode, target):
    """Observe the plain SELECT separately so EXPLAIN cannot hide a heap visit."""
    heap, = [n for n in plans(analyze(work.db, query, timing=True)) if n.get("Relation Name") == "events"]
    kind = heap["Node Type"]
    required = MODES[mode][1]
    assert not required or kind == required, (work.case, query, mode, heap)
    if kind == "Index Only Scan":
        assert heap["Index Name"] == "events_idx"
        if target == 100:
            assert heap["Heap Fetches"] == 0, heap
        else:
            assert heap["Heap Fetches"] > 0, heap
    with observe_event_scan(work.db, work.control) as actual:
        answer = sorted(work.db.query(query))
    detail = dict(plan=kind, plan_rows=heap.get("Plan Rows"), cost=heap.get("Total Cost"),
                  rows=int(heap["Actual Rows"]), heap_fetches=heap.get("Heap Fetches"),
                  heap_reads=heap.get("Native Heap Page Reads"), vm_reads=heap.get("Native VM Page Reads"),
                  returns=heap.get("Native Index Returns"), scan_ms=heap["Actual Total Time"])
    if work.control:
        for key, field in (("fetches", "heap_fetches"), ("returns", "returns"), ("vm", "vm_reads")):
            assert actual[key] == (detail[field] or 0), (actual, heap)
        # A VM miss still uses the leased leaf after heap visibility succeeds.
        assert actual["decoded"] == (detail["rows"] if kind == "Index Only Scan" else 0), (actual, heap)
        # EXPLAIN instrumentation itself prevents the scalar reduction.
        fused = kind == "Index Only Scan" and query == QUERIES["range"]
        assert actual["reductions"] == int(fused), (actual, heap)
        detail.update(leaf_rows=actual["decoded"], scalar_reductions=actual["reductions"])
        if kind == "Index Only Scan":
            assert actual["distinct"] <= detail["heap_reads"] <= actual["fetches"], (actual, heap)
            assert target != 0 or actual["returns"] == 0
            assert target != 100 or actual["returns"] == detail["rows"]
        if kind == "Index Scan":
            assert actual["distinct"] > 0, (actual, heap)
        detail.update(distinct_heap_pages=actual["distinct"])
    return answer, detail


def load_events(work, case, data, cover):
    if work.control:
        load_scan_hooks(work.control)
    else:
        for name in ("pg_visibility", "pgstattuple"):
            work.db.query(f"CREATE EXTENSION {name}")
    key, identity, field = CASES[case]
    work.db.query(f"CREATE TABLE events(tenant_id {key}, id {identity}, status {field}, pad varchar(384)) "
                  "WITH (autovacuum_enabled=false)")
    for phase, (n, frames) in zip(("copy", "append"), data):
        def ingest(db):
            assert copy_into(db, "events", *frames) == f"COPY {n}\0".encode()

        record = reference["measure_record"](work.db, work.pid, work.control, work.sample, work.case, phase,
                                             ingest, work.ready, dict(work.config, copied=n), capture_wal=True)
        if phase == "copy":
            yield dict(record, operations=n)
            ddl = "CREATE INDEX events_idx ON events(tenant_id)" + (" INCLUDE(id,status)" if cover else "")
            yield dict(work.measure("build", ddl, operations=n, write=True), **inventory(work))
        else:
            yield dict(record, operations=n, **inventory(work))
    yield work.measure("vacuum", "VACUUM ANALYZE events", operations=work.config["rows"], write=True)


def transition(work, case, churn, start, target):
    """Touch one row per 16 in a physical prefix. UPDATE also appends
    versions to the heap. Solve (1-f)/(1+f/16) for the desired fraction.
    Check the measured VM, including both endpoints, on both servers."""
    rows = work.config["rows"]
    if target == 100:
        if churn:
            yield work.measure("revacuum", "VACUUM ANALYZE events", operations=rows, write=True)
        return start
    stop = round(rows * (100 - target) / (100 + (target / STRIDE if churn else 0)))
    command = f"UPDATE events SET status='{status(case, rows + 1)}'" if churn else "DELETE FROM events"
    sql = f"{command} WHERE id>{start} AND id<={stop} AND id%{STRIDE}=0"
    yield work.measure(f"touch-{target}", sql, operations=stop // STRIDE - start // STRIDE, write=True)
    return stop


def reads(work, target, info, modes, answers, args):
    for mode in modes:
        choose(work, mode)
        for tag, query in QUERIES.items():
            answer, detail = check_scan(work, query, mode, target)
            key = target, tag
            assert answer and answers.setdefault(key, answer) == answer, (work.case, mode, key)
            if tag == "point":
                assert len(answer) == detail["rows"]
            elif tag == "range":
                assert 0 < int(answer[0][0]) <= detail["rows"]
            record = work.measure(f"{target}-{tag}-{mode}", query, runs=args.queries)
            yield dict(record, **info, **detail, target=target, projection=tag, strategy=mode)
    choose(work, "auto")


def matrix(work, case, data, churn, cover, answers, args, reader):
    yield from load_events(work, case, data, cover)
    # Keep opportunistic pruning from certifying new versions during
    # later transitions. Drop the horizon before the final vacuum.
    reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
    assert reader.query("SELECT id FROM events LIMIT 1")
    start = 0
    for target in ((75, 25, 0, 100) if churn else (100, 75, 25, 0)):
        if target == 100 and churn:
            reader.query("COMMIT")
        start = yield from transition(work, case, churn, start, target)
        info = inventory(work, target)
        modes = list(MODES)
        if target == 0:
            # At zero the fresh native estimate excludes a covering path.
            # Exercise the all-miss fallback with the previous estimate first.
            if cover:
                yield from reads(work, target, info, ["leaf"], answers, args)
            modes.remove("leaf")
        if target != 100:
            yield work.measure(f"analyze-{target}", "ANALYZE events", operations=args.rows)
        if cover:
            yield from reads(work, target, info, modes if work.sample % 2 else modes[::-1], answers, args)
        else:
            for tag, query in QUERIES.items():
                answer = sorted(work.db.query(query))
                assert answer and answers.setdefault((target, tag), answer) == answer
    if not churn:
        reader.query("COMMIT")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--rows", type=int, default=100_000)
    parser.add_argument("--queries", type=int, default=10)
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--cases", choices=tuple(CASES), nargs="+", default=list(CASES))
    parser.add_argument("--variants", choices=("plain", "cover"), nargs="+", default=["plain", "cover"])
    parser.add_argument("--workloads", choices=("quiet", "churn"), nargs="+", default=["quiet", "churn"])
    args = parser.parse_args()
    if not __debug__ or len(os.sched_getaffinity(0)) != 1:
        parser.error("pin to one CPU and enable assertions")
    if args.rows < 10_000 or args.rows % 10_000 or min(args.queries, args.samples) < 1:
        parser.error("use positive counts and rows in multiples of 10000")
    for case in args.cases:
        n = args.rows * 49 // 50
        data = (batch(case, 1, n), batch(case, n+1, args.rows))
        for sample in range(1, args.samples + 1):
            for activity in args.workloads:
                # The same result multiset is required across engines, scan
                # choices and the two physical index definitions.
                answers = {}
                for variant in (args.variants if sample % 2 else args.variants[::-1]):
                    config = dict(rows=args.rows, workload=activity, variant=variant, datatype=case)
                    name = f"P27.{case}.{activity}.{variant}"
                    with reference["paired_servers"](args.postgres_bin.resolve(), sample, 2) as engines:
                        for connections, server in engines:
                            work = lossy["Workload"](connections[:1], server, sample, name, config)
                            for record in matrix(work, case, data, activity == "churn", variant == "cover",
                                                 answers, args, connections[1]):
                                print(json.dumps(record, sort_keys=True), flush=True)


if __name__ == "__main__":
    main()
