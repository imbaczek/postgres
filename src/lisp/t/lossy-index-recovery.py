"""Crash cuts, physical replay and logical copy for native candidate indexes."""

import argparse
from contextlib import closing
from pathlib import Path
import runpy
import subprocess

from partitioning import Connection, fixture, owned_server, wait_for
from lossy_indexes import access_path


recovery = runpy.run_path(str(Path(__file__).with_name("partition-recovery.py")))
COUNT = "SELECT count(*) FROM events"


class GinCase:
    """Use the same WAL cuts, target TIDs and post-recovery checks for both classes."""

    def __init__(self, trigram=False):
        self.trigram = trigram
        self.column = 'varchar(127) COLLATE "C"' if trigram else "jsonb"
        self.opclass = "gin_trgm_ops" if trigram else "jsonb_ops"
        self.oid = "16017" if trigram else "10091"
        self.create = f"CREATE INDEX events_gin ON events USING gin(body {self.opclass})"
        self.sentinel = "zqx" if trigram else "sentinel"
        self.probe = "SELECT id FROM events WHERE " + self.has(self.sentinel)

    def value(self, key, version=1):
        if self.trigram:
            return f"'{key} {version}'"
        return f"""'{{"{key}":{version}}}'::jsonb"""

    def has(self, key):
        return f"body LIKE '%{key}%'" if self.trigram else f"body ? '{key}'"

    def seed(self, db, *, primary=False):
        key = "PRIMARY KEY" if primary else ""
        db.query(f"CREATE TABLE events (id int {key}, body {self.column}) WITH (autovacuum_enabled=false)")
        db.query(f"INSERT INTO events SELECT i,{self.value('regular')} FROM generate_series(1,4000) s(i)")
        db.query(f"INSERT INTO events VALUES(4001,{self.value(self.sentinel,'true')})")

    def check(self, db, ids=(4001,), count=4001, name="events_gin"):
        state = index_state(db, name)
        assert state == [["2742", self.oid, "t", "t", "t"]], state
        access_path(db, self.probe, name)
        expected = sorted([[str(i)] for i in ids])
        assert sorted(db.query(self.probe)) == expected, ids
        assert db.query(COUNT) == [[str(count)]], count
        if self.trigram:
            query = "SELECT id FROM events WHERE body % 'zqx'"
            access_path(db, query, name)
            assert sorted(db.query(query)) == expected, ids
        # The unindexed OR arm forces a heap recheck independent of GIN.
        heap = self.probe + " OR id=-99999"
        access_path(db, heap)
        assert sorted(db.query(heap)) == expected


JSONB = GinCase()
TRIGRAM = GinCase(trigram=True)


def index_state(db, name):
    return db.query("SELECT c.relam,i.indclass::text,i.indisvalid,i.indisready,i.indislive "
                    "FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid "
                    f"WHERE c.relname='{name}'")


def crash(server, db, point, statement, verify):
    fixture["crash_during_statement"](server, db, point, statement)
    for attempt in range(2):
        server.start()
        with closing(Connection(server.port)) as recovered:
            verify(recovered)
        if not attempt:
            server.stop(immediate=True)
    print(f"PASS {point} with two restarts", flush=True)


