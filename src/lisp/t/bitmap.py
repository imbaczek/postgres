"""Compare bounded bitmap scans to PostgreSQL and a heap-only copy."""

import argparse
from contextlib import closing
import json
from pathlib import Path

from partitioning import Connection, Pair, c_server, copy_into, owned_server
from binary_values import bind, cycle, frame, parse
from parking_wire import explain_text


def plans(node):
    yield node
    for child in node.get("Plans", []):
        yield from plans(child)


def analyze(peer, query, timing=False):
    [[body]] = peer.query(f"EXPLAIN (ANALYZE, TIMING {'ON' if timing else 'OFF'}, FORMAT JSON) {query}")
    return json.loads(body)[0]["Plan"]


def fixture(db):
    """Use the two prime periods and row width from regress/sql/bitmapops.sql."""
    db("CREATE TABLE hits(id int, a int, b int, note text) WITH (autovacuum_enabled=false)")
    db("CREATE TABLE plain_hits(id int, a int, b int, note text) WITH (autovacuum_enabled=false)")
    rows = (f"{i}\t{i % 53}\t{i % 59}\t{'x' * 106}\n" for i in range(1, 70001))
    data = ("".join(rows) + "70001\t\\N\t1\tnull a\n70002\t1\t\\N\tnull b\n70003\t\\N\t\\N\tboth\n").encode()
    for peer in (db.local, db.reference):
        for table in ("hits", "plain_hits"):
            assert copy_into(peer, table, data) == b"COPY 70003\0"
    db("CREATE INDEX hits_a ON hits(a)")
    db("CREATE INDEX hits_b ON hits(b)")
    db("ANALYZE hits")
    db("ANALYZE plain_hits")


def check(db, condition, expected, budget=4 << 20, *, lossy=False):
    """Check all values and multiplicities, including exact/lossy overlap."""
    query = "SELECT id FROM hits WHERE " + condition
    plain = query.replace("FROM hits", "FROM plain_hits")
    reference = sorted(db.reference.query(query))
    actual = sorted(db.local.query(query))
    assert reference == actual == sorted(db.local.query(plain)), (query, len(reference), len(actual))
    assert len({row[0] for row in actual}) == len(actual), query
    assert db("SELECT count(*) FROM hits WHERE " + condition) == [[str(len(actual))]]
    tree = analyze(db.local, query, timing=True)
    nodes = list(plans(tree))
    assert expected in {node["Node Type"] for node in nodes}, (query, expected, tree)
    assert tree["Actual Rows"] == len(actual), (query, tree)
    if expected == "Seq Scan":
        assert not any(node["Node Type"].startswith("Bitmap") for node in nodes)
        return actual
    heap, = [node for node in nodes if node["Node Type"] == "Bitmap Heap Scan"]
    assert 0 < heap["Native Bitmap Bytes"] <= budget and not heap["Native All Pages"], heap
    assert heap["Actual Rows"] == heap["Native Rechecked Rows"] >= len(actual), heap
    assert heap["Actual Total Time"] >= heap["Actual Startup Time"] >= 0
    assert heap["Total Cost"] >= heap["Startup Cost"] > 0
    if lossy:
        assert heap["Exact Heap Blocks"] > 0 and heap["Lossy Heap Blocks"] > 0, heap
        assert heap["Native Rechecked Rows"] > len(actual), heap
    if budget > 65536:
        assert heap["Lossy Heap Blocks"] == 0, heap
    producers = [node for node in nodes if node["Node Type"] == "Bitmap Index Scan"]
    assert len(producers) >= 2 and all(node["Index Name"] in ("hits_a", "hits_b") for node in producers)
    assert all(node["Parent Relationship"] == "Member" for node in producers)
    assert sum(node["Actual Rows"] for node in producers) >= len(actual)
    return actual


