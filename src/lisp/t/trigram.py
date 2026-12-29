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
            print(f"PASS {db.count} paired SQL statements", flush=True)


if __name__ == "__main__":
    main()
