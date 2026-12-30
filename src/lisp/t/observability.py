"""Exercise the local exporter and live flight recorder against private databases."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, nullcontext
import http.client
import json
import os
from pathlib import Path
import re
import runpy
import select
import shutil
import socket
import subprocess
import sys
from threading import Event
import time

import psycopg

from bitmap import plans


HERE = Path(__file__).resolve().parent
DEMO = HERE.parent / "observability"
fixture = runpy.run_path(str(HERE / "command-complete.py"))
OwnedLisp = fixture["OwnedLisp"]
ControlClient = fixture["ControlClient"]
reference = runpy.run_path(str(HERE / "view-performance.py"))
exporter = runpy.run_path(str(DEMO / "exporter.py"))
HOOKS = ("(dispatch-frontend-frame commit-transaction ereport ereport-fatal send-error-response "
         "wait-for-relation-change index-only-page-visible-p index-scan-heap-page btree-scan-current-values)")


def connect(port):
    return psycopg.connect(host="127.0.0.1", hostaddr="127.0.0.1", port=port, dbname="postgres",
                           user="postgres", connect_timeout=5, autocommit=True, prepare_threshold=None)


@contextmanager
def lisp_server(tracking=False, settings=()):
    options = [("pg_stat_statements.enabled", "on")] if tracking else []
    server = OwnedLisp([*options, *settings])
    try:
        server.start()
        yield server, ControlClient(server.control_socket)
    except Exception:
        log = server.root / "server.log"
        if log.exists():
            print(log.read_text(errors="replace")[-2000:], file=sys.stderr)
        raise
    finally:
        server.stop()
        shutil.rmtree(server.root)


def value(client, expression):
    """Evaluate only fixture-generated forms on the owned private socket."""
    result = client.control(f'(let ((*print-pretty* nil)) (format t "~&OBS=~s~%" {expression}))')
    line = re.search(r"^OBS=(.*)$", result, re.M)
    assert line, result
    return line[1]


def load_recorder(client):
    assert value(client, "(fboundp 'start-flight-recorder)") == "NIL"
    client.control(f"(defvar *obs-before* (mapcar #'symbol-function '{HOOKS}))")
    client.control('(asdf:load-system "pg/observe")', timeout=60)
    assert_detached(client)


def assert_detached(client):
    check = f"(and (null (flight-recorder-snapshot)) (every #'eq *obs-before* (mapcar #'symbol-function '{HOOKS})))"
    assert value(client, check) == "T", "probe leaked or original definition changed"


@contextmanager
def recording(client, db, options=""):
    pid = db.info.backend_pid
    token = int(value(client, f"(start-flight-recorder {pid} {options})"))
    try:
        yield token
    finally:
        assert value(client, f"(stop-flight-recorder {token})") == ":STOPPED"
        assert_detached(client)


def expect_error(db, sql, state):
    try:
        db.execute(sql)
    except psycopg.Error as error:
        assert error.sqlstate == state, (state, error.sqlstate)
    else:
        raise AssertionError(f"expected SQLSTATE {state}")


def wait_until(read, expected):
    end = time.monotonic() + 5
    while time.monotonic() < end:
        actual = read()
        if actual == expected:
            return
        time.sleep(0.005)
    raise AssertionError((expected, actual))


def blocked_update(port, db, observer, event, check):
    """Cancel only after both servers' activity views identify the lock wait."""
    block = {"transactionid": "UPDATE observe SET payload='held' WHERE i=1",
             "relation": "ALTER TABLE observe ADD COLUMN observer_private int"}
    pid = db.info.backend_pid

    def status():
        return observer.execute(
            "SELECT state, wait_event_type, wait_event FROM pg_catalog.pg_stat_activity "
            f"WHERE pid = {pid}"
        ).fetchone()

    with connect(port) as holder, ThreadPoolExecutor(1) as pool:
        holder.execute("BEGIN")
        try:
            holder.execute(block[event])
            result = pool.submit(expect_error, db, "UPDATE observe SET payload=NULL WHERE i=1", "57014")
            wait_until(status, ("active", "Lock", event))
            def observed_wait():
                metrics = {m.label: m.value for m in exporter["activity"](observer)}
                return metrics["wait", "lock"], metrics["state", "idle_in_transaction"]

            wait_until(observed_wait, (1, 1))
            check()
            assert observer.execute(f"SELECT pg_cancel_backend({pid})").fetchone() == (True,)
            result.result(timeout=5)
        finally:
            holder.execute("ROLLBACK")
    assert observer.execute("SELECT payload FROM observe WHERE i=1").fetchone() == ("sample",)


