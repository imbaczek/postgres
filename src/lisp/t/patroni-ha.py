"""Run unmodified Patroni loops against three owned database and Consul nodes.

All data, logs and process state live below --root, which must be on RAM.
This first lane proves bootstrap, leader discovery, a write and standby reads.
"""
import argparse
import hashlib
from importlib.metadata import version
import json
import os
from pathlib import Path
import select
import shlex
import signal
import socket
import subprocess
import sys
import threading
import time
from urllib.parse import quote
from urllib.request import Request, urlopen

from pitr import wait_for


SQL_PROBE = """
import json, sys
from contextlib import closing
from pitr import Connection
try:
    with closing(Connection(int(sys.argv[1]))) as db:
        rows = db.query(sys.argv[2])
        commands = list(db.commands)
    print(json.dumps({'rows': rows, 'commands': commands}))
except Exception as error:
    fields = getattr(error, 'fields', None)
    if fields is None:
        raise
    print(json.dumps({'error': fields.get('C'), 'message': str(error)}))
"""

SYNC_COMMIT_PROBE = """
import json, sys
from contextlib import closing
from pitr import Connection

class SyncConnection(Connection):
    def __init__(self, port):
        self.notices = []
        super().__init__(port)

    def receive(self):
        kind, body = super().receive()
        if kind == b'N':
            self.notices.append(self.error_fields(body))
        return kind, body

with closing(SyncConnection(int(sys.argv[1]))) as db:
    db.socket.settimeout(90)
    db.query('SET synchronous_commit = on')
    db.query('SET statement_timeout = 0')
    assert db.query('SHOW synchronous_commit') == [['on']]
    assert db.query('SHOW statement_timeout') == [['0']]
    db.query('BEGIN')
    db.query('INSERT INTO ha_sync VALUES (2)')
    print(json.dumps({'phase': 'waiting', 'pid': db.backend_pid}), flush=True)
    db.query('COMMIT')
    print(json.dumps({'phase': 'committed', 'commands': db.commands,
                      'notices': db.notices}), flush=True)
"""

LOGICAL_CONSUMER_PROBE = """
import json, runpy, sys
# Reuse the exact pgoutput decoder from the focused follow fixture. Isolate its
# imports and bound all replication-protocol I/O with the parent's deadline.
consume = runpy.run_path(sys.argv[1])['acknowledge_logical_commits']
print(json.dumps({'position': consume(int(sys.argv[2]), json.loads(sys.argv[3]))}), flush=True)
"""


def sql_query(port, sql, timeout=5):
    environment = dict(os.environ, PYTHONPATH=str(Path(__file__).parent))
    result = subprocess.run([sys.executable, "-c", SQL_PROBE, str(port), sql],
                            capture_output=True, text=True, timeout=timeout, check=True,
                            env=environment)
    return json.loads(result.stdout)


def require_query(port, sql):
    result = sql_query(port, sql)
    if "error" in result:
        raise RuntimeError(f"SQL on {port} failed: {result}")
    return result["rows"]


def wait_for_sql(label, predicate, timeout):
    deadline = time.monotonic() + timeout
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0.2:
            raise TimeoutError(label)
        if predicate(min(5, remaining)):
            return
        time.sleep(min(0.1, max(0, deadline - time.monotonic())))


def record_event(root, name, **details):
    entry = {"name": name, "time_ns": time.time_ns(),
             "monotonic_ns": time.monotonic_ns(), **details}
    with (root / "events.jsonl").open("a") as stream:
        stream.write(json.dumps(entry) + "\n")


def reload_counts(root):
    return [(root / f"patroni-{index}.log").read_bytes().count(b"server signaled")
            for index in range(3)]


def start(command, log, *, env=None):
    with log.open("wb") as stream:
        return subprocess.Popen(command, stdout=stream, stderr=subprocess.STDOUT, env=env)


def alive(process):
    return process.poll() is None


def stop(process, signum=signal.SIGINT):
    if alive(process):
        process.send_signal(signum)
        try:
            process.wait(timeout=45)
        except subprocess.TimeoutExpired:
            process._forced_cleanup = True
            process.kill()
            process.wait(timeout=5)
        return True
    return False


def pidfd_exited(handle):
    ready = select.poll()
    ready.register(handle, select.POLLIN)
    return bool(ready.poll(0))


def stop_database(data):
    pidfile = data / "postmaster.pid"
    if not pidfile.exists():
        return None
    pid = int(pidfile.read_text().splitlines()[0])
    proc = Path(f"/proc/{pid}")
    try:
        held = os.pidfd_open(pid)
    except ProcessLookupError:
        return None
    with os.fdopen(held, "rb") as owned:
        handle = owned.fileno()
        command = (proc / "cmdline").read_bytes().split(b"\0")
        if str(data).encode() not in command:
            raise RuntimeError(f"refusing to signal unrelated PID {pid}")
        ready = select.poll()
        ready.register(handle, select.POLLIN)
        signal.pidfd_send_signal(handle, signal.SIGINT)
        if ready.poll(5000):
            return pid
        signal.pidfd_send_signal(handle, signal.SIGKILL)
        if ready.poll(5000):
            return pid
        raise RuntimeError(f"owned postmaster {pid} survived SIGKILL")


def capture_restarted_database(data, previous_pid, handles, label, timeout):
    """Hold the replacement PID only after its pidfile and command still agree."""
    replacement = None
    pidfile = data / "postmaster.pid"
    def captured():
        nonlocal replacement
        try:
            pid = int(pidfile.read_text().splitlines()[0])
            if pid == previous_pid:
                return False
            handle = os.pidfd_open(pid)
        except (FileNotFoundError, ProcessLookupError, ValueError, IndexError):
            return False
        try:
            same_pid = int(pidfile.read_text().splitlines()[0]) == pid
            command = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
            if same_pid and str(data).encode() in command:
                handles.append(handle)
                replacement = pid
                return True
        except (FileNotFoundError, ProcessLookupError, ValueError, IndexError):
            pass
        os.close(handle)
        return False
    wait_for(label, captured, timeout=timeout)
    return replacement


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


def consul_command(binary, root, index, base):
    ports = dict(http=base + index, serf=base + 10 + index,
                 wan=base + 20 + index, rpc=base + 30 + index,
                 dns=base + 40 + index, grpc=base + 50 + index,
                 grpc_tls=base + 60 + index)
    data = root / f"consul-{index}"
    data.mkdir(mode=0o700)
    token = hashlib.sha256(str(root).encode()).hexdigest()[:8]
    command = [str(binary), "agent", "-server", "-bootstrap-expect=3",
               f"-data-dir={data}", f"-node=p21-{token}-dcs-{index}",
               "-bind=127.0.0.1", "-advertise=127.0.0.1",
               "-client=127.0.0.1", f"-http-port={ports['http']}",
               f"-serf-lan-port={ports['serf']}", f"-serf-wan-port={ports['wan']}",
               f"-server-port={ports['rpc']}", f"-dns-port={ports['dns']}",
               f"-grpc-port={ports['grpc']}", f"-grpc-tls-port={ports['grpc_tls']}"]
    if index:
        command.append(f"-retry-join=127.0.0.1:{base + 10}")
    return command, ports


def quorum_peers(output, root, base):
    rows = [line.split() for line in output.splitlines()[1:] if line.strip()]
    token = hashlib.sha256(str(root).encode()).hexdigest()[:8]
    expected = {f"p21-{token}-dcs-{index}": f"127.0.0.1:{base + 30 + index}"
                for index in range(3)}
    return (len(rows) == 3 and {row[0]: row[2] for row in rows if len(row) >= 5} == expected
            and all(row[3] in ("leader", "follower") and row[4] == "true" for row in rows)
            and sum(row[3] == "leader" for row in rows) == 1)


def native_bin(root, source, cbin, cut=None):
    directory = root / "bin"
    directory.mkdir(mode=0o700)
    for name in ("initdb", "pg_ctl", "pg_basebackup", "pg_rewind", "pg_controldata",
                 "pg_waldump", "postgres"):
        actual = source / ("pg-lisp.sh" if name == "postgres" else f"bin/{name}")
        wrapper = directory / name
        if name == "postgres" and cut:
            driver = source / "t/patroni-adoption-cut.lisp"
            wrapper.write_text(f"#!/bin/sh\numask g-w,o-w\nexec \"${{SBCL:-sbcl}}\" --script "
                               f"{shlex.quote(str(driver))} \"$@\"\n")
        else:
            wrapper.write_text(f"#!/bin/sh\nexec {shlex.quote(str(actual))} \"$@\"\n")
        wrapper.chmod(0o755)
    (directory / "pg_isready").symlink_to(cbin / "pg_isready")
    return directory


