"""Compare covering B-tree semantics and heap visibility with PostgreSQL."""

import argparse
from contextlib import closing, contextmanager
from pathlib import Path
import random
import re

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
    db("CREATE TABLE repeated (k int,id int,pad text) WITH (autovacuum_enabled=false)")
    db("INSERT INTO repeated SELECT i%47,i,'" + "p"*180 + "' FROM generate_series(1,4001) s(i)")
    db("CREATE INDEX repeated_i ON repeated(k) INCLUDE (id,id)")
    db("VACUUM ANALYZE repeated")
    # Plain aggregates have a private prefix reader. It must keep the
    # value when a later occurrence shares a slot with a COUNT argument.
    query = "SELECT min(id),count(id) FROM repeated WHERE k=17"
    assert db(query) == [["17", "85"]]
    index_only_node(db.local, query, "repeated_i")
    db("DROP TABLE repeated")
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
    digits = "1234567890"*350
    other = "-" + "9876543210"*520
    boundary = "1"*5376
    db("CREATE TABLE wide_num(n numeric, pad text) WITH (autovacuum_enabled=false)")
    db("ALTER TABLE wide_num ALTER COLUMN n SET STORAGE PLAIN")
    db(f"INSERT INTO wide_num VALUES ('{digits}.000','build')")
    db(f"INSERT INTO wide_num SELECT i,'{'v'*170}' FROM generate_series(1,4001) s(i)")
    db("CREATE UNIQUE INDEX wide_num_n ON wide_num(n)")
    db(f"INSERT INTO wide_num VALUES ('{digits}','duplicate')", "23505")
    db(f"INSERT INTO wide_num VALUES ('{other}.500','write')")
    # An 8-byte index header, an 8-byte long Numeric header and
    # 1,344 base-10000 digits exactly fill BTMaxItemSize.
    db(f"INSERT INTO wide_num VALUES ('{boundary}','limit')")
    db(f"INSERT INTO wide_num VALUES ('{boundary}1','oversize')", "54000")
    db("VACUUM ANALYZE wide_num")
    for n in (digits + ".000", other + ".500", boundary):
        sql = f"SELECT n FROM wide_num WHERE n='{n}'::numeric"
        assert db(sql) == [[n]]
        index_only_node(db.local, sql, "wide_num_n")
    assert db("SELECT min(n), max(n), count(n) FROM wide_num") == [[other + ".500", boundary, "4004"]]
    db("DROP TABLE wide_num")
    print("PASS wide numeric build, scale-insensitive uniqueness and exact leaf returns", flush=True)


