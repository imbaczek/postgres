"""Exercise ownership and stale delivery of an automatic RANGE maintenance job."""

from contextlib import closing
import os
import signal
import time
from unittest.mock import patch

from partitioning import (Connection, PARTITION_ACTION_PAUSE, owned_server,
                          selected_partition_job, wait_for)


def configure(db, name, origin):
    db.query(f"CREATE TABLE {name}(k bigint) PARTITION BY RANGE(k)")
    db.query(f"SELECT configure_partition_maintenance('{name}'::regclass, "
             f"{origin}::bigint, 3600::bigint, 0)")


def count(db, name):
    return int(db.query(
        f"SELECT count(*) FROM pg_inherits WHERE inhparent='{name}'::regclass"
    )[0][0])


def completed(db, name, work="1"):
    [row] = db.query(
        "SELECT work_performed, queue_status, retry_count, pending_analyze "
        f"FROM partition_maintenance_status('{name}'::regclass)"
    )
    return row == [work, "idle", "0", "0"]


def capture(control, oid):
    result = control("""
        (progn
          (defparameter *test-delivery* (multiple-value-list (next-partition-auto-job)))
          (defparameter *test-key* (partition-auto-key (first *test-delivery*) (second *test-delivery*)))
          (defparameter *test-entry*
            (sb-thread:with-mutex (*partition-auto-lock*)
              (gethash *test-key* *partition-auto-entries*)))
          (assert *test-entry*)
          (pg-class-oid (second *test-delivery*)))
    """)
    assert oid in result.splitlines(), (oid, result)


def redeliver(control):
    result = control("""
        (destructuring-bind (database parent node generation job) *test-delivery*
          (declare (ignore parent node generation))
          (call-with-maintenance-backend
           database "retry" (lambda () (funcall job (constantly nil)))))
    """)
    assert ":STALE" in result.splitlines(), result


def same_action(server, db, origin):
    for name in ("manual_wins", "auto_wins"):
        configure(db, name, origin)
        [[oid]] = db.query(f"SELECT '{name}'::regclass::oid")
        run = f"SELECT run_partition_maintenance('{name}'::regclass, {origin}::bigint, 1)"
        with selected_partition_job(server, db, name) as control:
            capture(control, oid)
            if name == "manual_wins":
                db.query("BEGIN")
                assert db.query(run) == [["1"]]
                db.query(f"INSERT INTO {name} VALUES ({origin})")
                db.query("COMMIT")
        expected = "0" if name == "manual_wins" else "1"
        wait_for(f"{name} completion", lambda: completed(db, name, expected))
        redeliver(control)
        assert count(db, name) == 1 and completed(db, name, expected)
        assert db.query(run) == [["0"]]
        if name == "auto_wins":
            db.query(f"INSERT INTO {name} VALUES ({origin})")
        assert db.query(f"SELECT k FROM {name}") == [[str(origin)]]
    print("automatic/manual ownership and duplicate job delivery passed")


def replace_parent(server, db, origin):
    for change in ("rename", "drop"):
        name = f"prior_{change}"
        configure(db, name, origin)
        [[oid]] = db.query(f"SELECT '{name}'::regclass::oid")
        with selected_partition_job(server, db, name) as control:
            capture(control, oid)
            if change == "rename":
                db.query(f"ALTER TABLE {name} RENAME TO moved")
            else:
                db.query(f"DROP TABLE {name}")
            db.query(f"CREATE TABLE {name}(k bigint) PARTITION BY RANGE(k)")
        if change == "rename":
            wait_for("renamed parent", lambda: completed(db, "moved"))
            assert db.query("SELECT 'moved'::regclass::oid") == [[oid]]
            assert count(db, "moved") == 1
        else:
            # Keep the actual dropped entry until a later turn has retired it.
            # Reading only the replacement's SQL status would miss a stale failure.
            result = control("""
                (loop repeat 200
                      do (sb-thread:with-mutex (*partition-auto-lock*)
                           (unless (gethash *test-key* *partition-auto-entries*)
                             (return (or (partition-auto-entry-last-error *test-entry*)
                                         (partition-auto-entry-last-attempted-phase *test-entry*)
                                         :retired))))
                         (sleep 0.05))
            """)
            assert ":RETIRED" in result.splitlines(), result
        redeliver(control)
        assert db.query(f"SELECT '{name}'::regclass::oid") != [[oid]]
        assert count(db, name) == 0
    print("rename and drop/recreate preserved parent identity")


def replace_policy(server, db, origin):
    configure(db, "edited", origin)
    [[oid]] = db.query("SELECT 'edited'::regclass::oid")
    with selected_partition_job(server, db, "edited") as control:
        capture(control, oid)
        db.query("SELECT configure_partition_maintenance('edited'::regclass, "
                 f"{origin - 300}::bigint, 1800::bigint, 1)")
    wait_for("edited policy", lambda: completed(db, "edited", "2"))
    redeliver(control)
    assert count(db, "edited") == 2
    db.query(f"INSERT INTO edited VALUES ({origin - 300}), ({origin + 1500})")
    assert db.observe(f"INSERT INTO edited VALUES ({origin + 3300})") == ("error", "23514")
    print("changed policy replaced both bounds before the stale job could publish")


def during_reload(server, db, origin):
    log = server.root / "server.log"
    configure(db, "reload_range", origin)
    with selected_partition_job(server, db, "reload_range"):
        offset = log.stat().st_size
        server.process.send_signal(signal.SIGHUP)
        wait_for("code reload request", lambda: b"reloading code" in log.read_bytes()[offset:])
        assert b"reload complete" not in log.read_bytes()[offset:]
    wait_for("code reload", lambda: b"reload complete" in log.read_bytes()[offset:], timeout=180)
    assert server.process.poll() is None
    wait_for("reloaded worker", lambda: completed(db, "reload_range"))
    assert count(db, "reload_range") == 1
    print("reload drained automatic work and resumed on the same process")


def during_shutdown(server, db, origin):
    log = server.root / "server.log"
    configure(db, "stop_range", origin)
    with selected_partition_job(server, db, "stop_range"):
        offset = log.stat().st_size
        server.process.send_signal(signal.SIGINT)
        wait_for("fast shutdown", lambda: b"received fast shutdown request" in log.read_bytes()[offset:])
    assert server.process.wait(timeout=15) == 0
    server.stop()
    with patch.dict(os.environ, PG_WAL_TEST_PAUSE_AT=PARTITION_ACTION_PAUSE):
        server.start()
    marker = server.data / "pg_wal" / f"test-paused-{PARTITION_ACTION_PAUSE}"
    with closing(Connection(server.port)) as fresh:
        try:
            wait_for("fresh job", marker.exists)
            assert count(fresh, "stop_range") == 0
        finally:
            server.control("(setf *wal-test-pause-at* nil)")
            (server.data / "pg_wal" / f"test-resume-{PARTITION_ACTION_PAUSE}").touch()
        wait_for("fresh delivery", lambda: completed(fresh, "stop_range"))
        assert count(fresh, "stop_range") == 1
    print("shutdown left the selected action pending for the next writable server")


def main():
    if not __debug__:
        raise SystemExit("checks require Python assertions")
    with owned_server() as server, closing(Connection(server.port)) as db:
        origin = int(time.time()) - 60
        same_action(server, db, origin)
        replace_parent(server, db, origin)
        replace_policy(server, db, origin)
        during_reload(server, db, origin)
        during_shutdown(server, db, origin)


if __name__ == "__main__":
    main()