def warm_native_cache(root, source, sbcl, cache):
    environment = dict(os.environ, XDG_CACHE_HOME=str(cache), PG_LISP_SOURCE=str(source))
    expression = """(let ((base (uiop:ensure-directory-pathname (uiop:getenv "PG_LISP_SOURCE"))))
      (pushnew base asdf:*central-registry* :test #'equal)
      (pushnew (merge-pathnames "vendor/swank/" base) asdf:*central-registry* :test #'equal)
      (asdf:load-system "pg")
      (asdf:load-system "pg-swank"))"""
    record_event(root, "cache_warm_start")
    with (root / "cache-warm.log").open("wb") as stream:
        subprocess.run([str(sbcl), "--noinform", "--non-interactive",
                        "--eval", "(require :asdf)", "--eval", expression],
                       stdout=stream, stderr=subprocess.STDOUT, env=environment,
                       timeout=360, check=True)
    record_event(root, "cache_warm_done")


def node_config(root, index, consul_port, bin_dir, scope, db_base, api_base,
                sync_mode=None, logical_mode=False):
    name = f"n{index}"
    port, api = db_base + index, api_base + index
    config = {
        "scope": scope, "namespace": "/service/", "name": name,
        "log": {"level": "INFO", "type": "plain"},
        "restapi": {"listen": f"127.0.0.1:{api}", "connect_address": f"127.0.0.1:{api}"},
        "consul": {"host": f"127.0.0.1:{consul_port}", "register_service": False},
        "bootstrap": {"initdb": ["data-checksums"],
            "dcs": {"ttl": 20, "loop_wait": 1, "retry_timeout": 3,
            "postgresql": {"use_pg_rewind": True, "use_slots": True,
                "parameters": {"wal_level": "replica", "max_wal_senders": 10,
                    "max_replication_slots": 10, "max_prepared_transactions": 0,
                    "track_commit_timestamp": "off"}}}},
        "postgresql": {
            "bin_dir": str(bin_dir), "data_dir": str(root / f"data-{index}"),
            "pgpass": str(root / f"pgpass-{index}"),
            "listen": f"127.0.0.1:{port}", "connect_address": f"127.0.0.1:{port}",
            "authentication": {
                "superuser": {"username": "postgres", "password": "test"},
                "replication": {"username": "replicator", "password": "test"},
                "rewind": {"username": "postgres", "password": "test"}},
            "pg_hba": ["host all all 127.0.0.1/32 trust",
                       "host replication all 127.0.0.1/32 trust"],
            "parameters": {"max_connections": 100}}}
    if sync_mode:
        config["bootstrap"]["dcs"].update({
            "synchronous_mode": sync_mode, "synchronous_mode_strict": True,
            "synchronous_node_count": 1})
    if logical_mode:
        dcs = config["bootstrap"]["dcs"]
        dcs["postgresql"]["parameters"].update({
            "wal_level": "logical", "hot_standby_feedback": "on",
            "wal_receiver_status_interval": 1})
    path = root / f"{name}.json"
    path.write_text(json.dumps(config, indent=2))
    return path, port, api


def state(port):
    try:
        with urlopen(f"http://127.0.0.1:{port}/patroni", timeout=1) as response:
            return json.load(response)
    except Exception:
        return None


def roles(apis):
    return [current.get("role") if current.get("state") == "running" else None
            for current in ((state(port) or {}) for port in apis)]


def ready_roles(apis, consul_port, scope):
    snapshots = [state(port) for port in apis]
    if any(not snapshot or snapshot.get("patroni", {}).get("scope") != scope
           or snapshot.get("patroni", {}).get("name") != f"n{index}"
           for index, snapshot in enumerate(snapshots)):
        return None
    current = [snapshot.get("role") if snapshot.get("state") == "running" else None
               for snapshot in snapshots]
    if sum(role in ("leader", "primary") for role in current) != 1 or current.count("replica") != 2:
        return None
    primary = next(index for index, role in enumerate(current) if role in ("leader", "primary"))
    try:
        with urlopen(f"http://127.0.0.1:{apis[primary]}/primary", timeout=1) as response:
            healthy = response.status == 200
    except Exception:
        return None
    return current if healthy and dcs_leader(consul_port, scope) == f"n{primary}" else None


def dcs_leader(consul_port, scope):
    key = quote(f"service/{scope}/leader", safe="/")
    try:
        with urlopen(f"http://127.0.0.1:{consul_port}/v1/kv/{key}?raw", timeout=1) as response:
            return response.read().decode().strip()
    except Exception:
        return None


def dcs_sync_state(consul_port, scope):
    key = quote(f"service/{scope}/sync", safe="/")
    try:
        with urlopen(f"http://127.0.0.1:{consul_port}/v1/kv/{key}?raw", timeout=1) as response:
            return json.load(response)
    except Exception:
        return None


def wait_promoted_leader(root, apis, old, consul_port, timeout=100, old_handle=None):
    """Require the survivor REST role, health endpoint and DCS lease to agree."""
    candidate = None
    def promoted():
        nonlocal candidate
        current = roles(apis)
        choices = [index for index, role in enumerate(current)
                   if index != old and role in ("leader", "primary")]
        if len(choices) != 1:
            return False
        proposed = choices[0]
        if dcs_leader(consul_port, f"p21-{root.name}") != f"n{proposed}":
            return False
        try:
            with urlopen(f"http://127.0.0.1:{apis[proposed]}/primary", timeout=1) as response:
                healthy = response.status == 200
        except Exception:
            return False
        if healthy:
            if old_handle is not None and not pidfd_exited(old_handle):
                raise AssertionError("old writable postmaster survived a new primary lease")
            candidate = proposed
        return healthy
    wait_for("surviving primary and DCS lease agree", promoted, timeout=timeout)
    return candidate


class LedgerWriter:
    """Keep distinct client outcomes while the controller changes leaders."""

    def __init__(self, root, apis, ports, fixed_node=None):
        self.root, self.apis, self.ports = root, apis, ports
        self.fixed_node = fixed_node
        self.attempts = []
        self.failure = None
        self.stop_requested = threading.Event()
        self.thread = threading.Thread(target=self.run_checked, name="ha-ledger")

    def start(self):
        self.thread.start()

    def run_checked(self):
        try:
            self.run()
        except Exception as error:
            self.failure = error

    def check(self):
        if self.failure is not None:
            raise RuntimeError("ledger writer failed") from self.failure

    def run(self):
        next_id = 1000000 if self.fixed_node is not None else 1000
        name = "old-ledger.jsonl" if self.fixed_node is not None else "ledger.jsonl"
        with (self.root / name).open("a") as stream:
            while not self.stop_requested.is_set():
                if self.fixed_node is None:
                    current = roles(self.apis)
                    leaders = [index for index, role in enumerate(current)
                               if role in ("leader", "primary")]
                    if len(leaders) != 1:
                        self.stop_requested.wait(0.05)
                        continue
                    node = leaders[0]
                else:
                    node = self.fixed_node
                started = time.monotonic_ns()
                try:
                    result = sql_query(self.ports[node],
                                       f"INSERT INTO ha_ledger VALUES ({next_id})", timeout=3)
                    if "error" in result:
                        status, code = "rejected", result["error"]
                    elif result.get("commands") == ["INSERT 0 1"]:
                        status, code = "acknowledged", None
                    else:
                        status, code = "unknown", "missing INSERT CommandComplete"
                except Exception as error:
                    status, code = "unknown", type(error).__name__
                entry = {"id": next_id, "node": node, "status": status, "code": code,
                         "started_ns": started, "finished_ns": time.monotonic_ns()}
                self.attempts.append(entry)
                stream.write(json.dumps(entry) + "\n")
                stream.flush()
                next_id += 1
                self.stop_requested.wait(0.25)

    def stop(self):
        self.stop_requested.set()
        self.thread.join(timeout=8)
        if self.thread.is_alive():
            raise RuntimeError("ledger writer did not stop")
        self.check()


