"""Verify no-lock catalog invalidation against a disposable SQL server."""

import argparse
from datetime import date
from uuid import uuid4

import psycopg
from psycopg import sql
from psycopg.pq import TransactionStatus


def verify_prepared_definition(reader, writer, lookup_name, refresh_name):
    writer.execute(sql.SQL("INSERT INTO {} VALUES (1), (2)").format(sql.Identifier(lookup_name)))
    reader.execute("SET datestyle TO 'ISO, MDY'")
    reader.execute("BEGIN")
    query = sql.SQL("SELECT {}::regclass::oid, DATE '01/02/2003'")
    refresh = sql.SQL("SELECT * FROM {}").format(sql.Identifier(refresh_name))

    def prepared_row(reference):
        return reader.execute(query.format(sql.Literal(reference)), prepare=True).fetchone()

    oid, parsed_date = prepared_row(lookup_name)
    assert parsed_date == date(2003, 1, 2)
    references = (lookup_name, str(oid))
    assert prepared_row(str(oid)) == (oid, parsed_date)
    integer_cast = query.format(sql.SQL(str(int(oid))))
    assert reader.execute(integer_cast, prepare=True).fetchone() == (oid, parsed_date)
    reader.execute("SET datestyle TO 'ISO, DMY'")
    writer.execute(sql.SQL("ALTER TABLE {} ADD COLUMN other integer").format(sql.Identifier(refresh_name)))
    reader.execute(refresh, prepare=False)
    for reference in references:
        assert prepared_row(reference) == (oid, parsed_date), ("unrelated DDL", reference)
    writer.execute(sql.SQL("ALTER TABLE {} ADD COLUMN changed integer").format(sql.Identifier(lookup_name)))
    for reference in references:
        assert prepared_row(reference) == (oid, parsed_date), ("early invalidation", reference)
    reader.execute(refresh, prepare=False)
    for reference in references:
        assert prepared_row(reference) == (oid, date(2003, 2, 1)), ("stale coercion", reference)
    for operation, style, expected in (
        ("ALTER TABLE {} SET (autovacuum_enabled = false)", "MDY", date(2003, 1, 2)),
        ("ANALYZE {}", "DMY", date(2003, 2, 1)),
        ("ANALYZE {}", "MDY", date(2003, 2, 1)),
    ):
        reader.execute(sql.SQL("SET datestyle TO {}").format(sql.Literal(f"ISO, {style}")))
        writer.execute(sql.SQL(operation).format(sql.Identifier(lookup_name)))
        reader.execute(refresh, prepare=False)
        for reference in references:
            assert prepared_row(reference) == (oid, expected), (operation, reference)
        assert reader.execute(integer_cast, prepare=True).fetchone() == (oid, parsed_date)
    index = sql.Identifier(lookup_name + "_idx")
    relation = sql.Identifier(lookup_name)
    for operation, style, expected in (
        (sql.SQL("CREATE INDEX {} ON {} (id)").format(index, relation), "MDY", date(2003, 1, 2)),
        (sql.SQL("DROP INDEX {}").format(index), "DMY", date(2003, 2, 1)),
    ):
        reader.execute(sql.SQL("SET datestyle TO {}").format(sql.Literal(f"ISO, {style}")))
        reader.execute(operation)
        for reference in references:
            assert prepared_row(reference) == (oid, expected), (operation, reference)
    truncate = sql.SQL("TRUNCATE TABLE {}").format(relation)
    for style in ("MDY", "DMY"):
        reader.execute(sql.SQL("SET datestyle TO {}").format(sql.Literal(f"ISO, {style}")))
        reader.execute(truncate, prepare=False)
        for reference in references:
            assert prepared_row(reference) == (oid, parsed_date), ("local TRUNCATE", style, reference)
    reader.execute("COMMIT")
    for reference in references:
        assert prepared_row(reference) == (oid, date(2003, 2, 1)), ("TRUNCATE commit", reference)


def verify_numeric_sequence(reader, writer, sequence, refresh_name):
    oid = writer.execute("SELECT to_regclass(%s::text)::oid", (sequence,)).fetchone()[0]
    query = sql.SQL("SELECT {}::regclass::oid, DATE '01/02/2003'").format(sql.Literal(str(oid)))
    reader.execute("SET datestyle TO 'ISO, MDY'")
    reader.execute("BEGIN")

    def prepared_row():
        return reader.execute(query, prepare=True).fetchone()

    assert prepared_row() == (oid, date(2003, 1, 2))
    reader.execute("SET datestyle TO 'ISO, DMY'")
    writer.execute("SELECT nextval(%s::regclass)", (sequence,))
    refresh = sql.SQL("SELECT * FROM {}").format(sql.Identifier(refresh_name))
    reader.execute(refresh, prepare=False)
    assert prepared_row() == (oid, date(2003, 1, 2))
    writer.execute(sql.SQL("ALTER SEQUENCE {} RESTART WITH 10").format(sql.Identifier(sequence)))
    assert prepared_row() == (oid, date(2003, 1, 2))
    reader.execute(refresh, prepare=False)
    assert prepared_row() == (oid, date(2003, 2, 1))
    reader.execute("SET datestyle TO 'ISO, MDY'")
    writer.execute(sql.SQL("DROP SEQUENCE {}").format(sql.Identifier(sequence)))
    assert prepared_row() == (oid, date(2003, 2, 1))
    reader.execute(refresh, prepare=False)
    assert prepared_row() == (oid, date(2003, 1, 2))
    reader.execute("COMMIT")


