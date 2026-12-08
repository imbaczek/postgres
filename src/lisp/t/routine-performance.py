"""Measure P12 routine CPU, peak RSS and Lisp allocation against C PostgreSQL."""

import argparse
from functools import partial
from pathlib import Path
import runpy
import shutil
import tempfile

import psycopg


VIEW_BENCHMARK = runpy.run_path(str(Path(__file__).with_name("view-performance.py")))
SUPPORT = VIEW_BENCHMARK["support"]
CASES = {
    "sql_int4": ("n integer", "integer", "sql IMMUTABLE", "SELECT n + 1",
                 "p12_routine(id)"),
    "sql_int8": ("n bigint", "bigint", "sql IMMUTABLE", "SELECT n + 1",
                 "p12_routine(id::bigint)"),
    "sql_integer_casts": ("n integer", "integer", "sql IMMUTABLE",
                         "SELECT (n::bigint + 1)::integer", "p12_routine(id)"),
    "sql_bigint_casts": ("n bigint", "bigint", "sql IMMUTABLE",
                        "SELECT (n::integer + 1)::bigint", "p12_routine(id::bigint)"),
    "sql_int4_negation": ("n integer", "integer", "sql IMMUTABLE",
                         "SELECT 1 - (-n)", "p12_routine(id)"),
    "sql_int8_negation": ("n bigint", "bigint", "sql IMMUTABLE",
                         "SELECT 1 - (-n)", "p12_routine(id::bigint)"),
    "sql_text": ("v text", "text", "sql IMMUTABLE", "SELECT v || 'z'",
                 "p12_routine(payload)"),
    "sql_set": ("", "SETOF integer", "sql STABLE", "SELECT id + 1 FROM p12_input",
                None),
    "sql_set_strict": ("n integer", "SETOF integer", "sql STABLE STRICT", "SELECT id + n FROM p12_input",
                       None),
    "sql_set_param": ("n integer", "SETOF integer", "sql STABLE", "SELECT id + n FROM p12_input",
                      None),
    "sql_set_param_int8": ("n bigint", "SETOF bigint", "sql STABLE",
                           "SELECT id::bigint + n FROM p12_input", None),
    "sql_set_int8": ("", "SETOF bigint", "sql STABLE", "SELECT id::bigint + 1 FROM p12_input",
                     None),
    "sql_set_ascii127": ("", "SETOF text", "sql STABLE", "SELECT payload || 'z' FROM p12_input",
                         None),
    "sql_set_bytea127": ("", "SETOF bytea", "sql STABLE", "SELECT payload FROM p12_input", None),
    "plpgsql_branch": (
        "n integer", "integer", "plpgsql IMMUTABLE",
        "BEGIN IF n % 2 = 0 THEN RETURN n + 1; END IF; RETURN n + 1; END",
        "p12_routine(id)",
    ),
    "plpgsql_loop_int4": (
        "n integer", "integer", "plpgsql IMMUTABLE",
        "DECLARE i integer := 0; BEGIN WHILE i < 8 LOOP i := i + 1; "
        "END LOOP; RETURN n + i - 7; END",
        "p12_routine(id)",
    ),
    "plpgsql_loop_int8": (
        "n bigint", "bigint", "plpgsql IMMUTABLE",
        "DECLARE i bigint := 0; BEGIN WHILE i < 8 LOOP i := i + 1; "
        "END LOOP; RETURN n + i - 7; END",
        "p12_routine(id::bigint)",
    ),
    "plpgsql_loop_many_expressions": (
        "n integer", "integer", "plpgsql IMMUTABLE",
        "DECLARE i integer := 0; BEGIN WHILE i < 128 LOOP "
        + "i := i + 1; " * 16
        + "END LOOP; RETURN n + i - 127; END",
        "p12_routine(id)",
    ),
    "plpgsql_for_int4": (
        "n integer", "integer", "plpgsql IMMUTABLE",
        "DECLARE last_i integer := 0; BEGIN FOR i IN 1..8 LOOP last_i := i; "
        "END LOOP; RETURN n + last_i - 7; END",
        "p12_routine(id)",
    ),
    "plpgsql_for_int8": (
        "n bigint", "bigint", "plpgsql IMMUTABLE",
        "DECLARE last_i bigint := 0; BEGIN FOR i IN 1..8 LOOP last_i := i; "
        "END LOOP; RETURN n + last_i - 7; END",
        "p12_routine(id::bigint)",
    ),
    "plpgsql_for_dynamic": (
        "n integer", "integer", "plpgsql IMMUTABLE",
        "DECLARE last_i integer := 0; BEGIN FOR i IN 1..(n % 8 + 1) LOOP last_i := i; "
        "END LOOP; RETURN n + last_i - (n % 8); END",
        "p12_routine(id)",
    ),
    "plpgsql_exception": (
        "n integer", "integer", "plpgsql",
        "BEGIN IF n % 32 = 0 THEN PERFORM 1 / (n - n); END IF; RETURN n + 1; "
        "EXCEPTION WHEN division_by_zero THEN RETURN n + 1; END",
        "p12_routine(id)",
    ),
}
RETURN_CALL_CASES = {
    "return_call_int4": ("integer", "id", lambda row: row),
    "return_call_int8": ("bigint", "id::bigint", lambda row: row),
    "return_call_ascii127": ("varchar", "('" + "x" * 123 + "' || (id % 10000)::text)::varchar",
                             lambda row: "x" * 123 + str(row % 10000)),
    "return_call_utf8": ("text", "('" + "月é" * 61 + "' || id::text)",
                        lambda row: "月é" * 61 + str(row)),
    "return_call_dynamic_int4": ("integer", "id", lambda row: row),
}


