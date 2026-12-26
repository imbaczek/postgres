"""P15 automatic ANALYZE regression against owned PostgreSQL servers."""

import argparse
import contextlib
from importlib import import_module
from pathlib import Path
import runpy
import shutil
import signal
import subprocess
import time


HERE = Path(__file__).resolve().parent
fixture = runpy.run_path(str(HERE / "command-complete.py"))
planner = runpy.run_path(str(HERE / "planner-statistics.py"))
c_server = runpy.run_path(str(HERE / "view-performance.py"))["c_server"]
table_form = runpy.run_path(str(HERE / "autovacuum-freeze.py"))["table_form"]
expect_error = runpy.run_path(str(HERE / "concurrent-index-ddl.py"))["expect_error"]
Connection = fixture["Connection"]
RawConnection = import_module("parking_wire").RawConnection


def wait_for(read, expected, timeout=25):
    deadline = time.monotonic() + timeout
    while (actual := read()) != expected:
        assert time.monotonic() < deadline, (actual, expected)
        time.sleep(0.1)


def activity(db, name, view="pg_stat_user_tables"):
    [row] = db.query(
        "SELECT n_mod_since_analyze, analyze_count, autoanalyze_count, "
        "last_analyze IS NOT NULL, last_autoanalyze IS NOT NULL, "
        f"total_analyze_time, total_autoanalyze_time FROM {view} "
        f"WHERE schemaname='public' AND relname='{name}'")
    changes, manual, automatic = map(int, row[:3])
    assert row[3:5] == ["t" if manual else "f", "t" if automatic else "f"], row
    for value, count in zip(row[5:], (manual, automatic)):
        assert float(value) >= 0, row
        if not count:
            assert float(value) == 0, row
    return changes, manual, automatic


def estimate(db, name):
    return int(db.query(f"SELECT reltuples::int FROM pg_class WHERE relname='{name}'")[0][0])


def flush(db, server):
    if server is None:
        db.query("SELECT pg_stat_force_next_flush()")


def verify_combined_maintenance(db, server):
    # Each new heap qualifies for both jobs. Measuring its 111 rows raises
    # both thresholds to exactly 111, so deciding the second phase after
    # the first would skip it. The Lisp worker alternates its first selector.
    for name in ("both_first", "both_second"):
        db.query(f"CREATE TABLE {name} (i int) WITH ("
                 "autovacuum_analyze_threshold=0, autovacuum_analyze_scale_factor=1, "
                 "autovacuum_vacuum_insert_threshold=0, autovacuum_vacuum_insert_scale_factor=1)")
        db.query(f"INSERT INTO {name} SELECT generate_series(1,111)")
        flush(db, server)
        wait_for(lambda: activity(db, name), (0, 0, 1))
        assert estimate(db, name) == 111
        if server is None:
            wait_for(lambda: db.query("SELECT autovacuum_count FROM pg_stat_user_tables "
                                      f"WHERE relname='{name}'"), [["1"]])
        else:
            check = f"""(let ((job (getf (pg::autovacuum-status) :last)))
                          (and (equal (getf job :relation) "{name}")
                               (eq (getf job :outcome) :completed)))"""
            assert "\nT\n" in server.control(check)
        db.query(f"DROP TABLE {name}")