def verify_catalog_shadowing(reader, writer):
    reader.execute("SET search_path = public, pg_catalog")
    writer.execute("SET search_path = public, pg_catalog")
    query = "SELECT 'pg_class'::regclass::oid"
    original = reader.execute(query, prepare=True).fetchone()[0]
    assert original == 1259
    writer.execute("CREATE TABLE pg_class (id integer)")
    try:
        shadow = reader.execute(query, prepare=False).fetchone()[0]
        assert shadow != original
        assert reader.execute(query, prepare=True).fetchone()[0] == original
    finally:
        writer.execute("DROP TABLE pg_class")


def verify_dml_target_open(reader, writer, lookup_name, target):
    relation = sql.Identifier(lookup_name)
    target_identifier = sql.Identifier(target)
    literal = sql.Literal(lookup_name)
    lookup = sql.SQL("SELECT {}::regclass::oid").format(literal)
    writer.execute(sql.SQL("CREATE TABLE {} (id bigint)").format(target_identifier))
    for prepare in (False, True):
        for operation in (
            "INSERT INTO {target} VALUES ({literal}::regclass::oid::bigint) RETURNING id",
            "UPDATE {target} SET id = {literal}::regclass::oid::bigint RETURNING id",
            "DELETE FROM {target} RETURNING {literal}::regclass::oid",
        ):
            writer.execute(sql.SQL("DELETE FROM {}").format(target_identifier))
            writer.execute(sql.SQL("INSERT INTO {} VALUES (0)").format(target_identifier))
            reader.execute("BEGIN", prepare=False)
            old_oid = reader.execute(lookup, prepare=False).fetchone()[0]
            writer.execute(sql.SQL("DROP TABLE {}").format(relation), prepare=False)
            writer.execute(sql.SQL("CREATE TABLE {} (id integer)").format(relation), prepare=False)
            new_oid = writer.execute(lookup, prepare=False).fetchone()[0]
            assert new_oid != old_oid
            query = sql.SQL(operation).format(target=target_identifier, literal=literal)
            observed = reader.execute(query, prepare=prepare).fetchall()
            reader.execute("ROLLBACK", prepare=False)
            assert observed == [(new_oid,)], (operation, prepare, observed, new_oid)


def verify_function_relation_open(reader, writer, lookup_name, target, sequence):
    relation = sql.Identifier(lookup_name)
    lookup = sql.SQL("SELECT {}::regclass::oid").format(sql.Literal(lookup_name))
    for function, argument in (("nextval", sequence), ("pg_table_size", target)):
        reader.execute("BEGIN", prepare=False)
        old_oid = reader.execute(lookup, prepare=False).fetchone()[0]
        writer.execute(sql.SQL("DROP TABLE {}").format(relation), prepare=False)
        writer.execute(sql.SQL("CREATE TABLE {} (id integer)").format(relation), prepare=False)
        new_oid = writer.execute(lookup, prepare=False).fetchone()[0]
        assert new_oid != old_oid
        assert reader.execute(lookup, prepare=False).fetchone() == (old_oid,)
        reader.execute(
            sql.SQL("SELECT {}({}::regclass)").format(sql.Identifier(function), sql.Literal(argument)),
            prepare=False,
        ).fetchone()
        assert reader.execute(lookup, prepare=False).fetchone() == (new_oid,), function
        reader.execute("ROLLBACK", prepare=False)


def verify_prepared_select_open(reader, writer, lookup_name, target):
    relation = sql.Identifier(lookup_name)
    literal = sql.Literal(lookup_name)
    lookup = sql.SQL("SELECT {}::regclass::oid").format(literal)
    query = sql.SQL("SELECT {}::regclass::oid, DATE '01/02/2003' FROM {}").format(
        literal, sql.Identifier(target)
    )
    reader.execute("SET datestyle TO 'ISO, MDY'")
    old_oid, parsed_date = reader.execute(query, prepare=True).fetchone()
    assert parsed_date == date(2003, 1, 2)
    reader.execute("BEGIN", prepare=False)
    assert reader.execute(lookup, prepare=False).fetchone() == (old_oid,)
    reader.execute("SET datestyle TO 'ISO, DMY'")
    writer.execute(sql.SQL("DROP TABLE {}").format(relation), prepare=False)
    writer.execute(sql.SQL("CREATE TABLE {} (id integer)").format(relation), prepare=False)
    new_oid = writer.execute(lookup, prepare=False).fetchone()[0]
    assert new_oid != old_oid
    assert reader.execute(lookup, prepare=False).fetchone() == (old_oid,)
    assert reader.execute(query, prepare=True).fetchone() == (new_oid, date(2003, 2, 1))
    reader.execute("COMMIT", prepare=False)


