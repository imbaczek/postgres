"""Compare VACUUM CPU, peak RSS and Lisp allocation against C PostgreSQL.

Use a manual VACUUM to time the engine shared with autovacuum without measuring
the scheduler's polling interval. Forced-freeze mode measures aggressive
freezing and checks that the relation's freeze horizon advances.
FULL mode checks that the heap was replaced and verifies its surviving rows.
The fixed EXTENDED cases read the source TOAST chunks on both engines before
timing DELETE. Include that warm-up when comparing RSS high-water marks.
Each case starts with fresh server processes.
Both disposable servers run with ordinary autovacuum disabled so background
heap or TOAST jobs cannot change the measured input or WAL interval.
Resident snapshots and peak RSS cover the Lisp server and the C query backend,
respectively. The harness measures allocation only for Lisp.
Optional WAL insert-position samples bracket each measured phase outside
the timed interval. They include record framing, padding, and any concurrent WAL
activity on the disposable server.
Optional GC CPU readings share the Lisp allocation probe and can include
collector work immediately before or after the timed operation.
Optional cluster counters cover the server's persistent processes and threads.
An optional timed checkpoint separates writes deferred beyond the first VACUUM.
"""

import argparse
import contextlib
from functools import partial
from pathlib import Path
import random
import re
import runpy
import shutil
import socket
import subprocess
import tempfile


SUPPORT = runpy.run_path(str(Path(__file__).with_name("foreign-key-performance.py")))
require_test_disk_space = SUPPORT["require_test_disk_space"]
BASE_CASES = ("int4_index", "int8_index", "ascii127_heap")
CASES = (*BASE_CASES, "external_text", "external_bytea")
SHUFFLED_CASES = {"int4_index_shuffled": "int4_index", "int8_index_shuffled": "int8_index"}
MULTI_INDEX_CASES = {"int4_multi_index": "int4_index", "int8_multi_index": "int8_index"}
NETWORK_CASE = "network_multi_index"
UNSIGNED_INDEX_CASE = "unsigned64_multi_index"
SEGMENTED_CASES = {"segmented_text": "text", "segmented_bytea": "bytea"}
INDEXED_ASCII_CASE = "ascii127_index"
ASCII_PAYLOAD = "a" * 127
# Repeat a seeded block so compression still leaves multiple TOAST chunks.
# A None payload requests independent random bytes for every row.
TOAST_CASES = {
    "external_text": ("text", "EXTERNAL", "PgLisp!" * 512),
    "external_bytea": ("bytea", "EXTERNAL", r"\x" + "007fff01" * 1792),
    "external_bytea_random": ("bytea", "EXTERNAL", None),
    "extended_text": ("text", "EXTENDED",
                      ("a" * 300 + "".join(random.Random(227).choices(
                          "abcdefghijklmnopABCDEFGHIJKLMN0123456789", k=2783))) * 3),
    "extended_bytea": ("bytea", "EXTENDED", r"\x" + ("2a" * 300 + random.Random(37831).randbytes(2421).hex()) * 3),
    "extended_bytea_random": ("bytea", "EXTENDED", None),
}
COMPRESSED_CASES = {
    name for name, (_, storage, value) in TOAST_CASES.items()
    if storage == "EXTENDED" and value is not None
}


def random_bytea_payload(row):
    """Make independently varying, reproducible payloads with the bytea control's width."""
    return r"\x" + random.Random(row).randbytes(7168).hex()


def network_row(number):
    address = f"10.{number >> 16 & 255}.{number >> 8 & 255}.{number & 255}/24"
    route = f"2001:db8::{number & 65535:x}/64"
    return f"({number},'{address}','[-1:1]={{{route},NULL,{address}}}')"


def unsigned_index_row(number):
    value = number + ((1 << 63) if number % 4 < 2 else 0)
    lsn = f"{value >> 32:X}/{value & 0xffffffff:08X}"
    return f"({number},'{lsn}','{value}','{value}')"


