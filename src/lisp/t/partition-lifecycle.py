"""Paired RANGE attachment, storage ownership, and index hierarchy tests."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
from pathlib import Path
import random
import string

from partitioning import Connection, Pair, c_server, copy_into, owned_server, wait_on_relation


def identities(db, names):
    """Retain each server's OIDs and physical file numbers independently."""
    sql = ("SELECT relname,oid,reltype,relfilenode,reltoastrelid FROM pg_class "
           f"WHERE relname IN ({names}) ORDER BY relname")
    results = [conn.query(sql) for conn in (db.local, db.reference)]
    assert all(len(rows) == names.count(",") + 1 for rows in results), results
    return results


def inheritance(names):
    return ("SELECT inhrelid::regclass,inhparent::regclass FROM pg_inherits "
            f"WHERE inhrelid IN (SELECT oid FROM pg_class WHERE relname IN ({names})) ORDER BY 1")


def verify_mapped(db):
    """Exercise different attnums for keys, defaults, checks, TOAST and RETURNING."""
    db("CREATE TABLE pc(k bigint PRIMARY KEY,v int DEFAULT 3,z text,CONSTRAINT valid CHECK(v>=0)) "
       "PARTITION BY RANGE(k)")
    db("CREATE TABLE ch(z text,k bigint PRIMARY KEY,v int DEFAULT 7,CONSTRAINT valid CHECK(v>=0))")
    db("INSERT INTO ch VALUES('hi',1,5)")
    db("CREATE TABLE next_ch(dummy int, v int DEFAULT 11,z text,k bigint NOT NULL, "
       "CONSTRAINT valid CHECK(v>=0), CONSTRAINT positive CHECK(v<>42))")
    db("ALTER TABLE next_ch DROP COLUMN dummy")
    db("INSERT INTO next_ch VALUES(9,'there',12)")
    names = "'pc','pc_pkey','ch','ch_pkey','next_ch'"
    original = identities(db, names)
    attach = "ALTER TABLE pc ATTACH PARTITION ch FOR VALUES FROM(0) TO(10)"
    attach_high = "ALTER TABLE pc ATTACH PARTITION next_ch FOR VALUES FROM(10) TO(20)"
    db(attach)
    db(attach_high)
    assert identities(db, names) == original
    links = inheritance(names + ",'next_ch_pkey'")
    assert len(db(links)) == 4
    db("INSERT INTO pc(k) VALUES(3),(13) RETURNING *,tableoid::regclass")
    db("INSERT INTO ch(k) VALUES(4) RETURNING *,tableoid::regclass")
    db("INSERT INTO next_ch(k) VALUES(14) RETURNING *,tableoid::regclass")
    db("SELECT * FROM pc ORDER BY k")
    db("SELECT * FROM ch ORDER BY k")
    db("SELECT * FROM next_ch ORDER BY k")
    db("SELECT count(*) FROM pc WHERE k>=2")
    db("SELECT k,sum(v) FROM pc WHERE k>=2 GROUP BY k ORDER BY k")
    db("SELECT a.k,b.z,a.tableoid::regclass,b.tableoid::regclass FROM pc a "
       "LEFT JOIN pc b ON b.k=a.k+10 ORDER BY a.k")
    db("INSERT INTO next_ch(k) VALUES(3)", "23514")
    db("INSERT INTO pc VALUES(12,5,'previous')", "23505")
    db("INSERT INTO pc VALUES(16,42,'local')", "23514")
    db("UPDATE pc SET k=22 WHERE k=3", "23514")
    db("UPDATE pc SET v=DEFAULT WHERE k=4 RETURNING *")
    db("UPDATE next_ch SET v=DEFAULT WHERE k=13 RETURNING *")
    db("UPDATE pc SET v=v+1")
    db("INSERT INTO pc VALUES(3,8,'testing') ON CONFLICT(k) DO UPDATE SET v=excluded.v+pc.v "
       "WHERE excluded.k=pc.k RETURNING old.v,new.v,tableoid::regclass")
    db("INSERT INTO pc VALUES(14,8,'testing') ON CONFLICT ON CONSTRAINT pc_pkey DO UPDATE "
       "SET z=excluded.z,v=pc.v+1 RETURNING old.z,new.z,v")
    db("INSERT INTO pc VALUES(14,8,'testing') ON CONFLICT(k) DO UPDATE SET k=4", "0A000")
    db("UPDATE pc SET v=s.v FROM (VALUES(3,8),(13,9)) s(k,v) WHERE pc.k=s.k")
    db("DELETE FROM pc USING (VALUES(4)) s(k) WHERE pc.k=s.k RETURNING old.k,old.v,tableoid::regclass")
    db("UPDATE pc SET k=15,v=42 WHERE k=3", "23514")
    db("UPDATE pc SET k=15,v=v+1 WHERE k=3 "
       "RETURNING old.k,old.v,new.k,new.v,old.tableoid::regclass,new.tableoid::regclass")
    rng = random.Random(170401)
    payload = "".join(rng.choices(string.ascii_letters, k=13000))
    db(f"INSERT INTO pc VALUES(6,5,'{payload}')")
    db("UPDATE pc SET v=v+1 WHERE k=6 RETURNING length(z),old.v,new.v")
    db("UPDATE pc SET k=16 WHERE k=6 RETURNING length(z),old.k,new.k")
    assert db("SELECT z FROM pc WHERE k=16") == [[payload]]
    db("UPDATE pc SET k=6 WHERE k=16 RETURNING old.k,new.k,left(z,10)")
    assert db("SELECT z FROM pc WHERE k=6") == [[payload]]
    db("SELECT tableoid::regclass,k,v,length(z) FROM pc ORDER BY k")
    db.restart()
    assert identities(db, names) == original
    db(links)
    db("SELECT k,v,length(z) FROM pc WHERE k>=3 ORDER BY k")
    db("INSERT INTO pc VALUES(12,5,'previous')", "23505")
    db("BEGIN")
    db("SAVEPOINT a")
    db("ALTER TABLE pc DETACH PARTITION next_ch")
    db("INSERT INTO next_ch(k) VALUES(55)")
    db("SELECT k FROM pc ORDER BY k")
    db("ROLLBACK TO a")
    db("INSERT INTO next_ch(k) VALUES(55)", "23514")
    db("ROLLBACK TO a")
    db("COMMIT")
    assert identities(db, names) == original
    db("ALTER TABLE pc DETACH PARTITION next_ch")
    db.restart()
    assert identities(db, names) == original
    assert len(db(links)) == 2
    db("SELECT k FROM pc ORDER BY k")
    db("INSERT INTO next_ch(k) VALUES(12)", "23505")
    db("INSERT INTO next_ch(k) VALUES(55)")
    db(attach_high, "23514")
    db("DELETE FROM next_ch WHERE k=55")
    db(attach_high)
    assert identities(db, names) == original
    assert len(db(links)) == 4


