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
import subprocess
import sys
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
    print(json.dumps({'rows': rows}))
except Exception as error:
    fields = getattr(error, 'fields', None)
    if fields is None:
        raise
    print(json.dumps({'error': fields.get('C'), 'message': str(error)}))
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
        if remaining <= 0:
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
    with os.fdopen(os.pidfd_open(pid), "rb") as owned:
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


def native_bin(root, source, cbin):
    directory = root / "bin"
    directory.mkdir(mode=0o700)
    for name in ("initdb", "pg_ctl", "pg_basebackup", "pg_rewind", "pg_controldata",
                 "pg_waldump", "postgres"):
        actual = source / ("pg-lisp.sh" if name == "postgres" else f"bin/{name}")
        wrapper = directory / name
        wrapper.write_text(f"#!/bin/sh\nexec {shlex.quote(str(actual))} \"$@\"\n")
        wrapper.chmod(0o755)
    (directory / "pg_isready").symlink_to(cbin / "pg_isready")
    return directory


def warm_native_cache(root, source, sbcl):
    cache = root / "patroni-cache"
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


def node_config(root, index, consul_port, bin_dir, scope, db_base, api_base):
    name = f"n{index}"
    port, api = db_base + index, api_base + index
    config = {
        "scope": scope, "namespace": "/service/", "name": name,
        "log": {"level": "INFO", "type": "plain"},
        "restapi": {"listen": f"127.0.0.1:{api}", "connect_address": f"127.0.0.1:{api}"},
        "consul": {"host": f"127.0.0.1:{consul_port}", "register_service": False},
        "bootstrap": {"dcs": {"ttl": 20, "loop_wait": 1, "retry_timeout": 3,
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
                "rewind": {"username": "rewind_user", "password": "test"}},
            "pg_hba": ["host all all 127.0.0.1/32 trust",
                       "host replication all 127.0.0.1/32 trust"],
            "parameters": {"max_connections": 100}}}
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
        key = quote(f"service/{scope}/leader", safe="/")
        with urlopen(f"http://127.0.0.1:{consul_port}/v1/kv/{key}?raw", timeout=1) as response:
            owner = response.read().decode().strip()
        with urlopen(f"http://127.0.0.1:{apis[primary]}/primary", timeout=1) as response:
            healthy = response.status == 200
    except Exception:
        return None
    return current if healthy and owner == f"n{primary}" else None


def switchover(apis, ports, old):
    candidate = (old + 1) % 3
    body = json.dumps({"leader": f"n{old}", "candidate": f"n{candidate}"}).encode()
    request = Request(f"http://127.0.0.1:{apis[old]}/switchover", data=body,
                      headers={"Content-Type": "application/json"})
    started = time.monotonic()
    with urlopen(request, timeout=60) as response:
        assert response.status == 200, response.status
    wait_for("candidate becomes primary", lambda: roles(apis)[candidate] in
             ("leader", "primary"), timeout=80)
    wait_for("former primary follows", lambda: roles(apis)[old] == "replica", timeout=80)
    require_query(ports[candidate], "INSERT INTO ha_smoke VALUES (2)")
    for index in range(3):
        wait_for_sql(f"node {index} visible switched write",
                     lambda limit, i=index: observed(ports[i], 2, limit), timeout=45)
    assert sql_query(ports[old], "INSERT INTO ha_smoke VALUES (3)")["error"] == "25006"
    print(f"Patroni switchover n{old}->n{candidate} and old primary fence PASS "
          f"seconds={time.monotonic()-started:.3f}", flush=True)


def smoke(root, consul, patroni, source, cbin, engine, base, scenario, settle_seconds):
    root.mkdir(mode=0o700)
    bin_dir = native_bin(root, source, cbin) if engine == "native" else cbin
    consuls, nodes, database_handles = [], [], []
    leader = None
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
    interpreter = patroni.read_bytes().splitlines()[0].removeprefix(b"#!").decode().split()[0]
    if Path(interpreter).absolute() != Path(sys.executable).absolute():
        raise RuntimeError("Patroni entry point and harness must use the same pinned Python")
    source_diff = subprocess.run(["git", "diff", "--binary", "HEAD", "--", "."],
                                 cwd=source, capture_output=True, check=True).stdout
    manifest["source_diff_sha256"] = hashlib.sha256(source_diff).hexdigest()
    manifest["source_dirty"] = bool(source_diff)
    if engine == "native":
        (root / "patroni-cache").mkdir(mode=0o700)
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
            warm_native_cache(root, source, sbcl)
    else:
        manifest["postgres_version"] = subprocess.run([cbin / "postgres", "--version"],
                                                       capture_output=True, text=True,
                                                       check=True).stdout.strip()
    peers_output = None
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
                                          f"p21-{root.name}", base + 100, base + 110)
            ports.append(port)
            apis.append(api)
            environment = {key: value for key, value in os.environ.items()
                           if not key.startswith("PATRONI_")}
            environment["XDG_CACHE_HOME"] = str(root / "patroni-cache")
            environment["LC_ALL"] = "C"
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
        require_query(ports[leader], "CREATE TABLE ha_smoke (id integer PRIMARY KEY)")
        require_query(ports[leader], "INSERT INTO ha_smoke VALUES (1)")
        record_event(root, "write", node=leader, row=1)
        for index in range(3):
            wait_for_sql(f"node {index} visible write",
                         lambda limit, i=index: observed(ports[i], 1, limit), timeout=45)
            record_event(root, "read", node=index, row=1)
        print(f"Patroni 3/3 role and read after write PASS leader=n{leader}", flush=True)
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
        if scenario == "switchover":
            switchover(apis, ports, leader)
    finally:
        cleanup_errors = []
        patroni_signaled = [False] * len(nodes)
        consul_signaled = [False] * len(consuls)
        shutdown_order = [index for index in reversed(range(len(nodes)))
                          if index != leader]
        if leader is not None:
            shutdown_order.append(leader)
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
    assert len(nodes) == 3 and all(patroni_signaled), "Patroni exited before shutdown"
    assert all(process.returncode == 0 for process in nodes), "Patroni did not shut down cleanly"
    assert all(pid is None for pid in database_pids), "a postmaster outlived Patroni"
    assert len(database_exited) == 3 and all(database_exited), "a held postmaster process survived"
    assert len(consuls) == 3 and all(consul_signaled), "Consul exited before shutdown"
    assert all(process.returncode == 1 for process in consuls), "Consul did not shut down cleanly"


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
    parser.add_argument("--scenario", choices=("smoke", "switchover"), default="smoke")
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
