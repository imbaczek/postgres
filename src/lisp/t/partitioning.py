"""Paired RANGE SQL, catalog, and transaction tests on two disposable clusters."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing, contextmanager
from pathlib import Path
import runpy
import shutil

from interop.control_client import ControlClient


HERE = Path(__file__).resolve().parent
fixture = runpy.run_path(str(HERE / "command-complete.py"))
c_server = runpy.run_path(str(HERE / "view-performance.py"))["c_server"]
wait_for = runpy.run_path(str(HERE / "concurrent-index-ddl.py"))["wait_for"]
Connection = fixture["Connection"]
OwnedLisp = fixture["OwnedLisp"]


@contextmanager
def owned_server(parameters=()):
    server = OwnedLisp(parameters=parameters)
    try:
        server.start()
        yield server
    except BaseException:
        print(f"Retained partition test server in {server.root}", flush=True)
        raise
    else:
        server.stop()
        shutil.rmtree(server.root)
    finally:
        server.stop()


PARTITION_ACTION_PAUSE = "before-partition-auto-action"


@contextmanager
def selected_partition_job(server, db, name):
    """Enable a policy and stop the scheduler after selection, before DDL admission.
    Disarm the one-shot pause before yielding so a test can arm a later WAL boundary.
    """
    control = ControlClient(server.control_socket).control
    marker = server.data / "pg_wal" / f"test-paused-{PARTITION_ACTION_PAUSE}"
    resume = server.data / "pg_wal" / f"test-resume-{PARTITION_ACTION_PAUSE}"
    assert not marker.exists() and not resume.exists()
    control(f'(setf *wal-test-pause-at* "{PARTITION_ACTION_PAUSE}")')
    try:
        try:
            db.query(f"SELECT configure_partition_automation('{name}'::regclass, true)")
            wait_for(f"{name} job selection", marker.exists, timeout=30)
        finally:
            control("(setf *wal-test-pause-at* nil)")
        yield control
    finally:
        if marker.exists():
            resume.touch()
    wait_for(f"{name} release", lambda: not marker.exists() or server.process.poll() is not None)


class Pair:
    """Compare visible values, command tags, and SQLSTATE. OIDs vary by cluster."""

    def __init__(self, server, reference):
        self.server = server
        self.reference = reference
        self.local = Connection(server.port)
        self.count = 0
        self("SET TIME ZONE 'UTC'")

    def __call__(self, sql, error=None):
        expected = self.reference.observe(sql)
        actual = self.local.observe(sql)
        if error:
            assert expected == actual == ("error", error), (sql, expected, actual)
        else:
            assert expected[0] == actual[0] == "rows", (sql, expected, actual)
            assert expected[2:] == actual[2:], (sql, expected, actual)
        self.count += 1
        if not error:
            return actual[2]

    def restart(self):
        self.local.close()
        self.server.stop()
        self.server.start()
        self.local = Connection(self.server.port)
        self("SET TIME ZONE 'UTC'")

    def close(self):
        self.local.close()


def assert_storage_free(db, names):
    base = db.server.data / "base"
    assert base.is_dir()
    for name in names:
        [(oid,)] = db.local.query(f"SELECT oid FROM pg_class WHERE relname='{name}'")
        assert not list(base.glob(f"{oid}.*")) and not (base / oid).exists(), name


def classes(names):
    return ("SELECT relname,relkind,relispartition,relfilenode=0,reltoastrelid=0,relhassubclass "
            f"FROM pg_class WHERE relname IN ({names}) ORDER BY relname")


def verify_unsupported(db):
    for sql in (
        "CREATE TABLE u(k bigint) PARTITION BY LIST(k)",
        "CREATE TABLE u(k bigint) PARTITION BY HASH(k)",
        "CREATE TABLE u(k int) PARTITION BY RANGE(k)",
        "CREATE TABLE u(k bigint) PARTITION BY RANGE((k+1))",
        "CREATE TABLE u(k bigint,v int) PARTITION BY RANGE(k,v)",
        "CREATE TABLE u PARTITION OF rt DEFAULT",
        "CREATE TABLE u PARTITION OF rt FOR VALUES IN (2)",
        "CREATE TABLE u PARTITION OF rt FOR VALUES FROM (1,2) TO (2,3)",
        "CREATE TABLE u PARTITION OF rt FOR VALUES FROM (0) TO (1) PARTITION BY RANGE(k)",
        "CREATE TABLE u PARTITION OF rt FOR VALUES FROM (2*3) TO (9)",
        "CREATE TABLE u PARTITION OF rt_mid FOR VALUES FROM (4) TO (5)",
    ):
        result = db.local.observe(sql)
        assert result == ("error", "0A000"), (sql, result)
    assert db("SELECT relname FROM pg_class WHERE relname='u'") == []


def verify_unsupported_operations(db):
    for sql in (
        "CREATE PUBLICATION bad_pub FOR TABLE events",
        "CREATE PUBLICATION bad_pub FOR TABLE march",
        "CREATE PUBLICATION bad_pub FOR ALL TABLES",
        "SELECT pg_lisp_replication_bootstrap()",
        "SELECT pg_lisp_table_definition('events')",
        "SELECT pg_lisp_table_definition('march')",

        "DROP INDEX CONCURRENTLY events_pkey",
    ):
        result = db.local.observe(sql)
        assert result == ("error", "0A000"), (sql, result)
    assert db.local.observe("DROP INDEX march_pkey") == ("error", "2BP01")
    assert db.local.query("SELECT pubname FROM pg_publication WHERE pubname='bad_pub'") == []
    db(classes("'events_pkey','march_pkey','bogus'"))


def verify_bounds(db):
    db("CREATE TABLE rt (k bigint, v text) PARTITION BY RANGE(k)")
    db("CREATE TABLE rt_mid PARTITION OF rt FOR VALUES FROM (0) TO (10)")
    db("CREATE TABLE plain(k bigint)")
    db("CREATE TABLE bad PARTITION OF missing FOR VALUES FROM (0) TO (1)", "42P01")
    db("CREATE TABLE bad PARTITION OF plain FOR VALUES FROM (0) TO (1)", "42P17")
    db("CREATE TABLE bad(k bigint, v int UNIQUE) PARTITION BY RANGE(k)", "0A000")
    db("CREATE TABLE bad(k bigint) PARTITION BY RANGE(v)", "42703")
    for low, high, code in (
        (1, 2, "42P17"), (-1, 11, "42P17"), (9, 11, "42P17"), (-2, 1, "42P17"),
        (10, 10, "42P17"), (5, 1, "42P17"), ("null", 0, "42P17"),
        ("'zz'", 1, "22P02"), (12, 2**63, "22003"), ("true", 1, "42804"),
        (11, "timestamp '2000-01-01'", "42804"),
    ):
        db(f"CREATE TABLE bad PARTITION OF rt FOR VALUES FROM ({low}) TO ({high})", code)
    db("CREATE TABLE rt_hi PARTITION OF rt FOR VALUES FROM (11) TO (MAXVALUE)")
    db("CREATE TABLE rt_lo PARTITION OF rt FOR VALUES FROM (MINVALUE) TO (0)")
    db(classes("'rt','rt_lo','rt_mid','rt_hi'"))
    verify_unsupported(db)
    db("INSERT INTO rt_lo VALUES(-9223372036854775808,'min'),(-1,'neg') RETURNING *")
    db("INSERT INTO rt_hi VALUES(9223372036854775807,'max'),(11,'gap') RETURNING *")
    db("INSERT INTO rt_mid VALUES(0,'first'),(9,'last') RETURNING *")
    for key in ("-1", "10", "NULL"):
        db(f"INSERT INTO rt_mid VALUES ({key},'invalid')", "23514")
    db("INSERT INTO rt_mid VALUES(3,'undo'),(10,'fails')", "23514")
    db("UPDATE rt_mid SET k=k+1 RETURNING *", "23514")
    db("INSERT INTO rt_mid SELECT 10, 'from_select'", "23514")
    assert db("SELECT * FROM rt_mid ORDER BY k") == [["0", "first"], ["9", "last"]]
    db("CREATE TABLE ts(k timestamp) PARTITION BY RANGE(k)")
    db("CREATE TABLE ts_mid PARTITION OF ts FOR VALUES FROM ('-infinity') TO ('infinity')")
    db("CREATE TABLE ts_end PARTITION OF ts FOR VALUES FROM ('infinity') TO (MAXVALUE)")
    db("INSERT INTO ts_mid VALUES('-infinity'),('2024-02-29 12:00:00.000001') RETURNING *")
    db("INSERT INTO ts_mid VALUES('infinity')", "23514")
    db("INSERT INTO ts_end VALUES('infinity') RETURNING *")


def verify_literal_bounds(db):
    """Coerce signed numeric and time bounds using the key's assignment rules."""
    db("CREATE TABLE precise(k bigint) PARTITION BY RANGE(k)")
    for value, error in (("NULL::text", "42804"), ("NULL::int", "42P17"),
                         ("32768::smallint::bigint", "22003"), ("'x'::integer", "22P02")):
        db(f"CREATE TABLE bad_bound PARTITION OF precise FOR VALUES FROM ({value}) TO (MAXVALUE)", error)
    db("CREATE TABLE rounded PARTITION OF precise FOR VALUES FROM (-12.5) TO (+12.5)")
    # CREATE checks name conflicts before bounds. ATTACH converts bounds before child lookup.
    db("CREATE TABLE rounded PARTITION OF precise FOR VALUES FROM ('bad') TO (0)", "42P07")
    db("CREATE TABLE rounded PARTITION OF no_such FOR VALUES FROM ('bad') TO (0)", "42P01")
    db("CREATE TABLE IF NOT EXISTS rounded PARTITION OF no_such FOR VALUES FROM ('bad') TO (0)")
    for child in ("rounded", "missing_leaf"):
        db(f"ALTER TABLE precise ATTACH PARTITION {child} FOR VALUES FROM ('bad') TO (0)", "22P02")
    db("CREATE TABLE shifted(k bigint)")
    attach = "ALTER TABLE precise ATTACH PARTITION shifted FOR VALUES FROM ({}) TO ('4294967295'::oid)"
    db(attach.format("'12.49'::numeric"), "42P17")
    db(attach.format("'13'::text::smallint"))
    db("SELECT pg_get_expr(relpartbound,oid) FROM pg_class "
       "WHERE relname IN ('rounded','shifted') ORDER BY relname")
    db("INSERT INTO precise VALUES(-14)", "23514")
    db("INSERT INTO precise VALUES(-13),(12),(13),(4294967294)")
    db("INSERT INTO precise VALUES(4294967295)", "23514")
    db("SELECT k,tableoid::regclass FROM precise ORDER BY k")
    db("DROP TABLE precise")
    db("CREATE TABLE dates(k timestamptz(2)) PARTITION BY RANGE(k)")
    db("CREATE TABLE bad_bound PARTITION OF dates FOR VALUES FROM (NULL::int) TO (MAXVALUE)", "42804")
    db("CREATE TABLE bad_bound PARTITION OF dates FOR VALUES FROM (NULL::date) TO (MAXVALUE)", "42P17")
    db("SET TIME ZONE 'Europe/Warsaw'")
    db("CREATE TABLE epoch PARTITION OF dates FOR VALUES FROM (timestamp '2000-01-01 00:59:59.995') "
       "TO (timestamptz '2000-01-01 02:00:00.005+02')")
    db("SET TIME ZONE 'UTC'")
    db("SELECT pg_get_expr(relpartbound,oid) FROM pg_class WHERE relname='epoch'")
    db("INSERT INTO dates VALUES ('2000-01-01 00:00:00+00') RETURNING k")
    db("INSERT INTO dates VALUES ('2000-01-01 00:00:00.005+00')", "23514")
    db("DROP TABLE dates")


