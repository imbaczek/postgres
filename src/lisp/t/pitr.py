"""Restore real native backups using independently inspected archived WAL."""
import argparse
from contextlib import closing, contextmanager
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import shlex
import shutil
import struct
import subprocess
import tempfile

from index_recovery import check_serial_leaf
from interop.control_client import ControlClient
from interop.crc32c_reference import crc32c
from interop.wal_filler import SEGMENT, fill_native_wal, lsn_number as lsn
from partitioning import Connection, OwnedLisp, wait_for


BASE = Path(__file__).resolve().parents[1]
HEADER = struct.Struct("<4sHHIQQI")


def position(number):
    return f"{number >> 32:X}/{number & 0xFFFFFFFF:X}"


def flush(db):
    return lsn(db.query("SELECT pg_current_wal_flush_lsn()")[0][0])


def segment_name(number, timeline=1):
    return f"{timeline:08X}{number:016X}.wal"


def records(archive, start, end, timeline=1):
    """Decode a closed range without using the server or its record reader."""
    while start < end:
        segment, offset = divmod(start, SEGMENT)
        data = (archive / segment_name(segment, timeline)).read_bytes()
        assert offset <= len(data) <= SEGMENT
        while offset < len(data) and start < end:
            magic, version, kind, size, address, xid, crc = HEADER.unpack_from(data, offset)
            assert magic == b"PGWL" and version == 9 and address == start
            raw = bytearray(data[offset:offset + size])
            assert len(raw) == size >= HEADER.size and start + size <= end
            struct.pack_into("<I", raw, 28, 0)
            assert crc32c(raw) == crc
            yield kind, start, start + size, xid, bytes(raw[HEADER.size:])
            start += size
            offset += size
        if start < end:
            start = (segment + 1) * SEGMENT
    assert start == end


def stopped(data):
    image = (data / "physical-recovery.control").read_bytes()
    assert image[:8] == b"PGRSTAT3" and image[-116:-112] == b"PIT1"
    assert crc32c(image[:-4] + bytes(4)) == struct.unpack_from("<I", image, len(image) - 4)[0]
    assert struct.unpack_from("<I", image, 8)[0] & 0x1FFFFFFF == 0x10000002
    applied, = struct.unpack_from("<Q", image, 40)
    tip, = struct.unpack_from("<I", image, len(image) - 104)
    start, end, receipt = struct.unpack_from("<QQQ", image, len(image) - 92)
    return tip, start, end, receipt, applied


@contextmanager
def native(parameters, backup=None):
    server = OwnedLisp(parameters=parameters)
    try:
        if backup:
            shutil.copytree(backup, server.data)
            (server.data / "recovery.signal").touch()
        yield server
    except BaseException:
        print(f"Retained recovery server at {server.root}", flush=True)
        raise
    else:
        server.stop()
        shutil.rmtree(server.root)
    finally:
        server.stop()


def backup_from(source, backup):
    subprocess.run([BASE / "bin/pg_basebackup", "-D", backup, "-X", "stream", "-d",
                    f"host=127.0.0.1 port={source.port} user=postgres dbname=postgres"],
                   check=True, timeout=120)
    assert (backup / "physical-backup.manifest").is_file()
    assert not (backup / "standby.signal").exists()


def close_segment(db, archive, end, timeline=1):
    segment = (end - 1) // SEGMENT
    fill_native_wal(db.query, "filler", (segment + 1) * SEGMENT)
    proof = archive / (segment_name(segment, timeline) + ".proof")
    wait_for("closed WAL archive proof", proof.is_file, timeout=60)


