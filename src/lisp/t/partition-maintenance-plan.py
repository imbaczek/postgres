"""Exercise the read-only RANGE maintenance preview on a disposable RAM cluster."""

import argparse
from contextlib import closing
from pathlib import Path

from partitioning import Connection, c_server, owned_server


def plan(connection, parent, origin, stride, horizon, as_of):
    return connection.query(
        "SELECT lower_bound, upper_bound, partition_name, action, related_relation "
        f"FROM plan_partition_maintenance('{parent}'::regclass, {origin}, "
        f"{stride}, {horizon}, {as_of})"
    )


def check_bigint(local, local_port):
    local.query("CREATE TABLE events (k bigint) PARTITION BY RANGE (k)")
    rows = plan(local, "events", "0::bigint", "10::bigint", 2, "-5::bigint")
    assert [row[:2] for row in rows] == [["-10", "0"], ["0", "10"], ["10", "20"]], rows
    assert [row[3] for row in rows] == ["create"] * 3, rows
    assert plan(local, "events", "0::bigint", "10::bigint", 2, "-5::bigint") == rows

    local.query("CREATE TABLE existing PARTITION OF events FOR VALUES FROM (0) TO (10)")
    rows = plan(local, "events", "0::bigint", "10::bigint", 1, "0::bigint")
    assert rows[0][2:] == ["existing", "present", "existing"], rows
    assert rows[1][3] == "create", rows
    local.query("BEGIN")
    assert plan(local, "events", "0::bigint", "10::bigint", 1, "0::bigint") == rows
    local.query("ROLLBACK")
    assert plan(local, "events", "0::bigint", "10::bigint", 1, "0::bigint") == rows

    name = rows[1][2]
    local.query(f"CREATE TABLE {name} (k bigint)")
    occupied = plan(local, "events", "0::bigint", "10::bigint", 1, "0::bigint")
    assert occupied[1][3:] == ["name_conflict", name], occupied
    local.query(f"DROP TABLE {name}")
    local.query(f"CREATE SEQUENCE {name}")
    sequence = plan(local, "events", "0::bigint", "10::bigint", 1, "0::bigint")
    assert sequence[1][3:] == ["name_conflict", name], sequence
    local.query("BEGIN")
    local.query(f"DROP SEQUENCE {name} CASCADE")
    reserved = plan(local, "events", "0::bigint", "10::bigint", 1, "0::bigint")
    assert reserved[1][3] == "name_conflict", reserved
    local.query("ROLLBACK")
    local.query(f"DROP SEQUENCE {name}")
    assert plan(local, "events", "0::bigint", "10::bigint", 1, "0::bigint")[1][3] == "create"

    local.query("CREATE TABLE partial PARTITION OF events FOR VALUES FROM (10) TO (15)")
    overlap = plan(local, "events", "0::bigint", "10::bigint", 2, "0::bigint")
    assert [row[3] for row in overlap] == ["present", "overlap", "create"], overlap
    assert overlap[1][-1] == "partial", overlap
    assert local.query("SELECT count(*) FROM pg_inherits WHERE inhparent='events'::regclass") == [["2"]]
    local.query("BEGIN")
    local.query("CREATE TABLE pending PARTITION OF events FOR VALUES FROM (20) TO (30)")
    assert plan(local, "events", "0::bigint", "10::bigint", 0, "20::bigint")[0][3] == "present"
    with closing(Connection(local_port)) as other:
        assert plan(other, "events", "0::bigint", "10::bigint", 0, "20::bigint")[0][3] == "create"
    local.query("ROLLBACK")
    assert plan(local, "events", "0::bigint", "10::bigint", 0, "20::bigint")[0][3] == "create"


