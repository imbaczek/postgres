"""Differential RANGE routing, full-row identity, and concurrent row movement."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
from pathlib import Path
import random
import string

from partitioning import Connection, Pair, c_server, copy_into, owned_server, wait_for, wait_on_relation


def verify_writes(db):
    db("CREATE TABLE p(k bigint DEFAULT 11 PRIMARY KEY, v text DEFAULT 'x') PARTITION BY RANGE(k)")
    db("INSERT INTO p DEFAULT VALUES", "23514")
    db("CREATE TABLE lo PARTITION OF p FOR VALUES FROM(0) TO(10)")
    db("CREATE TABLE hi PARTITION OF p FOR VALUES FROM(10) TO(20)")
    db("INSERT INTO p VALUES(NULL,'na')", "23514")
    db("INSERT INTO p DEFAULT VALUES RETURNING *")
    db("INSERT INTO p(k) VALUES(0),(1),(10),(15) RETURNING k,v,tableoid::regclass")
    for name in ("p", "lo"):
        db(f"INSERT INTO {name} VALUES(0,'n') ON CONFLICT(k) DO UPDATE SET k=13 RETURNING *", "0A000")
    db("INSERT INTO p AS t VALUES(0,'n'),(10,'p') ON CONFLICT(k) DO UPDATE "
       "SET v=t.v||excluded.v RETURNING old.k, new.k, v, tableoid::regclass")
    db("INSERT INTO p(k,v) VALUES(3,'a'),(13,'b'),(5,'c') RETURNING *")
    db("INSERT INTO p VALUES (3,'a') ON CONFLICT ON CONSTRAINT p_pkey "
       "DO UPDATE SET v=excluded.v||p.v RETURNING old.v,new.v")
    db("UPDATE ONLY p SET v='b' RETURNING *")
    db("DELETE FROM ONLY (p) RETURNING *")
    # Both sources begin at the same physical TID in separate heaps.
    db("UPDATE p SET k=19-k WHERE k IN (0,10) RETURNING old.k,new.k,old.tableoid::regclass,"
       "new.tableoid::regclass,tableoid::regclass,v")
    db("UPDATE p SET k=k+10 WHERE k<10 RETURNING old.k,new.k", "23505")
    db("UPDATE p SET k=22 WHERE k=1", "23514")
    db("UPDATE lo SET k=18 WHERE k=1", "23514")
    db("UPDATE p SET k=k-10 WHERE k=11 RETURNING old.v,new.v", "23505")
    prior = db("SELECT * FROM p ORDER BY k")
    db("BEGIN")
    db("SAVEPOINT a")
    db("UPDATE p SET k=16,v='different' WHERE k=1 RETURNING old.k,new.k,old.v,new.v")
    db("SELECT * FROM lo ORDER BY k")
    db("SELECT * FROM hi ORDER BY k")
    db("ROLLBACK TO a")
    assert db("SELECT * FROM p ORDER BY k") == prior
    db("UPDATE p SET k=15 WHERE k=1", "23505")
    db("ROLLBACK TO a")
    assert db("SELECT * FROM p ORDER BY k") == prior
    db("UPDATE p SET k=16 WHERE k=1 RETURNING old.k,new.k")
    db("DELETE FROM p WHERE k IN (13,16,19) RETURNING k")
    db("COMMIT")
    db("UPDATE p SET k=17 WHERE k=3 RETURNING *")
    db("SELECT * FROM p ORDER BY k")
    db("UPDATE p SET v='x'||v RETURNING old.k,new.k,old.v,new.v")
    db("DELETE FROM p RETURNING old.k,new.k")
    db("SELECT count(*) FROM p")
    db("CREATE TABLE empty(k bigint) PARTITION BY RANGE(k)")
    db("DELETE FROM empty RETURNING *")
    db("UPDATE empty SET k=1 RETURNING *")
    db("INSERT INTO p(k,v) SELECT i,'s' FROM generate_series(0,19) s(i) ON CONFLICT(k) DO NOTHING RETURNING *")
    db("INSERT INTO p(k,v) SELECT i,'t' FROM generate_series(5,20) s(i) ON CONFLICT DO NOTHING", "23514")
    db("CREATE TABLE dest(k bigint) PARTITION BY RANGE(k)")
    db("CREATE TABLE dest_a PARTITION OF dest FOR VALUES FROM(0) TO(25)")
    db("CREATE TABLE dest_b PARTITION OF dest FOR VALUES FROM(25) TO(50)")
    db("INSERT INTO dest SELECT k FROM p ORDER BY k")
    db("INSERT INTO dest SELECT k+20 FROM dest")
    assert db("SELECT count(*),sum(k) FROM dest") == [["40", "780"]]
    db("CREATE TABLE bytime(k timestamp(0),v int DEFAULT 2) PARTITION BY RANGE(k)")
    db("CREATE TABLE bytime_a PARTITION OF bytime FOR VALUES FROM('2025-01-01') TO ('2025-01-02')")
    db("INSERT INTO bytime(k) VALUES('2024-12-31 23:59:59.7') RETURNING *")
    db("INSERT INTO bytime(k) VALUES('2025-01-01 23:59:59.5') RETURNING *", "23514")
    db("CREATE TABLE bytz(k timestamptz) PARTITION BY RANGE(k)")
    db("CREATE TABLE bytz_a PARTITION OF bytz FOR VALUES FROM('2026-01-01 00:00+00') TO ('2026-01-02 00:00+00')")
    db("INSERT INTO bytz VALUES('2025-12-31 21:00-03') RETURNING *")
    db("UPDATE bytz SET k='2026-01-02 01:00+01'", "23514")
    db("INSERT INTO bytz VALUES(NULL)", "23514")


def verify_identity(db):
    db("CREATE TABLE ot(k bigint PRIMARY KEY,v text) PARTITION BY RANGE(k)")
    db("CREATE TABLE ot_a PARTITION OF ot FOR VALUES FROM(0) TO(10)")
    db("CREATE TABLE ot_b PARTITION OF ot FOR VALUES FROM(10) TO(20)")
    db("INSERT INTO ot VALUES(1,'hello'),(12,'world') "
       "RETURNING k,tableoid::regclass,old.tableoid::regclass,new.tableoid::regclass")
    db("SELECT k,x.tableoid::regclass FROM ot x ORDER BY k")
    db("SELECT x.k,(SELECT x.tableoid::regclass) FROM ot x ORDER BY k")
    db("SELECT x.k, x.tableoid::regclass,y.tableoid::regclass "
       "FROM ot x LEFT JOIN ot y ON x.k+11=y.k ORDER BY x.k")
    db("SELECT tableoid::regclass FROM (SELECT * FROM ot) s", "42703")
    db("SELECT tableoid::regclass,count(*) FROM ot GROUP BY tableoid ORDER BY 1")
    for name in ("ot.tableoid", "tableoid", "excluded.tableoid"):
        db(f"INSERT INTO ot VALUES(1,'hi') ON CONFLICT(k) DO UPDATE SET v={name}::regclass::text "
           "RETURNING old.tableoid::regclass,new.tableoid::regclass,v",
           "42703" if name.startswith("excluded") else None)
    db("UPDATE ot SET k=k+10 WHERE tableoid='ot_a'::regclass "
       "RETURNING old.tableoid::regclass,new.tableoid::regclass,tableoid::regclass")
    db("UPDATE ot AS x SET k=x.k-10 FROM ot AS s WHERE x.k=11 AND s.k=12 "
       "RETURNING x.tableoid::regclass, s.tableoid::regclass,old.tableoid::regclass,new.tableoid::regclass")
    db("UPDATE ot AS x SET v='test' FROM ot AS s WHERE x.k=1 AND s.k=12 RETURNING tableoid::regclass", "42702")
    db("DELETE FROM ot WHERE k=1 RETURNING old.tableoid::regclass,new.tableoid::regclass,tableoid::regclass")
    db("SELECT tableoid::regclass FROM ot_b")
    db("CREATE TABLE badcol(tableoid text)", "42701")
    db("CREATE TABLE coltest(k int)")
    db("ALTER TABLE coltest ADD COLUMN tableoid text", "42701")
    db("ALTER TABLE coltest RENAME COLUMN k TO tableoid", "42701")
    db("INSERT INTO coltest VALUES (7)")
    db("MERGE INTO coltest t USING (VALUES (7),(7)) s(v) ON t.k=s.v "
       "WHEN MATCHED THEN UPDATE SET k=8", "21000")
    db("SELECT tableoid FROM (VALUES(1)) x", "42703")
    db("SELECT tableoid FROM generate_series(1,3) s", "42703")
    db("CREATE VIEW ot_view AS SELECT * FROM ot")
    db("SELECT tableoid FROM ot_view", "42703")


def verify_toast(db):
    rng = random.Random(349)
    left, right = ("".join(rng.choices(string.ascii_letters, k=13000)) for _ in range(2))
    db("CREATE TABLE payloads(k bigint PRIMARY KEY, data text) PARTITION BY RANGE(k)")
    db("CREATE TABLE t0 PARTITION OF payloads FOR VALUES FROM(0) TO(10)")
    db("CREATE TABLE t1 PARTITION OF payloads FOR VALUES FROM(10) TO(20)")
    db(f"INSERT INTO payloads VALUES(0,'{left}'),(10,'{right}')")
    db("BEGIN")
    db("UPDATE payloads SET k=11 WHERE k=0 RETURNING old.data,new.data")
    db("ROLLBACK")
    assert db("SELECT data FROM t0") == [[left]]
    db("UPDATE payloads SET k=11 WHERE k=0 RETURNING old.data,new.data")
    db("UPDATE payloads SET k=12 WHERE k=11 RETURNING old.data,new.data")
    db("INSERT INTO payloads VALUES(12,'!') ON CONFLICT(k) DO UPDATE "
       "SET data=payloads.data||excluded.data RETURNING old.data,new.data")
    db("UPDATE payloads SET k=1 WHERE k=12")
    db("VACUUM t0")
    db("VACUUM t1")
    assert db("SELECT data FROM payloads ORDER BY k") == [[left + "!"], [right]]
    db("DELETE FROM payloads WHERE k=1 RETURNING old.data")
    assert db("SELECT data FROM payloads") == [[right]]


def wait_on_tuple(observer, pid, future):
    def blocked():
        assert not future.done(), future.result()
        return observer.query("SELECT wait_event_type, wait_event FROM pg_stat_activity "
                              f"WHERE pid={pid}") == [["Lock", "transactionid"]]
    wait_for("transaction ID wait on changing tuple", blocked)


def change_races(port):
    """Adapt partition-key-update-{1,2}.spec with an unrelated row at the same TID."""
    results = {}
    with ExitStack() as stack:
        holder, waiter, rival, observer = [stack.enter_context(closing(Connection(port)))
                                          for _ in range(4)]
        pid, pid2 = [conn.query("SELECT pg_backend_pid()")[0][0] for conn in (waiter, rival)]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=2))
        for mode in ("update", "delete", "direct", "chain", "abort", "abort_chain",
                     "miss", "reroute", "stay", "deleted", "cancel", "insert", "abort_insert",
                     "gap_delete", "gap_move", "gap_miss", "abort_gap", "gap_reroute", "null_delete"):
            name = "move_" + mode
            holder.query(f"CREATE TABLE {name}(k bigint PRIMARY KEY, v int NOT NULL) PARTITION BY RANGE(k)")
            for suffix, low in (("l", 0), ("h", 10)):
                holder.query(f"CREATE TABLE {name}_{suffix} PARTITION OF {name} "
                             f"FOR VALUES FROM({low}) TO({low + 10})")
            holder.query(f"INSERT INTO {name} VALUES(1,1),(19,5)")
            holder.query("BEGIN")
            if "chain" in mode:
                holder.query(f"UPDATE {name} SET v=2 WHERE k=1")
            if mode in ("deleted", "gap_delete", "null_delete"):
                holder.query(f"DELETE FROM {name} WHERE k=1")
            elif mode in ("reroute", "miss", "stay", "gap_miss", "gap_reroute"):
                holder.query(f"UPDATE {name} SET v={1 if mode == 'stay' else 11} WHERE k=1")
            else:
                holder.query(f"UPDATE {name} SET k=11 WHERE k=1")
            sql = f"UPDATE {name} SET v=v+100 WHERE k=1"
            second = None
            if mode == "delete":
                sql = f"DELETE FROM {name} WHERE k=1"
            elif mode == "direct":
                sql = f"UPDATE {name}_l SET v=0 WHERE k=1"
            elif mode == "miss":
                sql = f"UPDATE {name} SET k=11 WHERE k=1 AND v=1"
            elif mode in ("reroute", "stay", "deleted"):
                sql = f"UPDATE {name} SET k=v WHERE k=1"
            elif mode == "gap_reroute":
                sql = f"UPDATE {name} SET k=25-v WHERE k=1"
            elif mode.startswith("gap_") or mode == "abort_gap":
                sql = f"UPDATE {name} SET k=25 WHERE k=1"
                if mode == "gap_miss":
                    sql += " AND v=1"
            elif mode == "null_delete":
                sql = f"UPDATE {name} SET k=11,v=NULL WHERE k=1"
            elif "insert" in mode:
                sql = f"INSERT INTO {name} VALUES(1,20) ON CONFLICT DO NOTHING"
                second = f"INSERT INTO {name} VALUES(11,30) ON CONFLICT DO NOTHING"
            pending = pool.submit(waiter.observe, sql + " RETURNING *")
            try:
                wait_on_tuple(observer, pid, pending)
                if second:
                    concurrent = pool.submit(rival.observe, second + " RETURNING *")
                    wait_on_tuple(observer, pid2, concurrent)
                if mode == "cancel":
                    assert observer.query(f"SELECT pg_cancel_backend({pid})") == [["t"]]
                    assert pending.result(5) == ("error", "57014")
            finally:
                holder.query("ROLLBACK" if mode.startswith("abort") else "COMMIT")
            outcome = pending.result(5)
            if second:
                outcome = (outcome, concurrent.result(5))
            final = observer.query(f"SELECT * FROM {name} ORDER BY k")
            results[mode] = (outcome, final)
    return results


def admission_races(port):
    """Wait for a first leaf to commit between planning and admission."""
    from binary_values import bind, cycle, frame, parse

    results = {}
    with ExitStack() as stack:
        holder, waiter, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = waiter.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        holder.query("CREATE TABLE sink(i bigint)")
        for mode, query in (
            ("source", "INSERT INTO sink SELECT k FROM {} RETURNING i"),
            ("joined", "UPDATE sink SET i=2 FROM {} WHERE i=k RETURNING i"),
            ("using", "DELETE FROM sink USING {} WHERE i=k RETURNING i"),
            ("subquery", "INSERT INTO sink VALUES((SELECT count(*) FROM {})) RETURNING i"),
            ("cte", "WITH t AS(SELECT k FROM {}) INSERT INTO sink SELECT * FROM t RETURNING i"),
            ("routine", "INSERT INTO sink SELECT k FROM {} RETURNING i"),
            ("insert", "INSERT INTO {} VALUES(2) RETURNING k"),
            ("update", "UPDATE {} SET k=2 RETURNING k"),
            ("delete", "DELETE FROM {} RETURNING k"),
            ("bind", "UPDATE {} SET k=2 RETURNING k"),
            ("rollback", "INSERT INTO {} VALUES(1) RETURNING k"),
            ("cancel", "INSERT INTO {} VALUES(2) RETURNING k"),
        ):
            name = "first_dml_" + mode
            holder.query(f"CREATE TABLE {name}(k bigint) PARTITION BY RANGE(k)")
            sql = query.format(name)
            if mode == "using":
                holder.query("INSERT INTO sink VALUES(1)")
            if mode == "routine":
                holder.query(f"CREATE FUNCTION feed() RETURNS bigint LANGUAGE sql VOLATILE AS '{sql}'")
                sql = "SELECT feed()"
            if mode == "bind":
                assert cycle(waiter, [parse(sql, name=b"change")]) == []
            holder.query("BEGIN")
            holder.query(f"CREATE TABLE {name}_a PARTITION OF {name} FOR VALUES FROM(0) TO(3)")
            holder.query(f"INSERT INTO {name} VALUES(1)")
            if mode == "bind":
                pending = pool.submit(cycle, waiter, [bind(statement=b"change"), frame(b"E", bytes(5))],
                                      portal_control=True)
            else:
                pending = pool.submit(waiter.observe, sql)
            try:
                wait_on_relation(observer, pid, pending)
                if mode == "cancel":
                    assert observer.query(f"SELECT pg_cancel_backend({pid})") == [["t"]]
                    assert pending.result(5) == ("error", "57014")
            finally:
                holder.query("ROLLBACK" if mode == "rollback" else "COMMIT")
            outcome = pending.result(5)
            if mode == "rollback":
                assert outcome == ("error", "23514"), outcome
            elif mode == "bind":
                assert len(outcome) == 2 and outcome[-1] == (b"C", b"UPDATE 1\0"), outcome
            elif mode != "cancel":
                assert outcome[0] == "rows" and len(outcome[2]) == 1, (mode, outcome)
            results[mode] = (outcome, observer.query(f"SELECT k FROM {name} ORDER BY k"))
    return results


def routine_readers(port):
    """Check the execution snapshot for a STABLE body opened during planning."""
    outcomes = {}
    with ExitStack() as stack:
        holder, waiter, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = waiter.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        for mode, template in (
            ("values", "INSERT INTO sink VALUES(f()) RETURNING i"),
            ("long", "INSERT INTO sink VALUES(9),(f()) RETURNING i" + " " * 300),
            ("select", "INSERT INTO sink SELECT f() RETURNING i"),
            ("update", "UPDATE sink SET i=f() RETURNING i"),
            ("delete", "DELETE FROM sink WHERE f()=1 RETURNING i"),
            ("source", "UPDATE sink SET i=s.v FROM (SELECT f() AS v) s RETURNING i"),
            ("returning", "INSERT INTO sink VALUES(4) RETURNING f()"),
            ("conflict", "INSERT INTO sink VALUES(2) ON CONFLICT(i) DO UPDATE SET i=f() RETURNING i"),
            ("wrapped", "INSERT INTO sink VALUES(f()) RETURNING i"),
            ("outer", "SELECT f()"),
            ("strict", "INSERT INTO sink VALUES(f()) RETURNING i"),
            ("record", "INSERT INTO sink VALUES((f()).n) RETURNING i"),
            ("body", "INSERT INTO sink VALUES(f()) RETURNING i"),
            ("used", "WITH used AS (SELECT f() AS n) INSERT INTO sink SELECT n FROM used RETURNING i"),
            ("default", "INSERT INTO sink DEFAULT VALUES RETURNING i"),
        ):
            name = "dml_fn_" + mode
            sink = name + "_sink"
            call = name + "_count()"
            holder.query(f"CREATE TABLE {name}(k bigint) PARTITION BY RANGE(k)")
            holder.query(f"CREATE FUNCTION {call} RETURNS bigint LANGUAGE sql STABLE "
                         f"AS 'SELECT count(*) FROM {name}'")
            if mode == "values":
                holder.query(f"CREATE FUNCTION {name}_strict(bigint) RETURNS bigint LANGUAGE sql STABLE STRICT "
                             f"AS 'SELECT count(*) FROM {name}'")
            if mode == "record":
                call = name + "_record()"
                holder.query(f"CREATE FUNCTION {name}_record(OUT n bigint, OUT m bigint) "
                             f"LANGUAGE sql STABLE AS 'SELECT count(*), count(*) FROM {name}'")
            elif mode in ("wrapped", "outer", "strict", "body"):
                # C simplifies the substituted expression of inlineable wrappers.
                # A non-strict inner call prevents inlining a strict wrapper.
                strict = " STRICT" if mode == "strict" else ""
                source = " FROM generate_series(1,1)" if mode == "body" else ""
                holder.query(f"CREATE FUNCTION {name}_outer(bigint) RETURNS bigint "
                             f"LANGUAGE sql STABLE{strict} AS 'SELECT $1 + {call}{source}'")
                call = name + "_outer(0)"
                if mode == "wrapped":
                    holder.query(f"CREATE FUNCTION {name}_nested() RETURNS bigint "
                                 f"LANGUAGE sql STABLE AS 'SELECT {call}::int4'")
                    call = name + "_nested()"
            default = f" DEFAULT {call}" if mode == "default" else ""
            holder.query(f"CREATE TABLE {sink}(i bigint PRIMARY KEY{default})")
            holder.query(f"INSERT INTO {sink} VALUES(2)")
            sql = template.replace("sink", sink).replace("f()", call)
            holder.query("BEGIN")
            holder.query(f"CREATE TABLE {name}_a PARTITION OF {name} FOR VALUES FROM(0) TO(3)")
            holder.query(f"INSERT INTO {name} VALUES(1)")
            try:
                if mode == "values":
                    skipped = f"INSERT INTO {sink} VALUES(CASE WHEN false THEN {call} ELSE 3 END)"
                    assert pool.submit(waiter.query, skipped).result(3) == []
                    unused = f"WITH unused AS (SELECT {call}) INSERT INTO {sink} VALUES(4)"
                    assert pool.submit(waiter.query, unused).result(3) == []
                    folded = f"INSERT INTO {sink} VALUES(COALESCE({name}_strict(NULL::bigint),5))"
                    assert pool.submit(waiter.query, folded).result(3) == []
                pending = pool.submit(waiter.observe, sql)
                wait_on_relation(observer, pid, pending)
            finally:
                holder.query("COMMIT")
            outcome = pending.result(5)
            expected = [["2"]] if mode == "delete" else [["1"]]
            if mode in ("strict", "record", "body"):
                expected = [["0"]]
            if mode == "long":
                expected = [["9"], ["1"]]
            assert outcome[0] == "rows" and outcome[2] == expected, (mode, outcome)
            outcomes[mode] = (outcome, observer.query(f"SELECT i FROM {sink} ORDER BY i"))
    return outcomes


def verify_sources(db):
    # Replaying a volatile source once per leaf would advance the sequence twice.
    db("CREATE SEQUENCE step")
    db("CREATE TABLE nums(k bigint, v bigint) PARTITION BY RANGE(k)")
    db("CREATE TABLE n0 PARTITION OF nums FOR VALUES FROM(0) TO(10)")
    db("CREATE TABLE n1 PARTITION OF nums FOR VALUES FROM(10) TO(20)")
    db("INSERT INTO nums VALUES(1,1),(11,11)")
    db("UPDATE nums SET v=s.n FROM (SELECT nextval('step') AS n) s RETURNING k,v")
    db("SELECT nextval('step')")
    db("DELETE FROM nums USING (VALUES (1),(1),(11),(11)) s(n) WHERE k=s.n RETURNING k")
    db("CREATE SEQUENCE incrementer START 8")
    db("CREATE TABLE numbered(k bigint DEFAULT nextval('incrementer'), v int) PARTITION BY RANGE(k)")
    db("CREATE TABLE seq0 PARTITION OF numbered FOR VALUES FROM(0) TO(10)")
    db("CREATE TABLE seq1 PARTITION OF numbered FOR VALUES FROM(10) TO(20)")
    db("INSERT INTO numbered(v) VALUES(1),(2),(3),(4) RETURNING k,v,tableoid::regclass")
    db("SELECT nextval('incrementer')")


def verify_copy(db):
    db("CREATE TABLE batch(k bigint PRIMARY KEY, v int CHECK(v>=0)) PARTITION BY RANGE(k)")
    db("CREATE TABLE batch0 PARTITION OF batch FOR VALUES FROM(0) TO(10)")
    db("CREATE TABLE batch1 PARTITION OF batch FOR VALUES FROM(10) TO(20)")
    for name, data, expected in (
        ("batch", b"1\t1\n10\t2\n3\t3\n", b"COPY 3\0"),
        ("batch", b"2\t1\n21\t3\n", "23514"),
        ("batch", b"2\t1\n13\t-1\n", "23514"),
        ("batch", b"2\t1\n10\t3\n", "23505"),
        ("batch0", b"11\t3\n", "23514"),
    ):
        for connection in (db.local, db.reference):
            result = copy_into(connection, name, data)
            assert result == expected, (name, data, result)
        assert db("SELECT * FROM batch ORDER BY k") == [["1", "1"], ["3", "3"], ["10", "2"]]


def dml_portals(port):
    """Reuse a parsed statement with different leaf keys and drain suspended writes."""
    from binary_values import bind, cycle, frame, parse

    with closing(Connection(port)) as conn, closing(Connection(port)) as peer:
        conn.query("CREATE TABLE bound(k bigint PRIMARY KEY, v int) PARTITION BY RANGE(k)")
        conn.query("CREATE TABLE bound_a PARTITION OF bound FOR VALUES FROM(0) TO(10)")
        conn.query("CREATE TABLE bound_b PARTITION OF bound FOR VALUES FROM(10) TO(20)")
        sql = "INSERT INTO bound VALUES($1,1) RETURNING tableoid::regclass,k"
        assert cycle(conn, [parse(sql, name=b"write")]) == []
        for key, leaf in ((1, "bound_a"), (11, "bound_b"), (2, "bound_a"), (12, "bound_b")):
            reply = cycle(conn, [bind([str(key).encode()], statement=b"write"),
                                 frame(b"E", bytes(5))], portal_control=True)
            assert len(reply) == 2 and reply[-1] == (b"C", b"INSERT 0 1\0"), reply
            assert conn.data_row(reply[0][1]) == [leaf, str(key)]
        conn.query("BEGIN")
        update = "UPDATE bound SET v=v+10 RETURNING k,v,tableoid::regclass"
        assert cycle(conn, [parse(update), bind(portal=b"moving")]) == []
        peer.query("INSERT INTO bound VALUES(15,9)")
        fetch = frame(b"E", b"moving\0\0\0\0\2")
        seen = []
        output = []
        for i in range(3):
            reply = cycle(conn, [fetch], portal_control=True)
            seen.extend(conn.data_row(data) for kind, data in reply if kind == b"D")
            output.append(reply[-1])
            if i == 0:
                assert reply[-1][0] == b"s"
                assert conn.query("SELECT count(*) FROM bound WHERE v>10") == [["5"]]
        assert len(seen) == 5 and output[-1][0] == b"C", (seen, output)
        conn.query("COMMIT")
        assert peer.query("SELECT sum(v) FROM bound") == [["63"]]
        return sorted(seen), output


def own_session_membership(port):
    """Retain scan members across Bind, resolve write destinations when execution starts."""
    from binary_values import bind, cycle, frame, parse

    results = {}
    with closing(Connection(port)) as conn:
        conn.query("CREATE TABLE pending(k bigint) PARTITION BY RANGE(k)")
        conn.query("CREATE TABLE pending_l PARTITION OF pending FOR VALUES FROM(0) TO(3)")
        conn.query("CREATE TABLE unused(k bigint) PARTITION BY RANGE(k)")
        conn.query("CREATE TABLE target(i bigint)")
        conn.query("INSERT INTO pending VALUES(0),(1)")
        conn.query("INSERT INTO target VALUES(0),(1),(3)")
        for mode, sql, tag in (
            ("scan", "SELECT k FROM pending WHERE k >= $1", "SELECT 2"),
            ("write", "UPDATE pending SET k=2 WHERE k>=$1 RETURNING k", "UPDATE 2"),
            ("empty", "UPDATE unused SET k=4 RETURNING k", "UPDATE 0"),
            ("source", "INSERT INTO target SELECT * FROM pending RETURNING i", "INSERT 0 2"),
            ("join", "DELETE FROM target USING pending WHERE i=k RETURNING i", "DELETE 2"),
            ("plain", "INSERT INTO pending VALUES(0)", "INSERT 0 1"),
            ("move", "UPDATE pending SET k=4 WHERE k=0 RETURNING k,tableoid::regclass", "UPDATE 1"),
            ("new", "INSERT INTO pending VALUES(4) RETURNING k,tableoid::regclass", "INSERT 0 1"),
        ):
            name = "unused" if mode == "empty" else "pending"
            create = f"CREATE TABLE pending_h PARTITION OF {name} FOR VALUES FROM(3) TO(5)"
            conn.query("BEGIN")
            args = [b"0"] if "$1" in sql else []
            assert cycle(conn, [parse(sql), bind(args, portal=b"own")]) == []
            conn.query("SAVEPOINT a")
            conn.query(create)
            conn.query("ROLLBACK TO a")
            conn.query(create)
            conn.query(f"INSERT INTO {name} VALUES(3)")
            reply = cycle(conn, [frame(b"E", b"own\0" + bytes(4))], portal_control=True)
            assert reply[-1] == (b"C", tag.encode() + b"\0"), (mode, reply)
            results[mode] = (reply, conn.query(f"SELECT k FROM {name} ORDER BY k"),
                             conn.query("SELECT i FROM target ORDER BY i"))
            conn.query("ROLLBACK")
    return results


def upsert_waiters(port):
    """Recheck the conflicting key after each change in insert-conflict-do-update-4.spec."""
    results = {}
    with ExitStack() as stack:
        holder, waiter, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = waiter.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        holder.query("CREATE TABLE upsert(k bigint PRIMARY KEY, j int, v int) PARTITION BY RANGE(k)")
        holder.query("CREATE TABLE upsert_l PARTITION OF upsert FOR VALUES FROM(1) TO(100)")
        holder.query("CREATE TABLE upsert_h PARTITION OF upsert FOR VALUES FROM(100) TO(200)")
        sql = "INSERT INTO upsert VALUES(1,11,111) ON CONFLICT(k) DO UPDATE SET v=excluded.v"
        for mode, change in (
            ("same", "UPDATE upsert SET k=11"),
            ("move", "UPDATE upsert SET k=151"),
            ("replace", "UPDATE upsert SET j=20"),
            ("delete", "DELETE FROM upsert"),
        ):
            holder.query("DELETE FROM upsert")
            holder.query("INSERT INTO upsert VALUES(1,10,100)")
            holder.query("BEGIN")
            # WHERE false keeps the conflict row locked without writing a new version.
            assert holder.query(sql + " WHERE false RETURNING k") == []
            pending = pool.submit(waiter.observe, sql + " RETURNING old.j,new.j,new.v,tableoid::regclass")
            try:
                wait_on_tuple(observer, pid, pending)
                holder.query(change)
            finally:
                holder.query("COMMIT")
            outcome = pending.result(5)
            assert outcome[0] == "rows" and outcome[3] == ["INSERT 0 1"], (mode, outcome)
            results[mode] = (outcome, observer.query("SELECT * FROM upsert ORDER BY k"))
    return results


def verify_nested_writes(db):
    """Like nodeModifyTable, reject a second claim by a different command ID."""
    db("CREATE TABLE selfmod(k bigint PRIMARY KEY, v bigint) PARTITION BY RANGE(k)")
    db("CREATE TABLE selfmod_l PARTITION OF selfmod FOR VALUES FROM(0) TO(10)")
    db("CREATE TABLE selfmod_h PARTITION OF selfmod FOR VALUES FROM(10) TO(20)")
    db("CREATE FUNCTION shift_key() RETURNS bigint LANGUAGE sql VOLATILE AS "
       "'UPDATE selfmod SET k=11 WHERE k=1; SELECT 12::bigint'")
    db("CREATE FUNCTION erase() RETURNS bigint LANGUAGE sql VOLATILE AS "
       "'DELETE FROM selfmod WHERE k=1; SELECT 12::bigint'")
    db("CREATE FUNCTION alter_low() RETURNS bigint LANGUAGE sql VOLATILE AS "
       "'UPDATE selfmod_l SET k=2 WHERE k=1; SELECT 3::bigint'")
    for own_row in (False, True):
        if own_row:
            db("BEGIN")
        db("INSERT INTO selfmod VALUES(1,1)")
        if not own_row:
            db("BEGIN")
        db("SAVEPOINT s")
        for sql in ("UPDATE selfmod SET k=shift_key() WHERE k=1 RETURNING k",
                    "UPDATE selfmod SET k=erase() WHERE k=1",
                    "UPDATE selfmod SET v=shift_key() WHERE k=1",
                    "UPDATE selfmod_l SET k=alter_low() WHERE k=1",
                    "DELETE FROM selfmod WHERE k=1 AND shift_key()>0 RETURNING k",
                    "INSERT INTO selfmod VALUES(1,2) ON CONFLICT(k) DO UPDATE SET v=shift_key()"):
            db(sql, "27000")
            db("ROLLBACK TO s")
            assert db("SELECT k,v FROM selfmod ORDER BY k") == [["1", "1"]]
        db("ROLLBACK")
        db("DELETE FROM selfmod")


def verify_copy_projection(db):
    from partitioning import copy_out

    for connection in (db.local, db.reference):
        for name, state in (("batch", "42703"), ("batch0", "42703"), ("missing_table", "42P01")):
            reply = copy_out(connection, f"COPY {name}(tableoid) TO STDOUT")
            assert reply[0][0] == b"E" and connection.error_fields(reply[0][1])["C"] == state, reply
        reply = copy_out(connection, "COPY (SELECT tableoid::regclass FROM batch ORDER BY k) TO STDOUT")
        assert [data for kind, data in reply if kind == b"d"] == [b"batch0\n", b"batch0\n", b"batch1\n"]
        assert reply[-2] == (b"C", b"COPY 3\0"), reply


def verify_batches(db):
    """Prove that a failed batch has one replay point and one command count."""
    db("CREATE TABLE bulk(k bigint PRIMARY KEY, j bigint, v varchar(127)) PARTITION BY RANGE(k)")
    for i in range(3):
        db(f"CREATE TABLE u{i} PARTITION OF bulk FOR VALUES FROM({500*i}) TO({500*i+500})")
    db("CREATE TABLE seed(k bigint, j bigint, v varchar(127))")
    db("INSERT INTO seed SELECT i, i+500, 'ready' FROM generate_series(0,399) s(i)")
    db("INSERT INTO bulk SELECT * FROM seed")
    db("INSERT INTO bulk VALUES(900,990,'x'),(1400,1490,'y'),(400,0,'z')")
    db("INSERT INTO bulk VALUES(401,1,'a'),(400,0,'duplicate'),(1600,0,'gap')", "23505")
    db("INSERT INTO bulk VALUES(401,1,'a'),(1600,0,'gap'),(400,0,'duplicate')", "23514")
    db("INSERT INTO bulk VALUES(401,1,'a'),(901,1,'b'),(401,2,'c')", "23505")
    db("DELETE FROM bulk WHERE k=400")
    db("UPDATE bulk SET v='replaced'")
    before = db("SELECT count(*),sum(k) FROM bulk")
    db("BEGIN")
    db("SAVEPOINT batch")
    db("UPDATE bulk SET k=j")
    db("ROLLBACK TO batch")
    assert db("SELECT count(*),sum(k) FROM bulk") == before
    db("INSERT INTO bulk VALUES(750,0,'blocker')")
    db("UPDATE bulk SET k=j", "23505")
    db("ROLLBACK TO batch")
    assert db("SELECT count(*),sum(k) FROM bulk") == before
    db("DELETE FROM bulk WHERE k>=900")
    db("UPDATE bulk SET k=j")
    db("COMMIT")
    assert db("SELECT count(*),min(k),max(k) FROM u1") == [["400", "500", "899"]]
    db("SELECT k,j,v FROM bulk ORDER BY k")
    db("UPDATE bulk SET k=k+500")
    db("DELETE FROM bulk")
    db("INSERT INTO bulk VALUES(0,501,'low'),(1,1,'same'),(2,1002,'high')")
    db("UPDATE bulk SET k=j")
    db("SELECT tableoid::regclass,k,j,v FROM bulk ORDER BY k")
    db("UPDATE u1 SET k=k+500", "23514")

    # Fill the holes in an existing B-tree in random order. One full leaf
    # can split while the same batch still has keys for several other leaves.
    db("CREATE TABLE scatter(k bigint PRIMARY KEY, j bigint) PARTITION BY RANGE(k)")
    db("CREATE TABLE scatter0 PARTITION OF scatter FOR VALUES FROM(0) TO(4096)")
    db("CREATE TABLE scatter1 PARTITION OF scatter FOR VALUES FROM(4096) TO(12288)")
    db("INSERT INTO scatter SELECT 4096+2*i,4096+2*i FROM generate_series(0,4095) s(i)")
    keys = list(range(4097, 12288, 2))
    random.Random(170303).shuffle(keys)
    db("INSERT INTO scatter VALUES" + ",".join(f"({i},{j})" for i, j in enumerate(keys)))
    # Discard one full move, then repeat against the same B-tree with dirty
    # pages on disk. A probe must release its borrowed leaf before reuse.
    move = "UPDATE scatter SET k=j WHERE k<4096"
    full = [["8192", str(sum(range(4096, 12288)))]]
    db("BEGIN")
    db(move)
    assert db("SELECT count(*),sum(k) FROM scatter1") == full
    db("ROLLBACK")
    assert db("SELECT count(*) FROM scatter0") == [["4096"]]
    control = db.server.control
    budget = next(int(line) for line in control("*wal-dirty-resident-limit-pages*").splitlines()
                  if line.isdigit())
    try:
        assert "0" in control("(setf *wal-dirty-resident-limit-pages* 0)").splitlines()
        db(move)
    finally:
        control(f"(setf *wal-dirty-resident-limit-pages* {budget})")
    assert db("SELECT count(*),sum(k) FROM scatter1") == full
    # Probe every index entry. A missing entry lets the duplicate through.
    assert db("INSERT INTO scatter SELECT i,i FROM generate_series(4096,12287) s(i) "
              "ON CONFLICT(k) DO NOTHING RETURNING k") == []


def bulk_waiters(port):
    """Force the page path with many source TIDs and a waiting scalar writer."""
    results = {}
    with ExitStack() as stack:
        holder, waiter, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = waiter.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        for mode in ("commit", "rollback", "recheck", "conflict"):
            name = "group_" + mode
            holder.query(f"CREATE TABLE {name}(k bigint PRIMARY KEY, j bigint) PARTITION BY RANGE(k)")
            for i in range(2):
                holder.query(f"CREATE TABLE {name}{i} PARTITION OF {name} "
                             f"FOR VALUES FROM({500*i}) TO({500*i+500})")
            holder.query(f"INSERT INTO {name} SELECT i, i+500 FROM generate_series(0,299) s(i)")
            holder.query("BEGIN")
            bulk = f"UPDATE {name} SET k=j"
            scalar = f"UPDATE {name} SET j=912 WHERE k=209 RETURNING *"
            if mode == "conflict":
                holder.query(f"INSERT INTO {name} VALUES(709,0)")
                pending = pool.submit(waiter.observe, bulk)
            elif mode == "recheck":
                holder.query(scalar)
                pending = pool.submit(waiter.observe, bulk)
            else:
                holder.query(bulk)
                pending = pool.submit(waiter.observe, scalar)
            try:
                wait_on_tuple(observer, pid, pending)
            finally:
                holder.query("ROLLBACK" if mode == "rollback" else "COMMIT")
            outcome = pending.result(5)
            if mode in ("commit", "conflict"):
                assert outcome == ("error", "40001" if mode == "commit" else "23505"), (mode, outcome)
            else:
                assert outcome[0] == "rows", outcome
            results[mode] = (outcome, observer.query(f"SELECT count(*),sum(k),sum(j) FROM {name}"),
                             observer.query(f"SELECT k,j FROM {name} WHERE k IN (209,709,912) ORDER BY k"))
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    with c_server(args.postgres_bin.resolve()) as port, closing(Connection(port)) as reference:
        with owned_server() as server, closing(Pair(server, reference)) as db:
            verify_writes(db)
            verify_identity(db)
            verify_toast(db)
            verify_batches(db)
            verify_sources(db)
            verify_copy(db)
            verify_copy_projection(db)
            verify_nested_writes(db)
            assert dml_portals(port) == dml_portals(server.port)
            for test in (change_races, admission_races, bulk_waiters, upsert_waiters,
                         own_session_membership, routine_readers):
                expected = test(port)
                actual = test(server.port)
                for case, outcome in expected.items():
                    assert outcome == actual[case], (test.__name__, case, outcome, actual[case])
                print(f"PASS {len(expected)} paired schedules for {test.__name__}")
            print(f"PASS {db.count} paired partition DML statements")


if __name__ == "__main__":
    main()
