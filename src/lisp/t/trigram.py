"""Compare native trigram results with the UTF8/C PostgreSQL pg_trgm extension."""

import argparse
import json
from contextlib import closing
from pathlib import Path

from partitioning import Connection, Pair, c_server, copy_into, owned_server


DATA = Path(__file__).resolve().parents[3] / "contrib" / "pg_trgm" / "data"


def scalar_checks(db):
    db("SELECT similarity('postgres','postgress'), similarity('wow','WOWa '),"
       " similarity('---','####---'), similarity('',''), similarity(NULL,'abc'),"
       " similarity('ABC'::varchar(4),'abc'::text), similarity('aaa','aaaaaaaa')")
    db("SELECT similarity('a😀b','a b'), similarity('café','cafe'), similarity('猫','猫')")
    db("SELECT similarity('x',1)", "42883")
    db("""SELECT similarity('a' COLLATE "C",'a' COLLATE "POSIX")""", "42P21")
    db("""SELECT similarity('x'::varchar COLLATE "C",'X'::text)""")
    db("SELECT similarity('x')", "42883")
    db("CREATE TABLE words (id integer, word text COLLATE \"C\")")
    words = [line for name in ("trgm.data", "trgm_utf8.data")
             for line in (DATA / name).read_bytes().splitlines()]
    words.extend([b"", b"---", b"a_a", b"a b", b"AbCd", b"a" * 65536, b"\\N"])
    data = b"".join(str(i).encode() + b"\t" + word + b"\n" for i, word in enumerate(words))
    for peer in (db.local, db.reference):
        assert copy_into(peer, "words", data) == f"COPY {len(words)}\0".encode()
    answers = db("SELECT id,similarity(word,'qwertyu0988'),similarity(word,'gwertyu1988'),"
                 " similarity(word,'Mathematics'),similarity(word,word) FROM words ORDER BY id")
    assert len(answers) == len(words)
    print(f"PASS {len(words)} words, four C float4 comparisons each", flush=True)


