"""Measure sequential, equality-only, and bounded composite scans over the same rows."""

import argparse
import concurrent.futures
import contextlib
import json
import re
import runpy
import shutil
import time
from pathlib import Path


HERE = Path(__file__).resolve().parent
memory = runpy.run_path(str(HERE / "workload-memory.py"))
wire = runpy.run_path(str(HERE / "hash-join.py"))
wait_for = runpy.run_path(str(HERE / "concurrent-index-ddl.py"))["wait_for"]
from control_client import control_on_error
from parking_wire import explain_text

VARIANTS = (("sequential", None), ("equality", "tenant"), ("bounded", "tenant, id"))
SELECTIVITIES = (1, 10, 100, 1000, 5000)
LIMITS = (10, 100, 10000)


def seed(connection, rows, options=""):
    connection.query("CREATE TABLE range_workload (tenant int, id int)" + (" " + options if options else ""))
    for start in range(0, rows, 1000):
        # One tenant owns half the heap. The other rows span 63 smaller tenants.
        tuples = ",".join(
            f"({0 if i % 2 == 0 else 1 + i // 2 % 63},{i})" for i in range(start, min(start + 1000, rows))
        )
        connection.query("INSERT INTO range_workload VALUES " + tuples)
    connection.query("ANALYZE range_workload")


def install_tid_counter(server):
    # Instrument consumption, including scalar fallback inside a batched pull.
    # Counting refills would include candidates that LIMIT never requests.
    server.control("""
        (progn
          (defparameter pg::*range-benchmark-candidates* nil)
          (defparameter pg::*range-benchmark-heap-pages* (make-hash-table))
          (defun pg::range-probe-pull (pull cursor leaf scratch)
            (let ((tid (funcall pull cursor leaf scratch)))
              (when (and tid pg::*range-benchmark-candidates*)
                (incf pg::*range-benchmark-candidates*)
                (setf (gethash (car tid) pg::*range-benchmark-heap-pages*) t))
              tid))
          (flet ((observe (pull)
                   (lambda (cursor &optional leaf scratch)
                     (pg::range-probe-pull pull cursor leaf scratch))))
            (setf (symbol-function 'pg::select-index-cursor-next-tid)
                  (observe (symbol-function 'pg::select-index-cursor-next-tid)))
            #+x86-64
            (let ((make-pull (symbol-function 'pg::make-btree-plain-leaf-tid-puller)))
              (setf (symbol-function 'pg::make-btree-plain-leaf-tid-puller)
                    (lambda () (observe (funcall make-pull)))))))
    """)


@contextlib.contextmanager
def range_probe(counters, reader, pause=0, index="p16_range_ix"):
    """Count actual wire pulls separately from EXPLAIN ANALYZE. Restore the hooks before timing."""
    metrics = {}
    if not counters:
        yield metrics
        return
    response = counters.control(f"(range-test-arm {reader.backend_pid} {pause} {json.dumps(index)})")
    memory["check"](":ARMED" in response, response)
    try:
        yield metrics
    except BaseException as error:
        control_on_error(error, counters, "(range-test-owners)", "(range-test-finish)")
        raise
    else:
        response = counters.control("(range-test-finish)")
        counts = re.search(r"RANGE=(\d+) (\d+) (\d+) (\d+) (\d+)", response)
        memory["check"](counts and ":VERIFIED" in response, response)
        metrics.update(zip(("opened", "pulls", "private", "refills", "restored"), map(int, counts.groups())))


def install_index_choice(server):
    # Penalize Seq Scan in both filtered and ordered path selection.
    server.control(
        "(let ((cost (symbol-function 'pg::select-scan-filter-cost))) "
        "  (defparameter pg::*range-benchmark-force-index* nil) "
        "  (setf (symbol-function 'pg::select-scan-filter-cost) "
        "        (lambda (table path conjuncts) "
        "          (multiple-value-bind (total rows startup) (funcall cost table path conjuncts) "
        "            (when (and pg::*range-benchmark-force-index* "
        "                       (eq :seq-scan (pg::select-scan-path-kind path))) "
        "              (incf total 1.0d20)) "
        "            (values total rows startup)))))"
    )


def heap_pages(server):
    reply = server.control(
        "(let* ((pg::*backend* (pg::make-backend :database \"postgres\")) "
        "       (table (pg::lookup-table \"range_workload\"))) "
        '  (format t "~&PAGES=~d~%" (pg::buf-nblocks (pg::pg-class-relfilenode table))))'
    )
    return int(re.search(r"PAGES=(\d+)", reply).group(1))


