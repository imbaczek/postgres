"""Publisher-side filter validation without an active logical slot."""

from functools import partial

from returning_portals import bind, compare, describe, execute, parse
from subqueries import paired_statement


CATALOG = """SELECT pubname,schemaname,tablename,attnames::text,rowfilter
             FROM pg_catalog.pg_publication_tables WHERE pubname='pub_ddl'"""
EXPRESSION = """SELECT pg_get_expr(qual,relid),pg_get_expr(qual,relid,true)
                FROM pg_get_publication_tables('pub_ddl')"""


MEMBERSHIP = """FROM pg_catalog.pg_publication_rel r
                JOIN pg_catalog.pg_publication p ON r.prpubid=p.oid"""
SAME_MEMBER = ("SELECT r.oid::bigint=h.id " + MEMBERSHIP
               + " JOIN pub_history h ON p.pubname=h.pub ORDER BY h.pub")
INITIAL_FILTER = "ALTER PUBLICATION pub_ddl SET TABLE pub_fixture WHERE (k % 2 = 0 AND k <> 4)"


def check(peers):
    query = partial(paired_statement, peers)
    query("CREATE TABLE pub_fixture (k integer PRIMARY KEY, label text, ok boolean)")
    query("CREATE TABLE pub_arrays(k int PRIMARY KEY, v int[], doc text)")
    for expr in ("v[1]=1", "v[1:2]=ARRAY[1,2]", "doc IS JSON", "doc::int=1", "k::text='1'"):
        query(f"CREATE PUBLICATION pub_expr FOR TABLE pub_arrays WHERE ({expr})", "0A000")
    query("CREATE PUBLICATION pub_expr FOR TABLE pub_arrays WHERE (array_length(v,1)>1 AND k::bigint > 0)")
    query("DROP PUBLICATION pub_expr")
    query("DROP TABLE pub_arrays")
    for targets in ("ALL TABLES, ALL SEQUENCES", "ALL SEQUENCES, ALL TABLES"):
        query("CREATE PUBLICATION pub_ddl FOR " + targets)
        assert query("SELECT puballtables,puballsequences FROM pg_publication "
                     "WHERE pubname='pub_ddl'") == [["t", "t"]]
        query("BEGIN")
        query("CREATE TABLE pub_staged(k int)")
        query("INSERT INTO pub_staged VALUES(1)")
        query("UPDATE pub_staged SET k=2", "55000")
        query("ROLLBACK")
        query("DROP PUBLICATION pub_ddl")
    query("CREATE PUBLICATION pub_ddl")
    assert query(CATALOG) == []
    query("ALTER PUBLICATION pub_ddl ADD TABLE pub_fixture WHERE (label <> '')")
    assert query(CATALOG) == [["pub_ddl", "public", "pub_fixture", "{k,label,ok}", "(label <> ''::text)"]]
    for predicate, error in (("19", "42804"), ("missing > 8", "42703"), ("random()>0", "0A000"),
                             ("k = (SELECT 1)", "0A000")):
        query(f"ALTER PUBLICATION pub_ddl SET TABLE pub_fixture WHERE ({predicate})", error)
    assert query(EXPRESSION) == [["(label <> ''::text)", "label <> ''::text"]]
    query("INSERT INTO pub_fixture VALUES (1,'in', TRUE)")
    # Check every possible action before scanning any rows, even empty plans.
    for statement in (
        "UPDATE pub_fixture SET k=2 WHERE false",
        "DELETE FROM pub_fixture WHERE k=0",
        "INSERT INTO pub_fixture VALUES (3) ON CONFLICT(k) DO UPDATE SET k=42",
        "MERGE INTO pub_fixture USING (VALUES (7)) s(v) ON k=v WHEN MATCHED THEN DELETE",
    ):
        query(statement, "42P10")
    sql = "UPDATE pub_fixture SET k=4"
    replies = compare(peers, [parse(sql), describe(b"S"), bind(()), execute()], sql)
    assert replies[-3][0] == b"2" and replies[-2][1][0] == "42P10", replies
    assert query("SELECT k FROM pub_fixture") == [["1"]]
    query("ALTER PUBLICATION pub_ddl SET (publish='insert,delete')")
    query("UPDATE pub_fixture SET k=2")
    query("DELETE FROM pub_fixture", "42P10")
    query("ALTER PUBLICATION pub_ddl SET TABLE pub_fixture WHERE (NULL)")
    assert query(CATALOG)[0][-1] == "NULL::boolean"
    query(INITIAL_FILTER)
    query("CREATE TABLE pub_typed(id uuid PRIMARY KEY)")
    query("CREATE PUBLICATION pub_uuid FOR TABLE pub_typed WHERE (id > '00000000-0000-0000-0000-000000000001'::uuid)")
    query("CREATE TABLE pub_history(pub text,id bigint)")
    query("INSERT INTO pub_history SELECT p.pubname::text,r.oid::bigint " + MEMBERSHIP
          + " WHERE p.pubname IN ('pub_ddl','pub_uuid')")
    query("ALTER PUBLICATION pub_ddl SET (publish='insert,update,delete,truncate')")
    query("CREATE TABLE pub_no_key (k int NOT NULL UNIQUE)")
    query("ALTER PUBLICATION pub_ddl ADD TABLE pub_no_key")
    query("UPDATE pub_no_key SET k=1", "55000")
    query("DELETE FROM pub_no_key", "55000")
    query("DROP TABLE pub_no_key")
    assert query(CATALOG)[0][-1] == "(((k % 2) = 0) AND (k <> 4))"
    print("publication: filter, metadata and replica identity checks PASS", flush=True)


def check_restart(peers):
    query = partial(paired_statement, peers)
    assert query(CATALOG)[0][-1] == "(((k % 2) = 0) AND (k <> 4))"
    assert query(SAME_MEMBER) == [["t"], ["t"]]
    query(INITIAL_FILTER)
    query("ALTER PUBLICATION pub_uuid SET TABLE pub_typed WHERE (id > '00000000-0000-0000-0000-000000000001'::uuid)")
    assert query(SAME_MEMBER) == [["t"], ["t"]]
    query("ALTER PUBLICATION pub_ddl SET TABLE pub_fixture WHERE (k>10)")
    query(INITIAL_FILTER)
    assert query(SAME_MEMBER) == [["f"], ["t"]]
    query("DROP PUBLICATION pub_uuid")
    query("DROP TABLE pub_typed")
    query("DROP TABLE pub_history")
    query("UPDATE pub_fixture SET k=5 WHERE k=2")
    assert query("SELECT k FROM pub_fixture") == [["5"]]
    query("DROP TABLE pub_fixture")
    query("CREATE TABLE pub_fixture (k integer)")
    assert query(CATALOG) == []
    query("UPDATE pub_fixture SET k=3")
    query("DROP PUBLICATION pub_ddl")
    print("publication: restart, ALTER and identity reuse PASS", flush=True)
