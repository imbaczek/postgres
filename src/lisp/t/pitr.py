"""Restore real native backups using independently inspected archived WAL."""
import argparse
from contextlib import closing, contextmanager
import json
from pathlib import Path
import shlex
import shutil
import struct
import subprocess
import tempfile

from interop.crc32c_reference import crc32c
from partitioning import Connection, OwnedLisp, wait_for


BASE = Path(__file__).resolve().parents[1]
SEGMENT = 16 * 1024 * 1024
HEADER = struct.Struct("<4sHHIQQI")


def lsn(text):
    high, low = text.split("/")
    return (int(high, 16) << 32) + int(low, 16)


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
    for _ in range(24):
        if flush(db) // SEGMENT > segment:
            break
        db.query("INSERT INTO filler SELECT i,'" + "p" * 900 + "' FROM generate_series(1,1000) s(i)")
    else:
        raise AssertionError("source failed to rotate WAL")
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
        if kind in (1, 7, 10, 11, 15, 20):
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
    end = lsn(db.query(f"SELECT pg_create_restore_point('{name}')")[0][0])
    assert end <= flush(db)
    return end


def begin_xid(db):
    db.query("BEGIN")
    return int(db.query("SELECT pg_current_xact_id()")[0][0])


def child_attempts(db):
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


def history(root):
    archive = root / "archive"
    archive.mkdir(mode=0o700)
    command = f'cp -- "%p" {shlex.quote(str(archive))}/"%f"'
    with native((("archive_mode", "on"), ("archive_command", command))) as source:
        source.start()
        with closing(Connection(source.port)) as db:
            db.query("CREATE TABLE events (id integer PRIMARY KEY, label text)")
            db.query("CREATE TABLE filler (id integer, payload text)")
            db.query("INSERT INTO events VALUES (1,'base')")
            backup_from(source, root / "base")
            base = flush(db)
            db.query("INSERT INTO events VALUES (2,'kept')")
            db.query("CREATE TABLE kept (k integer)")
            assert db.query("SELECT pg_create_restore_point(NULL::text)") == [[None]]
            for invalid in ("", "é" * 32):
                assert db.observe(f"SELECT pg_create_restore_point('{invalid}')")[:2] == ("error", "22023")
            name = "phase.Å"
            marks = [(bookmark(db, name), name)]
            with closing(Connection(source.port)) as other:
                older = begin_xid(other)
                prior = flush(db)
                db.query("UPDATE events SET label='changed' WHERE id=1")
                update = flush(db)
                marks.append((bookmark(db, name), name))
                aborted = begin_xid(db)
                db.query("INSERT INTO events VALUES (20,'aborted')")
                db.query("ROLLBACK")
                parent = child_attempts(db)
                other.query("UPDATE events SET label='older' WHERE id=1")
                other.query("COMMIT")
            horizon = flush(db)
            db.query("CHECKPOINT")
            maximum = checkpoint_maximum(source.data)
            db.query("CREATE TABLE later (k integer)")
            db.query("DELETE FROM events WHERE id=2")
            db.query("INSERT INTO events VALUES (3,'excluded')")
            close_segment(db, archive, flush(db))
    ordered = prove_outcomes(archive, base, horizon, (aborted, parent, older), marks)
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path)
    args = parser.parse_args()
    root = args.root or Path(tempfile.mkdtemp(prefix="pg-pitr-"))
    root.mkdir(exist_ok=True, mode=0o700)
    print(f"PITR root={root}", flush=True)
    spec = root / "history.json"
    if not spec.exists():
        spec.write_text(json.dumps(history(root)))
    check_bookmark_crash()
    check_immediate(root)
    check_lsn(root, json.loads(spec.read_text()))
    if args.root is None:
        shutil.rmtree(root)


if __name__ == "__main__":
    main()