def verify_unsigned_index_reaping(connection, survivors, deleted):
    expected_high = [[str(number)] for number in survivors if number % 4 < 2]
    expected_low = [[str(number)] for number in survivors if number % 4 >= 2]
    for column, boundary in (("lsn", "80000000/0"), ("xid", "9223372036854775808"),
                             ("obj", "9223372036854775808")):
        assert connection.query(
            f"SELECT id FROM vacuum_probe WHERE {column} >= '{boundary}' ORDER BY {column}"
        ) == expected_high
        assert connection.query(
            f"SELECT id FROM vacuum_probe WHERE {column} < '{boundary}' ORDER BY {column}"
        ) == expected_low
    connection.query("INSERT INTO vacuum_probe VALUES " + ",".join(map(unsigned_index_row, deleted[:2])))


def segmented_payload_literal(case, row):
    payload = "abcde" * 180 + f"{row:05d}"
    if SEGMENTED_CASES[case] == "bytea":
        return "'" + r"\x" + payload.encode("ascii").hex() + "'::bytea"
    return f"'{payload}'"


def verify_index_leaf_entries(server, connection, index_name, rows, segments):
    [[filenode]] = connection.query(f"SELECT pg_relation_filenode('{index_name}'::regclass)")
    node = int(filenode)
    output = server.control(f"""
      (let ((items 0) (segments 0))
        (dotimes (block (pg::buf-nblocks {node}))
          (pg::with-buf-read-page (page {node} block)
            (when (and page (= (pg::btree-page-type page) pg::+btree-page-leaf+))
              (pg::do-live-page-items (page slot offset size)
                 (multiple-value-bind (field count) (pg::btree-leaf-item-shape page offset size)
                   (incf items count)
                   (when (logbitp 15 field)
                     (incf segments count)))))))
        (format t "~%ITEMS=~d SEGMENTS=~d~%" items segments))
    """)
    assert f"ITEMS={rows} SEGMENTS={segments}" in output.splitlines(), (index_name, output)


def populate(connection, case, rows, *, single_row=False):
    definitions = {
        "int4_index": "id integer PRIMARY KEY",
        "int8_index": "id bigint PRIMARY KEY",
        "ascii127_heap": "id integer, payload varchar(127)",
        "text": "id integer PRIMARY KEY, payload text",
        "bytea": "id bigint PRIMARY KEY, payload bytea",
        NETWORK_CASE: "id integer PRIMARY KEY, address inet, routes inet[]",
        UNSIGNED_INDEX_CASE: "id integer PRIMARY KEY, lsn pg_lsn, xid xid8, obj oid8",
        **{case: f"id integer PRIMARY KEY, payload {kind}"
           for case, kind in SEGMENTED_CASES.items()},
    }
    base_case, storage, fixed = TOAST_CASES.get(case, (case, None, None))
    if case == INDEXED_ASCII_CASE:
        base_case = "ascii127_heap"
    definition = definitions[SHUFFLED_CASES.get(base_case, MULTI_INDEX_CASES.get(base_case, base_case))]
    connection.query(f"CREATE TABLE vacuum_probe ({definition}) WITH (autovacuum_enabled = false)")
    if case == INDEXED_ASCII_CASE:
        connection.query("CREATE INDEX vacuum_ascii_payload ON vacuum_probe(payload)")
    if case in MULTI_INDEX_CASES:
        connection.query("CREATE INDEX vacuum_mod17 ON vacuum_probe ((id % 17))")
        connection.query("CREATE INDEX vacuum_mod31 ON vacuum_probe ((id % 31))")
    if case == NETWORK_CASE:
        connection.query("CREATE INDEX vacuum_address ON vacuum_probe (address,id)")
        connection.query("CREATE INDEX vacuum_routes ON vacuum_probe (routes,id)")
    if case == UNSIGNED_INDEX_CASE:
        for column in ("lsn", "xid", "obj"):
            connection.query(f"CREATE UNIQUE INDEX vacuum_{column} ON vacuum_probe ({column})")
    if case in SEGMENTED_CASES:
        connection.query("CREATE INDEX vacuum_payload ON vacuum_probe(payload, id)")
    payload = ""
    if base_case == "ascii127_heap":
        payload = f",'{ASCII_PAYLOAD}'"
    elif storage:
        connection.query(f"ALTER TABLE vacuum_probe ALTER COLUMN payload SET STORAGE {storage}")
        if fixed is not None:
            payload = f",'{fixed}'"
    batch_size = 1 if single_row else {"text": 32, "bytea": 8}.get(base_case, 500)
    ids = range(1, rows + 1)
    if case in SHUFFLED_CASES:
        ids = list(ids)
        random.Random(123811).shuffle(ids)
    for start in range(0, rows, batch_size):
        batch = ids[start:start + batch_size]
        if storage and fixed is None:
            values = ",".join(f"({number},'{random_bytea_payload(number)}')" for number in batch)
        elif case == NETWORK_CASE:
            values = ",".join(map(network_row, batch))
        elif case == UNSIGNED_INDEX_CASE:
            values = ",".join(map(unsigned_index_row, batch))
        elif case in SEGMENTED_CASES:
            values = ",".join(f"({number},{segmented_payload_literal(case, number)})" for number in batch)
        else:
            values = ",".join(f"({number}{payload})" for number in batch)
        connection.query("INSERT INTO vacuum_probe VALUES " + values)