def gin_crashes(case=JSONB):
    def absent(db):
        assert not index_state(db, "events_gin")
        assert db.query(case.probe) == [["4001"]]
        assert db.query(COUNT) == [["4001"]]

    def survived_split(db):
        case.check(db)
        # Reopen the very posting list or tree that split. The sentinel
        # alone would not reveal a lost downlink in the "regular" tree.
        for key, last in (("regular", 4000), ("promote", 20), ("key5000", 0), ("key5749", 0)):
            query = f"SELECT id FROM events WHERE {case.has(key)}"
            access_path(db, query, "events_gin")
            assert sorted(int(row[0]) for row in db.query(query)) == list(range(1, last + 1)), key

    with owned_server() as server:
        with closing(Connection(server.port)) as db:
            case.seed(db)
            initial = "'regular promote'" if case.trigram else """'{"regular":1,"promote":true}'"""
            db.query(f"UPDATE events SET body={initial} WHERE id<=20")
            db.query("CHECKPOINT")
            crash(server, db, "after-ordinary-index-build", case.create, absent)

        # A detached failed build must not obstruct reuse of the SQL name.
        for point, check in (("after-page-images", absent),
                             ("after-catalog-transaction-wal-flush", case.check)):
            with closing(Connection(server.port)) as db:
                db.query("BEGIN")
                db.query(case.create)
                crash(server, db, point, "COMMIT", check)

        new_keys = ",".join(f"({i},{case.value('key'+str(i))})" for i in range(5000, 5750))
        for point, rows in (
                ("gin-entry-split", "VALUES " + new_keys),
                ("gin-posting-promotion", f"SELECT i,{case.value('promote')} FROM generate_series(5000,5299) s(i)"),
                ("gin-posting-split", f"SELECT i,{case.value('regular')} FROM generate_series(5000,7099) s(i)")):
            with closing(Connection(server.port)) as db:
                crash(server, db, point, "INSERT INTO events " + rows, survived_split)

        def committed(db):
            case.check(db, (3800, 4001, 9000), 4002)
            query = "SELECT count(*) FROM events WHERE " + case.has("regular")
            access_path(db, query, "events_gin")
            assert db.query(query) == [["3999"]]

        for point, check in (("after-page-images", case.check), ("after-wal-flush", committed)):
            with closing(Connection(server.port)) as db:
                db.query("BEGIN")
                db.query(f"UPDATE events SET body={case.value(case.sentinel, 2)} WHERE id=3800")
                db.query(f"INSERT INTO events VALUES(9000,{case.value(case.sentinel, 3)})")
                crash(server, db, point, "COMMIT", check)

        def pruned(db):
            case.check(db, (3800, 4001), 2001)
            assert db.query("SELECT count(*) FROM events WHERE " + case.has("regular")) == [["1999"]]

        with closing(Connection(server.port)) as db:
            db.query("DELETE FROM events WHERE id<=2000 OR id=9000")
        for point in ("after-vacuum-dead-tids", "after-vacuum-index-cleanup", "after-vacuum-indexes-before-reuse"):
            with closing(Connection(server.port)) as db:
                crash(server, db, point, "VACUUM events", pruned)
        with closing(Connection(server.port)) as db:
            db.query("VACUUM events")
            db.query(f"INSERT INTO events SELECT i,{case.value(case.sentinel, 42)} FROM generate_series(1,2000) s(i)")
            db.query("CHECKPOINT")
        server.stop(immediate=True)
        server.start()
        with closing(Connection(server.port)) as db:
            case.check(db, [*range(1, 2001), 3800, 4001])
        print(f"PASS {case.opclass} reuse of pruned slots after crash", flush=True)


BRIN = "CREATE INDEX events_brin ON events USING brin(v int4_minmax_ops) WITH (pages_per_range=2)"
BRIN_PROBE = "SELECT id FROM events WHERE v<0"


def seed_brin(db, *, primary=False):
    key = "PRIMARY KEY" if primary else ""
    db.query(f"CREATE TABLE events (id int {key}, v int) WITH (autovacuum_enabled=false)")
    db.query("INSERT INTO events SELECT i,i FROM generate_series(1,4000) s(i)")
    db.query("INSERT INTO events VALUES(4001,-9000)")
    db.query("ANALYZE events")


def check_brin(db, ids=(4001,), count=4001, name="events_brin", null_ids=()):
    state = index_state(db, name)
    assert state == [["3580", "10105", "t", "t", "t"]], state
    definition = db.query(f"SELECT pg_get_indexdef('{name}'::regclass)")[0][0]
    assert "USING brin" in definition and "pages_per_range='2'" in definition, definition
    for where, keys in (("v<0", ids), ("v IS NULL", null_ids)):
        query = f"SELECT id FROM events WHERE {where}"
        access_path(db, query, name)
        expected = sorted([[str(i)] for i in keys])
        actual = sorted(db.query(query))
        assert actual == expected, (query, expected, actual)
        heap = query + " OR id=-99999"
        access_path(db, heap)
        assert sorted(db.query(heap)) == expected, heap
    assert db.query(COUNT) == [[str(count)]], count


def check_brin_slot(server, db, block, expected):
    server.control(f'(load "{fixture["LISP"]}/t/lossy-index-measurement.lisp")')
    node = int(db.query("SELECT relfilenode FROM pg_class WHERE relname='events_brin'")[0][0])
    result = server.control(f"(inspect-brin-range {node} 10105 2 {block // 2})")
    assert expected + "\n" in result, result


