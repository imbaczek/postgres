"""Crash cuts around one batched parent and leaf ANALYZE catalog image."""

from contextlib import closing
import random
import string

from partitioning import Connection, fixture, owned_server


STATS = ("SELECT relname, reltuples FROM pg_class "
         "WHERE relname IN ('ledger','early','late') ORDER BY relname")
ROWS = "SELECT count(*) FROM ledger"


def inspect(server):
    with closing(Connection(server.port)) as db:
        return db.query(STATS), db.query(ROWS)


def estimates(rows):
    return {name: round(float(value)) for name, value in rows}


def freeze_inspect(server):
    with closing(Connection(server.port)) as db:
        horizons = db.query(
            "SELECT relname, relfrozenxid FROM pg_class WHERE oid IN "
            "('freeze_leaf'::regclass, "
            "(SELECT reltoastrelid FROM pg_class WHERE relname='freeze_leaf')) "
            "ORDER BY relname")
        return horizons, db.query("SELECT k, v FROM freeze_parent ORDER BY k")


def churn(db):
    for value in range(8):
        db.query(f"INSERT INTO freeze_churn VALUES({value})")


def twice(server, expected, inspector=inspect):
    for attempt in range(2):
        actual = inspector(server)
        assert actual == expected, (actual, expected)
        if not attempt:
            server.stop(immediate=True)
            server.start()


def main():
    if not __debug__:
        raise RuntimeError("checks require Python assertions")
    with owned_server() as server:
        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE ledger (k bigint, payload text) PARTITION BY RANGE (k)")
            db.query("CREATE TABLE early PARTITION OF ledger FOR VALUES FROM (0) TO (100)")
            db.query("CREATE TABLE late PARTITION OF ledger FOR VALUES FROM (100) TO (200)")
            db.query("INSERT INTO ledger SELECT g, 'first' FROM generate_series(0,49) g")
            db.query("INSERT INTO ledger SELECT g, 'second' FROM generate_series(100,149) g")
            db.query("ANALYZE ledger")
        baseline = inspect(server)
        assert baseline[1] == [["100"]], baseline
        assert estimates(baseline[0]) == {"early": 50, "late": 50, "ledger": 100}

        with closing(Connection(server.port)) as db:
            db.query("INSERT INTO ledger SELECT g, 'third' FROM generate_series(50,74) g")
            fixture["crash_during_statement"](
                server, db, "before-manual-maintenance-catalog-save", "ANALYZE ledger")
        server.start()
        twice(server, (baseline[0], [["125"]]))
        print("PASS pre-save crash retained old parent and leaf estimates", flush=True)

        with closing(Connection(server.port)) as db:
            db.query("INSERT INTO ledger SELECT g, 'fourth' FROM generate_series(150,174) g")
            fixture["crash_during_statement"](
                server, db, "after-catalog-wal-flush", "ANALYZE ledger")
        server.start()
        committed = inspect(server)
        assert committed[1] == [["150"]], committed
        assert estimates(committed[0]) == {"early": 75, "late": 75, "ledger": 150}
        twice(server, committed)
        print("PASS post-flush crash replayed one parent and leaf catalog image", flush=True)

        payload = "".join(random.Random(4711).choices(string.ascii_letters + string.digits, k=6000))
        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE freeze_parent(k bigint, v text) PARTITION BY RANGE(k)")
            db.query("CREATE TABLE freeze_leaf PARTITION OF freeze_parent FOR VALUES FROM(0) TO(100)")
            db.query(f"INSERT INTO freeze_parent VALUES(1,'{payload}')")
            db.query("CREATE TABLE freeze_churn(k bigint)")
            toast_size = db.query(
                "SELECT pg_relation_size((SELECT reltoastrelid FROM pg_class "
                "WHERE relname='freeze_leaf'))")
            assert int(toast_size[0][0]) > 0, toast_size
        baseline_freeze = freeze_inspect(server)
        assert len(baseline_freeze[0]) == 2, baseline_freeze
        assert baseline_freeze[1] == [["1", payload]], baseline_freeze

        with closing(Connection(server.port)) as db:
            churn(db)
            fixture["crash_during_statement"](
                server, db, "before-manual-maintenance-catalog-save",
                "VACUUM (FREEZE) freeze_parent")
        server.start()
        twice(server, baseline_freeze, freeze_inspect)
        print("PASS pre-save VACUUM crash retained heap and TOAST horizons", flush=True)

        with closing(Connection(server.port)) as db:
            churn(db)
            fixture["crash_during_statement"](
                server, db, "after-catalog-wal-flush",
                "VACUUM (FREEZE) freeze_parent")
        server.start()
        advanced_freeze = freeze_inspect(server)
        old_horizons = {name: int(xid) for name, xid in baseline_freeze[0]}
        new_horizons = {name: int(xid) for name, xid in advanced_freeze[0]}
        assert old_horizons.keys() == new_horizons.keys(), (old_horizons, new_horizons)
        assert all(new_horizons[name] > old for name, old in old_horizons.items()), (
            old_horizons, new_horizons)
        assert advanced_freeze[1] == baseline_freeze[1], advanced_freeze
        twice(server, advanced_freeze, freeze_inspect)
        print("PASS post-flush VACUUM replayed heap and TOAST horizons with data", flush=True)


if __name__ == "__main__":
    main()
