"""Capture P13 client behavior against disposable pg-lisp and C PostgreSQL servers."""

import argparse
import contextlib
import json
import os
import re
import runpy
import shutil
import socket
import struct
import subprocess
import tempfile
import time
import traceback
from pathlib import Path

import psycopg
import psycopg2
import psycopg2.extensions

from client_workflows import copy_formats, reflected_migration, type_discovery
from test_disk_space import require_test_disk_space


def dsn(port):
    return f"host=127.0.0.1 port={port} user=postgres dbname=postgres sslmode=disable connect_timeout=5"


def returning(cursor, setup):
    setup(cursor)
    cursor.execute("INSERT INTO p13_client_fixture VALUES (%s, %s) RETURNING id, label", (1, "pączek"))
    assert cursor.fetchall() == [(1, "pączek")]


def recover(cursor, setup):
    setup(cursor)
    cursor.execute("INSERT INTO p13_client_fixture VALUES (1, 'before')")
    cursor.execute("SAVEPOINT client_recovery")
    try:
        cursor.execute("INSERT INTO p13_client_fixture VALUES (1, 'duplicate')")
    except (psycopg.Error, psycopg2.Error) as error:
        assert (getattr(error, "sqlstate", None) or getattr(error, "pgcode", None)) == "23505"
    else:
        raise AssertionError("duplicate INSERT succeeded")
    cursor.execute("ROLLBACK TO client_recovery")
    cursor.execute("SELECT label FROM p13_client_fixture WHERE id = %s", (1,))
    assert cursor.fetchall() == [("before",)]


def setup_table(cursor):
    cursor.execute("CREATE TABLE p13_client_fixture (id integer PRIMARY KEY, label text)")


def prepared(cursor, setup):
    for value in (6, 21):
        cursor.execute("SELECT %s::integer AS x", (value,), prepare=True, binary=True)
        assert cursor.fetchall() == [(value,)]


def prepared_explain(cursor, setup):
    setup(cursor)
    cursor.execute("INSERT INTO p13_client_fixture VALUES (19, 'matching row')")
    query = (
        "EXPLAIN (ANALYZE, TIMING OFF, COSTS OFF, FORMAT JSON) "
        "SELECT label FROM p13_client_fixture WHERE id = %s"
    )
    for argument, expected_rows in (("19", 1), ("20", 0), (None, 0), ("19", 1)):
        cursor.execute(query, (argument,), prepare=True, binary=True)
        column, = cursor.description
        assert (column.name, column.type_code) == ("QUERY PLAN", 114)
        (document,), = cursor.fetchall()
        assert document[0]["Plan"]["Actual Rows"] == expected_rows


def access_method_metadata(cursor, setup):
    cursor.execute(
        "SELECT a.oid, a.amname, a.amhandler::oid, a.amhandler::text, "
        "p.prorettype, t.typname, p.proisstrict, p.provolatile::text, p.proargtypes::text, "
        "pg_catalog.obj_description(p.oid, 'pg_proc'), "
        "pg_catalog.obj_description(a.oid, 'pg_am') "
        "FROM pg_catalog.pg_am a JOIN pg_catalog.pg_proc p ON a.amhandler::oid = p.oid "
        "JOIN pg_catalog.pg_type t ON p.prorettype = t.oid "
        "WHERE a.amname IN ('heap', 'btree') ORDER BY a.oid",
        prepare=True,
        binary=True,
    )
    assert cursor.fetchall() == [
        (2, "heap", 3, "heap_tableam_handler", 269, "table_am_handler", True, "v", "2281",
         "row-oriented heap table access method handler", "heap table access method"),
        (403, "btree", 330, "bthandler", 325, "index_am_handler", True, "v", "2281",
         "btree index access method handler", "b-tree index access method"),
    ]
    cursor.execute(
        "SELECT objoid, description FROM pg_catalog.pg_description "
        "WHERE classoid = 2601::oid AND objsubid = 0 AND objoid IN (2::oid, 403::oid) "
        "ORDER BY objoid",
        prepare=True,
        binary=True,
    )
    assert cursor.fetchall() == [(2, "heap table access method"), (403, "b-tree index access method")]


def expect_acl_binary_output_error(cursor, sql):
    try:
        with cursor.connection.transaction():
            cursor.execute(sql, prepare=True, binary=True)
    except psycopg.Error as error:
        assert (error.sqlstate, error.diag.message_primary) == (
            "42883", "no binary output function available for type aclitem",
        ), sql
    else:
        raise AssertionError(f"non-NULL ACL unexpectedly accepted binary output: {sql}")


def language_metadata(cursor, setup):
    cursor.execute(
        "SELECT l.lanname, l.lanispl, l.lanpltrusted, "
        "l.lanplcallfoid::regprocedure::text, l.laninline::regprocedure::text, "
        "l.lanvalidator::regprocedure::text, d.description "
        "FROM pg_catalog.pg_language l JOIN pg_catalog.pg_description d "
        "ON d.classoid = l.tableoid AND d.objoid = l.oid AND d.objsubid = 0 "
        "ORDER BY l.lanname",
        prepare=True,
        binary=True,
    )
    assert cursor.fetchall() == [
        ("c", False, False, "-", "-", "fmgr_c_validator(oid)", "dynamically-loaded C functions"),
        ("internal", False, False, "-", "-", "fmgr_internal_validator(oid)", "built-in functions"),
        ("plpgsql", True, True, "plpgsql_call_handler()", "plpgsql_inline_handler(internal)",
         "plpgsql_validator(oid)", "PL/pgSQL procedural language"),
        ("sql", False, True, "-", "-", "fmgr_sql_validator(oid)", "SQL-language functions"),
    ]
    cursor.execute(
        "SELECT lanacl FROM pg_catalog.pg_language ORDER BY lanname",
        prepare=True,
        binary=True,
    )
    assert cursor.description[0].type_code == 1034
    assert cursor.fetchall() == [(None,)] * 4
    expect_acl_binary_output_error(cursor, "SELECT ARRAY[lanacl[1]] FROM pg_catalog.pg_language LIMIT 1")
    cursor.execute(
        "SELECT oid, typname, typlen, typalign::text, typstorage::text, typelem, typarray "
        "FROM pg_catalog.pg_type WHERE oid IN (1033::oid, 1034::oid) ORDER BY oid",
        prepare=True,
        binary=True,
    )
    assert cursor.fetchall() == [
        (1033, "aclitem", 16, "d", "p", 0, 1034),
        (1034, "_aclitem", -1, "d", "x", 1033, 0),
    ]


def catalog_acl_metadata(cursor, setup):
    null_acl_queries = (
        ("SELECT datacl FROM pg_catalog.pg_database WHERE datname = current_database()", 1),
        ("SELECT spcacl FROM pg_catalog.pg_tablespace WHERE spcname IN ('pg_default', 'pg_global')", 2),
        ("SELECT typacl FROM pg_catalog.pg_type WHERE oid = 23::oid", 1),
        ("SELECT nspacl FROM pg_catalog.pg_namespace WHERE nspname = 'pg_toast'", 1),
        ("SELECT proacl FROM pg_catalog.pg_proc WHERE oid = 'pg_catalog.length(text)'::regprocedure", 1),
    )
    for sql, count in null_acl_queries:
        cursor.execute(sql, prepare=True, binary=True)
        assert cursor.description[0].type_code == 1034, sql
        assert cursor.fetchall() == [(None,)] * count, sql

    cursor.execute(
        "SELECT nspname, nspacl::text FROM pg_catalog.pg_namespace "
        "WHERE nspname IN ('pg_catalog', 'public') ORDER BY nspname",
        prepare=True,
        binary=True,
    )
    assert cursor.fetchall() == [
        ("pg_catalog", "{postgres=UC/postgres,=U/postgres}"),
        ("public", "{pg_database_owner=UC/pg_database_owner,=U/pg_database_owner}"),
    ]
    cursor.execute(
        "SELECT proacl::text FROM pg_catalog.pg_proc "
        "WHERE oid = 'pg_catalog.pg_read_binary_file(text)'::regprocedure",
        prepare=True,
        binary=True,
    )
    assert cursor.fetchall() == [("{postgres=X/postgres}",)]
    for sql in (
        "SELECT nspacl FROM pg_catalog.pg_namespace WHERE nspname = 'public'",
        "SELECT proacl FROM pg_catalog.pg_proc WHERE oid = 'pg_catalog.pg_read_binary_file(text)'::regprocedure",
    ):
        expect_acl_binary_output_error(cursor, sql)


def prepared_regexp_like(cursor, setup):
    def expect_error(query, args, sqlstate, message):
        try:
            with cursor.connection.transaction():
                cursor.execute(query, args, prepare=True, binary=True)
        except psycopg.Error as error:
            assert (error.sqlstate, error.diag.message_primary) == (sqlstate, message)
        else:
            raise AssertionError(f"regexp_like accepted {query!r} with {args!r}")

    plain = "SELECT regexp_like(%s, %s)"
    flagged = "SELECT pg_catalog.regexp_like(%s, %s, %s)"
    for args, expected in ((("αβγ", "β"), True), (("Abc", "^a"), False), ((None, "a"), None)):
        cursor.execute(plain, args, prepare=True, binary=True)
        assert cursor.description[0].type_code == 16
        assert cursor.fetchone() == (expected,)
    for args, expected in (
        (("αβγ", "β", ""), True),
        (("Abc", "^a", "i"), True),
        (("Abc", "^a", "ic"), False),
        (("Abc", "(?c)^a", "i"), False),
        (("Abc", "***:(?i)^a", "bc"), True),
        (("ab", "a b", "x"), True),
        (("a\nb", "^b", "n"), True),
        (("a\nb", "a.b", "p"), False),
        (("a\nb", "^b", "w"), True),
        (("aaa", "a+", "b"), False),
        (("aaa", "a+", "e"), False),
        (("aaa", "(?e)a+", "c"), True),
        (("a+", "a+", "q"), True),
        (("ab", "***=ab", "q"), False),
        (("ab", "***=ab", "x"), True),
        (("ab", "ab", None), None),
        ((None, "[", "g"), None),
    ):
        cursor.execute(flagged, args, prepare=True, binary=True)
        assert cursor.description[0].type_code == 16
        assert cursor.fetchone() == (expected,), args
    for args, sqlstate, message in (
        (("x", "x", "g"), "22023", 'regexp_like() does not support the "global" option'),
        (("x", "x", "g🙂"), "22023", 'invalid regular expression option: "🙂"'),
        (("x", "x", "qn"), "2201B", "invalid regular expression: invalid argument to regex function"),
        (("x", "[", ""), "2201B", "invalid regular expression: brackets [] not balanced"),
    ):
        expect_error(flagged, args, sqlstate, message)
    cursor.execute(
        'CREATE TABLE p13_regexp_collation (input text COLLATE "C", '
        'pattern text COLLATE "POSIX", flags text COLLATE "POSIX")'
    )
    cursor.execute("INSERT INTO p13_regexp_collation VALUES ('A', 'a', 'i')")
    indeterminate = "could not determine which collation to use for regular expression"
    expect_error("SELECT regexp_like(input, pattern) FROM p13_regexp_collation", (), "42P22", indeterminate)
    expect_error("SELECT regexp_like(input, %s, flags) FROM p13_regexp_collation", ("a",), "42P22", indeterminate)
    conflict = "SELECT regexp_like(input, pattern, %s) FROM p13_regexp_collation"
    expect_error(conflict, ("g",), "22023", 'regexp_like() does not support the "global" option')
    expect_error(conflict, ("qn",), "2201B", "invalid regular expression: invalid argument to regex function")
    cursor.execute(
        'SELECT regexp_like(input, pattern COLLATE "C", %s) FROM p13_regexp_collation',
        ("i",), prepare=True, binary=True,
    )
    assert cursor.fetchone() == (True,)
    cursor.execute("DROP TABLE p13_regexp_collation")
    explicit = """SELECT regexp_like('a' COLLATE "C", 'a' COLLATE "POSIX")"""
    expect_error(explicit, (), "42P21", 'collation mismatch between explicit collations "C" and "POSIX"')
    expect_error(explicit + " FILTER (WHERE true)", (), "42809",
                 "FILTER specified, but regexp_like is not an aggregate function")
    expect_error(explicit + " OVER ()", (), "42809",
                 "OVER specified, but regexp_like is not a window function nor an aggregate function")
    expect_error(explicit + " OVER missing_window", (), "42809",
                 "OVER specified, but regexp_like is not a window function nor an aggregate function")
    cursor.execute(
        "SELECT oid, prosrc, proargtypes::text, prorettype, proisstrict, "
        "pg_catalog.obj_description(oid, 'pg_proc') "
        "FROM pg_catalog.pg_proc WHERE proname = 'regexp_like' ORDER BY oid"
    )
    assert cursor.fetchall() == [(6263, "regexp_like_no_flags", "25 25", 16, True, "test for regexp match"),
                                 (6264, "regexp_like", "25 25 25", 16, True, "test for regexp match")]


def prepared_contextual_types(cursor, setup):
    query = "SELECT COALESCE(%s, 7::bigint), CASE WHEN %s THEN %s ELSE 9::bigint END"
    for parameters, expected in (
        ((None, None, None), (7, 9)),
        (("8", "true", "11"), (8, 11)),
    ):
        cursor.execute(query, parameters, prepare=True, binary=True)
        assert tuple(column.type_code for column in cursor.description) == (20, 20)
        assert cursor.fetchall() == [expected]

    query = ("VALUES (1), (1), (2), (2), (3) ORDER BY 1 "
             "OFFSET %s ROWS FETCH NEXT %s ROWS WITH TIES")
    for parameters, rows in (
        (("0", "1"), [(1,), (1,)]),
        (("1", "2"), [(1,), (2,), (2,)]),
        (("1", None), [(1,), (2,), (2,), (3,)]),
    ):
        cursor.execute(query, parameters, prepare=True, binary=True)
        assert cursor.description[0].type_code == 23
        assert cursor.fetchall() == rows

    cursor.execute(
        "SELECT position(%s IN %s), position(%s IN %s::bytea), "
        "position('z' IN 'abc'), position('' IN 'abc'), position(NULL IN 'abc')",
        ("猫", "é猫b", b"\x00b", b"a\x00b"),
        prepare=True,
        binary=True,
    )
    assert tuple(column.type_code for column in cursor.description) == (23,) * 5
    assert cursor.fetchone() == (2, 2, 0, 1, None)
    cursor.execute(
        "SELECT oid, prosrc FROM pg_catalog.pg_proc "
        "WHERE proname = 'position' AND oid IN (849::oid, 2014::oid) ORDER BY oid"
    )
    assert cursor.fetchall() == [(849, "textpos"), (2014, "byteapos")]
    cursor.execute(
        'CREATE FUNCTION public."position"(text, text) RETURNS integer '
        "LANGUAGE SQL AS 'SELECT 99'"
    )
    cursor.execute("SET search_path TO public, pg_catalog")
    cursor.execute(
        """SELECT position('a' || 'b' IN 'xab'), "position"('xab'::text, 'ab'),
                  pg_catalog."position"('xab', 'ab')"""
    )
    assert cursor.fetchone() == (2, 99, 2)
    cursor.execute(
        "SELECT %s IS DISTINCT FROM 7::bigint, "
        "%s IS NOT DISTINCT FROM NULL::bigint, "
        "NULL IS DISTINCT FROM '{}'::json, "
        "NULL IS DISTINCT FROM null_row, "
        "partial_row IS NOT DISTINCT FROM NULL, "
        "1 = 1 IS DISTINCT FROM 2 = 2, "
        "false IS DISTINCT FROM 3 IN (4, 5) "
        "FROM (VALUES (NULL::integer, NULL::text)) AS null_row(i, t), "
        "(VALUES (1, NULL::text)) AS partial_row(i, t)",
        ("7", None),
        prepare=True,
        binary=True,
    )
    assert cursor.fetchone() == (False, True, True, True, False, False, False)
    cursor.execute(
        "SELECT true = NOT false, false IS DISTINCT FROM NOT false, "
        "false IS DISTINCT FROM NOT false AND false, "
        "false IS DISTINCT FROM NOT false IS TRUE"
    )
    assert cursor.fetchone() == (True, True, False, True)
    cursor.execute('SELECT 1 = 1 NOTNULL, NULL ISNULL, 1 "isnull"')
    assert cursor.description[-1].name == "isnull"
    assert cursor.fetchone() == (True, True, 1)
    cursor.execute(
        "CREATE TABLE p13_distinct_default "
        "(b boolean DEFAULT (NULL::bigint IS DISTINCT FROM 1::bigint))"
    )
    cursor.execute("INSERT INTO p13_distinct_default (b) VALUES (DEFAULT) RETURNING b")
    assert cursor.fetchone() == (True,)
    for query, error_type in (
        ("SELECT position(1 = 1 IN 'abc')", psycopg.errors.UndefinedFunction),
        ("SELECT position('a' IN NOT false)", psycopg.errors.SyntaxError),
        ("SELECT position(NOT IN 'abc')", psycopg.errors.SyntaxError),
        ("SELECT position(NULL IS DISTINCT FROM NULL IN 'x')", psycopg.errors.UndefinedFunction),
        ("SELECT position('a' IN 'abc' IN ('x'))", psycopg.errors.SyntaxError),
    ):
        try:
            with cursor.connection.transaction():
                cursor.execute(query)
        except error_type:
            pass
        else:
            raise AssertionError(f"invalid POSITION call succeeded: {query}")


def binary_integers(cursor, setup):
    for sql_type, width in (("smallint", 16), ("integer", 32), ("bigint", 64)):
        query = f"SELECT %b::{sql_type}, %b::{sql_type}"
        minimum = -(1 << (width - 1))
        maximum = -minimum - 1
        cursor.execute(query, (minimum, maximum), binary=True)
        assert cursor.fetchall() == [(minimum, maximum)]


def activity_client_endpoint(cursor, setup):
    with socket.fromfd(cursor.connection.fileno(), socket.AF_INET, socket.SOCK_STREAM) as peer:
        expected_host, expected_port = peer.getsockname()
    cursor.execute("SELECT client_addr, client_port FROM pg_catalog.pg_stat_activity "
                   "WHERE pid = pg_backend_pid()", binary=True, prepare=True)
    assert tuple(column.type_code for column in cursor.description) == (869, 23)
    host, port = cursor.fetchone()
    assert (str(host), port) == (expected_host, expected_port)


def pipeline_recovery(cursor, setup):
    connection = cursor.connection
    connection.autocommit = True
    cursor.execute("CREATE SEQUENCE p13_pipeline_seq")
    try:
        connection.autocommit = False
        recover_pipeline(cursor)
    finally:
        connection.rollback()
        connection.autocommit = True
        cursor.execute("DROP SEQUENCE p13_pipeline_seq")


def recover_pipeline(cursor):
    cursor.execute("SELECT nextval('p13_pipeline_seq')")
    assert cursor.fetchone() == (1,)
    cursor.execute("SAVEPOINT pipeline_recovery")
    connection = cursor.connection
    with connection.pipeline() as pipeline:
        cursor.execute("SELECT 1 / %s", (0,))
        cursor.execute("SELECT nextval('p13_pipeline_seq')")
        try:
            pipeline.sync()
        except psycopg.errors.DivisionByZero:
            pass
        else:
            raise AssertionError("pipeline did not report division by zero")
    # Leaving pipeline mode drains its final Sync/ReadyForQuery. Check the
    # settled transaction state, not the state while that drain is in flight.
    assert connection.info.transaction_status == psycopg.pq.TransactionStatus.INERROR
    cursor.execute("ROLLBACK TO pipeline_recovery")
    assert connection.info.transaction_status == psycopg.pq.TransactionStatus.INTRANS
    cursor.execute("SELECT currval('p13_pipeline_seq')")
    assert cursor.fetchone() == (1,)
    connection.rollback()
    assert connection.info.transaction_status == psycopg.pq.TransactionStatus.IDLE
    cursor.execute("SELECT 7")
    assert cursor.fetchone() == (7,)


def pipeline_role_memberships(cursor, setup):
    connection = cursor.connection
    connection.autocommit = True
    membership = "SELECT pg_has_role(%s, %s, 'MEMBER WITH ADMIN OPTION')"
    roles = ("p13_pipeline_member", "p13_pipeline_group")
    cursor.execute("BEGIN")
    try:
        with connection.pipeline() as pipeline:
            cursor.execute("CREATE ROLE p13_pipeline_group")
            cursor.execute("CREATE ROLE p13_pipeline_member")
            cursor.execute("GRANT p13_pipeline_group TO p13_pipeline_member WITH ADMIN OPTION")
            cursor.execute(membership, roles, prepare=True, binary=True)
            pipeline.sync()
            assert cursor.fetchone() == (True,)
        cursor.execute("SAVEPOINT role_grants")
        try:
            with connection.pipeline() as pipeline:
                cursor.execute("REVOKE p13_pipeline_group FROM p13_pipeline_member")
                cursor.execute("GRANT p13_pipeline_member TO p13_pipeline_member")
                pipeline.sync()
        except psycopg.Error as error:
            assert error.sqlstate == "0LP01", error
        else:
            raise AssertionError("role membership cycle was accepted")
        cursor.execute("ROLLBACK TO role_grants")
        cursor.execute(membership, roles, prepare=True, binary=True)
        assert cursor.fetchone() == (True,)
    finally:
        cursor.execute("ROLLBACK")


def pipeline_routine_ddl(cursor, setup):
    connection = cursor.connection
    connection.autocommit = True
    create = (
        "CREATE OR REPLACE FUNCTION p13_pipeline_routine(n integer) RETURNS integer "
        "LANGUAGE SQL IMMUTABLE AS 'SELECT coalesce(n,0) + {}'"
    )
    call = "SELECT p13_pipeline_routine(%s::integer)"
    comment = "COMMENT ON FUNCTION p13_pipeline_routine(integer) IS"
    description = "SELECT obj_description('p13_pipeline_routine(integer)'::regprocedure, 'pg_proc')"
    drop = "DROP FUNCTION p13_pipeline_routine(integer)"
    try:
        with connection.pipeline() as pipeline:
            cursor.execute(create.format(1))
            cursor.execute(call, (7,), prepare=True, binary=True)
            pipeline.sync()
            assert cursor.fetchone() == (8,)
            cursor.execute(f"{comment} 'published'", prepare=True)
            cursor.execute(create.format(2))
            cursor.execute(call, (7,), prepare=True, binary=True)
            pipeline.sync()
            assert cursor.fetchone() == (9,)
            cursor.execute(description, prepare=True, binary=True)
            assert cursor.fetchone() == ("published",)
            cursor.execute(call, (None,), prepare=True, binary=True)
            assert cursor.fetchone() == (2,)
            cursor.execute("ALTER ROUTINE p13_pipeline_routine(integer) STABLE STRICT", prepare=True)
            pipeline.sync()
            assert cursor.statusmessage == "ALTER ROUTINE"
            cursor.execute(call, (None,), prepare=True, binary=True)
            assert cursor.fetchone() == (None,)
            cursor.execute("ALTER FUNCTION p13_pipeline_routine(integer) CALLED ON NULL INPUT", prepare=True)
            cursor.execute(f"{comment} 'rolled back'", prepare=True)
            cursor.execute(drop)
            cursor.execute("DROP FUNCTION pg_catalog.lower(text)")
            try:
                pipeline.sync()
            except psycopg.errors.DependentObjectsStillExist:
                pass
            else:
                raise AssertionError("pipeline did not reject dropping a pinned routine")
        assert connection.info.transaction_status == psycopg.pq.TransactionStatus.IDLE
        cursor.execute(call, (7,), prepare=True, binary=True)
        assert cursor.fetchone() == (9,)
        cursor.execute(call, (None,), prepare=True, binary=True)
        assert cursor.fetchone() == (None,)
        cursor.execute(description, prepare=True, binary=True)
        assert cursor.fetchone() == ("published",)
    finally:
        cursor.execute("DROP FUNCTION IF EXISTS p13_pipeline_routine(integer)")


def pipeline_catalog_migration(cursor, setup):
    connection = cursor.connection
    connection.autocommit = True
    create = "CREATE TABLE public.p13_pipeline_table (id integer PRIMARY KEY)"
    cursor.execute("SET search_path = pg_catalog")
    try:
        with connection.pipeline() as pipeline:
            cursor.execute(create)
            cursor.execute("INSERT INTO public.p13_pipeline_table VALUES (%s)", (7,))
            cursor.execute("ALTER TABLE public.p13_pipeline_table ADD COLUMN revision integer DEFAULT 1")
            cursor.execute("CREATE INDEX p13_pipeline_revision_idx ON public.p13_pipeline_table (revision)")
            cursor.execute("CREATE VIEW public.p13_pipeline_view AS SELECT id, revision FROM public.p13_pipeline_table")
            cursor.execute(
                "UPDATE public.p13_pipeline_table SET (id, revision) = ROW(%s, revision + 1)",
                (8,), prepare=True,
            )
            cursor.execute("SELECT id, revision FROM public.p13_pipeline_view", binary=True)
            pipeline.sync()
            assert cursor.fetchone() == (8, 2)

            cursor.execute("DROP VIEW public.p13_pipeline_view")
            cursor.execute("DROP INDEX public.p13_pipeline_revision_idx")
            cursor.execute(create)
            try:
                pipeline.sync()
            except psycopg.errors.DuplicateTable:
                pass
            else:
                raise AssertionError("migration did not reject a duplicate table")

        assert connection.info.transaction_status == psycopg.pq.TransactionStatus.IDLE
        cursor.execute("SELECT id, revision FROM public.p13_pipeline_view")
        assert cursor.fetchone() == (8, 2)
        cursor.execute("SELECT to_regclass('public.p13_pipeline_revision_idx') IS NOT NULL")
        assert cursor.fetchone() == (True,)
        with connection.pipeline() as pipeline:
            cursor.execute("DROP VIEW public.p13_pipeline_view")
            cursor.execute("DROP INDEX public.p13_pipeline_revision_idx")
            cursor.execute("DROP TABLE public.p13_pipeline_table")
            pipeline.sync()
        cursor.execute("SELECT to_regclass('public.p13_pipeline_table') IS NULL")
        assert cursor.fetchone() == (True,)
        cursor.execute(create)
        cursor.execute("DROP TABLE IF EXISTS p13_pipeline_table, public.p13_pipeline_table")
        cursor.execute("SELECT to_regclass('public.p13_pipeline_table') IS NULL")
        assert cursor.fetchone() == (True,)
    finally:
        cursor.execute("DROP VIEW IF EXISTS public.p13_pipeline_view")
        cursor.execute("DROP TABLE IF EXISTS public.p13_pipeline_table")
        cursor.execute("RESET search_path")


def server_cursor(connection):
    with connection.cursor(name="p13_stream") as cursor:
        cursor.execute("SELECT id FROM (VALUES (1), (2), (3)) AS v(id) ORDER BY id")
        assert cursor.fetchmany(2) == [(1,), (2,)]
        assert cursor.fetchone() == (3,)
        assert cursor.fetchone() is None
    with connection.cursor() as cursor:
        cursor.execute("VALUES (NULL, 'x'), (NULL, 'y'), (2147483648::bigint, 'z')")
        assert cursor.description[0].type_code == 20
        assert cursor.fetchall() == [(None, "x"), (None, "y"), (2147483648, "z")]


def server_cursor_table(connection):
    with connection.cursor() as setup:
        setup.execute("CREATE TABLE p13_cursor_rows (id integer PRIMARY KEY)")
        setup.execute("INSERT INTO p13_cursor_rows VALUES (3), (2), (1)")
        with connection.cursor(name="p13_table_stream") as cursor:
            cursor.execute("SELECT id FROM p13_cursor_rows WHERE id >= %s ORDER BY id", (1,))
            assert cursor.fetchmany(2) == [(1,), (2,)]
            assert cursor.description[0].name == "id"
            setup.execute("UPDATE p13_cursor_rows SET id = 4 WHERE id = 3")
            assert cursor.fetchone() == (3,)
            assert cursor.fetchone() is None
        setup.execute("DECLARE p13_movement NO SCROLL CURSOR FOR SELECT id FROM p13_cursor_rows ORDER BY id")
        setup.execute("FETCH FORWARD 0 FROM p13_movement")
        assert setup.fetchall() == []
        setup.execute("MOVE FORWARD 1 IN p13_movement")
        assert setup.rowcount == 1
        setup.execute("MOVE FORWARD 0 IN p13_movement")
        assert setup.rowcount == 1
        setup.execute("FETCH ALL FROM p13_movement")
        assert setup.fetchall() == [(2,), (4,)]
        setup.execute("CLOSE ALL")


def binary_command_results(cursor, _setup):
    cursor.execute("CREATE TABLE p13_binary_command (id integer)")
    cursor.execute("SET application_name = p13_binary_command", prepare=True, binary=True)
    assert cursor.statusmessage == "SET" and cursor.description is None
    cursor.execute("INSERT INTO p13_binary_command VALUES (%s)", (7,), prepare=True, binary=True)
    assert cursor.statusmessage == "INSERT 0 1" and cursor.description is None
    cursor.execute("SELECT id, current_setting('application_name') FROM p13_binary_command")
    assert cursor.fetchall() == [(7, "p13_binary_command")]
    cursor.execute("RESET application_name", prepare=True, binary=True)
    assert cursor.statusmessage == "RESET" and cursor.description is None


def name_index_keys(cursor, _setup):
    cursor.execute("CREATE TABLE p13_name_key (label text)")
    cursor.execute("INSERT INTO p13_name_key VALUES ('a'), ('Z'), ('é'), (NULL)")
    cursor.execute("CREATE UNIQUE INDEX p13_name_idx ON p13_name_key ((label::name))")
    cursor.execute(
        "SELECT oid, opcfamily, opcintype, opckeytype FROM pg_opclass "
        "WHERE opcname = 'name_ops' AND opcmethod = 403"
    )
    assert cursor.fetchall() == [(10028, 1994, 19, 2275)]
    cursor.execute(
        "SELECT a.atttypid, a.attlen, a.attcollation, t.typname, t.typlen, t.typalign, t.typstorage "
        "FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid "
        "WHERE a.attrelid = 'p13_name_idx'::regclass AND a.attnum = 1"
    )
    assert cursor.fetchall() == [(2275, -2, 100, "cstring", -2, "c", "p")]
    cursor.execute("SELECT indcollation::text FROM pg_index WHERE indexrelid = 'p13_name_idx'::regclass")
    assert cursor.fetchall() == [("100",)]
    cursor.execute('CREATE INDEX p13_name_c_idx ON p13_name_key ((label::name COLLATE "POSIX"))')
    cursor.execute("SELECT indcollation::text FROM pg_index WHERE indexrelid = 'p13_name_c_idx'::regclass")
    assert cursor.fetchall() == [("951",)]
    cursor.execute("SELECT pg_get_indexdef('p13_name_idx'::regclass, 1, true)")
    assert cursor.fetchall() == [("(label::name)",)]
    cursor.execute("SELECT label FROM p13_name_key ORDER BY label::name")
    assert cursor.fetchall() == [("Z",), ("a",), ("é",), (None,)]
    cursor.execute("INSERT INTO p13_name_key VALUES (%s)", ("x" * 63 + "a",))
    try:
        with cursor.connection.transaction():
            cursor.execute("INSERT INTO p13_name_key VALUES (%s)", ("x" * 63 + "b",))
    except psycopg.errors.UniqueViolation:
        pass
    else:
        raise AssertionError("name keys that truncate to the same value must conflict")
    cursor.execute("UPDATE p13_name_key SET label = 'A' WHERE label::name = 'a'::name")
    assert cursor.rowcount == 1
    cursor.execute("INSERT INTO p13_name_key VALUES ('a')")
    cursor.execute("SELECT label FROM p13_name_key WHERE label::name = %s::name", ("A",))
    assert cursor.fetchall() == [("A",)]
    cursor.execute("CREATE TABLE p13_index_labels (label text, name_label text, id integer)")
    cursor.execute("CREATE INDEX p13_plain_labels_idx ON p13_index_labels (label, label)")
    cursor.execute(
        "CREATE INDEX p13_index_labels_idx ON p13_index_labels "
        "(name_label, (label::name), (label::name), (lower(label)), (id + 1), label, "
        "(id::numeric), (id::bigint), (id::oid), (label::varchar(7)), (id::numeric(8,2)), (id::bit(8)))"
    )
    index_names = (
        "SELECT attname FROM pg_attribute "
        "WHERE attrelid = 'p13_index_labels_idx'::regclass ORDER BY attnum"
    )
    expected_names = [(name,) for name in (
        "name_label", "name_label1", "name_label2", "lower_label", "id_1", "label",
        "numeric_id", "int8_id", "id", "varchar_label_11_t", "numeric_numeric_id_524294", "bit_id_8",
    )]
    cursor.execute(index_names)
    assert cursor.fetchall() == expected_names
    cursor.execute("ALTER TABLE p13_index_labels RENAME COLUMN label TO renamed")
    cursor.execute(index_names)
    assert cursor.fetchall() == expected_names
    cursor.execute(
        "SELECT attname FROM pg_attribute "
        "WHERE attrelid = 'p13_plain_labels_idx'::regclass ORDER BY attnum"
    )
    assert cursor.fetchall() == [("label",), ("label1",)]
    wide_column = "é" * 31 + "a"
    cursor.execute(f'CREATE TABLE p13_utf8_keys ("{wide_column}" text)')
    cursor.execute(
        f'CREATE INDEX p13_utf8_key_idx ON p13_utf8_keys '
        f'(("{wide_column}"::name), ("{wide_column}"::name))'
    )
    cursor.execute(
        "SELECT attname FROM pg_attribute "
        "WHERE attrelid = 'p13_utf8_key_idx'::regclass ORDER BY attnum"
    )
    assert cursor.fetchall() == [("name_" + "é" * 29,), ("name_" + "é" * 28 + "1",)]


def binary_server_cursor(connection):
    with connection.cursor(name="p13_binary_stream", binary=True) as cursor:
        cursor.execute("VALUES (%s::bigint), (0::bigint), (9223372036854775807::bigint)",
                       (-9223372036854775808,))
        assert cursor.fetchmany(1) == [(-9223372036854775808,)]
        with connection.cursor() as text_fetch:
            text_fetch.execute("FETCH NEXT FROM p13_binary_stream")
            assert text_fetch.fetchall() == [(0,)]
            assert text_fetch.pgresult.fformat(0) == 0
        assert cursor.fetchone() == (9223372036854775807,)
        assert cursor.pgresult.fformat(0) == 1
        assert cursor.fetchone() is None
    with connection.cursor() as cursor:
        cursor.execute("DECLARE p13_move CURSOR FOR VALUES (7), (8), (9)")
        for expected in ("MOVE 1", "MOVE 1", "MOVE 1", "MOVE 0"):
            cursor.execute("MOVE NEXT FROM p13_move", prepare=True, binary=True)
            assert cursor.statusmessage == expected and cursor.description is None
        cursor.execute("CLOSE p13_move")
        cursor.execute("DECLARE p13_declared_binary BINARY CURSOR FOR VALUES (7::smallint), (8::smallint)")
        cursor.execute("FETCH NEXT FROM p13_declared_binary")
        assert cursor.fetchone() == (7,)
        assert cursor.pgresult.fformat(0) == 1
        cursor.execute("FETCH NEXT FROM p13_declared_binary", prepare=True)
        assert cursor.fetchone() == (8,)
        assert cursor.pgresult.fformat(0) == 0
        cursor.execute("CLOSE p13_declared_binary")
        cursor.execute("CREATE TABLE p13_bound_cursor_filter (id bigint)")
        cursor.execute("INSERT INTO p13_bound_cursor_filter VALUES (1), (2), (3), (NULL)")
    for bound, expected in ((3, [(1,), (2,)]), (None, []), (2, [(1,)])):
        with connection.cursor(name="p13_bound_filter", binary=True) as cursor:
            cursor.execute("SELECT id FROM p13_bound_cursor_filter WHERE %s > id ORDER BY id",
                           (bound,))
            assert cursor.fetchmany(1) == expected[:1]
            assert cursor.fetchall() == expected[1:]


def regex_operators(cursor, setup):
    cursor.execute(
        'SELECT %s::name ~ %s COLLATE pg_catalog.default, %s::text !~ %s, '
        'NULL::text ~ %s, %s::"char" ~ %s',
        ("foo", "(?<=f)oo", "🦉", "^.$", "[", "x", "^x$"),
    )
    assert cursor.fetchone() == (True, False, None, True)
    cursor.execute("SELECT %s ~* %s, %s !~* %s, %s ~* %s, %s ~* %s, NULL::text !~* %s",
                   ("Word", "^word$", "Word", "^word$", "Word", "(?c)^word$", "A.B", "***=a.b", "["),
                   prepare=True)
    assert cursor.fetchone() == (True, False, False, True, None)
    cursor.execute("SELECT %s OPERATOR(pg_catalog.~*) %s, %s OPERATOR(pg_catalog.!~*) %s",
                   ("Word", "^word$", "Word", "^word$"), prepare=True, binary=True)
    assert cursor.fetchone() == (True, False)
    with cursor.connection.transaction():
        cursor.execute("SAVEPOINT bad_regex")
        try:
            cursor.execute("SELECT 'x'::name ~ '['")
        except psycopg.errors.InvalidRegularExpression as error:
            assert error.sqlstate == "2201B"
        else:
            raise AssertionError("invalid regular expression accepted")
        cursor.execute("ROLLBACK TO bad_regex")
        cursor.execute(r"SELECT 'word!'::text ~ %s", (r"\mword\M",))
        assert cursor.fetchone() == (True,)
        negated_match = "SELECT %s !~* %s"
        cursor.execute(negated_match, ("Word", "^another$"), prepare=True)
        assert cursor.fetchone() == (True,)
        try:
            cursor.execute(negated_match, ("Word", "["), prepare=True)
        except psycopg.errors.InvalidRegularExpression:
            pass
        else:
            raise AssertionError("prepared case-insensitive operator accepted an invalid pattern")
        cursor.execute("ROLLBACK TO bad_regex")
        cursor.execute(negated_match, ("Word", "^word$"), prepare=True)
        assert cursor.fetchone() == (False,)
    verify_named_regex_recovery(cursor.connection.info.port)


def verify_named_regex_recovery(port):
    from binary_values import bind, cycle, frame, parse
    from parking_wire import RawConnection

    statement = b"regex_recovery"
    execute = frame(b"E", bytes(5))
    with contextlib.closing(RawConnection(port, "named-regex-recovery")) as peer:
        peer.query("BEGIN")
        assert peer.ready_status == b"T"
        assert cycle(peer, [parse("SELECT 7 WHERE $1 !~* $2", name=statement)]) == []
        peer.query("SAVEPOINT regex_input")
        bad = bind((b"Word", b"["), statement=statement)
        assert cycle(peer, [bad, execute]) == [(b"E", "2201B")]
        assert peer.ready_status == b"E"
        peer.query("ROLLBACK TO regex_input")
        assert peer.ready_status == b"T"
        good = bind((b"Word", b"^other$"), statement=statement)
        assert cycle(peer, [good, execute]) == [(b"D", struct.pack("!Hi1s", 1, 1, b"7"))]
        peer.query("ROLLBACK")
        assert peer.ready_status == b"I"


def catalog_visibility(cursor, setup):
    cursor.execute("SET search_path TO public, pg_catalog")
    cursor.execute("CREATE TABLE pg_class (id integer PRIMARY KEY)")
    cursor.execute("RESET search_path")
    query = (
        "SELECT relnamespace, pg_catalog.pg_table_is_visible(oid) "
        "FROM pg_catalog.pg_class WHERE relname = 'pg_class' ORDER BY relnamespace"
    )
    cursor.execute(query)
    assert cursor.fetchall() == [(11, True), (2200, False)]
    cursor.execute("SET search_path TO public, pg_catalog")
    cursor.execute(query)
    assert cursor.fetchall() == [(11, False), (2200, True)]
    cursor.execute("SELECT pg_catalog.pg_table_is_visible(oid) FROM pg_catalog.pg_class "
                   "WHERE relnamespace = 2200 AND relkind = 'i' AND relname = 'pg_class_pkey'")
    assert cursor.fetchall() == [(True,)]
    cursor.execute("SELECT pg_catalog.pg_table_is_visible(4294967295::oid)")
    assert cursor.fetchone() == (None,)


def regtype_casts(cursor, setup):
    cursor.execute(
        "SELECT 23::oid::pg_catalog.regtype::text, 'integer[]'::regtype::oid, "
        "'pg_catalog._int4'::regtype::text, 'varchar(25)'::regtype::text, "
        "0::oid::regtype::text, 4294967295::oid::regtype::text, "
        "NULL::oid::regtype::text, 'xid'::regtype::text, 'bigint'::regtype"
    )
    assert cursor.description[-1].type_code == 2206
    assert cursor.fetchone() == (
        "integer", 1007, "integer[]", "character varying", "-", "4294967295", None, "xid", "bigint"
    )
    rows = cursor.execute("""
        SELECT oid, typrelid, typelem, typarray FROM pg_catalog.pg_type
        WHERE oid IN (19, 22, 23, 30, 1007) ORDER BY oid
    """).fetchall()
    assert rows == [
        (19, 0, 18, 1003),
        (22, 0, 21, 1006),
        (23, 0, 0, 1007),
        (30, 0, 26, 1013),
        (1007, 0, 23, 0),
    ]
    assert cursor.execute("""
        SELECT attnum FROM pg_catalog.pg_attribute
        WHERE attrelid = 'pg_catalog.pg_type'::regclass AND attname = 'typacl'
    """).fetchone() == (32,)


def relation_access_methods(cursor, setup):
    cursor.execute("CREATE TABLE p13_am_table (id integer PRIMARY KEY CHECK (id > 0))")
    cursor.execute("CREATE VIEW p13_am_view AS SELECT id FROM p13_am_table")
    cursor.execute(
        "SELECT c.relname, a.amname, c.relhasindex, c.relchecks, "
        "c.relpersistence::text, c.relhasrules "
        "FROM pg_catalog.pg_class c LEFT JOIN pg_catalog.pg_am a ON c.relam = a.oid "
        "WHERE c.relname IN ('p13_am_table', 'p13_am_table_pkey', 'p13_am_view') "
        "ORDER BY c.relname"
    )
    assert cursor.fetchall() == [
        ("p13_am_table", "heap", True, 1, "p", False),
        ("p13_am_table_pkey", "btree", False, 0, "p", False),
        ("p13_am_view", None, False, 0, "p", True),
    ]


def format_type_catalog(cursor, setup):
    cursor.execute(
        "SELECT pg_catalog.format_type(1043::oid, 29), "
        "pg_catalog.format_type(1015::oid, 29), "
        "pg_catalog.format_type(1083::oid, 2), "
        "pg_catalog.format_type(1184::oid, 4), "
        "pg_catalog.format_type(1560::oid, NULL), "
        "pg_catalog.format_type(1560::oid, -1), "
        "pg_catalog.format_type(0::oid, -1), "
        "pg_catalog.format_type(4294967295::oid, -1), "
        "pg_catalog.format_type(NULL, -1)"
    )
    assert cursor.fetchone() == (
        "character varying(25)", "character varying(25)[]", "time(2) without time zone",
        "timestamp(4) with time zone", "bit", '"bit"', "-", "???", None
    )
    cursor.execute("CREATE TABLE p13_formatted_types (label varchar(17), amount numeric(12,-2), at time(3))")
    cursor.execute(
        "SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod) "
        "FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid "
        "WHERE c.relname = 'p13_formatted_types' AND a.attnum > 0 ORDER BY a.attnum"
    )
    assert cursor.fetchall() == [
        ("label", "character varying(17)"), ("amount", "numeric(12,-2)"),
        ("at", "time(3) without time zone"),
    ]


def column_defaults_catalog(cursor, setup):
    cursor.connection.autocommit = True
    cursor.execute("CREATE TABLE p13_default_catalog (id integer DEFAULT 7, label text)")
    query = (
        "SELECT a.attname, a.atthasdef, pg_catalog.pg_get_expr(d.adbin, d.adrelid, true), co.collname "
        "FROM pg_catalog.pg_class c JOIN pg_catalog.pg_attribute a ON c.oid = a.attrelid "
        "LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum "
        "LEFT JOIN pg_catalog.pg_collation co ON co.oid = a.attcollation "
        "WHERE c.relname = 'p13_default_catalog' AND a.attnum > 0 ORDER BY a.attnum"
    )
    try:
        cursor.execute(query)
        assert cursor.fetchall() == [("id", True, "7", None), ("label", False, None, "default")]
        cursor.execute("ALTER TABLE p13_default_catalog ALTER COLUMN id SET DEFAULT 9")
        cursor.execute(query)
        assert cursor.fetchall() == [("id", True, "9", None), ("label", False, None, "default")]
        cursor.execute("ALTER TABLE p13_default_catalog ALTER COLUMN id DROP DEFAULT")
        cursor.execute(query)
        assert cursor.fetchall() == [("id", False, None, None), ("label", False, None, "default")]
    finally:
        cursor.execute("DROP TABLE p13_default_catalog")


def mixed_from_join(cursor, setup):
    prefix = "FROM (VALUES (1)) a(k), (VALUES (2)) b(k)"
    cursor.execute(f"SELECT * {prefix} JOIN (VALUES (2)) c(k) USING (k)")
    assert cursor.fetchall() == [(1, 2)]
    cursor.execute(
        f"SELECT a.k, b.k, c.k {prefix} LEFT JOIN (VALUES (3)) c(k) ON b.k = c.k"
    )
    assert cursor.fetchall() == [(1, 2, None)]
    cursor.execute(
        "SELECT a.k,b.k,c.k FROM (VALUES (10),(20)) a(k), "
        "(VALUES (1),(2)) b(k) FULL JOIN (VALUES (2),(3)) c(k) ON b.k=c.k ORDER BY 1,2,3"
    )
    assert cursor.fetchall() == [
        (10, 1, None), (10, 2, 2), (10, None, 3),
        (20, 1, None), (20, 2, 2), (20, None, 3),
    ]
    cursor.execute(
        "SELECT a.id,k FROM (VALUES (10)) a(id), "
        "(VALUES (1)) b(k) RIGHT JOIN (VALUES (2)) c(k) USING(k)"
    )
    assert cursor.fetchall() == [(10, 2)]
    cursor.execute(
        "SELECT a.k,b.k,c.k FROM (SELECT 10 k WHERE false) a, "
        "(VALUES (1)) b(k) RIGHT JOIN (VALUES (2)) c(k) ON b.k=c.k"
    )
    assert cursor.fetchall() == []
    cursor.execute(
        "SELECT row_to_json(b),row_to_json(c) FROM (VALUES (10)) a(k), "
        "(VALUES (NULL::int)) b(k) FULL JOIN (VALUES (NULL::int)) c(k) ON false "
        "ORDER BY row_to_json(b)::text NULLS FIRST"
    )
    assert cursor.fetchall() == [(None, {"k": None}), ({"k": None}, None)]
    cursor.execute(
        "SELECT a.k,b.k,c.k FROM (VALUES (10),(20)) a(k), (VALUES (1)) b(k) "
        "FULL JOIN LATERAL (SELECT a.k) c ON b.k=c.k ORDER BY 1,2,3"
    )
    assert cursor.fetchall() == [(10, 1, None), (10, None, 10), (20, 1, None), (20, None, 20)]
    cursor.execute(
        "SELECT a.k,b.k,c.k FROM (VALUES (10),(20)) a(k), LATERAL (SELECT a.k) b "
        "FULL JOIN (VALUES (10),(30)) c(k) ON b.k=c.k ORDER BY 1,2,3"
    )
    assert cursor.fetchall() == [(10, 10, 10), (10, None, 30), (20, 20, None),
                                 (20, None, 10), (20, None, 30)]
    cursor.execute(
        "SELECT a.k,d.k FROM (VALUES (10),(20)) a(k), (VALUES (1)) b(k) "
        "FULL JOIN (VALUES (3)) c(k) ON b.k=c.k "
        "CROSS JOIN LATERAL (SELECT coalesce(b.k,c.k)+a.k) d(k) ORDER BY 1,2"
    )
    assert cursor.fetchall() == [(10, 11), (10, 13), (20, 21), (20, 23)]
    cursor.execute("SAVEPOINT invalid_join_scope")
    try:
        cursor.execute(f"SELECT a.k {prefix} JOIN (VALUES (1)) c(k) ON a.k = c.k")
    except psycopg.Error as error:
        assert error.sqlstate == "42P01"
    else:
        raise AssertionError("JOIN ON resolved a preceding comma item")
    cursor.execute("ROLLBACK TO SAVEPOINT invalid_join_scope")
    for join_type in ("RIGHT", "FULL"):
        try:
            with cursor.connection.transaction():
                cursor.execute(
                    f"SELECT a.k {prefix} {join_type} JOIN LATERAL (SELECT b.k) c ON b.k = c.k"
                )
        except psycopg.Error as error:
            assert error.sqlstate == "42P10", error
        else:
            raise AssertionError("RIGHT or FULL JOIN resolved its left input in the LATERAL right input")


def index_definition_catalog(cursor, setup):
    cursor.execute("CREATE TABLE p13_index_definitions (key integer PRIMARY KEY)")
    cursor.execute(
        "SELECT pg_catalog.pg_get_indexdef(i.indexrelid), "
        "pg_catalog.pg_get_indexdef(i.indexrelid, 0, true), "
        "pg_catalog.pg_get_indexdef(i.indexrelid, 1, true), "
        "pg_catalog.pg_get_indexdef(i.indexrelid, 6, true), "
        "pg_catalog.pg_get_indexdef(0::oid), i.indisclustered, i.indisreplident, i.indkey[0], i.indkey[-1] "
        "FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid = i.indrelid "
        "WHERE c.relname = 'p13_index_definitions'"
    )
    definition, pretty, key, absent, unknown, clustered, identity, attnum, before_first = cursor.fetchone()
    assert definition == (
        "CREATE UNIQUE INDEX p13_index_definitions_pkey "
        "ON public.p13_index_definitions USING btree (key)"
    )
    assert pretty == (
        "CREATE UNIQUE INDEX p13_index_definitions_pkey "
        "ON p13_index_definitions USING btree (key)"
    )
    assert (key, absent, unknown, clustered, identity) == (
        "key", "", None, False, False,
    )
    assert (attnum, before_first) == (1, None)
    cursor.execute('CREATE TABLE "Index Table" ("select" integer, "Mixed""Case" integer)')
    cursor.execute('CREATE INDEX "Mixed Index" ON "Index Table" ("select", "Mixed""Case")')
    cursor.execute(
        'SELECT pg_get_indexdef(c.oid), pg_get_indexdef(c.oid, 1, true), pg_get_indexdef(c.oid, 2, true) '
        "FROM pg_class c WHERE c.relname = 'Mixed Index'"
    )
    assert cursor.fetchone() == (
        'CREATE INDEX "Mixed Index" ON public."Index Table" USING btree ("select", "Mixed""Case")',
        '"select"', '"Mixed""Case"',
    )
    cursor.execute('CREATE TABLE p13_expression_names ("select" text)')
    cursor.execute('CREATE INDEX p13_function_key ON p13_expression_names (lower("select")) '
                   'WHERE length("select") > 0')
    cursor.execute(
        "SELECT pg_get_indexdef(oid), pg_get_indexdef(oid, 1, true) "
        "FROM pg_class WHERE relname = 'p13_function_key'"
    )
    assert cursor.fetchone() == (
        'CREATE INDEX p13_function_key ON public.p13_expression_names USING btree (lower("select")) '
        'WHERE (length("select") > 0)',
        'lower("select")',
    )
    cursor.execute('CREATE INDEX p13_cast_key ON "Index Table" (("select"::bigint))')
    cursor.execute(
        "SELECT pg_get_indexdef(oid), pg_get_indexdef(oid, 1, true) "
        "FROM pg_class WHERE relname = 'p13_cast_key'"
    )
    assert cursor.fetchone() == (
        'CREATE INDEX p13_cast_key ON public."Index Table" USING btree ((("select")::bigint))',
        '("select"::bigint)',
    )
    cursor.execute(
        'CREATE INDEX p13_arithmetic_cast_key ON "Index Table" ((("select" + 1)::bigint)) '
        'WHERE "select"::bigint < ("select" + 1)::bigint'
    )
    cursor.execute(
        "SELECT pg_get_indexdef(c.oid), pg_get_indexdef(c.oid, 1, true), pg_get_indexdef(c.oid, 0, true), "
        "pg_get_expr(i.indpred, i.indrelid), pg_get_expr(i.indpred, i.indrelid, true) "
        "FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid WHERE c.relname = 'p13_arithmetic_cast_key'"
    )
    assert cursor.fetchone() == (
        'CREATE INDEX p13_arithmetic_cast_key ON public."Index Table" USING btree (((("select" + 1))::bigint)) '
        'WHERE (("select")::bigint < (("select" + 1))::bigint)',
        '(("select" + 1)::bigint)',
        'CREATE INDEX p13_arithmetic_cast_key ON "Index Table" USING btree ((("select" + 1)::bigint)) '
        'WHERE "select"::bigint < ("select" + 1)::bigint',
        '(("select")::bigint < (("select" + 1))::bigint)',
        '"select"::bigint < ("select" + 1)::bigint',
    )
    cursor.execute(
        'CREATE INDEX p13_nested_arithmetic ON "Index Table" '
        '(("select" + (2 * "select")), (("select" - 2) - 1), '
        '("select" - (2 - "Mixed""Case")), (("select" + 2) * "Mixed""Case"))'
    )
    cursor.execute(
        "SELECT pg_get_indexdef(oid, 1, true), pg_get_indexdef(oid, 2, true), "
        "pg_get_indexdef(oid, 3, true), pg_get_indexdef(oid, 4, true) "
        "FROM pg_class WHERE relname = 'p13_nested_arithmetic'"
    )
    assert cursor.fetchone() == (
        '("select" + 2 * "select")',
        '("select" - 2 - 1)',
        '("select" - (2 - "Mixed""Case"))',
        '(("select" + 2) * "Mixed""Case")',
    )
    cursor.execute(
        'CREATE INDEX p13_boolean_predicate ON "Index Table" ("select") '
        'WHERE ("select" > 0 OR "Mixed""Case" IS NULL) '
        'AND NOT ("Mixed""Case" < 2 AND "select" < 4) '
        'AND ("select" > 7 OR "select" < 9 AND "Mixed""Case" IS NOT NULL)'
    )
    cursor.execute(
        "SELECT pg_get_expr(i.indpred, i.indrelid, true) "
        "FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid WHERE c.relname = 'p13_boolean_predicate'"
    )
    assert cursor.fetchone() == (
        '("select" > 0 OR "Mixed""Case" IS NULL) '
        'AND NOT ("Mixed""Case" < 2 AND "select" < 4) '
        'AND ("select" > 7 OR "select" < 9 AND "Mixed""Case" IS NOT NULL)',
    )
    cursor.execute(
        'CREATE INDEX p13_quantified_predicate ON "Index Table" ("select") '
        """WHERE "select" = ANY ('{1,2}') OR "select" <> ALL ('{3,4}'::integer[])"""
    )
    cursor.execute(
        "SELECT pg_get_expr(i.indpred, i.indrelid), pg_get_expr(i.indpred, i.indrelid, true) "
        "FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid WHERE c.relname = 'p13_quantified_predicate'"
    )
    predicate = """("select" = ANY ('{1,2}'::integer[])) OR ("select" <> ALL ('{3,4}'::integer[]))"""
    assert cursor.fetchone() == (f"({predicate})", predicate)
    nested_cast_index_definition(cursor)
    index_literal_predicate(cursor)
    index_function_qualification(cursor)
    case_index_definitions(cursor)


def index_literal_predicate(cursor):
    cursor.execute(
        """CREATE INDEX p13_text_predicate ON p13_expression_names ("select") WHERE "select" = 'it''s'"""
    )
    cursor.execute(
        "SELECT pg_get_expr(i.indpred, i.indrelid), pg_get_expr(i.indpred, i.indrelid, true) "
        "FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = 'p13_text_predicate'"
    )
    predicate = """"select" = 'it''s'::text"""
    assert cursor.fetchone() == (f"({predicate})", predicate)
    cursor.execute("CREATE TABLE p13_literal_types (i integer, b bigint, n numeric)")
    cursor.execute(
        "CREATE INDEX p13_numeric_predicate ON p13_literal_types (i) "
        "WHERE i = -7 OR b = 2147483648 OR (n = 1.25 OR n = 2.5)"
    )
    cursor.execute(
        "SELECT pg_get_expr(i.indpred, i.indrelid), pg_get_expr(i.indpred, i.indrelid, true) "
        "FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = 'p13_numeric_predicate'"
    )
    assert cursor.fetchone() == (
        "((i = '-7'::integer) OR (b = '2147483648'::bigint) OR ((n = 1.25) OR (n = 2.5)))",
        "i = '-7'::integer OR b = '2147483648'::bigint OR n = 1.25 OR n = 2.5",
    )


def index_function_qualification(cursor):
    cursor.execute(
        'CREATE INDEX p13_qualified_function ON p13_expression_names (pg_catalog.lower("select"))'
    )
    cursor.execute(
        "CREATE FUNCTION public.lower(text) RETURNS text IMMUTABLE "
        "LANGUAGE sql AS $$SELECT 'shadowed'$$"
    )
    query = (
        "SELECT pg_get_indexdef(oid, 1, true) FROM pg_class "
        "WHERE relname IN ('p13_function_key', 'p13_qualified_function') ORDER BY relname"
    )
    cursor.execute("SET LOCAL search_path TO pg_catalog, public")
    assert cursor.execute(query).fetchall() == [('lower("select")',)] * 2
    cursor.execute("SET LOCAL search_path TO public, pg_catalog")
    assert cursor.execute(query).fetchall() == [('pg_catalog.lower("select")',)] * 2
    cursor.execute("DROP FUNCTION public.lower(text)")
    cursor.execute(
        "CREATE FUNCTION public.lower(integer) RETURNS text IMMUTABLE "
        "LANGUAGE sql AS $$SELECT 'integer only'$$"
    )
    assert cursor.execute(query).fetchall() == [('lower("select")',)] * 2
    cursor.execute("DROP FUNCTION public.lower(integer)")
    cursor.execute("SET LOCAL search_path TO DEFAULT")


def nested_cast_index_definition(cursor):
    cursor.execute(
        'CREATE INDEX p13_nested_casts ON "Index Table" '
        '((abs("select")::bigint), (coalesce("select", 0)::bigint), '
        '(("select"::bigint)::numeric), ((-"select")::bigint))'
    )
    cursor.execute(
        "SELECT pg_get_indexdef(oid), pg_get_indexdef(oid, 1, true), "
        "pg_get_indexdef(oid, 2, true), pg_get_indexdef(oid, 3, true), pg_get_indexdef(oid, 4, true) "
        "FROM pg_class WHERE relname = 'p13_nested_casts'"
    )
    assert cursor.fetchone() == (
        'CREATE INDEX p13_nested_casts ON public."Index Table" USING btree '
        '(((abs("select"))::bigint), ((COALESCE("select", 0))::bigint), '
        '((("select")::bigint)::numeric), (((- "select"))::bigint))',
        '(abs("select")::bigint)',
        '(COALESCE("select", 0)::bigint)',
        '("select"::bigint::numeric)',
        '((- "select")::bigint)',
    )
    cursor.execute(
        'CREATE INDEX p13_concat_cast ON p13_expression_names ((("select" || "select")::integer))'
    )
    cursor.execute(
        "SELECT pg_get_indexdef(oid), pg_get_indexdef(oid, 1, true) "
        "FROM pg_class WHERE relname = 'p13_concat_cast'"
    )
    assert cursor.fetchone() == (
        'CREATE INDEX p13_concat_cast ON public.p13_expression_names USING btree '
        '(((("select" || "select"))::integer))',
        '(("select" || "select")::integer)',
    )
    cursor.execute(
        'CREATE INDEX p13_varchar_cast ON p13_expression_names '
        '(("select"::varchar(40)), ("select"::varchar))'
    )
    cursor.execute(
        "SELECT pg_get_indexdef(oid), pg_get_indexdef(oid, 1, true), pg_get_indexdef(oid, 2, true) "
        "FROM pg_class WHERE relname = 'p13_varchar_cast'"
    )
    assert cursor.fetchone() == (
        'CREATE INDEX p13_varchar_cast ON public.p13_expression_names USING btree '
        '((("select")::character varying(40)), (("select")::character varying))',
        '("select"::character varying(40))',
        '("select"::character varying)',
    )


def case_index_definitions(cursor):
    cursor.execute(
        'CREATE INDEX p13_case_key ON "Index Table" '
        '((CASE WHEN "select" IS NULL THEN 0 ELSE "select" END)) '
        'WHERE CASE WHEN "select" IS NULL THEN false ELSE true END'
    )
    cursor.execute(
        "SELECT pg_get_indexdef(c.oid), pg_get_indexdef(c.oid, 0, true), "
        "pg_get_indexdef(c.oid, 1, true), pg_get_expr(i.indpred, i.indrelid), "
        "pg_get_expr(i.indpred, i.indrelid, true) "
        "FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid WHERE c.relname = 'p13_case_key'"
    )
    key = '(\nCASE\n    WHEN "select" IS NULL THEN 0\n    ELSE "select"\nEND)'
    plain_key = '(\nCASE\n    WHEN ("select" IS NULL) THEN 0\n    ELSE "select"\nEND)'
    plain_predicate = '\nCASE\n    WHEN ("select" IS NULL) THEN false\n    ELSE true\nEND'
    pretty_predicate = '\nCASE\n    WHEN "select" IS NULL THEN false\n    ELSE true\nEND'
    assert cursor.fetchone() == (
        f'CREATE INDEX p13_case_key ON public."Index Table" USING btree ({plain_key}) '
        f'WHERE {plain_predicate}',
        f'CREATE INDEX p13_case_key ON "Index Table" USING btree ({key}) '
        f'WHERE {pretty_predicate}',
        key,
        plain_predicate,
        pretty_predicate,
    )
    cursor.execute(
        'CREATE INDEX p13_nested_case ON "Index Table" ("select") '
        'WHERE "select" > 0 AND CASE WHEN "select" > 1 THEN true ELSE false END'
    )
    cursor.execute(
        "SELECT pg_get_expr(i.indpred, i.indrelid), pg_get_expr(i.indpred, i.indrelid, true) "
        "FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = 'p13_nested_case'"
    )
    assert cursor.fetchone() == (
        '(("select" > 0) AND\nCASE\n    WHEN ("select" > 1) THEN true\n    ELSE false\nEND)',
        '"select" > 0 AND\nCASE\n    WHEN "select" > 1 THEN true\n    ELSE false\nEND',
    )
    cursor.execute(
        'CREATE INDEX p13_case_branches ON "Index Table" '
        '((CASE WHEN CASE WHEN "select" > 0 THEN true ELSE false END '
        'THEN CASE WHEN "select" > 1 THEN 1 ELSE 2 END '
        'ELSE CASE WHEN "select" < 0 THEN 3 ELSE 4 END END))'
    )
    cursor.execute(
        "SELECT pg_get_indexdef(oid, 1, true), pg_get_indexdef(oid, 1, false) "
        "FROM pg_class WHERE relname = 'p13_case_branches'"
    )
    branches = (
        "(\nCASE\n    WHEN\n    CASE\n        WHEN {condition} THEN true\n"
        "        ELSE false\n    END THEN\n    CASE\n        WHEN {when_true} THEN 1\n"
        "        ELSE 2\n    END\n    ELSE\n    CASE\n        WHEN {when_false} THEN 3\n"
        "        ELSE 4\n    END\nEND)"
    )
    assert cursor.fetchone() == (
        branches.format(condition='"select" > 0', when_true='"select" > 1', when_false='"select" < 0'),
        branches.format(condition='("select" > 0)', when_true='("select" > 1)', when_false='("select" < 0)'),
    )
    cursor.execute('INSERT INTO "Index Table" ("select") VALUES (0)')
    cursor.execute(
        'CREATE UNIQUE INDEX p13_simple_case_key ON "Index Table" '
        '((CASE "select" WHEN 0 THEN 1 ELSE "select" END))'
    )
    cursor.execute(
        "SELECT pg_get_indexdef(oid, 1, true) "
        "FROM pg_class WHERE relname = 'p13_simple_case_key'"
    )
    assert cursor.fetchone() == ('(\nCASE "select"\n    WHEN 0 THEN 1\n    ELSE "select"\nEND)',)
    cursor.execute("SAVEPOINT simple_case_index")
    try:
        cursor.execute('INSERT INTO "Index Table" ("select") VALUES (1)')
    except psycopg.errors.UniqueViolation:
        cursor.execute("ROLLBACK TO simple_case_index")
    else:
        raise AssertionError("simple CASE index accepted a duplicate key")
    cursor.connection.rollback()
    for expression in (
        "CASE random() WHEN 0::double precision THEN 1 ELSE 2 END",
        "CASE 0::double precision WHEN random() THEN 1 ELSE 2 END",
        'CASE "select" WHEN 0 THEN random() ELSE 1::double precision END',
        'CASE "select" WHEN 0 THEN 1::double precision ELSE random() END',
    ):
        cursor.execute('CREATE TABLE p13_case_validation ("select" integer)')
        try:
            cursor.execute(f"CREATE INDEX p13_volatile_case ON p13_case_validation (({expression}))")
        except psycopg.errors.InvalidObjectDefinition as error:
            assert "IMMUTABLE" in str(error), error
        else:
            raise AssertionError(f"index accepted a volatile CASE expression: {expression}")
        finally:
            cursor.connection.rollback()


def constraint_definition_catalog(cursor, setup):
    cursor.execute("CREATE TABLE p13_parent (id integer PRIMARY KEY)")
    cursor.execute(
        "CREATE TABLE p13_child (parent_id integer, "
        "CONSTRAINT p13_fk FOREIGN KEY (parent_id) REFERENCES public.p13_parent(id) "
        "ON UPDATE CASCADE ON DELETE SET NULL DEFERRABLE INITIALLY DEFERRED)"
    )
    cursor.execute(
        "SELECT pg_catalog.pg_get_constraintdef(oid), "
        "pg_catalog.pg_get_constraintdef(oid, true), "
        "pg_catalog.pg_get_constraintdef(0::oid), conperiod, conparentid "
        "FROM pg_catalog.pg_constraint WHERE conname = 'p13_fk'"
    )
    definition, pretty, unknown, period, parent_constraint = cursor.fetchone()
    expected = ("FOREIGN KEY (parent_id) REFERENCES p13_parent(id) "
                "ON UPDATE CASCADE ON DELETE SET NULL DEFERRABLE INITIALLY DEFERRED")
    assert definition == pretty == expected
    assert (unknown, period, parent_constraint) == (None, False, 0)
    quoted_constraint_definitions(cursor)
    cursor.execute(
        "SELECT c.oid <> c.conindid, pg_catalog.pg_get_constraintdef(c.oid, true) "
        "FROM pg_catalog.pg_constraint c "
        "JOIN pg_catalog.pg_index i ON i.indexrelid = c.conindid "
        "WHERE c.conname = 'p13_parent_pkey' AND c.contype = 'p'"
    )
    distinct_oid, primary = cursor.fetchone()
    assert distinct_oid and primary == "PRIMARY KEY (id)"
    cursor.execute(
        "CREATE TABLE p13_check_probe (a int, b int, CONSTRAINT p13_check_order CHECK (b > a AND b > 0))"
    )
    cursor.execute(
        "SELECT oid, conkey, convalidated, conindid, pg_get_constraintdef(oid) "
        "FROM pg_constraint WHERE conname = 'p13_check_order' AND contype = 'c'"
    )
    oid, keys, validated, index, definition = cursor.fetchone()
    assert oid > 0 and keys == [2, 1] and validated and index == 0, (oid, keys, validated, index)
    assert definition.startswith("CHECK (")

    cursor.connection.rollback()
    cursor.connection.autocommit = True
    cursor.execute("SELECT count(*) FROM pg_constraint WHERE conname = 'p13_check_order'")
    assert cursor.fetchone() == (0,)
    cursor.execute("CREATE TABLE p13_attached_key (id integer NOT NULL)")
    try:
        cursor.execute("CREATE UNIQUE INDEX p13_attach_idx ON p13_attached_key (id)")
        cursor.execute("SELECT 'public.p13_attach_idx'::regclass::oid")
        original_index, = cursor.fetchone()
        cursor.execute("ALTER INDEX public.p13_attach_idx RENAME TO p13_renamed_attach_idx")
        cursor.execute("SELECT to_regclass('public.p13_attach_idx'), "
                       "'public.p13_renamed_attach_idx'::regclass::oid")
        assert cursor.fetchone() == (None, original_index)
        cursor.execute(
            "ALTER TABLE p13_attached_key ADD CONSTRAINT p13_attached_pk "
            "PRIMARY KEY USING INDEX p13_renamed_attach_idx"
        )
        cursor.execute(
            "SELECT oid <> conindid, pg_catalog.pg_get_constraintdef(oid) "
            "FROM pg_catalog.pg_constraint WHERE conname = 'p13_attached_pk'"
        )
        distinct_oid, primary = cursor.fetchone()
        assert distinct_oid and primary.replace('"', "") == "PRIMARY KEY (id)"
        cursor.execute(
            "ALTER TABLE p13_attached_key ADD CONSTRAINT p13_live_check CHECK (id > 0) NOT VALID"
        )
        cursor.execute(
            "SELECT oid, convalidated, pg_get_constraintdef(oid) "
            "FROM pg_constraint WHERE conname = 'p13_live_check'"
        )
        check_oid, validated, definition = cursor.fetchone()
        assert not validated and definition.endswith(" NOT VALID"), definition
        cursor.execute("ALTER TABLE p13_attached_key VALIDATE CONSTRAINT p13_live_check")
        cursor.execute("ALTER TABLE p13_attached_key RENAME CONSTRAINT p13_live_check TO p13_renamed_check")
        cursor.execute("SELECT oid, convalidated FROM pg_constraint WHERE conname = 'p13_renamed_check'")
        assert cursor.fetchone() == (check_oid, True)
    finally:
        cursor.execute("DROP TABLE p13_attached_key")
    not_null_constraint_catalog(cursor)


QUOTED_FK_DDL = (
    'CREATE TABLE "select" ("Mixed""Id" integer, plain integer, PRIMARY KEY ("Mixed""Id", plain))',
    'CREATE TABLE p13_quoted_child ("order" integer CONSTRAINT p13_quoted_nn NOT NULL, '
    'plain integer, CONSTRAINT p13_quoted_fk FOREIGN KEY ("order", plain) '
    'REFERENCES "select" ("Mixed""Id", plain) MATCH FULL ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED)',
)


def quoted_constraint_definitions(cursor):
    for sql in QUOTED_FK_DDL:
        cursor.execute(sql)
    query = """
        SELECT pg_catalog.pg_get_constraintdef(oid), pg_catalog.pg_get_constraintdef(oid, true)
        FROM pg_catalog.pg_constraint WHERE conname = %s
    """
    expected = ('FOREIGN KEY ("order", plain) REFERENCES "select"("Mixed""Id", plain) '
                'MATCH FULL ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED')
    assert cursor.execute(query, ("p13_quoted_fk",), binary=True).fetchone() == (expected, expected)
    cursor.execute("SET LOCAL search_path = pg_catalog")
    qualified = expected.replace('REFERENCES "select"', 'REFERENCES public."select"')
    assert cursor.execute(query, ("p13_quoted_fk",), binary=True).fetchone() == (qualified, qualified)
    assert cursor.execute(query, ("p13_quoted_nn",), binary=True).fetchone() == ('NOT NULL "order"',) * 2
    cursor.execute("SET LOCAL search_path TO DEFAULT")
    cursor.execute("""
        SELECT t.tgtype, p.proname, t.tgrelid = c.conrelid, t.tgconstrrelid = c.confrelid,
               t.tgisinternal, t.tgenabled, t.tgdeferrable, t.tginitdeferred,
               p.prorettype, t.tgname, pg_get_triggerdef(t.oid), pg_get_triggerdef(t.oid, true)
        FROM pg_trigger t JOIN pg_constraint c ON t.tgconstraint = c.oid
        JOIN pg_proc p ON t.tgfoid = p.oid
        WHERE c.conname = 'p13_quoted_fk' AND t.tgconstrindid = c.conindid
        ORDER BY p.oid
    """, binary=True)
    rows = cursor.fetchall()
    assert [row[:9] for row in rows] == [
        (5, "RI_FKey_check_ins", True, True, True, "O", True, True, 2279),
        (17, "RI_FKey_check_upd", True, True, True, "O", True, True, 2279),
        (9, "RI_FKey_cascade_del", False, False, True, "O", False, False, 2279),
        (17, "RI_FKey_noaction_upd", False, False, True, "O", True, True, 2279),
    ], rows
    for event_type, procedure, child_hook, _, _, _, deferrable, _, _, name, ordinary, pretty in rows:
        event = {5: "INSERT", 9: "DELETE", 17: "UPDATE"}[event_type]
        child, parent = "p13_quoted_child", '"select"'
        table, other = (child, parent) if child_hook else (parent, child)
        timing = "DEFERRABLE INITIALLY DEFERRED" if deferrable else "NOT DEFERRABLE INITIALLY IMMEDIATE"
        prefix = f'CREATE CONSTRAINT TRIGGER "{name}" AFTER {event} ON '
        suffix = f' FROM {other} {timing} FOR EACH ROW EXECUTE FUNCTION "{procedure}"()'
        assert (ordinary, pretty) == (prefix + "public." + table + suffix, prefix + table + suffix)
    cursor.execute("""
        SELECT count(*) FROM pg_depend d JOIN pg_trigger t ON t.oid = d.objid
        JOIN pg_constraint c ON t.tgconstraint = c.oid
        WHERE d.classid = 2620 AND d.refclassid = 2606 AND d.refobjid = c.oid
          AND d.deptype = 'i' AND c.conname = 'p13_quoted_fk'
    """)
    assert cursor.fetchone() == (4,)
    cursor.execute("""
        SELECT relhastriggers FROM pg_class
        WHERE oid IN ('p13_quoted_child'::regclass, 'public."select"'::regclass)
    """)
    assert cursor.fetchall() == [(True,), (True,)]


def foreign_key_rename_catalog(cursor, setup):
    connection = cursor.connection
    connection.autocommit = True
    cursor.execute("CREATE TABLE p13_fk_rename_parent (id int PRIMARY KEY)")
    cursor.execute("""
        CREATE TABLE p13_fk_rename_child (
            id int CONSTRAINT p13_fk_rename_nn NOT NULL,
            CONSTRAINT p13_fk_rename_old FOREIGN KEY (id) REFERENCES p13_fk_rename_parent(id)
                DEFERRABLE INITIALLY DEFERRED
        )
    """)
    identities = """
        SELECT c.conname, c.oid, t.oid
        FROM pg_constraint c JOIN pg_trigger t ON t.tgconstraint = c.oid
        WHERE c.conrelid = 'p13_fk_rename_child'::regclass ORDER BY t.oid
    """
    initial = cursor.execute(identities).fetchall()
    assert len(initial) == 4 and len({row[2] for row in initial}) == 4
    renamed = [("Renamed FK", *row[1:]) for row in initial]
    rename = 'ALTER TABLE p13_fk_rename_child RENAME CONSTRAINT p13_fk_rename_old TO "Renamed FK"'
    with psycopg.connect(dsn(connection.info.port), autocommit=True) as peer:
        peer.execute("SET statement_timeout = '5s'")
        with connection.transaction():
            try:
                with connection.transaction():
                    cursor.execute("ALTER TABLE p13_fk_rename_child RENAME CONSTRAINT "
                                   "p13_fk_rename_old TO p13_fk_rename_nn")
            except psycopg.errors.DuplicateObject:
                pass
            else:
                raise AssertionError("foreign key renamed to an existing NOT NULL constraint")
            cursor.execute("SAVEPOINT before_rename")
            cursor.execute(rename)
            assert cursor.execute(identities).fetchall() == renamed
            assert peer.execute(identities).fetchall() == initial
            cursor.execute("ROLLBACK TO before_rename")
            assert cursor.execute(identities).fetchall() == initial
            cursor.execute(rename)
        assert peer.execute(identities).fetchall() == renamed
    with connection.transaction(force_rollback=True):
        cursor.execute("INSERT INTO p13_fk_rename_child VALUES (42)")
        cursor.execute('ALTER TABLE p13_fk_rename_child RENAME CONSTRAINT "Renamed FK" TO pending_fk')
        try:
            cursor.execute("SET CONSTRAINTS pending_fk IMMEDIATE")
        except psycopg.errors.ForeignKeyViolation as error:
            assert "pending_fk" in error.diag.message_primary
        else:
            raise AssertionError("SET CONSTRAINTS missed a queued check after renaming")
    assert cursor.execute(identities).fetchall() == renamed
    cursor.execute("DROP TABLE p13_fk_rename_child, p13_fk_rename_parent")


def not_null_constraint_catalog(cursor):
    cursor.execute("CREATE TABLE p13_nn (id integer PRIMARY KEY, value text CONSTRAINT unblank NOT NULL)")
    query = ("SELECT oid, conname, conkey[1], pg_get_constraintdef(oid) FROM pg_constraint "
             "WHERE conrelid='p13_nn'::regclass AND contype='n' ORDER BY conkey[1]")
    cursor.execute(query)
    primary, value = cursor.fetchall()
    assert primary[0] != value[0]
    assert primary[1:3] == ("p13_nn_id_not_null", 1)
    assert value[1:3] == ("unblank", 2)
    cursor.execute("ALTER TABLE p13_nn RENAME COLUMN value TO renamed")
    cursor.execute(query)
    renamed = cursor.fetchall()[1]
    assert renamed == (*value[:3], "NOT NULL renamed")
    cursor.execute("BEGIN")
    cursor.execute("ALTER TABLE p13_nn RENAME CONSTRAINT unblank TO temporary_name")
    cursor.execute(query)
    assert cursor.fetchall()[1][:2] == (renamed[0], "temporary_name")
    cursor.execute("ALTER TABLE p13_nn DROP CONSTRAINT temporary_name")
    cursor.execute(query)
    assert cursor.fetchall() == [primary]
    cursor.execute("ROLLBACK")
    cursor.execute(query)
    assert cursor.fetchall() == [primary, renamed]
    cursor.execute("ALTER TABLE p13_nn RENAME CONSTRAINT unblank TO requires_value")
    cursor.execute(query)
    assert cursor.fetchall()[1] == (renamed[0], "requires_value", renamed[2], renamed[3])
    for sql, sqlstate in (
        ("ALTER TABLE p13_nn RENAME CONSTRAINT requires_value TO p13_nn_pkey", "42710"),
        ("ALTER TABLE p13_nn RENAME CONSTRAINT p13_nn_pkey TO requires_value", "42710"),
        ("ALTER TABLE p13_nn DROP CONSTRAINT p13_nn_id_not_null", "42P16"),
    ):
        try:
            cursor.execute(sql)
        except psycopg.Error as error:
            assert error.sqlstate == sqlstate, (sql, error)
        else:
            raise AssertionError(f"accepted {sql}")
    cursor.execute("ALTER TABLE p13_nn DROP CONSTRAINT requires_value")
    cursor.execute(query)
    assert cursor.fetchall() == [primary]
    cursor.execute("INSERT INTO p13_nn VALUES (1, NULL)")
    cursor.execute("DELETE FROM p13_nn WHERE id=1")
    cursor.execute("ALTER TABLE p13_nn ALTER COLUMN renamed SET NOT NULL")
    cursor.execute(query)
    new_primary, restored = cursor.fetchall()
    assert new_primary == primary and restored[0] != renamed[0]
    assert restored[1:3] == ("p13_nn_renamed_not_null", 2)
    cursor.execute("CREATE TABLE p13_nn_reuse (a integer CONSTRAINT reusable_nn NOT NULL, b integer)")
    cursor.execute("ALTER TABLE p13_nn_reuse DROP COLUMN a")
    try:
        cursor.execute("ALTER TABLE p13_nn_reuse RENAME CONSTRAINT reusable_nn TO gone")
    except psycopg.errors.UndefinedObject:
        pass
    else:
        raise AssertionError("renamed a NOT NULL constraint on a dropped column")
    cursor.execute("ALTER TABLE p13_nn_reuse ADD CONSTRAINT reusable_nn NOT NULL b")
    cursor.execute("ALTER TABLE p13_nn_reuse RENAME CONSTRAINT reusable_nn TO live_nn")
    cursor.execute("ALTER TABLE p13_nn_reuse DROP CONSTRAINT live_nn")
    cursor.execute("INSERT INTO p13_nn_reuse VALUES (NULL)")
    for action in ("RENAME CONSTRAINT staged_nn TO p13_nn_staged_pkey",
                   "ADD CONSTRAINT p13_nn_staged_pkey NOT NULL nullable"):
        cursor.execute("BEGIN")
        try:
            cursor.execute("CREATE TABLE p13_nn_staged (id integer PRIMARY KEY, "
                           "v integer CONSTRAINT staged_nn NOT NULL, nullable integer)")
            try:
                cursor.execute(f"ALTER TABLE p13_nn_staged {action}")
            except psycopg.errors.DuplicateObject:
                pass
            else:
                raise AssertionError(f"accepted {action} with a conflicting staged primary key")
        finally:
            cursor.execute("ROLLBACK")
    cursor.execute("CREATE TABLE p13_nn_collision (id integer NOT NULL, "
                   "CONSTRAINT p13_nn_collision_id_not_null CHECK (id > 0))")
    cursor.execute("SELECT conname FROM pg_constraint WHERE "
                   "conrelid='p13_nn_collision'::regclass AND contype='n'")
    assert cursor.fetchone() == ("p13_nn_collision_id_not_null1",)
    with psycopg.connect(dsn(cursor.connection.info.port), autocommit=True) as peer:
        peer.execute("CREATE TABLE p13_nn_validation (v integer CONSTRAINT original_nn NOT NULL)")
        rejected = (
            ("CREATE TABLE p13_nn_pk (id integer, CONSTRAINT p13_nn_pk_id_not_null PRIMARY KEY (id))", "42710"),
            ("CREATE TABLE p13_nn_missing (id integer, NOT NULL absent)", "42703"),
            ("CREATE TABLE p13_nn_names (id integer CONSTRAINT first NOT NULL, "
             "CONSTRAINT second NOT NULL id)", "42601"),
            ("ALTER TABLE p13_nn_validation ADD CONSTRAINT conflicting_nn NOT NULL v", "55000"),
        )
        for sql, sqlstate in rejected:
            try:
                peer.execute(sql)
            except psycopg.Error as error:
                assert error.sqlstate == sqlstate, (sql, error)
            else:
                raise AssertionError(f"accepted {sql}")
        peer.execute("DROP TABLE p13_nn_validation")
        peer.execute("CREATE TABLE p13_nn_direct (v integer)")
        statement = "ALTER TABLE p13_nn_direct ADD CONSTRAINT {} PRIMARY KEY(v)"
        try:
            peer.execute(statement.format("p13_nn_direct_v_not_null"))
        except psycopg.errors.DuplicateObject:
            pass
        else:
            raise AssertionError("new key reused the implied NOT NULL constraint name")
        peer.execute("INSERT INTO p13_nn_direct VALUES (NULL)")
        peer.execute("DELETE FROM p13_nn_direct WHERE v IS NULL")
        peer.execute(statement.format("p13_nn_direct_pkey"))
        peer.execute("DROP TABLE p13_nn_direct")
        not_null_key_attachment_collisions(peer)
    table, column = "t" * 40, "é" * 20
    cursor.execute(f'CREATE TABLE "{table}" ("{column}" integer NOT NULL)')
    cursor.execute(f"SELECT conname FROM pg_constraint WHERE conrelid='{table}'::regclass AND contype='n'")
    assert cursor.fetchone() == ("t" * 27 + "_" + "é" * 13 + "_not_null",)
    cursor.execute("CREATE TABLE p13_nn_table (CONSTRAINT first_nn NOT NULL a, "
                   "a integer, b text NOT NULL, CONSTRAINT second_nn NOT NULL b, c text)")
    cursor.execute("ALTER TABLE p13_nn_table ADD CONSTRAINT third_nn NOT NULL c")
    cursor.execute("SELECT conname, conkey[1] FROM pg_constraint "
                   "WHERE conrelid='p13_nn_table'::regclass AND contype='n' ORDER BY conkey[1]")
    assert cursor.fetchall() == [("first_nn", 1), ("second_nn", 2), ("third_nn", 3)]
    try:
        with cursor.connection.transaction():
            cursor.execute("INSERT INTO p13_nn_table VALUES (1, 'ok', NULL)")
    except psycopg.errors.NotNullViolation:
        pass
    else:
        raise AssertionError("named ALTER TABLE NOT NULL constraint did not reject NULL")


def not_null_key_attachment_collisions(connection):
    for name, replace in (("p13_nn_attach", False), ("p13_nn_replace", True)):
        primary = " PRIMARY KEY" if replace else ""
        connection.execute(f"CREATE TABLE {name} (id integer{primary}, v integer)")
        connection.execute(f"INSERT INTO {name} VALUES (1, 2)")
        connection.execute(f"CREATE UNIQUE INDEX {name}_candidate ON {name}(v)")
        prefix = f"DROP CONSTRAINT {name}_pkey, " if replace else ""
        statement = f"ALTER TABLE {name} {prefix}ADD CONSTRAINT {{}} PRIMARY KEY USING INDEX {name}_candidate"
        try:
            connection.execute(statement.format(f"{name}_v_not_null"))
        except psycopg.errors.UniqueViolation:
            pass
        else:
            raise AssertionError("attached key reused the implied NOT NULL constraint name")
        constraints = ("SELECT conname FROM pg_constraint WHERE "
                       f"conrelid='{name}'::regclass ORDER BY conname")
        expected = [(f"{name}_id_not_null",), (f"{name}_pkey",)] if replace else []
        assert connection.execute(constraints).fetchall() == expected
        connection.execute(statement.format(f"{name}_valid"))
        expected = [(f"{name}_v_not_null",), (f"{name}_valid",)]
        if replace:
            expected.insert(0, (f"{name}_id_not_null",))
        assert connection.execute(constraints).fetchall() == expected
        assert connection.execute(f"SELECT id FROM {name} WHERE v=2").fetchall() == [(1,)]
        connection.execute(f"DROP TABLE {name}")


def regclass_casts(cursor, setup):
    cursor.execute('CREATE TABLE "P13 Relation" (id integer PRIMARY KEY)')
    cursor.execute(
        """SELECT 'pg_class'::regclass::oid, 'public."P13 Relation"'::regclass::oid,
                  '"P13 Relation_pkey"'::regclass::oid, 0::oid::regclass::text,
                  4294967295::oid::regclass::text,
                  'public."P13 Relation"'::regclass"""
    )
    catalog, relation, index, zero, unknown, name = cursor.fetchone()
    assert catalog == 1259 and relation > 0 and index > 0 and relation != index
    assert (zero, unknown, name) == ("-", "4294967295", '"P13 Relation"')
    assert cursor.description[-1].type_code == 2205
    cursor.execute("SET search_path TO pg_catalog")
    cursor.execute("""SELECT 'public."P13 Relation"'::regclass::text""")
    assert cursor.fetchone() == ('public."P13 Relation"',)
    types = [26, 2205, 2206, 4089]
    packed = [value.to_bytes(4, "big") for value in (0xFFFFFFFF, relation, 23, 2200)]
    result = cursor.connection.pgconn.exec_params(
        b"SELECT $1::oid, $2::regclass, $3::regtype, $4::regnamespace", packed, types, [1] * len(types), 1
    )
    assert result.status == psycopg.pq.ExecStatus.TUPLES_OK, result.error_message
    assert [result.ftype(column) for column in range(len(types))] == types
    assert [result.get_value(0, column) for column in range(len(types))] == packed
    cursor.execute(
        "SELECT pg_catalog.pg_partition_ancestors('public.\"P13 Relation\"') "
        "UNION ALL SELECT pg_catalog.pg_partition_ancestors(0::oid)"
    )
    assert cursor.description[0].type_code == 2205
    assert cursor.fetchall() == []
    cursor.execute(
        "SELECT 1259::oid IN (SELECT pg_catalog.pg_partition_ancestors('pg_class') "
        "UNION ALL VALUES ('pg_class'::regclass))"
    )
    assert cursor.fetchone() == (True,)
    oid_assignment_casts(cursor)


def oid_assignment_casts(cursor):
    cursor.execute("SET search_path TO public")
    cursor.execute("CREATE TABLE p13_oid_assignments (n integer, wide bigint)")
    cursor.execute("SET search_path TO pg_catalog")
    cursor.execute(
        "INSERT INTO public.p13_oid_assignments VALUES "
        "(4294967295::oid::regclass, 4294967295::oid::regtype) "
        "RETURNING p13_oid_assignments.n, p13_oid_assignments.wide"
    )
    assert cursor.fetchone() == (-1, 4294967295)
    cursor.execute(
        "UPDATE public.p13_oid_assignments AS target SET n = 2147483648::oid::regnamespace, "
        "wide = '18446744073709551615'::oid8 WHERE target.n = -1 RETURNING target.n, target.wide",
        prepare=True,
    )
    assert cursor.fetchone() == (-2147483648, -1)
    try:
        with cursor.connection.transaction():
            cursor.execute("DELETE FROM pg_catalog.p13_oid_assignments")
    except psycopg.errors.UndefinedTable as error:
        assert '"pg_catalog.p13_oid_assignments"' in str(error)
    else:
        raise AssertionError("qualified DELETE resolved a table in the wrong schema")
    cursor.execute("DELETE FROM public.p13_oid_assignments RETURNING p13_oid_assignments.n")
    assert cursor.fetchone() == (-2147483648,)
    pgconn = cursor.connection.pgconn
    name = b"P13 plan"
    assert pgconn.prepare(name, b"SELECT 1").status == psycopg.pq.ExecStatus.COMMAND_OK
    cursor.execute('DEALLOCATE PREPARE "P13 plan"', prepare=True)
    assert cursor.statusmessage == "DEALLOCATE"
    assert pgconn.prepare(name, b"SELECT 2").status == psycopg.pq.ExecStatus.COMMAND_OK
    cursor.execute("DEALLOCATE ALL")
    assert cursor.statusmessage == "DEALLOCATE ALL"
    assert pgconn.prepare(name, b"SELECT 3").status == psycopg.pq.ExecStatus.COMMAND_OK


def policy_catalog(cursor, setup):
    cursor.execute("CREATE TABLE p13_policy_fixture (id integer)")
    cursor.execute(
        "SELECT polname, polpermissive, polroles, polqual, polwithcheck "
        "FROM pg_catalog.pg_policy WHERE polrelid = 'p13_policy_fixture'::regclass::oid"
    )
    assert cursor.fetchall() == []
    cursor.execute(
        "SELECT array(SELECT role_oid FROM (VALUES (1::oid), (2::oid)) r(role_oid) "
        "WHERE role_oid = ANY (p.roles) ORDER BY role_oid) "
        "FROM (VALUES (ARRAY[2::oid])) p(roles)"
    )
    assert cursor.fetchone() == ([2],)


def extended_statistics_catalog(cursor, setup):
    cursor.execute("CREATE TABLE p13_statistics_fixture (id integer)")
    cursor.execute(
        "SELECT stxnamespace::regnamespace::text, 'd' = ANY (stxkind), "
        "pg_catalog.pg_get_statisticsobjdef_columns(oid) "
        "FROM pg_catalog.pg_statistic_ext "
        "WHERE stxrelid = 'p13_statistics_fixture'::regclass::oid"
    )
    assert cursor.fetchall() == []
    cursor.execute(
        "SELECT 'pg_catalog'::regnamespace::oid, 2200::oid::regnamespace::text, "
        "0::oid::regnamespace::text, 4294967295::oid::regnamespace::text, "
        "pg_catalog.pg_get_statisticsobjdef_columns(0::oid)"
    )
    assert cursor.fetchone() == (11, "public", "-", "4294967295", None)


def publication_membership_catalog(cursor, setup):
    cursor.connection.autocommit = True
    cursor.execute("CREATE TABLE p13_publication_fixture (id integer PRIMARY KEY)")
    try:
        cursor.execute(
            "CREATE PUBLICATION p13_membership FOR TABLE p13_publication_fixture WHERE (id > 0)"
        )
        cursor.execute(
            "SELECT p.pubname, r.prexcept, r.prattrs IS NULL, "
            "pg_catalog.pg_get_expr(r.prqual, r.prrelid), "
            "pg_catalog.pg_relation_is_publishable(r.prrelid), "
            "pg_catalog.pg_partition_root(r.prrelid) "
            "FROM pg_catalog.pg_publication_rel r "
            "JOIN pg_catalog.pg_publication p ON p.oid = r.prpubid "
            "WHERE r.prrelid = 'p13_publication_fixture'::regclass::oid"
        )
        name, excluded, all_columns, expression, publishable, root = cursor.fetchone()
        assert (name, excluded, all_columns, publishable, root) == (
            "p13_membership", False, True, True, None
        )
        cursor.execute(f"SELECT id FROM (VALUES (-1), (0), (1), (2)) sample(id) WHERE {expression}")
        assert cursor.fetchall() == [(1,), (2,)]
        cursor.execute(
            "SELECT pg_catalog.pg_relation_is_publishable('pg_class'), "
            "pg_catalog.pg_relation_is_publishable(0::oid)"
        )
        assert cursor.fetchone() == (False, None)
    finally:
        cursor.execute("DROP PUBLICATION IF EXISTS p13_membership")
        cursor.execute("DROP TABLE p13_publication_fixture")


def integer_series(cursor, setup):
    cursor.execute("SELECT n FROM pg_catalog.generate_series(3, -1, -2) AS n")
    assert cursor.fetchall() == [(3,), (1,), (-1,)]
    cursor.execute("SELECT pg_catalog.generate_series(2147483646, 2147483647)")
    assert cursor.fetchall() == [(2147483646,), (2147483647,)]
    cursor.execute("SELECT pg_catalog.generate_series(0, NULL::integer)")
    assert cursor.fetchall() == []
    cursor.execute("SELECT pg_catalog.generate_series(9223372036854775806, 9223372036854775807)",
                   prepare=True, binary=True)
    assert cursor.description[0].type_code == 20
    assert cursor.fetchall() == [(9223372036854775806,), (9223372036854775807,)]
    cursor.execute("SELECT n FROM pg_catalog.generate_series("
                   "'-9223372036854775807'::bigint, '-9223372036854775808'::bigint, -1) AS n")
    assert cursor.fetchall() == [(-9223372036854775807,), (-9223372036854775808,)]
    cursor.execute("SELECT pg_catalog.generate_series(1, 2::bigint)")
    assert cursor.description[0].type_code == 20
    assert cursor.fetchall() == [(1,), (2,)]


def from_ordinality(cursor, setup):
    cursor.execute("""
        SELECT l.n, r.value, r.ordinality
        FROM generate_series(1, 3) AS l(n)
        CROSS JOIN LATERAL generate_series(1, l.n) WITH ORDINALITY AS r(value)
        WHERE r.ordinality > %s
        ORDER BY l.n, r.ordinality DESC
    """, (1,), prepare=True, binary=True)
    assert [field.type_code for field in cursor.description] == [23, 23, 20]
    assert cursor.fetchall() == [(2, 2, 2), (3, 3, 3), (3, 2, 2)]
    cursor.execute("""
        SELECT l.n, r.value, r.ordinality
        FROM generate_series(0, 1) AS l(n)
        LEFT JOIN LATERAL generate_series(1, l.n) WITH ORDINALITY AS r(value) ON true
        ORDER BY l.n
    """)
    assert cursor.fetchall() == [(0, None, None), (1, 1, 1)]
    cursor.execute("""
        CREATE VIEW p13_ordinal_view AS
        SELECT x, position FROM unnest(ARRAY[2, NULL, 4]) WITH ORDINALITY AS u(x, position)
        ORDER BY position
    """)
    definition, = cursor.execute("SELECT pg_get_viewdef('p13_ordinal_view'::regclass)").fetchone()
    assert cursor.execute(definition).fetchall() == [(2, 1), (None, 2), (4, 3)]
    cursor.execute("""
        CREATE VIEW p13_ordinal_scalar AS
        SELECT x, ordinality FROM NULLIF(1, 2) WITH ORDINALITY AS s(x)
    """)
    definition, = cursor.execute("SELECT pg_get_viewdef('p13_ordinal_scalar'::regclass)").fetchone()
    assert cursor.execute(definition).fetchall() == [(1, 1)]
    cursor.execute("""
        CREATE VIEW p13_ordinal_cast AS
        SELECT x, ordinality FROM int4('7') WITH ORDINALITY AS s(x)
    """)
    definition, = cursor.execute("SELECT pg_get_viewdef('p13_ordinal_cast'::regclass)").fetchone()
    assert cursor.execute(definition).fetchall() == [(7, 1)]
    with cursor.connection.cursor(name="p13_ordinal_portal", binary=True) as portal:
        portal.execute("SELECT ordinality FROM generate_series(1, 5) WITH ORDINALITY")
        assert portal.fetchmany(2) == [(1,), (2,)]
        assert portal.fetchmany(2) == [(3,), (4,)]
        assert portal.fetchall() == [(5,)]


def size_pretty(cursor, setup):
    cursor.execute("""
        SELECT pg_catalog.pg_size_pretty(10239::bigint),
               pg_catalog.pg_size_pretty(10240::bigint),
               pg_catalog.pg_size_pretty(-10752::bigint),
               pg_catalog.pg_size_pretty(10484735::bigint),
               pg_catalog.pg_size_pretty(10485248::bigint),
               pg_catalog.pg_size_pretty('-9223372036854775808'::bigint),
               pg_catalog.pg_size_pretty(1.250::numeric),
               pg_catalog.pg_size_pretty('NaN'::numeric),
               pg_catalog.pg_size_pretty('-Infinity'::numeric),
               pg_catalog.pg_size_pretty(NULL::bigint)
    """)
    assert cursor.fetchone() == (
        "10239 bytes", "10 kB", "-11 kB", "10239 kB", "10 MB", "-8192 PB",
        "1.250 bytes", "NaN PB", "-Infinity PB", None,
    )


def size_bytes(cursor, setup):
    sql = "SELECT pg_catalog.pg_size_bytes(%s)"
    cases = (
        (" +.5 kB\t", 512), ("-1.5 B", -2), ("1.5bytes", 2),
        ("1e+1mB", 10 * 1024**2), ("1 GB", 1024**3), ("1 TB", 1024**4),
        ("-8192 PB", -(2**63)), ("9223372036854775807.49", 2**63 - 1),
        (None, None),
    )
    for source, expected in cases:
        cursor.execute(sql, (source,), prepare=True, binary=True)
        assert cursor.description[0].type_code == 20
        assert cursor.fetchone() == (expected,), source
    assert cursor.execute("""
        SELECT oid, pg_catalog.obj_description(oid, 'pg_proc')
        FROM pg_catalog.pg_proc
        WHERE oid = 'pg_catalog.pg_size_bytes(text)'::regprocedure::oid
    """).fetchone() == (3334, "convert a size in human-readable format with size units into bytes")
    errors = (
        ("NaN", "22023", None),
        ("1_024", "22023", 'Invalid size unit: "_024".'),
        ("1 EiB", "22023", 'Invalid size unit: "EiB".'),
        ("1e+", "22023", 'Invalid size unit: "e+".'),
        ("1e 2", "22P02", None),
        ("9223372036854775807.5", "22003", None),
    )
    for source, sqlstate, detail in errors:
        try:
            with cursor.connection.transaction():
                cursor.execute(sql, (source,), prepare=True, binary=True)
        except psycopg.Error as error:
            assert (error.sqlstate, error.diag.message_detail) == (sqlstate, detail), source
        else:
            raise AssertionError(f"accepted invalid size {source!r}")
    assert cursor.execute(sql, ("16 kB",), prepare=True, binary=True).fetchone() == (16384,)


def database_size(cursor, setup):
    cursor.connection.autocommit = True
    query = """
        SELECT pg_catalog.pg_database_size(datname), pg_catalog.pg_database_size(oid)
        FROM pg_catalog.pg_database WHERE datname = 'postgres'
    """
    before, by_oid = cursor.execute(query).fetchone()
    assert before == by_oid and before >= 0
    cursor.execute("CREATE TABLE p13_database_size (id integer PRIMARY KEY)")
    try:
        cursor.execute("INSERT INTO p13_database_size SELECT generate_series(1, 1000)")
        after, by_oid = cursor.execute(query).fetchone()
        assert after == by_oid and after > before
    finally:
        cursor.execute("DROP TABLE p13_database_size")
    for expression, error in (
        ("'p13_missing_database'::name", psycopg.errors.InvalidCatalogName),
        ("0::oid", psycopg.errors.UndefinedObject),
    ):
        try:
            cursor.execute(f"SELECT pg_catalog.pg_database_size({expression})")
        except error:
            pass
        else:
            raise AssertionError(f"database size accepted {expression}")


def collation_catalog(cursor, setup):
    row = cursor.execute(
        "SELECT getdatabaseencoding(), pg_char_to_encoding('uTf-8'), "
        "pg_char_to_encoding('unicode'), pg_char_to_encoding('ISO-8859-15'), "
        "pg_char_to_encoding('windows-932'), pg_char_to_encoding('no-such-encoding'), "
        "pg_char_to_encoding(NULL), pg_collation_is_visible(100), "
        "pg_collation_is_visible(950), pg_collation_is_visible(0)"
    ).fetchone()
    assert row == ("UTF8", 6, 6, 16, 35, -1, None, True, True, None), row
    builtin = cursor.execute(
        "SELECT oid::text, collprovider::text, collencoding, collcollate, collctype, "
        "colllocale, collversion, pg_collation_is_visible(oid) "
        "FROM pg_catalog.pg_collation WHERE collname = 'ucs_basic'"
    ).fetchone()
    assert builtin == ("962", "b", 6, None, None, "C", "1", True), builtin
    ordered = cursor.execute(
        "SELECT v, pg_collation_for(v COLLATE ucs_basic), upper(v COLLATE ucs_basic) "
        "FROM (VALUES ('Ω'::text), ('é'), ('z'), ('e')) AS t(v) "
        "ORDER BY v COLLATE pg_catalog.ucs_basic"
    ).fetchall()
    assert ordered == [("e", "ucs_basic", "E"), ("z", "ucs_basic", "Z"),
                       ("é", "ucs_basic", "é"), ("Ω", "ucs_basic", "Ω")], ordered
    metadata = cursor.execute(
        "SELECT oid::text, prosrc, procost FROM pg_catalog.pg_proc "
        "WHERE oid IN (1039,1264,3815) ORDER BY oid"
    ).fetchall()
    assert metadata == [
        ("1039", "getdatabaseencoding", 1.0),
        ("1264", "PG_char_to_encoding", 1.0),
        ("3815", "pg_collation_is_visible", 10.0),
    ], metadata


def cast_catalog(cursor, setup):
    rows = cursor.execute(
        "SELECT castsource::regtype, casttarget::regtype, castfunc, "
        "castcontext::text, castmethod::text FROM pg_catalog.pg_cast "
        "WHERE (castsource = 23 AND casttarget = 26) "
        "OR (castsource = 869 AND casttarget = 25) "
        "OR (castsource = 114 AND casttarget = 3802) "
        "OR (castsource = 3802 AND casttarget = 114) "
        "ORDER BY castsource"
    ).fetchall()
    assert rows == [
        ("integer", "oid", 0, "i", "b"),
        ("json", "jsonb", 0, "a", "i"),
        ("inet", "text", 730, "a", "f"),
        ("jsonb", "json", 0, "a", "i"),
    ], rows
    result = cursor.execute(
        "SELECT (-1)::integer::oid, inet '192.0.2.1'::text, "
        "'{\"a\":1}'::json::jsonb::json::text"
    ).fetchone()
    assert result == (4294967295, "192.0.2.1/32", '{"a": 1}'), result
    boolean_casts = cursor.execute(
        "SELECT c.castsource::regtype, c.casttarget::regtype, p.oid, p.prosrc, "
        "c.castcontext::text, p.proleakproof "
        "FROM pg_cast c JOIN pg_proc p ON p.oid = c.castfunc "
        "WHERE p.oid IN (2557,2558,2971,3556) AND c.casttarget != 1042 "
        "ORDER BY p.oid, c.casttarget"
    ).fetchall()
    assert boolean_casts == [
        ("integer", "boolean", 2557, "int4_bool", "e", True),
        ("boolean", "integer", 2558, "bool_int4", "e", True),
        ("boolean", "text", 2971, "booltext", "a", False),
        ("boolean", "character varying", 2971, "booltext", "a", False),
        ("jsonb", "boolean", 3556, "jsonb_bool", "e", False),
    ], boolean_casts
    boolean_values = cursor.execute(
        "SELECT pg_catalog.bool(0), pg_catalog.bool(-1), pg_catalog.int4(true), "
        "pg_catalog.text(false), pg_catalog.bool('true'::jsonb), "
        "pg_catalog.bool('null'::jsonb), pg_catalog.bool('true'), pg_catalog.text(NULL)",
        prepare=True, binary=True,
    ).fetchone()
    assert boolean_values == (False, True, 1, "false", True, None, True, None), boolean_values
    for literal, kind in (("'1'", "numeric"), ("'\"a\"'", "string"), ("'[]'", "array"), ("'{}'", "object")):
        try:
            with cursor.connection.transaction():
                cursor.execute(f"SELECT pg_catalog.bool({literal}::jsonb)")
        except psycopg.Error as error:
            assert error.sqlstate == "22023", error.sqlstate
            assert error.diag.message_primary == f"cannot cast jsonb {kind} to type boolean"
        else:
            raise AssertionError(literal)
    comments = cursor.execute(
        "SELECT classoid::regclass, objoid, objsubid, description "
        "FROM pg_catalog.pg_description "
        "WHERE (classoid = 'pg_proc'::regclass AND objoid = 598) "
        "OR (classoid = 'pg_collation'::regclass AND objoid = 962) "
        "ORDER BY objoid"
    ).fetchall()
    assert comments == [
        ("pg_proc", 598, 0, "abbreviated display of inet value"),
        ("pg_collation", 962, 0, "sorts by Unicode code point, C character semantics"),
    ], comments
    result = cursor.execute(
        "SELECT c.tableoid, d.tableoid FROM pg_cast c "
        "LEFT JOIN pg_description d ON false LIMIT 1",
        prepare=True, binary=True,
    )
    pgresult = result.pgresult
    origins = [(pgresult.ftable(i), pgresult.ftablecol(i), pgresult.ftype(i), pgresult.fformat(i))
               for i in range(2)]
    assert origins == [(2605, -6, 26, 1), (2609, -6, 26, 1)], origins
    assert result.fetchone() == (2605, None)
    assert cursor.execute("SELECT tableoid FROM pg_cast GROUP BY tableoid").fetchall() == [(2605,)]
    assert cursor.execute(
        "SELECT (SELECT c.tableoid) FROM pg_cast c LIMIT 1"
    ).fetchone() == (2605,)
    assert len(cursor.execute("SELECT c.* FROM pg_cast c LIMIT 0").description) == 6
    cursor.execute("CREATE VIEW p13_cast_source AS SELECT c.tableoid FROM pg_cast c")
    definition, = cursor.execute(
        "SELECT pg_get_viewdef('p13_cast_source'::regclass)"
    ).fetchone()
    cursor.execute("CREATE VIEW p13_cast_replayed AS " + definition)
    assert cursor.execute("SELECT tableoid FROM p13_cast_replayed LIMIT 1").fetchone() == (2605,)
    for sql, state in (
        ("SELECT tableoid FROM pg_cast c, pg_type t", "42702"),
        ("SELECT tableoid FROM pg_cast c CROSS JOIN pg_type t", "42703"),
        ("SELECT 1 FROM pg_cast c JOIN pg_type t ON tableoid = 2605", "42702"),
        ("SELECT 1 FROM (VALUES (1)) v(i), pg_cast c JOIN pg_type t ON tableoid = 2605", "42702"),
        ("SELECT 1 FROM pg_cast c JOIN pg_type t USING (tableoid)", "42703"),
        ("SELECT tableoid FROM pg_roles", "42703"),
    ):
        try:
            with cursor.connection.transaction():
                cursor.execute(sql)
        except psycopg.Error as error:
            assert error.sqlstate == state, (sql, error.sqlstate)
        else:
            raise AssertionError(sql)


def jsonb_numeric_casts(cursor, _setup):
    from decimal import Decimal

    value = "'12.50'::jsonb"
    select = (
        f"SELECT pg_catalog.numeric({value}), pg_catalog.int2({value}), "
        f"pg_catalog.int4({value}), pg_catalog.int8({value}), "
        f"pg_catalog.float4({value}), pg_catalog.float8({value}), "
        "pg_catalog.int8('null'::jsonb), pg_catalog.int2('12')"
    )
    result = cursor.execute(select, prepare=True, binary=True)
    assert [column.type_code for column in result.description] == [1700, 21, 23, 20, 700, 701, 20, 21]
    assert result.fetchone() == (Decimal("12.50"), 13, 13, 13, 12.5, 12.5, None, 12)
    widening = cursor.execute(
        "SELECT pg_catalog.int8(12::smallint), pg_catalog.numeric(12::bigint), "
        "pg_catalog.float8(12::real), pg_catalog.int4(12.5::double precision)",
        prepare=True, binary=True,
    )
    assert widening.fetchone() == (12, Decimal("12"), 12.0, 12)
    for name in ("bool", "numeric", "int2", "int4", "int8", "float4", "float8"):
        try:
            with cursor.connection.transaction():
                cursor.execute(f"SELECT pg_catalog.{name}(%s)", (None,), prepare=True)
        except psycopg.Error as error:
            assert error.sqlstate == "42725", error.sqlstate
            assert error.diag.message_primary == f"function pg_catalog.{name}(unknown) is not unique"
        else:
            raise AssertionError(name)
    for sql, state, message in (
        ("SELECT pg_catalog.int2('32768'::jsonb)", "22003", "smallint out of range"),
        ("SELECT pg_catalog.int8('true'::jsonb)", "22023", "cannot cast jsonb boolean to type bigint"),
        ("SELECT pg_catalog.float8('[]'::jsonb)", "22023",
         "cannot cast jsonb array to type double precision"),
    ):
        try:
            with cursor.connection.transaction():
                cursor.execute(sql)
        except psycopg.Error as error:
            assert (error.sqlstate, error.diag.message_primary) == (state, message), error
        else:
            raise AssertionError(sql)


def temporal_casts(cursor, _setup):
    cursor.execute("SET LOCAL TIME ZONE 'America/New_York'")
    results = cursor.execute(
        "SELECT pg_catalog.timetz(timestamptz '2024-07-01 12:30:25+00')::text, "
        "pg_catalog.timetz(timestamptz '2024-01-01 12:30:25+00')::text, "
        "pg_catalog.timestamp(date '2024-07-01')::text, "
        "pg_catalog.time(interval '2 days -01:00:00')::text, "
        "pg_catalog.time(timestamp 'infinity') IS NULL, "
        "pg_catalog.timetz(timestamptz '-infinity') IS NULL",
        prepare=True, binary=True,
    ).fetchone()
    assert results == ("08:30:25-04", "07:30:25-05", "2024-07-01 00:00:00", "23:00:00", True, True), results
    procedures = cursor.execute(
        "SELECT oid, provolatile::text, proleakproof FROM pg_proc "
        "WHERE oid IN (1370,1388,1419,2024) ORDER BY oid"
    ).fetchall()
    assert procedures == [(1370, "i", True), (1388, "s", False),
                          (1419, "i", False), (2024, "i", False)], procedures
    cursor.execute("CREATE TABLE p13_temporal_cast_fixture (a time, b timetz, c timestamp)")
    assigned = cursor.execute(
        "INSERT INTO p13_temporal_cast_fixture VALUES "
        "(interval '-01:00:00', timestamptz '2024-07-01 12:30:25+00', "
        "timestamptz '2024-07-01 12:30:25+00') RETURNING a::text, b::text, c::text"
    ).fetchone()
    assert assigned == ("23:00:00", "08:30:25-04", "2024-07-01 08:30:25"), assigned
    zoned = "SELECT pg_catalog.timetz(timestamptz '2024-07-01 12:30:25+00')::text"
    assert cursor.execute(zoned, prepare=True).fetchone() == ("08:30:25-04",)
    cursor.execute("SET LOCAL TIME ZONE 'UTC'")
    assert cursor.execute(zoned, prepare=True).fetchone() == ("12:30:25+00",)
    try:
        with cursor.connection.transaction():
            cursor.execute("SELECT pg_catalog.time(interval 'infinity')")
    except psycopg.Error as error:
        assert (error.sqlstate, error.diag.message_primary) == (
            "22008", "cannot convert infinite interval to time",
        ), error
    else:
        raise AssertionError("an infinite interval cast to time succeeded")


def local_timezone(cursor, _setup):
    def parameter():
        return cursor.connection.info.parameter_status("TimeZone")

    default = parameter()
    cursor.execute("SET TIME ZONE 'America/New_York'")
    cursor.execute("SET LOCAL TIME ZONE 'UTC'")
    assert parameter() == "UTC"
    cursor.execute("SAVEPOINT timezone_scope")
    assert cursor.execute(
        "SELECT set_config('TimeZone','America/Los_Angeles',true)", prepare=True,
    ).fetchone() == ("America/Los_Angeles",)
    assert parameter() == "America/Los_Angeles"
    cursor.execute("ROLLBACK TO SAVEPOINT timezone_scope")
    assert parameter() == "UTC"
    cursor.execute("RESET TimeZone")
    assert parameter() == default
    cursor.execute("ROLLBACK TO SAVEPOINT timezone_scope")
    assert parameter() == "UTC"
    cursor.connection.commit()
    assert parameter() == "America/New_York"
    cursor.execute("SET LOCAL TIME ZONE LOCAL")
    assert parameter() == default
    cursor.connection.rollback()
    assert parameter() == "America/New_York"
    cursor.execute("SET TIME ZONE 'UTC'")
    cursor.connection.rollback()
    assert parameter() == "America/New_York"
    notices = []
    cursor.connection.add_notice_handler(lambda diagnostic: notices.append(diagnostic.sqlstate))
    cursor.connection.autocommit = True
    cursor.execute("SET LOCAL TIME ZONE 'UTC'")
    assert notices == ["25P01"]
    assert parameter() == "America/New_York"


def local_resource_savepoints(cursor, _setup):
    settings = ("application_name", "work_mem", "temp_file_limit", "synchronous_commit")
    outer = ("outer", "128kB", "2MB", "on")
    inner = ("inner", "64kB", "0", "off")

    def values():
        return tuple(cursor.execute(f"SHOW {setting}", prepare=True).fetchone()[0] for setting in settings)

    def application_name():
        connection = cursor.connection
        with psycopg.connect(connection.info.dsn, autocommit=True) as observer:
            return observer.execute(
                "SELECT application_name FROM pg_stat_activity WHERE pid = %s",
                (connection.info.backend_pid,),
            ).fetchone()

    defaults = values()
    for name, value in zip(settings, outer):
        cursor.execute(f"SET {name} = '{value}'")
    cursor.execute("SAVEPOINT resource_scope")
    for name, value in zip(settings, inner):
        assert cursor.execute("SELECT set_config(%s,%s,true)", (name, value), prepare=True).fetchone() == (value,)
    assert values() == inner
    assert application_name() == ("inner",)
    cursor.execute("ROLLBACK TO SAVEPOINT resource_scope")
    assert values() == outer
    assert application_name() == ("outer",)
    for name in settings:
        cursor.execute(f"RESET {name}", prepare=True)
    assert values() == defaults
    cursor.execute("ROLLBACK TO SAVEPOINT resource_scope")
    assert values() == outer
    cursor.execute("SET LOCAL application_name = 'released'")
    cursor.execute("RELEASE SAVEPOINT resource_scope")
    assert application_name() == ("released",)
    cursor.connection.commit()
    assert values() == outer
    assert application_name() == ("outer",)

    cursor.execute("""
        CREATE FUNCTION p13_local_savepoint_settings() RETURNS text LANGUAGE plpgsql AS $$
        BEGIN
            PERFORM set_config('application_name', 'first block', true);
            BEGIN
                PERFORM set_config('application_name', 'second block', false);
                PERFORM 1 / 0;
            EXCEPTION WHEN division_by_zero THEN
                RETURN current_setting('application_name');
            END;
            RETURN 'missing exception';
        END;
        $$
    """)
    cursor.execute("SAVEPOINT routine_scope")
    assert cursor.execute("SELECT p13_local_savepoint_settings()", prepare=True).fetchone() == ("first block",)
    assert application_name() == ("first block",)
    cursor.execute("ROLLBACK TO SAVEPOINT routine_scope")
    assert application_name() == ("outer",)


def routine_integer_result_width(cursor, _setup):
    for sql_type, width in (("int2", 16), ("int4", 32), ("int8", 64)):
        name = f"p12_double_{sql_type}"
        cursor.execute(f"CREATE FUNCTION {name}(n {sql_type}) RETURNS {sql_type} "
                       "LANGUAGE sql IMMUTABLE AS 'SELECT n + n'")
        query = f"SELECT {name}(%s::{sql_type})"
        half = 1 << (width - 2)
        for value, expected in ((-half, -2 * half), (half - 1, 2 * half - 2), (None, None)):
            assert cursor.execute(query, (value,), prepare=True, binary=True).fetchone() == (expected,)
        for value in (half, -half - 1):
            try:
                with cursor.connection.transaction():
                    cursor.execute(query, (value,), prepare=True, binary=True)
            except psycopg.errors.NumericValueOutOfRange as error:
                assert error.sqlstate == "22003"
            else:
                raise AssertionError((sql_type, value))


def input_only_procedures(cursor, _setup):
    cursor.execute("CREATE TABLE p12_call_rows(n integer)")
    cursor.execute("""
        CREATE PROCEDURE p12_call_sql(n integer DEFAULT 3) LANGUAGE sql
        AS $$ INSERT INTO p12_call_rows VALUES (n) $$
    """)
    cursor.execute("""
        CREATE PROCEDURE p12_call_pl(n integer) LANGUAGE plpgsql
        AS $$ BEGIN INSERT INTO p12_call_rows VALUES (coalesce(n, 49) + 1); RETURN; END $$
    """)
    for query, params, prepared in (
        ("CALL p12_call_sql()", None, False),
        ("CALL p12_call_pl(n => 8)", None, True),
        ("CALL p12_call_sql(%b)", (42,), True),
        ("CALL p12_call_pl(%s)", (None,), True),
    ):
        cursor.execute(query, params, prepare=prepared)
        assert cursor.statusmessage == "CALL" and cursor.description is None

    with cursor.connection.transaction() as rollback:
        cursor.execute("CALL p12_call_sql(VARIADIC 100)")
        raise psycopg.Rollback(rollback)
    assert cursor.execute("SELECT n FROM p12_call_rows ORDER BY n").fetchall() == [(3,), (9,), (42,), (50,)]
    row = cursor.execute("""
        SELECT prokind, prorettype::regtype::text, proretset,
               pg_get_function_arguments(oid), pg_get_function_result(oid), pg_get_functiondef(oid)
        FROM pg_proc WHERE proname = 'p12_call_sql'
    """).fetchone()
    assert row == (
        "p", "void", False, "IN n integer DEFAULT 3", None,
        "CREATE OR REPLACE PROCEDURE public.p12_call_sql(IN n integer DEFAULT 3)\n"
        " LANGUAGE sql\nAS $procedure$ INSERT INTO p12_call_rows VALUES (n) $procedure$\n",
    ), row

    cursor.execute("CREATE FUNCTION p12_call_function(n integer) RETURNS integer LANGUAGE sql AS 'SELECT n'")
    cursor.execute("CREATE PROCEDURE public.length(text) LANGUAGE sql AS 'SELECT 1'")
    row = cursor.execute("""
        SELECT concat(NULL, NULL), concat(42, true, 1.25),
               concat(VARIADIC ARRAY[1,NULL,2]), concat(VARIADIC NULL::int[]),
               concat_ws('-', 1, NULL, 2)
    """, prepare=True, binary=True).fetchone()
    assert row == ("", "42t1.25", "12", None, "1-2"), row
    assert cursor.execute("SELECT 'concat(\"any\")'::regprocedure::oid").fetchone() == (3058,)
    assert cursor.execute("SELECT obj_description(3058, 'pg_proc')").fetchone() == ("concatenate values",)
    for query, message, hint in (
        ("CALL p12_call_function(1)", "p12_call_function(integer) is not a procedure",
         "To call a function, use SELECT."),
        ("CALL length('x'::text)", "length(text) is not a procedure", "To call a function, use SELECT."),
        ("CALL concat(1)", "concat(integer) is not a procedure", "To call a function, use SELECT."),
        ("CALL concat(VARIADIC ARRAY[1,2])", "concat(integer[]) is not a procedure",
         "To call a function, use SELECT."),
        ("CALL concat_ws('-', VARIADIC ARRAY[1])", "concat_ws(unknown, integer[]) is not a procedure",
         "To call a function, use SELECT."),
        ("SELECT p12_call_sql(1)", "p12_call_sql(integer) is a procedure",
         "To call a procedure, use CALL."),
        ("DROP FUNCTION p12_call_pl(integer)", "p12_call_pl(integer) is not a function", None),
        ("ALTER FUNCTION p12_call_pl(integer) RENAME TO invalid_kind", "p12_call_pl(integer) is not a function", None),
        ("COMMENT ON FUNCTION p12_call_pl(integer) IS 'invalid kind'", "p12_call_pl(integer) is not a function", None),
        ("CREATE OR REPLACE FUNCTION p12_call_pl(integer) RETURNS int LANGUAGE sql AS 'SELECT 1'",
         "cannot change routine kind", None),
    ):
        try:
            with cursor.connection.transaction():
                cursor.execute(query)
        except psycopg.errors.WrongObjectType as error:
            assert (error.diag.message_primary, error.diag.message_hint) == (message, hint)
        else:
            raise AssertionError(query)

    try:
        with cursor.connection.transaction():
            cursor.execute("CALL concat(1, VARIADIC ARRAY[2])")
    except psycopg.errors.UndefinedFunction as error:
        assert error.diag.message_primary == "procedure concat(integer, integer[]) does not exist"
    else:
        raise AssertionError("explicit VARIADIC accepted an extra operand")

    cursor.execute("CALL public.length('x'::text)", prepare=True)
    assert cursor.statusmessage == "CALL"
    cursor.execute("CREATE PROCEDURE p12_call_empty() LANGUAGE sql AS ''")
    cursor.execute("CALL p12_call_empty()")
    assert cursor.statusmessage == "CALL" and cursor.description is None
    before_oid, = cursor.execute("SELECT 'p12_call_empty()'::regprocedure::oid").fetchone()
    cursor.execute("COMMENT ON PROCEDURE p12_call_empty() IS 'empty body'")
    assert cursor.statusmessage == "COMMENT"
    cursor.execute("ALTER PROCEDURE p12_call_empty() RENAME TO p12_call_renamed")
    assert cursor.statusmessage == "ALTER PROCEDURE"
    row = cursor.execute("""
        SELECT oid, obj_description(oid, 'pg_proc')
        FROM pg_proc WHERE oid = 'p12_call_renamed()'::regprocedure
    """).fetchone()
    assert row == (before_oid, "empty body"), row
    cursor.execute("CALL p12_call_renamed()", prepare=True)
    assert cursor.statusmessage == "CALL"
    for argument, state, message in (
        ("generate_series(1,2)", "0A000", "set-returning functions are not allowed in CALL arguments"),
        ("(SELECT 1)", "0A000", "cannot use subquery in CALL argument"),
        ("count(*)", "42803", "aggregate functions are not allowed in CALL arguments"),
        ("row_number() OVER ()", "42P20", "window functions are not allowed in CALL arguments"),
    ):
        try:
            with cursor.connection.transaction():
                cursor.execute(f"CALL p12_call_sql({argument})")
        except psycopg.Error as error:
            assert (error.sqlstate, error.diag.message_primary) == (state, message)
        else:
            raise AssertionError(argument)
    try:
        with cursor.connection.transaction():
            cursor.execute("CALL p12_missing_schema.p12_call_empty()")
    except psycopg.errors.InvalidSchemaName as error:
        assert error.diag.message_primary == 'schema "p12_missing_schema" does not exist'
    else:
        raise AssertionError("CALL accepted a missing schema")
    try:
        with cursor.connection.transaction():
            cursor.execute("ALTER ROUTINE p12_call_pl(integer) STRICT")
    except psycopg.errors.InvalidFunctionDefinition as error:
        assert error.diag.message_primary == "invalid attribute in procedure definition"
    else:
        raise AssertionError("ALTER ROUTINE accepted a function-only attribute")
    cursor.execute("CREATE FUNCTION p12_call_pl(n text) RETURNS text LANGUAGE sql AS 'SELECT n'")
    cursor.execute("DROP PROCEDURE p12_call_pl")
    assert cursor.statusmessage == "DROP PROCEDURE"
    assert cursor.execute("SELECT p12_call_pl('still here'::text)").fetchone() == ("still here",)

    cursor.execute("""
        CREATE OR REPLACE PROCEDURE p12_call_sql(n integer DEFAULT 3) LANGUAGE sql
        AS $$ INSERT INTO p12_call_rows VALUES (n + 100) $$
    """)
    cursor.execute("CALL p12_call_sql(%b)", (42,), prepare=True)
    assert cursor.execute("SELECT max(n) FROM p12_call_rows").fetchone() == (142,)

    cursor.execute("""
        CREATE PROCEDURE p12_call_overload(n bigint) LANGUAGE sql
        AS $$ INSERT INTO p12_call_rows VALUES (201) $$
    """)
    cursor.execute("CALL p12_call_overload(1)", prepare=True)
    cursor.execute("""
        CREATE PROCEDURE p12_call_overload(n integer) LANGUAGE sql
        AS $$ INSERT INTO p12_call_rows VALUES (202) $$
    """)
    cursor.execute("CALL p12_call_overload(1)", prepare=True)
    cursor.execute("CALL p12_call_overload(1)", prepare=False)
    try:
        with cursor.connection.transaction():
            cursor.execute("CALL p12_call_overload('1')")
    except psycopg.errors.AmbiguousFunction as error:
        assert error.diag.message_primary == "procedure p12_call_overload(unknown) is not unique"
        assert error.diag.message_hint == "You might need to add explicit type casts."
    else:
        raise AssertionError("ambiguous CALL selected an overload")
    assert cursor.execute("SELECT n FROM p12_call_rows WHERE n >= 200 ORDER BY n").fetchall() == [
        (201,), (201,), (202,),
    ]
    cursor.execute("""
        CREATE PROCEDURE p12_call_inner(n integer) LANGUAGE sql
        AS $$ INSERT INTO p12_call_rows VALUES (n) $$
    """)
    cursor.execute("""
        CREATE PROCEDURE p12_call_middle(n integer) LANGUAGE plpgsql
        AS $$
        DECLARE adjusted integer := n + 1;
        BEGIN
          BEGIN
            CALL p12_call_inner(adjusted + 10);
            RAISE EXCEPTION 'discard nested write';
          EXCEPTION WHEN raise_exception THEN
            NULL;
          END;
          CALL p12_call_inner(n => adjusted);
          EXECUTE 'CALL p12_call_inner($1)' USING adjusted + 1;
        END
        $$
    """)
    cursor.execute("""
        CREATE PROCEDURE p12_call_outer(n integer) LANGUAGE sql
        AS $$ CALL p12_call_middle(n); INSERT INTO p12_call_rows VALUES (n) $$
    """)
    cursor.execute("CALL p12_call_outer(%s)", (400,), prepare=True)
    assert cursor.statusmessage == "CALL" and cursor.description is None
    assert cursor.execute("SELECT n FROM p12_call_rows WHERE n >= 400 ORDER BY n").fetchall() == [
        (400,), (401,), (402,),
    ]
    try:
        with cursor.connection.transaction():
            cursor.execute("""
                CREATE PROCEDURE p12_call_atomic() LANGUAGE sql
                BEGIN ATOMIC CALL p12_call_inner(400); END
            """)
    except psycopg.errors.FeatureNotSupported as error:
        assert error.diag.message_primary == "CALL is not yet supported in unquoted SQL function body"
    else:
        raise AssertionError("unquoted SQL procedure body accepted CALL")
    for language, body in (
        ("sql", "CALL p12_call_inner(500); SELECT 1"),
        ("plpgsql", "BEGIN CALL p12_call_inner(500); RETURN 1; END"),
    ):
        name = f"p12_call_stable_{language}"
        cursor.execute(f"CREATE FUNCTION {name}() RETURNS int STABLE LANGUAGE {language} AS $body${body}$body$")
        try:
            with cursor.connection.transaction():
                cursor.execute(f"SELECT {name}()")
        except psycopg.errors.FeatureNotSupported as error:
            assert error.diag.message_primary == "CALL is not allowed in a non-volatile function"
        else:
            raise AssertionError(name)

    cursor.execute("CREATE TABLE p12_atomic_rows(n integer)")
    cursor.execute("""
        CREATE PROCEDURE p12_atomic_write(n integer) LANGUAGE sql
        BEGIN ATOMIC
            INSERT INTO p12_atomic_rows VALUES (n);
        END
    """)
    cursor.execute("ALTER TABLE p12_atomic_rows RENAME COLUMN n TO renamed_n")
    definition, = cursor.execute("""
        SELECT pg_get_functiondef('p12_atomic_write(integer)'::regprocedure)
    """).fetchone()
    assert "BEGIN ATOMIC" in definition and "renamed_n" in definition, definition
    cursor.execute(definition)
    cursor.execute("CALL p12_atomic_write(61)", prepare=True)
    assert cursor.statusmessage == "CALL" and cursor.description is None
    assert cursor.execute("SELECT renamed_n FROM p12_atomic_rows").fetchall() == [(61,)]
    try:
        cursor.execute("DROP TABLE p12_atomic_rows")
    except psycopg.errors.DependentObjectsStillExist:
        cursor.connection.rollback()
    else:
        raise AssertionError("DROP TABLE discarded a procedure dependency")


def sql_procedure_outputs(cursor, _setup):
    cursor.execute("""
        CREATE PROCEDURE p12_sql_outputs(IN seed integer, OUT result integer,
                                         INOUT running bigint, OUT label text)
        LANGUAGE sql AS $$ SELECT seed + 1, running + seed, 'done'::text $$
    """)
    for query, params, prepared in (
        ("CALL p12_sql_outputs(4, NULL, 11::bigint, NULL)", None, False),
        ("CALL p12_sql_outputs(4, 1/0, %b::bigint, (1/0)::text)", (11,), True),
        ("CALL p12_sql_outputs(label => NULL, seed => 4, running => 11::bigint, result => NULL)",
         None, True),
    ):
        cursor.execute(query, params, prepare=prepared, binary=prepared)
        assert cursor.statusmessage == "CALL"
        assert [cursor.pgresult.fformat(index) for index in range(3)] == [int(prepared)] * 3
        assert [(column.name, column.type_code) for column in cursor.description] == [
            ("result", 23), ("running", 20), ("label", 25),
        ]
        assert cursor.fetchall() == [(5, 15, "done")]
    cursor.execute("""
        CREATE PROCEDURE p12_sql_unnamed(OUT integer)
        LANGUAGE sql BEGIN ATOMIC VALUES (7), (9); END
    """)
    cursor.execute("CALL p12_sql_unnamed(NULL)", prepare=True)
    assert cursor.description[0].name == "column1"
    assert cursor.fetchall() == [(7,)]
    cursor.execute("""
        CREATE PROCEDURE p12_sql_shared_name(IN n int, OUT n int)
        LANGUAGE sql AS $$ SELECT n + 1 $$
    """)
    cursor.execute("CALL p12_sql_shared_name(5, NULL)", prepare=True)
    assert cursor.description[0].name == "n"
    assert cursor.fetchall() == [(6,)]
    cursor.execute("""
        CREATE PROCEDURE p12_sql_defaults(IN seed integer, OUT result integer,
                                          INOUT running bigint DEFAULT 3)
        LANGUAGE sql AS $$ SELECT seed, running + seed $$
    """)
    cursor.execute("CALL p12_sql_defaults(4, NULL)", prepare=True, binary=True)
    assert cursor.fetchall() == [(4, 7)]
    row = cursor.execute("""
        SELECT pg_get_function_arg_default(oid, 2), pg_get_function_arg_default(oid, 3)
        FROM pg_proc WHERE oid = 'p12_sql_defaults(integer,bigint)'::regprocedure
    """).fetchone()
    assert row == (None, "3"), row
    for body in ("AS ''", "BEGIN ATOMIC END"):
        try:
            with cursor.connection.transaction():
                cursor.execute(f"CREATE PROCEDURE p12_sql_no_result(OUT n int) LANGUAGE sql {body}")
        except psycopg.errors.InvalidFunctionDefinition as error:
            assert error.diag.message_primary == "return type mismatch in function declared to return record"
            assert error.diag.message_detail == (
                "Function's final statement must be SELECT or INSERT/UPDATE/DELETE/MERGE RETURNING."
            )
        else:
            raise AssertionError("an empty SQL body accepted an OUT result")
    cursor.execute("""
        CREATE PROCEDURE p12_sql_signature(IN n int, OUT label text)
        LANGUAGE sql AS $$ SELECT n::text $$
    """)
    cursor.execute("""
        CREATE PROCEDURE p12_sql_signature(IN n int, IN label text)
        LANGUAGE sql AS $$ SELECT 1 $$
    """)
    try:
        with cursor.connection.transaction():
            cursor.execute("DROP PROCEDURE IF EXISTS p12_sql_signature(int, text)")
    except psycopg.errors.AmbiguousFunction as error:
        assert error.diag.message_primary == 'procedure name "p12_sql_signature" is not unique'
        assert error.diag.message_hint is None
    else:
        raise AssertionError("unmarked signature matched two procedure identities")
    cursor.execute("DROP PROCEDURE p12_sql_signature(IN int, IN text)")
    cursor.execute("""
        CREATE PROCEDURE p12_sql_signature(OUT n int, IN label text)
        LANGUAGE sql AS $$ SELECT 1 $$
    """)
    try:
        with cursor.connection.transaction():
            cursor.execute("DROP PROCEDURE p12_sql_signature(int, text)")
    except psycopg.errors.AmbiguousFunction:
        pass
    else:
        raise AssertionError("unmarked declaration matched two full signatures")
    cursor.execute("DROP PROCEDURE p12_sql_signature(OUT int, IN text)")
    cursor.execute("COMMENT ON PROCEDURE p12_sql_signature(int, text) IS 'full signature'")
    assert cursor.execute("""
        SELECT obj_description('p12_sql_signature(integer)'::regprocedure, 'pg_proc')
    """).fetchone() == ("full signature",)
    cursor.execute("ALTER PROCEDURE p12_sql_signature(int, text) RENAME TO p12_sql_signature_renamed")
    cursor.execute("DROP ROUTINE p12_sql_signature_renamed(int, text)")
    cursor.execute("""
        CREATE FUNCTION p12_table_signature(n int) RETURNS TABLE(label text)
        LANGUAGE sql AS $$ SELECT n::text $$
    """)
    cursor.execute("DROP ROUTINE p12_table_signature(int, text)")


def plpgsql_procedure_outputs(cursor, _setup):
    cursor.execute("""
        CREATE PROCEDURE p12_pl_outputs(IN seed integer, OUT result integer,
                                        INOUT running bigint, OUT label text)
        LANGUAGE plpgsql AS $$
        BEGIN
            $2 := $1 + 1;
            $3 := $3 + seed;
            label := 'done';
            RETURN;
        END
        $$
    """)
    for prepared in (False, True):
        cursor.execute("CALL p12_pl_outputs(4, 1/0, 11::bigint, NULL)",
                       prepare=prepared, binary=prepared)
        assert [(column.name, column.type_code) for column in cursor.description] == [
            ("result", 23), ("running", 20), ("label", 25),
        ]
        assert [cursor.pgresult.fformat(index) for index in range(3)] == [int(prepared)] * 3
        assert cursor.fetchall() == [(5, 15, "done")]
    cursor.execute("""
        CREATE PROCEDURE p12_pl_defaults(OUT unassigned text, INOUT running int DEFAULT 3)
        LANGUAGE plpgsql AS $$ BEGIN running := running + 1; END $$
    """)
    cursor.execute("CALL p12_pl_defaults(NULL)", prepare=True, binary=True)
    assert cursor.fetchall() == [(None, 4)]
    cursor.execute("""
        CREATE PROCEDURE p12_pl_dynamic(INOUT result int, INOUT running bigint, OUT label text)
        LANGUAGE plpgsql AS $$
        BEGIN
            EXECUTE 'CALL p12_pl_outputs($1, NULL, $2, NULL)'
                INTO STRICT result, running, label USING result, running;
            EXECUTE 'CALL p12_pl_outputs($1, NULL, $2, NULL)' USING result, running;
        END
        $$
    """)
    cursor.execute("CALL p12_pl_dynamic(4, 11::bigint, NULL)", prepare=True, binary=True)
    assert cursor.fetchall() == [(5, 15, "done")]
    cursor.execute("""
        CREATE PROCEDURE p12_pl_nested(INOUT result int, INOUT running bigint, OUT label text)
        LANGUAGE plpgsql AS $$
        BEGIN
            CALL p12_pl_outputs(label => label, seed => $1, running => $2, result => int4(result));
        END
        $$
    """)
    cursor.execute("CALL p12_pl_nested(4, 11::bigint, NULL)", prepare=True, binary=True)
    assert cursor.fetchall() == [(5, 15, "done")]
    for index, (body, sqlstate, message) in enumerate((
        ("""DECLARE n int := 11; r int; label text;
             BEGIN CALL p12_pl_outputs(4, r, n, label); END""",
         "42601", 'procedure parameter "running" is an output parameter but corresponding argument is not writable'),
        ("""DECLARE n int := 11; BEGIN
             RAISE EXCEPTION 'test';
             EXCEPTION WHEN raise_exception THEN CALL p12_pl_defaults(sqlstate, n);
             END""",
         "22005", 'variable "sqlstate" is declared CONSTANT'),
    )):
        procedure = f"p12_pl_invalid_{index}"
        cursor.execute(f"CREATE PROCEDURE {procedure}() LANGUAGE plpgsql AS $$ {body} $$")
        try:
            with cursor.connection.transaction():
                cursor.execute(f"CALL {procedure}()")
        except psycopg.Error as error:
            assert (error.sqlstate, error.diag.message_primary) == (sqlstate, message), error
        else:
            raise AssertionError("nested CALL accepted an unwritable output argument")


def plpgsql_return_query(cursor, _setup):
    cursor.execute("""
        CREATE FUNCTION p12_return_query(low integer) RETURNS TABLE(n integer, label text)
        LANGUAGE plpgsql AS $$
        BEGIN
          RETURN QUERY SELECT v.i, v.s FROM (VALUES (1, 'one'), (2, NULL::text)) v(i,s)
                       WHERE v.i >= low;
          IF FOUND THEN RETURN QUERY SELECT 3, 'found'::text; END IF;
          BEGIN
            RETURN QUERY SELECT 4, 'kept'::text;
            RAISE EXCEPTION 'rollback block';
          EXCEPTION WHEN raise_exception THEN
            RETURN QUERY SELECT 5, 'handled'::text;
          END;
          RETURN QUERY SELECT 6, 'unreachable'::text WHERE false;
          IF NOT FOUND THEN RETURN QUERY (SELECT 7, NULL::text); END IF;
          RETURN;
        END
        $$
    """)
    sql = "SELECT * FROM p12_return_query(%s)"
    assert cursor.execute(sql, (2,), prepare=True, binary=True).fetchall() == [
        (2, None), (3, "found"), (4, "kept"), (5, "handled"), (7, None),
    ]
    assert cursor.execute(sql, (9,), prepare=True, binary=True).fetchall() == [
        (4, "kept"), (5, "handled"), (7, None),
    ]
    cursor.execute("""
        CREATE FUNCTION p12_bad_return_query() RETURNS TABLE(n bigint, label text)
        LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT 1, NULL::text WHERE false; END$$
    """)
    try:
        with cursor.connection.transaction():
            cursor.execute("SELECT * FROM p12_bad_return_query()")
    except psycopg.errors.DatatypeMismatch as error:
        assert error.diag.message_primary == "structure of query does not match function result type"
        assert error.diag.message_detail == (
            'Returned type integer does not match expected type bigint in column "n" (position 1).'
        )
    else:
        raise AssertionError("an empty RETURN QUERY must validate its result types")
    cursor.execute("SET LOCAL work_mem = '64kB'")
    cursor.execute(f"""
        CREATE FUNCTION p12_spilled_return_query(size integer) RETURNS TABLE(n integer, label text)
        LANGUAGE plpgsql AS $$BEGIN
          label := '{"x" * 127}';
          RETURN QUERY SELECT g.i, $3 FROM generate_series(1, size) g(i);
        END$$
    """)
    rows = cursor.execute("SELECT * FROM p12_spilled_return_query(%s)", (1024,),
                          prepare=True, binary=True).fetchall()
    assert rows == [(i, "x" * 127) for i in range(1, 1025)]
    cursor.execute("""
        CREATE FUNCTION p12_dynamic_return_query(input integer, item text)
        RETURNS TABLE(n integer, label text) LANGUAGE plpgsql AS $$
        BEGIN
          RETURN QUERY EXECUTE 'SELECT $1, $2 WHERE $1 > 0' USING input, item;
          IF NOT FOUND THEN RETURN QUERY SELECT 0, 'empty'::text; END IF;
          BEGIN
            RETURN QUERY EXECUTE NULL::text;
          EXCEPTION WHEN null_value_not_allowed THEN
            RETURN QUERY SELECT -1, SQLSTATE;
          END;
        END$$
    """)
    sql = "SELECT * FROM p12_dynamic_return_query(%s, %s)"
    assert cursor.execute(sql, (3, None), prepare=True, binary=True).fetchall() == [
        (3, None), (-1, "22004"),
    ]
    assert cursor.execute(sql, (0, "ignored"), prepare=True, binary=True).fetchall() == [
        (0, "empty"), (-1, "22004"),
    ]
    verify_plpgsql_return_query_dml(cursor)
    if cursor.connection.info.server_version >= 180000:
        verify_plpgsql_return_query_merge(cursor)
        verify_merge_whole_rows(cursor)
    verify_plpgsql_return_query_call(cursor)
    verify_plpgsql_return_query_show(cursor)
    verify_plpgsql_return_query_explain(cursor)
    verify_plpgsql_dynamic_token_bindings(cursor)
    verify_plpgsql_return_query_table(cursor)
    verify_plpgsql_return_next(cursor)
    verify_plpgsql_record_shape(cursor)
    verify_sql_record_shape(cursor)
    verify_scalar_record_shape(cursor)


def verify_plpgsql_return_query_explain(cursor):
    cursor.execute("""
        CREATE FUNCTION p12_return_explain(n integer) RETURNS SETOF text LANGUAGE plpgsql AS $$
        BEGIN
          RETURN QUERY EXPLAIN (COSTS OFF) VALUES (2), (1) ORDER BY 1;
          IF FOUND THEN RETURN QUERY SELECT 'found'::text; END IF;
          RETURN QUERY EXECUTE 'EXPLAIN (COSTS OFF) SELECT $1::integer' USING n;
        END$$
    """)
    static_plan = cursor.execute("EXPLAIN (COSTS OFF) VALUES (2), (1) ORDER BY 1").fetchall()
    assert len(static_plan) > 1
    bound_plan = cursor.execute("EXPLAIN (COSTS OFF) SELECT %s::integer", (7,)).fetchall()
    assert cursor.execute(
        "SELECT * FROM p12_return_explain(%s)", (7,), prepare=True, binary=True,
    ).fetchall() == static_plan + [("found",)] + bound_plan
    cursor.execute("""
        CREATE FUNCTION p12_return_explain_json() RETURNS SETOF json LANGUAGE plpgsql AS $$
        BEGIN RETURN QUERY EXPLAIN (COSTS OFF, FORMAT JSON) SELECT 1; END$$
    """)
    ordinary = cursor.execute("EXPLAIN (COSTS OFF, FORMAT JSON) SELECT 1").fetchall()
    rows = cursor.execute(
        "SELECT * FROM p12_return_explain_json()", prepare=True, binary=True,
    ).fetchall()
    assert cursor.description[0].type_code == 114
    assert len(rows) == 1 and rows == ordinary
    cursor.execute("""
        CREATE FUNCTION p12_explain_ignore_arg(integer) RETURNS integer
        LANGUAGE sql IMMUTABLE AS 'SELECT 1'
    """)
    for suffix, statement, volatility, state in (
        ("static", "EXPLAIN SELECT p12_explain_ignore_arg(1/0)", "STABLE", "0A000"),
        ("dynamic", "EXECUTE 'EXPLAIN SELECT p12_explain_ignore_arg(1/0)'", "STABLE", "0A000"),
        ("missing", "EXPLAIN SELECT * FROM p12_explain_missing", "STABLE", "42P01"),
        ("timing_stable", "EXPLAIN (TIMING ON) SELECT 1", "STABLE", "0A000"),
        ("timing_dynamic", "EXECUTE 'EXPLAIN (TIMING ON) SELECT 1'", "STABLE", "0A000"),
        ("timing_volatile", "EXPLAIN (TIMING ON) SELECT row_number() OVER (ORDER BY 1/0)",
         "VOLATILE", "22023"),
        ("timing_missing", "EXPLAIN (TIMING ON) SELECT * FROM p12_explain_missing", "STABLE", "42P01"),
        ("bad_timing", "EXPLAIN (TIMING 2) SELECT 1", "STABLE", "0A000"),
        ("bad_timing_dynamic", "EXECUTE 'EXPLAIN (TIMING 1.5) SELECT 1'", "STABLE", "0A000"),
        ("bad_timing_duplicate", "EXPLAIN (TIMING 2, TIMING OFF) SELECT 1", "VOLATILE", "42601"),
        ("bad_format", "EXPLAIN (FORMAT wrong) SELECT row_number() OVER (ORDER BY 1/0)",
         "VOLATILE", "22023"),
        ("bad_format_missing", "EXPLAIN (FORMAT wrong) SELECT * FROM p12_explain_missing", "VOLATILE", "42P01"),
        ("missing_format", "EXPLAIN (TIMING 2, FORMAT) SELECT 1", "STABLE", "42601"),
        ("negative_format", "EXPLAIN (FORMAT -1.5) SELECT 1", "VOLATILE", "22023"),
        ("window_static", "EXPLAIN SELECT row_number() OVER (ORDER BY 1/0)", "STABLE", "0A000"),
        ("window_dynamic", "EXECUTE 'EXPLAIN SELECT row_number() OVER (ORDER BY 1/0)'", "STABLE", "0A000"),
        ("window_volatile", "EXPLAIN SELECT row_number() OVER (ORDER BY 1/0)", "VOLATILE", "22012"),
        ("window_missing", "EXPLAIN SELECT row_number() OVER (ORDER BY p12_missing_key)", "STABLE", "42703"),
    ):
        cursor.execute(f"""
            CREATE FUNCTION p12_explain_precedence_{suffix}() RETURNS SETOF text
            LANGUAGE plpgsql {volatility} AS $$BEGIN RETURN QUERY {statement}; END$$
        """)
        try:
            with cursor.connection.transaction():
                cursor.execute(f"SELECT * FROM p12_explain_precedence_{suffix}()")
        except psycopg.Error as error:
            assert error.sqlstate == state
            if state == "0A000":
                assert error.diag.message_primary == "EXPLAIN is not allowed in a non-volatile function"
            if suffix == "timing_volatile":
                assert error.diag.message_primary == "EXPLAIN option TIMING requires ANALYZE"
            if suffix == "bad_timing_duplicate":
                assert error.diag.message_primary == "timing requires a Boolean value"
            if suffix == "bad_format":
                assert error.diag.message_primary == 'unrecognized value for EXPLAIN option "format": "wrong"'
            if suffix == "missing_format":
                assert error.diag.message_primary == "format requires a parameter"
            if suffix == "negative_format":
                assert error.diag.message_primary == 'unrecognized value for EXPLAIN option "format": "-1.5"'
        else:
            raise AssertionError(f"EXPLAIN {suffix} should report {state}")

    with cursor.connection.transaction(force_rollback=True):
        cursor.execute("""
            CREATE OR REPLACE FUNCTION pg_catalog.abs(integer) RETURNS integer
            LANGUAGE sql STABLE AS 'SELECT 1'
        """)
        for suffix, statement, volatility, state in (
            ("static", "EXPLAIN SELECT pg_catalog.abs(1/0)", "STABLE", "0A000"),
            ("dynamic", "EXECUTE 'EXPLAIN SELECT pg_catalog.abs(1/0)'", "STABLE", "0A000"),
            ("volatile", "EXPLAIN SELECT pg_catalog.abs(1/0)", "VOLATILE", "22012"),
            ("nested_missing", "EXPLAIN SELECT * FROM (SELECT pg_catalog.abs(1/0)) s "
             "CROSS JOIN p12_explain_missing", "STABLE", "42P01"),
        ):
            cursor.execute(f"""
                CREATE FUNCTION p12_explain_bootstrap_{suffix}() RETURNS SETOF text
                LANGUAGE plpgsql {volatility} AS $$BEGIN RETURN QUERY {statement}; END$$
            """)
            try:
                with cursor.connection.transaction():
                    cursor.execute(f"SELECT * FROM p12_explain_bootstrap_{suffix}()")
            except psycopg.Error as error:
                assert error.sqlstate == state
                if state == "0A000":
                    assert error.diag.message_primary == "EXPLAIN is not allowed in a non-volatile function"
            else:
                raise AssertionError(f"EXPLAIN bootstrap {suffix} should report {state}")


def verify_plpgsql_return_query_table(cursor):
    cursor.execute("CREATE TABLE p12_return_table_input(n integer, label text)")
    cursor.execute("INSERT INTO p12_return_table_input VALUES (2, NULL), (1, 'one')")
    assert cursor.execute("""
        WITH source AS (TABLE public.p12_return_table_input)
        TABLE source ORDER BY n
    """, prepare=True, binary=True).fetchall() == [(1, "one"), (2, None)]
    cursor.execute("""
        CREATE FUNCTION p12_return_table(max_rows integer)
        RETURNS TABLE(n integer, label text) LANGUAGE plpgsql AS $$
        BEGIN
          RETURN QUERY TABLE ONLY (public.p12_return_table_input) ORDER BY n LIMIT 1;
          RETURN QUERY EXECUTE 'TABLE p12_return_table_input ORDER BY n DESC LIMIT $1'
            USING max_rows;
        END$$
    """)
    sql = "SELECT * FROM p12_return_table(%s)"
    assert cursor.execute(sql, (0,), prepare=True, binary=True).fetchall() == [(1, "one")]
    assert cursor.execute(sql, (2,), prepare=True, binary=True).fetchall() == [
        (1, "one"), (2, None), (1, "one"),
    ]
    assert cursor.execute("""
        SELECT label, ordinality, n
        FROM p12_return_table(%s) WITH ORDINALITY
        ORDER BY ordinality
    """, (2,), prepare=True, binary=True).fetchall() == [
        ("one", 1, 1), (None, 2, 2), ("one", 3, 1),
    ]
    cursor.execute("""
        CREATE FUNCTION p12_return_table_filtered(cutoff integer)
        RETURNS TABLE(n integer, label text) LANGUAGE plpgsql STABLE AS $$
        BEGIN
          RETURN QUERY SELECT t.n, t.label FROM p12_return_table_input t WHERE t.n >= cutoff;
          IF NOT FOUND THEN RETURN QUERY SELECT -1, 'empty'::text; END IF;
        END$$
    """)
    filtered = "SELECT * FROM p12_return_table_filtered(%s) ORDER BY n"
    assert cursor.execute(filtered, (1,), prepare=True, binary=True).fetchall() == [
        (1, "one"), (2, None),
    ]
    assert cursor.execute(filtered, (3,), prepare=True, binary=True).fetchall() == [(-1, "empty")]
    wide_label = "wide" * 18_000
    cursor.execute("INSERT INTO p12_return_table_input VALUES (3, %s)", (wide_label,))
    assert cursor.execute(filtered, (3,), prepare=True, binary=True).fetchall() == [(3, wide_label)]
    labels = ("a" * 127, "月" * 127)
    cursor.execute("""
        INSERT INTO p12_return_table_input
        SELECT i, CASE WHEN i %% 2 = 0 THEN %s::text ELSE %s::text END
        FROM generate_series(10, 609) g(i)
    """, labels)
    expected = [(i, labels[i % 2]) for i in range(10, 610)]
    for binary in (False, True):
        assert sorted(cursor.execute(
            "SELECT * FROM p12_return_table_filtered(%s)", (10,), prepare=True, binary=binary,
        ).fetchall()) == expected
    assert sorted(cursor.execute(
        "SELECT * FROM p12_return_table_filtered(%s)", (3,), prepare=True, binary=True,
    ).fetchall()) == [(3, wide_label), *expected]
    with_ordinality = cursor.execute(
        "SELECT * FROM p12_return_table_filtered(%s) WITH ORDINALITY",
        (10,), prepare=True, binary=True,
    ).fetchall()
    assert sorted((n, label) for n, label, _ in with_ordinality) == expected
    assert [ordinal for _, _, ordinal in with_ordinality] == list(range(1, 601))
    assert cursor.execute("""
        SELECT count(*) FROM p12_return_table_filtered(%s) WHERE length(label) = 127
    """, (10,), prepare=True, binary=True).fetchone() == (600,)


def verify_plpgsql_dynamic_token_bindings(cursor):
    cursor.execute("""
        CREATE FUNCTION p12_dynamic_token_bindings(n integer, label text)
        RETURNS SETOF text LANGUAGE plpgsql AS $$
        DECLARE captured text;
        BEGIN
          EXECUTE 'SELECT $1::text' INTO captured USING n;
          RETURN NEXT captured;
          RETURN QUERY EXECUTE 'SELECT $1::text' USING label;
          RETURN QUERY EXECUTE 'SELECT $1::text' USING n + 1;
        END$$
    """)
    sql = "SELECT * FROM p12_dynamic_token_bindings(%s, %s)"
    assert cursor.execute(sql, (41, "bound"), prepare=True, binary=True).fetchall() == [
        ("41",), ("bound",), ("42",),
    ]


def verify_plpgsql_return_query_show(cursor):
    cursor.execute("SET LOCAL TimeZone = 'UTC'")
    cursor.execute("""
        CREATE FUNCTION p12_return_show(marker text) RETURNS SETOF text LANGUAGE plpgsql AS $$
        BEGIN
          RETURN QUERY SHOW TimeZone;
          IF FOUND THEN RETURN QUERY SELECT marker; END IF;
          RETURN QUERY EXECUTE 'SHOW work_mem; SELECT $1' USING marker;
        END$$
    """)
    sql = "SELECT * FROM p12_return_show(%s)"
    for marker in ("bound", "second"):
        assert cursor.execute(sql, (marker,), prepare=True, binary=True).fetchall() == [
            ("UTC",), (marker,), ("64kB",), (marker,),
        ]
    cursor.execute("""
        CREATE FUNCTION p12_show_live() RETURNS SETOF text LANGUAGE plpgsql AS $$
        BEGIN
          FOR i IN 1..3 LOOP
            PERFORM set_config('work_mem', CASE i WHEN 2 THEN '128kB' ELSE '64kB' END, true);
            RETURN QUERY SHOW work_mem;
            RETURN QUERY EXECUTE 'SHOW work_mem';
          END LOOP;
        END$$
    """)
    assert cursor.execute("SELECT * FROM p12_show_live()", prepare=True, binary=True).fetchall() == [
        ("64kB",), ("64kB",), ("128kB",), ("128kB",), ("64kB",), ("64kB",),
    ]
    cursor.execute("""
        CREATE FUNCTION p12_return_show_unknown() RETURNS SETOF integer STABLE LANGUAGE plpgsql AS $$
        BEGIN RETURN QUERY SHOW p12_nonexistent_setting; END$$
    """)
    try:
        with cursor.connection.transaction():
            cursor.execute("SELECT * FROM p12_return_show_unknown()")
    except psycopg.errors.UndefinedObject as error:
        assert error.diag.message_primary == 'unrecognized configuration parameter "p12_nonexistent_setting"'
    else:
        raise AssertionError("SHOW must resolve its setting before checking volatility")
    cursor.execute("""
        CREATE FUNCTION p12_return_show_stable() RETURNS SETOF text STABLE LANGUAGE plpgsql AS $$
        BEGIN RETURN QUERY SHOW TimeZone; END$$
    """)
    try:
        with cursor.connection.transaction():
            cursor.execute("SELECT * FROM p12_return_show_stable()")
    except psycopg.errors.FeatureNotSupported as error:
        assert error.diag.message_primary == "SHOW is not allowed in a non-volatile function"
    else:
        raise AssertionError("SHOW must reject known settings in a non-volatile function")
    cursor.execute("""
        CREATE FUNCTION p12_return_show_mismatch() RETURNS SETOF integer LANGUAGE plpgsql AS $$
        BEGIN RETURN QUERY SHOW TimeZone; END$$
    """)
    try:
        with cursor.connection.transaction():
            cursor.execute("SELECT * FROM p12_return_show_mismatch()")
    except psycopg.errors.DatatypeMismatch as error:
        assert error.diag.message_detail == (
            'Returned type text does not match expected type integer in column "" (position 1).'
        )
    else:
        raise AssertionError("SHOW must validate the text result descriptor")

    show = cursor.execute("SHOW ALL", prepare=True, binary=True)
    assert [(column.name, column.type_code) for column in show.description] == [
        ("name", 25), ("setting", 25), ("description", 25),
    ]
    settings = show.fetchall()
    assert ("work_mem", "64kB", "Sets the maximum memory to be used for query workspaces.") in settings
    for kind, statement in (("static", "SHOW ALL"), ("dynamic", "EXECUTE 'SHOW ALL'")):
        cursor.execute(f"""
            CREATE FUNCTION p12_show_all_{kind}()
            RETURNS TABLE(n text, s text, d text) LANGUAGE plpgsql AS $$
            BEGIN RETURN QUERY {statement};
              IF NOT FOUND THEN RAISE EXCEPTION 'SHOW ALL produced no rows'; END IF;
            END$$
        """)
        query = f"SELECT * FROM p12_show_all_{kind}()"
        assert cursor.execute(query, prepare=True, binary=True).fetchall() == settings
    cursor.execute("""
        CREATE FUNCTION p12_show_all_wrong_shape() RETURNS SETOF text LANGUAGE plpgsql AS $$
        BEGIN RETURN QUERY SHOW ALL; END$$
    """)
    try:
        with cursor.connection.transaction():
            cursor.execute("SELECT * FROM p12_show_all_wrong_shape()")
    except psycopg.errors.DatatypeMismatch as error:
        assert error.diag.message_detail == (
            "Number of returned columns (3) does not match expected column count (1)."
        )
    else:
        raise AssertionError("SHOW ALL must validate the three-column result descriptor")


def verify_plpgsql_return_query_call(cursor):
    cursor.execute("CREATE TABLE p12_return_call_effects(n integer)")
    cursor.execute("""
        CREATE PROCEDURE p12_return_call_output(IN n integer, OUT result integer, OUT note text)
        LANGUAGE plpgsql AS $$BEGIN result := n; END$$
    """)
    cursor.execute("""
        CREATE PROCEDURE p12_return_call_no_output(IN ignored integer) LANGUAGE plpgsql AS $$
        BEGIN RAISE EXCEPTION 'rowless procedure executed'; END$$
    """)
    cursor.execute("""
        CREATE PROCEDURE p12_return_call_commit(OUT result integer, OUT note text)
        LANGUAGE plpgsql AS $$
        BEGIN INSERT INTO p12_return_call_effects VALUES (1); COMMIT; result := 99; END$$
    """)
    cursor.execute("""
        CREATE FUNCTION p12_return_call(input integer)
        RETURNS TABLE(n integer, label text) LANGUAGE plpgsql AS $$
        BEGIN
          RETURN QUERY CALL p12_return_call_output(input, 1/0, NULL);
          IF FOUND THEN RETURN QUERY SELECT -1, 'found'::text; END IF;
          RETURN QUERY EXECUTE 'CALL p12_return_call_output($1, NULL, NULL); SELECT -2, NULL::text'
            USING input + 1;
          BEGIN
            RETURN QUERY CALL p12_return_call_no_output(1/0);
          EXCEPTION WHEN SQLSTATE '42601' THEN
            RETURN QUERY SELECT -3, SQLERRM;
          END;
          BEGIN
            RETURN QUERY CALL p12_return_call_commit(NULL, NULL);
          EXCEPTION WHEN SQLSTATE '2D000' THEN
            RETURN QUERY SELECT -4, SQLERRM;
          END;
        END$$
    """)
    sql = "SELECT * FROM p12_return_call(%s)"
    for argument in (41, 52):
        assert cursor.execute(sql, (argument,), prepare=True, binary=True).fetchall() == [
            (argument, None), (-1, "found"), (argument + 1, None), (-2, None),
            (-3, "CALL query does not return tuples"), (-4, "invalid transaction termination"),
        ]
    cursor.execute("""
        CREATE FUNCTION p12_return_call_rebind(seed integer)
        RETURNS TABLE(n integer, label text) LANGUAGE plpgsql AS $$
        BEGIN
          seed := seed + 3;
          RETURN QUERY CALL p12_return_call_output(seed, NULL, NULL);
        END$$
    """)
    assert cursor.execute("""
        SELECT output.n, output.label
          FROM (VALUES (1, NULL::integer), (2, 41), (3, 52)) AS source(ord, seed)
          CROSS JOIN LATERAL p12_return_call_rebind(source.seed) AS output
          ORDER BY source.ord
    """, binary=True).fetchall() == [(None, None), (44, None), (55, None)]
    cursor.execute("""
        CREATE PROCEDURE p12_return_call_default(OUT result integer, IN seed integer DEFAULT NULL::integer)
        LANGUAGE plpgsql AS $$BEGIN result := seed; END$$
    """)
    cursor.execute("""
        CREATE FUNCTION p12_return_call_omitted(seed integer)
        RETURNS SETOF integer LANGUAGE plpgsql AS $$
        BEGIN
          RETURN QUERY CALL p12_return_call_default(seed);
        END$$
    """)
    assert cursor.execute("""
        SELECT output.n
          FROM (VALUES (1, NULL::integer), (2, 41), (3, 52)) AS source(ord, seed)
          CROSS JOIN LATERAL p12_return_call_omitted(source.seed) AS output(n)
          ORDER BY source.ord
    """, binary=True).fetchall() == [(None,), (None,), (None,)]
    for schema, offset in (("public", 10), ("pg_catalog", 20)):
        cursor.execute(f"""
            CREATE PROCEDURE {schema}.p12_return_call_path(IN seed integer, OUT result integer)
            LANGUAGE plpgsql AS $$BEGIN result := seed + {offset}; END$$
        """)
    cursor.execute("""
        CREATE FUNCTION p12_return_call_paths(seed integer)
        RETURNS SETOF integer LANGUAGE plpgsql AS $$
        DECLARE previous_path text := current_setting('search_path');
        BEGIN
          FOR step IN 1..3 LOOP
            IF step = 2 THEN
              PERFORM set_config('search_path', 'pg_catalog, public', true);
            ELSE
              PERFORM set_config('search_path', 'public, pg_catalog', true);
            END IF;
            RETURN QUERY CALL p12_return_call_path(seed, NULL);
            RETURN QUERY EXECUTE 'CALL p12_return_call_path($1, NULL)' USING seed;
          END LOOP;
          PERFORM set_config('search_path', previous_path, true);
        END$$
    """)
    assert cursor.execute("SELECT * FROM p12_return_call_paths(5)", binary=True).fetchall() == [
        (15,), (15,), (25,), (25,), (15,), (15,),
    ]
    cursor.execute("""
        CREATE PROCEDURE p12_return_call_loop_output(
            IN seed bigint, IN label text, INOUT carried bigint, OUT note text
        ) LANGUAGE plpgsql AS $$BEGIN carried := carried + seed; note := label; END$$
    """)
    cursor.execute("""
        CREATE FUNCTION p12_return_call_loop(base bigint)
        RETURNS TABLE(n bigint, label text) LANGUAGE plpgsql AS $$
        DECLARE carried bigint := base;
        BEGIN
          FOR step IN 1..3 LOOP
            RETURN QUERY CALL p12_return_call_loop_output(step::bigint, 'é猫🙂'::text, carried, NULL);
            IF FOUND THEN carried := carried + 10; END IF;
          END LOOP;
          RETURN QUERY SELECT carried, 'final'::text;
        END$$
    """)
    sql = "SELECT * FROM p12_return_call_loop(%s::bigint)"
    for base in (41, -7, None):
        assert cursor.execute(sql, (base,), prepare=True, binary=True).fetchall() == [
            (None if base is None else base + offset, label)
            for offset, label in ((1, "é猫🙂"), (12, "é猫🙂"), (23, "é猫🙂"), (30, "final"))
        ]
    assert cursor.execute("SELECT count(*) FROM p12_return_call_effects").fetchone() == (0,)


def verify_plpgsql_return_query_dml(cursor):
    cursor.execute("CREATE TABLE p12_return_changes(id integer CHECK (id > 0))")
    cursor.execute("""
        CREATE FUNCTION p12_dml_return_query(input integer) RETURNS SETOF integer
        LANGUAGE plpgsql AS $$BEGIN
          RETURN QUERY INSERT INTO p12_return_changes VALUES (input) RETURNING id;
          RETURN QUERY EXECUTE 'UPDATE p12_return_changes SET id = id + 1
                                WHERE id = $1 RETURNING id' USING input;
          BEGIN
            RETURN QUERY INSERT INTO p12_return_changes VALUES (99), (0) RETURNING id;
          EXCEPTION WHEN check_violation THEN
            RETURN QUERY SELECT -1;
          END;
          RETURN QUERY DELETE FROM p12_return_changes WHERE id = input + 1 RETURNING id;
          RETURN QUERY DELETE FROM p12_return_changes WHERE false RETURNING id;
          IF NOT FOUND THEN RETURN QUERY SELECT -2; END IF;
        END$$
    """)
    sql = "SELECT * FROM p12_dml_return_query(%s)"
    assert cursor.execute(sql, (3,), prepare=True, binary=True).fetchall() == [
        (3,), (4,), (99,), (-1,), (4,), (-2,),
    ]
    assert cursor.execute("SELECT id FROM p12_return_changes").fetchall() == []
    cursor.execute("""
        CREATE FUNCTION p12_multi_return_query(input integer) RETURNS SETOF integer
        LANGUAGE plpgsql AS $$BEGIN
          RETURN QUERY EXECUTE 'INSERT INTO p12_return_changes VALUES ($1) RETURNING id;
                                SELECT id + $1 FROM p12_return_changes WHERE id = $1;
                                SELECT $1 WHERE false' USING input;
          IF FOUND THEN RETURN QUERY SELECT -3; END IF;
          RETURN QUERY EXECUTE 'SELECT $1 WHERE false; SELECT $1 WHERE false' USING input;
          IF NOT FOUND THEN RETURN QUERY SELECT -4; END IF;
          BEGIN
            RETURN QUERY EXECUTE '';
          EXCEPTION WHEN SQLSTATE '42601' THEN
            RETURN QUERY SELECT -6;
          END;
          BEGIN
            RETURN QUERY EXECUTE 'INSERT INTO p12_return_changes VALUES ($1) RETURNING id;
                                  SELECT 1 / ($1 - $1)' USING input + 1;
          EXCEPTION WHEN division_by_zero THEN
            RETURN QUERY SELECT -5;
          END;
        END$$
    """)
    assert cursor.execute("SELECT * FROM p12_multi_return_query(%s)", (7,),
                          prepare=True, binary=True).fetchall() == [
        (7,), (14,), (-3,), (-4,), (-6,), (8,), (-5,),
    ]
    assert cursor.execute("SELECT id FROM p12_return_changes").fetchall() == [(7,)]
    cursor.execute("DELETE FROM p12_return_changes")
    cursor.execute("""
        CREATE FUNCTION p12_dml_without_rows() RETURNS SETOF integer
        LANGUAGE plpgsql AS $$BEGIN
          RETURN QUERY INSERT INTO p12_return_changes VALUES (8);
        END$$
    """)
    try:
        with cursor.connection.transaction():
            cursor.execute("SELECT * FROM p12_dml_without_rows()")
    except psycopg.errors.SyntaxError as error:
        assert error.diag.message_primary == "INSERT query does not return tuples"
    else:
        raise AssertionError("RETURN QUERY must reject DML without RETURNING")
    assert cursor.execute("SELECT id FROM p12_return_changes").fetchall() == []
    cursor.execute("CREATE TABLE p12_return_shape_probe(divisor integer)")
    cursor.execute("INSERT INTO p12_return_shape_probe VALUES (0)")
    cursor.execute("""
        CREATE FUNCTION p12_dml_wrong_shape() RETURNS SETOF bigint
        LANGUAGE plpgsql AS $$BEGIN
          RETURN QUERY INSERT INTO p12_return_changes
            SELECT 1 / divisor FROM p12_return_shape_probe RETURNING id;
        END$$
    """)
    try:
        with cursor.connection.transaction():
            cursor.execute("SELECT * FROM p12_dml_wrong_shape()")
    except psycopg.errors.DatatypeMismatch:
        pass
    else:
        raise AssertionError("RETURN QUERY must validate RETURNING before executing DML")
    assert cursor.execute("SELECT id FROM p12_return_changes").fetchall() == []


def verify_plpgsql_return_query_merge(cursor):
    cursor.execute("CREATE TABLE p12_merge_target(id integer PRIMARY KEY, label text)")
    merge = """
        MERGE INTO p12_merge_target AS t
        USING (VALUES (1, 'ONE'), (2, NULL), (4, 'four'), (5, NULL)) AS source(id, label)
        ON t.id = source.id
        WHEN MATCHED AND source.label IS NULL THEN DELETE
        WHEN MATCHED THEN UPDATE SET label = source.label
        WHEN NOT MATCHED BY TARGET AND source.label IS NOT NULL THEN
          INSERT (id, label) VALUES (source.id, source.label)
        WHEN NOT MATCHED BY SOURCE THEN DELETE
        RETURNING WITH (OLD AS before, NEW AS after)
          merge_action(), (SELECT merge_action()), before.id, after.id, source.id
    """
    expected = [
        ("DELETE", "DELETE", 2, None, 2),
        ("DELETE", "DELETE", 3, None, None),
        ("INSERT", "INSERT", None, 4, 4),
        ("UPDATE", "UPDATE", 1, 1, 1),
    ]
    for mode, body in (("static", merge), ("dynamic", f"EXECUTE $q${merge}$q$")):
        cursor.execute("DELETE FROM p12_merge_target")
        cursor.execute("INSERT INTO p12_merge_target VALUES (1,'one'),(2,'two'),(3,'three')")
        cursor.execute(f"""
            CREATE FUNCTION p12_merge_{mode}() RETURNS TABLE(
              action text, nested_action text, before_id integer, after_id integer, source_id integer
            ) LANGUAGE plpgsql AS $body$
            BEGIN
              RETURN QUERY {body};
              IF NOT FOUND THEN RAISE EXCEPTION 'expected MERGE result rows'; END IF;
            END $body$
        """)
        rows = cursor.execute(f"SELECT * FROM p12_merge_{mode}()", prepare=True, binary=True).fetchall()
        assert sorted(rows) == expected
        assert cursor.execute("SELECT * FROM p12_merge_target ORDER BY id").fetchall() == [
            (1, "ONE"), (4, "four"),
        ]
    try:
        with cursor.connection.transaction():
            cursor.execute("""
                MERGE INTO p12_merge_target AS t USING (VALUES (1), (1)) AS s(id)
                ON t.id = s.id WHEN MATCHED THEN DELETE
            """, prepare=True)
    except psycopg.errors.CardinalityViolation:
        pass
    else:
        raise AssertionError("MERGE accepted a duplicate target mutation")
    assert cursor.execute("SELECT * FROM p12_merge_target ORDER BY id").fetchall() == [
        (1, "ONE"), (4, "four"),
    ]


def verify_merge_whole_rows(cursor):
    cursor.execute("CREATE TABLE p12_merge_row(id integer PRIMARY KEY, label text)")
    relation, row_type = cursor.execute("""
        SELECT oid, reltype FROM pg_class WHERE relname = 'p12_merge_row'
    """).fetchone()
    assert row_type != 2249
    assert cursor.execute("""
        SELECT 'public.p12_merge_row'::regtype::oid,
               pg_type_is_visible('p12_merge_row'::regtype)
    """).fetchone() == (row_type, True)
    merge = """
        MERGE INTO p12_merge_row t USING (VALUES (1, 'ONE'), (4, 'four')) s(id, label)
        ON t.id = s.id
        WHEN MATCHED THEN UPDATE SET label = s.label
        WHEN NOT MATCHED BY TARGET THEN INSERT VALUES(s.id, s.label)
        WHEN NOT MATCHED BY SOURCE THEN DELETE
        RETURNING merge_action(), old, new, t, s, pg_typeof(old)::text, pg_typeof(new)::text,
                  (SELECT old), pg_typeof((SELECT new))::text,
                  (SELECT item FROM LATERAL (SELECT old AS item) q)
    """
    type_name = b"p12_merge_row"

    def binary_record(id_, label):
        length = len(label) if label is not None else -1
        return struct.pack("!iiiiii", 2, 23, 4, id_, 25, length) + (label or b"")

    def text_record(id_, label):
        return b"(" + str(id_).encode("ascii") + b"," + (label or b"") + b")"

    for binary, record in ((False, text_record), (True, binary_record)):
        cursor.execute("DELETE FROM p12_merge_row")
        cursor.execute("INSERT INTO p12_merge_row VALUES (1,'one'),(3,NULL)")
        result = cursor.execute(merge, prepare=True, binary=binary).pgresult
        assert [result.ftype(i) for i in range(10)] == [
            25, row_type, row_type, row_type, 2249, 25, 25, row_type, 25, row_type,
        ]
        assert [result.ftable(i) for i in range(10)] == [0, relation, relation, relation, 0, 0, 0, 0, 0, 0]
        assert all(result.ftablecol(i) == 0 for i in range(10))
        rows = [tuple(result.get_value(r, i) for i in range(10)) for r in range(result.ntuples)]
        assert sorted(rows) == [
            (b"DELETE", record(3, None), None, record(3, None), None, type_name, type_name,
             record(3, None), type_name, record(3, None)),
            (b"INSERT", None, record(4, b"four"), record(4, b"four"), record(4, b"four"), type_name, type_name,
             None, type_name, None),
            (b"UPDATE", record(1, b"one"), record(1, b"ONE"), record(1, b"ONE"), record(1, b"ONE"),
             type_name, type_name, record(1, b"one"), type_name, record(1, b"one")),
        ]


def verify_plpgsql_return_next(cursor):
    cursor.execute("""
        CREATE FUNCTION p12_return_next_scalar() RETURNS SETOF bigint
        LANGUAGE plpgsql AS $$BEGIN
          RETURN NEXT 4::integer;
          RETURN NEXT NULL;
          IF NOT FOUND THEN RETURN NEXT 5; END IF;
          RETURN QUERY SELECT 6::bigint;
          RETURN NEXT 7;
          IF FOUND THEN RETURN NEXT 8; END IF;
          BEGIN
            RETURN NEXT 9;
            RAISE EXCEPTION 'keep the row';
          EXCEPTION WHEN raise_exception THEN
            RETURN NEXT 10;
          END;
        END$$
    """)
    assert cursor.execute("SELECT * FROM p12_return_next_scalar()",
                          prepare=True, binary=True).fetchall() == [
        (4,), (None,), (5,), (6,), (7,), (8,), (9,), (10,),
    ]
    cursor.execute("""
        CREATE FUNCTION p12_return_next_table() RETURNS TABLE(n integer, label text)
        LANGUAGE plpgsql AS $$BEGIN
          $1 := 2;
          label := 'before';
          DECLARE n integer := 99;
          BEGIN RETURN NEXT; END;
          n := 3;
          $2 := NULL;
          RETURN NEXT;
        END$$
    """)
    assert cursor.execute("SELECT * FROM p12_return_next_table()",
                          prepare=True, binary=True).fetchall() == [(2, "before"), (3, None)]
    cursor.execute("""
        CREATE FUNCTION p12_return_next_single() RETURNS TABLE(n integer)
        LANGUAGE plpgsql AS $$BEGIN n := 11; RETURN NEXT; END$$
    """)
    assert cursor.execute("SELECT * FROM p12_return_next_single()",
                          prepare=True, binary=True).fetchall() == [(11,)]
    for result, body, state, message in (
        ("SETOF integer", "RETURN NEXT;", "42601", 'missing expression at or near ";"'),
        ("integer", "RETURN NEXT 1; RETURN 2;", "42804",
         "cannot use RETURN NEXT in a non-SETOF function"),
        ("TABLE(n integer)", "RETURN NEXT 1;", "42804",
         "RETURN NEXT cannot have a parameter in function with OUT parameters"),
    ):
        try:
            with cursor.connection.transaction():
                cursor.execute(f"CREATE FUNCTION p12_invalid_return_next() RETURNS {result} "
                               f"LANGUAGE plpgsql AS $$BEGIN {body} END$$")
        except psycopg.Error as error:
            assert (error.sqlstate, error.diag.message_primary) == (state, message)
        else:
            raise AssertionError((result, body))
    try:
        with cursor.connection.transaction():
            cursor.execute("""
                CREATE FUNCTION p12_return_next_alias_conflict("$2" integer)
                RETURNS TABLE(n integer)
                LANGUAGE plpgsql AS $$BEGIN RETURN NEXT; END$$
            """)
    except psycopg.errors.InvalidFunctionDefinition as error:
        assert error.diag.message_primary == 'parameter name "$2" used more than once'
    else:
        raise AssertionError("an output ordinal must not shadow a named input")


def verify_plpgsql_record_shape(cursor):
    cursor.execute("""
        CREATE FUNCTION p12_record_query(wide boolean) RETURNS SETOF record
        LANGUAGE plpgsql AS $$BEGIN
          IF wide THEN RETURN QUERY SELECT 2::bigint, 'wide'::text;
          ELSE RETURN QUERY SELECT 1::integer, 'narrow'::text; END IF;
        END$$
    """)
    for wide, typ, expected, oid in (
        (False, "integer", (1, "narrow"), 23),
        (True, "bigint", (2, "wide"), 20),
    ):
        query = f"SELECT * FROM p12_record_query(%s) AS (n {typ}, label text)"
        assert cursor.execute(query, (wide,), prepare=True, binary=True).fetchall() == [expected]
        assert [(column.name, column.type_code) for column in cursor.description] == [
            ("n", oid), ("label", 25),
        ]
    for query, state, message in (
        ("SELECT * FROM p12_record_query(true) AS r(n integer, label text)", "42804",
         "structure of query does not match function result type"),
        ("SELECT * FROM p12_record_query(true)", "42601",
         'a column definition list is required for functions returning "record"'),
        ("SELECT p12_record_query(true)", "0A000",
         "materialize mode required, but it is not allowed in this context"),
        ("SELECT * FROM p12_return_next_single() AS r(n integer)", "42601",
         'a column definition list is only allowed for functions returning "record"'),
        ("SELECT * FROM p12_return_next_table() AS r(n integer, label text)", "42601",
         "a column definition list is redundant for a function with OUT parameters"),
    ):
        try:
            with cursor.connection.transaction():
                cursor.execute(query)
        except psycopg.Error as error:
            assert (error.sqlstate, error.diag.message_primary) == (state, message)
        else:
            raise AssertionError(query)
    cursor.execute("""
        CREATE FUNCTION p12_record_next(many boolean DEFAULT false) RETURNS SETOF record
        LANGUAGE plpgsql AS $$BEGIN
          RETURN NEXT ROW(4::integer, 'bare'::varchar(4));
          RETURN NEXT NULL;
          IF many THEN
            RETURN QUERY SELECT i, 'tail'::varchar(4) FROM generate_series(5, 2052) AS g(i);
          END IF;
        END$$
    """)
    assert cursor.execute(
        "SELECT * FROM p12_record_next() AS r(n integer, label varchar(4))",
        prepare=True, binary=True,
    ).fetchall() == [(4, "bare"), (None, None)]
    assert cursor.execute(
        "SELECT * FROM p12_record_next(true) AS r(n integer, label varchar(4))",
        prepare=True, binary=True,
    ).fetchall() == [(4, "bare"), (None, None)] + [(i, "tail") for i in range(5, 2053)]
    with_mod = "SELECT * FROM p12_record_next() AS r(n integer, label varchar(5))"
    try:
        with cursor.connection.transaction():
            cursor.execute(with_mod)
    except psycopg.errors.DatatypeMismatch as error:
        assert error.diag.message_primary == "returned record type does not match expected record type"
    else:
        raise AssertionError(with_mod)
    cursor.execute("""
        CREATE VIEW p12_caller_shape_view AS
        SELECT * FROM p12_record_next() AS r(n integer, label varchar(4))
    """)
    definition, = cursor.execute(
        "SELECT pg_get_viewdef('p12_caller_shape_view'::regclass, true)"
    ).fetchone()
    cursor.execute("CREATE VIEW p12_caller_shape_copy AS " + definition)
    assert cursor.execute("SELECT * FROM p12_caller_shape_copy").fetchall() == [
        (4, "bare"), (None, None),
    ]
    cursor.execute("CREATE TABLE p12_record_source(v varchar(5))")
    cursor.execute("INSERT INTO p12_record_source VALUES ('row')")
    cursor.execute("""
        CREATE FUNCTION p12_record_whole_row() RETURNS SETOF record
        LANGUAGE plpgsql AS $$BEGIN
          RETURN NEXT (SELECT p12_record_source FROM p12_record_source);
        END$$
    """)
    assert cursor.execute(
        "SELECT * FROM p12_record_whole_row() AS r(v varchar(5))",
        prepare=True, binary=True,
    ).fetchall() == [("row",)]


def verify_sql_record_shape(cursor):
    cursor.execute("""
        CREATE FUNCTION p12_sql_record(x integer) RETURNS SETOF record
        LANGUAGE sql AS $$SELECT x, 'input'::text$$
    """)
    assert cursor.execute(
        "SELECT * FROM p12_sql_record(%s) AS r(n bigint, label varchar(7))",
        (1,), prepare=True, binary=True,
    ).fetchall() == [(1, "input")]
    assert [column.type_code for column in cursor.description] == [20, 1043]
    assert cursor.execute("SELECT p12_sql_record(2)").fetchall() == [(("2", "input"),)]
    cursor.execute("""
        CREATE FUNCTION p12_sql_record_packed() RETURNS SETOF record
        LANGUAGE sql AS $$SELECT ROW(3, 'packed'::text)$$
    """)
    assert cursor.execute(
        "SELECT * FROM p12_sql_record_packed() AS r(n integer, label text)",
        prepare=True, binary=True,
    ).fetchall() == [(3, "packed")]
    cursor.execute("CREATE TABLE p12_sql_record_changes(n integer)")
    cursor.execute("""
        CREATE FUNCTION p12_sql_record_write(x integer) RETURNS SETOF record
        LANGUAGE sql AS $$INSERT INTO p12_sql_record_changes VALUES (x) RETURNING n$$
    """)
    assert cursor.execute(
        "SELECT * FROM p12_sql_record_write(%s) AS r(n bigint)",
        (4,), prepare=True, binary=True,
    ).fetchall() == [(4,)]
    for query, state, message, detail in (
        ("SELECT * FROM p12_sql_record(1) AS r(n bigint, label varchar(3))", "22001",
         "value too long for type character varying(3)", None),
        ("SELECT * FROM p12_sql_record(1) AS r(n integer)", "42P13",
         "return type mismatch in function declared to return record",
         "Final statement returns too many columns."),
        ("SELECT * FROM p12_sql_record(1) AS r(n boolean, label text)", "42P13",
         "return type mismatch in function declared to return record",
         "Final statement returns integer instead of boolean at column 1."),
        ("SELECT * FROM p12_sql_record_packed() AS r(n bigint, label text)", "42804",
         "function return row and query-specified return row do not match",
         "Returned type integer at ordinal position 1, but query expects bigint."),
    ):
        try:
            with cursor.connection.transaction():
                cursor.execute(query)
        except psycopg.Error as error:
            assert (error.sqlstate, error.diag.message_primary, error.diag.message_detail) == (
                state, message, detail,
            )
        else:
            raise AssertionError(query)


def verify_scalar_record_shape(cursor):
    cursor.execute("""
        CREATE FUNCTION p12_scalar_sql_record(x integer) RETURNS record LANGUAGE sql AS $$
          SELECT v.i, 'input'::text FROM (VALUES (x), (x + 1)) v(i)
          WHERE x IS NOT NULL ORDER BY v.i
        $$
    """)
    assert cursor.execute(
        "SELECT * FROM p12_scalar_sql_record(%s) AS r(n bigint, label varchar(7))",
        (4,), prepare=True, binary=True,
    ).fetchall() == [(4, "input")]
    assert cursor.execute(
        "SELECT * FROM p12_scalar_sql_record(%s) AS r(n bigint, label varchar(7))",
        (None,), prepare=True, binary=True,
    ).fetchall() == [(None, None)]
    assert cursor.execute("SELECT p12_scalar_sql_record(5)").fetchall() == [(("5", "input"),)]
    cursor.execute("""
        CREATE FUNCTION p12_scalar_pl_record(x integer) RETURNS record LANGUAGE plpgsql AS $$
        BEGIN
          IF x IS NULL THEN RETURN NULL; END IF;
          RETURN ROW(x, 'text'::text);
        END$$
    """)
    query = "SELECT * FROM p12_scalar_pl_record(%s) AS r(n integer, label text)"
    assert cursor.execute(query, (1,), prepare=True, binary=True).fetchall() == [(1, "text")]
    assert cursor.execute(query, (None,), prepare=True, binary=True).fetchall() == [(None, None)]
    try:
        with cursor.connection.transaction():
            cursor.execute("SELECT * FROM p12_scalar_pl_record(1) AS r(n bigint, label text)")
    except psycopg.errors.DatatypeMismatch as error:
        assert error.diag.message_primary == "returned record type does not match expected record type"
        assert error.diag.message_detail == (
            'Returned type integer does not match expected type bigint in column "n" (position 1).'
        )
    else:
        raise AssertionError("a scalar PL/pgSQL record must match the caller's column types")
    cursor.execute("""
        CREATE VIEW p12_scalar_record_view AS
        SELECT * FROM p12_scalar_sql_record(6) AS r(n bigint, label varchar(7))
    """)
    definition, = cursor.execute(
        "SELECT pg_get_viewdef('p12_scalar_record_view'::regclass, true)"
    ).fetchone()
    cursor.execute("CREATE VIEW p12_scalar_record_copy AS " + definition)
    assert cursor.execute("SELECT * FROM p12_scalar_record_copy").fetchall() == [(6, "input")]
    cursor.execute("CREATE TABLE p12_scalar_record_changes(n integer)")
    cursor.execute("""
        CREATE FUNCTION p12_scalar_record_write() RETURNS record LANGUAGE sql AS $$
          INSERT INTO p12_scalar_record_changes VALUES (7), (8) RETURNING n
        $$
    """)
    assert cursor.execute(
        "SELECT * FROM p12_scalar_record_write() AS r(n bigint)", prepare=True, binary=True,
    ).fetchall() == [(7,)]
    assert cursor.execute("SELECT n FROM p12_scalar_record_changes ORDER BY n").fetchall() == [(7,), (8,)]
    cursor.execute("""
        CREATE FUNCTION p12_scalar_record_catalog() RETURNS record
        LANGUAGE sql AS $$SELECT ROW('pg_class'::regclass)$$
    """)
    assert cursor.execute(
        "SELECT * FROM p12_scalar_record_catalog() AS r(catalog_oid oid)",
        prepare=True, binary=True,
    ).fetchall() == [(1259,)]


def routine_collation(cursor, setup):
    cursor.execute("""
        CREATE FUNCTION p13_sql_collation(input text) RETURNS text
        LANGUAGE sql STABLE AS 'SELECT COLLATION FOR (input)'
    """)
    cursor.execute("""
        CREATE FUNCTION p13_plpgsql_collation(input text) RETURNS text
        LANGUAGE plpgsql AS $$
        DECLARE fixed text COLLATE "default" := input;
        BEGIN
            RETURN COLLATION FOR ($1) || ':' || COLLATION FOR (fixed);
        END;
        $$
    """)
    cursor.execute("""
        CREATE FUNCTION p13_set_collation(input text) RETURNS SETOF text
        LANGUAGE sql STABLE AS 'SELECT COLLATION FOR ($1) FROM generate_series(1, 2)'
    """)
    for collation, value in (("default", "x"), ("C", None), ("default", "y"), ("C", "z")):
        query = f'''
            SELECT p13_sql_collation(%s::text COLLATE "{collation}"),
                   p13_plpgsql_collation(%s::text COLLATE "{collation}")
        '''
        expected = f'"{collation}"'
        assert cursor.execute(query, (value, value), prepare=True).fetchone() == (
            expected, f'{expected}:"default"'
        )
    assert cursor.execute("""
        SELECT v, COLLATION FOR (v)
        FROM p13_set_collation(%s::name) AS s(v)
    """, ("x",), prepare=True).fetchall() == [('"C"', '"C"')] * 2
    title = 'SELECT initcap(%s COLLATE "C"), initcap(NULL::text)'
    assert cursor.execute(title, ("hELLO_éWORLD 2FAST",), prepare=True, binary=True).fetchone() == (
        "Hello_éWorld 2fast", None,
    )
    uppercase = 'SELECT upper(%s COLLATE "POSIX"), upper(NULL::text)'
    assert cursor.execute(uppercase, ("hELLO_éWORLD 2fast",), prepare=True, binary=True).fetchone() == (
        "HELLO_éWORLD 2FAST", None,
    )
    assert cursor.execute("""
        SELECT oid, prosrc, proisstrict FROM pg_proc
        WHERE oid = 872::oid
    """).fetchone() == (872, "initcap", True)
    assert cursor.execute("""
        SELECT oid, prosrc, proisstrict FROM pg_proc
        WHERE oid = 871::oid
    """).fetchone() == (871, "upper", True)
    cursor.execute("CREATE FUNCTION public.initcap(text) RETURNS text LANGUAGE sql AS $$ SELECT 'shadow' $$")
    cursor.execute("SET LOCAL search_path = public, pg_catalog")
    assert cursor.execute("SELECT initcap('abc'), pg_catalog.initcap('abc')").fetchone() == ("shadow", "Abc")


def view_collation(cursor, setup):
    cursor.execute("""
        CREATE VIEW p13_view_collation AS
        SELECT 'left'::text COLLATE pg_catalog."C" AS a, 'right'::text AS b
    """)
    cursor.execute("""
        CREATE OR REPLACE VIEW p13_view_collation AS
        SELECT 'new left'::text COLLATE "C" AS a, 'new right'::text AS b
    """)
    cursor.execute("CREATE VIEW p13_nested_collation AS SELECT a, b FROM p13_view_collation")
    cursor.connection.commit()
    try:
        try:
            cursor.execute("""
                CREATE OR REPLACE VIEW p13_view_collation AS
                SELECT 'changed'::text AS a, 'new right'::text AS b
            """)
        except psycopg.errors.InvalidTableDefinition as error:
            assert error.diag.message_primary == (
                'cannot change collation of view column "a" from "C" to "default"'
            )
        else:
            raise AssertionError("replacement changed the view column's collation")
        cursor.connection.rollback()
        assert cursor.execute("""
            SELECT a, COLLATION FOR (a), COLLATION FOR (b)
            FROM p13_nested_collation
        """).fetchone() == ("new left", '"C"', '"default"')
        assert cursor.execute("""
            SELECT attname, attcollation FROM pg_catalog.pg_attribute
            WHERE attrelid = 'p13_view_collation'::regclass ORDER BY attnum
        """).fetchall() == [("a", 950), ("b", 100)]
    finally:
        cursor.connection.rollback()
        cursor.execute("DROP VIEW p13_nested_collation")
        cursor.execute("DROP VIEW p13_view_collation")
        cursor.connection.commit()


def tablespace_size(cursor, setup):
    cursor.connection.autocommit = True
    locations = cursor.execute(
        "SELECT pg_tablespace_location(0), pg_tablespace_location(1663), "
        "pg_tablespace_location(1664), pg_tablespace_location(NULL)"
    ).fetchone()
    assert locations == ("", "", "", None), locations
    query = "SELECT pg_tablespace_size('pg_default'), pg_tablespace_size(1663::oid)"
    before, by_oid = cursor.execute(query).fetchone()
    assert before == by_oid and before >= 0
    global_size = cursor.execute("SELECT pg_tablespace_size('pg_global')").fetchone()[0]
    assert global_size > 0
    cursor.execute("CREATE TABLE p13_tablespace_size (id integer PRIMARY KEY)")
    try:
        cursor.execute("INSERT INTO p13_tablespace_size SELECT generate_series(1, 1000)")
        after, by_oid = cursor.execute(query).fetchone()
        assert after == by_oid and after > before
    finally:
        cursor.execute("DROP TABLE p13_tablespace_size")
    for sql, error in (
        ("SELECT pg_tablespace_location(1::oid)", psycopg.errors.UndefinedFile),
        ("SELECT pg_tablespace_size(0::oid)", psycopg.errors.UndefinedObject),
        ("SELECT pg_tablespace_size('p13_missing_tablespace')", psycopg.errors.UndefinedObject),
    ):
        try:
            cursor.execute(sql)
        except error:
            pass
        else:
            raise AssertionError(f"unexpected success for {sql}")


def table_size(cursor, setup):
    cursor.connection.autocommit = True
    cursor.execute("CREATE TABLE p13_table_size (i integer, payload text)")
    try:
        cursor.execute("ALTER TABLE p13_table_size ALTER COLUMN payload SET STORAGE EXTERNAL")
        query = "SELECT pg_catalog.pg_table_size('p13_table_size'::regclass)"
        totals = """
          SELECT pg_catalog.pg_indexes_size('p13_table_size'::regclass),
                 pg_catalog.pg_total_relation_size('p13_table_size'::regclass)
        """
        before = cursor.execute(query).fetchone()[0]
        cursor.execute("INSERT INTO p13_table_size VALUES (1, %s)", ("PgLisp!" * 3500,))
        after = cursor.execute(query).fetchone()[0]
        toast, toast_indexes = cursor.execute(
            "SELECT pg_catalog.pg_table_size(reltoastrelid), pg_catalog.pg_indexes_size(reltoastrelid) "
            "FROM pg_catalog.pg_class "
            "WHERE oid = 'p13_table_size'::regclass"
        ).fetchone()
        assert after > before and after > toast > 8192 and toast_indexes > 0
        assert cursor.execute(
            "SELECT d.deptype, d.objsubid, d.refobjsubid FROM pg_catalog.pg_depend d "
            "JOIN pg_catalog.pg_class c ON c.reltoastrelid = d.objid "
            "WHERE d.classid = 1259::oid AND d.refclassid = 1259::oid "
            "AND d.refobjid = c.oid AND c.oid = 'p13_table_size'::regclass"
        ).fetchall() == [("i", 0, 0)]
        main, explicit_main, fsm, init = cursor.execute(
            "SELECT pg_catalog.pg_relation_size('p13_table_size'::regclass), "
            "pg_catalog.pg_relation_size('p13_table_size'::regclass, 'main'), "
            "pg_catalog.pg_relation_size('p13_table_size'::regclass, 'fsm'), "
            "pg_catalog.pg_relation_size('p13_table_size'::regclass, 'init')"
        ).fetchone()
        assert 0 < main == explicit_main < after and fsm >= 0 and init == 0
        cursor.execute("VACUUM p13_table_size")
        vm = cursor.execute(
            "SELECT pg_catalog.pg_relation_size('p13_table_size'::regclass, 'vm')"
        ).fetchone()[0]
        assert vm > 0
        after = cursor.execute(query).fetchone()[0]
        assert after >= main + vm + toast + toast_indexes
        assert cursor.execute(totals).fetchone() == (0, after)
        cursor.execute("CREATE INDEX p13_table_size_idx ON p13_table_size (i)")
        assert cursor.execute(query).fetchone() == (after,)
        index = cursor.execute(
            "SELECT pg_catalog.pg_table_size('p13_table_size_idx'::regclass)"
        ).fetchone()[0]
        assert index > 0
        assert cursor.execute(totals).fetchone() == (index, after + index)
        assert cursor.execute(
            "SELECT pg_catalog.pg_table_size(0::oid), pg_catalog.pg_indexes_size(0::oid), "
            "pg_catalog.pg_total_relation_size(0::oid), pg_catalog.pg_relation_size(0::oid, 'bogus')"
        ).fetchone() == (None, None, None, None)
        try:
            cursor.execute("SELECT pg_catalog.pg_relation_size('p13_table_size'::regclass, 'bogus')")
        except psycopg.errors.InvalidParameterValue as error:
            assert error.diag.message_primary == "invalid fork name"
            assert error.diag.message_hint == 'Valid fork names are "main", "fsm", "vm", and "init".'
        else:
            raise AssertionError("pg_relation_size accepted an invalid fork")
    finally:
        cursor.execute("DROP TABLE p13_table_size")


def relation_filenodes(cursor, setup):
    cursor.connection.autocommit = True
    cursor.execute("CREATE TABLE p13_filenode (id integer PRIMARY KEY, payload text)")
    cursor.execute("INSERT INTO p13_filenode VALUES (1, 'before truncate')")
    cursor.execute("CREATE TABLE p13_filenode_aux (id integer PRIMARY KEY)")
    cursor.execute("INSERT INTO p13_filenode_aux VALUES (1), (2)")
    cursor.execute("CREATE VIEW p13_filenode_view AS SELECT id FROM p13_filenode")
    try:
        query = """
          SELECT c.oid, c.relfilenode, pg_catalog.pg_relation_filenode(c.oid),
                 pg_catalog.pg_relation_filenode(c.reltoastrelid),
                 pg_catalog.pg_relation_filepath(c.oid)
          FROM pg_catalog.pg_class c WHERE c.oid = 'p13_filenode'::regclass
        """
        oid, node, by_function, toast, path = cursor.execute(query).fetchone()
        assert node > 0 and node == by_function and toast > 0
        assert Path(path).parts[0] == "base" and Path(path).name == str(node)
        reverse = "SELECT pg_catalog.pg_filenode_relation(%s::oid, %s::oid)::oid"
        assert cursor.execute(reverse, (0, node)).fetchone() == (oid,)
        assert cursor.execute(reverse, (1663, node)).fetchone() == (oid,)
        assert cursor.execute(reverse, (1664, node)).fetchone() == (None,)
        assert cursor.execute(reverse, (0, 0)).fetchone() == (None,)
        toast_oid = cursor.execute(
            "SELECT reltoastrelid FROM pg_catalog.pg_class WHERE oid = 'p13_filenode'::regclass"
        ).fetchone()[0]
        assert cursor.execute(reverse, (0, toast)).fetchone() == (toast_oid,)
        name, event, enabled, instead, definition, pretty = cursor.execute(
            "SELECT rulename, ev_type, ev_enabled, is_instead, "
            "pg_catalog.pg_get_ruledef(oid), pg_catalog.pg_get_ruledef(oid, true) "
            "FROM pg_catalog.pg_rewrite WHERE ev_class = 'p13_filenode_view'::regclass"
        ).fetchone()
        assert (name, event, enabled, instead) == ("_RETURN", "1", "O", True)
        assert all(
            "CREATE RULE" in rule and "DO INSTEAD" in rule and "SELECT" in rule
            for rule in (definition, pretty)
        )
        assert cursor.execute("SELECT pg_catalog.pg_get_ruledef(0::oid)").fetchone() == (None,)
        for name in ("p13_filenode_pkey", "p13_filenode_view"):
            relation_oid, node_from_catalog, node_from_function, relation_path = cursor.execute(
                "SELECT oid, relfilenode, pg_catalog.pg_relation_filenode(oid), "
                "pg_catalog.pg_relation_filepath(oid) "
                "FROM pg_catalog.pg_class WHERE oid = %s::regclass", (name,)
            ).fetchone()
            if name.endswith("_view"):
                assert node_from_catalog == 0 and node_from_function is None and relation_path is None
            else:
                assert node_from_catalog > 0 and node_from_catalog == node_from_function
                assert Path(relation_path).parts[0] == "base"
                assert Path(relation_path).name == str(node_from_catalog)
                assert cursor.execute(reverse, (0, node_from_catalog)).fetchone() == (relation_oid,)
        cursor.execute("BEGIN")
        try:
            cursor.execute("TRUNCATE p13_filenode")
            staged_oid, staged_node, staged_function, _, staged_path = cursor.execute(query).fetchone()
            assert staged_oid == oid and staged_node > 0 and staged_node == staged_function
            assert Path(staged_path).name == str(staged_node)
        finally:
            cursor.execute("ROLLBACK")
        assert cursor.execute(query).fetchone() == (oid, node, by_function, toast, path)
        cursor.execute("SET search_path = pg_catalog")
        try:
            maintenance_state = (
                "SELECT relfilenode, reltuples FROM pg_catalog.pg_class "
                "WHERE oid = 'public.p13_filenode'::regclass"
            )
            before_missing = cursor.execute(maintenance_state).fetchone()
            for command in ("VACUUM (FULL, ANALYZE)", "ANALYZE"):
                try:
                    cursor.execute(f"{command} public.p13_filenode, public.p13_missing_target")
                except psycopg.errors.UndefinedTable:
                    pass
                else:
                    raise AssertionError(f"{command} accepted a missing target")
                assert cursor.execute(maintenance_state).fetchone() == before_missing
            cursor.execute("ANALYZE public.p13_filenode, public.p13_filenode_aux")
            assert cursor.execute(
                "SELECT reltuples FROM pg_catalog.pg_class WHERE oid = 'public.p13_filenode'::regclass"
            ).fetchone() == (1.0,)
            assert cursor.execute(
                "SELECT reltuples FROM pg_catalog.pg_class WHERE oid = 'public.p13_filenode_aux'::regclass"
            ).fetchone() == (2.0,)
            aux_oid, aux_node = cursor.execute(
                "SELECT oid, relfilenode FROM pg_catalog.pg_class WHERE oid = 'public.p13_filenode_aux'::regclass"
            ).fetchone()
            cursor.execute("VACUUM (FULL, FREEZE, ANALYZE) public.p13_filenode, public.p13_filenode_aux")
            assert cursor.execute(
                "SELECT oid, relfilenode <> %s::oid, reltuples FROM pg_catalog.pg_class "
                "WHERE oid = 'public.p13_filenode_aux'::regclass", (aux_node,)
            ).fetchone() == (aux_oid, True, 2.0)
        finally:
            cursor.execute("RESET search_path")
        rewritten_oid, rewritten_node, rewritten_function, _, rewritten_path = cursor.execute(query).fetchone()
        assert rewritten_oid == oid and rewritten_node != node and rewritten_node == rewritten_function
        assert rewritten_path != path and Path(rewritten_path).name == str(rewritten_node)
        assert cursor.execute(reverse, (0, node)).fetchone() == (None,)
        assert cursor.execute(reverse, (0, rewritten_node)).fetchone() == (oid,)
        assert cursor.execute("SELECT pg_catalog.pg_relation_filenode(0::oid)").fetchone() == (None,)
        assert cursor.execute("SELECT pg_catalog.pg_relation_filepath(0::oid)").fetchone() == (None,)
    finally:
        cursor.execute("DROP VIEW p13_filenode_view")
        cursor.execute("DROP TABLE p13_filenode")
        cursor.execute("DROP TABLE p13_filenode_aux")


def index_predicate_catalog(cursor, setup):
    cursor.execute("CREATE TABLE p13_index_predicate (id integer PRIMARY KEY, old_value integer)")
    cursor.execute("CREATE INDEX p13_partial_key ON p13_index_predicate (id) WHERE id > 0")
    cursor.execute(
        "SELECT pg_get_indexdef(oid), pg_get_indexdef(oid, 0, true) "
        "FROM pg_class WHERE relname = 'p13_partial_key'"
    )
    assert cursor.fetchone() == (
        "CREATE INDEX p13_partial_key ON public.p13_index_predicate USING btree (id) WHERE (id > 0)",
        "CREATE INDEX p13_partial_key ON p13_index_predicate USING btree (id) WHERE id > 0",
    )
    cursor.execute(
        "CREATE UNIQUE INDEX p13_predicate_partial ON p13_index_predicate (id, (old_value + 1)) "
        "NULLS NOT DISTINCT WHERE old_value > 0"
    )
    query = """
      SELECT i.indnatts, i.indnkeyatts, i.indkey::text,
             i.indimmediate, i.indnullsnotdistinct, i.indpred IS NULL,
             pg_catalog.pg_get_expr(i.indpred, i.indrelid, true),
             pg_catalog.pg_get_expr(i.indpred, i.indrelid)
      FROM pg_catalog.pg_index i
      WHERE i.indexrelid = %s::regclass
    """
    assert cursor.execute(query, ("p13_index_predicate_pkey",)).fetchone() == (
        1, 1, "1", True, False, True, None, None,
    )
    partial = ("p13_predicate_partial",)
    cursor.execute("SELECT pg_get_indexdef(%s::regclass, 2, true)", partial)
    assert cursor.fetchone() == ("(old_value + 1)",)
    index_metadata = cursor.execute(query, partial).fetchone()
    assert index_metadata == (2, 2, "1 0", True, True, False, "old_value > 0", "(old_value > 0)")
    cursor.connection.commit()
    try:
        cursor.execute("ALTER TABLE p13_index_predicate RENAME COLUMN old_value TO new_value")
        assert cursor.execute(query, partial).fetchone()[-2:] == ("new_value > 0", "(new_value > 0)")
        cursor.connection.rollback()
        assert cursor.execute(query, partial).fetchone() == index_metadata
    finally:
        cursor.connection.rollback()
        cursor.execute("DROP TABLE p13_index_predicate")
        cursor.connection.commit()


def sequence_catalog(cursor, setup):
    cursor.connection.autocommit = True
    cursor.execute("SET search_path = pg_catalog")
    query = """
      SELECT pg_catalog.format_type(seqtypid, NULL), seqstart, seqincrement,
             seqmin, seqmax, seqcache, seqcycle
      FROM pg_catalog.pg_sequence WHERE seqrelid = 'public.p13_sequence_catalog'::regclass
    """
    try:
        cursor.execute(
            "CREATE SEQUENCE public.p13_sequence_catalog INCREMENT BY -3 "
            "MINVALUE -20 MAXVALUE 5 START WITH 2"
        )
        for statement in (
            "CREATE SEQUENCE public.p13_readonly_seq",
            "ALTER SEQUENCE public.p13_sequence_catalog RESTART WITH -8",
            "DROP SEQUENCE public.p13_sequence_catalog",
        ):
            cursor.execute("BEGIN READ ONLY")
            try:
                cursor.execute(statement)
            except psycopg.errors.ReadOnlySqlTransaction:
                pass
            else:
                raise AssertionError(f"read-only transaction accepted {statement}")
            finally:
                cursor.execute("ROLLBACK")
        expected = ("bigint", 2, -3, -20, 5, 1, False)
        assert cursor.execute(query).fetchone() == expected
        assert cursor.execute("SELECT nextval('public.p13_sequence_catalog')").fetchone() == (2,)
        assert cursor.execute("SELECT nextval('public.p13_sequence_catalog')").fetchone() == (-1,)
        cursor.execute("SELECT 'public.p13_sequence_catalog'::regclass::oid")
        previous_oid, = cursor.fetchone()
        cursor.execute("ALTER SEQUENCE public.p13_sequence_catalog RESTART WITH -8")
        assert cursor.execute(
            "SELECT 'public.p13_sequence_catalog'::regclass::oid, nextval('public.p13_sequence_catalog')"
        ).fetchone() == (previous_oid, -8)
        assert cursor.execute(query).fetchone() == expected
        assert cursor.execute(
            "SELECT pg_catalog.quote_ident('ordinary'), pg_catalog.quote_ident('select'), "
            "pg_catalog.quote_ident('a\"b'), pg_catalog.quote_ident(NULL)"
        ).fetchone() == ("ordinary", '"select"', '"a""b"', None)
        cursor.execute("DROP SEQUENCE public.p13_sequence_catalog")
        assert cursor.execute("SELECT to_regclass('public.p13_sequence_catalog')").fetchone() == (None,)
    finally:
        cursor.execute("DROP SEQUENCE IF EXISTS public.p13_sequence_catalog")
        cursor.execute("RESET search_path")


def database_privilege(cursor, setup):
    cursor.execute("""
        SELECT pg_catalog.has_database_privilege(datname, 'CONNECT'),
               pg_catalog.has_database_privilege(oid, 'create with grant option'),
               pg_catalog.has_database_privilege(datname, ' connect , Temporary '),
               pg_catalog.has_database_privilege(0::oid, 'CONNECT')
        FROM pg_catalog.pg_database WHERE datname = 'postgres'
    """)
    assert cursor.fetchone() == (True, True, True, True)
    cursor.execute("""
        SELECT pg_catalog.pg_has_role('pg_read_all_stats', 'USAGE'),
               pg_catalog.pg_has_role(oid, 'SET WITH ADMIN OPTION')
        FROM pg_catalog.pg_roles WHERE rolname = 'pg_read_all_stats'
    """)
    assert cursor.fetchall() == [(True, True)]
    cursor.execute("""
        SELECT oid, pg_catalog.obj_description(oid, 'pg_proc') IS NOT NULL
        FROM pg_catalog.pg_proc
        WHERE oid IN (1993, 2168, 2254, 2255, 2288, 2324, 2709, 2710, 3166)
        ORDER BY oid
    """)
    assert cursor.fetchall() == [(oid, True) for oid in (1993, 2168, 2254, 2255, 2288, 2324, 2709, 2710, 3166)]
    try:
        cursor.execute("SELECT pg_catalog.has_database_privilege('postgres'::text, 'CONNECT, SELECT')")
    except psycopg.errors.InvalidParameterValue:
        pass
    else:
        raise AssertionError("invalid database privilege accepted")


def savepoint_sql_cursor(cursor, setup):
    def expect_error(query, sqlstate):
        try:
            cursor.execute(query)
        except psycopg.Error as error:
            assert error.sqlstate == sqlstate, error
        else:
            raise AssertionError(f"expected {sqlstate} for {query}")

    cursor.execute("DECLARE keep NO SCROLL CURSOR FOR SELECT id FROM generate_series(1,4) AS rows(id)")
    cursor.execute("FETCH 1 FROM keep")
    assert cursor.fetchall() == [(1,)]
    cursor.execute("SAVEPOINT s")
    cursor.execute("DECLARE gone NO SCROLL CURSOR FOR SELECT 1")
    cursor.execute("FETCH 1 FROM keep")
    assert cursor.fetchall() == [(2,)]
    expect_error("SELECT 1/0", "22012")
    cursor.execute("ROLLBACK TO s")
    cursor.execute("FETCH 1 FROM keep")
    assert cursor.fetchall() == [(3,)]
    expect_error("FETCH 1 FROM gone", "34000")
    cursor.execute("ROLLBACK TO s")
    cursor.execute("RELEASE s")

    cursor.execute("DECLARE broken NO SCROLL CURSOR FOR SELECT 1/(id-2) FROM generate_series(1,3) AS rows(id)")
    cursor.execute("FETCH 1 FROM broken")
    assert cursor.fetchall() == [(-1,)]
    cursor.execute("SAVEPOINT s")
    expect_error("FETCH 1 FROM broken", "22012")
    cursor.execute("ROLLBACK TO s")
    expect_error("FETCH 0 FROM broken", "55000")
    cursor.execute("ROLLBACK TO s")
    cursor.execute("CLOSE broken")
    cursor.execute("RELEASE s")
    cursor.execute("FETCH 1 FROM keep")
    assert cursor.fetchall() == [(4,)]
    cursor.execute("DECLARE directional NO SCROLL CURSOR FOR SELECT generate_series(1,5)")
    cursor.execute("FETCH RELATIVE 2 FROM directional")
    assert cursor.fetchall() == [(2,)]
    cursor.execute("FETCH BACKWARD -2 FROM directional")
    assert cursor.fetchall() == [(3,), (4,)]
    cursor.execute("MOVE RELATIVE 0 FROM directional")
    assert cursor.statusmessage == "MOVE 1"
    cursor.execute("FETCH NEXT FROM directional")
    assert cursor.fetchall() == [(5,)]
    for name, hold in (("forward_position", ""), ("held_position", " WITH HOLD")):
        cursor.execute(f"DECLARE {name} NO SCROLL CURSOR{hold} FOR SELECT generate_series(1,5)")
        cursor.execute(f"FETCH ABSOLUTE 0 FROM {name}")
        assert cursor.fetchall() == []
        cursor.execute(f"FETCH ABSOLUTE 2 FROM {name}")
        assert cursor.fetchall() == [(2,)]
        cursor.execute(f"MOVE ABSOLUTE 4 FROM {name}")
        assert cursor.statusmessage == "MOVE 1"
        cursor.execute(f"FETCH ABSOLUTE 5 FROM {name}")
        assert cursor.fetchall() == [(5,)]
        cursor.execute(f"FETCH ABSOLUTE 7 FROM {name}")
        assert cursor.fetchall() == []
        cursor.execute("SAVEPOINT position_error")
        expect_error(f"FETCH ABSOLUTE 6 FROM {name}", "55000")
        cursor.execute("ROLLBACK TO position_error")
        expect_error(f"FETCH NEXT FROM {name}", "55000")
        cursor.execute("ROLLBACK TO position_error")
        cursor.execute("RELEASE position_error")
        cursor.execute(f"CLOSE {name}")
    cursor.execute("DECLARE negative_position NO SCROLL CURSOR FOR "
                   "SELECT 1/(id-3) FROM generate_series(1,3) AS rows(id)")
    cursor.execute("SAVEPOINT position_error")
    expect_error("FETCH ABSOLUTE -1 FROM negative_position", "22012")
    cursor.execute("ROLLBACK TO position_error")
    cursor.execute("RELEASE position_error")
    cursor.execute("CLOSE negative_position")
    cursor.execute("DECLARE backward_failure NO SCROLL CURSOR FOR SELECT generate_series(1,3)")
    cursor.execute("FETCH NEXT FROM backward_failure")
    assert cursor.fetchall() == [(1,)]
    cursor.execute("SAVEPOINT direction_error")
    expect_error("FETCH PRIOR FROM backward_failure", "55000")
    cursor.execute("ROLLBACK TO direction_error")
    expect_error("FETCH NEXT FROM backward_failure", "55000")
    cursor.execute("ROLLBACK TO direction_error")
    cursor.execute("RELEASE direction_error")
    cursor.execute("CLOSE backward_failure")
    cursor.execute("DECLARE scroll_rows SCROLL CURSOR FOR SELECT generate_series(1,5)")
    for clause, expected in (
        ("NEXT", [1]), ("NEXT", [2]), ("PRIOR", [1]), ("0", [1]),
        ("ABSOLUTE -1", [5]), ("BACKWARD 2", [4, 3]), ("RELATIVE 2", [5]),
    ):
        cursor.execute(f"FETCH {clause} FROM scroll_rows")
        assert cursor.fetchall() == [(value,) for value in expected]
    cursor.execute("MOVE ABSOLUTE 0 FROM scroll_rows")
    assert cursor.statusmessage == "MOVE 0"
    cursor.execute("FETCH ALL FROM scroll_rows")
    assert cursor.fetchall() == [(value,) for value in range(1, 6)]
    cursor.execute("FETCH PRIOR FROM scroll_rows")
    assert cursor.fetchall() == [(5,)]


def implicit_scroll_cursor(cursor, setup):
    cursor.execute("CREATE TABLE implicit_cursor_probe (id int)")
    cursor.execute("INSERT INTO implicit_cursor_probe VALUES (1),(2),(3)")
    for query, scrollable in (
        ("SELECT id FROM implicit_cursor_probe", True),
        ("SELECT id FROM generate_series(1,3) AS rows(id)", True),
        ("VALUES (1),(2),(3)", True),
        ("SELECT id FROM implicit_cursor_probe ORDER BY id LIMIT 2", True),
        ("SELECT generate_series(1,3)", False),
        ("SELECT 1", False),
        ("VALUES (1)", False),
        ("SELECT count(*) FROM implicit_cursor_probe", False),
    ):
        try:
            with cursor.connection.transaction():
                cursor.execute(f"DECLARE inferred CURSOR FOR {query}")
                cursor.execute("FETCH 1 FROM inferred")
                row = cursor.fetchone()
                cursor.execute("FETCH 0 FROM inferred")
                assert cursor.fetchone() == row
                cursor.execute("CLOSE inferred")
        except psycopg.errors.ObjectNotInPrerequisiteState as error:
            assert not scrollable and error.sqlstate == "55000", (query, error)
        else:
            assert scrollable, query


def holdable_sql_cursor(cursor, setup):
    cursor.execute("DECLARE held SCROLL CURSOR WITH HOLD FOR SELECT generate_series(1,5)")
    cursor.execute("FETCH 2 FROM held")
    assert cursor.fetchall() == [(1,), (2,)]
    cursor.connection.commit()
    cursor.execute("FETCH PRIOR FROM held")
    assert cursor.fetchall() == [(1,)]
    cursor.execute("FETCH ABSOLUTE -1 FROM held")
    assert cursor.fetchall() == [(5,)]
    cursor.execute("DECLARE discarded NO SCROLL CURSOR WITH HOLD FOR SELECT 1")
    cursor.execute("FETCH BACKWARD 2 FROM held")
    assert cursor.fetchall() == [(4,), (3,)]
    cursor.connection.rollback()
    try:
        cursor.execute("FETCH 1 FROM discarded")
    except psycopg.errors.InvalidCursorName:
        cursor.connection.rollback()
    else:
        raise AssertionError("a holdable cursor survived rollback of its declaring transaction")
    cursor.execute("FETCH NEXT FROM held")
    assert cursor.fetchall() == [(4,)]
    cursor.execute("CLOSE held")

    cursor.execute("DECLARE forward_held NO SCROLL CURSOR WITH HOLD FOR SELECT generate_series(1,6)")
    cursor.execute("FETCH 2 FROM forward_held")
    assert cursor.fetchall() == [(1,), (2,)]
    cursor.connection.commit()
    cursor.execute("MOVE 0 FROM forward_held")
    assert cursor.statusmessage == "MOVE 1"
    cursor.execute("FETCH ABSOLUTE 4 FROM forward_held")
    assert cursor.fetchall() == [(4,)]
    cursor.execute("FETCH ALL FROM forward_held")
    assert cursor.fetchall() == [(5,), (6,)]
    cursor.execute("CLOSE forward_held")

    cursor.execute(
        "DECLARE broken_hold NO SCROLL CURSOR WITH HOLD FOR "
        "SELECT 1/(id-2) FROM generate_series(1,3) AS rows(id)"
    )
    cursor.execute("FETCH 1 FROM broken_hold")
    assert cursor.fetchall() == [(-1,)]
    try:
        cursor.connection.commit()
    except psycopg.errors.DivisionByZero:
        assert cursor.connection.info.transaction_status == psycopg.pq.TransactionStatus.IDLE
    else:
        raise AssertionError("COMMIT published a cursor that failed to materialize")
    cursor.connection.autocommit = True
    cursor.execute("DECLARE auto_hold NO SCROLL CURSOR WITH HOLD FOR SELECT generate_series(1,3)")
    try:
        cursor.execute("FETCH ALL FROM auto_hold")
        assert cursor.fetchall() == [(1,), (2,), (3,)]
    finally:
        cursor.execute("CLOSE auto_hold")


def string_aggregate_overloads(cursor, setup):
    cursor.execute(
        "SELECT pg_catalog.string_agg(v, d) "
        "FROM (VALUES ('é'::name, ':'::text), (NULL, '?'), ('b', NULL), ('c', '/')) s(v, d)"
    )
    assert cursor.fetchone() == ("éb/c",)
    cursor.execute(
        "SELECT string_agg(v, ','), string_agg('', ',') "
        "FROM (VALUES (NULL::text)) s(v)"
    )
    assert cursor.fetchone() == (None, "")
    cursor.execute("SELECT string_agg('x', ',') WHERE false")
    assert cursor.fetchone() == (None,)
    cursor.execute(
        "SELECT (SELECT string_agg(v, outer_row.delimiter) "
        "FROM (VALUES ('a'), ('b')) inner_rows(v)) "
        "FROM (VALUES ('/'), (':')) outer_row(delimiter) ORDER BY 1"
    )
    assert cursor.fetchall() == [("a/b",), ("a:b",)]
    cursor.execute(
        """SELECT string_agg(v, '/'::"char") FROM (VALUES ('a'), ('b')) rows(v)"""
    )
    assert cursor.fetchone() == ("a/b",)
    cursor.execute(
        r"SELECT string_agg(v, d) FROM (VALUES ('\x00'::bytea, '\x2c'::bytea), "
        r"(NULL, '\xff'), ('\x01', '\x3b')) AS values_to_join(v, d)"
    )
    assert cursor.fetchone() == (b"\x00;\x01",)
    cursor.execute(
        r"SELECT string_agg(v, '\x3b'::bytea) OVER "
        r"(ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) "
        r"FROM (VALUES (1, '\x00'::bytea), (2, '\x01')) AS inputs(id,v) ORDER BY id"
    )
    assert cursor.fetchall() == [(b"\x00",), (b"\x00;\x01",)]
    cursor.execute(
        r"SELECT string_agg(v, d) FROM (VALUES ('\x'::bytea, NULL::bytea), "
        r"('\x01', NULL)) AS inputs(v,d)"
    )
    assert cursor.fetchone() == (b"\x01",)
    cursor.execute("SET LOCAL work_mem = '64kB'")
    cursor.execute(
        r"SELECT k, octet_length(string_agg('\x00'::bytea, '\x3b'::bytea)) "
        r"FROM (SELECT id % 2 AS k FROM generate_series(1, 4096) AS inputs(id)) AS rows "
        r"GROUP BY k ORDER BY k"
    )
    assert cursor.fetchall() == [(0, 4095), (1, 4095)]
    cursor.execute(
        "SELECT string_agg(id::text, ',' ORDER BY id DESC) "
        "FROM generate_series(1,4096) AS inputs(id)"
    )
    assert cursor.fetchone() == (",".join(map(str, range(4096, 0, -1))),)
    cursor.execute(
        "SELECT string_agg(id::text, ',' ORDER BY id % 31, id DESC) "
        "FROM generate_series(1,4096) AS inputs(id)"
    )
    interleaved = sorted(range(1, 4097), key=lambda id: (id % 31, -id))
    assert cursor.fetchone() == (",".join(map(str, interleaved)),)
    cursor.execute("CREATE TABLE p13_external_sort (id integer)")
    cursor.execute("INSERT INTO p13_external_sort SELECT generate_series(1,4096)")
    sort_query = "SELECT id FROM p13_external_sort ORDER BY id % 31, id DESC"
    before = cursor.execute("SHOW temp_file_limit").fetchone()
    cursor.execute("SET LOCAL temp_file_limit = 0")
    try:
        with cursor.connection.transaction():
            cursor.execute(sort_query).fetchall()
    except psycopg.errors.ConfigurationLimitExceeded as error:
        assert error.sqlstate == "53400"
    else:
        raise AssertionError("external sort succeeded with temp_file_limit=0")
    finally:
        cursor.execute("RESET temp_file_limit")
    assert cursor.execute("SHOW temp_file_limit").fetchone() == before
    assert cursor.execute(sort_query).fetchall() == [(id,) for id in interleaved]
    cursor.execute(
        r"SELECT string_agg(DISTINCT v, '\x3b'::bytea ORDER BY v) "
        r"FROM (VALUES ('\x01'::bytea), ('\x00'), ('\x01')) AS inputs(v)"
    )
    assert cursor.fetchone() == (b"\x00;\x01",)
    cursor.execute(
        "SELECT string_agg(DISTINCT v,d ORDER BY v DESC) "
        "FROM (VALUES ('a'::name,'/'::text), ('a',':'), ('a',':'), ('b','=')) AS inputs(v,d)"
    )
    assert cursor.fetchone() == ("b/a:a",)
    cursor.execute(
        "SELECT string_agg(v, ',' ORDER BY k), string_agg(v, ',' ORDER BY k USING > NULLS LAST) "
        "FROM (VALUES ('a',2), ('b',1), ('c',NULL)) AS inputs(v,k)"
    )
    assert cursor.fetchone() == ("b,a,c", "a,b,c")
    cursor.execute(
        "SELECT string_agg(v, ',' ORDER BY CASE WHEN v = 'a' THEN 0 ELSE 1 END), "
        "string_agg(v, ',' ORDER BY CASE WHEN v = 'A' THEN 0 ELSE 1 END) "
        "FROM (VALUES ('a'), ('A')) AS inputs(v)"
    )
    assert cursor.fetchone() == ("a,A", "A,a")
    cursor.execute(
        "SELECT (SELECT string_agg(o.v, ',' ORDER BY i.k) FROM (VALUES (1),(2)) AS i(k)) "
        "FROM (VALUES ('x'),('y')) AS o(v) ORDER BY 1"
    )
    assert cursor.fetchall() == [("x,x",), ("y,y",)]
    cursor.execute(
        "SELECT (SELECT string_agg(o.v, ',' ORDER BY o.k)) FROM (VALUES ('x',2),('y',1)) AS o(v,k)"
    )
    assert cursor.fetchone() == ("y,x",)
    cursor.execute("SELECT count(DISTINCT v), sum(DISTINCT v) FROM (VALUES (1),(2),(2),(NULL)) AS inputs(v)")
    assert cursor.fetchone() == (2, 3)
    for arguments in (r"'\x00'::bytea, ';'::text", r"'a'::text, '\x3b'::bytea"):
        try:
            with cursor.connection.transaction():
                cursor.execute(f"SELECT string_agg({arguments})")
        except psycopg.errors.UndefinedFunction as error:
            assert error.sqlstate == "42883"
        else:
            raise AssertionError(f"accepted mixed string_agg arguments {arguments}")
    for query in (
        "SELECT string_agg(DISTINCT 'a', ',') OVER ()",
        "SELECT string_agg('a', ',' ORDER BY 1) OVER ()",
    ):
        try:
            with cursor.connection.transaction():
                cursor.execute(query)
        except psycopg.errors.FeatureNotSupported as error:
            assert error.sqlstate == "0A000"
        else:
            raise AssertionError(f"accepted aggregate decorations on a window call: {query}")
    for query, sqlstate in (
        ("SELECT string_agg(DISTINCT v, ',' ORDER BY k) FROM (VALUES ('a', 1)) AS input(v,k)", "42P10"),
        ("SELECT array_agg(DISTINCT '{}'::json)", "42883"),
        ("SELECT string_agg('a', ',' ORDER BY '{}'::json)", "42883"),
        ("SELECT string_agg('a', ',' ORDER BY 1 USING OPERATOR(pg_catalog.=))", "42809"),
    ):
        try:
            with cursor.connection.transaction():
                cursor.execute(query)
        except psycopg.Error as error:
            assert error.sqlstate == sqlstate, error
        else:
            raise AssertionError(f"accepted invalid aggregate sort: {query}")
    cursor.connection.rollback()
    cursor.connection.autocommit = True
    cursor.execute("CREATE SEQUENCE p13_aggregate_sequence")
    try:
        cursor.execute(
            "SELECT string_agg(nextval('p13_aggregate_sequence')::text, ',' "
            "ORDER BY nextval('p13_aggregate_sequence')::text DESC) FROM generate_series(1,3)"
        )
        assert cursor.fetchone() == ("3,2,1",)
        cursor.execute("SELECT currval('p13_aggregate_sequence')")
        assert cursor.fetchone() == (3,)
    finally:
        cursor.execute("DROP SEQUENCE p13_aggregate_sequence")
    cursor.execute("SELECT string_agg(v, NULL) FROM (VALUES (NULL::bytea)) AS empty_values(v)")
    assert cursor.fetchone() == (None,)
    cursor.execute(r"SELECT string_agg(v, %s) FROM (VALUES ('\x00'::bytea), ('\x01')) AS joined(v)",
                   (r"\x3b",), prepare=True)
    assert cursor.fetchone() == (b"\x00;\x01",)


def local_search_path(cursor, setup):
    connection = cursor.connection
    connection.rollback()
    connection.autocommit = True
    show = "SHOW search_path"

    def check(expected):
        assert cursor.execute(show, prepare=True).fetchone() == (expected,)

    initial_path, = cursor.execute(show, prepare=True).fetchone()
    cursor.execute("SET search_path TO public", prepare=True)
    with connection.transaction():
        cursor.execute("SET LOCAL search_path TO DEFAULT", prepare=True)
        check(initial_path)
    check("public")
    cursor.execute("BEGIN")
    cursor.execute("SET search_path TO pg_catalog, public", prepare=True)
    cursor.execute("SET LOCAL search_path TO pg_catalog", prepare=True)
    check("pg_catalog")
    cursor.execute("ROLLBACK")
    check("public")
    with connection.transaction():
        cursor.execute("SET LOCAL search_path TO pg_catalog, public", prepare=True)
        check("pg_catalog, public")
        cursor.execute("SAVEPOINT local_path")
        cursor.execute("SET LOCAL search_path TO pg_catalog", prepare=True)
        check("pg_catalog")
        assert cursor.execute(
            "SELECT set_config('search_path', 'public, pg_catalog', true)", prepare=True
        ).fetchone() == ("public, pg_catalog",)
        check("public, pg_catalog")
        cursor.execute("ROLLBACK TO local_path")
        check("pg_catalog, public")
    check("public")
    with connection.transaction():
        assert cursor.execute(
            "SELECT set_config('search_path', 'pg_catalog', true)", prepare=True
        ).fetchone() == ("pg_catalog",)
        check("pg_catalog")
        cursor.execute("SET search_path TO pg_catalog, public", prepare=True)
    check("pg_catalog, public")

    probe = "SELECT length('abc'::text)"
    with connection.transaction():
        cursor.execute(
            "CREATE FUNCTION public.length(text) RETURNS integer "
            "LANGUAGE sql AS $$SELECT 90$$"
        )
        assert cursor.execute(probe, prepare=True).fetchone() == (3,)
        cursor.execute("SAVEPOINT routine_path")
        cursor.execute("SET LOCAL search_path TO public, pg_catalog", prepare=True)
        assert cursor.execute(probe, prepare=True).fetchone() == (90,)
        cursor.execute("ROLLBACK TO routine_path")
        assert cursor.execute(probe, prepare=True).fetchone() == (3,)
        cursor.execute("RELEASE routine_path")
        cursor.execute("DROP FUNCTION public.length(text)")

    assert cursor.execute(
        "SELECT pg_catalog.random(min => 1::integer, VARIADIC max => 1::integer), "
        "pg_catalog.random(max => 2::integer, min => 2::integer)",
        prepare=True,
    ).fetchone() == (1, 2)
    variadic_hint = "The VARIADIC parameter must be placed last, even when using argument names."
    with connection.transaction():
        cursor.execute(
            "CREATE FUNCTION public.random(min integer, max integer) RETURNS integer "
            "LANGUAGE sql AS 'SELECT 42'"
        )
        probe = (
            "SELECT random(min => 1::integer, VARIADIC max => 1::integer), "
            "random(1::integer, VARIADIC 1::integer)"
        )
        cursor.execute("SET LOCAL search_path TO public, pg_catalog")
        assert cursor.execute(probe, prepare=True).fetchone() == (42, 42)
        cursor.execute("SET LOCAL search_path TO pg_catalog, public")
        assert cursor.execute(probe, prepare=True).fetchone() == (1, 1)
        assert cursor.execute(
            "SELECT public.random(min => 1::integer, VARIADIC max => 1::integer), "
            "public.random(1::integer, VARIADIC 1::integer)",
            prepare=True,
        ).fetchone() == (42, 42)
        cursor.execute("DROP FUNCTION public.random(integer, integer)")
        cursor.execute(
            "CREATE FUNCTION public.random(max integer, min integer) RETURNS integer "
            "LANGUAGE sql AS 'SELECT 43'"
        )
        cursor.execute("SET LOCAL search_path TO public, pg_catalog")
        try:
            with connection.transaction():
                cursor.execute(probe, prepare=True)
        except psycopg.errors.UndefinedFunction as error:
            assert error.diag.message_hint == variadic_hint
        else:
            raise AssertionError("VARIADIC call fell back after the winning signature failed")
        cursor.execute("SET LOCAL search_path TO pg_catalog, public")
        assert cursor.execute(probe, prepare=True).fetchone() == (1, 1)
        cursor.execute("DROP FUNCTION public.random(integer, integer)")
    for query, error_type in (
        ("SELECT pg_catalog.lower(value => 'AbC')", psycopg.errors.UndefinedFunction),
        ("SELECT p12_missing_callable(value => 1)", psycopg.errors.UndefinedFunction),
        ("SELECT pg_catalog.lower(value => 'a', value => 'b')", psycopg.errors.SyntaxError),
        ("SELECT pg_catalog.random(max => 1::integer, VARIADIC min => 1::integer)",
         psycopg.errors.UndefinedFunction),
        ("SELECT pg_catalog.random(max => NULL, VARIADIC min => NULL)",
         psycopg.errors.AmbiguousFunction),
        ("SELECT pg_catalog.jsonb_set(replacement => '1'::jsonb, path => '{x}'::text[], "
         "VARIADIC jsonb_in => '{}'::jsonb)", psycopg.errors.UndefinedFunction),
    ):
        try:
            cursor.execute(query, prepare=True)
        except error_type as error:
            if error_type is psycopg.errors.UndefinedFunction and "VARIADIC" in query:
                assert error.diag.message_hint == variadic_hint
        else:
            raise AssertionError(f"invalid named call succeeded: {query}")


def temporary_file_limit(cursor, setup):
    connection = cursor.connection
    connection.rollback()
    connection.autocommit = True
    show = "SHOW temp_file_limit"
    assert cursor.execute(show).fetchone() == ("-1",)
    assert cursor.execute(show, prepare=True, binary=True).fetchone() == ("-1",)
    assert cursor.description[0].type_code == 25 and cursor.pgresult.fformat(0) == 1
    with psycopg.connect(connection.info.dsn, autocommit=True,
                         options="-c temp_file_limit=2MB") as other:
        assert other.execute(show).fetchone() == ("2MB",)
        cursor.execute("SET temp_file_limit = '64kB'", prepare=True)
        assert cursor.statusmessage == "SET"
        assert cursor.execute(show).fetchone() == ("64kB",)
        settings = "SELECT setting, unit, context, source FROM pg_settings WHERE name = 'temp_file_limit'"
        assert cursor.execute(settings).fetchone() == ("64", "kB", "superuser", "session")
        assert other.execute(settings).fetchone() == ("2048", "kB", "superuser", "client")
        with connection.transaction():
            cursor.execute("SET LOCAL temp_file_limit = 0", prepare=True)
            assert cursor.execute(show, prepare=True, binary=True).fetchone() == ("0",)
            assert other.execute(show).fetchone() == ("2MB",)
        assert cursor.execute(show).fetchone() == ("64kB",)
        with connection.transaction():
            assert cursor.execute(
                "SELECT set_config('TEMP_FILE_LIMIT', '0', true)"
            ).fetchone() == ("0",)
            assert cursor.execute(show).fetchone() == ("0",)
            assert other.execute(show).fetchone() == ("2MB",)
        assert cursor.execute(show).fetchone() == ("64kB",)
        other.execute("SET temp_file_limit = -1")
        assert other.execute(show).fetchone() == ("-1",)
        reset = other.execute("RESET temp_file_limit", prepare=True)
        assert reset.statusmessage == "RESET"
        assert other.execute(show).fetchone() == ("2MB",)
        other.execute("SET temp_file_limit = 0")
        other.execute("RESET ALL")
        assert other.execute(show).fetchone() == ("2MB",)
    cursor.execute("RESET temp_file_limit")
    assert cursor.execute(show).fetchone() == ("-1",)
    original_work_mem = cursor.execute("SHOW work_mem").fetchone()
    with connection.transaction():
        assert cursor.execute("SELECT set_config('work_mem', '64', true)").fetchone() == ("64kB",)
        assert cursor.execute("SHOW work_mem").fetchone() == ("64kB",)
    assert cursor.execute("SHOW work_mem").fetchone() == original_work_mem
    cursor.execute("CREATE TABLE p13_live_sort_limit (id integer)")
    try:
        cursor.execute("INSERT INTO p13_live_sort_limit SELECT generate_series(1, 4096)")
        try:
            with connection.transaction():
                cursor.execute("SET LOCAL work_mem = '64kB'")
                cursor.execute(
                    "SELECT id, set_config('temp_file_limit', '0', true) "
                    "FROM p13_live_sort_limit ORDER BY 2, id"
                )
        except psycopg.errors.ConfigurationLimitExceeded as error:
            assert error.sqlstate == "53400"
        else:
            raise AssertionError("sort ignored a limit applied during input evaluation")
        assert cursor.execute(show).fetchone() == ("-1",)
    finally:
        cursor.execute("DROP TABLE p13_live_sort_limit")


def array_concatenation_and_unnest(cursor, setup):
    cursor.execute("SELECT x FROM unnest(ARRAY[[1,NULL],[3,4]]) x")
    assert cursor.fetchall() == [(1,), (None,), (3,), (4,)]
    assert cursor.description[0].type_code == 23
    cursor.execute("SELECT x FROM unnest(NULL::text[]) x")
    assert cursor.fetchall() == []
    cursor.execute("SELECT n FROM unnest('-32768 32767'::int2vector) n")
    assert cursor.fetchall() == [(-32768,), (32767,)]
    assert cursor.description[0].type_code == 21
    cursor.execute("SELECT n FROM unnest('0 4294967295'::oidvector) n", binary=True)
    assert cursor.fetchall() == [(0,), (4294967295,)]
    assert cursor.description[0].type_code == 26
    cursor.execute("SELECT n FROM unnest(NULL::oidvector) n")
    assert cursor.fetchall() == [] and cursor.description[0].type_code == 26
    pgconn, name = cursor.connection.pgconn, b"p13_array_concat_parameters"
    result = pgconn.prepare(name, b"SELECT ($1 || ARRAY['x'])::text, (ARRAY[1] || $2)::text")
    assert result.status == psycopg.pq.ExecStatus.COMMAND_OK, result.error_message
    description = pgconn.describe_prepared(name)
    assert description.status == psycopg.pq.ExecStatus.COMMAND_OK, description.error_message
    assert [description.param_type(index) for index in range(description.nparams)] == [1009, 1007]
    result = pgconn.exec_prepared(name, [b"{y}", b"{2}"])
    assert result.status == psycopg.pq.ExecStatus.TUPLES_OK, result.error_message
    assert [result.get_value(0, index) for index in range(2)] == [b"{y,x}", b"{1,2}"]
    cursor.execute("SELECT (NULL::text[] || ARRAY['x'])::text, "
                   "(ARRAY[1,2] || ARRAY[[3,4],[5,6]])::text, "
                   "('[0:1]={3,4}'::integer[] || ARRAY[5])::text")
    assert cursor.fetchone() == ("{x}", "{{1,2},{3,4},{5,6}}", "[0:2]={3,4,5}")
    try:
        with cursor.connection.transaction():
            cursor.execute("SELECT ARRAY[[1,2]] || ARRAY[[3,4,5]]")
    except psycopg.errors.ArraySubscriptError:
        pass
    else:
        raise AssertionError("incompatible inner array dimensions were accepted")
    cursor.execute("CREATE TABLE p13_array_default (labels text[] DEFAULT (NULL::text[] || ARRAY['x']))")
    cursor.execute("INSERT INTO p13_array_default DEFAULT VALUES RETURNING labels::text")
    assert cursor.fetchone() == ("{x}",)


def array_inspection_view(cursor, setup):
    cursor.execute("CREATE TABLE p13_array_input (id integer, payload integer[])")
    cursor.execute(
        "INSERT INTO p13_array_input VALUES "
        "(1, '[-3:-2]={7,NULL}'), (2, '{}'), (3, NULL), (4, ARRAY[[1,2],[3,4]])"
    )
    cursor.execute(
        "CREATE VIEW p13_array_shape AS "
        "SELECT id, pg_catalog.array_dims(payload) AS bounds, "
        "pg_catalog.array_ndims(payload) AS rank, pg_catalog.cardinality(payload) AS items "
        "FROM p13_array_input"
    )
    expected = [("[-3:-2]", 1, 2), (None, None, 0), (None, None, None), ("[1:2][1:2]", 2, 4)]
    assert cursor.execute(
        "SELECT bounds, rank, items FROM p13_array_shape WHERE id >= %s ORDER BY id",
        (1,), prepare=True, binary=True,
    ).fetchall() == expected
    assert [field.type_code for field in cursor.description] == [25, 23, 23]
    for arguments in (
        "'p13_array_shape'::regclass",
        "'p13_array_shape'::regclass, true",
        "'p13_array_shape'::regclass, 80",
        "'PUBLIC.P13_ARRAY_SHAPE'::text",
        "'public.\"p13_array_shape\"'::text, false",
    ):
        definition, = cursor.execute(f"SELECT pg_get_viewdef({arguments})").fetchone()
        query = definition.rstrip().removesuffix(";")
        assert cursor.execute(
            f"SELECT bounds, rank, items FROM ({query}) AS deparsed ORDER BY id"
        ).fetchall() == expected, definition
    expected_overloads = [
        (1640, "25", "pg_get_viewdef_name", "select statement of a view"),
        (1641, "26", "pg_get_viewdef", "select statement of a view"),
        (2505, "25 16", "pg_get_viewdef_name_ext", "select statement of a view with pretty-print option"),
        (2506, "26 16", "pg_get_viewdef_ext", "select statement of a view with pretty-print option"),
        (3159, "26 23", "pg_get_viewdef_wrap",
         "select statement of a view with pretty-printing and specified line wrapping"),
    ]
    assert cursor.execute(
        "SELECT oid, proargtypes::text, prosrc, obj_description(oid, 'pg_proc') "
        "FROM pg_catalog.pg_proc WHERE proname = 'pg_get_viewdef' AND proparallel = 'r' ORDER BY oid"
    ).fetchall() == expected_overloads
    assert cursor.execute(
        "SELECT 'pg_catalog.pg_get_viewdef(oid,boolean)'::regprocedure::oid"
    ).fetchone() == (2506,)
    assert cursor.execute(
        "SELECT pg_get_viewdef('p13_array_input'::regclass), "
        "pg_get_viewdef('p13_array_input'::text, true), "
        "pg_get_viewdef(0::oid), pg_get_viewdef('p13_array_shape'::regclass, NULL::boolean)"
    ).fetchone() == (None, None, None, None)
    for name, state in (("public.p13_missing_array_shape", "42P01"), ("public.", "42602")):
        try:
            with cursor.connection.transaction():
                cursor.execute("SELECT pg_get_viewdef(%s::text)", (name,), prepare=True)
        except psycopg.Error as error:
            assert error.sqlstate == state, (name, error.sqlstate)
        else:
            raise AssertionError(f"pg_get_viewdef accepted {name!r}")


def pretty_view_wrap(cursor, setup):
    cursor.execute("CREATE VIEW p13_wrap_view AS SELECT 1 AS a, 2 AS b")
    wrapped = " SELECT 1 AS a,\n    2 AS b;"
    inline = " SELECT 1 AS a, 2 AS b;"
    query = "SELECT pg_get_viewdef('p13_wrap_view'::regclass, %s::integer)"
    for width, expected in ((-1, inline), (0, wrapped), (21, wrapped), (22, inline), (80, inline)):
        assert cursor.execute(query, (width,), prepare=True).fetchone() == (expected,), width
    cursor.execute("CREATE VIEW p13_wrap_cast AS SELECT 1 AS a, 127::bigint AS n")
    ordinary = " SELECT 1 AS a,\n    (127)::bigint AS n;"
    assert cursor.execute("""
        SELECT pg_get_viewdef('p13_wrap_cast'::regclass),
               pg_get_viewdef('p13_wrap_cast'::regclass, false),
               pg_get_viewdef('p13_wrap_cast'::regclass, true)
    """).fetchone() == (ordinary, ordinary, " SELECT 1 AS a,\n    127::bigint AS n;")
    assert cursor.execute(
        "SELECT definition FROM pg_views WHERE schemaname = 'public' AND viewname = 'p13_wrap_cast'"
    ).fetchone() == (ordinary,)
    cursor.execute("CREATE VIEW p13_wrap_utf8 AS SELECT 'é'::text AS a, 2 AS b")
    inline_utf8 = " SELECT 'é'::text AS a, 2 AS b;"
    boundary = len(inline_utf8.removesuffix(";").encode("utf-8"))
    utf8_query = "SELECT pg_get_viewdef('p13_wrap_utf8'::regclass, %s::integer)"
    assert cursor.execute(utf8_query, (boundary,), prepare=True).fetchone() == (inline_utf8,)
    assert cursor.execute(utf8_query, (boundary - 1,), prepare=True).fetchone() == (
        " SELECT 'é'::text AS a,\n    2 AS b;",
    )
    cursor.execute("CREATE VIEW p13_wrap_order AS SELECT 2 AS n, 1 AS m ORDER BY 1 DESC NULLS LAST, m")
    assert cursor.execute("SELECT pg_get_viewdef('p13_wrap_order'::regclass, true)").fetchone() == (
        " SELECT 2 AS n,\n    1 AS m\n  ORDER BY 2::integer DESC NULLS LAST, 1::integer;",
    )
    cursor.execute('CREATE TABLE p13_wrap_base (a integer, "select" integer, ok boolean)')
    cursor.execute('CREATE VIEW p13_wrap_columns AS SELECT x.a, x."select" AS b FROM p13_wrap_base x')
    query = "SELECT pg_get_viewdef('p13_wrap_columns'::regclass, %s::integer)"
    assert cursor.execute(query, (0,), prepare=True).fetchone() == (
        ' SELECT a,\n    "select" AS b\n   FROM p13_wrap_base x;',
    )
    assert cursor.execute(query, (-1,), prepare=True).fetchone() == (
        ' SELECT a, "select" AS b\n   FROM p13_wrap_base x;',
    )
    cursor.execute("SET LOCAL search_path TO pg_catalog")
    try:
        assert cursor.execute(
            "SELECT pg_get_viewdef('public.p13_wrap_columns'::regclass, -1)"
        ).fetchone() == (' SELECT a, "select" AS b\n   FROM public.p13_wrap_base x;',)
    finally:
        cursor.execute("SET LOCAL search_path TO DEFAULT")
    cursor.execute(
        'CREATE VIEW p13_wrap_sort AS SELECT x."select" AS a FROM p13_wrap_base x '
        'WHERE x.ok ORDER BY x.a DESC'
    )
    definition, = cursor.execute("SELECT pg_get_viewdef('p13_wrap_sort'::regclass, true)").fetchone()
    assert definition == (
        ' SELECT "select" AS a\n   FROM p13_wrap_base x\n  WHERE ok\n  ORDER BY x.a DESC;'
    )
    cursor.execute("INSERT INTO p13_wrap_base VALUES (1, 20, true), (2, 10, true), (3, 30, false)")
    cursor.execute("CREATE VIEW p13_wrap_replay AS " + definition)
    assert cursor.execute("SELECT a FROM p13_wrap_sort").fetchall() == [(10,), (20,)]
    assert cursor.execute("SELECT a FROM p13_wrap_replay").fetchall() == [(10,), (20,)]
    cursor.execute("ALTER TABLE p13_wrap_base RENAME COLUMN a TO rank_key")
    assert cursor.execute(query, (-1,), prepare=True).fetchone() == (
        ' SELECT rank_key AS a, "select" AS b\n   FROM p13_wrap_base x;',
    )
    assert cursor.execute("SELECT pg_get_viewdef('p13_wrap_sort'::regclass, true)").fetchone() == (
        ' SELECT "select" AS a\n   FROM p13_wrap_base x\n  WHERE ok\n  ORDER BY rank_key DESC;',
    )
    cursor.execute("INSERT INTO p13_wrap_base VALUES (4, NULL, false), (NULL, 40, true)")
    for suffix, predicate, ordinary, expected in (
        ("compare", "rank_key >= 2", "(rank_key >= 2)", [(2,), (3,), (4,)]),
        ("null", "rank_key IS NULL", "(rank_key IS NULL)", [(None,)]),
        ("compound", 'rank_key >= 2 AND (ok OR "select" IS NULL)',
         '((rank_key >= 2) AND (ok OR ("select" IS NULL)))', [(2,), (4,)]),
        ("negated", 'NOT (rank_key = 2 OR "select" < 1) AND ok',
         '((NOT ((rank_key = 2) OR ("select" < 1))) AND ok)', [(1,)]),
    ):
        view = f"p13_wrap_{suffix}_filter"
        cursor.execute(f"CREATE VIEW {view} AS SELECT rank_key FROM p13_wrap_base WHERE {predicate}")
        definitions = cursor.execute(
            "SELECT pg_get_viewdef(%s::regclass, false), pg_get_viewdef(%s::regclass, true)",
            (view, view),
        ).fetchone()
        assert definitions == (
            f" SELECT rank_key\n   FROM p13_wrap_base\n  WHERE {ordinary};",
            f" SELECT rank_key\n   FROM p13_wrap_base\n  WHERE {predicate};",
        )
        for definition in definitions:
            replay = definition.rstrip(";")
            assert cursor.execute(
                f"SELECT rank_key FROM ({replay}) AS replay ORDER BY rank_key"
            ).fetchall() == expected


def binary_array_round_trips(cursor, setup):
    for integers, strings in [([300000, None, -300000], ["é", "", None]), ([500000], ["abc"])]:
        cursor.execute(
            "SELECT %b::integer[], %b::text[]",
            (integers, strings), prepare=True, binary=True,
        )
        assert cursor.fetchone() == (integers, strings)
        assert [column.type_code for column in cursor.description] == [1007, 1009]


def transactional_migration(cursor, setup):
    connection = cursor.connection
    connection.autocommit = True
    cursor.execute("CREATE TABLE p13_client_migration (id integer PRIMARY KEY)")
    try:
        estimate = "SELECT reltuples, relpages FROM pg_class WHERE relname = %s"
        cursor.execute(estimate, ("p13_client_migration",), prepare=True, binary=True)
        assert cursor.fetchone() == (-1.0, 0)
        assert cursor.description[0].type_code == 700
        assert cursor.pgresult.ftablecol(0) == 11
        cursor.execute("BEGIN")
        cursor.execute("ALTER TABLE p13_client_migration ADD COLUMN empty_required bigint NOT NULL")
        cursor.execute("ROLLBACK")
        cursor.execute("INSERT INTO p13_client_migration VALUES (1)")
        select_id = "SELECT id FROM p13_client_migration WHERE id = %s"
        cursor.execute(select_id, (1,), prepare=True, binary=True)
        assert cursor.fetchall() == [(1,)]

        cursor.execute("BEGIN")
        cursor.execute("ALTER TABLE p13_client_migration ADD COLUMN revision bigint DEFAULT 7 NOT NULL")
        cursor.execute("SELECT revision FROM p13_client_migration")
        assert cursor.fetchall() == [(7,)]
        cursor.execute("ROLLBACK")
        cursor.execute("SELECT * FROM p13_client_migration")
        assert [column.name for column in cursor.description] == ["id"]
        cursor.execute(select_id, (1,), prepare=True, binary=True)
        assert cursor.fetchall() == [(1,)]

        with connection.transaction():
            cursor.execute("ALTER TABLE p13_client_migration ADD COLUMN revision bigint "
                           "DEFAULT 9 CONSTRAINT p13_migration_required NOT NULL, "
                           "ALTER COLUMN revision SET DEFAULT 10")
            cursor.execute("SELECT revision FROM p13_client_migration")
            assert cursor.fetchall() == [(9,)]
            cursor.execute("CREATE INDEX p13_client_migration_revision ON p13_client_migration(revision)")
            cursor.execute("UPDATE p13_client_migration SET revision = %s WHERE id = 1 RETURNING revision", (11,))
            assert cursor.fetchall() == [(11,)]

        cursor.execute(select_id, (1,), prepare=True, binary=True)
        assert cursor.fetchall() == [(1,)]
        cursor.execute("SELECT indisvalid FROM pg_index "
                       "WHERE indexrelid='p13_client_migration_revision'::regclass")
        assert cursor.fetchall() == [(True,)]
        assert cursor.execute("SELECT conname FROM pg_constraint "
                              "WHERE conrelid='p13_client_migration'::regclass "
                              "AND conname='p13_migration_required'").fetchone() == ("p13_migration_required",)
        for action in (
            "ADD COLUMN missing bigint NOT NULL",
            "ADD COLUMN missing bigint NOT NULL, ALTER COLUMN missing SET DEFAULT 12",
        ):
            try:
                cursor.execute(f"ALTER TABLE p13_client_migration {action}")
            except psycopg.errors.NotNullViolation:
                pass
            else:
                raise AssertionError("added a populated table's NOT NULL column without a missing value")
        try:
            cursor.execute("INSERT INTO p13_client_migration VALUES (3, NULL)")
        except psycopg.errors.NotNullViolation:
            pass
        else:
            raise AssertionError("committed migration did not enforce NOT NULL")
        cursor.execute("INSERT INTO p13_client_migration (id) VALUES (2) RETURNING revision")
        assert cursor.fetchall() == [(10,)]
        cursor.execute("SELECT id, revision FROM p13_client_migration ORDER BY id")
        assert cursor.fetchall() == [(1, 11), (2, 10)]
        cursor.execute("ANALYZE p13_client_migration")
        cursor.execute(estimate, ("p13_client_migration",), prepare=True, binary=True)
        assert cursor.fetchone() == (2.0, 1)
        assert cursor.description[0].type_code == 700
        assert cursor.pgresult.ftablecol(0) == 11

        with connection.transaction():
            cursor.execute("ALTER TABLE p13_client_migration ADD COLUMN flags bit varying(5) "
                           "DEFAULT B'101' NOT NULL")
            cursor.execute("ALTER TABLE p13_client_migration ALTER COLUMN flags SET DEFAULT B'11'")
        cursor.execute("BEGIN")
        try:
            cursor.execute("ALTER TABLE p13_client_migration ALTER COLUMN flags DROP DEFAULT")
            try:
                cursor.execute("INSERT INTO p13_client_migration (id) VALUES (3)")
            except psycopg.errors.NotNullViolation:
                pass
            else:
                raise AssertionError("dropping the flags default did not expose NOT NULL")
        finally:
            cursor.execute("ROLLBACK")
        cursor.execute("INSERT INTO p13_client_migration (id) VALUES (3)")
        cursor.execute("UPDATE p13_client_migration SET flags = %s::varbit WHERE id = %s",
                       ("00101", 2), prepare=True)
        cursor.execute("SELECT flags FROM p13_client_migration ORDER BY id", prepare=True, binary=True)
        assert cursor.description[0].type_code == 1562
        assert cursor.pgresult.fmod(0) == 5
        assert cursor.pgresult.fformat(0) == 1
        assert [cursor.pgresult.get_value(row, 0) for row in range(cursor.pgresult.ntuples)] == [
            bytes.fromhex("00000003a0"), bytes.fromhex("0000000528"), bytes.fromhex("00000002c0"),
        ]
        try:
            cursor.execute("ALTER TABLE p13_client_migration ALTER COLUMN flags DROP DEFAULT; "
                           "INSERT INTO p13_client_migration (id) VALUES (4)")
        except psycopg.errors.NotNullViolation:
            pass
        else:
            raise AssertionError("dropping the flags default did not expose NOT NULL")
        cursor.execute("INSERT INTO p13_client_migration (id) VALUES (4) RETURNING flags::text")
        assert cursor.fetchone() == ("11",)
    finally:
        connection.rollback()
        cursor.execute("DROP TABLE p13_client_migration")


def capture_driver(module, port, scenario, trace):
    connection = module.connect(dsn(port))
    try:
        with trace.open("wb") as evidence:
            if module is psycopg:
                connection.pgconn.trace(evidence.fileno())
            else:
                class TracedCursor(psycopg2.extensions.cursor):
                    def execute(self, query, vars=None):
                        try:
                            return super().execute(query, vars)
                        finally:
                            if self.query:
                                evidence.write(self.query + b"\n")

                connection.cursor_factory = TracedCursor
            try:
                if scenario in (server_cursor, server_cursor_table, binary_server_cursor):
                    scenario(connection)
                else:
                    with connection.cursor() as cursor:
                        scenario(cursor, setup_table)
            finally:
                if module is psycopg:
                    connection.pgconn.untrace()
        return {"status": "pass"}
    except AssertionError as error:
        site = traceback.extract_tb(error.__traceback__)[-1]
        return {"status": "assertion-failed", "message": str(error) or site.line or "assertion failed",
                "location": f"{Path(site.filename).name}:{site.lineno}"}
    except (psycopg.Error, psycopg2.Error) as error:
        return {"status": "error", "sqlstate": getattr(error, "sqlstate", None) or getattr(error, "pgcode", None),
                "message": str(error).splitlines()[0]}
    finally:
        connection.close()


def psql16_removed_column(name):
    if name in ("list_databases", "list_databases_verbose", "list_all_databases_verbose"):
        return "daticulocale"
    if name in ("list_default_collation", "list_c_collation_verbose",
                "list_posix_collation_verbose", "list_ucs_basic_collation_verbose"):
        return "colliculocale"
    return None


def capture_psql(psql, port, name, command, trace, *, server, psql16):
    rendered_path = trace.with_suffix(".out")
    invocation = [psql, "-X", "-E", "-o", str(rendered_path), "-v", "ON_ERROR_STOP=1", dsn(port)]
    removed_column = psql16_removed_column(name) if psql16 else None
    if removed_column:
        invocation += ["-v", "VERBOSITY=verbose"]
    routine_listing = name in ("describe_function", "describe_function_signature",
                               "describe_function_verbose")
    table_listing = name in ("describe_table", "describe_table_verbose")
    sequence_listing = name in ("list_sequences_verbose", "describe_sequence")
    if table_listing:
        invocation += [
            "-c", "BEGIN", "-c",
            'CREATE TABLE p13_client_fixture (id integer PRIMARY KEY, label text COLLATE "POSIX", '
            'n integer DEFAULT 7, stored_name name DEFAULT \'saved\', '
            "stored_names name[] DEFAULT '{saved,NULL}') "
            "WITH (autovacuum_enabled=false, toast.autovacuum_freeze_max_age=100000)",
        ]
    if name == "describe_varbit_table":
        invocation += [
            "-c", "BEGIN", "-c",
            "CREATE TABLE p13_bits (raw varbit(5), pieces bit varying(7)[])",
        ]
    if name == "describe_foreign_key_verbose":
        invocation += ["-c", "BEGIN"]
        for sql in QUOTED_FK_DDL:
            invocation += ["-c", sql]
    if name in ("describe_inet_table", "describe_inet_index"):
        invocation += [
            "-c", "BEGIN", "-c",
            "CREATE TABLE p13_network (address inet DEFAULT inet '127.0.0.1', "
            "routes inet[] DEFAULT '{::1}'::inet[])",
            "-c", "CREATE UNIQUE INDEX p13_network_idx ON p13_network (address, routes)",
        ]
    if name == "describe_regcollation_table":
        invocation += [
            "-c", "BEGIN", "-c",
            "CREATE TABLE p13_regcol_description "
            "(col regcollation PRIMARY KEY, items regcollation[] DEFAULT '{}', "
            "oids oid[] DEFAULT '[-1:1]={0,NULL,4294967295}')",
        ]
    if name == "describe_xid_table":
        invocation += [
            "-c", "BEGIN", "-c",
            "CREATE TABLE p13_xid_inspect (x xid NOT NULL DEFAULT '4294967295'::xid, "
            "ids xid[] DEFAULT '{0,NULL}'::xid[], "
            "full_id xid8 DEFAULT '18446744073709551615'::xid8, "
            "full_ids xid8[] DEFAULT '[0:1]={18446744073709551615,NULL}'::xid8[], "
            "objects oid8[] DEFAULT '{9223372036854775808,NULL}'::oid8[], "
            "marker pg_lsn DEFAULT '0/0000002A'::pg_lsn, "
            "markers pg_lsn[] DEFAULT '{FFFFFFFF/FFFFFFFF,NULL}'::pg_lsn[])",
        ]
    if routine_listing or name == "show_function_definition":
        invocation += [
            "-c", "BEGIN", "-c",
            "CREATE FUNCTION p13_client_routine(n integer DEFAULT 7) RETURNS integer "
            "LANGUAGE sql AS $$SELECT n$$",
        ]
        if name == "describe_function_signature":
            invocation += [
                "-c", "CREATE FUNCTION p13_client_routine(n bigint) RETURNS bigint "
                "LANGUAGE sql AS $$SELECT n$$",
            ]
    if name in ("list_tables_verbose", "list_indexes_verbose", "describe_index_verbose"):
        invocation += ["-c", "BEGIN", "-c", "CREATE TABLE p13_list_table (id integer PRIMARY KEY)"]
    if name == "describe_index_verbose":
        invocation += [
            "-c", "CREATE UNIQUE INDEX p13_partial_index ON p13_list_table (id) "
            "NULLS NOT DISTINCT WHERE id > 0",
        ]
    if name == "describe_name_index_verbose":
        invocation += [
            "-c", "BEGIN",
            "-c", "CREATE TABLE p13_index_labels (label text, name_label text)",
            "-c", "CREATE INDEX p13_name_labels_idx ON p13_index_labels (name_label, (label::name), (label::name))",
            "-c", "ALTER TABLE p13_index_labels RENAME COLUMN label TO renamed",
        ]
    if sequence_listing:
        invocation += ["-c", "CREATE SEQUENCE p13_list_sequence"]
    if name in ("list_views_verbose", "describe_view_verbose"):
        invocation += [
            "-c", "BEGIN", "-c",
            "CREATE VIEW p13_list_view AS "
            "SELECT DISTINCT 1 AS item, true AS enabled, 'abc'::text AS label, "
            "(-2)::integer AS \"select\", NULL::integer AS \"X\", 127::bigint AS n, 2.5 AS v "
            "WHERE false ORDER BY item DESC NULLS LAST, 4 LIMIT 0 OFFSET 1",
        ]
    if name == "describe_ordered_view_verbose":
        invocation += [
            "-c", "BEGIN",
            "-c", 'CREATE TABLE p13_view_base (id integer, "select" integer, enabled boolean)',
            "-c", 'CREATE VIEW p13_ordered_view AS SELECT x."select" AS id '
            'FROM p13_view_base x WHERE x.enabled ORDER BY x.id DESC',
        ]
    if name == "list_roles_verbose":
        invocation += ["-c", "BEGIN", "-c", "CREATE ROLE p13_list_role REPLICATION"]
    invocation += ["-c", command]
    if sequence_listing:
        invocation += ["-c", "DROP SEQUENCE p13_list_sequence"]
    timeout_seconds = 15
    try:
        result = subprocess.run(invocation, capture_output=True, text=True, timeout=timeout_seconds,
                                env={**os.environ, "LC_ALL": "C"})
    except subprocess.TimeoutExpired as error:
        # TimeoutExpired carries raw bytes even when subprocess runs in text mode.
        partial_output = (error.stdout or b"") + (error.stderr or b"")
        trace.write_text(partial_output.decode("utf-8", errors="replace"), encoding="utf-8")
        return {"status": "timeout", "timeout_seconds": timeout_seconds}
    trace.write_text(result.stdout + result.stderr)
    rendered = rendered_path.read_text() if rendered_path.exists() else ""
    if removed_column and result.returncode != 0:
        missing_column = re.compile(
            rf'ERROR:  42703: column (?:[cd]\.{removed_column}|"{removed_column}") does not exist'
        )
        matches = result.returncode == 1 and any(
            missing_column.fullmatch(line) for line in result.stderr.splitlines()
        )
        return {"status": "expected-error" if matches else "error",
                "exit_code": result.returncode, "expected_undefined_column": removed_column}
    expected = {"query": "(1 row)", "describe_table": 'Table "public.p13_client_fixture"',
                  "routine_planner_support": "(21 rows)",
                  "describe_varbit_table": 'Table "public.p13_bits"',
                    "describe_foreign_key_verbose": 'REFERENCES "select"("Mixed""Id", plain) MATCH FULL',
                  "describe_inet_table": 'Table "public.p13_network"',
                  "describe_xid_table": 'Table "public.p13_xid_inspect"',
                  "describe_lsn_arithmetic": "(5 rows)",
                  "show_lsn_wrapper_definition": "RETURN ($2 + $1)",
                  "describe_regcollation_table": 'Table "public.p13_regcol_description"',
                  "describe_inet_index": 'Index "public.p13_network_idx"',
                  "list_varbit_type": "List of data types",
                  "list_bit_operator_class": "List of operator classes",
                  "list_varbit_operator_class_verbose": "List of operator classes",
                  "list_bit_operator_family_verbose": "List of operator families",
                  "list_bit_operator_family_functions": "List of support functions of operator families",
                  "list_varbit_operator_family_functions_verbose": "List of support functions of operator families",
                  "describe_bit_comparators": "(2 rows)",
                  "describe_bit_operator_routines": "(7 rows)",
                  "list_bit_operator_family_operators_verbose": "List of operators of operator families",
                  "list_integer_operator_family_operators_verbose": "(45 rows)",
                  "list_integer_operator_family_functions_verbose": "(25 rows)",
                  "list_boolean_operator_family_operators_verbose": "(5 rows)",
                  "list_boolean_operator_family_functions_verbose": "(3 rows)",
                  "list_bytea_operator_family_operators_verbose": "(5 rows)",
                  "list_bytea_operator_family_functions_verbose": "(3 rows)",
                  "list_oid_operator_family_operators_verbose": "(5 rows)",
                  "list_oid_operator_family_functions_verbose": "(4 rows)",
                  "list_unsigned64_operator_family_operators_verbose": "(15 rows)",
                  "list_unsigned64_operator_family_functions_verbose": "(8 rows)",
                  "list_uuid_operator_family_operators_verbose": "(5 rows)",
                  "list_uuid_operator_family_functions_verbose": "(4 rows)",
                  "list_float_operator_family_operators_verbose": "(20 rows)",
                  "list_float_operator_family_functions_verbose": "(8 rows)",
                  "list_numeric_operator_family_operators_verbose": "(5 rows)",
                  "list_numeric_operator_family_functions_verbose": "(3 rows)",
                  "list_time_operator_family_operators_verbose": "(5 rows)",
                  "list_time_operator_family_functions_verbose": "(3 rows)",
                  "list_timetz_operator_family_operators_verbose": "(5 rows)",
                  "list_timetz_operator_family_functions_verbose": "(3 rows)",
                  "list_interval_operator_family_operators_verbose": "(5 rows)",
                  "list_interval_operator_family_functions_verbose": "(2 rows)",
                  "list_jsonb_operator_family_operators_verbose": "(5 rows)",
                  "list_jsonb_operator_family_functions_verbose": "(1 row)",
                  "list_array_operator_family_operators_verbose": "(5 rows)",
                  "list_array_operator_family_functions_verbose": "(1 row)",
                  "list_datetime_operator_family_operators_verbose": "(45 rows)",
                  "list_datetime_operator_family_functions_verbose": "(21 rows)",
                  "list_network_operator_family_operators_verbose": "(5 rows)",
                  "list_network_operator_family_functions_verbose": "(3 rows)",
                  "list_inet_equality_operator_verbose": "List of operators",
                  "list_inet_binary_operators_verbose": "(14 rows)",
                  "list_inet_bigint_operators_verbose": "(2 rows)",
                  "list_bigint_inet_addition_verbose": "(1 row)",
                  "list_text_prefix_operator_verbose": "List of operators",
                  "describe_table_verbose": 'Table "public.p13_client_fixture"',
                  "list_tables_verbose": "List of tables",
                  "list_access_methods_verbose": "List of access methods",
                  "list_languages": "List of languages",
                  "list_system_languages": "List of languages",
                  "list_languages_verbose": "List of languages",
                  "list_system_languages_verbose": "List of languages",
                  "list_indexes_verbose": "List of indexes",
                  "describe_index_verbose": 'Index "public.p13_partial_index"',
                  "describe_name_index_verbose": 'Index "public.p13_name_labels_idx"',
                  "list_sequences_verbose": "List of sequences",
                  "list_types_verbose": "List of data types",
                  "list_array_type_verbose": "List of data types",
                  "list_oid_alias_types_verbose": "List of data types",
                  "list_oid_alias_array_verbose": "List of data types",
                  "list_types_pattern_verbose": "List of data types",
                  "describe_sequence": 'Sequence "public.p13_list_sequence"',
                  "list_views_verbose": "List of views",
                  "describe_view_verbose": 'View "public.p13_list_view"',
                    "describe_ordered_view_verbose": 'View "public.p13_ordered_view"',
                  "list_databases": "List of databases", "list_databases_verbose": "List of databases",
                  "list_all_databases_verbose": "List of databases",
                  "list_tablespaces": "List of tablespaces",
                  "list_tablespaces_verbose": "List of tablespaces",
                  "list_roles_verbose": "List of roles",
                  "list_system_roles_verbose": "List of roles",
                  "list_system_role_grants": "List of role grants",
                  "list_schemas": "List of schemas",
                  "list_public_schema_verbose": "List of schemas",
                  "list_catalog_schema_verbose": "List of schemas",
                  "list_default_collation": "List of collations",
                  "list_c_collation_verbose": "List of collations",
                  "list_posix_collation_verbose": "List of collations",
                   "list_ucs_basic_collation_verbose": "List of collations",
                   "list_json_casts": "List of casts",
                   "list_json_casts_verbose": "List of casts",
                   "list_jsonb_casts_verbose": "List of casts",
                   "list_regcollation_casts_verbose": "List of casts",
                   "describe_integer_to_boolean_cast": "List of functions",
                   "describe_timestamptz_to_timetz_cast": "List of functions",
                  "database_tablespace": "(1 row)",
                  "database_shared_description": "(1 row)",
                  "describe_function": "List of functions",
                  "show_function_definition": "CREATE OR REPLACE FUNCTION public.p13_client_routine",
                  "describe_function_signature": "List of functions",
                  "describe_function_verbose": "List of functions",
                  "describe_native_function_verbose": "List of functions",
                  "describe_viewdef_overloads": "List of functions",
                    "describe_random_overloads": "List of functions",
                    "describe_text_case_functions": "List of functions",
                    "describe_to_regcollation": "List of functions",
                    "describe_regexp_like": "(2 rows)"}[name]
    if psql16 and name in ("list_tables_verbose", "list_indexes_verbose",
                           "list_sequences_verbose", "list_views_verbose"):
        expected = "List of relations"
    valid = expected in rendered
    if name == "list_access_methods_verbose":
        rows = [tuple(field.strip() for field in line.split("|")) for line in rendered.splitlines()]
        valid = valid and all(row in rows for row in (
            ("btree", "Index", "bthandler", "b-tree index access method"),
            ("heap", "Table", "heap_tableam_handler", "heap table access method"),
        ))
    if name == "list_roles_verbose" and valid:
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.split(expected, 1)[1].splitlines()]
        valid = (["p13_list_role", "Cannot login, Replication", ""] in rows
                 and ["postgres", "Superuser, Create role, Create DB, Replication, Bypass RLS", ""] in rows)
    if name == "list_system_roles_verbose" and valid:
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.split(expected, 1)[1].splitlines()]
        system_roles = [row for row in rows if row[0].startswith("pg_")]
        valid = (len(system_roles) == 16
                 and all(row[1:] == ["Cannot login", ""] for row in system_roles)
                 and ["pg_signal_autovacuum_worker", "Cannot login", ""] in system_roles)
    if name == "list_system_role_grants" and valid:
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.split(expected, 1)[1].splitlines()]
        grants = [row for row in rows if row[0] == "pg_monitor"]
        valid = (len(grants) == 3 and {row[1] for row in grants} ==
                 {"pg_read_all_settings", "pg_read_all_stats", "pg_stat_scan_tables"})
    if name in ("list_default_collation", "list_c_collation_verbose",
                "list_posix_collation_verbose", "list_ucs_basic_collation_verbose") and valid:
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.split(expected, 1)[1].splitlines()]
        if name == "list_default_collation":
            expected_row = ["pg_catalog", "default", "default", "", "", "", "", "yes"]
        elif name == "list_ucs_basic_collation_verbose":
            expected_row = ["pg_catalog", "ucs_basic", "builtin", "", "", "C", "", "yes",
                            "sorts by Unicode code point, C character semantics"]
        else:
            locale = "C" if name == "list_c_collation_verbose" else "POSIX"
            expected_row = ["pg_catalog", locale, "libc", locale, locale, "", "", "yes",
                            f"standard {locale} collation"]
        valid = expected_row in rows
    if name in ("list_schemas", "list_public_schema_verbose", "list_catalog_schema_verbose") and valid:
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.split(expected, 1)[1].splitlines()]
        if name == "list_schemas":
            valid = ["public", "pg_database_owner"] in rows
        else:
            schema, owner, description = (
                ("public", "pg_database_owner", "standard public schema")
                if name == "list_public_schema_verbose"
                else ("pg_catalog", "postgres", "system catalog schema")
            )
            valid = ([schema, owner, f"{owner}=UC/{owner}+", description] in rows
                     and ["", "", f"=U/{owner}", ""] in rows)
    if name in ("list_tablespaces", "list_tablespaces_verbose") and valid:
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.split(expected, 1)[1].splitlines()]
        if name == "list_tablespaces":
            valid = all([space, "postgres", ""] in rows for space in ("pg_default", "pg_global"))
        else:
            valid = all(
                any(len(row) == 7 and row[:5] == [space, "postgres", "", "", ""]
                    and re.fullmatch(r"[0-9]+ (bytes|kB|MB|GB|TB|PB)", row[5]) and row[6] == ""
                    for row in rows)
                for space in ("pg_default", "pg_global")
            )
    operator_classes = {
        "list_bit_operator_class": ["btree", "bit", "", "bit_ops", "yes"],
        "list_varbit_operator_class_verbose": [
            "btree", "bit varying", "", "varbit_ops", "yes", "varbit_ops", "postgres"
        ],
        "list_bit_operator_family_verbose": ["btree", "bit_ops", "bit", "postgres"],
    }
    if name in operator_classes:
        valid = valid and any(
            [field.strip() for field in line.split("|")] == operator_classes[name]
            for line in rendered.splitlines()
        )
    if name in ("list_bit_operator_family_functions", "list_varbit_operator_family_functions_verbose"):
        rows = [[field.strip() for field in line.split("|")] for line in rendered.splitlines()]
        verbose = name == "list_varbit_operator_family_functions_verbose"
        family, input_type, functions = (
            ("varbit_ops", "bit varying", ("varbitcmp(bit varying,bit varying)", "btequalimage(oid)"))
            if verbose else ("bit_ops", "bit", ("bitcmp", "btequalimage"))
        )
        valid = valid and all(
            ["btree", family, input_type, input_type, number, function] in rows
            for number, function in zip(("1", "4"), functions)
        )
    if name == "list_bit_operator_family_operators_verbose":
        rows = [[field.strip() for field in line.split("|")] for line in rendered.splitlines()]
        valid = valid and all(
            (["btree", "bit_ops", f"{operator}(bit,bit)", str(strategy), "search", ""]
             + ([] if psql16 else ["yes"])) in rows
            for strategy, operator in enumerate(("<", "<=", "=", ">=", ">"), 1)
        )
    if name in ("list_inet_equality_operator_verbose", "list_text_prefix_operator_verbose"):
        rows = [[field.strip() for field in line.split("|")] for line in rendered.splitlines()]
        operator, operand, routine, description = (
            ("=", "inet", "network_eq", "equal") if name == "list_inet_equality_operator_verbose"
            else ("^@", "text", "starts_with", "starts with")
        )
        fields = ["pg_catalog", operator, operand, operand, "boolean", routine]
        valid = valid and fields + ([] if psql16 else ["yes"]) + [description] in rows
    if name in ("describe_varbit_table", "list_varbit_type") and valid:
        rendered = rendered.split(expected, 1)[1]
        rows = [[field.strip() for field in line.split("|")] for line in rendered.splitlines()]
        if name == "describe_varbit_table":
            valid = all(
                any(row[:2] == [column, type_name] and len(row) > 5 and row[5] == "extended" for row in rows)
                for column, type_name in (("raw", "bit varying(5)"), ("pieces", "bit varying(7)[]"))
            )
        else:
            valid = ["pg_catalog", "bit varying", "varbit", "var", "", "postgres", "",
                     "variable-length bit string"] in rows
    if name == "list_tables_verbose":
        valid = valid and any(
            [field.strip() for field in line.split("|")] ==
            ["public", "p13_list_table", "table", "postgres", "permanent", "heap", "0 bytes", ""]
            for line in rendered.splitlines()
        )
    if name == "list_types_verbose":
        valid = valid and any(
            [field.strip() for field in line.split("|")] ==
            ["pg_catalog", "integer", "int4", "4", "", "postgres", "",
             "-2 billion to 2 billion integer, 4-byte storage"]
            for line in rendered.splitlines()
        )
    if name == "list_array_type_verbose":
        valid = valid and any(
            [field.strip() for field in line.split("|")] ==
            ["pg_catalog", "integer[]", "_int4", "var", "", "postgres", "", ""]
            for line in rendered.splitlines()
        )
    if name in ("list_oid_alias_types_verbose", "list_oid_alias_array_verbose"):
        expected_types = {
            "list_oid_alias_types_verbose": [
                ("regoperator", "regoperator", "4", "registered operator (with args)"),
                ("regproc", "regproc", "4", "registered procedure"),
                ("regprocedure", "regprocedure", "4", "registered procedure (with args)"),
            ],
            "list_oid_alias_array_verbose": [("regprocedure[]", "_regprocedure", "var", "")],
        }
        rows = [[field.strip() for field in line.split("|")] for line in rendered.splitlines()
                if line.lstrip().startswith("pg_catalog |")]
        valid = valid and rows == [
            ["pg_catalog", label, internal, size, "", "postgres", "", description]
            for label, internal, size, description in expected_types[name]
        ]
    if name == "list_types_pattern_verbose":
        rows = [
            [field.strip() for field in line.split("|")]
            for line in rendered.splitlines()
            if line.lstrip().startswith("pg_catalog |")
        ]
        scalar_names = {"int8", "int2vector", "int4", "int2"}
        valid = (
            valid
            and [row[2] for row in rows if row[2] in scalar_names] == ["int8", "int2vector", "int4", "int2"]
            and all(not row[2].startswith("_") for row in rows)
        )
    if name == "list_indexes_verbose":
        valid = valid and any(
            fields[:7] == ["public", "p13_list_table_pkey", "index", "postgres",
                           "p13_list_table", "permanent", "btree"]
            and len(fields) == 9 and fields[7].partition(" ")[0].isdigit() and fields[8] == ""
            for line in rendered.splitlines()
            if (fields := [field.strip() for field in line.split("|")])
        )
    if name == "list_sequences_verbose":
        valid = valid and any(
            fields[:5] == ["public", "p13_list_sequence", "sequence", "postgres", "permanent"]
            and len(fields) == 7 and fields[6] == ""
            and (fields[5] == "0 bytes" if server == "lisp" else fields[5].partition(" ")[0].isdigit())
            for line in rendered.splitlines()
            if (fields := [field.strip() for field in line.split("|")])
        )
    if name == "describe_index_verbose" and valid:
        rendered = rendered.split(expected, 1)[1]
        valid = (
            'unique nulls not distinct, btree, for table "public.p13_list_table"' in rendered.lower()
            and "predicate (id > 0)" in rendered
            and any(
                [field.strip() for field in line.split("|")[:4]]
                == ["id", "integer", "yes", "id"]
                for line in rendered.splitlines()
            )
        )
    if name == "describe_sequence":
        valid = valid and any(
            [field.strip() for field in line.split("|")] ==
            ["bigint", "1", "1", "9223372036854775807", "1", "no", "1"]
            for line in rendered.splitlines()
        )
    if name == "list_views_verbose":
        valid = valid and any(
            [field.strip() for field in line.split("|")] ==
            ["public", "p13_list_view", "view", "postgres", "permanent", "0 bytes", ""]
            for line in rendered.splitlines()
        )
    if name == "describe_view_verbose" and valid:
        rendered = rendered.split(expected, 1)[1]
        columns, separator, definition = rendered.partition("View definition:")
        valid = bool(separator) and "SELECT" in definition and "item" in definition and any(
            [field.strip() for field in line.split("|")[:2]] == ["item", "integer"]
            for line in columns.splitlines()
        )
    if name == "describe_ordered_view_verbose" and valid:
        _, separator, definition = rendered.partition("View definition:")
        valid = bool(separator) and all(fragment in definition for fragment in (
            'SELECT "select" AS id', "FROM p13_view_base x", "WHERE enabled", "ORDER BY x.id DESC",
        ))
    if table_listing and valid:
        rendered = rendered.split(expected, 1)[1]
        valid = all(fragment in rendered.replace('"', "") for fragment in (
            "p13_client_fixture_pkey", "PRIMARY KEY, btree (id)",
        )) and any(
            [field.strip() for field in line.split("|")[:3]] == ["label", "text", "POSIX"]
            for line in rendered.splitlines()
        ) and any(
            fields[0].strip() == "n" and fields[4].strip() == "7"
            for line in rendered.splitlines() if len(fields := line.split("|")) >= 5
        )
        columns = [tuple(field.strip() for field in line.split("|")[:5])
                   for line in rendered.splitlines()]
        valid = valid and all(entry in columns for entry in (
            ("stored_name", "name", "", "", "'saved'::name"),
            ("stored_names", "name[]", "", "", "'{saved,NULL}'::name[]"),
        ))
        if name == "describe_table_verbose":
            valid = valid and all(fragment in rendered for fragment in (
                "Storage", "Compression", "Stats target", "Access method: heap",
                "autovacuum_enabled=false", "toast.autovacuum_freeze_max_age=100000",
            ))
            if psql16:
                valid = valid and any(
                    [field.strip() for field in line.split("|")[:4]] == ["id", "integer", "", "not null"]
                    for line in rendered.splitlines()
                )
            else:
                valid = valid and all(fragment in rendered for fragment in (
                    "Not-null constraints:", "p13_client_fixture_id_not_null",
                ))
    if name in ("list_databases", "list_databases_verbose", "list_all_databases_verbose"):
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.splitlines() if "|" in line]
        postgres_rows = [fields for fields in rows if fields[0] == "postgres"]
        valid = valid and len(postgres_rows) == 1
        if valid:
            fields = postgres_rows[0]
            verbose = name != "list_databases"
            valid = (len(fields) == (12 if verbose else 9)
                     and fields[:3] == ["postgres", "postgres", "UTF8"]
                     and fields[3] in {"builtin", "libc", "icu"})
            if valid and verbose:
                valid = bool(re.fullmatch(r"\d+ (?:bytes|[kMGTP]B)", fields[9]))
                valid = valid and fields[10:] == ["pg_default", "default administrative connection database"]
    if name == "database_tablespace":
        valid = valid and any(
            [field.strip() for field in line.split("|")] == [
                "postgres", "pg_default", "1663", "postgres", "postgres", "UTF8",
                "default administrative connection database",
            ]
            for line in rendered.splitlines()
        )
    if routine_listing:
        rows = [
            [field.strip() for field in line.split("|")]
            for line in rendered.splitlines()
            if line.lstrip().startswith("public") and "|" in line
        ]
        expected_row = ["public", "p13_client_routine", "integer", "n integer DEFAULT 7", "func"]
        if name == "describe_function_verbose":
            expected_row += ["volatile", "unsafe", "postgres", "invoker"]
            expected_row += ([] if psql16 else ["no"]) + ["", "sql", "", ""]
        valid = valid and rows == [expected_row]
    if name == "describe_native_function_verbose":
        rows = [
            [field.strip() for field in line.split("|")]
            for line in rendered.splitlines()
            if line.lstrip().startswith("pg_catalog") and "|" in line
        ]
        valid = valid and rows == [
            ["pg_catalog", "sqrt", "double precision", "double precision", "func",
             "immutable", "safe", "postgres", "invoker"]
            + ([] if psql16 else ["no"]) + ["", "internal", "dsqrt", "square root"]
        ]
    if name == "describe_viewdef_overloads" and valid:
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.split(expected, 1)[1].splitlines()
                if line.lstrip().startswith("pg_catalog")]
        signatures = {
            "text": "pg_get_viewdef_name",
            "oid": "pg_get_viewdef",
            "text, boolean": "pg_get_viewdef_name_ext",
            "oid, boolean": "pg_get_viewdef_ext",
            "oid, integer": "pg_get_viewdef_wrap",
        }
        valid = len(rows) == len(signatures) and all(
            row[:3] == ["pg_catalog", "pg_get_viewdef", "text"]
            and row[4:9] == ["func", "stable", "restricted", "postgres", "invoker"]
            and row[-3] == "internal" and row[-1].startswith("select statement of a view")
            for row in rows
        ) and {row[3]: row[-2] for row in rows} == signatures
    if name == "describe_random_overloads" and valid:
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.split(expected, 1)[1].splitlines()
                if line.lstrip().startswith("pg_catalog")]
        signatures = {
            "": ("double precision", "drandom", "random value"),
            **{f"min {type_name}, max {type_name}": (type_name, source, description)
               for type_name, source, description in (
                   ("integer", "int4random", "random integer in range"),
                   ("bigint", "int8random", "random bigint in range"),
                   ("numeric", "numeric_random", "random numeric in range"),
                   ("date", "date_random", "random date in range"),
                   ("timestamp without time zone", "timestamp_random", "random timestamp in range"),
                   ("timestamp with time zone", "timestamptz_random", "random timestamptz in range"),
               )},
        }
        valid = len(rows) == len(signatures) and all(
            row[:2] == ["pg_catalog", "random"]
            and row[4:9] == ["func", "volatile", "restricted", "postgres", "invoker"]
            and row[-3] == "internal" for row in rows
        ) and {row[3]: (row[2], row[-2], row[-1]) for row in rows} == signatures
    if name == "describe_text_case_functions" and valid:
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.split(expected, 1)[1].splitlines()
                if line.lstrip().startswith("pg_catalog")]
        valid = rows == [
            ["pg_catalog", function, "text", "text", "func",
             "immutable", "safe", "postgres", "invoker"]
            + ([] if psql16 else ["no"]) + ["", "internal", function, description]
            for function, description in (
                ("initcap", "capitalize each word"), ("lower", "lowercase"), ("upper", "uppercase"),
            )
        ]
    if name == "describe_to_regcollation" and valid:
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.split(expected, 1)[1].splitlines()
                if line.lstrip().startswith("pg_catalog")]
        valid = rows == [
            ["pg_catalog", "to_regcollation", "regcollation", "text", "func",
             "stable", "safe", "postgres", "invoker"]
            + ([] if psql16 else ["no"]) + ["", "internal", "to_regcollation",
                                          "convert classname to regcollation"]
        ]
    if name == "list_regcollation_casts_verbose" and valid:
        rows = [[field.strip() for field in line.split("|")]
                for line in rendered.split(expected, 1)[1].splitlines()
                if "|" in line and "regcollation" in line]
        valid = rows == [
            [source, target, function, context]
            + ([] if psql16 else [leakproof]) + [""]
            for source, target, function, context, leakproof in (
                ("bigint", "regcollation", "oid", "yes", "no"),
                ("integer", "regcollation", "(binary coercible)", "yes", "no"),
                ("oid", "regcollation", "(binary coercible)", "yes", "no"),
                ("regcollation", "bigint", "int8", "in assignment", "yes"),
                ("regcollation", "integer", "(binary coercible)", "in assignment", "no"),
                ("regcollation", "oid", "(binary coercible)", "yes", "no"),
                ("smallint", "regcollation", "int4", "yes", "yes"),
            )
        ]
    if name == "describe_regcollation_table" and valid:
        valid = ("'{}'::regcollation[]" in rendered
                 and "'[-1:1]={0,NULL,4294967295}'::oid[]" in rendered
                 and "PRIMARY KEY, btree (col)" in rendered)
    return {"status": "pass" if result.returncode == 0 and valid else "error",
            "exit_code": result.returncode}


def capture_server(psql, port, evidence, *, server, psql16):
    results = {}
    for module in (psycopg2, psycopg):
        scenarios = [returning, recover, server_cursor, server_cursor_table, copy_formats, reflected_migration]
        if module is psycopg:
            scenarios.extend((type_discovery, prepared, prepared_explain, prepared_contextual_types, prepared_regexp_like,
                              access_method_metadata, language_metadata, catalog_acl_metadata,
                              binary_integers, binary_command_results, name_index_keys, activity_client_endpoint,
                              binary_server_cursor,
                              savepoint_sql_cursor, implicit_scroll_cursor, holdable_sql_cursor, pipeline_recovery,
                              pipeline_routine_ddl, pipeline_role_memberships, pipeline_catalog_migration,
                              regex_operators, catalog_visibility, regtype_casts, relation_access_methods,
                              format_type_catalog, column_defaults_catalog, mixed_from_join,
                                index_definition_catalog, constraint_definition_catalog, foreign_key_rename_catalog,
                                regclass_casts,
                              policy_catalog, extended_statistics_catalog, publication_membership_catalog,
                                        integer_series, from_ordinality, size_pretty, size_bytes, database_size,
                                        tablespace_size, table_size, relation_filenodes,
                                          collation_catalog, routine_collation, routine_integer_result_width,
                                            plpgsql_return_query, input_only_procedures, sql_procedure_outputs,
                                            plpgsql_procedure_outputs,
                                          view_collation, cast_catalog,
                                          jsonb_numeric_casts, temporal_casts, local_timezone, local_resource_savepoints,
                                      index_predicate_catalog, sequence_catalog, database_privilege,
                                      string_aggregate_overloads, temporary_file_limit, local_search_path, binary_array_round_trips,
                                     array_concatenation_and_unnest, array_inspection_view, pretty_view_wrap,
                                     transactional_migration))
        results[module.__name__] = {
            scenario.__name__: capture_driver(module, port, scenario, evidence / f"{module.__name__}-{scenario.__name__}.log")
            for scenario in scenarios
        }
    results["psql"] = {
        name: capture_psql(psql, port, name, command, evidence / f"psql-{name}.log",
                           server=server, psql16=psql16)
        for name, command in (("query", "SELECT 7"), ("describe_table", r"\d p13_client_fixture"),
                                  ("describe_table_verbose", r"\d+ p13_client_fixture"),
                                  ("describe_foreign_key_verbose", r"\d+ public.p13_quoted_child"),
                                ("describe_varbit_table", r"\d+ p13_bits"),
                                ("describe_inet_table", r"\d+ public.p13_network"),
                                ("describe_xid_table", r"\d+ public.p13_xid_inspect"),
                                ("describe_lsn_arithmetic",
                                 r"\df+ pg_catalog.(pg_lsn|pg_lsn_mi|pg_lsn_pli|pg_lsn_mii|numeric_pl_pg_lsn)"),
                                ("show_lsn_wrapper_definition", r"\sf pg_catalog.numeric_pl_pg_lsn(numeric,pg_lsn)"),
                                ("describe_regcollation_table", r"\d+ public.p13_regcol_description"),
                                ("describe_inet_index", r"\d+ public.p13_network_idx"),
                                ("list_varbit_type", r"\dT+ pg_catalog.varbit"),
                                 ("list_bit_operator_class", r"\dAc btree bit"),
                                 ("list_varbit_operator_class_verbose", r"\dAc+ btree varbit"),
                                 ("list_bit_operator_family_verbose", r"\dAf+ btree bit"),
                                 ("list_bit_operator_family_functions", r"\dAp btree bit_ops"),
                                 ("list_varbit_operator_family_functions_verbose", r"\dAp+ btree varbit_ops"),
                                 ("describe_bit_comparators", r"\df+ pg_catalog.(bitcmp|varbitcmp)"),
                                 ("describe_bit_operator_routines",
                                  r"\df+ pg_catalog.(bitand|bitor|bitxor|bitnot|bitshiftleft|bitshiftright|bitcat)"),
                                 ("list_bit_operator_family_operators_verbose", r"\dAo+ btree bit_ops"),
                                  ("list_integer_operator_family_operators_verbose", r"\dAo+ btree integer_ops"),
                                  ("list_integer_operator_family_functions_verbose", r"\dAp+ btree integer_ops"),
                                  ("list_boolean_operator_family_operators_verbose", r"\dAo+ btree bool_ops"),
                                  ("list_boolean_operator_family_functions_verbose", r"\dAp+ btree bool_ops"),
                                  ("list_bytea_operator_family_operators_verbose", r"\dAo+ btree bytea_ops"),
                                  ("list_bytea_operator_family_functions_verbose", r"\dAp+ btree bytea_ops"),
                                  ("list_oid_operator_family_operators_verbose", r"\dAo+ btree oid_ops"),
                                  ("list_oid_operator_family_functions_verbose", r"\dAp+ btree oid_ops"),
                                  ("list_unsigned64_operator_family_operators_verbose",
                                   r"\dAo+ btree (pg_lsn_ops|xid8_ops|oid8_ops)"),
                                  ("list_unsigned64_operator_family_functions_verbose",
                                   r"\dAp+ btree (pg_lsn_ops|xid8_ops|oid8_ops)"),
                                  ("list_uuid_operator_family_operators_verbose", r"\dAo+ btree uuid_ops"),
                                  ("list_uuid_operator_family_functions_verbose", r"\dAp+ btree uuid_ops"),
                                  ("list_float_operator_family_operators_verbose", r"\dAo+ btree float_ops"),
                                  ("list_float_operator_family_functions_verbose", r"\dAp+ btree float_ops"),
                                  ("list_numeric_operator_family_operators_verbose", r"\dAo+ btree numeric_ops"),
                                  ("list_numeric_operator_family_functions_verbose", r"\dAp+ btree numeric_ops"),
                                  ("list_time_operator_family_operators_verbose", r"\dAo+ btree time_ops"),
                                  ("list_time_operator_family_functions_verbose", r"\dAp+ btree time_ops"),
                                  ("list_timetz_operator_family_operators_verbose", r"\dAo+ btree timetz_ops"),
                                  ("list_timetz_operator_family_functions_verbose", r"\dAp+ btree timetz_ops"),
                                  ("list_interval_operator_family_operators_verbose", r"\dAo+ btree interval_ops"),
                                  ("list_interval_operator_family_functions_verbose", r"\dAp+ btree interval_ops"),
                                  ("list_jsonb_operator_family_operators_verbose", r"\dAo+ btree jsonb_ops"),
                                  ("list_jsonb_operator_family_functions_verbose", r"\dAp+ btree jsonb_ops"),
                                  ("list_array_operator_family_operators_verbose", r"\dAo+ btree array_ops"),
                                  ("list_array_operator_family_functions_verbose", r"\dAp+ btree array_ops"),
                                  ("list_datetime_operator_family_operators_verbose", r"\dAo+ btree datetime_ops"),
                                  ("list_datetime_operator_family_functions_verbose", r"\dAp+ btree datetime_ops"),
                                  ("list_network_operator_family_operators_verbose", r"\dAo+ btree network_ops"),
                                  ("list_network_operator_family_functions_verbose", r"\dAp+ btree network_ops"),
                                 ("list_inet_equality_operator_verbose", r"\do+ = inet inet"),
                                 ("list_inet_binary_operators_verbose", r"\do+ * inet inet"),
                                 ("list_inet_bigint_operators_verbose", r"\do+ * inet bigint"),
                                 ("list_bigint_inet_addition_verbose", r"\do+ + bigint inet"),
                                 ("list_text_prefix_operator_verbose", r"\do+ ^@ text text"),
                                  ("list_tables_verbose", r"\dt+ public.p13_list_table"),
                                  ("list_access_methods_verbose", r"\dA+ (btree|heap)"),
                                  ("list_languages", r"\dL"),
                                  ("list_system_languages", r"\dLS"),
                                  ("list_languages_verbose", r"\dL+"),
                                  ("list_system_languages_verbose", r"\dLS+"),
                                  ("list_indexes_verbose", r"\di+ public.p13_list_table_pkey"),
                                   ("describe_index_verbose", r"\d+ public.p13_partial_index"),
                                   ("describe_name_index_verbose", r"\d+ public.p13_name_labels_idx"),
                                  ("list_types_verbose", r"\dT+ pg_catalog.int4"),
                                  ("list_array_type_verbose", r"\dT+ pg_catalog.integer[]"),
                                  ("list_oid_alias_types_verbose", r"\dT+ pg_catalog.reg(proc|procedure|operator)"),
                                  ("list_oid_alias_array_verbose", r"\dT+ pg_catalog.regprocedure[]"),
                                  ("list_types_pattern_verbose", r"\dT+ pg_catalog.*int[248]*"),
                                  ("list_sequences_verbose", r"\ds+ public.p13_list_sequence"),
                                  ("describe_sequence", r"\d public.p13_list_sequence"),
                                  ("list_views_verbose", r"\dv+ public.p13_list_view"),
                                  ("describe_view_verbose", r"\d+ public.p13_list_view"),
                                   ("describe_ordered_view_verbose", r"\d+ public.p13_ordered_view"),
                                ("list_databases", r"\l"),
                                ("list_databases_verbose", r"\l+ postgres"),
                                ("list_all_databases_verbose", r"\l+"),
                                  ("list_tablespaces", r"\db"),
                                  ("list_tablespaces_verbose", r"\db+"),
                                   ("list_roles_verbose", r"\du+"),
                                   ("list_system_roles_verbose", r"\duS+"),
                                    ("list_system_role_grants", r"\drgS pg_monitor"),
                                  ("list_schemas", r"\dn"),
                                  ("list_public_schema_verbose", r"\dn+ public"),
                                  ("list_catalog_schema_verbose", r"\dn+ pg_catalog"),
                                  ("list_default_collation", r"\dO default"),
                                  ("list_c_collation_verbose", r'\dO+ pg_catalog."C"'),
                                   ("list_posix_collation_verbose", r'\dO+ pg_catalog."POSIX"'),
                                    ("list_ucs_basic_collation_verbose", r"\dO+ pg_catalog.ucs_basic"),
                                    ("list_json_casts", r"\dC json"),
                                    ("list_json_casts_verbose", r"\dC+ json"),
                                    ("list_jsonb_casts_verbose", r"\dC+ jsonb"),
                                    ("list_regcollation_casts_verbose", r"\dC+ regcollation"),
                                    ("describe_integer_to_boolean_cast", r"\df+ pg_catalog.bool integer"),
                                    ("describe_timestamptz_to_timetz_cast", r"\df+ pg_catalog.timetz timestamptz"),
                                 ("database_tablespace",
                                  "SELECT d.datname, t.spcname, t.oid, pg_catalog.pg_get_userbyid(t.spcowner), "
                                  "pg_catalog.pg_get_userbyid(d.datdba) AS database_owner, "
                                  "pg_catalog.pg_encoding_to_char(d.encoding) AS database_encoding, "
                                  "pg_catalog.shobj_description(d.oid, 'pg_database') AS description "
                                 "FROM pg_catalog.pg_database d JOIN pg_catalog.pg_tablespace t "
                                 "ON t.oid = d.dattablespace WHERE d.datname = 'postgres'"),
                                 ("database_shared_description",
                                  "SELECT d.datname, s.description FROM pg_catalog.pg_database d "
                                  "JOIN pg_catalog.pg_shdescription s ON s.objoid = d.oid "
                                  "WHERE d.datname = 'postgres' AND s.classoid = 1262::oid"),
                                ("describe_function", r"\df public.p13_client_routine"),
                                ("show_function_definition", r"\sf public.p13_client_routine(integer)"),
                                ("describe_function_signature", r"\df public.p13_client_routine integer"),
                                ("describe_function_verbose", r"\df+ public.p13_client_routine"),
                                ("describe_native_function_verbose", r"\df+ pg_catalog.sqrt float8"),
                                 ("routine_planner_support",
                                  "SELECT oid, proname, prosupport::oid AS support_oid, "
                                  "prosupport::text AS support_name, prorettype, proargtypes "
                                  "FROM pg_catalog.pg_proc WHERE oid IN "
                                  "(1066, 1067, 1068, 1069, 1317, 2147, 2331, 2803, "
                                  "3100, 3101, 3102, 3259, 3260, 3994, 3995, 3996, "
                                  "6233, 6234, 6235, 6236, 6357) ORDER BY oid"),
                                ("describe_viewdef_overloads", r"\df+ pg_catalog.pg_get_viewdef"),
                                  ("describe_random_overloads", r"\df+ pg_catalog.random"),
                                  ("describe_text_case_functions", r"\df+ pg_catalog.(initcap|lower|upper) text"),
                                  ("describe_to_regcollation", r"\df+ pg_catalog.to_regcollation"),
                                  ("describe_regexp_like", r"\df+ pg_catalog.regexp_like"))
    }
    return results


def verify_recovered_recursive_view(cursor, options):
    cursor.execute(
        "SELECT pg_get_viewdef(%s::regclass, true)", ("p13_restart_recursive_view",), **options
    )
    definition, = cursor.fetchone()
    assert definition == (
        " WITH RECURSIVE seq(n) AS (\n         SELECT 1 AS \"?column?\"\n        UNION ALL\n"
        "         SELECT seq_1.n + 1\n           FROM seq seq_1\n          WHERE seq_1.n < 3\n"
        "        )\n SELECT DISTINCT ON (n) n\n   FROM seq\n  ORDER BY n;"
    ), definition
    cursor.execute("CREATE VIEW p13_restart_recursive_copy AS " + definition)
    for relation in ("p13_restart_recursive_view", "p13_restart_recursive_copy"):
        cursor.execute(f"SELECT n FROM {relation} WHERE n >= %s ORDER BY n", (2,), **options)
        assert cursor.fetchall() == [(2,), (3,)]
    cursor.execute("DROP VIEW p13_restart_recursive_copy")


def verify_client_reconnect(port, restart):
    results = {}
    key_query = (
        "SELECT oid, conindid FROM pg_catalog.pg_constraint "
        "WHERE conname = 'p13_restart_fixture_pkey' AND contype = 'p'"
    )
    routine_comment = "COMMENT ON FUNCTION p13_restart_routine() IS"
    routine_query = (
        "SELECT p13_restart_routine(), obj_description(oid, 'pg_proc'), provolatile, proisstrict, proparallel, "
        "pg_get_userbyid(proowner) "
        "FROM pg_proc WHERE oid='p13_restart_routine()'::regprocedure"
    )
    with contextlib.ExitStack() as stack:
        old_connections = []
        for identifier, driver in enumerate((psycopg2, psycopg), 1):
            connection = stack.enter_context(contextlib.closing(driver.connect(dsn(port))))
            old_connections.append((driver, connection))
            with connection.cursor() as cursor:
                if identifier == 1:
                    cursor.execute("CREATE ROLE p13_restart_owner")
                    connection.commit()
                    cursor.execute("""CREATE TABLE p13_restart_fixture (
                        id integer PRIMARY KEY,
                        col regcollation DEFAULT '"C"',
                        items regcollation[] DEFAULT '{-,NULL,4294967295}',
                        label text COLLATE "POSIX" DEFAULT 'retained',
                        labels text[] COLLATE "C" DEFAULT '{retained}',
                        stored_name name DEFAULT 'pączek',
                        stored_names name[] DEFAULT '{pączek,NULL}',
                        transaction_id xid DEFAULT '4294967295'::xid,
                        transaction_ids xid[] DEFAULT '[-2:0]={2147483648,NULL,4294967295}'::xid[],
                        full_id xid8 DEFAULT '18446744073709551615'::xid8,
                        objects oid8[] DEFAULT '[0:1]={9223372036854775808,NULL}'::oid8[],
                        marker pg_lsn DEFAULT '0/0000002A'::pg_lsn,
                        markers pg_lsn[] DEFAULT '[0:1]={FFFFFFFF/FFFFFFFF,NULL}'::pg_lsn[],
                        oids oid[] DEFAULT '[-1:1]={0,NULL,4294967295}')""")
                    cursor.execute(key_query)
                    key_oid, index_oid = cursor.fetchone()
                    assert key_oid != index_oid
                    cursor.execute("CREATE FUNCTION p13_restart_routine() RETURNS integer RETURN 17")
                    cursor.execute(f"{routine_comment} 'committed before restart'")
                    cursor.execute("ALTER FUNCTION p13_restart_routine() STABLE STRICT PARALLEL RESTRICTED")
                    assert cursor.statusmessage == "ALTER FUNCTION"
                    cursor.execute("ALTER FUNCTION p13_restart_routine() OWNER TO p13_restart_owner")
                    cursor.execute(
                        "CREATE VIEW p13_restart_recursive_view AS WITH RECURSIVE seq(n) AS "
                        "(SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < 3) "
                        "SELECT DISTINCT ON (n) n FROM seq ORDER BY n"
                    )
                cursor.execute("INSERT INTO p13_restart_fixture (id) VALUES (%s)", (identifier,))
                connection.commit()
                cursor.execute("INSERT INTO p13_restart_fixture (id) VALUES (%s)", (identifier + 2,))
                if identifier == 2:
                    cursor.execute(f"{routine_comment} 'uncommitted comment'", prepare=True)
                    cursor.execute("ALTER ROUTINE p13_restart_routine() VOLATILE CALLED ON NULL INPUT PARALLEL SAFE",
                                   prepare=True)
                    assert cursor.statusmessage == "ALTER ROUTINE"
                    cursor.execute("ALTER ROUTINE p13_restart_routine() OWNER TO SESSION_USER", prepare=True)
        restart()
        for driver, old in old_connections:
            try:
                with old.cursor() as cursor:
                    cursor.execute("SELECT 1")
            except (driver.OperationalError, driver.InterfaceError) as error:
                disconnect = type(error).__name__
            else:
                raise AssertionError(f"{driver.__name__} reused its pre-crash connection")
            with contextlib.closing(driver.connect(dsn(port))) as fresh:
                with fresh.cursor() as cursor:
                    options = {"prepare": True, "binary": True} if driver is psycopg else {}
                    cursor.execute("SELECT id FROM p13_restart_fixture WHERE id >= %s ORDER BY id", (1,), **options)
                    rows = cursor.fetchall()
                    assert rows == [(1,), (2,)]
                    cursor.execute(
                        "SELECT col::oid, items::text, oids::text FROM p13_restart_fixture ORDER BY id", **options
                    )
                    assert cursor.fetchall() == [(950, "{-,NULL,4294967295}", "[-1:1]={0,NULL,4294967295}")] * 2
                    cursor.execute(
                        "SELECT transaction_id::text, transaction_ids::text, full_id::text, objects::text, "
                        "marker::text, markers::text "
                        "FROM p13_restart_fixture ORDER BY id", **options
                    )
                    assert cursor.fetchall() == [
                        ("4294967295", "[-2:0]={2147483648,NULL,4294967295}",
                         "18446744073709551615", "[0:1]={9223372036854775808,NULL}",
                         "0/0000002A", "[0:1]={FFFFFFFF/FFFFFFFF,NULL}")
                    ] * 2
                    cursor.execute(
                        "SELECT label, labels, (COLLATION FOR (label))::text, "
                        "(COLLATION FOR (labels))::text FROM p13_restart_fixture ORDER BY id", **options
                    )
                    assert cursor.fetchall() == [("retained", ["retained"], '"POSIX"', '"C"')] * 2
                    cursor.execute(
                        "SELECT stored_name, stored_names FROM p13_restart_fixture ORDER BY id", **options
                    )
                    assert cursor.fetchall() == [("pączek", ["pączek", None])] * 2
                    cursor.execute(key_query)
                    assert cursor.fetchall() == [(key_oid, index_oid)]
                    cursor.execute(routine_query, **options)
                    assert cursor.fetchone() == (17, "committed before restart", "s", True, "r", "p13_restart_owner")
                    verify_recovered_recursive_view(cursor, options)
                    results[driver.__name__] = {"status": "pass", "disconnect": disconnect,
                                                "recovered_ids": [row[0] for row in rows]}
    return results


@contextlib.contextmanager
def owned_c_server(binaries):
    require_test_disk_space(tempfile.gettempdir())
    with tempfile.TemporaryDirectory(prefix="pg-client-c-") as root:
        data = Path(root) / "data"
        log = Path(root) / "postgres.log"
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            port = reservation.getsockname()[1]
        subprocess.run([binaries / "initdb", "-A", "trust", "-U", "postgres", "-E", "UTF8",
                        "--locale=C", "-D", data],
                       check=True, stdout=subprocess.DEVNULL, timeout=30)
        control = [binaries / "pg_ctl", "-w", "-D", data]
        start = [*control, "-l", log, "-o", f"-p {port} -h 127.0.0.1", "start"]
        stop = [*control, "stop", "-m", "immediate"]
        subprocess.run(start, check=True, stdout=subprocess.DEVNULL, timeout=30)
        try:
            def restart():
                subprocess.run(stop, check=True, stdout=subprocess.DEVNULL, timeout=30)
                subprocess.run(start, check=True, stdout=subprocess.DEVNULL, timeout=30)

            yield port, restart
        finally:
            subprocess.run(stop, check=False, stdout=subprocess.DEVNULL, timeout=30)


def verify_activity_hostname_reload(port, config=None):
    """Verify that reload controls lookup for new connections and preserves captured names."""
    activity = "SELECT client_hostname FROM pg_stat_activity WHERE pid = pg_backend_pid()"
    expected, _ = socket.getnameinfo(("127.0.0.1", 0), socket.NI_NAMEREQD)

    def reload_hostname(connection, enabled):
        value = "on" if enabled else "off"
        if config is None:
            connection.execute(f"ALTER SYSTEM SET log_hostname = '{value}'")
        else:
            with config.open("a") as stream:
                stream.write(f"\nlog_hostname = '{value}'\n")
        assert connection.execute("SELECT pg_reload_conf()").fetchone() == (True,)
        deadline = time.monotonic() + 15
        while connection.execute("SHOW log_hostname").fetchone() != (value,):
            assert time.monotonic() < deadline, f"log_hostname did not reload to {value}"
            time.sleep(0.05)

    with psycopg.connect(dsn(port), autocommit=True) as original:
        assert original.execute(activity).fetchone() == (None,)
        reload_hostname(original, True)
        assert original.execute(activity).fetchone() == (None,)
        with psycopg.connect(dsn(port), autocommit=True) as named:
            assert named.execute(activity).fetchone() == (expected,)
            reload_hostname(original, False)
            assert named.execute(activity).fetchone() == (expected,)
            with psycopg.connect(dsn(port), autocommit=True) as new:
                assert new.execute(activity).fetchone() == (None,)
    return {"status": "pass", "hostname": expected}


def verify_application_name_defaults(port, config=None):
    setting = "SELECT setting, source FROM pg_settings WHERE name = 'application_name'"
    with psycopg.connect(dsn(port), autocommit=True) as original:
        assert original.info.parameter_status("application_name") == ""
        if config is None:
            original.execute("ALTER SYSTEM SET application_name = 'configured'")
        else:
            with config.open("a") as stream:
                stream.write("\napplication_name = 'configured'\n")
        assert original.execute("SELECT pg_reload_conf()").fetchone() == (True,)
        deadline = time.monotonic() + 15
        while original.execute("SHOW application_name").fetchone() != ("configured",):
            assert time.monotonic() < deadline, "application_name did not reload"
            time.sleep(0.05)
        assert original.info.parameter_status("application_name") == "configured"
        assert original.execute(setting).fetchone() == ("configured", "configuration file")
        for options, value, source in (
            ({}, "configured", "configuration file"),
            ({"application_name": "client"}, "client", "client"),
            ({"options": "-c application_name=option"}, "option", "client"),
        ):
            with psycopg.connect(dsn(port), autocommit=True, **options) as connection:
                assert connection.info.parameter_status("application_name") == value
                assert connection.execute(setting).fetchone() == (value, source)
                assert connection.execute(
                    "SELECT application_name FROM pg_stat_activity WHERE pid = pg_backend_pid()"
                ).fetchone() == (value,)
                connection.execute("SET application_name = 'session'")
                assert connection.info.parameter_status("application_name") == "session"
                connection.execute("RESET application_name")
                assert connection.info.parameter_status("application_name") == value
                assert connection.execute(setting).fetchone() == (value, source)
                with connection.transaction():
                    connection.execute("SET LOCAL application_name = 'local'")
                    assert connection.info.parameter_status("application_name") == "local"
                assert connection.info.parameter_status("application_name") == value
                connection.execute("BEGIN")
                connection.execute("SET application_name = 'rolled back'")
                assert connection.info.parameter_status("application_name") == "rolled back"
                connection.execute("ROLLBACK")
                assert connection.info.parameter_status("application_name") == value
                assert connection.execute(setting).fetchone() == (value, source)
    return {"status": "pass"}


def verify_simple_query_transaction_boundaries(port):
    rows = "SELECT i FROM simple_query_rows ORDER BY i"
    with psycopg.connect(dsn(port), autocommit=True) as connection:
        notices = []
        connection.add_notice_handler(lambda notice: notices.append((notice.severity, notice.sqlstate)))
        connection.execute("CREATE TABLE simple_query_rows(i int)")
        connection.execute("INSERT INTO simple_query_rows VALUES (1)")
        cases = (
            ("INSERT INTO simple_query_rows VALUES (2); COMMIT; "
             "INSERT INTO simple_query_rows VALUES (3); SELECT 1/0", b"22012"),
            ("INSERT INTO simple_query_rows VALUES (4); BEGIN; ROLLBACK", None),
            ("INSERT INTO simple_query_rows VALUES (5); VACUUM simple_query_rows", b"25001"),
            ("INSERT INTO simple_query_rows VALUES (7); EXPLAIN SELECT 1; SELECT 1/0", b"22012"),
            ("INSERT INTO simple_query_rows VALUES (8); SAVEPOINT sp", b"25P01"),
            ("INSERT INTO simple_query_rows VALUES (10); CHECKPOINT; SELECT 1/0", b"22012"),
            ("INSERT INTO simple_query_rows VALUES (11); SET TRANSACTION SNAPSHOT 'missing'", b"25001"),
            ("SET TRANSACTION READ ONLY; INSERT INTO simple_query_rows VALUES (13)", b"25006"),
            ("INSERT INTO simple_query_rows VALUES (14); SET TRANSACTION READ ONLY; SELECT 1/0", b"22012"),
            ("INSERT INTO simple_query_rows VALUES (16); SET SESSION CHARACTERISTICS AS TRANSACTION "
             "ISOLATION LEVEL READ COMMITTED; SELECT 1/0", b"22012"),
            ("BEGIN; SAVEPOINT sp; INSERT INTO simple_query_rows VALUES (9); "
             "ROLLBACK TO sp; RELEASE sp; COMMIT", None),
        )
        for query, sqlstate in cases:
            notices.clear()
            result = connection.pgconn.exec_(query.encode("ascii"))
            assert result.error_field(psycopg.pq.DiagnosticField.SQLSTATE) == sqlstate
            if query.startswith("INSERT INTO simple_query_rows VALUES (2)"):
                assert notices == [("WARNING", "25P01")]
            assert connection.info.transaction_status == psycopg.pq.TransactionStatus.IDLE
            assert connection.execute(rows).fetchall() == [(1,), (2,)]
        notices.clear()
        connection.execute("INSERT INTO simple_query_rows VALUES (12); ROLLBACK", prepare=False)
        assert notices == [("WARNING", "25P01")]
        assert connection.execute(rows).fetchall() == [(1,), (2,)]
        result = connection.pgconn.exec_(b"INSERT INTO simple_query_rows VALUES (6); BEGIN")
        assert result.status == psycopg.pq.ExecStatus.COMMAND_OK
        assert connection.info.transaction_status == psycopg.pq.TransactionStatus.INTRANS
        assert connection.execute(rows).fetchall() == [(1,), (2,), (6,)]
        connection.execute("ROLLBACK")
        assert connection.execute(rows).fetchall() == [(1,), (2,)]
        notices.clear()
        connection.execute("SET TRANSACTION READ ONLY")
        assert notices == [("WARNING", "25P01")]
        assert connection.info.transaction_status == psycopg.pq.TransactionStatus.IDLE
        connection.execute("INSERT INTO simple_query_rows VALUES (15)")
        assert connection.execute(rows).fetchall() == [(1,), (2,), (15,)]
        connection.execute("BEGIN")
        connection.execute("UPDATE simple_query_rows SET i = 20 WHERE i = 2")
        result = connection.pgconn.exec_(b"VACUUM simple_query_rows")
        assert result.error_field(psycopg.pq.DiagnosticField.SQLSTATE) == b"25001"
        assert connection.info.transaction_status == psycopg.pq.TransactionStatus.INERROR
        with psycopg.connect(dsn(port), autocommit=True) as peer:
            peer.execute("SET statement_timeout = '2s'")
            peer.execute("UPDATE simple_query_rows SET i = 21 WHERE i = 2")
        connection.execute("ROLLBACK")
        assert connection.execute(rows).fetchall() == [(1,), (15,), (21,)]
        connection.execute("DROP TABLE simple_query_rows")
    return {"status": "pass"}


def verify_startup_packet_timeout(port, config=None):
    with psycopg.connect(dsn(port), autocommit=True) as connection:
        if config is None:
            connection.execute("ALTER SYSTEM SET authentication_timeout = '1s'")
        else:
            with config.open("a") as stream:
                stream.write("\nauthentication_timeout = '1s'\n")
        assert connection.execute("SELECT pg_reload_conf()").fetchone() == (True,)
        deadline = time.monotonic() + 15
        while connection.execute("SHOW authentication_timeout").fetchone() != ("1s",):
            assert time.monotonic() < deadline, "authentication_timeout did not reload"
            time.sleep(0.05)
        for header in (b"", b"\x00\x00"):
            with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
                start = time.monotonic()
                if header:
                    client.sendall(header)
                assert client.recv(1) == b""
                assert time.monotonic() - start >= 0.5
        for packet in (b"\x00\x00", struct.pack("!I", 7), struct.pack("!I", 100000),
                       struct.pack("!I", 8), struct.pack("!II", 12, 196608) + b"a"):
            with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
                client.sendall(packet)
                client.shutdown(socket.SHUT_WR)
                assert client.recv(1) == b"", packet
        with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
            client.sendall(struct.pack("!II", 8, 4 << 16))
            with client.makefile("rb") as stream:
                reply = stream.read()
            assert reply.startswith(b"E") and b"C0A000\x00" in reply, reply
        assert connection.execute("SELECT 1").fetchone() == (1,)
    return {"status": "pass"}


def verify_psql_fixture_parity(psql, peers, output, report, fixture_name, *, expected_lines=None):
    fixture = Path(__file__).resolve().parents[1] / f"{fixture_name}.sql"
    scenario = fixture_name.replace("-", "_")
    outputs = {}
    for server, port in peers:
        result = subprocess.run(
            [psql, "-X", "-At", "--dbname", dsn(port), "-f", fixture],
            capture_output=True, timeout=60, env={**os.environ, "LC_ALL": "C"},
        )
        outputs[server] = (result.stdout, result.stderr)
        evidence = output / server
        (evidence / f"psql-{fixture_name}.out").write_bytes(result.stdout)
        (evidence / f"psql-{fixture_name}.err").write_bytes(result.stderr)
        valid = result.returncode == 0 and result.stdout and result.stderr
        if expected_lines is not None:
            valid = valid and result.stdout.splitlines() == expected_lines
        report["results"][server]["psql"][scenario] = {
            "status": "pass" if valid else "fail",
            "exit_code": result.returncode,
        }
    candidate = report["results"]["lisp"]["psql"][scenario]
    if candidate["status"] == "pass" and outputs["c"] != outputs["lisp"]:
        candidate["status"] = "output-mismatch"


def owned_client_capture(binaries, psql, output, report, *, defer_startup_timeout=False):
    fixture = runpy.run_path(str(Path(__file__).resolve().parents[1] / "command-complete.py"))
    verify_catalog_invalidation = runpy.run_path(
        str(Path(__file__).with_name("catalog-invalidation.py"))
    )["verify"]
    lisp = fixture["OwnedLisp"]()
    try:
        lisp.start()

        def restart_lisp():
            lisp.stop(immediate=True)
            lisp.start()

        with owned_c_server(binaries) as c_server:
            capture_peers(psql, output, report, (("c", *c_server), ("lisp", lisp.port, restart_lisp)))
            peers = (("c", c_server[0]), ("lisp", lisp.port))
            verify_psql_fixture_parity(psql, peers, output, report, "regex-sql")
            verify_psql_fixture_parity(
                psql, peers, output, report, "multi-assignment-sublink",
                expected_lines=[
                    b"1|52|1", b"2|20|21", b"3||",
                    b"21000", b"1|52|1", b"2|20|21", b"3||",
                    b"1|2|100", b"2|2|100", b"3|2|100",
                    b"3", b"4", b"5", b"1|200|300", b"2|400|500", b"7|6|200",
                ],
            )
            for server, port, config in (
                ("c", c_server[0], None), ("lisp", lisp.port, lisp.data / "postgresql.conf")
            ):
                report["results"][server]["psycopg"]["activity_hostname_reload"] = (
                    verify_activity_hostname_reload(port, config)
                )
                report["results"][server]["psycopg"]["application_name_defaults"] = (
                    verify_application_name_defaults(port, config)
                )
                report["results"][server]["psycopg"]["simple_query_transaction_boundaries"] = (
                    verify_simple_query_transaction_boundaries(port)
                )
                if not defer_startup_timeout:
                    report["results"][server]["psycopg"]["startup_packet_timeout"] = (
                        verify_startup_packet_timeout(port, config)
                    )
                try:
                    verify_catalog_invalidation(dsn(port))
                except (AssertionError, psycopg.Error):
                    result = {"status": "fail", "diagnostic": traceback.format_exc()}
                else:
                    result = {"status": "pass"}
                report["results"][server]["psycopg"]["catalog_invalidation"] = result
    finally:
        lisp.stop()
        log = lisp.root / "server.log"
        if log.exists():
            output.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(log, output / "pg-lisp-server.log")
        shutil.rmtree(lisp.root)


# Catalog listings with reproducible output on both engines. Keep psql's
# internal SQL in the trace and compare the separately redirected output.
PSQL_RENDERED_PARITY = (
    "show_function_definition",
    "show_lsn_wrapper_definition", "describe_lsn_arithmetic",
    "database_shared_description", "database_tablespace", "describe_function", "describe_function_signature",
    "describe_function_verbose", "describe_index_verbose", "describe_name_index_verbose", "describe_native_function_verbose",
    "describe_random_overloads", "describe_regexp_like", "describe_sequence", "describe_table",
    "describe_table_verbose", "describe_text_case_functions", "describe_to_regcollation", "describe_varbit_table",
    "describe_foreign_key_verbose", "describe_inet_table", "describe_inet_index",
    "describe_regcollation_table", "describe_xid_table",
    "describe_view_verbose", "describe_ordered_view_verbose", "describe_viewdef_overloads",
    "list_access_methods_verbose", "list_languages", "list_system_languages",
    "list_languages_verbose", "list_system_languages_verbose",
    "list_array_type_verbose", "list_bit_operator_class", "list_bit_operator_family_functions",
    "list_bit_operator_family_operators_verbose", "list_bit_operator_family_verbose",
    "list_c_collation_verbose", "list_catalog_schema_verbose", "list_default_collation",
    "list_inet_equality_operator_verbose", "list_text_prefix_operator_verbose",
    "list_inet_binary_operators_verbose", "list_inet_bigint_operators_verbose",
    "list_bigint_inet_addition_verbose",
    "list_integer_operator_family_functions_verbose",
    "list_integer_operator_family_operators_verbose",
    "list_boolean_operator_family_functions_verbose", "list_boolean_operator_family_operators_verbose",
    "list_bytea_operator_family_functions_verbose", "list_bytea_operator_family_operators_verbose",
    "list_oid_operator_family_functions_verbose", "list_oid_operator_family_operators_verbose",
    "list_unsigned64_operator_family_functions_verbose", "list_unsigned64_operator_family_operators_verbose",
    "list_uuid_operator_family_functions_verbose", "list_uuid_operator_family_operators_verbose",
    "list_float_operator_family_functions_verbose", "list_float_operator_family_operators_verbose",
    "list_numeric_operator_family_functions_verbose", "list_numeric_operator_family_operators_verbose",
    "list_time_operator_family_functions_verbose", "list_time_operator_family_operators_verbose",
    "list_timetz_operator_family_functions_verbose", "list_timetz_operator_family_operators_verbose",
    "list_interval_operator_family_functions_verbose", "list_interval_operator_family_operators_verbose",
    "list_jsonb_operator_family_functions_verbose", "list_jsonb_operator_family_operators_verbose",
    "list_array_operator_family_functions_verbose", "list_array_operator_family_operators_verbose",
    "list_datetime_operator_family_functions_verbose", "list_datetime_operator_family_operators_verbose",
    "list_network_operator_family_functions_verbose", "list_network_operator_family_operators_verbose",
    "describe_bit_comparators", "describe_bit_operator_routines",
    "list_oid_alias_array_verbose", "list_oid_alias_types_verbose",
    "list_posix_collation_verbose",
     "list_ucs_basic_collation_verbose",
     "list_json_casts",
     "list_json_casts_verbose",
     "list_jsonb_casts_verbose",
     "list_regcollation_casts_verbose",
     "describe_integer_to_boolean_cast",
     "describe_timestamptz_to_timetz_cast",
    "list_public_schema_verbose", "list_roles_verbose", "list_schemas",
    "list_system_role_grants", "list_system_roles_verbose", "list_tables_verbose", "list_tablespaces", "list_types_verbose",
    "list_varbit_operator_class_verbose", "list_varbit_operator_family_functions_verbose",
    "list_varbit_type", "list_views_verbose", "query", "routine_planner_support",
)


def verify_psql_rendered_parity(output, report):
    reference, candidate = (report["results"][server]["psql"] for server in ("c", "lisp"))
    for name, c_result in reference.items():
        lisp_result = candidate[name]
        statuses = {c_result["status"], lisp_result["status"]}
        if statuses == {"pass", "expected-error"}:
            lisp_result["status"] = "diagnostic-mismatch"
    for name in PSQL_RENDERED_PARITY:
        c_result, lisp_result = reference[name], candidate[name]
        if c_result["status"] != "pass" or lisp_result["status"] != "pass":
            continue
        filename = f"psql-{name}.out"
        c_output = (output / "c" / filename).read_bytes()
        lisp_output = (output / "lisp" / filename).read_bytes()
        lisp_result["rendered_parity"] = c_output == lisp_output
        if not lisp_result["rendered_parity"]:
            lisp_result["status"] = "output-mismatch"


def capture_peers(psql, output, report, peers):
    psql16 = report["versions"]["psql"].split()[2].startswith("16.")
    for server, port, restart in peers:
        evidence = output / server
        evidence.mkdir(parents=True, exist_ok=True)
        report["results"][server] = capture_server(psql, port, evidence, server=server, psql16=psql16)
        if restart:
            for driver, result in verify_client_reconnect(port, restart).items():
                report["results"][server][driver]["reconnect_after_restart"] = result
    verify_psql_rendered_parity(output, report)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--psql", required=True)
    parser.add_argument("--lisp-port", type=int)
    parser.add_argument("--c-port", type=int)
    parser.add_argument("--owned-c-bin", type=Path, help="start disposable servers and exercise crash reconnect")
    parser.add_argument("--require-parity", action="store_true",
                        help="fail if any pg-lisp client scenario fails")
    parser.add_argument("--defer-startup-timeout", action="store_true",
                        help="defer the owned-server authentication timeout scenario")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.owned_c_bin and (args.c_port or args.lisp_port):
        parser.error("use --owned-c-bin or supply both ports")
    if not args.owned_c_bin and not (args.c_port and args.lisp_port):
        parser.error("supply both ports or use --owned-c-bin")
    if args.defer_startup_timeout and not args.owned_c_bin:
        parser.error("--defer-startup-timeout requires --owned-c-bin")
    versions = {"psql": subprocess.check_output([args.psql, "--version"], text=True).strip(),
                "psycopg2": psycopg2.__version__, "psycopg": psycopg.__version__}
    assert psycopg2.__version__.split()[0] == "2.9.11" and psycopg.__version__ == "3.2.9", versions
    report = {"versions": versions, "results": {}}
    if args.defer_startup_timeout:
        report["deferred_scenarios"] = ["startup_packet_timeout"]
    require_test_disk_space(args.output)
    args.output.mkdir(parents=True, exist_ok=True)
    report_path = args.output / "report.json"
    try:
        if args.owned_c_bin:
            owned_client_capture(args.owned_c_bin, args.psql, args.output, report,
                                 defer_startup_timeout=args.defer_startup_timeout)
        else:
            capture_peers(args.psql, args.output, report, (("c", args.c_port, None), ("lisp", args.lisp_port, None)))
    finally:
        report_path.write_text(json.dumps(report, indent=2) + "\n")
        print(report_path)
    required_servers = ("c", "lisp") if args.require_parity else ("c",)
    for server in required_servers:
        results = [result for scenarios in report["results"][server].values()
                   for result in scenarios.values()]
        passed = sum(result["status"] == "pass" for result in results)
        expected_errors = sum(result["status"] == "expected-error" for result in results)
        print(f"{server}: {passed} successful scenarios, {expected_errors} expected diagnostics")
    failed = [
        f"{server}/{client}/{scenario}"
        for server in required_servers
        for client, scenarios in report["results"][server].items()
        for scenario, result in scenarios.items()
        if result["status"] not in ("pass", "expected-error")
    ]
    if failed:
        raise SystemExit("client scenarios failed: " + ", ".join(failed))


if __name__ == "__main__":
    main()
