"""Crash CREATE and DROP DATABASE before save and after their durable catalog terminal."""

from contextlib import closing

from index_recovery import crash, recovery
from interop.parking_wire import RawConnection
from partitioning import Connection, owned_server


LOOKUP = "SELECT oid FROM pg_database WHERE datname='victim'"
BEFORE = "before-database-catalog-save"
AFTER = "after-catalog-wal-flush"


def exercise():
    with owned_server((("autovacuum", "off"),)) as server:
        with closing(Connection(server.port)) as source:
            source.query("CREATE TABLE kept (k int PRIMARY KEY)")
            source.query("INSERT INTO kept VALUES(11)")
            source.query("CHECKPOINT")
        survivor_files = recovery["fork_names"](server)
        assert len(survivor_files) >= 2
        identities = set()

        def verify(admin, exists, forks, expected_rows=None):
            rows = admin.query(LOOKUP)
            assert len(rows) == int(exists), rows
            if exists:
                identities.add(rows[0][0])
                assert len(identities) == 1, identities
            assert admin.query("SELECT k FROM kept WHERE k=11") == [["11"]]
            actual = recovery["fork_names"](server)
            assert actual == forks, (actual - forks, forks - actual)
            if expected_rows is not None:
                with closing(RawConnection(server.port, database="victim")) as other:
                    assert other.query("SELECT k,v FROM events ORDER BY k") == expected_rows

        statement = "CREATE DATABASE victim"
        for point, visible in ((BEFORE, False), (AFTER, True)):
            with closing(Connection(server.port)) as admin:
                crash(server, admin, point, statement, lambda db: verify(db, visible, survivor_files))
        payload = "0123456789abcdefgh" * 300
        rows = [["1", "left"], ["2", payload]]
        with closing(RawConnection(server.port, database="victim")) as db:
            db.query("CREATE TABLE events(k int PRIMARY KEY, v text)")
            db.query(f"INSERT INTO events VALUES (1,'left'),(2,'{payload}')")
            db.query("VACUUM events")
            db.query("CHECKPOINT")
        all_files = recovery["fork_names"](server)
        # Heap, primary index, TOAST heap and TOAST index all have storage.
        victim_nodes = [name for name in all_files - survivor_files if name.isdecimal()]
        assert len(victim_nodes) == 4, (victim_nodes, all_files)
        with closing(Connection(server.port)) as admin:
            crash(server, admin, BEFORE, "DROP DATABASE victim", lambda db: verify(db, True, all_files, rows))
        with closing(Connection(server.port)) as admin:
            crash(server, admin, AFTER, "DROP DATABASE victim", lambda db: verify(db, False, survivor_files))
        with closing(Connection(server.port)) as admin:
            admin.query(statement)
            [[new_oid]] = admin.query(LOOKUP)
            assert new_oid not in identities
        with closing(RawConnection(server.port, database="victim")) as db:
            assert db.query("SELECT relname FROM pg_class WHERE relname='events'") == []
        print("database-recovery: CREATE, DROP, unaffected storage and reuse PASS", flush=True)


if __name__ == "__main__":
    exercise()
