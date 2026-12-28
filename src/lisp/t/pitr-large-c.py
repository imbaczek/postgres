"""Pair the increasing native PITR batch sizes with pinned C PostgreSQL."""
import argparse
from contextlib import closing
import json
from pathlib import Path
from runpy import run_path
import shutil
import subprocess
import time

from pitr import Connection, wait_for


def peak_rss(pid):
    for line in Path(f"/proc/{pid}/status").read_text().splitlines():
        if line.startswith("VmHWM:"):
            return int(line.split()[1]) * 1024
    raise AssertionError("VmHWM unavailable")

pitr_c = run_path(str(Path(__file__).with_name("pitr-c.py")))
c_node, config = (pitr_c[name] for name in ("c_node", "config"))


def prepare(binary, root, count):
    data, archive = root / "source", root / "archive"
    archive.mkdir(mode=0o700)
    subprocess.run([binary / "initdb", "-D", data, "-A", "trust", "-U", "postgres",
                    "-E", "UTF8", "--locale=C"], check=True,
                   stdout=subprocess.DEVNULL, timeout=90)
    config(data, archive_mode="on", archive_command=f'cp -- "%p" "{archive}/%f"',
           timezone="UTC", autovacuum="off", max_wal_senders=5)
    with c_node(binary, data, root / "source.log") as port:
        with closing(Connection(port)) as db:
            db.query("CREATE TABLE large (id integer PRIMARY KEY, payload text)")
            subprocess.run([binary / "pg_basebackup", "-D", root / "base", "-X", "stream",
                            "-c", "fast", "-h", "127.0.0.1", "-U", "postgres",
                            "-p", str(port)], check=True, timeout=120)
            db.query("BEGIN")
            xid = int(db.query("SELECT pg_current_xact_id()")[0][0])
            db.query(f"INSERT INTO large SELECT i,'{'v' * 900}' FROM generate_series(1,{count}) s(i)")
            db.query("COMMIT")
            segment = db.query("SELECT pg_walfile_name(pg_current_wal_insert_lsn())")[0][0]
            db.query("SELECT pg_switch_wal()")
            wait_for("C archived large transaction", (archive / segment).is_file, timeout=60)
    return xid


def restore(binary, root, count, xid, inclusive, index):
    data = root / f"restore-{index}"
    shutil.copytree(root / "base", data)
    (data / "recovery.signal").touch()
    fetches = root / f"fetches-{index}.log"
    config(data, archive_mode="off", recovery_target_xid=str(xid),
           recovery_target_inclusive="on" if inclusive else "off",
           recovery_target_action="pause",
           restore_command=f'cp -- "{root}/archive/%f" "%p" && echo "%f" >> "{fetches}"')
    started = time.monotonic()
    with c_node(binary, data, root / f"restore-{index}.log") as port:
        with closing(Connection(port)) as db:
            wait_for("C large target pause", lambda: db.query("SELECT pg_is_wal_replay_paused()")
                     == [["t"]], timeout=30)
            assert db.query("SELECT count(*) FROM large") == [[str(count if inclusive else 0)]]
        elapsed = time.monotonic() - started
        pid = int((data / "postmaster.pid").read_text().splitlines()[0])
        print(json.dumps(dict(rows=count, inclusive=inclusive, seconds=elapsed,
                              peak_rss=peak_rss(pid),
                              fetches=len(fetches.read_text().splitlines())), sort_keys=True),
              flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--bin", type=Path, required=True)
    parser.add_argument("--counts", type=int, nargs="+", default=[4000, 20000, 60000])
    args = parser.parse_args()
    for index, count in enumerate(args.counts):
        root = args.root / f"size-{count}"
        root.mkdir(parents=True, mode=0o700)
        xid = prepare(args.bin, root, count)
        restore(args.bin, root, count, xid, False, index * 2)
        restore(args.bin, root, count, xid, True, index * 2 + 1)


if __name__ == "__main__":
    main()
