"""Paired RANGE SQL, catalog, and transaction tests on two disposable clusters."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing, contextmanager
from pathlib import Path
import runpy
import shutil


HERE = Path(__file__).resolve().parent
fixture = runpy.run_path(str(HERE / "command-complete.py"))
c_server = runpy.run_path(str(HERE / "view-performance.py"))["c_server"]
wait_for = runpy.run_path(str(HERE / "concurrent-index-ddl.py"))["wait_for"]
Connection = fixture["Connection"]
OwnedLisp = fixture["OwnedLisp"]


@contextmanager
def owned_server():
    server = OwnedLisp()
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
        "ALTER INDEX events_pkey RENAME TO bogus",
        "ALTER INDEX march_pkey RENAME TO bogus",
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


def verify_precision(db):
    for suffix, kind in (("t", "timestamp"), ("z", "timestamptz")):
        db(f"CREATE TABLE rounded_{suffix}(k {kind}(0)) PARTITION BY RANGE(k)")
        db(f"CREATE TABLE seconds_{suffix} PARTITION OF rounded_{suffix} "
           f"FOR VALUES FROM ('2000-01-01 00:00:00.4') TO ({kind} '2000-01-01 00:00:01.4')")
        db(f"INSERT INTO seconds_{suffix} VALUES ('2000-01-01') RETURNING *")
        db(f"INSERT INTO seconds_{suffix} VALUES ('2000-01-01 00:00:01')", "23514")
        db(f"CREATE TABLE empty_{suffix} PARTITION OF rounded_{suffix} "
           "FOR VALUES FROM ('2000-01-01 00:00:01.5') TO ('2000-01-01 00:00:02.49')", "42P17")


def wait_on_relation(observer, pid, future):
    def waiting():
        assert not future.done(), future.result()
        return observer.query("SELECT wait_event_type,wait_event FROM pg_stat_activity "
                              f"WHERE pid={pid}") == [["Lock", "relation"]]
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
            verify_catalog(db)
            verify_unsupported_operations(db)
            for target in (port, server.port):
                verify_creation_locking(target)
            print("PASS four CREATE races on each engine")
            print(f"PASS {db.count} paired partition statements including restart")


if __name__ == "__main__":
    main()