def run_operation(connection, operation, expected):
    assert connection.execute(operation, prepare=True).fetchone() == (expected,)


def verify_reference_set_plan(connection, operation, strict):
    plan = connection.execute(f"EXPLAIN (FORMAT JSON) {operation}").fetchone()[0][0]["Plan"]
    expected_scan = "Function Scan" if strict else "Seq Scan"
    assert plan["Node Type"] == "Aggregate", plan
    scan, = plan["Plans"]
    assert scan["Node Type"] == expected_scan, plan
    assert scan.get("Function Name" if strict else "Relation Name") == (
        "p12_routine" if strict else "p12_input"
    ), plan


def populate(connection, rows, text_case, bytea_case, payload):
    columns = "id integer"
    if text_case:
        columns += ", payload varchar(127)"
    elif bytea_case:
        columns += ", payload bytea"
    # Keep population from scheduling maintenance in the timed routine phase.
    connection.execute(f"CREATE TABLE p12_input ({columns}) WITH (autovacuum_enabled = false)")
    if text_case:
        connection.execute(
            "INSERT INTO p12_input SELECT id, %s::text FROM generate_series(0, %s::integer) AS input(id)",
            ("x" * 127, rows - 1),
        )
    elif bytea_case:
        connection.execute(
            "INSERT INTO p12_input SELECT id, %s::bytea FROM generate_series(0, %s::integer) AS input(id)",
            (payload, rows - 1),
        )
    else:
        connection.execute(
            "INSERT INTO p12_input SELECT generate_series(0, %s::integer)", (rows - 1,)
        )


def benchmark_return_call(connection, measure, case, rows, measure_setup):
    kind, argument, value = RETURN_CALL_CASES[case]
    query = "CALL p12_output(seed, NULL)"
    if case == "return_call_dynamic_int4":
        query = "EXECUTE 'CALL p12_output($1, NULL)' USING seed"

    def setup(conn):
        conn.execute("SET work_mem = '64kB'")
        conn.execute(f"""
            CREATE PROCEDURE p12_output(IN seed {kind}, OUT result {kind})
            LANGUAGE plpgsql AS $$BEGIN result := seed; END$$
        """)
        conn.execute(f"""
            CREATE FUNCTION p12_routine(seed {kind}) RETURNS SETOF {kind}
            LANGUAGE plpgsql AS $$BEGIN RETURN QUERY {query}; END$$
        """)

    if measure_setup:
        measure("setup", setup)
    else:
        setup(connection)
    operation = f"""
        SELECT result.value
          FROM generate_series(1, {rows}) AS input(id)
          CROSS JOIN LATERAL
               p12_routine(CASE WHEN id % 17 <> 0 THEN {argument} END) AS result(value)
          ORDER BY id
    """
    expected = [(value(row) if row % 17 else None,) for row in range(1, rows + 1)]

    def fetch(conn):
        assert conn.execute(operation, prepare=True, binary=True).fetchall() == expected, case

    measure("return_query_call", fetch)


