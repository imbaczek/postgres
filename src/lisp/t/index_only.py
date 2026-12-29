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


def wide_numeric(db):
    """The normalized comparison value and exact numeric can share a leaf."""
    digits = "1234567890"*200
    other = "-" + "9876543210"*267
    db("CREATE TABLE wide_num(n numeric, pad text) WITH (autovacuum_enabled=false)")
    db("ALTER TABLE wide_num ALTER COLUMN n SET STORAGE PLAIN")
    db(f"INSERT INTO wide_num VALUES ('{digits}.000','build')")
    db(f"INSERT INTO wide_num SELECT i,'{'v'*170}' FROM generate_series(1,4001) s(i)")
    db("CREATE UNIQUE INDEX wide_num_n ON wide_num(n)")
    db(f"INSERT INTO wide_num VALUES ('{digits}','duplicate')", "23505")
    db(f"INSERT INTO wide_num VALUES ('{other}.500','write')")
    db("VACUUM ANALYZE wide_num")
    for n in (digits + ".000", other + ".500"):
        sql = f"SELECT n FROM wide_num WHERE n='{n}'::numeric"
        assert db(sql) == [[n]]
        index_only_node(db.local, sql, "wide_num_n")
    db("DROP TABLE wide_num")
    print("PASS wide numeric build, scale-insensitive uniqueness and exact leaf returns", flush=True)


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


def modifications(db):
    """Changes to INCLUDE alone must suppress a previous all-visible return."""
    by_id = "SELECT id,status FROM events WHERE id=42"
    by_key = "SELECT id,status,price FROM events WHERE tenant_id=42 ORDER BY id"
    before = db(by_key)
    clean = index_only_node(db.local, by_key, "events_tenant_cover")
    assert clean["Actual Rows"] == len(before)
    db("BEGIN")
    db("UPDATE events SET status='uncommitted',price=1.200 WHERE id=42")
    assert db(by_id) == [["42", "uncommitted"]]
    db("DELETE FROM events WHERE id=215")
    assert len(db(by_key)) == len(before)-1
    db("ROLLBACK")
    assert db(by_key) == before
    db("VACUUM events")
    assert db(by_key) == before
    index_only_node(db.local, by_key, "events_tenant_cover")
    db("BEGIN")
    db("SAVEPOINT before_change")
    db("UPDATE events SET status='undone' WHERE id=42")
    db("ROLLBACK TO before_change")
    db("UPDATE events SET status='kept' WHERE id=388")
    db("COMMIT")
    data = db(by_key)
    assert data[:2] == before[:2] and data[2][:2] == ["388", "kept"]
    assert index_only_node(db.local, by_key, zero=False)["Heap Fetches"] > 0
    db("VACUUM events")
    assert db(by_key) == data
    index_only_node(db.local, by_key, "events_tenant_cover")
    db("SET synchronous_commit=off")
    try:
        db("UPDATE events SET status='changed' WHERE id=42")
        dirty = index_only_node(db.local, by_id, "events_id", zero=False)
        assert dirty["Heap Fetches"] >= 1 and dirty["Native Heap Page Reads"] >= 1, dirty
        assert db(by_id) == [["42", "changed"]]
        db("INSERT INTO events VALUES(777,42,NULL,0,'test') ON CONFLICT(id) "
           "DO UPDATE SET status=excluded.status")
        assert db(by_id) == [["42", None]]
        db("UPDATE events SET price=1.200000 WHERE id=42")
        db("DELETE FROM events WHERE id=215")
    finally:
        db("RESET synchronous_commit")
    data = db(by_key)
    assert data[0] == ["42", None, "1.200000"] and len(data) == len(before)-1
    dirty = index_only_node(db.local, by_key, "events_tenant_cover", zero=False)
    assert dirty["Heap Fetches"] > 0 and dirty["Native Index Returns"] > 0, dirty
    heap_control(db, by_key, data)
    db("VACUUM events")
    index_only_node(db.local, by_key, "events_tenant_cover")
    assert db(by_key) == data
    db("UPDATE events SET status='bulk' WHERE tenant_id=42")
    db("VACUUM events")
    data = db(by_key)
    assert data and all(row[1] == "bulk" for row in data)
    index_only_node(db.local, by_key, "events_tenant_cover")
    db("DROP INDEX events_tenant_cover")
    assert db(by_key) == data
    db("CREATE INDEX rebuilt_cover ON events(tenant_id) INCLUDE (price,status,id)")
    index_only_node(db.local, by_key, "rebuilt_cover")
    assert db(by_key) == data
    db("VACUUM FULL events")
    db("VACUUM ANALYZE events")
    db.restart()
    index_only_node(db.local, by_key, "rebuilt_cover")
    assert db(by_key) == data
    db("DROP TABLE events")
    print("PASS INCLUDE-only UPDATE, abort, async commit, conflict, DELETE, bulk changes and rebuild", flush=True)