def verify_precision(db):
    for suffix, kind in (("t", "timestamp"), ("z", "timestamptz")):
        db(f"CREATE TABLE rounded_{suffix}(k {kind}(0)) PARTITION BY RANGE(k)")
        db(f"CREATE TABLE seconds_{suffix} PARTITION OF rounded_{suffix} "
           f"FOR VALUES FROM ('2000-01-01 00:00:00.4') TO ({kind} '2000-01-01 00:00:01.4')")
        db(f"INSERT INTO seconds_{suffix} VALUES ('2000-01-01') RETURNING *")
        db(f"INSERT INTO seconds_{suffix} VALUES ('2000-01-01 00:00:01')", "23514")
        db(f"CREATE TABLE empty_{suffix} PARTITION OF rounded_{suffix} "
           "FOR VALUES FROM ('2000-01-01 00:00:01.5') TO ('2000-01-01 00:00:02.49')", "42P17")


def wait_on_relation(observer, pid, future, *, reader_held=False):
    def waiting():
        assert not future.done(), future.result()
        state = observer.query("SELECT wait_event_type,wait_event FROM pg_stat_activity "
                               f"WHERE pid={pid}")
        return state == [["Lock", "relation"]] or (reader_held and state == [["Lock", "transactionid"]])
    wait_for("exclusive relation admission", waiting)


