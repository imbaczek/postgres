"""Rotate native WAL with committed SQL writes on an owned test server."""

SEGMENT = 16 * 1024 * 1024


def lsn_number(value):
    high, low = value.split("/")
    return (int(high, 16) << 32) | int(low, 16)


def fill_native_wal(query, table, boundary, first=1):
    """Flush past a segment boundary and return the last consecutive ID inserted.

    These fixtures need real transactions for streaming and archive replay.
    Small integer inserts no longer generate a full page per commit.
    Use the PITR fixture's wide batches and check the LSN itself.
    TABLE is a fixture-owned (id integer, payload text) relation.
    """
    current = lsn_number(query("SELECT pg_current_wal_flush_lsn()")[0][0])
    last = first - 1
    payload = "p" * 900
    # An exactly aligned commit can still be in the old file. The next
    # append opens the new one and schedules the old segment's proof.
    # Allow 24 batches per remaining segment, including a partial one.
    segments = max(0, (boundary - current) // SEGMENT + 1)
    for _ in range(24 * segments):
        if current > boundary:
            break
        query(f"INSERT INTO {table} SELECT i,'{payload}' "
              f"FROM generate_series({last + 1},{last + 1000}) s(i)")
        last += 1000
        current = lsn_number(query("SELECT pg_current_wal_flush_lsn()")[0][0])
    if current <= boundary:
        raise AssertionError(f"{table} reached WAL position {current}, expected past {boundary}")
    return last


def write_pin_rows(port, table):
    """Keep 1,800 narrow autocommits as witnesses, then advance two segments."""
    from contextlib import closing
    from parking_wire import RawConnection

    with closing(RawConnection(port, "physical-pin-fixture")) as connection:
        query = connection.query
        start = lsn_number(query("SELECT pg_current_wal_flush_lsn()")[0][0])
        payload = "x" * 100
        for index in range(1800):
            query(f"INSERT INTO {table} VALUES ({index},'{payload}')")
        boundary = (start // SEGMENT + 2) * SEGMENT
        rows = fill_native_wal(query, "pin_padding", boundary)
        print(f"{table} plus {rows} padding rows flushed past {boundary}")


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser(description=write_pin_rows.__doc__)
    parser.add_argument("port", type=int)
    parser.add_argument("table", choices=("physical_pin_fixture", "data"))
    args = parser.parse_args()
    write_pin_rows(args.port, args.table)
