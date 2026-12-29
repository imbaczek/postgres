"""Compare bounded bitmap scans to PostgreSQL and a heap-only copy."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
import json
from pathlib import Path
import re

from interop.control_client import ControlClient
from partitioning import Connection, Pair, c_server, copy_into, owned_server, wait_for, wait_on_relation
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
            assert len(check(db, "a=1 AND b=1", "BitmapAnd", budget)) == 23
            assert len(check(db, "a=1 OR b=1", "BitmapOr", budget)) == 2487
            # At 64 KiB the planner can prefer one exact OR to two lossy
            # maps. Both are necessary conditions for this conjunction.
            check(db, "(a=1 OR b=1) AND (b=2 OR a=2)", "BitmapOr" if small else "BitmapAnd", budget)
    db("SET work_mem = '4MB'")
    # Single-offset pages can keep the entire intersection exact at
    # 64 KiB. Force a smaller map after planning to exercise both kinds.
    control = load_hooks(db.server)
    for condition, expected in (("a=1 AND b=1", "BitmapAnd"), ("a=1 OR b=1", "BitmapOr")):
        # Leave room for the last common row (id 68795) in either
        # input order, even when ANALYZE reverses their estimated costs.
        control("(bitmap-test-arm nil 2816)")
        check(db, condition, expected, 2816, lossy=True)
        assert "CLOSED=" in control("(bitmap-test-check)")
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


def race_table(peer):
    peer.query("CREATE TABLE race (id int,a int,b int,note text) WITH (autovacuum_enabled=false)")
    data = "".join(f"{i}\t{i%101}\t{i%103}\t{'v'*127}\n" for i in range(1, 15001))
    assert copy_into(peer, "race", data.encode()) == b"COPY 15000\0"
    peer.query("CREATE INDEX race_a ON race(a)")
    peer.query("CREATE INDEX race_b ON race(b)")
    peer.query("VACUUM ANALYZE race")


RACE_QUERY = "SELECT id FROM race WHERE a=1 OR b=1"


def index_tids(control, peer):
    [[node]] = peer.query("SELECT relfilenode FROM pg_class WHERE relname='race_a'")
    result = control(f"""(dolist (pair (btree-search {int(node)} (encode-index-key '(1) '(:int4))))
                            (format t "~&TID=~d/~d~%" (car pair) (cdr pair)))""")
    return set(re.findall(r"TID=\d+/\d+", result))


def vacuum_race(port, server, *, old_snapshot, refill):
    """Use a sparse OR to reproduce isolation/specs/index-only-bitmapscan.spec."""
    from lossy_indexes import suspend_first

    with ExitStack() as stack:
        reader, writer = [stack.enter_context(closing(Connection(port))) for _ in range(2)]
        control = ControlClient(server.control_socket).control if server else None
        race_table(writer)
        if not server:
            reader.query("SET enable_seqscan=off")
        plan = explain_text(reader, "EXPLAIN " + RACE_QUERY)
        assert "BitmapOr" in plan and "Bitmap Heap Scan" in plan, plan
        expected = sorted(writer.query(RACE_QUERY))
        if control:
            before = index_tids(control, writer)
            assert len(before) > 100, len(before)
        delete = "DELETE FROM race WHERE id>1 AND (a=1 OR b=1)"
        if not old_snapshot:
            writer.query(delete)
            expected = [["1"]]
        rows, _ = suspend_first(reader, RACE_QUERY)
        try:
            assert rows == [["1"]], rows
            if old_snapshot:
                writer.query(delete)
            writer.query("VACUUM race")
            if control:
                after = index_tids(control, writer)
                assert (after == before if old_snapshot else len(after) == 1), len(after)
            if refill:
                writer.query("INSERT INTO race SELECT i,1,1,'" + "r"*127 + "' FROM generate_series(20001,21000) s(i)")
                if control:
                    recycled = (before - after) & index_tids(control, writer)
                    if not old_snapshot:
                        assert recycled, "writer did not reuse a candidate TID"
                        print(f"PASS observed {len(recycled)} recycled a=1 index TIDs", flush=True)
            packets = cycle(reader, [frame(b"E", b"active\0" + bytes(4))], portal_control=True)
            rows.extend(reader.data_row(body) for kind, body in packets if kind == b"D")
            assert packets[-1][0] == b"C" and sorted(rows) == expected, (old_snapshot, refill, len(rows), rows[:5])
        finally:
            reader.query("COMMIT")
        assert writer.query("SELECT count(*) FROM race WHERE a=1 OR b=1") == [["1001" if refill else "1"]]
        writer.query("DROP TABLE race")


def ddl_race(port, native):
    from lossy_indexes import suspend_first

    with ExitStack() as stack:
        writer, observer = [stack.enter_context(closing(Connection(port))) for _ in range(2)]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        pid = writer.query("SELECT pg_backend_pid()")[0][0]
        race_table(writer)
        for action in ("ALTER TABLE race ALTER COLUMN id TYPE bigint", "TRUNCATE race", "DROP INDEX race_b"):
            with closing(Connection(port)) as active:
                if not native:
                    active.query("SET enable_seqscan=off")
                assert "BitmapOr" in explain_text(active, "EXPLAIN " + RACE_QUERY)
                rows, execute = suspend_first(active, RACE_QUERY)
                pending = pool.submit(writer.observe, action)
                try:
                    wait_on_relation(observer, pid, pending, reader_held=True)
                    packet = cycle(active, [execute], portal_control=True)
                    assert packet[-1] == (b"s", b""), packet
                    assert active.data_row(packet[0][1]) == ["102"] and rows == [["1"]]
                    assert not pending.done()
                finally:
                    active.query("COMMIT")
                assert pending.result(10)[0] == "rows", pending.result()
            if action.startswith("TRUNCATE"):
                writer.query("INSERT INTO race SELECT i,i%101,i%103,'test' FROM generate_series(1,15000) s(i)")
                writer.query("ANALYZE race")
        writer.query("DROP TABLE race")


def load_hooks(server):
    control = ControlClient(server.control_socket).control
    control(f'(load "{Path(__file__).with_name("bitmap-measurement.lisp").resolve()}")')
    return control


def interrupt_bitmap(db, query, point, *, crash=False):
    """Stop at a real candidate or pin. Never kill a process outside this fixture."""
    server = db.server
    control = load_hooks(server)
    directory = server.data / "pg_wal"
    marker, resume = [directory / f"test-{op}-{point}" for op in ("paused", "resume")]
    assert not marker.exists() and not resume.exists()
    with closing(Connection(server.port)) as reader, ThreadPoolExecutor(max_workers=1) as pool:
        [[pid]] = reader.query("SELECT pg_backend_pid()")
        assert "Bitmap Heap Scan" in explain_text(reader, "EXPLAIN " + query)
        control(f"(bitmap-test-arm :{point})")
        pending = pool.submit(reader.observe, query)
        try:
            wait_for(point, lambda: marker.exists() or pending.done(), timeout=12)
            assert marker.exists(), pending.result()[:2]
            if crash:
                db.local.close()
                server.stop(immediate=True)
            else:
                assert db.local.query(f"SELECT pg_cancel_backend({pid})") == [["t"]]
        finally:
            if server.process is not None:
                resume.touch()
        if not crash:
            result = pending.result(10)
            assert result == ("error", "57014"), result[:2]
            closed = control("(bitmap-test-check)")
            assert "CLOSED=" in closed and re.search(r"LEASES=[1-9]", closed), closed
            assert reader.query("SELECT 1") == [["1"]]
    if crash:
        marker.unlink()
        for _ in range(2):
            db.restart()
            assert db(query + " ORDER BY id")
            assert "BitmapOr" in explain_text(db.local, "EXPLAIN " + query)


def lifetime(db):
    from lossy_indexes import suspend_first

    server = db.server
    control = load_hooks(server)
    query = "SELECT id FROM hits WHERE a=1 OR b=1"
    expected = sorted(db.reference.query(query))
    for budget in (0, 192, 65536):
        control(f"(bitmap-test-arm nil {budget})")
        heap, = [node for node in plans(analyze(db.local, query)) if node["Node Type"] == "Bitmap Heap Scan"]
        assert heap["Native All Pages"] == (budget == 0) and heap["Native Bitmap Bytes"] <= budget, heap
        assert heap["Native Rechecked Rows"] == (70002 if budget == 0 else heap["Actual Rows"])
        assert "CLOSED=1/1" in control("(bitmap-test-check)")
        with closing(Connection(server.port)) as reader:
            control(f"(bitmap-test-arm nil {budget})")
            rows, execute = suspend_first(reader, query)
            try:
                for _ in range(3):
                    packet = cycle(reader, [execute], portal_control=True)
                    assert packet[-1] == (b"s", b""), packet
                    rows.append(reader.data_row(packet[0][1]))
                rest = cycle(reader, [frame(b"E", b"active\0" + bytes(4))], portal_control=True)
                rows.extend(reader.data_row(body) for kind, body in rest if kind == b"D")
                assert rest[-1][0] == b"C" and sorted(rows) == expected
            finally:
                reader.query("COMMIT")
            assert "CLOSED=1/1" in control("(bitmap-test-check)")
    control("(bitmap-test-arm)")
    with closing(Connection(server.port)) as reader:
        suspend_first(reader, query)
        reader.query("COMMIT")
    assert "CLOSED=1/1" in control("(bitmap-test-check)")
    control("(bitmap-test-arm)")
    assert db.local.observe("SELECT 1/(id-54) FROM hits WHERE a=1 OR b=1") == ("error", "22012")
    assert "CLOSED=1/1" in control("(bitmap-test-check)")
    for point in ("bitmap-candidate", "bitmap-page"):
        interrupt_bitmap(db, query, point)
    interrupt_bitmap(db, query, "bitmap-page", crash=True)
    print("PASS tiny budgets, single-row Execute, early close, error, two cancellations and SIGKILL with two restarts",
          flush=True)


def concurrency(db, port):
    for target in (port, db.server.port):
        native = target == db.server.port
        for old, refill in ((False, False), (False, True), (True, True)):
            vacuum_race(target, db.server if native else None, old_snapshot=old, refill=refill)
        ddl_race(target, native)
    print("PASS suspended VACUUM and refill schedules, rewrite, TRUNCATE and DROP on both servers", flush=True)
    lifetime(db)


def adapter_fixture(db):
    db.reference.query("CREATE EXTENSION pg_trgm")
    db("CREATE TABLE docs(id int,k int,body jsonb,word text) WITH (autovacuum_enabled=false)")
    data = []
    for i in range(1, 20001):
        doc = '{"tag":true}' if i % 101 == 1 else '{"nested":{"tag":1}}' if i % 103 == 1 else '{"plain":0}'
        name = "abcdefghijklmnop" if i == 302 else "sunrise" if i % 107 == 1 else "market"
        data.append(f"{i}\t{i%109}\t{doc}\t{name}\n")
    rows = "".join(data).encode()
    for peer in (db.local, db.reference):
        assert copy_into(peer, "docs", rows) == b"COPY 20000\0"
    db("CREATE INDEX docs_k ON docs(k)")
    db("CREATE INDEX docs_body ON docs USING gin(body)")
    db("CREATE INDEX docs_range ON docs USING brin(id) WITH (pages_per_range=2)")
    db("CREATE INDEX docs_word ON docs USING gin(word gin_trgm_ops)")
    db("ANALYZE docs")
    db("SET pg_trgm.similarity_threshold=1")


def reduced_gin_budget(db):
    """The wide GIN key fits at Bind but exceeds work_mem at Execute."""
    control = load_hooks(db.server)
    for bitmap in (True, False):
        query = "SELECT id FROM docs WHERE word LIKE '%abcdefghijklmnop%'" + (" OR k=1" if bitmap else "")
        expected = sorted(db.reference.query(query))
        assert ["302"] in expected
        with closing(Connection(db.server.port)) as reader:
            reader.query("SET work_mem = '4MB'")
            plan = explain_text(reader, "EXPLAIN " + query)
            assert "docs_word" in plan and ("BitmapOr" in plan) == bitmap, plan
            if bitmap:
                for budget in (65536, 120000):
                    control(f"(bitmap-test-arm nil {budget})")
                    tree = analyze(reader, query)
                    heap, = [node for node in plans(tree) if node["Node Type"] == "Bitmap Heap Scan"]
                    closed = control("(bitmap-test-check)")
                    assert tree["Actual Rows"] == len(expected), tree
                    if budget == 65536:
                        assert "GIN=0" in closed and heap["Native All Pages"], (closed, heap)
                    else:
                        assert "GIN=1" in closed and not heap["Native All Pages"], (closed, heap)
                        assert 14 * 8192 < heap["Native Bitmap Bytes"] <= budget, heap
            reader.query("BEGIN")
            try:
                assert not cycle(reader, [parse(query, (), b"wide_gin")])
                for memory in ("4MB", "64kB"):
                    portal = memory.encode()
                    assert not cycle(reader, [bind([], statement=b"wide_gin", portal=portal)], portal_control=True)
                    reader.query(f"SET LOCAL work_mem = '{memory}'")
                    control("(bitmap-test-arm)")
                    replies = cycle(reader, [frame(b"E", portal + b"\0" + bytes(4))], portal_control=True)
                    assert replies[-1][0] == b"C" and sorted(
                        reader.data_row(b) for k, b in replies if k == b"D") == expected
                    closed = control("(bitmap-test-check)" if bitmap else "(bitmap-test-check t)")
                    if memory == "64kB":
                        assert "FALLBACK=T GIN=0" in closed and ("ALL=T" in closed) == bitmap, closed
                    else:
                        assert "FALLBACK=NIL GIN=1" in closed, closed
            finally:
                reader.query("ROLLBACK")


def adapter_checks(db, port):
    from lossy_indexes import suspend_first

    adapter_fixture(db)
    reduced_gin_budget(db)
    control = load_hooks(db.server)
    for condition, sources in (
        ("body ? 'tag' OR k=1", {"gin", "btree"}),
        ("body ? 'tag' AND k=1", {"gin", "btree"}),
        ("id=15000 OR k=1", {"brin", "btree"}),
        ("body ? 'tag' OR id=15000", {"gin", "brin"}),
        ("id < 3500 AND k=1", {"brin", "btree"}),
        ("word % 'sunrise' OR k=1", {"gin", "btree"}),
        ("word LIKE '%unr%' OR (k=1 AND body ? 'tag')", {"gin", "btree"}),
        ("(k=1 OR body ? 'tag') AND (word LIKE '%unr%' OR id=1899)", {"gin", "btree", "brin"}),
    ):
        query = "SELECT id FROM docs WHERE " + condition
        tree = analyze(db.local, query)
        methods = {n["Native Index Method"] for n in plans(tree) if n["Node Type"] == "Bitmap Index Scan"}
        assert methods == sources, (condition, tree)
        heap, = [node for node in plans(tree) if node["Node Type"] == "Bitmap Heap Scan"]
        if condition == "body ? 'tag' OR id=15000":
            assert heap["Exact Heap Blocks"] > 0 and heap["Lossy Heap Blocks"] > 0, heap
        rows = db(query + " ORDER BY id")
        assert rows and tree["Actual Rows"] == len(rows)
        if condition == "body ? 'tag' OR k=1":
            assert heap["Native Rechecked Rows"] > len(rows), heap
        for budget in (0, 256, 1 << 20):
            control(f"(bitmap-test-arm nil {budget})")
            assert sorted(db.local.query(query)) == sorted(rows), (condition, budget)
            assert "CLOSED=" in control("(bitmap-test-check)")
    db("SELECT brin_desummarize_range('docs_range', 6)")
    db("UPDATE docs SET id=-20, body='{}' WHERE id=15000")
    db("DELETE FROM docs WHERE id=203")
    db("VACUUM docs")
    assert db("SELECT id FROM docs WHERE id=-20 OR body ? 'tag' ORDER BY id")[0] == ["-20"]
    for condition in ("body ? 'tag' OR k=1", "id=15000 OR k=1"):
        interrupt_bitmap(db, "SELECT id FROM docs WHERE " + condition, "bitmap-candidate")
    for target in (port, db.server.port):
        with closing(Connection(target)) as reader:
            reader.query("SET pg_trgm.similarity_threshold=1")
            if target == port:
                reader.query("SET enable_bitmapscan=off")
            query = "SELECT id FROM docs WHERE word % 'sunrise' OR k=1"
            rows, execute = suspend_first(reader, query)
            try:
                assert rows == [["1"]], rows
                reader.query("SET LOCAL pg_trgm.similarity_threshold=0")
                packet = cycle(reader, [execute], portal_control=True)
                assert reader.data_row(packet[0][1]) == ["2"] and packet[-1] == (b"s", b""), packet[:2]
            finally:
                reader.query("ROLLBACK")
    db("DROP TABLE docs")
    print("PASS JSONB, trigram, BRIN and B-tree mixtures, live threshold, unsummarized range and cursor cleanup",
          flush=True)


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
            concurrency(db, port)
            adapter_checks(db, port)
            print(f"PASS {db.count} paired SQL statements", flush=True)


if __name__ == "__main__":
    main()