def verify_creation_locking(port):
    """Observe the waiter before changing the descriptor it captured."""
    with ExitStack() as stack:
        holder, waiter, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = waiter.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        create = ("rows", [], [], ["CREATE TABLE"])
        for case, low, result in (("adjacent", 1, create), ("overlap", 0, ("error", "42P17")),
                                  ("rollback", 0, create), ("cancel", 1, ("error", "57014"))):
            name = "race_" + case
            holder.query(f"CREATE TABLE {name}(k bigint) PARTITION BY RANGE(k)")
            holder.query("BEGIN")
            holder.query(f"CREATE TABLE {name}_a PARTITION OF {name} FOR VALUES FROM (0) TO (1)")
            pending = pool.submit(waiter.observe, f"CREATE TABLE {name}_b PARTITION OF {name} "
                                  f"FOR VALUES FROM ({low}) TO ({low + 1})")
            try:
                wait_on_relation(observer, pid, pending)
                if case == "cancel":
                    assert observer.query(f"SELECT pg_cancel_backend({pid})") == [["t"]]
                    assert pending.result(5) == result
            finally:
                holder.query("ROLLBACK" if case == "rollback" else "COMMIT")
            assert pending.result(5) == result, (case, pending.result())
            children = observer.query("SELECT inhrelid::regclass FROM pg_inherits "
                                      f"WHERE inhparent='{name}'::regclass ORDER BY inhrelid")
            expected = [[name + "_a"]] if case != "rollback" else []
            if result == create:
                expected.append([name + "_b"])
            assert children == expected, (case, children, expected)
            if case == "cancel":
                waiter.query(f"CREATE TABLE {name}_b PARTITION OF {name} FOR VALUES FROM (1) TO (2)")