def threshold_checks(db):
    """Reuse inferred parameters and literal predicates through GUC changes."""
    from binary_values import bind, cycle, frame, parse

    peers = (db.reference, db.local)
    name = b"trgm"
    statement = "SELECT $1 % $2, 'wow' % 'wowa', similarity_op($1,$2)"
    for peer in peers:
        assert cycle(peer, [parse(statement, (), name)]) == []

    def check(expected):
        request = [bind([b"wow", b"wowa"], statement=name), frame(b"E", b"\0" * 5)]
        results = [cycle(peer, request, portal_control=True) for peer in peers]
        assert results[0] == results[1], results
        rows = [db.local.data_row(row) for kind, row in results[1] if kind == b"D"]
        assert rows == [[expected] * 3], rows
        db("SHOW pg_trgm.similarity_threshold")
        db("SELECT current_setting('pg_trgm.similarity_threshold')")
        db("SELECT name,setting,context,vartype,source FROM pg_settings"
           " WHERE name='pg_trgm.similarity_threshold'")

    check("t")
    db("SELECT '3' % '2', NULL % NULL, NULL::text % 'a', 5 % '2', '5' % 2")
    db("""SELECT 'a'::text % 'abc'::varchar, 'a'::"char" % 'A', 'a'::name % 'a'""")
    db("SELECT proname,provolatile,proisstrict FROM pg_proc"
       " WHERE proname IN ('similarity','similarity_op') ORDER BY 1")
    db("SELECT p.proname,o.oprcom=o.oid,o.oprrest::oid,o.oprjoin::oid FROM pg_operator o"
       " JOIN pg_proc p ON o.oprcode::oid=p.oid WHERE o.oprname='%' AND o.oprleft=25")
    db("""SELECT 'a' COLLATE "C" % 'a' COLLATE "POSIX" """, "42P21")
    db("SET pg_trgm.similarty_threshold = 0.5", "42602")
    db("SELECT set_config('pg_trgm.typo','x',false)", "42602")
    db("RESET pg_trgm.typo", "42602")
    db("SHOW pg_trgm.typo", "42704")
    db("SELECT current_setting('pg_trgm.typo',true)")
    db("SET pg_trgm.similarity_threshold = 0.50000001")
    check("f")
    db("BEGIN")
    db("SET LOCAL pg_trgm.similarity_threshold TO 0.5")
    check("t")
    db("SAVEPOINT t")
    db("SELECT set_config('pg_trgm.similarity_threshold','1',true)")
    check("f")
    db("SELECT 'abc' % 'ABC', '' % '', '---' % '---', 'ab' % 'ba'")
    db("ROLLBACK TO t")
    check("t")
    db("COMMIT")
    check("f")
    db("BEGIN")
    db("SET pg_trgm.similarity_threshold TO 0")
    check("t")
    db("SELECT 'abc' % 'xyz', '' % '', '---' % 'abc', NULL % 'x'")
    db("ROLLBACK")
    check("f")
    for value in ("-0.1", "1.01", "oops", "NaN", "Infinity", "-Infinity"):
        db(f"SET pg_trgm.similarity_threshold TO '{value}'", "22023")
    check("f")
    db("RESET pg_trgm.similarity_threshold")
    check("t")
    db("SET pg_trgm.similarity_threshold = 1")
    db("SET pg_trgm.similarity_threshold = DEFAULT")
    check("t")
    db("CREATE TABLE threshold_probe (id integer, word text)")
    db("INSERT INTO threshold_probe VALUES (1,'wow'),(2,'wowa'),(3,'WOW'),(4,'wowab')")
    db("CREATE INDEX unstable ON threshold_probe(id) WHERE word % 'wow'", "42P17")
    from lossy_indexes import suspend_first
    for peer in peers:
        first, execute = suspend_first(peer, "SELECT id FROM threshold_probe WHERE word % 'wow'")
        assert first == [["1"]], first
        peer.query("SET LOCAL pg_trgm.similarity_threshold = 1")
        remainder = []
        for _ in range(4):
            packet = cycle(peer, [execute], portal_control=True)
            remainder.extend(peer.data_row(row) for kind, row in packet if kind == b"D")
            if packet[-1][0] == b"C":
                break
        assert packet[-1][0] == b"C" and remainder == [["3"]], (packet, remainder)
        peer.query("COMMIT")
    check("t")
    print("PASS threshold, prepared execution, suspended portal, rollback and RESET", flush=True)


def opclass_checks(db):
    from lossy_indexes import check_index_identity

    check_index_identity(db, "names_gin", "gin", "gin_trgm_ops")
    db("SELECT pg_get_indexdef('names_gin'::regclass),"
       " pg_get_indexdef('names_gin'::regclass,1,true)")
    db("SELECT attname,atttypid,atttypmod,attstorage,attcollation FROM pg_attribute"
       " WHERE attrelid='names_gin'::regclass AND attnum=1")
    rows = db("SELECT opcname,opcdefault,opcintype,opckeytype FROM pg_opclass"
              " WHERE opcname='gin_trgm_ops'")
    assert rows == [["gin_trgm_ops", "f", "25", "23"]], rows
    rows = db("SELECT a.amopstrategy,o.oprname FROM pg_opfamily f"
              " JOIN pg_amop a ON a.amopfamily=f.oid JOIN pg_operator o ON o.oid=a.amopopr"
              " WHERE f.opfname='gin_trgm_ops' AND a.amopstrategy IN (1,3,4)"
              " ORDER BY a.amopstrategy")
    assert rows == [["1", "%"], ["3", "~~"], ["4", "~~*"]], rows
    rows = db("SELECT a.amprocnum,p.proname,p.proargtypes,p.prorettype FROM pg_opfamily f"
              " JOIN pg_amproc a ON a.amprocfamily=f.oid JOIN pg_proc p ON p.oid=a.amproc::oid"
              " WHERE f.opfname='gin_trgm_ops' ORDER BY a.amprocnum")
    assert len(rows) == 5, rows


