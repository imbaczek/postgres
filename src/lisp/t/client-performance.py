"""Measure P13 client CPU, peak RSS and Lisp allocation against C PostgreSQL."""

import argparse
from functools import partial
from pathlib import Path
import runpy
import shutil

import psycopg


VIEW_BENCHMARK = runpy.run_path(str(Path(__file__).with_name("view-performance.py")))
SUPPORT = VIEW_BENCHMARK["support"]
PAYLOAD = "x" * 127
CURSOR_TEXT_PAYLOADS = {
    "cursor_ascii127": PAYLOAD,
    "cursor_utf8_127": "x" * 126 + "é",
    "cursor_utf8_dense3": "猫" * 127,
    "cursor_utf8_dense4": "🙂" * 127,
}
MIXED_CURSOR_PREFIXES = ("a" * 112, "é" * 112, "猫" * 112, "🙂" * 112)
ALTERNATING_BYTEA = ("bytea", r"CASE WHEN id % 2 = 0 THEN '\x61'::bytea ELSE '\x62'::bytea END")
ORDERED_TEXT_CASES = {
    "ordered_text_interleaved": ("text", "é", "月"),
    "ordered_ascii127_interleaved": ("varchar(127)", "a" * 127, "z" * 127),
}
TYPES = {
    "cursor_int4": ("integer", "id"),
    "cursor_int8": ("bigint", "id::bigint"),
    "cursor_ascii127": ("varchar(127)", f"'{PAYLOAD}'"),
    "ordered_bytea": ALTERNATING_BYTEA,
    "ordered_bytea_interleaved": ALTERNATING_BYTEA,
}
DEFAULT_CASES = tuple(TYPES)
TYPES["ordered_bytea_shared"] = ALTERNATING_BYTEA
TYPES.update(
    (case, (kind, f"CASE WHEN id % 2 = 0 THEN '{even}' ELSE '{odd}' END"))
    for case, (kind, even, odd) in ORDERED_TEXT_CASES.items()
)
TYPES.update(
    (case, ("varchar(127)", f"'{payload}'"))
    for case, payload in CURSOR_TEXT_PAYLOADS.items()
)
TYPES["cursor_utf8_mixed_values"] = (
    "varchar(127)",
    "(CASE " + " ".join(
        f"WHEN id % {len(MIXED_CURSOR_PREFIXES)} = {remainder} THEN '{prefix}'"
        for remainder, prefix in enumerate(MIXED_CURSOR_PREFIXES)
    ) + " END) || id::text",
)


def populate(connection, case, rows, work_mem_kib):
    kind, expression = TYPES[case]
    connection.execute("SELECT set_config('work_mem', %s, false)", (f"{work_mem_kib}kB",))
    connection.execute(
        f"CREATE TABLE client_probe (id integer PRIMARY KEY, payload {kind}) "
        "WITH (autovacuum_enabled = false)"
    )
    connection.execute(f"INSERT INTO client_probe SELECT id, {expression} "
                       f"FROM generate_series(0, {rows - 1}) AS input(id)")


def fetch_cursor(connection, case, rows):
    delivered = 0
    with connection.transaction():
        with connection.cursor(name="client_stream", binary=True, scrollable=False) as cursor:
            cursor.execute("SELECT payload FROM client_probe WHERE id >= %s ORDER BY id", (0,))
            while batch := cursor.fetchmany(512):
                if case in CURSOR_TEXT_PAYLOADS:
                    payload = CURSOR_TEXT_PAYLOADS[case]
                    expected = [(payload,)] * len(batch)
                elif case == "cursor_utf8_mixed_values":
                    expected = [
                        (MIXED_CURSOR_PREFIXES[value % len(MIXED_CURSOR_PREFIXES)] + str(value),)
                        for value in range(delivered, delivered + len(batch))
                    ]
                else:
                    expected = [(value,) for value in range(delivered, delivered + len(batch))]
                assert batch == expected, (case, delivered)
                delivered += len(batch)
    assert delivered == rows, (case, delivered, rows)


def ordered_aggregate(connection, rows):
    result = connection.execute(
        r"SELECT octet_length(string_agg(payload, '\x00'::bytea ORDER BY id DESC)) FROM client_probe",
        prepare=True,
    ).fetchone()
    assert result == (rows * 2 - 1,), result


