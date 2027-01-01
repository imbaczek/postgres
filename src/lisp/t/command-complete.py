"""TX-01 regression: simple-query success follows durable autocommit.

Run from any directory with python3 src/lisp/t/command-complete.py.
Uses a disposable server, the existing WAL barrier, and the wire test client.
"""
from contextlib import closing
import os
from pathlib import Path
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

LISP = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(LISP / "t/interop"))
from subqueries import QueryConnection
from binary_values import parse, bind, frame
from control_client import ControlClient
from test_disk_space import require_test_disk_space

class Connection(QueryConnection):
    def __init__(self, port):
        super().__init__(port, "command-complete-regression")
        self.socket.settimeout(10)

    def send(self, kind, body):
        self.socket.sendall(kind + struct.pack("!I", len(body) + 4) + body)


class OwnedLisp:
    """Own a disposable server; retain its data and log for inspection after stop."""

    def __init__(self, parameters=()):
        self.parameters = tuple(parameters)
        require_test_disk_space(tempfile.gettempdir())
        self.root = Path(tempfile.mkdtemp(prefix="pg-transaction-response-"))
        self.data = self.root / "data"
        control_dir = self.root / "control"
        control_dir.mkdir(mode=0o700)
        self.control_socket = control_dir / "pg.sock"
        self.process = None
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            self.port = reservation.getsockname()[1]

    def start(self):
        assert self.process is None, "test server is already owned"
        require_test_disk_space(self.data)
        # An immediate stop leaves this fixture's Unix socket pathname behind.
        self.control_socket.unlink(missing_ok=True)
        with (self.root / "server.log").open("ab") as log:
            self.process = subprocess.Popen(
                [str(LISP / "pg-lisp.sh"), "-p", str(self.port), "-D", str(self.data),
                   "--control-socket", str(self.control_socket)]
                  + [argument for name, value in self.parameters
                     for argument in ("-c", f"{name}={value}")],
                # Backup and slot-copy checks require private child directories
                # even if the invoking test shell uses umask 022.
                cwd=LISP, stdout=log, stderr=subprocess.STDOUT, umask=0o077)
        deadline = time.monotonic() + 45
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                log_path = self.root / "server.log"
                tail = log_path.read_text(errors="replace")[-4096:]
                raise RuntimeError(f"test server exited; see {log_path}\n{tail}")
            # The private control socket appears near the end of startup.
            # Use it only to defer ss. Require both the owned SQL listener
            # and a successful query before handing the port to the test.
            if not self.control_socket.exists():
                time.sleep(0.005)
                continue
            listener = subprocess.check_output(
                ["ss", "-H", "-ltnp", f"sport = :{self.port}"], text=True)
            if f"pid={self.process.pid}," in listener:
                try:
                    connection = Connection(self.port)
                    try:
                        assert connection.query("SELECT 1") == [["1"]]
                    finally:
                        connection.close()
                    return
                except (OSError, EOFError):
                    pass
            time.sleep(0.01)
        raise TimeoutError(f"test server not ready; see {self.root / 'server.log'}")

    def control(self, expression, append_quit=True, timeout=15):
        response = subprocess.run(
            [os.environ.get("SBCL", "sbcl"), "--script", str(LISP / "t/control-client.lisp"),
               "unix", str(self.control_socket)],
            input=expression + ("\n(quit)\n" if append_quit else "\n"),
            text=True, capture_output=True, check=True, timeout=timeout)
        output = response.stdout + response.stderr
        assert ";; error:" not in output, output
        return output

    def stop(self, immediate=False):
        if self.process is None:
            return
        if self.process.poll() is None:
            if immediate:
                self.process.kill()
            else:
                self.process.send_signal(2)
            try:
                self.process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=5)
        self.process = None


def wait_for_file(path, process):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        if path.exists():
            return
        if process.poll() is not None:
            raise RuntimeError("test server exited before reaching the test barrier")
        time.sleep(0.02)
    raise TimeoutError(f"test barrier was not reached: {path}")


def crash_during_statement(server, connection, point, statement):
    marker = server.data / f"pg_wal/test-paused-{point}"
    marker.unlink(missing_ok=True)
    ControlClient(server.control_socket).control(f'(setf pg::*wal-test-pause-at* "{point}")')
    connection.send(b"Q", statement.encode() + b"\0")
    wait_for_file(marker, server.process)
    server.stop(immediate=True)
    marker.unlink()


