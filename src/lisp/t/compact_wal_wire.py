"""Read and acknowledge pgoutput for the one-column compact WAL fixtures."""

import contextlib
import struct
import time


def verify_compact_wal_slot(port, start, expected, *, acknowledge_with=None, before_last=None):
    from interop.parking_wire import RawConnection, WireError

    sql = (f"START_REPLICATION SLOT compact_wal_slot LOGICAL {start} "
           "(proto_version '1', publication_names 'compact_wal_pub')")
    body = sql.encode() + b"\0"
    with contextlib.closing(RawConnection(port, replication="database")) as connection:
        connection.socket.settimeout(15)
        connection.socket.sendall(b"Q" + struct.pack("!I", len(body) + 4) + body)
        kind, payload = connection.receive()
        if kind == b"E":
            raise WireError(connection.error_fields(payload))
        assert kind == b"W", (kind, payload)
        changes = []
        completed = 0
        deadline = time.monotonic() + 30
        while completed < len(expected):
            assert time.monotonic() < deadline, ("missing commit", completed, len(expected))
            kind, body = connection.receive()
            if kind == b"E":
                raise WireError(connection.error_fields(body))
            assert kind == b"d", kind
            if body[:1] == b"k":
                continue
            assert body[:1] == b"w", body[:1]
            payload = body[25:]
            action = payload[:1]
            if action in (b"D", b"I"):
                key = payload[13:]
                tag = b"K" if action == b"D" else b"N"
                assert payload[5:13] == tag + struct.pack("!HcI", 1, b"t", len(key)), payload
                changes.append((action, int(key)))
            elif action == b"C":
                expected_action, keys = expected[completed]
                assert sorted(changes) == [(expected_action, key) for key in keys], changes[:12]
                completed += 1
                if acknowledge_with is not None and completed == 1:
                    point = struct.unpack_from("!Q", payload, 10)[0]
                    status = struct.pack("!cQQQqB", b"r", point, point, point, 0, 0)
                    connection.socket.sendall(b"d" + struct.pack("!I", len(status) + 4) + status)
                    confirmed = f"{point >> 32:X}/{point & 0xFFFFFFFF:X}"
                    query = (f"SELECT confirmed_flush_lsn = '{confirmed}'::pg_lsn "
                             "FROM pg_replication_slots "
                             "WHERE slot_name='compact_wal_slot'")
                    ack_deadline = time.monotonic() + 10
                    while acknowledge_with.query(query) != [["t"]]:
                        assert time.monotonic() < ack_deadline, confirmed
                        time.sleep(0.05)
                changes = []
                if before_last is not None and completed == len(expected) - 1:
                    before_last()
            else:
                assert action in (b"B", b"R"), payload[:24]
        if acknowledge_with is not None:
            return confirmed