def outcomes(wal, base):
    """Keep ordered positions and pre-batch visibility separate."""
    applied = base
    previous = None
    for kind, start, end, xid, data in wal:
        if kind == 6:
            previous = applied
            continue
        if kind in (1, 7, 10, 11, 15, 20, 23, 24):
            continue
        assert previous is not None, (kind, start)
        if kind in (2, 19, 21, 22) or (kind in (3, 8) and xid):
            timestamp, = struct.unpack_from("<q", data)
            parent, name = 0, None
            if kind == 21:
                assert len(data) == 16
                parent, = struct.unpack_from("<Q", data, 8)
                assert parent == 0 or 3 <= parent < xid
            elif kind == 22:
                assert 9 <= len(data) <= 71 and xid == 0
                name = data[8:].decode()
            elif kind in (8, 19):
                count, size = struct.unpack_from("<IQ", data, 8)
                assert len(data) == 20 and count > 0 and size > 0
            elif kind == 3:
                deletes, = struct.unpack_from("<I", data, 8)
                size, = struct.unpack_from("<I", data, 12 + 4 * deletes)
                assert len(data) == 16 + 4 * deletes + size
            else:
                assert kind == 2 and len(data) == 8
            assert xid >= 3 or kind == 22
            yield dict(kind=kind, xid=xid, timestamp=timestamp, parent=parent, name=name,
                       start=start, end=end, before=previous)
        applied, previous = end, None


def bookmark(db, name):
    return lsn(db.query(f"SELECT pg_create_restore_point('{name}')")[0][0])


def begin_xid(db):
    db.query("BEGIN")
    return int(db.query("SELECT pg_current_xact_id()")[0][0])


def child_attempts(db, clock):
    parent = begin_xid(db)
    db.query("UPDATE events SET label='parent' WHERE id=2")
    db.query("SAVEPOINT outer_attempt")
    db.query("INSERT INTO events VALUES (21,'outer')")
    db.query("SAVEPOINT inner_attempt")
    db.query("INSERT INTO events VALUES (22,'inner')")
    db.query("ROLLBACK TO outer_attempt")
    db.query("INSERT INTO events VALUES (23,'retry')")
    assert db.observe("SELECT 1 / 0")[:2] == ("error", "22012")
    db.query("ROLLBACK TO outer_attempt")
    db.query("INSERT INTO events VALUES (4,'released')")
    db.query("RELEASE outer_attempt")
    if clock:
        clock(9)
    db.query("COMMIT")
    assert db.query("SELECT id FROM events ORDER BY id") == [["1"], ["2"], ["4"]]
    return parent


def prove_outcomes(archive, base, horizon, xids, names):
    ordered = list(outcomes(records(archive, base, horizon), base))
    assert [(r["end"], r["name"]) for r in ordered if r["kind"] == 22] == names
    events = [r for r in ordered if r["kind"] != 22]
    assert [r["kind"] for r in events] == [2, 3, 2, 21, 21, 21, 21, 2, 2], events
    kept, ddl, change, aborted, inner, outer, retry, parent, older = events
    assert (aborted["xid"], parent["xid"], older["xid"]) == xids
    assert aborted["parent"] == 0 and older["xid"] < change["xid"]
    assert inner["parent"] == outer["xid"]
    assert outer["parent"] == retry["parent"] == parent["xid"]
    assert len({r["xid"] for r in events}) == len(events)
    assert kept["end"] < ddl["end"] < change["end"]
    assert [r["kind"] for r in events if r["xid"] > parent["xid"]] == [21, 21, 21]
    print("WAL9 ordered row, catalog, abort, savepoint, retry, release and bookmark proof PASS")
    return ordered


def check_bookmark_crash():
    with native(()) as server:
        server.start()
        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE durable (id integer PRIMARY KEY)")
            db.query("CHECKPOINT")
            start = flush(db)
            db.query("SET synchronous_commit=off")
            db.query("INSERT INTO durable VALUES (1)")
            end = bookmark(db, "settled")
            assert end <= flush(db)
            process = server.process
            server.stop(immediate=True)
            assert process.returncode == -9
        ordered = list(outcomes(records(server.data / "pg_wal", start, end), start))
        assert [r["kind"] for r in ordered] == [2, 22] and ordered[1]["name"] == "settled"
        server.start()
        with closing(Connection(server.port)) as db:
            assert db.query("SELECT * FROM durable") == [["1"]]
            db.query("CHECKPOINT")
            assert checkpoint_maximum(server.data) == ordered[0]["timestamp"]
    print("Durable restore point after asynchronous acceptance and WAL replay PASS")


