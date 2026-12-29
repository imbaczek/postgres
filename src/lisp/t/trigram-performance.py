"""Pin one CPU and compare pg_trgm builds, scalar scans, GIN rechecks and churn."""

import argparse
import json
import os
from pathlib import Path
import random
import re
import runpy
import string


lossy = runpy.run_path(str(Path(__file__).with_name("lossy-index-performance.py")))
reference = lossy["reference"]
from partitioning import copy_into


CASES = {
    "products": ("Aurora Pocket Lantern", "aurora", "Pocket", "Blue"),
    "people": ("Anika Morrison", "morrison", "Anika", "Smith"),
    "random": ("qzxkmj4dsv6ptnyt", "qzxkm", "4dsv", "xyz"),
}


def corpus(kind, rows, seed):
    """Build the same UTF8 bytes outside timing for both clients."""
    rng = random.Random(seed)
    choose = rng.choice
    needle = CASES[kind][0]
    brands = ["Aster", "Gale", "Terra", "Cedar", "Mistral", "Summit", "Alpine", "Juniper"]
    items = ["Trail Camera", "Road Helmet", "Water Bottle", "Travel Pack", "Running Shoe",
             "Travel Adapter", "Ice Box", "Fishing Rod", "Steel Mug", "Hand Pump"]
    colors = ["Blue", "Green", "Black", "Red", "Orange", "White", "Yellow", "Silver"]
    given = ["Marta", "Noah", "Sofia", "Émile", "Oskar", "Julia", "Ethan", "Nadia", "Sasha", "Leo"]
    family = ["Smith", "Khan", "Cruz", "Novak", "O'Brien", "Wójcik", "Kowalski", "Dubois", "Wong"]
    letters = string.ascii_lowercase + string.digits

    def value(i):
        if i % 1000 == 0:
            return needle
        if i % 100 == 1:
            return needle.lower() + " extra"
        if kind == "random" and i == 2:
            return CASES[kind][3]
        if kind == "products":
            return f"{choose(brands)} {choose(items)} {choose(colors)} {rng.randrange(1, 100)}"
        if kind == "people":
            return f"{choose(given)} {choose(family)}"
        return "".join(rng.choices(letters, k=rng.randrange(16, 33)))

    return "".join(f"{i}\t{value(i)}\n" for i in range(rows)).encode()


def predicates(kind):
    needle, long_part, exact, common = CASES[kind]
    typo = needle[:3] + "x" + needle[4:]
    two = typo[:-3] + "j" + typo[-2:]
    return [
        ("short", f"word LIKE '%{exact[:2]}%'", "0.3"),
        ("infix", f"word LIKE '%{exact}%'", "0.3"),
        ("folded", f"word ILIKE '%{long_part}%'", "0.3"),
        ("broad", f"word LIKE '%{common}%'", "0.3"),
        ("exact", f"word % '{needle}'", "1"),
        ("one-typo", f"word % '{typo}'", "0.65"),
        ("two-typos", f"word % '{two}'", "0.3"),
    ]


def diagnostic_scan(work, query, expected):
    if work.control:
        work.control.control("(begin-trigram-measurement)")
    try:
        detail = work.scan(query, expected)
    finally:
        if work.control:
            reply = work.control.control("(end-trigram-measurement)")
    if work.control:
        seeks, calls, cpu = map(int, re.search(r"TRIGRAM=(\d+):(\d+):(\d+)", reply).groups())
        if detail["index"]:
            assert seeks and calls == detail["candidates"], (query, seeks, calls, detail)
        detail.update(posting_seeks=seeks, scalar_calls=calls, scalar_cpu_ns=cpu)
    return detail


