"""Verify native lossy scans against a heap-only copy and the pinned C server."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
from datetime import date, timedelta
import json
from pathlib import Path
import struct

from interop.control_client import ControlClient
from partitioning import Connection, Pair, c_server, copy_into, owned_server, wait_for, wait_on_relation
from binary_values import bind, cycle, frame, parse
from parking_wire import explain_text


def access_path(db, sql, index=None):
    plan = explain_text(db, "EXPLAIN (COSTS OFF) " + sql)
    required = f"Index Scan using {index} " if index else "Seq Scan on "
    assert required in plan, (sql, required, plan)
    return plan


def compare_scan(pair, table, condition, index=None, *, bitmap_or=None):
    """Check actual rows, independent of physical heap order."""
    query = "SELECT id FROM " + table + " WHERE " + condition
    plain = "SELECT id FROM plain_" + table + " WHERE " + condition
    access_path(pair.local, plain)
    if bitmap_or:
        plan = explain_text(pair.local, "EXPLAIN (COSTS OFF) " + query)
        assert "BitmapOr" in plan and plan.count(f"Bitmap Index Scan on {bitmap_or}") == 2, plan
    else:
        access_path(pair.local, query, index)
    results = [sorted(db.query(sql)) for db, sql in
               ((pair.local, plain), (pair.local, query), (pair.reference, query))]
    assert results[0] == results[1] == results[2], (condition, [r[:6] for r in results], list(map(len, results)))
    assert len({row[0] for row in results[0]}) == len(results[0]), condition
    # Native count reductions consume visible page spans directly.
    for relation in (table, "plain_" + table):
        count = pair.local.query("SELECT count(*) FROM " + relation + " WHERE " + condition)
        assert count == [[str(len(results[0]))]], (condition, relation, count, len(results[0]))
    return results[0]


def check_index_identity(pair, name, method, opclass):
    rows = pair(f"SELECT am.amname,op.opcname,i.indisvalid,i.indisready,i.indislive "
                f"FROM pg_class c JOIN pg_index i ON i.indexrelid=c.oid "
                f"JOIN pg_am am ON am.oid=c.relam "
                f"JOIN pg_opclass op ON op.opcmethod=am.oid AND op.oid::text=i.indclass::text "
                f"WHERE c.relname='{name}'")
    assert rows == [[method, opclass, "t", "t", "t"]], rows


def suspend_first(reader, query):
    assert not cycle(reader, [parse(query, (), b"held")])
    reader.query("BEGIN")
    execute = frame(b"E", b"active\0" + struct.pack("!I", 1))
    first = cycle(reader, [bind([], statement=b"held", portal=b"active"), execute], portal_control=True)
    assert first[0][0] == b"D" and first[1:] == [(b"s", b"")], first
    return [reader.data_row(first[0][1])], execute


def suspended_scan(port, query, expected, index, changes, native):
    """Retain the old snapshot while writes, pruning and then DROP compete."""
    with ExitStack() as stack:
        reader, writer, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = writer.query("SELECT pg_backend_pid()")[0][0]
        if native:
            access_path(reader, query, index)
        else:
            reader.query("SET enable_seqscan = off")
            assert index in explain_text(reader, "EXPLAIN " + query)
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        rows, execute = suspend_first(reader, query)
        try:
            for sql in changes:
                writer.query(sql)
            pending = pool.submit(writer.observe, f"DROP INDEX {index}")
            wait_on_relation(observer, pid, pending, reader_held=True)
            for _ in range(len(expected)):
                packet = cycle(reader, [execute], portal_control=True)
                rows.extend(reader.data_row(body) for kind, body in packet if kind == b"D")
                if packet[-1][0] == b"C":
                    break
                assert packet[-1] == (b"s", b""), packet
            assert packet[-1][0] == b"C" and sorted(rows) == sorted(expected), (rows[:5], len(rows), packet[-1])
            assert not pending.done()
        finally:
            reader.query("COMMIT")
        assert pending.result(5) == ("rows", [], [], ["DROP INDEX"]), pending.result()


def corpus():
    # The long keys collide under PostgreSQL hash_any on these UTF-8 bytes.
    first, second = ("x" * 128 + suffix for suffix in ("125467", "156173"))
    rows = [
        None, "{}", "[]", "null", '"root"', "true", "42", "[1,2,2,3]",
        '{"scale":12.300}', '{"scale":12.3}', '{"scale":"12.3"}',
        '{"rare":1,"extra":null}', '{"nested":{"rare":1}}', '["rare","rare"]',
        '{"rare":"extra"}', '{"extra":false}', '{"tag":["rare","extra"]}',
        '{"left":{"x":1},"right":{"y":2}}', '{"left":{"y":2},"right":{"x":1}}',
        '{"x":[{"x":1}]}', '{"array":["leaf", "leaf", "other"]}', '{"empty":[]}',
        '{"empty":{}}', '{"nullkey":null}', '{"nullkey":"null"}',
        '{"num":123.000000000000000000000001}', '{"num":123.000000000000000000000002}',
        json.dumps({first: 7}), json.dumps({second: 7}), json.dumps({"long": first}),
        json.dumps({"long": second}), json.dumps({"☃" * 120: ["café"]}, ensure_ascii=False),
        json.dumps({"large": list(range(2300)), "toast": "y" * 12000}),
    ]
    for i in range(8400):
        rows.append(json.dumps({"common": i, f"k{i}": [i, i], "path": {"label": "inside"}}))
    return rows, first, second


def gin_catalog(db):
    """JSONPath strategies 15 and 16 are outside the supported operator set."""
    assert db.local.query("SELECT count(*) FROM pg_amop WHERE amopfamily=4036") == [["4"]]
    members = db("SELECT a.oid,a.amopstrategy,o.oid,o.oprname,o.oprleft,o.oprright,p.proname "
                 "FROM pg_amop a JOIN pg_operator o ON o.oid=a.amopopr "
                 "JOIN pg_proc p ON p.oid=o.oprcode::oid "
                 "WHERE a.amopfamily=4036 AND a.amopstrategy<=11 ORDER BY a.oid")
    assert [int(r[1]) for r in members] == [7, 9, 10, 11], members
    procedures = db("SELECT a.oid,a.amprocnum,p.oid,p.proname,p.proargtypes::text,p.prorettype "
                    "FROM pg_amproc a JOIN pg_proc p ON p.oid=a.amproc::oid "
                    "WHERE a.amprocfamily=4036 ORDER BY a.oid")
    assert [int(r[1]) for r in procedures] == [1, 2, 3, 4, 6], procedures
    assert db("""SELECT jsonb_contains('{"a":1}'::jsonb,'{"a":1.0}'::jsonb),
                 jsonb_exists('["x"]'::jsonb,'x'),jsonb_exists_any('{}'::jsonb,ARRAY['x']),
                 jsonb_exists_all('{"k":true}'::jsonb,ARRAY['k',NULL]),
                 jsonb_contained('1'::jsonb,'[1]'::jsonb)""") == [["t", "t", "f", "t", "t"]]


def brin_catalog(db):
    types = "(20,21,23,1082,1114,1184)"
    members = db("SELECT a.oid,a.amopfamily,a.amoplefttype,a.amoprighttype,a.amopstrategy,o.oid,o.oprname "
                 "FROM pg_amop a JOIN pg_operator o ON o.oid=a.amopopr "
                 "WHERE a.amopmethod=3580 AND a.amopfamily IN (4054,4059) "
                 f"AND a.amoplefttype IN {types} AND a.amoprighttype IN {types} ORDER BY a.oid")
    assert len(members) == 90 and [int(r[4]) for r in members] == [1, 2, 3, 4, 5] * 18
    procedures = db("SELECT a.oid,a.amprocfamily,a.amproclefttype,a.amprocrighttype,a.amprocnum,"
                    "p.oid,p.proname,p.proargtypes::text,p.prorettype "
                    "FROM pg_amproc a JOIN pg_proc p ON p.oid=a.amproc::oid "
                    f"WHERE a.amprocfamily IN (4054,4059) AND a.amproclefttype IN {types} ORDER BY a.oid")
    assert len(procedures) == 24 and [int(r[4]) for r in procedures] == [1, 2, 3, 4] * 6
    print("PASS BRIN min/max catalog, 90 operators and 24 support entries", flush=True)


def brin_maintenance(db):
    catalog = db("SELECT oid,proname,proargtypes::text,prorettype,proisstrict,provolatile,proparallel,prosrc "
                 "FROM pg_proc WHERE oid IN (3952,3999,4014) ORDER BY oid")
    assert len(catalog) == 3
    db("CREATE TABLE br_ctl(v int PRIMARY KEY) WITH (autovacuum_enabled=false)")
    db("CREATE INDEX br_ctl_idx ON br_ctl USING brin(v) WITH (pages_per_range = 2)")
    check_index_identity(db, "br_ctl_idx", "brin", "int4_minmax_ops")
    db("SELECT pg_get_indexdef('br_ctl_idx'::regclass)")
    summarize = "SELECT brin_summarize_new_values('br_ctl_idx')"
    assert db(summarize) == [["0"]]
    db("INSERT INTO br_ctl VALUES (1)")
    assert db(summarize) == [["0"]]
    db("INSERT INTO br_ctl SELECT i FROM generate_series(2,1000) s(i)")
    assert db("SELECT pg_relation_size('br_ctl') / 8192") == [["5"]]
    assert db("SELECT brin_summarize_range('br_ctl_idx',3)") == [["1"]]
    assert db("SELECT brin_summarize_range('br_ctl_idx',2)") == [["0"]]
    assert db("SELECT brin_summarize_range('br_ctl_idx',6)") == [["0"]]
    assert db("SELECT brin_summarize_range('br_ctl_idx',5)") == [["1"]]
    assert db(summarize) == [["0"]]
    db("BEGIN")
    db("SELECT brin_desummarize_range('br_ctl_idx',3)")
    db("ROLLBACK")
    db("SELECT brin_desummarize_range('br_ctl_idx',1)")
    db("SELECT brin_desummarize_range('br_ctl_idx',1000000)")
    db.restart()
    assert db("SELECT brin_summarize_range('br_ctl_idx',4294967295)") == [["2"]]
    assert db(summarize) == [["0"]]
    db("SELECT brin_summarize_range('br_ctl_idx',NULL),brin_desummarize_range(NULL,1)")
    for func, too_far in (("summarize", 4294967296), ("desummarize", 4294967295)):
        for arg in (-1, too_far):
            db(f"SELECT brin_{func}_range('br_ctl_idx',{arg})", "22003")
        for name in ("br_ctl", "br_ctl_pkey", "pg_class"):
            db(f"SELECT brin_{func}_range('{name}',1)", "42809")
        db(f"SELECT brin_{func}_range(987654321::regclass,0)", "XX000")
    db("BEGIN")
    db("TRUNCATE br_ctl")
    db("INSERT INTO br_ctl VALUES(55)")
    db("SELECT brin_desummarize_range('br_ctl_idx',0)")
    assert db(summarize) == [["1"]]
    db("ROLLBACK")
    assert db(summarize) == [["0"]]
    assert db("SELECT count(*) FROM br_ctl") == [["1000"]]
    db("BEGIN")
    db("CREATE INDEX br_new ON br_ctl USING brin(v)")
    db("SELECT brin_desummarize_range('br_new',0)")
    assert db("SELECT brin_summarize_new_values('br_new')") == [["1"]]
    db("COMMIT")
    assert db("SELECT brin_summarize_new_values('br_new')") == [["0"]]
    # Ordinary VACUUM fills every complete range, including ones whose
    # heap pages are already clean. Manual summarization includes the tail.
    for block in (0, 2, 4):
        db(f"SELECT brin_desummarize_range('br_ctl_idx',{block})")
    db("VACUUM br_ctl")
    assert db("SELECT brin_summarize_range('br_ctl_idx',2)") == [["0"]]
    db.restart()
    assert db(summarize) == [["1"]]
    db("SELECT brin_desummarize_range('br_ctl_idx',0)")
    db("VACUUM br_ctl")
    assert db(summarize) == [["0"]]
    db("VACUUM FULL br_ctl")
    assert db(summarize) == [["0"]]
    db("TRUNCATE br_ctl")
    db("INSERT INTO br_ctl VALUES (23)")
    assert db(summarize) == [["0"]]
    db.restart()
    assert db("SELECT v FROM br_ctl WHERE v=23") == [["23"]]
    db("DROP TABLE br_ctl")
    print("PASS BRIN boundaries, manual summary controls, staged storage, rollback and restart", flush=True)


def brin_build_visibility(db, port):
    """A plain build may certify a committed page only below every old snapshot."""
    db("CREATE TABLE br_visible(v bigint) WITH (autovacuum_enabled=false)")
    [[node]] = db.local.query("SELECT relfilenode FROM pg_class WHERE relname='br_visible'")

    def check_bit(expected):
        control = ControlClient(db.server.control_socket).control
        reply = control(f'(format t "~&VM=~d~%" (visibilitymap-status {int(node)} 0))')
        assert f"VM={expected}" in reply.splitlines(), reply

    build = "CREATE INDEX br_visible_idx ON br_visible USING brin(v)"
    count = "SELECT count(*) FROM br_visible"
    with closing(Connection(db.server.port)) as local, closing(Connection(port)) as reference:
        for reader in (local, reference):
            # Retain this query's snapshot without holding a transaction-wide
            # schema lease, which would serialize the build behind COMMIT.
            reader.query("BEGIN")
            reader.query("DECLARE held CURSOR FOR " + count)
        db("INSERT INTO br_visible SELECT i FROM generate_series(1,100) s(i)")
        db(build)
        check_bit(0)
        for reader in (local, reference):
            assert reader.query("FETCH ALL FROM held") == [["0"]]
            reader.query("COMMIT")
    db("DROP INDEX br_visible_idx")
    db(build)
    check_bit(1)
    db.restart()
    check_bit(1)
    db("INSERT INTO br_visible VALUES (101)")
    check_bit(0)
    assert db(count) == [["101"]]
    db("DROP TABLE br_visible")
    print("PASS BRIN build visibility horizon, restart and writer invalidation", flush=True)


def brin_writer_race(server, writer):
    """Stop after the scan, then widen both ends and add a NULL before publication."""
    point = "brin-before-publication"
    marker = server.data / "pg_wal" / f"test-paused-{point}"
    resume = server.data / "pg_wal" / f"test-resume-{point}"
    control = ControlClient(server.control_socket).control
    control(f'(load "{Path(__file__).resolve().with_name("lossy-index-measurement.lisp")}")')
    writer.query("CREATE TABLE br_live(id int, v int) WITH (autovacuum_enabled=false)")
    writer.query("INSERT INTO br_live VALUES (1,1),(2,2)")
    writer.query("CREATE INDEX br_live_idx ON br_live USING brin(v) WITH (pages_per_range=64)")
    node = int(writer.query("SELECT relfilenode FROM pg_class WHERE relname='br_live_idx'")[0][0])

    def check_bounds(expected):
        result = control(f"(inspect-brin-range {node} 10105 64 0)")
        assert f"BOUNDS={expected}\n" in result, result

    summarize = "SELECT brin_summarize_new_values('br_live_idx')"
    with ExitStack() as stack:
        worker, vacuum = [stack.enter_context(closing(Connection(server.port))) for _ in range(2)]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=2))
        pid, vacuum_pid = (db.query("SELECT pg_backend_pid()")[0][0] for db in (worker, vacuum))
        for cancel in (False, True):
            writer.query("SELECT brin_desummarize_range('br_live_idx',0)")
            assert not marker.exists() and not resume.exists()
            control(f'(setf *wal-test-pause-at* "{point}")')
            task = pool.submit(worker.observe, summarize)
            try:
                wait_for(point, marker.exists)
                if cancel:
                    writer.query("INSERT INTO br_live VALUES(5,9999)")
                    assert writer.query(f"SELECT pg_cancel_backend({pid})") == [["t"]]
                else:
                    writer.query("INSERT INTO br_live VALUES(3,7000),(4,NULL)")
                    writer.query("UPDATE br_live SET v=-4000 WHERE id=2")
                    cleanup = pool.submit(vacuum.query, "VACUUM br_live")
                    wait_on_relation(writer, vacuum_pid, cleanup, reader_held=True)
            finally:
                control("(setf *wal-test-pause-at* nil)")
                resume.touch()
            result = task.result(10)
            if cancel:
                assert result == ("error", "57014"), result
                check_bounds("9999,9999,NIL,T")
                assert writer.query(summarize) == [["1"]]
                check_bounds("-4000,9999,T,NIL")
            else:
                assert result[0] == "rows" and result[2] == [["1"]], result
                cleanup.result(10)
                check_bounds("-4000,7000,T,NIL")
            assert writer.query(summarize) == [["0"]]
    writer.query("DROP TABLE br_live")
    print("PASS BRIN publication raced with INSERT, UPDATE, NULL, VACUUM and cancellation", flush=True)


def brin_checks(db):
    """Use ordered keys with a fully NULL span and one mixed range."""
    columns = [("s", "int2"), ("v", "int4"), ("b", "int8"), ("d", "date"),
               ("ts", "timestamp"), ("tz", "timestamptz")]

    def rows():
        for i in range(12000):
            day = date(2000, 1, 1) + timedelta(days=i)
            when = str(day) if 0 < i < 11999 else ("-infinity" if not i else "infinity")
            values = [i, i * 2, -5000000000 - i, when, when, when]
            if 3500 <= i < 4700 or i == 10800:
                values = [r"\N"] * 6
            yield "\t".join(map(str, [i] + values)) + "\n"

    data = "".join(rows()).encode()
    for table in ("readings", "plain_readings"):
        definition = ",".join(f"{name} {kind}" for name, kind in columns)
        db(f"CREATE TABLE {table}(id int,{definition}) WITH (autovacuum_enabled=false)")
        for peer in (db.local, db.reference):
            assert copy_into(peer, table, data) == b"COPY 12000\0"
    for i, (name, kind) in enumerate(columns):
        index = f"br_{name}"
        opclass = f"{kind}_minmax_ops"
        db(f"CREATE INDEX {index} ON readings USING brin({name} {opclass}) WITH (pages_per_range={1 << (i % 4)})")
        check_index_identity(db, index, "brin", opclass)
    db("ANALYZE readings")
    db.restart()
    tests = {
        "s": ["s=4900", "4900::bigint=s", "s<=12", "33000::bigint<s", "s>9000 AND s<9020", "s IS NOT NULL"],
        "v": ["v=82", "v>=22005 AND v<=22035", "v=1", "v>17000 AND id%19=0", "v>=23800 AND v IS NOT NULL"],
        "b": ["b=-5000000123", "b>-5000000100", "b < -5000011990", "b=0"],
        "d": ["d=date '2016-07-04'", "d>=date '2032-01-01'", "d<'2000-01-03'::date", "d='infinity'::date"],
        "ts": ["ts=timestamp '2000-07-01'", "ts>'2032-04-04 15:14:00'::timestamp",
               "ts=timestamp '-infinity'", "ts>=timestamp '2020-01-01' AND ts<timestamp '2020-01-03'"],
        "tz": ["tz='2015-03-13 03:00:00+03'::timestamptz", "tz>='infinity'::timestamptz",
               "tz<='2000-01-25 01:00+01'::timestamptz"],
    }
    for column, conditions in tests.items():
        for condition in conditions + [f"{column} IS NULL"]:
            compare_scan(db, "readings", condition, f"br_{column}")
    assert db("SELECT id FROM readings WHERE v>=14000 AND v<14500 ORDER BY id DESC LIMIT 3") == [
        ["7249"], ["7248"], ["7247"]]
    [[body]] = db.local.query("EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) SELECT id FROM readings WHERE v=82")
    recheck = json.loads(body)[0]["Plan"]["Plans"][0]
    scan = recheck["Plans"][0]
    assert scan["Native Index Method"] == "brin" and scan["Native Candidate"] == "Block Range", scan
    assert 1 < scan["Actual Rows"] < 12000
    assert recheck["Actual Rows"] == 1 and recheck["Rows Removed by Filter"] == scan["Actual Rows"] - 1
    assert "Rows Removed by Index Recheck" not in scan
    db("SET TIME ZONE 'America/New_York'")
    # Exercise the generated temporal projections used to populate BRIN keys.
    # A calendar day and 24 hours stop agreeing at the spring transition.
    times = db("SELECT i,date '2024-03-09' + i,"
               "timestamptz '2024-03-09 12:00:00-05' + i * interval '1 day',"
               "timestamptz '2024-03-09 12:00:00-05' + i * interval '24 hours' "
               "FROM generate_series(-1,2) s(i)")
    assert times[2] == ["1", "2024-03-10", "2024-03-10 12:00:00-04", "2024-03-10 13:00:00-04"]
    for term in ("d=timestamp '2019-02-25'", "ts=date '2016-10-25'", "tz=timestamp '2015-03-12 20:00:00'"):
        compare_scan(db, "readings", term)
    for term in ("v=42 OR v=77", "v IS NULL OR v<11"):
        compare_scan(db, "readings", term, bitmap_or="br_v")
    db("SET TIME ZONE 'UTC'")
    for sql in ("INSERT INTO {} (id,v) VALUES(12000,-1000),(12001,NULL)",
                "UPDATE {} SET v=80000 WHERE id=1234", "DELETE FROM {} WHERE id=11999",
                "BEGIN", "INSERT INTO {} (id,v) VALUES (12345,90000)", "ROLLBACK"):
        for table in (("readings", "plain_readings") if "{}" in sql else ("",)):
            db(sql.format(table))
    for value in (80000, -1000, 90000, 2468, 23998):
        compare_scan(db, "readings", f"v={value}", "br_v")
    compare_scan(db, "readings", "v IS NULL", "br_v")
    for table in ("readings", "plain_readings"):
        db(f"VACUUM {table}")
        db(f"INSERT INTO {table}(id,v) VALUES (13000,90001),(13001,NULL)")
    compare_scan(db, "readings", "v=90001", "br_v")
    for table in ("readings", "plain_readings"):
        db(f"VACUUM FULL {table}")
        db(f"ANALYZE {table}")
    db.restart()
    assert db("SELECT brin_summarize_new_values('br_v')") == [["0"]]
    compare_scan(db, "readings", "v=90001", "br_v")
    compare_scan(db, "readings", "v IS NULL", "br_v")
    db("DROP TABLE readings,plain_readings")
    print("PASS BRIN six types, NULLs, infinity, mixed types, rechecks, ordering, DML and rollback", flush=True)


def brin_snapshot_race(port, native):
    """Cover both directions across a rescan of a desummarized range."""
    with closing(Connection(port)) as writer, closing(Connection(port)) as reader:
        writer.query("CREATE TABLE br_snap(id int,v int) WITH (autovacuum_enabled=false)")
        writer.query("INSERT INTO br_snap SELECT i,i FROM generate_series(1,24000) s(i)")
        writer.query("CREATE INDEX br_snap_idx ON br_snap USING brin(v) WITH (pages_per_range=8)")
        writer.query("ANALYZE br_snap")
        if not native:
            reader.query("SET enable_seqscan = off")
        probe = "SELECT id FROM br_snap WHERE v=-70001"
        if native:
            access_path(reader, probe, "br_snap_idx")
        else:
            assert "br_snap_idx" in explain_text(reader, "EXPLAIN " + probe)
        tail = int(writer.query("SELECT pg_relation_size('br_snap')/8192")[0][0]) - 1
        writer.query(f"SELECT brin_desummarize_range('br_snap_idx',{tail})")
        writer.query("BEGIN")
        writer.query("INSERT INTO br_snap VALUES(24001,-70001)")
        assert (int(writer.query("SELECT pg_relation_size('br_snap')/8192")[0][0]) - 1) // 8 == tail // 8
        assert reader.query(probe) == []
        assert reader.query(f"SELECT brin_summarize_range('br_snap_idx',{tail})") == [["1"]]
        writer.query("COMMIT")
        assert reader.query(probe) == [["24001"]]
        reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
        assert reader.query(probe) == [["24001"]]
        writer.query("DELETE FROM br_snap WHERE id=24001")
        writer.query(f"SELECT brin_desummarize_range('br_snap_idx',{tail})")
        assert writer.query(f"SELECT brin_summarize_range('br_snap_idx',{tail})") == [["1"]]
        writer.query("VACUUM br_snap")
        assert reader.query(probe) == [["24001"]]
        reader.query("COMMIT")
        assert reader.query(probe) == []
        writer.query("DROP TABLE br_snap")


def brin_portal(db, port):
    db("CREATE TABLE br_active(id int, v int) WITH (autovacuum_enabled=false)")
    db("INSERT INTO br_active SELECT i,i FROM generate_series(1,140000) s(i)")
    db("CREATE INDEX br_held ON br_active USING brin(v) WITH (pages_per_range=1)")
    db("ANALYZE br_active")
    # Cross the 256-interval pull buffer and a 339-slot native map page.
    query = "SELECT id FROM br_active WHERE v<=90000 AND id%150=0"
    changes = ["UPDATE br_active SET v=200000 WHERE id=81000", "DELETE FROM br_active WHERE id=87000",
               "INSERT INTO br_active VALUES(180000,700)",
               "SELECT brin_desummarize_range('br_held',358)",
               "SELECT brin_summarize_range('br_held',358)", "VACUUM br_active"]
    for target in (port, db.server.port):
        native = target == db.server.port
        brin_snapshot_race(target, native)
        suspended_scan(target, query, [[str(i)] for i in range(150, 90001, 150)], "br_held", changes, native)
    assert db("SELECT count(*) FROM br_active WHERE v<=90000 AND id%150=0") == [["599"]]
    db("DROP TABLE br_active")
    print("PASS BRIN in-progress insert, old snapshot, one-row portal, VACUUM and DROP on both servers", flush=True)


def brin_partitions(db):
    db("CREATE TABLE br_parent(id bigint, v int, label text) PARTITION BY RANGE(id)")
    db("CREATE TABLE br_first PARTITION OF br_parent FOR VALUES FROM (0) TO (5000)")
    db("CREATE INDEX br_parent_idx ON br_parent USING brin(v) WITH (pages_per_range=2)")
    db("CREATE TABLE br_last(v int, label text, id bigint)")
    db("CREATE INDEX br_last_idx ON br_last USING brin(v) WITH (pages_per_range=2)")
    db("ALTER TABLE br_parent ATTACH PARTITION br_last FOR VALUES FROM (5000) TO (10000)")
    db("INSERT INTO br_parent SELECT i,i,'row' FROM generate_series(1,9999) s(i)")
    db("ANALYZE br_first")
    db("ANALYZE br_last")
    db("SELECT brin_summarize_new_values('br_parent_idx')", "42809")
    db("SELECT brin_desummarize_range('br_parent_idx',0)", "42809")
    for peer in (db.local, db.reference):
        assert int(peer.query("SELECT brin_summarize_new_values('br_last_idx')")[0][0]) > 0
    db("UPDATE br_parent SET id=5000, v=-777 WHERE id=2")
    db("UPDATE br_parent SET v=NULL WHERE id=8123")
    db.restart()
    assert db("SELECT count(*) FROM pg_inherits WHERE inhparent='br_parent_idx'::regclass "
              "AND inhrelid='br_last_idx'::regclass") == [["1"]]
    for predicate, expected in (("-777=v", "5000"), ("v IS NULL", "8123"), ("v>=8765 AND v<8766", "8765")):
        sql = "SELECT id,label FROM br_parent WHERE " + predicate
        access_path(db.local, sql, "br_last_idx")
        assert db(sql) == [[expected, "row"]]
    db("DROP TABLE br_parent")
    print("PASS BRIN partitioned parent, reordered leaf, row movement and restart", flush=True)


def gin_partitions(db):
    """Cover both existing leaves and late children with reordered columns."""
    db("CREATE TABLE timeline (id bigint, body jsonb) PARTITION BY RANGE(id)")
    db("CREATE TABLE early PARTITION OF timeline FOR VALUES FROM (0) TO (5000)")
    db("CREATE INDEX timeline_gin ON timeline USING gin(body)")
    db("CREATE TABLE late (body jsonb, id bigint)")
    db("CREATE INDEX late_gin ON late USING gin(body)")
    db("ALTER TABLE timeline ATTACH PARTITION late FOR VALUES FROM (5000) TO (10000)")
    db("""INSERT INTO timeline SELECT i, '{"common":42}'::jsonb FROM generate_series(1,9999) s(i)""")
    db("""UPDATE timeline SET id=5000+id, body='{"moved":1}' WHERE id=2""")
    db("VACUUM timeline")
    check_index_identity(db, "timeline_gin", "gin", "jsonb_ops")
    check_index_identity(db, "late_gin", "gin", "jsonb_ops")
    sql = "SELECT id FROM late WHERE body ? 'moved'"
    access_path(db.local, sql, "late_gin")
    assert db(sql) == [["5002"]]
    db.restart()
    assert db("SELECT count(*) FROM pg_inherits WHERE inhparent='timeline_gin'::regclass "
              "AND inhrelid='late_gin'::regclass") == [["1"]]
    parent = "SELECT id FROM timeline WHERE body ? 'moved'"
    access_path(db.local, parent, "late_gin")
    assert db(parent) == [["5002"]]
    db("DROP TABLE timeline")


def gin_generated_rows(db):
    """Check batched projections and scalar defaults on the same indexed table."""
    db("CREATE TABLE computed(id bigint, tag varchar(127), body jsonb)")
    db("CREATE INDEX computed_idx ON computed USING gin(body)")
    db("""INSERT INTO computed(body,id)
          SELECT CASE WHEN i%2=0 THEN jsonb_build_object('z',i,'é',null,'ok',false,'b','[2,3]'::jsonb)
                      ELSE jsonb_build_array(i,'é',null,true) END, i
          FROM generate_series(1,270) s(i)""")
    assert db("SELECT count(*) FROM computed WHERE tag IS NULL AND body ? 'é'") == [["270"]]
    db("""INSERT INTO computed SELECT i, 'v'||i::text, jsonb_build_object('v', i, 'v', 11)
          FROM generate_series(271,280) s(i)""")
    db("""INSERT INTO computed SELECT i, 'v'||i::text, jsonb_build_object('a', i, 'b', true)
          FROM generate_series(281,300) s(i)""")
    rows = db("SELECT id,tag,body::text FROM computed ORDER BY id")
    assert len(rows) == 300 and rows[270][-1] == '{"v": 11}', rows[269:272]
    db("DROP TABLE computed")
    db("CREATE TABLE computed(id bigint, tag integer DEFAULT 17, body jsonb)")
    db("CREATE INDEX computed_idx ON computed USING gin(body)")
    db("""INSERT INTO computed(id,body) SELECT i,jsonb_build_object('n',i)
          FROM generate_series(1,129) s(i)""")
    assert db("SELECT count(*) FROM computed WHERE tag=17 AND body ? 'n'") == [["129"]]
    db("DROP TABLE computed")


def gin_checks(db):
    gin_generated_rows(db)
    values, first, second = corpus()
    data = "".join(f"{i}\t" + ("\\N" if value is None else value.replace("\\", "\\\\")) + "\n"
                   for i, value in enumerate(values)).encode()
    for table in ("docs", "plain_docs"):
        db(f"CREATE TABLE {table}(id integer, body jsonb) WITH (autovacuum_enabled=false)")
        for peer in (db.local, db.reference):
            assert copy_into(peer, table, data) == f"COPY {len(values)}\0".encode()
    db("CREATE INDEX docs_gin ON docs USING gin (body jsonb_ops)")
    check_index_identity(db, "docs_gin", "gin", "jsonb_ops")
    db("ANALYZE docs")
    db.restart()
    check_index_identity(db, "docs_gin", "gin", "jsonb_ops")
    predicates = [
        "body ? 'root'", "body ? 'rare'", "body ? 'leaf'", "body ? 'extra'",
        "body ?| ARRAY['extra','rare','rare',NULL]", "body ?& ARRAY['rare',NULL,'extra']",
        "body ?| '{rare,absent}'::text[]", "body ?& '{rare,absent}'::text[]",
        "body ? 'k8399'", "body ? 'k0'", "body ? 'k447'", "body ? 'k2700'",
        "body ? 'rare' AND id < 14", "body ? 'array' AND body ? 'leaf'",
        f"body ? '{first}'", f"body ? '{second}'", "body ? '" + "☃" * 120 + "'",
    ]
    for value in ('null', 'true', '"root"', '42.00', '[2,2,1]', '{"scale":12.30}', '{"rare":1}',
                  '{"left":{"x":1}}', '{"x":[{"x":1}]}', '{"empty":[]}', '{"empty":{}}',
                  '{"nullkey":null}', '{"num":123.000000000000000000000002}', '{"large":[2299,0]}',
                  '{"toast":"' + "y" * 12000 + '"}', json.dumps({"long": first}), json.dumps({"long": second})):
        predicates.append("body @> '" + value + "'::jsonb")
    for condition in predicates:
        compare_scan(db, "docs", condition, "docs_gin")
    # Prove the two hashed keys really do reach the visible-row recheck.
    [[plan]] = db.local.query("EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) "
                              f"SELECT id FROM docs WHERE body ? '{first}'")
    recheck = json.loads(plan)[0]["Plan"]["Plans"][0]
    assert recheck["Node Type"] == "Filter" and recheck["Rows Removed by Filter"] == 1, recheck
    assert recheck["Actual Rows"] == 1 and recheck["Plans"][0]["Actual Rows"] == 2, recheck
    for condition in ("body @> '{}'", "body @> '[]'", "body ?& '{}'::text[]", "body ?| '{}'::text[]",
                      "body ?& ARRAY[NULL]::text[]", "body ? NULL", "body ? 'common'", "body ? 'label'"):
        compare_scan(db, "docs", condition)

    def both(sql):
        for table in ("docs", "plain_docs"):
            db(sql.replace("TABLE_NAME", table))

    both("""INSERT INTO TABLE_NAME VALUES (9000,'{"write":[1]}'),(9001,'{"write":2}'),(9002,NULL)""")
    db("BEGIN")
    both("""UPDATE TABLE_NAME SET body='{"aborted":true}' WHERE id=9000""")
    both("""INSERT INTO TABLE_NAME VALUES (9003,'{"aborted":1}')""")
    db("ROLLBACK")
    both("""UPDATE TABLE_NAME SET body='{"replaced":true}' WHERE id=9000""")
    both("DELETE FROM TABLE_NAME WHERE id=9001 OR (id>=5000 AND id<7000)")
    both("VACUUM TABLE_NAME")
    both("""INSERT INTO TABLE_NAME VALUES (9004,'{"reuse":true}')""")
    for condition in ("body ? 'write'", "body ? 'aborted'", "body ? 'replaced'", "body ? 'reuse'",
                      "body ? 'k5500'", "body ? 'k8399'", "body ? 'rare'"):
        compare_scan(db, "docs", condition, "docs_gin")
    db("VACUUM FULL docs")
    compare_scan(db, "docs", "body ? 'rare'", "docs_gin")
    db("TRUNCATE docs,plain_docs")
    both("""INSERT INTO TABLE_NAME VALUES(1,'{"restart":42}')""")
    db.restart()
    assert db("SELECT id FROM docs WHERE body ? 'restart'") == [["1"]]
    db("DROP TABLE docs,plain_docs")
    print(f"PASS GIN, {len(predicates)} indexed predicates, eight fallbacks, DML, VACUUM, rewrite and restart",
          flush=True)


def gin_sparse_delete(db):
    """Touch more heap pages than the resident transaction budget."""
    db("CREATE TABLE wide_docs(id int, tag text, body jsonb) WITH (autovacuum_enabled=false)")
    db(f"""INSERT INTO wide_docs SELECT i, '{"x" * 1120}',
           CASE WHEN i%99=0 THEN '{{"rare":1}}'::jsonb ELSE '{{"other":1}}'::jsonb END
           FROM generate_series(1,12000) s(i)""")
    db("CREATE INDEX wide_gin ON wide_docs USING gin(body)")
    db("ANALYZE wide_docs")
    [[size]] = db.local.query("SELECT pg_relation_size('wide_docs')")
    assert int(size) > 1024 * 8192
    rare = "SELECT count(*) FROM wide_docs WHERE body ? 'rare'"
    access_path(db.local, rare, "wide_gin")
    delete = "DELETE FROM wide_docs WHERE id%9=0"
    db("BEGIN")
    db("SAVEPOINT preserve")
    db(delete)
    assert db(rare) == [["0"]]
    db("ROLLBACK TO preserve")
    assert db(rare) == [["121"]]
    db("COMMIT")
    db(delete)
    db.restart()
    for vacuum in (False, True):
        if vacuum:
            db("VACUUM wide_docs")
        assert db(rare) == [["0"]]
        assert db("SELECT count(*),sum(id) FROM wide_docs") == [
            [str(12000 - 1333), str(sum(i for i in range(1, 12001) if i % 9))]]
    db("DROP TABLE wide_docs")
    print("PASS GIN sparse DELETE across spill, savepoint rollback, restart and VACUUM", flush=True)


def mixed_indexes(db):
    """Cover both kinds of index cleanup in a single VACUUM and rewrite."""
    tables = ("mixed", "plain_mixed")

    def both(sql):
        for table in tables:
            db(sql.replace("TABLE_NAME", table))

    both("CREATE TABLE TABLE_NAME(id int, v bigint, body jsonb) WITH (autovacuum_enabled=false)")
    both("""INSERT INTO TABLE_NAME SELECT i,i*10,
            CASE WHEN i%100=0 THEN '{"old":true}'::jsonb ELSE '{"plain":true}'::jsonb END
            FROM generate_series(1,15000) s(i)""")
    db("CREATE UNIQUE INDEX mixed_key ON mixed(id)")
    db("CREATE INDEX mixed_rng ON mixed USING brin(v) WITH (pages_per_range=2)")
    db("CREATE INDEX mixed_docs ON mixed USING gin(body)")
    db("ANALYZE mixed")
    # Leave an interior hole in the map. A TID cleanup must still remove
    # every obsolete posting before VACUUM allows the heap slots to be reused.
    db("SELECT brin_desummarize_range('mixed_rng', 6)")
    both("""UPDATE TABLE_NAME SET v=-1,body='{"moved":true}' WHERE id=400""")
    both("DELETE FROM TABLE_NAME WHERE id%200=0 AND id<>400")

    # A heap recheck can hide stale postings. Every version here has
    # exactly two GIN entries, one key and one Boolean value.
    control = ControlClient(db.server.control_socket).control
    control(f'(load "{Path(__file__).resolve().with_name("lossy-index-measurement.lisp")}")')
    [[node]] = db.local.query("SELECT relfilenode FROM pg_class WHERE relname='mixed_docs'")

    def check_postings(versions):
        reply = control(f'(format t "~&POSTINGS=~d~%" (/ (gin-posting-payload-bytes {int(node)}) +gin-tid-width+))')
        assert f"POSTINGS={2 * versions}\n" in reply, reply

    check_postings(15001)
    both("VACUUM TABLE_NAME")
    check_postings(15000 - 74)
    assert db("SELECT brin_summarize_range('mixed_rng', 6)") == [["0"]]
    both("""INSERT INTO TABLE_NAME SELECT i,i*10,'{"new":true}'::jsonb
            FROM generate_series(200,15000,200) s(i) WHERE i<>400""")
    # VACUUM certified most pages. The reused key points at a new row
    # on a page whose bit was cleared. Require a real heap visibility check.
    from index_only import index_only_node
    query = "SELECT id FROM mixed WHERE id=600"
    scan = index_only_node(db.local, query, "mixed_key", zero=False)
    assert scan["Heap Fetches"] == scan["Native Heap Page Reads"] == 1, scan
    assert scan["Native Index Returns"] == 0 and db.local.query(query) == [["600"]]
    for rewrite in (False, True):
        if rewrite:
            db("VACUUM FULL mixed")
            db("ANALYZE mixed")
            db.restart()
        else:
            db.local.query("SET enable_indexonlyscan=off")
        try:
            assert compare_scan(db, "mixed", "id=600", "mixed_key") == [["600"]]
        finally:
            if not rewrite:
                db.local.query("RESET enable_indexonlyscan")
        for term, index, count in (("v=-1", "mixed_rng", 1),
                                   ("body ? 'old'", "mixed_docs", 75),
                                   ("body ? 'moved'", "mixed_docs", 1),
                                   ("body ? 'new'", "mixed_docs", 74)):
            assert len(compare_scan(db, "mixed", term, index)) == count
    db("DROP TABLE mixed,plain_mixed")
    print("PASS mixed B-tree, GIN and BRIN cleanup, key reuse, rewrite and restart", flush=True)


def gin_race(db, port):
    db("CREATE TABLE active_docs(id int, body jsonb) WITH (autovacuum_enabled=false)")
    db("""INSERT INTO active_docs SELECT i, CASE WHEN i<=600 THEN '{"held":1}'::jsonb
          ELSE '{"other":1}'::jsonb END FROM generate_series(1,15000) s(i)""")
    db("CREATE INDEX active_gin ON active_docs USING gin(body)")
    query = "SELECT id FROM active_docs WHERE body ? 'held'"
    changes = ["""UPDATE active_docs SET body='{"gone":1}' WHERE id=410""",
               "DELETE FROM active_docs WHERE id=520",
               """INSERT INTO active_docs SELECT i,'{"held":1}'::jsonb FROM generate_series(16000,18000) s(i)""",
               "VACUUM active_docs"]
    for target in (port, db.server.port):
        suspended_scan(target, query, [[str(i)] for i in range(1, 601)], "active_gin", changes,
                       target == db.server.port)
    assert db("SELECT count(*) FROM active_docs WHERE body ? 'held'") == [["2599"]]
    db("DROP TABLE active_docs")
    print("PASS GIN one-row portal, updates, posting split, VACUUM and DROP on both servers", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    with c_server(args.postgres_bin.resolve()) as port, closing(Connection(port)) as reference:
        with owned_server() as server, closing(Pair(server, reference)) as db:
            gin_catalog(db)
            brin_catalog(db)
            brin_maintenance(db)
            brin_build_visibility(db, port)
            brin_writer_race(server, db.local)
            brin_checks(db)
            brin_portal(db, port)
            brin_partitions(db)
            gin_checks(db)
            gin_sparse_delete(db)
            mixed_indexes(db)
            gin_partitions(db)
            gin_race(db, port)
            print(f"PASS {db.count} paired SQL statements", flush=True)


if __name__ == "__main__":
    main()