def verify_prepared_across_begin(reader, writer, lookup_name, refresh_name):
    literal = sql.Literal(lookup_name)
    query = sql.SQL("SELECT {}::regclass::oid, DATE '01/02/2003'").format(literal)
    reader.execute("SET datestyle TO 'ISO, MDY'", prepare=False)
    old = reader.execute(query, prepare=True).fetchone()
    assert old[1] == date(2003, 1, 2)
    writer.execute(
        sql.SQL("ALTER TABLE {} ADD COLUMN boundary_probe integer").format(sql.Identifier(refresh_name))
    )
    reader.execute("BEGIN", prepare=False)
    try:
        reader.execute("SET datestyle TO 'ISO, DMY'", prepare=False)
        writer.execute(sql.SQL("DROP TABLE {}").format(sql.Identifier(lookup_name)))
        writer.execute(sql.SQL("CREATE TABLE {} (id integer)").format(sql.Identifier(lookup_name)))
        new_oid = writer.execute(
            sql.SQL("SELECT {}::regclass::oid").format(literal), prepare=False
        ).fetchone()[0]
        assert new_oid != old[0]
        observed = reader.execute(query, prepare=True).fetchone()
        assert observed == old, ("invalidated before relation access", old, observed)
        reader.execute(sql.SQL("SELECT * FROM {}").format(sql.Identifier(refresh_name)), prepare=False)
        assert reader.execute(query, prepare=True).fetchone() == (new_oid, date(2003, 2, 1))
    finally:
        reader.execute("ROLLBACK", prepare=False)
    cached_oid, cached_date = reader.execute(query, prepare=True).fetchone()
    assert cached_oid == new_oid
    expected_date = date(2003, 2, 1) if cached_date == date(2003, 1, 2) else date(2003, 1, 2)
    style = "DMY" if expected_date == date(2003, 2, 1) else "MDY"
    reader.execute(sql.SQL("SET datestyle TO {}").format(sql.Literal(f"ISO, {style}")), prepare=False)
    writer.execute(sql.SQL("DROP TABLE {}").format(sql.Identifier(lookup_name)))
    writer.execute(sql.SQL("CREATE TABLE {} (id integer)").format(sql.Identifier(lookup_name)))
    latest_oid = writer.execute(
        sql.SQL("SELECT {}::regclass::oid").format(literal), prepare=False
    ).fetchone()[0]
    assert latest_oid != new_oid
    reader.execute("BEGIN", prepare=False)
    try:
        assert reader.execute(query, prepare=True).fetchone() == (latest_oid, expected_date)
    finally:
        reader.execute("ROLLBACK", prepare=False)


def verify_prepare_after_warm_lookup(reader, writer, lookup_name, refresh_name):
    literal = sql.Literal(lookup_name)
    relation = sql.Identifier(lookup_name)
    lookup = sql.SQL("SELECT to_regclass({})::oid").format(literal)
    query = sql.SQL("SELECT {}::regclass::oid, DATE '02/03/2004'").format(literal)
    reader.execute("SET datestyle TO 'ISO, MDY'", prepare=False)
    old_oid = reader.execute(lookup, prepare=False).fetchone()[0]
    reader.execute("BEGIN", prepare=False)
    try:
        writer.execute(sql.SQL("DROP TABLE {}").format(relation))
        writer.execute(sql.SQL("CREATE TABLE {} (id integer)").format(relation))
        new_oid = writer.execute(lookup, prepare=False).fetchone()[0]
        assert new_oid != old_oid
        numeric = sql.SQL("SELECT {}::regclass::oid").format(sql.Literal(str(old_oid)))
        assert reader.execute(numeric, prepare=True).fetchone() == (old_oid,)
        assert reader.execute(query, prepare=True).fetchone() == (old_oid, date(2004, 2, 3))
        reader.execute("SET datestyle TO 'ISO, DMY'", prepare=False)
        reader.execute(sql.SQL("SELECT * FROM {}").format(sql.Identifier(refresh_name)), prepare=False)
        assert reader.execute(query, prepare=True).fetchone() == (new_oid, date(2004, 3, 2))
    finally:
        reader.execute("ROLLBACK", prepare=False)


def verify_held_relation_lock(reader, writer, lookup_name, held_name, refresh_name):
    lookup = sql.SQL("SELECT {}::regclass::oid").format(sql.Literal(lookup_name))
    held = sql.SQL("SELECT count(*) FROM {}").format(sql.Identifier(held_name))
    refresh = sql.SQL("SELECT count(*) FROM {}").format(sql.Identifier(refresh_name))
    relation = sql.Identifier(lookup_name)
    reader.execute("BEGIN", prepare=False)
    try:
        reader.execute(held, prepare=True).fetchone()
        old = reader.execute(lookup, prepare=True).fetchone()
        writer.execute(sql.SQL("DROP TABLE {}").format(relation))
        writer.execute(sql.SQL("CREATE TABLE {} (id integer)").format(relation))
        new = writer.execute(lookup, prepare=False).fetchone()
        assert new != old
        reader.execute(held, prepare=True).fetchone()
        observed = reader.execute(lookup, prepare=True).fetchone()
        assert observed == old, ("already held relation lock", old, observed)
        reader.execute(refresh, prepare=False).fetchone()
        assert reader.execute(lookup, prepare=True).fetchone() == new
    finally:
        reader.execute("ROLLBACK", prepare=False)


def verify_prepared_lock_modes(reader, writer, lookup_name, held_name, source_name, view_name):
    lookup = sql.SQL("SELECT {}::regclass::oid").format(sql.Literal(lookup_name))
    marker = sql.Identifier(lookup_name)
    held = sql.Identifier(held_name)
    read = sql.SQL("SELECT id FROM {}").format(held)
    write = sql.SQL("UPDATE {} SET id = id RETURNING id").format(held)
    fresh_write = write + sql.SQL(", 1")
    joined_write = sql.SQL(
        "UPDATE {} h SET id = s.id FROM {} s WHERE h.id = s.id RETURNING h.id"
    ).format(held, sql.Identifier(source_name))
    self_joined_write = sql.SQL(
        "UPDATE {} h SET id = s.id FROM {} s WHERE h.id = s.id RETURNING h.id"
    ).format(held, held)
    catalog_joined_write = sql.SQL(
        "UPDATE {} h SET id = h.id FROM pg_catalog.pg_namespace s WHERE s.oid = 11 RETURNING h.id"
    ).format(held)
    view_joined_write = sql.SQL(
        "UPDATE {} h SET id = h.id FROM {} s WHERE s.oid = 11 RETURNING h.id"
    ).format(held, sql.Identifier(view_name))
    for initial, other, opens_mode in (
        (read, write, True), (write, read, True), (write, fresh_write, True),
        (joined_write, read, True), (write, joined_write, True),
        (self_joined_write, read, False), (write, self_joined_write, True),
        (catalog_joined_write, read, True), (write, catalog_joined_write, True),
        (view_joined_write, read, True), (write, view_joined_write, True),
    ):
        reader.execute("BEGIN", prepare=False)
        try:
            reader.execute(initial, prepare=True).fetchall()
            old = reader.execute(lookup, prepare=True).fetchone()
            writer.execute(sql.SQL("DROP TABLE {}").format(marker), prepare=False)
            writer.execute(sql.SQL("CREATE TABLE {} (id integer)").format(marker), prepare=False)
            new = writer.execute(lookup, prepare=False).fetchone()
            assert new != old
            reader.execute(initial, prepare=True).fetchall()
            assert reader.execute(lookup, prepare=True).fetchone() == old
            reader.execute(other, prepare=True).fetchall()
            observed = reader.execute(lookup, prepare=True).fetchone()
            assert observed == (new if opens_mode else old), (initial, other, observed, old, new)
        finally:
            reader.execute("ROLLBACK", prepare=False)


