"""Verify transactional catalog visibility and recovery over the SQL wire protocol."""

import argparse
import contextlib
from concurrent.futures import ThreadPoolExecutor
import json
import os
import random
import runpy
import shutil
import struct
import subprocess
import time
from pathlib import Path


fixture = runpy.run_path(str(Path(__file__).with_name("command-complete.py")))
OwnedLisp, Connection = fixture["OwnedLisp"], fixture["Connection"]
crash_during_statement = fixture["crash_during_statement"]

from parking_wire import RawConnection, WireError, explain_text
from binary_values import bind, cycle, frame, parse


def absent(connection, table):
    try:
        connection.query(f"SELECT id FROM {table}")
    except WireError as error:
        assert error.sqlstate == "42P01", error
    else:
        raise AssertionError(f"{table} is unexpectedly visible")


def verify_create(server):
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as observer:
        for table, outcome in (("abort_heap", "ROLLBACK"), ("commit_heap", "COMMIT")):
            writer.query("BEGIN")
            writer.query(f"CREATE TABLE {table} (id integer NOT NULL, value text)")
            writer.query(f"INSERT INTO {table} VALUES (42, 'private')")
            assert writer.query(f"SELECT id, value FROM {table}") == [["42", "private"]]
            absent(observer, table)
            writer.query(outcome)
        verify_committed(observer)


def verify_committed(connection):
    absent(connection, "abort_heap")
    absent(connection, "drop_heap")
    assert connection.query("SELECT id, value FROM commit_heap") == [["42", "private"]]


def verify_and_commit_language_acl(port):
    acls = "SELECT lanacl FROM pg_catalog.pg_language WHERE lanname IN ('plpgsql', 'sql') ORDER BY lanname"
    privileges = (
        "SELECT has_language_privilege('p13_language_reader', 'sql', 'USAGE'), "
        "has_language_privilege('p13_language_reader', 'sql', 'USAGE WITH GRANT OPTION')"
    )
    initial = [[None], [None]]
    granted = [["{=U/postgres,postgres=U/postgres,p13_language_reader=U*/postgres}"]] * 2
    with contextlib.closing(Connection(port)) as writer, contextlib.closing(Connection(port)) as observer:
        writer.query("CREATE ROLE p13_language_reader")
        writer.query("CREATE ROLE p13_language_member LOGIN")
        writer.query("CREATE ROLE p13_language_delegate")
        writer.query("GRANT p13_language_reader TO p13_language_member")
        assert writer.query(acls) == initial
        writer.query("BEGIN")
        try:
            writer.query("GRANT USAGE ON LANGUAGE sql, plpgsql TO p13_language_reader WITH GRANT OPTION")
            writer.query("GRANT USAGE ON LANGUAGE sql TO CURRENT_USER GRANTED BY SESSION_USER")
            assert writer.query(acls) == granted
            assert observer.query(acls) == initial
            writer.query("SAVEPOINT language_grant")
            writer.query(
                "GRANT USAGE ON LANGUAGE sql TO p13_language_delegate "
                "WITH GRANT OPTION GRANTED BY p13_language_reader"
            )
            result = cycle(writer, [
                parse("REVOKE GRANT OPTION FOR USAGE ON LANGUAGE sql FROM p13_language_reader RESTRICT"),
                bind(), frame(b"E", bytes(5)),
            ], with_message=True)
            assert result == [(b"E", "2BP01", "dependent privileges exist")], result
            writer.query("ROLLBACK TO language_grant")
            writer.query(
                "GRANT USAGE ON LANGUAGE sql TO p13_language_delegate "
                "WITH GRANT OPTION GRANTED BY p13_language_reader"
            )
            assert writer.query(acls)[1] == [
                "{=U/postgres,postgres=U/postgres,p13_language_reader=U*/postgres,"
                "p13_language_delegate=U*/p13_language_reader}"
            ]
            writer.query("REVOKE GRANT OPTION FOR ALL PRIVILEGES ON LANGUAGE sql FROM p13_language_reader CASCADE")
            writer.query("REVOKE USAGE ON LANGUAGE sql FROM PUBLIC")
            assert writer.query(privileges) == [["t", "f"]]
            assert writer.query(acls) == [granted[0], ["{postgres=U/postgres,p13_language_reader=U/postgres}"]]
            writer.query("ROLLBACK TO language_grant")
            assert writer.query(privileges) == [["t", "t"]]
            assert writer.query(acls) == granted
        finally:
            writer.query("ROLLBACK")
        assert writer.query(acls) == initial
        assert writer.query(privileges) == [["t", "f"]]

        writer.query("BEGIN READ ONLY")
        try:
            result = cycle(writer, [
                parse("GRANT USAGE ON LANGUAGE sql TO p13_language_reader"), bind(), frame(b"E", bytes(5)),
            ], with_message=True)
            assert result == [(b"E", "25006", "cannot execute GRANT in a read-only transaction")], result
        finally:
            writer.query("ROLLBACK")
        for sql, state, message in (
            ("GRANT EXECUTE ON LANGUAGE sql TO p13_language_reader", "0LP01",
             "invalid privilege type EXECUTE for language"),
            ("GRANT USAGE ON LANGUAGE c TO p13_language_reader", "42809", 'language "c" is not trusted'),
            ("GRANT USAGE ON LANGUAGE missing_language TO p13_language_reader", "42704",
             'language "missing_language" does not exist'),
            ("GRANT USAGE ON LANGUAGE sql TO PUBLIC WITH GRANT OPTION", "0LP01",
             "grant options can only be granted to roles"),
        ):
            result = cycle(writer, [parse(sql), bind(), frame(b"E", bytes(5))], with_message=True)
            assert result == [(b"E", state, message)], result
        assert writer.query(acls) == initial

        writer.query("REVOKE USAGE ON LANGUAGE sql FROM p13_language_reader")
        assert writer.query(acls) == [[None], ["{=U/postgres,postgres=U/postgres}"]]
        result = cycle(writer, [
            parse("GRANT USAGE ON LANGUAGE sql TO p13_language_reader WITH GRANT OPTION"),
            bind(), frame(b"E", bytes(5)),
        ])
        assert result == [], result
        writer.query("BEGIN")
        writer.query("REVOKE USAGE ON LANGUAGE sql FROM PUBLIC")
        writer.query("REVOKE USAGE ON LANGUAGE plpgsql FROM PUBLIC, postgres")
        writer.query("COMMIT")
        verify_persisted_language_acl(observer)
        assert cycle(observer, [
            parse("SELECT lanacl FROM pg_catalog.pg_language WHERE lanname = 'sql'"),
            bind((), results=(1,)), frame(b"E", bytes(5)),
        ]) == [(b"E", "42883")]


def verify_persisted_language_acl(connection):
    assert connection.query(
        "SELECT lanacl FROM pg_catalog.pg_language WHERE lanname IN ('plpgsql', 'sql') ORDER BY lanname"
    ) == [["{}"], ["{postgres=U/postgres,p13_language_reader=U*/postgres}"]]
    assert connection.query(
        "SELECT has_language_privilege('p13_language_reader','sql','USAGE WITH GRANT OPTION'), "
        "has_language_privilege('p13_language_member','sql','USAGE'), "
        "has_language_privilege('p13_language_reader','plpgsql','USAGE'), "
        "has_language_privilege('public','sql','USAGE')"
    ) == [["t", "t", "f", "f"]]


def verify_language_delegation_login(port, *, scoped=True):
    with contextlib.closing(RawConnection(port, user="p13_language_member")) as grantor:
        with contextlib.closing(Connection(port)) as observer:
            grant = "GRANT USAGE ON LANGUAGE sql TO p13_language_delegate"
            revoke = "REVOKE USAGE ON LANGUAGE sql FROM p13_language_delegate"
            acl = "SELECT lanacl::text FROM pg_language WHERE lanname = 'sql'"
            grantor.query(grant)
            assert observer.query(acl) == [[
                "{postgres=U/postgres,p13_language_reader=U*/postgres,"
                "p13_language_delegate=U/p13_language_reader}"
            ]]
            grantor.query("BEGIN")
            grantor.query("SAVEPOINT delegated_revoke")
            assert cycle(grantor, [parse(revoke), bind(), frame(b"E", bytes(5))]) == []
            grantor.query("ROLLBACK TO delegated_revoke")
            grantor.query("RELEASE delegated_revoke")
            grantor.query(revoke)
            grantor.query("COMMIT")
            verify_persisted_language_acl(observer)
            if scoped:
                assert cycle(grantor, [parse("CREATE TABLE out_of_scope (id integer)")]) == [
                    (b"E", "42501")
                ]
                statement = b"delegation_before_revocation"
                assert cycle(grantor, [parse(grant, name=statement)]) == []
                observer.query(
                    "REVOKE GRANT OPTION FOR USAGE ON LANGUAGE sql FROM p13_language_reader"
                )
                try:
                    assert cycle(grantor, [
                        bind(statement=statement), frame(b"E", bytes(5)),
                    ]) == [(b"E", "42501")]
                finally:
                    observer.query(
                        "GRANT USAGE ON LANGUAGE sql TO p13_language_reader WITH GRANT OPTION"
                    )
                verify_persisted_language_acl(observer)


def committed_role_memberships(connection):
    return connection.query(
        "SELECT m.oid, m.admin_option, m.inherit_option, m.set_option "
        "FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member "
        "WHERE r.rolname = 'p13_replay_member'"
    )


def verify_role_membership_commit(server):
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as observer:
        writer.query("BEGIN")
        writer.query("CREATE ROLE p13_replay_group")
        writer.query("CREATE ROLE p13_replay_member NOINHERIT")
        writer.query("GRANT p13_replay_group TO p13_replay_member WITH ADMIN TRUE, INHERIT TRUE, SET FALSE")
        staged = committed_role_memberships(writer)
        assert len(staged) == 1 and staged[0][1:] == ["t", "t", "f"], staged
        assert committed_role_memberships(observer) == []
        writer.query("COMMIT")
        assert committed_role_memberships(observer) == staged
        return staged


def verify_role_membership_write_boundary(server):
    execute = frame(b"E", bytes(5))
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE p13_role_write_boundary (id integer)")
        grant = "GRANT p13_replay_group TO p13_replay_member WITH SET TRUE"
        for statements in (
            (grant, "INSERT INTO p13_role_write_boundary VALUES (1)"),
            ("INSERT INTO p13_role_write_boundary VALUES (1)", grant),
            ("CREATE TABLE p13_role_queued_catalog (id integer)", grant),
        ):
            frames = [message for sql in statements for message in (parse(sql), bind(), execute)]
            result = cycle(connection, frames)
            assert result == [(b"E", "0A000")], (statements, result)
            assert connection.query("SELECT * FROM p13_role_write_boundary") == []
            absent(connection, "p13_role_queued_catalog")
            assert committed_role_memberships(connection)[0][1:] == ["t", "t", "f"]
        connection.query("DROP TABLE p13_role_write_boundary")


def verify_drop(server):
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as observer:
        writer.query("CREATE TABLE drop_heap (id integer)")
        writer.query("CREATE INDEX drop_heap_ix ON drop_heap(id)")
        writer.query("INSERT INTO drop_heap VALUES (1)")
        catalog = "SELECT relname FROM pg_class WHERE relname IN ('drop_heap', 'drop_heap_ix') ORDER BY relname"
        writer.query("BEGIN")
        writer.query("UPDATE drop_heap SET id = 2")
        writer.query("DROP TABLE drop_heap")
        assert writer.query(catalog) == []
        assert observer.query(catalog) == [["drop_heap"], ["drop_heap_ix"]]
        writer.query("ROLLBACK")
        assert observer.query("SELECT id FROM drop_heap") == [["1"]]

        writer.query("BEGIN")
        writer.query("UPDATE drop_heap SET id = 3")
        writer.query("DROP TABLE drop_heap")
        writer.query("COMMIT")
        absent(observer, "drop_heap")
        assert observer.query(catalog) == []


def verify_indexes(server):
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as observer:
        writer.query("CREATE TABLE index_heap (id integer NOT NULL)")
        writer.query("INSERT INTO index_heap VALUES (1)")
        catalog = "SELECT relname FROM pg_class WHERE relname IN ('discard_ix', 'keep_ix') ORDER BY relname"
        writer.query("BEGIN")
        writer.query("INSERT INTO index_heap VALUES (2)")
        writer.query("CREATE UNIQUE INDEX keep_ix ON index_heap(id)")
        writer.query("INSERT INTO index_heap VALUES (3)")
        writer.query("CREATE INDEX discard_ix ON index_heap(id)")
        writer.query("DROP INDEX discard_ix")
        assert writer.query(catalog) == [["keep_ix"]]
        assert observer.query(catalog) == []
        writer.query("COMMIT")
        assert observer.query(catalog) == [["keep_ix"]]

        writer.query("BEGIN")
        writer.query("DROP INDEX keep_ix")
        assert writer.query(catalog) == []
        assert observer.query(catalog) == [["keep_ix"]]
        writer.query("ROLLBACK")
        verify_committed_index(observer)


def verify_committed_index(connection):
    assert connection.query("SELECT id FROM index_heap ORDER BY id") == [["1"], ["2"], ["3"]]
    for value in (1, 2, 3):
        try:
            connection.query(f"INSERT INTO index_heap VALUES ({value})")
        except WireError as error:
            assert error.sqlstate == "23505", error
        else:
            raise AssertionError(f"committed unique index missed {value}")


def verify_constraint_indexes(server):
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as observer:
        writer.query("BEGIN")
        writer.query("CREATE TABLE constrained_heap (id integer PRIMARY KEY, "
                     "email text UNIQUE, tenant integer, slot integer, "
                     "CONSTRAINT tenant_slot UNIQUE (tenant, slot))")
        writer.query("INSERT INTO constrained_heap VALUES (1, 'example', 3, 4)")
        absent(observer, "constrained_heap")
        writer.query("COMMIT")
        verify_committed_constraints(observer)

        writer.query("BEGIN")
        writer.query("CREATE TABLE discarded_keys (id integer, PRIMARY KEY (id))")
        writer.query("INSERT INTO discarded_keys VALUES (1)")
        try:
            writer.query("INSERT INTO discarded_keys VALUES (1)")
        except WireError as error:
            assert error.sqlstate == "23505", error
        else:
            raise AssertionError("private primary key allowed a duplicate")
        writer.query("ROLLBACK")
        absent(observer, "discarded_keys")


def verify_committed_constraints(connection):
    assert connection.query("SELECT id FROM constrained_heap") == [["1"]]
    for values, state in (
        ("1, 'distinct', 5, 6", "23505"),
        ("2, 'example', 5, 6", "23505"),
        ("2, 'distinct', 3, 4", "23505"),
        ("NULL, 'distinct', 5, 6", "23502"),
    ):
        try:
            connection.query(f"INSERT INTO constrained_heap VALUES ({values})")
        except WireError as error:
            assert error.sqlstate == state, error
        else:
            raise AssertionError(f"constraint allowed ({values})")


def verify_implicit_catalog_block(connection):
    connection.query(
        "CREATE TABLE implicit_heap (id integer PRIMARY KEY); "
        "INSERT INTO implicit_heap VALUES (8); "
        "TRUNCATE implicit_heap; "
        "INSERT INTO implicit_heap VALUES (9); "
        "CREATE INDEX implicit_ix ON implicit_heap (id)"
    )
    assert connection.query("SELECT id FROM implicit_heap") == [["9"]]

    for sql, state in (
        ("CREATE TABLE implicit_abort (id integer PRIMARY KEY); "
         "INSERT INTO implicit_abort VALUES (1), (1)", "23505"),
        ("DROP INDEX implicit_ix; DROP TABLE implicit_heap; "
         "SELECT id FROM implicit_heap", "42P01"),
        ("TRUNCATE implicit_heap; INSERT INTO implicit_heap VALUES (1), (1)", "23505"),
    ):
        try:
            connection.query(sql)
        except WireError as error:
            assert error.sqlstate == state, error
        else:
            raise AssertionError("implicit catalog block succeeded")
    absent(connection, "implicit_abort")
    assert connection.query("SELECT id FROM implicit_heap") == [["9"]]
    assert connection.query("SELECT relname FROM pg_class WHERE relname = 'implicit_ix'") == [
        ["implicit_ix"]
    ]


def verify_expression_index(connection):
    connection.query("CREATE TABLE expression_heap (id integer, label text, active integer)")
    connection.query("INSERT INTO expression_heap VALUES (1, 'Alpha', 1), "
                     "(2, 'ALPHA', 0), (3, 'ALPHA', NULL)")
    connection.query("CREATE UNIQUE INDEX expression_ix ON expression_heap (lower(label)) WHERE active = 1")
    assert connection.query("SELECT indnkeyatts, indkey FROM pg_index "
                            "WHERE indexrelid = (SELECT oid FROM pg_class "
                            "WHERE relname = 'expression_ix')") == [["1", "0"]]
    assert connection.query("SELECT id FROM expression_heap WHERE lower(label) = 'alpha' "
                            "ORDER BY id") == [["1"], ["2"], ["3"]]
    assert connection.query("SELECT id FROM expression_heap ORDER BY id LIMIT 1") == [["1"]]
    for sql, state in (
        ("INSERT INTO expression_heap VALUES (4, 'alpha', 1)", "23505"),
        ("UPDATE expression_heap SET active = 1 WHERE id = 2", "23505"),
    ):
        try:
            connection.query(sql)
        except WireError as error:
            assert error.sqlstate == state, error
        else:
            raise AssertionError(f"partial unique index accepted {sql!r}")
    connection.query("INSERT INTO expression_heap VALUES (4, 'alpha', 1) ON CONFLICT DO NOTHING")
    connection.query("UPDATE expression_heap SET active = 0 WHERE id = 1")
    connection.query("UPDATE expression_heap SET active = 1 WHERE id = 2")
    connection.query("UPDATE expression_heap SET label = 'Beta' WHERE id = 2")
    connection.query("UPDATE expression_heap SET active = 1 WHERE id = 3")
    connection.query("CREATE UNIQUE INDEX expression_partial_plain ON expression_heap (id) WHERE active = 1")
    try:
        connection.query("INSERT INTO expression_heap VALUES (6, 'Other', 0) ON CONFLICT (id) DO NOTHING")
    except WireError as error:
        assert error.sqlstate == "42P10", error
    else:
        raise AssertionError("a partial index was inferred for an unconditional target")
    connection.query("CREATE UNIQUE INDEX expression_parenthesized_plain ON expression_heap ((id))")
    connection.query("INSERT INTO expression_heap VALUES (2, 'Other', 0) ON CONFLICT (id) DO NOTHING")
    assert connection.query("SELECT label FROM expression_heap WHERE id = 2") == [["Beta"]]
    connection.query("BEGIN")
    connection.query("CREATE INDEX expression_rollback ON expression_heap ((id + 1)) WHERE active = 1")
    connection.query("ROLLBACK")
    connection.query("CREATE TABLE numeric_index_heap (id integer, amount numeric)")
    connection.query("INSERT INTO numeric_index_heap VALUES (7, 1.2)")
    connection.query("CREATE UNIQUE INDEX numeric_index_ix ON numeric_index_heap (id) "
                     "WHERE amount = ANY ('{1.2,3.4}')")
    verify_restored_expression_index(connection)


def verify_restored_expression_index(connection):
    assert connection.query("SELECT id FROM expression_heap WHERE active = 1 ORDER BY id") == [["2"], ["3"]]
    assert connection.query("SELECT relname FROM pg_class WHERE relname = 'expression_rollback'") == []
    try:
        connection.query("INSERT INTO expression_heap VALUES (5, 'BETA', 1)")
    except WireError as error:
        assert error.sqlstate == "23505", error
    else:
        raise AssertionError("expression index missed the updated key")
    try:
        connection.query("INSERT INTO numeric_index_heap VALUES (7, 3.4)")
    except WireError as error:
        assert error.sqlstate == "23505", error
    else:
        raise AssertionError("numeric-array predicate missed a conflicting row")


def verify_expression_index_plan(connection):
    connection.query("CREATE TABLE expression_plan (id integer, label text, active integer)")
    for start in range(0, 1200, 200):
        values = ", ".join(
            f"({row}, 'Label{row % 600}', {int(row < 600)})"
            for row in range(start, start + 200)
        )
        connection.query("INSERT INTO expression_plan VALUES " + values)
    connection.query(
        "CREATE UNIQUE INDEX expression_plan_ix ON expression_plan (lower(label)) "
        "WHERE active > 0 AND id IS NOT NULL"
    )
    connection.query("ANALYZE expression_plan")
    probe = "SELECT id FROM expression_plan WHERE lower(label) = 'label7'"
    for qualifying in (probe + " AND active > 0 AND id IS NOT NULL",
                       probe + " AND active >= 1 AND id >= 0",
                       probe + " AND active = 1 AND id >= 0"):
        assert "Index Scan using expression_plan_ix" in explain_text(connection, "EXPLAIN " + qualifying)
        assert connection.query(qualifying) == [["7"]]
    for query in (probe, probe + " AND (active = 0 OR active = 1)",
                  probe + " AND active >= 0 AND id >= 0"):
        assert "expression_plan_ix" not in explain_text(connection, "EXPLAIN " + query)
        assert sorted(connection.query(query)) == [["607"], ["7"]]
    statement = b"expression_parameter"
    parsed = cycle(connection, [
        parse("SELECT id FROM expression_plan WHERE lower(label) = $1 "
              "AND active = $2 AND id >= 0", (25, 23), name=statement)
    ], with_message=True)
    assert parsed == [], parsed
    for parameter, expected in ((b"1", [7]), (b"0", [607]), (None, [])):
        messages = cycle(connection, [
            bind((b"label7", parameter), statement=statement), frame(b"E", bytes(5))
        ])
        assert all(message[0] != b"E" for message in messages), messages
        assert [int(body[6:]) for kind, body in messages if kind == b"D"] == expected
    connection.query("DROP INDEX expression_plan_ix")
    connection.query(
        "CREATE UNIQUE INDEX expression_composite_ix ON expression_plan (active, lower(label)) "
        "WHERE id IS NOT NULL"
    )
    query = probe + " AND active = 1 AND id >= 0"
    assert "Index Scan using expression_composite_ix" in explain_text(connection, "EXPLAIN " + query)
    assert connection.query(query) == [["7"]]


def verify_crash_boundary(server, point, table, committed):
    with contextlib.closing(Connection(server.port)) as writer:
        writer.query("BEGIN")
        writer.query(f"CREATE TABLE {table} (id integer)")
        writer.query(f"INSERT INTO {table} VALUES (7)")
        crash_during_statement(server, writer, point, "COMMIT")
    server.start()
    with contextlib.closing(Connection(server.port)) as reader:
        if committed:
            assert reader.query(f"SELECT id FROM {table}") == [["7"]]
        else:
            absent(reader, table)


def verify_view_transaction_visibility(port):
    with contextlib.closing(Connection(port)) as writer, contextlib.closing(
        Connection(port)
    ) as reader:
        writer.query("CREATE TABLE view_tx_base (seed int)")
        writer.query("INSERT INTO view_tx_base VALUES (1), (2), (3)")
        expected = writer.query("SELECT seed + 1 FROM view_tx_base WHERE seed > 1 ORDER BY 1")
        catalog = (
            "SELECT relname FROM pg_class WHERE relname IN ('view_tx','view_tx_child') "
            "ORDER BY relname"
        )
        present = [["view_tx"], ["view_tx_child"]]
        for outcome in ("ROLLBACK", "COMMIT"):
            writer.query("BEGIN")
            writer.query("CREATE VIEW view_tx (id) AS SELECT seed FROM view_tx_base WHERE seed > 1")
            writer.query("CREATE VIEW view_tx_child (id) AS SELECT id + 1 FROM view_tx")
            assert writer.query("SELECT id FROM view_tx_child ORDER BY id") == expected
            assert reader.query(catalog) == []
            absent(reader, "view_tx_child")
            writer.query(outcome)
        assert reader.query(catalog) == present
        assert reader.query("SELECT id FROM view_tx_child ORDER BY id") == expected

        for outcome in ("ROLLBACK", "COMMIT"):
            writer.query("BEGIN")
            writer.query("DROP VIEW view_tx CASCADE")
            assert writer.query(catalog) == []
            assert reader.query(catalog) == present
            writer.query(outcome)
            if outcome == "ROLLBACK":
                assert reader.query("SELECT id FROM view_tx_child ORDER BY id") == expected
        assert reader.query(catalog) == []
        absent(reader, "view_tx_child")
        absent(reader, "view_tx")


def verify_view_read_only_and_acyclic(port):
    with contextlib.closing(Connection(port)) as reader:
        reader.query("CREATE TABLE view_guard_base (id int)")
        reader.query("INSERT INTO view_guard_base VALUES (7)")
        reader.query("CREATE VIEW view_guard AS SELECT id FROM view_guard_base")
        reader.query("CREATE VIEW view_guard_child AS SELECT id FROM view_guard")
        for sql, sqlstate in (
            ("CREATE OR REPLACE VIEW view_guard AS SELECT id FROM view_guard_child", "42P17"),
            ("INSERT INTO view_guard VALUES (8)", "42809"),
            ("UPDATE view_guard SET id = 8", "42809"),
            ("DELETE FROM view_guard", "42809"),
            ("TRUNCATE view_guard", "42809"),
        ):
            try:
                reader.query(sql)
            except WireError as error:
                assert error.sqlstate == sqlstate, error
            else:
                raise AssertionError(f"unexpectedly accepted: {sql}")
        assert reader.query("SELECT id FROM view_guard_child") == [["7"]]
        assert reader.query("SELECT id FROM view_guard_base") == [["7"]]


def verify_view_definition_context(port, *, create=False):
    with contextlib.closing(Connection(port)) as reader:
        if create:
            reader.query("SET TIME ZONE 'UTC'")
            reader.query(
                "CREATE VIEW view_typed_temporal_array AS SELECT "
                "'[0:1]={\"2000-01-01 00:00:00\",NULL}'::timestamptz[] AS instants"
            )
            reader.query(
                "CREATE VIEW view_definition_context AS "
                "SELECT * FROM (SELECT '2000-01-01 00:00:00'::timestamptz AS instant) AS logged"
            )
            reader.query("CREATE TABLE view_temporal_source (instant timestamptz)")
            reader.query("INSERT INTO view_temporal_source VALUES ('2000-01-01 00:00:00+00')")
            reader.query(
                "CREATE VIEW view_implicit_context AS SELECT instant FROM view_temporal_source "
                "WHERE instant = '2000-01-01 00:00:00'"
            )
            reader.query(
                "CREATE VIEW view_array_context AS SELECT instant FROM view_temporal_source "
                "WHERE instant = ANY ('{2000-01-01 00:00:00}')"
            )
            reader.query(
                "CREATE VIEW view_union_context AS SELECT '2000-01-01 00:00:00' AS instant "
                "UNION ALL SELECT '2000-01-02 00:00:00+00'::timestamptz"
            )
            reader.query("SET search_path = pg_catalog")
            reader.query("DROP VIEW IF EXISTS view_definition_context")
        reader.query("SET TIME ZONE 'America/New_York'")
        array_test = (
            "SELECT instants[0] = '2000-01-01 00:00:00+00'::timestamptz, "
            "instants[1] IS NULL FROM "
        )
        assert reader.query(array_test + "public.view_typed_temporal_array") == [["t", "t"]]
        if create:
            reader.query("SET search_path = public")
            definition = reader.query(
                "SELECT pg_get_viewdef(oid) FROM pg_catalog.pg_class "
                "WHERE relname = 'view_typed_temporal_array'"
            )[0][0]
            reader.query("CREATE VIEW view_temporal_array_copy AS " + definition)
            assert reader.query(array_test + "view_temporal_array_copy") == [["t", "t"]]
        assert reader.query(
            "SELECT instant = '2000-01-01 00:00:00+00'::timestamptz "
            "FROM public.view_definition_context"
        ) == [["t"]]
        assert reader.query("SELECT count(*) FROM public.view_implicit_context") == [["1"]]
        assert reader.query("SELECT count(*) FROM public.view_array_context") == [["1"]]
        assert reader.query(
            "SELECT count(*) FROM public.view_union_context "
            "WHERE instant = '2000-01-01 00:00:00+00'::timestamptz"
        ) == [["1"]]
        statement = b"view_context_parameter"
        assert cycle(reader, [
            parse("SELECT count(*) FROM public.view_implicit_context WHERE instant = $1",
                  (1184,), name=statement),
        ], with_message=True) == []
        for instant, expected in ((b"2000-01-01 00:00:00+00", 1), (None, 0)):
            messages = cycle(reader, [bind((instant,), statement=statement), frame(b"E", bytes(5))])
            assert all(kind != b"E" for kind, _ in messages), messages
            assert [int(body[6:]) for kind, body in messages if kind == b"D"] == [expected]


def verify_whole_row_view_definition(port, *, create=False, duplicate_roundtrip=True):
    with contextlib.closing(Connection(port)) as reader:
        if create:
            reader.query("CREATE TABLE view_row_source (id int, payload int, expendable int)")
            reader.query("INSERT INTO view_row_source VALUES (1, 2, 3)")
            reader.query(
                "CREATE VIEW view_whole_row AS SELECT id, row_to_json(view_row_source) AS doc "
                "FROM view_row_source"
            )
            reader.query(
                "CREATE VIEW view_derived_row AS SELECT row_to_json(d) AS doc "
                "FROM (SELECT id, payload FROM view_row_source) AS d"
            )
            reader.query("CREATE VIEW view_record_target AS SELECT view_row_source AS rec FROM view_row_source")
            reader.query(
                "CREATE VIEW view_duplicate_row AS SELECT a.n, d.tag, row_to_json(d) AS doc "
                "FROM (SELECT 1 AS n UNION ALL SELECT 2) AS a "
                "LEFT JOIN (SELECT id AS key, id + 10 AS key, payload AS tag "
                "FROM view_row_source UNION ALL SELECT NULL::int, NULL::int, NULL::int) "
                "AS d ON a.n = 1"
            )
            reader.query(
                "CREATE VIEW view_selected_row_field AS "
                "SELECT (view_row_source).expendable AS field, "
                "(SELECT (view_row_source).expendable) AS outer_field FROM view_row_source"
            )
            reader.query("ALTER TABLE view_row_source RENAME COLUMN id TO renamed")
            reader.query("ALTER TABLE view_row_source ADD COLUMN r0_1 int DEFAULT 5")
            reader.query("ALTER TABLE view_row_source RENAME COLUMN expendable TO unwanted")
            assert reader.query("SELECT field, outer_field FROM view_selected_row_field") == [["3", "3"]]
            try:
                reader.query("ALTER TABLE view_row_source DROP COLUMN unwanted")
            except WireError as error:
                assert error.sqlstate == "2BP01", error
            else:
                raise AssertionError("dropped a field explicitly selected from a whole row")
            reader.query("DROP VIEW view_selected_row_field")
            reader.query("ALTER TABLE view_row_source DROP COLUMN unwanted")
        for name, expected in (
            ("view_whole_row", {"renamed": 1, "payload": 2, "r0_1": 5}),
            ("view_derived_row", {"id": 1, "payload": 2}),
        ):
            assert json.loads(reader.query(f"SELECT doc FROM {name}")[0][0]) == expected
            definition = reader.query(
                f"SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = '{name}'"
            )[0][0]
            reader.query(f"CREATE VIEW view_row_copy AS {definition}")
            assert reader.query(f"SELECT * FROM {name}") == reader.query("SELECT * FROM view_row_copy")
            reader.query("DROP VIEW view_row_copy")
        for name, suffix in (("view_record_target", ""), ("view_duplicate_row", " ORDER BY n, tag NULLS LAST")):
            original = reader.query(f"SELECT * FROM {name}" + suffix)
            if name == "view_duplicate_row":
                assert original == [
                    ["1", "2", '{"key":1,"key":11,"tag":2}'],
                    ["1", None, '{"key":null,"key":null,"tag":null}'],
                    ["2", None, None],
                ]
                if not duplicate_roundtrip:
                    # C's deparser disambiguates the field aliases on recreation.
                    continue
            definition = reader.query(
                f"SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = '{name}'"
            )[0][0]
            reader.query(f"CREATE VIEW view_row_copy AS {definition}")
            assert reader.query("SELECT * FROM view_row_copy" + suffix) == original
            if create and name == "view_duplicate_row":
                reader.query("ALTER TABLE view_row_source RENAME COLUMN renamed TO renamed_again")
                emitted = reader.query(
                    "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_row_copy'"
                )[0][0]
                reader.query("CREATE VIEW view_row_copy_again AS " + emitted)
                assert reader.query("SELECT * FROM view_row_copy_again" + suffix) == original
                reader.query("DROP VIEW view_row_copy_again")
                reader.query("ALTER TABLE view_row_source RENAME COLUMN renamed_again TO renamed")
            reader.query("DROP VIEW view_row_copy")


def verify_view_sequence_dependencies(port, *, create=False, race=False):
    with contextlib.closing(Connection(port)) as reader:
        if create:
            reader.query("CREATE SEQUENCE view_sequence_source")
            reader.query("CREATE VIEW view_sequence AS SELECT nextval('view_sequence_source') AS number")
            assert reader.query("SELECT number FROM view_sequence") == [["1"]]
            reader.query("CREATE VIEW view_currval AS SELECT currval('view_sequence_source') AS number")
            assert reader.query("SELECT number FROM view_currval") == [["1"]]
            reader.query("CREATE VIEW view_setval AS SELECT setval('view_sequence_source', 5) AS number")
            assert reader.query("SELECT number FROM view_setval") == [["5"]]
            reader.query("CREATE SEQUENCE view_sequence_late")
            reader.query(
                "CREATE VIEW view_late_sequence AS "
                "SELECT nextval('view_sequence_late'::text) AS number"
            )
            reader.query("DROP SEQUENCE view_sequence_late")
            reader.query("CREATE SEQUENCE view_sequence_late START WITH 40")
            assert reader.query("SELECT number FROM view_late_sequence") == [["40"]]
        try:
            reader.query("DROP SEQUENCE view_sequence_source")
        except WireError as error:
            assert error.sqlstate == "2BP01", error
        else:
            raise AssertionError("dropped a sequence bound by a view")
        definition = reader.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_sequence'"
        )[0][0]
        reader.query(f"CREATE VIEW view_sequence_copy AS {definition}")
        reader.query("DROP VIEW view_sequence")
        if create:
            reader.query("DROP VIEW view_currval, view_setval")
        try:
            reader.query("DROP SEQUENCE view_sequence_source")
        except WireError as error:
            assert error.sqlstate == "2BP01", error
        else:
            raise AssertionError("the recreated view lost its sequence dependency")
        reader.query(f"CREATE VIEW view_sequence AS {definition}")
        reader.query("DROP VIEW view_sequence_copy")
        if race:
            reader.query("CREATE SEQUENCE view_sequence_race")
            reader.query("BEGIN")
            reader.query("CREATE VIEW view_racing_sequence AS SELECT nextval('view_sequence_race')")
            with contextlib.closing(Connection(port)) as concurrent:
                concurrent.query("DROP SEQUENCE view_sequence_race")
                concurrent.query("CREATE SEQUENCE view_sequence_race")
            try:
                reader.query("COMMIT")
            except WireError as error:
                assert error.sqlstate == "40001", error
            else:
                raise AssertionError("view commit accepted a replaced sequence")


def verify_view_nonsequence_dependencies(port, *, create=False, race=False):
    with contextlib.closing(Connection(port)) as reader:
        if create:
            reader.query("CREATE TABLE view_sequence_table (id int)")
            reader.query("CREATE TABLE view_index_owner (id int)")
            reader.query("CREATE INDEX view_sequence_index ON view_index_owner (id)")
            reader.query("CREATE VIEW view_table_regclass AS SELECT nextval('view_sequence_table') AS n")
            reader.query("CREATE VIEW view_index_regclass AS SELECT nextval('view_sequence_index') AS n")
            reader.query("CREATE INDEX view_sequence_drop_ix ON view_index_owner (id)")
            reader.query("CREATE VIEW view_index_direct_drop AS SELECT nextval('view_sequence_drop_ix') AS n")
            reader.query("DROP INDEX view_sequence_drop_ix CASCADE")
            absent(reader, "view_index_direct_drop")
            reader.query("CREATE TABLE view_constraint_owner (id int CONSTRAINT view_backing UNIQUE)")
            reader.query("CREATE VIEW view_constraint_regclass AS SELECT nextval('view_backing') AS n")
            reader.query("CREATE INDEX view_sequence_rename_ix ON view_index_owner (id)")
            reader.query("CREATE VIEW view_index_rename_ref AS SELECT nextval('view_sequence_rename_ix') AS n")
            reader.query("ALTER INDEX view_sequence_rename_ix RENAME TO view_sequence_renamed_ix")
            reader.query("CREATE SEQUENCE view_sequence_rename_ix START WITH 9")
            definition = reader.query(
                "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_index_rename_ref'"
            )[0][0]
            reader.query("CREATE VIEW view_index_renamed_copy AS " + definition)
            reader.query("DROP VIEW view_index_rename_ref")
            assert reader.query("SELECT nextval('view_sequence_rename_ix')") == [["9"]]
            reader.query("CREATE SEQUENCE view_numeric_oid_source")
            oid = reader.query("SELECT oid FROM pg_class WHERE relname = 'view_numeric_oid_source'")[0][0]
            reader.query(f"CREATE VIEW view_numeric_oid AS SELECT nextval('{oid}') AS n")
            assert reader.query("SELECT n FROM view_numeric_oid") == [["1"]]
            system_oid = reader.query("SELECT oid FROM pg_class WHERE relname = 'pg_class'")[0][0]
            reader.query(f"CREATE VIEW view_system_regclass AS SELECT nextval('{system_oid}') AS n")
            definition = reader.query(
                "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_system_regclass'"
            )[0][0]
            reader.query("CREATE VIEW view_system_regclass_copy AS " + definition)
            reader.query('CREATE SEQUENCE "123"')
            reader.query("CREATE VIEW view_numeric_oid_missing AS SELECT nextval('123') AS n")
            reader.query('DROP SEQUENCE "123"')
        for statement, state in (
            ("SELECT n FROM view_table_regclass", "42809"),
            ("SELECT n FROM view_index_regclass", "42809"),
            ("DROP TABLE view_sequence_table", "2BP01"),
            ("DROP INDEX view_sequence_index", "2BP01"),
            ("DROP INDEX CONCURRENTLY view_sequence_index", "2BP01"),
            ("DROP TABLE view_index_owner", "2BP01"),
            ("ALTER TABLE view_constraint_owner DROP CONSTRAINT view_backing", "2BP01"),
            ("SELECT n FROM view_index_renamed_copy", "42809"),
            ("DROP INDEX view_sequence_renamed_ix", "2BP01"),
            ("DROP SEQUENCE view_numeric_oid_source", "2BP01"),
            ("SELECT n FROM view_numeric_oid_missing", "XX000"),
            ("SELECT n FROM view_system_regclass_copy", "42809"),
        ):
            try:
                reader.query(statement)
            except WireError as error:
                assert error.sqlstate == state, error
            else:
                raise AssertionError(f"unexpectedly accepted: {statement}")
        if not create:
            reader.query("DROP TABLE view_sequence_table, view_index_owner CASCADE")
            absent(reader, "view_table_regclass")
            absent(reader, "view_index_regclass")
        if race:
            reader.query("CREATE TABLE view_index_race_table (id int)")
            reader.query("CREATE INDEX view_index_race ON view_index_race_table (id)")
            reader.query("BEGIN")
            reader.query("DROP INDEX view_index_race")
            with contextlib.closing(Connection(port)) as other:
                other.query("CREATE VIEW view_index_race_ref AS SELECT nextval('view_index_race') AS n")
            try:
                reader.query("COMMIT")
            except WireError as error:
                assert error.sqlstate == "40001", error
            else:
                raise AssertionError("index drop committed despite a concurrent view dependency")


def verify_view_sequence_portal_identity(port):
    with contextlib.closing(Connection(port)) as reader, contextlib.closing(Connection(port)) as writer:
        writer.query("CREATE SEQUENCE view_sequence_portal_source")
        writer.query("CREATE TABLE view_sequence_portal_rows (id int)")
        writer.query("INSERT INTO view_sequence_portal_rows VALUES (1), (2), (3), (4)")
        writer.query(
            "CREATE VIEW view_sequence_portal AS "
            "SELECT nextval('view_sequence_portal_source') AS number FROM view_sequence_portal_rows"
        )
        statement = b"view_sequence_portal_plan"
        assert cycle(reader, [parse("SELECT number FROM view_sequence_portal", (), name=statement)]) == []
        reader.socket.sendall(
            bind(statement=statement) + frame(b"E", struct.pack("!BI", 0, 1)) + frame(b"H", b"")
        )
        results = []
        while True:
            kind, body = reader.receive()
            assert kind not in (b"C", b"E"), (kind, body)
            if kind == b"s":
                break
            if kind == b"D":
                results.append(int(body[6:]))
        assert results == [1]
        writer.query("CREATE OR REPLACE VIEW view_sequence_portal AS SELECT 0::bigint AS number")
        writer.query("DROP SEQUENCE view_sequence_portal_source")
        writer.query("CREATE SEQUENCE view_sequence_portal_source START WITH 70")
        assert cycle(reader, [frame(b"E", bytes(5))]) == [(b"E", "42P01")]
        assert writer.query("SELECT nextval('view_sequence_portal_source')") == [["70"]]


def verify_view_replacement_contract(port):
    with contextlib.closing(Connection(port)) as reader, contextlib.closing(
        Connection(port)
    ) as writer:
        writer.query("CREATE TABLE replace_view_base (id int, label varchar(8))")
        writer.query("INSERT INTO replace_view_base VALUES (7, 'seven')")
        writer.query("CREATE VIEW replace_view AS SELECT * FROM replace_view_base")
        writer.query("ALTER TABLE replace_view_base ADD COLUMN extra int DEFAULT 11")
        writer.query("ALTER TABLE replace_view_base RENAME COLUMN id TO seed")
        assert reader.query("SELECT * FROM replace_view") == [["7", "seven"]]
        statement = b"replace_view_prepared"
        assert cycle(reader, [parse("SELECT id, label FROM replace_view", (), name=statement)]) == []

        def execute():
            return cycle(reader, [bind((), statement=statement), frame(b"E", bytes(5))])

        def row(value):
            return [(b"D", struct.pack("!Hi1si5s", 2, 1, value, 5, b"seven"))]

        assert execute() == row(b"7")
        for target in (
            "seed AS id",
            "seed, label",
            "seed::bigint AS id, label",
            "seed AS id, label::varchar(9) AS label",
        ):
            try:
                writer.query(
                    f"CREATE OR REPLACE VIEW replace_view AS SELECT {target} FROM replace_view_base"
                )
            except WireError as error:
                assert error.sqlstate == "42P16", error
            else:
                raise AssertionError(f"view replacement accepted incompatible output: {target}")
            assert execute() == row(b"7")

        writer.query(
            "CREATE OR REPLACE VIEW replace_view AS "
            "SELECT seed + 1 AS id, label, extra FROM replace_view_base"
        )
        assert reader.query("SELECT * FROM replace_view") == [["8", "seven", "11"]]
        assert execute() == row(b"8")
        writer.query("CREATE VIEW replace_view_child AS SELECT id FROM replace_view")
        try:
            writer.query("DROP VIEW replace_view RESTRICT")
        except WireError as error:
            assert error.sqlstate == "2BP01", error
        else:
            raise AssertionError("DROP VIEW RESTRICT removed a depended-on view")
        assert reader.query("SELECT id FROM replace_view_child") == [["8"]]
        writer.query("DROP VIEW replace_view CASCADE")
        absent(reader, "replace_view_child")
        absent(reader, "replace_view")


def verify_view_portal_during_replacement(port):
    with contextlib.closing(Connection(port)) as reader, contextlib.closing(
        Connection(port)
    ) as writer:
        writer.query("CREATE TABLE view_portal_base (bucket int, amount int)")
        writer.query("INSERT INTO view_portal_base VALUES (1, 1), (1, 2), (2, 3), (2, 4), (3, 5)")
        writer.query("CREATE TABLE view_portal_groups (bucket int)")
        writer.query("INSERT INTO view_portal_groups VALUES (1), (2), (3)")
        writer.query("CREATE VIEW view_portal_input AS SELECT bucket, amount FROM view_portal_base")
        writer.query("CREATE VIEW view_portal_nested AS SELECT * FROM view_portal_input")
        statement = b"view_portal_statement"
        sql = (
            "SELECT g.bucket, sum(v.amount) FROM view_portal_nested v "
            "JOIN view_portal_groups g ON v.bucket = g.bucket WHERE v.amount >= $1 "
            "GROUP BY g.bucket ORDER BY g.bucket LIMIT 2"
        )

        def row(bucket, amount):
            return struct.pack("!Hi1si", 2, 1, bucket, len(amount)) + amount

        def suspend(args):
            reader.socket.sendall(args + frame(b"E", struct.pack("!BI", 0, 1)) + frame(b"H", b""))
            rows = []
            while True:
                kind, body = reader.receive()
                assert kind not in (b"C", b"E"), (kind, body)
                if kind == b"s":
                    return rows
                if kind == b"D":
                    rows.append((kind, body))

        def replace(increment):
            writer.query(
                "CREATE OR REPLACE VIEW view_portal_input AS "
                f"SELECT bucket, amount + {increment} AS amount FROM view_portal_base"
            )

        assert cycle(reader, [parse(sql, (23,), name=statement)], with_message=True) == []
        args = bind((b"2",), statement=statement)
        writer.query("SET statement_timeout = '2s'")
        assert suspend(args) == [(b"D", row(b"1", b"2"))]
        replace(10)
        finish = frame(b"E", bytes(5))
        assert cycle(reader, [finish], with_message=True) == [(b"D", row(b"2", b"7"))]
        assert cycle(reader, [args, finish], with_message=True) == [
            (b"D", row(b"1", b"23")), (b"D", row(b"2", b"27")),
        ]

        stream = b"view_portal_stream"
        sql = "SELECT bucket, amount FROM view_portal_nested WHERE bucket = 2 AND amount >= $1"
        assert cycle(reader, [parse(sql, (23,), name=stream)], with_message=True) == []
        args = bind((b"12",), statement=stream)
        first = suspend(args)
        assert len(first) == 1
        replace(20)
        last = cycle(reader, [finish], with_message=True)
        assert len(last) == 1
        assert sorted(first + last) == [(b"D", row(b"2", b"13")), (b"D", row(b"2", b"14"))]
        assert sorted(cycle(reader, [args, finish], with_message=True)) == [
            (b"D", row(b"2", b"23")), (b"D", row(b"2", b"24")),
        ]


def verify_bounded_view_sort(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE TABLE bounded_view_base (id int, payload varchar(127))")
        # Fill the heap with small rows, then admit wider rows that can force a spill.
        payloads = [f"{i:08d}" + "x" * (119 * (i % 2)) for i in range(320)]
        payloads[317] = "Ω"
        values = ", ".join(f"({i}, '{payloads[i]}')" for i in range(0, 320, 2))
        connection.query("INSERT INTO bounded_view_base VALUES " + values)
        values = ", ".join(f"({i}, '{payloads[i]}')" for i in range(319, 0, -2))
        connection.query("INSERT INTO bounded_view_base VALUES " + values + ", (-1, NULL)")
        connection.query("CREATE VIEW bounded_view_source AS SELECT * FROM bounded_view_base")
        connection.query(
            "CREATE VIEW bounded_view_result AS "
            "SELECT * FROM bounded_view_source ORDER BY payload DESC NULLS LAST LIMIT 64"
        )
        expected_ids = sorted(range(len(payloads)), key=payloads.__getitem__, reverse=True)[:64]
        expected = [[str(i)] for i in expected_ids]
        for work_mem in ("64kB", "4MB"):
            connection.query(f"SET work_mem = '{work_mem}'")
            assert connection.query(
                "SELECT id FROM bounded_view_result ORDER BY payload DESC NULLS LAST"
            ) == expected


def verify_view_crash_boundaries(server):
    with contextlib.closing(Connection(server.port)) as writer:
        writer.query("CREATE TABLE crash_view_base (id int, flag int)")
        writer.query("INSERT INTO crash_view_base VALUES (7, 1)")
        writer.query("CREATE VIEW crash_view AS SELECT id FROM crash_view_base WHERE flag = 1")
        writer.query("CREATE VIEW crash_view_nested AS SELECT id FROM crash_view")
        writer.query("ALTER TABLE crash_view_base RENAME COLUMN id TO renamed")
        writer.query("ALTER TABLE crash_view_base ADD COLUMN extra int")
        definition, = writer.query(
            "SELECT definition FROM pg_views WHERE viewname = 'crash_view'"
        )[0]
        assert "renamed" in definition
        assert writer.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'crash_view'"
        ) == [[definition]]
        assert writer.query(
            f"SELECT id FROM ({definition.rstrip(';')}) AS reconstructed"
        ) == [["7"]]
    for point, expected in (
        ("before-terminal-append", "7"),
        ("after-catalog-transaction-wal-flush", "8"),
    ):
        with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
            Connection(server.port)
        ) as observer:
            writer.query("BEGIN")
            writer.query(
                "CREATE OR REPLACE VIEW crash_view AS "
                "SELECT renamed + 1 AS id FROM crash_view_base WHERE flag = 1"
            )
            assert writer.query("SELECT * FROM crash_view_nested") == [["8"]]
            assert observer.query("SELECT * FROM crash_view_nested") == [["7"]]
            crash_during_statement(server, writer, point, "COMMIT")
        server.start()
        with contextlib.closing(Connection(server.port)) as reader:
            assert reader.query("SELECT * FROM crash_view_nested") == [[expected]]
            assert reader.query("""
                SELECT relname, attname, attnum, atttypid, atttypmod
                FROM pg_attribute JOIN pg_class ON attrelid = oid
                WHERE relname IN ('crash_view', 'crash_view_nested') AND attnum > 0
                ORDER BY relname, attnum
            """) == [
                ["crash_view", "id", "1", "23", "-1"],
                ["crash_view_nested", "id", "1", "23", "-1"],
            ]
            recovered_sql, = reader.query(
                "SELECT definition FROM pg_views WHERE viewname = 'crash_view'"
            )[0]
            assert "renamed" in recovered_sql
            assert reader.query(
                "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'crash_view'"
            ) == [[recovered_sql]]
            assert reader.query(
                f"SELECT id FROM ({recovered_sql.rstrip(';')}) AS reconstructed"
            ) == [[expected]]
            views = reader.query(
                "SELECT oid, relkind FROM pg_class "
                "WHERE relname IN ('crash_view', 'crash_view_nested') ORDER BY relname"
            )
            assert len(views) == 2
            for oid, kind in views:
                assert kind == "v"
                assert not (server.data / "base" / oid).exists()
            try:
                reader.query("ALTER TABLE crash_view_base DROP COLUMN flag")
            except WireError as error:
                assert error.sqlstate == "2BP01", error
            else:
                raise AssertionError("recovered view lost its attribute dependency")


def verify_sequence_default_bootstrap(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE SEQUENCE bootstrap_sequence_probe")
        [[source_oid]] = connection.query("SELECT 'bootstrap_sequence_probe'::regclass::oid")
        connection.query(
            f"CREATE TABLE bootstrap_sequence_target (n bigint DEFAULT nextval('{source_oid}'))"
        )
        [[bootstrap]] = connection.query("SELECT pg_lisp_replication_bootstrap()")
        connection.query("SET search_path = pg_catalog")
        assert connection.query("SELECT pg_lisp_replication_bootstrap()") == [[bootstrap]]
        connection.query("RESET search_path")
        table_sql = '"CREATE TABLE IF NOT EXISTS \\"bootstrap_sequence_target\\"'
        ddl, _ = json.JSONDecoder().raw_decode(bootstrap[bootstrap.index(table_sql):])
        assert 'public."bootstrap_sequence_probe"' in ddl, ddl
        connection.query("DROP TABLE bootstrap_sequence_target; DROP SEQUENCE bootstrap_sequence_probe")
        connection.query("CREATE SEQUENCE bootstrap_sequence_probe START WITH 40")
        try:
            [[target_oid]] = connection.query("SELECT 'bootstrap_sequence_probe'::regclass::oid")
            assert source_oid != target_oid
            connection.query(ddl)
            assert connection.query("INSERT INTO bootstrap_sequence_target DEFAULT VALUES RETURNING n") == [["40"]]
        finally:
            connection.query("DROP TABLE IF EXISTS bootstrap_sequence_target; DROP SEQUENCE bootstrap_sequence_probe")


def verify_view_logical_ddl_rejected(server):
    with contextlib.closing(Connection(server.port)) as writer:
        writer.query("CREATE VIEW view_before_capture AS SELECT 1 AS id")
        writer.query("CREATE TABLE view_capture_table (id int)")
        try:
            writer.query("CREATE PUBLICATION view_capture_invalid FOR TABLE view_before_capture")
        except WireError as error:
            assert error.sqlstate == "22023", error
        else:
            raise AssertionError("an explicit publication accepted a view")
        writer.query("CREATE PUBLICATION view_capture_all FOR ALL TABLES")
        assert writer.query(
            "SELECT c.relname FROM pg_get_publication_tables('view_capture_all') p "
            "JOIN pg_class c ON c.oid = p.relid "
            "WHERE c.relname IN ('view_before_capture', 'view_capture_table')"
        ) == [["view_capture_table"]]
        bootstrap, = writer.query("SELECT pg_lisp_replication_bootstrap()")[0]
        assert "view_capture_table" in bootstrap
        assert "view_before_capture" not in bootstrap
        create_confirmed_transactional_slot(server, "view_capture")
        try:
            for statement in (
                "CREATE VIEW view_during_capture AS SELECT 2 AS id",
                "CREATE OR REPLACE VIEW view_before_capture AS SELECT 2 AS id",
                "DROP VIEW view_before_capture",
            ):
                try:
                    writer.query(statement)
                except WireError as error:
                    assert error.sqlstate == "0A000" and "view DDL" in str(error), error
                else:
                    raise AssertionError(f"publisher admitted unsupported logical DDL: {statement}")
            assert writer.query("SELECT id FROM view_before_capture") == [["1"]]
            absent(writer, "view_during_capture")
        finally:
            wait_for_inactive_slot(writer, "view_capture")
            writer.query("SELECT pg_drop_replication_slot('view_capture')")
            writer.query("DROP PUBLICATION view_capture_all")


def verify_joined_view_definition(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE view_join_left (id int)")
        connection.query("CREATE TABLE view_join_right (id int)")
        connection.query("INSERT INTO view_join_left VALUES (1), (2)")
        connection.query("INSERT INTO view_join_right VALUES (2), (3)")
        connection.query(
            "CREATE VIEW view_joined AS "
            "SELECT id FROM view_join_left FULL JOIN view_join_right USING (id)"
        )
        connection.query("ALTER TABLE view_join_right RENAME COLUMN id TO new_id")
        definition, = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_joined'"
        )[0]
        assert "new_id" in definition
        assert connection.query(
            f"SELECT id FROM ({definition.rstrip(';')}) AS reconstructed ORDER BY id"
        ) == connection.query("SELECT id FROM view_joined ORDER BY id") == [["1"], ["2"], ["3"]]


def verify_ordered_view_definition(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE view_order_base (id int, score int)")
        connection.query("INSERT INTO view_order_base VALUES (1, 20), (2, NULL), (3, 30), (4, 10)")
        connection.query(
            "CREATE VIEW view_ordered AS "
            "SELECT id FROM view_order_base ORDER BY score DESC NULLS LAST LIMIT 2"
        )
        connection.query(
            "CREATE VIEW view_distinct_ordered AS "
            "SELECT DISTINCT score AS points FROM view_order_base ORDER BY points NULLS FIRST LIMIT 2"
        )
        connection.query("ALTER TABLE view_order_base RENAME COLUMN score TO renamed_score")
        for view, expected in (("view_ordered", [["3"], ["1"]]),
                               ("view_distinct_ordered", [[None], ["10"]])):
            definition, = connection.query(
                f"SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = '{view}'"
            )[0]
            assert "renamed_score" in definition
            assert connection.query(definition) == connection.query(f"SELECT * FROM {view}") == expected


def verify_grouped_view_definition(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE view_group_base (amount int, category int)")
        connection.query("INSERT INTO view_group_base VALUES (2, 1), (3, 1), (8, 2), (9, 0)")
        connection.query(
            "CREATE VIEW view_grouped AS "
            "SELECT category, count(*) AS records, sum(amount) AS total "
            "FROM view_group_base WHERE amount > 0 GROUP BY category "
            "HAVING category > 0 AND sum(amount) > 3 ORDER BY total DESC"
        )
        connection.query(
            "CREATE VIEW view_aggregate_ordered AS "
            "SELECT string_agg(category::text, ',' ORDER BY amount DESC) AS ordered, "
            "string_agg(DISTINCT category::text, ',' ORDER BY category::text) AS unique_categories "
            "FROM view_group_base"
        )
        connection.query("ALTER TABLE view_group_base RENAME COLUMN amount TO renamed_amount")
        connection.query("ALTER TABLE view_group_base RENAME COLUMN category TO renamed_category")
        definition, = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_grouped'"
        )[0]
        assert "renamed_amount" in definition and "renamed_category" in definition
        assert connection.query(definition) == connection.query("SELECT * FROM view_grouped") == [
            ["2", "1", "8"], ["1", "2", "5"]
        ]
        aggregate_definition, = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_aggregate_ordered'"
        )[0]
        assert "renamed_amount" in aggregate_definition and "DISTINCT" in aggregate_definition
        assert connection.query(aggregate_definition) == connection.query(
            "SELECT * FROM view_aggregate_ordered"
        ) == [["0,2,1,1", "0,1,2"]]


def verify_union_view_definition(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE view_union_left (id int)")
        connection.query("CREATE TABLE view_union_right (id int)")
        connection.query("INSERT INTO view_union_left VALUES (1), (2)")
        connection.query("INSERT INTO view_union_right VALUES (2), (3)")
        connection.query(
            "CREATE VIEW view_union (value) AS "
            "(SELECT id FROM view_union_left ORDER BY id DESC LIMIT 1) "
            "UNION SELECT id FROM view_union_right UNION ALL SELECT '4' "
            "ORDER BY id DESC LIMIT 3"
        )
        connection.query("ALTER TABLE view_union_left RENAME COLUMN id TO left_id")
        connection.query("ALTER TABLE view_union_right RENAME COLUMN id TO right_id")
        definition, = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_union'"
        )[0]
        assert "left_id" in definition and "right_id" in definition
        assert connection.query(definition) == connection.query("SELECT value FROM view_union") == [
            ["4"], ["3"], ["2"]
        ]


def verify_cte_view_definition(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE view_cte_base (id int)")
        connection.query("INSERT INTO view_cte_base VALUES (1)")
        connection.query(
            "CREATE VIEW view_cte AS WITH src(value) AS MATERIALIZED "
            "(SELECT id FROM view_cte_base), step AS (SELECT value + 1 AS value FROM src) "
            "SELECT value FROM step"
        )
        connection.query(
            "CREATE VIEW view_recursive AS "
            "WITH RECURSIVE chain(value) AS (SELECT id FROM view_cte_base "
            "UNION ALL SELECT value + 1 FROM chain WHERE value < 3) "
            "SELECT value FROM chain ORDER BY value"
        )
        connection.query("ALTER TABLE view_cte_base RENAME COLUMN id TO seed")
        for view, expected, keyword in (
            ("view_cte", [["2"]], "MATERIALIZED"),
            ("view_recursive", [["1"], ["2"], ["3"]], "WITH RECURSIVE"),
        ):
            definition, = connection.query(
                f"SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = '{view}'"
            )[0]
            assert "seed" in definition and keyword in definition
            assert connection.query(definition) == connection.query(f"SELECT * FROM {view}") == expected


def verify_derived_view_definition(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE view_derived_base (id int)")
        connection.query("INSERT INTO view_derived_base VALUES (1), (2)")
        connection.query(
            "CREATE VIEW view_derived (first_value, second_value) AS SELECT d.* FROM "
            "(SELECT id AS repeated, id + 10 AS repeated "
            "FROM view_derived_base ORDER BY id DESC LIMIT 1) AS d"
        )
        connection.query("ALTER TABLE view_derived_base RENAME COLUMN id TO seed")
        definition, = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_derived'"
        )[0]
        assert "seed" in definition
        assert connection.query(definition) == connection.query("SELECT * FROM view_derived") == [["2", "12"]]


def verify_lateral_view_definition(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE view_lateral_outer (id int)")
        connection.query("CREATE TABLE view_lateral_inner (id int)")
        connection.query("INSERT INTO view_lateral_outer VALUES (1), (3)")
        connection.query("INSERT INTO view_lateral_inner VALUES (2), (4), (5)")
        connection.query(
            "CREATE VIEW view_lateral AS SELECT o.id, d.next_id "
            "FROM view_lateral_outer o CROSS JOIN LATERAL "
            "(SELECT i.id AS next_id FROM view_lateral_inner i WHERE i.id > o.id "
            "ORDER BY i.id LIMIT 1) d ORDER BY o.id"
        )
        connection.query("ALTER TABLE view_lateral_outer RENAME COLUMN id TO outer_id")
        connection.query("ALTER TABLE view_lateral_inner RENAME COLUMN id TO inner_id")
        definition, = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_lateral'"
        )[0]
        assert "outer_id" in definition and "inner_id" in definition and "LATERAL" in definition
        assert connection.query(definition) == connection.query("SELECT * FROM view_lateral") == [
            ["1", "2"], ["3", "4"]
        ]


def verify_sublink_view_definition(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE view_subquery_out (id int)")
        connection.query("CREATE TABLE view_subquery_in (id int)")
        connection.query("INSERT INTO view_subquery_out VALUES (1), (2), (4)")
        connection.query("INSERT INTO view_subquery_in VALUES (2), (4), (5)")
        connection.query(
            "CREATE VIEW view_subquery AS SELECT o.id, "
            "(SELECT min(i.id) FROM view_subquery_in i WHERE i.id > o.id) AS next_id "
            "FROM view_subquery_out o WHERE EXISTS "
            "(SELECT 1 FROM view_subquery_in i WHERE i.id > o.id) "
            "AND o.id = ANY (SELECT i.id FROM view_subquery_in i) ORDER BY o.id"
        )
        connection.query("ALTER TABLE view_subquery_out RENAME COLUMN id TO outer_id")
        connection.query("ALTER TABLE view_subquery_in RENAME COLUMN id TO inner_id")
        definition, = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_subquery'"
        )[0]
        assert all(term in definition for term in ("outer_id", "inner_id", "EXISTS", "ANY"))
        assert connection.query(definition) == connection.query("SELECT * FROM view_subquery") == [
            ["2", "4"], ["4", "5"]
        ]


def verify_window_view_definition(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE view_window_base (grp int, val int)")
        connection.query("INSERT INTO view_window_base VALUES (1, 2), (1, 3), (2, 1)")
        connection.query(
            "CREATE VIEW view_window AS SELECT grp, val, row_number() OVER window_keys AS pos, "
            "sum(val) OVER (window_keys ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS total "
            "FROM view_window_base WINDOW window_keys AS (PARTITION BY grp ORDER BY val) "
            "ORDER BY grp, pos"
        )
        connection.query("ALTER TABLE view_window_base RENAME COLUMN grp TO category")
        connection.query("ALTER TABLE view_window_base RENAME COLUMN val TO amount")
        definition, = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_window'"
        )[0]
        assert all(term in definition for term in ("category", "amount", "ROWS BETWEEN"))
        assert connection.query(definition) == connection.query("SELECT * FROM view_window") == [
            ["1", "2", "1", "2"], ["1", "3", "2", "5"], ["2", "1", "1", "1"]
        ]


def verify_set_returning_view_definition(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE view_series_base (n int)")
        connection.query("INSERT INTO view_series_base VALUES (pg_backend_pid())")
        pid, = connection.query("SELECT n FROM view_series_base")[0]
        connection.query(
            "CREATE VIEW view_series AS SELECT n, (pg_stat_get_activity(n)).pid AS pid "
            "FROM view_series_base"
        )
        connection.query(
            "CREATE VIEW view_series_from AS SELECT b.n, activity.pid "
            "FROM view_series_base b CROSS JOIN pg_stat_get_activity(b.n) AS activity"
        )
        connection.query("ALTER TABLE view_series_base RENAME COLUMN n TO bound")
        for view in ("view_series", "view_series_from"):
            definition, = connection.query(
                f"SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = '{view}'"
            )[0]
            assert "bound" in definition and "pg_stat_get_activity" in definition
            assert connection.query(definition) == connection.query(f"SELECT * FROM {view}") == [
                [pid, pid]
            ]


def verify_variadic_view_definition(server):
    # A scalar overload that wins against an aggregate must retain its array
    # binding across replacement in either direction and a catalog reload.
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE FUNCTION public.sum(vals integer[]) RETURNS int "
                         "LANGUAGE sql AS 'SELECT cardinality(vals)'")
        connection.query("CREATE VIEW sum_array AS SELECT sum(ARRAY[10,20]) AS n")
        connection.query("CREATE OR REPLACE FUNCTION public.sum(VARIADIC vals integer[]) "
                         "RETURNS int LANGUAGE sql AS 'SELECT cardinality(vals) + 10'")
        assert connection.query("SELECT n FROM sum_array") == [["12"]]
        connection.query("CREATE VIEW sum_tail AS SELECT sum(10,20) AS n")
        connection.query("CREATE OR REPLACE FUNCTION public.sum(vals integer[]) RETURNS int "
                         "LANGUAGE sql AS 'SELECT cardinality(vals) + 20'")
    server.stop()
    server.start()
    with contextlib.closing(Connection(server.port)) as connection:
        assert connection.query("SELECT n FROM sum_array") == [["22"]]
        assert connection.query("SELECT n FROM sum_tail") == [["22"]]
        connection.query("CREATE TABLE view_published (id int)")
        connection.query("CREATE PUBLICATION view_variadic_pub FOR TABLE view_published")
        connection.query("CREATE TABLE view_publications (pubname text)")
        connection.query("INSERT INTO view_publications VALUES ('view_variadic_pub')")
        connection.query(
            "CREATE VIEW view_variadic AS SELECT p.relid FROM view_publications v "
            "CROSS JOIN pg_get_publication_tables(v.pubname) AS p"
        )
        connection.query("ALTER TABLE view_publications RENAME COLUMN pubname TO publication")
        definition, = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'view_variadic'"
        )[0]
        expected = connection.query("SELECT oid FROM pg_class WHERE relname = 'view_published'")
        assert "publication" in definition and "VARIADIC" in definition
        assert connection.query(definition) == connection.query("SELECT * FROM view_variadic") == expected


def verify_view_definition_by_name(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query('CREATE VIEW public."Mixed.View" AS SELECT 17 AS id')
        qualified, unqualified, oid, pretty_oid = connection.query("""
            SELECT pg_get_viewdef('public."Mixed.View"'),
                   pg_get_viewdef('"Mixed.View"', true), pg_get_viewdef(oid),
                   pg_get_viewdef(oid, true)
            FROM pg_class WHERE relname = 'Mixed.View'
        """)[0]
        assert qualified == oid
        assert unqualified == pretty_oid == " SELECT 17 AS id;"
        assert connection.query(qualified) == connection.query(unqualified) == [["17"]]
        try:
            connection.query("SELECT pg_get_viewdef('missing_view')")
        except WireError as error:
            assert error.sqlstate == "42P01", error
        else:
            raise AssertionError("pg_get_viewdef resolved a missing relation")


def verify_expression_index_crash_boundaries(server):
    ddl = "CREATE UNIQUE INDEX crash_expression_ix ON crash_expression (lower(label)) WHERE active = 1"
    with contextlib.closing(Connection(server.port)) as writer:
        writer.query("CREATE TABLE crash_expression (id int, label text, active int)")
        writer.query("INSERT INTO crash_expression VALUES (1,'Alpha',1),(2,'Alpha',0)")
        crash_during_statement(server, writer, "after-ordinary-index-build", ddl)
    server.start()

    with contextlib.closing(Connection(server.port)) as writer:
        assert writer.query("SELECT relname FROM pg_class WHERE relname='crash_expression_ix'") == []
        assert writer.query("SELECT id, active FROM crash_expression ORDER BY id") == [["1", "1"], ["2", "0"]]
        writer.query("BEGIN")
        writer.query(ddl)
        writer.query("UPDATE crash_expression SET label='Beta',active=1 WHERE id=2")
        crash_during_statement(server, writer, "after-catalog-transaction-wal-flush", "COMMIT")
    server.start()

    def verify_values(connection, label):
        assert connection.query(
            "SELECT indisvalid, indisunique FROM pg_index WHERE indexrelid = "
            "(SELECT oid FROM pg_class WHERE relname='crash_expression_ix')"
        ) == [["t", "t"]]
        assert connection.query("SELECT id, label FROM crash_expression ORDER BY id") == [["1", "Alpha"], ["2", label]]
        assert connection.query(
            f"BEGIN; INSERT INTO crash_expression VALUES (3,'{label.upper()}',1) "
            "ON CONFLICT DO NOTHING RETURNING id; ROLLBACK"
        ) == []

    for point, before, after in (
        ("after-page-images", "Beta", "Beta"),
        ("after-wal-flush", "Beta", "Gamma"),
    ):
        with contextlib.closing(Connection(server.port)) as writer:
            verify_values(writer, before)
            crash_during_statement(server, writer, point, "UPDATE crash_expression SET label='Gamma' WHERE id=2")
        server.start()
        with contextlib.closing(Connection(server.port)) as reader:
            verify_values(reader, after)
            free_key = "GAMMA" if after == "Beta" else "BETA"
            assert reader.query(
                f"BEGIN; INSERT INTO crash_expression VALUES (3,'{free_key}',1) "
                "ON CONFLICT DO NOTHING RETURNING id; ROLLBACK"
            ) == [["3"]]


def verify_expression_index_rebind(server, connection):
    statement = b"expression_invalidation"
    query = ("SELECT id FROM expression_plan WHERE lower(label) = $1 "
             "AND active = 1 AND id >= 0")
    assert cycle(connection, [parse(query, (25,), name=statement)], with_message=True) == []

    def execute(value):
        messages = cycle(connection, [
            bind((value,), statement=statement), frame(b"E", bytes(5))
        ], with_message=True)
        assert all(message[0] != b"E" for message in messages), messages
        return [int(body[6:]) for kind, body in messages if kind == b"D"]

    assert execute(b"label7") == [7]
    assert execute(None) == []
    connection.socket.sendall(
        bind((b"label7",), statement=statement) + frame(b"E", b"\0\0\0\0\1") + frame(b"H", b"")
    )
    while True:
        kind, body = connection.receive()
        assert kind != b"E", body
        if kind == b"s":
            break
    with contextlib.closing(Connection(server.port)) as observer:
        observer.query("SET statement_timeout = '100ms'")
        observer.query("BEGIN")
        try:
            observer.query("DROP INDEX expression_composite_ix")
        except WireError as error:
            assert error.sqlstate == "57014", error
        else:
            raise AssertionError("DROP INDEX bypassed a suspended expression-index scan")
        observer.query("ROLLBACK")
        observer.query("RESET statement_timeout")
        connection.send(b"C", b"P\0")
        connection.send(b"S", b"")
        assert connection.receive()[0] == b"3"
        assert connection.receive()[0] == b"Z"
        observer.query("BEGIN")
        observer.query("DROP INDEX expression_composite_ix")
        observer.query(
            "CREATE UNIQUE INDEX expression_composite_ix ON expression_plan (active, lower(label)) "
            "WHERE active = 0"
        )
        observer.query("COMMIT")
    assert execute(b"label7") == [7]
    assert execute(b"label9") == [9]


def verify_partial_range_index(connection):
    connection.query("CREATE TABLE partial_ranges (active integer, id integer)")
    for start in range(0, 1200, 200):
        rows = ",".join(f"({int(row % 100 == 0)}, {row})" for row in range(start, start + 200))
        connection.query("INSERT INTO partial_ranges VALUES " + rows)
    connection.query("ANALYZE partial_ranges")
    connection.query(
        "CREATE INDEX expression_partial_range ON partial_ranges (active, id) WHERE active > 0"
    )
    base = "SELECT id FROM partial_ranges WHERE active = 1 AND id >= 790 AND id < 1100"
    ordered = base + " ORDER BY id DESC LIMIT 3"
    assert "Index Scan using expression_partial_range" in explain_text(connection, "EXPLAIN " + base)
    plan = explain_text(connection, "EXPLAIN " + ordered)
    assert plan.startswith("Limit") and "Index Scan using expression_partial_range" in plan, plan
    assert connection.query(ordered) == [["1000"], ["900"], ["800"]]
    excluded = ("SELECT id FROM partial_ranges WHERE active = 0 AND id >= 790 AND id < 1100 "
                "ORDER BY id DESC LIMIT 3")
    assert "expression_partial_range" not in explain_text(connection, "EXPLAIN " + excluded)
    assert connection.query(excluded) == [["1099"], ["1098"], ["1097"]]


def verify_new_logical_interest(server):
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as observer:
        writer.query("BEGIN")
        writer.query("CREATE TABLE logical_guard_heap (id integer)")
        database_oid = int(writer.query(
            "SELECT oid FROM pg_database WHERE datname = current_database()"
        )[0][0])
        registration = (
            f"(pg::wal-register-logical-catalog-event-interest-under-writer-lock "
            f":test-transactional-catalog {database_oid})"
        )
        server.control(f"(sb-thread:with-mutex (pg::*write-lock*) {registration})")
        try:
            try:
                writer.query("COMMIT")
            except WireError as error:
                assert error.sqlstate == "0A000", error
            else:
                raise AssertionError("catalog commit ignored new logical capture interest")
            absent(observer, "logical_guard_heap")
        finally:
            server.control(
                "(pg::wal-release-logical-catalog-event-interest :test-transactional-catalog)"
            )


def verify_catalog_capture_records(server):
    result = server.control("""(pg::call-with-logical-replication-slot "catalog_capture"
      (lambda (slot)
        (declare (ignore slot))
        (pg::call-with-logical-reader-spools
         (lambda ()
           (flet ((operation-kind (change)
                    (let ((kind (pg::logical-change-kind change)))
                      (if (eq kind :transaction-ddl)
                           (let ((ast (pg::logical-decode-transaction-ddl
                                      (pg::logical-change-event-payload change)
                                      (pg::logical-change-database-oid change))))
                             (when (equal (getf ast :name) "capture_items")
                               (let ((options (getf ast :autovacuum-options)))
                                 (assert (= 7 (getf options :autovacuum_vacuum_threshold)))
                                 (assert (= 0.25d0 (getf options :autovacuum_vacuum_scale_factor)))
                                 (assert (= 13 (getf options :autovacuum_analyze_threshold)))
                                 (assert (= 0.125d0 (getf options :autovacuum_analyze_scale_factor)))))
                             (if (eq (getf ast :type) :create-table)
                                 (list :create-table (getf ast :name))
                                 (or (getf ast :type) :schema-contract)))
                          kind))))
             (format t "~&CATALOG-CAPTURE=~s~%"
               (loop for transaction in (pg::wal-logical-slot-read-transactions "catalog_capture")
                     collect (let ((kinds nil))
                               (pg::logical-transaction-map-changes
                                transaction (lambda (change) (push (operation-kind change) kinds)))
                               (nreverse kinds)))))))))""")
    expected = ('CATALOG-CAPTURE=(((:CREATE-TABLE "capture_items") :INSERT :CREATE-INDEX :UPDATE :SCHEMA-CONTRACT)'
                ' ((:CREATE-TABLE "capture_transient") :INSERT :DROP-TABLE :SCHEMA-CONTRACT)'
                " (:DROP-INDEX :DELETE :SCHEMA-CONTRACT))")
    assert expected in " ".join(result.split()), result


def verify_first_slot_activation_during_ddl(server):
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as activation:
        writer.query("BEGIN")
        writer.query("CREATE TABLE first_slot_pending (id int)")
        activation.send(b"Q", b"SELECT pg_create_logical_replication_slot('first_slot','pgoutput')\0")
        for _ in range(100):
            if "\nT\n" in server.control(
                "(sb-thread:with-mutex (pg::*wal-lock*) (pg::wal-logical-capture-required-under-lock-p))"
            ):
                break
            time.sleep(0.02)
        else:
            raise AssertionError("slot creation did not announce logical capture")
        try:
            writer.query("COMMIT")
        except WireError as error:
            assert error.sqlstate == "0A000", error
        else:
            raise AssertionError("publisher committed uncaptured DDL during slot activation")
        writer.query("ROLLBACK")
        while True:
            kind, payload = activation.receive()
            assert kind != b"E", payload
            if kind == b"Z":
                break
        absent(activation, "first_slot_pending")
        activation.query("SELECT pg_drop_replication_slot('first_slot')")


def verify_net_zero_ddl_slot_admission(server):
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as activation:
        [[database_oid]] = writer.query("SELECT oid FROM pg_database WHERE datname=current_database()")
        writer.query("CREATE TABLE net_zero_committed (id int)")
        writer.query("BEGIN")
        writer.query("CREATE TABLE net_zero_transient (id int)")
        writer.query("INSERT INTO net_zero_transient VALUES (2)")
        writer.query("DROP TABLE net_zero_transient")
        writer.query("INSERT INTO net_zero_committed VALUES (2)")
        writer.query("COMMIT")
        assert activation.query("SELECT id FROM net_zero_committed") == [["2"]]
        writer.query("BEGIN")
        writer.query("INSERT INTO net_zero_committed VALUES (1)")
        writer.query("CREATE TABLE net_zero_transient (id int)")
        writer.query("INSERT INTO net_zero_transient VALUES (1)")
        writer.query("DROP TABLE net_zero_transient")
        activation.send(b"Q", b"SELECT pg_create_logical_replication_slot('net_zero_slot','pgoutput')\0")
        deadline = time.monotonic() + 10
        while ":INCOMPATIBLE" not in server.control(
            f"(sb-thread:with-mutex (pg::*wal-lock*) (pg::wal-transactional-ddl-mode-under-lock {database_oid}))"
        ):
            assert time.monotonic() < deadline, "slot creation did not publish capture interest"
            time.sleep(0.01)
        try:
            writer.query("COMMIT")
        except WireError as error:
            assert error.sqlstate == "0A000" and "compatible logical replication slots" in str(error), error
        else:
            raise AssertionError("net-zero DDL bypassed the replication-slot check")
        writer.query("ROLLBACK")
        while True:
            kind, payload = activation.receive()
            assert kind != b"E", payload
            if kind == b"Z":
                break
        assert activation.query("SELECT id FROM net_zero_committed") == [["2"]]
        absent(activation, "net_zero_transient")
        activation.query("SELECT pg_drop_replication_slot('net_zero_slot')")
        activation.query("DROP TABLE net_zero_committed")


def expect_slot_capability_error(client, start, message, sqlstate="0A000"):
    client.socket.sendall(frame(b"Q", (start + "\0").encode()))
    kind, body = client.receive()
    while kind == b"N":
        kind, body = client.receive()
    assert kind == b"E", (kind, body)
    error = WireError(client.error_fields(body))
    assert error.sqlstate == sqlstate and message in str(error), error
    assert client.receive()[0] == b"Z"


def verify_transactional_slot_handshake(server):
    with contextlib.closing(RawConnection(server.port, replication="database")) as client:
        _, legacy_birth, _, _ = client.query("CREATE_REPLICATION_SLOT legacy_slot LOGICAL pg_lisp")[0]
        expect_slot_capability_error(
            client, f"START_REPLICATION SLOT legacy_slot LOGICAL {legacy_birth} (transactional_ddl 'true')",
            "does not support transactional DDL",
        )
        client.query("DROP_REPLICATION_SLOT legacy_slot")
    return create_confirmed_transactional_slot(server, "transactional_slot", binary=True)


def wait_for_inactive_slot(connection, name):
    deadline = time.monotonic() + 10
    while connection.query(
        f"SELECT active FROM pg_replication_slots WHERE slot_name='{name}'"
    ) == [["t"]]:
        assert time.monotonic() < deadline, f"sender did not release replication slot {name}"
        time.sleep(0.05)


def create_confirmed_transactional_slot(server, name, binary=False):
    with contextlib.closing(RawConnection(server.port, replication="database")) as client:
        create_options = " (binary_bytea true)" if binary else ""
        _, birth, _, plugin = client.query(
            f"CREATE_REPLICATION_SLOT {name} LOGICAL pg_lisp_transactional{create_options}"
        )[0]
        assert plugin == "pg_lisp_transactional"
        start = f"START_REPLICATION SLOT {name} LOGICAL {birth}"
        if binary:
            expect_slot_capability_error(client, start, "requires transactional DDL")
            expect_slot_capability_error(client, start + " (transactional_ddl 'false')", "requires transactional DDL")
            expect_slot_capability_error(
                client, start + " (transactional_ddl 'true')", "requires binary bytea",
            )
        binary_option = ", binary_bytea 'true'" if binary else ""
        client.socket.sendall(frame(
            b"Q", (start + f" (transactional_ddl 'true'{binary_option})\0").encode()
        ))
        assert client.receive()[0] == b"W"
        high, low = (int(word, 16) for word in birth.split("/"))
        position = (high << 32) | low
        client.socket.sendall(frame(b"d", b"r" + struct.pack("!QQQQB", position, position, position, 0, 0)))
        with contextlib.closing(Connection(server.port)) as observer:
            for _ in range(100):
                if observer.query(
                    "SELECT plugin,confirmed_flush_lsn FROM pg_replication_slots "
                    f"WHERE slot_name='{name}'"
                ) == [[plugin, birth]]:
                    return birth
                time.sleep(0.02)
        raise AssertionError("transactional slot did not confirm the initial copy")


def verify_transactional_slot_resume(server, birth):
    with contextlib.closing(RawConnection(server.port, replication="database")) as client:
        start = f"START_REPLICATION SLOT transactional_slot LOGICAL {birth}"
        expect_slot_capability_error(client, start, "requires transactional DDL")
        client.socket.sendall(frame(
            b"Q", (start + " (transactional_ddl 'true', binary_bytea 'true')\0").encode()
        ))
        assert client.receive()[0] == b"W"
    with contextlib.closing(RawConnection(server.port, replication="database")) as client:
        client.query("DROP_REPLICATION_SLOT transactional_slot WAIT")


def verify_apply_requires_schema_contract(server):
    with contextlib.closing(fixture["QueryConnection"](server.port, "pg-lisp-subscribe-apply")) as target:
        target.query("CREATE TABLE apply_requires_contract (id int)")
        target.query("BEGIN")
        target.query(
            "APPLY LOGICAL EVENT 'transaction-ddl' 1 "
            """'(:version 1 :database-oid 7 :ast (:type :create-index :name "missing_contract_ix"
                 :table "apply_requires_contract" :columns ("id")))'"""
        )
        target.query("INSERT INTO apply_requires_contract VALUES (1)")
        try:
            target.query("COMMIT")
        except WireError as error:
            assert error.sqlstate == "08P01" and "missing transactional" in str(error), error
        else:
            raise AssertionError("mixed apply committed without a schema contract")
    with contextlib.closing(Connection(server.port)) as observer:
        assert observer.query("SELECT id FROM apply_requires_contract") == []
        assert observer.query("SELECT oid FROM pg_class WHERE relname='missing_contract_ix'") == []
        observer.query("DROP TABLE apply_requires_contract")


def verify_commit_dependency_races(server):
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as concurrent:
        def expect_conflict(text):
            try:
                writer.query("COMMIT")
            except WireError as error:
                assert error.sqlstate == "40001" and text in str(error), error
                writer.query("ROLLBACK")
            else:
                raise AssertionError("catalog commit ignored a concurrent dependency change")

        concurrent.query("CREATE TABLE publication_race (id int)")
        concurrent.query("INSERT INTO publication_race VALUES (7)")
        writer.query("BEGIN")
        writer.query("DROP TABLE publication_race")
        writer.query("CREATE TABLE publication_race (id int)")
        concurrent.query("CREATE PUBLICATION race_pub FOR TABLE publication_race")
        expect_conflict("publication membership")
        assert concurrent.query("SELECT id FROM publication_race") == [["7"]]
        concurrent.query("DROP PUBLICATION race_pub")
        concurrent.query("CREATE PUBLICATION race_all_pub FOR ALL TABLES")
        writer.query("BEGIN")
        writer.query("DROP TABLE publication_race")
        writer.query("COMMIT")
        absent(concurrent, "publication_race")
        concurrent.query("DROP PUBLICATION race_all_pub")

        concurrent.query("CREATE TABLE publication_column_race (id int, flag boolean)")
        writer.query("BEGIN")
        writer.query("ALTER TABLE publication_column_race DROP COLUMN flag")
        concurrent.query(
            "CREATE PUBLICATION column_race_pub FOR TABLE publication_column_race WHERE (flag)"
        )
        expect_conflict("publication filter")
        assert concurrent.query("SELECT flag FROM publication_column_race") == []
        writer.query("BEGIN")
        writer.query("ALTER TABLE publication_column_race DROP COLUMN flag CASCADE")
        concurrent.query("ALTER PUBLICATION column_race_pub SET (publish = 'insert')")
        expect_conflict("publication column_race_pub")
        assert concurrent.query("SELECT flag FROM publication_column_race") == []
        concurrent.query("DROP PUBLICATION column_race_pub")
        concurrent.query("DROP TABLE publication_column_race")

        concurrent.query("CREATE SEQUENCE sequence_race")
        writer.query("BEGIN")
        writer.query("CREATE TABLE sequence_race_table (id bigint DEFAULT nextval('sequence_race'))")
        concurrent.query("DROP SEQUENCE sequence_race")
        concurrent.query("CREATE SEQUENCE sequence_race START WITH 30")
        expect_conflict("sequence_race")
        absent(concurrent, "sequence_race_table")

        writer.query("BEGIN")
        writer.query("CREATE TABLE sequence_race_table (id bigint DEFAULT nextval('sequence_race'))")
        concurrent.query("ALTER SEQUENCE sequence_race RESTART WITH 40")
        writer.query("COMMIT")
        assert writer.query("INSERT INTO sequence_race_table DEFAULT VALUES RETURNING id") == [["40"]]
        concurrent.query("DROP TABLE sequence_race_table")

        create_confirmed_transactional_slot(server, "transient_dependency")
        try:
            writer.query("BEGIN")
            writer.query("CREATE TABLE sequence_race_table (id bigint DEFAULT nextval('sequence_race'))")
            concurrent.query("DROP SEQUENCE sequence_race")
            writer.query("DROP TABLE sequence_race_table")
            expect_conflict("sequence_race")
            absent(concurrent, "sequence_race_table")
        finally:
            wait_for_inactive_slot(concurrent, "transient_dependency")
            concurrent.query("SELECT pg_drop_replication_slot('transient_dependency')")


def verify_legacy_slot_noops(server):
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as concurrent:
        writer.query("CREATE TABLE legacy_noop (id int)")
        writer.query("CREATE INDEX legacy_noop_index ON legacy_noop(id)")
        writer.query("SELECT pg_create_logical_replication_slot('mixed_legacy','pgoutput')")
        standard_birth = writer.query(
            "SELECT confirmed_flush_lsn FROM pg_replication_slots WHERE slot_name='mixed_legacy'"
        )[0][0]
        with contextlib.closing(RawConnection(server.port, replication="database")) as standard_client:
            expect_slot_capability_error(
                standard_client, f"START_REPLICATION SLOT mixed_legacy LOGICAL {standard_birth} "
                "(proto_version '1', publication_names 'test', transactional_ddl 'true')",
                "private replication option", sqlstate="42601",
            )
        writer.query("SET search_path = pg_catalog")
        before_noop = writer.query("SELECT pg_current_wal_insert_lsn()")
        writer.query("DROP TABLE IF EXISTS legacy_noop")
        assert writer.query("SELECT pg_current_wal_insert_lsn()") == before_noop
        assert concurrent.query("SELECT to_regclass('public.legacy_noop') IS NOT NULL") == [["t"]]
        writer.query("RESET search_path")
        writer.query("BEGIN")
        writer.query("CREATE TABLE IF NOT EXISTS legacy_noop (id int)")
        writer.query("CREATE INDEX IF NOT EXISTS legacy_noop_index ON legacy_noop(id)")
        writer.query("DROP TABLE IF EXISTS legacy_noop_missing")
        writer.query("DROP INDEX IF EXISTS legacy_noop_missing")
        writer.query("INSERT INTO legacy_noop VALUES (1)")
        writer.query("COMMIT")
        assert concurrent.query("SELECT id FROM legacy_noop") == [["1"]]
        for statement in (
            "CREATE TABLE unsupported_capture (id int)",
            "CREATE INDEX unsupported_capture_ix ON legacy_noop(id)",
            "DROP TABLE IF EXISTS legacy_noop_missing, legacy_noop",
            "DROP INDEX IF EXISTS legacy_noop_missing, legacy_noop_index",
            "ALTER TABLE legacy_noop ALTER COLUMN id TYPE bigint",
        ):
            writer.query("BEGIN")
            try:
                writer.query(statement)
            except WireError as error:
                assert error.sqlstate == "0A000" and "compatible logical replication slots" in str(error), error
            else:
                raise AssertionError(f"publisher admitted {statement} with a standard slot")
            writer.query("ROLLBACK")
        assert concurrent.query("SELECT id FROM legacy_noop") == [["1"]]
        assert concurrent.query("SELECT relname FROM pg_class WHERE relname='legacy_noop_index'") == [
            ["legacy_noop_index"]
        ]
        writer.query("SELECT pg_drop_replication_slot('mixed_legacy')")
        writer.query("DROP TABLE legacy_noop")


def verify_ordered_catalog_capture(server):
    create_confirmed_transactional_slot(server, "catalog_capture")
    verify_new_logical_interest(server)
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as concurrent:
        writer.query("BEGIN")
        writer.query("CREATE TABLE late_legacy_capture (id int)")
        concurrent.query("SELECT pg_create_logical_replication_slot('late_legacy','pgoutput')")
        try:
            writer.query("COMMIT")
        except WireError as error:
            assert error.sqlstate == "0A000" and "compatible logical replication slots" in str(error), error
        else:
            raise AssertionError("publisher committed captured DDL after a standard slot appeared")
        absent(concurrent, "late_legacy_capture")
        writer.query("ROLLBACK")
        concurrent.query("SELECT pg_drop_replication_slot('late_legacy')")

        writer.query("BEGIN")
        writer.query("CREATE TABLE capture_items (id int primary key) WITH "
                     "(autovacuum_vacuum_threshold = 7, autovacuum_vacuum_scale_factor = 0.25, "
                     "autovacuum_analyze_threshold = 13, autovacuum_analyze_scale_factor = 0.125)")
        writer.query("CREATE TABLE IF NOT EXISTS capture_items (id int)")
        writer.query("INSERT INTO capture_items VALUES (42)")
        writer.query("CREATE UNIQUE INDEX capture_index ON capture_items ((id + 1)) WHERE id > 0")
        writer.query("UPDATE capture_items SET id = 43 WHERE id = 42")
        writer.query("DROP INDEX IF EXISTS capture_missing")
        writer.query("COMMIT")

        writer.query("BEGIN")
        writer.query("CREATE TABLE capture_transient (id int)")
        writer.query("INSERT INTO capture_transient VALUES (1)")
        writer.query("DROP TABLE capture_transient")
        writer.query("COMMIT")
        absent(writer, "capture_transient")

        writer.query("BEGIN")
        writer.query("DROP INDEX capture_index")
        writer.query("DELETE FROM capture_items WHERE id = 43")
        writer.query("ROLLBACK")
        assert writer.query("SELECT id FROM capture_items") == [["43"]]

        writer.query("BEGIN")
        writer.query("DROP INDEX capture_index")
        writer.query("DELETE FROM capture_items WHERE id = 43")
        writer.query("COMMIT")
        assert writer.query("SELECT id FROM capture_items") == []

        verify_catalog_capture_records(server)

def verify_column_addition(connection):
    connection.query("CREATE TABLE evolved_stats (" + ", ".join(f"c{i} integer" for i in range(8)) + ")")
    connection.query("INSERT INTO evolved_stats VALUES (" + ", ".join(["NULL"] * 8) + ")")
    connection.query("ALTER TABLE evolved_stats ADD COLUMN payload json")
    connection.query("ANALYZE evolved_stats")
    assert connection.query("SELECT payload FROM evolved_stats") == [[None]]
    connection.query("CREATE TABLE evolved_heap (id integer PRIMARY KEY)")
    connection.query("INSERT INTO evolved_heap VALUES (1)")
    connection.query("ALTER TABLE evolved_heap ADD COLUMN flag boolean")
    assert connection.query("SELECT * FROM evolved_heap") == [["1", None]]

    connection.query("BEGIN")
    connection.query("ALTER TABLE evolved_heap ADD COLUMN abandoned integer")
    connection.query("INSERT INTO evolved_heap VALUES (2, false, 42)")
    connection.query("ROLLBACK")
    assert connection.query("SELECT * FROM evolved_heap") == [["1", None]]

    connection.query("BEGIN")
    connection.query("ALTER TABLE evolved_heap ADD COLUMN label text")
    connection.query("INSERT INTO evolved_heap VALUES (3, false, 'committed')")
    connection.query("COMMIT")
    connection.query("ALTER TABLE evolved_heap ADD COLUMN IF NOT EXISTS label text")
    connection.query("CREATE INDEX evolved_label_idx ON evolved_heap(label)")
    connection.query("VACUUM FULL evolved_heap")

    connection.query("CREATE TABLE evolved_defaults (id integer PRIMARY KEY)")
    connection.query("INSERT INTO evolved_defaults VALUES (1)")
    connection.query("ALTER TABLE evolved_defaults ADD COLUMN flag boolean DEFAULT false")
    connection.query("INSERT INTO evolved_defaults VALUES (2, NULL)")
    connection.query("ALTER TABLE evolved_defaults ALTER COLUMN flag SET DEFAULT true")
    connection.query("INSERT INTO evolved_defaults (id) VALUES (3)")
    connection.query("ALTER TABLE evolved_defaults ALTER COLUMN flag DROP DEFAULT")
    connection.query("INSERT INTO evolved_defaults (id) VALUES (4)")

    connection.query(
        "CREATE TABLE evolved_rename (id integer PRIMARY KEY, label text CHECK (label <> 'forbidden'))"
    )
    connection.query("CREATE INDEX evolved_rename_expr ON evolved_rename ((lower(label)))")
    connection.query("INSERT INTO evolved_rename VALUES (1, 'Kept')")
    statement = b"before_column_rename"
    assert cycle(connection, [parse("SELECT label FROM evolved_rename", (), name=statement)],
                 with_message=True) == []
    connection.query("BEGIN")
    connection.query("ALTER TABLE evolved_rename RENAME COLUMN label TO provisional")
    assert connection.query("SELECT provisional FROM evolved_rename") == [["Kept"]]
    connection.query("ROLLBACK")
    assert connection.query("SELECT label FROM evolved_rename") == [["Kept"]]
    connection.query("ALTER TABLE evolved_rename RENAME COLUMN label TO display")
    errors = cycle(connection, [bind((), statement=statement), frame(b"E", bytes(5))])
    assert errors == [(b"E", "42703")], errors
    try:
        connection.query("UPDATE evolved_rename SET display = 'forbidden'")
    except WireError as error:
        assert error.sqlstate == "23514", error
    else:
        raise AssertionError("renaming the column disabled its CHECK constraint")

    connection.query("CREATE TABLE evolved_required (id integer PRIMARY KEY, value integer)")
    connection.query("INSERT INTO evolved_required VALUES (1, NULL)")
    try:
        connection.query("ALTER TABLE evolved_required ALTER COLUMN value SET NOT NULL")
    except WireError as error:
        assert error.sqlstate == "23502", error
    else:
        raise AssertionError("SET NOT NULL accepted a stored NULL")
    connection.query("UPDATE evolved_required SET value=7")
    connection.query("ALTER TABLE evolved_required ALTER COLUMN value SET NOT NULL")
    try:
        connection.query("INSERT INTO evolved_required VALUES (2, NULL)")
    except WireError as error:
        assert error.sqlstate == "23502", error
    else:
        raise AssertionError("validated NOT NULL accepted a new NULL")
    connection.query("BEGIN")
    connection.query("ALTER TABLE evolved_required ALTER COLUMN value DROP NOT NULL")
    connection.query("INSERT INTO evolved_required VALUES (2, NULL)")
    connection.query("COMMIT")
    connection.query("CREATE TABLE evolved_batch (id integer PRIMARY KEY, v integer)")
    connection.query("INSERT INTO evolved_batch VALUES (1, NULL)")
    try:
        connection.query(
            "ALTER TABLE evolved_batch ADD COLUMN tentative integer, ALTER COLUMN v SET NOT NULL"
        )
    except WireError as error:
        assert error.sqlstate == "23502", error
    else:
        raise AssertionError("multi-action validation accepted a stored NULL")
    assert connection.query("SELECT * FROM evolved_batch") == [["1", None]]
    connection.query(
        "ALTER TABLE evolved_batch ALTER COLUMN flag SET DEFAULT true, "
        "ALTER COLUMN flag SET NOT NULL, ADD COLUMN flag boolean DEFAULT false"
    )
    connection.query("INSERT INTO evolved_batch (id) VALUES (2)")
    verify_restored_column_addition(connection)


def verify_restored_column_addition(connection):
    assert connection.query("SELECT * FROM evolved_heap ORDER BY id") == [
        ["1", None, None],
        ["3", "f", "committed"],
    ]
    assert connection.query("SELECT * FROM evolved_defaults ORDER BY id") == [
        ["1", "f"],
        ["2", None],
        ["3", "t"],
        ["4", None],
    ]
    assert connection.query("SELECT display FROM evolved_rename WHERE lower(display)='kept'") == [["Kept"]]
    assert connection.query("SELECT * FROM evolved_required ORDER BY id") == [["1", "7"], ["2", None]]
    assert connection.query("SELECT flag FROM evolved_batch ORDER BY id") == [["f"], ["t"]]
    assert connection.query(
        "SELECT a.attnum, a.atthasmissing, a.attisdropped "
        "FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON a.attrelid=c.oid "
        "WHERE c.relname='evolved_defaults' AND a.attname='flag'"
    ) == [["2", "t", "f"]]


def verify_column_drop(connection):
    connection.query(
        "CREATE TABLE evolved_drop (id integer PRIMARY KEY, gone text CHECK (gone <> ''), tail integer)"
    )
    connection.query("CREATE INDEX evolved_drop_expression ON evolved_drop ((length(gone)))")
    connection.query("ALTER TABLE evolved_drop ALTER COLUMN gone SET STORAGE EXTERNAL")
    connection.query("INSERT INTO evolved_drop VALUES (1, '" + ("abcdefgh" * 8000) + "', 7)")
    connection.query("CREATE PUBLICATION evolved_drop_pub FOR TABLE evolved_drop WHERE (gone <> '')")
    try:
        connection.query("ALTER TABLE evolved_drop DROP COLUMN gone RESTRICT")
    except WireError as error:
        assert error.sqlstate == "2BP01", error
    else:
        raise AssertionError("DROP COLUMN ignored the publication dependency")
    connection.query("BEGIN")
    connection.query("ALTER TABLE evolved_drop DROP COLUMN gone CASCADE")
    assert connection.query("SELECT relid FROM pg_get_publication_tables('evolved_drop_pub')") == []
    assert connection.query("SELECT * FROM evolved_drop") == [["1", "7"]]
    connection.query("ROLLBACK")
    assert connection.query("SELECT length(gone), tail FROM evolved_drop") == [["64000", "7"]]
    try:
        connection.query("ALTER TABLE evolved_drop DROP COLUMN gone RESTRICT")
    except WireError as error:
        assert error.sqlstate == "2BP01", error
    else:
        raise AssertionError("rollback lost the publication dependency")
    connection.query("ALTER TABLE evolved_drop DROP COLUMN gone CASCADE")
    assert connection.query("SELECT relid FROM pg_get_publication_tables('evolved_drop_pub')") == []
    assert connection.query(
        "SELECT relname FROM pg_catalog.pg_class WHERE relname='evolved_drop_expression'"
    ) == []
    connection.query("UPDATE evolved_drop SET tail=8 WHERE id=1")
    connection.query("INSERT INTO evolved_drop VALUES (2, 9)")
    connection.query("VACUUM FULL evolved_drop")
    connection.query("ALTER TABLE evolved_drop ADD COLUMN gone integer DEFAULT 42")
    verify_restored_column_drop(connection)


def verify_restored_column_drop(connection):
    assert connection.query("SELECT relid FROM pg_get_publication_tables('evolved_drop_pub')") == []
    assert connection.query("SELECT * FROM evolved_drop ORDER BY id") == [
        ["1", "8", "42"],
        ["2", "9", "42"],
    ]
    assert connection.query(
        "SELECT a.attnum, a.attisdropped FROM pg_catalog.pg_attribute a "
        "JOIN pg_catalog.pg_class c ON a.attrelid=c.oid "
        "WHERE c.relname='evolved_drop' AND a.attnum > 0 ORDER BY a.attnum"
    ) == [["1", "f"], ["2", "t"], ["3", "f"], ["4", "f"]]


def verify_rewrite_integer_inputs(connection):
    connection.query("CREATE TABLE rewrite_inputs (id integer, note text)")
    connection.query("INSERT INTO rewrite_inputs VALUES (1, '001')")
    connection.query("ALTER TABLE rewrite_inputs ADD COLUMN k text DEFAULT ' 17 '")
    connection.query("ALTER TABLE rewrite_inputs ALTER COLUMN k DROP DEFAULT")
    connection.query("ALTER TABLE rewrite_inputs ALTER COLUMN k SET STORAGE EXTERNAL")
    connection.query(
        "INSERT INTO rewrite_inputs VALUES (2,'002','-2147483648'),(3,'003','0x2a'),"
        "(4,'004',NULL),(5,'005','1_000'),(6,'006','" + " " * 8000 + "12'),"
        "(7,'007','0002147483648')"
    )
    rewrite = "ALTER TABLE rewrite_inputs ALTER COLUMN k TYPE integer USING k::integer"
    try:
        connection.query(rewrite)
    except WireError as error:
        assert error.sqlstate == "22003" and "0002147483648" in str(error), error
    else:
        raise AssertionError("ALTER TYPE accepted an out-of-range integer")
    assert connection.query("SELECT k FROM rewrite_inputs WHERE id=7") == [["0002147483648"]]
    connection.query("UPDATE rewrite_inputs SET k='0' WHERE id=7")
    connection.query(rewrite)
    assert connection.query("SELECT note,k FROM rewrite_inputs ORDER BY id") == [
        ["001", "17"], ["002", "-2147483648"], ["003", "42"], ["004", None],
        ["005", "1000"], ["006", "12"], ["007", "0"],
    ]
    connection.query("DROP TABLE rewrite_inputs")


def verify_column_type_rewrite(connection):
    connection.query("CREATE TABLE evolved_rewrite (id integer PRIMARY KEY, code text, payload text)")
    connection.query("ALTER TABLE evolved_rewrite ALTER COLUMN payload SET STORAGE EXTERNAL")
    connection.query("CREATE INDEX evolved_rewrite_code ON evolved_rewrite(code)")
    connection.query(
        "INSERT INTO evolved_rewrite VALUES (1,'42','" + "abcdefgh" * 8000 + "'),(2,'bad','ok')"
    )
    try:
        connection.query("ALTER TABLE evolved_rewrite ALTER COLUMN code TYPE integer USING code::integer")
    except WireError as error:
        assert error.sqlstate == "22P02", error
    else:
        raise AssertionError("ALTER TYPE accepted an invalid integer")
    assert connection.query("SELECT code FROM evolved_rewrite ORDER BY id") == [["42"], ["bad"]]
    connection.query("UPDATE evolved_rewrite SET code='43' WHERE id=2")
    try:
        connection.query("ALTER TABLE evolved_rewrite ALTER COLUMN id TYPE bigint USING 1")
    except WireError as error:
        assert error.sqlstate == "23505", error
    else:
        raise AssertionError("ALTER TYPE published duplicate primary keys")
    assert connection.query("SELECT id FROM evolved_rewrite ORDER BY id") == [["1"], ["2"]]
    connection.query("BEGIN")
    connection.query("ALTER TABLE evolved_rewrite ALTER COLUMN id SET DATA TYPE bigint")
    assert connection.query("SELECT id, code FROM evolved_rewrite WHERE id=2") == [["2", "43"]]
    connection.query("ROLLBACK")
    connection.query("ALTER TABLE evolved_rewrite ALTER COLUMN code TYPE integer USING code::integer")
    connection.query("ALTER TABLE evolved_rewrite ALTER COLUMN id TYPE bigint")
    verify_restored_column_type_rewrite(connection)


def verify_restored_column_type_rewrite(connection):
    assert connection.query(
        "SELECT id, length(payload) FROM evolved_rewrite WHERE code=42"
    ) == [["1", "64000"]]
    assert connection.query(
        "SELECT a.attname, a.atttypid FROM pg_catalog.pg_attribute a "
        "JOIN pg_catalog.pg_class c ON a.attrelid=c.oid "
        "WHERE c.relname='evolved_rewrite' AND a.attnum > 0 ORDER BY a.attnum"
    ) == [["id", "20"], ["code", "23"], ["payload", "25"]]


def verify_multilevel_rewrite(connection):
    # Wide, shuffled keys require more than one internal page. Keep a second
    # index with duplicates to exercise the ordinary posting-list path too.
    connection.query("CREATE TABLE rewrite_tree (k text PRIMARY KEY, n integer, bucket integer)")
    connection.query("CREATE INDEX rewrite_bucket ON rewrite_tree(bucket)")
    order = [(i * 331) % 1201 + 1 for i in range(1201)]
    for start in range(0, len(order), 100):
        rows = [f"('{i:0256d}',{i},{i % 137})" for i in order[start:start + 100]]
        connection.query("INSERT INTO rewrite_tree VALUES " + ",".join(rows))
    connection.query("ALTER TABLE rewrite_tree ALTER COLUMN n TYPE bigint")
    connection.query("INSERT INTO rewrite_tree VALUES ('0',0,0),('z',1202,5)")
    # Split the first leaf below its old minimum, with keys wide enough
    # to require several new leaves even after the initial build.
    connection.query("INSERT INTO rewrite_tree VALUES " + ",".join(
        f"('-{i:0255d}',{-i},-1)" for i in range(1, 101)))
    connection.query("ANALYZE rewrite_tree")
    verify_restored_multilevel_rewrite(connection)


def verify_restored_multilevel_rewrite(connection):
    sql = "SELECT n FROM rewrite_tree WHERE k >= '0' ORDER BY k"
    assert connection.query(sql) == [[str(i)] for i in range(1203)]
    for direction, expected in (("ASC", range(1, 11)), ("DESC", range(100, 90, -1))):
        sql = f"SELECT n FROM rewrite_tree WHERE k < '0' ORDER BY k {direction} LIMIT 10"
        plan = explain_text(connection, "EXPLAIN " + sql)
        assert "Index Scan" in plan, plan
        assert connection.query(sql) == [[str(-i)] for i in expected]
    for i in (0, 1, 25, 601, 1201, 1202):
        key = {0: "0", 1202: "z"}.get(i, f"{i:0256d}")
        probe = f"SELECT n FROM rewrite_tree WHERE k = '{key}'"
        plan = explain_text(connection, "EXPLAIN " + probe)
        assert "Index Scan" in plan, plan
        assert connection.query(probe) == [[str(i)]]
    sql = "SELECT n FROM rewrite_tree WHERE bucket = 0"
    plan = explain_text(connection, "EXPLAIN " + sql)
    assert "rewrite_bucket" in plan, plan
    assert sorted(int(row[0]) for row in connection.query(sql)) == list(range(0, 1202, 137))


def verify_column_type_rewrite_invalid_index(connection):
    connection.query("CREATE TABLE invalid_index_rewrite (id integer, code integer)")
    connection.query("INSERT INTO invalid_index_rewrite VALUES (1, 7), (2, 7)")
    try:
        connection.query("CREATE UNIQUE INDEX CONCURRENTLY invalid_rewrite_ix ON invalid_index_rewrite(code)")
    except WireError as error:
        assert error.sqlstate == "23505", error
    else:
        raise AssertionError("concurrent unique index accepted duplicate input")
    index_state = (
        "SELECT i.indisvalid, i.indisready FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid "
        "WHERE c.relname='invalid_rewrite_ix'"
    )
    before = connection.query(index_state)
    assert before == [["f", "f"]]
    connection.query("ALTER TABLE invalid_index_rewrite ALTER COLUMN id TYPE bigint")
    assert connection.query(index_state) == before


def verify_column_type_rewrite_failure(server, connection, fault, sqlstate):
    table = f"{fault}_rewrite"
    connection.query(f"CREATE TABLE {table} (id integer PRIMARY KEY)")
    ids = list(range(1, 513))
    connection.query(f"INSERT INTO {table} VALUES " + ",".join(f"({i})" for i in ids))
    column_type = (
        "SELECT a.atttypid FROM pg_catalog.pg_attribute a "
        "JOIN pg_catalog.pg_class c ON a.attrelid=c.oid "
        f"WHERE c.relname='{table}' AND a.attnum=1"
    )
    alter = f"ALTER TABLE {table} ALTER COLUMN id TYPE bigint"
    cancel = """(multiple-value-prog1 (apply insert args)
                   (pg::cancel-backend pg::*backend*))"""
    exhaust_scratch = """(let ((pg::*wal-dirty-resident-limit-pages*
                                  (if wrote-row 0 pg::*wal-dirty-resident-limit-pages*)))
                            (prog1 (apply insert args)
                              (setf wrote-row t)))"""
    action = exhaust_scratch if fault == "scratch" else cancel
    writer = "btree-build-private-level" if fault == "index_cancel" else "publish-heap-insert-page"
    server.control(f"""
        (defparameter pg::*test-rewrite-writer* (fdefinition 'pg::{writer}))
        (defparameter pg::*test-original-scratch* (fdefinition 'pg::wal-dirty-ensure-spool))
        (when (string= "{fault}" "scratch")
          (setf (fdefinition 'pg::wal-dirty-ensure-spool)
                (lambda (store)
                  (declare (ignore store))
                  ;; The isolated fault performs a real write that returns ENOSPC.
                  (with-open-file (sink #p"/dev/full" :direction :output
                                        :if-exists :overwrite
                                        :element-type '(unsigned-byte 8))
                    (write-byte 0 sink)
                    (finish-output sink)))))
        (setf (fdefinition 'pg::{writer})
              (let ((insert pg::*test-rewrite-writer*)
                    (wrote-row nil))
                (declare (ignorable wrote-row))
                (lambda (&rest args)
                  (if (pg::current-relation-replacement (first args) :main)
                      {action}
                      (apply insert args)))))
    """)
    try:
        try:
            connection.query(alter)
        except WireError as error:
            assert error.sqlstate == sqlstate, error
            if fault == "scratch":
                assert "No space left on device" in str(error), error
        else:
            raise AssertionError(f"ALTER TYPE ignored the {fault} fault")
    finally:
        server.control(f"""
            (setf (fdefinition 'pg::{writer}) pg::*test-rewrite-writer*)
            (setf (fdefinition 'pg::wal-dirty-ensure-spool) pg::*test-original-scratch*)
            (makunbound 'pg::*test-rewrite-writer*)
            (makunbound 'pg::*test-original-scratch*)
        """)
    assert connection.query(column_type) == [["23"]]
    assert connection.query(f"SELECT id FROM {table} ORDER BY id") == [[str(i)] for i in ids]
    connection.query(alter)
    assert connection.query(column_type) == [["20"]]
    assert connection.query(f"SELECT id FROM {table} WHERE id=2") == [["2"]]


def verify_column_validation_waits(server):
    with contextlib.closing(Connection(server.port)) as writer, contextlib.closing(
        Connection(server.port)
    ) as validator:
        writer.query("CREATE TABLE validate_evolution (value integer)")
        writer.query("BEGIN")
        writer.query("INSERT INTO validate_evolution VALUES (NULL)")
        alter = "ALTER TABLE validate_evolution ALTER COLUMN value SET NOT NULL"
        with ThreadPoolExecutor(max_workers=1) as worker:
            result = worker.submit(validator.query, alter)
            waiting = False
            try:
                deadline = time.monotonic() + 5
                while not result.done() and time.monotonic() < deadline:
                    observed = server.control(
                        '(format t "~&COLUMN-VALIDATION-WAIT=~a~%" '
                        '(or (sb-thread:with-mutex (pg::*schema-lock-mutex*) '
                        '(plusp pg::*schema-write-lock-waiters*)) '
                        '(sb-thread:with-mutex (pg::*relation-lock-mutex*) '
                        '(plusp (hash-table-count pg::*relation-wait-dependencies*)))))'
                    )
                    if "COLUMN-VALIDATION-WAIT=T" in observed:
                        waiting = True
                        break
            finally:
                writer.query("COMMIT")
            assert waiting, "SET NOT NULL did not wait for the earlier writer"
            try:
                result.result(timeout=10)
            except WireError as error:
                assert error.sqlstate == "23502", error
            else:
                raise AssertionError("validation missed the NULL committed by the earlier writer")

        writer.query("UPDATE validate_evolution SET value=7")
        writer.query("SET statement_timeout = '200ms'")
        validator.query("BEGIN")
        validator.query(alter)
        try:
            writer.query("INSERT INTO validate_evolution VALUES (NULL)")
        except WireError as error:
            assert error.sqlstate == "57014", error
        else:
            raise AssertionError("a writer crossed the validation gate before commit")
        finally:
            validator.query("COMMIT")
        writer.query("RESET statement_timeout")
        try:
            writer.query("INSERT INTO validate_evolution VALUES (NULL)")
        except WireError as error:
            assert error.sqlstate == "23502", error
        else:
            raise AssertionError("the committed descriptor accepted a NULL")


def verify_logical_column_type_rewrite():
    source, target = OwnedLisp(), OwnedLisp()
    try:
        source.start()
        target.start()
        with contextlib.closing(Connection(source.port)) as writer, contextlib.closing(
            Connection(target.port)
        ) as reader:
            writer.query("CREATE TABLE logical_retype (discarded text, id integer PRIMARY KEY, code text)")
            writer.query("ALTER TABLE logical_retype ALTER COLUMN discarded SET STORAGE EXTERNAL")
            writer.query("INSERT INTO logical_retype VALUES ('discarded',1,'42')")
            writer.query("ALTER TABLE logical_retype DROP COLUMN discarded")
            writer.query("CREATE PUBLICATION logical_retype_pub FOR TABLE logical_retype")
            assert writer.query(
                "SELECT attrs::text FROM pg_get_publication_tables('logical_retype_pub')"
            ) == [["2 3"]]
            subscriber = Path(__file__).resolve().parents[1] / "pg-lisp-subscribe"
            with (target.root / "subscriber.log").open("w") as log, subprocess.Popen(
                [str(subscriber), "--slot", "logical_retype_slot", "--table", "logical_retype",
                 "--source-port", str(source.port), "--target-port", str(target.port)],
                stdout=log, stderr=subprocess.STDOUT,
            ) as worker:
                def await_rows(connection, sql, expected):
                    deadline = time.monotonic() + 30
                    while time.monotonic() < deadline and worker.poll() is None:
                        try:
                            if connection.query(sql) == expected:
                                return
                        except WireError as error:
                            assert error.sqlstate == "42P01", error
                        time.sleep(0.05)
                    raise AssertionError((expected, (target.root / "subscriber.log").read_text()))

                rows = "SELECT id, code FROM logical_retype ORDER BY id"
                try:
                    await_rows(reader, rows, [["1", "42"]])
                    await_rows(writer,
                               "SELECT plugin, confirmed_flush_lsn IS NOT NULL FROM pg_replication_slots "
                               "WHERE slot_name='logical_retype_slot'",
                               [["pg_lisp_transactional", "t"]])
                    try:
                        writer.query(
                            "ALTER TABLE logical_retype ALTER COLUMN id TYPE bigint USING txid_current()"
                        )
                    except WireError as error:
                        assert error.sqlstate == "42P17" and "IMMUTABLE" in str(error), error
                    else:
                        raise AssertionError("ALTER TYPE accepted a transaction-dependent expression")
                    writer.query("SET datestyle = 'ISO, DMY'")
                    try:
                        writer.query(
                            "ALTER TABLE logical_retype ALTER COLUMN id TYPE bigint USING "
                            "CASE WHEN '01/02/2000'::date = '2000-02-01'::date THEN 1 ELSE 2 END"
                        )
                    except WireError as error:
                        assert error.sqlstate == "0A000" and "temporal literals" in str(error), error
                    else:
                        raise AssertionError("ALTER TYPE accepted a session-dependent literal")
                    finally:
                        writer.query("RESET datestyle")
                    writer.query("BEGIN")
                    writer.query("INSERT INTO logical_retype VALUES (2,'43')")
                    writer.query(
                        "ALTER TABLE logical_retype ALTER COLUMN code TYPE integer USING code::integer"
                    )
                    writer.query("INSERT INTO logical_retype VALUES (3,44)")
                    writer.query("UPDATE logical_retype SET code=45 WHERE id=3")
                    writer.query("DELETE FROM logical_retype WHERE id=1")
                    writer.query("COMMIT")
                    await_rows(reader, rows, [["2", "43"], ["3", "45"]])
                    assert reader.query(
                        "SELECT a.atttypid FROM pg_catalog.pg_attribute a "
                        "JOIN pg_catalog.pg_class c ON a.attrelid=c.oid "
                        "WHERE c.relname='logical_retype' AND a.attname='code'"
                    ) == [["23"]]
                    options = ('(let* ((db (pg::get-database "postgres")) '
                               '(table (gethash "logical_retype" (pg::database-tables db))) '
                               '(options (pg::pg-class-autovacuum-options table))) '
                               '(list (getf options :autovacuum_enabled :absent) '
                               '(getf options :autovacuum_vacuum_threshold :absent) '
                               '(getf options :autovacuum_analyze_threshold :absent) '
                               '(getf options :autovacuum_analyze_scale_factor :absent) '
                               '(getf options :toast.autovacuum_freeze_max_age :absent)))')
                    writer.query("BEGIN")
                    writer.query("ALTER TABLE logical_retype SET (autovacuum_enabled=false, "
                                 "autovacuum_analyze_threshold=77, autovacuum_analyze_scale_factor=100, "
                                 "autovacuum_vacuum_threshold=17, toast.autovacuum_freeze_max_age=100000)")
                    writer.query("UPDATE logical_retype SET code=46 WHERE id=3")
                    writer.query("COMMIT")
                    await_rows(reader, rows, [["2", "43"], ["3", "46"]])
                    assert "(NIL 17 77 100.0d0 100000)" in target.control(options).splitlines()
                    writer.query("BEGIN")
                    writer.query("ALTER TABLE logical_retype RESET (toast.autovacuum_freeze_max_age)")
                    writer.query("ROLLBACK")
                    writer.query("BEGIN")
                    writer.query("ALTER TABLE logical_retype SET (autovacuum_enabled=true), "
                                 "RESET (autovacuum_enabled, autovacuum_vacuum_threshold, "
                                 "autovacuum_analyze_scale_factor), "
                                 "SET (autovacuum_vacuum_threshold=21, autovacuum_analyze_threshold=21, "
                                 "autovacuum_vacuum_scale_factor=0, autovacuum_vacuum_insert_threshold=-1)")
                    writer.query("UPDATE logical_retype SET code=47 WHERE id=3")
                    writer.query("COMMIT")
                    await_rows(reader, rows, [["2", "43"], ["3", "47"]])
                    assert "(:ABSENT 21 21 :ABSENT 100000)" in target.control(options).splitlines()
                finally:
                    worker.terminate()
                    try:
                        worker.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        worker.kill()
                        worker.wait()
        target.stop(immediate=True)
        target.start()
        assert "(:ABSENT 21 21 :ABSENT 100000)" in target.control(options).splitlines()
        with contextlib.closing(Connection(target.port)) as recovered:
            assert recovered.query(rows) == [["2", "43"], ["3", "47"]]
            activity = ("SELECT n_mod_since_analyze, autoanalyze_count FROM pg_stat_user_tables "
                        "WHERE relname='logical_retype'")
            assert recovered.query(activity) == [["0", "0"]]
            for _ in range(22):
                recovered.query("UPDATE logical_retype SET code=code WHERE id=3")
            outcome = ('(let ((job (getf (pg::autovacuum-status) :last))) '
                       '(and (equal (getf job :relation) "logical_retype") '
                       '(eq (getf job :outcome) :completed) '
                       '(plusp (getf job :tuples-reclaimed))))')
            deadline = time.monotonic() + 10
            while "T" not in target.control(outcome).splitlines():
                assert time.monotonic() < deadline, "replayed policy did not trigger autovacuum"
                time.sleep(0.1)
            while recovered.query(activity) != [["0", "1"]]:
                assert time.monotonic() < deadline, "replayed policy did not trigger autoanalyze"
                time.sleep(0.1)
            assert recovered.query(rows) == [["2", "43"], ["3", "47"]]
    finally:
        target.stop()
        source.stop()



def verify_scalar_sql_routine_transactions(port):
    definition = (
        "CREATE FUNCTION p12_sum(x integer, y integer DEFAULT 4) RETURNS integer "
        "LANGUAGE sql IMMUTABLE STRICT AS $$SELECT 1; SELECT x + p12_sum.y$$"
    )
    with contextlib.closing(Connection(port)) as writer, contextlib.closing(Connection(port)) as reader:
        writer.query("BEGIN")
        writer.query(definition)
        assert writer.query("SELECT p12_sum(3), public.p12_sum(5,6), p12_sum(NULL::integer)") == [
            ["7", "11", None]
        ]
        assert writer.query("SELECT p12_sum(y => 6, x => 5), p12_sum(x => 3)") == [["11", "7"]]
        try:
            reader.query("SELECT p12_sum(3)")
        except WireError as error:
            assert error.sqlstate == "42883", error
        else:
            raise AssertionError("uncommitted routine was visible to another connection")
        writer.query("COMMIT")
        assert reader.query("SELECT p12_sum(3)") == [["7"]]

        writer.query("BEGIN")
        writer.query(definition.replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION")
                     .replace("x + p12_sum.y", "$1 * $2"))
        assert writer.query("SELECT p12_sum(3)") == [["12"]]
        assert reader.query("SELECT p12_sum(3)") == [["7"]]
        writer.query("ROLLBACK")
        assert writer.query("SELECT p12_sum(3)") == [["7"]]

        prepared = b"p12_routine_generation"
        assert cycle(reader, [parse("SELECT p12_sum($1)", (), name=prepared)]) == []

        def prepared_result():
            return cycle(reader, [bind((b"3",), statement=prepared), frame(b"E", bytes(5))])

        assert prepared_result() == [(b"D", struct.pack("!Hi1s", 1, 1, b"7"))]
        writer.query(definition.replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION")
                     .replace("x + p12_sum.y", "$1 * $2"))
        assert prepared_result() == [(b"D", struct.pack("!Hi2s", 1, 2, b"12"))]
        writer.query(definition.replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION"))

        for body, sqlstate in (("SELECT NULL", "42P13"), ("SELECT missing_column", "42703")):
            invalid = definition.replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION").replace(
                "SELECT 1; SELECT x + p12_sum.y", body
            )
            try:
                writer.query(invalid)
            except WireError as error:
                assert error.sqlstate == sqlstate, error
            else:
                raise AssertionError("invalid SQL routine definition was accepted")
            assert writer.query("SELECT p12_sum(3)") == [["7"]]

        writer.query("SET check_function_bodies = off")
        writer.query(
            "CREATE FUNCTION p12_forward() RETURNS integer LANGUAGE sql "
            "AS $$SELECT p12_later()$$"
        )
        writer.query("RESET check_function_bodies")
        assert writer.query("SHOW check_function_bodies") == [["on"]]
        writer.query("CREATE FUNCTION p12_later() RETURNS integer LANGUAGE sql AS $$SELECT 12$$")
        assert writer.query("SELECT p12_forward()") == [["12"]]
        writer.query("DROP FUNCTION p12_forward(), p12_later()")

        writer.query(
            "CREATE FUNCTION p12_overload(integer) RETURNS integer LANGUAGE sql AS $$SELECT 4$$; "
            "CREATE FUNCTION p12_overload(bigint) RETURNS integer LANGUAGE sql AS $$SELECT 8$$"
        )
        assert writer.query("SELECT p12_overload(1), p12_overload(1::bigint)") == [["4", "8"]]
        for sql in ("SELECT p12_overload(NULL)", "DROP FUNCTION p12_overload"):
            try:
                writer.query(sql)
            except WireError as error:
                assert error.sqlstate == "42725", error
            else:
                raise AssertionError("ambiguous routine signature was accepted")
        writer.query("DROP FUNCTION p12_overload(integer)")
        assert writer.query("SELECT p12_overload(1)") == [["8"]]
        writer.query("DROP FUNCTION p12_overload(bigint)")


def verify_cached_scalar_sql_replacement(port):
    with (contextlib.closing(Connection(port)) as writer,
          contextlib.closing(Connection(port)) as reader):
        definition = (
            "FUNCTION p12_cached_inc(n bigint) RETURNS bigint "
            "LANGUAGE sql IMMUTABLE AS $$SELECT n {} 1$$"
        )
        writer.query("CREATE " + definition.format("+"))
        statement = b"p12_cached_inc"
        assert cycle(reader, [parse("SELECT p12_cached_inc($1)", (), name=statement)]) == []

        def result(argument, expected):
            payload = struct.pack("!Hi", 1, len(expected)) + expected
            assert cycle(reader, [bind((argument,), statement=statement),
                                  frame(b"E", bytes(5))]) == [(b"D", payload)]

        result(b"7", b"8")
        writer.query("BEGIN")
        writer.query("CREATE OR REPLACE " + definition.format("-"))
        assert writer.query("SELECT p12_cached_inc(7)") == [["6"]]
        result(b"7", b"8")
        writer.query("ROLLBACK")
        result(b"20", b"21")
        writer.query("CREATE OR REPLACE " + definition.format("*"))
        result(b"7", b"7")
        writer.query("CREATE OR REPLACE " + definition.format("-").replace("IMMUTABLE", "VOLATILE"))
        result(b"7", b"6")
        writer.query("DROP FUNCTION p12_cached_inc(bigint)")


def verify_scalar_evaluator_portal_slices(server):
    server.control("""
      (progn
        (defparameter pg::*slice-cache-test-count* 0)
        (defparameter pg::*slice-cache-test-original*
            (symbol-function 'pg::make-portal-unary-routine-evaluator))
          (setf (symbol-function 'pg::make-portal-unary-routine-evaluator)
                (lambda (routine expression)
                  (let ((evaluate (funcall pg::*slice-cache-test-original* routine expression)))
                  (when (and evaluate
                             (string= (pg::pg-routine-name routine) "p12_slice_cache_probe"))
                    (incf pg::*slice-cache-test-count*))
                  evaluate))))
    """)
    try:
        with contextlib.closing(Connection(server.port)) as connection:
            connection.query(
                "CREATE FUNCTION p12_slice_cache_probe(n bigint) RETURNS bigint "
                "LANGUAGE sql IMMUTABLE AS $$SELECT n + 1$$"
            )
            connection.query("BEGIN")
            try:
                portal = b"slice_cache_portal"
                execute = frame(b"E", portal + b"\0" + struct.pack("!I", 2))
                sql = "SELECT p12_slice_cache_probe(n) FROM generate_series(1, 5) AS g(n)"
                initial = [parse(sql), bind(portal=portal)]
                for expected in ((b"2", b"3"), (b"4", b"5"), (b"6",)):
                    assert cycle(connection, [*initial, execute]) == [
                        (b"D", struct.pack("!Hi", 1, len(value)) + value)
                        for value in expected
                    ]
                    initial = []
                    observed = server.control("pg::*slice-cache-test-count*")
                    assert "1" in observed.splitlines(), observed
                fresh = b"slice_cache_fresh"
                execute_fresh = frame(b"E", fresh + b"\0" + struct.pack("!I", 2))
                assert cycle(connection, [bind(portal=fresh), execute_fresh]) == [
                    (b"D", struct.pack("!Hi", 1, len(value)) + value)
                    for value in (b"2", b"3")
                ]
                observed = server.control("pg::*slice-cache-test-count*")
                assert "2" in observed.splitlines(), observed
            finally:
                connection.query("ROLLBACK")
                connection.query("DROP FUNCTION p12_slice_cache_probe(bigint)")
    finally:
        server.control("""
            (setf (symbol-function 'pg::make-portal-unary-routine-evaluator)
                pg::*slice-cache-test-original*)
        """)


def verify_suspended_ordered_index_snapshot(port):
    with (contextlib.closing(Connection(port)) as writer,
          contextlib.closing(Connection(port)) as reader):
        writer.query("CREATE TABLE index_snapshot (id int PRIMARY KEY, payload text)")
        try:
            writer.query("ALTER TABLE index_snapshot ALTER COLUMN payload SET STORAGE EXTERNAL")
            writer.query(
                "INSERT INTO index_snapshot SELECT g, 'old' "
                "FROM generate_series(1,1000) g WHERE g <> 102"
            )
            external = "x" * 6000
            writer.query(f"UPDATE index_snapshot SET payload = '{external}' WHERE id = 103")
            assert writer.query(
                "SELECT pg_relation_size(reltoastrelid) > 0 FROM pg_class "
                "WHERE oid = 'index_snapshot'::regclass"
            ) == [["t"]]
            sql = "SELECT id, payload FROM index_snapshot WHERE id >= 101 ORDER BY id LIMIT 3"
            plan = writer.query("EXPLAIN " + sql)
            assert any("Index Scan" in row[0] for row in plan), plan
            # A residual filter still needs the varlena column beyond the output slot.
            filtered = ("SELECT id FROM index_snapshot WHERE id >= 101 AND id < 111 "
                        "AND payload = 'old' ORDER BY id LIMIT 3")
            plan = explain_text(writer, "EXPLAIN " + filtered)
            assert "Index Scan" in plan and "Sort" not in plan, plan
            assert writer.query(filtered) == [["101"], ["104"], ["105"]]
            assert writer.query("SELECT payload FROM index_snapshot WHERE id = 101 LIMIT 1 OFFSET 1") == []
            reader.query("BEGIN")
            try:
                reader.query("DECLARE snapshot_probe NO SCROLL CURSOR FOR " + sql)
                assert reader.query("FETCH 1 FROM snapshot_probe") == [["101", "old"]]
                scalar = ("SELECT payload FROM index_snapshot WHERE id >= 101 AND id < 111 "
                          "ORDER BY id LIMIT 3")
                plan = explain_text(reader, "EXPLAIN " + scalar)
                assert "Index Scan" in plan and "Sort" not in plan, plan
                reader.query("DECLARE scalar_probe NO SCROLL CURSOR FOR " + scalar)
                assert reader.query("FETCH 1 FROM scalar_probe") == [["old"]]
                writer.query("UPDATE index_snapshot SET payload = 'new' WHERE id = 103")
                writer.query("DELETE FROM index_snapshot WHERE id = 104")
                writer.query("INSERT INTO index_snapshot VALUES (102, 'added')")
                writer.query("VACUUM index_snapshot")
                assert reader.query("FETCH ALL FROM snapshot_probe") == [
                    ["103", external], ["104", "old"],
                ]
                assert reader.query("FETCH ALL FROM scalar_probe") == [[external], ["old"]]
            finally:
                reader.query("ROLLBACK")
            assert writer.query(sql) == [["101", "old"], ["102", "added"], ["103", "new"]]
        finally:
            writer.query("DROP TABLE index_snapshot")


def verify_unbounded_index_costs_heap_order(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("SET work_mem = '64kB'")
        for order, expected in (("g.id", "Index Scan"), ("g.id * 7919 % 4000", "Sort")):
            connection.query("CREATE TABLE index_order_cost (id int PRIMARY KEY, payload bigint)")
            try:
                connection.query(
                    "INSERT INTO index_order_cost SELECT g.id, g.id::bigint "
                    f"FROM generate_series(0,3999) AS g(id) ORDER BY {order}"
                )
                sql = "SELECT payload FROM index_order_cost WHERE id >= 0 ORDER BY id"
                before = "\n".join(row[0] for row in connection.query("EXPLAIN " + sql))
                assert "Sort" in before, before
                if expected == "Index Scan":
                    bounded = "SELECT payload FROM index_order_cost ORDER BY id LIMIT 3000"
                    plan = "\n".join(row[0] for row in connection.query("EXPLAIN " + bounded))
                    assert "Index Scan" in plan and "Sort" not in plan, plan
                    assert connection.query(bounded) == [[str(value)] for value in range(3000)]
                connection.query("ANALYZE index_order_cost")
                after = "\n".join(row[0] for row in connection.query("EXPLAIN " + sql))
                assert expected in after, after
                assert ("Sort" in after) == (expected == "Sort"), after
                assert connection.query(sql) == [[str(value)] for value in range(4000)]
            finally:
                connection.query("DROP TABLE index_order_cost")


def verify_prepared_routine_overload_dependencies(port):
    with (contextlib.closing(Connection(port)) as writer,
          contextlib.closing(Connection(port)) as reader):
        writer.query(
            "CREATE FUNCTION p12_pick(bigint) RETURNS text LANGUAGE sql AS $$SELECT 'wide'::text$$; "
            "CREATE TABLE p12_pick_input (x integer); "
            "INSERT INTO p12_pick_input VALUES (1); "
            "CREATE VIEW p12_pick_view AS SELECT x FROM p12_pick_input"
        )
        statements = {
            b"pick_scalar": "SELECT p12_pick(1)",
            b"pick_cte": "WITH value AS (SELECT p12_pick(1) AS x) SELECT x FROM value",
            b"pick_dml": "INSERT INTO p12_pick_input (x) VALUES (1) RETURNING p12_pick(x)",
            b"pick_view": "SELECT p12_pick(x) FROM p12_pick_view LIMIT 1",
        }
        cursor = b"pick_cursor"

        def result(expected, *, table_calls=None):
            for name in statements:
                value = table_calls if table_calls is not None and name in (b"pick_dml", b"pick_view") else expected
                payload = struct.pack("!Hi", 1, len(value)) + value
                assert cycle(reader, [bind(statement=name), frame(b"E", bytes(5))]) == [(b"D", payload)], name
            reader.query("BEGIN")
            try:
                assert cycle(reader, [bind(statement=cursor), frame(b"E", bytes(5))]) == []
                assert reader.query("FETCH 1 FROM p12_pick_cursor") == [[expected.decode()]]
            finally:
                reader.query("ROLLBACK")

        try:
            for name, query in statements.items():
                assert cycle(reader, [parse(query, name=name)]) == []
            assert cycle(reader, [parse("DECLARE p12_pick_cursor CURSOR FOR SELECT p12_pick(1)", name=cursor)]) == []
            result(b"wide")
            writer.query("CREATE FUNCTION p12_pick(integer) RETURNS text LANGUAGE sql AS $$SELECT 'exact'::text$$")
            assert reader.query("SELECT p12_pick(1)") == [["exact"]]
            result(b"wide")
            writer.query("CREATE INDEX p12_pick_input_idx ON p12_pick_input (x)")
            result(b"wide", table_calls=b"exact")
            writer.query(
                "CREATE OR REPLACE FUNCTION p12_pick(bigint) RETURNS text "
                "LANGUAGE sql AS $$SELECT 'revised'::text$$"
            )
            result(b"exact")
            writer.query("DROP FUNCTION p12_pick(integer)")
            result(b"revised")
        finally:
            writer.query("DROP FUNCTION IF EXISTS p12_pick(integer), p12_pick(bigint)")
            writer.query("DROP VIEW p12_pick_view")
            writer.query("DROP TABLE p12_pick_input")


def verify_prepared_native_routine_binding(port):
    for sql, declaration, native, stored in (
        ("SELECT length('abc'::text)", "length(text) RETURNS integer", b"3", b"90"),
        ("SELECT sum(7)", "sum(integer) RETURNS bigint", b"7", b"90"),
    ):
        verify_prepared_native_binding(port, sql, declaration, native, stored)


def verify_prepared_native_binding(port, sql, declaration, native, stored):
    with (contextlib.closing(Connection(port)) as writer,
          contextlib.closing(Connection(port)) as reader):
        reader.query("SET search_path TO public, pg_catalog")
        name = b"native_call"
        assert cycle(reader, [parse(sql, name=name)]) == []

        def result(expected):
            payload = struct.pack("!Hi", 1, len(expected)) + expected
            assert cycle(reader, [bind(statement=name), frame(b"E", bytes(5))]) == [(b"D", payload)]

        writer.query(f"CREATE FUNCTION public.{declaration} LANGUAGE sql AS $$SELECT 90$$")
        try:
            assert reader.query(sql) == [[stored.decode()]]
            result(native)
            reader.query("SET search_path TO pg_catalog, public")
            result(native)
            reader.query("SET search_path TO public, pg_catalog")
            result(stored)
        finally:
            writer.query(f"DROP FUNCTION public.{declaration.split(' RETURNS ', 1)[0]}")


def verify_prepared_record_routine_binding(port):
    with (contextlib.closing(Connection(port)) as writer,
          contextlib.closing(Connection(port)) as reader):
        reader.query("SET search_path TO public, pg_catalog")
        name = b"native_record"
        call = "pg_stat_file('base', false)"
        assert cycle(reader, [parse(f"SELECT ({call}).*", name=name)]) == []
        execute = [bind(statement=name), frame(b"E", bytes(5))]
        original = cycle(reader, execute)
        assert len(original) == 1 and original[0][0] == b"D", original
        writer.query(
            "CREATE FUNCTION public.pg_stat_file(text, boolean) RETURNS text "
            "LANGUAGE sql AS $$SELECT 'shadow'::text$$"
        )
        try:
            assert reader.query(f"SELECT {call}") == [["shadow"]]
            response = cycle(reader, execute)
            assert len(response) == 1 and response[0][0] == b"D", response
            assert response[0][1][:2] == original[0][1][:2]
        finally:
            writer.query("DROP FUNCTION public.pg_stat_file(text, boolean)")


def verify_prepared_routine_result_description(port):
    with (contextlib.closing(Connection(port)) as writer,
          contextlib.closing(Connection(port)) as reader):
        writer.query("CREATE FUNCTION p12_shape(bigint) RETURNS integer LANGUAGE sql AS $$SELECT 1$$")
        name = b"routine_shape"
        describe = frame(b"D", b"S" + name + b"\0")
        try:
            assert cycle(reader, [parse("SELECT p12_shape(1)", name=name)]) == []
            original = cycle(reader, [describe])
            assert len(original) == 1 and original[0][0] == b"T", original
            writer.query("CREATE FUNCTION p12_shape(integer) RETURNS text LANGUAGE sql AS $$SELECT 'new'::text$$")
            assert cycle(reader, [describe]) == original
            writer.query("CREATE OR REPLACE FUNCTION p12_shape(bigint) RETURNS integer LANGUAGE sql AS $$SELECT 2$$")
            assert cycle(reader, [describe]) == [(b"E", "0A000")]
        finally:
            writer.query("DROP FUNCTION IF EXISTS p12_shape(integer), p12_shape(bigint)")


def verify_recovered_scalar_sql_routine(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query("SELECT p12_sum(3)") == [["7"]]
        assert connection.query(
            "SELECT pronargdefaults, proargnames, proisstrict FROM pg_catalog.pg_proc "
            "WHERE proname = 'p12_sum'"
        ) == [["1", "{x,y}", "t"]]
        connection.query("DROP FUNCTION public.p12_sum(integer, integer)")
        try:
            connection.query("SELECT p12_sum(3)")
        except WireError as error:
            assert error.sqlstate == "42883", error
        else:
            raise AssertionError("dropped routine remains callable")


def verify_procedure_catalog(port):
    select = (
        "SELECT oid, pronamespace, prokind, proisstrict, proretset, provolatile, "
        "proparallel, pronargs, pronargdefaults, prorettype, proargtypes, proallargtypes, "
        "proargmodes, proargnames, prosrc "
        "FROM pg_catalog.pg_proc WHERE proname = 'p12_catalog_probe'"
    )
    with contextlib.closing(Connection(port)) as writer, contextlib.closing(Connection(port)) as reader:
        visibility = (
            "SELECT pg_catalog.pg_type_is_visible(23::oid), "
            "pg_catalog.pg_type_is_visible(1007::oid), "
            "pg_catalog.pg_type_is_visible(0::oid), "
            "pg_catalog.pg_type_is_visible(NULL::oid)"
        )
        assert reader.query(visibility) == [["t", "t", None, None]]
        reader.query("SET search_path TO public, pg_catalog")
        assert reader.query(visibility) == [["t", "t", None, None]]
        reader.query("RESET search_path")
        assert reader.query(
            "SELECT proname, proargtypes, prorettype, procost, proisstrict, provolatile "
            "FROM pg_catalog.pg_proc WHERE oid IN (1081, 1597, 1642, 2079, 2080, 2081) ORDER BY oid"
        ) == [
            ["format_type", "26 23", "25", "1", "f", "s"],
            ["pg_encoding_to_char", "23", "19", "1", "t", "s"],
            ["pg_get_userbyid", "26", "19", "1", "t", "s"],
            ["pg_table_is_visible", "26", "16", "10", "t", "s"],
            ["pg_type_is_visible", "26", "16", "10", "t", "s"],
            ["pg_function_is_visible", "26", "16", "10", "t", "s"],
        ]
        assert reader.query(
            "SELECT pg_get_userbyid(10::oid), pg_get_userbyid(0::oid), pg_get_userbyid(NULL::oid)"
        ) == [["postgres", "unknown (OID=0)", None]]
        assert reader.query(
            "SELECT obj_description(1344::oid, 'pg_proc'), obj_description(0::oid, 'pg_proc'), "
            "obj_description(1344::oid, 'pg_class'), obj_description(NULL::oid, 'pg_proc')"
        ) == [["square root", None, None, None]]
        assert reader.query(
            "SELECT oid, proname, pronamespace, proargtypes, proargnames, prorettype, "
            "proisstrict, provolatile, proparallel, prosrc FROM pg_catalog.pg_proc "
            "WHERE oid IN (936, 1397, 1598, 2073, 2074, 6339, 6431, 6432, 6433) ORDER BY oid"
        ) == [
            ["936", "substring", "11", "25 23 23", None, "25", "t", "i", "s", "text_substr"],
            ["1397", "abs", "11", "23", None, "23", "t", "i", "s", "int4abs"],
            ["1598", "random", "11", "", None, "701", "t", "v", "r", "drandom"],
            ["2073", "substring", "11", "25 25", None, "25", "t", "i", "s", "textregexsubstr"],
            ["2074", "substring", "11", "25 25 25", None, "25", "t", "i", "s", ""],
            ["6339", "random", "11", "23 23", "{min,max}", "23", "t", "v", "r", "int4random"],
            ["6431", "random", "11", "1082 1082", "{min,max}", "1082", "t", "v", "r", "date_random"],
            ["6432", "random", "11", "1114 1114", "{min,max}", "1114", "t", "v", "r", "timestamp_random"],
            ["6433", "random", "11", "1184 1184", "{min,max}", "1184", "t", "v", "r", "timestamptz_random"],
        ]
        assert reader.query(
            "SELECT oid, proname, proargtypes, prorettype, prosrc, pg_function_is_visible(oid) "
            "FROM pg_catalog.pg_proc WHERE oid IN (1344, 1345, 1346, 1368, 1730, 1738, 2169) ORDER BY oid"
        ) == [
            ["1344", "sqrt", "701", "701", "dsqrt", "t"],
            ["1345", "cbrt", "701", "701", "dcbrt", "t"],
            ["1346", "pow", "701 701", "701", "dpow", "t"],
            ["1368", "power", "701 701", "701", "dpow", "t"],
            ["1730", "sqrt", "1700", "1700", "numeric_sqrt", "t"],
            ["1738", "pow", "1700 1700", "1700", "numeric_power", "t"],
            ["2169", "power", "1700 1700", "1700", "numeric_power", "t"],
        ]
        assert reader.query(
            "SELECT p.oid, p.proname, p.proargtypes, p.prosrc, l.lanname "
            "FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_language l ON p.prolang = l.oid "
            "WHERE p.proname IN ('exp', 'ln', 'log', 'log10') ORDER BY p.oid"
        ) == [
            ["1194", "log10", "701", "dlog10", "internal"],
            ["1340", "log", "701", "dlog10", "internal"],
            ["1341", "ln", "701", "dlog1", "internal"],
            ["1347", "exp", "701", "dexp", "internal"],
            ["1481", "log10", "1700", "", "sql"],
            ["1732", "exp", "1700", "numeric_exp", "internal"],
            ["1734", "ln", "1700", "numeric_ln", "internal"],
            ["1736", "log", "1700 1700", "numeric_log", "internal"],
            ["1741", "log", "1700", "", "sql"],
        ]
        assert reader.query(
            "SELECT oid, proname, proargtypes, prorettype, prosrc "
            "FROM pg_catalog.pg_proc WHERE oid IN "
            "(1342, 1343, 1707, 1708, 1709, 1710, 1711, 1712, 2167, 2308, 2309, 2320) ORDER BY oid"
        ) == [
            ["1342", "round", "701", "701", "dround"],
            ["1343", "trunc", "701", "701", "dtrunc"],
            ["1707", "round", "1700 23", "1700", "numeric_round"],
            ["1708", "round", "1700", "1700", ""],
            ["1709", "trunc", "1700 23", "1700", "numeric_trunc"],
            ["1710", "trunc", "1700", "1700", ""],
            ["1711", "ceil", "1700", "1700", "numeric_ceil"],
            ["1712", "floor", "1700", "1700", "numeric_floor"],
            ["2167", "ceiling", "1700", "1700", "numeric_ceil"],
            ["2308", "ceil", "701", "701", "dceil"],
            ["2309", "floor", "701", "701", "dfloor"],
            ["2320", "ceiling", "701", "701", "dceil"],
        ]
        assert reader.query(
            "SELECT oid, proname, proargtypes, prosrc FROM pg_catalog.pg_proc "
            "WHERE proname IN ('sign', 'mod', 'div', 'factorial', 'gcd', 'lcm') ORDER BY oid"
        ) == [
            ["940", "mod", "21 21", "int2mod"],
            ["941", "mod", "23 23", "int4mod"],
            ["947", "mod", "20 20", "int8mod"],
            ["1376", "factorial", "20", "numeric_fac"],
            ["1706", "sign", "1700", "numeric_sign"],
            ["1728", "mod", "1700 1700", "numeric_mod"],
            ["1973", "div", "1700 1700", "numeric_div_trunc"],
            ["2310", "sign", "701", "dsign"],
            ["5044", "gcd", "23 23", "int4gcd"],
            ["5045", "gcd", "20 20", "int8gcd"],
            ["5046", "lcm", "23 23", "int4lcm"],
            ["5047", "lcm", "20 20", "int8lcm"],
            ["5048", "gcd", "1700 1700", "numeric_gcd"],
            ["5049", "lcm", "1700 1700", "numeric_lcm"],
        ]
        assert reader.query(
            "SELECT oid, proname, proargtypes, prorettype, prosrc "
            "FROM pg_catalog.pg_proc WHERE oid BETWEEN 1600 AND 1610 "
            "OR oid BETWEEN 2462 AND 2467 OR oid BETWEEN 2731 AND 2738 ORDER BY oid"
        ) == [
            ["1600", "asin", "701", "701", "dasin"],
            ["1601", "acos", "701", "701", "dacos"],
            ["1602", "atan", "701", "701", "datan"],
            ["1603", "atan2", "701 701", "701", "datan2"],
            ["1604", "sin", "701", "701", "dsin"],
            ["1605", "cos", "701", "701", "dcos"],
            ["1606", "tan", "701", "701", "dtan"],
            ["1607", "cot", "701", "701", "dcot"],
            ["1608", "degrees", "701", "701", "degrees"],
            ["1609", "radians", "701", "701", "radians"],
            ["1610", "pi", "", "701", "dpi"],
            ["2462", "sinh", "701", "701", "dsinh"],
            ["2463", "cosh", "701", "701", "dcosh"],
            ["2464", "tanh", "701", "701", "dtanh"],
            ["2465", "asinh", "701", "701", "dasinh"],
            ["2466", "acosh", "701", "701", "dacosh"],
            ["2467", "atanh", "701", "701", "datanh"],
            ["2731", "asind", "701", "701", "dasind"],
            ["2732", "acosd", "701", "701", "dacosd"],
            ["2733", "atand", "701", "701", "datand"],
            ["2734", "atan2d", "701 701", "701", "datan2d"],
            ["2735", "sind", "701", "701", "dsind"],
            ["2736", "cosd", "701", "701", "dcosd"],
            ["2737", "tand", "701", "701", "dtand"],
            ["2738", "cotd", "701", "701", "dcotd"],
        ]
        writer.query("BEGIN")
        writer.query(
            "CREATE FUNCTION p12_catalog_probe(x integer DEFAULT 1) "
            "RETURNS TABLE(a integer, b text) LANGUAGE sql STABLE STRICT "
            "AS $$SELECT x, 'value'::text$$"
        )
        assert reader.query(select) == []
        row, = writer.query(select)
        writer.query(
            "CREATE FUNCTION p12_language_probe() RETURNS integer LANGUAGE plpgsql "
            "AS $$BEGIN RETURN 1; END$$"
        )
        assert writer.query(
            "SELECT p.proname, l.lanname, l.lanispl, l.lanpltrusted "
            "FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_language l ON l.oid = p.prolang "
            "WHERE p.oid IN (1397, 2074) OR p.proname IN ('p12_catalog_probe', 'p12_language_probe') "
            "ORDER BY p.oid"
        ) == [
            ["abs", "internal", "f", "f"], ["substring", "sql", "f", "t"],
            ["p12_catalog_probe", "sql", "f", "t"], ["p12_language_probe", "plpgsql", "t", "t"],
        ]
        assert writer.query(
            "SELECT proname, procost, prorows FROM pg_catalog.pg_proc "
            "WHERE oid IN (1397, 2074) OR proname IN ('p12_catalog_probe', 'p12_language_probe') "
            "ORDER BY oid"
        ) == [
            ["abs", "1", "0"], ["substring", "1", "0"],
            ["p12_catalog_probe", "100", "1000"], ["p12_language_probe", "100", "0"],
        ]
        writer.query("DROP FUNCTION p12_language_probe()")
        assert writer.query(
            "SELECT r.rolname FROM pg_catalog.pg_proc p "
            "JOIN pg_catalog.pg_roles r ON p.proowner = r.oid "
            "WHERE p.proname = 'p12_catalog_probe' OR p.oid = 1397 ORDER BY p.oid"
        ) == [["postgres"], ["postgres"]]
        oid, *metadata = row
        assert int(oid) > 0
        assert metadata == [
            "2200", "f", "t", "t", "s", "u", "1", "1", "2249",
            "23", "{23,23,25}", "{i,t,t}", "{x,a,b}", "SELECT x, 'value'::text",
        ]
        writer.query("COMMIT")
        assert reader.query(select) == [row]
        assert reader.query(
            "SELECT proargtypes[0], proargtypes[1], proargtypes::oid[] "
            "FROM pg_catalog.pg_proc WHERE proname = 'p12_catalog_probe'"
        ) == [["23", None, "[0:0]={23}"]]
        binary_query = "SELECT proargtypes FROM pg_catalog.pg_proc WHERE proname = 'p12_catalog_probe'"
        binary_value = struct.pack("!7I", 1, 0, 26, 1, 0, 4, 23)
        response = cycle(reader, [parse(binary_query), bind(results=(1,)), frame(b"E", bytes(5))])
        assert response == [(b"D", struct.pack("!Hi", 1, len(binary_value)) + binary_value)], response
        writer.query("BEGIN")
        writer.query(
            "CREATE OR REPLACE FUNCTION p12_catalog_probe(x integer DEFAULT 1) "
            "RETURNS TABLE(a integer, b text) LANGUAGE sql VOLATILE STRICT "
            "AS $$SELECT x, 'new'::text$$"
        )
        assert writer.query(select)[0][0] == oid
        assert writer.query(select)[0][5] == "v"
        assert reader.query(select) == [row]
        writer.query("ROLLBACK")
        assert writer.query(select) == [row]
        writer.query("DROP FUNCTION p12_catalog_probe(integer)")
        assert reader.query(select) == []


def verify_json_procedure_catalog(port):
    with contextlib.closing(Connection(port)) as connection:
        rows = connection.query(
            "SELECT oid, proname, proargtypes, prorettype, prosrc, provolatile, "
            "proisstrict, proparallel, pg_function_is_visible(oid), obj_description(oid, 'pg_proc') "
            "FROM pg_catalog.pg_proc WHERE proname IN "
            "('array_to_json', 'row_to_json', 'to_json', 'to_jsonb', "
            "'json_array_length', 'jsonb_array_length', 'json_typeof', 'jsonb_typeof') ORDER BY oid"
        )
        assert rows == [
            ["3153", "array_to_json", "2277", "114", "array_to_json", "s", "t", "s", "t", "map array to json"],
            ["3154", "array_to_json", "2277 16", "114", "array_to_json_pretty", "s", "t", "s", "t",
             "map array to json with optional pretty printing"],
            ["3155", "row_to_json", "2249", "114", "row_to_json", "s", "t", "s", "t", "map row to json"],
            ["3156", "row_to_json", "2249 16", "114", "row_to_json_pretty", "s", "t", "s", "t",
             "map row to json with optional pretty printing"],
            ["3176", "to_json", "2283", "114", "to_json", "s", "t", "s", "t", "map input to json"],
            ["3207", "jsonb_array_length", "3802", "23", "jsonb_array_length", "i", "t", "s", "t",
             "length of jsonb array"],
            ["3210", "jsonb_typeof", "3802", "25", "jsonb_typeof", "i", "t", "s", "t",
             "get the type of a jsonb value"],
            ["3787", "to_jsonb", "2283", "3802", "to_jsonb", "s", "t", "s", "t", "map input to jsonb"],
            ["3956", "json_array_length", "114", "23", "json_array_length", "i", "t", "s", "t",
             "length of json array"],
            ["3968", "json_typeof", "114", "25", "json_typeof", "i", "t", "s", "t",
             "get the type of a json value"],
        ]
        assert connection.query(
            "SELECT json_array_length(pg_catalog.array_to_json(ARRAY[1, 2])), "
            "json_typeof(pg_catalog.row_to_json(ROW(1, 's'::text))), "
            "json_typeof(pg_catalog.to_json(2)), jsonb_typeof(pg_catalog.to_jsonb(false))"
        ) == [["2", "object", "number", "boolean"]]


def verify_json_constructor_catalog(port):
    with contextlib.closing(Connection(port)) as connection:
        rows = connection.query(
            "SELECT oid, proname, prosrc, proargtypes, provariadic, proallargtypes, "
            "proargmodes, proisstrict, pg_get_function_identity_arguments(oid), "
            "pg_get_function_arguments(oid), pg_function_is_visible(oid) "
            "FROM pg_catalog.pg_proc WHERE proname IN "
            "('json_build_array', 'json_build_object', 'jsonb_build_array', 'jsonb_build_object') "
            "ORDER BY oid"
        )
        expected = []
        for oid, name in (
            (3198, "json_build_array"), (3200, "json_build_object"),
            (3271, "jsonb_build_array"), (3273, "jsonb_build_object"),
        ):
            variadic = 'VARIADIC "any"'
            expected.extend([
                [str(oid), name, name, "2276", "2276", "{2276}", "{v}", "f", variadic, variadic, "t"],
                [str(oid + 1), name, name + "_noargs", "", "0", None, None, "f", "", "", "t"],
            ])
        assert rows == expected
        assert connection.query("SELECT typname, format_type(oid, -1) FROM pg_type WHERE oid = 2276") == [
            ["any", '"any"']
        ]
        assert connection.query(
            "SELECT json_array_length(pg_catalog.json_build_array()), "
            "json_array_length(pg_catalog.json_build_array(1, NULL, true)), "
            "jsonb_array_length(pg_catalog.jsonb_build_array(VARIADIC ARRAY[1, 2])), "
            "pg_catalog.json_build_object()::text, pg_catalog.jsonb_build_object('k', 2) ->> 'k'"
        ) == [["0", "3", "2", "{}", "2"]]


def verify_mixed_native_variadic_calls(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("BEGIN")
        try:
            connection.query(
                "CREATE FUNCTION public.jsonb_build_array(integer) RETURNS text "
                "LANGUAGE sql AS $$SELECT 'stored array'$$"
            )
            connection.query(
                "CREATE FUNCTION public.format(integer) RETURNS text "
                "LANGUAGE sql AS $$SELECT 'stored format'$$"
            )
            connection.query(
                "CREATE FUNCTION public.format(text, integer) RETURNS text "
                "LANGUAGE sql AS $$SELECT 'stored substitution'$$"
            )
            assert connection.query(
                "SELECT jsonb_build_array(7), jsonb_build_array(7::bigint), "
                "jsonb_build_array(VARIADIC ARRAY[7]), jsonb_build_array(), "
                "format(7), format('%s'::text, 7), format('%s'::text, 7::bigint), "
                "format('%s'::text, VARIADIC ARRAY[7]), "
                "format(VARIADIC 7), pg_catalog.format(VARIADIC '%%')"
            ) == [["stored array", "[7]", "[7]", "[]",
                   "stored format", "stored substitution", "7", "7", "stored format", "%"]]
            execute = frame(b"E", b"\0" + struct.pack("!I", 0))
            for oids, expected_oid, value, output in (
                ((23,), 23, b"7", b"stored format"),
                ((), 25, b"literal", b"literal"),
            ):
                response = cycle(
                    connection,
                    [parse("SELECT format($1)", oids), frame(b"D", b"S\0"),
                     bind((value,)), execute],
                    parameter_description=True,
                )
                assert (b"t", struct.pack("!HI", 1, expected_oid)) in response, response
                assert (b"D", struct.pack("!Hi", 1, len(output)) + output) in response, response
            connection.query(
                "CREATE FUNCTION public.format(template text, values_arg integer[]) RETURNS text "
                "LANGUAGE sql AS $$SELECT 'stored packed array'$$"
            )
            assert connection.query(
                "SELECT format('%s', VARIADIC ARRAY[7]), "
                "pg_catalog.format('%s', VARIADIC ARRAY[7]), "
                "format('%s', VARIADIC ARRAY['text value']), "
                "format(template => '%s', VARIADIC values_arg => ARRAY[7]), "
                "format(values_arg => ARRAY[7], template => '%s')"
            ) == [["stored packed array", "7", "text value",
                   "stored packed array", "stored packed array"]]
            assert connection.query(
                "SELECT pg_catalog.jsonb_build_array(VARIADIC '1 2'::oidvector), "
                "pg_catalog.json_build_array(VARIADIC '1 2'::int2vector), "
                "pg_catalog.format('%s %s', VARIADIC '1 2'::oidvector)"
            ) == [['["1", "2"]', "[1, 2]", "1 2"]]
            packed_query = "SELECT format($1, VARIADIC $2)"
            fixed_response = cycle(
                connection,
                [parse("SELECT pg_catalog.format(VARIADIC $1)", ()), frame(b"D", b"S\0"),
                 bind((b"%%",)), execute],
                parameter_description=True,
            )
            assert (b"t", struct.pack("!HI", 1, 25)) in fixed_response, fixed_response
            assert (b"D", struct.pack("!Hi", 1, 1) + b"%") in fixed_response, fixed_response
            defaulted = cycle(
                connection,
                [parse("SELECT pg_catalog.jsonb_set($1, '{x}'::text[], VARIADIC $2)", ()),
                 frame(b"D", b"S\0"), bind((b"{}", b"1")), execute],
                parameter_description=True,
            )
            assert (b"t", struct.pack("!HII", 2, 3802, 3802)) in defaulted, defaulted
            updated_json = b'{"x": 1}'
            assert (b"D", struct.pack("!Hi", 1, len(updated_json)) + updated_json) in defaulted, defaulted
            response = cycle(
                connection,
                [parse(packed_query, (0, 1007)), frame(b"D", b"S\0"),
                 bind((b"%s", b"{7}")), execute],
                parameter_description=True,
            )
            assert (b"t", struct.pack("!HII", 2, 25, 1007)) in response, response
            packed_result = b"stored packed array"
            assert (b"D", struct.pack("!Hi", 1, len(packed_result)) + packed_result) in response, response
            connection.query("SAVEPOINT packed_parameters")
            response = cycle(connection, [parse(packed_query, ())])
            assert (b"E", "42725") in response, response
            connection.query("ROLLBACK TO packed_parameters")
            for native_query in (
                "SELECT pg_catalog.format($1, VARIADIC $2)",
                "SELECT pg_catalog.jsonb_build_array(VARIADIC $1)",
            ):
                response = cycle(connection, [parse(native_query, ())])
                assert (b"E", "42804") in response, (native_query, response)
                connection.query("ROLLBACK TO packed_parameters")
            connection.query("RELEASE packed_parameters")
            connection.query("DROP FUNCTION public.format(text, integer[])")
            connection.query(
                "CREATE FUNCTION public.format(integer, integer[]) RETURNS text "
                "LANGUAGE sql AS $$SELECT 'stored integer control'$$"
            )
            connection.query("SAVEPOINT packed_native_winner")
            response = cycle(connection, [parse("SELECT format('%s'::text, VARIADIC $1)", ())])
            assert (b"E", "42804") in response, response
            connection.query("ROLLBACK TO packed_native_winner")
            connection.query("RELEASE packed_native_winner")
            connection.query(
                "CREATE FUNCTION public.jsonb_set(replacement jsonb, jsonb_in jsonb, path text[]) "
                "RETURNS jsonb LANGUAGE sql AS $$SELECT '{}'::jsonb$$"
            )
            connection.query("SET LOCAL search_path TO public, pg_catalog")
            connection.query("SAVEPOINT misplaced_variadic")
            response = cycle(connection, [parse(
                "SELECT jsonb_set(jsonb_in => '{}'::jsonb, path => $1, VARIADIC replacement => $1)", ()
            )])
            assert (b"E", "42883") in response, response
            connection.query("ROLLBACK TO misplaced_variadic")
            connection.query("RELEASE misplaced_variadic")
            try:
                connection.query("SELECT jsonb_build_array('x')")
            except WireError as error:
                assert error.sqlstate == "42725", error
            else:
                raise AssertionError("ambiguous variadic overload was accepted")
        finally:
            connection.query("ROLLBACK")


NATIVE_CALL_VIEWS = (
    ("p12_native_count_view", "count(7)", "pg_catalog.count(", [["1"]]),
    ("p12_native_count_window", "count(7) OVER ()", "pg_catalog.count(", [["1"]]),
    ("p12_native_count_star", "count(*) FROM p12_native_call_input", "pg_catalog.count(*)", [["2"]]),
    ("p12_native_count_star_window", "count(*) OVER () FROM p12_native_call_input",
     "pg_catalog.count(*) OVER", [["2"], ["2"]]),
    ("p12_native_ranking_window", "row_number() OVER (ORDER BY n) FROM p12_native_call_input",
     "pg_catalog.row_number() OVER", [["1"], ["2"]]),
    ("p12_native_sum_view", "sum(n) FROM p12_native_call_input", "sum(", [["3"]]),
    ("p12_native_named_window",
     "string_agg(delimiter => ','::text, value => n::text) OVER "
     "(ORDER BY n ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) FROM p12_native_call_input",
     "string_agg(delimiter =>", [["1,2"], ["1,2"]]),
)

NATIVE_CALL_ROUTINES = (
    ("p12_native_count_atomic", "BEGIN ATOMIC SELECT count(*) FROM p12_native_call_input; END",
     "pg_catalog.count(*)", "2"),
    ("p12_native_count_atomic_no_from", "BEGIN ATOMIC SELECT count(*); END", "pg_catalog.count(*)", "1"),
    ("p12_native_rank_atomic_no_from", "BEGIN ATOMIC SELECT row_number() OVER (); END",
     "pg_catalog.row_number()", "1"),
    ("p12_native_count_return", "RETURN count(*) + 1", "pg_catalog.count(*)", "2"),
)


def create_native_call_definitions(connection):
    connection.query("CREATE TABLE p12_native_call_input (n integer)")
    connection.query("INSERT INTO p12_native_call_input VALUES (1), (2)")
    for name, expression, _, _ in NATIVE_CALL_VIEWS:
        call, separator, source = expression.partition(" FROM ")
        connection.query(f"CREATE VIEW {name} AS SELECT {call} AS n{separator}{source}")
    for name, body, _, _ in NATIVE_CALL_ROUTINES:
        connection.query(f"CREATE FUNCTION {name}() RETURNS bigint LANGUAGE SQL {body}")
    connection.query(
        "CREATE FUNCTION public.count(integer) RETURNS integer "
        "LANGUAGE sql AS $$SELECT 44$$"
    )
    connection.query("CREATE FUNCTION public.count() RETURNS integer LANGUAGE sql AS 'SELECT 42'")
    connection.query("CREATE FUNCTION public.row_number() RETURNS integer LANGUAGE sql AS 'SELECT 42'")
    connection.query("CREATE FUNCTION public.sum(bigint) RETURNS integer LANGUAGE sql AS 'SELECT 42'")
    connection.query(
        "CREATE FUNCTION public.string_agg(integer, integer) RETURNS integer LANGUAGE sql AS 'SELECT 42'"
    )


def verify_native_call_definitions(connection):
    assert connection.query("SELECT count(7)") == [["44"]]
    for name in ("p12_native_count_view", "p12_native_count_window"):
        definition, = connection.query(f"SELECT pg_get_viewdef('{name}'::regclass)")[0]
        assert connection.query(definition) == [["1"]], definition
    connection.query("SET search_path TO public, pg_catalog")
    try:
        assert connection.query("SELECT count(7), count(), row_number()") == [["44", "42", "42"]]
        for name, _, spelling, expected in NATIVE_CALL_VIEWS:
            assert connection.query(f"SELECT n FROM {name}") == expected
            definition, = connection.query(f"SELECT pg_get_viewdef('{name}'::regclass)")[0]
            assert spelling in definition, definition
            assert "pg_catalog.sum(" not in definition and "pg_catalog.string_agg(" not in definition, definition
            assert connection.query(definition) == expected, definition
        for name, _, spelling, expected in NATIVE_CALL_ROUTINES:
            assert connection.query(f"SELECT {name}()") == [[expected]]
            definition, = connection.query(f"SELECT pg_get_functiondef('{name}()'::regprocedure)")[0]
            assert spelling in definition, definition
            replay = f"{name}_replay"
            connection.query(definition.replace(f"{name}(", f"{replay}(", 1))
            assert connection.query(f"SELECT {replay}()") == [[expected]]
            connection.query(f"DROP FUNCTION {replay}()")
    finally:
        connection.query("RESET search_path")


def verify_aggregate_and_stored_overloads(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT oid, proname, prokind, proisstrict, proargtypes, prorettype "
            "FROM pg_catalog.pg_proc WHERE oid BETWEEN 2100 AND 2114 "
            "AND oid <> 2112 ORDER BY oid"
        ) == [
            [str(oid), name, "a", "f", str(argument), str(result)]
            for oid, name, argument, result in (
                (2100, "avg", 20, 1700), (2101, "avg", 23, 1700),
                (2102, "avg", 21, 1700), (2103, "avg", 1700, 1700),
                (2104, "avg", 700, 701), (2105, "avg", 701, 701),
                (2106, "avg", 1186, 1186), (2107, "sum", 20, 1700),
                (2108, "sum", 23, 20), (2109, "sum", 21, 20),
                (2110, "sum", 700, 700), (2111, "sum", 701, 701),
                (2113, "sum", 1186, 1186), (2114, "sum", 1700, 1700),
            )
        ]
        assert connection.query(
            "SELECT 'pg_catalog.sum(integer)'::regprocedure::oid, "
            "'pg_catalog.avg(interval)'::regprocedure::oid, "
            "avg(6::integer)::integer, sum(7::integer)"
        ) == [["2108", "2106", "6", "7"]]
        assert connection.query(
            "SELECT oid, proname, prokind, provolatile, proargnames, prorettype "
            "FROM pg_catalog.pg_proc WHERE oid IN "
            "('min(integer)'::regprocedure::oid, 'max(pg_lsn)'::regprocedure::oid, "
            "'max(uuid)'::regprocedure::oid, 'min(uuid)'::regprocedure::oid, "
            "'array_agg(anynonarray)'::regprocedure::oid, "
            "'json_agg(anyelement)'::regprocedure::oid, "
            "'string_agg(text,text)'::regprocedure::oid, "
            "'string_agg(bytea,bytea)'::regprocedure::oid) ORDER BY oid"
        ) == [
            ["2132", "min", "a", "i", None, "23"],
            ["2335", "array_agg", "a", "i", None, "2277"],
            ["3175", "json_agg", "a", "s", None, "114"],
            ["3538", "string_agg", "a", "i", "{value,delimiter}", "25"],
            ["3545", "string_agg", "a", "i", "{value,delimiter}", "17"],
            ["4189", "max", "a", "i", None, "3220"],
            ["6517", "max", "a", "i", None, "2950"],
            ["6518", "min", "a", "i", None, "2950"],
        ]
        assert connection.query("SELECT array_agg('x'::text)") == [["{x}"]]
        connection.query("BEGIN")
        try:
            connection.query(
                "CREATE FUNCTION public.array_agg(text[]) RETURNS integer LANGUAGE sql AS 'SELECT 41'"
            )
            connection.query(
                "CREATE FUNCTION public.array_agg(text) RETURNS integer LANGUAGE sql AS 'SELECT 42'"
            )
            assert connection.query(
                "SELECT array_agg(ARRAY['x']::text[]), array_agg('x'::text), "
                "pg_catalog.array_agg('x'::text)"
            ) == [["41", "42", "{x}"]]
            create_native_call_definitions(connection)
            connection.query(
                "CREATE FUNCTION public.sum(value text) RETURNS integer "
                "LANGUAGE sql AS $$SELECT 42$$"
            )
            assert connection.query(
                "SELECT count(7), sum('x'::text), count(*), sum(7), sum(value => 'x')"
            ) == [["44", "42", "1", "7", "42"]]
            assert connection.query(
                "SELECT sum(VARIADIC 'x'::text), sum(VARIADIC value => 'x'::text)"
            ) == [["42", "42"]]
            connection.query(
                "CREATE FUNCTION public.sum(value integer) RETURNS integer "
                "LANGUAGE sql AS $$SELECT 71$$"
            )
            assert connection.query("SELECT sum(VARIADIC 7)") == [["7"]]
            connection.query("SET LOCAL search_path TO public, pg_catalog")
            assert connection.query(
                "SELECT sum(VARIADIC 7), pg_catalog.sum(VARIADIC 7)"
            ) == [["71", "7"]]
            connection.query("SET LOCAL search_path TO DEFAULT")
            connection.query("DROP FUNCTION public.sum(integer)")
            verify_native_call_definitions(connection)
            assert connection.query(
                "SELECT id, count(7) FROM generate_series(1, 2) AS x(id) "
                "WHERE sum('x'::text) = 42 ORDER BY id"
            ) == [["1", "44"], ["2", "44"]]
            assert connection.query(
                "SELECT sum(id::text), count(*) FROM generate_series(1, 2) AS x(id) "
                "GROUP BY sum(id::text)"
            ) == [["42", "2"]]
            assert connection.query(
                "SELECT sum(count(*)::text) FROM generate_series(1, 2)"
            ) == [["42"]]
            assert connection.query(
                "SELECT sum(sum(id)) OVER () FROM generate_series(1, 2) AS x(id)"
            ) == [["3"]]
            connection.query(
                "CREATE TABLE p12_aggregate_spelling (x integer DEFAULT sum('x'::text), "
                "CHECK (sum(x::text) = 42))"
            )
            assert connection.query(
                "INSERT INTO p12_aggregate_spelling DEFAULT VALUES RETURNING x"
            ) == [["42"]]
            for sql, sqlstate in (
                ("SELECT sum('x'::text) OVER ()", "42809"),
                ("SELECT sum('x'::text) OVER missing_window", "42809"),
                ("SELECT sum(DISTINCT 'x'::text)", "42809"),
                ("SELECT sum('x'::text ORDER BY 'x'::text)", "42809"),
                ("SELECT sum(sum(id)) FROM generate_series(1, 2) AS x(id)", "42803"),
            ):
                connection.query("SAVEPOINT invalid_aggregate_syntax")
                try:
                    connection.query(sql)
                except WireError as error:
                    assert error.sqlstate == sqlstate, (sql, error)
                else:
                    raise AssertionError(f"invalid aggregate syntax was accepted: {sql}")
                finally:
                    connection.query("ROLLBACK TO invalid_aggregate_syntax")
                    connection.query("RELEASE invalid_aggregate_syntax")
            try:
                connection.query("CREATE TABLE p12_native_aggregate_default (x integer DEFAULT sum(7))")
            except WireError as error:
                assert error.sqlstate == "42803", error
            else:
                raise AssertionError("DEFAULT accepted a native aggregate")
        finally:
            connection.query("ROLLBACK")


def verify_count_overloads(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            """SELECT oid, prokind, prorettype FROM pg_proc WHERE oid IN
               ('pg_catalog.count()'::regprocedure::oid,
                'pg_catalog.count("any")'::regprocedure::oid) ORDER BY oid"""
        ) == [["2147", "a", "20"], ["2803", "a", "20"]]
        connection.query("BEGIN")
        try:
            connection.query("CREATE FUNCTION public.count() RETURNS integer LANGUAGE sql AS 'SELECT 42'")
            assert connection.query("SELECT count(*), count(1)") == [["1", "1"]]
            connection.query("SET LOCAL search_path TO public, pg_catalog")
            assert connection.query("SELECT count(), pg_catalog.count(*)") == [["42", "1"]]
            assert connection.query("SELECT pg_catalog.count(*) OVER ()") == [["1"]]
            for call, message in (
                ("count(*)", "count(*) specified, but count is not an aggregate function"),
                ("public.count(*)", "public.count(*) specified, but public.count is not an aggregate function"),
                ("pg_catalog.count()", "pg_catalog.count(*) must be used to call a parameterless aggregate function"),
            ):
                connection.query("SAVEPOINT count_call")
                try:
                    connection.query(f"SELECT {call}")
                except WireError as error:
                    assert error.sqlstate == "42809", error
                    assert error.fields["M"] == message, error
                else:
                    raise AssertionError(f"unexpected success for {call}")
                finally:
                    connection.query("ROLLBACK TO count_call")
                    connection.query("RELEASE count_call")
        finally:
            connection.query("ROLLBACK")


def verify_window_ranking_overloads(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT oid, proname, prokind, prorettype, pg_function_is_visible(oid) "
            "FROM pg_catalog.pg_proc WHERE oid IN "
            "('pg_catalog.row_number()'::regprocedure::oid, "
            "'pg_catalog.rank()'::regprocedure::oid, "
            "'pg_catalog.dense_rank()'::regprocedure::oid) ORDER BY oid"
        ) == [["3100", "row_number", "w", "20", "t"],
              ["3101", "rank", "w", "20", "t"],
              ["3102", "dense_rank", "w", "20", "t"]]
        connection.query("BEGIN")
        try:
            connection.query(
                "CREATE FUNCTION public.rank() RETURNS bigint LANGUAGE sql AS $$SELECT 42::bigint$$"
            )
            assert connection.query("SELECT rank() OVER ()") == [["1"]]
            connection.query("SAVEPOINT standalone_rank")
            try:
                connection.query("SELECT rank()")
            except WireError as error:
                assert error.sqlstate == "42809", error
            else:
                raise AssertionError("native rank() was accepted without OVER")
            finally:
                connection.query("ROLLBACK TO standalone_rank")
                connection.query("RELEASE standalone_rank")
            connection.query("SET LOCAL search_path TO public, pg_catalog")
            assert connection.query("SELECT rank(), pg_catalog.rank() OVER ()") == [["42", "1"]]
            assert connection.query(
                "SELECT 'rank()'::regprocedure::oid = 'public.rank()'::regprocedure::oid, "
                "pg_function_is_visible(3101::oid)"
            ) == [["t", "f"]]
            for name in ("rank", "public.rank"):
                connection.query("SAVEPOINT stored_rank")
                try:
                    connection.query(f"SELECT {name}() OVER ()")
                except WireError as error:
                    assert error.sqlstate == "42809", error
                else:
                    raise AssertionError(f"OVER accepted the stored {name}() scalar")
                finally:
                    connection.query("ROLLBACK TO stored_rank")
                    connection.query("RELEASE stored_rank")
        finally:
            connection.query("ROLLBACK")


def verify_native_required_arguments(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT count(*) FROM pg_catalog.pg_partition_ancestors(partitionid => NULL::regclass)"
        ) == [["0"]]
        assert connection.query(
            "SELECT count(*) FROM pg_catalog.pg_get_publication_tables("
            "target_relid => NULL::oid, pubnames => NULL::text[])"
        ) == [["0"]]


def verify_native_typed_variadic_overload(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE TABLE native_variadic_table (id integer)")
        connection.query("CREATE PUBLICATION native_variadic_pub FOR TABLE native_variadic_table")
        for marker, oid, value in (
            ("VARIADIC ", 1009, b"{native_variadic_pub}"),
            ("", 25, b"native_variadic_pub"),
        ):
            statement = b"publication_parameter_" + str(oid).encode()
            query = (
                "SELECT relid::regclass::text FROM "
                f"pg_catalog.pg_get_publication_tables({marker}$1)"
            )
            description = cycle(
                connection, [parse(query, name=statement), frame(b"D", b"S" + statement + b"\0")],
                parameter_description=True,
            )
            assert [body for kind, body in description if kind == b"t"] == [struct.pack("!HI", 1, oid)]
            bound = cycle(connection, [bind((value,), statement=statement), frame(b"E", bytes(5))])
            expected = b"native_variadic_table"
            assert bound == [(b"D", struct.pack("!Hi", 1, len(expected)) + expected)], bound
        connection.query("ALTER PUBLICATION native_variadic_pub DROP TABLE native_variadic_table")
        connection.query("BEGIN")
        try:
            connection.query(
                "CREATE FUNCTION public.pg_get_publication_tables(text) RETURNS integer "
                "LANGUAGE sql AS 'SELECT 42'"
            )
            call = "pg_get_publication_tables('native_variadic_pub'::text)"
            assert connection.query(f"SELECT {call}") == []
            connection.query("SET LOCAL search_path TO public, pg_catalog")
            assert connection.query(f"SELECT {call}") == [["42"]]
            assert connection.query(f"SELECT pg_catalog.{call}") == []
            assert connection.query(
                "SELECT pg_get_publication_tables(VARIADIC ARRAY['native_variadic_pub']::text[])"
            ) == []
            assert connection.query(
                "SELECT pg_get_publication_tables('native_variadic_pub'::text, 'native_variadic_pub'::text)"
            ) == []
            assert connection.query(
                "SELECT pg_get_publication_tables(ARRAY['native_variadic_pub']::text[], NULL::integer)"
            ) == []
            assert connection.query(
                "SELECT pg_catalog.pg_get_publication_tables("
                "ARRAY['native_variadic_pub']::text[], VARIADIC NULL::integer)"
            ) == []
        finally:
            connection.query("ROLLBACK")
            connection.query("DROP PUBLICATION native_variadic_pub")
            connection.query("DROP TABLE native_variadic_table")


def verify_json_native_defaults(port):
    with contextlib.closing(Connection(port)) as connection:
        rows = connection.query(
            "SELECT oid, proname, proargtypes, pronargs, pronargdefaults, "
            "pg_get_function_identity_arguments(oid), pg_get_function_arguments(oid) "
            "FROM pg_proc WHERE proname IN ('jsonb_set', 'jsonb_insert') ORDER BY oid"
        )
        prefix = "jsonb_in jsonb, path text[], replacement jsonb, "
        assert rows == [
            ["3305", "jsonb_set", "3802 1009 3802 16", "4", "1",
             prefix + "create_if_missing boolean", prefix + "create_if_missing boolean DEFAULT true"],
            ["3579", "jsonb_insert", "3802 1009 3802 16", "4", "1",
             prefix + "insert_after boolean", prefix + "insert_after boolean DEFAULT false"],
        ]
        assert connection.query(
            "SELECT pg_catalog.jsonb_set('{}'::jsonb, ARRAY['a'], '1'::jsonb) ->> 'a', "
            "pg_catalog.jsonb_set('{}'::jsonb, ARRAY['a'], '1'::jsonb, false) ->> 'a', "
            "pg_catalog.jsonb_insert('[2]'::jsonb, ARRAY['0'], '1'::jsonb) ->> 0, "
            "pg_catalog.jsonb_insert('[2]'::jsonb, ARRAY['0'], '1'::jsonb, true) ->> 0"
        ) == [["1", None, "1", "2"]]
        statement = b"jsonb_default_call"
        description = cycle(
            connection,
            [parse("SELECT pg_catalog.jsonb_set($1, $2, $3) ->> 'a'", name=statement),
             frame(b"D", b"S" + statement + b"\0")],
            parameter_description=True,
        )
        assert description[0] == (b"t", struct.pack("!HIII", 3, 3802, 1009, 3802)), description
        for value in (b"1", b"2"):
            assert cycle(
                connection,
                [bind((b"{}", b"{a}", value), statement=statement), frame(b"E", bytes(5))],
            ) == [(b"D", struct.pack("!Hi", 1, 1) + value)]
        assert connection.query(
            "SELECT pg_catalog.jsonb_set(replacement => '1'::jsonb, jsonb_in => '{}'::jsonb, "
            "path => ARRAY['a']) ->> 'a', "
            "pg_catalog.jsonb_insert('[2]'::jsonb, replacement => '1'::jsonb, "
            "path => ARRAY['0']) ->> 0, "
            "pg_catalog.jsonb_insert(insert_after => true, replacement => '1'::jsonb, "
            "path => ARRAY['0'], jsonb_in => '[2]'::jsonb) ->> 0"
        ) == [["1", "1", "2"]]
        connection.query(
            "CREATE FUNCTION public.jsonb_set(jsonb_in jsonb, path text[], replacement jsonb) "
            'RETURNS jsonb LANGUAGE SQL IMMUTABLE AS $$ SELECT \'{"a":42}\'::jsonb $$'
        )
        call = (
            "SELECT jsonb_set(replacement => '1'::jsonb, jsonb_in => '{}'::jsonb, "
            "path => ARRAY['a']) ->> 'a'"
        )
        assert connection.query(call) == [["1"]]
        connection.query("SET search_path TO public, pg_catalog")
        assert connection.query(call) == [["42"]]
        assert connection.query("SELECT jsonb_set('{}'::jsonb, ARRAY['a'], '1'::jsonb) ->> 'a'") == [["42"]]
        connection.query("RESET search_path")
        connection.query("DROP FUNCTION public.jsonb_set(jsonb, text[], jsonb)")


def verify_routine_array_types(port, *, recovered=False):
    with contextlib.closing(Connection(port)) as connection:
        if not recovered:
            connection.query(
                "CREATE FUNCTION p12_array_result(items text[] DEFAULT ARRAY['default']) "
                "RETURNS text[] LANGUAGE SQL IMMUTABLE AS $$ SELECT items $$"
            )
            connection.query(
                "CREATE FUNCTION p12_array_table(int[]) RETURNS TABLE(items int[]) "
                "LANGUAGE SQL IMMUTABLE AS $$ SELECT $1 $$"
            )
        assert connection.query(
            "SELECT p12_array_result(), p12_array_result(ARRAY['x', 'y'])"
        ) == [["{default}", "{x,y}"]]
        assert connection.query("SELECT items FROM p12_array_table(ARRAY[2, 3])") == [["{2,3}"]]
        if recovered:
            connection.query("DROP FUNCTION p12_array_result(text[]), p12_array_table(int[])")


def verify_varbit_columns(port, *, recovered=False):
    wide = "10101" * 6000
    wide_uncompressible = f"{random.Random(13).getrandbits(32000):032000b}"
    with contextlib.closing(Connection(port)) as connection:
        if not recovered:
            connection.query(
                "CREATE TABLE varbit_columns (id int PRIMARY KEY, "
                "bounded bit varying(5) DEFAULT B'01', wide varbit, "
                "items bit varying(5)[] DEFAULT ARRAY[B'01'::varbit, NULL])"
            )
            connection.query("INSERT INTO varbit_columns(id, wide) VALUES (1, '111'), (2, NULL)")
            connection.query(
                f"INSERT INTO varbit_columns(id, bounded, wide) VALUES (3, B'10101', '{wide}'::varbit)"
            )
            connection.query(
                f"INSERT INTO varbit_columns(id, bounded, wide) VALUES (4, B'0', '{wide_uncompressible}'::varbit)"
            )
            connection.query("UPDATE varbit_columns SET bounded = B'1101' WHERE id = 1")
            connection.query("UPDATE varbit_columns SET items = '[-2:-1]={10101,NULL}' WHERE id = 1")
            connection.query("UPDATE varbit_columns SET items[-1] = B'111' WHERE id = 1")
            for assignment in (
                "bounded = '110110'", "bounded = B'110110'", "bounded = B'110110'::varbit",
                "items = '{110110,NULL}'", "items[-1] = B'110110'",
            ):
                try:
                    connection.query(f"UPDATE varbit_columns SET {assignment} WHERE id = 1")
                except WireError as error:
                    assert error.sqlstate == "22001", (assignment, error)
                else:
                    raise AssertionError(f"expected oversized assignment to fail: {assignment}")
        assert connection.query(
            "SELECT id, bounded, length(wide), octet_length(wide) FROM varbit_columns ORDER BY id"
        ) == [["1", "1101", "3", "1"], ["2", "01", None, None],
              ["3", "10101", "30000", "3750"], ["4", "0", "32000", "4000"]]
        assert connection.query("SELECT items FROM varbit_columns WHERE id IN (1, 2) ORDER BY id") == [
            ["[-2:-1]={10101,111}"], ["{01,NULL}"]
        ]
        assert connection.query(f"SELECT wide = '{wide}'::varbit FROM varbit_columns WHERE id = 3") == [
            ["t"]
        ]
        assert connection.query(
            f"SELECT wide = '{wide_uncompressible}'::varbit FROM varbit_columns WHERE id = 4"
        ) == [["t"]]
        if recovered:
            connection.query("DROP TABLE varbit_columns")


def verify_fixed_bit_columns(port, *, recovered=False):
    with contextlib.closing(Connection(port)) as connection:
        if not recovered:
            connection.query(
                "CREATE TABLE fixed_bit_columns (id int PRIMARY KEY, flag bit, "
                "mask bit(3) DEFAULT B'001', masks bit(3)[])"
            )
            connection.query("INSERT INTO fixed_bit_columns(id, flag, masks) VALUES (1, '1', '{001,NULL}')")
            connection.query("UPDATE fixed_bit_columns SET mask = B'1'::bit(3), masks[2] = B'110' WHERE id = 1")
            for assignment in ("flag = B'01'", "mask = '11'", "mask = B'1111'::varbit",
                               "masks = '{11}'", "masks[2] = B'01'"):
                try:
                    connection.query(f"UPDATE fixed_bit_columns SET {assignment} WHERE id = 1")
                except WireError as error:
                    assert error.sqlstate == "22026", (assignment, error)
                else:
                    raise AssertionError(f"expected wrong width to fail: {assignment}")
        assert connection.query("SELECT flag, mask, masks FROM fixed_bit_columns") == [
            ["1", "100", "{001,110}"]
        ]
        if recovered:
            connection.query("DROP TABLE fixed_bit_columns")


def verify_bit_indexes(port, *, recovered=False, check_plans=False):
    wide_prefix = "0" * 4900
    with contextlib.closing(Connection(port)) as connection:
        if not recovered:
            connection.query("CREATE TABLE bit_index_probe (id int, mask bit(3), bits varbit)")
            connection.query("CREATE INDEX bit_index_probe_mask ON bit_index_probe (mask)")
            connection.query(
                "CREATE UNIQUE INDEX bit_index_probe_bits ON bit_index_probe (id, bits)"
            )
            connection.query(
                "INSERT INTO bit_index_probe VALUES "
                "(1,B'000',B''),(1,B'001',B'0'),(1,B'010',B'00'),"
                "(1,B'011',B'001'),(1,B'100',B'01'),(1,B'101',B'1'),"
                "(1,B'110',NULL),(1,B'111',NULL),(2,B'011',B'001')"
            )
            try:
                connection.query("INSERT INTO bit_index_probe VALUES (1,B'111',B'00')")
            except WireError as error:
                assert error.sqlstate == "23505", error
            else:
                raise AssertionError("the composite bit index accepted a duplicate key")
            # These keys share several complete groups and differ immediately
            # after a group boundary, or at the end of a proper prefix.
            connection.query(
                f"INSERT INTO bit_index_probe VALUES "
                f"(3000,B'111',B'{wide_prefix}'),"
                f"(3000,B'111',B'{wide_prefix}0'),"
                f"(3000,B'111',B'{wide_prefix}1')"
            )
        range_query = (
            "SELECT bits FROM bit_index_probe WHERE id=1 AND bits >= '0' "
            "AND bits < '1' ORDER BY bits DESC"
        )
        equality_query = "SELECT bits FROM bit_index_probe WHERE mask=B'000'"
        if check_plans:
            connection.query(
                "INSERT INTO bit_index_probe "
                "SELECT i,B'111',B'0' FROM generate_series(3,2000) AS g(i)"
            )
            connection.query("ANALYZE bit_index_probe")
            for query, index in ((range_query, "bit_index_probe_bits"),
                                 (equality_query, "bit_index_probe_mask")):
                plan = connection.query("EXPLAIN " + query)
                assert any(f"Index Scan using {index}" in row[0] for row in plan), plan
        assert connection.query(range_query) == [["01"], ["001"], ["00"], ["0"]]
        assert connection.query(equality_query) == [[""]]
        assert connection.query(
            "SELECT c.opcname, f.opfname, a.amname, t.typname, c.opcdefault, "
            "pg_catalog.pg_opclass_is_visible(c.oid), pg_catalog.pg_opfamily_is_visible(f.oid) "
            "FROM pg_catalog.pg_opclass c JOIN pg_catalog.pg_opfamily f ON f.oid=c.opcfamily "
            "JOIN pg_catalog.pg_am a ON a.oid=c.opcmethod "
            "JOIN pg_catalog.pg_type t ON t.oid=c.opcintype "
            "WHERE a.amname='btree' AND (c.opcname='bit_ops' OR c.opcname='varbit_ops') "
            "ORDER BY c.opcname"
        ) == [["bit_ops", "bit_ops", "btree", "bit", "t", "t", "t"],
              ["varbit_ops", "varbit_ops", "btree", "varbit", "t", "t", "t"]]
        assert connection.query(
            "SELECT pg_opclass_is_visible(0::oid), pg_opfamily_is_visible(0::oid)"
        ) == [[None, None]]
        assert connection.query(
            "SELECT cl.relname, i.indclass FROM pg_catalog.pg_index i "
            "JOIN pg_catalog.pg_class cl ON cl.oid=i.indexrelid "
            "WHERE cl.relname IN ('bit_index_probe_mask','bit_index_probe_bits') "
            "ORDER BY cl.relname"
        ) == [["bit_index_probe_bits", "1978 10043"], ["bit_index_probe_mask", "10002"]]
        if not recovered:
            connection.query("BEGIN")
            connection.query("CREATE INDEX bit_index_pending ON bit_index_probe (length(mask))")
            pending = (
                "SELECT i.indclass FROM pg_catalog.pg_index i "
                "JOIN pg_catalog.pg_class cl ON cl.oid=i.indexrelid "
                "WHERE cl.relname='bit_index_pending'"
            )
            assert connection.query(pending) == [["1978"]]
            with contextlib.closing(Connection(port)) as observer:
                assert observer.query(pending) == []
            connection.query("ROLLBACK")
            assert connection.query(pending) == []
            connection.query("CREATE TABLE bit_index_toast_probe (payload text)")
            assert connection.query(
                "SELECT i.indclass FROM pg_catalog.pg_index i "
                "JOIN pg_catalog.pg_class cl ON i.indrelid=cl.reltoastrelid "
                "WHERE cl.relname='bit_index_toast_probe'"
            ) == [["1981 1978"]]
            connection.query("DROP TABLE bit_index_toast_probe")
        assert connection.query(
            "SELECT bits FROM bit_index_probe WHERE id=3000 ORDER BY bits"
        ) == [[wide_prefix], [wide_prefix + "0"], [wide_prefix + "1"]]
        if recovered:
            connection.query("DROP TABLE bit_index_probe")


def verify_pg_typeof(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT pg_typeof('x'), pg_typeof(NULL), pg_typeof(NULL::varchar(7)), "
            "pg_typeof(ARRAY[1::bigint]), pg_typeof(ROW(1, 'x')), "
            "pg_typeof(pg_typeof(1)), pg_typeof(NULL)::oid"
        ) == [["unknown", "unknown", "character varying", "bigint[]", "record", "regtype", "705"]]
        assert connection.query(
            "SELECT proargtypes,prorettype,provolatile,proisstrict,prosrc "
            "FROM pg_catalog.pg_proc WHERE oid=1619"
        ) == [["2276", "2206", "s", "f", "pg_typeof"]]
        assert connection.query(
            """SELECT 'pg_catalog.pg_typeof("any")'::regprocedure::oid,
                      pg_get_function_identity_arguments(1619)"""
        ) == [["1619", '"any"']]
        try:
            connection.query("SELECT pg_typeof(1/0)")
        except WireError as error:
            assert error.sqlstate == "22012", error
        else:
            raise AssertionError("expected pg_typeof to evaluate its argument")
        connection.query("CREATE FUNCTION typeof_int(x bigint) RETURNS pg_catalog.regtype "
                         "LANGUAGE SQL AS $$ SELECT pg_catalog.pg_typeof(x) $$")
        try:
            assert connection.query("SELECT typeof_int(NULL), typeof_int(NULL)::oid") == [["bigint", "20"]]
        finally:
            connection.query("DROP FUNCTION typeof_int(bigint)")
    with contextlib.closing(RawConnection(port)) as connection:
        assert cycle(connection, [parse("SELECT pg_typeof($1)")]) == [(b"E", "42P18")]
        result = cycle(
            connection, [parse("SELECT pg_catalog.pg_typeof($1)", oids=(23,)),
                         frame(b"D", b"S\0"), bind((struct.pack("!i", 42),), (1,)),
                         frame(b"E", bytes(5))], parameter_description=True,
        )
        assert result[0] == (b"t", struct.pack("!HI", 1, 23)), result
        assert result[-1] == (b"D", struct.pack("!Hi", 1, 7) + b"integer"), result


def verify_at_timezone(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("SET TIME ZONE 'UTC'")
        assert connection.query(
            "SELECT TIMESTAMP '2024-03-10 02:30' AT TIME ZONE 'America/New_York', "
            "TIMESTAMP '2024-11-03 01:30' AT TIME ZONE 'America/New_York', "
            "TIMESTAMPTZ '2024-07-01 00:00+00' AT TIME ZONE 'America/New_York'"
        ) == [["2024-03-10 07:30:00+00", "2024-11-03 06:30:00+00", "2024-06-30 20:00:00"]]
        assert connection.query(
            "SELECT TIMESTAMP '2000-01-01' AT TIME ZONE '+05:30', "
            "TIMESTAMP '2000-01-01' AT TIME ZONE INTERVAL '5:30:00.9', "
            "TIMESTAMPTZ '2000-01-01 00:00+00' AT TIME ZONE INTERVAL '5:30:00.9', "
            "'23:45:00-02'::timetz AT TIME ZONE INTERVAL '5:30', "
            "TIMESTAMP '2000-01-01' AT TIME ZONE 'EST5EDT,M3.2.0,M11.1.0' "
            "AT TIME ZONE 'UTC' + INTERVAL '1 day', "
            "TIMESTAMP '2000-01-01' AT TIME ZONE 'STD5DST4;M3.2.0,M11.1.0'"
        ) == [["2000-01-01 05:30:00+00", "1999-12-31 18:30:00+00",
               "2000-01-01 05:30:00", "07:15:00+05:30", "2000-01-02 05:00:00",
               "2000-01-01 05:00:00+00"]]
        assert connection.query(
            "SELECT TIMESTAMP 'infinity' AT TIME ZONE 'invalid/timezone', "
            "NULL::timestamptz AT LOCAL, DATE '2000-01-01' AT TIME ZONE 'UTC'"
        ) == [["infinity", None, "2000-01-01 00:00:00"]]
        connection.query("SET TIME ZONE 'Asia/Kathmandu'")
        assert connection.query(
            "SELECT TIMESTAMP '2000-01-01' AT LOCAL, "
            "TIMESTAMPTZ '2000-01-01 00:00+00' AT LOCAL, "
            "'20:00:00+00'::timetz AT LOCAL, "
            "'20:00:00+00'::timetz AT TIME ZONE 'Asia/Kathmandu', "
            "pg_catalog.timezone('EST', TIMESTAMPTZ '2024-07-01 00:00+00')"
        ) == [["2000-01-01 00:00:00+05:45", "2000-01-01 05:45:00",
               "01:45:00+05:45", "01:45:00+05:45", "2024-06-30 19:00:00"]]
        connection.query("SET search_path=public,pg_catalog")
        connection.query("BEGIN")
        try:
            connection.query(
                """CREATE FUNCTION public.timezone(text, timestamptz) RETURNS text
                   LANGUAGE SQL AS $$ SELECT 'shadow'::text $$"""
            )
            assert connection.query(
                "SELECT timezone('UTC', TIMESTAMPTZ '2000-01-01 00:00+00'), "
                "TIMESTAMPTZ '2000-01-01 00:00+00' AT TIME ZONE 'UTC'"
            ) == [["shadow", "2000-01-01 00:00:00"]]
        finally:
            connection.query("ROLLBACK")
        for zone in ("'unknown/timezone'", "'STD5DST;M3.2.0,M11.1.0'",
                     "INTERVAL '1 day'", "INTERVAL 'infinity'"):
            try:
                connection.query(f"SELECT TIMESTAMP '2000-01-01' AT TIME ZONE {zone}")
            except WireError as error:
                assert error.sqlstate == "22023", error
            else:
                raise AssertionError(f"expected time zone conversion to reject {zone}")
        assert connection.query(
            "SELECT oid,provolatile,prosrc FROM pg_catalog.pg_proc "
            "WHERE oid IN (1026,1159,2037,2038,2069,2070,6334,6335,6336) ORDER BY oid"
        ) == [["1026", "i", "timestamptz_izone"], ["1159", "i", "timestamptz_zone"],
              ["2037", "s", "timetz_zone"], ["2038", "i", "timetz_izone"],
              ["2069", "i", "timestamp_zone"], ["2070", "i", "timestamp_izone"],
              ["6334", "s", "timestamptz_at_local"], ["6335", "s", "timestamp_at_local"],
              ["6336", "s", "timetz_at_local"]]
    with contextlib.closing(RawConnection(port)) as connection:
        result = cycle(
            connection, [parse("SELECT TIMESTAMPTZ '2000-01-01 00:00+00' AT TIME ZONE $1"),
                         frame(b"D", b"S\0"), bind((b"UTC",)), frame(b"E", bytes(5))],
            parameter_description=True,
        )
        expected = b"2000-01-01 00:00:00"
        assert result[0] == (b"t", struct.pack("!HI", 1, 25)), result
        assert result[-1] == (b"D", struct.pack("!Hi", 1, len(expected)) + expected), result


def verify_system_user(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            'SELECT SYSTEM_USER, pg_catalog.system_user(), "system_user"()'
        ) == [[None, None, None]]
        assert connection.query(
            "SELECT proname,proargtypes,prorettype,provolatile,proisstrict,prosrc "
            "FROM pg_catalog.pg_proc WHERE oid=6311"
        ) == [["system_user", "", "25", "s", "t", "system_user"]]
        try:
            connection.query("SELECT SYSTEM_USER()")
        except WireError as error:
            assert error.sqlstate == "42601", error
        else:
            raise AssertionError("expected the SYSTEM_USER keyword to reject parentheses")
        connection.query("SET search_path=public,pg_catalog")
        connection.query("BEGIN")
        try:
            connection.query(
                """CREATE FUNCTION public."system_user"() RETURNS text
                   LANGUAGE SQL AS $$ SELECT 'shadow'::text $$"""
            )
            assert connection.query('SELECT SYSTEM_USER, "system_user"()') == [[None, "shadow"]]
        finally:
            connection.query("ROLLBACK")


def verify_timestamp_extract(port):
    with contextlib.closing(Connection(port)) as connection:
        value = "TIMESTAMP '2000-01-01 12:34:56.123456'"
        fields = ("isoyear", "week", "isodow", "hour", "minute", "second",
                  "milliseconds", "microseconds")
        assert connection.query(
            "SELECT " + ", ".join(f"extract({field} FROM {value})" for field in fields)
        ) == [["1999", "52", "6", "12", "34", "56.123456", "56123.456", "56123456"]]
        assert connection.query(
            "SELECT extract(julian FROM TIMESTAMP '2000-01-01 12:00'), "
            "extract(epoch FROM TIMESTAMP '1969-12-31 23:59:59.999999'), "
            "extract(year FROM TIMESTAMP '0001-01-01 BC'), "
            "extract(timezone FROM TIMESTAMP 'infinity'), "
            "extract(julian FROM TIMESTAMPTZ '-infinity'), "
            "extract(day FROM NULL::timestamptz)"
        ) == [["2451545.50000000000000000000", "-0.000001", "-1", None, "-Infinity", None]]
        connection.query("SET TIME ZONE 'America/New_York'")
        assert connection.query(
            "SELECT extract(day FROM TIMESTAMPTZ '2000-01-01 02:00+00'), "
            "extract(julian FROM TIMESTAMPTZ '2000-01-01 17:00+00'), "
            "extract(epoch FROM TIMESTAMPTZ '1970-01-01 00:00+00')"
        ) == [["31", "2451545.50000000000000000000", "0.000000"]]
        for time, hour, offset in (("06:59:59.999999", "1", "-18000"), ("07:00", "3", "-14400")):
            value = f"TIMESTAMPTZ '2024-03-10 {time}+00'"
            assert connection.query(
                f"SELECT extract(hour FROM {value}), extract(timezone FROM {value})"
            ) == [[hour, offset]]
        connection.query("SET TIME ZONE 'America/St_Johns'")
        assert connection.query(
            "SELECT extract(timezone_hour FROM TIMESTAMPTZ '2000-01-01 00:00+00'), "
            "extract(timezone_minute FROM TIMESTAMPTZ '2000-01-01 00:00+00')"
        ) == [["-3", "-30"]]
        assert connection.query(
            "SELECT oid,proargtypes,provolatile,prosrc FROM pg_catalog.pg_proc "
            "WHERE oid IN (6202,6203) ORDER BY oid"
        ) == [["6202", "25 1114", "i", "extract_timestamp"],
              ["6203", "25 1184", "s", "extract_timestamptz"]]
        for field, state in (("timezone", "0A000"), ("unrecognized", "22023")):
            try:
                connection.query(f"SELECT extract({field} FROM TIMESTAMP '2000-01-01')")
            except WireError as error:
                assert error.sqlstate == state, error
            else:
                raise AssertionError(f"expected timestamp EXTRACT to reject {field}")
    for type_name, oid in (("timestamp", 1114), ("timestamptz", 1184)):
        with contextlib.closing(RawConnection(port)) as connection:
            result = cycle(
                connection, [parse(f"SELECT extract(epoch FROM $1::{type_name})"),
                             frame(b"D", b"S\0"),
                             bind((struct.pack("!q", 9223371331199999999),), (1,)),
                             frame(b"E", bytes(5))],
                parameter_description=True,
            )
            # The C numeric division fallback rounds before setting the six-place scale.
            expected = b"9224318016000.000000"
            assert result[0] == (b"t", struct.pack("!HI", 1, oid)), result
            assert result[-1] == (b"D", struct.pack("!Hi", 1, len(expected)) + expected), result


def verify_interval_extract(port):
    with contextlib.closing(Connection(port)) as connection:
        value = "'-13 months -8 days -25:02:03.456789'::interval"
        fields = ("year", "month", "quarter", "week", "day", "hour", "minute",
                  "second", "milliseconds", "microseconds")
        assert connection.query(
            "SELECT " + ", ".join(f"extract({field} FROM {value})" for field in fields)
        ) == [["-1", "-1", "-1", "-1", "-8", "-25", "-2", "-3.456789", "-3456.789", "-3456789"]]
        assert connection.query(
            "SELECT extract(epoch FROM INTERVAL '1 year 1 month 1 day 1 second'), "
            "extract(epoch FROM INTERVAL '-1 year -1 month -1 day -1 second'), "
            "extract(quarter FROM INTERVAL '-12 months'), "
            "extract(quarter FROM INTERVAL '-2147483648 months'), "
            "extract(week FROM INTERVAL 'infinity'), "
            "extract(hour FROM INTERVAL '-infinity'), extract(epoch FROM INTERVAL 'infinity'), "
            "extract(second FROM NULL::interval)"
        ) == [["34236001.000000", "-34236001.000000", "-1", "1", None,
               "-Infinity", "Infinity", None]]
        assert connection.query(
            "SELECT proargtypes,prorettype,prosrc FROM pg_catalog.pg_proc WHERE oid=6204"
        ) == [["25 1186", "1700", "extract_interval"]]
        for field, state in (("dow", "0A000"), ("unrecognized", "22023")):
            try:
                connection.query(f"SELECT extract({field} FROM INTERVAL 'infinity')")
            except WireError as error:
                assert error.sqlstate == state, error
            else:
                raise AssertionError(f"expected interval EXTRACT to reject {field}")
    with contextlib.closing(RawConnection(port)) as connection:
        result = cycle(
            connection, [parse("SELECT extract(epoch FROM $1::interval)"), frame(b"D", b"S\0"),
                         bind((struct.pack("!qii", 1, 2147483647, 0),), (1,)), frame(b"E", bytes(5))],
            parameter_description=True,
        )
        expected = b"185542587100800.000001"
        assert result[0] == (b"t", struct.pack("!HI", 1, 1186)), result
        assert result[-1] == (b"D", struct.pack("!Hi", 1, len(expected)) + expected), result


def verify_date_extract(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT extract(day FROM DATE '2024-02-29'), extract(doy FROM DATE '2024-02-29'), "
            "extract(quarter FROM DATE '2024-12-01'), extract(week FROM DATE '2021-01-01'), "
            "extract(isoyear FROM DATE '2021-01-01'), extract(isodow FROM DATE '2021-01-03'), "
            "extract(dow FROM DATE '2021-01-03'), extract(julian FROM DATE '2000-01-01'), "
            "extract(epoch FROM DATE '1969-12-31'), extract(year FROM DATE '0001-01-01 BC'), "
            "extract(century FROM DATE '0101-01-01 BC'), extract(decade FROM DATE '0010-01-01 BC'), "
            "extract(millennium FROM DATE '2001-01-01'), extract(month FROM DATE 'infinity'), "
            "extract(year FROM DATE '-infinity'), extract(epoch FROM DATE 'infinity'), "
            "extract(day FROM NULL::date)"
        ) == [["29", "60", "4", "53", "2020", "7", "0", "2451545", "-86400", "-1",
               "-2", "-1", "3", None, "-Infinity", "Infinity", None]]
        assert connection.query(
            "SELECT proargtypes,prorettype,prosrc FROM pg_catalog.pg_proc WHERE oid=6199"
        ) == [["25 1082", "1700", "extract_date"]]
        for field, state in (("hour", "0A000"), ("unrecognized", "22023")):
            try:
                connection.query(f"SELECT extract({field} FROM DATE 'infinity')")
            except WireError as error:
                assert error.sqlstate == state, error
            else:
                raise AssertionError(f"expected date EXTRACT to reject {field}")
    with contextlib.closing(RawConnection(port)) as connection:
        result = cycle(
            connection, [parse("SELECT extract(julian FROM $1::date)"), frame(b"D", b"S\0"),
                         bind((struct.pack("!i", 0),), (1,)), frame(b"E", bytes(5))],
            parameter_description=True,
        )
        assert result[0] == (b"t", struct.pack("!HI", 1, 1082)), result
        assert result[-1] == (b"D", struct.pack("!Hi", 1, 7) + b"2451545"), result


def verify_clock_extract(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT extract(hour FROM '24:00'::time), "
            "extract(minute FROM '12:34:56.123456'::time), "
            "extract(second FROM '12:34:56.123456'::time), "
            "extract(milliseconds FROM '12:34:56.123456'::time), "
            "extract('US' FROM '12:34:56.123456'::time), "
            "extract(epoch FROM '12:34:56.123456'::time), "
            "extract(epoch FROM '00:00+05:30'::timetz), "
            "extract(timezone FROM '12:00-05:30:45'::timetz), "
            "extract(timezone_hour FROM '12:00-05:30:45'::timetz), "
            "extract(timezone_minute FROM '12:00-05:30:45'::timetz), "
            "extract(second FROM NULL::time)"
        ) == [["24", "34", "56.123456", "56123.456", "56123456", "45296.123456",
               "-19800.000000", "-19845", "-5", "-30", None]]
        assert connection.query(
            "SELECT extract(mm FROM '12:34:56.123456'::time), "
            "extract(msecond FROM '12:34:56.123456'::time), "
            "extract(usecond FROM '12:34:56.123456'::time)"
        ) == [["34", "56123.456", "56123456"]]
        assert connection.query(
            "SELECT oid,proargtypes,prorettype,prosrc FROM pg_catalog.pg_proc "
            "WHERE oid IN (6200,6201) ORDER BY oid"
        ) == [["6200", "25 1083", "1700", "extract_time"],
              ["6201", "25 1266", "1700", "extract_timetz"]]
        for field, state in (("day", "0A000"), ("timezone", "0A000"), ("jd", "0A000"),
                             ("microsec", "22023"), ("unrecognized", "22023")):
            try:
                connection.query(f"SELECT extract({field} FROM '12:00'::time)")
            except WireError as error:
                assert error.sqlstate == state, error
            else:
                raise AssertionError(f"expected EXTRACT to reject {field}")
        connection.query("SET search_path TO public, pg_catalog")
        connection.query("BEGIN")
        connection.query(
            """CREATE FUNCTION public."extract"(text,time) RETURNS numeric LANGUAGE SQL AS 'SELECT 99::numeric'"""
        )
        assert connection.query(
            """SELECT extract(hour FROM '12:34'::time), "extract"('hour','12:34'::time)"""
        ) == [["12", "99"]]
        connection.query("ROLLBACK")
    with contextlib.closing(RawConnection(port)) as connection:
        result = cycle(
            connection, [parse("SELECT extract(second FROM $1::time)"), frame(b"D", b"S\0"),
                         bind((struct.pack("!q", 2123456),), (1,)), frame(b"E", bytes(5))],
            parameter_description=True,
        )
        assert result[0] == (b"t", struct.pack("!HI", 1, 1083)), result
        assert result[-1] == (b"D", struct.pack("!Hi", 1, 8) + b"2.123456"), result


def verify_unicode_normalization(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT normalize('é'), normalize('é', nfd), normalize('ﬁ', NFKC), "
            "normalize('ﬁ', NFKD), 'é' IS NORMALIZED, 'é' IS NFD NORMALIZED, "
            "'é' IS NOT NORMALIZED, NULL::text IS NOT NORMALIZED, "
            "pg_catalog.normalize('é','nfd'), is_normalized('é')"
        ) == [["é", "é", "fi", "fi", "t", "t", "t", None, "é", "t"]]
        assert connection.query(
            "SELECT oid,proargtypes,prorettype,pronargdefaults,prosrc "
            "FROM pg_catalog.pg_proc WHERE oid IN (4350,4351) ORDER BY oid"
        ) == [["4350", "25 25", "25", "1", "unicode_normalize_func"],
              ["4351", "25 25", "16", "1", "unicode_is_normalized"]]
        assert connection.query(
            "SELECT pg_get_function_arguments(4350::oid), pg_get_function_arguments(4351::oid)"
        ) == [["text, text DEFAULT 'NFC'::text", "text, text DEFAULT 'NFC'::text"]]
        for expression, state in (
            ("pg_catalog.normalize('x','bad')", "22023"),
            ("normalize('x','NFC')", "42601"),
        ):
            try:
                connection.query("SELECT " + expression)
            except WireError as error:
                assert error.sqlstate == state, error
            else:
                raise AssertionError(f"expected rejection for {expression}")
        connection.query("SET search_path TO public, pg_catalog")
        connection.query("BEGIN")
        connection.query(
            """CREATE FUNCTION public."normalize"(text) RETURNS text LANGUAGE SQL AS 'SELECT ''shadow''::text'"""
        )
        assert connection.query(
            """SELECT normalize('é'), "normalize"('é')"""
        ) == [["é", "shadow"]]
        connection.query("ROLLBACK")
    with contextlib.closing(RawConnection(port)) as connection:
        result = cycle(
            connection, [parse("SELECT normalize($1,NFD)"), frame(b"D", b"S\0"),
                         bind(("é".encode(),), (), (1,)), frame(b"E", bytes(5))],
            parameter_description=True,
        )
        assert result[0] == (b"t", struct.pack("!HI", 1, 25)), result
        decomposed = "é".encode()
        assert result[-1] == (b"D", struct.pack("!Hi", 1, len(decomposed)) + decomposed), result


def verify_sql_format(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT format('100%%'), format('%I.%I', 'select'::name, 'a\"b'::name), "
            "format('%L %L %s', 'O''Brien', NULL, true), "
            "format('%2$-*1$s|%s', 5, 'é', 123), "
            "format('%*s|%*s', -4, 'a', NULL, 'b'), "
            "format('%s:%I', VARIADIC ARRAY['a','select']), "
            "format('empty', VARIADIC NULL::text[]), format(NULL, 1)"
        ) == [["100%", '"select"."a""b"', "'O''Brien' NULL t", "é    |123",
               "a   |b", 'a:"select"', "empty", None]]
        assert connection.query("SELECT format('%L', 'a' || chr(92) || 'b')") == [[r"E'a\\b'"]]
        assert connection.query(
            "SELECT oid, proargtypes, provariadic, prosrc FROM pg_catalog.pg_proc "
            "WHERE proname='format' ORDER BY oid"
        ) == [["3539", "25 2276", "2276", "text_format"], ["3540", "25", "0", "text_format_nv"]]
        for expression, state in (
            ("format('%I', NULL)", "22004"),
            ("format('%')", "22023"),
            ("format('%0$s', 'a')", "22023"),
            ("format('%q', 'a')", "22023"),
            ("format('%١s', 'a')", "22023"),
            ("format('%*2s', 2, 'a')", "22023"),
            ("format('%2$s', 'a')", "22023"),
            ("format('%2147483648s', 'a')", "22003"),
            ("format('%*s', '-2147483648'::int4, 'a')", "22003"),
        ):
            try:
                connection.query("SELECT " + expression)
            except WireError as error:
                assert error.sqlstate == state, (expression, error)
            else:
                raise AssertionError(f"expected format() to reject {expression}")
        for specifier, message in (
            ("%x", 'unrecognized format() type specifier "x"'),
            ("%1$", "unterminated format() type specifier"),
            ("%1$1", "unterminated format() type specifier"),
        ):
            try:
                connection.query(f"SELECT format('{specifier}', 1)")
            except WireError as error:
                assert error.sqlstate == "22023", error
                assert error.fields.get("M") == message, error.fields
                assert error.fields.get("H") == 'For a single "%" use "%%".', error.fields
            else:
                raise AssertionError(f"expected format() to reject {specifier}")
    with contextlib.closing(RawConnection(port)) as connection:
        execute = frame(b"E", bytes(5))
        describe = frame(b"D", b"S\0")
        result = cycle(
            connection,
            [parse("SELECT format($1, $2)", (0, 23)), describe,
             bind((b"[%s]", struct.pack("!i", 17)), (0, 1), (1,)), execute],
            parameter_description=True,
        )
        assert result[0] == (b"t", struct.pack("!HII", 2, 25, 23)), result
        assert result[-1] == (b"D", struct.pack("!Hi", 1, 4) + b"[17]"), result
        assert cycle(connection, [parse("SELECT format('%s', $1)")]) == [(b"E", "42P18")]


def verify_bit_btree_procedures(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT oid, proname, proargtypes, prorettype, proleakproof "
            "FROM pg_catalog.pg_proc WHERE oid IN (1596,1672,5051) ORDER BY oid"
        ) == [["1596", "bitcmp", "1560 1560", "23", "t"],
              ["1672", "varbitcmp", "1562 1562", "23", "t"],
              ["5051", "btequalimage", "26", "16", "f"]]
        assert connection.query(
            "SELECT bitcmp(B'001', B'010') < 0, bitcmp(B'110', B'100') > 0, "
            "bitcmp(B'101', B'101'), varbitcmp(B'0000000'::varbit, B'00000000'::varbit), "
            "varbitcmp(B''::varbit, B'1'::varbit) < 0, "
            "bitcmp(NULL::bit, B'1'), btequalimage(1560::oid), btequalimage(NULL::oid)"
        ) == [["t", "t", "0", "-1", "t", None, "t", None]]
        assert connection.query(
            "SELECT oid,amprocfamily,amproclefttype,amprocrighttype,amprocnum,amproc,amproc::oid "
            "FROM pg_catalog.pg_amproc WHERE amprocfamily IN (423,2002) ORDER BY oid"
        ) == [["10001", "423", "1560", "1560", "1", "bitcmp", "1596"],
              ["10002", "423", "1560", "1560", "4", "btequalimage", "5051"],
              ["10102", "2002", "1562", "1562", "1", "varbitcmp", "1672"],
              ["10103", "2002", "1562", "1562", "4", "btequalimage", "5051"]]
        assert connection.query(
            "SELECT 'pg_catalog.bitcmp'::regproc, '-'::regproc, '123456789'::regproc, "
            "3539::oid::regproc"
        ) == [["bitcmp", "-", "123456789", "pg_catalog.format"]]
        assert connection.query(
            "SELECT 'pg_catalog.bitcmp(bit(3),bit)'::regprocedure, "
            "'varbitcmp(bit varying,varbit)'::regprocedure, "
            "3539::oid::regprocedure, 'format(text)'::regprocedure::oid, "
            "'format(text,\"any\")'::regprocedure::oid, "
            "'btequalimage'::regproc::regprocedure, '-'::regprocedure, "
            "'123456789'::regprocedure"
        ) == [["bitcmp(bit,bit)", "varbitcmp(bit varying,bit varying)",
              'format(text,"any")', "3540", "3539", "btequalimage(oid)", "-", "123456789"]]
        for name, state in (("format", "42725"), ("absent_regproc_probe", "42883")):
            try:
                connection.query(f"SELECT '{name}'::regproc")
            except WireError as error:
                assert error.sqlstate == state, error
            else:
                raise AssertionError(f"expected regproc to reject {name}")
        for signature, state in (("bitcmp", "22P02"), ("bitcmp(integer,integer)", "42883")):
            try:
                connection.query(f"SELECT '{signature}'::regprocedure")
            except WireError as error:
                assert error.sqlstate == state, error
            else:
                raise AssertionError(f"expected regprocedure to reject {signature}")
        connection.query("SET search_path TO public, pg_catalog")
        connection.query("BEGIN")
        connection.query("CREATE FUNCTION public.bitcmp(bit,bit) RETURNS int "
                         "LANGUAGE SQL AS 'SELECT 0'")
        connection.query('CREATE FUNCTION public."p13.sig"() RETURNS int LANGUAGE SQL AS \'SELECT 0\'')
        assert connection.query(
            "SELECT 'bitcmp'::regproc::oid <> 1596::oid, "
            "'pg_catalog.bitcmp'::regproc::oid = 1596::oid, 1596::oid::regproc, "
            "1596::oid::regprocedure, 'bitcmp(bit,bit)'::regprocedure::oid <> 1596::oid"
        ) == [["t", "t", "pg_catalog.bitcmp", "pg_catalog.bitcmp(bit,bit)", "t"]]
        assert connection.query(
            """SELECT 'public."p13.sig"()'::regprocedure"""
        ) == [['"p13.sig"()']]
        connection.query("ROLLBACK")
    with contextlib.closing(RawConnection(port)) as connection:
        for type_name, text, oid in (("regproc", b"bitcmp", 24),
                                     ("regprocedure", b"bitcmp(bit,bit)", 2202)):
            for value, input_format in ((text, 0), (struct.pack("!I", 1596), 1)):
                result = cycle(
                    connection, [parse(f"SELECT $1::{type_name}"), frame(b"D", b"S\0"),
                                 bind((value,), (input_format,), (1,)), frame(b"E", bytes(5))],
                    parameter_description=True,
                )
                assert result[0] == (b"t", struct.pack("!HI", 1, oid)), result
                assert result[-1] == (b"D", struct.pack("!HiI", 1, 4, 1596)), result


def verify_bit_btree_operators(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT a.amopstrategy, o.oprname, a.amopopr::regoperator, p.proname, "
            "p.proleakproof, a.amoppurpose, a.amopmethod "
            "FROM pg_catalog.pg_amop a JOIN pg_catalog.pg_operator o ON o.oid=a.amopopr "
            "JOIN pg_catalog.pg_proc p ON p.oid=o.oprcode "
            "WHERE a.amopfamily=423 OR a.amopfamily=2002 "
            "ORDER BY a.amopfamily,a.amopstrategy"
        ) == [
            [str(strategy), operator, f"{operator}({display},{display})",
             prefix + suffix, "t", "s", "403"]
            for display, prefix in (("bit", "bit"), ("bit varying", "varbit"))
            for strategy, (operator, suffix) in enumerate(
                (("<", "lt"), ("<=", "le"), ("=", "eq"), (">=", "ge"), (">", "gt")), 1
            )
        ]
        assert connection.query(
            "SELECT 'pg_catalog.>=(bit varying,varbit)'::regoperator::oid, "
            "0::oid::regoperator, 123456789::oid::regoperator, "
            "biteq(B'01',B'01'), bitne(B'01',B'1'), "
            "varbitge(B'001'::varbit,B'001'::varbit), "
            "varbitlt(B'00'::varbit,B'000'::varbit), bitgt(NULL::bit,B'1')"
        ) == [["1809", "0", "123456789", "t", "t", "t", "t", None]]
        assert connection.query(
            "SELECT oprcom,oprnegate,oprrest,oprjoin,oprrest::regprocedure,oprjoin::regprocedure "
            "FROM pg_catalog.pg_operator WHERE oid=1784"
        ) == [["1784", "1785", "eqsel", "eqjoinsel",
              "eqsel(internal,oid,internal,integer)",
              "eqjoinsel(internal,oid,internal,smallint,internal)"]]
        assert connection.query(
            "SELECT p.oid,p.proargtypes,p.prorettype,p.proisstrict,p.provolatile, "
            "pg_function_is_visible(p.oid), obj_description(p.oid,'pg_proc') "
            "FROM pg_catalog.pg_proc p WHERE p.oid='eqsel'::regproc::oid "
            "AND p.oid='eqsel(internal,oid,internal,integer)'::regprocedure::oid"
        ) == [["101", "2281 26 2281 23", "701", "t", "s", "t",
              "restriction selectivity of = and related operators"]]
        assert connection.query(
            "SELECT typname,typlen,oid::regtype,'internal'::regtype::oid, "
            "obj_description(oid,'pg_type') FROM pg_catalog.pg_type WHERE oid=2281"
        ) == [["internal", "8", "internal", "2281", "pseudo-type representing an internal data structure"]]
    with contextlib.closing(RawConnection(port)) as connection:
        for value, input_format in ((b"=(bit,bit)", 0), (struct.pack("!I", 1784), 1)):
            result = cycle(
                connection, [parse("SELECT $1::regoperator"), frame(b"D", b"S\0"),
                             bind((value,), (input_format,), (1,)), frame(b"E", bytes(5))],
                parameter_description=True,
            )
            assert result[0] == (b"t", struct.pack("!HI", 1, 2204)), result
            assert result[-1] == (b"D", struct.pack("!HiI", 1, 4, 1784)), result


def verify_bit_inspection_routines(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT oid, proname, proargtypes, prolang, procost, prosrc, "
            "obj_description(oid, 'pg_proc') FROM pg_proc "
            "WHERE oid IN (1681, 1682, 1810, 1811, 1812, 6162, 6163) ORDER BY oid"
        ) == [
            ["1681", "length", "1560", "12", "1", "bitlength", "bitstring length"],
            ["1682", "octet_length", "1560", "12", "1", "bitoctetlength", "octet length"],
            ["1810", "bit_length", "17", "14", "1", "", "length in bits"],
            ["1811", "bit_length", "25", "14", "1", "", "length in bits"],
            ["1812", "bit_length", "1560", "14", "1", "", "length in bits"],
            ["6162", "bit_count", "1560", "12", "1", "bit_bit_count", "number of set bits"],
            ["6163", "bit_count", "17", "12", "1", "bytea_bit_count", "number of set bits"],
        ]
        assert connection.query(
            "SELECT bit_length(B'11001'), bit_length('é'::text), "
            "bit_length('\\x0001'::bytea), bit_length(NULL::varbit), octet_length(B'')"
        ) == [["5", "16", "16", None, "0"]]
        description = cycle(connection, [parse("SELECT bit_length($1)"), frame(b"D", b"S\0")],
                            parameter_description=True)
        assert description[0] == (b"t", struct.pack("!HI", 1, 25)), description
        assert connection.query("SELECT bit_count('10101'::varbit), bit_count(B''), bit_count(NULL::varbit)") == [
            ["3", "0", None]
        ]
        assert cycle(connection, [parse("SELECT bit_count($1)")]) == [(b"E", "42725")]
        for oid, payload, result in (
            (1560, struct.pack("!IB", 5, 0xAF), 3),
            (1562, struct.pack("!IB", 9, 0xE7) + b"\x80", 7),
            (17, b"\x07\x80", 4),
        ):
            assert cycle(
                connection,
                [parse("SELECT bit_count($1)", (oid,)), bind((payload,), (1,), (1,)), frame(b"E", bytes(5))],
            ) == [(b"D", struct.pack("!Hiq", 1, 8, result))]


def verify_function_visibility(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query("SELECT pg_function_is_visible(1397), pg_function_is_visible(0)") == [
            ["t", None]
        ]
        assert connection.query(
            "SELECT oid, prosrc, prorettype, provolatile, proisstrict, proparallel, "
            "obj_description(oid, 'pg_proc'), pg_function_is_visible(oid), pg_backend_pid() > 0 "
            "FROM pg_catalog.pg_proc WHERE oid = 'pg_backend_pid()'::regprocedure"
        ) == [["2026", "pg_backend_pid", "23", "s", "t", "r",
               "statistics: current backend PID", "t", "t"]]
        connection.query("BEGIN")
        connection.query(
            "CREATE FUNCTION public.abs(integer) RETURNS integer LANGUAGE sql AS $$SELECT 42$$"
        )
        visible = (
            "SELECT pg_catalog.pg_function_is_visible(1397), pg_catalog.pg_function_is_visible(oid) "
            "FROM pg_catalog.pg_proc WHERE proname = 'abs' AND pronamespace = 2200"
        )
        assert connection.query(visible) == [["t", "f"]]
        connection.query("SET search_path TO public, pg_catalog")
        assert connection.query(visible) == [["f", "t"]]
        connection.query("SET search_path TO pg_catalog")
        assert connection.query(visible) == [["t", "f"]]
        connection.query("ROLLBACK")
        assert connection.query(visible) == []


def verify_integer_comparison_catalog(port):
    with contextlib.closing(Connection(port)) as connection:
        integer_oids = {2: 21, 4: 23, 8: 20}
        for left, right, equality_oid, operator_oid in (
            (2, 2, 63, 94), (2, 4, 158, 532), (2, 8, 1850, 1862),
            (4, 2, 159, 533), (4, 4, 65, 96), (4, 8, 852, 15),
            (8, 2, 1856, 1868), (8, 4, 474, 416), (8, 8, 467, 410),
        ):
            name = f"int{left}{right if left != right else ''}eq"
            assert connection.query(
                "SELECT o.oid, p.oid, p.proname, p.proisstrict, p.proleakproof, a.amopstrategy "
                "FROM pg_operator o JOIN pg_proc p ON p.oid = o.oprcode "
                "JOIN pg_amop a ON a.amopopr = o.oid AND a.amopfamily = 1976 "
                f"WHERE o.oprname = '=' AND o.oprleft = {integer_oids[left]} "
                f"AND o.oprright = {integer_oids[right]}"
            ) == [[str(operator_oid), str(equality_oid), name, "t", "t", "3"]]
            assert connection.query(
                f"SELECT pg_catalog.{name}(1::int{left}, 1::int{right}), "
                f"pg_catalog.{name}(1::int{left}, 2::int{right}), "
                f"pg_catalog.{name}(NULL::int{left}, 1::int{right}), "
                f"'=(int{left},int{right})'::regoperator::oid"
            ) == [["t", "f", None, str(operator_oid)]]


def verify_integer_btree_support(port):
    with contextlib.closing(Connection(port)) as connection:
        rows = connection.query(
            "SELECT p.proname, a.amprocnum FROM pg_amproc a JOIN pg_proc p ON p.oid = a.amproc "
            "WHERE a.amprocfamily = 1976 AND a.amprocnum IN (1, 4) ORDER BY a.oid"
        )
        assert rows == [
            ["btint2cmp", "1"], ["btequalimage", "4"], ["btint24cmp", "1"], ["btint28cmp", "1"],
            ["btint4cmp", "1"], ["btequalimage", "4"], ["btint48cmp", "1"], ["btint42cmp", "1"],
            ["btint8cmp", "1"], ["btequalimage", "4"], ["btint84cmp", "1"], ["btint82cmp", "1"],
        ]
        assert connection.query(
            "SELECT btint2cmp(32767::int2, '-32768'::int2), "
            "btint48cmp(2147483647, '-9223372036854775808'::int8), "
            "btint84cmp('-9223372036854775808'::int8, 2147483647), "
            "btint8cmp(NULL::int8, 0::int8)"
        ) == [["65535", "1", "-1", None]]
        assert connection.query(
            "SELECT count(*) FROM pg_amproc a JOIN pg_proc p ON p.oid = a.amproc "
            "WHERE a.amprocfamily = 1976"
        ) == [["25"]]
        assert connection.query(
            "SELECT in_range(0::int2, 0::int2, 1::int4, false, true), "
            "in_range(1, 1, 9223372036854775807::int8, false, false), "
            "in_range('-9223372036854775808'::int8, '-9223372036854775808'::int8, "
            "1::int8, true, true), in_range(NULL::int2, 0::int2, 1::int4, false, true)"
        ) == [["t", "f", "f", None]]


def verify_function_result_catalog(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query("SELECT pg_get_function_result(1397), pg_get_function_result(0)") == [
            ["integer", None]
        ]
        assert connection.query(
            "SELECT pg_get_function_identity_arguments(1397), "
            "pg_get_function_identity_arguments(1598), pg_get_function_identity_arguments(6339), "
            "pg_get_function_identity_arguments(0), pg_get_function_identity_arguments(2232), "
            "pg_get_function_arguments(6339), pg_get_function_arguments(2162), pg_get_function_arguments(0)"
        ) == [["integer", "", "min integer, max integer", None, "oid",
               "min integer, max integer", "oid", None]]
        connection.query("BEGIN")
        connection.query(
            "CREATE FUNCTION p12_result_scalar() RETURNS varchar LANGUAGE sql AS $$SELECT 'x'::varchar$$; "
            "CREATE FUNCTION p12_result_set() RETURNS SETOF integer LANGUAGE sql AS $$SELECT 7$$; "
            'CREATE FUNCTION p12_result_table(integer DEFAULT 7, "select" varchar DEFAULT NULL) '
            'RETURNS TABLE (plain integer, "select_out" text, "Mixed Case" bigint) '
            "LANGUAGE sql AS $$SELECT 7, 'x'::text, 9::bigint$$"
        )
        sql = (
            "SELECT proname, pg_get_function_result(oid), pg_get_function_identity_arguments(oid), "
            "pg_get_function_arguments(oid) "
            "FROM pg_catalog.pg_proc "
            "WHERE proname IN ('p12_result_scalar', 'p12_result_set', 'p12_result_table') ORDER BY proname"
        )
        assert connection.query(sql) == [
            ["p12_result_scalar", "character varying", "", ""], ["p12_result_set", "SETOF integer", "", ""],
            ["p12_result_table", 'TABLE(plain integer, select_out text, "Mixed Case" bigint)',
             'integer, "select" character varying',
             'integer DEFAULT 7, "select" character varying DEFAULT NULL::character varying'],
        ]
        connection.query("ROLLBACK")
        assert connection.query(sql) == []


def create_session_bound_routine_default(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("SET DateStyle TO 'ISO, MDY'")
        connection.query(
            "CREATE FUNCTION p12_session_bound(d date DEFAULT '01/02/2003'::date) "
            "RETURNS date LANGUAGE sql AS $$SELECT d$$"
        )


def verify_session_bound_routine_default(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("SET DateStyle TO 'ISO, DMY'")
        assert connection.query("SELECT p12_session_bound()") == [["2003-01-02"]]
        declaration, = connection.query(
            "SELECT pg_get_function_arguments(oid) FROM pg_catalog.pg_proc "
            "WHERE proname = 'p12_session_bound'"
        )
        assert "2003-01-02" in declaration[0], declaration


def create_durable_routine_expressions(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query(
            "CREATE FUNCTION p12_expr_default() RETURNS integer LANGUAGE plpgsql "
            "AS $$BEGIN RETURN 7; END$$"
        )
        connection.query(
            "CREATE FUNCTION p12_expr_check(x integer) RETURNS boolean LANGUAGE plpgsql IMMUTABLE "
            "AS $$BEGIN RETURN x > 0; END$$"
        )
        connection.query(
            "CREATE TABLE p12_expressions (x integer DEFAULT p12_expr_default(), "
            "CONSTRAINT p12_positive CHECK (p12_expr_check(x)))"
        )
        assert connection.query("INSERT INTO p12_expressions DEFAULT VALUES RETURNING x") == [["7"]]


def verify_recovered_routine_expressions(port, *, logical_bootstrap=False):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query("SELECT x FROM p12_expressions") == [["7"]]
        rejected = [
            ("DROP FUNCTION p12_expr_default()", "2BP01"),
            ("DROP FUNCTION p12_expr_check(integer)", "2BP01"),
            ("INSERT INTO p12_expressions VALUES (-1)", "23514"),
        ]
        bootstrap_sql = "SELECT pg_lisp_replication_bootstrap()"
        if logical_bootstrap:
            rejected.append((bootstrap_sql, "0A000"))
        for sql, sqlstate in rejected:
            try:
                connection.query(sql)
            except WireError as error:
                assert error.sqlstate == sqlstate, error
            else:
                raise AssertionError(f"expected stored routine dependency to reject {sql}")
        connection.query(
            "CREATE OR REPLACE FUNCTION p12_expr_default() RETURNS integer LANGUAGE plpgsql "
            "AS $$BEGIN RETURN 9; END$$"
        )
        assert connection.query("INSERT INTO p12_expressions DEFAULT VALUES RETURNING x") == [["9"]]

        drop = "DROP FUNCTION p12_expr_default(), p12_expr_check(integer) CASCADE"
        if logical_bootstrap:
            connection.query("ALTER TABLE p12_expressions ALTER COLUMN x DROP DEFAULT")
            try:
                connection.query(bootstrap_sql)
            except WireError as error:
                assert error.sqlstate == "0A000", error
            else:
                raise AssertionError("logical bootstrap accepted a routine-backed CHECK")
            connection.query("ALTER TABLE p12_expressions ALTER COLUMN x SET DEFAULT p12_expr_default()")
        connection.query("BEGIN")
        connection.query(drop)
        assert connection.query("INSERT INTO p12_expressions DEFAULT VALUES RETURNING x") == [[None]]
        connection.query("INSERT INTO p12_expressions VALUES (-1)")
        connection.query("ROLLBACK")
        assert connection.query("INSERT INTO p12_expressions DEFAULT VALUES RETURNING x") == [["9"]]

        connection.query(drop)
        assert connection.query("INSERT INTO p12_expressions DEFAULT VALUES RETURNING x") == [[None]]
        connection.query("INSERT INTO p12_expressions VALUES (-1)")
        assert connection.query("SELECT x FROM p12_expressions ORDER BY x") == [
            ["-1"], ["7"], ["9"], ["9"], [None]
        ]
        if logical_bootstrap:
            [[schema]] = connection.query(bootstrap_sql)
            assert "p12_expressions" in schema
            assert "p12_expr_default" not in schema and "p12_expr_check" not in schema
        connection.query("DROP TABLE p12_expressions")


def create_durable_plpgsql_routine(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query(
            "CREATE FUNCTION p12_durable_plpgsql(n integer) RETURNS integer LANGUAGE plpgsql STRICT "
            "AS $$DECLARE doubled integer := 0; BEGIN "
            "<<twice>> FOR i IN 1..2 LOOP doubled := doubled + n; "
            "EXIT twice WHEN i = 2; END LOOP twice; $1 := doubled; RETURN n; END$$"
        )


def verify_recovered_plpgsql_routine(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT p12_durable_plpgsql(3), p12_durable_plpgsql(NULL::integer)"
        ) == [["6", None]]
        connection.query("DROP FUNCTION p12_durable_plpgsql(integer)")


def verify_sql_routine_dml(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE TABLE p12_changes (id integer PRIMARY KEY, value integer)")
        connection.query(
            "CREATE FUNCTION p12_change(n integer) RETURNS integer LANGUAGE sql AS "
            "$$INSERT INTO p12_changes VALUES (n, 1); "
            "UPDATE p12_changes SET value = value + 1 WHERE id = n RETURNING value$$"
        )
        connection.query(
            "CREATE FUNCTION p12_remove(n integer) RETURNS bigint LANGUAGE sql AS "
            "$$DELETE FROM p12_changes WHERE id = n; SELECT count(*) FROM p12_changes$$"
        )
        assert connection.query("SELECT * FROM p12_changes") == []
        connection.query("BEGIN")
        assert connection.query("SELECT p12_change(7)") == [["2"]]
        assert connection.query("SELECT * FROM p12_changes") == [["7", "2"]]
        connection.query("ROLLBACK")
        assert connection.query("SELECT * FROM p12_changes") == []
        for key in (1, 2):
            assert connection.query(f"SELECT p12_change({key})") == [["2"]]
        assert connection.query("SELECT p12_remove(1)") == [["1"]]
        assert connection.query("SELECT * FROM p12_changes") == [["2", "2"]]

        connection.query("BEGIN READ ONLY")
        try:
            connection.query("SELECT p12_change(9)")
        except WireError as error:
            assert error.sqlstate == "25006", error
        else:
            raise AssertionError("routine bypassed transaction read-only mode")
        connection.query("ROLLBACK")
        assert connection.query("SELECT * FROM p12_changes") == [["2", "2"]]

        connection.query(
            "CREATE FUNCTION p12_fail() RETURNS integer LANGUAGE sql AS "
            "$$INSERT INTO p12_changes VALUES (8, 1); "
            "INSERT INTO p12_changes VALUES (8, 2); SELECT 1$$"
        )
        try:
            connection.query("SELECT p12_fail()")
        except WireError as error:
            assert error.sqlstate == "23505", error
        else:
            raise AssertionError("expected unique violation from routine body")
        assert connection.query("SELECT * FROM p12_changes") == [["2", "2"]]

        connection.query(
            "CREATE FUNCTION p12_stable_write() RETURNS integer LANGUAGE sql STABLE AS "
            "$$INSERT INTO p12_changes VALUES (9, 1); SELECT 1$$"
        )
        try:
            connection.query("SELECT p12_stable_write()")
        except WireError as error:
            assert error.sqlstate == "0A000", error
        else:
            raise AssertionError("STABLE routine performed a write")
        assert connection.query("SELECT * FROM p12_changes") == [["2", "2"]]

        connection.query(
            "CREATE FUNCTION p12_drain() RETURNS integer LANGUAGE sql AS "
            "$$DELETE FROM p12_changes RETURNING value$$"
        )
        assert connection.query("SELECT p12_change(3)") == [["2"]]
        assert connection.query("SELECT p12_drain()") == [["2"]]
        assert connection.query("SELECT * FROM p12_changes") == []
        assert connection.query("SELECT p12_drain()") == [[None]]
        connection.query(
            "DROP FUNCTION p12_change(integer), p12_remove(integer), p12_fail(), "
            "p12_stable_write(), p12_drain()"
        )
        connection.query("DROP TABLE p12_changes")


def verify_sql_set_portal_snapshots(port, reader):
    with contextlib.closing(Connection(port)) as writer:
        for volatility in ("STABLE", "VOLATILE"):
            writer.query(
                f"CREATE FUNCTION p12_pinned() RETURNS SETOF integer LANGUAGE sql {volatility} "
                "AS $$SELECT id FROM p12_set_input WHERE id >= 102 ORDER BY id$$"
            )
            reader.query("BEGIN")
            execute_one = frame(b"E", b"\0" + struct.pack("!I", 1))
            assert cycle(reader, [parse("SELECT p12_pinned()"), bind(), execute_one]) == [
                (b"D", struct.pack("!Hi3s", 1, 3, b"102"))
            ]
            writer.query("INSERT INTO p12_set_input VALUES (999)")
            assert cycle(reader, [frame(b"E", bytes(5))]) == [
                (b"D", struct.pack("!Hi3s", 1, 3, b"103"))
            ]
            reader.query("COMMIT")
            writer.query("DELETE FROM p12_set_input WHERE id = 999")
            writer.query("DROP FUNCTION p12_pinned()")


def verify_sql_set_routines(port, *, require_index=True):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE TABLE p12_set_input (id integer PRIMARY KEY)")
        connection.query("INSERT INTO p12_set_input VALUES (1),(2),(3)")
        connection.query(
            "CREATE FUNCTION p12_numbers(n integer) RETURNS SETOF bigint LANGUAGE sql STABLE STRICT "
            "AS $$SELECT id FROM p12_set_input WHERE id >= n ORDER BY id$$"
        )
        connection.query(
            "CREATE FUNCTION p12_records(n integer) RETURNS TABLE(output_id bigint, label text) "
            "LANGUAGE sql STABLE AS $$SELECT id, id::text AS item FROM p12_set_input "
            "WHERE id >= n ORDER BY id$$"
        )
        connection.query(
            "CREATE FUNCTION p12_one() RETURNS TABLE(output_id integer) "
            "LANGUAGE sql STABLE AS $$SELECT 7$$"
        )
        assert connection.query("SELECT p12_numbers(2)") == [["2"], ["3"]]
        assert connection.query("SELECT * FROM p12_numbers(NULL::integer)") == []
        assert connection.query("SELECT * FROM p12_records(2)") == [["2", "2"], ["3", "3"]]
        assert connection.query("SELECT p12_records(2)") == [["(2,2)"], ["(3,3)"]]
        assert connection.query("SELECT output_id FROM p12_one() AS renamed") == [["7"]]
        connection.query(
            "CREATE FUNCTION p12_sorted_projection() RETURNS SETOF bigint LANGUAGE sql STABLE "
            "AS $$SELECT id * 2 FROM p12_set_input ORDER BY id % 2, id DESC$$"
        )
        assert connection.query("SELECT * FROM p12_sorted_projection()") == [["4"], ["6"], ["2"]]
        connection.query(
            "CREATE FUNCTION p12_set_subquery() RETURNS SETOF integer LANGUAGE sql STABLE "
            "AS $$SELECT (SELECT id FROM p12_set_input WHERE id = 1); SELECT 11$$"
        )
        assert connection.query("SELECT p12_set_subquery()") == [["11"]]

        connection.query("CREATE SEQUENCE p12_set_seq")
        connection.query(
            "CREATE FUNCTION p12_effects() RETURNS SETOF bigint LANGUAGE sql VOLATILE AS "
            "$$SELECT nextval('p12_set_seq') FROM p12_set_input$$"
        )
        connection.query("BEGIN")
        execute_one = frame(b"E", b"\0" + struct.pack("!I", 1))
        assert cycle(connection, [parse("SELECT p12_effects()"), bind(), execute_one]) == [
            (b"D", struct.pack("!Hi1s", 1, 1, b"1"))
        ]
        assert cycle(connection, [execute_one]) == [(b"D", struct.pack("!Hi1s", 1, 1, b"2"))]
        assert cycle(connection, [frame(b"C", b"P\0")]) == []
        assert connection.query("SELECT currval('p12_set_seq')") == [["2"]]
        connection.query("ROLLBACK")
        assert connection.query("SELECT p12_effects() LIMIT 1") == [["3"]]
        assert connection.query("SELECT currval('p12_set_seq')") == [["3"]]
        assert connection.query("SELECT * FROM p12_effects() LIMIT 1") == [["4"]]
        assert connection.query("SELECT currval('p12_set_seq')") == [["6"]]
        assert connection.query("SELECT * FROM p12_effects() LIMIT 0") == []
        assert connection.query("SELECT currval('p12_set_seq')") == [["6"]]

        rows = ",".join(f"({value})" for value in range(4, 104))
        connection.query("INSERT INTO p12_set_input VALUES " + rows)
        suffix = "x" * 1024
        connection.query(
            "CREATE FUNCTION p12_wide_set() RETURNS SETOF text LANGUAGE sql VOLATILE "
            f"AS $$SELECT id::text || '{suffix}' FROM p12_set_input$$"
        )
        connection.query("SET work_mem = '64kB'")
        assert connection.query("SELECT count(*) FROM p12_wide_set()") == [["103"]]
        connection.query("RESET work_mem")

        sources = " CROSS JOIN ".join(f"p12_set_input AS {alias}" for alias in "abcde")
        connection.query(
            "CREATE FUNCTION p12_cancel_set() RETURNS SETOF bigint LANGUAGE sql STABLE "
            f"AS $$SELECT sum(a.id::bigint + e.id) FROM {sources}$$"
        )
        connection.query("SET statement_timeout = '30ms'")
        for query in ("SELECT p12_cancel_set()", "SELECT * FROM p12_cancel_set()"):
            try:
                connection.query(query)
            except WireError as error:
                assert error.sqlstate == "57014", error
            else:
                raise AssertionError(f"expected cancellation for {query}")
        connection.query("RESET statement_timeout")
        assert connection.query("SELECT p12_numbers(103)") == [["103"]]

        verify_sql_set_portal_snapshots(port, connection)
        for start in range(-3000, 0, 300):
            padding = ",".join(f"({value})" for value in range(start, start + 300))
            connection.query("INSERT INTO p12_set_input VALUES " + padding)
        connection.query("ANALYZE p12_set_input")
        connection.query("CREATE TABLE p12_set_outer (id integer PRIMARY KEY)")
        connection.query("INSERT INTO p12_set_outer SELECT id FROM p12_set_input")
        connection.query("ANALYZE p12_set_outer")
        connection.query("BEGIN")
        indexed = "SELECT p12_numbers(o.id) FROM p12_set_outer AS o WHERE o.id = 2 LIMIT 1"
        plan = connection.query("EXPLAIN (COSTS OFF) " + indexed)
        if require_index:
            assert any("Index" in line[0] for line in plan), plan
        assert cycle(connection, [parse(indexed), bind(), execute_one]) == [
            (b"D", struct.pack("!Hi1s", 1, 1, b"2"))
        ]
        assert cycle(connection, [execute_one]) == []
        assert cycle(connection, [frame(b"C", b"P\0")]) == []
        connection.query("TRUNCATE p12_set_input")
        connection.query("ROLLBACK")
        connection.query("DROP TABLE p12_set_outer")

        connection.query(
            "CREATE FUNCTION p12_index_error(n integer) RETURNS SETOF integer LANGUAGE sql STABLE "
            "AS $$SELECT 10 / (id - n) FROM p12_set_input WHERE id = n$$"
        )
        plan = connection.query(
            "EXPLAIN (COSTS OFF) SELECT 10 / (id - 2) FROM p12_set_input WHERE id = 2"
        )
        if require_index:
            assert any("Index" in line[0] for line in plan), plan
        for query in ("SELECT p12_index_error(2)", "SELECT * FROM p12_index_error(2)"):
            try:
                connection.query(query)
            except WireError as error:
                assert error.sqlstate == "22012", error
            else:
                raise AssertionError(f"expected division by zero for {query}")
        assert connection.query("SELECT p12_numbers(103)") == [["103"]]

        connection.query(
            "DROP FUNCTION p12_numbers(integer), p12_records(integer), p12_one(), p12_effects(), "
            "p12_cancel_set(), p12_set_subquery(), p12_index_error(integer), p12_wide_set(), "
            "p12_sorted_projection()"
        )
        connection.query("DROP SEQUENCE p12_set_seq")
        connection.query("DROP TABLE p12_set_input")


def verify_builtin_and_stored_routine_overloads(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE FUNCTION public.abs(x integer) RETURNS integer LANGUAGE sql AS $$SELECT 91$$")
        connection.query(
            "CREATE FUNCTION public.abs(x integer, y integer) RETURNS integer LANGUAGE sql "
            "AS $$SELECT x + y$$"
        )
        connection.query("CREATE FUNCTION public.abs(x text) RETURNS integer LANGUAGE sql AS $$SELECT 92$$")
        connection.query("CREATE FUNCTION public.abs(x varchar) RETURNS integer LANGUAGE sql AS $$SELECT 93$$")
        assert connection.query("SELECT abs(-7), pg_catalog.abs(-7), public.abs(-7), abs(4, 5), abs('x'::text)") == [
            ["7", "7", "91", "9", "92"]
        ]
        assert connection.query("SELECT abs('3')") == [["92"]]
        execute = frame(b"E", b"\0" + struct.pack("!I", 0))
        for oids in ((), (0,), (25,)):
            response = cycle(
                connection,
                [parse("SELECT abs($1)", oids), frame(b"D", b"S\0"), bind((b"abc",)), execute],
                parameter_description=True,
            )
            assert (b"t", struct.pack("!HI", 1, 25)) in response, response
            assert (b"D", struct.pack("!Hi2s", 1, 2, b"92")) in response, response
        connection.query("SET search_path TO public, pg_catalog")
        assert connection.query("SELECT abs(-7), abs(-7::bigint), pg_catalog.abs(-7), abs('3')") == [
            ["91", "7", "7", "92"]
        ]
        connection.query("RESET search_path")
        connection.query("DROP FUNCTION public.abs(text)")
        assert connection.query("SELECT abs('x')") == [["93"]]
        response = cycle(
            connection,
            [parse("SELECT abs($1)"), frame(b"D", b"S\0"), bind((b"abc",)), execute],
            parameter_description=True,
        )
        assert (b"t", struct.pack("!HI", 1, 1043)) in response, response
        assert (b"D", struct.pack("!Hi2s", 1, 2, b"93")) in response, response
        connection.query("DROP FUNCTION public.abs(varchar)")
        response = cycle(
            connection,
            [parse("SELECT abs($1)"), frame(b"D", b"S\0"), bind((b"-7",)), execute],
            parameter_description=True,
        )
        assert (b"t", struct.pack("!HI", 1, 701)) in response, response
        assert (b"D", struct.pack("!Hi1s", 1, 1, b"7")) in response, response
        connection.query("DROP FUNCTION public.abs(integer), public.abs(integer, integer)")
        connection.query(
            "CREATE FUNCTION public.gcd(x integer, y boolean) RETURNS integer LANGUAGE sql AS $$SELECT 94$$"
        )
        assert connection.query("SELECT gcd(4, '6'), gcd(4, true)") == [["2", "94"]]
        assert connection.query("SELECT gcd(y => true, x => 4)") == [["94"]]
        named_response = cycle(
            connection,
            [parse("SELECT gcd(4, y => $1)"), frame(b"D", b"S\0"), bind((b"true",)), execute],
            parameter_description=True,
        )
        assert (b"t", struct.pack("!HI", 1, 16)) in named_response, named_response
        assert (b"D", struct.pack("!Hi2s", 1, 2, b"94")) in named_response, named_response
        response = cycle(
            connection,
            [parse("SELECT gcd(4, $1)"), frame(b"D", b"S\0"), bind((b"6",)), execute],
            parameter_description=True,
        )
        assert (b"t", struct.pack("!HI", 1, 23)) in response, response
        assert (b"D", struct.pack("!Hi1s", 1, 1, b"2")) in response, response
        connection.query(
            "CREATE FUNCTION public.gcd(x smallint, y integer) RETURNS integer LANGUAGE sql AS $$SELECT 95$$"
        )
        assert connection.query("SELECT gcd(NULL, 1::integer), gcd(1::smallint, 1::integer)") == [[None, "95"]]
        connection.query("DROP FUNCTION public.gcd(integer, boolean), public.gcd(smallint, integer)")


def verify_drop_builtin_shadow(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE FUNCTION public.abs(integer) RETURNS integer LANGUAGE sql AS $$SELECT 91$$")
        connection.query(
            "CREATE FUNCTION public.setseed(double precision) RETURNS integer LANGUAGE sql AS $$SELECT 92$$"
        )
        try:
            for query, sqlstate in (
                ("DROP FUNCTION abs", "42725"),
                ("DROP FUNCTION abs(integer)", "2BP01"),
                ("DROP FUNCTION setseed", "2BP01"),
                ("DROP FUNCTION public.setseed(double precision), abs(integer), missing_drop_probe()", "42883"),
                ("DROP FUNCTION public.setseed(double precision), abs(integer)", "2BP01"),
                ("DROP FUNCTION IF EXISTS pg_catalog.abs(integer)", "2BP01"),
                ('DROP FUNCTION pg_catalog.pg_typeof(arg pg_catalog."any")', "2BP01"),
                ('DROP FUNCTION pg_catalog.jsonb_build_array("any")', "2BP01"),
                ('DROP FUNCTION pg_catalog.jsonb_build_array(VARIADIC args "any")', "2BP01"),
                ('DROP FUNCTION pg_catalog.jsonb_build_array(args VARIADIC "any")', "2BP01"),
                ("DROP FUNCTION pg_catalog.unnest(anyarray)", "2BP01"),
                ("DROP FUNCTION pg_catalog.width_bucket("
                 "double precision,double precision,double precision,integer)", "2BP01"),
                ("DROP FUNCTION pg_catalog.width_bucket(numeric,numeric,numeric,integer)", "2BP01"),
                ("DROP FUNCTION pg_catalog.width_bucket(anycompatible,anycompatiblearray)", "2BP01"),
                ("DROP FUNCTION pg_catalog.abs(IN integer, OUT ignored text)", "2BP01"),
                ("DROP FUNCTION pg_catalog.pg_typeof(anyarray)", "42883"),
            ):
                try:
                    connection.query(query)
                except WireError as error:
                    assert error.sqlstate == sqlstate, error
                else:
                    raise AssertionError(f"{query} should fail with {sqlstate}")
            assert connection.query("SELECT abs(-7), public.abs(-7), public.setseed(0.5)") == [["7", "91", "92"]]
            connection.query("SET search_path TO public, pg_catalog")
            try:
                connection.query("DROP FUNCTION pg_catalog.abs(integer)")
            except WireError as error:
                assert str(error) == (
                    "2BP01: cannot drop function pg_catalog.abs(integer) "
                    "because it is required by the database system"
                ), error
            else:
                raise AssertionError("qualified DROP should reject the pinned function")
            connection.query("DROP FUNCTION abs(value IN OUT integer, OUT ignored text)")
            connection.query("DROP FUNCTION setseed")
            assert connection.query("SELECT abs(-7)") == [["7"]]
            assert connection.query("SELECT pg_catalog.setseed(0.5)") == [[""]]
        finally:
            connection.query("DROP FUNCTION IF EXISTS public.abs(integer)")
            connection.query("DROP FUNCTION IF EXISTS public.setseed(double precision)")


def create_routine_argument_default_dependencies(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("SET search_path TO public, pg_catalog")
        connection.query(
            "CREATE FUNCTION public.length(value text) RETURNS integer LANGUAGE sql AS $$SELECT 99$$; "
            "CREATE FUNCTION p12_dep_seed() RETURNS bigint LANGUAGE sql AS $$SELECT 40::bigint$$; "
            "CREATE FUNCTION p12_dep_step(x integer DEFAULT p12_dep_seed()) RETURNS integer "
            "LANGUAGE sql AS $$SELECT x + 1$$; "
            "CREATE FUNCTION p12_dep_leaf(x integer DEFAULT p12_dep_step()) RETURNS integer "
            "LANGUAGE sql AS $$SELECT x + 1$$; "
            "CREATE FUNCTION p12_dep_pair(a integer DEFAULT p12_dep_step(), b integer DEFAULT 0) "
            "RETURNS integer LANGUAGE sql AS $$SELECT a + b$$; "
            "CREATE FUNCTION p12_dep_overload(a integer) "
            "RETURNS integer LANGUAGE sql AS $$SELECT a + 1$$; "
            "CREATE FUNCTION p12_dep_overload(other integer, tail text DEFAULT '') "
            "RETURNS integer LANGUAGE sql AS $$SELECT other$$; "
            "CREATE FUNCTION p12_dep_named(x integer DEFAULT p12_dep_pair(b => pg_catalog.length('12345'))) RETURNS integer "
            "LANGUAGE sql AS $$SELECT x$$; "
            "CREATE TABLE p12_dep_target (x integer DEFAULT p12_dep_leaf(), "
            "y integer DEFAULT GREATEST(p12_dep_overload(a => 17), pg_catalog.length('one')), "
            "CHECK (x IS NULL OR x = p12_dep_leaf()))"
        )


def verify_routine_argument_default_dependencies(port):
    with contextlib.closing(Connection(port)) as connection:
        try:
            connection.query("SET search_path TO public, pg_catalog")
            assert connection.query("SELECT p12_dep_leaf()") == [["42"]]
            assert connection.query("SELECT p12_dep_named()") == [["46"]]
            [[arguments]] = connection.query(
                "SELECT pg_get_function_arguments(oid) FROM pg_proc WHERE proname = 'p12_dep_named'"
            )
            connection.query(
                f"CREATE FUNCTION p12_dep_copy({arguments}) RETURNS integer LANGUAGE sql AS $$SELECT x$$"
            )
            assert connection.query("SELECT p12_dep_copy()") == [["46"]]
            try:
                connection.query("DROP FUNCTION p12_dep_seed()")
            except WireError as error:
                assert error.sqlstate == "2BP01", error
            else:
                raise AssertionError("DROP RESTRICT should preserve a routine used by an argument default")
            connection.query("BEGIN")
            connection.query("DROP FUNCTION p12_dep_seed() CASCADE")
            assert connection.query(
                "SELECT proname FROM pg_proc WHERE proname IN "
                "('p12_dep_seed', 'p12_dep_step', 'p12_dep_leaf', 'p12_dep_pair', 'p12_dep_named', 'p12_dep_copy')"
            ) == []
            insert = "INSERT INTO p12_dep_target VALUES (DEFAULT, DEFAULT) RETURNING x, y"
            assert connection.query(insert) == [[None, "18"]]
            connection.query("ROLLBACK")
            assert connection.query("SELECT p12_dep_leaf()") == [["42"]]
            assert connection.query(insert) == [["42", "18"]]
            connection.query(
                "CREATE OR REPLACE FUNCTION p12_dep_step(x integer DEFAULT 50) RETURNS integer "
                "LANGUAGE sql AS $$SELECT x + 1$$"
            )
            connection.query("DROP FUNCTION p12_dep_seed()")
            assert connection.query("SELECT p12_dep_leaf()") == [["52"]]
            assert connection.query("SELECT p12_dep_named(), p12_dep_copy()") == [["56", "56"]]
            assert connection.query(insert) == [["52", "18"]]
        finally:
            connection.query("ROLLBACK")
            connection.query("DROP TABLE IF EXISTS p12_dep_target")
            connection.query(
                "DROP FUNCTION IF EXISTS p12_dep_leaf(integer), p12_dep_named(integer), "
                "p12_dep_copy(integer), p12_dep_pair(integer, integer), p12_dep_step(integer), p12_dep_seed(), "
                "p12_dep_overload(integer), p12_dep_overload(integer, text), public.length(text)"
            )


def verify_sequence_used_by_routine_default(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE SEQUENCE p12_dep_sequence")
        connection.query(
            "CREATE FUNCTION p12_dep_sequence_use(x bigint DEFAULT nextval('p12_dep_sequence')) "
            "RETURNS bigint LANGUAGE sql AS $$SELECT x$$"
        )
        connection.query("CREATE TABLE p12_dep_sequence_target (x bigint DEFAULT p12_dep_sequence_use())")
        try:
            insert = "INSERT INTO p12_dep_sequence_target VALUES (DEFAULT) RETURNING x"
            assert connection.query(insert) == [["1"]]
            try:
                connection.query("DROP SEQUENCE p12_dep_sequence")
            except WireError as error:
                assert error.sqlstate == "2BP01", error
            else:
                raise AssertionError("DROP SEQUENCE should preserve a sequence used by a function default")
            connection.query(
                "CREATE OR REPLACE FUNCTION p12_dep_sequence_use(x bigint DEFAULT 9) "
                "RETURNS bigint LANGUAGE sql AS $$SELECT x$$"
            )
            connection.query("DROP SEQUENCE p12_dep_sequence")
            assert connection.query(insert) == [["9"]]
            connection.query("CREATE SEQUENCE p12_dep_sequence START WITH 20")
            connection.query(
                "CREATE OR REPLACE FUNCTION p12_dep_sequence_use("
                "x bigint DEFAULT nextval('p12_dep_sequence'::text)) "
                "RETURNS bigint LANGUAGE sql AS $$SELECT x$$"
            )
            assert connection.query(insert) == [["20"]]
            connection.query("DROP SEQUENCE p12_dep_sequence")
            connection.query("CREATE SEQUENCE p12_dep_sequence START WITH 41")
            assert connection.query(insert) == [["41"]]
        finally:
            connection.query("DROP TABLE IF EXISTS p12_dep_sequence_target")
            connection.query("DROP FUNCTION IF EXISTS p12_dep_sequence_use(bigint)")
            connection.query("DROP SEQUENCE IF EXISTS p12_dep_sequence")


def verify_routine_comment_replacement_race(port):
    with contextlib.closing(Connection(port)) as first, contextlib.closing(Connection(port)) as second:
        first.query("CREATE FUNCTION p12_comment_race() RETURNS int RETURN 1")
        comment = "COMMENT ON FUNCTION p12_comment_race() IS"
        inspect = (
            "SELECT p12_comment_race(), "
            "obj_description('p12_comment_race()'::regprocedure, 'pg_proc')"
        )
        try:
            first.query(f"{comment} 'published'")
            first.query("BEGIN")
            first.query(f"{comment} 'uncommitted'")
            assert first.query(inspect) == [["1", "uncommitted"]]
            assert second.query(inspect) == [["1", "published"]]
            second.query("CREATE OR REPLACE FUNCTION p12_comment_race() RETURNS int RETURN 2")
            try:
                first.query("COMMIT")
            except WireError as error:
                assert error.sqlstate == "40001", error
            else:
                raise AssertionError("a stale comment replaced a newer routine descriptor")
            assert second.query(inspect) == [["2", "published"]]
        finally:
            first.query("ROLLBACK")
            second.query("DROP FUNCTION p12_comment_race()")


def verify_sequence_drop_races_with_regclass_default(port):
    with contextlib.closing(Connection(port)) as first, contextlib.closing(Connection(port)) as second:
        first.query("CREATE SEQUENCE p12_regclass_race_sequence")
        first.query("BEGIN")
        first.query("DROP SEQUENCE p12_regclass_race_sequence CASCADE")
        second.query(
            "CREATE FUNCTION p12_regclass_race_default("
            "s regclass DEFAULT 'p12_regclass_race_sequence'::regclass) "
            "RETURNS regclass LANGUAGE SQL AS 'SELECT s'"
        )
        try:
            first.query("COMMIT")
        except WireError as error:
            assert error.sqlstate == "40001", error
        else:
            raise AssertionError("sequence drop committed with a new dependent routine default")
        assert second.query("SELECT p12_regclass_race_default()") == [["p12_regclass_race_sequence"]]
        second.query("DROP SEQUENCE p12_regclass_race_sequence CASCADE")


def verify_table_drop_races_with_regclass_default(port):
    with contextlib.closing(Connection(port)) as first, contextlib.closing(Connection(port)) as second:
        first.query("CREATE TABLE p12_regclass_race_table (id integer)")
        first.query("BEGIN")
        first.query("DROP TABLE p12_regclass_race_table")
        second.query(
            "CREATE FUNCTION p12_regclass_race_table_default("
            "r regclass DEFAULT 'p12_regclass_race_table'::regclass) "
            "RETURNS regclass LANGUAGE SQL AS 'SELECT r'"
        )
        try:
            first.query("COMMIT")
        except WireError as error:
            assert error.sqlstate == "40001", error
        else:
            raise AssertionError("table drop committed with a new dependent routine default")
        first.query("ROLLBACK")
        assert second.query("SELECT p12_regclass_race_table_default()") == [["p12_regclass_race_table"]]
        second.query("DROP FUNCTION p12_regclass_race_table_default(regclass)")

        first.query("BEGIN")
        first.query(
            "CREATE FUNCTION p12_regclass_race_table_default("
            "r regclass DEFAULT 'p12_regclass_race_table'::regclass) "
            "RETURNS regclass LANGUAGE SQL AS 'SELECT r'"
        )
        second.query("DROP TABLE p12_regclass_race_table")
        try:
            first.query("COMMIT")
        except WireError as error:
            assert error.sqlstate == "40001", error
        else:
            raise AssertionError("routine default committed after its referenced table disappeared")
        assert second.query(
            "SELECT to_regprocedure('p12_regclass_race_table_default(regclass)')"
        ) == [[None]]


def verify_regclass_cascade_races_with_routine_default(port):
    with contextlib.closing(Connection(port)) as first, contextlib.closing(Connection(port)) as second:
        first.query("CREATE TABLE p12_regclass_cascade_race (id integer)")
        first.query(
            "CREATE FUNCTION p12_regclass_cascade_root("
            "r regclass DEFAULT 'p12_regclass_cascade_race'::regclass) "
            "RETURNS regclass LANGUAGE SQL AS 'SELECT r'"
        )
        first.query("BEGIN")
        first.query("DROP TABLE p12_regclass_cascade_race CASCADE")
        second.query(
            "CREATE FUNCTION p12_regclass_cascade_leaf("
            "r regclass DEFAULT p12_regclass_cascade_root()) "
            "RETURNS regclass LANGUAGE SQL AS 'SELECT r'"
        )
        try:
            first.query("COMMIT")
        except WireError as error:
            assert error.sqlstate == "40001", error
        else:
            raise AssertionError("cascade removed the callee of a new routine default")
        first.query("ROLLBACK")
        assert second.query("SELECT p12_regclass_cascade_leaf()") == [["p12_regclass_cascade_race"]]
        second.query("DROP TABLE p12_regclass_cascade_race CASCADE")
        assert second.query(
            "SELECT to_regclass('p12_regclass_cascade_race'), "
            "to_regprocedure('p12_regclass_cascade_root(regclass)'), "
            "to_regprocedure('p12_regclass_cascade_leaf(regclass)')"
        ) == [[None, None, None]]


def verify_regclass_cascade_recovery(server):
    with contextlib.closing(Connection(server.port)) as connection:
        connection.query("CREATE TABLE p12_regclass_recovery_target (id integer)")
        connection.query(
            "CREATE TABLE p12_regclass_recovery_owner ("
            "id bigint DEFAULT ('p12_regclass_recovery_target'::regclass::oid::bigint))"
        )
        connection.query(
            "CREATE FUNCTION p12_regclass_recovery_default("
            "r regclass DEFAULT 'p12_regclass_recovery_target'::regclass) "
            "RETURNS regclass LANGUAGE SQL AS 'SELECT r'"
        )
    server.stop(immediate=True)
    server.start()
    with contextlib.closing(Connection(server.port)) as connection:
        try:
            connection.query("DROP TABLE p12_regclass_recovery_target")
        except WireError as error:
            assert error.sqlstate == "2BP01", error
        else:
            raise AssertionError("restart lost a stored regclass dependency")
        connection.query("DROP TABLE p12_regclass_recovery_target CASCADE")
    server.stop(immediate=True)
    server.start()
    with contextlib.closing(Connection(server.port)) as connection:
        assert connection.query(
            "SELECT to_regclass('p12_regclass_recovery_target'), "
            "to_regprocedure('p12_regclass_recovery_default(regclass)')"
        ) == [[None, None]]
        assert connection.query(
            "INSERT INTO p12_regclass_recovery_owner DEFAULT VALUES RETURNING id"
        ) == [[None]]
        connection.query("DROP TABLE p12_regclass_recovery_owner")


def verify_routine_index_omission_recovery(server):
    with contextlib.closing(RawConnection(server.port)) as connection:
        connection.query("CREATE TABLE p12_restart_rows (v int NOT NULL)")
        connection.query("INSERT INTO p12_restart_rows VALUES (1), (2)")
        connection.query("CREATE SEQUENCE p12_restart_seq")
        connection.query(
            "CREATE FUNCTION p12_restart_key(v int, ignored bigint DEFAULT nextval('p12_restart_seq')) "
            "RETURNS int LANGUAGE SQL IMMUTABLE RETURN v + 1"
        )
        connection.query("CREATE UNIQUE INDEX p12_restart_ix ON p12_restart_rows (p12_restart_key(v))")
    server.stop(immediate=True)
    server.start()
    with contextlib.closing(RawConnection(server.port)) as connection:
        execute = frame(b"E", bytes(5))
        connection.query("INSERT INTO p12_restart_rows VALUES (3)")
        duplicate = cycle(connection, [parse("INSERT INTO p12_restart_rows VALUES (2)"), bind(), execute])
        assert duplicate == [(b"E", "23505")], duplicate
        connection.query(
            "CREATE OR REPLACE FUNCTION p12_restart_key(v int, ignored bigint DEFAULT nextval('p12_restart_seq')) "
            "RETURNS int LANGUAGE SQL IMMUTABLE RETURN v + ignored::int"
        )
        stale = cycle(connection, [parse("INSERT INTO p12_restart_rows VALUES (4)"), bind(), execute])
        assert stale == [(b"E", "42P17")], stale
        assert connection.query("SELECT v FROM p12_restart_rows ORDER BY v") == [["1"], ["2"], ["3"]]
        assert connection.query("SELECT nextval('p12_restart_seq')") == [["1"]]
        connection.query("DROP FUNCTION p12_restart_key(int,bigint) CASCADE")
        assert connection.query("SELECT to_regclass('p12_restart_ix') IS NULL") == [["t"]]
        connection.query("DROP TABLE p12_restart_rows")
        connection.query("DROP SEQUENCE p12_restart_seq")


def create_routine_bound_views(port):
    with contextlib.closing(Connection(port)) as writer:
        writer.query(
            "CREATE FUNCTION p12_view_pick(n bigint, delta bigint DEFAULT 1) RETURNS bigint "
            "LANGUAGE sql AS $$SELECT n + delta$$; "
            "CREATE FUNCTION p12_view_wrap(n bigint) RETURNS bigint LANGUAGE sql AS $$SELECT n * 2$$; "
            "CREATE VIEW p12_bound_view AS SELECT p12_view_wrap(p12_view_pick(n => 40)) AS value; "
            "CREATE VIEW p12_bound_child AS SELECT value FROM p12_bound_view"
        )


def verify_routine_bound_views(port):
    with (contextlib.closing(Connection(port)) as writer,
          contextlib.closing(Connection(port)) as reader):
        select = "SELECT value FROM p12_bound_child"
        assert reader.query(select) == [["82"]]
        statement = b"view_routine_dependency"
        assert cycle(reader, [parse("SELECT p12_view_pick(40) + value FROM p12_bound_child", name=statement)]) == []
        execute = [bind(statement=statement), frame(b"E", bytes(5))]
        assert cycle(reader, execute) == [(b"D", struct.pack("!Hi3s", 1, 3, b"123"))]
        writer.query("CREATE FUNCTION p12_view_pick(n integer) RETURNS bigint LANGUAGE sql AS $$SELECT 90$$")
        assert reader.query("SELECT p12_view_pick(40)") == [["90"]]
        assert reader.query(select) == [["82"]]
        assert cycle(reader, execute) == [(b"D", struct.pack("!Hi3s", 1, 3, b"123"))]
        writer.query(
            "CREATE OR REPLACE FUNCTION p12_view_wrap(n bigint) RETURNS bigint LANGUAGE sql AS $$SELECT n * 2$$"
        )
        assert cycle(reader, execute) == [(b"D", struct.pack("!Hi3s", 1, 3, b"172"))]
        writer.query(
            "CREATE OR REPLACE FUNCTION p12_view_pick(n bigint, delta bigint DEFAULT 2) "
            "RETURNS bigint LANGUAGE sql AS $$SELECT n + delta$$"
        )
        assert reader.query(select) == [["84"]]
        [[definition]] = reader.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'p12_bound_view'"
        )
        reader.query(f"CREATE VIEW p12_bound_copy AS {definition}")
        assert reader.query("SELECT value FROM p12_bound_copy") == [["84"]]
        reader.query("DROP VIEW p12_bound_copy")
        try:
            writer.query("DROP FUNCTION p12_view_pick(bigint, bigint)")
        except WireError as error:
            assert error.sqlstate == "2BP01", error
        else:
            raise AssertionError("DROP RESTRICT accepted a routine used by a view")
        writer.query("BEGIN")
        writer.query("DROP FUNCTION p12_view_pick(bigint, bigint) CASCADE")
        names = "SELECT count(*) FROM pg_class WHERE relname IN ('p12_bound_view', 'p12_bound_child')"
        assert writer.query(names) == [["0"]]
        assert reader.query(names) == [["2"]]
        writer.query("ROLLBACK")
        assert reader.query(select) == [["84"]]
        writer.query("DROP FUNCTION p12_view_pick(bigint, bigint) CASCADE")
        assert reader.query(names) == [["0"]]
        writer.query("DROP FUNCTION p12_view_pick(integer), p12_view_wrap(bigint)")


def verify_view_native_binding(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("SET search_path TO public, pg_catalog")
        connection.query("CREATE VIEW p12_view_native AS SELECT length('abc'::text) AS n")
        connection.query("CREATE FUNCTION public.length(text) RETURNS integer LANGUAGE sql AS $$SELECT 99$$")
        assert connection.query("SELECT length('abc'::text)") == [["99"]]
        assert connection.query("SELECT n FROM p12_view_native") == [["3"]]
        [[definition]] = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'p12_view_native'"
        )
        connection.query(f"CREATE VIEW p12_view_native_copy AS {definition}")
        assert connection.query("SELECT n FROM p12_view_native_copy") == [["3"]]
        connection.query("DROP VIEW p12_view_native, p12_view_native_copy")
        connection.query("DROP FUNCTION public.length(text)")


def verify_view_set_routine_binding(port):
    with contextlib.closing(Connection(port)) as connection:
        declaration = (
            "FUNCTION p12_view_rows(n bigint DEFAULT {}) RETURNS TABLE(value bigint) "
            "LANGUAGE sql AS $$SELECT n$$"
        )
        connection.query("CREATE " + declaration.format(7))
        connection.query("CREATE VIEW p12_view_rows_v AS SELECT value FROM p12_view_rows()")
        assert connection.query("SELECT value FROM p12_view_rows_v") == [["7"]]
        connection.query("CREATE OR REPLACE " + declaration.format(8))
        assert connection.query("SELECT value FROM p12_view_rows_v") == [["8"]]
        [[definition]] = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'p12_view_rows_v'"
        )
        connection.query(f"CREATE VIEW p12_view_rows_copy AS {definition}")
        assert connection.query("SELECT value FROM p12_view_rows_copy") == [["8"]]
        connection.query("CREATE TABLE p12_view_rows_input(n integer)")
        connection.query("INSERT INTO p12_view_rows_input VALUES (41)")
        connection.query(
            "CREATE VIEW p12_view_rows_lateral AS SELECT value FROM p12_view_rows_input s "
            "CROSS JOIN LATERAL p12_view_rows((SELECT s.n)) AS r"
        )
        connection.query(
            "CREATE FUNCTION p12_view_rows(n integer) RETURNS TABLE(value bigint) "
            "LANGUAGE sql AS $$SELECT 90::bigint$$"
        )
        [[definition]] = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'p12_view_rows_lateral'"
        )
        connection.query(f"CREATE VIEW p12_view_rows_lateral_copy AS {definition}")
        assert connection.query("SELECT value FROM p12_view_rows_lateral_copy") == [["41"]]
        connection.query("DROP FUNCTION p12_view_rows(bigint) CASCADE")
        assert connection.query(
            "SELECT count(*) FROM pg_class WHERE relname IN "
            "('p12_view_rows_v', 'p12_view_rows_copy', 'p12_view_rows_lateral', 'p12_view_rows_lateral_copy')"
        ) == [["0"]]
        connection.query("DROP FUNCTION p12_view_rows(integer)")
        connection.query("DROP TABLE p12_view_rows_input")


def verify_spilled_from_routine_materialization(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE TABLE p12_set_spill (n integer PRIMARY KEY, payload varchar(127))")
        payload = "x" * 127
        connection.query(
            f"INSERT INTO p12_set_spill SELECT n, '{payload}' FROM generate_series(1, 4000) AS g(n)"
        )
        connection.query(
            "CREATE FUNCTION p12_spilled_rows(lo integer) RETURNS TABLE(n integer, payload varchar) "
            "LANGUAGE sql VOLATILE AS $$SELECT t.n, t.payload FROM p12_set_spill t WHERE t.n >= lo$$"
        )
        connection.query("SET work_mem TO '64kB'")
        query = "SELECT count(*), sum(n), sum(length(payload)) FROM p12_spilled_rows(3000)"
        assert connection.query(query) == [["1001", "3503500", "127127"]]
        connection.query("SET temp_file_limit TO 0")
        try:
            connection.query(query)
        except WireError as error:
            assert error.sqlstate == "53400", error
        else:
            raise AssertionError("materialized routine should spill under the 64 KiB budget")
        connection.query("RESET temp_file_limit")
        assert connection.query(query) == [["1001", "3503500", "127127"]]
        connection.query("DROP FUNCTION p12_spilled_rows(integer)")
        connection.query("DROP TABLE p12_set_spill")
        large_payload = "y" * 8192
        connection.query(
            "CREATE FUNCTION p12_mixed_spill() RETURNS SETOF text LANGUAGE sql VOLATILE AS $$"
            f"SELECT CASE WHEN n % 2 = 0 THEN '{large_payload}'::text ELSE 'x'::text END "
            "FROM generate_series(1,20) AS g(n)$$"
        )
        assert connection.query(
            "SELECT length(value) FROM p12_mixed_spill() AS rows(value)"
        ) == [["1"], ["8192"]] * 10
        connection.query("DROP FUNCTION p12_mixed_spill()")


def verify_view_from_routine_materialization(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query(
            "CREATE FUNCTION p12_view_materialize() RETURNS TABLE(n integer) "
            "LANGUAGE sql VOLATILE AS $$SELECT 100/i FROM (VALUES (2),(0)) AS nums(i)$$"
        )
        assert connection.query("SELECT p12_view_materialize() LIMIT 1") == [["50"]]
        with contextlib.closing(RawConnection(port)) as reader:
            try:
                reader.query("SELECT n FROM p12_view_materialize() LIMIT 1")
            except WireError as error:
                assert error.sqlstate == "22012", error
                assert reader.rows_seen == []
            else:
                raise AssertionError("FROM exposed a row before the body finished")
        connection.query("CREATE VIEW p12_view_materialized AS SELECT n FROM p12_view_materialize() LIMIT 1")
        [[definition]] = connection.query(
            "SELECT pg_get_viewdef(oid) FROM pg_class WHERE relname = 'p12_view_materialized'"
        )
        connection.query(f"CREATE VIEW p12_view_materialized_copy AS {definition}")
        for name in ("p12_view_materialized", "p12_view_materialized_copy"):
            try:
                connection.query(f"SELECT n FROM {name}")
            except WireError as error:
                assert error.sqlstate == "22012", error
            else:
                raise AssertionError(f"{name} suppressed an error from the routine's second row")
        connection.query("DROP FUNCTION p12_view_materialize() CASCADE")


def verify_sequence_cascade(port, *, cleanup=True, publication=False):
    with (contextlib.closing(Connection(port)) as writer,
          contextlib.closing(Connection(port)) as reader):
        writer.query(
            "CREATE SEQUENCE p12_cascade_seed; "
            "CREATE FUNCTION p12_cascade_inner(n bigint DEFAULT nextval('p12_cascade_seed')) "
            "RETURNS bigint LANGUAGE sql AS $$SELECT n$$; "
            "CREATE FUNCTION p12_cascade_outer(n bigint DEFAULT p12_cascade_inner()) "
            "RETURNS bigint LANGUAGE sql AS $$SELECT n$$; "
            "CREATE TABLE p12_cascade_keep (x bigint DEFAULT p12_cascade_outer(), "
            "y bigint DEFAULT nextval('p12_cascade_seed'::regclass), "
            "CONSTRAINT p12_cascade_guard CHECK (x >= nextval('p12_cascade_seed'))); "
            "CREATE VIEW p12_cascade_view AS SELECT nextval('p12_cascade_seed'); "
            "CREATE VIEW p12_cascade_child AS SELECT * FROM p12_cascade_view; "
            "CREATE VIEW p12_cascade_routine_view AS SELECT p12_cascade_outer()"
        )
        if publication:
            writer.query("CREATE SEQUENCE p12_cascade_spare")
            writer.query(
                "CREATE PUBLICATION p12_cascade_pub FOR TABLE p12_cascade_keep "
                "SEQUENCES (p12_cascade_seed, p12_cascade_spare)"
            )
        relations = (
            "SELECT count(*) FROM pg_class WHERE relname IN "
            "('p12_cascade_seed', 'p12_cascade_view', 'p12_cascade_child', 'p12_cascade_routine_view')"
        )
        routines = (
            "SELECT count(*) FROM pg_proc WHERE proname IN ('p12_cascade_inner', 'p12_cascade_outer')"
        )
        insert = "INSERT INTO p12_cascade_keep VALUES (DEFAULT, DEFAULT) RETURNING x, y"
        writer.query("BEGIN")
        writer.query("DROP SEQUENCE p12_cascade_seed CASCADE")
        assert writer.query(relations) == [["0"]] and writer.query(routines) == [["0"]]
        assert reader.query(relations) == [["4"]] and reader.query(routines) == [["2"]]
        assert writer.query("SELECT count(*) FROM pg_constraint WHERE conname = 'p12_cascade_guard'") == [["0"]]
        assert writer.query(insert) == [[None, None]]
        writer.query("ROLLBACK")
        assert writer.query(relations) == [["4"]] and writer.query(routines) == [["2"]]
        assert writer.query("SELECT count(*) FROM pg_constraint WHERE conname = 'p12_cascade_guard'") == [["1"]]
        writer.query("DROP SEQUENCE p12_cascade_seed CASCADE")
        assert reader.query(relations) == [["0"]] and reader.query(routines) == [["0"]]
        assert reader.query(insert) == [[None, None]]
        if cleanup:
            writer.query("DROP TABLE p12_cascade_keep")


def verify_recovered_sequence_cascade(server):
    verify_sequence_cascade(server.port, cleanup=False, publication=True)
    server.stop(immediate=True)
    server.start()
    with contextlib.closing(Connection(server.port)) as connection:
        assert connection.query(
            "SELECT count(*) FROM pg_class WHERE relname IN "
            "('p12_cascade_seed', 'p12_cascade_view', 'p12_cascade_child', 'p12_cascade_routine_view')"
        ) == [["0"]]
        assert connection.query(
            "SELECT count(*) FROM pg_proc WHERE proname IN ('p12_cascade_inner', 'p12_cascade_outer')"
        ) == [["0"]]
        assert connection.query(
            "INSERT INTO p12_cascade_keep VALUES (DEFAULT, DEFAULT) RETURNING x, y"
        ) == [[None, None]]
        assert connection.query(
            "SELECT count(*) FROM pg_constraint WHERE conname = 'p12_cascade_guard'"
        ) == [["0"]]
        connection.query("CREATE SEQUENCE p12_cascade_seed")
        assert connection.query(
            "SELECT sequencename FROM pg_publication_sequences WHERE pubname = 'p12_cascade_pub'"
        ) == [["p12_cascade_spare"]]
        connection.query("DROP PUBLICATION p12_cascade_pub")
        connection.query("DROP SEQUENCE p12_cascade_seed, p12_cascade_spare")
        connection.query("DROP TABLE p12_cascade_keep")


def verify_sequence_cascade_preserves_late_defaults(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE SEQUENCE p12_cascade_late")
        connection.query(
            "CREATE TABLE p12_cascade_mixed (x bigint DEFAULT nextval('p12_cascade_late'::text), "
            "y bigint DEFAULT nextval('p12_cascade_late'))"
        )
        try:
            connection.query("DROP SEQUENCE IF EXISTS p12_cascade_mixed CASCADE")
        except WireError as error:
            assert error.sqlstate == "42809", error
        else:
            raise AssertionError("DROP SEQUENCE accepted a table")
        connection.query("DROP SEQUENCE p12_cascade_late CASCADE")
        connection.query("CREATE SEQUENCE p12_cascade_late START WITH 20")
        assert connection.query(
            "INSERT INTO p12_cascade_mixed VALUES (DEFAULT, DEFAULT) RETURNING x, y"
        ) == [["20", None]]
        connection.query("DROP TABLE p12_cascade_mixed")
        connection.query("DROP SEQUENCE p12_cascade_late")


def verify_stored_routine_input_ranking(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("BEGIN")
        for signature, result in (
            ("x integer", 1),
            ("x varchar", 2),
            ("x numeric, y integer DEFAULT 0", 3),
            ("x double precision, y integer DEFAULT 0", 4),
            ("x integer, y varchar", 5),
            ("y bigint, x varchar", 6),
        ):
            connection.query(
                f"CREATE FUNCTION p12_input_rank({signature}) RETURNS integer "
                f"LANGUAGE sql AS $$SELECT {result}$$"
            )
        assert connection.query(
            "SELECT public.p12_input_rank(x => 'word'), "
            "public.p12_input_rank(y => 0, x => 1), "
            "public.p12_input_rank(y => 'word', x => 1), "
            "public.p12_input_rank(x => 'word', y => 1::bigint)"
        ) == [["2", "4", "5", "6"]]
        response = cycle(
            connection,
            [parse("SELECT public.p12_input_rank(x => $1)"), frame(b"D", b"S\0"),
             bind((b"word",)), frame(b"E", bytes(5))],
            parameter_description=True,
        )
        assert (b"t", struct.pack("!HI", 1, 1043)) in response, response
        assert (b"D", struct.pack("!Hi1s", 1, 1, b"2")) in response, response
        connection.query(
            "CREATE FUNCTION public.random(min integer, max integer) RETURNS integer "
            "LANGUAGE sql AS $$SELECT 96$$; "
            "CREATE FUNCTION public.random(min text, max text) RETURNS integer "
            "LANGUAGE sql AS $$SELECT 97$$"
        )
        assert connection.query(
            "SELECT random(max => 4, min => 4), random(max => 'a', min => 'b')"
        ) == [["4", "97"]]
        assert connection.query(
            "SELECT random(4, 4), random('a'::text, 'b'::text)"
        ) == [["4", "97"]]
        connection.query("SET search_path TO public, pg_catalog")
        assert connection.query(
            "SELECT random(max => 4, min => 4), random(4, 4), pg_catalog.random(4, 4)"
        ) == [["96", "96", "4"]]
        connection.query("RESET search_path")
        connection.query(
            "CREATE FUNCTION public.pg_promote(wait text) RETURNS boolean "
            "LANGUAGE sql AS $$SELECT true$$"
        )
        assert connection.query(
            "SELECT pg_promote(wait => NULL::boolean), pg_promote(wait => 'stored'::text), "
            "pg_promote('stored'::text)"
        ) == [[None, "t", "t"]]
        for signature in ("", "wait boolean, wait_seconds integer"):
            connection.query(
                f"CREATE FUNCTION public.pg_promote({signature}) RETURNS integer "
                "LANGUAGE sql AS $$SELECT 77$$"
            )
        assert connection.query(
            "SELECT oid, pronargdefaults, proargnames, pg_get_function_arguments(oid) "
            "FROM pg_catalog.pg_proc "
            "WHERE oid = 'pg_catalog.pg_promote(boolean,integer)'::regprocedure::oid"
        ) == [["3436", "2", "{wait,wait_seconds}",
               "wait boolean DEFAULT true, wait_seconds integer DEFAULT 60"]]
        assert connection.query("SELECT pg_promote(NULL::boolean, 1)") == [[None]]
        response = cycle(connection, [parse("SELECT pg_promote()"), frame(b"D", b"S\0")])
        assert response == [
            (b"T", b"\0\1pg_promote\0" + struct.pack("!IhIhih", 0, 0, 16, 1, -1, 0)),
        ], response
        connection.query("SET LOCAL search_path TO public, pg_catalog")
        assert connection.query(
            "SELECT pg_promote(), pg_promote(false, 1), pg_catalog.pg_promote(NULL::boolean, 1)"
        ) == [["77", "77", None]]
        connection.query(
            "CREATE FUNCTION public.pg_drop_replication_slot(slot name) RETURNS integer "
            "LANGUAGE sql AS $$SELECT 78$$"
        )
        assert connection.query(
            "SELECT pg_drop_replication_slot(NULL::name), pg_catalog.pg_drop_replication_slot(NULL::name)"
        ) == [["78", None]]
        connection.query("SET LOCAL search_path TO DEFAULT")
        assert connection.query("SELECT pg_drop_replication_slot(NULL::name)") == [[None]]
        connection.query("ROLLBACK")


def verify_substring_routine_syntax(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("BEGIN")
        connection.query(
            "CREATE FUNCTION public.substring(text, integer, integer) RETURNS text "
            "LANGUAGE sql IMMUTABLE AS $$SELECT 'stored'::text$$"
        )
        connection.query("SET search_path TO public, pg_catalog")
        assert connection.query(
            "SELECT substring('abcdef'::text, 2, 3), "
            "       substring('abcdef' FROM 2 FOR 3), "
            "       substring('abcdef' FOR 3 FROM 2), "
            "       substring('abcdef' FROM 2), "
            "       substring('abcdef' FOR '3'), "
            "       substring('\\x616263'::bytea FROM 2 FOR 1)"
        ) == [["stored", "bcd", "bcd", "bcdef", "abc", "\\x62"]]
        assert connection.query("SELECT * FROM substring('abcdef' FROM 2 FOR 3)") == [["bcd"]]
        connection.query("ROLLBACK")


def verify_regex_substring(port):
    with contextlib.closing(Connection(port)) as connection:
        assert connection.query(
            "SELECT substring('é🦉x' FROM '(🦉)'), substring('book', 'oo'), "
            "       substring('foo' FROM 'foo(bar)?'), substring('foo' FROM '^x'), "
            "       substring('foo' FROM '()'), substring(NULL::text FROM 'x')"
        ) == [["🦉", "oo", None, None, "", None]]
        # cb94cb4124c fixes this multibyte character-class case. The older
        # checkout C binary returned NULL for 'éx'; current PostgreSQL matches.
        assert connection.query(
            "SELECT substring('abc' SIMILAR '%#\"b#\"%' ESCAPE '#'), "
            "       substring('x123y', '%#\"[[:digit:]]+#\"%', '#'), "
            "       substring('a%c' SIMILAR 'a#%c' ESCAPE '#'), "
            "       substring('abc' SIMILAR 'a_c' ESCAPE ''), "
            "       substring('aaaXbbb' SIMILAR '%#\"%#\"%' ESCAPE '#'), "
            "       substring('abc' SIMILAR '%🦉\"b🦉\"%' ESCAPE '🦉'), "
            "       substring('éx' SIMILAR '[é]%' ESCAPE '🦉'), "
            "       substring('é%' SIMILAR '[é]%' ESCAPE '🦉'), "
            "       substring('abc' SIMILAR 'b' ESCAPE ''), "
            "       substring('abc' SIMILAR 'abc' ESCAPE NULL)"
        ) == [["b", "123", "a%c", "abc", "aaaXbbb", "b", "éx", "é%", None, None]]
        for sql, sqlstate in (
            ("SELECT substring('text' FROM '[z-a]')", "2201B"),
            ("SELECT substring('abc' SIMILAR 'abc' ESCAPE 'ab')", "22025"),
            ("SELECT substring('abc' SIMILAR '#\"#\"#\"' ESCAPE '#')", "2200C"),
        ):
            try:
                connection.query(sql)
            except WireError as error:
                assert error.sqlstate == sqlstate, error
            else:
                raise AssertionError(f"invalid substring regular expression was accepted: {sql}")


def verify_repeated_routine_parameters(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query(
            "CREATE FUNCTION public.p12_repeat(a smallint, b integer) "
            "RETURNS integer LANGUAGE sql AS $$SELECT b$$"
        )
        try:
            for sql in ("SELECT p12_repeat($1, $1)",
                        "SELECT public.p12_repeat(a => $1, b => $1)"):
                response = cycle(connection, [parse(sql)])
                assert response == [(b"E", "42P08")], response
                response = cycle(
                    connection, [parse(sql, (21,)), bind((b"7",)), frame(b"E", bytes(5))]
                )
                assert (b"D", struct.pack("!Hi1s", 1, 1, b"7")) in response, response
        finally:
            connection.query("DROP FUNCTION public.p12_repeat(smallint, integer)")


def verify_sql_routine_recursion(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query(
            "CREATE FUNCTION p12_scalar_depth(n integer) RETURNS integer LANGUAGE sql VOLATILE "
            "AS $$SELECT CASE WHEN n = 0 THEN 7 ELSE p12_scalar_depth(n - 1) END$$"
        )
        connection.query(
            "CREATE FUNCTION p12_set_depth(n integer) RETURNS SETOF integer LANGUAGE sql VOLATILE "
            "AS $$SELECT p12_set_depth(n - 1) WHERE n > 0$$"
        )
        for function, expected in (("p12_scalar_depth", [["7"]]), ("p12_set_depth", [])):
            assert connection.query(f"SELECT {function}(3)") == expected
            connection.query("BEGIN")
            connection.query("SAVEPOINT before_recursion")
            for query, sqlstate in (
                (f"SELECT {function}(10000)", "54001"),
                ("SELECT 1", "25P02"),
            ):
                try:
                    connection.query(query)
                except WireError as error:
                    assert error.sqlstate == sqlstate, error
                else:
                    raise AssertionError(f"expected {sqlstate} from {query}")
            connection.query("ROLLBACK TO before_recursion")
            assert connection.query(f"SELECT {function}(3)") == expected
            connection.query("COMMIT")
            connection.query(f"DROP FUNCTION {function}(integer)")


def verify_sql_set_returning_dml(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE TABLE p12_mutations (id integer, label text)")
        connection.query("CREATE TABLE p12_mutation_input (id integer)")
        connection.query("INSERT INTO p12_mutation_input VALUES " + ",".join(f"({i})" for i in range(1, 101)))
        connection.query(
            "CREATE FUNCTION p12_mutate(n integer) RETURNS TABLE(output_id bigint, label text) "
            "LANGUAGE sql VOLATILE AS $$INSERT INTO p12_mutations VALUES (0, 'prior'); "
            f"INSERT INTO p12_mutations SELECT id, '{'x' * 2048}' "
            "FROM p12_mutation_input WHERE id <= n ORDER BY id "
            "RETURNING p12_mutations.id, p12_mutations.label$$"
        )
        connection.query("SET work_mem = '64kB'")
        connection.query("BEGIN")
        execute_one = frame(b"E", b"\0" + struct.pack("!I", 1))
        first = cycle(connection, [parse("SELECT (p12_mutate(100)).output_id"), bind(), execute_one])
        assert first == [(b"D", struct.pack("!Hi1s", 1, 1, b"1"))], first
        assert cycle(connection, [execute_one]) == [(b"D", struct.pack("!Hi1s", 1, 1, b"2"))]
        assert cycle(connection, [frame(b"C", b"P\0")]) == []
        assert connection.query("SELECT count(*) FROM p12_mutations") == [["101"]]
        connection.query("ROLLBACK")
        assert connection.query("SELECT count(*) FROM p12_mutations") == [["0"]]
        connection.query("INSERT INTO p12_mutations VALUES (1, 'a'), (2, 'b')")
        connection.query(
            "CREATE FUNCTION p12_update() RETURNS SETOF bigint LANGUAGE sql "
            "AS $$UPDATE p12_mutations SET id = id + 10 RETURNING id$$"
        )
        assert connection.query("SELECT * FROM p12_update() AS r(id) ORDER BY id") == [["11"], ["12"]]
        connection.query(
            "CREATE FUNCTION p12_delete(n integer) RETURNS SETOF integer LANGUAGE sql "
            "AS $$DELETE FROM p12_mutations WHERE id >= n RETURNING id$$"
        )
        assert connection.query("SELECT p12_delete(20)") == []
        assert connection.query("SELECT p12_delete(12)") == [["12"]]
        assert connection.query("SELECT id FROM p12_mutations") == [["11"]]
        connection.query("CREATE TABLE p12_overflow (id bigint)")
        for result in ("integer", "SETOF integer"):
            connection.query(
                f"CREATE FUNCTION p12_cast_result() RETURNS {result} LANGUAGE sql "
                "AS $$INSERT INTO p12_overflow VALUES (1), (2147483648) RETURNING id$$"
            )
            try:
                connection.query("SELECT p12_cast_result() LIMIT 1")
            except WireError as error:
                assert error.sqlstate == "22003", error
            else:
                raise AssertionError(f"LIMIT hid an out-of-range {result} RETURNING value")
            assert connection.query("SELECT count(*) FROM p12_overflow") == [["0"]]
            connection.query("DROP FUNCTION p12_cast_result()")
        connection.query("DROP TABLE p12_overflow")
        connection.query("DROP FUNCTION p12_delete(integer), p12_update()")
        connection.query("DROP FUNCTION p12_mutate(integer)")
        connection.query("DROP TABLE p12_mutations")
        connection.query("DROP TABLE p12_mutation_input")


def verify_plpgsql_control_labels(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query(
            "DO $$<<body>> DECLARE n int := 0; BEGIN "
            "<<outer>> FOR i IN 1..4 LOOP "
            "LOOP CONTINUE outer WHEN i = 2; EXIT outer WHEN i = 4; EXIT; END LOOP; "
            "n := n * 10 + i; END LOOP outer; "
            "IF n <> 13 OR NOT FOUND THEN RAISE 'wrong nested loop result'; END IF; "
            "EXIT body; RAISE 'missed block exit'; END body$$"
        )
        connection.query(
            'DO $$DECLARE n int := 0; BEGIN <<"Scope">> WHILE n < 2 LOOP '
            '<<"Scope">> BEGIN n := n + 1; EXIT "Scope"; RAISE \'missed inner block exit\'; '
            'END "Scope"; EXIT "Scope" WHEN n = 2; END LOOP "Scope"; '
            "IF n <> 2 THEN RAISE 'label did not shadow'; END IF; END$$"
        )
        connection.query("CREATE TABLE p12_label_exit_writes (id integer)")
        connection.query(
            "DO $$<<body>> BEGIN INSERT INTO p12_label_exit_writes VALUES (1); "
            "EXIT body; EXCEPTION WHEN others THEN NULL; END body$$"
        )
        assert connection.query("SELECT id FROM p12_label_exit_writes") == [["1"]]
        connection.query("DROP TABLE p12_label_exit_writes")
        connection.query(
            'DO $$BEGIN <<"when">> LOOP EXIT "when" WHEN true; END LOOP "when"; END$$'
        )
        for body in (
            "BEGIN LOOP EXIT absent; END LOOP; END",
            "<<b>> BEGIN LOOP CONTINUE b; END LOOP; END b",
            "<<l>> BEGIN NULL; END different",
            "BEGIN LOOP EXIT; END LOOP absent; END",
            "BEGIN LOOP <<l>> NULL; END LOOP; END",
            "BEGIN <<if>> LOOP EXIT; END LOOP; END",
            'BEGIN <<"if">> LOOP EXIT if; END LOOP; END',
            'BEGIN <<"if">> LOOP EXIT; END LOOP if; END',
        ):
            try:
                connection.query(f"DO $$ {body} $$")
            except WireError as error:
                assert error.sqlstate == "42601", (body, error)
            else:
                raise AssertionError(f"expected invalid PL/pgSQL label to fail: {body}")


def verify_plpgsql_qualified_reads(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query(
            "CREATE FUNCTION p12_qualified_reads(n int) RETURNS int LANGUAGE plpgsql AS $$"
            "<<scope>> DECLARE x int := n; BEGIN "
            "<<scope>> DECLARE y int := scope.x; BEGIN "
            "DECLARE x int := 100; BEGIN "
            "RETURN scope.x + p12_qualified_reads.n + x + y; "
            "END; END scope; END scope; $$"
        )
        assert connection.query("SELECT p12_qualified_reads(3)") == [["109"]]
        connection.query("DROP FUNCTION p12_qualified_reads(int)")
        connection.query(
            "DO $$ <<b>> BEGIN "
            "<<series>> FOR i IN 1..3 LOOP "
            "DECLARE i int := 8; BEGIN "
            "IF series.i IS NULL OR series.i >= i THEN RAISE 'wrong loop binding'; END IF; "
            "END; END LOOP series; "
            "RAISE EXCEPTION 'handled'; "
            "EXCEPTION WHEN raise_exception THEN "
            "IF b.sqlstate IS NULL OR b.sqlstate <> 'P0001' OR "
            "b.sqlerrm IS NULL OR b.sqlerrm <> 'handled' "
            "THEN RAISE 'wrong exception binding'; END IF; END b; $$"
        )


def verify_plpgsql_qualified_targets(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE TABLE p12_qualified_target_values (id int)")
        connection.query(
            "CREATE FUNCTION p12_qualified_targets(n int) RETURNS int LANGUAGE plpgsql AS $$"
            "<<outer_scope>> DECLARE x int := 0; status text; BEGIN "
            "<<outer_scope>> DECLARE x int := 100; BEGIN "
            "outer_scope.x := outer_scope.x + 1; "
            "p12_qualified_targets.n := n + outer_scope.x; "
            "<<series>> FOR i IN 1..2 LOOP series.i := series.i + 10; END LOOP series; "
            "END outer_scope; "
            "SELECT $1 INTO outer_scope.x; "
            "EXECUTE 'SELECT $1 + 1' INTO outer_scope.x USING x; "
            "INSERT INTO p12_qualified_target_values VALUES (x + 1) "
            "RETURNING id INTO outer_scope.x; "
            "BEGIN RAISE EXCEPTION 'handled'; EXCEPTION WHEN raise_exception THEN "
            "GET STACKED DIAGNOSTICS outer_scope.status = RETURNED_SQLSTATE; END; "
            "IF status IS NULL OR status <> 'P0001' THEN RAISE 'wrong status'; END IF; "
            "RETURN x; END outer_scope; $$"
        )
        assert connection.query("SELECT p12_qualified_targets(3)") == [["106"]]
        connection.query("DROP FUNCTION p12_qualified_targets(int)")
        connection.query(
            "DO $$ <<strict>> DECLARE x int := 0; BEGIN "
            "<<get>> DECLARE y int := 0; BEGIN "
            "<<exception>> DECLARE z int := 0; BEGIN "
            "get.y := 1; exception.z := 2; "
            "SELECT y + z INTO strict.x; "
            "EXECUTE 'SELECT $1 + 1' INTO STRICT strict.x USING strict.x; "
            "INSERT INTO p12_qualified_target_values VALUES (strict.x + 1) "
            "RETURNING id INTO strict.x; "
            "IF strict.x IS NULL OR strict.x <> 5 THEN RAISE 'wrong targets'; END IF; "
            "END exception; END get; END strict; $$"
        )
        connection.query("DROP TABLE p12_qualified_target_values")
        connection.query(
            "DO $$ BEGIN inline_code_block.found := true; "
            "IF NOT inline_code_block.found THEN RAISE 'wrong FOUND'; END IF; END $$"
        )
        connection.query(
            'DO $$ <<"if">> DECLARE x int; BEGIN "if".x := 1; '
            'SELECT x + 1 INTO "if".x; '
            "IF x IS NULL OR x <> 2 THEN RAISE 'wrong quoted target'; END IF; "
            'END "if" $$'
        )
        for body, sqlstate in (
            ("DECLARE x int; BEGIN absent.x := 1; END", "42601"),
            ('<<"if">> DECLARE x int; BEGIN if.x := 1; END "if"', "42601"),
            ('<<"if">> DECLARE x int; BEGIN SELECT 1 INTO if.x; END "if"', "42601"),
            ("<<b>> BEGIN RAISE 'caught'; EXCEPTION WHEN others THEN "
             "b.sqlstate := '00000'; END b", "22005"),
            ("BEGIN EXIT inline_code_block; RAISE 'missed EXIT'; END", "2F005"),
            ("BEGIN LOOP CONTINUE inline_code_block; END LOOP; END", "42601"),
        ):
            try:
                connection.query(f"DO $$ {body} $$")
            except WireError as error:
                assert error.sqlstate == sqlstate, (body, error)
            else:
                raise AssertionError(f"expected invalid qualified target to fail: {body}")


def verify_plpgsql_positional_targets(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE TABLE p12_positional_target_values (id int)")
        connection.query(
            "CREATE FUNCTION p12_positional_targets(n int, int) RETURNS int LANGUAGE plpgsql AS $$"
            "BEGIN "
            "$1 := n + $2; "
            "SELECT n + 1, n + 2 INTO $1, $2; "
            "EXECUTE 'SELECT $1 + 1' INTO $2 USING $2; "
            "INSERT INTO p12_positional_target_values VALUES (n + $2) RETURNING id INTO $1; "
            "RETURN n * 100 + $1 + $2; END $$"
        )
        assert connection.query("SELECT p12_positional_targets(2, 3)") == [["1422"]]
        connection.query("DROP FUNCTION p12_positional_targets(int, int)")
        connection.query(
            'CREATE FUNCTION p12_argument_alias_dml("$2" int) RETURNS int LANGUAGE plpgsql AS $$ '
            'BEGIN $2 := $2 + 1; '
            "EXECUTE 'INSERT INTO p12_positional_target_values VALUES (4) RETURNING id' INTO $2; "
            'IF $1 IS DISTINCT FROM 4 THEN RAISE \'wrong slot without USING\'; END IF; '
            "EXECUTE 'INSERT INTO p12_positional_target_values VALUES ($1) RETURNING id' "
            'INTO $1 USING $2 + 1; '
            'RETURN $1 + $2 + p12_argument_alias_dml."$2"; END $$'
        )
        assert connection.query("SELECT p12_argument_alias_dml(2)") == [["15"]]
        connection.query("DROP FUNCTION p12_argument_alias_dml(int)")
        connection.query("DROP TABLE p12_positional_target_values")
        connection.query(
            'CREATE FUNCTION p12_quoted_alias(int) RETURNS int LANGUAGE plpgsql AS $$ BEGIN '
            '"$1" := 7; p12_quoted_alias."$1" := "$1" + 1; '
            'DECLARE "$1" int := 30; "$01" int; BEGIN '
            '$1 := "$1" + 2; $01 := 3; '
            'IF $1 + "$1" + "$01" + p12_quoted_alias."$1" IS DISTINCT FROM 75 '
            "THEN RAISE 'wrong argument alias'; END IF; "
            'END; RETURN "$1"; END $$'
        )
        assert connection.query("SELECT p12_quoted_alias(0)") == [["8"]]
        connection.query("DROP FUNCTION p12_quoted_alias(int)")
        for arguments in ('"$1" int', '"$2" int, int', 'int, "$1" int'):
            try:
                connection.query(
                    f"CREATE FUNCTION p12_duplicate_alias({arguments}) RETURNS int "
                    "LANGUAGE plpgsql AS $$ BEGIN RETURN 0; END $$"
                )
            except WireError as error:
                assert error.sqlstate == "42P13", (arguments, error)
            else:
                raise AssertionError(f"expected duplicate argument alias to fail: {arguments}")
        for target in ("$2", "$01"):
            try:
                connection.query(
                    "CREATE FUNCTION p12_bad_positional_target(int) RETURNS int LANGUAGE plpgsql AS $$ "
                    f"BEGIN {target} := 1; RETURN $1; END $$"
                )
            except WireError as error:
                assert error.sqlstate == "42601", (target, error)
            else:
                raise AssertionError(f"expected invalid positional target to fail: {target}")


def verify_plpgsql_integer_for(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query(
            "DO $$DECLARE i integer := 7; total integer := 0; BEGIN "
            "PERFORM 1; FOR i IN REVERSE i..1 BY 2 LOOP "
            "IF i = 7 AND NOT FOUND THEN RAISE 'FOUND changed on loop entry'; END IF; "
            "CONTINUE WHEN i = 3; total := total + i; i := 99; "
            "PERFORM 1 WHERE false; END LOOP; "
            "IF total <> 13 OR i <> 7 OR NOT FOUND THEN RAISE 'wrong loop result'; END IF; "
            "FOR i IN 2..1 LOOP RAISE 'empty loop executed'; END LOOP; "
            "IF FOUND THEN RAISE 'empty loop set FOUND'; END IF; "
            "FOR i IN 1..5 LOOP EXIT WHEN i = 2; total := total + i; END LOOP; "
            "IF total <> 14 OR NOT FOUND THEN RAISE 'wrong EXIT result'; END IF; END$$"
        )
        connection.query(
            "DO $$DECLARE visits integer := 0; BEGIN "
            "FOR i IN 2147483647..2147483647 BY 2 LOOP visits := visits + 1; END LOOP; "
            "FOR i IN REVERSE -2147483648..-2147483648 BY 2 LOOP visits := visits + 1; END LOOP; "
            "IF visits <> 2 THEN RAISE 'integer overflow looped'; END IF; END$$"
        )
        connection.query("CREATE SEQUENCE p12_for_bounds")
        connection.query(
            "DO $$BEGIN FOR i IN nextval('p12_for_bounds')..nextval('p12_for_bounds') "
            "BY nextval('p12_for_bounds') LOOP "
            "IF i <> 1 THEN RAISE 'bounds evaluated out of order'; END IF; END LOOP; "
            "IF NOT FOUND THEN RAISE 'bounds skipped loop'; END IF; END$$"
        )
        assert connection.query("SELECT currval('p12_for_bounds')") == [["3"]]
        connection.query("DROP SEQUENCE p12_for_bounds")
        for bounds, sqlstate in (
            ("NULL..2", "22004"),
            ("1..NULL", "22004"),
            ("1..2 BY NULL", "22004"),
            ("1..2 BY 0", "22023"),
            ("1..2 BY -1", "22023"),
            ("1..2147483648::bigint", "22003"),
        ):
            try:
                connection.query(f"DO $$BEGIN FOR i IN {bounds} LOOP NULL; END LOOP; END$$")
            except WireError as error:
                assert error.sqlstate == sqlstate, (bounds, error)
            else:
                raise AssertionError(f"expected integer FOR bounds to fail: {bounds}")
        connection.query("SET statement_timeout = '100ms'")
        try:
            connection.query("DO $$BEGIN FOR i IN 1..2147483647 LOOP NULL; END LOOP; END$$")
        except WireError as error:
            assert error.sqlstate == "57014", error
        else:
            raise AssertionError("expected statement timeout in integer FOR")
        finally:
            connection.query("RESET statement_timeout")
        assert connection.query("SELECT 1") == [["1"]]


def verify_plpgsql_scalar_routines(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query(
            "DO $$DECLARE v integer := 1; BEGIN WHILE v < 3 LOOP "
            "v := v + 1; END LOOP; IF v <> 3 THEN RAISE 'unexpected value %', v; END IF; END$$"
        )
        connection.query(
            "CREATE FUNCTION p12_plpgsql(n integer) RETURNS integer LANGUAGE plpgsql AS "
            "$$DECLARE x integer := n; BEGIN LOOP x := x + 1; EXIT WHEN x >= 3; END LOOP; "
            "PERFORM 1 WHERE x = 3; IF FOUND THEN SELECT 4 INTO STRICT x; "
            "ELSIF x > 3 THEN x := x + 5; ELSE RAISE 'not found'; END IF; RETURN x; END$$"
        )
        assert connection.query("SELECT p12_plpgsql(1), p12_plpgsql(7)") == [["4", "13"]]
        connection.query(
            "CREATE FUNCTION p12_nested_control(n integer) RETURNS integer LANGUAGE plpgsql AS "
            "$$DECLARE x integer := 0; BEGIN LOOP LOOP x := p12_plpgsql(n); EXIT; END LOOP; "
            "x := x + 1; EXIT; END LOOP; RETURN x; END$$"
        )
        assert connection.query("SELECT p12_nested_control(1), p12_nested_control(7)") == [["5", "14"]]
        connection.query(
            "CREATE FUNCTION p12_plpgsql_dynamic(n integer) RETURNS integer LANGUAGE plpgsql AS "
            "$$BEGIN PERFORM 1 WHERE false; EXECUTE 'SELECT $1 + 1' INTO n USING n; "
            "IF FOUND THEN RAISE 'EXECUTE changed FOUND'; END IF; RETURN $1; END$$"
        )
        assert connection.query("SELECT p12_plpgsql_dynamic(7)") == [["8"]]
        connection.query(
            "CREATE FUNCTION p12_plpgsql_qualified(n integer) RETURNS integer LANGUAGE plpgsql AS "
            "$$DECLARE n integer := 1; BEGIN RETURN n + p12_plpgsql_qualified.n; END$$"
        )
        assert connection.query("SELECT p12_plpgsql_qualified(7)") == [["8"]]
        connection.query(
            "CREATE FUNCTION p12_plpgsql_loop_shadow(n integer) RETURNS bigint LANGUAGE plpgsql AS "
            "$$DECLARE i integer := n; total bigint := 0; BEGIN "
            "WHILE i < n + 2 LOOP i := i + 1; "
            "DECLARE i bigint := 10; BEGIN "
            "WHILE i > 8 LOOP i := i - 1; total := total + i; END LOOP; END; "
            "total := total + i; END LOOP; RETURN total; END$$"
        )
        assert connection.query(
            "SELECT p12_plpgsql_loop_shadow(1), p12_plpgsql_loop_shadow(6), p12_plpgsql_loop_shadow(NULL)"
        ) == [["39", "49", "0"]]
        connection.query("CREATE TABLE p12_plpgsql_values (n integer)")
        connection.query("INSERT INTO p12_plpgsql_values VALUES (1),(2),(3)")
        connection.query(
            "CREATE FUNCTION p12_plpgsql_subquery() RETURNS bigint LANGUAGE plpgsql STABLE AS "
            "$$DECLARE result bigint := (SELECT count(*) FROM p12_plpgsql_values); "
            "BEGIN RETURN result + (SELECT max(n) FROM p12_plpgsql_values); END$$"
        )
        assert connection.query("SELECT p12_plpgsql_subquery()") == [["6"]]
        connection.query("CREATE SEQUENCE p12_plpgsql_seq")
        connection.query(
            "DO $$DECLARE first_value bigint; BEGIN EXECUTE "
            "'SELECT nextval(''p12_plpgsql_seq'') FROM p12_plpgsql_values' INTO first_value; "
            "IF first_value <> 1 THEN RAISE 'wrong first value'; END IF; END$$"
        )
        assert connection.query("SELECT currval('p12_plpgsql_seq')") == [["3"]]
        for sql, sqlstate in (
            ("DO $$DECLARE n integer; BEGIN n := true; END$$", "22P02"),
            ("DO $$BEGIN EXECUTE 'SELEC' USING 1 / 0; END$$", "22012"),
            (
                "CREATE FUNCTION p12_invalid() RETURNS integer LANGUAGE plpgsql AS "
                "$$BEGIN IF false THEN missing := 1; END IF; RETURN 2; END$$",
                "42601",
            ),
            (
                "CREATE FUNCTION p12_invalid() RETURNS integer LANGUAGE plpgsql AS $$BEGIN RETURN; END$$",
                "42601",
            ),
        ):
            try:
                connection.query(sql)
            except WireError as error:
                assert error.sqlstate == sqlstate, error
            else:
                raise AssertionError(f"expected PL/pgSQL to reject {sql}")
        connection.query(
            "CREATE FUNCTION p12_plpgsql_raise(n integer) RETURNS integer LANGUAGE plpgsql AS "
            "$$BEGIN RAISE SQLSTATE '22012' USING MESSAGE = 'value ' || n::text; END$$"
        )
        try:
            connection.query("SELECT p12_plpgsql_raise(7)")
        except WireError as error:
            assert error.sqlstate == "22012" and "value 7" in str(error), error
        else:
            raise AssertionError("expected the PL/pgSQL error")
        assert connection.query("SELECT p12_plpgsql_dynamic(8)") == [["9"]]
        connection.query("DROP FUNCTION p12_nested_control(integer)")
        connection.query(
            "DROP FUNCTION p12_plpgsql(integer), p12_plpgsql_dynamic(integer), "
            "p12_plpgsql_raise(integer), p12_plpgsql_subquery(), p12_plpgsql_qualified(integer)"
        )
        connection.query("DROP SEQUENCE p12_plpgsql_seq")
        connection.query("DROP TABLE p12_plpgsql_values")


def verify_plpgsql_first_call_validation(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("SET check_function_bodies = off")
        connection.query("BEGIN")
        connection.query(
            "CREATE FUNCTION p12_invalid_cached() RETURNS integer LANGUAGE plpgsql AS "
            "$$BEGIN IF false THEN missing := 1; END IF; RETURN 2; END$$"
        )
        connection.query("SAVEPOINT before_invalid_call")
        for _ in range(2):
            try:
                connection.query("SELECT p12_invalid_cached()")
            except WireError as error:
                assert error.sqlstate == "42601", error
            else:
                raise AssertionError("invalid procedural body became executable")
            connection.query("ROLLBACK TO SAVEPOINT before_invalid_call")
        connection.query("RELEASE SAVEPOINT before_invalid_call")
        connection.query(
            "CREATE OR REPLACE FUNCTION p12_invalid_cached() RETURNS integer "
            "LANGUAGE plpgsql AS $$BEGIN RETURN 3; END$$"
        )
        assert connection.query("SELECT p12_invalid_cached(), p12_invalid_cached()") == [["3", "3"]]
        connection.query("ROLLBACK")


def verify_plpgsql_exception_routines(port):
    with contextlib.closing(Connection(port)) as connection:
        connection.query("CREATE TABLE p12_exc_rows (id integer PRIMARY KEY)")
        connection.query(
            "CREATE FUNCTION p12_exception() RETURNS text LANGUAGE plpgsql AS $$"
            "DECLARE caught text; original text; BEGIN "
            "BEGIN EXECUTE 'INSERT INTO p12_exc_rows VALUES ($1)' USING 1; "
            "EXECUTE 'INSERT INTO p12_exc_rows VALUES ($1)' USING 1; "
            "EXCEPTION WHEN integrity_constraint_violation THEN "
            "GET STACKED DIAGNOSTICS caught = RETURNED_SQLSTATE, original = MESSAGE_TEXT; "
            "IF caught <> SQLSTATE OR original <> SQLERRM THEN RAISE 'wrong diagnostics'; END IF; "
            "END; EXECUTE 'INSERT INTO p12_exc_rows VALUES ($1)' USING 2; RETURN caught; END$$"
        )
        connection.query("BEGIN")
        assert connection.query("SELECT p12_exception()") == [["23505"]]
        assert connection.query("SELECT id FROM p12_exc_rows") == [["2"]]
        connection.query("ROLLBACK")
        assert connection.query("SELECT id FROM p12_exc_rows") == []

        assert connection.query("SELECT p12_exception()") == [["23505"]]
        connection.query(
            "CREATE FUNCTION p12_nested_exception() RETURNS text LANGUAGE plpgsql AS $$"
            "BEGIN BEGIN BEGIN EXECUTE 'INSERT INTO p12_exc_rows VALUES ($1)' USING 3; "
            "RAISE SQLSTATE '22012' USING MESSAGE = 'inner'; "
            "EXCEPTION WHEN division_by_zero THEN RAISE; END; "
            "EXCEPTION WHEN SQLSTATE '22000' THEN RETURN SQLSTATE || ':' || SQLERRM; END; "
            "RETURN 'missing'; END$$"
        )
        assert connection.query("SELECT p12_nested_exception()") == [["22012:inner"]]
        assert connection.query("SELECT id FROM p12_exc_rows") == [["2"]]
        connection.query(
            "CREATE FUNCTION p12_found() RETURNS boolean LANGUAGE plpgsql AS $$"
            "DECLARE result integer; BEGIN FOUND := true; "
            "BEGIN SELECT 1 INTO STRICT result WHERE false; "
            "EXCEPTION WHEN no_data_found THEN RETURN FOUND; END; RETURN true; END$$"
        )
        assert connection.query("SELECT p12_found()") == [["f"]]
        try:
            connection.query(
                "DO $$BEGIN RAISE 'caught'; EXCEPTION WHEN OTHERS THEN SQLSTATE := '00000'; END$$"
            )
        except WireError as error:
            assert error.sqlstate == "22005", error
        else:
            raise AssertionError("exception diagnostic variable was assignable")
        connection.query("DROP FUNCTION p12_exception(), p12_nested_exception(), p12_found()")
        connection.query("DROP TABLE p12_exc_rows")


def main(server_log=None):
    server = OwnedLisp()
    try:
        server.start()
        verify_scalar_sql_routine_transactions(server.port)
        verify_cached_scalar_sql_replacement(server.port)
        verify_scalar_evaluator_portal_slices(server)
        verify_suspended_ordered_index_snapshot(server.port)
        verify_unbounded_index_costs_heap_order(server.port)
        verify_prepared_routine_overload_dependencies(server.port)
        verify_prepared_native_routine_binding(server.port)
        verify_prepared_record_routine_binding(server.port)
        verify_prepared_routine_result_description(server.port)
        verify_procedure_catalog(server.port)
        verify_json_procedure_catalog(server.port)
        verify_json_constructor_catalog(server.port)
        verify_mixed_native_variadic_calls(server.port)
        verify_aggregate_and_stored_overloads(server.port)
        verify_count_overloads(server.port)
        verify_window_ranking_overloads(server.port)
        verify_native_required_arguments(server.port)
        verify_native_typed_variadic_overload(server.port)
        verify_json_native_defaults(server.port)
        verify_routine_array_types(server.port)
        verify_varbit_columns(server.port)
        verify_fixed_bit_columns(server.port)
        verify_bit_indexes(server.port, check_plans=True)
        verify_sql_format(server.port)
        verify_unicode_normalization(server.port)
        verify_clock_extract(server.port)
        verify_date_extract(server.port)
        verify_interval_extract(server.port)
        verify_timestamp_extract(server.port)
        verify_system_user(server.port)
        verify_at_timezone(server.port)
        verify_pg_typeof(server.port)
        verify_bit_btree_procedures(server.port)
        verify_bit_btree_operators(server.port)
        verify_bit_inspection_routines(server.port)
        verify_function_visibility(server.port)
        verify_integer_comparison_catalog(server.port)
        verify_integer_btree_support(server.port)
        verify_function_result_catalog(server.port)
        create_durable_plpgsql_routine(server.port)
        create_session_bound_routine_default(server.port)
        verify_session_bound_routine_default(server.port)
        create_durable_routine_expressions(server.port)
        create_routine_argument_default_dependencies(server.port)
        create_routine_bound_views(server.port)
        verify_and_commit_language_acl(server.port)
        verify_language_delegation_login(server.port)
        with contextlib.closing(Connection(server.port)) as connection:
            create_native_call_definitions(connection)
        server.stop(immediate=True)
        server.start()
        with contextlib.closing(Connection(server.port)) as connection:
            verify_persisted_language_acl(connection)
            verify_native_call_definitions(connection)
            connection.query("DROP VIEW " + ", ".join(name for name, *_ in NATIVE_CALL_VIEWS))
            connection.query(
                "DROP FUNCTION public.count(integer), public.count(), public.row_number(), "
                "public.sum(bigint), public.string_agg(integer, integer), "
                + ", ".join(f"{name}()" for name, *_ in NATIVE_CALL_ROUTINES)
            )
            connection.query("DROP TABLE p12_native_call_input")
        verify_recovered_scalar_sql_routine(server.port)
        verify_routine_array_types(server.port, recovered=True)
        verify_varbit_columns(server.port, recovered=True)
        verify_fixed_bit_columns(server.port, recovered=True)
        verify_bit_indexes(server.port, recovered=True)
        verify_session_bound_routine_default(server.port)
        verify_recovered_plpgsql_routine(server.port)
        verify_routine_argument_default_dependencies(server.port)
        verify_routine_bound_views(server.port)
        verify_recovered_routine_expressions(server.port, logical_bootstrap=True)
        verify_sql_routine_dml(server.port)
        verify_sql_set_routines(server.port)
        verify_builtin_and_stored_routine_overloads(server.port)
        verify_drop_builtin_shadow(server.port)
        verify_sequence_used_by_routine_default(server.port)
        verify_routine_comment_replacement_race(server.port)
        verify_sequence_drop_races_with_regclass_default(server.port)
        verify_table_drop_races_with_regclass_default(server.port)
        verify_regclass_cascade_races_with_routine_default(server.port)
        verify_regclass_cascade_recovery(server)
        verify_routine_index_omission_recovery(server)
        verify_view_native_binding(server.port)
        verify_view_set_routine_binding(server.port)
        verify_spilled_from_routine_materialization(server.port)
        verify_view_from_routine_materialization(server.port)
        verify_recovered_sequence_cascade(server)
        verify_sequence_cascade_preserves_late_defaults(server.port)
        verify_stored_routine_input_ranking(server.port)
        verify_substring_routine_syntax(server.port)
        verify_regex_substring(server.port)
        verify_repeated_routine_parameters(server.port)
        verify_sql_routine_recursion(server.port)
        verify_sql_set_returning_dml(server.port)
        verify_plpgsql_scalar_routines(server.port)
        verify_plpgsql_integer_for(server.port)
        verify_plpgsql_control_labels(server.port)
        verify_plpgsql_qualified_reads(server.port)
        verify_plpgsql_qualified_targets(server.port)
        verify_plpgsql_positional_targets(server.port)
        verify_plpgsql_first_call_validation(server.port)
        verify_plpgsql_exception_routines(server.port)
        verify_create(server)
        verify_drop(server)
        verify_indexes(server)
        verify_constraint_indexes(server)
        with contextlib.closing(Connection(server.port)) as connection:
            verify_column_addition(connection)
            verify_column_drop(connection)
            verify_rewrite_integer_inputs(connection)
            verify_column_type_rewrite(connection)
            verify_multilevel_rewrite(connection)
            verify_column_type_rewrite_invalid_index(connection)
            verify_column_type_rewrite_failure(server, connection, "cancel", "57014")
            verify_column_type_rewrite_failure(server, connection, "index_cancel", "57014")
            verify_column_type_rewrite_failure(server, connection, "scratch", "58030")
            verify_implicit_catalog_block(connection)
            verify_expression_index(connection)
            verify_expression_index_plan(connection)
            verify_partial_range_index(connection)
            verify_expression_index_rebind(server, connection)
        verify_column_validation_waits(server)
        verify_new_logical_interest(server)
        verify_first_slot_activation_during_ddl(server)
        verify_net_zero_ddl_slot_admission(server)
        verify_apply_requires_schema_contract(server)
        verify_commit_dependency_races(server)
        verify_legacy_slot_noops(server)
        verify_sequence_default_bootstrap(server.port)
        verify_view_logical_ddl_rejected(server)
        verify_view_transaction_visibility(server.port)
        verify_view_read_only_and_acyclic(server.port)
        verify_view_definition_context(server.port, create=True)
        verify_whole_row_view_definition(server.port, create=True)
        verify_view_sequence_dependencies(server.port, create=True, race=True)
        verify_view_nonsequence_dependencies(server.port, create=True, race=True)
        verify_view_sequence_portal_identity(server.port)
        verify_view_replacement_contract(server.port)
        verify_view_portal_during_replacement(server.port)
        verify_bounded_view_sort(server.port)
        verify_ordered_catalog_capture(server)
        transactional_birth = verify_transactional_slot_handshake(server)
        role_grants = verify_role_membership_commit(server)
        server.stop(immediate=True)
        server.start()
        verify_catalog_capture_records(server)
        verify_view_definition_context(server.port)
        with contextlib.closing(Connection(server.port)) as connection:
            assert committed_role_memberships(connection) == role_grants
            assert connection.query(
                "SELECT rolinherit FROM pg_roles WHERE rolname = 'p13_replay_member'"
            ) == [["f"]]
            assert connection.query(
                "SELECT plugin,confirmed_flush_lsn FROM pg_replication_slots "
                "WHERE slot_name='transactional_slot'"
            ) == [["pg_lisp_transactional", transactional_birth]]
            connection.query("SELECT pg_drop_replication_slot('catalog_capture')")
            verify_committed(connection)
            verify_committed_index(connection)
            verify_committed_constraints(connection)
            verify_restored_column_addition(connection)
            verify_restored_column_drop(connection)
            verify_restored_column_type_rewrite(connection)
            verify_restored_multilevel_rewrite(connection)
            verify_restored_expression_index(connection)
            assert connection.query("SELECT id FROM implicit_heap") == [["9"]]
            absent(connection, "implicit_abort")
        verify_role_membership_write_boundary(server)
        verify_transactional_slot_resume(server, transactional_birth)
        verify_crash_boundary(server, "after-page-images", "uncommitted_heap", False)
        verify_crash_boundary(
            server, "after-catalog-transaction-wal-flush", "durable_heap", True
        )
        verify_expression_index_crash_boundaries(server)
        verify_view_crash_boundaries(server)
        verify_whole_row_view_definition(server.port)
        verify_view_sequence_dependencies(server.port)
        verify_view_nonsequence_dependencies(server.port)
        verify_joined_view_definition(server)
        verify_ordered_view_definition(server)
        verify_grouped_view_definition(server)
        verify_union_view_definition(server)
        verify_cte_view_definition(server)
        verify_derived_view_definition(server)
        verify_lateral_view_definition(server)
        verify_sublink_view_definition(server)
        verify_window_view_definition(server)
        verify_set_returning_view_definition(server)
        verify_variadic_view_definition(server)
        verify_view_definition_by_name(server)
        verify_logical_column_type_rewrite()
    finally:
        try:
            server.stop()
        finally:
            if server_log is not None and (server.root / "server.log").is_file():
                shutil.copyfile(server.root / "server.log", server_log)
            shutil.rmtree(server.root)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server-log", type=Path, help="save the disposable server log before cleanup")
    main(parser.parse_args().server_log)
