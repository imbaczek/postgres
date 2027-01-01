"""Compare pgoutput v1 row images and commit boundaries across a publisher restart.

The compact WAL reader handles a fixed, single-column payload. These streams
include multi-column key changes, NULLs, multiple publications and TRUNCATE.
"""

import struct
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
from pathlib import Path

from binary_values import frame
from parking_wire import RawConnection, WireError
from subqueries_concurrency import wait_for_lock


# Each space separates transactions. Empty transactions must be suppressed.
STREAMS = {
    "hi": ("rf_hi", "I I U D D I T"),
    "lo": ("rf_lo", "I U D I D T"),
    "both": ("rf_hi,rf_lo", "II U U U U D D I T"),
    "all": ("rf_err,rf_hi,rf_all", "I II U U U U D D D I I T"),
    "ins": ("rf_insert", "I I I T"),
    "safe": ("rf_zero,rf_err", "I I I U D D D I T"),
    "fault": ("rf_err,rf_zero", "22012"),
    "unique": ("rf_unique", "I T"),
}


def prepare(port):
    # The DML database contains a partition tree. Logical decoding currently
    # requires ordinary relations throughout its own database.
    with closing(RawConnection(port)) as q:
        q.query("CREATE DATABASE rf_filter")
    with closing(RawConnection(port, database="rf_filter")) as q:
        q.query("CREATE TABLE rf_data (gone int, k int PRIMARY KEY, v text)")
        q.query("ALTER TABLE rf_data DROP COLUMN gone")
        q.query("CREATE PUBLICATION rf_hi FOR TABLE rf_data WHERE (k > 0)")
        q.query("CREATE PUBLICATION rf_lo FOR TABLE rf_data WHERE (k < 0)")
        q.query("CREATE PUBLICATION rf_all FOR TABLE rf_data")
        q.query("CREATE PUBLICATION rf_insert FOR TABLE rf_data WHERE (length(v) > 3) "
                "WITH (publish = 'insert,truncate')")
        # A filter's data errors belong to decoding, never the source write.
        # No filter wins outright. Other filters are ORed in request order.
        q.query("CREATE PUBLICATION rf_err FOR TABLE rf_data WHERE (10 / k > 0)")
        q.query("CREATE PUBLICATION rf_zero FOR TABLE rf_data WHERE (k = 0)")
        q.query("CREATE TABLE rf_no_pk(k int NOT NULL UNIQUE, v text)")
        q.query("CREATE PUBLICATION rf_unique FOR TABLE rf_no_pk WHERE (k > 0) "
                "WITH (publish = 'insert,truncate')")
        q.query("CREATE TABLE rf_wait(k int NOT NULL UNIQUE, v text)")
        for key in STREAMS:
            q.query(f"SELECT * FROM pg_create_logical_replication_slot('rf_{key}', 'pgoutput')")
        for sql in (
            "INSERT INTO rf_data VALUES (0, NULL)",
            "BEGIN",
            "INSERT INTO rf_data VALUES (-1, 'negative')",
            "INSERT INTO rf_data VALUES (1, 'pos')",
            "COMMIT",
            "UPDATE rf_data SET k = -2 WHERE k = -1",
            "UPDATE rf_data SET k = 2 WHERE k = -2",
            "UPDATE rf_data SET k = 3 WHERE k = 2",
            "UPDATE rf_data SET k = -3 WHERE k = 3",
            "BEGIN",
            "INSERT INTO rf_data VALUES (20, 'abort')",
            "ROLLBACK",
            "DELETE FROM rf_data WHERE k = 1",
            "DELETE FROM rf_data WHERE k = -3",
            "DELETE FROM rf_data WHERE k = 0",
            "ALTER PUBLICATION rf_hi SET TABLE rf_data WHERE (k > 10)",
            "INSERT INTO rf_data VALUES (2, 'newer')",
            "INSERT INTO rf_data VALUES (12, 'after')",
            "TRUNCATE rf_data",
            "INSERT INTO rf_no_pk VALUES (0, 'skip'), (1, 'unique')",
            "TRUNCATE rf_no_pk",
        ):
            q.query(sql)


