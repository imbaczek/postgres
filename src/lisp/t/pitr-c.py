"""Run the PITR acceptance history against C PostgreSQL with pg_walinspect."""
import argparse
from contextlib import closing, contextmanager
import json
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import tempfile

from pitr import (CLOCKS, SEGMENT, Connection, clock_cases, crc32c, lsn, position, selection_cases,
                  verify_result, wait_for, write_history)


def config(data, **values):
    with (data / "postgresql.conf").open("a") as out:
        for name, value in values.items():
            value = str(value).replace("'", "''")
            print(f"{name} = '{value}'", file=out)


def unused_port():
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        return reservation.getsockname()[1]


@contextmanager
def c_node(binary, data, log):
    """Own a specific backup copy through recovery and any pause."""
    ctl = [binary / "pg_ctl", "-D", data, "-w", "-t", "60"]
    port = unused_port()
    config(data, port=port, listen_addresses="127.0.0.1", unix_socket_directories="")
    try:
        subprocess.run(ctl + ["-l", log, "start"], check=True, stdout=subprocess.DEVNULL, timeout=70)
        yield port
    finally:
        if (data / "postmaster.pid").exists():
            subprocess.run(ctl + ["stop", "-m", "immediate"], check=True, stdout=subprocess.DEVNULL, timeout=70)


def c_records(db, base, horizon):
    rows = db.query(f"""
        SELECT start_lsn, end_lsn, xid, resource_manager, record_type, description,
               CASE WHEN resource_manager = 'Transaction' AND record_type IN ('COMMIT','ABORT')
                    THEN (extract(epoch FROM
                      (split_part(description, ';', 1)::timestamptz - '2000-01-01 UTC'::timestamptz))
                      * 1000000)::bigint END
          FROM pg_get_wal_records_info('{position(base)}','{position(horizon)}')
         ORDER BY start_lsn
    """)
    previous = base
    for start, end, xid, manager, kind, description, timestamp in rows:
        if timestamp or kind == "RESTORE_POINT":
            yield dict(start=lsn(start), end=lsn(end), before=previous, xid=int(xid),
                       timestamp=int(timestamp) if timestamp else None, name=description if not timestamp else None,
                       kind=kind)
        previous = lsn(end)


def c_history(binary, root):
    data = root / "source"
    archive = root / "archive"
    archive.mkdir(mode=0o700)
    subprocess.run([binary / "initdb", "-D", data, "-A", "trust", "-U", "postgres",
                    "-E", "UTF8", "--locale=C"], check=True, stdout=subprocess.DEVNULL, timeout=90)
    config(data, archive_mode="on", archive_command=f'cp -- "%p" "{archive}/%f"',
           timezone="UTC", autovacuum="off", max_wal_senders=5)
    with c_node(binary, data, root / "source.log") as port:
        with closing(Connection(port)) as db:
            db.query("CREATE EXTENSION pg_walinspect")
            db.query("CREATE TABLE events (id integer PRIMARY KEY, label text)")
            db.query("INSERT INTO events VALUES (1,'base')")
            subprocess.run([binary / "pg_basebackup", "-D", root / "base", "-X", "stream", "-c", "fast",
                            "-h", "127.0.0.1", "-U", "postgres", "-p", str(port)], check=True, timeout=120)
            base = lsn(db.query("SELECT pg_current_wal_insert_lsn()")[0][0])
            _, _, horizon, xids, names = write_history(db, port)
            db.query("CREATE TABLE later (k integer)")
            db.query("DELETE FROM events WHERE id=2")
            db.query("INSERT INTO events VALUES (3,'excluded')")
            ordered = list(c_records(db, base, horizon))
            (root / "outcomes.json").write_text(json.dumps(ordered, indent=2))
            assert [r["kind"] for r in ordered] == [
                "COMMIT", "COMMIT", "RESTORE_POINT", "COMMIT", "RESTORE_POINT",
                "ABORT", "ABORT", "ABORT", "ABORT", "COMMIT", "COMMIT"], ordered
            assert tuple(ordered[i]["xid"] for i in (5, 9, 10)) == xids
            for index, (end, name) in zip((2, 4), names, strict=True):
                assert ordered[index]["end"] == end and name in ordered[index]["name"]
                ordered[index]["name"] = name
            segment = db.query("SELECT pg_walfile_name(pg_current_wal_insert_lsn())")[0][0]
            db.query("SELECT pg_switch_wal()")
            wait_for("C archive publication", (archive / segment).is_file, timeout=60)
    return ordered


def restore(binary, root, index, selector, inclusive, match, after, stage, archive=None):
    archive = archive or root / "archive"
    data = root / f"restore-{index}"
    shutil.copytree(root / "base", data)
    (data / "recovery.signal").touch()
    config(data, archive_mode="off", restore_command=f'cp -- "{archive}/%f" "%p"',
           recovery_target_inclusive="on" if inclusive else "off", recovery_target_action="pause",
           **dict([selector]))
    with c_node(binary, data, root / f"restore-{index}.log") as port:
        with closing(Connection(port)) as db:
            wait_for("C reached recovery target",
                     lambda: db.query("SELECT pg_get_wal_replay_pause_state()") == [["paused"]], timeout=30)
            verify_result(db, stage)
            applied = lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0])
            expected = match["end" if after else "before"]
            assert applied == expected, (selector, inclusive, match, applied)
            print(f"C {selector} inclusive={inclusive} stage={stage} applied={position(applied)} PASS", flush=True)
    shutil.rmtree(data)


