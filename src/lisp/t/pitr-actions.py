"""Exercise native PITR actions and kill cold recovery at durable handoffs."""
import argparse
from contextlib import closing
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile

from pitr import (BASE, Connection, backup_from, close_segment, flush, history, lsn, native,
                  options, position, records, source_database, stopped, verify_result, wait_for)


def crash(server, point):
    """Run the same postmaster with hooks installed before storage opens."""
    args = [os.environ.get("SBCL", "sbcl"), "--script", "t/pitr-crash.lisp",
            "-p", str(server.port), "-D", server.data]
    for name, value in server.parameters:
        args += ["-c", f"{name}={value}"]
    log = server.root / f"{point}.log"
    with log.open("wb") as stream:
        process = subprocess.run(args, cwd=BASE, stdout=stream, stderr=subprocess.STDOUT,
                                 timeout=90, umask=0o077, env=dict(os.environ, PG_PITR_CUT=point))
    tail = log.read_text(errors="replace")[-2000:]
    assert process.returncode == -signal.SIGKILL and f"PITR cut {point.upper()}" in tail, tail


def assert_history(data, fork, child=2, parent=1):
    assert not (data / "recovery.signal").exists()
    assert not (data / "physical-recovery.control").exists()
    history = data / "pg_wal" / f"{child:08X}.history"
    lines = history.read_text().strip().splitlines()
    fields = lines[-1].split()
    assert int(fields[0]) == parent and lsn(fields[1]) == fork, lines
    assert not (history.parent / f"{child + 1:08X}.history").exists()
    return lines


def check_paused(server, expected, stage, attempts=2):
    for attempt in range(attempts):
        server.start()
        with closing(Connection(server.port)) as db:
            assert db.query("SELECT pg_is_in_recovery(),pg_get_wal_replay_pause_state()") == [["t", "paused"]]
            assert lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0]) == expected[-1]
            assert stopped(server.data) == expected
            verify_result(db, stage)
        server.stop(immediate=attempt == 0)


def check_promoted(server, fork, stage, resume=False):
    for attempt in range(3):
        server.start()
        with closing(Connection(server.port)) as db:
            if resume and attempt == 0:
                assert db.query("SELECT pg_is_wal_replay_paused()") == [["t"]]
                verify_result(db, stage)
                assert db.query("SELECT pg_wal_replay_resume()") == [[""]]
                wait_for("promotion after resume",
                         lambda: db.query("SELECT pg_is_in_recovery()") == [["f"]], timeout=30)
            assert db.query("SELECT pg_is_in_recovery()") == [["f"]]
            assert_history(server.data, fork)
            verify_result(db, stage)
            if attempt == 0:
                db.query("CREATE TABLE witness (id integer PRIMARY KEY)")
                db.query("INSERT INTO witness VALUES (42)")
            assert db.query("SELECT * FROM witness") == [["42"]]
        process = server.process
        server.stop(immediate=attempt == 0)
        assert process.returncode == (-signal.SIGKILL if attempt == 0 else 0)


def expect_shutdown(server, expected):
    log = server.root / "server.log"
    offset = log.stat().st_size if log.exists() else 0
    try:
        server.start()
    except RuntimeError:
        tail = log.read_bytes()[offset:]
        assert server.process.returncode == 0, tail[-1000:]
        assert b"shutting down at recovery target" in tail and b"listening on" not in tail
    else:
        raise AssertionError("shutdown exposed a listener")
    finally:
        server.stop()
    assert (server.data / "recovery.signal").is_file()
    assert not (server.data / "postmaster.pid").exists()
    assert stopped(server.data) == expected


def actions(root, info):
    mark = info["outcomes"][2]
    selector = ("recovery_target_name", mark["name"])
    expected = (1, mark["start"], mark["end"], mark["end"], mark["end"])
    for action, hot in (("shutdown", "on"), ("pause", "off")):
        settings = options(root, selector, action=action) + (("hot_standby", hot),)
        with native(settings, root / "base") as server:
            for _ in range(2):
                expect_shutdown(server, expected)
            server.parameters = options(root, selector)
            check_paused(server, expected, 1)
            check_promoted(server, mark["end"], 1, resume=True)
        print(f"action={action} hot_standby={hot} repeated shutdown, inspection and resume PASS", flush=True)
    # An excluded COMMIT can leave staged records in the receive spool.
    # Promotion must fork at the applied terminal, before that entire batch.
    for address, inclusive in ((info["start"], False), (info["page"], True)):
        selector = ("recovery_target_lsn", position(address))
        with native(options(root, selector, inclusive, action="promote"), root / "base") as server:
            check_promoted(server, info["prior"], 1)
        print(f"action=promote staged batch {selector} inclusive={inclusive} PASS", flush=True)