def verify_temporal_copy(db):
    """Route bulk and ordinary writes through a plain reordered table."""
    db("CREATE TABLE tc(t timestamptz, id bigint, tag varchar(127)) PARTITION BY RANGE(t)")
    db("CREATE TABLE tc0(tag varchar(127), t timestamptz, id bigint)")
    db("CREATE TABLE tc1 PARTITION OF tc FOR VALUES FROM('2001-01-01 00:00+00') TO(MAXVALUE)")
    db("ALTER TABLE tc ATTACH PARTITION tc0 FOR VALUES FROM(MINVALUE) TO('2001-01-01 00:00+00')")
    for conn in (db.local, db.reference):
        assert copy_into(conn, "tc", b"2001-01-01 01:00+02\t9\tearly\n2001-01-01 01:00+01\t10\tlate\n") == b"COPY 2\0"
        assert copy_into(conn, "tc0", b"wrong\t2001-01-04 01:00+02\t55\n") == "23514"
    db("INSERT INTO tc VALUES('1999-01-01',6,'old'),('2000-12-31',7,'end')")
    db("INSERT INTO tc SELECT t,id+10,tag FROM tc WHERE id<10")
    db("UPDATE tc SET id=id+1")
    db("SELECT t,id,tag,tableoid::regclass FROM tc WHERE t<'2001-01-01' ORDER BY id")
    db("SELECT * FROM tc0 ORDER BY id")
    db("UPDATE tc SET t='2001-01-01' WHERE tag='early'")
    db("UPDATE tc SET t='1999-12-31' WHERE tag='late' RETURNING old.id,new.id,old.tag,new.tag")
    db("SELECT t,id,tag,tableoid::regclass FROM tc ORDER BY id")
    db("DELETE FROM tc WHERE id<10")
    db("SELECT * FROM tc ORDER BY id")


def verify_rejections(db):
    db("CREATE TABLE root(k bigint PRIMARY KEY, v int, CONSTRAINT valid CHECK(v>=0)) PARTITION BY RANGE(k)")
    base = "k bigint NOT NULL,v int,CONSTRAINT valid CHECK(v>=0)"
    for name, definition, data, code in (
        ("missing", "k bigint NOT NULL", "", "42804"),
        ("wrong", "k bigint NOT NULL,v bigint", "", "42804"),
        ("extra_col", base + ",z text", "", "42804"),
        ("nullable_k", "k bigint,v int,CONSTRAINT valid CHECK(v>=0)", "", "42804"),
        ("nocheck", "k bigint NOT NULL,v int", "", "42804"),
        ("wrongcheck", base.replace("v>=0", "v>0"), "", "42804"),
        ("wrongname", base.replace("valid", "other"), "", "42804"),
        ("wrongpk", base + ",PRIMARY KEY(v)", "", "42P16"),
        ("outofbounds", base, "(2,1),(10,4)", "23514"),
        ("duplicated", base, "(2,1),(2,4)", "23505"),
    ):
        db(f"CREATE TABLE {name}({definition})")
        if data:
            db(f"INSERT INTO {name} VALUES{data}")
        db(f"ALTER TABLE root ATTACH PARTITION {name} FOR VALUES FROM(0) TO(10)", code)
        assert not db(f"SELECT oid FROM pg_class WHERE relname='{name}' AND relispartition")
    db("CREATE TABLE dirty(k bigint NOT NULL,v int)")
    db("ALTER TABLE dirty ADD CONSTRAINT valid CHECK(v>=0) NOT VALID")
    db("ALTER TABLE root ATTACH PARTITION dirty FOR VALUES FROM(0) TO(10)", "42P17")
    db("CREATE TABLE neighbor(k bigint NOT NULL UNIQUE,v int,CONSTRAINT valid CHECK(v>=0))")
    attach = "ALTER TABLE root ATTACH PARTITION neighbor FOR VALUES FROM(0) TO(10)"
    db(attach)
    db("SELECT relname,relispartition FROM pg_class WHERE relname LIKE 'neighbor%' ORDER BY 1")
    db(attach, "42809")
    db("ALTER TABLE root DETACH PARTITION missing", "42P01")
    db("ALTER TABLE root ATTACH PARTITION root FOR VALUES FROM(10) TO(20)", "42P07")
    db("ALTER TABLE root ATTACH PARTITION duplicated FOR VALUES FROM(5) TO(15)", "42P17")
    db("ALTER TABLE root DETACH PARTITION neighbor")
    db("ALTER TABLE neighbor DETACH PARTITION neighbor", "42809")
    db("CREATE TABLE nullable(k bigint) PARTITION BY RANGE(k)")
    db("CREATE TABLE blank(k bigint)")
    db("INSERT INTO blank VALUES(NULL)")
    db("ALTER TABLE nullable ATTACH PARTITION blank FOR VALUES FROM(MINVALUE) TO(MAXVALUE)", "23514")
    for clause in ("CONCURRENTLY", "FINALIZE"):
        sql = f"ALTER TABLE root DETACH PARTITION neighbor {clause}"
        assert db.local.observe(sql) == ("error", "0A000")
    assert not db("SELECT indexrelid::regclass FROM pg_index "
                  "WHERE indrelid IN ('outofbounds'::regclass,'duplicated'::regclass)")