def verify_virtual_catalog_savepoint(reader, writer, lookup_name):
    lookup = sql.SQL("SELECT {}::regclass::oid").format(sql.Literal(lookup_name))
    marker = sql.Identifier(lookup_name)
    catalog = "SELECT count(*) FROM pg_catalog.pg_namespace"

    def replace_marker():
        writer.execute(sql.SQL("DROP TABLE {}").format(marker), prepare=False)
        writer.execute(sql.SQL("CREATE TABLE {} (id integer)").format(marker), prepare=False)
        return writer.execute(lookup, prepare=False).fetchone()

    for open_in_child in (False, True):
        for ddl_before_rollback in (False, True):
            reader.execute("BEGIN", prepare=False)
            try:
                if not open_in_child:
                    reader.execute(catalog, prepare=True).fetchone()
                old = reader.execute(lookup, prepare=True).fetchone()
                reader.execute("SAVEPOINT catalog_open", prepare=False)
                if open_in_child:
                    reader.execute(catalog, prepare=True).fetchone()
                new = replace_marker() if ddl_before_rollback else None
                reader.execute("ROLLBACK TO SAVEPOINT catalog_open", prepare=False)
                if new is None:
                    new = replace_marker()
                assert old != new
                assert reader.execute(lookup, prepare=True).fetchone() == old
                reader.execute(catalog, prepare=True).fetchone()
                assert reader.execute(lookup, prepare=True).fetchone() == new
            finally:
                reader.execute("ROLLBACK", prepare=False)


def verify_reversible_table_ddl(
    reader, writer, lookup_name, refresh_name, change, undo, *,
    rollback=True, redundant=False, redundant_default=False, same_commit=False,
):
    relation = sql.Identifier(lookup_name)
    query = sql.SQL("SELECT {}::regclass::oid, DATE '01/02/2003'").format(sql.Literal(lookup_name))
    refresh = sql.SQL("SELECT count(*) FROM {}").format(sql.Identifier(refresh_name))
    reader.execute("SET datestyle TO 'ISO, MDY'", prepare=False)
    reader.execute("BEGIN", prepare=False)
    try:
        old = reader.execute(query, prepare=True).fetchone()
        reader.execute("SET datestyle TO 'ISO, DMY'", prepare=False)
        if rollback:
            writer.execute("BEGIN", prepare=False)
            try:
                writer.execute(sql.SQL(change).format(relation))
            finally:
                writer.execute("ROLLBACK", prepare=False)
            reader.execute(refresh, prepare=False)
            assert reader.execute(query, prepare=True).fetchone() == old
        if same_commit:
            with writer.transaction():
                writer.execute(sql.SQL(change).format(relation))
                writer.execute(sql.SQL(undo).format(relation))
        else:
            writer.execute(sql.SQL(change).format(relation))
            writer.execute(sql.SQL(undo).format(relation))
        assert reader.execute(query, prepare=True).fetchone() == old
        reader.execute(refresh, prepare=False)
        changed = (old[0], date(2003, 2, 1))
        assert reader.execute(query, prepare=True).fetchone() == changed
        if redundant:
            reader.execute("SET datestyle TO 'ISO, MDY'", prepare=False)
            writer.execute(sql.SQL(undo).format(relation))
            assert reader.execute(query, prepare=True).fetchone() == changed
            reader.execute(refresh, prepare=False)
            assert reader.execute(query, prepare=True).fetchone() == old
        if redundant_default:
            for explicit in (False, True):
                reader.execute("ROLLBACK", prepare=False)
                reader.execute("BEGIN", prepare=False)
                reader.execute("SET datestyle TO 'ISO, DMY'", prepare=False)
                before = reader.execute(query, prepare=True).fetchone()
                reader.execute("SET datestyle TO 'ISO, MDY'", prepare=False)
                if explicit:
                    with writer.transaction():
                        writer.execute(sql.SQL(undo).format(relation))
                else:
                    writer.execute(sql.SQL(undo).format(relation))
                reader.execute(refresh, prepare=False)
                assert reader.execute(query, prepare=True).fetchone() == before
    finally:
        reader.execute("ROLLBACK", prepare=False)


