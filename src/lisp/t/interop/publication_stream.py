"""Compare pgoutput v1 row images and commit boundaries across a publisher restart.

The compact WAL reader handles a fixed, single-column payload. These streams
include multi-column key changes, NULLs, multiple publications and TRUNCATE.
"""

import struct
import sys
import time
from contextlib import closing

from binary_values import frame
from parking_wire import RawConnection, WireError


# Each space separates transactions. Empty transactions must be suppressed.
STREAMS = {
    "hi": ("rf_hi", "I I U D D I T"),
    "lo": ("rf_lo", "I U D I D T"),
    "both": ("rf_hi,rf_lo", "II U U U U D D I T"),
    "all": ("rf_hi,rf_all", "I II U U U U D D D I I T"),
    "ins": ("rf_insert", "I I I T"),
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
        ):
            q.query(sql)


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
                assert payload[5:].startswith(b"public\0rf_data\0")
            elif action == "T":
                assert struct.unpack_from("!I", payload, 1) == (1,)
                current.append(("T",))
            else:
                current.append(row_change(payload))
        raise AssertionError(("missing TRUNCATE", port, key, completed))


def check(reference, native):
    for key, (publications, actions) in STREAMS.items():
        expected = transactions(reference, key, publications)
        actual = transactions(native, key, publications)
        summary = " ".join("".join(row[0] for row in txn) for txn in expected)
        assert summary == actions, (key, expected)
        assert actual == expected, (key, actual, expected)
    print("publication filters matched C for five pgoutput streams after restart")


if __name__ == "__main__":
    ports = [int(p) for p in sys.argv[1:3]]
    if sys.argv[3] == "prepare":
        for port in ports:
            prepare(port)
    else:
        assert sys.argv[3] == "restart"
        check(*ports)