def reconcile_ledger(root, writers, ports, old, candidate,
                     allow_loss=False, surviving=(0, 1, 2)):
    """Compare every client result with the converged database contents."""
    attempts = [entry for writer in writers for entry in writer.attempts]
    submitted = {entry["id"] for entry in attempts}
    assert len(submitted) == len(attempts), "ledger reused a client operation ID"
    expected = {entry["id"] for entry in attempts
                if entry["status"] == "acknowledged"}
    rejected = {entry["id"] for entry in attempts
                if entry["status"] == "rejected"}
    leader_rows = require_query(ports[candidate], "SELECT id FROM ha_ledger ORDER BY id")
    durable = {int(row[0]) for row in leader_rows}
    assert durable <= submitted, "database contains an unsubmitted ledger ID"
    assert not durable & rejected, "database contains a rejected ledger operation"
    candidate_acks = {entry["id"] for entry in attempts
                      if entry["status"] == "acknowledged"
                      and entry["node"] == candidate}
    assert candidate_acks <= durable, "new leader lost an acknowledged write"
    def converged(limit, index):
        try:
            return sql_query(ports[index], "SELECT id FROM ha_ledger ORDER BY id",
                             limit).get("rows") == leader_rows
        except Exception:
            return False
    for index in surviving:
        wait_for_sql(f"node {index} ledger converged",
                     lambda limit, i=index: converged(limit, i), timeout=45)
    old_acks = [entry["finished_ns"] for entry in attempts
                if entry["status"] == "acknowledged" and entry["node"] == old]
    new_acks = [entry["finished_ns"] for entry in attempts
                if entry["status"] == "acknowledged" and entry["node"] == candidate]
    assert old_acks and new_acks, "ledger did not cover both leadership epochs"
    assert max(old_acks) < min(new_acks), \
        "old acknowledgment completed after a new leader acknowledgment"
    faults = [entry for entry in map(json.loads, (root / "events.jsonl").read_text().splitlines())
              if entry["name"] == "fault_injected"]
    assert len(faults) == 1 and faults[0]["monotonic_ns"] < min(new_acks), \
        "ledger has no unique fault-to-new-write interval"
    missing = sorted(expected - durable)
    if not allow_loss:
        assert not missing, f"acknowledged writes missing after orderly switchover: {missing}"
    record_event(root, "ledger_reconciled", attempts=len(attempts),
                 acknowledged=len(expected), rejected=len(rejected),
                 unknown=sum(entry["status"] == "unknown" for entry in attempts),
                 durable=len(durable), missing_acknowledged=missing,
                 last_old_ack_ns=max(old_acks), first_new_ack_ns=min(new_acks),
                   recovery_seconds=(min(new_acks) - faults[0]["monotonic_ns"]) / 1e9,
                 surviving=surviving)
    return durable


def finish_ledger(root, writers, ports, old, candidate,
                  allow_loss=False, surviving=(0, 1, 2), old_unavailable=False):
    def fixed_old_probed_after_new_ack():
        for writer in writers:
            writer.check()
        new_acks = [entry["finished_ns"] for entry in writers[0].attempts
                    if entry["status"] == "acknowledged" and entry["node"] == candidate]
        if not new_acks:
            return False
        after = [entry for entry in writers[1].attempts
                 if entry["started_ns"] > min(new_acks)]
        if any(entry["status"] == "acknowledged" for entry in after):
            raise AssertionError("fixed old-node client wrote after new leader acknowledgment")
        return any(entry["status"] == "rejected" or
                   (old_unavailable and entry["status"] == "unknown") for entry in after)
    wait_for("fixed old-node probe after new acknowledgment",
             fixed_old_probed_after_new_ack, timeout=15)
    for writer in writers:
        writer.stop()
    return reconcile_ledger(root, writers, ports, old, candidate,
                            allow_loss=allow_loss, surviving=surviving)


def switchover(root, apis, ports, old, database_handles, cut=None,
               record_fault=True, candidate=None):
    candidate = (old + 1) % 3 if candidate is None else candidate
    body = json.dumps({"leader": f"n{old}", "candidate": f"n{candidate}"}).encode()
    request = Request(f"http://127.0.0.1:{apis[old]}/switchover", data=body,
                      headers={"Content-Type": "application/json"})
    started = time.monotonic()
    if record_fault:
        record_event(root, "fault_injected", scenario="switchover" if not cut else f"cut-{cut}",
                     node=old)
    with urlopen(request, timeout=60) as response:
        assert response.status == 200, response.status
    wait_for("candidate becomes primary", lambda: roles(apis)[candidate] in
             ("leader", "primary"), timeout=80)
    wait_for("former primary follows", lambda: roles(apis)[old] == "replica",
             timeout=130 if cut else 80)
    if cut:
        assert (root / "adoption-cut-used").exists(), "adoption crash cut did not fire"
        record_event(root, "adoption_cut", point=cut)
    require_query(ports[candidate], "INSERT INTO ha_smoke VALUES (2)")
    for index in range(3):
        wait_for_sql(f"node {index} visible switched write",
                     lambda limit, i=index: observed(ports[i], 2, limit), timeout=45)
    assert sql_query(ports[old], "INSERT INTO ha_smoke VALUES (3)")["error"] == "25006"
    record_event(root, "switchover", old=old, candidate=candidate,
                 seconds=time.monotonic() - started)
    data = root / f"data-{old}"
    old_pid = int((data / "postmaster.pid").read_text().splitlines()[0])
    assert stop_database(data) == old_pid
    new_pid = capture_restarted_database(data, old_pid, database_handles,
                                         "former primary cold restart", timeout=80)
    wait_for_sql("former primary reads after cold restart",
                 lambda limit: observed(ports[old], 2, limit), timeout=80)
    wait_for("former primary replica role after restart",
             lambda: roles(apis)[old] == "replica", timeout=45)
    require_query(ports[candidate], "INSERT INTO ha_smoke VALUES (3)")
    for index in range(3):
        wait_for_sql(f"node {index} visible post-restart write",
                     lambda limit, i=index: observed(ports[i], 3, limit), timeout=45)
    def active_slot(limit):
        try:
            return sql_query(ports[candidate],
                             f"SELECT active FROM pg_replication_slots WHERE slot_name='n{old}'",
                             limit)["rows"] == [["t"]]
        except Exception:
            return False
    wait_for_sql("former primary's configured slot active on new leader",
                 active_slot, timeout=45)
    assert sql_query(ports[old], "INSERT INTO ha_smoke VALUES (4)")["error"] == "25006"
    record_event(root, "former_primary_restart", node=old,
                 old_pid=old_pid,
                  new_pid=new_pid)
    print(f"Patroni switchover n{old}->n{candidate} and old primary fence PASS "
          f"seconds={time.monotonic()-started:.3f}", flush=True)