def verify_cursor_routine_lifetime(reader, writer, prefix, source, refresh):
    """Only runtime routine calls refresh after the cursor opens another relation."""
    cursor = sql.Identifier(prefix + "_cursor")
    source = sql.Identifier(source)
    refresh = sql.Identifier(refresh)
    for language, body, inlined, from_call in (
        ("sql", "SELECT x + {}", True, False),
        ("sql", "SELECT 1; SELECT x + {}", False, False),
        ("plpgsql", "BEGIN RETURN x + {}; END", False, False),
        ("sql", "SELECT x + {}", True, True),
    ):
        routine = sql.Identifier(prefix + "_" + language)

        def replace(offset):
            writer.execute(sql.SQL(
                "CREATE OR REPLACE FUNCTION {}(x integer) RETURNS integer "
                "LANGUAGE {} VOLATILE AS {}"
            ).format(routine, sql.Identifier(language), sql.Literal(body.format(offset))))

        try:
            replace(10)
            reader.execute("BEGIN", prepare=False)
            if from_call:
                declaration = sql.SQL(
                    "DECLARE {} CURSOR FOR SELECT f.n FROM {} AS s, LATERAL {}(s.id) AS f(n)"
                ).format(cursor, source, routine)
            else:
                declaration = sql.SQL("DECLARE {} CURSOR FOR SELECT {}(id) FROM {}").format(
                    cursor, routine, source)
            reader.execute(declaration, prepare=False)
            if inlined:
                replace(15)
            fetch = sql.SQL("FETCH 1 FROM {}").format(cursor)
            assert reader.execute(fetch, prepare=False).fetchone() == (11,)
            replace(20)
            reader.execute(sql.SQL("SELECT count(*) FROM {}").format(refresh), prepare=False)
            assert reader.execute(fetch, prepare=False).fetchone() == ((12 if inlined else 22),)
            fresh = sql.SQL("SELECT {}(0)").format(routine)
            assert reader.execute(fresh, prepare=False).fetchone() == (20,)
            if inlined and not from_call:
                reader.execute("ROLLBACK", prepare=False)
                reader.execute("BEGIN", prepare=False)
                reader.execute(sql.SQL(
                    "DECLARE {} CURSOR FOR SELECT (SELECT {}(s.id)) FROM {} AS s"
                ).format(cursor, routine, source), prepare=False)
                replace(30)
                reader.execute(sql.SQL("SELECT count(*) FROM {}").format(refresh), prepare=False)
                assert reader.execute(fetch, prepare=False).fetchone() == (21,)
                assert reader.execute(fetch, prepare=False).fetchone() == (22,)
        finally:
            reader.execute("ROLLBACK", prepare=False)
            writer.execute(sql.SQL("DROP FUNCTION IF EXISTS {}(integer)").format(routine))


def verify_repeated_routine_arguments(reader, writer, prefix, source, refresh):
    routine = sql.Identifier(prefix + "_repeated")
    sequence_name = prefix + "_repeated_step"
    sequence = sql.Identifier(sequence_name)
    source = sql.Identifier(source)
    refresh = sql.Identifier(refresh)
    writer.execute(sql.SQL("CREATE SEQUENCE {}").format(sequence))
    try:
        plain_body = "SELECT x + x + {}"
        cast_body = "SELECT (x::bigint + x::bigint + {})::integer"
        negate_body = "SELECT -x + x + {}"
        plus_body = "SELECT +x + x + {}"
        for argument, body, first, second in (
            (sql.SQL("id + 1"), plain_body, 14, 16),
            (sql.SQL("(id::bigint + 1)::integer"), plain_body, 14, 16),
            (sql.SQL("id" + " + 1" * 10), plain_body, 32, 34),
            (sql.SQL("id" + " + 1" * 11), plain_body, 34, 46),
            (sql.SQL("id + nextval({})::integer").format(sql.Literal(sequence_name)), plain_body, 14, 28),
            (sql.SQL("id + 1"), plus_body, 14, 16),
            (sql.SQL("id + 1"), negate_body, 10, 10),
            (sql.SQL("id + 1"), cast_body, 14, 16),
        ):
            definition = sql.SQL(
                "CREATE OR REPLACE FUNCTION {}(x integer) RETURNS integer "
                "LANGUAGE SQL VOLATILE AS {}"
            )
            writer.execute(definition.format(routine, sql.Literal(body.format(10))))
            reader.execute("BEGIN", prepare=False)
            try:
                reader.execute(sql.SQL("DECLARE repeated_arg CURSOR FOR SELECT {}({}) FROM {}")
                               .format(routine, argument, source), prepare=False)
                assert reader.execute("FETCH 1 FROM repeated_arg", prepare=False).fetchone() == (first,), argument
                writer.execute(definition.format(routine, sql.Literal(body.format(20))))
                reader.execute(sql.SQL("SELECT count(*) FROM {}").format(refresh), prepare=False)
                assert reader.execute("FETCH 1 FROM repeated_arg", prepare=False).fetchone() == (second,), argument
            finally:
                reader.execute("ROLLBACK", prepare=False)
            if body == plus_body:
                assert reader.execute(sql.SQL("SELECT {}(-1), {}(NULL::integer)")
                                      .format(routine, routine)).fetchone() == (18, None)
            if body == negate_body:
                try:
                    reader.execute(sql.SQL("SELECT {}(-2147483648)").format(routine))
                except psycopg.errors.NumericValueOutOfRange:
                    pass
                else:
                    raise AssertionError("routine negation accepted the minimum integer")
        assert reader.execute(sql.SQL("SELECT currval({})").format(sql.Literal(sequence_name))).fetchone() == (2,)
        assert reader.execute(sql.SQL("SELECT {}(NULL::integer)").format(routine)).fetchone() == (None,)
        try:
            reader.execute(sql.SQL("SELECT {}(2147483647)").format(routine))
        except psycopg.errors.NumericValueOutOfRange:
            pass
        else:
            raise AssertionError("a narrowing routine-body cast accepted an out-of-range value")
        writer.execute(sql.SQL(
            "CREATE FUNCTION {}(x bigint) RETURNS bigint LANGUAGE SQL IMMUTABLE AS 'SELECT -x'"
        ).format(routine))
        assert reader.execute(sql.SQL("SELECT {}(9::bigint), {}(NULL::bigint)")
                              .format(routine, routine)).fetchone() == (-9, None)
        try:
            reader.execute(sql.SQL("SELECT {}('-9223372036854775808'::bigint)").format(routine))
        except psycopg.errors.NumericValueOutOfRange:
            pass
        else:
            raise AssertionError("routine negation accepted the minimum bigint")
    finally:
        writer.execute(sql.SQL("DROP FUNCTION IF EXISTS {}(integer)").format(routine))
        writer.execute(sql.SQL("DROP FUNCTION IF EXISTS {}(bigint)").format(routine))
        writer.execute(sql.SQL("DROP SEQUENCE {}").format(sequence))