def run_case(work, kind, data, runs):
    rows = work.config["rows"]
    db = work.db
    column = "varchar(127)" if kind != "people" else "text"
    db.query(f'CREATE TABLE events (id integer, word {column} COLLATE "C") WITH (autovacuum_enabled=false)')

    def load(peer):
        assert copy_into(peer, "events", data) == f"COPY {rows}\0".encode()

    yield reference["measure_record"](db, work.pid, work.control, work.sample, work.case,
                                      "copy", load, work.ready, work.config, capture_wal=True)
    parts = predicates(kind)
    expected = {}
    for case, predicate, threshold in parts:
        db.query("SET pg_trgm.similarity_threshold = " + threshold)
        sql = "SELECT count(*) FROM events WHERE " + predicate
        count = int(db.query(sql)[0][0])
        assert count > 0, (kind, case, count)
        expected[case] = count
        if case in ("infix", "folded", "two-typos"):
            yield dict(work.measure("heap-" + case, sql, expected=count), matches=count)

    ddl = "CREATE INDEX events_idx ON events USING gin(word gin_trgm_ops)"
    if not work.control:
        ddl += " WITH (fastupdate=off)"
    build = work.measure("build", ddl, operations=rows, write=True)
    build["index_bytes"] = work.size("events_idx")
    if work.control:
        [[node]] = db.query("SELECT relfilenode FROM pg_class WHERE relname='events_idx'")
        result = work.control.control(f'(format t "~&PAYLOAD=~d~%" (gin-posting-payload-bytes {int(node)}))')
        build["posting_bytes"] = int(re.search(r"PAYLOAD=(\d+)", result)[1])
    yield build
    yield work.measure("analyze", "ANALYZE events", operations=rows)
    for case, predicate, threshold in parts:
        db.query("SET pg_trgm.similarity_threshold = " + threshold)
        sql = "SELECT count(*) FROM events WHERE " + predicate
        detail = diagnostic_scan(work, sql, expected[case])
        if work.control and case == "folded":
            assert detail["index"] == "events_idx", (kind, case, detail)
        repetitions = runs if case not in ("short", "broad") else max(2, runs // 10)
        yield dict(work.measure(case, sql, expected=expected[case], runs=repetitions),
                   threshold=threshold, **detail)
    needle = CASES[kind][0]
    sql = (f"SELECT id,similarity(word,'{needle}') FROM events WHERE {parts[-1][1]}"
           f" ORDER BY similarity(word,'{needle}') DESC,id LIMIT 10")
    ranked = db.query(sql)
    assert len(ranked) == 10, ranked
    yield dict(work.measure("ordered", sql, runs=runs), top_ten=ranked)

    for step in (1000, 100, 20):
        sql = f"UPDATE events SET word=word || ' Mk2' WHERE id%{step}=0"
        record = work.measure(f"update-{step}", sql, operations=rows // step, write=True)
        record["index_bytes"] = work.size("events_idx")
        yield record
    count = rows // 100
    yield work.measure("insert", f"INSERT INTO events SELECT i,'{needle}'"
                       f" FROM generate_series({rows},{rows+count-1}) s(i)",
                       operations=count, write=True)
    yield work.measure("delete", f"DELETE FROM events WHERE id<{rows} AND id%100=1",
                       operations=count, write=True)
    yield work.measure("vacuum", "VACUUM events", operations=rows, write=True)
    assert db.query("SELECT count(*) FROM events") == [[str(rows)]]
    db.query("SET pg_trgm.similarity_threshold = 1")
    sql = f"SELECT count(*) FROM events WHERE word % '{needle}'"
    yield dict(work.measure("after-churn", sql, expected=count, runs=runs),
               matches=count, index_bytes=work.size("events_idx"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--rows", type=int, default=100000)
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--queries", type=int, default=20)
    parser.add_argument("--seed", type=int, default=2505)
    parser.add_argument("--cases", choices=tuple(CASES), nargs="+", default=list(CASES))
    args = parser.parse_args()
    if not __debug__ or len(os.sched_getaffinity(0)) != 1:
        parser.error("pin to one CPU and enable assertions")
    if min(args.queries, args.samples) < 1 or args.rows < 10000 or args.rows % 1000:
        parser.error("use positive counts and at least 10000 rows, in multiples of 1000")
    for kind in args.cases:
        data = corpus(kind, args.rows, args.seed)
        for sample in range(1, args.samples + 1):
            answers = []
            with reference["paired_servers"](args.postgres_bin.resolve(), sample) as engines:
                for connections, server in engines:
                    if not server:
                        connections[0].query("CREATE EXTENSION pg_trgm")
                    work = lossy["Workload"](connections, server, sample, "P25." + kind,
                                             dict(rows=args.rows, seed=args.seed))
                    records = list(run_case(work, kind, data, args.queries))
                    answers.append([(r["phase"], r.get("matches"), r.get("top_ten")) for r in records])
                    for record in records:
                        print(json.dumps(record, sort_keys=True), flush=True)
            assert answers[0] == answers[1], answers


if __name__ == "__main__":
    main()
