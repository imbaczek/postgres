"""Compare covering B-tree semantics and heap visibility with PostgreSQL."""

import argparse
from contextlib import closing
from pathlib import Path
import random

from bitmap import analyze, plans
from partitioning import Connection, Pair, c_server, copy_into, owned_server
from parking_wire import explain_text


def index_description(db, name):
    """Check all attributes, and the shorter key-only operator and collation vectors."""
    oid = f"'{name}'::regclass"
    db(f"SELECT relnatts FROM pg_class WHERE oid={oid}")
    rows = db("SELECT indnatts,indnkeyatts,indkey,indclass,indcollation,indisunique,"
              f"indnullsnotdistinct FROM pg_index WHERE indexrelid={oid}")
    assert len(rows) == 1, (name, rows)
    db("SELECT attnum,attname,atttypid,atttypmod,attstorage,attcollation FROM pg_attribute"
       f" WHERE attrelid={oid} AND attnum>0 ORDER BY attnum")
    db(f"SELECT pg_get_indexdef({oid})")
    for pos in range(1, int(rows[0][0]) + 2):
        db(f"SELECT pg_get_indexdef({oid},{pos},true)")
    return rows[0]


def catalog_checks(db):
    """Adapt index_including.sql, including repeated positions and name collisions."""
    db("CREATE TABLE inc(a int,b bigint,c text,d numeric)")
    db("CREATE UNIQUE INDEX inc_ab ON inc(a,b) INCLUDE (a,c,c) NULLS NOT DISTINCT")
    assert index_description(db, "inc_ab")[:3] == ["5", "2", "1 2 1 3 3"]
    db("INSERT INTO inc VALUES (1,2,'first',1.0),(NULL,3,NULL,2.50)")
    for pair in ("1,2", "NULL,3"):
        db(f"INSERT INTO inc VALUES ({pair},'different',3.00)", "23505")
    db("CREATE INDEX inc_expr ON inc(a,(b+1)) INCLUDE (d,c) WHERE a>0")
    assert index_description(db, "inc_expr")[:3] == ["4", "2", "1 0 4 3"]
    db("CREATE INDEX inc_bad ON inc(a) INCLUDE (missing)", "42703")
    db("CREATE INDEX inc_bad ON inc(a) INCLUDE ((b))", "0A000")
    db("CREATE INDEX inc_bad ON inc(a) INCLUDE ((b+1))", "0A000")
    db("CREATE INDEX inc_bad ON inc USING brin(a) INCLUDE (b)", "0A000")
    db("CREATE INDEX inc_bad ON inc(a) INCLUDE (" + ",".join(["c"] * 32) + ")", "54011")
    db("ALTER TABLE inc RENAME COLUMN c TO note")
    index_description(db, "inc_ab")
    db("ALTER TABLE inc DROP COLUMN note")
    assert not db("SELECT relname FROM pg_class WHERE relname IN ('inc_ab','inc_expr')")
    db("DROP TABLE inc")
    print("PASS INCLUDE attribute numbering, duplicate names, constraints and dependencies", flush=True)


def constraint_checks(db):
    db("CREATE TABLE ccon(k int, x text, value name, i int,"
       " CONSTRAINT px PRIMARY KEY(k) INCLUDE(x,value), UNIQUE(i) INCLUDE (k))")
    db("ALTER TABLE ccon ADD CONSTRAINT qx UNIQUE(x) INCLUDE(i)")
    db("CREATE UNIQUE INDEX temp_inc ON ccon(value) INCLUDE(x,i)")
    db("ALTER TABLE ccon ADD CONSTRAINT ux UNIQUE USING INDEX temp_inc")
    query = ("SELECT conname,conkey,pg_get_constraintdef(oid) FROM pg_constraint"
             " WHERE conrelid='ccon'::regclass AND contype IN ('u','p') ORDER BY 1")
    rows = db(query)
    assert len(rows) == 4 and all(" INCLUDE (" in definition for _, _, definition in rows)
    for name in ("px", "qx", "ux", "ccon_i_k_key"):
        index_description(db, name)
    db("INSERT INTO ccon VALUES (1,NULL,NULL,NULL),(2,NULL,NULL,NULL)")
    db("INSERT INTO ccon VALUES (1,'different','different',3)", "23505")
    db("CREATE TABLE cplain(k int, x text, i int)")
    db("CREATE UNIQUE INDEX cplain_ix ON cplain(k) INCLUDE (i,x)")
    db("ALTER TABLE cplain ADD PRIMARY KEY USING INDEX cplain_ix")
    db("INSERT INTO cplain VALUES (1,NULL,NULL)")
    db("SELECT conkey,pg_get_constraintdef(oid) FROM pg_constraint"
       " WHERE conrelid='cplain'::regclass AND contype='p'")
    db("CREATE INDEX partial_inc ON cplain(k) INCLUDE (i) WHERE k>0")
    db("ALTER TABLE cplain ALTER COLUMN i TYPE bigint")
    index_description(db, "partial_inc")
    db.restart()
    assert db(query) == rows
    db("DROP TABLE cplain")
    db("DROP TABLE ccon")
    print("PASS INCLUDE on constraints, USING INDEX and changing an included type", flush=True)