def brin_crashes():
    def absent(db):
        assert not index_state(db, "events_brin")
        assert db.query(BRIN_PROBE) == [["4001"]]
        assert db.query(COUNT) == [["4001"]]

    def widened(db):
        check_brin(db, (4001, 4002), 4003, null_ids=(4003,))

    insert = "INSERT INTO events VALUES(4002,-20000),(4003,NULL)"
    with owned_server() as server:
        with closing(Connection(server.port)) as db:
            seed_brin(db)
            db.query("CHECKPOINT")
            crash(server, db, "after-ordinary-index-build", BRIN, absent)
        for point, check in (("after-page-images", absent),
                             ("after-catalog-transaction-wal-flush", check_brin)):
            with closing(Connection(server.port)) as db:
                db.query("BEGIN")
                db.query(BRIN)
                crash(server, db, point, "COMMIT", check)
        for point in ("brin-before-widening", "brin-after-widening"):
            with closing(Connection(server.port)) as db:
                crash(server, db, point, insert, check_brin)
        for point, check in (("before-terminal-append", check_brin), ("after-wal-flush", widened)):
            with closing(Connection(server.port)) as db:
                db.query("BEGIN")
                db.query(insert)
                crash(server, db, point, "COMMIT", check)

        with closing(Connection(server.port)) as db:
            tail = int(db.query("SELECT pg_relation_size('events')/8192")[0][0]) - 1
            remove = f"SELECT brin_desummarize_range('events_brin',{tail})"
            summarize = f"SELECT brin_summarize_range('events_brin',{tail})"
            assert db.query(summarize) == [["0"]]
            db.query(remove)

        def check_publication(db):
            widened(db)
            check_brin_slot(server, db, tail, "BOUNDS=-20000,4000,T,NIL" if point == "after-wal-flush"
                            else "UNSUMMARIZED")

        for point in ("brin-during-map-replacement", "brin-after-placeholder", "brin-before-publication",
                      "brin-after-publication", "after-maintenance-page-images", "after-wal-flush"):
            with closing(Connection(server.port)) as db:
                crash(server, db, point, summarize, check_publication)
        with closing(Connection(server.port)) as db:
            assert db.query(summarize) == [["0"]]
            db.query(remove)
        brin_crash_with_writer(server, tail, summarize)


def brin_crash_with_writer(server, tail, summarize):
    """Make the placeholder and concurrent extrema durable via the writer."""
    point = "brin-before-publication"
    marker = server.data / f"pg_wal/test-paused-{point}"
    marker.unlink(missing_ok=True)
    with closing(Connection(server.port)) as worker, closing(Connection(server.port)) as db:
        server.control(f'(setf *wal-test-pause-at* "{point}")')
        worker.send(b"Q", summarize.encode() + b"\0")
        fixture["wait_for_file"](marker, server.process)
        try:
            db.query("INSERT INTO events VALUES(4004,-30000)")
            assert (int(db.query("SELECT pg_relation_size('events')/8192")[0][0]) - 1) // 2 == tail // 2
        finally:
            server.stop(immediate=True)
    for attempt in range(2):
        server.start()
        with closing(Connection(server.port)) as db:
            check_brin(db, (4001, 4002, 4004), 4004, null_ids=(4003,))
            check_brin_slot(server, db, tail, "BOUNDS=-30000,-30000,NIL,T")
            if attempt:
                assert db.query(summarize) == [["1"]]
                check_brin_slot(server, db, tail, "BOUNDS=-30000,4000,T,NIL")
                check_brin(db, (4001, 4002, 4004), 4004, null_ids=(4003,))
                assert db.query(summarize) == [["0"]]
        if not attempt:
            server.stop(immediate=True)
    print("PASS BRIN committed writer in BUILDING range, two restarts and retry", flush=True)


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


def gin_physical(case=JSONB):
    with owned_server() as source, closing(Connection(source.port)) as writer:
        case.seed(writer)
        writer.query(case.create)
        with recovery["backup"](source, "gin_base") as standby:
            with closing(Connection(standby.port)) as reader:
                case.check(reader)

            def change():
                writer.query("BEGIN")
                writer.query(f"INSERT INTO events SELECT i,{case.value(case.sentinel, 2)} "
                             "FROM generate_series(5000,7300) s(i)")
                writer.query(f"UPDATE events SET body={case.value('regular', 4)} WHERE id=4001")
                writer.query("COMMIT")

            replay_changes(source, standby, change)
            with closing(Connection(standby.port)) as reader:
                assert reader.query("SELECT pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn()") == [["t"]]
                case.check(reader, range(5000, 7301), 6302)
                reader.query("CHECKPOINT")
            standby.stop(immediate=True)
            standby.start()
            with closing(Connection(standby.port)) as reader:
                case.check(reader, range(5000, 7301), 6302)
        print(f"PASS {case.opclass} physical backup, redo crash, restartpoint and restart", flush=True)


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


