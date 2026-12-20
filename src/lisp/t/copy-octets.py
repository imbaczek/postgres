"""COPY TO preserves configured text octets in raw protocol frames."""
import importlib.util
from pathlib import Path
import struct

spec = importlib.util.spec_from_file_location(
    "command_complete", Path(__file__).with_name("command-complete.py"))
wire = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wire)

VALUE = b"host=127.0.0.1 user=postgres password=public-fixture\xff\x80"


def check(port, sql_ascii=False):
    connection = wire.Connection(port)
    try:
        if sql_ascii:
            connection.query("SET client_encoding TO SQL_ASCII")
        connection.send(b"Q", b"SHOW primary_conninfo\0")
        rows = []
        while True:
            kind, body = connection.receive()
            assert kind != b"E", body
            if kind == b"D":
                assert body[:6] == struct.pack("!Hi", 1, len(VALUE)), body
                rows.append(body[6:])
            elif kind == b"Z":
                break
        assert rows == [VALUE], rows
        connection.send(b"Q", b"COPY (SELECT setting FROM pg_settings "
                        b"WHERE name='primary_conninfo') TO STDOUT\0")
        frames = []
        while True:
            kind, body = connection.receive()
            assert kind != b"E", body
            frames.append((kind, body))
            if kind == b"Z":
                break
        assert frames == [(b"H", b"\x00\x00\x01\x00\x00"),
                          (b"d", VALUE + b"\n"), (b"c", b""),
                          (b"C", b"COPY 1\0"), (b"Z", b"I")], frames
        assert connection.query("SELECT 1") == [["1"]]
    finally:
        connection.close()
    print("copy-octets: raw SHOW and COPY bytes, completion and connection recovery PASS")


def check_buffered_rows(port):
    connection = wire.Connection(port)

    def copy_frames(select):
        query = f"COPY ({select}) TO STDOUT"
        connection.send(b"Q", query.encode() + b"\0")
        frames = []
        while True:
            kind, body = connection.receive()
            frames.append((kind, body))
            if kind == b"Z":
                return frames

    try:
        start = (b"H", b"\x00\x00\x01\x00\x00")
        ready = (b"Z", b"I")
        frames = copy_frames("SELECT i FROM generate_series(1,3) AS g(i)")
        assert frames == [start, (b"d", b"1\n"), (b"d", b"2\n"), (b"d", b"3\n"),
                          (b"c", b""), (b"C", b"COPY 3\0"), ready], frames
        frames = copy_frames("SELECT 10/(2-i) FROM generate_series(1,3) AS g(i)")
        assert frames[:2] == [start, (b"d", b"10\n")], frames
        assert len(frames) == 4 and frames[3] == ready, frames
        kind, body = frames[2]
        assert kind == b"E" and b"C22012\0" in body, frames
        assert connection.query("SELECT 1") == [["1"]]

        # Alternate equal byte lengths in one reusable inline slot, cross
        # multiple frame batches, then bracket an oversized row with short ones.
        connection.query("CREATE TABLE copy_fields (id int, payload varchar(8192), n bigint)")
        fields = ["ab" * 50, "é" * 50, "x" * 98 + "\t\\", None] * 40 + ["one", "z" * 8192, "two"]
        rows = []
        expected = []
        for i, value in enumerate(fields):
            literal = "NULL" if value is None else "'" + value + "'"
            rows.append(f"({i},{literal},{-i})")
            text = r"\N" if value is None else value.replace("\\", "\\\\").replace("\t", r"\t")
            expected.append((b"d", f"{i}\t{text}\t{-i}\n".encode()))
        connection.query("INSERT INTO copy_fields VALUES " + ",".join(rows))
        # Heap insertion can fill earlier pages out of input order.
        order = [int(row[0]) for row in connection.query("SELECT id FROM copy_fields")]
        assert sorted(order) == list(range(len(fields)))
        frames = copy_frames("SELECT id,payload,n FROM copy_fields")
        assert frames[0] == (b"H", b"\x00\x00\x03" + b"\x00\x00" * 3)
        assert frames[1:-3] == [expected[i] for i in order]
        assert frames[-3:] == [(b"c", b""), (b"C", f"COPY {len(fields)}\0".encode()), ready]
    finally:
        connection.close()
    print("copy-octets: buffered rows before CopyDone and ErrorResponse PASS")


def run():
    server = wire.OwnedLisp()
    server.data.mkdir(mode=0o700)
    (server.data / "postgresql.conf").write_bytes(b"primary_conninfo='" + VALUE + b"'\n")
    try:
        server.start()
        check(server.port)
        check_buffered_rows(server.port)
    finally:
        server.stop()
        print(f"artifacts: {server.root}")


if __name__ == "__main__":
    run()