def check_literal_batch_counts(connection):
    # Row 81 forces scalar replay after the first published batch.
    # Only the unindexed writer resumes batching for the suffix.
    for table in ("plain_batch", "indexed_batch"):
        connection.query(f"CREATE TABLE {table}(id int, payload text)")
        if table == "indexed_batch":
            connection.query(f"CREATE UNIQUE INDEX batch_id ON {table}(id)")
        values = [(i, "z" * 3000 if i == 81 else f"row-{i}") for i in range(160)]
        sql = f"INSERT INTO {table} VALUES " + ",".join(f"({i},'{v}')" for i, v in values)
        connection.send(b"Q", sql.encode() + b"\0")
        assert connection.receive() == (b"C", b"INSERT 0 160\0")
        assert connection.receive() == (b"Z", b"I")
        assert connection.query(f"SELECT id, payload FROM {table} ORDER BY id") == [
            [str(i), v] for i, v in values]


def check_batch_flush(server, connection, marker, resume):
    # COPY must ask for input even when earlier results are still buffered.
    connection.send(b"Q", b"BEGIN; COPY completion_rows FROM STDIN; ROLLBACK\0")
    assert connection.receive() == (b"C", b"BEGIN\0")
    assert connection.receive() == (b"G", b"\0\0\1\0\0")
    connection.send(b"d", b"5\n")
    connection.send(b"c", b"")
    assert connection.receive() == (b"C", b"COPY 1\0")
    assert connection.receive() == (b"C", b"ROLLBACK\0")
    assert connection.receive() == (b"Z", b"I")
    assert connection.query("SELECT id FROM completion_rows") == [["1"]]

    # A small ordinary batch fits in the socket buffer through commit.
    assert not marker.exists() and not resume.exists()
    server.control('(setf pg::*wal-test-pause-at* "after-page-images")')
    connection.send(b"Q", b"BEGIN; SELECT id FROM completion_rows; "
                    b"INSERT INTO completion_rows VALUES(6); COMMIT\0")
    wait_for_file(marker, server.process)
    assert not select.select([connection.socket], [], [], 0.5)[0], "early batch flush"
    resume.touch()
    assert connection.receive() == (b"C", b"BEGIN\0")
    assert connection.receive()[0] == b"T"
    assert connection.receive() == (b"D", struct.pack("!HI", 1, 1) + b"1")
    for tag in (b"SELECT 1", b"INSERT 0 1", b"COMMIT"):
        assert connection.receive() == (b"C", tag + b"\0")
    assert connection.receive() == (b"Z", b"I")
    server.control('(setf pg::*wal-test-pause-at* nil)')
    assert connection.query("SELECT id FROM completion_rows ORDER BY id") == [["1"], ["6"]]


def pipeline_insert(connection, row):
    connection.socket.sendall(
        parse(f"INSERT INTO completion_rows VALUES({row})") + bind()
        + frame(b"E", b"\0" + struct.pack("!I", 0)) + frame(b"H", b""))
    assert connection.receive() == (b"1", b"")
    assert connection.receive() == (b"2", b"")
    assert connection.receive() == (b"C", b"INSERT 0 1\0")


def check_pipeline_query(server, connection):
    # libpq_pipeline.c test_pipeline_simple_query exits pipeline mode after
    # Flush. The next simple Query must commit the INSERT even without Sync.
    sql = "SELECT id FROM completion_rows WHERE id >= 7 ORDER BY id"
    with closing(Connection(server.port)) as observer:
        pipeline_insert(connection, 7)
        assert observer.query(sql) == []
        assert connection.query(sql) == [["7"]]
        assert connection.commands == ["SELECT 1"]
        assert connection.ready_status == b"I"
        assert observer.query(sql) == [["7"]]
        connection.send(b"S", b"")
        assert connection.receive() == (b"Z", b"I")

        # A failed Query and a block promoted to explicit BEGIN must still
        # be able to roll back the preceding Execute.
        pipeline_insert(connection, 8)
        assert connection.observe("SELECT 1 / 0") == ("error", "22012")
        assert connection.ready_status == b"I"
        pipeline_insert(connection, 9)
        connection.send(b"Q", b"BEGIN\0")
        assert connection.receive() == (b"C", b"BEGIN\0")
        assert connection.receive() == (b"Z", b"T")
        assert connection.query(sql) == [["7"], ["9"]]
        connection.query("ROLLBACK")
        assert observer.query(sql) == [["7"]]

        pipeline_insert(connection, 10)
        connection.send(b"Q", b"\0")
        assert connection.receive() == (b"I", b"")
        assert connection.receive() == (b"Z", b"I")
        # Crash with the original socket open, before any Sync or Terminate.
        server.stop(immediate=True)
    server.start()
    with closing(Connection(server.port)) as after:
        assert after.query(sql) == [["7"], ["10"]]