def synchronous_transition(root, apis, ports, old, nodes, database_handles,
                           database_pids, mode, engine, consul_port, initial_voter):
    """Require a queued strict commit to await a returning voter, then switch."""
    replicas = [index for index in range(3) if index != old]
    candidate = (next(index for index in replicas if f"n{index}" != initial_voter)
                 if mode == "priority" else (old + 1) % 3)
    require_query(ports[old], "CREATE TABLE ha_sync (id integer PRIMARY KEY)")
    require_query(ports[old], "INSERT INTO ha_sync VALUES (1)")
    for index in replicas:
        wait_for_sql(f"sync replica {index} received first row",
                     lambda limit, i=index: sql_query(
                         ports[i], "SELECT id FROM ha_sync", limit).get("rows") == [["1"]],
                     timeout=45)
    stopped_controllers, stopped_groups, held_children = [], {}, {}
    queued = None
    try:
        record_event(root, "fault_injected", scenario=f"sync-{mode}", node=old)
        for index in replicas:
            nodes[index].send_signal(signal.SIGSTOP)
            stopped_controllers.append(index)
            stopped_groups[index] = hold_replica_group(
                root, index, database_handles[index], database_pids[index])
            if engine == "c":
                held_children[index] = hold_c_postmaster_children(database_pids[index])
        sender_source = ("pg_stat_replication" if engine == "c"
                         else "pg_stat_get_wal_senders()")
        senders = require_query(ports[old], f"SELECT pid FROM {sender_source}")
        assert senders, "no replication sender to disconnect for strict mode"
        for pid, in senders:
            assert require_query(ports[old],
                                 f"SELECT pg_terminate_backend({int(pid)})") == [["t"]]
        wait_for_sql("both synchronous sender connections exited",
                     lambda limit: sql_query(
                         ports[old], f"SELECT count(*) FROM {sender_source}", limit
                     ).get("rows") == [["0"]], timeout=15)
        wait_for_sql("strict mode retained a required voter with both replicas lost",
                     lambda limit: sql_query(
                         ports[old], "SHOW synchronous_standby_names", limit
                     ).get("rows") == [["*" if mode == "priority" else "ANY 1 (*)"]],
                     timeout=30)
        assert require_query(ports[old], "SHOW synchronous_commit") == [["on"]]
        probe_env = dict(os.environ, PYTHONPATH=str(Path(__file__).parent))
        queued = subprocess.Popen([sys.executable, "-c", SYNC_COMMIT_PROBE,
                                   str(ports[old])],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  env=probe_env)
        assert select.select([queued.stdout], [], [], 10)[0], "sync writer did not reach COMMIT"
        writer = json.loads(queued.stdout.readline())
        assert writer["phase"] == "waiting" and writer["pid"] > 0, writer
        time.sleep(2)
        if queued.poll() is not None:
            stdout, stderr = queued.communicate()
            raise AssertionError("strict synchronous commit did not queue without voters: "
                                 f"exit={queued.returncode} stdout={stdout!r} stderr={stderr!r}")
        def held_wait(limit):
            senders = sql_query(ports[old], f"SELECT count(*) FROM {sender_source}", limit)
            activity = sql_query(ports[old],
                                 "SELECT wait_event_type,wait_event FROM pg_stat_activity "
                                 f"WHERE pid={writer['pid']}", limit)
            return (senders.get("rows") == [["0"]]
                    and activity.get("rows") == [["IPC", "SyncRep"]])
        wait_for_sql("queued commit waits for synchronous replication",
                     held_wait, timeout=10)
        record_event(root, "sync_commit_queued", mode=mode, replicas=replicas,
                     backend_pid=writer["pid"])
        # Freeze the leader controller through release so it cannot transiently
        # clear the strict voter GUC and wake the waiter without replication.
        nodes[old].send_signal(signal.SIGSTOP)
        stopped_controllers.append(old)
        wait_for("leader controller stopped through synchronous release",
                 lambda: Path(f"/proc/{nodes[old].pid}/status").read_text()
                         .split("State:", 1)[1].split()[0] in ("T", "t"), timeout=5)
        first = candidate
        release_held_children(held_children.pop(first, []))
        os.killpg(stopped_groups[first][1], signal.SIGCONT)
        del stopped_groups[first]
        stdout, stderr = queued.communicate(timeout=45)
        assert queued.returncode == 0, stderr.decode()
        result = json.loads(stdout)
        assert result.get("phase") == "committed" and result.get("commands") == ["COMMIT"], \
            result
        assert not result.get("notices"), result
        assert require_query(ports[old], "SHOW synchronous_standby_names") == [
            ["*" if mode == "priority" else "ANY 1 (*)"]]
        for index in (old, first):
            nodes[index].send_signal(signal.SIGCONT)
            stopped_controllers.remove(index)
        wait_for_sql("returned voter replayed acknowledged commit",
                     lambda limit: sql_query(
                         ports[first], "SELECT id FROM ha_sync WHERE id=2", limit
                     ).get("rows") == [["2"]], timeout=45)
        record_event(root, "sync_commit_released", mode=mode, voter=first)
    finally:
        if queued is not None and queued.poll() is None:
            queued.kill()
            queued.wait(timeout=5)
        for children in held_children.values():
            release_held_children(children)
        for index, (_, group) in stopped_groups.items():
            if not pidfd_exited(database_handles[index]):
                try:
                    os.killpg(group, signal.SIGCONT)
                except ProcessLookupError:
                    pass
        for index in stopped_controllers:
            nodes[index].send_signal(signal.SIGCONT)
    for index in replicas:
        wait_for_sql(f"sync replica {index} caught up",
                     lambda limit, i=index: sql_query(
                         ports[i], "SELECT id FROM ha_sync ORDER BY id", limit
                     ).get("rows") == [["1"], ["2"]], timeout=45)
    expected_state = "sync" if mode == "priority" else "quorum"
    candidate_query = ("SELECT sync_state FROM pg_stat_replication "
                       f"WHERE application_name='n{candidate}'" if engine == "c" else
                       "SELECT s.sync_state FROM pg_stat_get_wal_senders() s "
                       "JOIN pg_stat_activity a ON a.pid=s.pid "
                       f"WHERE a.application_name='n{candidate}'")
    wait_for_sql("candidate regained synchronous eligibility",
                 lambda limit: sql_query(ports[old], candidate_query, limit
                                        ).get("rows") == [[expected_state]], timeout=45)
    scope = f"p21-{root.name}"
    def candidate_in_dcs():
        state = dcs_sync_state(consul_port, scope)
        return (state is not None and state.get("leader") == f"n{old}"
                and f"n{candidate}" in (state.get("sync_standby") or "").split(","))
    wait_for("candidate recorded as synchronous in DCS", candidate_in_dcs, timeout=30)
    switchover(root, apis, ports, old, database_handles, record_fault=False,
               candidate=candidate)
    require_query(ports[candidate], "INSERT INTO ha_sync VALUES (3)")
    for index in range(3):
        wait_for_sql(f"node {index} visible switched sync write",
                     lambda limit, i=index: sql_query(
                         ports[i], "SELECT id FROM ha_sync ORDER BY id", limit
                     ).get("rows") == [["1"], ["2"], ["3"]], timeout=45)
    record_event(root, "sync_candidate_changed", mode=mode, old=old,
                 candidate=candidate)
    return candidate


def primary_crash(root, apis, ports, old, nodes, database_handles, consul_port):
    """Stop controller restart, kill its postmaster, then let its lease expire."""
    started = time.monotonic()
    record_event(root, "fault_injected", scenario="primary-crash", node=old)
    nodes[old].send_signal(signal.SIGSTOP)
    signal.pidfd_send_signal(database_handles[old], signal.SIGKILL)
    wait_for("crashed primary postmaster exited",
             lambda: pidfd_exited(database_handles[old]), timeout=10)
    nodes[old].kill()
    nodes[old].wait(timeout=5)
    assert nodes[old].returncode == -signal.SIGKILL
    record_event(root, "primary_crash", node=old, patroni_pid=nodes[old].pid)
    candidate = wait_promoted_leader(root, apis, old, consul_port)
    assert pidfd_exited(database_handles[old]), "old writer survived promotion"
    require_query(ports[candidate], "INSERT INTO ha_smoke VALUES (2)")
    for index in range(3):
        if index != old:
            wait_for_sql(f"survivor {index} visible failover write",
                         lambda limit, i=index: observed(ports[i], 2, limit), timeout=45)
    record_event(root, "automatic_failover", old=old, candidate=candidate,
                 seconds=time.monotonic() - started)
    print(f"Patroni crash failover n{old}->n{candidate} PASS "
          f"seconds={time.monotonic()-started:.3f}", flush=True)
    return candidate


def dcs_contact_loss(root, apis, ports, old, consuls, database_handles, consul_port):
    """Pause only the old leader's Consul endpoint while two servers keep quorum."""
    data = root / f"data-{old}"
    old_pid = int((data / "postmaster.pid").read_text().splitlines()[0])
    started = time.monotonic()
    record_event(root, "fault_injected", scenario="dcs-loss", node=old)
    consuls[old].send_signal(signal.SIGSTOP)
    record_event(root, "dcs_contact_lost", node=old, consul_pid=consuls[old].pid)
    try:
        candidate = wait_promoted_leader(root, apis, old, consul_port,
                                         old_handle=database_handles[old])
        try:
            refusal = sql_query(ports[old], "INSERT INTO ha_smoke VALUES (4)", timeout=2)
        except Exception as error:
            refusal = {"unavailable": type(error).__name__}
        assert refusal.get("error") == "25006" or "unavailable" in refusal, \
            f"old primary accepted a write after another lease was granted: {refusal}"
        require_query(ports[candidate], "INSERT INTO ha_smoke VALUES (2)")
        record_event(root, "dcs_failover", old=old, candidate=candidate,
                     old_fence=refusal, old_pidfd_exited=True,
                     seconds=time.monotonic() - started)
    finally:
        consuls[old].send_signal(signal.SIGCONT)
        record_event(root, "dcs_contact_restored", node=old)
    new_pid = capture_restarted_database(
        data, old_pid, database_handles,
        "former primary restarted after DCS restoration", timeout=130)
    wait_for("former primary rejoins read only",
             lambda: ready_roles(apis, consul_port, f"p21-{root.name}") is not None
             and roles(apis)[old] == "replica", timeout=130)
    for index in range(3):
        wait_for_sql(f"node {index} visible DCS failover write",
                     lambda limit, i=index: observed(ports[i], 2, limit), timeout=45)
    assert sql_query(ports[old], "INSERT INTO ha_smoke VALUES (3)")["error"] == "25006"
    record_event(root, "dcs_rejoined", old=old, candidate=candidate,
                 old_pid=old_pid, new_pid=new_pid, seconds=time.monotonic() - started)
    print(f"Patroni DCS isolation n{old}->n{candidate} and rejoin PASS "
          f"seconds={time.monotonic()-started:.3f}", flush=True)
    return candidate