def setup(db):
    db.execute("SET statement_timeout = '15s'")
    db.execute("CREATE TABLE observe (i int PRIMARY KEY, payload text)")
    db.execute("INSERT INTO observe VALUES(1, 'sample')")
    role, position, gap = exporter["wal"](db)
    assert (role.name, role.value) == ("in_recovery", 0)
    assert position.name == "wal_insert_position_bytes" and position.value > 0
    assert gap.name == "wal_flush_gap_bytes" and gap.value >= 0


def compare_reference(port):
    with connect(port) as db, connect(port) as observer:
        setup(db)
        for event in ("transactionid", "relation"):
            blocked_update(port, db, observer, event, lambda: None)
        assert db.execute("SELECT 17+%s", (2,)).fetchone() == (19,)
        trace_visibility(db, observer)


def expect_control_error(client, form, message):
    try:
        client.control(form)
    except ValueError as error:
        assert message.lower() in str(error).lower(), error
    else:
        raise AssertionError(form)


def wait_for_frames(client, token, count):
    """ReadyForQuery can reach the socket before dispatch cleanup publishes."""
    read = f"(flight-recorder-snapshot :id {token} :limit 0)"
    wait_until(lambda: value(client, f"(getf {read} :captured)"), str(count))


def snapshot(client, token, count, check):
    wait_for_frames(client, token, count)
    result = value(client, f"""(let* ((snapshot (flight-recorder-snapshot :id {token}))
                                     (frames (getf snapshot :frames))
                                     (frame (car (last frames))))
                                (declare (ignorable frame))
                                {check})""")
    assert result == "T", (check, result, client.control("(flight-recorder-snapshot :limit 3)"))


def timeline(client, token, title):
    reply = client.control(f"(print-flight-snapshot (flight-recorder-snapshot :id {token}))")
    begin = reply.index("Recorder ")
    print("\n" + title)
    print(reply[begin:reply.index("pg> ", begin)].rstrip(), flush=True)


def trace_conditions(db, observer, client):
    expect_control_error(client, "(start-flight-recorder -1)", "No admitted SQL backend")
    with recording(client, db, ':capacity 4 :stop-on "22012"') as token:
        expect_control_error(client, f"(start-flight-recorder {db.info.backend_pid})", "already attached")
        expect_control_error(client, f"(stop-flight-recorder {token + 1})", "Stale")
        expect_error(observer, "SELECT 12/0", "22012")
        db.execute("DO $$ BEGIN PERFORM 1/0; EXCEPTION WHEN division_by_zero THEN NULL; END $$")
        snapshot(client, token, 1, """
            (and (getf snapshot :connected) (not (getf snapshot :triggered))
                 (= (getf frame :signals) 1) (equal (getf frame :last-signal) "22012")
                 (not (getf frame :reported)))""")
        expect_error(db, "CREATE TABLE observe(i int)", "42P07")
        snapshot(client, token, 2, """
            (and (getf frame :ddl-restart-available) (equal (getf frame :reported) "42P07"))""")
        db.execute("INSERT INTO observe VALUES (2, 'private-test-marker')")
        snapshot(client, token, 3, """
            (let* ((resources (getf frame :resources)) (storage (getf resources :storage)))
              (and (plusp (getf storage :wal-bytes)) (plusp (getf storage :writes))
                   (plusp (getf resources :thread-cpu-us))
                   (= 1 (getf resources :commit-calls))
                   (= (getf resources :commit-wal-bytes) (getf storage :wal-bytes))
                   (integerp (getf resources :process-bytes-consed))
                   (not (search "private-test-marker" (prin1-to-string snapshot)))))""")
        expect_error(db, "SELECT 12/0", "22012")
        assert db.execute("SELECT 17").fetchone() == (17,)
        snapshot(client, token, 4, """
            (and (getf snapshot :triggered) (equal (getf frame :reported) "22012")
                 (not (getf frame :unwound)) (= (getf frame :sequence) 4))""")
        timeline(client, token, "Handled division by zero, duplicate table, implicit commit, uncaught division by zero")
    with recording(client, db, ":capacity 5 :resources nil") as next_token:
        expect_control_error(client, f"(stop-flight-recorder {token})", "Stale")
        db.execute("SELECT 1")
        assert db.execute("SELECT 17+%s", (2,)).fetchone() == (19,)
        snapshot(client, next_token, 6, """
            (and (= 1 (getf snapshot :overwritten))
                 (equal (map 'string (lambda (f) (getf f :type)) frames) "PBDES")
                 (every (lambda (f) (null (getf f :resources))) frames))""")


