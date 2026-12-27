"""Exercise opt-in temporal RANGE automation and committed ANALYZE delivery."""

from contextlib import closing
from datetime import datetime, timedelta, timezone
import shutil
import time

from partitioning import Connection, OwnedLisp, owned_server


def wait_for(predicate, timeout=20):
    deadline = time.monotonic() + timeout
    while True:
        value = predicate()
        if value:
            return value
        assert time.monotonic() < deadline, ("partition automation did not converge", value)
        time.sleep(0.1)


def verify_scheduler():
    day = datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
    def clock(offset):
        return (day + timedelta(days=offset)).strftime("%Y-%m-%d 00:00:00+00")

    with owned_server((('max_worker_processes', '0'),)) as server, closing(Connection(server.port)) as db:
        db.query("SET TIME ZONE 'UTC'")
        assert db.query(
            "SELECT oid, proargtypes::text, prorettype, proargnames::text "
            "FROM pg_proc WHERE oid=16012"
        ) == [["16012", "2205 16", "20", "{parent,enabled}"]]
        db.query("CREATE TABLE auto_events (k timestamptz, value integer) PARTITION BY RANGE(k)")
        db.query(
            "CREATE TABLE auto_old PARTITION OF auto_events "
            f"FOR VALUES FROM ('{clock(-3)}') TO ('{clock(-2)}')"
        )
        db.query(
            "SELECT configure_partition_maintenance('auto_events'::regclass, "
            f"timestamptz '{clock(0)}', interval '1 day', 1)"
        )
        db.query("SELECT configure_partition_retention('auto_events'::regclass, 0, 'detach')")
        db.query("BEGIN")
        db.query("SELECT configure_partition_automation('auto_events'::regclass, true)")
        assert db.observe(
            "SELECT configure_partition_maintenance('auto_events'::regclass, "
            f"timestamptz '{clock(0)}', interval '1 second', 1)"
        ) == ("error", "22023")
        db.query("ROLLBACK")
        time.sleep(1.2)
        assert db.query(
            "SELECT count(*) FROM pg_inherits WHERE inhparent='auto_events'::regclass"
        ) == [["1"]]
        db.query("SELECT configure_partition_automation('auto_events'::regclass, true)")

        def memberships():
            return db.query(
                "SELECT count(*) FROM pg_inherits WHERE inhparent='auto_events'::regclass"
            )

        wait_for(lambda: memberships() == [["2"]] and db.query(
            "SELECT inhrelid::regclass::text FROM pg_inherits "
            "WHERE inhparent='auto_events'::regclass AND inhrelid='auto_old'::regclass"
        ) == [])
        assert db.query("SELECT to_regclass('auto_old')") == [["auto_old"]]
        db.query(f"INSERT INTO auto_events VALUES (timestamptz '{clock(0)}', 7)")
        assert db.query("SELECT value FROM auto_events") == [["7"]]
        wait_for(lambda: int(db.query(
            "SELECT count(*) FROM pg_stat_user_tables s JOIN pg_inherits i "
            "ON s.relid=i.inhrelid WHERE i.inhparent='auto_events'::regclass "
            "AND s.autoanalyze_count > 0"
        )[0][0]) >= 2)
        db.query("SELECT configure_partition_automation('auto_events'::regclass, false)")
        assert memberships() == [["2"]]

        unix_origin = int(time.time()) - 1800
        unix_stride = 3600
        db.query("CREATE TABLE auto_big (k bigint, value integer) PARTITION BY RANGE(k)")
        db.query(
            "CREATE TABLE auto_big_old PARTITION OF auto_big "
            f"FOR VALUES FROM ({unix_origin - 3 * unix_stride}) "
            f"TO ({unix_origin - 2 * unix_stride})"
        )
        db.query(
            "SELECT configure_partition_maintenance('auto_big'::regclass, "
            f"{unix_origin}::bigint, {unix_stride}::bigint, 1)"
        )
        db.query("SELECT configure_partition_retention('auto_big'::regclass, 0, 'detach')")
        db.query("SELECT configure_partition_automation('auto_big'::regclass, true)")
        assert db.observe(
            "SELECT configure_partition_maintenance('auto_big'::regclass, "
            f"{unix_origin}::bigint, 1::bigint, 1)"
        ) == ("error", "22023")
        wait_for(lambda: int(db.query(
            "SELECT count(*) FROM pg_inherits WHERE inhparent='auto_big'::regclass"
        )[0][0]) >= 2 and db.query(
            "SELECT inhrelid FROM pg_inherits "
            "WHERE inhparent='auto_big'::regclass "
            "AND inhrelid='auto_big_old'::regclass"
        ) == [])
        db.query(f"INSERT INTO auto_big VALUES ({int(time.time())}, 9)")
        assert db.query("SELECT value FROM auto_big") == [["9"]]
        wait_for(lambda: int(db.query(
            "SELECT count(*) FROM pg_stat_user_tables s JOIN pg_inherits i "
            "ON s.relid=i.inhrelid WHERE i.inhparent='auto_big'::regclass "
            "AND s.autoanalyze_count > 0"
        )[0][0]) >= 2)
        db.query("SELECT configure_partition_automation('auto_big'::regclass, false)")

        db.query("CREATE TABLE auto_wait (k timestamptz) PARTITION BY RANGE(k)")
        db.query(
            "CREATE TABLE auto_wait_active PARTITION OF auto_wait "
            f"FOR VALUES FROM ('{clock(0)}') TO ('{clock(1)}')"
        )
        db.query(
            "SELECT configure_partition_maintenance('auto_wait'::regclass, "
            f"timestamptz '{clock(0)}', interval '1 day', 1)"
        )
        point = "before-partition-auto-action"
        marker = server.data / "pg_wal" / f"test-paused-{point}"
        resume = server.data / "pg_wal" / f"test-resume-{point}"
        marker.unlink(missing_ok=True)
        resume.unlink(missing_ok=True)
        server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
        db.query("SELECT configure_partition_automation('auto_wait'::regclass, true)")
        wait_for(marker.exists)
        with closing(Connection(server.port)) as holder:
            holder.query("BEGIN")
            assert holder.query("SELECT k FROM auto_wait") == []
            server.control("(setf pg::*wal-test-pause-at* nil)")
            resume.touch()
            assert db.query(
                "SELECT count(*) FROM pg_inherits WHERE inhparent='auto_wait'::regclass"
            ) == [["1"]]
            try:
                def retry():
                    [row] = db.query(
                        "SELECT queue_status, retry_count, next_retry_at, last_error, "
                        "next_action, next_lower, next_upper, work_performed "
                        "FROM partition_maintenance_status('auto_wait'::regclass)"
                    )
                    return row if row[0] == "backoff" else None

                blocked = wait_for(retry, timeout=10)
                assert blocked[1] == "1" and blocked[2] is not None, blocked
                assert "57014" in blocked[3], blocked
                assert blocked[4:] == ["create", clock(1), clock(2), "0"], blocked
                assert db.query(
                    "SELECT count(*) FROM pg_inherits WHERE inhparent='auto_wait'::regclass"
                ) == [["1"]]
            finally:
                resume.touch()
                holder.query("COMMIT")
        wait_for(lambda: db.query(
            "SELECT count(*) FROM pg_inherits WHERE inhparent='auto_wait'::regclass"
        ) == [["2"]])
        wait_for(lambda: db.query(
            "SELECT retry_count, next_retry_at, last_error, work_performed, queue_status "
            "FROM partition_maintenance_status('auto_wait'::regclass)"
        ) == [["0", None, None, "1", "idle"]])
        db.query("SELECT configure_partition_automation('auto_wait'::regclass, false)")

        db.query("CREATE TABLE auto_disabled (k timestamptz) PARTITION BY RANGE(k)")
        db.query(
            "SELECT configure_partition_maintenance('auto_disabled'::regclass, "
            f"timestamptz '{clock(0)}', interval '1 day', 1)"
        )
        point = "before-partition-auto-action"
        marker = server.data / "pg_wal" / f"test-paused-{point}"
        resume = server.data / "pg_wal" / f"test-resume-{point}"
        marker.unlink(missing_ok=True)
        resume.unlink(missing_ok=True)
        server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
        try:
            db.query("SELECT configure_partition_automation('auto_disabled'::regclass, true)")
            wait_for(marker.exists)
            db.query("SELECT configure_partition_automation('auto_disabled'::regclass, false)")
        finally:
            server.control("(setf pg::*wal-test-pause-at* nil)")
            resume.touch()
        wait_for(lambda: not marker.exists())
        time.sleep(1.2)
        assert db.query(
            "SELECT count(*) FROM pg_inherits WHERE inhparent='auto_disabled'::regclass"
        ) == [["0"]]

        db.query("CREATE TABLE auto_backlog (k timestamptz) PARTITION BY RANGE(k)")
        for offset in range(-4, 1):
            db.query(
                f"CREATE TABLE auto_backlog_m{-offset} PARTITION OF auto_backlog "
                f"FOR VALUES FROM ('{clock(offset)}') TO ('{clock(offset + 1)}')"
            )
        db.query(
            "SELECT configure_partition_maintenance('auto_backlog'::regclass, "
            f"timestamptz '{clock(0)}', interval '1 day', 0)"
        )
        db.query("SELECT configure_partition_retention('auto_backlog'::regclass, 0, 'detach')")
        db.query("CREATE TABLE auto_peer (k timestamptz) PARTITION BY RANGE(k)")
        db.query(
            "SELECT configure_partition_maintenance('auto_peer'::regclass, "
            f"timestamptz '{clock(0)}', interval '1 day', 0)"
        )
        marker.unlink(missing_ok=True)
        resume.unlink(missing_ok=True)
        server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
        try:
            db.query("SELECT configure_partition_automation('auto_backlog'::regclass, true)")
            wait_for(marker.exists)
            db.query("SELECT configure_partition_automation('auto_peer'::regclass, true)")
        finally:
            server.control("(setf pg::*wal-test-pause-at* nil)")
            resume.touch()
        wait_for(lambda: db.query(
            "SELECT count(*) FROM pg_inherits WHERE inhparent='auto_peer'::regclass"
        ) == [["1"]])
        assert int(db.query(
            "SELECT count(*) FROM pg_inherits WHERE inhparent='auto_backlog'::regclass"
        )[0][0]) > 1
        db.query("SELECT configure_partition_automation('auto_backlog'::regclass, false)")
        db.query("SELECT configure_partition_automation('auto_peer'::regclass, false)")
    print("partition automation: temporal/bigint creation, retention, races, fairness and ANALYZE passed")