def same_session(port):
    """Scan lists survive a Bind. A direct writer uses its current bound at Execute."""
    from binary_values import bind, cycle, frame, parse

    results = {}
    with closing(Connection(port)) as conn:
        conn.query("CREATE TABLE pp(k bigint, v int) PARTITION BY RANGE(k)")
        conn.query("CREATE TABLE cc(v int, k bigint)")
        conn.query("INSERT INTO cc VALUES(9,1),(8,2)")
        attach = "ALTER TABLE pp ATTACH PARTITION cc FOR VALUES FROM(0) TO(4)"
        for op, ddl in (("attach", attach), ("detach", "ALTER TABLE pp DETACH PARTITION cc")):
            if op == "detach":
                conn.query(attach)
            for sql in ("SELECT * FROM pp ORDER BY k", "SELECT * FROM cc ORDER BY k",
                        "INSERT INTO pp VALUES(1,7)", "INSERT INTO cc VALUES(6,8)",
                        "UPDATE pp SET k=8 RETURNING tableoid::regclass,v",
                        "UPDATE cc SET k=8", "DELETE FROM cc WHERE k=1",
                        "DELETE FROM pp WHERE k=2 RETURNING tableoid::regclass,v"):
                conn.query("BEGIN")
                assert cycle(conn, [parse(sql), bind(portal=b"q")]) == []
                conn.query(ddl)
                reply = cycle(conn, [frame(b"E", b"q\0" + bytes(4))], portal_control=True)
                results[op, sql] = (reply, conn.observe("SELECT * FROM pp ORDER BY k,v"),
                                    conn.observe("SELECT * FROM cc ORDER BY k,v"))
                conn.query("ROLLBACK")
    return results


def attach_waiters(port):
    """Validate after a conflicting writer, including with an older retained snapshot."""
    results = {}
    with ExitStack() as stack:
        holder, waiter, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = waiter.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        for mode in ("invalid", "abort", "cancel", "valid", "repeatable", "duplicate",
                     "insert", "detach", "two", "rollback"):
            root = "aw_" + mode
            leaf = root + "_leaf"
            attach = f"ALTER TABLE {root} ATTACH PARTITION {leaf} FOR VALUES FROM(0) TO(10)"
            detach = f"ALTER TABLE {root} DETACH PARTITION {leaf}"
            holder.query(f"CREATE TABLE {root}(k bigint PRIMARY KEY) PARTITION BY RANGE(k)")
            holder.query(f"CREATE TABLE {leaf}(k bigint NOT NULL)")
            holder.query(f"INSERT INTO {leaf} VALUES(1)")
            if mode == "two":
                holder.query(f"CREATE TABLE {leaf}2(k bigint NOT NULL)")
            if mode == "detach":
                holder.query(attach)
            if mode == "repeatable":
                waiter.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
                waiter.query("SELECT 1")
            holder.query("BEGIN")
            action = attach
            try:
                if mode in ("insert", "detach", "two", "rollback"):
                    holder.query(detach if mode == "detach" else attach)
                    if mode == "two":
                        action = attach.replace(leaf, leaf + "2")
                    else:
                        action = f"INSERT INTO {leaf} VALUES(18)"
                else:
                    key = {"duplicate": 1, "valid": 3}.get(mode, 18)
                    holder.query(f"INSERT INTO {leaf} VALUES({key})")
                pending = pool.submit(waiter.observe, action)
                wait_on_relation(observer, pid, pending, reader_held=True)
                if mode == "cancel":
                    assert observer.query(f"SELECT pg_cancel_backend({pid})") == [["t"]]
                    assert pending.result(5) == ("error", "57014")
            finally:
                holder.query("ROLLBACK" if mode in ("abort", "rollback", "cancel") else "COMMIT")
            outcome = pending.result(5)
            if mode == "repeatable":
                waiter.query("ROLLBACK")
            if mode == "cancel":
                waiter.query(attach)
            results[mode] = (outcome, observer.query(f"SELECT k FROM {root} ORDER BY k"),
                             observer.query(f"SELECT k FROM {leaf} ORDER BY k"),
                             observer.query(f"SELECT relispartition FROM pg_class WHERE relname='{leaf}'"))
    return results


def retained_scans(port):
    """ATTACH admits readers of existing leaves. DETACH waits for the parent reader."""
    from binary_values import bind, cycle, frame, parse

    results = {}
    with ExitStack() as stack:
        reader, writer, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = writer.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        for op in ("attach", "detach"):
            for phase in ("bind", "suspended"):
                name = f"keep_{op}_{phase}"
                reader.query(f"CREATE TABLE {name}(k bigint) PARTITION BY RANGE(k)")
                reader.query(f"CREATE TABLE {name}0 PARTITION OF {name} FOR VALUES FROM(0) TO(10)")
                reader.query(f"INSERT INTO {name} VALUES(1),(2)")
                reader.query(f"CREATE TABLE {name}1(k bigint)")
                reader.query(f"INSERT INTO {name}1 VALUES(12)")
                sql = f"SELECT * FROM {name} WHERE k >= $1 ORDER BY k"
                statement = name.encode()
                assert cycle(reader, [parse(sql, (20,), statement)]) == []
                reader.query("BEGIN")
                packets = [bind([b"0"], statement=statement, portal=b"work")]
                if phase == "suspended":
                    packets.append(frame(b"E", b"work\0\0\0\0\1"))
                start = cycle(reader, packets, portal_control=True)
                if phase == "suspended":
                    assert start[-1] == (b"s", b""), start
                action = (f"ALTER TABLE {name} ATTACH PARTITION {name}1 FOR VALUES FROM(10) TO(20)"
                          if op == "attach" else f"ALTER TABLE {name} DETACH PARTITION {name}0")
                pending = pool.submit(writer.observe, action)
                try:
                    if op == "attach":
                        assert pending.result(4)[0] == "rows"
                    else:
                        wait_on_relation(observer, pid, pending, reader_held=True)
                    rest = cycle(reader, [frame(b"E", b"work\0" + bytes(4))], portal_control=True)
                    assert rest[-1][0] == b"C"
                finally:
                    reader.query("COMMIT")
                assert pending.result(5) == ("rows", [], [], ["ALTER TABLE"])
                again = cycle(reader, [bind([b"0"], statement=statement), frame(b"E", bytes(5))])
                results[op, phase] = (start, rest, again)
    return results