def action_cases(binary, root, mark):
    for action, hot in (("shutdown", "on"), ("pause", "off"), ("pause", "on"), ("promote", "on")):
        name = f"action-{action}-{hot}"
        data = root / name
        log = root / f"{name}.log"
        shutil.copytree(root / "base", data)
        (data / "recovery.signal").touch()
        config(data, archive_mode="off", restore_command=f'cp -- "{root}/archive/%f" "%p"',
               hot_standby=hot, recovery_target_name=mark["name"], recovery_target_action=action,
               port=unused_port(), listen_addresses="127.0.0.1", unix_socket_directories="")
        if action == "shutdown" or hot == "off":
            with log.open("wb") as stream:
                subprocess.run([binary / "postgres", "-D", data], timeout=60, check=True,
                               stdout=stream, stderr=subprocess.STDOUT)
            assert "shutdown at recovery target" in log.read_text()
            assert (data / "recovery.signal").exists() and not (data / "postmaster.pid").exists()
            # Resume the same selection with hot standby available.
            config(data, recovery_target_action="pause", hot_standby="on")
        with c_node(binary, data, log) as port:
            with closing(Connection(port)) as db:
                if action != "promote":
                    wait_for("C PITR pause", lambda: db.query("SELECT pg_is_wal_replay_paused()") == [["t"]])
                    assert lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0]) == mark["end"]
                    verify_result(db, 1)
                    db.query("SELECT pg_wal_replay_resume()")
                wait_for("C PITR promotion", lambda: db.query("SELECT pg_is_in_recovery()") == [["f"]])
                verify_result(db, 1)
                db.query("INSERT INTO events VALUES (5,'promoted')")
                assert not (data / "recovery.signal").exists()
        with c_node(binary, data, log) as port:
            with closing(Connection(port)) as db:
                assert db.query("SELECT id,label FROM events ORDER BY id") == [
                    ["1", "base"], ["2", "kept"], ["5", "promoted"]]
        shutil.rmtree(data)
        print(f"C action={action} hot_standby={hot} promotion and restart PASS", flush=True)


def clock_archive(root, ordered):
    """Feed the C reader controlled transaction times in a private archive copy.

    Only short, single-page XACT records from this fixture qualify. Check the
    intact source record against pg_walinspect and xlogreader.c before changing
    xact_time and the checksum in the copy. Never touch the source archive.
    """
    archive = root / "clock-archive"
    shutil.copytree(root / "archive", archive)
    for index, timestamp in CLOCKS.items():
        event = ordered[index]
        segment, offset = divmod(event["start"], SEGMENT)
        assert segment < 256 and event["kind"] in ("COMMIT", "ABORT")
        path = archive / f"0000000100000000{segment:08X}"
        with path.open("r+b") as out:
            out.seek(offset)
            raw = bytearray(out.read(event["end"] - event["start"]))
            length, xid = struct.unpack_from("<II", raw)
            assert offset % 8192 + length <= 8192 and length <= len(raw)
            del raw[length:]
            assert xid == event["xid"] and raw[24:26] == bytes((255, length - 26))
            assert struct.unpack_from("<q", raw, 26) == (event["timestamp"],)
            assert struct.unpack_from("<I", raw, 20) == (crc32c(raw[24:] + raw[:20]),)
            struct.pack_into("<q", raw, 26, timestamp)
            struct.pack_into("<I", raw, 20, crc32c(raw[24:] + raw[:20]))
            out.seek(offset)
            out.write(raw)
        event["timestamp"] = timestamp
    return archive


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin", type=Path, default=os.environ.get("PG_C_BINDIR"), required="PG_C_BINDIR" not in os.environ)
    parser.add_argument("--root", type=Path)
    args = parser.parse_args()
    root = args.root or Path(tempfile.mkdtemp(prefix="pg-pitr-c-"))
    root.mkdir(exist_ok=True, mode=0o700)
    print(f"C PITR root={root}", flush=True)
    ordered = c_history(args.bin, root)
    cases = list(selection_cases(ordered))
    for inclusive in (True, False):
        change = ordered[3]
        cases.append((("recovery_target_lsn", position(change["start"])), inclusive,
                      change, inclusive, 2 if inclusive else 1))
    for index, case in enumerate(cases):
        restore(args.bin, root, index, *case)
    action_cases(args.bin, root, ordered[2])
    archive = clock_archive(root, ordered)
    clocks = list(clock_cases(ordered))
    for index, case in enumerate(clocks):
        restore(args.bin, root, f"clock-{index}", *case, archive=archive)
    print(f"C PostgreSQL PITR visible SQL and exact record positions {len(cases) + len(clocks)} PASS")
    if args.root is None:
        shutil.rmtree(root)


if __name__ == "__main__":
    main()