def trace_waits(port, db, observer, client):
    with recording(client, db, ':stop-on "57014"') as token:
        def in_flight():
            snapshot(client, token, 0, "(null frames)")

        blocked_update(port, db, observer, "transactionid", in_flight)
        snapshot(client, token, 1, """
            (and (getf snapshot :triggered) (equal (getf frame :reported) "57014")
                 (plusp (getf frame :xid-wait-us)) (zerop (getf frame :relation-wait-us)))""")
        timeline(client, token, "A waiting writer canceled by another session")
    with recording(client, db) as token:
        blocked_update(port, db, observer, "relation", in_flight)
        snapshot(client, token, 1, """
            (and (equal (getf frame :reported) "57014")
                 (plusp (getf frame :relation-wait-us)) (zerop (getf frame :xid-wait-us)))""")
    assert db.execute("SELECT 17").fetchone() == (17,)


def trace_detach(port, db, observer, client):
    """Stop while dispatch sleeps. A later recorder must not see the old frame."""
    original = value(client, "(flight-recorder-snapshot)")
    assert original == "NIL"
    old = int(value(client, f"(start-flight-recorder {db.info.backend_pid})"))
    new = None

    def replace():
        nonlocal new
        assert value(client, f"(stop-flight-recorder {old})") == ":STOPPED"
        assert_detached(client)
        new = int(value(client, f"(start-flight-recorder {db.info.backend_pid})"))

    try:
        blocked_update(port, db, observer, "transactionid", replace)
        db.execute("SELECT 17")
        snapshot(client, new, 1, "(and (zerop (getf frame :signals)) (null (getf frame :reported)))")
    finally:
        client.control(f"(stop-flight-recorder {new or old})")
        assert_detached(client)

    # Keep an unrelated wrapper installed across start and stop.
    client.control("""(sb-int:encapsulate 'ereport 'observe-test
                        (lambda (next &rest args) (apply next args)))""")
    try:
        with connect(port) as ephemeral:
            handle = int(value(client, f"(start-flight-recorder {ephemeral.info.backend_pid})"))
        wait_until(lambda: value(client, "(getf (flight-recorder-snapshot) :connected)"), "NIL")
        before = value(client, "(getf (flight-recorder-snapshot) :captured)")
        db.execute("SELECT 1")
        assert value(client, "(getf (flight-recorder-snapshot) :captured)") == before
        assert value(client, f"(stop-flight-recorder {handle})") == ":STOPPED"
        assert value(client, "(not (null (sb-int:encapsulated-p 'ereport 'observe-test)))") == "T"
    finally:
        client.control("(sb-int:unencapsulate 'ereport 'observe-test)")
    assert_detached(client)


def trace_failed_attach(db, client):
    """Fail after one successful install. Cleanup must not rebuild the hook plan."""
    result = value(client, f"""
        (let ((calls 0) (partial nil) (recorder nil))
          (unwind-protect
               (progn
                 (sb-int:encapsulate 'make-flight-recorder-hook-plan 'failed-attach-test
                   (lambda (next rec)
                     (incf calls)
                     (setf recorder rec)
                     (list (first (funcall next rec)) (cons nil #'identity))))
                 (handler-case
                     (handler-bind
                         ((error
                            (lambda (c)
                              (declare (ignore c))
                              (when recorder
                                (setf partial (sb-int:encapsulated-p
                                               'commit-transaction (flight-recorder-tag recorder)))))))
                       (start-flight-recorder {db.info.backend_pid}))
                   (error () (and partial (= 1 calls)))))
            (sb-int:unencapsulate 'make-flight-recorder-hook-plan 'failed-attach-test)))""")
    assert result == "T", result
    assert_detached(client)