def verify_storage(db):
    """Roll back and commit changes to heap, local and inherited indexes, and TOAST."""
    db("CREATE TABLE st(k bigint PRIMARY KEY, payload text) PARTITION BY RANGE(k)")
    db("CREATE TABLE st1 PARTITION OF st FOR VALUES FROM(0) TO(10)")
    db("CREATE TABLE st2(payload text,k bigint NOT NULL)")
    db("CREATE INDEX st_local ON st2(k)")
    db("ALTER TABLE st ATTACH PARTITION st2 FOR VALUES FROM(10) TO(20)")
    db("CREATE TABLE st_extra(k bigint)")
    db("INSERT INTO st_extra VALUES(8)")
    rng = random.Random(170402)
    payload = "".join(rng.choices(string.ascii_letters, k=11000))
    insert = f"INSERT INTO st VALUES(1,'{payload}'),(11,'{payload}')"
    db(insert)
    db("TRUNCATE ONLY st", "42809")
    names = "'st','st1','st2','st_pkey','st1_pkey','st2_pkey','st_local'"
    initial = identities(db, names)
    read = "SELECT k,payload FROM st ORDER BY k"
    rows = db(read)
    db("BEGIN")
    db("TRUNCATE st2")
    assert db(read) == rows[:1]
    db("INSERT INTO st VALUES(11,'new')")
    db("TRUNCATE st,st_extra,st1")
    assert not db(read)
    assert not db("SELECT * FROM st_extra")
    db(insert)
    db("TRUNCATE st")
    db("ROLLBACK")
    assert db(read) == rows
    assert identities(db, names) == initial
    assert db("SELECT * FROM st_extra") == [["8"]]
    db("BEGIN")
    db("SAVEPOINT s")
    db("DROP TABLE st1,st2")
    assert not db(read)
    db("ROLLBACK TO s")
    assert db(read) == rows
    db("DROP TABLE st")
    db("ROLLBACK TO s")
    db("COMMIT")
    assert identities(db, names) == initial
    db("CREATE VIEW st_v AS SELECT k FROM st2")
    db("DROP TABLE st", "2BP01")
    db("BEGIN")
    db("DROP TABLE st CASCADE")
    db("ROLLBACK")
    db.restart()
    assert db(read) == rows
    assert identities(db, names) == initial
    db("DROP TABLE st2 CASCADE")
    assert db(read) == rows[:1]
    db("SELECT * FROM st_v", "42P01")
    db("INSERT INTO st VALUES(11,'no target')", "23514")
    db("BEGIN")
    db("CREATE TABLE st3 PARTITION OF st FOR VALUES FROM(10) TO(20)")
    db("INSERT INTO st VALUES(11,'before')")
    db("TRUNCATE st")
    db(insert)
    db("COMMIT")
    db.restart()
    assert db(read) == rows
    db("INSERT INTO st VALUES(11,'again')", "23505")
    db("TRUNCATE st")
    assert not db(read)
    db(insert)
    db("BEGIN")
    db("TRUNCATE st")
    db("DROP TABLE st,st1")
    db("COMMIT")
    db.restart()
    assert not db(f"SELECT relname FROM pg_class WHERE relname IN ({names},'st3','st3_pkey')")
    db("CREATE TABLE st(k bigint PRIMARY KEY) PARTITION BY RANGE(k)")
    db("TRUNCATE st")
    db("DROP TABLE IF EXISTS st,nosuchname")


def competing_parent_indexes(port):
    """CREATE INDEX must recheck the local candidate after ATTACH commits."""
    links = ("SELECT child.relname,parent.relname FROM pg_inherits i "
             "JOIN pg_class child ON child.oid=i.inhrelid JOIN pg_class parent ON parent.oid=i.inhparent "
             "WHERE parent.relname IN ('pri_first','pri_next') ORDER BY 2")
    results = {}
    with ExitStack() as stack:
        holder, waiter, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = waiter.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        for outcome in ("COMMIT", "ROLLBACK"):
            holder.query("CREATE TABLE pri(k bigint,v int) PARTITION BY RANGE(k)")
            holder.query("CREATE INDEX pri_first ON pri(v)")
            holder.query("CREATE TABLE pri_child(v int,k bigint)")
            holder.query("INSERT INTO pri_child VALUES (100,1),(200,2)")
            holder.query("CREATE INDEX pri_local ON pri_child(v)")
            [[original]] = holder.query("SELECT oid FROM pg_class WHERE relname='pri_local'")
            holder.query("BEGIN")
            holder.query("ALTER TABLE pri ATTACH PARTITION pri_child FOR VALUES FROM(0) TO(10)")
            pending = pool.submit(waiter.observe, "CREATE INDEX pri_next ON pri(v)")
            try:
                wait_on_relation(observer, pid, pending, reader_held=True)
            finally:
                holder.query(outcome)
            assert pending.result(5) == ("rows", [], [], ["CREATE INDEX"])
            rows = observer.query(links)
            assert rows == ([["pri_local", "pri_first"], ["pri_child_v_idx", "pri_next"]]
                            if outcome == "COMMIT" else []), (outcome, rows)
            assert observer.query("SELECT oid FROM pg_class WHERE relname='pri_local'") == [[original]]
            if outcome == "ROLLBACK":
                holder.query("DROP TABLE pri_child")
            results[outcome] = rows
            holder.query("DROP TABLE pri")
    return results