def verify_accounting(db, server):
    db.query("CREATE TABLE changes (i int) WITH (autovacuum_enabled=false)")
    db.query("BEGIN")
    db.query("INSERT INTO changes VALUES (1), (2), (3)")
    db.query("SAVEPOINT s")
    db.query("UPDATE changes SET i=7")
    db.query("DELETE FROM changes")
    db.query("ROLLBACK TO s")
    db.query("UPDATE changes SET i=4 WHERE i=3")
    db.query("DELETE FROM changes WHERE i=1")
    db.query("COMMIT")
    db.query("BEGIN")
    db.query("INSERT INTO changes VALUES (5)")
    db.query("ROLLBACK")
    flush(db, server)
    assert activity(db, "changes") == (5, 0, 0)
    db.query("VACUUM changes")
    assert activity(db, "changes", "pg_stat_all_tables") == (5, 0, 0)
    db.query("ANALYZE changes")
    assert activity(db, "changes") == (0, 1, 0)
    db.query("INSERT INTO changes VALUES (6), (7)")
    flush(db, server)
    db.query("BEGIN")
    db.query("INSERT INTO changes VALUES (8)")
    db.query("TRUNCATE changes")
    db.query("INSERT INTO changes VALUES (9)")
    db.query("COMMIT")
    flush(db, server)
    assert activity(db, "changes") == (3, 1, 0)
    db.query("VACUUM FULL changes")
    assert activity(db, "changes") == (3, 1, 0)
    db.query("VACUUM ANALYZE changes")
    assert activity(db, "changes") == (0, 2, 0)
    assert estimate(db, "changes") == 1
    db.query("INSERT INTO changes VALUES (10), (11)")
    flush(db, server)
    db.query("BEGIN")
    db.query("INSERT INTO changes VALUES (12)")
    db.query("ALTER TABLE changes ALTER COLUMN i TYPE bigint")
    db.query("INSERT INTO changes VALUES (13)")
    db.query("COMMIT")
    flush(db, server)
    assert activity(db, "changes") == (4, 2, 0), activity(db, "changes")
    db.query("DROP TABLE changes")


def verify_rewrite_accounting(db, server):
    db.query("CREATE TABLE rewrites(i int, j int, k int) WITH (autovacuum_enabled=false)")
    db.query("INSERT INTO rewrites(i) VALUES (1),(2)")
    flush(db, server)
    db.query("ANALYZE rewrites")
    db.query("INSERT INTO rewrites(i) VALUES (3),(4)")
    flush(db, server)
    db.query("BEGIN")
    db.query("INSERT INTO rewrites(i) VALUES (5)")
    db.query("ALTER TABLE rewrites ALTER COLUMN i TYPE bigint")
    # The new heap is visible to us, but the counters still describe the
    # committed relation. Include only surviving changes at commit.
    assert activity(db, "rewrites") == (2, 1, 0)
    db.query("SAVEPOINT s")
    db.query("INSERT INTO rewrites(i) VALUES (6),(7)")
    db.query("ROLLBACK TO s")
    db.query("RELEASE SAVEPOINT s")
    db.query("INSERT INTO rewrites(i) VALUES (8)")
    db.query("ALTER TABLE rewrites ALTER COLUMN j TYPE bigint")
    db.query("INSERT INTO rewrites(i) VALUES (9)")
    db.query("COMMIT")
    flush(db, server)
    assert activity(db, "rewrites") == (5, 1, 0)
    db.query("BEGIN")
    db.query("INSERT INTO rewrites(i) VALUES (10)")
    db.query("ALTER TABLE rewrites ALTER COLUMN k TYPE bigint")
    db.query("TRUNCATE rewrites")
    db.query("INSERT INTO rewrites(i) VALUES (11),(12)")
    db.query("COMMIT")
    flush(db, server)
    assert activity(db, "rewrites") == (7, 1, 0)
    assert db.query("SELECT i FROM rewrites ORDER BY i") == [["11"], ["12"]]
    db.query("DROP TABLE rewrites")


def verify_database_scope(port, db, server):
    # pg-lisp creates a database on first use.
    if server is None:
        db.query("CREATE DATABASE p15_other")
    db.query("CREATE TABLE same_name (id int) WITH (autovacuum_enabled=false)")
    db.query("INSERT INTO same_name VALUES (1)")
    flush(db, server)
    with contextlib.closing(RawConnection(port, database="p15_other")) as other:
        other.query("CREATE TABLE same_name (id int) WITH (autovacuum_analyze_threshold=0)")
        other.query("INSERT INTO same_name VALUES (2),(3)")
        flush(other, server)
        wait_for(lambda: activity(other, "same_name"), (0, 0, 1))
        assert estimate(other, "same_name") == 2
        assert activity(db, "same_name") == (1, 0, 0)
        assert estimate(db, "same_name") == -1
        other.query("DROP TABLE same_name")
    db.query("DROP TABLE same_name")


