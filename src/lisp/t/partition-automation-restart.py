"""Exercise both sides of DDL commit, durable ANALYZE delivery and operator status."""

from contextlib import closing
from datetime import datetime, timedelta, timezone
from functools import partial
import os
import signal
import time
from unittest.mock import patch

from partitioning import (Connection, PARTITION_ACTION_PAUSE, owned_server,
                          selected_partition_job, wait_for as wait_for_event)


wait_for = partial(wait_for_event, "partition restart", timeout=20)


def status(db, parent):
    rows = db.query(
        "SELECT policy_revision, next_action, next_lower, next_upper, "
        "last_error, retry_count, pending_analyze, queue_status "
        f"FROM partition_maintenance_status('{parent}'::regclass)"
    )
    assert len(rows) == 1, rows
    return rows[0]


def verify_policy_format():
    """Reject unknown or unplannable policies before the scheduler can use them."""
    with owned_server() as server:
        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE policy_format(k bigint) PARTITION BY RANGE(k)")
            db.query("SELECT configure_partition_maintenance('policy_format'::regclass, "
                     "0::bigint, 3600::bigint, 1)")
            db.query("CHECKPOINT")
        server.stop()
        catalog = server.data / "global" / "pg_catalog.dat"
        saved = catalog.read_bytes()
        tag = b":PARTITION-MAINTENANCE-POLICY (:VERSION 1 "
        log = server.root / "server.log"
        cases = (
            (tag, tag.replace(b" 1 ", b" 2 "), b"Unsupported partition maintenance policy version 2"),
            (b":ORIGIN 0 ", b":ORIGIN 9223372036854775807 ", b"invalid partition maintenance grid"),
        )
        for field, corrupt, expected in cases:
            assert saved.count(field) == 1
            before = log.stat().st_size
            try:
                catalog.write_bytes(saved.replace(field, corrupt))
                server.start()
            except RuntimeError as error:
                assert "test server exited" in str(error), error
                failure = log.read_bytes()[before:]
                assert expected in failure, failure[-2000:]
            else:
                raise AssertionError(f"startup accepted {corrupt!r}")
            finally:
                server.stop()
                catalog.write_bytes(saved)
        server.start()
        with closing(Connection(server.port)) as db:
            assert status(db, "policy_format")[0] == "1"
    print("partition automation: cold-start policy format and grid checks passed")


def verify_precommit_recovery():
    """Crash after WAL catalog chunks, then inspect recovery before any retry can commit."""
    with owned_server((("max_worker_processes", "0"),)) as server:
        origin = int(time.time()) - 60
        wal = server.data / "pg_wal"
        selected = PARTITION_ACTION_PAUSE
        marker = wal / f"test-paused-{selected}"
        resume = wal / f"test-resume-{selected}"
        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE precommit(k bigint, witness integer) PARTITION BY RANGE(k)")
            db.query("CREATE TABLE active PARTITION OF precommit "
                     f"FOR VALUES FROM ({origin}) TO ({origin + 3600})")
            db.query(f"INSERT INTO precommit VALUES ({origin}, 7)")
            db.query("SELECT configure_partition_maintenance('precommit'::regclass, "
                     f"{origin}::bigint, 3600::bigint, 1)")
            with selected_partition_job(server, db, "precommit") as control:
                control('(setf *wal-test-pause-at* "after-page-images")')
            wait_for((wal / "test-paused-after-page-images").exists)
            process = server.process
            server.stop(immediate=True)
            assert process.returncode == -signal.SIGKILL, process.returncode
        assert not marker.exists() and not resume.exists()
        with patch.dict(os.environ, PG_WAL_TEST_PAUSE_AT=selected):
            server.start()
        with closing(Connection(server.port)) as db:
            try:
                wait_for(marker.exists)
                assert db.query("SELECT inhrelid::regclass::text FROM pg_inherits "
                                "WHERE inhparent='precommit'::regclass") == [["active"]]
                assert db.query("SELECT witness FROM precommit") == [["7"]]
                assert status(db, "precommit")[1:4] == [
                    "create", str(origin + 3600), str(origin + 7200)]
            finally:
                server.control("(setf pg::*wal-test-pause-at* nil)")
                resume.touch()
            wait_for(lambda: status(db, "precommit")[-1] == "idle")
            assert db.query("SELECT work_performed, pending_analyze "
                            "FROM partition_maintenance_status('precommit'::regclass)") == [["1", "0"]]
            assert db.query("SELECT count(*) FROM pg_inherits "
                            "WHERE inhparent='precommit'::regclass") == [["2"]]
            db.query(f"INSERT INTO precommit VALUES ({origin + 3600}, 8)")
            assert db.query("SELECT witness FROM precommit ORDER BY k") == [["7"], ["8"]]
    print("partition automation: uncommitted catalog discarded and retried once")