def trace_reload(db, client):
    """Stop should reveal exactly the replacement definitions after reloading pg."""
    with recording(client, db, ":count-calls :index-only") as token:
        db.execute("SELECT 17")
        snapshot(client, token, 1, "(= (length frames) 1)")
        reply = client.control("(pg::reload)", timeout=240)
        assert "pg-lisp: reload complete" in reply, reply[-500:]
        replaced = value(client, f"""
            (let* ((names '{HOOKS})
                   (new (mapcar #'sb-ext:unencapsulated-function names))
                   (tag (flight-recorder-tag *flight-recorder*)))
              (prog1 (and (every (lambda (name) (sb-int:encapsulated-p name tag)) names)
                          (notany #'eq new *obs-before*))
                (setf *obs-before* new)))""")
        assert replaced == "T", "definitions were not reloaded beneath the live probes"
        expect_error(db, "SELECT 12/0", "22012")
        snapshot(client, token, 2, '(equal (getf frame :reported) "22012")')
    assert db.execute("SELECT 17").fetchone() == (17,)
    print("observability: live hooks survived reload and exposed the new definitions on stop")


def detail_totals(observer):
    """Use the same two independent queries in the correctness and CPU comparisons."""
    counts = observer.execute(
        "SELECT sum(calls), sum(rows), sum(total_exec_time) "
        "FROM pg_catalog.pg_stat_statements(false) WHERE toplevel"
    ).fetchone()
    usage = observer.execute(
        "SELECT sum(execution_errors), sum(execution_cancellations), sum(relation_reads), "
        "sum(clean_cache_hits), sum(relation_writes), sum(spill_read_bytes), "
        "sum(spill_written_bytes), sum(wal_records), sum(wal_bytes) "
        "FROM pg_catalog.pg_stat_statements_resources WHERE toplevel"
    ).fetchone()
    return counts, usage


def check_totals(observer):
    """Compare the compact view to the two detail views at a quiescent point."""
    assert observer.execute(
        "SELECT oid, relkind FROM pg_catalog.pg_class WHERE relname = 'pg_lisp_stat_statement_shards'"
    ).fetchone() == (15989, "v")
    counts, usage = detail_totals(observer)
    stats = {sample.name: sample.value for sample in exporter["statements"](observer)}
    assert counts[0] > 0 and usage[0] > 0 and usage[1] >= 3 and usage[3] > 0
    assert (stats["retained_calls"], stats["retained_rows"]) == counts[:2]
    assert abs(stats["retained_execution_seconds"] * 1000 - counts[2]) < 1e-6
    fields = [name for name in exporter["RETAINED"] if name not in ("calls", "rows")]
    assert tuple(stats["retained_" + field] for field in fields) == usage
    return stats


PROBE_RANGE = "SELECT k FROM probe WHERE k BETWEEN 1 AND 12 ORDER BY k"


def setup_probe(db):
    db.execute("CREATE TABLE probe (k integer PRIMARY KEY, s varchar(127)) WITH (autovacuum_enabled=false)")
    rows = ",".join(f"({i},'{i:05d}{'x' * 122}')" for i in range(1024))
    db.execute("INSERT INTO probe VALUES " + rows)
    db.execute("VACUUM ANALYZE probe")


def visibility_steps(db, observer):
    """Update an unselected neighbor on the same heap page. Compare calls with EXPLAIN."""
    expected = [(i,) for i in range(1, 13)]
    for i, writes in enumerate((None, "UPDATE probe SET s='new' WHERE k=0", "VACUUM probe"), 1):
        if writes:
            observer.execute(writes)
        assert db.execute(PROBE_RANGE).fetchall() == expected
        plan, = observer.execute("EXPLAIN (ANALYZE, FORMAT JSON) " + PROBE_RANGE).fetchone()
        scan, = (node for node in plans(plan[0]["Plan"]) if node["Node Type"] == "Index Only Scan")
        fetches = 12 if i == 2 else 0
        assert scan["Heap Fetches"] == fetches, scan
        yield fetches