def verify_indexes(db):
    """Match unattached definitions, including through an attnum map."""
    db("CREATE TABLE ix(k bigint,v int) PARTITION BY RANGE(k)")
    db("CREATE TABLE ix1(v int,k bigint)")
    db("CREATE INDEX leaf_existing ON ix1(v,k)")
    db("CREATE INDEX leaf_other ON ix1(k,v)")
    db("INSERT INTO ix1 VALUES(7,1),(8,1)")
    db("ALTER TABLE ix ATTACH PARTITION ix1 FOR VALUES FROM(0) TO(10)")
    db("CREATE TABLE ix2 PARTITION OF ix FOR VALUES FROM(10) TO(20)")
    db("INSERT INTO ix VALUES(12,1),(12,1)")
    original = identities(db, "'leaf_existing','leaf_other'")
    db("CREATE UNIQUE INDEX bad ON ix(v)", "0A000")
    db("CREATE UNIQUE INDEX failed ON ix(k,v)", "23505")
    assert not db("SELECT relname FROM pg_class WHERE relname IN ('failed','ix1_k_v_idx','ix2_k_v_idx')")
    db("BEGIN")
    db("SAVEPOINT s")
    db("CREATE INDEX byv ON ix(v,k)")
    links = inheritance("'leaf_existing','leaf_other','ix1_v_k_idx','ix2_v_k_idx','ix3_v_k_idx'")
    assert len(db(links)) == 2
    db("ROLLBACK TO s")
    assert not db(links)
    db("CREATE INDEX byv ON ix(v,k)")
    db("DROP INDEX byv")
    assert not db(links)
    db("ROLLBACK TO s")
    db("COMMIT")
    assert identities(db, "'leaf_existing','leaf_other'") == original
    db("CREATE INDEX byv ON ix(v,k)")
    db("CREATE INDEX IF NOT EXISTS byv ON ix(v,k)")
    db("CREATE TABLE ix3 PARTITION OF ix FOR VALUES FROM(20) TO(30)")
    assert len(db(links)) == 3
    db("DROP INDEX leaf_existing", "2BP01")
    db("DROP INDEX ix2_v_k_idx CASCADE", "2BP01")
    db("DELETE FROM ix WHERE k=12")
    db("CREATE UNIQUE INDEX uv ON ix(k,v)")
    db("INSERT INTO ix VALUES(1,7)", "23505")
    db("INSERT INTO ix VALUES(11,7),(23,4)")
    db("INSERT INTO ix VALUES(11,7)", "23505")
    db("INSERT INTO ix VALUES(23,4)", "23505")
    db.restart()
    assert len(db(links)) == 3
    assert identities(db, "'leaf_existing','leaf_other'") == original
    db("INSERT INTO ix VALUES(23,4)", "23505")
    db("BEGIN")
    db("DROP INDEX byv,uv")
    db("INSERT INTO ix VALUES(23,4)")
    db("ROLLBACK")
    assert identities(db, "'leaf_existing','leaf_other'") == original
    db("INSERT INTO ix VALUES(23,4)", "23505")
    db("ALTER TABLE ix DETACH PARTITION ix1")
    db("DROP INDEX ix2_v_k_idx,byv,uv")
    assert identities(db, "'leaf_existing','leaf_other'") == original
    db("INSERT INTO ix VALUES(23,4)")
    db("INSERT INTO ix1 VALUES(7,1)", "23505")
    db("CREATE TABLE ic(k bigint) PARTITION BY RANGE(k)")
    db("CREATE TABLE ic1(k bigint UNIQUE)")
    db("ALTER TABLE ic ATTACH PARTITION ic1 FOR VALUES FROM(0) TO(10)")
    db("CREATE UNIQUE INDEX ic_u ON ic(k)")
    db("DROP INDEX ic_u", "2BP01")
    db("DROP INDEX ic_u CASCADE")
    db("INSERT INTO ic VALUES(1),(1)")
    db("DROP TABLE ic")
    db("CREATE TABLE guarded(k bigint,v int) PARTITION BY RANGE(k)")
    db("CREATE UNIQUE INDEX full_index ON guarded(k)")
    db("CREATE TABLE candidate(k bigint,v int)")
    db("CREATE UNIQUE INDEX partial_index ON candidate(k) WHERE v>0")
    db("INSERT INTO candidate VALUES(2,0)")
    db("ALTER TABLE guarded ATTACH PARTITION candidate FOR VALUES FROM(0) TO(10)")
    assert db(inheritance("'candidate_k_idx','partial_index'")) == [["candidate_k_idx", "full_index"]]
    db("INSERT INTO guarded VALUES(2,0)", "23505")


