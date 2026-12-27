"""Compare one-level RANGE catalog inspection with the pinned C server."""

import argparse
from contextlib import closing
from pathlib import Path

from partitioning import Connection, Pair, c_server, owned_server


def warning(connection, sql):
    notices = []
    receive = connection.receive

    def collect():
        kind, body = receive()
        if kind == b"N":
            fields = connection.error_fields(body)
            notices.append(tuple(fields.get(key) for key in ("S", "C", "M")))
        return kind, body

    connection.receive = collect
    try:
        connection.query(sql)
    finally:
        connection.receive = receive
    return notices


def catalog(pair):
    pair("CREATE TABLE ledger (k bigint, payload text) PARTITION BY RANGE (k)")
    pair("CREATE TABLE early PARTITION OF ledger FOR VALUES FROM (MINVALUE) TO (0)")
    pair("CREATE TABLE late PARTITION OF ledger FOR VALUES FROM (0) TO (MAXVALUE)")
    pair("CREATE INDEX ledger_payload ON ledger (payload)")
    pair("CREATE TABLE plain (k bigint)")

    checks = (
        "SELECT partrelid::regclass::text, partstrat, partnatts, partdefid, "
        "partattrs, partclass, partcollation, partexprs "
        "FROM pg_partitioned_table WHERE partrelid = 'ledger'::regclass",
        "SELECT pg_get_partkeydef('ledger'::regclass), pg_get_partkeydef('early'::regclass), "
        "pg_get_partkeydef('plain'::regclass)",
        "SELECT relname, relkind, relispartition, relfilenode=0, "
        "pg_get_expr(relpartbound, oid) FROM pg_class "
        "WHERE relname IN ('ledger','early','late','plain') ORDER BY relname",
        "SELECT relid, parentrelid, isleaf, level "
        "FROM pg_partition_tree('ledger'::regclass) ORDER BY level, relid",
        "SELECT relid, parentrelid, isleaf, level "
        "FROM pg_partition_tree('early'::regclass)",
        "SELECT relid, parentrelid, isleaf, level "
        "FROM pg_partition_tree('plain'::regclass)",
        "SELECT relid, parentrelid, isleaf, level "
        "FROM pg_partition_tree('ledger_payload'::regclass) ORDER BY level, relid",
        "SELECT relid FROM pg_partition_ancestors('early'::regclass)",
        "SELECT relid FROM pg_partition_ancestors('ledger'::regclass)",
        "SELECT relid FROM pg_partition_ancestors('plain'::regclass)",
        "SELECT relid FROM pg_partition_ancestors('ledger_payload'::regclass)",
        "SELECT pg_partition_root('early'::regclass), "
        "pg_partition_root('ledger'::regclass), pg_partition_root('plain'::regclass)",
        "SELECT pg_partition_root('ledger_payload'::regclass)",
    )
    for sql in checks:
        pair(sql)
    pair("SELECT pg_get_expr(relpartbound,0), "
         "pg_get_expr(relpartbound,'ledger'::regclass), "
         "pg_get_expr(relpartbound,reltoastrelid) FROM pg_class "
         "WHERE relname='early'")
    child_indexes = pair("SELECT inhrelid::regclass::text FROM pg_inherits "
                         "WHERE inhparent='ledger_payload'::regclass ORDER BY 1")
    for (child,) in child_indexes:
        pair(f"SELECT relid, parentrelid, isleaf, level "
             f"FROM pg_partition_tree('{child}'::regclass)")
        pair(f"SELECT relid FROM pg_partition_ancestors('{child}'::regclass)")
        pair(f"SELECT pg_partition_root('{child}'::regclass)")

    pair("BEGIN")
    pair("ALTER TABLE ledger DETACH PARTITION early")
    pair("SELECT relid, parentrelid, isleaf, level "
         "FROM pg_partition_tree('ledger'::regclass) ORDER BY level, relid")
    pair("SELECT pg_partition_root('early'::regclass)")
    pair("SELECT pg_get_expr(relpartbound, oid) FROM pg_class WHERE relname='early'")
    pair("ROLLBACK")
    for sql in checks[2:4]:
        pair(sql)

    pair("CREATE TABLE instants (k timestamptz) PARTITION BY RANGE (k)")
    pair("CREATE TABLE winter PARTITION OF instants "
         "FOR VALUES FROM (MINVALUE) TO ('2026-01-01 00:00:00+02')")
    pair("CREATE TABLE civil (k timestamp) PARTITION BY RANGE (k)")
    pair("CREATE TABLE spring PARTITION OF civil "
         "FOR VALUES FROM ('2026-01-01 00:00:00') TO (MAXVALUE)")
    pair("SELECT relname, pg_get_expr(relpartbound, oid) FROM pg_class "
         "WHERE relname IN ('winter','spring') ORDER BY relname")

    pair("INSERT INTO ledger VALUES (-2, 'a'), (2, 'b')")
    pair("VACUUM (ANALYZE) ledger")
    pair("SELECT relname, reltuples, relfilenode=0 FROM pg_class "
         "WHERE relname IN ('ledger','early','late') ORDER BY relname")
    pair("ANALYZE ledger")
    pair("SELECT relname, reltuples FROM pg_class "
         "WHERE relname IN ('ledger','early','late') ORDER BY relname")
    counters = ("SELECT relname, analyze_count FROM pg_stat_all_tables "
                "WHERE relname IN ('ledger','early','late') ORDER BY relname")
    pair(counters)
    pair("ANALYZE ledger, early")
    pair(counters)
    pair("ANALYZE ONLY ledger")
    pair(counters)
    only_warning = "VACUUM ONLY ledger"
    local_notice = warning(pair.local, only_warning)
    assert local_notice == warning(pair.reference, only_warning)
    assert local_notice == [
        ("WARNING", "01000", 'VACUUM ONLY of partitioned table "ledger" has no effect')]
    assert warning(pair.local, "VACUUM (ANALYZE) ONLY ledger") == warning(
        pair.reference, "VACUUM (ANALYZE) ONLY ledger")
    pair(counters)
    pair.restart()
    pair(counters)

    pair("CREATE TABLE mapped (k bigint, payload text) PARTITION BY RANGE (k)")
    pair("CREATE TABLE mapped_early PARTITION OF mapped FOR VALUES FROM (0) TO (10)")
    pair("CREATE TABLE mapped_late (payload text, k bigint)")
    pair("INSERT INTO mapped_early VALUES (1, 'one')")
    pair("INSERT INTO mapped_late VALUES ('eleven', 11)")
    pair("ALTER TABLE mapped ATTACH PARTITION mapped_late FOR VALUES FROM (10) TO (20)")
    pair("ANALYZE mapped")
    pair("SELECT relname, reltuples FROM pg_class "
         "WHERE relname IN ('mapped','mapped_early','mapped_late') ORDER BY relname")

    pair("CREATE TABLE orphan (k bigint) PARTITION BY RANGE (k)")
    empty_stats = ("SELECT relpages, reltuples, relhassubclass FROM pg_class "
                   "WHERE relname='orphan'")
    empty_count = ("SELECT analyze_count FROM pg_stat_all_tables "
                   "WHERE relname='orphan'")
    pair(empty_stats)
    pair("ANALYZE ONLY orphan")
    pair(empty_stats)
    pair(empty_count)
    pair("CREATE TABLE orphan_child PARTITION OF orphan FOR VALUES FROM(0) TO(10)")
    pair("INSERT INTO orphan VALUES(1),(2)")
    pair("ANALYZE ONLY orphan")
    pair(empty_stats)
    pair(empty_count)
    pair("CREATE INDEX orphan_historic_idx ON orphan(k)")
    pair("ALTER TABLE orphan DETACH PARTITION orphan_child")
    pair("CREATE INDEX orphan_new_idx ON orphan(k)")
    index_hints = ("SELECT relname, relhassubclass FROM pg_class "
                   "WHERE relname IN ('orphan','orphan_historic_idx','orphan_new_idx') "
                   "ORDER BY relname")
    pair(index_hints)
    pair(empty_stats)
    pair("ANALYZE ONLY orphan")
    pair(empty_stats)
    pair(empty_count)
    pair(index_hints)
    pair("ANALYZE ONLY orphan")
    pair(empty_count)
    pair("ALTER TABLE orphan ATTACH PARTITION orphan_child FOR VALUES FROM(0) TO(10)")
    pair("ALTER TABLE orphan DETACH PARTITION orphan_child")
    pair("ANALYZE ONLY orphan, ONLY orphan")
    pair(empty_count)
    pair.restart()
    pair(index_hints)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", required=True, type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("checks require Python assertions")
    with c_server(args.postgres_bin.resolve()) as port, owned_server() as server:
        with closing(Connection(port)) as reference, closing(Pair(server, reference)) as pair:
            catalog(pair)
            print(f"partition catalog: {pair.count} matched statements")


if __name__ == "__main__":
    main()