def bitmapops(db):
    for memory in ("4MB", "64kB"):
        db(f"SET work_mem = '{memory}'")
        small = memory == "64kB"
        budget = 65536 if small else 4 << 20
        for frozen in (False, True):
            if frozen:
                db("VACUUM FREEZE hits")
            assert len(check(db, "a=1 AND b=1", "BitmapAnd", budget, lossy=small)) == 23
            assert len(check(db, "a=1 OR b=1", "BitmapOr", budget)) == 2487
            check(db, "(a=1 OR b=1) AND (b=2 OR a=2)", "BitmapAnd", budget, lossy=small)
    db("SET work_mem = '4MB'")
    for predicate in ("a=1 OR b=1 OR a=1", "(a=1 AND b=1) OR (a=2 AND b=2)",
                      "a=1 OR (b=1 AND id<100)", "a=1 OR b=1000", "a=1 OR a=2",
                      "(1=a OR 1=b) AND id%2=0", "a < 1 OR b < 1"):
        check(db, predicate, "BitmapOr")
    check(db, "a=1 AND b=1 AND id%2=0", "BitmapAnd")
    check(db, "a=1 OR id=7", "Seq Scan")
    check(db, "a=1 OR b IS NULL", "Seq Scan")
    check(db, "a>0 OR b>0", "Seq Scan")
    check(db, " OR ".join(f"a={i}" for i in range(9)), "Seq Scan")
    plan = explain_text(db.local, "EXPLAIN (ANALYZE) SELECT id FROM hits WHERE a=1 OR b=1")
    assert all(word in plan for word in ("Bitmap Heap Scan on hits", "BitmapOr", "Bitmap Index Scan on hits_a",
                                         "Bitmap Index Scan on hits_b", "Heap Blocks: exact=", "Bitmap Bytes:")), plan
    short = "SELECT id FROM hits WHERE a=1 OR b=1 LIMIT 1"
    assert "Seq Scan" in explain_text(db.local, "EXPLAIN " + short)
    assert db(short) == [["1"]]
    db("SELECT id,note FROM hits WHERE a=1 OR b=1 ORDER BY id DESC LIMIT 17")
    for table in ("hits", "plain_hits"):
        db(f"UPDATE {table} SET note='unchanged keys' WHERE a=1 AND b=1")
    assert len(db("SELECT id FROM hits WHERE a=1 AND b=1 AND note='unchanged keys' ORDER BY id")) == 23
    assert len(check(db, "a=1 AND b=1", "BitmapAnd")) == 23
    for table in ("hits", "plain_hits"):
        db(f"DELETE FROM {table} WHERE id=1")
    assert len(check(db, "a=1 AND b=1", "BitmapAnd")) == 22
    print("PASS bitmapops exact, lossy, repeated, incomplete and broad arms, residuals and sort", flush=True)


def rebind(db):
    statement = b"bitmap_keys"
    peers = (db.reference, db.local)
    query = "SELECT id FROM hits WHERE a=$1 OR b=$2 ORDER BY id"
    for peer in peers:
        assert not cycle(peer, [parse(query, (20, 20), statement)])
    for a, b in ((1, 1), (None, None), (1 << 35, 3), (3, None), (None, 2), (1, 1)):
        params = [str(x).encode() if x is not None else None for x in (a, b)]
        packets = [bind(params, statement=statement), frame(b"E", bytes(5))]
        reference, local = [cycle(peer, packets, portal_control=True) for peer in peers]
        assert local == reference and local[-1][0] == b"C", (a, b, local[:2], reference[:2])
    name = b"bitmap_explain"
    assert not cycle(db.local, [parse("EXPLAIN (COSTS OFF) " + query, (20, 20), name)])
    for ddl, wanted in ((None, "BitmapOr"), ("DROP INDEX hits_b", "Seq Scan on hits"),
                        ("CREATE INDEX hits_b ON hits(b)", "BitmapOr")):
        if ddl:
            db(ddl)
        packets = [bind([b"1", b"2"], statement=name), frame(b"E", bytes(5))]
        rows = cycle(db.local, packets, portal_control=True)
        plan = "\n".join(db.local.data_row(body)[0] for kind, body in rows if kind == b"D")
        assert wanted in plan, (ddl, wanted, plan)
        request = [bind([b"1", b"2"], statement=statement), frame(b"E", bytes(5))]
        wanted_rows, actual = [cycle(peer, request, portal_control=True) for peer in peers]
        assert actual == wanted_rows and len(actual) > 2000, ddl
    print("PASS cached OR bindings including NULL, out-of-width keys, DROP and recreate", flush=True)


