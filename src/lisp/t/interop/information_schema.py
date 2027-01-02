"""Catalog reflection through a client connection, compared with the checkout's C server."""

from functools import partial

from returning_portals import bind, compare, describe, execute, parse
from subqueries import paired_statement


COLUMNS = """SELECT column_name,ordinal_position,udt_name,column_default
             FROM information_schema.columns
             WHERE table_schema=$1 AND table_name=$2 ORDER BY ordinal_position"""

FOREIGN_KEYS = """
    SELECT tc.constraint_name, tc.table_name, k.column_name, k.ordinal_position,
           k.position_in_unique_constraint, ref.table_name, ref.column_name,
           r.update_rule, r.delete_rule
    FROM information_schema.table_constraints tc
    JOIN information_schema.key_column_usage k
      ON tc.constraint_schema=k.constraint_schema AND tc.constraint_name=k.constraint_name
     AND tc.table_name=k.table_name
    JOIN information_schema.referential_constraints r
      ON tc.constraint_schema=r.constraint_schema AND tc.constraint_name=r.constraint_name
    LEFT JOIN information_schema.key_column_usage ref
      ON ref.constraint_schema=r.unique_constraint_schema AND ref.constraint_name=r.unique_constraint_name
     AND ref.ordinal_position=k.position_in_unique_constraint
    WHERE tc.constraint_type='FOREIGN KEY' AND tc.table_schema='public' AND tc.table_name='reflect_detail'
    ORDER BY k.ordinal_position"""

ARRAYS = """
    SELECT c.column_name, c.ordinal_position, c.udt_name, e.data_type
    FROM information_schema.columns c
    JOIN information_schema.element_types e
      ON c.table_catalog=e.object_catalog AND c.table_schema=e.object_schema
     AND c.table_name=e.object_name AND e.object_type='TABLE' AND c.dtd_identifier=e.collection_type_identifier
    WHERE c.table_schema='public' AND c.table_name='reflect_base' ORDER BY c.ordinal_position"""


def reflection(run):
    # Compare complete field descriptions, type modifiers, NULL cells and rows.
    for view, order in (
        ("tables", "table_name"),
        ("columns", "table_name,ordinal_position"),
        ("key_column_usage", "table_name,constraint_name,ordinal_position"),
        ("constraint_table_usage", "table_name,constraint_name"),
        ("constraint_column_usage", "table_name,constraint_name,column_name"),
        ("table_constraints", "table_name,constraint_name"),
    ):
        assert run(f"SELECT * FROM information_schema.{view} WHERE table_schema='public' "
                   f"AND table_name LIKE 'reflect_%' ORDER BY {order}")
    for view in ("check_constraints", "referential_constraints"):
        assert run(f"SELECT * FROM information_schema.{view} WHERE constraint_schema='public' "
                   "AND constraint_name LIKE 'reflect_%' ORDER BY constraint_name")
    assert run("SELECT * FROM information_schema.element_types WHERE object_schema='public' "
               "AND object_name='reflect_base' ORDER BY collection_type_identifier")
    assert run("SELECT * FROM information_schema.sequences WHERE sequence_name='reflect_seq'")
    assert run("SELECT conname,contypid FROM pg_constraint WHERE conrelid='reflect_base'::regclass "
               "ORDER BY conname")
    assert run(FOREIGN_KEYS) == [
        ["reflect_ref", "reflect_detail", "tag", "1", "2", "reflect_base", "sku", "CASCADE", "SET NULL"],
        ["reflect_ref", "reflect_detail", "ref", "2", "1", "reflect_base", "id", "CASCADE", "SET NULL"],
    ]
    assert run(ARRAYS) == [["tags", "9", "_text", "text"], ["picks", "10", "_varchar", "character varying"],
                           ["a", "24", "_text", "text"]]
    # A unique *index* alone can support a reference but isn't a constraint.
    assert run("SELECT unique_constraint_name FROM information_schema.referential_constraints "
               "WHERE constraint_name='reflect_index_ref'") == [[None]]
    assert run("SELECT view_definition IS NOT NULL, check_option, is_updatable, is_insertable_into, "
               "is_trigger_updatable, is_trigger_deletable, is_trigger_insertable_into "
               "FROM information_schema.views WHERE table_schema='public' AND table_name='reflect_count'")