def retained_compression(db):
    # A wide row can force even small fields out of line after compression.
    # SET STORAGE changes the policy for new rows and leaves old ones intact.
    rng = random.Random(2719)
    value = "x" * 192 + "".join(rng.choices("0123456789abcdef", k=256))
    attrs = [f"v{i}" for i in range(24)]
    db("CREATE TABLE retained(n numeric," + ",".join(a + " text" for a in attrs) +
       ") WITH (autovacuum_enabled=false)")
    db("INSERT INTO retained VALUES(1.20," + ",".join("'" + value + "'" for _ in attrs) + ")")
    db("INSERT INTO retained(n) SELECT i FROM generate_series(2,4001) s(i)")
    for attr in attrs[:8]:
        db("ALTER TABLE retained ALTER COLUMN " + attr + " SET STORAGE PLAIN")
    included = ",".join(attrs[:8])
    db(f"CREATE INDEX retained_i ON retained(n) INCLUDE({included})")
    db("VACUUM ANALYZE retained")
    query = f"SELECT n,{included} FROM retained WHERE n=1.2"
    assert db(query) == [["1.20"] + [value] * 8]
    index_only_node(db.local, query, "retained_i")
    db("DROP TABLE retained")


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
    # SET STORAGE changes new tuples. Existing compressed inputs still
    # fit, whether they appear beside a numeric key or in its payload.
    db("CREATE TABLE hist(n numeric,t text) WITH (autovacuum_enabled=false)")
    db("INSERT INTO hist VALUES(1.20,'" + "x"*5000 + "')")
    db("INSERT INTO hist SELECT i,'row' FROM generate_series(2,4001) s(i)")
    db("ALTER TABLE hist ALTER COLUMN t SET STORAGE PLAIN")
    query = "SELECT n,t FROM hist WHERE n=1.2"
    for definition in ("(n,t)", "(n) INCLUDE(t)"):
        db("CREATE INDEX hist_i ON hist" + definition)
        db("VACUUM ANALYZE hist")
        assert db(query) == [["1.20", "x"*5000]]
        index_only_node(db.local, query, "hist_i")
        db("DROP INDEX hist_i")
    db("DROP TABLE hist")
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
    # Only a consumed qualifier permits the bare projection to discard
    # the comparison key. Exercise key output and a residual that reads it.
    for query in (
        point,
        "SELECT id,tenant_id,status FROM events WHERE tenant_id=42",
        "SELECT id,status,id FROM events WHERE tenant_id>=42 AND tenant_id<46 AND tenant_id+1>44",
        point + " AND status IS NULL",
    ):
        index_only_node(db.local, query, index)
        expected = sorted(db.reference.query(query))
        assert expected and sorted(db.local.query(query)) == expected, query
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
        "SELECT count(status),min(id) FROM events WHERE tenant_id>=42 AND tenant_id<46",
        "SELECT count(status),min(status),count(price) FROM events WHERE tenant_id=42",
        "SELECT count(status),min(id) FROM events WHERE tenant_id=42 AND price>500.0001",
        "SELECT count(*),count(price),count(status) FROM events WHERE tenant_id=42",
        "SELECT count(status),max(tenant_id) FROM events WHERE tenant_id=42",
        "SELECT count(status),min(id) FROM events WHERE tenant_id=42 AND status IS NULL",
        "SELECT count(status),min(id) FROM events WHERE tenant_id=2147483648",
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


def typed_update_checks(db):
    """Cover both typed constants and column copies in page batches."""
    token = "5ca1ab1e-02ce-4bfc-a0ca-87396f487223"
    db("CREATE TABLE ctyped(k int, n numeric(8,2), source numeric, active boolean, "
       "token uuid, z timetz, pad text) WITH (autovacuum_enabled=false)")
    data = "".join(f"{i}\t1.20\t{i}.2350\tf\t\\N\t\\N\t{'p' * 144}\n" for i in range(4000))
    for peer in (db.local, db.reference):
        assert copy_into(peer, "ctyped", data.encode()) == b"COPY 4000\0"
    db("CREATE INDEX ctyped_k ON ctyped(k) INCLUDE (n,active,token,z)")
    db("VACUUM ANALYZE ctyped")
    db("UPDATE ctyped SET source=999999.999 WHERE k=111")
    db("UPDATE ctyped SET n=source,active=true", "22003")
    assert db("SELECT count(*) FROM ctyped WHERE n=1.20 AND NOT active") == [["4000"]]
    db("UPDATE ctyped SET source=NULL WHERE k=111")
    db("UPDATE ctyped SET n=source,active=true,"
       f"token='{token}',z='02:08:59+01' WHERE k%3=0")
    db("UPDATE ctyped SET n='6.255',token=NULL WHERE k%5=0")
    db("VACUUM ANALYZE ctyped")
    query = "SELECT k,n,active,token,z FROM ctyped WHERE k>=108 AND k<114 ORDER BY k"
    result = db(query)
    assert len(result) == 6 and result[0][1:4] == ["108.24", "t", token], result
    assert result[2][1] == "6.26" and result[3][1] is None
    index_only_node(db.local, query, "ctyped_k")
    heap_control(db, query, result)
    db("DROP TABLE ctyped")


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