def partition_checks(db):
    """Reuse a leaf only when the included attributes also match in child order."""
    db("CREATE TABLE pc(p bigint, i int, label text, price numeric) PARTITION BY RANGE (p)")
    db("CREATE TABLE plc(price numeric, label text, p bigint, i int)")
    db("CREATE INDEX plc_i ON plc(i) INCLUDE (price)")
    db("INSERT INTO plc VALUES (1.20,'a',1,2),(2.300,NULL,2,2)")
    db("ALTER TABLE pc ATTACH PARTITION plc FOR VALUES FROM (0) TO (10)")
    db("CREATE TABLE prc PARTITION OF pc FOR VALUES FROM (10) TO (20)")
    db("CREATE INDEX pc_i ON pc(i) INCLUDE (label,price)")
    db("ALTER TABLE pc ADD CONSTRAINT pc_u UNIQUE (p,i) INCLUDE (label)")
    db("INSERT INTO pc VALUES (11,2,'b',3.04)")
    db("CREATE UNIQUE INDEX pc_wrong ON pc(i) INCLUDE (p)", "0A000")
    db("INSERT INTO pc VALUES (11,2,NULL,55)", "23505")
    db("VACUUM ANALYZE pc")
    query = "SELECT p,label,price FROM pc WHERE i=2 ORDER BY p"
    data = db(query)
    assert data == [["1", "a", "1.20"], ["2", None, "2.300"], ["11", "b", "3.04"]]
    db.restart()
    for name in ("plc_i", "plc_i_label_price_idx", "prc_i_label_price_idx",
                 "plc_p_i_label_key", "prc_p_i_label_key"):
        index_description(db, name)
    assert db(query) == data
    db("DROP TABLE pc")
    print("PASS independent local INCLUDE, reordered partition indexes and restart", flush=True)


def wide_checks(db):
    """The logical key fits once, but not twice, even with no TOAST compression."""
    db("CREATE TABLE wide_inc(k text, n numeric, i int)")
    db("ALTER TABLE wide_inc ALTER COLUMN k SET STORAGE PLAIN")
    key = random.Random(1700).randbytes(850).hex()
    db(f"INSERT INTO wide_inc VALUES ('{key}', -1.0200, 5)")
    db("CREATE INDEX wide_kn ON wide_inc(k,n)")
    db("CREATE INDEX wide_nk ON wide_inc(n,k)")
    db("CREATE INDEX wide_ki ON wide_inc(k) INCLUDE (i)")
    db(f"INSERT INTO wide_inc VALUES ('{key}', NULL, 7)")
    db("VACUUM wide_inc")
    assert db(f"SELECT n FROM wide_inc WHERE k='{key}' ORDER BY n") == [["-1.0200"], [None]]
    assert db(f"SELECT i FROM wide_inc WHERE k='{key}' ORDER BY i") == [["5"], ["7"]]
    db("DROP TABLE wide_inc")
    print("PASS incompressible wide comparison keys beside typed return values", flush=True)


def compressed_checks(db):
    db("CREATE TABLE compressed_inc(k int, v text)")
    db(f"INSERT INTO compressed_inc VALUES(1,'{'abc' * 3000}')")
    db("CREATE INDEX compressed_inc_ix ON compressed_inc(k) INCLUDE(v)")
    db(f"INSERT INTO compressed_inc VALUES(2,'{'αβ' * 1800}')")
    db("VACUUM compressed_inc")
    assert db("SELECT v FROM compressed_inc WHERE k=1") == [["abc" * 3000]]
    assert db("SELECT v FROM compressed_inc WHERE k=2") == [["αβ" * 1800]]
    db("VACUUM FULL compressed_inc")
    assert db("SELECT v FROM compressed_inc WHERE k=2") == [["αβ" * 1800]]
    db("DROP TABLE compressed_inc")
    print("PASS compressed included text before and after rewrite", flush=True)