def hold_replica_group(root, index, handle, expected_pid):
    """Stop the postmaster's session; C worker children need separate signals."""
    data = root / f"data-{index}"
    pid = int((data / "postmaster.pid").read_text().splitlines()[0])
    assert pid == expected_pid, "postmaster changed after opening its pidfd"
    assert not pidfd_exited(handle)
    assert str(data).encode() in Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
    group = os.getpgid(pid)
    assert group != os.getpgrp() and os.getsid(pid) == group
    assert not pidfd_exited(handle)
    os.killpg(group, signal.SIGSTOP)
    try:
        wait_for("held postmaster stopped before child capture",
                 lambda: Path(f"/proc/{pid}/status").read_text().split("State:", 1)[1]
                         .split()[0] in ("T", "t"), timeout=5)
    except BaseException:
        os.killpg(group, signal.SIGCONT)
        raise
    return pid, group


def release_held_children(children):
    for _, handle in children:
        try:
            signal.pidfd_send_signal(handle, signal.SIGCONT)
        except ProcessLookupError:
            pass
        os.close(handle)


def hold_c_postmaster_children(pid):
    """C PostgreSQL puts each worker in its own session after fork."""
    children = Path(f"/proc/{pid}/task/{pid}/children").read_text().split()
    held = []
    try:
        for child_text in children:
            child = int(child_text)
            try:
                handle = os.pidfd_open(child)
            except ProcessLookupError:
                continue
            try:
                status = Path(f"/proc/{child}/status").read_text()
                parent = next(int(line.split()[1]) for line in status.splitlines()
                              if line.startswith("PPid:"))
                assert parent == pid, "C worker no longer belongs to held postmaster"
                signal.pidfd_send_signal(handle, signal.SIGSTOP)
                held.append((child, handle))
            except (FileNotFoundError, ProcessLookupError):
                os.close(handle)
                continue
            except BaseException:
                os.close(handle)
                raise
        def all_stopped():
            for child, handle in held:
                if pidfd_exited(handle):
                    continue
                try:
                    status = Path(f"/proc/{child}/status").read_text()
                except FileNotFoundError:
                    continue
                state = next(line.split()[1] for line in status.splitlines()
                             if line.startswith("State:"))
                if state not in ("T", "t"):
                    return False
            return True
        wait_for("C postmaster children stopped", all_stopped, timeout=5)
        return held
    except BaseException:
        release_held_children(held)
        raise


def divergent_dcs_rejoin(root, apis, ports, old, nodes, consuls,
                         database_handles, database_pids, consul_port, engine):
    """Keep the old writer ahead of stopped replicas, then require rewind rejoin."""
    replicas = [index for index in range(3) if index != old]
    stopped_controllers = []
    stopped_groups = {}
    consul_stopped = False
    old_controller_stopped = False
    old_standby_group = None
    old_pid = database_pids[old]
    started = time.monotonic()
    try:
        for index in replicas:
            nodes[index].send_signal(signal.SIGSTOP)
            stopped_controllers.append(index)
            stopped_groups[index] = hold_replica_group(root, index,
                                                       database_handles[index], database_pids[index])
        record_event(root, "replicas_stopped_for_divergence", nodes=replicas,
                     pids={index: value[0] for index, value in stopped_groups.items()})
        sender_source = ("pg_stat_replication" if engine == "c"
                         else "pg_stat_get_wal_senders()")
        sender_result = sql_query(ports[old], f"SELECT pid FROM {sender_source}")
        assert "rows" in sender_result, f"sender status query: {sender_result}"
        senders = sender_result["rows"]
        for pid, in senders:
            assert sql_query(ports[old], f"SELECT pg_terminate_backend({int(pid)})")["rows"] \
                == [["t"]]
        wait_for_sql("old leader has no replica sender",
                     lambda limit: sql_query(ports[old],
                                              f"SELECT count(*) FROM {sender_source}",
                                             limit)["rows"] == [["0"]], timeout=15)
        record_event(root, "replication_senders_terminated", count=len(senders))
        require_query(ports[old], "INSERT INTO ha_smoke VALUES (5)")
        require_query(ports[old], "CHECKPOINT")
        record_event(root, "divergent_old_write", node=old, row=5)
        record_event(root, "fault_injected", scenario="dcs-divergent", node=old)
        consuls[old].send_signal(signal.SIGSTOP)
        consul_stopped = True
        wait_for("former primary demoted after DCS loss",
                 lambda: pidfd_exited(database_handles[old]), timeout=80)
        nodes[old].send_signal(signal.SIGSTOP)
        old_controller_stopped = True
        # A postmaster forked just before SIGSTOP can publish its pidfile after
        # the controller stops and cascade the old fork to the candidates.
        time.sleep(1)
        old_standby_pidfile = root / f"data-{old}" / "postmaster.pid"
        if old_standby_pidfile.exists():
            try:
                old_standby_pid = int(old_standby_pidfile.read_text().splitlines()[0])
                if old_standby_pid != old_pid:
                    handle = os.pidfd_open(old_standby_pid)
                    try:
                        if not pidfd_exited(handle):
                            _, group = hold_replica_group(root, old, handle,
                                                          old_standby_pid)
                            old_standby_group = (group, handle)
                            handle = None
                            record_event(root, "old_standby_held", pid=old_standby_pid)
                    finally:
                        if handle is not None:
                            os.close(handle)
            except (FileNotFoundError, ProcessLookupError):
                pass
        for index in replicas:
            pid, group = stopped_groups[index]
            assert not pidfd_exited(database_handles[index]), f"held replica n{index} exited"
            os.killpg(group, signal.SIGCONT)
        stopped_groups.clear()
        for index in stopped_controllers:
            nodes[index].send_signal(signal.SIGCONT)
        stopped_controllers.clear()
        candidate = wait_promoted_leader(root, apis, old, consul_port,
                                         old_handle=database_handles[old])
        require_query(ports[candidate], "INSERT INTO ha_smoke VALUES (2)")
        assert sql_query(ports[candidate],
                         "SELECT count(*) FROM ha_smoke WHERE id=5")["rows"] == [["0"]], \
            "divergent old write reached candidate"
        record_event(root, "divergent_failover", old=old, candidate=candidate,
                     seconds=time.monotonic() - started)
    finally:
        for index, (_, group) in stopped_groups.items():
            if not pidfd_exited(database_handles[index]):
                try:
                    os.killpg(group, signal.SIGCONT)
                except ProcessLookupError:
                    pass
        if consul_stopped:
            consuls[old].send_signal(signal.SIGCONT)
        if old_standby_group is not None:
            group, handle = old_standby_group
            try:
                if not pidfd_exited(handle):
                    try:
                        os.killpg(group, signal.SIGCONT)
                    except ProcessLookupError:
                        pass
            finally:
                os.close(handle)
        for index in stopped_controllers:
            nodes[index].send_signal(signal.SIGCONT)
        if old_controller_stopped:
            nodes[old].send_signal(signal.SIGCONT)
    old_data = root / f"data-{old}"
    wait_for("divergent former primary rejoins read only",
             lambda: ready_roles(apis, consul_port, f"p21-{root.name}") is not None
             and roles(apis)[old] == "replica", timeout=600 if engine == "native" else 130)
    new_pid = capture_restarted_database(old_data, old_pid, database_handles,
                                         "divergent former primary restarted", 10)
    for index in range(3):
        wait_for_sql(f"node {index} visible divergent failover write",
                     lambda limit, i=index: observed(ports[i], 2, limit), timeout=45)
        assert sql_query(ports[index],
                         "SELECT count(*) FROM ha_smoke WHERE id=5")["rows"] == [["0"]], \
            "divergent old write survived rewind"
    assert sql_query(ports[old], "INSERT INTO ha_smoke VALUES (4)")["error"] == "25006"
    log = (root / f"patroni-{old}.log").read_text()
    assert "pg_rewind exit code=0" in log, "Patroni did not complete pg_rewind"
    record_event(root, "divergent_rejoined_by_rewind", old=old, candidate=candidate,
                 new_pid=new_pid, seconds=time.monotonic() - started)
    return candidate