def workload(rows, basis_points, limit):
    count = rows * basis_points // 10000
    # Center the range on the middle of the heap and align both ends to tenant 0.
    lower = 2 * ((rows // 2 - count) // 2)
    upper = lower + 2 * count
    query = (
        f"SELECT id FROM range_workload WHERE tenant = 0 AND id >= {lower} AND id < {upper} "
        f"ORDER BY id DESC LIMIT {limit}"
    )
    expected = [[str(i)] for i in range(upper - 2, max(lower - 2, upper - 2 * (limit + 1)), -2)]
    return query, expected


def collect_lookup_work(server, connection, query, variant, table_pages):
    server.control("(progn (setf pg::*range-benchmark-candidates* 0) (clrhash pg::*range-benchmark-heap-pages*))")
    try:
        nodes, _ = wire["explain_plan_nodes"](connection, query)
        response = server.control(
            '(format t "~&WORK=~d ~d~%" pg::*range-benchmark-candidates* '
            '         (hash-table-count pg::*range-benchmark-heap-pages*))'
        )
        candidates, visited = (int(n) for n in re.search(r"WORK=(\d+) (\d+)", response).groups())
    finally:
        server.control("(setf pg::*range-benchmark-candidates* nil)")
    [scan] = [node for node in nodes if node["Node Type"] in ("Seq Scan", "Index Scan")]
    if variant == "sequential":
        assert scan["Node Type"] == "Seq Scan" and candidates == 0, scan
        visited = table_pages
    else:
        assert scan["Node Type"] == "Index Scan" and candidates > 0, scan
        assert (scan["Scan Direction"] == "Backward") == (variant == "bounded"), scan
    return dict(
        candidate_tids=candidates, heap_pages=visited, scan=scan["Node Type"],
        rows_removed=sum(node.get("Rows Removed by Filter", 0) for node in nodes),
        scanned_rows=scan["Actual Rows"],
    )


def run_matrix(server, connection, args, variant, table_pages):
    for points in args.selectivity or SELECTIVITIES:
        for limit in args.limit or LIMITS:
            query, expected = workload(args.rows, points, limit)
            server.control("(setf pg::*range-benchmark-force-index* nil)")
            plan = explain_text(connection, "EXPLAIN " + query)
            natural_path = ("sequential" if "Seq Scan" in plan else
                            "ordered_index" if plan.startswith("Limit") else "index_with_sort")
            if variant != "sequential":
                server.control("(setf pg::*range-benchmark-force-index* t)")

            def execute():
                assert connection.query(query) == expected, (variant, points, limit)

            counters = collect_lookup_work(server, connection, query, variant, table_pages)
            if variant == "bounded":
                assert counters["candidate_tids"] == len(expected), (query, counters)
                if not args.expect_coarse_range:
                    with range_probe(server, connection, index="range_workload_ix") as stats:
                        execute()
                    assert stats["opened"] == 1 and stats["pulls"] == len(expected), (query, stats)
                    counters["wire"] = stats
            measured = memory["measure"](server, execute, None)
            print(json.dumps(dict(
                variant=variant, rows=args.rows, selectivity_basis_points=points, limit=limit,
                returned=len(expected), natural_path=natural_path, **counters, **measured,
            )), flush=True)


def install_writer_probe(server, variant, reader_ready, writer_ready, release, mid_scan, reader_pid, writer_pid):
    # Scalar top-N visits pages without constructing a row reader. Pause
    # both sequential paths with the first table page already acquired.
    sequential = variant == "sequential"
    if sequential:
        reader = "pg::buf-acquire-read-page"
        pull = ("(let ((page (apply reader args))) "
                "  (when (and page (eql (second args) heap) (eq (fourth args) :main)) (pause-reader)) page)")
    elif mid_scan:
        # A scalar decoder can be just inside a new leaf, before the cut.
        # Pause after the iterator has delivered the same candidate on either revision.
        reader = "pg::make-select-index-tid-iterator"
        pull = ("(multiple-value-bind (iterator state) (apply reader args) "
                "  (let ((next (pg::sql-iterator-next-function iterator))) "
                "    (setf (pg::sql-iterator-next-function iterator) "
                "          (lambda () (multiple-value-bind (tid present) (funcall next) "
                "            (when (and present (= (incf pulls) 16)) (pause-reader)) "
                "            (values tid present))))) "
                "  (values iterator state))")
    else:
        reader = "pg::make-select-index-tid-iterator"
        pull = "(progn (pause-reader) (apply reader args))"
    server.control(
        "(let* ((pg::*backend* (pg::make-backend :database \"postgres\")) "
        f"       (reader (symbol-function '{reader})) "
        "       (writer (symbol-function 'pg::call-with-btree-relation-write-lock)) "
        "       (index (pg::lookup-index \"range_workload_ix\")) "
        "       (target (and index (pg::pg-index-relfilenode index))) "
        '       (heap (pg::pg-class-relfilenode (pg::lookup-table "range_workload"))) '
        f"       (scan-backend (pg::lookup-backend {reader_pid})) "
        f"       (insert-backend (pg::lookup-backend {writer_pid})) "
        "       (reader-armed t) (writer-armed t) (pulls 0)) "
        "  (declare (ignorable heap pulls)) "
        "  (defparameter pg::*range-probe-reader* reader) "
        "  (defparameter pg::*range-probe-writer* writer) "
        "  (defparameter pg::*range-probe-wait-ms* nil) "
        "  (defparameter pg::*range-probe-release-tick* nil) "
        "  (defparameter pg::*range-probe-after-release-ms* nil) "
        f"  (setf (symbol-function '{reader}) "
        "        (lambda (&rest args) "
        "          (declare (dynamic-extent args)) "
        "          (flet ((pause-reader () (when (and reader-armed (eq pg::*backend* scan-backend)) "
        "            (setf reader-armed nil) "
        f"            (with-open-file (marker {json.dumps(str(reader_ready))} :direction :output) "
        "              (format marker \"~d~%\" (count-if #'pg::btree-read-lease-active-p pg::*btree-read-leases*))) "
        f"            (loop repeat 30000 until (probe-file {json.dumps(str(release))}) "
        "                  do (pg::check-for-interrupts) (sleep 0.001) finally (unless (probe-file "
        f"                     {json.dumps(str(release))}) (error \"reader barrier expired\"))) "
        "            (setf pg::*range-probe-release-tick* (get-internal-real-time))))) "
        f"            {pull})) "
        "        (symbol-function 'pg::call-with-btree-relation-write-lock) "
        "        (lambda (node callback &key stop-requested-p) "
        "          (if (and writer-armed target (= node target) (eq pg::*backend* insert-backend)) "
        "              (progn "
        "                (setf writer-armed nil) "
        f"                (with-open-file (marker {json.dumps(str(writer_ready))} :direction :output) "
        '                  (write-line "ready" marker)) '
        "                (let ((start (get-internal-real-time))) "
        "                  (funcall writer node "
        "                           (lambda () "
        "                             (let ((acquired (get-internal-real-time))) "
        "                               (setf pg::*range-probe-wait-ms* "
        "                                     (/ (* 1000 (- acquired start)) internal-time-units-per-second) "
        "                                     pg::*range-probe-after-release-ms* "
        "                                     (and pg::*range-probe-release-tick* "
        "                                          (/ (* 1000 (- acquired pg::*range-probe-release-tick*)) "
        "                                             internal-time-units-per-second)))) "
        "                             (funcall callback)) :stop-requested-p stop-requested-p))) "
        "              (funcall writer node callback :stop-requested-p stop-requested-p)))))"
    )
    return reader


def writer_probe(server, connection, rows, variant, mid_scan, expect_coarse):
    blocked = variant == "equality" or (variant == "bounded" and (not mid_scan or expect_coarse))
    points, limit = 5000, 10000
    query, expected = workload(rows, points, limit)
    plan = explain_text(connection, "EXPLAIN " + query)
    assert ("Seq Scan" in plan) == (variant == "sequential"), plan
    assert plan.startswith("Limit") == (variant == "bounded"), plan
    with contextlib.closing(memory["connect"](server)) as writer:
        if not mid_scan:
            writer.query("BEGIN")
        markers = tuple(server.root / f"range-{variant}-{kind}"
                        for kind in ("reader-ready", "writer-ready", "reader-release"))
        reader_ready, writer_ready, release = markers
        reader_hook = install_writer_probe(server, variant, *markers, mid_scan,
                                            connection.backend_pid, writer.backend_pid)
        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                read = pool.submit(connection.query, query)
                try:
                    wait_for_file = memory["fixture"]["wait_for_file"]
                    wait_for_file(reader_ready, server.process)
                    start = time.monotonic()
                    write = pool.submit(writer.query, "INSERT INTO range_workload VALUES (0,-2)")
                    if not blocked:
                        write.result(timeout=10)
                        write_ms = 1000 * (time.monotonic() - start)
                        assert not read.done()
                    else:
                        wait_for_file(writer_ready, server.process)
                        # The marker precedes lock acquisition. Require an actual queued writer.
                        with contextlib.closing(memory["connect"](server)) as witness:
                            wait_for("the writer to queue for this B-tree", lambda: witness.query(
                                "SELECT wait_event_type,wait_event FROM pg_stat_activity "
                                f"WHERE pid={writer.backend_pid}") == [["LWLock", "BtreeRelation"]])
                        assert not write.done()
                finally:
                    release.touch()
                write.result(timeout=120)
                if blocked:
                    write_ms = 1000 * (time.monotonic() - start)
                assert read.result(timeout=120) == expected
            response = server.control(
                '(format t "~&WAIT=~,3f ~,3f~%ACQUIRED-AFTER=~a~%" (or pg::*range-probe-wait-ms* 0) '
                '         (or pg::*range-probe-after-release-ms* 0) '
                '         (not (null pg::*range-probe-after-release-ms*)))'
            )
            credits = int(reader_ready.read_text())
            assert credits == int(blocked), (variant, credits, response)
            assert ("\nACQUIRED-AFTER=T\n" in response) == blocked, (credits, response)
            if variant != "sequential":
                assert writer_ready.exists(), "writer never touched the scan index"
            wait_ms, after_release_ms = map(float, re.search(r"WAIT=([\d.]+) ([\d.]+)", response).groups())
            print(json.dumps(dict(phase="writer_probe", variant=variant, rows=rows,
                                  selectivity_basis_points=points, limit=limit, reader_credits=credits,
                                  writer_queued=blocked, committed_while_paused=mid_scan and not blocked,
                                  paused_after_tids=16 if mid_scan and variant != "sequential" else 0,
                                  writer_btree_wait_ms=wait_ms, writer_after_release_ms=after_release_ms,
                                  writer_statement_ms=write_ms)), flush=True)
        finally:
            server.control(
                f"(setf (symbol-function '{reader_hook}) pg::*range-probe-reader* "
                "      (symbol-function 'pg::call-with-btree-relation-write-lock) pg::*range-probe-writer*)"
            )
        if mid_scan:
            writer.query("DELETE FROM range_workload WHERE id=-2")
        else:
            writer.query("ROLLBACK")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rows", type=int, default=1000000)
    parser.add_argument("--selectivity", action="append", type=int, choices=SELECTIVITIES,
                        help="basis points of the whole table")
    parser.add_argument("--limit", action="append", type=int, choices=LIMITS)
    parser.add_argument("--writer-only", action="store_true", help="measure an aligned same-table writer overlap")
    parser.add_argument("--mid-scan", action="store_true", help="pause after 16 pulls and time an autocommit INSERT")
    parser.add_argument("--expect-coarse-range", action="store_true", help="compare a source predating range restarts")
    args = parser.parse_args()
    if args.mid_scan and not args.writer_only:
        parser.error("--mid-scan requires --writer-only")
    if args.rows < 10000 or args.rows % 10000:
        parser.error("rows must be a positive multiple of 10,000")
    server = memory["OwnedLisp"]()
    try:
        server.start()
        with contextlib.closing(memory["connect"](server)) as connection:
            seed(connection, args.rows, "WITH (autovacuum_enabled=false)")
            pages = heap_pages(server)
            if not args.writer_only and not args.expect_coarse_range:
                server.control(f"(load {json.dumps(str(HERE / 'btree-range-concurrency.lisp'))})")
            if not args.writer_only:
                install_tid_counter(server)
            install_index_choice(server)
            for variant, columns in VARIANTS:
                if columns:
                    connection.query(f"CREATE INDEX range_workload_ix ON range_workload({columns})")
                if args.writer_only:
                    if columns:
                        server.control("(setf pg::*range-benchmark-force-index* t)")
                    writer_probe(server, connection, args.rows, variant, args.mid_scan, args.expect_coarse_range)
                else:
                    run_matrix(server, connection, args, variant, pages)
                if columns:
                    connection.query("DROP INDEX range_workload_ix")
    finally:
        server.stop()
        shutil.rmtree(server.root)


if __name__ == "__main__":
    main()
