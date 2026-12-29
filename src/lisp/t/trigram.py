"""Compare native trigram results with the UTF8/C PostgreSQL pg_trgm extension."""

import argparse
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
            print(f"PASS {db.count} paired SQL statements", flush=True)


if __name__ == "__main__":
    main()