def gin_logical(case=JSONB):
    with owned_server() as source, owned_server() as target, closing(Connection(source.port)) as writer:
        case.seed(writer, primary=True)
        writer.query(case.create)

        def verify(reader, until):
            case.check(reader)
            writer.query("DROP INDEX events_gin")
            key = "body gin_trgm_ops" if case.trigram else "body"
            writer.query(f"CREATE INDEX streamed_gin ON events USING gin({key})")
            writer.query(f"INSERT INTO events VALUES(5000,{case.value(case.sentinel, 2)})")
            until(COUNT, [["4002"]])
            assert not index_state(reader, "events_gin")
            case.check(reader, (4001, 5000), 4002, "streamed_gin")

        logical_copy(source, target, verify)
        target.stop(immediate=True)
        target.start()
        with closing(Connection(target.port)) as reader:
            case.check(reader, (4001, 5000), 4002, "streamed_gin")
    print(f"PASS {case.opclass} logical clone, streamed DROP/CREATE, insert and restart", flush=True)


def brin_physical():
    with owned_server() as source, closing(Connection(source.port)) as writer:
        seed_brin(writer)
        writer.query(BRIN)
        with recovery["backup"](source, "brin_base") as standby:
            with closing(Connection(standby.port)) as reader:
                check_brin(reader)
                for sql in ("SELECT brin_summarize_new_values('events_brin')",
                            "SELECT brin_desummarize_range('events_brin',0)"):
                    assert reader.observe(sql) == ("error", "55000")

            def change():
                writer.query("BEGIN")
                writer.query("UPDATE events SET v=-40000 WHERE id=1234")
                writer.query("INSERT INTO events VALUES(4002,NULL),(4003,-50000)")
                writer.query("COMMIT")
                writer.query("SELECT brin_desummarize_range('events_brin',0)")
                assert writer.query("SELECT brin_summarize_range('events_brin',0)") == [["1"]]

            replay_changes(source, standby, change)
            with closing(Connection(standby.port)) as reader:
                assert reader.query("SELECT pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn()") == [["t"]]
                check_brin(reader, (1234, 4001, 4003), 4003, null_ids=(4002,))
                reader.query("CHECKPOINT")
            standby.stop(immediate=True)
            standby.start()
            with closing(Connection(standby.port)) as reader:
                check_brin(reader, (1234, 4001, 4003), 4003, null_ids=(4002,))
    print("PASS BRIN physical backup, read-only recovery, interrupted redo and restartpoint", flush=True)


def brin_logical():
    with owned_server() as source, owned_server() as target, closing(Connection(source.port)) as writer:
        seed_brin(writer, primary=True)
        writer.query(BRIN)

        def verify(reader, until):
            reader.query("ANALYZE events")
            check_brin(reader)
            writer.query("DROP INDEX events_brin")
            writer.query("CREATE INDEX streamed_brin ON events USING brin(v) WITH (pages_per_range=2)")
            writer.query("BEGIN")
            writer.query("UPDATE events SET v=-40000 WHERE id=700")
            writer.query("INSERT INTO events VALUES(5000,-12000),(5001,NULL)")
            writer.query("COMMIT")
            until(COUNT, [["4003"]])
            assert not index_state(reader, "events_brin")
            check_brin(reader, (700, 4001, 5000), 4003, "streamed_brin", (5001,))

        logical_copy(source, target, verify)
        target.stop(immediate=True)
        target.start()
        with closing(Connection(target.port)) as reader:
            check_brin(reader, (700, 4001, 5000), 4003, "streamed_brin", (5001,))
    print("PASS BRIN logical copy, streamed DROP/CREATE, UPDATE and INSERT, restart", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cases", nargs="*")
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    cases = {"gin-crashes": gin_crashes, "gin-physical": gin_physical, "gin-logical": gin_logical,
             "trgm-crashes": lambda: gin_crashes(TRIGRAM),
             "trgm-physical": lambda: gin_physical(TRIGRAM),
             "trgm-logical": lambda: gin_logical(TRIGRAM),
             "brin-crashes": brin_crashes, "brin-physical": brin_physical, "brin-logical": brin_logical}
    for selected in args.cases or cases:
        if selected not in cases:
            parser.error(f"choose from {', '.join(cases)}")
        cases[selected]()


if __name__ == "__main__":
    main()