def checkpoint_maximum(data):
    checkpoint = bytes.fromhex((data / "global/pg_wal_control").read_text().split()[6])
    assert checkpoint[:8] == b"PGCKPT02"
    flags, = struct.unpack_from("<I", checkpoint, 84)
    assert flags & 256
    maximum, = struct.unpack_from("<q", checkpoint, len(checkpoint) - (24 if flags & 128 else 8))
    return maximum


def write_history(db, port, clock=None):
    """Run the same overlapping transactions against native and C."""
    db.query("INSERT INTO events VALUES (2,'kept')")
    db.query("CREATE TABLE kept (k integer)")
    name = "phase.Å"
    marks = [(bookmark(db, name), name)]
    with closing(Connection(port)) as other:
        older = begin_xid(other)
        prior = flush(db)
        if clock:
            clock(3)
        db.query("UPDATE events SET label='changed' WHERE id=1")
        update = flush(db)
        marks.append((bookmark(db, name), name))
        aborted = begin_xid(db)
        db.query("INSERT INTO events VALUES (20,'aborted')")
        db.query("ROLLBACK")
        parent = child_attempts(db, clock)
        if clock:
            clock(10)
        other.query("UPDATE events SET label='older' WHERE id=1")
        other.query("COMMIT")
    return prior, update, flush(db), (aborted, parent, older), marks


@contextmanager
def source_database(root):
    archive = root / "archive"
    archive.mkdir(mode=0o700)
    command = f'cp -- "%p" {shlex.quote(str(archive))}/"%f"'
    with native((("archive_mode", "on"), ("archive_command", command))) as source:
        source.start()
        with closing(Connection(source.port)) as db:
            db.query("CREATE TABLE events (id integer PRIMARY KEY, label text)")
            db.query("CREATE TABLE filler (id integer, payload text)")
            db.query("INSERT INTO events VALUES (1,'base')")
            yield source, db, archive


def discarded_suffix(db):
    """A later truncate on the parent must not invalidate child pages."""
    db.query("CREATE TABLE later (k integer)")
    db.query("DELETE FROM events WHERE id=2")
    db.query("TRUNCATE events")
    db.query("INSERT INTO events VALUES (3,'excluded')")


def history(root, fixed_clock=False):
    with source_database(root) as (source, db, archive):
        backup_from(source, root / "base")
        base = flush(db)
        assert db.query("SELECT pg_create_restore_point(NULL::text)") == [[None]]
        for invalid in ("", "é" * 32):
            assert db.observe(f"SELECT pg_create_restore_point('{invalid}')")[:2] == ("error", "22023")
        def set_clock(index):
            # Dedicated source, discarded after the archive closes.
            ControlClient(source.control_socket).control(
                f"(setf (symbol-function 'postgres-current-timestamp) (constantly {CLOCKS[index]}))")

        prior, update, horizon, xids, marks = write_history(db, source.port, set_clock if fixed_clock else None)
        db.query("CHECKPOINT")
        maximum = checkpoint_maximum(source.data)
        discarded_suffix(db)
        close_segment(db, archive, flush(db))
    ordered = prove_outcomes(archive, base, horizon, xids, marks)
    assert maximum == max(r["timestamp"] for r in ordered if r["kind"] != 22)
    print(f"Checkpoint outcome coverage through {maximum} PASS")
    batch = list(records(archive, prior, update))
    assert batch[-1][0] == 2 and batch[-1][2] == update and len(batch) >= 3, batch[-1][:4]
    print(f"backup={position(base)} update={position(batch[-1][1])} end={position(update)}")
    # The source can publish a running-transaction snapshot between
    # statements. Its terminal advances replay while the update stays hidden.
    first = max(i for i, record in enumerate(batch) if record[0] == 6)
    assert batch[first + 1][0] == 1
    return dict(base=base, prior=batch[first][1], page=batch[first + 1][1],
                start=batch[-1][1], end=update, outcomes=ordered)


def options(root, selector, inclusive=True, timeline="latest", action="pause"):
    archive = shlex.quote(str(root / "archive"))
    command = f'test -f {archive}/"%f" && cp -- {archive}/"%f" "%p"'
    return (("restore_command", command), selector, ("recovery_target_timeline", timeline),
            ("recovery_target_action", action), ("recovery_target_inclusive", "on" if inclusive else "off"))


