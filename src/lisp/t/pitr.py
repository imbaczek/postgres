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
            assert magic == b"PGWL" and version == 8 and address == start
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
            prior = flush(db)
            db.query("UPDATE events SET label='changed' WHERE id=1")
            update = flush(db)
            db.query("CREATE TABLE later (k integer)")
            db.query("DELETE FROM events WHERE id=2")
            db.query("INSERT INTO events VALUES (3,'excluded')")
            close_segment(db, archive, flush(db))
    batch = list(records(archive, prior, update))
    assert batch[-1][0] == 2 and batch[-1][2] == update and len(batch) >= 3, batch[-1][:4]
    print(f"backup={position(base)} update={position(batch[-1][1])} end={position(update)}")
    # The source can publish a running-transaction snapshot between
    # statements. Its terminal advances replay while the update stays hidden.
    first = max(i for i, record in enumerate(batch) if record[0] == 6)
    assert batch[first + 1][0] == 1
    return dict(base=base, prior=batch[first][1], page=batch[first + 1][1],
                start=batch[-1][1], end=update)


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
    check_immediate(root)
    check_lsn(root, json.loads(spec.read_text()))
    if args.root is None:
        shutil.rmtree(root)


if __name__ == "__main__":
    main()