def verify_unused_routine_argument(reader, writer, prefix, source, refresh):
    routine = sql.Identifier(prefix + "_unused")
    sequence_name = prefix + "_unused_step"
    sequence = sql.Identifier(sequence_name)
    definition = sql.SQL(
        "CREATE OR REPLACE FUNCTION {}(unused integer, x integer) RETURNS integer "
        "LANGUAGE SQL VOLATILE {} AS {}"
    )
    declare = sql.SQL(
        "DECLARE unused_arg CURSOR FOR SELECT {}(nextval({})::integer, id) FROM {}"
    ).format(routine, sql.Literal(sequence_name), sql.Identifier(source))
    select = sql.SQL("SELECT {}(nextval({})::integer, 1)").format(routine, sql.Literal(sequence_name))
    currval = sql.SQL("SELECT currval({})").format(sql.Literal(sequence_name))
    writer.execute(sql.SQL("CREATE SEQUENCE {}").format(sequence))
    try:
        for strict, second in ((False, 12), (True, 22)):
            mode = sql.SQL("STRICT" if strict else "CALLED ON NULL INPUT")
            writer.execute(definition.format(routine, mode, sql.Literal("SELECT x + 10")))
            if not strict:
                with psycopg.ClientCursor(reader) as simple:
                    assert simple.execute(select).fetchone() == (11,)
                assert reader.execute(select, prepare=True).fetchone() == (11,)
                named = sql.SQL("SELECT {}(x => %s, unused => nextval({})::integer)").format(
                    routine, sql.Literal(sequence_name))
                for value in (1, 7):
                    assert reader.execute(named, (value,), prepare=True, binary=True).fetchone() == (value + 10,)
                assert reader.execute(sql.SQL("SELECT {}(1 / (id - id), id) FROM {} ORDER BY id")
                                      .format(routine, sql.Identifier(source)), prepare=True).fetchall() == [
                    (11,), (12,),
                ]
                unreachable_error = sql.SQL(
                    "SELECT {}(CASE WHEN false THEN 1 / 0 ELSE nextval({})::integer END, 1)"
                ).format(routine, sql.Literal(sequence_name))
                assert reader.execute(unreachable_error, prepare=True).fetchone() == (11,)
                volatile_with_constant_error = sql.SQL("nextval({})::integer + (1 / 0)").format(
                    sql.Literal(sequence_name))
                for expression in (sql.SQL("1 / 0"), sql.SQL("id + (1 / 0)"), volatile_with_constant_error):
                    error_query = sql.SQL("SELECT {}({}, id) FROM {}").format(
                        routine, expression, sql.Identifier(source))
                    try:
                        reader.execute(error_query, prepare=True)
                    except psycopg.errors.DivisionByZero:
                        pass
                    else:
                        raise AssertionError(f"discarding {expression} hid a constant error")
            reader.execute("BEGIN", prepare=False)
            try:
                reader.execute(declare, prepare=False)
                assert reader.execute("FETCH 1 FROM unused_arg", prepare=False).fetchone() == (11,)
                writer.execute(definition.format(routine, mode, sql.Literal("SELECT x + 20")))
                reader.execute(sql.SQL("SELECT count(*) FROM {}").format(sql.Identifier(refresh)), prepare=False)
                assert reader.execute("FETCH 1 FROM unused_arg", prepare=False).fetchone() == (second,)
            finally:
                reader.execute("ROLLBACK", prepare=False)
            if strict:
                assert reader.execute(currval).fetchone() == (2,)
            else:
                try:
                    reader.execute(currval)
                except psycopg.errors.ObjectNotInPrerequisiteState:
                    pass
                else:
                    raise AssertionError("an unused non-strict argument advanced the sequence")
        writer.execute(sql.SQL(
            "CREATE FUNCTION {}(x integer, unused bigint DEFAULT nextval({})) RETURNS integer "
            "LANGUAGE SQL VOLATILE AS 'SELECT x + 10'"
        ).format(routine, sql.Literal(sequence_name)))
        defaulted = sql.SQL("SELECT {}(%s)").format(routine)
        assert reader.execute(defaulted, (7,), prepare=True, binary=True).fetchone() == (17,)
        assert reader.execute(currval).fetchone() == (2,)
    finally:
        writer.execute(sql.SQL("DROP FUNCTION IF EXISTS {}(integer, integer)").format(routine))
        writer.execute(sql.SQL("DROP FUNCTION IF EXISTS {}(integer, bigint)").format(routine))
        writer.execute(sql.SQL("DROP SEQUENCE {}").format(sequence))