def check_schemas(run):
    assert run("SELECT * FROM information_schema.information_schema_catalog_name")
    assert run("SELECT * FROM information_schema.domains ORDER BY domain_name")
    assert len(run("SELECT * FROM information_schema.domain_constraints ORDER BY constraint_name")) == 2
    assert len(run("SELECT * FROM information_schema.domain_udt_usage ORDER BY domain_name")) == 5
    assert len(run("SELECT * FROM information_schema.check_constraints "
                   "WHERE constraint_schema='information_schema' ORDER BY constraint_name")) == 2
    assert len(run("SELECT c.oid,conname,connamespace,contype,condeferrable,condeferred,"
                   "conenforced,convalidated,conrelid,conindid,contypid,conislocal,coninhcount,"
                   "connoinherit,conkey,pg_get_constraintdef(c.oid),pg_get_constraintdef(c.oid,true) "
                   "FROM pg_constraint c WHERE contypid<>0 ORDER BY c.oid")) == 2
    assert run("SELECT pg_collation_for(table_type),pg_collation_for(table_name),"
               "pg_collation_for(is_insertable_into) FROM information_schema.tables "
               "WHERE table_schema='information_schema' AND table_name='tables'")
    assert run("SELECT * FROM information_schema.schemata WHERE schema_name IN "
               "('public','information_schema','pg_catalog') ORDER BY schema_name")
    assert run("SELECT * FROM information_schema.enabled_roles WHERE role_name='postgres'")
    assert run("SELECT * FROM information_schema.collations "
               "WHERE collation_name IN ('default','C','POSIX') ORDER BY collation_name")
    assert run("SELECT * FROM information_schema.character_sets")
    names = ("'tables','columns','key_column_usage','sequences','check_constraints','views',"
             "'element_types','referential_constraints','table_constraints','constraint_column_usage',"
             "'constraint_table_usage','enabled_roles','collations','character_sets','schemata',"
             "'information_schema_catalog_name','domains','domain_constraints','domain_udt_usage'")
    assert run("SELECT * FROM information_schema.columns WHERE table_schema='information_schema' "
               f"AND table_name IN ({names}) ORDER BY table_name,ordinal_position")
    assert run("SELECT n.nspname,c.relname,c.relkind,c.relnatts,a.attnum,a.attname,"
               "a.atttypid::regtype,a.atttypmod,a.attcollation,format_type(a.atttypid,a.atttypmod) "
               "FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
               "JOIN pg_attribute a ON c.oid=a.attrelid WHERE n.nspname='information_schema' "
               f"AND c.relname IN ({names}) ORDER BY c.relname,a.attnum")
    assert run("SELECT typname,oid::regtype,typlen,typalign,typstorage,typcollation,typelem::regtype,"
               "typarray::regtype,typcategory,typtype,typbasetype::regtype,typtypmod,typnotnull,typdefault,"
               "pg_type_is_visible(oid) FROM pg_type WHERE typnamespace='information_schema'::regnamespace "
               "AND (typtype='d' OR typname IN ('_cardinal_number','_character_data','_time_stamp',"
               "'_yes_or_no','_sql_identifier')) ORDER BY typname")

    run("BEGIN")
    run("CREATE TABLE public.tables(table_name text)")
    run("INSERT INTO public.tables VALUES ('local')")
    for path in ("public,information_schema", "information_schema,public"):
        run("SET LOCAL search_path=" + path)
        run("SHOW search_path")
        run("SELECT current_schema(), current_schemas(true), 'tables'::regclass, "
            "to_regclass('information_schema.tables'), 'public.tables'::regclass, "
            "pg_table_is_visible('information_schema.tables'::regclass), "
            "pg_table_is_visible('public.tables'::regclass)")
        if path.startswith("public"):
            assert run("SELECT table_name FROM tables") == [["local"]]
        else:
            assert run("SELECT table_name FROM tables WHERE table_schema='public' "
                       "AND table_name='tables'") == [["tables"]]
            assert run("SELECT 'sql_identifier'::regtype, 'character_data[]'::regtype, "
                       "pg_type_is_visible('yes_or_no'::regtype)")
    run("ROLLBACK")
    run("SELECT * FROM tables", "42P01")
    run("BEGIN")
    run("CREATE TABLE reflect_index_owner(id int)")
    run("CREATE INDEX tables ON reflect_index_owner(id)")
    run("SET LOCAL search_path=public,information_schema")
    run("SELECT * FROM tables LIMIT 1", "42809")
    run("ROLLBACK")