def interleaved_aggregate(connection, expected):
    delimiter = r"'\x00'::bytea" if isinstance(expected, bytes) else "':'"
    result = connection.execute(
        f"SELECT string_agg(payload, {delimiter} ORDER BY id % 31, id DESC) FROM client_probe",
        prepare=True,
    ).fetchone()
    assert result == (expected,)


def shared_ordered_aggregates(connection, expected):
    result = connection.execute(
        r"SELECT string_agg(payload, '\x00'::bytea ORDER BY id DESC), "
        r"string_agg(payload, '\x01'::bytea ORDER BY id DESC) FROM client_probe",
        prepare=True,
        binary=True,
    ).fetchone()
    assert result == (expected, expected.replace(b"\0", b"\1"))


def benchmark(port, server, case, rows, sample, work_mem_kib, analyze=False, measure_setup=False):
    with psycopg.connect(host="127.0.0.1", port=port, user="postgres", dbname="postgres",
                         autocommit=True) as connection:
        pid = server.process.pid if server else connection.info.backend_pid
        ready = connection.execute("SELECT 1").fetchone()
        assert ready == (1,)
        _, _, ready_rss_kib = SUPPORT["resources"](pid)
        measure = partial(SUPPORT["measure"], connection, pid, server, sample, case,
                          capture_allocations=True, capture_gc=True, ready_rss_kib=ready_rss_kib)
        load_rows = partial(populate, case=case, rows=rows, work_mem_kib=work_mem_kib)
        if measure_setup:
            measure("setup", load_rows)
        else:
            load_rows(connection)
        if analyze:
            def analyze_table(conn):
                conn.execute("ANALYZE client_probe")

            if measure_setup:
                measure("analyze", analyze_table)
            else:
                analyze_table(connection)
        if case == "ordered_bytea_interleaved" or case in ORDERED_TEXT_CASES:
            ordered_ids = sorted(range(rows), key=lambda index: (index % 31, -index))
            if case in ORDERED_TEXT_CASES:
                _, even, odd = ORDERED_TEXT_CASES[case]
                expected = ":".join(odd if index % 2 else even for index in ordered_ids)
            else:
                expected = b"\0".join(b"b" if index % 2 else b"a" for index in ordered_ids)
            operation = partial(interleaved_aggregate, expected=expected)
        elif case == "ordered_bytea":
            operation = partial(ordered_aggregate, rows=rows)
        elif case == "ordered_bytea_shared":
            expected = b"\0".join(b"b" if index % 2 else b"a" for index in reversed(range(rows)))
            operation = partial(shared_ordered_aggregates, expected=expected)
        else:
            operation = partial(fetch_cursor, case=case, rows=rows)
        measure("client", operation)
        if case == "ordered_bytea":
            expected = b"\0".join(b"b" if index % 2 else b"a" for index in reversed(range(rows)))
            result = connection.execute(
                r"SELECT string_agg(payload, '\x00'::bytea ORDER BY id DESC) FROM client_probe",
                prepare=True,
                binary=True,
            ).fetchone()
            assert result == (expected,)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--cases", nargs="+", choices=TYPES, default=DEFAULT_CASES)
    parser.add_argument("--rows", type=int, default=20_000)
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--work-mem-kib", type=int, default=64)
    parser.add_argument("--analyze", action="store_true",
                        help="collect table statistics before timing each workload")
    parser.add_argument("--measure-setup", action="store_true",
                        help="report population and optional ANALYZE as separate phases")
    args = parser.parse_args()
    if args.rows < 1 or args.samples < 1:
        parser.error("rows and samples must be positive")
    if args.work_mem_kib < 64:
        parser.error("work memory must be at least 64 KiB")
    for case in args.cases:
        for sample in range(1, args.samples + 1):
            engines = ("c", "lisp") if sample % 2 else ("lisp", "c")
            for engine in engines:
                if engine == "c":
                    with VIEW_BENCHMARK["c_server"](args.postgres_bin.resolve()) as port:
                        benchmark(port, None, case, args.rows, sample, args.work_mem_kib,
                                  args.analyze, args.measure_setup)
                else:
                    server = SUPPORT["OwnedLisp"]()
                    try:
                        server.start()
                        benchmark(server.port, server, case, args.rows, sample, args.work_mem_kib,
                                  args.analyze, args.measure_setup)
                    finally:
                        server.stop()
                        shutil.rmtree(server.root)


if __name__ == "__main__":
    main()
