"""Small trust-authenticated simple-query client for observing streamed rows."""
import socket
import struct


def explain_text(connection, statement):
    """Join the text plan rows for assertions that inspect the whole tree."""
    return "\n".join(line for (line,) in connection.query(statement))


class WireError(RuntimeError):
    def __init__(self, fields):
        self.fields = fields
        self.sqlstate = fields.get("C")
        super().__init__(f"{self.sqlstate}: {fields.get('M')}")


class RawConnection:
    def __init__(self, port, application_name="executor-parking", replication=False, *,
                 user="postgres", database="postgres"):
        self.socket = socket.create_connection(("127.0.0.1", port), timeout=120)
        self.rows_seen = []
        self.backend_key_data = None
        self.ready_status = None
        values = ("user", user, "database", database,
                  "application_name", application_name, "client_encoding", "UTF8")
        if replication:
            values += ("replication", replication if isinstance(replication, str) else "true")
        body = struct.pack("!I", 196608) + "\0".join(values).encode() + b"\0\0"
        self.socket.sendall(struct.pack("!I", len(body) + 4) + body)
        while True:
            kind, body = self.receive()
            if kind == b"R":
                assert body == struct.pack("!I", 0), "test server must use trust authentication"
            elif kind == b"E":
                self.socket.close()
                raise WireError(self.error_fields(body))
            elif kind == b"K":
                self.backend_key_data = body
            elif kind == b"Z":
                break

    def read_exact(self, size):
        data = bytearray()
        while len(data) < size:
            part = self.socket.recv(size - len(data))
            if not part:
                raise EOFError("server closed the test connection")
            data.extend(part)
        return bytes(data)

    def receive(self):
        kind = self.read_exact(1)
        length = struct.unpack("!I", self.read_exact(4))[0]
        assert 4 <= length <= 128 * 1024 * 1024, length
        body = self.read_exact(length - 4)
        if kind == b"Z":
            self.ready_status = body
        return kind, body

    @staticmethod
    def error_fields(body):
        fields = {}
        offset = 0
        while body[offset]:
            name = chr(body[offset])
            end = body.index(0, offset + 1)
            fields[name] = body[offset + 1:end].decode()
            offset = end + 1
        return fields

    @staticmethod
    def data_row(body):
        count = struct.unpack_from("!H", body)[0]
        offset, values = 2, []
        for _ in range(count):
            size = struct.unpack_from("!i", body, offset)[0]
            offset += 4
            assert size >= -1
            if size == -1:
                values.append(None)
            else:
                values.append(body[offset:offset + size].decode())
                offset += size
        assert offset == len(body)
        return values

    def query(self, sql):
        self.rows_seen = []
        body = sql.encode() + b"\0"
        self.socket.sendall(b"Q" + struct.pack("!I", len(body) + 4) + body)
        failure = None
        while True:
            kind, body = self.receive()
            if kind == b"D":
                self.rows_seen.append(self.data_row(body))
            elif kind == b"E":
                failure = WireError(self.error_fields(body))
            elif kind == b"Z":
                if failure:
                    raise failure
                return self.rows_seen

    def close(self):
        try:
            self.socket.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.socket.close()