def trace_visibility(db, observer, client=None):
    setup_probe(observer)
    scope = recording(client, db, ":resources nil :count-calls :index-only") if client else nullcontext()
    with scope as token:
        for i, fetches in enumerate(visibility_steps(db, observer), 1):
            if client:
                snapshot(client, token, i, f"""
                    (equal (getf frame :calls)
                           '((index-only-page-visible-p . 12) (index-scan-heap-page . {fetches})
                             (btree-scan-current-values . 12)))""")
        if client:
            timeline(client, token, "Same 12 index keys before a neighbor UPDATE, after it, and after VACUUM")


def insert_position(db):
    # Read the primary's shared WAL position directly so the C and Lisp runs
    # have a common measure independent of recorder and exporter accounting.
    # A position delta can include padding and WAL from other backends.
    position, = db.execute(
        "SELECT pg_catalog.pg_wal_lsn_diff(pg_catalog.pg_current_wal_insert_lsn(), '0/0'::pg_lsn)"
    ).fetchone()
    return int(position)


def trace_publication(db, observer, client):
    before = insert_position(observer)
    with recording(client, db, ":capacity 3") as token:
        db.execute("BEGIN")
        db.execute("INSERT INTO observe VALUES(3, 'committed')")
        db.execute("COMMIT")
        snapshot(client, token, 3, """
            (flet ((storage (f) (getf (getf f :resources) :storage)))
              (and (zerop (getf (storage (second frames)) :wal-bytes))
                   (zerop (getf (getf (second frames) :resources) :commit-calls))
                   (= 1 (getf (getf frame :resources) :commit-calls))
                   (plusp (getf (getf frame :resources) :commit-us))
                   (plusp (getf (storage frame) :wal-bytes))
                   (= (getf (storage frame) :wal-bytes)
                      (getf (getf frame :resources) :commit-wal-bytes))
                   (plusp (getf (storage frame) :writes))))""")
        timeline(client, token, "Explicit BEGIN, INSERT, COMMIT")
    assert insert_position(observer) > before
    assert observer.execute("SELECT payload FROM observe WHERE i=3").fetchone() == ("committed",)


def exporter_env(port):
    # libpq can take a service file's target before applying PGHOST and PGPORT.
    clean = {key: val for key, val in os.environ.items() if not key.startswith("PG")}
    return dict(clean, PGHOST="127.0.0.1", PGHOSTADDR="127.0.0.1", PGPORT=str(port),
                PGUSER="postgres", PGDATABASE="postgres")


@contextmanager
def http_exporter(port, listen=0, pressure_only=False):
    mode = ["--pressure-only"] if pressure_only else []
    process = subprocess.Popen([sys.executable, DEMO / "exporter.py", "--serve", str(listen), *mode],
                               env=exporter_env(port), stdout=subprocess.PIPE, text=True)
    try:
        assert select.select([process.stdout], [], [], 10)[0], "no exporter startup message"
        line = process.stdout.readline().strip()
        match = re.fullmatch(r"http://127\.0\.0\.1:(\d+)/metrics", line)
        assert match, line
        yield int(match[1])
    finally:
        if process.poll() is None:
            process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
        process.stdout.close()


def get(port, path="/metrics", status=200):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=8)
    try:
        connection.request("GET", path)
        response = connection.getresponse()
        assert response.status == status
        if status == 200:
            assert response.getheader("Content-Type").startswith("text/plain; version=0.0.4")
        return response.read().decode("ascii")
    finally:
        connection.close()


def metrics(text):
    result = {}
    for line in text.splitlines():
        if line.startswith("#"):
            continue
        name, number = line.split()
        assert name not in result, name
        assert re.fullmatch(r'pg_lisp_\w+(?:\{(?:state|wait)="[a-z_]+"\})?', name), name
        result[name] = float(number)
    return result