def run():
    server = OwnedLisp()
    connection = None
    resume = server.data / "pg_wal/test-resume-after-page-images"
    marker = server.data / "pg_wal/test-paused-after-page-images"
    try:
        server.start()
        connection = Connection(server.port)
        check_literal_batch_counts(connection)
        connection.query("CREATE TABLE completion_rows(id int)")
        connection.query("INSERT INTO completion_rows VALUES(0)")
        connection.query("DELETE FROM completion_rows")
        connection.query("CHECKPOINT")
        server.control('(setf pg::*wal-test-pause-at* "after-page-images")')
        connection.send(b"Q", b"INSERT INTO completion_rows VALUES(1)\0")
        wait_for_file(marker, server.process)
        # INSERT has no preceding row frames: any response here is premature.
        assert not select.select([connection.socket], [], [], 0.5)[0], (
            "autocommit sent a response before its commit record")
        resume.touch()
        frames = []
        while True:
            kind, body = connection.receive()
            frames.append((kind, body))
            if kind == b"Z":
                break
        assert frames == [(b"C", b"INSERT 0 1\0"), (b"Z", b"I")], frames
        server.stop(immediate=True)
        connection.close()
        connection = None
        server.start()
        connection = Connection(server.port)
        assert connection.query("SELECT id FROM completion_rows") == [["1"]]
        # Explicit transaction statements must report completion before COMMIT.
        connection.query("BEGIN")
        connection.query("INSERT INTO completion_rows VALUES(2)")
        connection.query("ROLLBACK")
        assert connection.query("SELECT id FROM completion_rows") == [["1"]]
        # Extended Execute completes before Sync commits its implicit block.
        pipeline_insert(connection, 3)
        # End that block and execute another transaction control command in
        # the same simple-query message: its outer deferred tag must survive.
        connection.send(b"Q", b"ROLLBACK; COMMIT\0")
        frames = []
        while True:
            kind, body = connection.receive()
            if kind in (b"C", b"Z", b"E"):
                frames.append((kind, body))
            if kind == b"Z":
                break
        assert frames == [(b"C", b"ROLLBACK\0"), (b"C", b"COMMIT\0"),
                          (b"Z", b"I")], frames
        assert connection.query("SELECT id FROM completion_rows") == [["1"]]
        # Inject an ordinary commit-time error before any WAL commit work.
        # Restore the function before issuing another query on this server.
        server.control("(defvar pg::*completion-test-commit* (symbol-function 'pg::commit-transaction))")
        try:
            server.control("(setf (symbol-function 'pg::commit-transaction) "
                           "(lambda () (pg::ereport \"40001\" \"injected commit failure\")))")
            connection.send(b"Q", b"INSERT INTO completion_rows VALUES(4)\0")
            frames = []
            while True:
                kind, body = connection.receive()
                frames.append((kind, body))
                if kind == b"Z":
                    break
            assert [kind for kind, _ in frames] == [b"E", b"Z"], frames
            assert connection.error_fields(frames[0][1])["C"] == "40001", frames
            assert frames[-1][1] == b"I", frames
        finally:
            server.control("(setf (symbol-function 'pg::commit-transaction) pg::*completion-test-commit*)")
        assert connection.query("SELECT id FROM completion_rows") == [["1"]]
        check_batch_flush(server, connection, marker, resume)
        check_pipeline_query(server, connection)
        print("command-complete: passed (WAL barrier, recovery, commit error, explicit, batch and extended boundaries)")
    finally:
        if resume.parent.exists():
            resume.touch()
        if connection is not None:
            connection.close()
        server.stop()
        print(f"artifacts: {server.root}")
    if server.data.is_dir():
        shutil.rmtree(server.data)


if __name__ == "__main__":
    run()