def name_data():
    values = [
        None, "", "!!!", "a", "ab", "abc", "ABC", "A😀bc", "猫", "café", "cafe",
        "postgres", "postgress", "PostgreSQL", "postgrest", "postGRET", "PosTgre",
        "postgreQ", "postgre postgre", "postgre!fox", "xpostgret", "xxxpostgreyyy",
        "repost post gre ost tgr stg", "postgresql.org", "abb post🚲gre!", "zzzzzz",
        "a%postgre", "a_postgre", "a\\postgre", "a?postgre", "abCat", "☃Postgre☃",
        "wow", "wowa", "wowab", "WOW Wow", "WOWZERS", "bobcat", "aaa", "aaa" * 42,
    ]
    values.extend(f"Generic item {i % 319:03} series {i % 49:02} standard size"
                  for i in range(16000))
    return "".join(f"{i}\t" + ("\\N" if value is None else value.replace("\\", "\\\\")) + "\n"
                   for i, value in enumerate(values)).encode()


def rescan_checks(db):
    """Build fresh portals on both sides of threshold zero from one Parse."""
    from binary_values import bind, cycle, frame, parse
    from lossy_indexes import access_path

    sql = "SELECT count(*) FROM names WHERE word % 'postgress'"
    access_path(db.local, sql, "names_gin")
    name = b"trgm-index"
    # The C GIN plan misses disjoint and empty sets at threshold zero.
    # Use its heap-only twin as the prepared scalar oracle at every threshold.
    for peer in (db.local, db.reference):
        statement = sql if peer is db.local else sql.replace("FROM names", "FROM plain_names")
        assert not cycle(peer, [parse(statement, (), name)])
    for value in ("0.3", "0", "1", "0.5"):
        db("SET pg_trgm.similarity_threshold = " + value)
        expected = db(sql.replace("FROM names", "FROM plain_names"))
        for peer in (db.local, db.reference):
            packets = cycle(peer, [bind([], statement=name), frame(b"E", b"\0" * 5)], portal_control=True)
            rows = [peer.data_row(body) for kind, body in packets if kind == b"D"]
            assert rows == expected, ("native" if peer is db.local else "C", value, rows, expected)
    db("RESET pg_trgm.similarity_threshold")
    # Prove case-folded and partially matching postings survive to heap recheck.
    for predicate in ("word LIKE '%postgre%'", "word % 'postgress'"):
        sql = "EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) SELECT id FROM names WHERE " + predicate
        [[body]] = db.local.query(sql)
        node = json.loads(body)[0]["Plan"]["Plans"][0]
        assert node["Node Type"] == "Filter" and node["Rows Removed by Filter"] > 0, node
        assert node["Actual Rows"] > 0 and node["Plans"][0]["Index Name"] == "names_gin", node
    print("PASS prepared GIN rescans across threshold zero and false-positive rechecks", flush=True)