def verify_compressed_chunks(connection, server, parent, node, rows, raw_size):
    """Check every value in a freshly populated or rewritten TOAST heap."""
    if server is None:
        chunks = connection.query(
            f"SELECT count(*), sum(octet_length(chunk_data)) FROM pg_toast.pg_toast_{parent} GROUP BY chunk_id"
        )
        assert len(chunks) == rows and all(int(n) > 1 and int(size) < raw_size for n, size in chunks)
        return
    # Native pg_class exposes the TOAST filenode but the SQL namespace
    # doesn't expose the chunk relation. Inspect its pages off the clock.
    output = server.control(f"""
      (let ((chunks (make-hash-table)))
        (dotimes (block (pg::buf-nblocks {node}))
          (pg::with-buf-read-page (page {node} block)
            (pg::do-live-page-items (page slot offset size)
              (let* ((fields (pg::deform-heap-tuple page pg::*toast-chunk-columns*
                                                    :start offset :limit (+ offset size)))
                     (id (aref fields 0))
                     (entry (or (gethash id chunks) (setf (gethash id chunks) (cons 0 0)))))
                (incf (car entry))
                (incf (cdr entry) (length (aref fields 2)))))))
        (format t "~%VALUES=~d MULTI=~d~%" (hash-table-count chunks)
                (loop for (count . bytes) being the hash-values of chunks
                      count (and (> count 1) (< pg::+toast-oid-chunk-size+ bytes {raw_size})))))
    """)
    assert f"VALUES={rows} MULTI={rows}" in output.splitlines(), output


def verify_toast(connection, server, case, live_rows, *, fresh_heap, freeze=False):
    kind, _, fixed = TOAST_CASES[case]
    toast = connection.query(
        "SELECT pg_relation_size(t.oid), t.relpages, t.relallfrozen, p.oid, t.relfilenode "
        "FROM pg_catalog.pg_class p "
        "JOIN pg_catalog.pg_class t ON t.oid = p.reltoastrelid "
        "WHERE p.oid = 'vacuum_probe'::regclass"
    )
    size, pages, frozen, parent, node = map(int, toast[0])
    assert size > 0, (case, toast)
    if freeze:
        assert pages > 0 and frozen == pages, (case, toast)
    if fresh_heap and case in COMPRESSED_CASES:
        raw_size = len(fixed) if kind == "text" else (len(fixed) - 2) // 2
        verify_compressed_chunks(connection, server, parent, node, len(live_rows), raw_size)
    probe_rows = sorted({live_rows[0], live_rows[-1]})
    assert connection.query(
        f"SELECT payload FROM vacuum_probe WHERE id IN ({live_rows[0]}, {live_rows[-1]}) ORDER BY id"
    ) == [[fixed if fixed is not None else random_bytea_payload(row)] for row in probe_rows]


