"""Test restart and replay across destructive catalog, visibility and TOAST changes."""

import argparse
from contextlib import closing
from pathlib import Path
import re
import shutil
import signal
import subprocess

from index_recovery import recovery
from partitioning import Connection, OwnedLisp, Pair, c_server, fixture, owned_server


HOOKS = fixture["LISP"] / "t/physical-replay-native.lisp"
CUTS = ("after-redo", "after-progress", "after-generation", "after-pointer")
ROWS = ("SELECT id, v, body FROM kept ORDER BY id",
        "SELECT id, v FROM replaced ORDER BY id",
        "SELECT id FROM kept WHERE v=99 ORDER BY id",
        "SELECT id FROM replaced WHERE id=2",
        "SELECT relname FROM pg_class WHERE relname IN ('obsolete','old_summary') ORDER BY 1")


def receive(source, standby):
    with closing(Connection(standby.port)) as reader:
        [[cursor]] = reader.query("SELECT pg_last_wal_replay_lsn()::text")
    frames = source.root / "tail.bin"
    source.control(f'(physical-test-export-wal (parse-replication-lsn "{cursor}") "{frames}")')
    standby.control(f'(physical-test-receive-file "{frames}")')
    with closing(Connection(standby.port)) as reader:
        [[target, applied]] = reader.query(
            "SELECT pg_last_wal_receive_lsn()::text,pg_last_wal_replay_lsn()::text")
    assert cursor == applied and target != applied
    return target


def crash_at(standby, cut, terminal, end=None):
    """Kill from inside a verified hook, and require the actual SIGKILL exit."""
    standby.control(f"(physical-test-crash-at-recovery-boundary :{cut} :{terminal} {end or 'nil'})")
    try:
        standby.control("(physical-recovery-replay)")
        if cut in ("after-generation", "after-pointer"):
            standby.control("(physical-recovery-restartpoint)")
    except (subprocess.SubprocessError, OSError):
        pass
    assert standby.process.wait(timeout=10) == -signal.SIGKILL, cut
    standby.stop()


def reject_short_receipt(standby):
    """A complete prior terminal cannot justify opening with a torn acknowledged suffix."""
    broken = OwnedLisp()
    try:
        shutil.copytree(standby.data, broken.data)
        tail = max((broken.data / "pg_physical_receive").glob("*.wal"))
        with tail.open("r+b") as output:
            output.truncate(tail.stat().st_size - 1)
        try:
            broken.start()
        except RuntimeError as err:
            assert "truncated or oversized acknowledged physical WAL" in str(err), err
        else:
            raise AssertionError("exposed SQL with incomplete acknowledged WAL")
    finally:
        broken.stop()
        shutil.rmtree(broken.root)


def check_standby(standby, target, expected, queries=ROWS):
    standby.start()
    standby.control(f'(load "{HOOKS}")')
    with closing(Connection(standby.port)) as reader:
        assert reader.query("SELECT pg_is_in_recovery(),pg_last_wal_receive_lsn()::text,"
                            "pg_last_wal_replay_lsn()::text") == [["t", target, target]]
        for sql, rows in zip(queries, expected, strict=True):
            assert reader.query(sql) == rows, sql