def check_parameters(peers):
    for oids in ((), (19, 19), (25, 25)):
        frames = [parse(COLUMNS, oids), describe(b'S'), bind((1,), (b'public', b'reflect_detail')),
                  describe(b'P'), execute()]
        result = compare(peers, frames, f"binary column metadata {oids}")
        assert [kind for kind, body in result] == [b'1', b't', b'T', b'2', b'T'] + [b'D'] * 4 + [b'C', b'Z']

    statement = b"reflect"
    frames = [parse(COLUMNS, (25, 25), name=statement)]
    for schema, table, count in ((b'public', b'reflect_detail', 4), (b'public', b'reflect_child', 1),
                                 (b'public', b'absent_table', 0), (b'information_schema', b'tables', 12),
                                 (None, b'tables', 0), (b'public', None, 0)):
        result = compare(peers, frames + [bind((1,), (schema, table), statement=statement),
                                          describe(b'P'), execute()], "column metadata rebind")
        frames = []
        assert (b'C', f'SELECT {count}\0'.encode()) in result, result
        assert sum(kind == b'D' for kind, _ in result) == count


def check_view_limits(peers, run):
    # Native views cannot accept writes. Do not promise C's automatic
    # updatability, or invent SQL for a Lisp-backed system descriptor.
    reference, native = peers
    run("BEGIN")
    run("CREATE VIEW reflect_simple AS SELECT id FROM reflect_base")
    for sql in ("SELECT is_updatable FROM information_schema.columns WHERE table_name='reflect_simple'",
                "SELECT is_insertable_into FROM information_schema.tables WHERE table_name='reflect_simple'"):
        assert reference.query(sql) == [["YES"]]
        assert native.query(sql) == [["NO"]]
    update = "UPDATE reflect_simple SET id=2"
    assert reference.observe(update)[3] == ["UPDATE 0"]
    assert native.observe(update) == ("error", "42809")
    run("ROLLBACK")
    sql = ("SELECT view_definition IS NOT NULL FROM information_schema.views "
           "WHERE table_schema='information_schema' AND table_name='tables'")
    assert reference.query(sql) == [["t"]]
    assert native.query(sql) == [["f"]]


def check_relation_lookups(peers, run):
    for name in ("reflect_detail", "reflect_seq", "reflect_bare", "pg_class", "information_schema.tables"):
        assert run(f"SELECT relname,relkind FROM pg_class WHERE oid='{name}'::regclass")
    for peer in peers:
        # TOAST names depend on independently allocated object identities.
        [(parent, toast)] = peer.query("SELECT oid,reltoastrelid FROM pg_class WHERE relname='reflect_base'")
        name = f"pg_toast_{int(parent)}"
        assert peer.query(f"SELECT relname FROM pg_class WHERE oid={int(toast)}::oid") == [[name]]
        for suffix, kind, count in (("", "t", 3), ("_index", "i", 2)):
            [(oid, actual)] = peer.query(f"SELECT oid,relkind FROM pg_class WHERE relname='{name}{suffix}'")
            assert actual == kind
            assert peer.query(f"SELECT count(*) FROM pg_attribute WHERE attrelid={int(oid)}::oid "
                              "AND attnum>0") == [[str(count)]]
    run("CREATE TABLE reflect_staged(x int, y text)")
    run("BEGIN")
    run("CREATE INDEX reflect_x ON reflect_staged(x)")
    assert run("SELECT relname,relhasindex FROM pg_class WHERE relname IN "
               "('reflect_staged','reflect_x') ORDER BY 1") == [["reflect_staged", "t"], ["reflect_x", "f"]]
    assert run("SELECT attname,attnum FROM pg_attribute WHERE attrelid IN ('reflect_x'::regclass) "
               "AND attnum>0") == [["x", "1"]]
    run("ROLLBACK")
    # C's relhasindex hint can survive rollback until the next VACUUM.
    assert run("SELECT relname FROM pg_class WHERE relname='reflect_x'") == []
    assert peers[1].query("SELECT relhasindex FROM pg_class WHERE relname='reflect_staged'") == [["f"]]
    run("DROP TABLE reflect_staged")


def check_duplicate_names(run):
    # The SQL standard assumes constraint names are unique in each schema.
    # PostgreSQL permits the same user-supplied name on different tables.
    run("BEGIN")
    run("CREATE TABLE fk_target(k int PRIMARY KEY)")
    for table, rule in (("fk_first", "CASCADE"), ("fk_second", "RESTRICT")):
        run(f"CREATE TABLE {table}(k int, CONSTRAINT same_key FOREIGN KEY(k) "
            f"REFERENCES fk_target(k) ON DELETE {rule})")
    assert run("SELECT delete_rule FROM information_schema.referential_constraints "
               "WHERE constraint_name='same_key' ORDER BY delete_rule") == [["CASCADE"], ["RESTRICT"]]
    assert run("SELECT conrelid::regclass::text,confdeltype FROM pg_constraint "
               "WHERE conname='same_key' ORDER BY 1") == [["fk_first", "c"], ["fk_second", "r"]]
    assert run("""SELECT t.table_name,k.column_name FROM information_schema.table_constraints t
                  JOIN information_schema.key_column_usage k
                    ON t.table_catalog=k.table_catalog AND t.table_schema=k.table_schema
                   AND t.table_name=k.table_name AND t.constraint_catalog=k.constraint_catalog
                   AND t.constraint_schema=k.constraint_schema AND t.constraint_name=k.constraint_name
                 WHERE t.constraint_name='same_key' ORDER BY 1""") == [["fk_first", "k"], ["fk_second", "k"]]
    run("ROLLBACK")


