"""Revalidate the parent ANALYZE leaf set after concurrent membership DDL."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing

from partitioning import Connection, fixture, owned_server


POINT = "after-partition-analyze-capture"


def parent_rows(connection):
    result = connection.query("SELECT reltuples FROM pg_class WHERE relname='ledger'")
    return round(float(result[0][0]))


def race(server, pool, ddl, expected):
    marker = server.data / "pg_wal" / f"test-paused-{POINT}"
    resume = server.data / "pg_wal" / f"test-resume-{POINT}"
    marker.unlink(missing_ok=True)
    resume.unlink(missing_ok=True)
    with closing(Connection(server.port)) as analyzer, closing(Connection(server.port)) as writer:
        server.control(f'(setf pg::*wal-test-pause-at* "{POINT}")')
        pending = pool.submit(analyzer.observe, "ANALYZE ledger")
        try:
            fixture["wait_for_file"](marker, server.process)
            result = writer.observe(ddl)
            assert result == ("rows", [], [], ["ALTER TABLE"]), result
        finally:
            server.control("(setf pg::*wal-test-pause-at* nil)")
            resume.touch()
        assert pending.result(10) == ("rows", [], [], ["ANALYZE"])
        assert parent_rows(writer) == expected, (ddl, parent_rows(writer), expected)
    print(f"PASS ANALYZE revalidated after {ddl}", flush=True)


def batch_flush_race(server, pool, sql, concurrent_sql, check):
    point = "before-manual-maintenance-batch-flush"
    marker = server.data / "pg_wal" / f"test-paused-{point}"
    resume = server.data / "pg_wal" / f"test-resume-{point}"
    marker.unlink(missing_ok=True)
    resume.unlink(missing_ok=True)
    with closing(Connection(server.port)) as analyzer, closing(Connection(server.port)) as writer:
        server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
        pending = pool.submit(analyzer.observe, sql)
        try:
            fixture["wait_for_file"](marker, server.process)
            writer.query(concurrent_sql)
        finally:
            server.control("(setf pg::*wal-test-pause-at* nil)")
            resume.touch()
        assert pending.result(10) == ("rows", [], [], ["ANALYZE"])
        check(writer)
    print(f"PASS deferred ANALYZE guarded after {concurrent_sql}", flush=True)


def freeze_horizons(db):
    return db.query(
        "SELECT relname, relfrozenxid FROM pg_class WHERE oid IN "
        "('freeze_leaf'::regclass, "
        "(SELECT reltoastrelid FROM pg_class WHERE relname='freeze_leaf')) "
        "ORDER BY relname")


def freeze_guard_race(server, pool):
    point = "before-manual-maintenance-batch-flush"
    marker = server.data / "pg_wal" / f"test-paused-{point}"
    resume = server.data / "pg_wal" / f"test-resume-{point}"
    marker.unlink(missing_ok=True)
    resume.unlink(missing_ok=True)
    with closing(Connection(server.port)) as vacuum, closing(Connection(server.port)) as writer:
        old = freeze_horizons(writer)
        assert len(old) == 2, old
        server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
        pending = pool.submit(vacuum.observe, "VACUUM (FREEZE) freeze_parent")
        try:
            fixture["wait_for_file"](marker, server.process)
            writer.query("TRUNCATE freeze_leaf")
            replacement = freeze_horizons(writer)
            assert len(replacement) == 2, (old, replacement)
        finally:
            server.control("(setf pg::*wal-test-pause-at* nil)")
            resume.touch()
        result = pending.result(10)
        assert result == ("rows", [], [], ["VACUUM"]), result
        assert freeze_horizons(writer) == replacement
        writer.query("VACUUM (FREEZE) freeze_parent")
        advanced = freeze_horizons(writer)
        old_horizons = {name: int(xid) for name, xid in replacement}
        new_horizons = {name: int(xid) for name, xid in advanced}
        assert old_horizons.keys() == new_horizons.keys(), (replacement, advanced)
        assert all(new_horizons[name] > old for name, old in old_horizons.items()), (
            replacement, advanced)
    print("PASS deferred VACUUM kept replacement heap and TOAST horizons", flush=True)


def main():
    if not __debug__:
        raise RuntimeError("checks require Python assertions")
    with owned_server() as server, ThreadPoolExecutor(max_workers=1) as pool:
        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE ledger(k bigint) PARTITION BY RANGE(k)")
            db.query("CREATE TABLE low PARTITION OF ledger FOR VALUES FROM(0) TO(100)")
            db.query("CREATE TABLE high(k bigint)")
            db.query("INSERT INTO ledger SELECT g FROM generate_series(0,49) g")
            db.query("INSERT INTO high SELECT g FROM generate_series(100,124) g")
        race(server, pool,
             "ALTER TABLE ledger ATTACH PARTITION high FOR VALUES FROM(100) TO(200)", 75)
        race(server, pool, "ALTER TABLE ledger DETACH PARTITION low", 25)

        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE sampled(k bigint) PARTITION BY RANGE(k)")
            db.query("CREATE TABLE sampled_leaf PARTITION OF sampled FOR VALUES FROM(0) TO(200)")
            db.query("INSERT INTO sampled SELECT g FROM generate_series(0,49) g")
            db.query("ANALYZE ONLY sampled")
            db.query("INSERT INTO sampled SELECT g FROM generate_series(50,99) g")
        batch_flush_race(
            server, pool, "ANALYZE ONLY sampled", "TRUNCATE sampled_leaf",
            lambda db: assert_parent_rows(db, "sampled", 50))

        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE counted(k bigint) PARTITION BY RANGE(k)")
            db.query("CREATE TABLE counted_leaf PARTITION OF counted FOR VALUES FROM(0) TO(200)")
            db.query("INSERT INTO counted SELECT g FROM generate_series(0,49) g")
        batch_flush_race(
            server, pool, "ANALYZE counted", "INSERT INTO counted VALUES(50)",
            lambda db: assert_modifications(db, "counted_leaf", 1))

        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE freeze_parent(k bigint, v text) PARTITION BY RANGE(k)")
            db.query("CREATE TABLE freeze_leaf PARTITION OF freeze_parent FOR VALUES FROM(0) TO(100)")
            db.query("INSERT INTO freeze_parent VALUES(1,'short')")
            db.query("CREATE TABLE freeze_churn(k bigint)")
            for value in range(8):
                db.query(f"INSERT INTO freeze_churn VALUES({value})")
        freeze_guard_race(server, pool)


def assert_modifications(db, name, expected):
    rows = db.query(
        f"SELECT n_mod_since_analyze FROM pg_stat_all_tables WHERE relname='{name}'")
    assert int(rows[0][0]) == expected, (name, rows, expected)


def assert_parent_rows(db, name, expected):
    rows = db.query(f"SELECT reltuples FROM pg_class WHERE relname='{name}'")
    assert round(float(rows[0][0])) == expected, (name, rows, expected)
    counts = db.query(
        f"SELECT analyze_count FROM pg_stat_all_tables WHERE relname='{name}'")
    assert int(counts[0][0]) == 1, (name, counts)


if __name__ == "__main__":
    main()
