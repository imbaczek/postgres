"""C comparisons for catalog-vector expansion in client metadata queries."""

from returning_portals import bind, compare, describe, execute, parse
from subqueries import paired_statement as paired


def check_qualification(peers):
    for sql in (
        "SELECT pg_catalog.pg_type.oid FROM pg_type WHERE oid=23",
        "SELECT postgres.pg_catalog.pg_type.oid FROM postgres.pg_catalog.pg_type WHERE oid=23",
        "SELECT postgres.public.arb_keys.* FROM postgres.public.arb_keys",
        "SELECT postgres.pg_catalog.lower('ABC')",
        "SELECT (SELECT pg_catalog.pg_type.oid FROM (SELECT 1 AS oid) pg_type) "
        "FROM pg_type WHERE oid=23",
        "SELECT public.arb_keys.* FROM public.arb_keys",
        "SELECT public.arb_keys.id, public.arb_keys.label FROM public.arb_keys "
        "WHERE public.arb_keys.id=1 ORDER BY public.arb_keys.id",
        "SELECT pg_catalog.pg_class.relname FROM pg_catalog.pg_class "
        "JOIN pg_catalog.pg_namespace ON pg_catalog.pg_namespace.oid=pg_catalog.pg_class.relnamespace "
        "WHERE pg_catalog.pg_class.relname='arb_keys' AND pg_catalog.pg_namespace.nspname='public'",
    ):
        paired(peers, sql)
    for sql, state in (
        ("SELECT pg_catalog.pg_type.oid FROM pg_type AS pg_type", "42P01"),
        ("SELECT pg_catalog.t.oid FROM pg_type t", "42P01"),
        ("SELECT pg_catalog.pg_type.oid FROM (SELECT 1 AS oid) pg_type", "42P01"),
        ("SELECT public.pg_type.oid FROM pg_type", "42P01"),
        ("SELECT pg_catalog.pg_type.no_field FROM pg_type", "42703"),
        ("SELECT elsewhere.pg_catalog.pg_type.oid FROM pg_type", "0A000"),
        ("SELECT a.b.c.lower('A')", "42601"),
        ("SELECT wrong.public.arb_keys.id.extra", "42601"),
        ("SELECT * FROM other.public.arb_keys", "0A000"),
        ("SELECT public.arb_keys.* FROM public.arb_keys AS arb_keys", "42P01"),
        ("SELECT public.arb_keys.id FROM public.arb_keys AS arb_keys", "42P01"),
        ("UPDATE public.arb_keys AS arb_keys SET amount=public.arb_keys.id", "42P01"),
    ):
        paired(peers, sql, state)
    paired(peers, "CREATE TABLE binding(id int, tag text CHECK (public.binding.id>0))")
    paired(peers, "INSERT INTO binding VALUES (9,'v')")
    paired(peers, "INSERT INTO binding VALUES (0,'bad')", "23514")
    paired(peers, "CREATE VIEW visible_binding AS SELECT public.binding.id, public.binding.tag "
           "FROM public.binding")
    paired(peers, "ALTER TABLE binding RENAME COLUMN tag TO renamed")
    paired(peers, "ALTER TABLE binding RENAME TO new_binding")
    paired(peers, "CREATE TABLE binding(id int, tag text)")
    paired(peers, "INSERT INTO binding VALUES (3,'other')")