def benchmark(port, server, case, rows, sample, measure_setup, freeze, repeat_freeze,
              measure_analyze=False, measure_wal=False, checkpoint_before_vacuum=False,
              measure_gc=False, measure_io=False, measure_cluster=False, measure_checkpoint=False,
              *, delete_layout, measure_allocations=True, full=False, gc_before_delete=False):
    if delete_layout == "middle":
        start = max(2, rows // 4 + 1)
        deleted = range(start, start + rows // 2)
        delete = f"DELETE FROM vacuum_probe WHERE id BETWEEN {deleted.start} AND {deleted.stop - 1}"
    elif delete_layout == "alternating":
        deleted = range(2, rows + 1, 2)
        delete = "DELETE FROM vacuum_probe WHERE id % 2 = 0"
    else:
        raise ValueError(f"unknown deletion layout {delete_layout!r}")
    survivors = [number for number in range(1, rows + 1) if number not in deleted]
    with contextlib.closing(SUPPORT["Connection"](port)) as connection:
        autovacuum = connection.query("SHOW autovacuum")
        assert autovacuum == [["off"]]
        pid = server.process.pid if server else int(connection.query("SELECT pg_backend_pid()")[0][0])
        cluster_pid = None
        if measure_cluster:
            cluster_pid = pid if server else int(
                re.search(r"^PPid:\s+(\d+)", Path(f"/proc/{pid}/status").read_text(), re.M)[1]
            )
        _, _, ready_rss_kib = SUPPORT["resources"](pid)
        measure = partial(SUPPORT["measure"], connection, pid, server, sample, case,
                           capture_allocations=measure_allocations, capture_gc=measure_gc, capture_io=measure_io,
                           capture_wal=measure_wal,
                          cluster_pid=cluster_pid, ready_rss_kib=ready_rss_kib)
        if measure_setup:
            measure("setup_insert", partial(populate, case=case, rows=rows))
        else:
            populate(connection, case, rows)
        if case in COMPRESSED_CASES:
            # FULL can compress an uncompressed source while rewriting it.
            verify_toast(connection, server, case, range(1, rows + 1), fresh_heap=True)
        if server and case in SEGMENTED_CASES:
            verify_index_leaf_entries(server, connection, "vacuum_payload", rows, rows)
        if server and gc_before_delete:
            result = server.control('(progn (sb-ext:gc :full t) (format t "~&READY-DELETE~%"))')
            assert "READY-DELETE" in result.splitlines(), result
        if measure_setup:
            measure("setup_delete", delete)
        else:
            connection.query(delete)
        if checkpoint_before_vacuum:
            connection.query("CHECKPOINT")

        def measure_first_vacuum(phase, sql):
            measure(phase, sql)
            if measure_checkpoint:
                measure("checkpoint_after", "CHECKPOINT")

        if freeze:
            catalog = (
                "SELECT relfrozenxid, relpages, relallfrozen FROM pg_catalog.pg_class "
                "WHERE oid = 'vacuum_probe'::regclass"
            )
            before = int(connection.query(catalog)[0][0])
            measure_first_vacuum("vacuum_freeze", "VACUUM (FREEZE) public.vacuum_probe")
            after, pages, all_frozen = map(int, connection.query(catalog)[0])
            assert after > before, (case, before, after)
            assert pages > 0 and all_frozen == pages, (case, pages, all_frozen)
            if repeat_freeze:
                measure("vacuum_freeze_repeat", "VACUUM (FREEZE) public.vacuum_probe")
                repeated, repeat_pages, repeat_frozen = map(int, connection.query(catalog)[0])
                assert repeated >= after, (case, after, repeated)
                assert (repeat_pages, repeat_frozen) == (pages, all_frozen), (
                    case, repeat_pages, repeat_frozen,
                )
        elif full:
            filenode = ("SELECT relfilenode FROM pg_catalog.pg_class "
                        "WHERE oid = 'vacuum_probe'::regclass")
            before = int(connection.query(filenode)[0][0])
            measure_first_vacuum("vacuum_full", "VACUUM (FULL) public.vacuum_probe")
            after = int(connection.query(filenode)[0][0])
            assert after > 0 and after != before, (case, before, after)
        else:
            measure_first_vacuum("vacuum", "VACUUM public.vacuum_probe")
        if measure_analyze:
            measure("analyze", "ANALYZE public.vacuum_probe")
            estimate, analyzed_pages, analyzed_frozen = connection.query(
                "SELECT reltuples, relpages, relallfrozen FROM pg_catalog.pg_class "
                "WHERE oid = 'vacuum_probe'::regclass"
            )[0]
            assert float(estimate) > 0 and int(analyzed_pages) > 0, (case, estimate, analyzed_pages)
            if freeze:
                assert (int(analyzed_pages), int(analyzed_frozen)) == (pages, all_frozen), (
                    case, analyzed_pages, analyzed_frozen,
                )
        assert connection.query("SELECT id FROM vacuum_probe ORDER BY id") == [
            [str(number)] for number in survivors
        ]
        if (freeze or full) and server and case in MULTI_INDEX_CASES:
            for index in ("vacuum_probe_pkey", "vacuum_mod17", "vacuum_mod31"):
                verify_index_leaf_entries(server, connection, index, len(survivors), 0)
        if (freeze or full) and server and case == INDEXED_ASCII_CASE:
            verify_index_leaf_entries(server, connection, "vacuum_ascii_payload", len(survivors), 0)
        if case in ("ascii127_heap", INDEXED_ASCII_CASE):
            assert connection.query(
                "SELECT count(*) FROM vacuum_probe "
                f"WHERE payload IS NULL OR payload <> '{ASCII_PAYLOAD}'"
            ) == [["0"]]
        if case == NETWORK_CASE:
            assert connection.query("SELECT address, routes FROM vacuum_probe WHERE id = 1") == [
                ["10.0.0.1/24", "[-1:1]={2001:db8::1/64,NULL,10.0.0.1/24}"],
            ]
        if case == UNSIGNED_INDEX_CASE:
            if server:
                for column in ("lsn", "xid", "obj"):
                    verify_index_leaf_entries(
                        server, connection, f"vacuum_{column}", len(survivors), 0,
                    )
            verify_unsigned_index_reaping(connection, survivors, deleted)
        if case in SEGMENTED_CASES:
            if server:
                verify_index_leaf_entries(server, connection, "vacuum_payload", len(survivors), len(survivors))
            for number, expected in ((survivors[0], [[str(survivors[0])]]), (deleted[0], [])):
                assert connection.query(
                    "SELECT id FROM vacuum_probe WHERE payload = " + segmented_payload_literal(case, number)
                ) == expected
        if case in TOAST_CASES:
            verify_toast(connection, server, case, survivors, fresh_heap=full, freeze=freeze)


def benchmark_c(binaries, **workload):
    require_test_disk_space(tempfile.gettempdir())
    with tempfile.TemporaryDirectory(prefix="pg-vacuum-reference-") as root:
        data = Path(root) / "data"
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            port = reservation.getsockname()[1]
        subprocess.run([binaries / "initdb", "-A", "trust", "-U", "postgres", "-D", data],
                       check=True, stdout=subprocess.DEVNULL)
        pg_ctl = [binaries / "pg_ctl", "-w", "-D", data]
        subprocess.run(pg_ctl + ["-l", Path(root) / "postgres.log", "-o",
                                 f"-p {port} -h 127.0.0.1 -c autovacuum=off", "start"],
                       check=True, stdout=subprocess.DEVNULL)
        try:
            benchmark(port, None, **workload)
        finally:
            subprocess.run(pg_ctl + ["stop", "-m", "fast"], check=True, stdout=subprocess.DEVNULL)


def benchmark_lisp(**workload):
    server = SUPPORT["OwnedLisp"](parameters=(("autovacuum", "off"),))
    try:
        server.start()
        benchmark(server.port, server, **workload)
    finally:
        server.stop()
        shutil.rmtree(server.root)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--rows", type=int, default=20_000)
    parser.add_argument("--delete-layout", choices=("alternating", "middle"), default="alternating",
                        help="delete alternating IDs or a contiguous middle range of IDs")
    parser.add_argument("--case", choices=(*BASE_CASES, *TOAST_CASES, *SHUFFLED_CASES, *MULTI_INDEX_CASES,
                                          INDEXED_ASCII_CASE, NETWORK_CASE, UNSIGNED_INDEX_CASE,
                                          *SEGMENTED_CASES),
                        action="append")
    parser.add_argument("--engine", choices=("both", "c", "lisp"), default="both")
    parser.add_argument("--measure-setup", action="store_true",
                        help="report insertion and deletion phases in addition to VACUUM")
    parser.add_argument("--gc-before-delete", action="store_true",
                        help="force a full Lisp GC between measured INSERT and DELETE phases")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--freeze", action="store_true", help="measure VACUUM (FREEZE)")
    mode.add_argument("--full", action="store_true", help="measure VACUUM (FULL) and verify a new heap filenode")
    parser.add_argument("--measure-wal", action="store_true",
                        help="report WAL insert-position advance for every measured phase, including setup")
    probes = parser.add_mutually_exclusive_group()
    probes.add_argument("--measure-gc", action="store_true",
                        help="report Lisp GC CPU alongside total CPU and allocation")
    probes.add_argument("--no-allocations", action="store_true",
                        help="omit Lisp allocation probes for separate CPU timing runs")
    parser.add_argument("--measure-io", action="store_true",
                        help="report per-process Linux I/O counters for each measured phase")
    parser.add_argument("--measure-cluster", action="store_true",
                        help="also report CPU and optional I/O for persistent server processes")
    parser.add_argument("--measure-checkpoint", action="store_true",
                        help="report a separate CHECKPOINT immediately after the first VACUUM")
    parser.add_argument("--checkpoint-before-vacuum", action="store_true",
                        help="checkpoint after deletion and before the first timed vacuum")
    parser.add_argument("--repeat-freeze", action="store_true",
                        help="also measure FREEZE on the already-frozen relation")
    parser.add_argument("--measure-analyze", action="store_true",
                        help="report a separate ANALYZE phase after VACUUM")
    args = parser.parse_args()
    if args.samples < 1 or args.rows < 2:
        parser.error("require positive samples and at least two rows")
    if args.repeat_freeze and not args.freeze:
        parser.error("--repeat-freeze requires --freeze")
    if args.gc_before_delete and not args.measure_setup:
        parser.error("--gc-before-delete requires --measure-setup")
    for case in args.case or CASES:
        for sample in range(1, args.samples + 1):
            workload = dict(case=case, rows=args.rows, sample=sample, measure_setup=args.measure_setup,
                            freeze=args.freeze, repeat_freeze=args.repeat_freeze, full=args.full,
                            measure_analyze=args.measure_analyze, measure_wal=args.measure_wal,
                            checkpoint_before_vacuum=args.checkpoint_before_vacuum,
                            measure_gc=args.measure_gc, measure_io=args.measure_io,
                            measure_cluster=args.measure_cluster, measure_checkpoint=args.measure_checkpoint,
                            delete_layout=args.delete_layout, measure_allocations=not args.no_allocations,
                            gc_before_delete=args.gc_before_delete)
            engines = ("c", "lisp") if sample % 2 else ("lisp", "c")
            for engine in engines:
                if args.engine not in ("both", engine):
                    continue
                if engine == "c":
                    benchmark_c(args.postgres_bin.resolve(), **workload)
                else:
                    benchmark_lisp(**workload)


if __name__ == "__main__":
    main()