def verify_renames(db):
    """Renames preserve row types, constraints, storage and linked bounds by identity."""
    db("CREATE TABLE old_root(k bigint PRIMARY KEY,v text) PARTITION BY RANGE(k)")
    db("CREATE TABLE old_leaf PARTITION OF old_root FOR VALUES FROM(0) TO(4)")
    db("CREATE VIEW via_root AS SELECT k FROM old_root")
    db("CREATE VIEW via_leaf AS SELECT k FROM old_leaf")
    db("INSERT INTO old_root VALUES(1,'ok')")
    names = "'old_root','old_leaf','old_root_pkey','old_leaf_pkey'"
    before = identities(db, names)
    db("ALTER TABLE old_root RENAME TO old_leaf", "42P07")
    db("ALTER TABLE old_leaf RENAME TO old_leaf", "42P07")
    for action in ("ROLLBACK", "COMMIT"):
        db("BEGIN")
        db("ALTER TABLE old_root RENAME TO new_root")
        db("ALTER TABLE old_leaf RENAME TO new_leaf")
        db("ALTER INDEX old_root_pkey RENAME TO new_root_pkey")
        db("ALTER INDEX old_leaf_pkey RENAME TO new_leaf_pkey")
        db("INSERT INTO new_root VALUES(2,'two') RETURNING tableoid::regclass")
        db("SELECT * FROM via_root ORDER BY k")
        db("SELECT * FROM via_leaf ORDER BY k")
        db("CREATE TABLE old_root(k int)")
        db("CREATE TABLE old_leaf(k int)")
        db(action)
        if action == "ROLLBACK":
            assert identities(db, names) == before
    db.restart()
    for old, new in zip(before, identities(db, names.replace("old_", "new_"))):
        assert [row[1:] for row in old] == [row[1:] for row in new]
    assert len(db(inheritance("'new_leaf','new_leaf_pkey'"))) == 2
    db("INSERT INTO new_root VALUES(2,'again')", "23505")
    db("SELECT * FROM via_root ORDER BY k")
    db("SELECT * FROM via_leaf ORDER BY k")
    db("INSERT INTO new_root VALUES(2,'again') ON CONFLICT ON CONSTRAINT new_root_pkey DO NOTHING")
    db("BEGIN")
    db("CREATE TABLE fresh PARTITION OF new_root FOR VALUES FROM(4) TO(10)")
    db("INSERT INTO new_root VALUES(5,'test')")
    db("ALTER TABLE fresh RENAME TO renamed")
    db("ALTER INDEX fresh_pkey RENAME TO renamed_pkey")
    db("COMMIT")
    db.restart()
    db("SELECT k,tableoid::regclass,v FROM new_root ORDER BY k")
    db("INSERT INTO renamed VALUES(5,'duplicate')", "23505")
    db("ALTER TABLE new_root DETACH PARTITION renamed")
    db("DROP TABLE new_root CASCADE")
    db("SELECT * FROM renamed")


def verify_constraints(db):
    db("CREATE TABLE pk(k bigint, v int) PARTITION BY RANGE(k)")
    db("CREATE TABLE pk1 PARTITION OF pk FOR VALUES FROM(0) TO(10)")
    db("CREATE TABLE pk2(v int,k bigint)")
    db("ALTER TABLE pk ATTACH PARTITION pk2 FOR VALUES FROM(10) TO(20)")
    db("INSERT INTO pk VALUES(1,2),(11,NULL),(12,4)")
    add = "ALTER TABLE pk ADD PRIMARY KEY(k,v)"
    db(add, "23502")
    db("ALTER TABLE pk ADD UNIQUE(v)", "0A000")
    db("ALTER TABLE pk ADD PRIMARY KEY(v)", "0A000")
    check = ("SELECT attrelid::regclass,attname,attnotnull FROM pg_attribute WHERE "
             "attrelid IN ('pk'::regclass,'pk1'::regclass,'pk2'::regclass) AND attnum>0 ORDER BY 1,2")
    before = db(check)
    db("UPDATE pk SET v=3 WHERE k=11")
    db("BEGIN")
    db("SAVEPOINT s")
    db(add)
    assert db(check) != before
    db("INSERT INTO pk VALUES(11,NULL)", "23502")
    db("ROLLBACK TO s")
    assert db(check) == before
    db("ALTER TABLE pk2 ADD PRIMARY KEY(k,v)")
    original = identities(db, "'pk2_pkey'")
    db(add)
    db("COMMIT")
    assert identities(db, "'pk2_pkey'") == original
    db("ALTER TABLE pk ADD PRIMARY KEY(k)", "42P16")
    db("ALTER TABLE pk ADD CONSTRAINT pk_unique UNIQUE(k)")
    db("ALTER TABLE pk1 DROP CONSTRAINT pk1_pkey", "42P16")
    db("DROP INDEX pk_pkey", "2BP01")
    db("ALTER TABLE pk RENAME CONSTRAINT pk_pkey TO pk_main")
    db("ALTER TABLE pk1 RENAME CONSTRAINT pk1_pkey TO pk1_main")
    db("INSERT INTO pk VALUES(12,5)", "23505")
    db("ALTER TABLE pk DROP CONSTRAINT pk_unique")
    db("INSERT INTO pk VALUES(12,5)")
    db("INSERT INTO pk VALUES(12,4)", "23505")
    db("ALTER TABLE pk1 ADD UNIQUE(v)")
    db("INSERT INTO pk VALUES(3,2)", "23505")
    db.restart()
    db("INSERT INTO pk VALUES(11,3)", "23505")
    db("ALTER TABLE pk DROP CONSTRAINT pk_main")
    db("INSERT INTO pk VALUES(11,3)")
    db("INSERT INTO pk VALUES(11,NULL)", "23502")
    db("ALTER TABLE pk DROP CONSTRAINT IF EXISTS pk_main")
    db("ALTER TABLE pk1 DROP CONSTRAINT pk1_v_key")
    db("INSERT INTO pk VALUES(3,2)")
    db("SELECT k,v FROM pk ORDER BY k,v")