def test_dashboard(samples):
    dashboard = json.loads((DEMO / "dashboard.json").read_text())
    queries = [target["expr"] for panel in dashboard["panels"] for target in panel["targets"]]
    names = set(re.findall(r"pg_lisp_\w+", " ".join(queries)))
    primary = {key.split("{")[0] for key in samples}
    assert names - primary == {"pg_lisp_wal_replay_position_bytes", "pg_lisp_wal_replay_gap_bytes"}
    assert all('job="pg-lisp",instance="$instance"' in q for q in queries)


def test_push(port, expected):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as receiver:
        receiver.bind(("127.0.0.1", 0))
        receiver.settimeout(3)
        subprocess.run([sys.executable, DEMO / "exporter.py", "--statsd", str(receiver.getsockname()[1])],
                       env=exporter_env(port), timeout=10, check=True)
        gauges = {}
        for _ in expected:
            packet = receiver.recv(2048).decode("ascii")
            match = re.fullmatch(r"(pg_lisp\.[a-z_]+(?:\.[a-z_]+)?):([^|]+)\|g", packet)
            assert match and match[1] not in gauges, packet
            gauges[match[1]] = float(match[2])
    assert gauges["pg_lisp.up"] == 1
    assert gauges["pg_lisp.retained_calls"] == expected["pg_lisp_retained_calls"]
    assert gauges["pg_lisp.sessions.idle"] == expected['pg_lisp_sessions{state="idle"}']


def test_collector():
    """A stuck scrape cannot queue work or leak a late result into a later response."""
    release = Event()
    calls = []
    metric = exporter["Metric"]

    def read():
        calls.append(1)
        assert release.wait(timeout=5)
        return [metric("sequence", len(calls), "Test sequence.")]

    collector = exporter["Collector"](read, timeout=0.02)
    try:
        first = collector.scrape()
        pending = collector.pending
        second = collector.scrape()
        assert pending is collector.pending
        for sample in (first, second):
            assert [m.name for m in sample] == ["up", "scrape_duration_seconds"]
            assert sample[0].value == 0
    finally:
        release.set()
    pending.join(timeout=5)
    assert not pending.is_alive()
    collector.timeout = 5
    fresh = {m.name: m.value for m in collector.scrape()}
    assert fresh["up"] == 1 and fresh["sequence"] == 2

    interleaved = [metric("sessions", 1, "Sessions.", label=("state", "active")),
                   metric("up", 1, "Healthy."),
                   metric("sessions", 0, "Sessions.", label=("state", "idle"))]
    text = exporter["prometheus"](interleaved).decode("ascii")
    assert text.count("# HELP pg_lisp_sessions ") == text.count("# TYPE pg_lisp_sessions ") == 1
    assert text.index('state="active"') < text.index('state="idle"') < text.index("# HELP pg_lisp_up ")


def test_pressure_only(port, expected):
    response = subprocess.run([sys.executable, DEMO / "exporter.py", "--pressure-only"],
                              env=exporter_env(port), timeout=10, check=True, stdout=subprocess.PIPE)
    light = metrics(response.stdout.decode("ascii"))
    assert light["pg_lisp_up"] == light["pg_lisp_statements_enabled"] == 1
    assert light["pg_lisp_statement_totals_collected"] == 0
    assert not any(key.startswith("pg_lisp_retained_") for key in light)
    for key in expected:
        if key.startswith("pg_lisp_statement_") and key != "pg_lisp_statement_totals_collected":
            assert light[key] == expected[key], key