def copy_frame_checks(db):
    """Split escapes, UTF-8, markers and CRLF across otherwise plain frames."""
    db("CREATE TABLE cframes(k int, payload text)")
    db("CREATE UNIQUE INDEX cframes_k ON cframes(k) INCLUDE(payload)")
    pad = b"x" * 96
    cases = (
        ((b"1\t" + pad + b"\\", b"\tpart\n2\t" + pad + b"\n"), b"COPY 2\0"),
        ((b"3\t" + pad + b"\xc3", b"\xa9\n4\t" + pad + b"\n"), b"COPY 2\0"),
        ((b"5\t" + pad + b"\r", b"\n6\t" + pad + b"\r\n"), b"COPY 2\0"),
        ((b"7\t" + pad + b"\n\\.", b"\nignored\n"), b"COPY 1\0"),
        ((b"8\t" + pad + b"\n", b"9\tabc\r\n"), "22P04"),
        ((b"8\tok\r9\tabc\r", b"\n"), "22P04"),
        # With CR terminators a bad integer fails before the stray LF.
        ((b"8\tok\rbad\tabc\r", b"\n"), "22P02"),
        ((b"8\t" + pad + b"\n9\tabc\0\n",), "22021"),
        ((b"8\t" + pad + b"\tmore\n",), "22P04"),
    )
    for chunks, expected in cases:
        for peer in (db.local, db.reference):
            actual = copy_into(peer, "cframes", *chunks)
            assert actual == expected, (actual, expected)
    # A bad terminator or complete malformed marker is already an
    # error before CopyFail. An unfinished escape or CRLF needs more input.
    for data, expected in (
        (b"8\tok\n9\t" + pad + b"\r", "22P04"),
        (b"8\tok\n\\.\r", "22P04"),
        (b"8\tok\n\\.bad", "22P04"),
        (b"8\tok\n\\.", "57014"),
        (b"8\tok\r\n\\.\r", "57014"),
        (b"8\tok\r", "57014"),
    ):
        for peer in (db.local, db.reference):
            assert copy_into(peer, "cframes", data, fail=True) == expected
    db("VACUUM ANALYZE cframes")
    assert db("SELECT k,payload FROM cframes ORDER BY k") == [
        [str(i), pad.decode() + tail]
        for i, tail in enumerate(("\tpart", "", "é", "", "", "", ""), start=1)]
    db("DROP TABLE cframes")


def copy_checks(db):
    """Cover both CopyMultiInsertInfo flush thresholds and key-only conflicts."""
    db("CREATE TABLE ctest(k int, payload text NOT NULL)")
    db("CREATE UNIQUE INDEX ctest_k ON ctest(k) INCLUDE (payload)")
    small, large = b"1\tabc\n", b"1\t" + b"x"*1022 + b"\n"
    # The line lengths exclude the newline. A bad input wins before
    # a flush, and the duplicate key wins at the first full buffer.
    for prefix, expected in ((small*999, "22P02"), (small*1000, "23505"),
                             (large*63 + large[0:1022] + b"\n", "22P02"),
                             (large*63 + large[0:1023] + b"\n", "23505")):
        for peer in (db.local, db.reference):
            assert copy_into(peer, "ctest", prefix[:-3], prefix[-3:] + b"bad\tx\n") == expected
        assert db("SELECT count(*) FROM ctest") == [["0"]]
    data = b"".join(f"{i}\ttext-{i}\n".encode() for i in range(1200))
    for peer in (db.local, db.reference):
        assert copy_into(peer, "ctest", data) == b"COPY 1200\0"
        assert copy_into(peer, "ctest", b"1200\tone\n1200\ttwo\n") == "23505"
        assert copy_into(peer, "ctest", b"1200\tone\n0\tchanged\n") == "23505"
        assert copy_into(peer, "ctest", b"0\tchanged\n1\t\\N\n") == "23502"
    db("VACUUM ANALYZE ctest")
    assert db("SELECT count(*) FROM ctest") == [["1200"]]
    point = "SELECT payload FROM ctest WHERE k=0"
    assert db(point) == [["text-0"]]
    index_only_node(db.local, point, "ctest_k")
    db("DROP TABLE ctest")
    db("CREATE TABLE ctest_expanded(k int, n numeric, j jsonb)")
    db("CREATE UNIQUE INDEX ctest_expanded_k ON ctest_expanded(k)")
    expanded = b'1\t1.20e180\t{"v":1e180}\n'
    for peer in (db.local, db.reference):
        assert copy_into(peer, "ctest_expanded", expanded*2 + b"bad\t3\t{}\n") == "22P02"
        assert copy_into(peer, "ctest_expanded", expanded*2) == "23505"
        assert copy_into(peer, "ctest_expanded", expanded) == b"COPY 1\0"
    assert db("SELECT n, j->>'v' FROM ctest_expanded") == [["12" + "0"*179, "1" + "0"*180]]
    db("DROP TABLE ctest_expanded")
    print("PASS COPY error order, row and byte boundaries, duplicate payloads and abort", flush=True)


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