def moving_zone(db):
    """A local midnight can move into the unvisited suffix during Execute."""
    from lossy_indexes import suspend_first

    db("CREATE TABLE clocked (id int, k int, instant timestamptz, wall timestamp)")
    db("INSERT INTO clocked SELECT i,i,CASE WHEN i=2 THEN timestamptz '2024-01-01 05:00+00' "
       "ELSE timestamptz '2023-02-01 00:00+00' END, "
       "CASE WHEN i=2 THEN timestamp '2024-01-02 00:00' ELSE timestamp '2023-02-01' END "
       "FROM generate_series(1,6000) s(i)")
    db("CREATE INDEX clocked_k ON clocked(k)")
    db("CREATE INDEX clocked_t ON clocked(instant)")
    db("CREATE INDEX clocked_w ON clocked(wall)")
    db("ANALYZE clocked")
    assert db("SELECT id FROM clocked WHERE wall=date '2024-01-02'") == [["2"]]
    for term in ("wall=date '2024-01-02'", "date '2024-01-02'=wall"):
        query = "SELECT id FROM clocked WHERE k=1 OR " + term
        assert "BitmapOr" in explain_text(db.local, "EXPLAIN " + query)
        assert db(query + " ORDER BY id") == [["1"], ["2"]]
    query = "SELECT id FROM clocked WHERE k=1 OR instant=date '2024-01-01'"
    assert "Seq Scan" in explain_text(db.local, "EXPLAIN " + query)
    db.reference.query("SET enable_bitmapscan=off")
    for peer in (db.local, db.reference):
        rows, _ = suspend_first(peer, query)
        try:
            assert rows == [["1"]], rows
            peer.query("SET LOCAL TIME ZONE 'America/New_York'")
            rest = cycle(peer, [frame(b"E", b"active\0" + bytes(4))], portal_control=True)
            assert [peer.data_row(body) for kind, body in rest if kind == b"D"] == [["2"]], rest[:2]
        finally:
            peer.query("COMMIT")
    db.reference.query("RESET enable_bitmapscan")
    db("DROP TABLE clocked")
    print("PASS live TimeZone across suspended Execute", flush=True)


def partitions(db):
    db("CREATE TABLE shards(id bigint, a int, b int, note text) PARTITION BY RANGE(id)")
    db("CREATE TABLE shard_one PARTITION OF shards FOR VALUES FROM (0) TO (35001)")
    db("CREATE TABLE shard_two(b int, note text, a int, id bigint)")
    db("ALTER TABLE shards ATTACH PARTITION shard_two FOR VALUES FROM (35001) TO (80000)")
    db("INSERT INTO shards SELECT id,a,b,note FROM hits")
    for table in ("shard_one", "shard_two"):
        db(f"CREATE INDEX {table}_a ON {table}(a)")
        db(f"CREATE INDEX {table}_b ON {table}(b)")
        db(f"ANALYZE {table}")
    for cond in ("a=1 AND b=1", "a=1 OR b=1"):
        query = "SELECT id,note FROM shards WHERE " + cond
        assert db(query + " ORDER BY id")
        tree = analyze(db.local, query)
        observed = {node["Relation Name"] for node in plans(tree) if node["Node Type"] == "Bitmap Heap Scan"}
        assert observed == {"shard_one", "shard_two"}, tree
    db("DROP TABLE shards")
    print("PASS Append with distinct bitmap owners and reordered leaf columns", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    with c_server(args.postgres_bin.resolve()) as port, closing(Connection(port)) as reference:
        with owned_server() as server, closing(Pair(server, reference)) as db:
            fixture(db)
            bitmapops(db)
            rebind(db)
            moving_zone(db)
            partitions(db)
            print(f"PASS {db.count} paired SQL statements", flush=True)


if __name__ == "__main__":
    main()