def check_state(db, changed):
    assert db.query("SELECT id,label FROM events ORDER BY id") == [
        ["1", "changed" if changed else "base"], ["2", "kept"]]
    assert db.query("SELECT * FROM kept") == []
    assert db.observe("SELECT * FROM later")[:2] == ("error", "42P01")


def rejection(server, message):
    log = server.root / "server.log"
    offset = log.stat().st_size if log.exists() else 0
    try:
        server.start()
    except RuntimeError:
        assert server.process.poll() not in (0, None)
        tail = log.read_bytes()[offset:].decode(errors="replace")
        assert message.lower() in tail.lower(), tail[-3000:]
    else:
        raise AssertionError(f"server started despite {message}")
    finally:
        server.stop(immediate=True)


def check_immediate(root):
    probe = root / "unexpected-fetch"
    command = f"touch {shlex.quote(str(probe))} && exit 1"
    with native((("recovery_target", "immediate"), ("restore_command", command)),
                root / "base") as server:
        server.start()
        with closing(Connection(server.port)) as db:
            assert db.query("SELECT id,label FROM events") == [["1", "base"]]
            assert db.observe("SELECT * FROM kept")[:2] == ("error", "42P01")
            base = lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0])
            assert stopped(server.data) == (1, base, base, base, base)
        assert not probe.exists()
    print("Immediate recovery at backup consistency without archive fetch PASS")


def check_compact_claims(root):
    """Stop on either side of the commit, with all heap data supplied by the archive."""
    root.mkdir(mode=0o700)
    with source_database(root) as (source, db, archive):
        backup_from(source, root / "base")
        base = flush(db)
        db.query("INSERT INTO events SELECT i,'" + "x" * 355 + "' FROM generate_series(2,4001) s(i)")
        inserted = flush(db)
        db.query("DELETE FROM events WHERE id%16=0")
        end = flush(db)
        db.query("VACUUM events")
        db.query("INSERT INTO events VALUES (5000, 'after cleanup')")
        through = flush(db)
        close_segment(db, archive, through)
    wal = list(records(archive, base, through))
    [delete] = [item for item in outcomes(wal, base) if item["end"] == end]
    # XID reservation batches can commit between the INSERT and DELETE.
    prior = delete["before"]
    assert delete["kind"] == 2 and inserted <= prior < end, delete
    claims = [payload for kind, start, _, _, payload in wal if kind == 23 and prior <= start < end]
    assert claims and all(struct.unpack_from("<Q", payload, 4)[0] == delete["xid"] for payload in claims)
    [later] = [item for item in outcomes(wal, base) if item["end"] == through]
    compact = [data for kind, start, _, _, data in wal if kind == 20 and end <= start < later["before"]]
    assert len(compact) >= 2, "expected compact WAL in both heap passes"
    # Both phases must depend on full images written before the DELETE.
    pages = {}
    removed = 0
    for data in compact:
        pos = 4
        for _ in range(struct.unpack_from("<I", data)[0]):
            node, block, size = struct.unpack_from("<III", data, pos)
            pos += 12
            address = struct.unpack_from("<QQI", data, pos)
            assert base <= address[0] < address[1] <= prior
            mode = struct.unpack_from("<H", data, pos + 24)[0]
            if mode == 2:  # Whole B-tree items, two bytes per one-based offset.
                offsets = [n for n, in struct.iter_unpack("<H", data[pos + 34:pos + size])]
                assert offsets and offsets[0] > 0 and offsets == sorted(set(offsets))
                removed += len(offsets)
            else:
                assert mode in (0, 1)
                pages.setdefault((node, block), []).append(address)
            pos += size
        assert pos == len(data)
    assert removed == 4001 // 16, removed
    assert any(len(history) == 2 and history[0] == history[1] for history in pages.values())
    for item, inclusive, expected in ((delete, False, prior), (delete, True, end), (later, True, through)):
        target = ("recovery_target_lsn", position(item["start"]))
        with native(options(root, target, inclusive), root / "base") as server:
            for _ in range(2):
                server.start()
                with closing(Connection(server.port)) as db:
                    applied = lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0])
                    assert applied == expected, applied
                    assert db.query("SELECT pg_is_wal_replay_paused()") == [["t"]]
                    ids = db.query("SELECT id FROM events ORDER BY id")
                    assert ids == ([[str(i)] for i in range(1, 4002) if not inclusive or i % 16]
                                   + ([["5000"]] if item is later else []))
                server.stop(immediate=True)
    print("PASS archived DELETE and two-pass VACUUM, before/after commit and crash restart", flush=True)