def verify_retention_recovery():
    with owned_server((("max_worker_processes", "0"),)) as server:
        origin = int(time.time()) - 60
        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE retained_range(k bigint, witness integer) PARTITION BY RANGE(k)")
            for index in (-2, -1, 0):
                low = origin + index * 3600
                high = low + 3600
                db.query(
                    f"CREATE TABLE retained_{-index} PARTITION OF retained_range "
                    f"FOR VALUES FROM ({low}) TO ({high})"
                )
                db.query(f"INSERT INTO retained_range VALUES ({low}, {index})")
            db.query(
                "SELECT configure_partition_maintenance('retained_range'::regclass, "
                f"{origin}::bigint, 3600::bigint, 0)"
            )
            db.query("SELECT configure_partition_retention('retained_range'::regclass, 0, 'detach')")
            point = "after-partition-auto-commit"
            marker = server.data / "pg_wal" / f"test-paused-{point}"
            server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
            db.query("SELECT configure_partition_automation('retained_range'::regclass, true)")
            wait_for(marker.exists)
            assert db.query(
                "SELECT count(*) FROM pg_inherits "
                "WHERE inhparent='retained_range'::regclass"
            ) == [["2"]]
        server.stop(immediate=True)
        server.start()
        with closing(Connection(server.port)) as db:
            wait_for(lambda: db.query(
                "SELECT count(*) FROM pg_inherits "
                "WHERE inhparent='retained_range'::regclass"
            ) == [["1"]])
            assert db.query("SELECT witness FROM retained_range") == [["0"]]
            assert db.query("SELECT witness FROM retained_2") == [["-2"]]
            assert db.query("SELECT witness FROM retained_1") == [["-1"]]
            assert status(db, "retained_range")[-1] == "idle"
    print("partition automation: post-commit retention resumed and preserved detached rows")