def verify_options(db):
    assert db.query("SHOW autovacuum_analyze_threshold") == [["50"]]
    assert db.query("SHOW autovacuum_analyze_scale_factor") == [["0.1"]]
    assert db.query("SELECT name, setting, context, vartype FROM pg_settings "
                    "WHERE name IN ('autovacuum_analyze_threshold', 'autovacuum_analyze_scale_factor') "
                    "ORDER BY name") == [
        ["autovacuum_analyze_scale_factor", "0.1", "sighup", "real"],
        ["autovacuum_analyze_threshold", "50", "sighup", "integer"]]
    for key in ("autovacuum_analyze_threshold", "autovacuum_analyze_scale_factor"):
        expect_error(db, f"SET {key}=1", "55P02")
        expect_error(db, f"CREATE TABLE bad_option (i int) WITH (toast.{key}=1)", "22023")
    db.query("CREATE TABLE plain_options (i int)")
    db.query("CREATE TABLE toast_options (i text)")
    for option in ("autovacuum_analyze_threshold=-1", "autovacuum_analyze_threshold=2147483648",
                   "autovacuum_analyze_scale_factor=100.1", "autovacuum_analyze_scale_factor='NaN'"):
        expect_error(db, f"ALTER TABLE plain_options SET ({option})", "22023")
    for key in ("autovacuum_analyze_threshold", "autovacuum_analyze_scale_factor"):
        # ALTER validates SET only against existing TOAST storage. RESET
        # removes the named option before validation, even if it was absent.
        db.query(f"ALTER TABLE plain_options SET (toast.{key}=1)")
        expect_error(db, f"ALTER TABLE toast_options SET (toast.{key}=1)", "22023")
        db.query(f"ALTER TABLE toast_options RESET (toast.{key})")
    assert db.query("SELECT reloptions FROM pg_class WHERE relname='plain_options'") == [[None]]
    db.query("ALTER TABLE plain_options SET (toast.autovacuum_analyze_threshold=1, "
             "autovacuum_analyze_threshold=2147483647)")
    assert db.query("SELECT reloptions FROM pg_class WHERE relname='plain_options'") == [
        ["{autovacuum_analyze_threshold=2147483647}"]]
    expect_error(db, "ALTER TABLE toast_options SET (autovacuum_analyze_threshold=7, "
                 "toast.autovacuum_analyze_threshold=1)", "22023")
    assert db.query("SELECT reloptions FROM pg_class WHERE relname='toast_options'") == [[None]]
    db.query("DROP TABLE plain_options")
    db.query("DROP TABLE toast_options")


def verify_threshold(db, server):
    db.query("CREATE TABLE exact (i int) WITH (autovacuum_enabled=false, "
             "autovacuum_vacuum_insert_threshold=-1, autovacuum_analyze_threshold=0, "
             "autovacuum_analyze_scale_factor=0.7)")
    db.query("INSERT INTO exact SELECT generate_series(1,90)")
    flush(db, server)
    db.query("ANALYZE exact")
    db.query("INSERT INTO exact SELECT generate_series(91,153)")
    flush(db, server)
    db.query("ALTER TABLE exact RESET (autovacuum_enabled)")
    db.query("CREATE TABLE vacuumed (i int) WITH (autovacuum_enabled=false, "
             "autovacuum_vacuum_insert_threshold=-1, autovacuum_analyze_threshold=0, "
             "autovacuum_analyze_scale_factor=1)")
    db.query("INSERT INTO vacuumed SELECT generate_series(1,1000)")
    flush(db, server)
    db.query("VACUUM vacuumed")
    assert estimate(db, "vacuumed") == 1000
    db.query("ALTER TABLE vacuumed RESET (autovacuum_enabled)")
    # A separate eligible table proves a worker pass actually ran at equality.
    db.query("CREATE TABLE ready (i int) WITH (autovacuum_analyze_threshold=0)")
    db.query("INSERT INTO ready VALUES (1)")
    flush(db, server)
    wait_for(lambda: activity(db, "ready"), (0, 0, 1))
    assert activity(db, "exact") == (63, 1, 0)
    assert activity(db, "vacuumed") == (1000, 0, 0)
    db.query("INSERT INTO vacuumed VALUES (1001)")
    db.query("INSERT INTO exact VALUES (154)")
    flush(db, server)
    wait_for(lambda: activity(db, "exact"), (0, 1, 1))
    assert estimate(db, "exact") == 154
    wait_for(lambda: activity(db, "vacuumed"), (0, 0, 1))
    assert estimate(db, "vacuumed") == 1001
    db.query("DROP TABLE vacuumed")
    db.query("DROP TABLE exact")
    db.query("DROP TABLE ready")