def test_metrics(port, http_port, db, observer):
    get(http_port, "/metrics?query=untrusted", status=404)
    db.execute("SELECT 'private-test-marker'")
    before = check_totals(observer)
    text = get(http_port)
    assert "private-test-marker" not in text
    assert "# TYPE pg_lisp_retained_wal_bytes gauge" in text
    assert "# TYPE pg_lisp_allocated_bytes_total counter" in text
    sample = metrics(text)
    assert sample["pg_lisp_up"] == 1 and sample["pg_lisp_statements_enabled"] == 1
    assert sample['pg_lisp_sessions{state="idle"}'] == 2
    assert sample['pg_lisp_sessions{state="active"}'] == 0
    for key, expected in before.items():
        assert sample["pg_lisp_" + key] == expected, key
    assert sample["pg_lisp_statement_totals_collected"] == 1
    test_dashboard(sample)
    test_push(port, sample)
    test_pressure_only(port, sample)
    assert check_totals(observer) == before, "the exporter counted its own SQL"
    observer.execute("SELECT pg_stat_statements_reset()")
    reset = metrics(get(http_port))
    assert reset["pg_lisp_retained_calls"] == reset["pg_lisp_statement_entries"] == 0
    # One statement makes the busiest shard strictly fuller than the store.
    db.execute("SELECT 17")
    shards = observer.execute(
        "SELECT entries, capacity FROM pg_catalog.pg_lisp_stat_statement_pressure"
    ).fetchall()
    skew = metrics(get(http_port))
    assert skew["pg_lisp_statement_entries"] == sum(n for n, _ in shards) == 1
    peak = max(n / capacity for n, capacity in shards)
    assert skew["pg_lisp_statement_max_shard_fill_ratio"] == peak > 1 / skew["pg_lisp_statement_capacity"]
    print(f"observability: {len(sample)} Prometheus samples and StatsD gauges, reset and skew passed")


@contextmanager
def pending_replay(source, primary, db):
    """Expose the receive/replay gap before the native transaction terminal arrives."""
    backup = runpy.run_path(str(HERE / "partition-recovery.py"))["backup"]
    with backup(source, "observe_base") as standby:
        replica = ControlClient(standby.control_socket)
        for peer in (primary, replica):
            peer.control(f'(load "{HERE}/physical-replay-native.lisp")')
        replica.control("(physical-recovery-enable-streaming)")
        with connect(standby.port) as reader:
            cursor, = reader.execute("SELECT pg_last_wal_replay_lsn()::text").fetchone()
            db.execute("INSERT INTO observe VALUES(7, 'to be applied')")
            path = source.root / "observe.bin"
            primary.control(f'(physical-test-export-wal (parse-replication-lsn "{cursor}") "{path}")')
            replica.control(f'(physical-test-receive-file "{path}" :omit-last t)')
            replica.control("(physical-recovery-replay)")
            assert not reader.execute("SELECT payload FROM observe WHERE i=7").fetchall()

            def finish():
                replica.control(f'(physical-test-receive-file "{path}" :only-last t)')
                replica.control("(physical-recovery-replay)")
                row = reader.execute("SELECT payload FROM observe WHERE i=7").fetchone()
                assert row == ("to be applied",)

            yield standby.port, replica, finish


def test_replay(source, primary, db):
    with pending_replay(source, primary, db) as (port, _, finish), http_exporter(port) as http_port:
        pending = metrics(get(http_port))
        assert pending["pg_lisp_up"] == pending["pg_lisp_in_recovery"] == 1
        assert "pg_lisp_wal_flush_gap_bytes" not in pending
        assert "pg_lisp_wal_insert_position_bytes" not in pending
        assert pending["pg_lisp_wal_replay_gap_bytes"] > 0
        finish()
        replayed = metrics(get(http_port))
        assert replayed["pg_lisp_wal_replay_gap_bytes"] == 0
        position = "pg_lisp_wal_replay_position_bytes"
        assert replayed[position] > pending[position]
        print("observability: standby received pending WAL and caught up")


def feed_dashboard(seconds, server, db, observer):
    """Vary work, contention and failure rates on the disposable database."""
    end = time.monotonic() + seconds
    i = 0
    while time.monotonic() < end:
        for j in range(1 + (i % 6) ** 2):
            db.execute("SELECT count(*) FROM generate_series(1,800) AS g(i) WHERE i > %s", (j,)).fetchone()
        # Vary projection width. Changing a literal alone reuses the same fingerprint.
        db.execute("SELECT " + ", ".join(["1"] * (1 + i % 24))).fetchone()
        if i % 7 == 2:
            expect_error(db, "INSERT INTO observe VALUES(1, 'collision')", "23505")
        if i % 5 == 1:
            db.execute("UPDATE observe SET payload='sample' WHERE i=1")
        if i % 16 == 3:
            blocked_update(server.port, db, observer, "transactionid",
                           lambda: time.sleep(max(0, min(4, end - time.monotonic()))))
        i += 1
        time.sleep(max(0, min(0.4, end - time.monotonic())))


