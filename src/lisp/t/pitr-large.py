"""Measure cold native archive restores across a multi-segment transaction."""
import argparse
from contextlib import closing
import json
from pathlib import Path
from runpy import run_path
import shlex
import tempfile
import time

from pitr import (Connection, SEGMENT, backup_from, bookmark, close_segment, flush,
                  lsn, native, options, outcomes, position, records, stopped)

crash = run_path(str(Path(__file__).with_name("pitr-actions.py")))["crash"]


def bytes_below(directory):
    return sum(path.stat().st_size for path in directory.rglob("*") if path.is_file())


def peak_rss(pid):
    for line in Path(f"/proc/{pid}/status").read_text().splitlines():
        if line.startswith("VmHWM:"):
            return int(line.split()[1]) * 1024
    raise AssertionError("VmHWM unavailable")


def prepare(root, count):
    archive = root / "archive"
    archive.mkdir(mode=0o700)
    command = f'cp -- "%p" {shlex.quote(str(archive))}/"%f"'
    with native((("archive_mode", "on"), ("archive_command", command))) as source:
        source.start()
        with closing(Connection(source.port)) as db:
            db.query("CREATE TABLE large (id integer PRIMARY KEY, payload text)")
            db.query("CREATE TABLE filler (id integer, payload text)")
            backup_from(source, root / "base")
            base = flush(db)
            bookmark(db, "before-large")
            db.query(f"INSERT INTO large SELECT i,'{'v' * 900}' FROM generate_series(1,{count}) s(i)")
            bookmark(db, "after-large")
            horizon = flush(db)
            close_segment(db, archive, horizon)
    commits = [event for event in outcomes(records(archive, base, horizon), base)
               if event["kind"] == 2]
    assert len(commits) == 1, commits
    commit = commits[0]
    if count >= 20000:
        assert commit["end"] - base > SEGMENT
    return commit


def restore(root, count, commit, inclusive, index):
    fetches = root / f"fetches-{index}.log"
    parameters = list(options(root, ("recovery_target_lsn", position(commit["start"])), inclusive))
    archive = shlex.quote(str(root / "archive"))
    parameters[0] = ("restore_command", f'cp -- {archive}/"%f" "%p" && '
                     f'echo "%f" >> {shlex.quote(str(fetches))}')
    started = time.monotonic()
    with native(tuple(parameters), root / "base") as server:
        server.start()
        elapsed = time.monotonic() - started
        with closing(Connection(server.port)) as db:
            assert db.query("SELECT count(*) FROM large") == [[str(count if inclusive else 0)]]
            assert lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0]) == (
                commit["end"] if inclusive else commit["before"])
        tip, start, end, receipt, applied = stopped(server.data)
        assert tip == 1 and (start, end) == (commit["start"], commit["end"])
        assert receipt == (end if inclusive else start)
        assert applied == (end if inclusive else commit["before"])
        metrics = dict(rows=count, inclusive=inclusive, seconds=elapsed,
                       peak_rss=peak_rss(server.process.pid),
                       spool_bytes=bytes_below(server.data / "pg_physical_receive"),
                       fetches=len(fetches.read_text().splitlines()),
                       wal_span=commit["end"] - commit["before"])
    print(json.dumps(metrics, sort_keys=True), flush=True)


def crash_large_spool(root, count, commit):
    target = ("recovery_target_lsn", position(commit["start"]))
    with native(options(root, target), root / "base") as server:
        crash(server, "large-spool")
        assert bytes_below(server.data / "pg_physical_receive") >= SEGMENT
        for attempt in range(2):
            server.start()
            with closing(Connection(server.port)) as db:
                assert db.query("SELECT count(*) FROM large") == [[str(count)]]
                assert lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0]) == commit["end"]
            server.stop(immediate=attempt == 0)
    print(f"large-spool crash and two restarts PASS rows={count}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--counts", type=int, nargs="+", default=[4000, 20000, 60000])
    args = parser.parse_args()
    for index, count in enumerate(args.counts):
        root = args.root / f"size-{count}"
        root.mkdir(parents=True, mode=0o700)
        commit = prepare(root, count)
        restore(root, count, commit, False, index * 2)
        restore(root, count, commit, True, index * 2 + 1)
        if count >= 20000:
            crash_large_spool(root, count, commit)


if __name__ == "__main__":
    main()