def verify_vacuum_density(db):
    db.query("CREATE TABLE growing (i int) WITH (autovacuum_enabled=false)")
    db.query("VACUUM growing")
    assert estimate(db, "growing") == 0
    db.query("INSERT INTO growing SELECT generate_series(1,5000)")
    plan = planner["evaluated_plan"](db, "SELECT i FROM growing", 5000)
    assert plan["Plan Rows"] > 1000, plan
    db.query("VACUUM growing")
    assert estimate(db, "growing") == 5000
    db.query("INSERT INTO growing SELECT generate_series(5001,10000)")
    plan = planner["evaluated_plan"](db, "SELECT i FROM growing", 10000)
    assert 9000 <= plan["Plan Rows"] <= 11000, plan
    assert estimate(db, "growing") == 5000
    db.query("DROP TABLE growing")


def verify_toast_rewrite(db, server):
    db.query("CREATE TABLE toasted (payload text) WITH (autovacuum_enabled=false)")
    db.query("ALTER TABLE toasted ALTER COLUMN payload SET STORAGE EXTERNAL")
    insert = "INSERT INTO toasted VALUES ('" + "q" * 5500 + "')"
    db.query(insert)
    flush(db, server)

    def toast_activity():
        [[oid]] = db.query("SELECT reltoastrelid FROM pg_class WHERE relname='toasted'")
        [[changes, automatic]] = db.query(
            "SELECT n_mod_since_analyze, autoanalyze_count FROM pg_stat_all_tables "
            f"WHERE schemaname='pg_toast' AND relid={oid}")
        return oid, int(changes), int(automatic)

    before = toast_activity()
    assert before[1:] == (3, 0), before
    db.query("VACUUM FULL toasted")
    assert estimate(db, "toasted") == 1
    assert toast_activity() == before
    db.query("BEGIN")
    for _ in range(2):
        db.query(insert)
        db.query("TRUNCATE toasted")
    db.query(insert)
    db.query("COMMIT")
    flush(db, server)
    # C only marks the owning table truncated in the statistics journal.
    assert activity(db, "toasted") == (2, 0, 0)
    assert toast_activity() == (before[0], 12, 0)
    db.query("DROP TABLE toasted")


def verify_skew(db, server):
    db.query("CREATE TABLE skew (i int) WITH (autovacuum_enabled=false, "
             "autovacuum_vacuum_insert_threshold=-1)")
    db.query("INSERT INTO skew SELECT generate_series(1,5000)")
    db.query("CREATE INDEX skew_i ON skew(i)")
    flush(db, server)
    db.query("ANALYZE skew")
    db.query("INSERT INTO skew SELECT 0 FROM generate_series(1,10000)")
    flush(db, server)
    assert activity(db, "skew") == (10000, 1, 0)
    query = "SELECT i FROM skew WHERE i=0"
    before = planner["evaluated_plan"](db, query, 10000)
    assert before["Plan Rows"] < 100 and any(
        node.get("Index Name") == "skew_i" for node in planner["plan_nodes"](before)), before
    db.query("ALTER TABLE skew RESET (autovacuum_enabled)")
    wait_for(lambda: activity(db, "skew"), (0, 1, 1))
    assert estimate(db, "skew") == 15000
    after = planner["evaluated_plan"](db, query, 10000)
    assert 7500 < after["Plan Rows"] < 12500 and any(
        node["Node Type"] == "Seq Scan" for node in planner["plan_nodes"](after)), after
    print(f"skew estimate {before['Plan Rows']} -> {after['Plan Rows']}, actual 10000", flush=True)