def check_compact_inserts(root):
    """Recover both sides of a commit between two edits of the same pages."""
    root.mkdir(mode=0o700)
    with source_database(root) as (source, db, archive):
        # Give both pages enough occupied space to keep several edits on
        # one full image. Very small pages can be cheaper to rebase early.
        db.query("INSERT INTO events VALUES " + ",".join(f"({i},'entry-{i}')" for i in range(2, 34)))
        backup_from(source, root / "base")
        base = flush(db)
        # Fill most of the segment before establishing the full image.
        # A long run of unrelated writes can evict the writer's hints and
        # legitimately rebase the very edit this test needs to span files.
        boundary = (base // SEGMENT + 1) * SEGMENT
        fill_native_wal(db.query, "filler", boundary - 2 * 1024 * 1024)
        db.query("CHECKPOINT")
        for i in range(34, 42):
            # Recover the target from an edit whose full image is in an
            # earlier archive object. Filler writes leave both pages alone.
            if i == 39:
                close_segment(db, archive, flush(db))
            db.query(f"INSERT INTO events VALUES ({i},'entry-{i}')")
        target = flush(db)
        db.query("INSERT INTO events VALUES (42,'too late')")
        through = flush(db)
        close_segment(db, archive, through)
    wal = list(records(archive, base, through))
    [item] = [row for row in outcomes(wal, base) if row["end"] == target]
    full = {(start, end) for kind, start, end, _, _ in wal if kind == 1}
    edits = [(start, data) for kind, start, _, _, data in wal if kind == 24]
    assert len(edits) >= 3 and edits[-1][0] >= target, edits
    bases = set()
    target_edits = []
    for start, data in edits:
        pages, writer = struct.unpack_from("<IQ", data)
        assert pages == 2 and writer >= 3
        if writer == item["xid"]:
            target_edits.append(start)
        # Inspect the first page independently. All edits refer directly to
        # the completed full record, even those after the target commit.
        batch, record, end = struct.unpack_from("<QQQ", data, 12 + 8)
        assert base <= batch < record < end < start and (record, end) in full
        bases.add((batch, record, end))
    assert len(bases) == 1, bases
    [(_, full_start, _)] = bases
    [target_edit] = target_edits
    assert item["before"] <= target_edit < item["start"]
    assert full_start // SEGMENT < target_edit // SEGMENT
    for inclusive in (False, True):
        selector = ("recovery_target_lsn", position(item["start"]))
        with native(options(root, selector, inclusive), root / "base") as server:
            for attempt in range(2):
                server.start()
                with closing(Connection(server.port)) as db:
                    applied = lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0])
                    assert applied == (target if inclusive else item["before"]), applied
                    assert db.query("SELECT pg_is_wal_replay_paused()") == [["t"]]
                    rows = [["1", "base"]] + [[str(i), f"entry-{i}"] for i in range(2, 41 + inclusive)]
                    assert db.query("SELECT id,label FROM events ORDER BY id") == rows
                    check_serial_leaf(server, db, "events_pkey", range(1, 41 + inclusive), 41 + inclusive)
                    assert db.query("SELECT label FROM events WHERE id=41") == ([["entry-41"]] if inclusive else [])
                if not attempt:
                    server.stop(immediate=True)
    print("PASS archived cumulative INSERTs across segments, before/after commit and crash restart", flush=True)