def check_subscripts(peers):
    for sql in (
        "SELECT generate_subscripts('[-2:1]={1,2,3,4}'::int[],1,true)",
        "SELECT * FROM pg_catalog.generate_subscripts('{{1,2},{3,NULL}}'::int[],2) WITH ORDINALITY",
        "SELECT generate_subscripts('{}'::int[],1)",
        "SELECT generate_subscripts(''::int2vector,1,true)",
        "SELECT generate_subscripts(ARRAY[1],1,NULL)",
        "SELECT generate_subscripts(ARRAY[1],2)",
        "SELECT i.indkey[n], n FROM pg_index i, generate_subscripts(i.indkey,1) g(n) "
        "WHERE i.indexrelid='arb_c'::regclass ORDER BY n",
        "SELECT n, p.proargtypes[n] FROM pg_proc p, generate_subscripts(p.proargtypes,1,true) g(n) "
        "WHERE p.oid=1191 ORDER BY n DESC",
        "SELECT oid, proname, prosrc, proargtypes, prorettype, proretset, proisstrict, "
        "provolatile, proparallel, prorows FROM pg_proc WHERE oid IN (1191,1192,1665) ORDER BY oid",
    ):
        paired(peers, sql)
    paired(peers, "SELECT generate_subscripts(NULL,1)", "42804")
    paired(peers, "SELECT generate_subscripts(1,1)", "42883")


def check_sequence_lookup(peers):
    paired(peers, "CREATE SEQUENCE free_sequence")
    paired(peers, """CREATE TABLE "Case Key" ("Id" int DEFAULT nextval('free_sequence'))""")
    for relation, column in (
        ('public."Case Key"', 'Id'), ('"Case Key"', 'Id'), ('free_sequence', 'last_value'),
        ('postgres.public.ARB_KEYS', 'id'), ('arb_c', 'amount'), ('pg_class', 'oid'),
        ('pg_catalog.pg_class', 'ctid'), ('visible_binding', 'tag'),
    ):
        assert paired(peers, f"SELECT pg_get_serial_sequence('{relation}','{column}')") == [[None]]
    for relation, column, state in (
        ('"Case Key"', 'id', '42703'), ('1259', 'oid', '42P01'), ('"pg_catalog.pg_class"', 'oid', '42P01'), ('absent', 'id', '42P01'),
        ('public..arb_keys', 'id', '42602'), ('other.public.arb_keys', 'id', '0A000'),
        ('missing.arb_keys', 'id', '3F000'), ('visible_binding', 'ctid', '42703'),
        ('arb_c', 'ctid', '42703'), ('free_sequence', 'id', '42703'),
    ):
        paired(peers, f"SELECT pg_get_serial_sequence('{relation}','{column}')", state)
    paired(peers, "SELECT pg_get_serial_sequence('absent',NULL)")
    paired(peers, 'DROP TABLE "Case Key"')
    paired(peers, "DROP SEQUENCE free_sequence")


