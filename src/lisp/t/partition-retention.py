"""Exercise bounded, transaction-owned RANGE retention on a RAM disk."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
import signal

from partitioning import Connection, owned_server, wait_on_relation


def run(db, parent, as_of, limit=2):
    return db.query(
        "SELECT child_oid, bound, action FROM run_partition_retention("
        f"'{parent}'::regclass, {as_of}, {limit})"
    )


def members(db, parent):
    return db.query(
        "SELECT i.inhrelid::regclass::text FROM pg_inherits i "
        f"WHERE i.inhparent='{parent}'::regclass ORDER BY i.inhrelid"
    )


def main():
    if not __debug__:
        raise SystemExit("checks require Python assertions")
    with owned_server() as server:
        with closing(Connection(server.port)) as db:
            db.query("CREATE TABLE events (k bigint, payload text) PARTITION BY RANGE (k)")
            db.query("CREATE TABLE old PARTITION OF events FOR VALUES FROM (MINVALUE) TO (0)")
            db.query("CREATE TABLE prev PARTITION OF events FOR VALUES FROM (0) TO (10)")
            db.query("CREATE TABLE active PARTITION OF events FOR VALUES FROM (10) TO (20)")
            db.query("CREATE TABLE future PARTITION OF events FOR VALUES FROM (20) TO (MAXVALUE)")
            db.query("CREATE INDEX events_payload_idx ON events(payload)")
            db.query("INSERT INTO events VALUES (-1, 'old'), (5, 'prev'), (15, 'active')")
            old_oid = db.query("SELECT 'old'::regclass::oid")[0][0]
            prev_oid = db.query("SELECT 'prev'::regclass::oid")[0][0]
            prev_index = db.query(
                "SELECT indexrelid::regclass::text FROM pg_index "
                "WHERE indrelid='prev'::regclass"
            )[0][0]
            db.query("ALTER TABLE old RENAME TO archived")
            assert db.query(
                "SELECT configure_partition_maintenance("
                "'events'::regclass, 0::bigint, 10::bigint, 0)"
            ) == [["1"]]
            assert db.query(
                "SELECT configure_partition_retention('events'::regclass, 1, 'detach')"
            ) == [["2"]]
            assert db.observe(
                "SELECT configure_partition_retention('events'::regclass, -1, 'detach')"
            ) == ("error", "22023")
            assert db.observe(
                "SELECT configure_partition_retention('events'::regclass, 1, 'vacuum')"
            ) == ("error", "22023")
            db.query("BEGIN READ ONLY")
            assert db.observe(
                "SELECT configure_partition_retention('events'::regclass, 1, 'drop')"
            ) == ("error", "25006")
            db.query("ROLLBACK")
            db.query("BEGIN READ ONLY")
            assert db.observe(
                "SELECT * FROM run_partition_retention('events'::regclass, 15::bigint, 1)"
            ) == ("error", "25006")
            db.query("ROLLBACK")
            first = run(db, "events", "15::bigint", 1)
            assert first == [[
                old_oid, "FOR VALUES FROM (MINVALUE) TO ('0')", "detach"
            ]], first
            assert db.query("SELECT payload FROM archived") == [["old"]]
            assert db.query(
                "SELECT count(*) FROM pg_index WHERE indrelid='archived'::regclass"
            ) == [["1"]]
            assert run(db, "events", "15::bigint", 2) == []
            assert len(members(db, "events")) == 3
            assert db.query("SELECT payload FROM events ORDER BY k") == [["prev"], ["active"]]
            assert db.query(
                "SELECT configure_partition_retention('events'::regclass, 0, 'drop')"
            ) == [["3"]]
            db.query("BEGIN")
            db.query("SAVEPOINT retain")
            assert run(db, "events", "15::bigint", 2) == [[
                prev_oid, "FOR VALUES FROM ('0') TO ('10')", "drop"
            ]]
            db.query("ROLLBACK TO SAVEPOINT retain")
            assert len(members(db, "events")) == 3
            db.query("COMMIT")
            assert run(db, "events", "15::bigint", 2) == [[
                prev_oid, "FOR VALUES FROM ('0') TO ('10')", "drop"
            ]]
            assert db.query("SELECT to_regclass('prev')") == [[None]]
            assert db.query(f"SELECT to_regclass('{prev_index}')") == [[None]]
            assert db.query("SELECT payload FROM events") == [["active"]]
            assert db.query(
                "SELECT configure_partition_retention('events'::regclass, 0, 'none')"
            ) == [["4"]]
            assert run(db, "events", "100::bigint", 2) == []

            db.query("CREATE TABLE gaps (k bigint) PARTITION BY RANGE (k)")
            db.query("CREATE TABLE gap_old PARTITION OF gaps FOR VALUES FROM (-5) TO (0)")
            db.query("CREATE TABLE gap_new PARTITION OF gaps FOR VALUES FROM (30) TO (40)")
            db.query("SELECT configure_partition_maintenance('gaps'::regclass, 0::bigint, 10::bigint, 0)")
            db.query("SELECT configure_partition_retention('gaps'::regclass, 1, 'drop')")
            assert [row[1] for row in run(db, "gaps", "45::bigint")] == [
                "FOR VALUES FROM ('-5') TO ('0')"
            ]
            assert members(db, "gaps") == [["gap_new"]]

            db.query("CREATE TABLE restricted (k bigint) PARTITION BY RANGE (k)")
            db.query("CREATE TABLE ra PARTITION OF restricted FOR VALUES FROM (0) TO (10)")
            db.query("CREATE TABLE rb PARTITION OF restricted FOR VALUES FROM (10) TO (20)")
            db.query("CREATE VIEW dependent AS SELECT k FROM rb")
            db.query("SELECT configure_partition_maintenance('restricted'::regclass, 0::bigint, 10::bigint, 0)")
            db.query("SELECT configure_partition_retention('restricted'::regclass, 0, 'drop')")
            assert db.observe(
                "SELECT * FROM run_partition_retention('restricted'::regclass, 25::bigint, 2)"
            ) == ("error", "2BP01")
            assert len(members(db, "restricted")) == 2
            db.query("DROP VIEW dependent")
            assert len(run(db, "restricted", "25::bigint")) == 2
            assert members(db, "restricted") == []

            db.query("CREATE TABLE competing (k bigint) PARTITION BY RANGE (k)")
            db.query("CREATE TABLE competing_0 PARTITION OF competing FOR VALUES FROM (0) TO (10)")
            db.query("CREATE TABLE competing_1 PARTITION OF competing FOR VALUES FROM (10) TO (20)")
            db.query("SELECT configure_partition_maintenance('competing'::regclass, 0::bigint, 10::bigint, 0)")
            db.query("SELECT configure_partition_retention('competing'::regclass, 0, 'drop')")
            db.query("BEGIN")
            assert len(run(db, "competing", "25::bigint", 1)) == 1
            with closing(Connection(server.port)) as waiter, closing(Connection(server.port)) as observer:
                pid = waiter.query("SELECT pg_backend_pid()")[0][0]
                with ThreadPoolExecutor(max_workers=1) as pool:
                    pending = pool.submit(run, waiter, "competing", "25::bigint", 2)
                    wait_on_relation(observer, pid, pending)
                    db.query("COMMIT")
                    assert len(pending.result(10)) == 1
            assert members(db, "competing") == []

            db.query("CREATE TABLE racing (k bigint) PARTITION BY RANGE (k)")
            db.query("CREATE TABLE raced PARTITION OF racing FOR VALUES FROM (0) TO (10)")
            db.query("INSERT INTO raced VALUES (5)")
            db.query("SELECT configure_partition_maintenance('racing'::regclass, 0::bigint, 10::bigint, 0)")
            db.query("SELECT configure_partition_retention('racing'::regclass, 0, 'detach')")
            with ExitStack() as stack:
                holder, waiter, observer = [
                    stack.enter_context(closing(Connection(server.port)))
                    for _ in range(3)
                ]
                pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
                pid = waiter.query("SELECT pg_backend_pid()")[0][0]
                holder.query("BEGIN")
                assert holder.query("SELECT k FROM raced") == [["5"]]
                pending = pool.submit(run, waiter, "racing", "15::bigint", 1)
                try:
                    wait_on_relation(observer, pid, pending, reader_held=True)
                    assert holder.query("SELECT k FROM racing") == [["5"]]
                finally:
                    holder.query("COMMIT")
                assert pending.result(10)[0][2] == "detach"
                assert members(db, "racing") == []

            db.query("CREATE TABLE racing_write (k bigint) PARTITION BY RANGE (k)")
            db.query("CREATE TABLE wrote PARTITION OF racing_write FOR VALUES FROM (0) TO (10)")
            db.query("SELECT configure_partition_maintenance('racing_write'::regclass, 0::bigint, 10::bigint, 0)")
            db.query("SELECT configure_partition_retention('racing_write'::regclass, 0, 'drop')")
            with ExitStack() as stack:
                holder, waiter, observer = [
                    stack.enter_context(closing(Connection(server.port)))
                    for _ in range(3)
                ]
                pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
                pid = waiter.query("SELECT pg_backend_pid()")[0][0]
                holder.query("BEGIN")
                holder.query("INSERT INTO wrote VALUES (5)")
                pending = pool.submit(run, waiter, "racing_write", "15::bigint", 1)
                try:
                    wait_on_relation(observer, pid, pending, reader_held=True)
                    assert holder.query("SELECT k FROM racing_write") == [["5"]]
                finally:
                    holder.query("COMMIT")
                assert pending.result(10)[0][2] == "drop"
                assert members(db, "racing_write") == []

            db.query("CREATE TABLE rewriting (k bigint) PARTITION BY RANGE (k)")
            db.query("CREATE TABLE rewritten PARTITION OF rewriting FOR VALUES FROM (0) TO (10)")
            db.query("INSERT INTO rewritten VALUES (5)")
            db.query("SELECT configure_partition_maintenance('rewriting'::regclass, 0::bigint, 10::bigint, 0)")
            db.query("SELECT configure_partition_retention('rewriting'::regclass, 0, 'detach')")
            old_node = db.query("SELECT relfilenode FROM pg_class WHERE oid='rewritten'::regclass")
            with ExitStack() as stack:
                holder, rewriter, waiter, observer = [
                    stack.enter_context(closing(Connection(server.port)))
                    for _ in range(4)
                ]
                pool = stack.enter_context(ThreadPoolExecutor(max_workers=2))
                rewrite_pid = rewriter.query("SELECT pg_backend_pid()")[0][0]
                pid = waiter.query("SELECT pg_backend_pid()")[0][0]
                holder.query("BEGIN")
                assert holder.query("SELECT k FROM rewritten") == [["5"]]
                rewrite = pool.submit(rewriter.query, "VACUUM FULL rewritten")
                try:
                    wait_on_relation(observer, rewrite_pid, rewrite, reader_held=True)
                    pending = pool.submit(run, waiter, "rewriting", "15::bigint", 1)
                    wait_on_relation(observer, pid, pending)
                finally:
                    holder.query("COMMIT")
                rewrite.result(10)
                assert db.query(
                    "SELECT relfilenode FROM pg_class WHERE oid='rewritten'::regclass"
                ) != old_node
                assert pending.result(10)[0][2] == "detach"
                assert members(db, "rewriting") == []
                assert db.query("SELECT k FROM rewritten") == [["5"]]

            for kind in ("timestamp", "timestamptz"):
                name = f"temporal_{kind}"
                db.query(f"CREATE TABLE {name} (k {kind}) PARTITION BY RANGE (k)")
                db.query(
                    f"CREATE TABLE {name}_old PARTITION OF {name} "
                    "FOR VALUES FROM ('2024-01-31 00:00+00') TO ('2024-02-29 00:00+00')"
                )
                db.query(
                    f"CREATE TABLE {name}_active PARTITION OF {name} "
                    "FOR VALUES FROM ('2024-02-29 00:00+00') TO ('2024-03-31 00:00+00')"
                )
                db.query(
                    f"SELECT configure_partition_maintenance('{name}'::regclass, "
                    f"{kind} '2024-01-31 00:00+00', interval '1 month', 0)"
                )
                db.query(
                    f"SELECT configure_partition_retention('{name}'::regclass, 0, 'detach')"
                )
                for clock in ("infinity", "-infinity"):
                    assert db.observe(
                        "SELECT * FROM run_partition_retention("
                        f"'{name}'::regclass, {kind} '{clock}', 2)"
                    ) == ("error", "22023")
                assert run(db, name, f"{kind} '4714-11-24 00:00:00 BC'", 2) == []
                assert len(members(db, name)) == 2
                rows = run(db, name, f"{kind} '2024-03-15 00:00+00'", 2)
                assert len(rows) == 1 and rows[0][2] == "detach", rows
                assert "2024-01-31" in rows[0][1] and "2024-02-29" in rows[0][1]
                assert members(db, name) == [[f"{name}_active"]]
                db.query(
                    f"SELECT configure_partition_retention('{name}'::regclass, 0, 'none')"
                )
                assert db.observe(
                    "SELECT * FROM run_partition_retention("
                    f"'{name}'::regclass, {kind} 'infinity', 1)"
                ) == ("error", "22023")

                edge = f"edge_{kind}"
                db.query(f"CREATE TABLE {edge} (k {kind}) PARTITION BY RANGE (k)")
                db.query(
                    f"CREATE TABLE {edge}_leaf PARTITION OF {edge} "
                    "FOR VALUES FROM ('2024-01-01 00:00+00') TO ('2024-02-01 00:00+00')"
                )
                db.query(
                    f"SELECT configure_partition_maintenance('{edge}'::regclass, "
                    f"{kind} '2024-01-01 00:00+00', interval '1 month', 0)"
                )
                db.query(
                    f"SELECT configure_partition_retention('{edge}'::regclass, 0, 'drop')"
                )
                assert run(db, edge, f"{kind} '4714-11-24 00:00:00 BC'", 1) == []
                assert members(db, edge) == [[f"{edge}_leaf"]]

            db.query("CREATE TABLE replayed (k bigint) PARTITION BY RANGE (k)")
            for index in range(3):
                db.query(
                    f"CREATE TABLE replayed_{index} PARTITION OF replayed "
                    f"FOR VALUES FROM ({index * 10}) TO ({(index + 1) * 10})"
                )
            db.query(
                "SELECT configure_partition_maintenance("
                "'replayed'::regclass, 0::bigint, 10::bigint, 0)"
            )
            db.query("SELECT configure_partition_retention('replayed'::regclass, 0, 'drop')")
            assert len(run(db, "replayed", "35::bigint", 1)) == 1
            assert len(members(db, "replayed")) == 2

        process = server.process
        server.stop(immediate=True)
        assert process.returncode == -signal.SIGKILL, process.returncode
        server.start()
        with closing(Connection(server.port)) as db:
            assert len(members(db, "replayed")) == 2
            db.query("BEGIN")
            assert len(run(db, "replayed", "35::bigint", 1)) == 1
            process = server.process
            server.stop(immediate=True)
            assert process.returncode == -signal.SIGKILL, process.returncode
        server.start()
        with closing(Connection(server.port)) as db:
            assert len(members(db, "replayed")) == 2
            assert len(run(db, "replayed", "35::bigint", 2)) == 2
            assert members(db, "replayed") == []


if __name__ == "__main__":
    main()