def verify(dsn):
    prefix = "p13_" + uuid4().hex
    warm, cold, absent, refresh = [
        prefix + suffix for suffix in ("_warm", "_cold", "_absent", "_refresh")
    ]
    sequence = prefix + "_seq"
    local = prefix + "_local"
    dml_target = prefix + "_dml"
    catalog_view = prefix + "_catalog_view"
    before_begin = prefix + "_before_begin"
    after_begin = prefix + "_after_begin"
    after_unrelated_open = prefix + "_after_unrelated_open"
    beyond_cache_capacity = prefix + "_cache_target"
    uncached_index = prefix + "_cache_index"
    uncached_sequence = prefix + "_cache_sequence"

    def ddl(connection, operation, name):
        connection.execute(sql.SQL(operation).format(sql.Identifier(name)))

    def lookup(connection, name):
        query = sql.SQL("SELECT to_regclass({})::oid").format(sql.Literal(name))
        return connection.execute(query, prepare=False).fetchone()[0]

    with psycopg.connect(dsn, autocommit=True) as reader, psycopg.connect(dsn, autocommit=True) as writer:
        try:
            for name in (warm, cold, refresh):
                ddl(writer, "CREATE TABLE {} (id integer)", name)
            ddl(writer, "INSERT INTO {} VALUES (1)", refresh)
            reader.execute("BEGIN")
            assert lookup(reader, local) is None
            ddl(reader, "CREATE TABLE {} (id integer)", local)
            assert lookup(reader, local) is not None
            literal = sql.SQL("SELECT {}::regclass::oid").format(sql.Literal(warm))
            array_literal = sql.SQL("SELECT ({}::regclass[])[1]::oid").format(sql.Literal("{" + warm + "}"))
            array_constructor = sql.SQL("SELECT (ARRAY[{}::regclass])[1]::oid").format(sql.Literal(warm))

            def bound_oid(prepare):
                return reader.execute(literal, prepare=prepare).fetchone()[0]

            old_warm = bound_oid(True)
            assert reader.execute(array_literal, prepare=True).fetchone() == (old_warm,)
            assert reader.execute(array_constructor, prepare=True).fetchone() == (old_warm,)
            render_old = sql.SQL("SELECT {}::regclass").format(sql.Literal(str(old_warm)))
            assert reader.execute(render_old, prepare=False).fetchone() == (warm,)
            assert lookup(reader, warm) == old_warm
            assert lookup(reader, absent) is None

            for name in (warm, cold):
                ddl(writer, "DROP TABLE {}", name)
            for name in (warm, cold, absent):
                ddl(writer, "CREATE TABLE {} (id integer)", name)
            new_warm, new_cold, new_absent = (lookup(writer, name) for name in (warm, cold, absent))
            assert new_warm != old_warm

            assert reader.execute(render_old, prepare=False).fetchone() == (warm,)
            before_refresh = (bound_oid(True), bound_oid(False), lookup(reader, absent), lookup(reader, cold))
            assert reader.execute(array_literal, prepare=True).fetchone() == (old_warm,)
            # The uncached cold name scanned pg_class and accepted the peer DDL.
            assert reader.execute(array_constructor, prepare=True).fetchone() == (new_warm,)
            opening_query = sql.SQL("SELECT {}::regclass::oid FROM {}").format(
                sql.Literal(warm), sql.Identifier(refresh)
            )
            opened_oid = reader.execute(opening_query, prepare=False).fetchone()[0]
            after_refresh = (bound_oid(True), bound_oid(False), lookup(reader, absent), lookup(reader, cold))
            array_oid = reader.execute(array_literal, prepare=True).fetchone()
            # C's dependency walker sees the scalar constants inside ARRAY[],
            # while the cast literal is a single constant of type regclass[].
            assert array_oid == (old_warm,), (old_warm, new_warm, array_oid)
            assert reader.execute(array_literal, prepare=False).fetchone() == (new_warm,)
            assert reader.execute(array_constructor, prepare=True).fetchone() == (new_warm,)
            assert reader.execute(render_old, prepare=False).fetchone() == (str(old_warm),)
            ddl(reader, "DROP TABLE {}", local)
            assert lookup(reader, local) is None
            reader.execute("COMMIT")
            assert (bound_oid(True), bound_oid(False)) == (new_warm, new_warm)
            assert before_refresh == (old_warm, old_warm, None, new_cold), (
                "before relation access", before_refresh, old_warm, new_cold
            )
            assert opened_oid == new_warm, ("while opening relation", opened_oid, new_warm)
            assert after_refresh == (new_warm, new_warm, new_absent, new_cold), (
                "after relation access", after_refresh, new_warm, new_absent, new_cold
            )
            reader.execute("BEGIN")
            reader.execute("SELECT oid FROM pg_catalog.pg_class LIMIT 1", prepare=False)
            assert reader.execute(array_constructor, prepare=True).fetchone() == (new_warm,)
            ddl(writer, "DROP TABLE {}", warm)
            ddl(writer, "CREATE TABLE {} (id integer)", warm)
            replacement_oid = lookup(writer, warm)
            assert replacement_oid != new_warm
            assert lookup(reader, prefix + "_uncached") is None
            assert reader.execute(array_constructor, prepare=True).fetchone() == (new_warm,)
            ddl(reader, "SELECT count(*) FROM {}", refresh)
            assert reader.execute(array_constructor, prepare=True).fetchone() == (replacement_oid,)
            reader.execute("COMMIT")
            reader.execute("BEGIN")
            assert reader.execute(array_constructor, prepare=True).fetchone() == (replacement_oid,)
            ddl(writer, "DROP TABLE {}", warm)
            ddl(writer, "CREATE TABLE {} (id integer)", warm)
            latest_oid = lookup(writer, warm)
            assert latest_oid != replacement_oid
            assert reader.execute("SELECT '4294967295'::regclass::oid").fetchone() == (4294967295,)
            assert reader.execute(array_constructor, prepare=True).fetchone() == (replacement_oid,)
            assert reader.execute("SELECT '4294967295'::regclass::text").fetchone() == ("4294967295",)
            assert reader.execute(array_constructor, prepare=True).fetchone() == (latest_oid,)
            reader.execute("COMMIT")
            verify_prepared_definition(reader, writer, warm, refresh)
            ddl(writer, "CREATE SEQUENCE {}", sequence)
            verify_numeric_sequence(reader, writer, sequence, refresh)
            verify_dml_target_open(reader, writer, cold, dml_target)
            ddl(writer, "CREATE SEQUENCE {}", sequence)
            verify_function_relation_open(reader, writer, cold, refresh, sequence)
            verify_prepared_select_open(reader, writer, cold, refresh)
            verify_catalog_shadowing(reader, writer)
            verify_prepared_across_begin(reader, writer, cold, refresh)
            verify_prepare_after_warm_lookup(reader, writer, absent, refresh)
            verify_held_relation_lock(reader, writer, cold, warm, refresh)
            ddl(writer, "CREATE VIEW {} AS SELECT oid FROM pg_catalog.pg_namespace", catalog_view)
            verify_prepared_lock_modes(reader, writer, cold, warm, refresh, catalog_view)
            verify_virtual_catalog_savepoint(reader, writer, cold)
            verify_reversible_table_ddl(
                reader, writer, cold, refresh,
                "ALTER TABLE {} SET (autovacuum_enabled = false)",
                "ALTER TABLE {} RESET (autovacuum_enabled)",
                redundant=True,
            )
            verify_reversible_table_ddl(
                reader, writer, cold, refresh,
                "ALTER TABLE {} RENAME COLUMN id TO moved",
                "ALTER TABLE {} RENAME COLUMN moved TO id",
            )
            verify_reversible_table_ddl(
                reader, writer, cold, refresh,
                "ALTER TABLE {} ALTER COLUMN id SET DEFAULT 99",
                "ALTER TABLE {} ALTER COLUMN id DROP DEFAULT",
                redundant_default=True,
            )
            for change, undo in (
                ("ALTER TABLE {} RENAME COLUMN id TO moved",
                 "ALTER TABLE {} RENAME COLUMN moved TO id"),
                ("ALTER TABLE {} ALTER COLUMN id SET DEFAULT 99",
                 "ALTER TABLE {} ALTER COLUMN id DROP DEFAULT"),
            ):
                verify_reversible_table_ddl(
                    reader, writer, cold, refresh, change, undo, rollback=False, same_commit=True,
                )
            verify_reversible_table_ddl(
                reader, writer, cold, refresh,
                "ALTER TABLE {} ADD CONSTRAINT rev_check CHECK (id >= 0)",
                "ALTER TABLE {} DROP CONSTRAINT rev_check",
                rollback=False,
            )
            assert lookup(reader, before_begin) is None
            assert lookup(reader, after_begin) is None
            ddl(writer, "CREATE TABLE {} (id integer)", before_begin)
            reader.execute("BEGIN", prepare=False)
            before_oid = lookup(writer, before_begin)
            assert before_oid is not None
            assert lookup(reader, before_begin) == before_oid
            ddl(writer, "CREATE TABLE {} (id integer)", after_begin)
            after_oid = lookup(writer, after_begin)
            assert after_oid is not None
            assert lookup(reader, after_begin) is None
            ddl(reader, "SELECT count(*) FROM {}", refresh)
            assert lookup(reader, after_begin) == after_oid
            reader.execute("ROLLBACK", prepare=False)
            reader.execute("BEGIN", prepare=False)
            assert lookup(reader, after_unrelated_open) is None
            ddl(writer, "ALTER TABLE {} ADD COLUMN unrelated_probe integer", warm)
            ddl(reader, "SELECT count(*) FROM {}", refresh)
            ddl(writer, "CREATE TABLE {} (id integer)", after_unrelated_open)
            late_oid = lookup(writer, after_unrelated_open)
            assert late_oid is not None
            assert lookup(reader, after_unrelated_open) is None
            ddl(reader, "SELECT count(*) FROM {}", cold)
            assert lookup(reader, after_unrelated_open) == late_oid
            reader.execute("ROLLBACK", prepare=False)
            reader.execute("BEGIN", prepare=False)
            for index in range(260):
                assert lookup(reader, f"{prefix}_miss_{index}") is None
            observed = (beyond_cache_capacity, uncached_index, uncached_sequence)
            assert tuple(lookup(reader, name) for name in observed) == (None, None, None)
            ddl(writer, "CREATE TABLE {} (id integer)", beyond_cache_capacity)
            writer.execute(sql.SQL("CREATE INDEX {} ON {} (id)").format(
                sql.Identifier(uncached_index), sql.Identifier(beyond_cache_capacity)))
            ddl(writer, "CREATE SEQUENCE {}", uncached_sequence)
            assert tuple(lookup(reader, name) for name in observed) == (None, None, None)
            ddl(reader, "SELECT count(*) FROM {}", refresh)
            current = tuple(lookup(writer, name) for name in observed)
            assert all(oid is not None for oid in current)
            assert tuple(lookup(reader, name) for name in observed) == current
            reader.execute("ROLLBACK", prepare=False)
            ddl(writer, "INSERT INTO {} VALUES (2)", refresh)
            verify_cursor_routine_lifetime(reader, writer, prefix, refresh, cold)
            verify_repeated_routine_arguments(reader, writer, prefix, refresh, cold)
            verify_unused_routine_argument(reader, writer, prefix, refresh, cold)
        finally:
            if reader.info.transaction_status != TransactionStatus.IDLE:
                reader.execute("ROLLBACK", prepare=False)
            ddl(writer, "DROP SEQUENCE IF EXISTS {}", sequence)
            ddl(writer, "DROP SEQUENCE IF EXISTS {}", uncached_sequence)
            ddl(writer, "DROP VIEW IF EXISTS {}", catalog_view)
            for name in (warm, cold, absent, refresh, dml_target, before_begin, after_begin, beyond_cache_capacity,
                         after_unrelated_open):
                ddl(writer, "DROP TABLE IF EXISTS {}", name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dsn", help="connection string for a disposable database")
    verify(parser.parse_args().dsn)