def check_boolean_aggregates(peers):
    source = "FROM (VALUES(0,true),(1,NULL),(2,false),(3,false),(4,NULL),(5,true),(7,NULL)) d(i,b)"
    for sql in (
        "SELECT bool_and(NULL),every('true'),bool_or('false'),pg_catalog.bool_or(NULL)",
        "SELECT bool_and(false),every(true),bool_or(true) WHERE false",
        "SELECT every((SELECT bool_or(d.b) FROM (VALUES(true),(NULL)) d(b)))",
        "SELECT i/3,bool_and(b),bool_or(b),every(b) " + source + " GROUP BY i/3 ORDER BY 1",
        "SELECT i/3,bool_and(b OR i<0),every(NOT b),sum(i+1),count(*) " + source +
        " GROUP BY i/3 ORDER BY 1",
        "SELECT (i%2)::bigint, min(i+1), bool_or(b AND i>=0), bool_and(i=0 OR 42/i>1) "
        + source + " GROUP BY (i%2)::bigint ORDER BY 1",
        "SELECT x%17, count(*),every(y),sum(x+2),bool_or(NOT y),min(x),max(x) FROM "
        "(SELECT g AS x, CASE WHEN g%7=0 THEN NULL ELSE g<99 END AS y FROM generate_series(1,201) t(g)) d "
        "GROUP BY x%17 ORDER BY 1",
        "SELECT bool_and(DISTINCT b ORDER BY b),bool_or(b ORDER BY i DESC),every(b) " + source,
        "SELECT every(b) FILTER (WHERE b IS NOT FALSE), bool_or(b) FILTER (WHERE b IS NOT TRUE), "
        "bool_and(b) FILTER (WHERE b IS UNKNOWN) " + source,
        "SELECT i, bool_or(b) OVER w, every(b) OVER w, bool_and(b) OVER w " + source +
        " WINDOW w AS (ORDER BY i RANGE 1 PRECEDING) ORDER BY i",
        "SELECT i, bool_or(i>3) OVER w, every(b) FILTER (WHERE i<>3) OVER w, "
        "bool_and(i>2 AND i<4) OVER w " + source +
        " WINDOW w AS (PARTITION BY i/4 ORDER BY i RANGE 2 PRECEDING) ORDER BY i",
        "SELECT i, bool_or(b) OVER w, every(b) OVER w, bool_and(b) OVER w " + source +
        " WINDOW w AS (ORDER BY i ROWS CURRENT ROW) ORDER BY i",
        "SELECT i, bool_or(n>2) OVER w, every(n<2) OVER w FROM (VALUES(0,NULL),(1,3),(2,0),"
        "(3,NULL),(4,NULL)) d(i,n) WINDOW w AS (ORDER BY i RANGE 1 PRECEDING) ORDER BY i",
        "SELECT oid, proname, prosrc, prokind, proargtypes, prorettype, proisstrict, "
        "provolatile, proparallel, obj_description(oid,'pg_proc') FROM pg_proc "
        "WHERE oid IN (2517,2518,2519) ORDER BY oid",
    ):
        paired(peers, sql)
    for sql, state in (
        ("SELECT bool_or(1)", "42883"), ("SELECT bool_and('true'::text)", "42883"),
        ("SELECT every('invalid')", "22P02"), ("SELECT every(every(true))", "42803"),
        ("SELECT bool_and(false,bool_or(true))", "42883"),
        ("SELECT bool_and(count(*))", "42883"), ("SELECT sum(bool_or(true))", "42883"),
        ("SELECT bool_or(every(false),missing)", "42703"),
        ("SELECT bool_and(bool_or(true)) FILTER (WHERE 1)", "42804"),
        ("SELECT every(false AND every(false))", "42803"),
        ("SELECT bool_and(true ORDER BY count(*))", "42803"),
        ("SELECT every((SELECT bool_or(d.b))) FROM (VALUES(true)) d(b)", "42803"),
        ("SELECT bool_and(EXISTS (SELECT 1 WHERE bool_or(d.b))) FROM (VALUES(true)) d(b)", "42803"),
        ("SELECT bool_or(false) FILTER (WHERE 1)", "42804"),
    ):
        paired(peers, sql, state)
    for sql in (
        "CREATE TABLE flags(i int,b bool,j bigint)",
        "INSERT INTO flags VALUES (19,false,NULL),(0,NULL,5),(-1,true,2),(0,false,NULL),(0,NULL,-1)",
        "SELECT count(*),sum(i+1),bool_or(b),bool_and(NOT b),every(j>0) FROM flags",
        "SELECT i%3,count(*),sum(i+1),bool_or(b),bool_and(NOT b),every(j>0) FROM flags "
        "GROUP BY i%3 ORDER BY 1",
        "SELECT bool_and(b) FROM flags",
        "SELECT bool_or(i=0 OR 19/i>1),bool_and(i<>0 AND 19/i>1) FROM flags",
        "SELECT every(19/i>1) FILTER (WHERE i<>0),count(*) FROM flags",
    ):
        paired(peers, sql)
    paired(peers, "SELECT bool_and(19/i>1),max(i+2147483647) FROM flags", "22003")
    paired(peers, "SELECT bool_and(19/i>1) FROM flags", "22012")
    paired(peers, "DROP TABLE flags")
    sql = "SELECT bool_and($1),bool_or($2),every($3)"
    name = b"boolean_aggregates"
    assert compare(peers, [parse(sql, name=name)], sql) == [(b"1", b""), (b"Z", b"I")]
    for values in ((b"f", b"t", None), (b"t", None, b"false")):
        frames = [bind([1], values, statement=name), describe(b"P"), execute()]
        assert [kind for kind, _ in compare(peers, frames, sql)] == [b"2", b"T", b"D", b"C", b"Z"]
    paired(peers, "CREATE VIEW bool_view AS SELECT every(b),bool_or(b),bool_and(b) " + source)