def verify_common(port, server=None):
    with contextlib.closing(Connection(port)) as db:
        if server is None:
            db.query("ALTER SYSTEM SET autovacuum_naptime = '1s'")
            db.query("SELECT pg_reload_conf()")
        verify_combined_maintenance(db, server)
        verify_accounting(db, server)
        verify_rewrite_accounting(db, server)
        verify_database_scope(port, db, server)
        verify_vacuum_density(db)
        verify_toast_rewrite(db, server)
        verify_options(db)
        verify_threshold(db, server)
        verify_skew(db, server)


@contextlib.contextmanager
def paused(server, point):
    wal = server.data / "pg_wal"
    marker = wal / f"test-paused-{point}"
    resume = wal / f"test-resume-{point}"
    server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
    try:
        yield lambda: fixture["wait_for_file"](marker, server.process)
    finally:
        server.control("(setf pg::*wal-test-pause-at* nil)")
        resume.touch()
        wait_for(marker.exists, False)


def verify_admission(server, db):
    db.query("CREATE TABLE policy_vacuum (i int) WITH (autovacuum_vacuum_insert_threshold=0, "
             "autovacuum_analyze_threshold=0)")
    with paused(server, "before-autovacuum-lock") as reached:
        db.query("INSERT INTO policy_vacuum VALUES (1)")
        reached()
        db.query("ALTER TABLE policy_vacuum SET (autovacuum_enabled=false)")
    stale = """(let ((job (getf (pg::autovacuum-status) :last)))
                 (and (equal (getf job :relation) "policy_vacuum")
                      (eq (getf job :outcome) :stale)))"""
    wait_for(lambda: "\nT\n" in server.control(stale), True)
    assert activity(db, "policy_vacuum") == (1, 0, 0)
    assert estimate(db, "policy_vacuum") == -1
    db.query("DROP TABLE policy_vacuum")

    # A standalone ANALYZE also keeps its threshold decision if another
    # backend updates reltuples while the worker is preparing to sample.
    db.query("CREATE TABLE remeasured (i int) WITH (autovacuum_analyze_threshold=0, "
             "autovacuum_analyze_scale_factor=1, autovacuum_vacuum_insert_threshold=-1)")
    with paused(server, "before-autoanalyze-lock") as reached:
        db.query("INSERT INTO remeasured SELECT generate_series(1,111)")
        reached()
        db.query("VACUUM remeasured")
        assert estimate(db, "remeasured") == 111
        assert activity(db, "remeasured") == (111, 0, 0)
    wait_for(lambda: activity(db, "remeasured"), (0, 0, 1))
    db.query("DROP TABLE remeasured")
    # A new scale factor must use the new density. Equality at 111 changes
    # no longer qualifies once the intervening VACUUM reports 111 rows.
    db.query("CREATE TABLE policy_changed (i int) WITH (autovacuum_analyze_threshold=0, "
             "autovacuum_analyze_scale_factor=0, autovacuum_vacuum_insert_threshold=-1)")
    with paused(server, "before-autoanalyze-lock") as reached:
        db.query("INSERT INTO policy_changed SELECT generate_series(1,111)")
        reached()
        db.query("VACUUM policy_changed")
        assert estimate(db, "policy_changed") == 111
        db.query("ALTER TABLE policy_changed SET (autovacuum_analyze_scale_factor=1)")
    create = "CREATE TABLE replaced (i int) WITH (autovacuum_analyze_threshold=0)"
    db.query(create)
    with paused(server, "before-autoanalyze-lock") as reached:
        db.query("INSERT INTO replaced VALUES (1)")
        reached()
        db.query("DROP TABLE replaced")
        db.query("CREATE TABLE replaced (i int) WITH (autovacuum_enabled=false)")
        db.query("INSERT INTO replaced VALUES (2),(3)")
    db.query("CREATE TABLE changed (i int) WITH (autovacuum_analyze_threshold=0)")
    with paused(server, "before-autoanalyze-lock") as reached:
        db.query("INSERT INTO changed VALUES (1)")
        reached()
        db.query("ALTER TABLE changed SET (autovacuum_analyze_threshold=10)")
    db.query("CREATE TABLE concurrent (i int) WITH (autovacuum_analyze_threshold=1)")
    with paused(server, "before-autoanalyze-publish") as reached:
        db.query("INSERT INTO concurrent VALUES (1),(2)")
        reached()
        db.query("INSERT INTO concurrent VALUES (3)")
        assert activity(db, "concurrent") == (3, 0, 0)
    wait_for(lambda: activity(db, "concurrent"), (0, 0, 1))
    [[elapsed]] = db.query("SELECT total_autoanalyze_time FROM pg_stat_user_tables "
                           "WHERE relname='concurrent'")
    assert float(elapsed) > 0, elapsed
    assert estimate(db, "concurrent") == 2
    assert db.query("SELECT count(*) FROM concurrent") == [["3"]]
    assert activity(db, "replaced") == (2, 0, 0)
    assert estimate(db, "replaced") == -1
    assert activity(db, "changed") == (1, 0, 0)
    assert estimate(db, "changed") == -1
    assert activity(db, "policy_changed") == (111, 0, 0)
    db.query("DROP TABLE policy_changed")
    db.query("DROP TABLE changed")
    db.query("DROP TABLE replaced")
    db.query("DROP TABLE concurrent")


