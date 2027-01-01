"""Pair the truncation and timeline fork drill with pinned C PostgreSQL."""
from contextlib import closing
from pathlib import Path
import shutil
import subprocess
import tempfile

from pitr import Connection, lsn, verify_result, wait_for
from pitr_branch import check_branch, populate_branch
from runpy import run_path
pitr_c = run_path(str(Path(__file__).with_name("pitr-c.py")))
c_history, c_node, config = (pitr_c[name] for name in ("c_history", "c_node", "config"))


def branch(binary, root):
    ordered = c_history(binary, root)
    first = ordered[2]
    data = root / "promoted"
    shutil.copytree(root / "base", data)
    (data / "recovery.signal").touch()
    config(data, archive_mode="on", archive_command=f'cp -- "%p" "{root}/archive/%f"',
           restore_command=f'cp -- "{root}/archive/%f" "%p"',
           recovery_target_name=first["name"], recovery_target_action="pause")
    with c_node(binary, data, root / "promoted.log") as port:
        with closing(Connection(port)) as db:
            wait_for("C fork paused",lambda: db.query("SELECT pg_is_wal_replay_paused()") == [["t"]],timeout=30)
            verify_result(db,1)
            subprocess.run([binary / "pg_ctl","-D",data,"-w","-t","60","promote"],
                           check=True,stdout=subprocess.DEVNULL,timeout=70)
            wait_for("C child primary",lambda: db.query("SELECT pg_is_in_recovery()") == [["f"]],timeout=30)
            def backup(name):
                subprocess.run([binary / "pg_basebackup", "-D", root / name, "-X", "stream",
                                "-c", "fast", "-h", "127.0.0.1", "-U", "postgres", "-p", str(port)],
                               check=True, timeout=120)

            populate_branch(db, 1)
            child = lsn(db.query("SELECT pg_create_restore_point('branch-tip')")[0][0])
            backup("branch-base")
            populate_branch(db, 2)
            backup("fresh")
            next_child = lsn(db.query("SELECT pg_create_restore_point('branch-next')")[0][0])
            segment = db.query("SELECT pg_walfile_name(pg_current_wal_insert_lsn())")[0][0]
            db.query("SELECT pg_switch_wal()")
            wait_for("C child archive",lambda:(root/"archive"/segment).is_file(),timeout=60)
    return child,next_child


def restore(binary,root,index,backup,name,timeline,count,expected):
    data=root/f"restore-{index}"
    shutil.copytree(backup,data)
    (data/"recovery.signal").touch()
    config(data,archive_mode="off",restore_command=f'cp -- "{root}/archive/%f" "%p"',
           recovery_target_name=name,recovery_target_timeline=timeline,recovery_target_action="pause")
    with c_node(binary,data,root/f"restore-{index}.log") as port:
        with closing(Connection(port)) as db:
            wait_for("C branch target",lambda:db.query("SELECT pg_is_wal_replay_paused()") == [["t"]],timeout=30)
            verify_result(db,1)
            db.query("SET enable_seqscan=off")
            check_branch(db, count)
            assert lsn(db.query("SELECT pg_last_wal_replay_lsn()")[0][0]) == expected
            print(f"C backup={backup.name} timeline={timeline} target={name} rows={count} PASS",flush=True)
    shutil.rmtree(data)


def main():
    import argparse
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin",type=Path,required=True)
    parser.add_argument("--root",type=Path)
    args=parser.parse_args()
    root=args.root or Path(tempfile.mkdtemp(prefix="pg-pitr-drills-c-"))
    root.mkdir(exist_ok=True,mode=0o700)
    try:
        first,second=branch(args.bin,root)
        for i,(backup,name,timeline,count,expected) in enumerate((
            (root/"base","branch-tip","latest",1,first),
            (root/"base","branch-tip","2",1,first),
            (root/"base","branch-next","latest",2,second),
            (root/"branch-base","branch-next","latest",2,second),
            (root/"fresh","branch-next","latest",2,second))):
            restore(args.bin,root,i,backup,name,timeline,count,expected)
        sibling = root / "sibling"
        sibling.mkdir(mode=0o700)
        shutil.copytree(root / "branch-base", sibling / "branch-base")
        shutil.copytree(root / "archive", sibling / "archive")
        shutil.copyfile(sibling / "archive" / "00000002.history",
                        sibling / "archive" / "00000003.history")
        try:
            restore(args.bin, sibling, 4, sibling / "branch-base", "branch-next",
                    "latest", 2, second)
        except subprocess.CalledProcessError:
            assert "could not locate required checkpoint record" in (
                sibling / "restore-4.log").read_text()
        else:
            raise AssertionError("C accepted a higher sibling timeline as latest")
        restore(args.bin, sibling, 5, sibling / "branch-base", "branch-next",
                "current", 2, second)
        print("C latest rejects higher sibling history while current retains timeline 2 PASS", flush=True)
    finally:
        if args.root is None:shutil.rmtree(root)


if __name__=="__main__":
    main()
