"""Crash cuts, physical replay and logical copy for native candidate indexes."""

import argparse
from contextlib import closing
from pathlib import Path
import runpy
import subprocess

from partitioning import Connection, fixture, owned_server, wait_for
from lossy_indexes import access_path


recovery = runpy.run_path(str(Path(__file__).with_name("partition-recovery.py")))
GIN = "CREATE INDEX events_gin ON events USING gin(body jsonb_ops)"
PROBE = "SELECT id FROM events WHERE body ? 'sentinel'"
COUNT = "SELECT count(*) FROM events"


def seed(db, *, primary=False):
    key = "PRIMARY KEY" if primary else ""
    db.query(f"CREATE TABLE events (id int {key}, body jsonb) WITH (autovacuum_enabled=false)")
    db.query("""INSERT INTO events SELECT i,'{"regular":1}'::jsonb FROM generate_series(1,4000) s(i)""")
    db.query("""INSERT INTO events VALUES(4001,'{"sentinel":true}')""")


def index_state(db, name):
    return db.query("SELECT c.relam,i.indclass::text,i.indisvalid,i.indisready,i.indislive "
                    "FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid "
                    f"WHERE c.relname='{name}'")


def check_gin(db, ids=(4001,), count=4001, name="events_gin"):
    state = index_state(db, name)
    assert state == [["2742", "10091", "t", "t", "t"]], state
    access_path(db, PROBE, name)
    expected = sorted([[str(i)] for i in ids])
    assert sorted(db.query(PROBE)) == expected, ids
    assert db.query(COUNT) == [[str(count)]], count
    # Change the expression so neither comparison is a simple column probe.
    heap = "SELECT id FROM events WHERE (body ? 'sentinel') OR id=-99999"
    access_path(db, heap)
    assert sorted(db.query(heap)) == expected


def crash(server, db, point, statement, verify):
    fixture["crash_during_statement"](server, db, point, statement)
    for attempt in range(2):
        server.start()
        with closing(Connection(server.port)) as recovered:
            verify(recovered)
        if not attempt:
            server.stop(immediate=True)
    print(f"PASS {point} with two restarts", flush=True)


def gin_crashes():
    def absent(db):
        assert not index_state(db, "events_gin")
        assert db.query(PROBE) == [["4001"]]
        assert db.query(COUNT) == [["4001"]]

    def survived_split(db):
        check_gin(db)
        # Reopen the very posting list or tree that split. The sentinel
        # alone would not reveal a lost downlink in the "regular" tree.
        for key, last in (("regular", 4000), ("promote", 20), ("key5000", 0), ("key5749", 0)):
            query = f"SELECT id FROM events WHERE body ? '{key}'"
            access_path(db, query, "events_gin")
            assert sorted(int(row[0]) for row in db.query(query)) == list(range(1, last + 1)), key

    with owned_server() as server:
        with closing(Connection(server.port)) as db:
            seed(db)
            db.query("""UPDATE events SET body='{"regular":1,"promote":true}' WHERE id<=20""")
            db.query("CHECKPOINT")
            crash(server, db, "after-ordinary-index-build", GIN, absent)

        # A detached failed build must not obstruct reuse of the SQL name.
        for point, check in (("after-page-images", absent),
                             ("after-catalog-transaction-wal-flush", check_gin)):
            with closing(Connection(server.port)) as db:
                db.query("BEGIN")
                db.query(GIN)
                crash(server, db, point, "COMMIT", check)

        new_keys = ",".join(f"""({i},'{{"key{i}":1}}')""" for i in range(5000, 5750))
        for point, rows in (
                ("gin-entry-split", "VALUES " + new_keys),
                ("gin-posting-promotion", """SELECT i,'{"promote":1}'::jsonb FROM generate_series(5000,5099) s(i)"""),
                ("gin-posting-split", """SELECT i,'{"regular":1}'::jsonb FROM generate_series(5000,7099) s(i)""")):
            with closing(Connection(server.port)) as db:
                crash(server, db, point, "INSERT INTO events " + rows, survived_split)

        def committed(db):
            check_gin(db, (3800, 4001, 9000), 4002)
            query = "SELECT count(*) FROM events WHERE body ? 'regular'"
            access_path(db, query, "events_gin")
            assert db.query(query) == [["3999"]]

        for point, check in (("after-page-images", check_gin), ("after-wal-flush", committed)):
            with closing(Connection(server.port)) as db:
                db.query("BEGIN")
                db.query("""UPDATE events SET body='{"sentinel":2}' WHERE id=3800""")
                db.query("""INSERT INTO events VALUES(9000,'{"sentinel":3}')""")
                crash(server, db, point, "COMMIT", check)

        def pruned(db):
            check_gin(db, (3800, 4001), 2001)
            assert db.query("SELECT count(*) FROM events WHERE body ? 'regular'") == [["1999"]]

        with closing(Connection(server.port)) as db:
            db.query("DELETE FROM events WHERE id<=2000 OR id=9000")
        for point in ("after-vacuum-dead-tids", "after-vacuum-index-cleanup", "after-vacuum-indexes-before-reuse"):
            with closing(Connection(server.port)) as db:
                crash(server, db, point, "VACUUM events", pruned)
        with closing(Connection(server.port)) as db:
            db.query("VACUUM events")
            db.query("""INSERT INTO events SELECT i,'{"sentinel":42}'::jsonb FROM generate_series(1,2000) s(i)""")
            db.query("CHECKPOINT")
        server.stop(immediate=True)
        server.start()
        with closing(Connection(server.port)) as db:
            check_gin(db, [*range(1, 2001), 3800, 4001])
        print("PASS GIN reuse of pruned slots after crash", flush=True)


