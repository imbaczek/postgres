"""C comparisons for catalog-vector expansion in client metadata queries."""

from returning_portals import bind, compare, describe, execute, parse
from subqueries import paired_statement as paired


def check(peers):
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
    assert paired(peers, "SELECT * FROM expanded_keys ORDER BY n") == [
        ["1", "first", "1"], ["2", None, "2"]]