def verify_busy(server, db):
    for name in ("busy", "other_heap"):
        db.query(f"CREATE TABLE {name} (i int) WITH (autovacuum_analyze_threshold=0)")
    node = f'(pg::pg-class-relfilenode {table_form("busy")})'
    assert ":HELD" in server.control(f"""
        (multiple-value-bind (nodes token) (pg::acquire-relation-maintenance-locks (list {node}))
          (setf (symbol-value 'pg::*p15-release*)
                (lambda () (pg::release-relation-maintenance-locks nodes token)))
          :held)""")
    try:
        db.query("INSERT INTO busy VALUES (1),(2)")
        db.query("INSERT INTO other_heap VALUES (1)")
        wait_for(lambda: activity(db, "other_heap"), (0, 0, 1))
        assert activity(db, "busy") == (2, 0, 0)
    finally:
        server.control("(unwind-protect (funcall (symbol-value 'pg::*p15-release*)) "
                       "(makunbound 'pg::*p15-release*))")
    wait_for(lambda: activity(db, "busy"), (0, 0, 1))
    db.query("DROP TABLE busy")
    db.query("DROP TABLE other_heap")


def verify_failed_publication(server, db):
    db.query("CREATE TABLE retry_sample (i int) WITH (autovacuum_analyze_threshold=0)")
    # Fail one actual catalog publication on the scheduler thread. Successful
    # sampling alone must leave the estimate and both counters unchanged.
    server.control("""
      (let ((save #'pg::save-catalog))
        (setf (symbol-value 'pg::*p15-save*) save
              (symbol-function 'pg::save-catalog)
              (lambda (&rest args)
                (when pg::*autoanalyze-stop-requested-p*
                  (error "P15 injected catalog failure"))
                (apply save args))))""")
    try:
        db.query("INSERT INTO retry_sample VALUES (1),(2)")
        log = server.root / "server.log"
        wait_for(lambda: b"P15 injected catalog failure" in log.read_bytes(), True)
        assert activity(db, "retry_sample") == (2, 0, 0)
        assert estimate(db, "retry_sample") == -1
    finally:
        server.control("""(progn
          (setf (symbol-function 'pg::save-catalog) (symbol-value 'pg::*p15-save*))
          (makunbound 'pg::*p15-save*))""")
    wait_for(lambda: activity(db, "retry_sample"), (0, 0, 1))
    assert estimate(db, "retry_sample") == 2
    db.query("DROP TABLE retry_sample")