def verify_catalog(db):
    db("CREATE TABLE np(k bigint PRIMARY KEY, CONSTRAINT nc_pkey CHECK (k<>5)) PARTITION BY RANGE(k)")
    db("CREATE TABLE nc PARTITION OF np FOR VALUES FROM (0) TO (20)")
    db("SELECT conname,contype FROM pg_constraint WHERE conrelid='nc'::regclass ORDER BY conname")
    meta = classes("'events','events_pkey','march','march_pkey'")
    inheritance = ("SELECT inhrelid::regclass,inhparent::regclass,inhseqno,inhdetachpending "
                   "FROM pg_inherits WHERE inhparent IN ('events'::regclass,'events_pkey'::regclass) "
                   "ORDER BY inhrelid")
    db("BEGIN")
    db("CREATE TABLE events (id bigint CHECK (id>0), ts timestamptz NOT NULL, "
       "v text DEFAULT 'ready', PRIMARY KEY(id,ts)) PARTITION BY RANGE(ts)")
    db(meta)
    db("SAVEPOINT s")
    leaf = ("CREATE TABLE march PARTITION OF events FOR VALUES FROM ('2026-03-01 02:00:00+02') "
            "TO ('2026-04-01 00:00:00+00')")
    row = "INSERT INTO march(id,ts) VALUES(1,'2026-03-01 00:00+00') RETURNING *"
    base = db.server.data / "base"
    before = set(base.iterdir())
    db(leaf)
    db(row)
    db("ROLLBACK TO s")
    assert set(base.iterdir()) == before, set(base.iterdir()) ^ before
    db("SELECT * FROM march", "42P01")
    db("ROLLBACK TO s")
    db(leaf)
    db(row)
    db("COMMIT")
    db(row, "23505")
    db("INSERT INTO march(id,ts) VALUES(1,'2026-03-01 00:00+00') ON CONFLICT(id,ts) "
       "DO UPDATE SET ts='2026-04-01 00:00+00' RETURNING *", "0A000")
    db("INSERT INTO march VALUES(0,'2026-03-01 00:00+00')", "23514")
    db("INSERT INTO march VALUES(1,'2026-03-01 00:59+01')", "23514")
    db("INSERT INTO march VALUES(1,'2026-04-01 00:00+00')", "23514")
    db("INSERT INTO march VALUES(1,NULL)", "23502")
    db("BEGIN")
    db("CREATE TABLE april PARTITION OF events FOR VALUES FROM ('2026-04-01') TO ('2026-05-01')")
    db("INSERT INTO april VALUES(2,'2026-04-30')")
    db("ROLLBACK")
    for cold in (False, True):
        if cold:
            db("CHECKPOINT")
            db.restart()
        db(meta)
        db(inheritance)
        db("SELECT pg_relation_size('events'), pg_relation_size('events_pkey')")
        assert_storage_free(db, ["rt", "ts", "events", "events_pkey"])
        assert db("SELECT * FROM march") == [["1", "2026-03-01 00:00:00+00", "ready"]]
        db("SELECT * FROM april", "42P01")
        db("INSERT INTO march VALUES(9,'2026-04-01 00:00+00')", "23514")
        db("CREATE TABLE clash PARTITION OF rt FOR VALUES FROM (-1) TO (1)", "42P17")


def verify_scan_result(db, parent, leaves, where, order="k"):
    """Build the oracle from direct leaf access, without consulting pg_inherits."""
    sql = f"SELECT * FROM {parent} WHERE {where} ORDER BY {order}"
    direct = " UNION ALL ".join(f"SELECT * FROM {name} WHERE {where}" for name in leaves)
    rows = db(sql)
    expected = db(direct + f" ORDER BY {order}")
    assert rows == expected, (sql, rows, expected)


