"""Independent PITR drill through a fork, truncation and archive gaps."""
from contextlib import closing
import json
from pathlib import Path
import shlex
import shutil
import tempfile

from pitr import (Connection, backup_from, bookmark, close_segment, flush, history, lsn,
                  native, options, position, rejection, stopped, verify_result)
from pitr_branch import check_branch, populate_branch


def fork_history(root):
    archive = root / "archive"
    spec = root / "history.json"
    if not spec.exists():
        spec.write_text(json.dumps(history(root)))
    info = json.loads(spec.read_text())
    first = info["outcomes"][2]
    command = f'cp -- "%p" {shlex.quote(str(archive))}/"%f"'
    with native(options(root, ("recovery_target_name", first["name"]), action="promote") +
                (("archive_mode", "on"), ("archive_command", command)), root / "base") as server:
        server.start()
        with closing(Connection(server.port)) as db:
            verify_result(db, 1)
            populate_branch(db, 1)
            child = bookmark(db, "branch-tip")
            backup_from(server, root / "branch-base")
            populate_branch(db, 2)
            backup_from(server, root / "fresh")
            next_child = bookmark(db, "branch-next")
            close_segment(db, archive, flush(db), 2)
    assert (archive / "00000002.history").is_file()
    return info, child, next_child


def inspect_branch(root, backup, name, timeline, row_count, bookmark_end):
    with native(options(root, ("recovery_target_name", name), timeline=timeline), backup) as server:
        for attempt in range(2):
            server.start()
            with closing(Connection(server.port)) as db:
                verify_result(db, 1)
                check_branch(db, row_count, server)
                assert lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0]) == bookmark_end
                tip, start, end, receipt, applied = stopped(server.data)
                assert tip == 2 and end == receipt == applied == bookmark_end
            server.stop(immediate=attempt == 0)
    print(f"backup={backup.name} timeline={timeline} target={name} rows={row_count} PASS",flush=True)


def drill(root):
    info, first, second = fork_history(root)
    inspect_branch(root, root / "base", "branch-tip", "latest", 1, first)
    inspect_branch(root, root / "base", "branch-tip", "2", 1, first)
    inspect_branch(root, root / "base", "branch-next", "latest", 2, second)
    inspect_branch(root, root / "branch-base", "branch-next", "latest", 2, second)
    inspect_branch(root, root / "fresh", "branch-next", "latest", 2, second)
    with native(options(root, ("recovery_target_name", "branch-tip"), timeline="current"),
                root / "base") as server:
        rejection(server, "ended before configured recovery target")
    print("Parent timeline excludes child marker PASS",flush=True)
    segment = root / "archive" / "000000020000000000000000.wal"
    missing = segment.with_suffix(".missing")
    segment.rename(missing)
    try:
        with native(options(root, ("recovery_target_name", "branch-tip"), timeline="latest"),
                    root / "base") as server:
            rejection(server, "ended before configured recovery target")
    finally:
        missing.rename(segment)
    inspect_branch(root, root / "base", "branch-tip", "latest", 1, first)
    print("Archive gap fails closed and restored archive succeeds PASS",flush=True)
    sibling = root / "sibling"
    sibling.mkdir(mode=0o700)
    shutil.copytree(root / "branch-base", sibling / "branch-base")
    shutil.copytree(root / "archive", sibling / "archive")
    shutil.copyfile(sibling / "archive" / "00000002.history",
                    sibling / "archive" / "00000003.history")
    with native(options(sibling, ("recovery_target_name", "branch-next"), timeline="latest"),
                sibling / "branch-base") as server:
        rejection(server, "latest archived timeline 3 lacks the required archive ancestry")
    inspect_branch(sibling, sibling / "branch-base", "branch-next", "current", 2, second)
    print("Latest rejects higher sibling history while current retains timeline 2 PASS",flush=True)
    floor = root / "floor"
    floor.mkdir(mode=0o700)
    shutil.copytree(root / "base", floor / "base")
    shutil.copytree(root / "archive", floor / "archive")
    (floor / "archive" / "00000003.history").write_text(
        f"1\t{position(info['end'])}\tunrelated parent branch\n")
    first = info["outcomes"][2]
    with native(options(floor, ("recovery_target_name", first["name"]),
                        timeline="current", action="promote"), floor / "base") as server:
        for attempt in range(2):
            server.start()
            with closing(Connection(server.port)) as db:
                assert db.query("SELECT pg_is_in_recovery()") == [["f"]]
                if attempt == 0:
                    db.query("CREATE TABLE floor_witness (id integer PRIMARY KEY)")
                    db.query("INSERT INTO floor_witness VALUES (4)")
                assert db.query("SELECT * FROM floor_witness") == [["4"]]
                history_file = server.data / "pg_wal" / "00000004.history"
                assert history_file.is_file()
                fields = history_file.read_text().split()
                assert fields[0] == "1" and lsn(fields[1]) == first["end"]
            server.stop(immediate=attempt == 0)
    print("Unrelated archived timeline 3 reserves child timeline 4 across restart PASS", flush=True)


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path)
    args = parser.parse_args()
    root = args.root or Path(tempfile.mkdtemp(prefix="pg-pitr-drills-"))
    root.mkdir(exist_ok=True, mode=0o700)
    try:
        drill(root)
    finally:
        if args.root is None:
            shutil.rmtree(root)