def check_calendar(local, reference):
    for kind in ("timestamp", "timestamptz"):
        table = f"calendar_{kind}"
        local.query(f"CREATE TABLE {table} (k {kind}) PARTITION BY RANGE (k)")
        reference.query("SET TIME ZONE 'UTC'")
        origin = f"'2024-01-31 00:00:00+00'::{kind}"
        instant = f"'2024-02-29 12:00:00+00'::{kind}"
        rows = plan(local, table, origin, "interval '1 month'", 2, instant)
        expected = reference.query(
            f"SELECT ({origin} + interval '1 month' * n)::text, "
            f"({origin} + interval '1 month' * (n+1))::text "
            "FROM generate_series(1,3) AS n ORDER BY n"
        )
        assert [row[:2] for row in rows] == expected, (kind, rows, expected)
        assert [row[3] for row in rows] == ["create"] * 3, rows
        before_leap = plan(
            local, table, origin, "interval '1 month'", 1,
            f"'2024-02-28 12:00:00+00'::{kind}",
        )
        assert before_leap[0][0].startswith("2024-01-31 00:00:00"), before_leap

        cases = (
            ("2023-01-31", "1 month", -13),
            ("2024-01-31", "1 month", -2),
            ("2024-01-31", "1 month", 1),
            ("2024-02-29", "12 months", 3),
            ("2025-03-30", "3 months", 5),
            ("2024-02-29", "1 day", -3),
            ("2024-03-01", "36 hours", 4),
        )
        for day, interval, first in cases:
            origin = f"'{day} 00:00:00+00'::{kind}"
            stride = f"interval '{interval}'"
            expected = reference.query(
                f"SELECT ({origin} + {stride} * n)::text, "
                f"({origin} + {stride} * (n+1))::text "
                f"FROM generate_series({first}, {first + 2}) AS n ORDER BY n"
            )
            clock = reference.query(
                f"SELECT ({origin} + {stride} * {first} + interval '1 hour')::text"
            )[0][0]
            rows = plan(local, table, origin, stride, 2, f"'{clock}'::{kind}")
            assert [row[:2] for row in rows] == expected, (kind, day, interval, first, rows, expected)

    local.query("SET TIME ZONE 'America/New_York'")
    reference.query("SET TIME ZONE 'America/New_York'")
    origin = "timestamptz '2024-03-09 00:00:00+00'"
    rows = plan(
        local, "calendar_timestamptz", origin, "interval '1 day'", 2,
        "timestamptz '2024-03-10 12:00:00+00'",
    )
    absolute_utc_days = reference.query(
        f"SELECT ({origin} + interval '24 hours' * n)::text, "
        f"({origin} + interval '24 hours' * (n+1))::text "
        "FROM generate_series(1,3) AS n ORDER BY n"
    )
    assert [row[:2] for row in rows] == absolute_utc_days, (rows, absolute_utc_days)
    local.query("SET TIME ZONE 'UTC'")
    reference.query("SET TIME ZONE 'UTC'")


def check_errors(local):
    assert local.query(
        "SELECT to_regprocedure('plan_partition_maintenance(regclass,bigint,bigint,integer,bigint)')"
    )[0][0] is not None
    local.query("CREATE TABLE seconds (k timestamp(0)) PARTITION BY RANGE (k)")
    precision = local.observe(
        "SELECT * FROM plan_partition_maintenance('seconds'::regclass, "
        "timestamp '2024-01-01 00:00:00.5', interval '1 second', 0, "
        "timestamp '2024-01-01 00:00:00.5')"
    )
    assert precision == ("error", "22008"), precision
    assert local.observe(
        "SELECT * FROM plan_partition_maintenance('seconds'::regclass, "
        "timestamp '2024-01-01', interval '1 month 1 day', 0, timestamp '2024-01-01')"
    ) == ("error", "22023")
    for sql in (
        "SELECT * FROM plan_partition_maintenance(NULL::regclass, "
        "0::bigint, 10::bigint, 0, 0::bigint)",
        "SELECT * FROM plan_partition_maintenance('events'::regclass, "
        "NULL::bigint, 10::bigint, 0, 0::bigint)",
        "SELECT * FROM plan_partition_maintenance('events'::regclass, "
        "0::bigint, 10::bigint, NULL::integer, 0::bigint)",
        "SELECT * FROM plan_partition_maintenance('calendar_timestamp'::regclass, "
        "timestamp '2024-01-01', NULL::interval, 0, timestamp '2024-01-01')",
    ):
        assert local.query(sql) == [], sql
    for sql in (
        "SELECT * FROM plan_partition_maintenance('calendar_timestamp'::regclass, "
        "timestamptz '2024-01-01 00:00:00+00', interval '1 month', 0, "
        "timestamptz '2024-01-01 00:00:00+00')",
        "SELECT * FROM plan_partition_maintenance('calendar_timestamptz'::regclass, "
        "timestamp '2024-01-01', interval '1 month', 0, timestamp '2024-01-01')",
    ):
        result = local.observe(sql)
        assert result == ("error", "42804"), (sql, result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", required=True, type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("checks require Python assertions")
    with c_server(args.postgres_bin.resolve()) as port, owned_server() as server:
        with closing(Connection(port)) as reference, closing(Connection(server.port)) as local:
            check_bigint(local, server.port)
            check_calendar(local, reference)
            check_errors(local)
    print("partition maintenance plan: SQL preview and C calendar comparisons passed")


if __name__ == "__main__":
    main()