def verify_promotion():
    day = datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
    origin = day.strftime("%Y-%m-%d 00:00:00+00")
    source = OwnedLisp(parameters=(("max_worker_processes", "0"),))
    target = OwnedLisp(parameters=(("max_worker_processes", "0"),))
    complete = False
    try:
        source.start()
        source.control("(sb-thread:make-thread (lambda () (pg::stop-maintenance-scheduler)))")
        wait_for(lambda: "T" in source.control(
            "(and pg::*maintenance-scheduler-closed-p* "
            "(not (sb-thread:thread-alive-p "
            "(pg::maintenance-scheduler-thread pg::*maintenance-scheduler*))))"
        ).splitlines())
        with closing(Connection(source.port)) as db:
            db.query("CREATE TABLE promoted_events (k timestamptz) PARTITION BY RANGE(k)")
            db.query(
                "SELECT configure_partition_maintenance('promoted_events'::regclass, "
                f"timestamptz '{origin}', interval '1 day', 1)"
            )
            db.query("SELECT configure_partition_automation('promoted_events'::regclass, true)")
            assert db.query(
                "SELECT count(*) FROM pg_inherits WHERE inhparent='promoted_events'::regclass"
            ) == [["0"]]
        target.data.mkdir(mode=0o700)
        source.control(f'(pg::physical-base-backup "{target.data}/" "partition_promotion")')
        target.start()
        target.control(f'(pg::physical-follow-start "127.0.0.1" {source.port} "partition_promotion")')
        with closing(Connection(target.port)) as db:
            assert db.query("SELECT pg_is_in_recovery()") == [["t"]]
            time.sleep(1.25)
            assert db.query(
                "SELECT count(*) FROM pg_inherits WHERE inhparent='promoted_events'::regclass"
            ) == [["0"]]
            assert db.query("SELECT pg_promote(true, 10)") == [["t"]]
            assert db.query("SELECT pg_is_in_recovery()") == [["f"]]
            wait_for(lambda: db.query(
                "SELECT count(*) FROM pg_inherits WHERE inhparent='promoted_events'::regclass"
            ) == [["2"]])
        complete = True
    finally:
        target.stop()
        source.stop()
        if complete:
            shutil.rmtree(target.root)
            shutil.rmtree(source.root)
        else:
            print(f"Retained partition promotion servers in {source.root} and {target.root}")
    print("partition automation: standby suppression and promotion passed")


def main():
    if not __debug__:
        raise SystemExit("checks require Python assertions")
    verify_scheduler()
    verify_promotion()


if __name__ == "__main__":
    main()