def verify_status_and_recovery():
    with owned_server((("max_worker_processes", "0"),)) as server:
        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE restart_range(k bigint, witness integer) PARTITION BY RANGE(k)")
            now = int(time.time())
            origin = now - 60
            db.query(
                "SELECT configure_partition_maintenance('restart_range'::regclass, "
                f"{origin}::bigint, 3600::bigint, 0)"
            )
            before = status(db, "restart_range")
            assert before[1:4] == ["create", str(origin), str(origin + 3600)], before
            assert before[-1] == "manual", before
            point = "after-partition-auto-commit"
            marker = server.data / "pg_wal" / f"test-paused-{point}"
            server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
            db.query("SELECT configure_partition_automation('restart_range'::regclass, true)")
            wait_for(marker.exists)
            assert db.query(
                "SELECT count(*) FROM pg_inherits "
                "WHERE inhparent='restart_range'::regclass"
            ) == [["1"]]
            committed = status(db, "restart_range")
            assert committed[1] is None, committed
            assert committed[-2:] == ["1", "analyze"], committed
            db.query(f"INSERT INTO restart_range VALUES ({origin}, 23)")
            child_oid, child = db.query(
                "SELECT inhrelid::oid, inhrelid::regclass::text FROM pg_inherits "
                "WHERE inhparent='restart_range'::regclass"
            )[0]
            db.query(f'ALTER TABLE "{child}" SET (autovacuum_enabled=false)')
            assert status(db, "restart_range")[-1] == "analyze_blocked"
            db.query(f'ALTER TABLE "{child}" SET (autovacuum_enabled=true)')
        server.stop(immediate=True)
        server.start()
        with closing(Connection(server.port)) as db:
            wait_for(lambda: db.query(
                "SELECT count(*) FROM pg_inherits "
                "WHERE inhparent='restart_range'::regclass"
            ) == [["1"]])
            wait_for(lambda: db.query(
                "SELECT sum(autoanalyze_count) FROM pg_stat_user_tables s "
                "JOIN pg_inherits i ON i.inhrelid=s.relid "
                "WHERE i.inhparent='restart_range'::regclass"
            ) == [["1"]], timeout=30)
            recovered = status(db, "restart_range")
            assert recovered[1] is None, recovered
            assert recovered[-2:] == ["0", "idle"], recovered
            assert db.query("SELECT witness FROM restart_range") == [["23"]]
            assert db.query("SELECT inhrelid::oid, inhrelid::regclass::text FROM pg_inherits "
                            "WHERE inhparent='restart_range'::regclass") == [[child_oid, child]]
            assert db.query("SELECT work_performed FROM "
                            "partition_maintenance_status('restart_range'::regclass)") == [["0"]]
            db.query("SELECT configure_partition_automation('restart_range'::regclass, false)")

            db.query("CREATE TABLE blocked_range(k bigint) PARTITION BY RANGE(k)")
            origin = int(time.time()) - 60
            db.query(
                "SELECT configure_partition_maintenance('blocked_range'::regclass, "
                f"{origin}::bigint, 3600::bigint, 0)"
            )
            name = db.query(
                "SELECT partition_name FROM plan_partition_maintenance("
                f"'blocked_range'::regclass, {origin}::bigint, 3600::bigint, "
                f"0, {int(time.time())}::bigint)"
            )[0][0]
            db.query("BEGIN")
            db.query(f'CREATE TABLE "{name}"(k bigint)')
            assert status(db, "blocked_range")[1] == "create"
            db.query("ROLLBACK")
            db.query(f'CREATE TABLE "{name}"(k bigint)')
            assert status(db, "blocked_range")[1] == "name_conflict"
            db.query("SELECT configure_partition_automation('blocked_range'::regclass, true)")
            wait_for(lambda: status(db, "blocked_range")[-1] == "paused")
            blocked = status(db, "blocked_range")
            assert "already in use" in blocked[4] and blocked[5] == "1", blocked
            db.query(f'DROP TABLE "{name}"')
            wait_for(lambda: db.query(
                "SELECT count(*) FROM pg_inherits "
                "WHERE inhparent='blocked_range'::regclass"
            ) == [["1"]])
            wait_for(lambda: status(db, "blocked_range")[-1] == "idle")
            history = db.query(
                "SELECT work_performed, last_success_at "
                "FROM partition_maintenance_status('blocked_range'::regclass)"
            )
            assert int(history[0][0]) >= 1 and history[0][1] is not None, history
            db.query("SELECT configure_partition_automation('blocked_range'::regclass, false)")
            time.sleep(1.2)
            assert db.query(
                "SELECT work_performed, last_success_at "
                "FROM partition_maintenance_status('blocked_range'::regclass)"
            ) == history

            db.query("CREATE TABLE blocked_retention(k bigint) PARTITION BY RANGE(k)")
            origin = int(time.time()) - 60
            db.query(
                "CREATE TABLE blocked_retention_old PARTITION OF blocked_retention "
                f"FOR VALUES FROM ({origin - 3600}) TO ({origin})"
            )
            db.query(
                "SELECT configure_partition_maintenance('blocked_retention'::regclass, "
                f"{origin}::bigint, 3600::bigint, 0)"
            )
            db.query("SELECT configure_partition_retention('blocked_retention'::regclass, 0, 'detach')")
            name = db.query(
                "SELECT partition_name FROM plan_partition_maintenance("
                f"'blocked_retention'::regclass, {origin}::bigint, 3600::bigint, "
                f"0, {int(time.time())}::bigint)"
            )[0][0]
            db.query(f'CREATE TABLE "{name}"(k bigint)')
            db.query("SELECT configure_partition_automation('blocked_retention'::regclass, true)")
            wait_for(lambda: status(db, "blocked_retention")[-1] == "paused")
            blocked_retention = status(db, "blocked_retention")
            assert blocked_retention[1:3] == ["name_conflict", str(origin)], blocked_retention
            assert db.query(
                "SELECT count(*) FROM pg_inherits "
                "WHERE inhparent='blocked_retention'::regclass"
            ) == [["1"]]
            db.query(f'DROP TABLE "{name}"')
            wait_for(lambda: status(db, "blocked_retention")[-1] == "idle")
            assert db.query(
                "SELECT inhrelid::regclass::text FROM pg_inherits "
                "WHERE inhparent='blocked_retention'::regclass"
            )[0][0] != "blocked_retention_old"

            db.query("CREATE TABLE admission_race(k bigint) PARTITION BY RANGE(k)")
            origin = int(time.time()) - 60
            db.query(
                "SELECT configure_partition_maintenance('admission_race'::regclass, "
                f"{origin}::bigint, 3600::bigint, 0)"
            )
            name = db.query(
                "SELECT partition_name FROM plan_partition_maintenance("
                f"'admission_race'::regclass, {origin}::bigint, 3600::bigint, "
                f"0, {int(time.time())}::bigint)"
            )[0][0]
            with selected_partition_job(server, db, "admission_race"):
                db.query(f'CREATE TABLE "{name}"(k bigint)')
            wait_for(lambda: status(db, "admission_race")[-1] == "paused")
            assert status(db, "admission_race")[1] == "name_conflict"
            db.query(f'DROP TABLE "{name}"')
            wait_for(lambda: status(db, "admission_race")[-1] == "idle")

            db.query("CREATE TABLE extreme_range(k bigint) PARTITION BY RANGE(k)")
            db.query(
                "SELECT configure_partition_maintenance('extreme_range'::regclass, "
                "-9223372036854775806::bigint, 9223372036854775807::bigint, 0)"
            )
            invalid = status(db, "extreme_range")
            assert invalid[1] == "plan" and invalid[-1] == "invalid", invalid
            assert invalid[4] is not None, invalid
            assert db.query("SELECT failed_action, failed_lower, failed_upper "
                            "FROM partition_maintenance_status('extreme_range'::regclass)") == [
                                ["plan", None, None]]
            db.query("SELECT configure_partition_automation('extreme_range'::regclass, true)")
            wait_for(lambda: int(status(db, "extreme_range")[5]) >= 1)
            retry_count = status(db, "extreme_range")[5]
            time.sleep(1.2)
            assert status(db, "extreme_range")[5] == retry_count
            origin = int(time.time()) - 60
            db.query(
                "SELECT configure_partition_maintenance('extreme_range'::regclass, "
                f"{origin}::bigint, 3600::bigint, 0)"
            )
            wait_for(lambda: db.query(
                "SELECT count(*) FROM pg_inherits "
                "WHERE inhparent='extreme_range'::regclass"
            ) == [["1"]])

            day = datetime.now(timezone.utc).replace(
                hour=0, minute=0, second=0, microsecond=0
            )
            origin_day = day.strftime("%Y-%m-%d 00:00:00+00")
            next_day = (day + timedelta(days=1)).strftime("%Y-%m-%d 00:00:00+00")
            old_day = (day - timedelta(days=1)).strftime("%Y-%m-%d 00:00:00+00")
            db.query("CREATE TABLE minbound_range(k timestamptz) PARTITION BY RANGE(k)")
            db.query(
                "CREATE TABLE minbound_old PARTITION OF minbound_range "
                f"FOR VALUES FROM (MINVALUE) TO ('{old_day}')"
            )
            db.query(
                "CREATE TABLE minbound_current PARTITION OF minbound_range "
                f"FOR VALUES FROM ('{origin_day}') TO ('{next_day}')"
            )
            db.query(
                "SELECT configure_partition_maintenance('minbound_range'::regclass, "
                f"timestamptz '{origin_day}', interval '1 day', 0)"
            )
            db.query("SELECT configure_partition_retention('minbound_range'::regclass, 0, 'detach')")
            bounds = status(db, "minbound_range")
            assert bounds[1:3] == ["detach", "MINVALUE"], bounds
    print("partition automation: post-commit restart, durable ANALYZE and status passed")


if __name__ == "__main__":
    verify_policy_format()
    verify_precommit_recovery()
    verify_status_and_recovery()
    verify_retention_recovery()