def cold_open_leader(root, postgres, candidate, port, expected, cache=None,
                     logical_position=None, sync_rows=False):
    """Reopen the survivor without Patroni or Consul and check exact ledger IDs."""
    environment = dict(os.environ)
    if cache is not None:
        environment["XDG_CACHE_HOME"] = str(cache)
    record_event(root, "cold_open_start", node=candidate, port=port)
    command = [str(postgres), "-D", str(root / f"data-{candidate}"),
               "-c", f"port={port}"]
    process = start(command, root / "cold-open.log", env=environment)
    handle = os.pidfd_open(process.pid)
    try:
        deadline = time.monotonic() + 80
        while True:
            try:
                result = sql_query(port, "SELECT id FROM ha_ledger ORDER BY id", timeout=3)
                if "rows" not in result:
                    raise RuntimeError(f"cold-open query failed: {result}")
                rows = {int(row[0]) for row in result["rows"]}
                break
            except Exception:
                if process.poll() is not None:
                    raise RuntimeError(f"cold-opened database exited {process.returncode}")
                if time.monotonic() > deadline:
                    raise TimeoutError("cold-opened database did not accept queries")
                time.sleep(0.1)
        assert rows == expected, f"cold-opened ledger differs: {sorted(rows ^ expected)}"
        assert sql_query(port, "SELECT pg_is_in_recovery()")["rows"] == [["f"]], \
            "cold-opened survivor did not own a writable timeline"
        if sync_rows:
            assert require_query(port, "SELECT id FROM ha_sync ORDER BY id") == [
                ["1"], ["2"], ["3"]], "cold-opened survivor lost a synchronous write"
        if logical_position is not None:
            assert require_query(port, "SELECT id FROM follow_items ORDER BY id") == [
                ["1"], ["2"]], "cold-opened logical source missed a committed row"
            assert logical_slot_position(port) == logical_position, \
                "cold-opened logical slot changed the acknowledged position"
        record_event(root, "cold_open_reconciled", node=candidate, count=len(rows),
                     process_pid=process.pid, port=port)
    finally:
        if process.poll() is None:
            process.send_signal(signal.SIGINT)
        try:
            process.wait(timeout=20)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)
        exited = pidfd_exited(handle)
        os.close(handle)
        record_event(root, "cold_open_stopped", node=candidate,
                     returncode=process.returncode, pidfd_exited=exited)
        stopped_cleanly = process.returncode == 0 and exited
    assert stopped_cleanly, "cold-opened database did not shut down"


def unused_loopback_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def require_checksum_control(root, bin_dir, index):
    result = subprocess.run([str(bin_dir / "pg_controldata"), str(root / f"data-{index}")],
                            capture_output=True, text=True, check=True, timeout=90)
    line = next((line for line in result.stdout.splitlines()
                 if line.startswith("Data page checksum version:")), None)
    if line is None or line.partition(":")[2].strip() != "1":
        raise AssertionError(f"node {index} did not publish checksum version 1: {result.stdout}")
    record_event(root, "checksum_control", node=index, version=1)


def synchronous_voters_ready(root, port, mode, engine):
    sender_query = ("SELECT application_name,sync_state FROM pg_stat_replication "
                    "ORDER BY application_name" if engine == "c" else
                    "SELECT a.application_name,s.sync_state "
                    "FROM pg_stat_get_wal_senders() s "
                    "JOIN pg_stat_activity a ON a.pid=s.pid "
                    "ORDER BY a.application_name")
    initial_voter = None
    def ready(limit):
        nonlocal initial_voter
        result = sql_query(port, sender_query, limit)
        if "error" in result:
            raise RuntimeError(f"synchronous sender query failed: {result}")
        rows = result.get("rows", [])
        states = sorted(row[1] for row in rows)
        accepted = (len(rows) == 2 and
                    (states in (["async", "sync"], ["potential", "sync"])
                     if mode == "priority" else states == ["quorum", "quorum"]))
        if accepted and mode == "priority":
            initial_voter = next(name for name, state in rows if state == "sync")
        return accepted
    wait_for_sql(f"{mode} synchronous voters ready", ready, timeout=60)
    names = require_query(port, "SHOW synchronous_standby_names")
    record_event(root, "sync_voters_ready", mode=mode, names=names,
                 initial_voter=initial_voter)
    return initial_voter


def logical_slot_position(port, limit=3):
    try:
        result = sql_query(port, "SELECT pg_wal_lsn_diff(confirmed_flush_lsn, '0/0')::bigint "
                           "FROM pg_replication_slots WHERE slot_name='live_copy'", limit)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return None  # Patroni restarts a standby while copying its logical slot.
    rows = result.get("rows", [])
    return int(rows[0][0]) if rows and rows[0][0] else None


def consume_logical(port, expected_ids):
    fixture = Path(__file__).parent / "interop/patroni-follow.py"
    result = subprocess.run([sys.executable, "-c", LOGICAL_CONSUMER_PROBE,
                             str(fixture), str(port), json.dumps(expected_ids)],
                            capture_output=True, text=True, check=True, timeout=30)
    return int(json.loads(result.stdout)["position"])


def logical_consumer_transition(root, apis, ports, old, database_handles,
                                initial_pids):
    candidate = (old + 1) % 3
    replicas = [index for index in range(3) if index != old]
    require_query(ports[old], "CREATE TABLE follow_items (id integer PRIMARY KEY)")
    require_query(ports[old], "CREATE PUBLICATION live_copy_pub FOR TABLE follow_items")
    slot = {"slots": {"live_copy": {"type": "logical", "database": "postgres",
                                     "plugin": "pgoutput"}}}
    request = Request(f"http://127.0.0.1:{apis[old]}/config",
                      data=json.dumps(slot).encode(), method="PATCH",
                      headers={"Content-Type": "application/json"})
    with urlopen(request, timeout=10) as response:
        assert response.status == 200, response.status
    wait_for_sql("Patroni-managed logical slot on leader",
                 lambda limit: logical_slot_position(ports[old], limit) is not None,
                 timeout=60)
    require_query(ports[old], "INSERT INTO follow_items VALUES (1)")
    first = consume_logical(ports[old], [1])
    for index in replicas:
        wait_for_sql(f"standby {index} logical slot copies consumer acknowledgment",
                     lambda limit, i=index: logical_slot_position(ports[i], limit) == first,
                     timeout=60)
        new_pid = capture_restarted_database(root / f"data-{index}",
                                             initial_pids[index], database_handles,
                                             f"standby {index} logical slot copy restart", 20)
        record_event(root, "logical_slot_copy_restart", node=index,
                     old_pid=initial_pids[index], new_pid=new_pid)
    require_query(ports[old], "INSERT INTO follow_items VALUES (2)")
    wait_for_sql("unconsumed committed row replayed on promotion candidate",
                 lambda limit: sql_query(ports[candidate],
                                         "SELECT id FROM follow_items ORDER BY id", limit
                                         ).get("rows") == [["1"], ["2"]], timeout=45)
    assert logical_slot_position(ports[candidate]) == first, \
        "standby acknowledged a logical commit before consumer feedback"
    record_event(root, "logical_consumer_ack", leader=old, row=1, position=first)
    switchover(root, apis, ports, old, database_handles)
    assert logical_slot_position(ports[candidate]) == first, \
        "promotion advanced the slot past an unconsumed commit"
    second = consume_logical(ports[candidate], [2])
    assert second > first, (first, second)
    record_event(root, "logical_consumer_ack", leader=candidate, row=2, position=second)
    return candidate, second


