"""Application paths shared by the Psycopg 2 and 3 compatibility runs."""

from io import BytesIO

import psycopg
import psycopg2
from psycopg.types import TypeInfo


def copy_formats(cursor, setup):
    setup(cursor)

    def send(option, data):
        sql = "COPY p13_client_fixture FROM STDIN (" + option + ")"
        if isinstance(cursor, psycopg.Cursor):
            with cursor.copy(sql) as stream:
                for i in range(0, len(data), 3):
                    stream.write(data[i:i + 3])
        else:
            cursor.copy_expert(sql, BytesIO(data), size=3)

    def receive(option):
        sql = "COPY (SELECT id,label FROM p13_client_fixture ORDER BY id) TO STDOUT (" + option + ")"
        if isinstance(cursor, psycopg.Cursor):
            with cursor.copy(sql) as stream:
                return b"".join(stream)
        data = BytesIO()
        cursor.copy_expert(sql, data)
        return data.getvalue()

    csv = 'id,label\n1,"café🙂, ""一"""\n2,\n3,""\n4,"line\nbreak"\n'.encode()
    send("FORMAT csv, HEADER MATCH", csv)
    assert receive("FORMAT csv, HEADER") == csv
    binary = receive("FORMAT binary")
    assert binary.startswith(b"PGCOPY\n\xff\r\n\0")
    cursor.execute("TRUNCATE p13_client_fixture")
    send("FORMAT binary", binary)
    cursor.execute("SAVEPOINT invalid_header")
    try:
        send("FORMAT csv, HEADER MATCH", b"label,id\nwrong,5\n")
    except (psycopg.Error, psycopg2.Error) as error:
        assert (getattr(error, "sqlstate", None) or getattr(error, "pgcode", None)) == "22P04"
    else:
        raise AssertionError("COPY accepted a reversed header")
    cursor.execute("ROLLBACK TO invalid_header")
    cursor.execute("SELECT id,label FROM p13_client_fixture ORDER BY id")
    assert cursor.fetchall() == [(1, 'café🙂, "一"'), (2, None), (3, ""), (4, "line\nbreak")]


def reflected_migration(cursor, setup):
    setup(cursor)
    cursor.execute("CREATE UNIQUE INDEX normalized ON p13_client_fixture(lower(label)) "
                   "WHERE label IS NOT NULL")
    for key, label in ((1, "Alice"), (2, "ALICE")):
        cursor.execute("INSERT INTO p13_client_fixture VALUES (%s, %s) "
                       "ON CONFLICT (lower(label)) WHERE label IS NOT NULL "
                       "DO UPDATE SET label = excluded.label RETURNING id,label", (key, label))
        assert cursor.fetchall() == [(1, label)]
    cursor.execute("CREATE TABLE client_items (owner_id integer NOT NULL, "
                   "CONSTRAINT item_owner FOREIGN KEY(owner_id) REFERENCES p13_client_fixture(id))")
    columns = ("SELECT column_name,data_type,is_nullable FROM information_schema.columns "
               "WHERE table_schema=%s AND table_name=%s ORDER BY ordinal_position")
    for table, expected in (
        ("client_items", [("owner_id", "integer", "NO")]),
        ("p13_client_fixture", [("id", "integer", "NO"), ("label", "text", "YES")]),
    ):
        cursor.execute(columns, ("public", table))
        assert cursor.fetchall() == expected
    cursor.execute("INSERT INTO client_items VALUES (1)")
    action = ("SELECT unique_constraint_name,delete_rule FROM information_schema.referential_constraints "
              "WHERE constraint_schema=%s AND constraint_name=%s")
    cursor.execute(action, ("public", "item_owner"))
    assert cursor.fetchall() == [("p13_client_fixture_pkey", "NO ACTION")]
    cursor.execute("ALTER TABLE client_items DROP CONSTRAINT item_owner, ADD CONSTRAINT item_owner "
                   "FOREIGN KEY(owner_id) REFERENCES p13_client_fixture(id) ON DELETE CASCADE")
    cursor.execute(action, ("public", "item_owner"))
    assert cursor.fetchall() == [("p13_client_fixture_pkey", "CASCADE")]
    cursor.execute("DELETE FROM p13_client_fixture WHERE id=1")
    cursor.execute("SELECT count(*) FROM client_items")
    assert cursor.fetchone() == (0,)


def type_discovery(cursor, _setup):
    # SQLAlchemy probes an optional extension through TypeInfo.fetch on connect.
    def describe(name):
        info = TypeInfo.fetch(cursor.connection, name)
        return info and (info.name, info.oid, info.array_oid, info.regtype, info.delimiter)

    assert describe("p36_absent_type") is None
    assert describe("integer") == ("int4", 23, 1007, "integer", ",")
    assert describe("varchar[]") == ("_varchar", 1015, 0, "character varying[]", ",")