def prepare_fixtures():
    if not __debug__:
        raise RuntimeError("Run these assertion-based checks without Python -O.")
    # The owned pair includes a local standby. Inherited routing, startup
    # options or transport requirements can make libpq reject the fixture.
    for key in ("PGSERVICE", "PGOPTIONS", "PGTARGETSESSIONATTRS", "PGSSLMODE", "PGGSSENCMODE"):
        os.environ.pop(key, None)
    # Populate the production FASLs before the fixture starts its readiness timer.
    subprocess.run([HERE.parent / "pg-lisp.sh", "--version"], check=True, stdout=subprocess.DEVNULL)


def demonstrate(seconds):
    small_store = [("pg_stat_statements.max", "32"), ("pg_stat_statements.max_text_bytes", "8192")]
    with lisp_server(True, small_store) as (server, client), connect(server.port) as db, \
            connect(server.port) as observer, http_exporter(server.port, 9188 if seconds else 0) as port:
        setup(db)
        observer.execute("SET pg_stat_statements.track TO 'none'")
        load_recorder(client)
        trace_conditions(db, observer, client)
        trace_publication(db, observer, client)
        trace_waits(server.port, db, observer, client)
        trace_visibility(db, observer, client)
        sample = metrics(get(port))
        test_push(server.port, sample)
        print(f"\n{len(sample)} samples scraped at /metrics and received as loopback StatsD gauges.")
        for metric in ("up", "retained_calls", "retained_execution_errors",
                       "retained_execution_cancellations", "wal_insert_position_bytes"):
            print(f"pg_lisp_{metric} {sample['pg_lisp_' + metric]:g}")
        if seconds:
            print(f"\nServing http://127.0.0.1:{port}/metrics for {seconds}s. "
                  f"Temporary SQL port {server.port}.", flush=True)
            feed_dashboard(seconds, server, db, observer)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--postgres-bin", type=Path, help="run regression checks against C and Lisp")
    mode.add_argument("--demo", type=int, nargs="?", const=0, metavar="SECONDS",
                      help="show live probes, optionally keep /metrics on port 9188 for SECONDS")
    parser.add_argument("--reload", action="store_true", help="also reload pg while recording during regression checks")
    args = parser.parse_args()
    if args.demo is not None and args.reload:
        parser.error("--reload requires --postgres-bin")
    if args.demo is not None and args.demo < 0:
        parser.error("--demo requires a nonnegative duration")
    prepare_fixtures()
    if args.demo is not None:
        return demonstrate(args.demo)
    test_collector()
    with reference["c_server"](args.postgres_bin) as port:
        compare_reference(port)
    with lisp_server() as (server, client):
        assert value(client, "(fboundp 'start-flight-recorder)") == "NIL"
        with http_exporter(server.port) as http_port:
            disabled = metrics(get(http_port))
            assert disabled["pg_lisp_statements_enabled"] == 0 and disabled["pg_lisp_up"] == 1
            assert not any(key.startswith("pg_lisp_retained_") for key in disabled)
            server.stop()
            failed = metrics(get(http_port))
            assert set(failed) == {"pg_lisp_up", "pg_lisp_scrape_duration_seconds"}
            assert failed["pg_lisp_up"] == 0
    with lisp_server(tracking=True) as (server, client), connect(server.port) as db, \
            connect(server.port) as observer, http_exporter(server.port) as http_port:
        setup(db)
        observer.execute("SET pg_stat_statements.track TO 'none'")
        observer.execute("SELECT pg_stat_statements_reset()")
        load_recorder(client)
        trace_conditions(db, observer, client)
        trace_waits(server.port, db, observer, client)
        trace_detach(server.port, db, observer, client)
        trace_failed_attach(db, client)
        if args.reload:
            trace_reload(db, client)
        trace_publication(db, observer, client)
        trace_visibility(db, observer, client)
        test_metrics(server.port, http_port, db, observer)
        test_replay(server, client, db)
    print("observability: PASS")


if __name__ == "__main__":
    main()