def family_waiters(port, *, native=False):
    """The storage grant must cover the correct post-wait membership and indexes."""
    results = {}
    with ExitStack() as stack:
        holder, waiter, observer = [stack.enter_context(closing(Connection(port))) for _ in range(3)]
        pid = waiter.query("SELECT pg_backend_pid()")[0][0]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        maintenance = ("vacuum", "analyze", "full", "fullanalyze")
        for mode in ("attach", "detach", "renamemember", "renametable"):
            if native:
                # The reference reports XX000 for these two races. Check ownership directly.
                if mode.startswith("rename"):
                    continue
                actions = ("indexrename",) if mode == "attach" else ("indexdrop",)
            elif mode.startswith("rename"):
                actions = maintenance
            else:
                actions = (*maintenance, "truncate", "drop", "index", "rename",
                           "leafdrop", "leafif", "leafunique", "leafpk", "leafindex",
                           "leafrename", "leafconstraint", "leafrenamecon", "inherited",
                           "indexdrop" if mode == "attach" else "indexrename")
            for action in actions:
                name = f"family_{mode}_{action}"
                leaf = name + "_leaf"
                holder.query(f"CREATE TABLE {name}(k bigint) PARTITION BY RANGE(k)")
                holder.query(f"CREATE TABLE {leaf}(k bigint)")
                holder.query(f"INSERT INTO {leaf} VALUES(7)")
                if action == "inherited":
                    holder.query(f"ALTER TABLE {name} ADD CONSTRAINT {name}_u UNIQUE(k)")
                if action in ("leafconstraint", "leafrenamecon", "inherited"):
                    holder.query(f"ALTER TABLE {leaf} ADD CONSTRAINT {leaf}_uq UNIQUE(k)")
                if action in ("indexdrop", "indexrename"):
                    holder.query(f"CREATE INDEX {leaf}_ix ON {leaf}(k)")
                    holder.query(f"CREATE INDEX {name}_ix ON {name}(k)")
                attach = f"ALTER TABLE {name} ATTACH PARTITION {leaf} FOR VALUES FROM(0) TO(10)"
                detach = f"ALTER TABLE {name} DETACH PARTITION {leaf}"
                if mode in ("detach", "renamemember"):
                    holder.query(attach)
                command = {"truncate": f"TRUNCATE {name}",
                           "drop": f"DROP TABLE {name}",
                           "index": f"CREATE UNIQUE INDEX {name}_u ON {name}(k)",
                           "leafdrop": f"DROP TABLE {leaf}",
                           "leafif": f"DROP TABLE IF EXISTS {leaf}",
                           "leafunique": f"ALTER TABLE {leaf} ADD UNIQUE(k)",
                           "leafpk": f"ALTER TABLE {leaf} ADD PRIMARY KEY(k)",
                           "leafindex": f"CREATE INDEX {leaf}_ix ON {leaf}(k)",
                           "leafrename": f"ALTER TABLE {leaf} RENAME TO new_{leaf}",
                           "leafconstraint": f"ALTER TABLE {leaf} DROP CONSTRAINT {leaf}_uq",
                           "leafrenamecon": f"ALTER TABLE {leaf} RENAME CONSTRAINT {leaf}_uq TO {leaf}_q",
                           "inherited": f"ALTER TABLE {leaf} DROP CONSTRAINT {leaf}_uq",
                           "indexdrop": f"DROP INDEX {leaf}_ix",
                           "indexrename": f"ALTER INDEX {leaf}_ix RENAME TO new_{leaf}_ix",
                           "vacuum": f"VACUUM {leaf}",
                           "analyze": f"ANALYZE {leaf}",
                           "full": f"VACUUM FULL {leaf}",
                           "fullanalyze": f"VACUUM FULL ANALYZE {leaf}",
                           "rename": f"ALTER TABLE {name} RENAME TO {name}_new"}[action]
                holder.query("BEGIN")
                if mode.startswith("rename"):
                    holder.query(f"ALTER TABLE {leaf} RENAME TO new_{leaf}")
                else:
                    holder.query(attach if mode == "attach" else detach)
                pending = pool.submit(waiter.observe, command)
                try:
                    wait_on_relation(observer, pid, pending, reader_held=True)
                finally:
                    holder.query("COMMIT")
                reply = pending.result(5)
                if action == "rename":
                    name += "_new"
                if action == "leafrename" or mode.startswith("rename"):
                    leaf = "new_" + leaf
                if native:
                    assert reply[0] == "rows", reply
                    assert observer.query(f"SELECT relname FROM pg_class WHERE relname='{leaf}_ix'") == []
                    links = observer.query(inheritance(f"'new_{leaf}_ix'"))
                    assert links == ([[f"new_{leaf}_ix", f"{name}_ix"]] if mode == "attach" else []), links
                write = None
                if action in ("index", "leafunique", "leafpk", "leafconstraint", "leafrenamecon", "inherited"):
                    write = observer.observe(f"INSERT INTO {leaf} VALUES(7)")
                indexes = observer.query(f"SELECT relname FROM pg_class WHERE relname IN "
                                         f"('{leaf}_ix','new_{leaf}_ix','{leaf}_q','{leaf}_uq') ORDER BY 1")
                results[mode, action] = (reply, write, indexes, observer.observe(f"SELECT k FROM {name} ORDER BY k"),
                                         observer.observe(f"SELECT k FROM {leaf} ORDER BY k"))
    return results