def check_waiting_update(port, native, base, socket):
    """Install a publication after admission, while the writer is waiting."""
    with ExitStack() as stack:
        admin, holder, writer = [
            stack.enter_context(closing(RawConnection(port, database="rf_filter")))
            for _ in range(3)
        ]
        admin.query("SET statement_timeout = '5s'")
        admin.query("INSERT INTO rf_wait VALUES (1, 'old')")
        pid = int(writer.query("SELECT pg_backend_pid()")[0][0])
        holder.query("BEGIN")
        holder.query("UPDATE rf_wait SET v='holder' WHERE k=1")
        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(writer.query, "UPDATE rf_wait SET v='new' WHERE k=1")
            try:
                wait_for_lock(admin, future, pid, native, base, socket)
                admin.query("CREATE PUBLICATION rf_late FOR TABLE rf_wait")
            finally:
                holder.query("ROLLBACK")
            # C admits based on the statement's initial identity. The native
            # publisher freezes membership with each mutation, so it must
            # recheck to avoid emitting an unaddressable UPDATE.
            try:
                future.result(timeout=10)
            except WireError as exc:
                assert native and exc.sqlstate == "55000", exc
            else:
                assert not native, "UPDATE accepted with a newly required identity"
        assert admin.query("SELECT v FROM rf_wait") == [["old" if native else "new"]]
        admin.query("DROP PUBLICATION rf_late")


def row_change(payload):
    kind = chr(payload[0])
    offset = 5  # Skip the per-server relation OID.
    row = [kind]
    for tag in {"I": "N", "D": "K", "U": "KN"}[kind]:
        assert chr(payload[offset]) == tag and payload[offset+1:offset+3] == b"\0\2"
        offset += 3
        for _ in range(2):
            marker = payload[offset:offset+1]
            offset += 1
            if marker == b"n":
                row.append(None)
            else:
                assert marker == b"t", marker
                size, = struct.unpack_from("!I", payload, offset)
                offset += 4
                row.append(payload[offset:offset+size].decode())
                offset += size
    assert offset == len(payload)
    return tuple(row)


def transactions(port, key, publications):
    with closing(RawConnection(port, database="rf_filter")) as q:
        start = q.query("SELECT confirmed_flush_lsn FROM pg_replication_slots "
                        f"WHERE slot_name = 'rf_{key}'")[0][0]
    sql = (f"START_REPLICATION SLOT rf_{key} LOGICAL {start} "
           f"(proto_version '1', publication_names '{publications}')")
    with closing(RawConnection(port, replication="database", database="rf_filter")) as connection:
        connection.socket.settimeout(10)
        connection.socket.sendall(frame(b"Q", sql.encode() + b"\0"))
        relation_seen = False
        completed = []
        current = None
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            kind, body = connection.receive()
            if kind == b"E":
                raise WireError(connection.error_fields(body))
            if kind == b"W" or (kind == b"d" and body[:1] == b"k"):
                continue
            assert kind == b"d" and body[:1] == b"w", (kind, body[:25])
            payload = body[25:]
            action = chr(payload[0])
            if action == "B":
                assert current is None
                current = []
            elif action == "C":
                assert current
                completed.append(current)
                if current == [("T",)]:
                    return completed
                current = None
            elif action == "R":
                # Publishers can cache relation descriptions for different lifetimes.
                table = b"rf_no_pk" if key == "unique" else b"rf_data"
                # Default replica identity flags primary keys only, even when
                # the private stream can replicate using a UNIQUE constraint.
                flag = b"\0" if key == "unique" else b"\1"
                prefix = b"public\0" + table + b"\0d\0\2" + flag + b"k\0"
                assert payload[5:].startswith(prefix), (key, payload)
                relation_seen = True
            elif action == "T":
                assert relation_seen, (key, action)
                assert struct.unpack_from("!I", payload, 1) == (1,)
                current.append(("T",))
            else:
                assert relation_seen, (key, action)
                current.append(row_change(payload))
        raise AssertionError(("missing TRUNCATE", port, key, completed))


def check(reference, native):
    for key, (publications, actions) in STREAMS.items():
        if key == "fault":
            for port in (reference, native):
                try:
                    transactions(port, key, publications)
                except WireError as exc:
                    assert exc.sqlstate == actions, exc
                else:
                    raise AssertionError(("missing filter error", port))
            continue
        expected = transactions(reference, key, publications)
        actual = transactions(native, key, publications)
        summary = " ".join("".join(row[0] for row in txn) for txn in expected)
        assert summary == actions, (key, expected)
        assert actual == expected, (key, actual, expected)
    print("publication filters matched C for eight pgoutput streams after restart")


if __name__ == "__main__":
    ports = [int(p) for p in sys.argv[1:3]]
    if sys.argv[3] == "prepare":
        for port in ports:
            prepare(port)
            check_waiting_update(port, port == ports[1], Path(sys.argv[4]), sys.argv[5])
    else:
        assert sys.argv[3] == "restart"
        check(*ports)