def check(peers):
    check_qualification(peers)
    check_boolean_aggregates(peers)
    check_subscripts(peers)
    check_sequence_lookup(peers)
    for sql in (
        "SELECT * FROM unnest(ARRAY[1,2],ARRAY['a']) AS t",
        "SELECT * FROM unnest('{}'::int[],'{}'::text[])",
        "SELECT * FROM unnest(NULL::int[],ARRAY[1,2]) WITH ORDINALITY AS x(v)",
        "SELECT t FROM unnest(ARRAY[1],ARRAY['a','b']) AS t(v,w)",
        "SELECT i,v,w,n FROM generate_series(1,2) g(i) "
        "CROSS JOIN unnest(ARRAY[i], ARRAY[i+1,i+2]) WITH ORDINALITY AS t(v,w,n) ORDER BY i,n",
        "SELECT k, opt, n FROM pg_index i, unnest(i.indkey,i.indoption) WITH ORDINALITY u(k,opt,n) "
        "WHERE i.indexrelid='arb_c'::regclass ORDER BY n",
    ):
        paired(peers, sql)
    for sql, state in (
        ("SELECT unnest(ARRAY[1],ARRAY[2])", "42883"),
        ("SELECT * FROM pg_catalog.unnest(ARRAY[1],ARRAY[2])", "42883"),
        ("SELECT * FROM unnest(ARRAY[1],ARRAY[2]) AS u(a int,b int)", "42601"),
        ("SELECT * FROM unnest(ARRAY[1],NULL)", "42725"),
        ("SELECT * FROM unnest(ARRAY[1],NULL) AS u(a int,b int)", "42725"),
        ("SELECT * FROM unnest(1,2) WITH ORDINALITY AS u(a int,b int)", "42883"),
        ("SELECT * FROM unnest(NULL) WITH ORDINALITY AS u(a int)", "42725"),
        ("SELECT * FROM unnest(ARRAY[1]) WITH ORDINALITY AS u(a int)", "42601"),
        ("SELECT * FROM unnest(ARRAY[1],generate_series(1,2))", "42883"),
        ("SELECT * FROM unnest(ARRAY[1],ARRAY[generate_series(1,2)])", "0A000"),
        ("SELECT unnest FROM unnest(ARRAY[1],ARRAY[2])", "42702"),
    ):
        paired(peers, sql, state)

    name = b"array_columns"
    sql = "SELECT * FROM unnest($1::int[], $2::text[]) WITH ORDINALITY AS t(x,y,i)"
    assert compare(peers, [parse(sql, name=name)], sql) == [(b"1", b""), (b"Z", b"I")]
    for values, count in (((b"{1,2}", b"{a}"), 2), ((None, b"{x,y,z}"), 3), ((b"{}", None), 0)):
        for formats in ([], [1]):
            frames = [bind(formats, values, statement=name), describe(b"P"), execute()]
            messages = compare(peers, frames, (sql, values, formats))
            assert [kind for kind, _ in messages] == [b"2", b"T"] + [b"D"] * count + [b"C", b"Z"]

    paired(peers, "CREATE VIEW expanded_keys AS SELECT * FROM "
           "unnest(ARRAY[1,2],ARRAY['first']) WITH ORDINALITY AS u(a,b,n)")
    check_saved(peers)


def check_saved(peers):
    assert paired(peers, "SELECT * FROM bool_view") == [["f", "t", "f"]]
    assert paired(peers, "SELECT * FROM visible_binding") == [["9", "v"]]
    assert paired(peers, "SELECT * FROM expanded_keys ORDER BY n") == [
        ["1", "first", "1"], ["2", None, "2"]]