def check(peers):
    run = partial(paired_statement, peers)
    check_duplicate_names(run)
    check_schemas(run)
    run("CREATE SEQUENCE reflect_seq START 11 INCREMENT 3")
    run("""CREATE TABLE reflect_base(
        gone int, id bigint NOT NULL, sku varchar(127) COLLATE "C" DEFAULT 'a',
        f numeric(14,3) DEFAULT 1.20, low numeric(3,-2), start_at timestamp(3),
        updated timestamptz, is_on bool DEFAULT false, tags text[], picks varchar(10)[],
        times interval day to second(2), n numeric, t text DEFAULT 'text', more date DEFAULT '2025-03-19',
        r float4, d float8, small int2, u uuid, q jsonb, b varbit(7), k bit(4), col time(0),
        z int DEFAULT NULL, a text[] DEFAULT ARRAY['a','b'], total int DEFAULT 2+3,
        CONSTRAINT reflect_pk PRIMARY KEY(id,sku), CONSTRAINT reflect_plain UNIQUE NULLS NOT DISTINCT(sku),
        CONSTRAINT reflect_valid CHECK (total>0))""")
    run("ALTER TABLE reflect_base DROP COLUMN gone")
    run("CREATE UNIQUE INDEX reflect_bare ON reflect_base(small)")
    run("""CREATE TABLE reflect_detail(
        tag varchar(127), ref bigint, id int PRIMARY KEY, s bigint DEFAULT nextval('reflect_seq'),
        CONSTRAINT reflect_ref FOREIGN KEY(tag,ref) REFERENCES reflect_base(sku,id)
        ON UPDATE CASCADE ON DELETE SET NULL)""")
    run("""CREATE TABLE reflect_child(parent smallint, CONSTRAINT reflect_index_ref
        FOREIGN KEY(parent) REFERENCES reflect_base(small) DEFERRABLE INITIALLY DEFERRED)""")
    run("CREATE VIEW reflect_count AS SELECT count(*) AS n FROM reflect_detail")
    reflection(run)
    check_parameters(peers)
    check_view_limits(peers, run)
    check_relation_lookups(peers, run)
    assert run("SELECT attname,attnum FROM pg_attribute WHERE attrelid='reflect_detail'::regclass "
               "AND attnum>0 ORDER BY attnum")
    assert run("SELECT table_name FROM information_schema.tables WHERE 'public'=table_schema AND "
               "(table_name='reflect_base' OR table_name='reflect_detail') ORDER BY table_name")

    run("BEGIN")
    run("ALTER TABLE reflect_detail RENAME CONSTRAINT reflect_ref TO changed")
    assert run(FOREIGN_KEYS)[0][0] == "changed"
    run("SAVEPOINT old_metadata")
    run("ALTER TABLE reflect_detail DROP CONSTRAINT changed")
    assert run(FOREIGN_KEYS) == []
    run("ROLLBACK TO old_metadata")
    assert run(FOREIGN_KEYS)[0][0] == "changed"
    run("ROLLBACK")
    assert run(FOREIGN_KEYS)[0][0] == "reflect_ref"
    # Inspecting a default must never evaluate it.
    assert run("SELECT nextval('reflect_seq')") == [["11"]]

    native = peers[1]
    for sql in ("UPDATE information_schema.columns SET table_name='xx'",
                "DELETE FROM information_schema.tables",
                "INSERT INTO information_schema.tables(table_name) VALUES('xx')",
                "CREATE TABLE information_schema.local_table(a int)",
                "ALTER FUNCTION pg_catalog.lower(text) SET SCHEMA information_schema"):
        assert native.observe(sql) == ("error", "0A000"), sql
    print("dml: information_schema reflection, aliases and transaction visibility PASS", flush=True)


def check_restart(peers):
    run = partial(paired_statement, peers)
    reflection(run)
    assert run("SELECT nextval('reflect_seq')") == [["14"]]
    print("dml: information_schema metadata after restart PASS", flush=True)