def verify_parent_scans(db):
    from parking_wire import explain_text

    db("CREATE TABLE bare(k bigint, v text) PARTITION BY RANGE(k)")
    assert db("SELECT * FROM bare") == []
    assert db("SELECT count(*) FROM bare") == [["0"]]
    leaves = ("rt_lo", "rt_mid", "rt_hi")
    for clause, mask in (
        ("true", 7), ("k IS NULL", 0), ("k IS NOT NULL", 7), ("k = NULL", 0),
        ("k = 10", 0), ("k=11", 4), ("k = -1", 1), ("0=k", 2),
        ("k=-9223372036854775808", 1), ("k=9223372036854775807", 4),
        ("k < 0", 1), ("k <= 0", 3), ("0 <= k", 6), ("10 > k", 3),
        ("k >= 0 AND k < 10", 2), ("k > 11 AND k < 0", 0),
        ("k BETWEEN -1 AND 10", 3), ("k = -1 OR k = 11", 5),
        ("k=1 OR v='max'", 7), ("k=1 OR k+0=-1", 7),
        ("k>=0 AND (k=0 OR v='gap')", 6), ("k=10 OR k=0", 2),
        ("k::numeric > -3.1", 7), ("k BETWEEN 0 AND 9 AND v='last'", 2),
    ):
        verify_scan_result(db, "rt", leaves, clause)
        sql = "EXPLAIN (COSTS OFF) SELECT * FROM rt WHERE " + clause
        plan = explain_text(db.local, sql)
        selected = sum(1 << i for i, leaf in enumerate(leaves) if leaf in plan)
        assert selected == mask, (sql, plan, selected, mask)
        assert f"Subplans Removed: {len(leaves) - mask.bit_count()}" in plan, (sql, plan)
    for clause in ("k = 'infinity'", "k >= 'infinity'", "k < 'infinity'",
                   "k = '-infinity'", "k > '2024-02-29 12:00'"):
        verify_scan_result(db, "ts", ("ts_mid", "ts_end"), clause)
    verify_scan_result(db, "events", ("march",), "ts='2026-03-01 02:00:00+02'", "ts")
    db("SELECT v, count(*) FROM rt GROUP BY v ORDER BY v")
    db("SELECT DISTINCT v FROM rt WHERE k>=0 ORDER BY v LIMIT 2")
    db("SELECT * FROM (SELECT * FROM rt WHERE k BETWEEN -1 AND 11) s ORDER BY k")
    db("WITH s AS (SELECT * FROM rt WHERE k < 10) SELECT v FROM s ORDER BY v")
    db("SELECT v FROM rt WHERE k=0 UNION ALL SELECT v FROM rt WHERE k<0 ORDER BY v")
    db("SELECT a.k,b.v FROM rt a JOIN rt b ON a.k=b.k WHERE a.k<10 ORDER BY a.k")
    db("SELECT a.k FROM rt a LEFT JOIN rt b ON a.k=b.k WHERE b.k IS NULL ORDER BY a.k")
    db("SELECT k FROM rt WHERE k IN (SELECT k FROM rt WHERE k<0) ORDER BY k")
    db("SELECT count(*),min(k),max(k) FROM rt")
    db("CREATE VIEW recent AS SELECT * FROM rt WHERE k>=0")
    db("SELECT v FROM recent ORDER BY k")
    db("DROP VIEW recent")
    assert db("TABLE ONLY (rt)") == []
    assert db("SELECT count(*) FROM ONLY rt") == [["0"]]
    db("SELECT a.k,b.v FROM rt a LEFT JOIN ONLY rt b ON a.k=b.k ORDER BY a.k")
    db("SELECT count(*) FROM ONLY rt a CROSS JOIN rt b")
    db("SELECT count(*) FROM rt a, ONLY rt b")
    db("CREATE VIEW no_arms AS SELECT k FROM ONLY rt")
    assert db("SELECT * FROM no_arms") == []
    db("DROP VIEW no_arms")
    only = explain_text(db.local, "EXPLAIN (COSTS OFF) SELECT * FROM ONLY rt")
    assert "Subplans Removed" not in only and not any(leaf in only for leaf in leaves), only
    assert db("SHOW enable_partition_pruning") == [["on"]]
    db("BEGIN")
    db("SET LOCAL enable_partition_pruning = off")
    db("SAVEPOINT pruning")
    assert db("SELECT set_config('enable_partition_pruning','on',true)") == [["on"]]
    db("ROLLBACK TO pruning")
    assert db("SHOW enable_partition_pruning") == [["off"]]
    full = explain_text(db.local, "EXPLAIN (COSTS OFF) SELECT * FROM rt WHERE k=0")
    assert "Subplans Removed: 0" in full and all(leaf in full for leaf in leaves), full
    verify_scan_result(db, "rt", leaves, "k=0")
    db("COMMIT")
    assert db("SHOW enable_partition_pruning") == [["on"]]
    db("BEGIN")
    db("SET enable_partition_pruning=off")
    db("ROLLBACK")
    assert db("SHOW enable_partition_pruning") == [["on"]]
    db("SET enable_partition_pruning = nonsense", "22023")
    db("SELECT name,setting,context,vartype FROM pg_settings "
       "WHERE name='enable_partition_pruning'")