def index_checks(db):
    from lossy_indexes import compare_scan

    tables = ("names", "plain_names")
    data = name_data()
    for table in tables:
        db(f'CREATE TABLE {table} (id integer, word varchar(127) COLLATE "C")'
           ' WITH (autovacuum_enabled=false)')
        for peer in (db.local, db.reference):
            assert copy_into(peer, table, data) == f"COPY {data.count(bytes([10]))}\0".encode()
    db("CREATE INDEX bad ON names USING gin (word)", "42704")
    db("CREATE INDEX bad ON names USING gin (id gin_trgm_ops)", "42804")
    db("CREATE INDEX bad ON names USING gin (word jsonb_ops)", "42804")
    db("CREATE INDEX names_gin ON names USING gin (word gin_trgm_ops)")
    opclass_checks(db)
    db("ANALYZE names")
    rescan_checks(db)
    db.restart()
    opclass_checks(db)
    indexed = [
        "word LIKE '%postgre%'", "word ILIKE '%postgre%'", "word LIKE 'postgre%'",
        "word ILIKE '%postgre_'", "word ILIKE '%postgre%fox%'", "word ILIKE '%😀bc'",
        r"word LIKE 'a\%postgre'", r"word ILIKE 'a\_postgre'", r"word LIKE 'a\\postgre'",
        "word LIKE 'a#%postgre' ESCAPE '#'", "word LIKE '%aaa%'", "word LIKE '%no_such%'",
        "word LIKE '%postgre%' AND id > 17", "word % 'postgress'", "'postgress' % word",
        "word % 'wow'", "word % 'aaa'", "word % 'cafe'",
    ]
    fallback = ["word LIKE '%ab%'", "word LIKE '%_%'", "word ILIKE '%猫%'",
                "word LIKE '%%'", "word LIKE ''", "word % '---'", "word % ''",
                "word NOT LIKE '%postgre%'", "word LIKE '%item%'", "word % NULL"]
    for condition in indexed + fallback:
        compare_scan(db, "names", condition, "names_gin" if condition in indexed else None)
    db("SELECT id,similarity(word,'postgress') FROM names WHERE word % 'postgress'"
       " ORDER BY similarity(word,'postgress') DESC, id LIMIT 7")
    for threshold in ("0", "0.5", "0.50000001", "1"):
        db("SET pg_trgm.similarity_threshold=" + threshold)
        if threshold == "0":
            db.reference.query("SET enable_bitmapscan=off")
        try:
            for word in ("wow", "postgress", "aaa"):
                compare_scan(db, "names", f"word % '{word}'", "names_gin" if threshold != "0" else None)
        finally:
            if threshold == "0":
                db.reference.query("RESET enable_bitmapscan")
    db("RESET pg_trgm.similarity_threshold")
    db("SET work_mem = '64kB'")
    compare_scan(db, "names", "word % 'postgress'")
    db("RESET work_mem")
    for table in tables:
        db(f"INSERT INTO {table} VALUES (17000,'postgres'),(17001,NULL),(17002,'PostgreSQL')")
        db(f"UPDATE {table} SET word='A_postgre' WHERE id IN (0,1,39,850)")
        db(f"UPDATE {table} SET word=NULL WHERE id IN (11,12,17002)")
        db(f"DELETE FROM {table} WHERE id IN (20,21,17001,5000)")
        db(f"VACUUM ANALYZE {table}")
    for condition in indexed:
        compare_scan(db, "names", condition, "names_gin")
    db("ALTER TABLE names ALTER COLUMN id TYPE bigint")
    opclass_checks(db)
    compare_scan(db, "names", "word % 'postgress'", "names_gin")
    db('CREATE TABLE numbered (word text COLLATE "POSIX")')
    db("INSERT INTO numbered VALUES ('1234'),('2345')")
    db("CREATE INDEX numbered_gin ON numbered USING gin (word gin_trgm_ops)")
    db("ALTER TABLE numbered ALTER COLUMN word TYPE int USING word::int", "42804")
    db("SELECT word FROM numbered WHERE word LIKE '%234%' ORDER BY word")
    db("SELECT pg_get_indexdef('numbered_gin'::regclass)")
    print("PASS text and varchar GIN, heap rechecks, writes, VACUUM and restart", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    with c_server(args.postgres_bin.resolve()) as port, closing(Connection(port)) as reference:
        reference.query("CREATE EXTENSION pg_trgm")
        with owned_server() as server, closing(Pair(server, reference)) as db:
            scalar_checks(db)
            threshold_checks(db)
            index_checks(db)
            print(f"PASS {db.count} paired SQL statements", flush=True)


if __name__ == "__main__":
    main()
