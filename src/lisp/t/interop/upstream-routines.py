"""Run selected upstream routine statements unchanged on two disposable servers."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path
import runpy
import shutil

from subqueries import QueryConnection

HERE = Path(__file__).resolve().parent
SRC = HERE.parents[2]
REGRESS = SRC / "test/regress/sql"
PLPGSQL = SRC / "pl/plpgsql/src/sql"
# One statement per entry. Keep each script's prerequisites and execution order.
CASES = {
    REGRESS / "create_function_sql.sql": (
        (23, 24), (25, 26), (27, 28), (29, 32), 34, 35, 36,
    ),
    REGRESS / "create_procedure.sql": (
        1, 2, 4, 6, (8, 12), 15, 23, 24, 25, 28, (32, 36), 39, 41, 43,
        (53, 57), 59, 63, (65, 70), 72, 74, (79, 83), 85, (87, 91),
        (107, 112), 114, 116, 117, 118, 119, 121, (174, 176), 179, 180,
        (185, 190), 193,
    ),
    REGRESS / "plpgsql.sql": (
        (2877, 2885), 2887, (3053, 3059), 3061, 3063, 3067, 3068,
        (3070, 3076), 3078, 3080, 3082, 3084, 3086,
        (3554, 3558), 3560, (3562, 3569), 3571, 3573,
        (3575, 3592), 3594, (3598, 3603), 3605, (3607, 3612), 3614, 3616, 3618,
    ),
    PLPGSQL / "plpgsql_record.sql": (
        (258, 259), 261, 262, 263, 264, (267, 268), 270, 271, 272, 273,
        276, 277, (279, 280), 282, 283, 284, 285, (288, 289), 291, 292, 293, 294,
        (329, 342), 343, (345, 350), 351, (353, 357), 358, (360, 364), 365,
    ),
    PLPGSQL / "plpgsql_call.sql": (
        (5, 11), 13, (17, 23), 26, (28, 34), 36, 38, 60, (62, 69), 71,
        73, 75, 77, (82, 88), 90, (93, 100), 102, (105, 117), (120, 130), (133, 142),
    ),
}


EXPECTED_ERRORS = {
    "create_procedure.sql": {1: "42883", 2: "42809", 23: "42809", 87: "0A000"},
    "plpgsql.sql": {3605: "42601", 3614: "42601", 3616: "42P01"},
    "plpgsql_record.sql": {
        **dict.fromkeys((263, 264, 272, 273, 284, 285, 293, 294, 358, 365), "42804"),
        351: "55000",
    },
    "plpgsql_call.sql": {17: "42601", 120: "42601", 133: "22005"},
}


class RoutineConnection(QueryConnection):
    def __init__(self, port):
        self.notices = []
        super().__init__(port, "upstream-routines")

    def receive(self):
        kind, body = super().receive()
        if kind == b"N":
            fields = self.error_fields(body)
            self.notices.append({key: fields[key] for key in "SCMDH" if key in fields})
        if kind == b"E":
            self.message = self.error_fields(body)["M"]
        return kind, body

    def capture(self, sql, row_type=None):
        if row_type:
            oid, = self.query(f"SELECT '{row_type}'::regtype::oid")
        self.notices = []
        self.message = None
        result = self.observe(sql)
        if row_type and result[0] == "rows":
            # User OIDs are local to each cluster. Check identity before comparing names.
            column, = result[1]
            if column[3] != int(oid[0]):
                raise ValueError(f"{row_type} has OID {oid[0]}, received {column}")
            result[1][0] = (*column[:3], row_type, *column[4:])
        return result, self.notices, self.message


def upstream_statements():
    statements = []
    for path, spans in CASES.items():
        lines = path.read_text().splitlines()
        for span in spans:
            start, end = (span, span) if isinstance(span, int) else span
            sql = "\n".join(lines[start - 1:end])
            statements.append((path.name, start, sql))
    digest = hashlib.sha256("\0".join(sql for _, _, sql in statements).encode()).hexdigest()
    if digest != "92f72c938288301c790ef6e774bd055414fb5d627a0e70bf82ce57d466793d6a":
        raise ValueError("Upstream SQL changed. Review statement ranges and expected errors.")
    return statements


def qualifications():
    for name, start, sql in upstream_statements():
        case = f"{name}:{start}"
        yield case, sql, EXPECTED_ERRORS.get(name, {}).get(start), (
            "has_hole" if case == "plpgsql_record.sql:343" else None)

    # Local controls for behavior that the upstream slices don't observe.
    yield "diagnostics", """
        DO $$
        DECLARE n bigint; x int;
        BEGIN
          SELECT i INTO x FROM generate_series(1,3) i;
          GET DIAGNOSTICS n = ROW_COUNT;
          RAISE INFO 'static %', n;
          EXECUTE 'SELECT i FROM generate_series(1,3) i' INTO x;
          GET DIAGNOSTICS n = ROW_COUNT;
          RAISE NOTICE 'dynamic %', n USING DETAIL = 'row count', HINT = 'all rows';
          BEGIN
            SELECT i INTO STRICT x FROM generate_series(1,3) i;
          EXCEPTION WHEN OTHERS THEN
            GET DIAGNOSTICS n = ROW_COUNT;
            RAISE WARNING 'strict %', n;
          END;
        END$$""", None, None
    yield "bad-result", """CREATE FUNCTION bad_result() RETURNS has_hole
        LANGUAGE sql AS $$SELECT 1$$""", "42P13", None
    yield "packed", """CREATE FUNCTION packed() RETURNS has_hole
        LANGUAGE sql AS $$SELECT (1,2)::public.has_hole$$""", None, None
    yield "identity", "SELECT packed()", None, "has_hole"
    yield "typed-null", "SELECT NULL::has_hole", None, "has_hole"
    yield "signature", """SELECT pg_get_function_result('packed'::regproc),
        pg_typeof(packed()), prorettype = 'has_hole'::regtype, proargmodes
        FROM pg_proc WHERE proname = 'packed'""", None, None
    yield "replace", """CREATE OR REPLACE FUNCTION packed() RETURNS record
        LANGUAGE sql AS $$SELECT 1,2$$""", "42P13", None
    yield "constant-null", "DO $$ DECLARE x CONSTANT int; BEGIN NULL; END $$", None, None
    yield "constant-assign", """DO $$ DECLARE x CONSTANT int := 2;
        BEGIN x := 4; END $$""", "22005", None
    yield "vector-bounds", """SELECT array_dims('1 2'::int2vector::int4[]),
        array_lower('1 2'::int2vector::smallint[],1)""", None, None
    yield "insert-target", "CREATE TABLE dst(y int)", None, None
    yield "insert-many", """CREATE PROCEDURE add_two() LANGUAGE sql
        BEGIN ATOMIC INSERT INTO dst VALUES (1),(2); END""", None, None
    yield "deparse", "SELECT pg_get_functiondef('add_two'::regproc)", None, None


def check_row_dependencies(connection):
    """Check SQLSTATE and object survival independently of DROP's cascade wording."""
    for sql, state in (
        ("CREATE TABLE dep_row(a int, b int)", None),
        ("CREATE FUNCTION dep_fn() RETURNS dep_row LANGUAGE sql AS $$ SELECT 1,2 $$", None),
        ("DROP TABLE dep_row", "2BP01"),
        ("DROP FUNCTION dep_fn()", None),
        ("CREATE VIEW dep_view AS SELECT (ROW(1,2)::dep_row).a", None),
        ("DROP TABLE dep_row", "2BP01"),
        ("DROP TABLE dep_row CASCADE", None),
        ("SELECT * FROM dep_view", "42P01"),
    ):
        result = connection.observe(sql)
        if (result[1] if result[0] == "error" else None) != state:
            raise ValueError(f"{sql}: expected SQLSTATE {state}, got {result}")


def compare(c, lisp):
    for case, sql, expected, row_type in qualifications():
        reference = c.capture(sql, row_type)
        actual = lisp.capture(sql, row_type)
        result = reference[0]
        valid = (result == ("error", expected) if expected else
                 result[0] == "rows" and len(result[3]) == 1)
        yield dict(case=case, sql=sql, c=reference, lisp=actual,
                   match=valid and reference == actual)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    owned_c_server = runpy.run_path(str(HERE / "client-capabilities.py"))["owned_c_server"]
    server = runpy.run_path(str(HERE.parent / "command-complete.py"))["OwnedLisp"]()
    try:
        server.start()
        with owned_c_server(args.postgres_bin) as (port, _), closing(RoutineConnection(port)) as c, \
                closing(RoutineConnection(server.port)) as lisp:
            cases = list(compare(c, lisp))
            for connection in (c, lisp):
                check_row_dependencies(connection)
        args.output.write_text(json.dumps(cases, indent=2) + "\n")
        misses = [case["case"] for case in cases if not case["match"]]
        print(f"{len(cases)} statements, {len(misses)} mismatches", *misses)
        if misses:
            raise SystemExit(1)
    finally:
        server.stop()
        shutil.rmtree(server.root)


if __name__ == "__main__":
    main()