def compact_vacuum_target(root):
    root.mkdir(mode=0o700)
    with source_database(root) as (source, db, archive):
        from interop.control_client import ControlClient
        ControlClient(source.control_socket).control("(setf pg::*vacuum-track-page-anchors-p* t)")
        db.query("CREATE INDEX filler_idx ON filler(id)")
        backup_from(source, root / "base")
        base = flush(db)
        db.query("INSERT INTO filler SELECT i,'old' FROM generate_series(1,3000) s(i)")
        db.query("DELETE FROM filler WHERE id <= 2500")
        db.query("VACUUM FREEZE filler")
        end = flush(db)
        close_segment(db, archive, end)
    matches = [(start, stop) for kind, start, stop, _, _ in records(archive, base, end) if kind == 20]
    assert matches, "fixture did not emit compact VACUUM WAL"
    start, stop = matches[0]
    with native(options(root, ("recovery_target_lsn", position(start)), False), root / "base") as server:
        server.start()
        with closing(Connection(server.port)) as db:
            assert db.query("SELECT count(*) FROM filler") == [["500"]]
            assert lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0]) <= start
            assert stopped(server.data)[1:4] == (start, stop, start)
    print("Exclusive LSN at first compact VACUUM page restores successfully PASS", flush=True)


# The control-rename and directory-fsync cuts here belong to receive.control.
# Target control has separate before-target-rename and target-saved cuts.
PAUSE_CUTS = ("during-restore", "after-segment-fsync", "before-control-rename",
              "after-control-directory-fsync", "before-target-rename", "target-saved")
PROMOTE_CUTS = ("before-online-intent", "after-online-intent", "after-child-history-sync",
                "after-child-eor-flush", "after-child-checkpoint-flush", "before-child-control-rename",
"after-child-control-rename", "after-child-control-directory-fsync",
                "after-retire-recovery-signal", "after-child-primary-ready")


def cuts(root, info, only=None):
    child = info["outcomes"][6]
    for point in only or PAUSE_CUTS + ("shutdown-saved",) + PROMOTE_CUTS:
        if point in PAUSE_CUTS:
            action = "pause"
        elif point == "shutdown-saved":
            action = "shutdown"
        else:
            action = "promote"
        selector = ("recovery_target_xid", str(child["xid"]))
        expected = (1, child["start"], child["end"], child["end"], child["end"])
        with native(options(root, selector, action=action), root / "base") as server:
            crash(server, point)
            if action == "promote":
                check_promoted(server, child["end"], 2)
            else:
                if action == "shutdown":
                    expect_shutdown(server, expected)
                    server.parameters = options(root, selector)
                check_paused(server, expected, 2)
        print(f"{action} crash {point} two restarts PASS", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path)
    parser.add_argument("--only", choices=("actions", "cuts", "vacuum"))
    parser.add_argument("--cut", choices=PAUSE_CUTS + ("shutdown-saved",) + PROMOTE_CUTS, action="append")
    args = parser.parse_args()
    root = args.root or Path(tempfile.mkdtemp(prefix="pg-pitr-actions-"))
    root.mkdir(exist_ok=True, mode=0o700)
    print(f"PITR action root={root}", flush=True)
    if args.only == "vacuum":
        compact_vacuum_target(root / "vacuum")
    else:
        spec = root / "history.json"
        if not spec.exists():
            spec.write_text(json.dumps(history(root)))
        info = json.loads(spec.read_text())
        if args.only != "cuts" and not args.cut:
            actions(root, info)
        if args.only != "actions":
            cuts(root, info, args.cut)
    if not args.root:
        shutil.rmtree(root)


if __name__ == "__main__":
    main()