def load_scan_hooks(control):
    for hooks in ("bitmap-measurement.lisp", "index-only-measurement.lisp"):
        control.control(f'(load "{Path(__file__).with_name(hooks).resolve()}")')


def scan_counters(result):
    return {k.lower(): int(v) for k, v in re.findall(r"([A-Z]+)=(\d+)", result)}


@contextmanager
def observe_event_scan(db, control):
    """Observe actual heap visits and leaf decodes outside EXPLAIN on one idle server."""
    actual = {}
    if control:
        [[node]] = db.query("SELECT relfilenode FROM pg_class WHERE relname='events'")
        control.control(f"(index-only-benchmark-start {int(node)})")
    try:
        yield actual
    finally:
        if control:
            actual.update(scan_counters(control.control("(index-only-benchmark-finish)")))


def prepared_rebuild(db, ordered, rows):
    """Bind the same statement without a row limit before and after each catalog change."""
    from binary_values import bind, cycle, frame, parse
    from interop.control_client import ControlClient

    control = ControlClient(db.server.control_socket)
    load_scan_hooks(control)
    name = b"covering"
    query = "SELECT id,status,price FROM events WHERE tenant_id=43"
    expected = sorted(db.reference.query(query))
    assert len(expected) > 100 and any(row[1] is None for row in expected)
    for peer in (db.local, db.reference):
        assert cycle(peer, [parse(query, name=name)]) == []
    commands = [bind(statement=name), frame(b"E", b"\0" * 5)]

    def check(cover):
        for peer in (db.local, db.reference):
            with observe_event_scan(peer, control if peer is db.local else None) as actual:
                result = cycle(peer, commands, with_message=True, portal_control=True)
            assert result[-1] == (b"C", f"SELECT {len(expected)}\0".encode()), result[-1]
            assert all(tag == b"D" for tag, _ in result[:-1])
            assert sorted(peer.data_row(row) for _, row in result[:-1]) == expected
            if peer is db.local:
                assert actual["decoded"] == actual["returns"] == (len(expected) if cover else 0), actual
                assert (actual["distinct"] == 0) == cover, actual

    check(True)
    db("DROP INDEX events_tenant_cover")
    assert db(ordered) == rows
    check(False)
    db("CREATE INDEX rebuilt_cover ON events(tenant_id) INCLUDE (price,status)")
    check(False)
    db("DROP INDEX rebuilt_cover")
    db("CREATE INDEX rebuilt_cover ON events(tenant_id) INCLUDE (price,status,id)")
    check(True)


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
    aggregate = "SELECT count(status),min(id),count(price) FROM events WHERE tenant_id=42"
    assert db(aggregate) == [[str(sum(row[1] is not None for row in data)), "42", str(len(data))]]
    assert index_only_node(db.local, aggregate, zero=False)["Heap Fetches"] > 0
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
    prepared_rebuild(db, by_key, data)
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
        # RETURNING forces individual heap placement. A bulk append
        # can skip every free single-tuple slot left by this DELETE.
        refill = ("INSERT INTO race SELECT i,1,'fresh','" + "r"*127 +
                  "' FROM generate_series(20001,21000) s(i) RETURNING id")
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
                assert len(writer.query(refill)) == 1000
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
            assert len(writer.query(refill)) == 1000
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
            retained_compression(db)
            oversize_checks(db)
            copy_frame_checks(db)
            copy_checks(db)
            covering_fixture(db)
            execution_checks(db)
            type_checks(db)
            typed_update_checks(db)
            modifications(db)
            portal_checks(db, port)
            print(f"PASS {db.count} paired SQL statements", flush=True)


if __name__ == "__main__":
    main()