def portal_race(port, server, *, old_snapshot):
    """Suspend on the first covering row across a real VACUUM and slot reuse."""
    from concurrent.futures import ThreadPoolExecutor
    from partitioning import wait_for
    from lossy_indexes import suspend_first
    from binary_values import cycle, frame
    from bitmap import index_tids
    from interop.control_client import ControlClient

    control = ControlClient(server.control_socket).control if server else None
    with closing(Connection(port)) as reader, closing(Connection(port)) as writer, ThreadPoolExecutor(1) as pool:
        writer.query("CREATE TABLE race (id int,a int,note text,pad text) WITH (autovacuum_enabled=false)")
        data = "".join(f"{i}\t{i%101}\trow-{i}\t{'v'*127}\n" for i in range(1, 15001))
        assert copy_into(writer, "race", data.encode()) == b"COPY 15000\0"
        writer.query("CREATE INDEX race_a ON race(a) INCLUDE (id,note)")
        writer.query("VACUUM ANALYZE race")
        query = "SELECT id,note FROM race WHERE a=1"
        if not server:
            reader.query("SET enable_seqscan=off")
            reader.query("SET enable_bitmapscan=off")
        clean = index_only_node(reader, query, "race_a", native=bool(server))
        assert clean["Actual Rows"] > 100, clean
        expected = writer.query(query)
        before = index_tids(control, writer) if control else None
        if before is not None:
            assert len(before) == len(expected)
        delete = "DELETE FROM race WHERE id>102 AND a=1"
        if not old_snapshot:
            writer.query(delete)
            expected = [["1", "row-1"], ["102", "row-102"]]
            dirty = index_only_node(reader, query, "race_a", native=bool(server), zero=False)
            assert dirty["Heap Fetches"] >= 1, dirty
        waiting = None
        refill = ("INSERT INTO race SELECT i,1,'fresh','" + "r"*127 +
                  "' FROM generate_series(20001,21000) s(i)")
        rows, _ = suspend_first(reader, query)
        try:
            assert rows == [["1", "row-1"]], rows
            if old_snapshot:
                writer.query(delete)
                writer.query("UPDATE race SET note='new' WHERE id=102")
            if not server and not old_snapshot:
                # The C scan retains a leaf pin for index-only scans. Native
                # detachment instead rechecks every unread TID on the heap.
                waiting = pool.submit(writer.query, "VACUUM race")
                with closing(Connection(port)) as observer:
                    wait_for("C cleanup waiting for the leaf pin", lambda: observer.query(
                        "SELECT wait_event_type, wait_event FROM pg_stat_activity "
                        f"WHERE pid={writer.backend_pid}") == [["Buffer", "BufferCleanup"]])
            else:
                writer.query("VACUUM race")
            if control:
                after = index_tids(control, writer)
                if old_snapshot:
                    assert before < after, (len(before), len(after))
                else:
                    assert len(after) == 2, len(after)
            if not waiting:
                writer.query(refill)
                writer.query("VACUUM race")
            if control and not old_snapshot:
                recycled = (before - after) & index_tids(control, writer)
                assert recycled, "writer did not recycle any TIDs held by the portal"
                print(f"PASS observed {len(recycled)} reused covering TIDs", flush=True)
            packets = cycle(reader, [frame(b"E", b"active\0" + bytes(4))], portal_control=True)
            rows.extend(reader.data_row(body) for kind, body in packets if kind == b"D")
            assert packets[-1][0] == b"C" and sorted(rows) == sorted(expected), (rows[:4], len(rows))
        finally:
            reader.query("COMMIT")
        if waiting:
            waiting.result(timeout=10)
            writer.query(refill)
        writer.query("VACUUM race")
        assert writer.query("SELECT count(*) FROM race WHERE a=1") == [["1002"]]
        assert writer.query("SELECT note FROM race WHERE a=1 AND id=102") == [
            ["new" if old_snapshot else "row-102"]]
        index_only_node(reader, query, "race_a", native=bool(server))
        writer.query("DROP TABLE race")


def portal_checks(db, port):
    for old in (True, False):
        portal_race(port, None, old_snapshot=old)
        portal_race(db.server.port, db.server, old_snapshot=old)
    print("PASS one-row Execute across UPDATE/DELETE, VACUUM and physical slot reuse", flush=True)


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
            wide_numeric(db)
            compressed_checks(db)
            oversize_checks(db)
            covering_fixture(db)
            execution_checks(db)
            type_checks(db)
            modifications(db)
            portal_checks(db, port)
            print(f"PASS {db.count} paired SQL statements", flush=True)


if __name__ == "__main__":
    main()
