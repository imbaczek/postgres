"""Exercise durable RANGE policy configuration and transaction-owned manual batches."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import signal
from threading import Event

from partitioning import Connection, owned_server, wait_on_relation


def run(connection, parent, as_of, limit):
    return connection.query(
        f"SELECT run_partition_maintenance('{parent}'::regclass, {as_of}, {limit})"
    )


def leaves(connection, parent):
    return connection.query(
        "SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid=i.inhrelid "
        f"WHERE i.inhparent='{parent}'::regclass ORDER BY c.relname"
    )


def main():
    if not __debug__:
        raise SystemExit("checks require Python assertions")
    with owned_server() as server:
        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE events (k bigint, payload text) PARTITION BY RANGE (k)")
            assert db.query(
                "SELECT configure_partition_maintenance('events'::regclass, "
                "0::bigint, 10::bigint, 3)"
            ) == [["1"]]
            assert run(db, "events", "5::bigint", 2) == [["2"]]
            assert len(leaves(db, "events")) == 2
            assert run(db, "events", "5::bigint", 2) == [["2"]]
            assert run(db, "events", "5::bigint", 2) == [["0"]]
            db.query("INSERT INTO events VALUES (15, 'ok')")
            assert db.query("SELECT payload FROM events WHERE k=15") == [["ok"]]
            assert db.observe("SELECT run_partition_maintenance('events'::regclass, 0::bigint, -1)") == ("error", "22023")
            assert db.observe("SELECT run_partition_maintenance('events'::regclass, 0::bigint, 0)") == ("error", "22023")
            assert db.observe("SELECT run_partition_maintenance('events'::regclass, 0::bigint, 130)") == ("error", "22023")
            db.query("BEGIN READ ONLY")
            assert db.observe("SELECT run_partition_maintenance('events'::regclass, 0::bigint, 1)") == ("error", "25006")
            db.query("ROLLBACK")

            db.query("BEGIN")
            assert db.query(
                "SELECT configure_partition_maintenance('events'::regclass, "
                "0::bigint, 10::bigint, 5)"
            ) == [["2"]]
            db.query("ROLLBACK")
            db.query("CREATE TABLE caller_witness (id integer)")
            db.query("BEGIN")
            db.query("INSERT INTO caller_witness VALUES (1)")
            assert run(db, "events", "45::bigint", 1) == [["1"]]
            db.query("ROLLBACK")
            assert db.query("SELECT id FROM caller_witness") == []
            assert len(leaves(db, "events")) == 4
            db.query("BEGIN")
            db.query("INSERT INTO caller_witness VALUES (2)")
            db.query("SAVEPOINT before_maintenance")
            assert run(db, "events", "45::bigint", 1) == [["1"]]
            db.query("ROLLBACK TO SAVEPOINT before_maintenance")
            db.query("COMMIT")
            assert db.query("SELECT id FROM caller_witness") == [["2"]]
            assert len(leaves(db, "events")) == 4
            db.query("BEGIN")
            db.query("SAVEPOINT policy_edit")
            assert db.query(
                "SELECT configure_partition_maintenance('events'::regclass, "
                "0::bigint, 10::bigint, 3)"
            ) == [["2"]]
            db.query("ROLLBACK TO SAVEPOINT policy_edit")
            assert db.query(
                "SELECT configure_partition_maintenance('events'::regclass, "
                "0::bigint, 10::bigint, 3)"
            ) == [["2"]]
            db.query("COMMIT")
            db.query("ALTER TABLE events RENAME TO events_new")
            assert run(db, "events_new", "5::bigint", 2) == [["0"]]

            db.query("CREATE TABLE months (k timestamp) PARTITION BY RANGE (k)")
            assert db.query(
                "SELECT configure_partition_maintenance('months'::regclass, "
                "timestamp '2024-01-31', interval '1 month', 1)"
            ) == [["1"]]
            assert run(db, "months", "timestamp '2024-03-15'", 2) == [["2"]]
            assert len(leaves(db, "months")) == 2
            db.query("CREATE TABLE utc_months (k timestamptz) PARTITION BY RANGE (k)")
            db.query(
                "SELECT configure_partition_maintenance('utc_months'::regclass, "
                "timestamptz '2024-01-31 05:00+00', interval '1 month', 2)"
            )
            utc_source = (
                "FROM plan_partition_maintenance("
                "'utc_months'::regclass, timestamptz '2024-01-31 05:00+00', "
                "interval '1 month', 2, timestamptz '2024-03-15 05:00+00')"
            )
            utc_plan = "SELECT lower_bound AT TIME ZONE 'UTC' " + utc_source
            db.query("SET TIME ZONE 'UTC'")
            utc_bounds = db.query(utc_plan)
            utc_names = db.query("SELECT partition_name " + utc_source)
            db.query("SET TIME ZONE 'America/New_York'")
            assert db.query(utc_plan) == utc_bounds
            assert run(db, "utc_months", "timestamptz '2024-03-15 05:00+00'", 3) == [["3"]]
            db.query(
                "INSERT INTO utc_months VALUES "
                "(timestamptz '2024-03-31 04:30+00'), "
                "(timestamptz '2024-03-31 05:30+00')"
            )
            assert db.query(
                "SELECT tableoid::regclass::text FROM utc_months ORDER BY k"
            ) == utc_names[:2]
            db.query("SET TIME ZONE 'UTC'")

            db.query("CREATE TABLE unconfigured (k bigint) PARTITION BY RANGE (k)")
            assert db.observe(
                "SELECT run_partition_maintenance('unconfigured'::regclass, 0::bigint, 1)"
            ) == ("error", "55000")
            assert db.observe(
                "SELECT configure_partition_maintenance('unconfigured'::regclass, "
                "0::bigint, 0::bigint, 1)"
            ) == ("error", "22023")
            db.query("CREATE TABLE conflicting (k bigint) PARTITION BY RANGE (k)")
            db.query(
                "SELECT configure_partition_maintenance('conflicting'::regclass, "
                "0::bigint, 10::bigint, 1)"
            )
            db.query("CREATE TABLE partial PARTITION OF conflicting FOR VALUES FROM (3) TO (10)")
            assert db.observe(
                "SELECT run_partition_maintenance('conflicting'::regclass, 5::bigint, 1)"
            ) == ("error", "42P17")
            assert len(leaves(db, "conflicting")) == 1
            [(occupied,)] = db.query(
                "SELECT partition_name FROM plan_partition_maintenance("
                "'unconfigured'::regclass, 0::bigint, 10::bigint, 0, 0::bigint)"
            )
            db.query(f"CREATE TABLE {occupied} (k bigint)")
            db.query(
                "SELECT configure_partition_maintenance('unconfigured'::regclass, "
                "0::bigint, 10::bigint, 0)"
            )
            assert db.observe(
                "SELECT run_partition_maintenance('unconfigured'::regclass, 0::bigint, 1)"
            ) == ("error", "42P07")
            db.query("DROP TABLE unconfigured CASCADE")
            db.query("CREATE TABLE unconfigured (k bigint) PARTITION BY RANGE (k)")
            assert db.observe(
                "SELECT run_partition_maintenance('unconfigured'::regclass, 0::bigint, 1)"
            ) == ("error", "55000")
            db.query("CREATE TABLE budgeted (k bigint) PARTITION BY RANGE (k)")
            db.query(
                "SELECT configure_partition_maintenance('budgeted'::regclass, "
                "0::bigint, 10::bigint, 1)"
            )
            [(blocked,)] = db.query(
                "SELECT partition_name FROM plan_partition_maintenance("
                "'budgeted'::regclass, 0::bigint, 10::bigint, 1, 0::bigint) "
                "WHERE lower_bound=10"
            )
            db.query(f"CREATE TABLE {blocked} (k bigint)")
            assert db.observe(
                "SELECT run_partition_maintenance('budgeted'::regclass, 0::bigint, 2)"
            ) == ("error", "42P07")
            assert len(leaves(db, "budgeted")) == 0
            assert run(db, "budgeted", "0::bigint", 1) == [["1"]]
            assert len(leaves(db, "budgeted")) == 1
            assert db.observe(
                "SELECT run_partition_maintenance('budgeted'::regclass, 0::bigint, 1)"
            ) == ("error", "42P07")
            db.query(f"DROP TABLE {blocked}")
            assert run(db, "budgeted", "0::bigint", 1) == [["1"]]

            db.query("BEGIN")
            assert run(db, "events_new", "205::bigint", 1) == [["1"]]
            entered = Event()
            waiter_pid = []

            def competing_batch():
                with closing(Connection(server.port)) as other:
                    waiter_pid.append(other.query("SELECT pg_backend_pid()")[0][0])
                    entered.set()
                    return run(other, "events_new", "205::bigint", 1)

            with closing(Connection(server.port)) as observer, ThreadPoolExecutor(max_workers=1) as pool:
                competing = pool.submit(competing_batch)
                assert entered.wait(5)
                wait_on_relation(observer, waiter_pid[0], competing)
                db.query("COMMIT")
                assert competing.result(timeout=15) == [["1"]]

        process = server.process
        server.stop(immediate=True)
        assert process.returncode == -signal.SIGKILL, process.returncode
        server.start()
        with closing(Connection(server.port)) as db:
            assert run(db, "events_new", "5::bigint", 2) == [["0"]]
            assert run(db, "events_new", "45::bigint", 1) == [["1"]]
            assert run(db, "events_new", "205::bigint", 2) == [["2"]]
            assert run(db, "months", "timestamp '2024-03-15'", 2) == [["0"]]
            db.query("BEGIN")
            assert run(db, "events_new", "305::bigint", 2) == [["2"]]
            process = server.process
            server.stop(immediate=True)
            assert process.returncode == -signal.SIGKILL, process.returncode
        server.start()
        with closing(Connection(server.port)) as db:
            assert run(db, "events_new", "305::bigint", 129) == [["4"]]
            assert run(db, "events_new", "305::bigint", 129) == [["0"]]
    print("partition maintenance run: durable policy, batches and rollback passed")


if __name__ == "__main__":
    main()