def smoke(root, consul, patroni, source, cbin, engine, base, scenario, settle_seconds):
    cut = scenario.removeprefix("cut-") if scenario.startswith("cut-") else None
    if cut and engine != "native":
        raise ValueError("adoption crash cuts require the native engine")
    if cut and os.environ.get("PG_LISP_CORE"):
        raise ValueError("adoption crash cuts require a source-built native executable")
    sync_mode = ("priority" if scenario == "sync-priority" else
                 "quorum" if scenario == "sync-quorum" else None)
    logical_mode = scenario == "logical-consumer"
    root.mkdir(mode=0o700)
    bin_dir = native_bin(root, source, cbin, cut) if engine == "native" else cbin
    consuls, nodes, database_handles = [], [], []
    leader = None
    cold_candidate, cold_expected, cold_logical = None, None, None
    manifest = {"engine": engine, "scenario": scenario, "root": str(root),
                "patroni_locale": "C",
                "consul_sha256": digest(consul), "patroni_sha256": digest(patroni),
                "database_sha256": digest(source / "pg-lisp.sh" if engine == "native"
                                          else cbin / "postgres"),
                "harness_sha256": digest(Path(__file__)),
                "patroni_version": version("patroni"),
                "psycopg2_version": version("psycopg2-binary"),
                "py_consul_version": version("py-consul"),
                "source_commit": subprocess.run(["git", "rev-parse", "HEAD"], cwd=source,
                    capture_output=True, text=True, check=True).stdout.strip()}
    manifest["consul_version"] = subprocess.run([str(consul), "version"],
        capture_output=True, text=True, check=True).stdout.splitlines()[0]
    expected_versions = {"patroni_version": "4.1.5",
                         "psycopg2_version": "2.9.11",
                         "py_consul_version": "1.7.1",
                         "consul_version": "Consul v1.22.1"}
    for package, expected in expected_versions.items():
        if manifest[package] != expected:
            raise RuntimeError(f"{package}: expected {expected}, got {manifest[package]}")
    if cut:
        manifest["adoption_cut_driver_sha256"] = digest(source / "t/patroni-adoption-cut.lisp")
    interpreter = patroni.read_bytes().splitlines()[0].removeprefix(b"#!").decode().split()[0]
    if Path(interpreter).absolute() != Path(sys.executable).absolute():
        raise RuntimeError("Patroni entry point and harness must use the same pinned Python")
    source_diff = subprocess.run(["git", "diff", "--binary", "HEAD", "--", "."],
                                 cwd=source, capture_output=True, check=True).stdout
    untracked = subprocess.run(["git", "ls-files", "--others", "--exclude-standard",
                                "-z", "--", "."], cwd=source, capture_output=True,
                               check=True).stdout.split(b"\0")
    untracked = sorted(name for name in untracked if name)
    source_state = hashlib.sha256()
    source_state.update(source_diff)
    for name in untracked:
        source_state.update(name + b"\0")
        source_state.update(digest(source / os.fsdecode(name)).encode())
    manifest["source_diff_sha256"] = source_state.hexdigest()
    manifest["source_untracked"] = [os.fsdecode(name) for name in untracked]
    manifest["source_dirty"] = bool(source_diff or untracked)
    if engine == "native":
        cache = Path(os.environ.get("PG_LISP_HA_CACHE_HOME", root / "patroni-cache")).resolve()
        cache.mkdir(mode=0o700, exist_ok=True)
        manifest["cache_home"] = str(cache)
        sbcl = Path(os.environ.get("SBCL", "sbcl"))
        if not sbcl.is_absolute():
            from shutil import which
            sbcl = Path(which(str(sbcl)))
        manifest["sbcl_sha256"] = digest(sbcl.resolve())
        manifest["sbcl_version"] = subprocess.run([sbcl, "--version"], capture_output=True,
                                                   text=True, check=True).stdout.strip()
        core = os.environ.get("PG_LISP_CORE")
        if core:
            manifest["pg_lisp_core_sha256"] = digest(Path(core))
        else:
            warm_native_cache(root, source, sbcl, cache)
    else:
        manifest["postgres_version"] = subprocess.run([cbin / "postgres", "--version"],
                                                       capture_output=True, text=True,
                                                       check=True).stdout.strip()
    peers_output = None
    writers = []
    try:
        for index in range(3):
            command, ports = consul_command(consul, root, index, base)
            consuls.append(start(command, root / f"consul-{index}.log"))
        def quorum():
            nonlocal peers_output
            if not all(map(alive, consuls)):
                raise RuntimeError("Consul agent exited before quorum")
            try:
                result = subprocess.run([consul, "operator", "raft", "list-peers",
                    f"-http-addr=127.0.0.1:{base}"], capture_output=True, text=True, timeout=3)
            except subprocess.TimeoutExpired:
                return False
            if result.returncode == 0 and quorum_peers(result.stdout, root, base):
                peers_output = result.stdout
                return True
            return False
        wait_for("three Consul quorum peers", quorum, timeout=45)
        manifest["dcs_peers"] = peers_output
        manifest["consul_pids"] = [process.pid for process in consuls]
        record_event(root, "quorum", peers=peers_output)
        print("Consul quorum 3/3 PASS", flush=True)
        ports, apis = [], []
        for index in range(3):
            path, port, api = node_config(root, index, base + index, bin_dir,
                                          f"p21-{root.name}", base + 100, base + 110,
                                          "on" if sync_mode == "priority" else sync_mode,
                                          logical_mode)
            ports.append(port)
            apis.append(api)
            environment = {key: value for key, value in os.environ.items()
                           if not key.startswith("PATRONI_")}
            environment["XDG_CACHE_HOME"] = str(cache if engine == "native" else root / "patroni-cache")
            environment["LC_ALL"] = "C"
            if cut:
                environment["PG_LISP_ADOPTION_CUT"] = cut
                environment["PG_LISP_ADOPTION_CUT_MARKER"] = str(root / "adoption-cut-used")
            nodes.append(start([patroni, str(path)], root / f"patroni-{index}.log",
                               env=environment))
        manifest["patroni_pids"] = [process.pid for process in nodes]
        manifest["database_ports"] = ports
        manifest["rest_ports"] = apis
        (root / "manifest.json").write_text(json.dumps(manifest, indent=2))
        current = None
        def ready():
            nonlocal current
            current = ready_roles(apis, base, f"p21-{root.name}")
            return current is not None
        wait_for("Patroni leader and two replicas", ready, timeout=130)
        manifest["database_pids"] = [int((root / f"data-{index}" / "postmaster.pid")
                                           .read_text().splitlines()[0]) for index in range(3)]
        for pid in manifest["database_pids"]:
            database_handles.append(os.pidfd_open(pid))
        (root / "manifest.json").write_text(json.dumps(manifest, indent=2))
        (root / "ready-roles.json").write_text(json.dumps(current))
        leader = next(index for index, role in enumerate(current) if role in ("leader", "primary"))
        record_event(root, "ready", roles=current, leader=leader)
        initial_voter = (synchronous_voters_ready(root, ports[leader], sync_mode, engine)
                         if sync_mode else None)
        require_checksum_control(root, bin_dir, leader)
        require_query(ports[leader], "CREATE TABLE ha_smoke (id integer PRIMARY KEY)")
        require_query(ports[leader], "CREATE TABLE ha_ledger (id bigint PRIMARY KEY)")
        require_query(ports[leader], "INSERT INTO ha_smoke VALUES (1)")
        record_event(root, "write", node=leader, row=1)
        for index in range(3):
            wait_for_sql(f"node {index} visible write",
                         lambda limit, i=index: observed(ports[i], 1, limit), timeout=45)
            record_event(root, "read", node=index, row=1)
        print(f"Patroni 3/3 role and read after write PASS leader=n{leader}", flush=True)
        if scenario in ("switchover", "primary-crash", "dcs-loss", "dcs-divergent",
                       "sync-priority", "sync-quorum", "logical-consumer") or cut:
            writers = [LedgerWriter(root, apis, ports),
                       LedgerWriter(root, apis, ports, fixed_node=leader)]
            for writer in writers:
                writer.start()
            def initial_client_acks():
                for writer in writers:
                    writer.check()
                return all(any(entry["status"] == "acknowledged"
                               for entry in writer.attempts) for writer in writers)
            wait_for("ledger records initial acknowledged write",
                     initial_client_acks, timeout=15)
        if settle_seconds:
            before = reload_counts(root)
            time.sleep(settle_seconds)
            assert ready_roles(apis, base, f"p21-{root.name}") == current, "roles changed while settling"
            for index in range(3):
                wait_for_sql(f"node {index} still reads after settling",
                             lambda limit, i=index: observed(ports[i], 1, limit), timeout=15)
            after = reload_counts(root)
            record_event(root, "settled", seconds=settle_seconds,
                         reload_counts_before=before, reload_counts_after=after)
            assert after == before, "Patroni requested another reload while configuration was unchanged"
        if scenario == "switchover" or cut:
            switchover(root, apis, ports, leader, database_handles, cut)
            cold_candidate = (leader + 1) % 3
            cold_expected = finish_ledger(root, writers, ports,
                                          leader, cold_candidate)
        elif scenario == "primary-crash":
            candidate = primary_crash(root, apis, ports, leader, nodes, database_handles,
                                      base + (leader + 1) % 3)
            wait_for("five post-failover client acknowledgments",
                     lambda: sum(entry["status"] == "acknowledged"
                                 and entry["node"] == candidate
                                 for entry in writers[0].attempts) >= 5, timeout=15)
            cold_candidate = candidate
            cold_expected = finish_ledger(
                root, writers, ports, leader, candidate, allow_loss=True,
                surviving=tuple(index for index in range(3) if index != leader),
                old_unavailable=True)
        elif scenario == "dcs-loss":
            candidate = dcs_contact_loss(root, apis, ports, leader, consuls,
                                         database_handles, base + (leader + 1) % 3)
            cold_candidate = candidate
            cold_expected = finish_ledger(root, writers, ports,
                                          leader, candidate, allow_loss=True)
        elif scenario == "dcs-divergent":
            candidate = divergent_dcs_rejoin(root, apis, ports, leader, nodes,
                                               consuls, database_handles,
                                               manifest["database_pids"],
                                               base + (leader + 1) % 3, engine)
            cold_candidate = candidate
            cold_expected = finish_ledger(root, writers, ports,
                                           leader, candidate, allow_loss=True)
        elif sync_mode:
            initial_voter = synchronous_voters_ready(root, ports[leader], sync_mode,
                                                      engine)
            candidate = synchronous_transition(root, apis, ports, leader, nodes,
                                               database_handles, manifest["database_pids"],
                                               sync_mode, engine,
                                               base + (leader + 1) % 3, initial_voter)
            cold_candidate = candidate
            cold_expected = finish_ledger(root, writers, ports,
                                          leader, candidate)
        elif logical_mode:
            candidate, confirmed = logical_consumer_transition(
                root, apis, ports, leader, database_handles,
                manifest["database_pids"])
            cold_candidate = candidate
            cold_expected = finish_ledger(root, writers, ports, leader, candidate)
            cold_logical = confirmed
        if cold_candidate is not None:
            require_checksum_control(root, bin_dir, cold_candidate)
    finally:
        cleanup_errors = []
        for writer in writers:
            if writer.thread.is_alive():
                try:
                    writer.stop()
                except Exception as error:
                    cleanup_errors.append(f"ledger writer: {error}")
        patroni_signaled = [False] * len(nodes)
        consul_signaled = [False] * len(consuls)
        shutdown_leader = cold_candidate if cold_candidate is not None else leader
        shutdown_order = [index for index in reversed(range(len(nodes)))
                          if index != shutdown_leader]
        if shutdown_leader is not None:
            shutdown_order.append(shutdown_leader)
        for index in shutdown_order:
            process = nodes[index]
            try:
                patroni_signaled[index] = stop(process, signal.SIGTERM)
            except Exception as error:
                cleanup_errors.append(f"Patroni n{index}: {error}")
        database_pids = []
        for index in range(3):
            try:
                database_pids.append(stop_database(root / f"data-{index}"))
            except Exception as error:
                cleanup_errors.append(f"database n{index}: {error}")
                database_pids.append("cleanup failed")
        for index in reversed(range(len(consuls))):
            process = consuls[index]
            try:
                consul_signaled[index] = stop(process)
            except Exception as error:
                cleanup_errors.append(f"Consul {process.pid}: {error}")
        database_exited = []
        for handle in database_handles:
            try:
                database_exited.append(pidfd_exited(handle))
            except Exception as error:
                cleanup_errors.append(f"postmaster pidfd {handle}: {error}")
                database_exited.append(False)
            finally:
                os.close(handle)
        (root / "cleanup.json").write_text(json.dumps({
            "database_pids": database_pids,
            "database_exited": database_exited,
            "patroni_exits": [process.returncode for process in nodes],
            "patroni_signaled": patroni_signaled,
            "consul_exits": [process.returncode for process in consuls],
            "consul_signaled": consul_signaled,
            "errors": cleanup_errors}, indent=2))
        record_event(root, "cleanup", patroni_exits=[process.returncode for process in nodes],
                     database_pids=database_pids, database_exited=database_exited,
                     patroni_signaled=patroni_signaled, consul_signaled=consul_signaled,
                     errors=cleanup_errors)
        if cleanup_errors:
            raise RuntimeError("owned process cleanup failed: " + "; ".join(cleanup_errors))
    assert len(nodes) == 3 and all(signaled or (scenario == "primary-crash" and index == leader)
                                   for index, signaled in enumerate(patroni_signaled)), \
        "Patroni exited before shutdown"
    assert all(process.returncode == (-signal.SIGKILL if scenario == "primary-crash"
                                      and index == leader else 0)
               for index, process in enumerate(nodes)), "Patroni did not exit as scheduled"
    assert all(pid is None for pid in database_pids), "a postmaster outlived Patroni"
    expected_database_processes = (4 if scenario in ("switchover", "dcs-loss",
                                                 "dcs-divergent", "sync-priority",
                                                 "sync-quorum") or cut else
                                       6 if logical_mode else 3)
    assert len(database_exited) == expected_database_processes and all(database_exited), \
        "a held postmaster process survived"
    assert len(consuls) == 3 and all(consul_signaled), "Consul exited before shutdown"
    # The final Consul can wait indefinitely for its departed quorum. stop()
    # force-kills it after 45 seconds; both outcomes leave no owned process.
    assert all(process.returncode == 1 or
               (process.returncode == -signal.SIGKILL and
                getattr(process, "_forced_cleanup", False))
               for process in consuls), \
        "Consul cleanup left an unexpected exit status"
    if cold_expected is not None:
        cold_postgres = source / "pg-lisp.sh" if engine == "native" else bin_dir / "postgres"
        cold_open_leader(root, cold_postgres, cold_candidate, unused_loopback_port(),
                         cold_expected,
                         cache if engine == "native" else None, cold_logical,
                         bool(sync_mode))