def replay_changes(source, standby, change):
    """Apply one complete transaction and crash the native replica in redo."""
    for server in (source, standby):
        hooks = fixture["LISP"] / "t/physical-replay-native.lisp"
        server.control(f'(load "{hooks}")')
    standby.control("(physical-recovery-enable-streaming)")
    with closing(Connection(standby.port)) as reader:
        assert reader.query("SELECT pg_is_in_recovery()") == [["t"]]
        [[cursor]] = reader.query("SELECT pg_last_wal_replay_lsn()::text")
    change()
    frames = source.root / "events.bin"
    source.control(f'(physical-test-export-wal (parse-replication-lsn "{cursor}") "{frames}")')
    standby.control(f'(physical-test-receive-file "{frames}")')
    recovery["crash_replay"](standby)


def gin_physical():
    with owned_server() as source, closing(Connection(source.port)) as writer:
        seed(writer)
        writer.query(GIN)
        with recovery["backup"](source, "gin_base") as standby:
            with closing(Connection(standby.port)) as reader:
                check_gin(reader)

            def change():
                writer.query("BEGIN")
                writer.query("""INSERT INTO events SELECT i,'{"sentinel":2}'::jsonb
                                FROM generate_series(5000,7300) s(i)""")
                writer.query("""UPDATE events SET body='{"regular":4}' WHERE id=4001""")
                writer.query("COMMIT")

            replay_changes(source, standby, change)
            with closing(Connection(standby.port)) as reader:
                assert reader.query("SELECT pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn()") == [["t"]]
                check_gin(reader, range(5000, 7301), 6302)
                reader.query("CHECKPOINT")
            standby.stop(immediate=True)
            standby.start()
            with closing(Connection(standby.port)) as reader:
                check_gin(reader, range(5000, 7301), 6302)
        print("PASS GIN physical backup, redo crash, restartpoint and restart", flush=True)


def logical_copy(source, target, verify):
    """Use the actual extension worker, including its initial schema bootstrap."""
    command = [str(fixture["LISP"] / "pg-lisp-subscribe"), "--slot", "events_slot",
               "--source-port", str(source.port), "--target-port", str(target.port),
               "--table", "events"]
    with (source.root / "worker.log").open("wb") as log, \
            subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT) as worker, \
            closing(Connection(target.port)) as reader:
        def until(query, rows):
            wait_for(query, lambda: worker.poll() is not None or
                     reader.observe(query)[2:3] == (rows,), timeout=40)
            assert worker.poll() is None, (source.root / "worker.log").read_text()[-2000:]

        try:
            until(COUNT, [["4001"]])
            verify(reader, until)
        finally:
            if worker.poll() is None:
                worker.terminate()
            worker.wait(timeout=10)


def gin_logical():
    with owned_server() as source, owned_server() as target, closing(Connection(source.port)) as writer:
        seed(writer, primary=True)
        writer.query(GIN)

        def verify(reader, until):
            check_gin(reader)
            writer.query("DROP INDEX events_gin")
            writer.query("CREATE INDEX streamed_gin ON events USING gin(body)")
            writer.query("""INSERT INTO events VALUES(5000,'{"sentinel":2}')""")
            until(COUNT, [["4002"]])
            assert not index_state(reader, "events_gin")
            check_gin(reader, (4001, 5000), 4002, "streamed_gin")

        logical_copy(source, target, verify)
        target.stop(immediate=True)
        target.start()
        with closing(Connection(target.port)) as reader:
            check_gin(reader, (4001, 5000), 4002, "streamed_gin")
    print("PASS GIN logical clone, streamed DROP/CREATE, insert and restart", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cases", nargs="*")
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    cases = {"gin-crashes": gin_crashes, "gin-physical": gin_physical, "gin-logical": gin_logical}
    for selected in args.cases or cases:
        if selected not in cases:
            parser.error(f"choose from {', '.join(cases)}")
        cases[selected]()


if __name__ == "__main__":
    main()
