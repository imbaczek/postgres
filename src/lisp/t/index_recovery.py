"""Exercise native index publication on disposable servers and actual subscribers."""

from contextlib import closing
from pathlib import Path
import runpy
import subprocess

from interop.control_client import ControlClient
from partitioning import Connection, fixture, wait_for


recovery = runpy.run_path(str(Path(__file__).with_name("partition-recovery.py")))
COUNT = "SELECT count(*) FROM events"


def index_state(db, name):
    return db.query("SELECT c.relam,i.indclass::text,i.indisvalid,i.indisready,i.indislive "
                    "FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid "
                    f"WHERE c.relname='{name}'")


def check_serial_leaf(server, db, name, keys, absent):
    """KEYS are in heap insertion order, independent of the leaf's key order."""
    [[node]] = db.query(f"SELECT relfilenode FROM pg_class WHERE relname='{name}'")
    values = " ".join(str(int(key)) for key in keys)
    result = ControlClient(server.control_socket).control(
        f"""(flet ((lookup (i) (btree-search {int(node)} (encode-index-key (list i) '(:int4)))))
             (format t "~&INSERT-LEAF=~a~%"
                     (and (null (lookup {int(absent)}))
                          (loop for i in '({values}) for slot from 1
                                always (equal (lookup i) (list (cons 0 slot)))))))""")
    assert "INSERT-LEAF=T" in result, result


def crash(server, db, point, statement, verify):
    fixture["crash_during_statement"](server, db, point, statement)
    for attempt in range(2):
        server.start()
        with closing(Connection(server.port)) as recovered:
            verify(recovered)
        if not attempt:
            server.stop(immediate=True)
    print(f"PASS {point} with two restarts", flush=True)


def replay_changes(source, standby, change):
    """Apply one complete transaction and crash the native replica in redo."""
    primary, replica = (ControlClient(server.control_socket) for server in (source, standby))
    hooks = fixture["LISP"] / "t/physical-replay-native.lisp"
    for client in (primary, replica):
        client.control(f'(load "{hooks}")')
    replica.control("(physical-recovery-enable-streaming)")
    with closing(Connection(standby.port)) as reader:
        assert reader.query("SELECT pg_is_in_recovery()") == [["t"]]
        [[cursor]] = reader.query("SELECT pg_last_wal_replay_lsn()::text")
    change()
    frames = source.root / "events.bin"
    primary.control(f'(physical-test-export-wal (parse-replication-lsn "{cursor}") "{frames}")')
    replica.control(f'(physical-test-receive-file "{frames}")')
    recovery["crash_replay"](standby)


def logical_copy(source, target, verify):
    """Use the actual extension worker, including its initial schema bootstrap."""
    command = [str(fixture["LISP"] / "pg-lisp-subscribe"), "--slot", "events_slot",
               "--source-port", str(source.port), "--target-port", str(target.port),
               "--table", "events"]
    with (source.root / "worker.log").open("wb") as log, \
            subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT) as worker, \
            closing(Connection(target.port)) as reader:
        def until(query, rows):
            wait_for(query, lambda: worker.poll() is not None or
                     reader.observe(query)[2:3] == (rows,), timeout=40)
            assert worker.poll() is None, (source.root / "worker.log").read_text()[-2000:]

        try:
            until(COUNT, [["4001"]])
            verify(reader, until)
        finally:
            if worker.poll() is None:
                worker.terminate()
            worker.wait(timeout=10)