def observed(port, count=1, timeout=5):
    try:
        return sql_query(port, "SELECT * FROM ha_smoke ORDER BY id", timeout)["rows"] == [
            [str(index)] for index in range(1, count + 1)]
    except Exception:
        return False


def main():
    def interrupt(_signum, _frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--consul", type=Path, required=True)
    parser.add_argument("--patroni", type=Path, required=True)
    parser.add_argument("--source", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--c-bin", type=Path, required=True)
    parser.add_argument("--engine", choices=("native", "c"), default="native")
    parser.add_argument("--scenario", choices=("smoke", "switchover", "primary-crash",
                                                "dcs-loss", "dcs-divergent",
                                                "sync-priority", "sync-quorum",
                                                 "logical-consumer",
                                              "cut-after-evacuation-rename",
                                              "cut-after-installation-rename",
                                              "cut-after-follow-journal-rename"),
                        default="smoke")
    parser.add_argument("--settle-seconds", type=int, default=0)
    parser.add_argument("--base-port", type=int, default=20700)
    args = parser.parse_args()
    if not 0 <= args.settle_seconds <= 60:
        parser.error("--settle-seconds must be between 0 and 60")
    smoke(args.root.resolve(), args.consul.resolve(strict=True),
          args.patroni.resolve(strict=True), args.source.resolve(strict=True),
          args.c_bin.resolve(strict=True),
           args.engine, args.base_port, args.scenario, args.settle_seconds)


if __name__ == "__main__":
    main()