def scenario(port, cut):
    with closing(Connection(port)) as reference, owned_server() as source, closing(Pair(source, reference)) as pair:
        pair("CREATE TABLE kept(id int PRIMARY KEY, v int, body text) WITH (autovacuum_enabled=false)")
        pair("CREATE TABLE replaced(id int PRIMARY KEY,v int) WITH (autovacuum_enabled=false)")
        pair("CREATE TABLE obsolete(id int) WITH (autovacuum_enabled=false)")
        pair("CREATE INDEX old_summary ON obsolete USING brin(id) WITH (pages_per_range=1)")
        pair("INSERT INTO replaced SELECT i,i*2 FROM generate_series(1,1000) s(i)")
        pair("INSERT INTO obsolete SELECT i FROM generate_series(1,1000) s(i)")
        pair(f"INSERT INTO kept VALUES(1,10,'{recovery['BODY']}'),(2,20,'old')")
        pair("VACUUM replaced")
        source.control(f'(load "{HOOKS}")')
        with recovery["backup"](source, "boundary") as standby:
            standby.control(f'(load "{HOOKS}")')
            standby.control("(physical-recovery-enable-streaming)")
            pair("BEGIN")
            pair("INSERT INTO kept VALUES(3,30,'aborted')")
            pair("ROLLBACK")
            pair("BEGIN")
            pair("UPDATE kept SET v=99 WHERE id=1")
            pair("INSERT INTO obsolete VALUES(1001)")
            pair("COMMIT")
            previous = [pair(sql) for sql in ROWS]
            first = receive(source, standby)
            crash_at(standby, "after-redo", "commit")
            check_standby(standby, first, previous)
            # Establish a restartpoint whose catalog and heap forks the next
            # transaction invalidates. Check both sides of pointer replacement.
            standby.control("(physical-recovery-restartpoint)")
            pointer = standby.data / "physical-restartpoint.control"
            original = pointer.read_bytes()
            pair("BEGIN")
            pair("DROP TABLE obsolete")
            pair("TRUNCATE replaced")
            pair("INSERT INTO replaced VALUES(2,42),(1001,99)")
            pair("DELETE FROM kept WHERE id=2")
            pair("INSERT INTO kept VALUES(3,30,'committed')")
            pair("COMMIT")
            expected = [pair(sql) for sql in ROWS]
            assert expected != previous and expected[-1] == []
            target = receive(source, standby)
            crash_at(standby, cut, "catalog")
            assert (pointer.read_bytes() != original) == (cut == "after-pointer")
            reject_short_receipt(standby)
            check_standby(standby, target, expected)
            with closing(Connection(standby.port)) as reader:
                reader.query("CHECKPOINT")
                assert reader.query("SELECT pg_is_in_recovery(),count(*) FROM kept") == [["t", "2"]]
                assert reader.query("SELECT pg_promote(true,10)") == [["t"]]
                # The connection that took a recovery snapshot must see both
                # catalog and heap commits made by a new backend after promotion.
                with closing(Connection(standby.port)) as writer:
                    assert writer.observe("INSERT INTO kept VALUES(3,1,'duplicate')") == ("error", "23505")
                    writer.query("BEGIN")
                    writer.query("CREATE TABLE promoted(id int PRIMARY KEY)")
                    writer.query("INSERT INTO promoted VALUES(2)")
                    writer.query("INSERT INTO kept VALUES(2,20,'new')")
                    writer.query("COMMIT")
                assert reader.query("SELECT pg_is_in_recovery(),id FROM promoted") == [["f", "2"]]
                assert reader.query("SELECT id,v FROM kept ORDER BY id") == [["1", "99"], ["2", "20"], ["3", "30"]]
        pair("DROP TABLE kept,replaced")
        print(f"PASS {cut}, two crashes, short receipt rejected, promotion and {pair.count} paired statements",
              flush=True)


def reset_scenario(port, cut):
    """A short pg_xact needs both the freeze records and their reset terminal."""
    sql = "SELECT id, label FROM epochs ORDER BY id"
    with closing(Connection(port)) as reference, owned_server() as source, closing(Pair(source, reference)) as pair:
        pair("CREATE TABLE epochs(id int PRIMARY KEY,label text) WITH (autovacuum_enabled=false)")
        pair("INSERT INTO epochs VALUES(1,'live'),(2,'gone')")
        source.control(f'(load "{HOOKS}")')
        with recovery["backup"](source, "epoch_boundary") as standby:
            standby.control(f'(load "{HOOKS}")')
            standby.control("(physical-recovery-enable-streaming)")
            pair("DELETE FROM epochs WHERE id=2")
            live = pair(sql)
            first = receive(source, standby)
            crash_at(standby, "after-redo", "commit")
            check_standby(standby, first, [live], [sql])
            standby.control("(physical-recovery-restartpoint)")
            status = standby.data / "pg_xact"
            assert status.stat().st_size > 0
            source.control("(physical-test-complete-xid-epoch)")
            assert (source.data / "pg_xact").stat().st_size == 0
            target = receive(source, standby)
            crash_at(standby, cut, "reset")
            assert status.stat().st_size == 0
            reject_short_receipt(standby)
            check_standby(standby, target, [live], [sql])
            standby.control("(assert (= *next-xid* (+ +xid-cycle+ +first-normal-xid+)))")
            pair("INSERT INTO epochs VALUES(2,'new epoch')")
            target = receive(source, standby)
            standby.control("(physical-recovery-replay)")
            with closing(Connection(standby.port)) as reader:
                assert reader.query("SELECT pg_last_wal_replay_lsn()::text") == [[target]]
                assert reader.query(sql) == pair(sql) == [["1", "live"], ["2", "new epoch"]]
                assert reader.query("SELECT pg_promote(true,10)") == [["t"]]
                reader.query("INSERT INTO epochs VALUES(3,'promoted')")
                assert reader.query(sql) == [["1", "live"], ["2", "new epoch"], ["3", "promoted"]]
        pair("DROP TABLE epochs")
        print(f"PASS pg_xact {cut}, two crashes and first new-epoch commit, {pair.count} paired statements",
              flush=True)