def oversize_checks(db):
    """A value with little repetition exceeds the limit even after C TOAST compression."""
    text = random.Random(2704).randbytes(2100).hex()
    db("CREATE TABLE large_inc(k int, payload text)")
    db(f"INSERT INTO large_inc VALUES (1,'{text}')")
    create = "CREATE INDEX large_inc_k ON large_inc(k) INCLUDE (payload)"
    db(create, "54000")
    assert not db("SELECT relname FROM pg_class WHERE relname='large_inc_k'")
    db("DELETE FROM large_inc")
    db("VACUUM large_inc")
    db(create)
    db(f"INSERT INTO large_inc VALUES (2,'{text}')", "54000")
    db("INSERT INTO large_inc VALUES (3,'ok')")
    db(f"UPDATE large_inc SET payload='{text}' WHERE k=3", "54000")
    db("VACUUM large_inc")
    assert db("SELECT k,payload FROM large_inc ORDER BY k") == [["3", "ok"]]
    db("DROP TABLE large_inc")
    print("PASS oversize build and write failures, aborted tuple cleanup", flush=True)


def event_rows(start, end):
    for i in range(start, end):
        note = r"\N" if i % 17 == 0 else f"α-{i}-Łódź"
        yield f"{i % 173}\t{i}\t{note}\t{i}.0100\t{'x' * 127}\n"


def load_events(db, start, end):
    data = "".join(event_rows(start, end)).encode()
    for peer in (db.local, db.reference):
        assert copy_into(peer, "events", data) == f"COPY {end - start}\0".encode()


def index_only_node(peer, query, index=None, *, zero=True, native=True, timing=False):
    """The counters describe the actual candidate stream at this node."""
    tree = analyze(peer, query, timing)
    scans = [n for n in plans(tree) if n["Node Type"] == "Index Only Scan"]
    assert len(scans) == 1, (query, tree)
    scan = scans[0]
    assert index is None or scan["Index Name"] == index, (query, scan)
    fetches = scan["Heap Fetches"]
    assert fetches >= 0 and (not zero or fetches == 0), (query, scan)
    if native:
        reads, vm, returns = (scan[k] for k in ("Native Heap Page Reads", "Native VM Page Reads",
                                               "Native Index Returns"))
        assert 0 <= reads <= fetches and fetches + returns >= scan["Actual Rows"], (query, scan)
        assert not returns or vm > 0, (query, scan)
        if zero:
            assert returns == scan["Actual Rows"], (query, scan)
    return scan


def heap_control(db, query, expected, *, require_index=False):
    db("SET enable_indexonlyscan=off")
    try:
        assert db(query) == expected
        tree = analyze(db.local, query)
        kinds = [n["Node Type"] for n in plans(tree)]
        assert "Index Only Scan" not in kinds, tree
        if require_index:
            assert "Index Scan" in kinds, tree
    finally:
        db("RESET enable_indexonlyscan")


def execution_checks(db):
    point = "SELECT id,status FROM events WHERE tenant_id=42"
    index = "events_tenant_cover"
    covered = index_only_node(db.local, point, index, timing=True)
    reference = index_only_node(db.reference, point, index, native=False)
    assert covered["Actual Rows"] == reference["Actual Rows"] > 100
    assert covered["Native VM Page Reads"] == 1, covered
    assert sorted(db.local.query(point)) == sorted(db.reference.query(point))
    text = explain_text(db.local, "EXPLAIN (ANALYZE) " + point)
    assert "Index Only Scan using " + index in text and "Heap Fetches: 0" in text, text
    assert "Heap Fetches" not in explain_text(db.local, "EXPLAIN " + point)
    db("BEGIN")
    db("SET LOCAL enable_indexonlyscan=off")
    assert db("SHOW enable_indexonlyscan") == [["off"]]
    db("ROLLBACK")
    assert db("SHOW enable_indexonlyscan") == [["on"]]
    for query in (
        point + " ORDER BY id",
        point + " AND status IS NOT NULL AND price>500.0001 ORDER BY price DESC LIMIT 17",
        "SELECT count(status),min(id),max(price) FROM events WHERE tenant_id=42",
        "SELECT id,status FROM events WHERE id=12001",
        "SELECT id,status FROM events WHERE id BETWEEN 400 AND 520 ORDER BY id DESC LIMIT 3",
        "SELECT id FROM events WHERE id>=14900 AND id<14940 ORDER BY id LIMIT 2 OFFSET 3",
        "SELECT id,status FROM events WHERE id=2147483648",
    ):
        result = db(query)
        node = index_only_node(db.local, query)
        if "DESC LIMIT 3" in query:
            assert node["Scan Direction"] == "Backward" and node["Actual Rows"] == 3, node
        heap_control(db, query, result, require_index="id=12001" in query)
    for query in (
        "SELECT note FROM events WHERE tenant_id=42 ORDER BY id",
        point + " AND note='x' ORDER BY id",
        point + " ORDER BY note,id",
        "SELECT * FROM events WHERE tenant_id=42 ORDER BY id",
        "SELECT count(note) FROM events WHERE tenant_id=42",
        "SELECT count(*) FILTER (WHERE note IS NOT NULL) FROM events WHERE tenant_id=42",
        "SELECT array_agg(id ORDER BY note,id) FROM events WHERE tenant_id=42",
    ):
        tree = analyze(db.local, query)
        assert all(n["Node Type"] != "Index Only Scan" for n in plans(tree)), (query, tree)
        db(query)
    print("PASS covering equality, heap controls, bounds, order, limits, aggregate and eligibility", flush=True)