def verify_ddl_cancellation(server, db):
    db.query("CREATE TABLE yield_sample (i int) WITH (autovacuum_analyze_threshold=0)")
    node = f'(pg::pg-class-relfilenode {table_form("yield_sample")})'
    with contextlib.closing(Connection(server.port)) as ddl:
        ddl.query("SET deadlock_timeout='50ms'")
        with paused(server, "before-autoanalyze-publish") as reached:
            db.query("INSERT INTO yield_sample VALUES (1),(2)")
            reached()
            ddl.send(b"Q", b"CREATE INDEX yield_idx ON yield_sample(i)\0")
            check = f"""(let ((node {node}))
               (sb-thread:with-mutex (pg::*relation-lock-mutex*)
                 (let ((token (gethash node pg::*relation-maintainers*)))
                   (and token (pg::relation-gate-token-cancel-requested-p token)))))"""
            wait_for(lambda: "\nT\n" in server.control(check), True, timeout=5)
        assert ddl.receive() == (b"C", b"CREATE INDEX\0")
        assert ddl.receive() == (b"Z", b"I")
    assert activity(db, "yield_sample") == (2, 0, 0)
    assert estimate(db, "yield_sample") == -1
    wait_for(lambda: activity(db, "yield_sample"), (0, 0, 1))
    db.query("DROP TABLE yield_sample")


def verify_reload(server, db):
    def reload_settings(enable):
        (server.data / "postgresql.auto.conf").write_text(
            f"autovacuum = {enable}\nautovacuum_analyze_threshold = 2\n"
            "autovacuum_analyze_scale_factor = 0.25\n")
        server.process.send_signal(signal.SIGHUP)
        wait_for(lambda: db.query("SHOW autovacuum"), [[enable]], timeout=60)

    db.socket.settimeout(60)
    reload_settings("off")
    assert db.query("SHOW autovacuum_analyze_threshold") == [["2"]]
    assert db.query("SHOW autovacuum_analyze_scale_factor") == [["0.25"]]
    db.query("CREATE TABLE configured (i int)")
    db.query("INSERT INTO configured VALUES (1),(2),(3),(4)")
    assert "\nT\n" in server.control("(null (pg::next-autoanalyze-job))")
    assert activity(db, "configured") == (4, 0, 0)
    reload_settings("on")
    wait_for(lambda: activity(db, "configured"), (0, 0, 1))
    db.query("INSERT INTO configured VALUES (5),(6),(7)")
    assert activity(db, "configured") == (3, 0, 1)
    db.query("INSERT INTO configured VALUES (8)")
    wait_for(lambda: activity(db, "configured"), (0, 0, 2))
    assert estimate(db, "configured") == 8
    db.query("DROP TABLE configured")


def shutdown_before_publication(server, db):
    point = "before-autoanalyze-publish"
    wal = server.data / "pg_wal"
    db.query("CREATE TABLE interrupted (i int) WITH (autovacuum_analyze_threshold=0)")
    server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
    db.query("INSERT INTO interrupted VALUES (1)")
    fixture["wait_for_file"](wal / f"test-paused-{point}", server.process)
    log = server.root / "server.log"
    start = log.stat().st_size
    try:
        server.process.send_signal(signal.SIGINT)
        wait_for(lambda: b"received fast shutdown request" in log.read_bytes()[start:], True, timeout=4)
    finally:
        (wal / f"test-resume-{point}").touch()
    assert server.process.wait(timeout=15) == 0
    server.stop()