def visibility_scenario(port):
    """Check a replica-only stale positive, a stale primary and compact replay."""
    repair = "VACUUM (DISABLE_PAGE_SKIPPING) repairs"
    small = "SELECT id FROM repairs WHERE id<=4 ORDER BY id"
    totals = "SELECT count(*),sum(id) FROM repairs"
    with closing(Connection(port)) as reference, owned_server() as source, closing(Pair(source, reference)) as pair:
        reference.query("CREATE EXTENSION pg_visibility")
        pair("CREATE TABLE repairs(id int PRIMARY KEY, v int) WITH (autovacuum_enabled=false)")
        pair("INSERT INTO repairs SELECT i,i FROM generate_series(1,800) s(i)")
        pair("VACUUM (DISABLE_PAGE_SKIPPING, FULL) repairs", "0A000")
        pair("VACUUM (DISABLE_PAGE_SKIPPING 'yes') repairs", "42601")
        pair("VACUUM (FULL false, FREEZE 1, DISABLE_PAGE_SKIPPING 0, ANALYSE off) repairs")
        [[node]] = pair.local.query("SELECT relfilenode FROM pg_class WHERE relname='repairs'")
        source.control(f'(load "{HOOKS}")')

        def check_bits(server, expected):
            visible, frozen = reference.query(
                "SELECT all_visible,all_frozen FROM pg_visibility_map('repairs'::regclass,0)")[0]
            assert ((visible == "t") + 2*(frozen == "t")) == expected
            server.control(f"(assert (= {expected} (visibilitymap-status {node} 0)))")

        def images(sql):
            [[start]] = pair.local.query("SELECT pg_current_wal_insert_lsn()::text")
            pair(sql)
            out = source.control(f'(physical-test-map-images {node} (parse-replication-lsn "{start}"))')
            match = re.search(r"IMAGES (\d+) (\d+) (\d+) (\d+)", out)
            assert match, out
            return tuple(map(int, match.groups()))

        with recovery["backup"](source, "vm_repair") as standby:
            standby.control(f'(load "{HOOKS}")')
            standby.control("(physical-recovery-enable-streaming)")
            with closing(Connection(source.port)) as local, closing(Connection(port)) as remote:
                # The DELETE must remain too recent to prune even though its
                # index entry is now invisible to new readers.
                for holder in (local, remote):
                    holder.query("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
                    assert holder.query(small) == [["1"], ["2"], ["3"], ["4"]]
                pair("DELETE FROM repairs WHERE id=1")
                pair(repair)
                pair("CHECKPOINT")
                receive(source, standby)
                standby.control("(physical-recovery-replay)")
                for server in (source, standby):
                    check_bits(server, 0)
                # The primary is already correct. An ordinary scan does no
                # extra work. A requested repair must ship one map image.
                standby.control(f"(physical-test-corrupt-visibility {node} 0 3)")
                assert images("VACUUM (DISABLE_PAGE_SKIPPING false) repairs") == (0, 0, 0, 0)
                assert images(repair) == (1, 0, 0, 0)
                receive(source, standby)
                standby.control("(physical-recovery-replay)")
                check_bits(standby, 0)
                expected = pair(small)
                assert expected == [["2"], ["3"], ["4"]]
                with closing(Connection(standby.port)) as reader:
                    assert reader.query(small) == expected

                # Even an all-frozen claim may be wrong. Check the source
                # index-only plan and restart during the map-only terminal.
                pair("CHECKPOINT")
                for server in (source, standby):
                    server.control(f"(physical-test-corrupt-visibility {node} 0 3)")
                assert images("VACUUM (DISABLE_PAGE_SKIPPING 'TrUe') repairs") == (1, 0, 0, 0)
                check_bits(source, 0)
                assert any("Index Only Scan" in line for [line] in pair.local.query("EXPLAIN " + small))
                assert pair(small) == expected
                target = receive(source, standby)
                crash_at(standby, "after-redo", "maintenance")
                check_standby(standby, target, [expected], [small])
                check_bits(standby, 0)
                for holder in (local, remote):
                    assert holder.query(small) == [["1"], ["2"], ["3"], ["4"]]
                    holder.query("COMMIT")

            # Exercise the full-image and anchored compact heap encodings.
            # Both update the same map with the surviving index entries.
            pair("DELETE FROM repairs WHERE id%16=0")
            maps, full, _, _ = images(repair)
            assert maps and full
            pair("DELETE FROM repairs WHERE id%16=1")
            source.control("(setf *vacuum-track-page-anchors-p* t)")
            maps, _, compact, terminal = images(repair)
            assert maps and compact and terminal
            target = receive(source, standby)
            crash_at(standby, "after-progress", "maintenance", terminal)
            expected = [pair(small), pair(totals)]
            check_standby(standby, target, expected, [small, totals])
            for server in (source, standby):
                check_bits(server, 3)
        pair("DROP TABLE repairs")
        print(f"PASS visibility repair, stale replica and primary, full and compact redo, {pair.count} paired statements",
              flush=True)


def toast_scenario(port):
    """Repeat an OID after deletion, abort, crash, replay and VACUUM."""
    sql = "SELECT id,body FROM toast_probe ORDER BY id"
    reset = "(sb-thread:with-mutex (*toast-value-id-lock*) (setf *toast-next-value-id* #xffffffff))"
    with closing(Connection(port)) as reference, owned_server() as source, closing(Pair(source, reference)) as pair:
        pair("CREATE TABLE toast_probe(id int PRIMARY KEY, body text) WITH (autovacuum_enabled=false)")
        pair("ALTER TABLE toast_probe ALTER COLUMN body SET STORAGE EXTERNAL")

        def insert(i):
            pair(f"INSERT INTO toast_probe VALUES({i},'{i}{recovery['BODY']}')")

        source.control(f'(load "{HOOKS}")')
        source.control(reset)
        insert(1)
        source.control("(physical-test-toast-state '((1 #xffffffff)) '(#xffffffff) '(1 2))")
        with recovery["backup"](source, "reserved") as standby:
            standby.control(f'(load "{HOOKS}")')
            standby.control("(physical-recovery-enable-streaming)")
            pair("DELETE FROM toast_probe WHERE id=1")
            source.control(reset)
            pair("BEGIN")
            insert(2)
            pair("ROLLBACK")
            # A committed neighbor publishes the page containing aborted chunks.
            source.control(reset)
            insert(3)
            state = "(physical-test-toast-state '((3 2)) '(#xffffffff 1 2) '(3))"
            source.control(state)
            pair.local.close()
            process = source.process
            source.stop(immediate=True)
            assert process.returncode == -signal.SIGKILL
            source.start()
            source.control(f'(load "{HOOKS}")')
            source.control(state)
            pair.local = Connection(source.port)
            source.control(reset)
            insert(4)
            expected = pair(sql)
            target = receive(source, standby)
            standby.control("(physical-recovery-replay)")
            for server in (source, standby):
                server.control("(physical-test-toast-state '((3 2) (4 3)) '(#xffffffff 1 2 3) '(4))")
            with closing(Connection(standby.port)) as reader:
                assert reader.query("SELECT pg_last_wal_replay_lsn()::text") == [[target]]
                assert reader.query(sql) == expected
            pair("VACUUM FREEZE toast_probe")
            source.control("(physical-test-toast-state '((3 2) (4 3)) '(2 3) '(#xffffffff 1))")
            source.control(reset)
            insert(5)
            insert(6)
            target = receive(source, standby)
            standby.stop(immediate=True)
            check_standby(standby, target, [pair(sql)], [sql])
            for server in (source, standby):
                server.control("(physical-test-toast-state '((3 2) (4 3) (5 #xffffffff) (6 1)) "
                               "'(#xffffffff 1 2 3) '(4))")
        pair("DROP TABLE toast_probe")
        print(f"PASS deleted and aborted TOAST IDs through crash, replay, reuse and {pair.count} paired statements",
              flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("checks require Python assertions")
    with c_server(args.postgres_bin.resolve()) as port:
        visibility_scenario(port)
        toast_scenario(port)
        for cut in ("after-redo", "after-progress"):
            reset_scenario(port, cut)
        for cut in CUTS:
            scenario(port, cut)


if __name__ == "__main__":
    main()