def check_lsn(root, info):
    for inclusive in (True, False):
        target = ("recovery_target_lsn", position(info["start"]))
        with native(options(root, target, inclusive), root / "base") as server:
            for attempt in range(3):
                server.start()
                with closing(Connection(server.port)) as db:
                    assert db.query("SELECT pg_is_in_recovery(),pg_is_wal_replay_paused()") == [["t", "t"]]
                    check_state(db, inclusive)
                    applied = info["end" if inclusive else "prior"]
                    assert lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0]) == applied
                    control = stopped(server.data)
                    assert control == (1, info["start"], info["end"],
                                       info["end" if inclusive else "start"], applied), control
                process = server.process
                server.stop(immediate=attempt == 0)
                assert process.returncode == (-9 if attempt == 0 else 0)
            server.parameters = options(root, target, not inclusive)
            rejection(server, "differs from durable recovery control")
            (server.data / "recovery.signal").unlink()
            server.parameters = ()
            rejection(server, "requires recovery.signal")
            print(f"LSN inclusive={inclusive} two restarts, immutable stop {control} PASS")

    with native(options(root, ("recovery_target_lsn", position(info["page"]))), root / "base") as server:
        server.start()
        with closing(Connection(server.port)) as db:
            check_state(db, False)
            assert stopped(server.data)[-1] == info["prior"]
        print("LSN inside staged transaction hides unfinished batch PASS")

    for number, message in ((info["start"] + 1, "not a native record start"),
                            (1, "precedes backup consistency"),
                            (SEGMENT * 4, "ended before configured recovery target")):
        with native(options(root, ("recovery_target_lsn", position(number))), root / "base") as server:
            rejection(server, message)
    print("LSN invalid position, pre-base and unreachable target PASS")


def time_value(stamp):
    return (datetime(2000, 1, 1, tzinfo=timezone.utc) + timedelta(microseconds=stamp)).isoformat(" ")


def verify_result(db, stage):
    expected = [["1", "base"], ["2", "kept"]]
    if stage >= 2:
        expected[0][1] = "changed"
    if stage >= 3:
        expected[1][1] = "parent"
        expected.append(["4", "released"])
    if stage >= 4:
        expected[0][1] = "older"
    assert db.query("SELECT id,label FROM events ORDER BY id") == expected
    if stage:
        assert db.query("SELECT * FROM kept") == []
    else:
        assert db.observe("SELECT * FROM kept")[:2] == ("error", "42P01")
    assert db.observe("SELECT * FROM later")[:2] == ("error", "42P01")


def check_selection(root, selector, inclusive, match, after, stage, attempts=1, ordered=()):
    applied = match["end" if after else "before"]
    receipt = match["end" if after else "start"]
    with native(options(root, selector, inclusive), root / "base") as server:
        for attempt in range(attempts):
            server.start()
            with closing(Connection(server.port)) as db:
                verify_result(db, stage)
                assert db.query("SELECT pg_is_in_recovery(),pg_is_wal_replay_paused()") == [["t", "t"]]
                assert db.observe("SELECT pg_create_restore_point('forbidden')")[:2] == ("error", "55000")
                assert lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0]) == applied
                actual = stopped(server.data)
                assert actual == (1, match["start"], match["end"], receipt, applied), (selector, actual, match)
            if ordered:
                maximum = max(r["timestamp"] for r in ordered if r["kind"] != 22 and r["end"] <= applied)
                control = ControlClient(server.control_socket).control
                control(f"(assert (eql {maximum} (getf *physical-recovery-state* :outcome-max-time)))")
            server.stop(immediate=attempt == 0)
    print(f"{selector} inclusive={inclusive} stage={stage} applied={position(applied)} PASS", flush=True)


def selection_cases(ordered):
    _, ddl, first, change, _, aborted, child, outer, retry, parent, older = ordered
    for inclusive in (True, False):
        yield ("recovery_target_name", first["name"]), inclusive, first, True, 1
        for event, before, after in ((ddl, 0, 1), (change, 1, 2), (aborted, 2, 2),
                                     (child, 2, 2), (parent, 2, 3), (older, 3, 4)):
            yield (("recovery_target_xid", str(event["xid"])), inclusive,
                   event, inclusive, after if inclusive else before)
        for event, later, before, after in ((ddl, change, 0, 1), (change, aborted, 1, 2),
                                           (aborted, child, 2, 2), (child, outer, 2, 2),
                                           (retry, parent, 2, 2), (parent, older, 2, 3)):
            # Normal source clocks. Equal and decreasing clocks get their own fixture.
            assert later["timestamp"] > event["timestamp"]
            yield (("recovery_target_time", time_value(event["timestamp"])), inclusive,
                   later if inclusive else event, False, after if inclusive else before)