def verify_scan_filters(db):
    """Cover heap predicates, null bitmaps and layouts with a variable prefix."""
    db("CREATE TABLE mixed(k bigint,i int,s smallint,d date,t time,u timestamp,z timestamptz,"
       "v varchar(127)) PARTITION BY RANGE(k)")
    for i, lo in enumerate((-1, 0)):
        db(f"CREATE TABLE mixed_{i} PARTITION OF mixed FOR VALUES FROM ({lo}) TO ({lo+1})")
        db(f"INSERT INTO mixed_{i} VALUES ({lo},NULL,NULL,NULL,NULL,NULL,NULL,NULL),"
           f"({lo},-2,1,'2024-02-29','08:00','infinity','-infinity','x'),"
           f"({lo},0,3,'2025-03-01','09:00','2025-01-01','2025-01-01','{'x'*127}')")
    for clause, count in (
        ("i>=-3 AND i<0", 2), ("s>1 AND 3>=s", 2), ("k>=-1 AND i<1", 4),
        ("d>='2024-02-29' AND d<'2024-03-01'", 2), ("t>='07:00' AND t<'09:00'", 2),
        ("u>='2024-01-01' AND u<'infinity'", 2), ("z>'-infinity' AND z<='infinity'", 2),
        ("k>=-1 AND s=3 AND i=0", 2), ("k<0 AND i IS NULL", 1),
        ("k>=-1 AND i/2=0", 2), ("u=z AND k>=0", 1),
        ("s IS NULL OR k>=0", 4), ("k=0 AND k=0", 3),
    ):
        assert db("SELECT count(*) FROM mixed WHERE " + clause) == [[str(count)]]
        db("SELECT count(*),sum(i),min(k),max(k) FROM mixed WHERE " + clause)
        db("SELECT k,i,s,d,t,u,z,v FROM mixed WHERE " + clause + " ORDER BY k,i")
    db("CREATE TABLE late(v text,k bigint) PARTITION BY RANGE(k)")
    db("CREATE TABLE late_a PARTITION OF late FOR VALUES FROM (0) TO (100)")
    db("INSERT INTO late_a VALUES ('x',1),(NULL,2),('" + "y"*9000 + "',3)")
    db("SELECT count(*),min(k),max(k) FROM late WHERE k>=2 AND k<4")
    db("SELECT count(*) FROM late WHERE k>=2 AND k<4")
    db("SELECT length(v),k FROM late WHERE k>=2 AND k<4 ORDER BY k")


def verify_explain_binds(db):
    from binary_values import bind, cycle, frame, parse

    name = b"p17_explain"
    query = "EXPLAIN (COSTS OFF) SELECT v FROM rt WHERE k = $1"
    for peer in (db.local, db.reference):
        assert cycle(peer, [parse(query, (20,), name)]) == []
    for value, expected in ((b"-1", {"rt_lo"}), (b"10", set()), (b"0", {"rt_mid"}),
                            (None, set()), (b"11", {"rt_hi"})):
        for peer in (db.local, db.reference):
            packets = [bind([value], statement=name), frame(b"E", bytes(5))]
            result = cycle(peer, packets, portal_control=True)
            assert result[-1] == (b"C", b"EXPLAIN\0"), result
            plan = "\n".join(peer.data_row(body)[0] for kind, body in result if kind == b"D")
            actual = {leaf for leaf in ("rt_lo", "rt_mid", "rt_hi") if leaf in plan}
            assert actual == expected, (value, actual, expected, plan)
            if peer is db.local:
                assert f"Subplans Removed: {3-len(expected)}" in plan, plan


def verify_binds(db):
    """Reuse one Parse across values, including an empty plan followed by DDL."""
    from binary_values import bind, cycle, frame, parse

    peers = (db.reference, db.local)
    name = b"p17"
    sql = "SELECT k,v FROM rt WHERE k >= $1 AND k < $2 ORDER BY k"
    for peer in peers:
        assert cycle(peer, [parse(sql, (20, 20), name)]) == []

    def fetch(lo, hi):
        values = [str(x).encode() if x is not None else None for x in (lo, hi)]
        request = [bind(values, statement=name), frame(b"E", b"\0" * 5)]
        expected, actual = [cycle(peer, request, portal_control=True) for peer in peers]
        assert expected == actual, (values, expected, actual)
        rows = [db.local.data_row(row) for kind, row in actual if kind == b"D"]
        assert actual[-1] == (b"C", f"SELECT {len(rows)}\0".encode()), actual
        return rows

    for lo, hi in ((0, 10), (11, 12), (-2, 1), (None, 100), (10, 11)):
        assert fetch(lo, hi) == db(f"SELECT * FROM rt WHERE k>={lo if lo is not None else 'NULL'} "
                                   f"AND k<{hi} ORDER BY k")
    db("CREATE TABLE rt_gap PARTITION OF rt FOR VALUES FROM (10) TO (11)")
    db("INSERT INTO rt_gap VALUES(10,'new')")
    assert fetch(10, 11) == [["10", "new"]]


def copy_into(conn, name, data, *chunks, fail=False):
    conn.send(b"Q", f"COPY {name} FROM STDIN".encode() + b"\0")
    kind, payload = conn.receive()
    assert kind == b"G", (kind, payload)
    for chunk in (data, *chunks):
        conn.send(b"d", chunk)
    if fail:
        conn.send(b"f", b"client stopped\0")
    else:
        conn.send(b"c", b"")
    result = None
    while True:
        kind, body = conn.receive()
        if kind == b"C":
            result = body
        elif kind == b"E":
            result = conn.error_fields(body)["C"]
        elif kind == b"Z":
            assert body == b"I"
            return result


def copy_out(conn, sql):
    conn.send(b"Q", sql.encode() + b"\0")
    frames = []
    while True:
        kind, data = conn.receive()
        frames.append((kind, data))
        if kind == b"Z":
            return frames