def benchmark(port, server, case, rows, sample, allocation, direct_set=False, measure_setup=False):
    with psycopg.connect(host="127.0.0.1", port=port, user="postgres", dbname="postgres",
                         autocommit=True) as connection:
        pid = server.process.pid if server else connection.info.backend_pid
        ready = connection.execute("SELECT 1").fetchone()
        assert ready == (1,)
        _, _, ready_rss_kib = SUPPORT["resources"](pid)
        measure = partial(SUPPORT["measure"], connection, pid, server, sample, case,
                          capture_allocations=allocation, capture_gc=True,
                          ready_rss_kib=ready_rss_kib)
        if case in RETURN_CALL_CASES:
            benchmark_return_call(connection, measure, case, rows, measure_setup)
            return
        arguments, result, language, body, expression = CASES[case]
        text_case = case in ("sql_text", "sql_set_ascii127")
        bytea_case = case == "sql_set_bytea127"
        payload = "x" * 127 + "z" if text_case else None
        if bytea_case:
            payload = bytes(range(127))
        strict = case == "sql_set_strict"
        load_rows = partial(populate, rows=rows, text_case=text_case,
                            bytea_case=bytea_case, payload=payload)
        if measure_setup:
            measure("setup", load_rows)
        else:
            load_rows(connection)
        connection.execute(
            f"CREATE FUNCTION p12_routine({arguments}) RETURNS {result} "
            f"LANGUAGE {language} AS $routine${body}$routine$"
        )
        if expression:
            measured_expression = f"length({expression})" if text_case else expression
            operation = f"SELECT sum({measured_expression}) FROM p12_input"
        else:
            argument = "1" if arguments else ""
            measured_expression = "length(value)" if payload is not None else "value"
            source = f"({body})" if direct_set else f"p12_routine({argument})"
            operation = f"SELECT sum({measured_expression}) FROM {source} AS result(value)"
        expected = rows * len(payload) if payload is not None else rows * (rows + 1) // 2
        measure("direct_set" if direct_set else "routine",
                partial(run_operation, operation=operation, expected=expected))
        if expression:
            verification = f"SELECT {expression} FROM p12_input ORDER BY id"
        else:
            if server is None:
                verify_reference_set_plan(connection, operation, strict)
            connection.execute("SET work_mem = '64kB'")
            verification = f"SELECT value FROM {source} AS result(value) ORDER BY value"
        actual_rows = connection.execute(verification, prepare=True, binary=True).fetchall()
        if payload is not None:
            expected_rows = [(payload,)] * rows
        else:
            expected_rows = [(value,) for value in range(1, rows + 1)]
        assert actual_rows == expected_rows, case
        if strict:
            run_operation(connection, "SELECT count(*) FROM p12_routine(NULL::integer)", 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    cases = tuple(CASES) + tuple(RETURN_CALL_CASES)
    parser.add_argument("--cases", nargs="+", choices=cases, default=cases)
    parser.add_argument("--rows", type=int, default=20_000)
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--skip-allocation", action="store_true")
    parser.add_argument("--measure-setup", action="store_true",
                        help="report population separately from routine execution")
    parser.add_argument("--direct-set", action="store_true",
                        help="measure the equivalent derived SELECT for zero-argument SQL set cases")
    args = parser.parse_args()
    if args.rows < 1 or args.samples < 1:
        parser.error("rows and samples must be positive")
    if args.direct_set and any(
        case in RETURN_CALL_CASES or CASES[case][0] or CASES[case][-1] for case in args.cases
    ):
        parser.error("--direct-set requires zero-argument SQL set cases")
    SUPPORT["require_test_disk_space"](Path(tempfile.gettempdir()))
    for case in args.cases:
        for sample in range(1, args.samples + 1):
            engines = ("c", "lisp") if sample % 2 else ("lisp", "c")
            for engine in engines:
                if engine == "c":
                    with VIEW_BENCHMARK["c_server"](args.postgres_bin.resolve()) as port:
                        benchmark(port, None, case, args.rows, sample, False, args.direct_set,
                                  args.measure_setup)
                else:
                    server = SUPPORT["OwnedLisp"]()
                    try:
                        server.start()
                        benchmark(server.port, server, case, args.rows, sample,
                                    not args.skip_allocation, args.direct_set, args.measure_setup)
                    finally:
                        server.stop()
                        shutil.rmtree(server.root)


if __name__ == "__main__":
    main()