def verify_catalog_replay(server):
    """Crash after the worker flushes its catalog record, before it writes the file."""
    catalog = server.data / "global/pg_catalog.dat"
    point = "after-catalog-wal-flush"
    marker = server.data / "pg_wal" / f"test-paused-{point}"
    with contextlib.closing(Connection(server.port)) as db:
        db.query("CREATE TABLE replayed (i int) WITH (autovacuum_analyze_threshold=0, "
                 "autovacuum_vacuum_insert_threshold=-1)")
        before = catalog.read_bytes()
        server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
        try:
            db.query("INSERT INTO replayed SELECT 0 FROM generate_series(1,300)")
            fixture["wait_for_file"](marker, server.process)
            assert catalog.read_bytes() == before
        finally:
            server.stop(immediate=True)
    server.start()
    with contextlib.closing(Connection(server.port)) as db:
        assert activity(db, "replayed") == (0, 0, 0)
        assert estimate(db, "replayed") == 300
        plan = planner["evaluated_plan"](db, "SELECT i FROM replayed WHERE i=0", 300)
        assert plan["Plan Rows"] == 300, plan
        db.query("DROP TABLE replayed")


def verify_lisp(server):
    server.start()
    verify_catalog_replay(server)
    verify_common(server.port, server)
    with contextlib.closing(Connection(server.port)) as db:
        verify_admission(server, db)
        verify_busy(server, db)
        verify_ddl_cancellation(server, db)
        verify_failed_publication(server, db)
        verify_reload(server, db)
        db.query("INSERT INTO skew VALUES (15001)")
        shutdown_before_publication(server, db)
    image = server.data / "global/pg_analyze.stat"
    previous = image.read_bytes()
    # A clean single-user recovery also consumes and saves the statistics.
    subprocess.run([HERE.parent / "pg-lisp.sh", "--single", "-D", server.data, "template1"],
                   stdin=subprocess.DEVNULL, check=True, timeout=60)
    server.parameters = (("autovacuum", "off"),)
    server.start()
    assert not image.exists()
    with contextlib.closing(Connection(server.port)) as db:
        assert activity(db, "interrupted") == (1, 0, 0)
        assert estimate(db, "interrupted") == -1
        assert estimate(db, "skew") == 15000
        assert activity(db, "skew") == (1, 1, 1)
    server.stop(immediate=True)
    server.start()
    with contextlib.closing(Connection(server.port)) as db:
        assert estimate(db, "skew") == 15000
        assert activity(db, "skew") == (0, 0, 0)
        db.query("ANALYZE skew")
        assert activity(db, "skew") == (0, 1, 0)
    server.stop()
    image.write_bytes(image.read_bytes()[:-1])
    server.start()
    with contextlib.closing(Connection(server.port)) as db:
        assert estimate(db, "skew") == 15001
        assert activity(db, "skew") == (0, 0, 0)
        assert b"ignoring analysis statistics" in (server.root / "server.log").read_bytes()
        db.query("INSERT INTO skew VALUES (15002)")
    server.stop()
    # A previous image has a valid checksum and the same relation identities.
    image.write_bytes(previous)
    server.start()
    with contextlib.closing(Connection(server.port)) as db:
        assert estimate(db, "skew") == 15001
        assert activity(db, "skew") == (0, 0, 0)
        assert b"stale analysis statistics" in (server.root / "server.log").read_bytes()
        assert not image.exists()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, help="also run the paired C reference")
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    if args.postgres_bin:
        with c_server(args.postgres_bin.resolve()) as port:
            verify_common(port)
        print("autoanalyze: C reference PASS", flush=True)
    server = fixture["OwnedLisp"]()
    try:
        verify_lisp(server)
    except BaseException:
        print(f"autoanalyze: retained artifacts={server.root}", flush=True)
        raise
    else:
        server.stop()
        shutil.rmtree(server.root)
    finally:
        server.stop()
    print("autoanalyze: Lisp PASS")


if __name__ == "__main__":
    main()