def same_session_ddl(port):
    """Distinguish a live executor's file ownership from its relation name."""
    from binary_values import bind, cycle, frame, parse

    results = {}
    with closing(Connection(port)) as conn:
        conn.query("CREATE TABLE family(k bigint PRIMARY KEY) PARTITION BY RANGE(k)")
        conn.query("CREATE TABLE member1 PARTITION OF family FOR VALUES FROM(0) TO(10)")
        conn.query("CREATE TABLE member2 PARTITION OF family FOR VALUES FROM(10) TO(20)")
        conn.query("INSERT INTO family VALUES(1),(2),(11)")
        for source in ("family", "member1"):
            for action in ("index", "drop", "truncate", "rename", "rename_member"):
                for phase in ("bind", "suspended", "complete"):
                    conn.query("BEGIN")
                    sql = f"SELECT * FROM {source} ORDER BY k"
                    packets = [parse(sql), bind(portal=b"s")]
                    if phase != "bind":
                        packets.append(frame(b"E", b"s\0" + int(phase == "suspended").to_bytes(4, "big")))
                    start = cycle(conn, packets, portal_control=True)
                    target = "family" if action == "rename" else "member1"
                    ddl = {"index": "CREATE INDEX by_key ON family(k)", "drop": "DROP TABLE family",
                           "truncate": "TRUNCATE family"}.get(action, f"ALTER TABLE {target} RENAME TO fresh")
                    reply = conn.observe(ddl)
                    if reply[0] == "rows":
                        assert action.startswith("rename"), (source, phase, ddl, reply)
                        conn.query(f"CREATE TABLE {target}(k bigint)")
                    end = None
                    if reply[0] == "rows" and phase != "complete":
                        end = cycle(conn, [frame(b"E", b"s\0" + bytes(4))], portal_control=True)
                    results[source, action, phase] = (start, reply, end)
                    conn.query("ROLLBACK")
        for target in ("family", "member1"):
            for sql in ("UPDATE family SET k=k+4", "UPDATE member1 SET k=k+4",
                        "INSERT INTO family VALUES(6)", "INSERT INTO member1 VALUES(6)"):
                conn.query("BEGIN")
                assert not cycle(conn, [parse(sql), bind(portal=b"d")])
                conn.query(f"ALTER TABLE {target} RENAME TO fresh")
                conn.query(f"CREATE TABLE {target}(k bigint)")
                reply = cycle(conn, [frame(b"E", b"d\0" + bytes(4))], portal_control=True)
                results[target, sql] = (reply, conn.observe("SELECT k FROM fresh ORDER BY k"),
                                        conn.observe(f"SELECT k FROM {target}"))
                conn.query("ROLLBACK")
    return results


def retained_moves(port):
    """Bind selects the sources. Execute routes moves through the original parent."""
    from binary_values import bind, cycle, frame, parse

    results = {}
    with closing(Connection(port)) as conn:
        conn.query("CREATE TABLE pmv(k bigint, value bigint) PARTITION BY RANGE(k)")
        conn.query("CREATE TABLE qmv(value bigint, k bigint) PARTITION BY RANGE(k)")
        conn.query("CREATE TABLE rmv(value bigint, k bigint) PARTITION BY RANGE(value)")
        conn.query("CREATE TABLE amv PARTITION OF pmv FOR VALUES FROM(0) TO(10)")
        conn.query("CREATE TABLE bmv PARTITION OF pmv FOR VALUES FROM(20) TO(30)")
        conn.query("CREATE TABLE cmv PARTITION OF qmv FOR VALUES FROM(10) TO(20)")
        conn.query("INSERT INTO pmv VALUES(7,1)")
        for mode in ("detached", "other", "same", "newbound"):
            for key in (5, 15, 25):
                conn.query("BEGIN")
                sql = f"UPDATE pmv SET k={key} WHERE k=7 RETURNING old.k, new.k, tableoid::regclass"
                assert not cycle(conn, [parse(sql), bind(portal=b"q")])
                conn.query("ALTER TABLE pmv DETACH PARTITION amv")
                if mode != "detached":
                    parent = "qmv" if mode == "other" else "pmv"
                    end = 20 if mode == "newbound" else 10
                    conn.query(f"ALTER TABLE {parent} ATTACH PARTITION amv FOR VALUES FROM(0) TO({end})")
                result = cycle(conn, [frame(b"E", b"q\0" + bytes(4))], portal_control=True)
                rows = [conn.observe(f"SELECT k,value FROM {name}") for name in ("pmv", "qmv", "amv")]
                results[mode, key] = result, rows
                conn.query("ROLLBACK")
        conn.query("INSERT INTO pmv VALUES(8,2)")
        for replace in (False, True):
            for returning in (False, True):
                for value in (6, 25):
                    conn.query("BEGIN")
                    sql = f"UPDATE pmv SET value={value} WHERE k>=7"
                    if returning:
                        sql += " RETURNING old.k, new.k, value, tableoid::regclass"
                    assert not cycle(conn, [parse(sql), bind(portal=b"q")])
                    conn.query("ALTER TABLE pmv DETACH PARTITION amv")
                    conn.query("ALTER TABLE rmv ATTACH PARTITION amv FOR VALUES FROM(0) TO(10)")
                    if replace:
                        conn.query("CREATE TABLE dmv PARTITION OF pmv FOR VALUES FROM(0) TO(10)")
                    result = cycle(conn, [frame(b"E", b"q\0" + bytes(4))], portal_control=True)
                    rows = [conn.observe(f"SELECT k,value FROM {name} ORDER BY k") for name in ("pmv", "rmv")]
                    results["other-key", replace, returning, value] = result, rows
                    conn.query("ROLLBACK")
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    with c_server(args.postgres_bin.resolve()) as port, closing(Connection(port)) as reference:
        with owned_server() as server, closing(Pair(server, reference)) as db:
            verify_mapped(db)
            verify_rejections(db)
            verify_storage(db)
            verify_indexes(db)
            verify_renames(db)
            verify_constraints(db)
            verify_temporal_copy(db)
            for test in (same_session, attach_waiters, competing_parent_indexes, retained_scans,
                         family_waiters, same_session_ddl, retained_moves):
                expected = test(port)
                actual = test(server.port)
                for key, result in expected.items():
                    assert result == actual[key], (test.__name__, key, result, actual[key])
                print(f"PASS {len(expected)} paired schedules for {test.__name__}")
            direct = family_waiters(server.port, native=True)
            assert len(direct) == 2, direct
            print(f"PASS {len(direct)} native index ownership schedules")
            print(f"PASS {db.count} paired partition lifecycle statements")


if __name__ == "__main__":
    main()