def type_checks(db):
    """Adapt index_including.sql's name case and verify exact payload representations."""
    db("CREATE TABLE typed_inc(id int, tag name, amount numeric, raw bytea, "
       "score float8, d date, pad text) WITH (autovacuum_enabled=false)")
    data = []
    for i in range(6000):
        n = str(i % 101) + "." + "0" * (i % 5 + 1)
        raw = r"\N" if i % 9 == 0 else r"\\x00ff00" + i.to_bytes(4, "big").hex()
        data.append(f"{i}\ttag{i % 101}\t{n}\t{raw}\t-0\t2024-02-29\t{'v'*180}\n")
    for peer in (db.local, db.reference):
        assert copy_into(peer, "typed_inc", "".join(data).encode()) == b"COPY 6000\0"
    db("CREATE INDEX ti_name ON typed_inc(tag,id) INCLUDE (d,score)")
    db("CREATE INDEX ti_num ON typed_inc(amount,id) INCLUDE (tag,raw)")
    db("CREATE INDEX ti_key ON typed_inc(id,raw)")
    db("VACUUM ANALYZE typed_inc")
    queries = [
        ("ti_name", "SELECT tag,id,d,score FROM typed_inc WHERE tag='tag2' ORDER BY id"),
        ("ti_num", "SELECT amount,id,raw,tag FROM typed_inc WHERE amount=2.00 ORDER BY id"),
        ("ti_key", "SELECT id,raw FROM typed_inc WHERE id>=1900 AND id<2000 ORDER BY id"),
    ]
    for name, query in queries:
        result = db(query)
        assert result
        if name == "ti_num":
            assert len({row[0] for row in result}) == 5 and any(row[2] is None for row in result)
        index_only_node(db.local, query, name)
        heap_control(db, query, result)
    db("DROP TABLE typed_inc")
    print("PASS name, signed zero, numeric scale, NULL and escaped bytea keys", flush=True)


def covering_fixture(db):
    db("CREATE TABLE events(tenant_id int, id bigint, status varchar(127), price numeric,"
       " note text) WITH (autovacuum_enabled=false)")
    load_events(db, 0, 12000)
    db("CREATE INDEX events_tenant_cover ON events(tenant_id) INCLUDE (id,status,price)")
    load_events(db, 12000, 20000)
    db("CREATE UNIQUE INDEX CONCURRENTLY events_id ON events(id) INCLUDE (status)")
    db("INSERT INTO events VALUES(777,1,'bad',0,'test')", "23505")
    db("VACUUM ANALYZE events")
    for index in ("events_tenant_cover", "events_id"):
        index_description(db, index)
    query = "SELECT tenant_id,id,status,price FROM events WHERE tenant_id=42 ORDER BY id"
    expected = db(query)
    assert len(expected) > 100 and any(row[2] is None for row in expected)
    assert all(price.endswith(".0100") for _, _, _, price in expected)
    index_only_node(db.local, query, "events_tenant_cover")
    db("VACUUM FULL events")
    assert db(query) == expected
    db.restart()
    for index in ("events_tenant_cover", "events_id"):
        index_description(db, index)
    assert db(query) == expected
    db("VACUUM events")
    index_only_node(db.local, query, "events_tenant_cover")
    print("PASS build, COPY, duplicate-key splits, concurrent unique build, rewrite and restart", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    with c_server(args.postgres_bin.resolve()) as port, closing(Connection(port)) as reference:
        with owned_server() as server, closing(Pair(server, reference)) as db:
            catalog_checks(db)
            constraint_checks(db)
            partition_checks(db)
            wide_checks(db)
            compressed_checks(db)
            oversize_checks(db)
            covering_fixture(db)
            execution_checks(db)
            type_checks(db)
            print(f"PASS {db.count} paired SQL statements", flush=True)


if __name__ == "__main__":
    main()