def verify_scan_admission(port):
    """The first committed leaf must be visible after reader admission."""
    from binary_values import bind, cycle, frame, parse

    with ExitStack() as stack:
        holder, waiter, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = waiter.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        for mode in ("select", "rollback", "explain", "parse", "bind", "direct", "query", "declare", "analyze", "cancel"):
            name = "first_" + mode
            holder.query(f"CREATE TABLE {name}(k bigint) PARTITION BY RANGE(k)")
            query = f"SELECT * FROM {name} WHERE k=1"
            parse_packet = parse(query, name=name.encode())
            if mode == "bind":
                assert cycle(waiter, [parse_packet]) == []
            holder.query("BEGIN")
            holder.query(f"CREATE TABLE {name}_a PARTITION OF {name} FOR VALUES FROM(0) TO(3)")
            holder.query(f"INSERT INTO {name}_a VALUES(1)")
            if mode == "declare":
                waiter.query("BEGIN")
                pending = pool.submit(waiter.observe, "DECLARE rc CURSOR FOR " + query)
            elif mode in ("direct", "query"):
                source = name if mode == "direct" else f"({query})"
                pending = pool.submit(copy_out, waiter, f"COPY {source} TO STDOUT")
            elif mode == "parse":
                pending = pool.submit(cycle, waiter, [parse_packet])
            elif mode == "bind":
                pending = pool.submit(cycle, waiter, [bind(statement=name.encode()), frame(b"E", b"\0" * 5)])
            else:
                prefix = {"explain": "EXPLAIN (COSTS OFF) ",
                          "analyze": "EXPLAIN (ANALYZE, COSTS OFF) "}.get(mode, "")
                pending = pool.submit(waiter.observe, prefix + query)
            try:
                wait_on_relation(observer, pid, pending)
                if mode == "cancel":
                    assert observer.query(f"SELECT pg_cancel_backend({pid})") == [["t"]]
                    assert pending.result(5) == ("error", "57014")
            finally:
                holder.query("ROLLBACK" if mode == "rollback" else "COMMIT")
            outcome = pending.result(5)
            if mode in ("direct", "query"):
                # COPY sees the new hierarchy through its original utility snapshot.
                assert outcome == [(b"H", b"\0\0\1\0\0"), (b"c", b""),
                                   (b"C", b"COPY 0\0"), (b"Z", b"I")], outcome
                assert copy_out(waiter, f"COPY {source} TO STDOUT") == [
                    (b"H", b"\0\0\1\0\0"), (b"d", b"1\n"), (b"c", b""),
                    (b"C", b"COPY 1\0"), (b"Z", b"I")]
            elif mode == "declare":
                assert outcome == ("rows", [], [], ["DECLARE CURSOR"]), outcome
                holder.query(f"INSERT INTO {name}_a VALUES(1)")
                assert waiter.query("FETCH ALL FROM rc") == [["1"]]
                waiter.query("COMMIT")
                assert waiter.query(query) == [["1"], ["1"]]
                continue
            elif mode == "analyze":
                assert outcome[0] == "rows" and any(name + "_a" in line and "rows=1.00 " in line
                                                    for [line] in outcome[2]), outcome
            elif mode == "parse":
                assert outcome == [], outcome
            elif mode == "bind":
                assert [waiter.data_row(row) for kind, row in outcome if kind == b"D"] == [["1"]], outcome
            elif mode == "explain":
                assert outcome[0] == "rows" and name + "_a" in str(outcome[2]), outcome
            elif mode != "cancel":
                assert outcome[0] == "rows" and outcome[2] == ([] if mode == "rollback" else [["1"]]), outcome
            assert waiter.query(query) == ([] if mode == "rollback" else [["1"]])


