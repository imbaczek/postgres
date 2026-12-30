"""Give independent readers bounded views of a real pg-lisp server and standby."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import errno
import json
import os
from pathlib import Path
import resource
import runpy
import signal
import socket
import subprocess
import sys

import psycopg

import observability as obs


broker = runpy.run_path(str(obs.DEMO / "agent_views.py"))
grant = broker["grant"]
single_view = broker["single_view"]
READER = obs.DEMO / "agent_reader.py"
read_view = runpy.run_path(str(READER))["read_view"]
DENIED = {"error": "denied"}
EXPECTED_ACCESS = {"columns": ["vm_checks", "heap_requests", "leaf_reads"],
                   "rows": [[12, 0, 12], [12, 12, 12], [12, 0, 12], [0, 0, 0], [0, 0, 0]]}


def reference_access(port):
    """What information would a C PostgreSQL monitoring role receive?"""
    with obs.connect(port) as admin, obs.connect(port) as target:
        admin.execute("CREATE ROLE private_monitor LOGIN")
        query = "SELECT 'private_query_marker'"
        target.execute(query).fetchall()
        lookup = ("SELECT state, query, wait_event_type, query_id FROM pg_catalog.pg_stat_activity "
                  f"WHERE pid = {target.info.backend_pid}")
        for change in (None, "GRANT pg_read_all_stats TO private_monitor",
                       "REVOKE pg_read_all_stats FROM private_monitor"):
            if change:
                admin.execute(change)
            with psycopg.connect(host="127.0.0.1", hostaddr="127.0.0.1", port=port, dbname="postgres",
                                 user="private_monitor", connect_timeout=5, autocommit=True) as db:
                row = db.execute(lookup).fetchone()
                if change and change.startswith("GRANT"):
                    assert row[:2] == ("idle", query), row
                else:
                    assert row == (None, "<insufficient privilege>", None, None), row
    print("C PostgreSQL masked, exposed and masked the other session's SQL across GRANT and REVOKE.")


def attach(client):
    obs.load_recorder(client)
    assert obs.value(client, "(fboundp 'mark-agent-window)") == "NIL"
    client.control('(asdf:load-system "pg/agent-views")', timeout=60)
    client.control("(defvar *demo-window* nil)")
    client.control("(defvar *in-flight-window* nil)")
    obs.assert_detached(client)


def mark(client, token, db, count, variable="*demo-window*"):
    # Only the trusted fixture issues forms. The agent has no route to this client.
    form = f"(mark-agent-window {token} {db.info.backend_pid} {count})"
    obs.wait_until(lambda: obs.value(client, f"(agent-window-p (setf {variable} {form}))"), "T")


def projection(client, expression):
    """A busy lock can decline even a complete window. Never move its mark."""
    def available():
        nonlocal result
        result = obs.value(client, expression)
        return result != "NIL"

    result = None
    obs.wait_until(available, True)
    return json.loads(result)  # The private control REPL printed a Lisp string.


def capture(port, client, db, observer):
    """Capture a five-frame window in a six-slot ring. Put unrelated work on both sides."""
    diagnostic = "(agent-flight-view *demo-window* :diagnostician)"
    tuning = "(agent-flight-view *demo-window* :tuner)"
    with obs.recording(client, db, ":capacity 6 :count-calls :index-only") as token:
        obs.expect_error(db, "SELECT 12/0", "22012")
        obs.wait_for_frames(client, token, 1)
        mark(client, token, db, 5)
        assert obs.value(client, tuning) == "NIL"
        obs.expect_error(observer, "INSERT INTO observe VALUES(1,'other-session')", "23505")
        assert list(obs.visibility_steps(db, observer)) == [0, 12, 0]
        db.execute("DO $$ BEGIN PERFORM 1/0; EXCEPTION WHEN division_by_zero THEN NULL; END $$")

        def during_wait():
            assert obs.value(client, diagnostic) == "NIL"
            mark(client, token, db, 1, "*in-flight-window*")

        obs.blocked_update(port, db, observer, "transactionid", during_wait)
        obs.wait_for_frames(client, token, 6)
        assert obs.value(client, "(agent-flight-view *in-flight-window* :diagnostician)") == "NIL"
        diag = projection(client, diagnostic)
        tuner = projection(client, tuning)
        assert obs.value(client, "(agent-flight-view *demo-window* :admin)") == "NIL"
        db.execute("SELECT 'outside_window'").fetchone()
        obs.wait_for_frames(client, token, 7)
        assert diag == projection(client, diagnostic)
        assert tuner == projection(client, tuning)
        db.execute("SELECT 17").fetchone()
        obs.wait_for_frames(client, token, 8)
        assert obs.value(client, diagnostic) == "NIL"
        assert obs.value(client, tuning) == "NIL"
        mark(client, token, db, 1)
        db.execute("SELECT 18").fetchone()
        obs.wait_for_frames(client, token, 9)
        assert projection(client, diagnostic)
    assert obs.value(client, diagnostic) == "NIL"
    return diag, tuner


def read_as_agent(channel, *names):
    """Deliver the grant as descriptor zero. No operator credentials or other sockets."""
    arguments = ["0", *names] if names else ["--once"]
    result = subprocess.run([sys.executable, "-I", "-S", "-B", READER, *arguments],
                            cwd="/", env={}, stdin=channel, capture_output=True, check=True, timeout=6)
    return [json.loads(line) for line in result.stdout.splitlines()]


def read_isolated(channel, *names):
    """Also separate each demonstration reader from the operator's OS namespaces.

    This example targets the Ubuntu amd64 system interpreter. Fail if the
    requested isolation or the namespace evidence is unavailable.
    """
    python = Path("/usr/bin/python3")
    library = Path("/usr/lib") / python.resolve().name
    arguments = ["0", *names] if names else ["--once"]
    command = [
        "/usr/bin/prlimit", "--as=67108864", "--cpu=1", "--core=0", "--",
        "/usr/bin/bwrap", "--unshare-user", "--unshare-ipc", "--unshare-pid",
        "--unshare-net", "--unshare-uts", "--hostname", "reader", "--disable-userns",
        "--new-session", "--die-with-parent", "--clearenv", "--cap-drop", "ALL",
        "--ro-bind", python, python, "--ro-bind", library, library,
        "--ro-bind", "/usr/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu",
        "--ro-bind", "/usr/lib64", "/usr/lib64",
        "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib64", "/lib64",
        "--ro-bind", READER, "/reader.py", "--chdir", "/", "--remount-ro", "/",
        "--info-fd", "2", python, "-I", "-S", "-B", "/reader.py", *arguments]
    result = subprocess.run(command, cwd="/", env={}, stdin=channel, capture_output=True, timeout=6)
    if result.returncode:
        raise RuntimeError(f"isolated reader failed: {result.stderr!r}")
    info = json.loads(result.stderr)
    for kind in ("ipc", "mnt", "net", "pid", "uts"):
        assert info[kind + "-namespace"] != os.stat("/proc/self/ns/" + kind).st_ino
    return [json.loads(line) for line in result.stdout.splitlines()]


def check_worker(process):
    pid = process.pid
    assert resource.prlimit(pid, resource.RLIMIT_AS) == (64 * 1024**2,) * 2
    assert resource.prlimit(pid, resource.RLIMIT_CPU) == (1, 1)
    assert resource.prlimit(pid, resource.RLIMIT_CORE) == (0, 0)
    assert resource.prlimit(pid, resource.RLIMIT_NOFILE) == (0, 0)
    root = Path("/proc") / str(pid)
    assert not (root / "environ").read_bytes()
    descriptors = {entry.name: os.readlink(entry) for entry in (root / "fd").iterdir()}
    assert descriptors.pop("1") == descriptors.pop("2") == "/dev/null"
    assert len(descriptors) == 1 and next(iter(descriptors.values())).startswith("socket:")
    return next(iter(descriptors.values()))


def check_single_view(tuner, reader):
    with single_view("tuner", tuner, "access") as source:
        try:
            os.write(source.fileno(), b"cpu")
            raise AssertionError("reader received a writable pipe")
        except OSError as exc:
            assert exc.errno == errno.EBADF
        reply, = reader(source)
        assert source.read(1) == b""
        assert reply == {"role": "tuner", "view": "access", **EXPECTED_ACCESS}
        print("One-way pipe", reply, "then EOF")
    for denied in ("conditions", "help", "reset"):
        try:
            with single_view("tuner", tuner, denied):
                raise AssertionError("ineligible view issued")
        except ValueError as exc:
            assert str(exc) == "invalid view"


def check_readers(client, other, diag, tuner, reader):
    with grant("diagnostician", diag) as (a, first), grant("tuner", tuner) as (b, second):
        assert first.pid != second.pid and check_worker(first) != check_worker(second)
        with ThreadPoolExecutor(2) as pool:
            result = pool.submit(reader, a, "help", "conditions", "waits", "access", "detach")
            query = pool.submit(reader, b, "help", "access", "cpu", "conditions", "eval")
            diagnosis, conditions, waits, no_access, no_detach = result.result()
            tuning, access, cpu, no_conditions, no_eval = query.result()

        assert diagnosis == {"role": "diagnostician", "views": ["conditions", "waits"]}
        assert tuning == {"role": "tuner", "views": ["cpu", "access"]}
        assert conditions == {"columns": ["raised", "reported", "unwound"],
                              "rows": [["none", "none", False]] * 3 +
                                      [["division", "none", False], ["cancel", "cancel", False]]}
        assert waits["rows"][:4] == [[0, 0]] * 4
        assert waits["columns"] == ["relation_us", "xid_us"]
        assert len(waits["rows"]) == 5 and waits["rows"][4][0] == 0 and waits["rows"][4][1] > 0
        assert access == EXPECTED_ACCESS
        assert cpu["columns"] == ["thread_us"] and len(cpu["rows"]) == 5
        assert all(len(row) == 1 and row[0] > 0 for row in cpu["rows"])
        assert no_access == no_detach == no_conditions == no_eval == DENIED

        print("Diagnostician", conditions, waits)
        print("Tuner", access, cpu)
        print("Cross-role reads, detach and eval", DENIED)

        # A new target can use the recorder while both prior grants remain open.
        with obs.recording(client, other, ":capacity 1 :resources nil") as token:
            assert obs.value(client, "(agent-flight-view *demo-window* :diagnostician)") == "NIL"
            mark(client, token, other, 1)
            obs.expect_error(other, "INSERT INTO observe VALUES(1,'isolated')", "23505")
            obs.wait_for_frames(client, token, 1)
            latest = projection(client, "(agent-flight-view *demo-window* :diagnostician)")
            with grant("diagnostician", latest) as (c, _):
                assert read_view(c, "conditions")["rows"] == [["unique", "unique", False]]
            assert reader(a, "conditions", "cancel") == [conditions, DENIED]
            assert reader(b, "access", "replay") == [access, DENIED]
            obs.wait_for_frames(client, token, 1)
            assert latest == projection(client, "(agent-flight-view *demo-window* :diagnostician)")
    obs.assert_detached(client)
    print("Two readers kept their original views while a new target recorded a unique violation.")


def check_standby(source, primary, db, reader):
    with grant("watcher", projection(primary, "(agent-replay-view)")) as (writer, _):
        assert read_view(writer, "replay") == {"columns": ["mode", "comparison"], "rows": [["primary", "n/a"]]}
    with obs.pending_replay(source, primary, db) as (_, replica, finish):
        replica.control('(asdf:load-system "pg/agent-views")', timeout=60)
        before = projection(replica, "(agent-replay-view)")
        with grant("watcher", before) as (old, _):
            pending, hidden = reader(old, "replay", "conditions")
            assert pending == {"columns": ["mode", "comparison"], "rows": [["recovery", "pending"]]}
            assert hidden == DENIED
            finish()
            after = projection(replica, "(agent-replay-view)")
            with grant("watcher", after) as (new, _):
                replayed, blocked = reader(new, "replay", "promote")
                assert replayed == {"columns": pending["columns"], "rows": [["recovery", "level"]]}
                assert blocked == DENIED
                assert reader(old, "replay") == [pending]
                print("Watcher", pending, "then", replayed, "promotion", blocked)


def invalid_inputs(diag):
    for role, snapshot in [
        ("tuner", diag), ("admin", diag), ("diagnostician", None),
        ("tuner", '["tuner",[[true,0,0,0]]]'), ("tuner", '["tuner",[[0,0,-1,0]]]'),
        ("tuner", '["tuner",[[0,0,0,0,"private"]]]'), ("watcher", '["watcher",[["primary","level"]]]'),
        ("diagnostician", '["diagnostician",[["ZZZZZ","none",true,0,0]]]'),
        ("tuner", json.dumps(["tuner", [[0, 0, 0, 0]] * 17])), ("watcher", " " * 2049),
        ("watcher", "not a projection"), ("tuner", '["tuner",[]]'),
    ]:
        try:
            with grant(role, snapshot):
                raise AssertionError("invalid view admitted")
        except ValueError as exc:
            assert str(exc) == "invalid projection"
    for seconds in (0, 31, 1.0, True):
        try:
            with grant("diagnostician", diag, seconds=seconds):
                raise AssertionError("invalid lifetime admitted")
        except ValueError as exc:
            assert str(exc) == "invalid lifetime"


def check_budgets(db, diag, tuner):
    invalid_inputs(diag)
    with ExitStack() as stack:
        for _ in range(broker["GRANTS_PER_ROLE"]):
            stack.enter_context(grant("tuner", tuner))
        for extra in (grant("tuner", tuner), single_view("tuner", tuner, "access")):
            try:
                stack.enter_context(extra)
                raise AssertionError("grant limit not enforced")
            except RuntimeError as exc:
                assert str(exc) == "no grant slots"
        with single_view("diagnostician", diag, "waits") as snapshot:
            assert json.load(snapshot)["rows"][-1][1] > 0
        with grant("diagnostician", diag) as (cap, _):
            assert read_view(cap, "conditions")["rows"][-1][:2] == ["cancel", "cancel"]

    with grant("tuner", tuner) as (cap, worker):
        cap.settimeout(3)
        denied = [b"help ", b"help\x00", b"access\n", b"cpu" + b"x" * 4096, b"\xff",
                  b"SELECT 1", b"(+ 1 1)", b"admin", b"set-role", b"reload"]
        for command in denied:
            cap.send(command)
            assert cap.recv(2049) == b'{"error":"denied"}'
        for _ in range(broker["MAX_REQUESTS"] - len(denied)):
            assert read_view(cap, "help")["role"] == "tuner"
        assert cap.recv(1) == b""
        assert worker.wait(timeout=3) == 0

    with grant("diagnostician", diag) as (cap, worker):
        duplicate = cap.dup()
    with duplicate:
        duplicate.settimeout(2)
        assert duplicate.recv(1) == b"" and worker.poll() is not None

    # Queue the entire request allowance. If the helper could send all
    # replies, it would exit normally without waiting for another command.
    large = json.dumps(["tuner", [[2**53 - 1] * 4] * 16])
    with grant("diagnostician", diag) as (peer, _), grant("tuner", large, seconds=2) as (slow, worker):
        slow.settimeout(2)
        for _ in range(broker["MAX_REQUESTS"]):
            slow.send(b"access")
        queued = slow.recv(2049, socket.MSG_PEEK)
        assert json.loads(queued)["rows"] == [[2**53 - 1] * 3] * 16
        assert worker.poll() is None
        assert read_view(peer, "help")["role"] == "diagnostician"
        assert db.execute("SELECT payload FROM observe WHERE i=1").fetchone() == ("sample",)
        assert worker.wait(timeout=4) == -signal.SIGALRM
        assert read_view(peer, "waits")["rows"][-1][1] > 0
        # Clear the reset from closing with unread requests before counting
        # the replies that were already queued at expiry.
        assert slow.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) in (0, errno.ECONNRESET)
        delivered = 0
        while packet := slow.recv(2049):
            assert packet == queued
            delivered += 1
        assert 0 < delivered < broker["MAX_REQUESTS"]
        print(f"Stalled reader received {delivered} of {broker['MAX_REQUESTS']} replies before expiry.")
    print("Limits, malformed inputs, independent expiry, revocation and SQL progress passed.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--demo", action="store_true", help="run the live role and isolation demos")
    modes.add_argument("--postgres-bin", type=Path, help="also check the C privilege baseline")
    parser.add_argument("--isolated", action="store_true", help="require bubblewrap for the example readers")
    args = parser.parse_args()
    reader = read_isolated if args.isolated else read_as_agent
    obs.prepare_fixtures()
    if args.postgres_bin:
        with obs.reference["c_server"](args.postgres_bin) as port:
            reference_access(port)
    with obs.lisp_server() as (server, client), obs.connect(server.port) as db, \
            obs.connect(server.port) as observer:
        obs.setup(db)
        obs.setup_probe(observer)
        attach(client)
        diag, tuner = capture(server.port, client, db, observer)
        check_single_view(tuner, reader)
        check_readers(client, observer, diag, tuner, reader)
        check_budgets(db, diag, tuner)
        check_standby(server, client, db, reader)
        obs.assert_detached(client)
    if args.isolated:
        print("Verified separate IPC, mount, network, PID and UTS namespaces for each reader.")
    print("agent views: PASS")


if __name__ == "__main__":
    main()