def check_selectors(root, info):
    ordered = info["outcomes"]
    first, child, retry = ordered[2], ordered[6], ordered[8]
    for selector, inclusive, match, after, stage in selection_cases(ordered):
        attempts = 3 if match in (first, child) else 1
        check_selection(root, selector, inclusive, match, after, stage, attempts, ordered)
    for selector, message in ((("recovery_target_time", "2000-01-01 01:00:00+00"), "precedes backup consistency"),
                              (("recovery_target_name", "phase.å"), "ended before configured recovery target"),
                              (("recovery_target_xid", str(retry["xid"] + 1)), "ended before configured recovery target")):
        with native(options(root, selector), root / "base") as server:
            rejection(server, message)
    print("Pre-base time, unknown name and released child identity rejected PASS")


def check_unknown_coverage(root):
    """Simulate a checkpoint with no proof for preceding aborts."""
    root.mkdir(mode=0o700)
    with source_database(root) as (source, db, archive):
        ControlClient(source.control_socket).control(
            "(sb-thread:with-mutex (*wal-lock*) (setf *wal-outcome-max-time* nil))")
        backup_from(source, root / "base")
        base = flush(db)
        db.query("INSERT INTO events VALUES (2,'kept')")
        end = flush(db)
        close_segment(db, archive, end)
    event, = outcomes(records(archive, base, end), base)
    for selector in (("recovery_target_xid", str(event["xid"])),
                     ("recovery_target_time", time_value(event["timestamp"]))):
        with native(options(root, selector, False), root / "base") as server:
            rejection(server, "backup lacks transaction outcome coverage")
    check_selection(root, ("recovery_target_lsn", position(event["start"])), True, event, True, 0)
    print("Missing checkpoint coverage rejects transaction targets and permits LSN PASS")


# Source-clock assignments after the first named bookmark, in WAL order.
TICK = 4_102_444_800_000_000
CLOCKS = {3: TICK, 5: TICK, 6: TICK, 7: TICK, 8: TICK, 9: TICK - 10_000_000, 10: TICK + 1_000_000}


def clock_cases(ordered):
    assert all(ordered[i]["timestamp"] == value for i, value in CLOCKS.items())
    # Pass the equal commit and four aborts, then the earlier parent commit.
    yield ("recovery_target_time", time_value(TICK)), True, ordered[10], False, 3
    yield ("recovery_target_time", time_value(TICK)), False, ordered[3], False, 1
    # The later clock regression must not make the older time reachable.
    yield ("recovery_target_time", time_value(TICK - 1)), True, ordered[3], False, 1


def check_clocks(root):
    root.mkdir(mode=0o700)
    ordered = history(root, fixed_clock=True)["outcomes"]
    for case in clock_cases(ordered):
        check_selection(root, *case, attempts=3 if case[-1] == 3 else 1, ordered=ordered)
    print("Equal-time commits and aborts and decreasing source clocks PASS")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path)
    parser.add_argument("--only", choices=("lsn", "selectors", "clocks", "coverage", "claims", "inserts"))
    args = parser.parse_args()
    root = args.root or Path(tempfile.mkdtemp(prefix="pg-pitr-"))
    root.mkdir(exist_ok=True, mode=0o700)
    print(f"PITR root={root}", flush=True)
    spec = root / "history.json"
    if args.only in (None, "lsn", "selectors"):
        if not spec.exists():
            spec.write_text(json.dumps(history(root)))
        info = json.loads(spec.read_text())
    if args.only in (None, "lsn"):
        check_bookmark_crash()
        check_immediate(root)
        check_lsn(root, info)
    if args.only in (None, "selectors"):
        check_selectors(root, info)
    if args.only in (None, "clocks"):
        check_clocks(root / "clock")
    if args.only in (None, "claims"):
        check_compact_claims(root / "claims")
    if args.only in (None, "inserts"):
        check_compact_inserts(root / "inserts")
    if args.only in (None, "coverage"):
        check_unknown_coverage(root / "coverage")
    if args.root is None:
        shutil.rmtree(root)


if __name__ == "__main__":
    main()