def verify_routine_admission(port):
    """Retry the affected SELECT, preserving volatility and earlier routine effects."""
    with ExitStack() as stack:
        holder, waiter, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = waiter.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        holder.query("CREATE TABLE side_effect(k bigint)")
        for mode, language, expected in (("saved", "plpgsql stable", "0"),
                                         ("fresh", "plpgsql volatile", "1"),
                                         ("scalar", "sql stable", "1"),
                                         ("nested", "sql stable", "1"),
                                         ("cte", "sql stable", "1"),
                                         ("derived", "sql stable", "1"),
                                         ("sql", "sql volatile", "1"),
                                         ("many", "sql volatile", "1"),
                                         ("plan", "plpgsql volatile", "1.00")):
            name = "nested_" + mode
            holder.query(f"CREATE TABLE {name}(k bigint) PARTITION BY RANGE(k)")
            body = f"SELECT count(*) FROM {name}"
            result_type, source = "bigint", f"fn_{mode}()"
            if mode == "nested":
                body = f"SELECT ({body})"
            elif mode == "cte":
                body = f"WITH s AS (SELECT * FROM {name}) SELECT count(*) FROM s"
            elif mode == "derived":
                body = f"SELECT count(*) FROM (SELECT * FROM {name}) AS s"
            elif mode == "many":
                body = f"INSERT INTO side_effect VALUES(9); {body}"
                result_type, source = "setof bigint", "* FROM " + source
            elif mode == "plan":
                result_type, source = "setof text", "* FROM " + source
                body = f"BEGIN RETURN QUERY EXPLAIN (ANALYZE, COSTS OFF) SELECT k FROM {name}; END"
            elif language.startswith("plpgsql"):
                body = f"DECLARE v bigint; BEGIN SELECT count(*) INTO v FROM {name}; RETURN v; END"
            holder.query(f"CREATE FUNCTION fn_{mode}() RETURNS {result_type} LANGUAGE {language} AS '{body}'")
            holder.query("BEGIN")
            holder.query(f"CREATE TABLE {name}_a PARTITION OF {name} FOR VALUES FROM(0) TO(3)")
            holder.query(f"INSERT INTO {name}_a VALUES(1)")
            try:
                if mode == "scalar":
                    # The analyzer may see the call, but folding removes it
                    # before inlining could acquire the parent read lock.
                    for expr in ("CASE WHEN false THEN fn_scalar() ELSE 0 END",
                                 "CASE WHEN 1=1 THEN 0 ELSE fn_scalar() END",
                                 "CASE WHEN null THEN (SELECT fn_scalar()) ELSE 0 END",
                                 "COALESCE(0, fn_scalar())",
                                 "CASE WHEN false AND fn_scalar()=1 THEN 1 ELSE 0 END"):
                        skipped = pool.submit(waiter.query, "SELECT " + expr)
                        assert skipped.result(3) == [["0"]], expr
                pending = pool.submit(waiter.observe, "SELECT " + source)
                wait_on_relation(observer, pid, pending)
            finally:
                holder.query("COMMIT")
            outcome = pending.result(5)
            if mode == "plan":
                assert outcome[0] == "rows" and any(
                    name + "_a" in line and f"rows={expected} " in line for (line,) in outcome[2]), outcome
            else:
                assert outcome[0] == "rows" and outcome[2] == [[expected]], (mode, outcome)
        assert observer.query("SELECT k FROM side_effect") == [["9"]]


def verify_scan_lifetime(port):
    """Hold a reader at each retained stage and prove it blocks creation."""
    from binary_values import bind, cycle, frame, parse
    import struct

    with ExitStack() as stack:
        reader, writer, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = writer.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        for mode in ("empty", "bind", "suspended"):
            name = "portal_" + mode
            reader.query(f"CREATE TABLE {name}(k bigint) PARTITION BY RANGE(k)")
            if mode != "empty":
                reader.query(f"CREATE TABLE {name}_a PARTITION OF {name} FOR VALUES FROM(0) TO(3)")
                reader.query(f"INSERT INTO {name}_a VALUES(1),(2)")
            sql = f"SELECT k FROM {name} WHERE k >= $1 ORDER BY k"
            assert cycle(reader, [parse(sql, (20,), name.encode())]) == []
            reader.query("BEGIN")
            execute = frame(b"E", b"active\0" + struct.pack("!I", 1))
            packets = [bind([b"0"], statement=name.encode(), portal=b"active")]
            if mode == "suspended":
                packets.append(execute)
            data = cycle(reader, packets, portal_control=True)
            if mode == "suspended":
                assert data[-1] == (b"s", b"") and reader.data_row(data[0][1]) == ["1"], data
            else:
                assert data == [], data
            pending = pool.submit(writer.observe,
                                  f"CREATE TABLE {name}_b PARTITION OF {name} FOR VALUES FROM(3) TO(6)")
            try:
                wait_on_relation(observer, pid, pending, reader_held=True)
                rest = cycle(reader, [frame(b"E", b"active\0" + bytes(4))], portal_control=True)
                rows = [reader.data_row(body) for kind, body in rest if kind == b"D"]
                assert rows == {"empty": [], "bind": [["1"], ["2"]], "suspended": [["2"]]}[mode], rest
                assert not pending.done()
            finally:
                reader.query("COMMIT")
            assert pending.result(5) == ("rows", [], [], ["CREATE TABLE"]), pending.result()
            writer.query(f"INSERT INTO {name}_b VALUES(4)")
            again = cycle(reader, [bind([b"3"], statement=name.encode()), frame(b"E", bytes(5))])
            assert [reader.data_row(body) for kind, body in again if kind == b"D"] == [["4"]], again

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    with c_server(args.postgres_bin.resolve()) as port, closing(Connection(port)) as reference:
        with owned_server() as server, closing(Pair(server, reference)) as db:
            db.local.query("CREATE PUBLICATION broad FOR ALL TABLES")
            assert db.local.observe("CREATE TABLE nop(k bigint) PARTITION BY RANGE(k)") == ("error", "0A000")
            db.local.query("DROP PUBLICATION broad")
            verify_bounds(db)
            verify_precision(db)
            verify_literal_bounds(db)
            verify_catalog(db)
            verify_unsupported_operations(db)
            verify_parent_scans(db)
            verify_scan_filters(db)
            verify_explain_binds(db)
            verify_binds(db)
            for target in (port, server.port):
                verify_creation_locking(target)
                verify_scan_admission(target)
                verify_scan_lifetime(target)
                verify_routine_admission(target)
            print("PASS four CREATE, ten reader admission, nine routine and three portal races on each engine")
            print(f"PASS {db.count} paired partition statements including restart")


if __name__ == "__main__":
    main()
