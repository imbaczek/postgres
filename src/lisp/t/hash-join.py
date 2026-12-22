"""Exercise the SQL hash join path with in-memory and spilled builds."""

import argparse
import contextlib
import datetime as dt
import json
import random
import runpy
import shutil
import socket
import struct
import time
from collections import Counter
from pathlib import Path


fixture = runpy.run_path(str(Path(__file__).with_name("command-complete.py")))
from parking_wire import WireError, explain_text


class CancelConnection(fixture["Connection"]):
    def receive(self):
        kind, body = super().receive()
        if kind == b"K":
            self.cancel_key = struct.unpack("!II", body)
        return kind, body


def verify_join(connection):
    for table, key in (("hash_left", "a"), ("hash_right", "b")):
        payload = ", payload text" if table == "hash_right" else ""
        connection.query(f"CREATE TABLE {table} (id integer, {key} integer{payload})")
        for start in range(0, 1200, 200):
            rows = ",".join(f"({row},{row % 200})" for row in range(start, start + 200))
            connection.query(f"INSERT INTO {table} (id, {key}) VALUES {rows}")
        connection.query(f"INSERT INTO {table} (id, {key}) VALUES (1200, NULL)")
        connection.query(f"ANALYZE {table}")

    query = (
        "SELECT count(*) FROM hash_left l JOIN hash_right r "
        "ON l.a = r.b AND l.id < r.id"
    )
    assert "Hash Inner Join" in explain_text(connection, "EXPLAIN " + query)
    assert connection.query(query) == [["3000"]]
    analyzed = explain_text(connection, "EXPLAIN ANALYZE " + query)
    assert "Rows Removed by Join Filter: 4200" in analyzed, analyzed
    keyed, _ = hash_join_metrics(connection, query.removesuffix(" AND l.id < r.id"))
    filtered, _ = hash_join_metrics(connection, query)
    candidates = keyed["Plan Rows"]
    assert filtered["Plan Rows"] == round(candidates / 3), (keyed, filtered)
    assert abs(filtered["Total Cost"] - keyed["Total Cost"] - 0.0025 * candidates) <= 0.02, (
        keyed, filtered
    )
    assert filtered["Actual Rows"] == 3000, filtered
    return query


def verify_outer_hash_candidate_cost(connection):
    for table, key in (("hash_cost_l", 1), ("hash_cost_r", 2)):
        connection.query(f"CREATE TABLE {table} (k int)")
        connection.query(f"INSERT INTO {table} SELECT {key} FROM generate_series(1, 1200)")
        connection.query(f"ANALYZE {table}")
    try:
        nodes = {}
        for join, rows in (("INNER", 0), ("LEFT", 1200), ("RIGHT", 1200), ("FULL", 2400)):
            query = f"SELECT count(*) FROM hash_cost_l l {join} JOIN hash_cost_r r ON l.k = r.k"
            node, _ = hash_join_metrics(connection, query)
            assert node["Actual Rows"] == rows, node
            nodes[join] = node
        assert nodes["INNER"]["Plan Rows"] == 1, nodes
        assert all(nodes[join]["Plan Rows"] >= 1200 for join in ("LEFT", "RIGHT", "FULL")), nodes
        assert len({node["Total Cost"] for node in nodes.values()}) == 1, nodes
    finally:
        connection.query("DROP TABLE hash_cost_l, hash_cost_r")


def verify_stored_hash_filter(server, connection):
    source = "FROM hash_left l JOIN hash_right r ON l.a = r.b"
    query = "SELECT count(*) " + source + " AND hash_filter_less(l.id, r.id)"
    connection.query(
        "CREATE FUNCTION hash_filter_less(int, int) RETURNS boolean "
        "LANGUAGE sql STABLE STRICT COST 1 AS $$SELECT $1 < $2$$"
    )
    try:
        keyed, _ = hash_join_metrics(connection, "SELECT count(*) " + source)
        low, _ = hash_join_metrics(connection, query)
        assert low["Plan Rows"] == round(keyed["Plan Rows"] / 3), (keyed, low)
        assert low["Actual Rows"] == 3000, low
        assert connection.query(query) == [["3000"]]
        connection.query("ALTER FUNCTION hash_filter_less(int, int) COST 3")
        high, _ = hash_join_metrics(connection, query)
        assert abs(high["Total Cost"] - low["Total Cost"] - 0.005 * keyed["Plan Rows"]) <= 0.02, (
            low, high
        )
        connection.query("ALTER FUNCTION hash_filter_less(int, int) VOLATILE")
        plan = explain_text(connection, "EXPLAIN " + query)
        assert "Nested Loop" in plan and "Hash Inner Join" not in plan, plan
        assert connection.query(query) == [["3000"]]
        connection.query("ALTER FUNCTION hash_filter_less(int, int) STABLE")
        portal_query = (
            "SELECT r.id " + source + " AND hash_filter_less(l.id, r.id) WHERE l.id = 0"
        )
        plan = explain_text(connection, "EXPLAIN " + portal_query)
        assert "Hash Inner Join" in plan, plan
        bind_join_portal(connection, portal_query.encode())
        rows = []
        assert pull_join_portal(connection, rows) == b"s"
        with contextlib.closing(fixture["Connection"](server.port)) as writer:
            writer.query(
                "CREATE OR REPLACE FUNCTION hash_filter_less(int, int) RETURNS boolean "
                "LANGUAGE sql VOLATILE STRICT AS $$SELECT $1 > $2$$"
            )
        while pull_join_portal(connection, rows) == b"s":
            pass
        connection.send(b"C", b"Shash_stmt\0")
        connection.send(b"S", b"")
        assert connection.receive()[0] == b"3"
        assert connection.receive()[0] == b"Z"
        assert sorted(rows) == [200, 400, 600, 800, 1000], rows
        assert connection.query(portal_query) == []
    finally:
        connection.query("DROP FUNCTION hash_filter_less(int, int)")


def bind_join_portal(
    connection, query=b"SELECT r.id FROM hash_left l JOIN hash_right r ON l.a = r.b WHERE l.id = 7"
):
    connection.send(b"P", b"hash_stmt\0" + query + bytes(3))
    connection.send(b"B", b"hash_portal\0hash_stmt\0" + bytes(6))


def pull_join_portal(connection, rows):
    connection.send(b"E", b"hash_portal\0" + struct.pack("!I", 1))
    connection.send(b"H", b"")
    while True:
        kind, body = connection.receive()
        assert kind != b"E", body
        if kind == b"D":
            rows.append(int(body[6:]))
        if kind in (b"s", b"C"):
            return kind


def verify_suspended_join(server, connection):
    bind_join_portal(connection)
    rows = []
    assert pull_join_portal(connection, rows) == b"s"
    assert spill_files(server), "the suspended join never spilled"
    expected = list(range(7, 1200, 200))
    updated, deleted = [row for row in expected if row not in rows][:2]
    with contextlib.closing(fixture["Connection"](server.port)) as writer:
        writer.query("SET statement_timeout = '250ms'")
        try:
            writer.query("TRUNCATE hash_right")
        except WireError as error:
            assert error.sqlstate == "57014", error
        else:
            raise AssertionError("TRUNCATE replaced storage during portal suspension")
        writer.query("RESET statement_timeout")
        writer.query(f"UPDATE hash_right SET b = -1 WHERE id = {updated}")
        writer.query(f"DELETE FROM hash_right WHERE id = {deleted}")
        while pull_join_portal(connection, rows) == b"s":
            pass
        connection.send(b"C", b"Shash_stmt\0")
        connection.send(b"S", b"")
        assert connection.receive()[0] == b"3"
        assert connection.receive()[0] == b"Z"
        assert sorted(rows) == expected
        assert writer.query("SELECT id FROM hash_right WHERE b = 7 ORDER BY id") == [
            [str(row)] for row in expected if row not in (updated, deleted)
        ]
        writer.query(f"UPDATE hash_right SET b = 7 WHERE id = {updated}")
        writer.query(f"INSERT INTO hash_right (id, b) VALUES ({deleted}, 7)")
        writer.query("BEGIN")
        writer.query("TRUNCATE hash_right")
        assert writer.query("SELECT count(*) FROM hash_right") == [["0"]]
        writer.query("ROLLBACK")


def spill_files(server):
    return set((server.data / "pgsql_tmp").rglob("pg-query-*.tmp"))


def verify_early_close(server, connection):
    before = spill_files(server)
    bind_join_portal(connection)
    assert pull_join_portal(connection, []) == b"s"
    assert spill_files(server) - before, "the suspended join never spilled"
    connection.send(b"C", b"Phash_portal\0")
    connection.send(b"S", b"")
    assert connection.receive()[0] == b"3"
    assert connection.receive()[0] == b"Z"
    assert spill_files(server) == before
    with contextlib.closing(fixture["Connection"](server.port)) as observer:
        observer.query("BEGIN")
        observer.query("CREATE INDEX hash_released ON hash_right(b)")
        observer.query("ROLLBACK")


def verify_crash_cleanup(server, query):
    committed = (
        "SELECT id, a FROM hash_left ORDER BY id",
        "SELECT id, b, payload FROM hash_right ORDER BY id",
    )
    with contextlib.closing(fixture["Connection"](server.port)) as connection:
        expected = [connection.query(statement) for statement in committed]
        connection.query("SET work_mem = '64kB'")
        bind_join_portal(connection)
        assert pull_join_portal(connection, []) == b"s"
        files = spill_files(server)
        assert files, "the suspended join never spilled"
        server.stop(immediate=True)
    assert all(path.exists() for path in files), "the crash did not leave spill files"
    server.start()
    assert not spill_files(server)
    with contextlib.closing(fixture["Connection"](server.port)) as connection:
        assert [connection.query(statement) for statement in committed] == expected
        assert connection.query(query) == [["3000"]]


def verify_disconnect_cleanup(server):
    before = spill_files(server)
    with contextlib.closing(fixture["Connection"](server.port)) as connection:
        connection.query("SET work_mem = '64kB'")
        bind_join_portal(connection)
        assert pull_join_portal(connection, []) == b"s"
        assert spill_files(server) - before
    deadline = time.monotonic() + 5
    while spill_files(server) != before:
        if time.monotonic() >= deadline:
            raise AssertionError("disconnected join still owns temporary files")
        time.sleep(0.003)


def verify_spill_quota_cleanup(server, connection, query, expected):
    before = spill_files(server)
    server.control("(setf pg::*query-temp-file-limit-bytes* 8192)")
    try:
        try:
            connection.query(query)
        except WireError as error:
            assert error.sqlstate == "53400", error
        else:
            raise AssertionError("join failed to enforce the temporary-file quota")
        assert spill_files(server) == before
    finally:
        server.control("(setf pg::*query-temp-file-limit-bytes* nil)")
    assert Counter(map(tuple, connection.query(query))) == expected


def cancel_request(connection):
    with socket.create_connection(connection.socket.getpeername(), timeout=5) as cancel:
        cancel.sendall(struct.pack("!IIII", 16, 80877102, *connection.cancel_key))
        assert cancel.recv(1) == b""
    assert failed_query(connection).sqlstate == "57014"


def failed_query(connection):
    failure = None
    while True:
        kind, body = connection.receive()
        if kind == b"E":
            failure = WireError(connection.error_fields(body))
        elif kind == b"Z":
            break
    assert failure is not None
    return failure


def verify_cancel_cleanup(server, query, expected):
    before = spill_files(server)
    with contextlib.closing(CancelConnection(server.port)) as connection:
        connection.query("SET work_mem = '64kB'")
        connection.query("BEGIN")
        connection.query("UPDATE hash_left SET a = 1")
        connection.query("UPDATE hash_right SET b = 1")
        assert "Hash Inner Join" in explain_text(connection, "EXPLAIN " + query)
        connection.send(b"Q", query.encode() + b"\0")
        deadline = time.monotonic() + 5
        while not spill_files(server) - before:
            if time.monotonic() >= deadline:
                raise AssertionError("the cancel test never observed active spill files")
            time.sleep(0.003)
        cancel_request(connection)
        assert spill_files(server) == before
        connection.query("ROLLBACK")
        assert connection.query(query) == [expected]


def peak_temp_bytes(connection, query):
    plan = connection.query("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " + query)
    return json.loads(plan[0][0])[0]["Native Peak Temp Bytes"]


def explain_plan_nodes(connection, query):
    result = connection.query("EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, FORMAT JSON) " + query)
    summary = json.loads(result[0][0])[0]
    pending = [summary["Plan"]]
    nodes = []
    while pending:
        node = pending.pop()
        nodes.append(node)
        pending.extend(node.get("Plans", ()))
    return nodes, summary["Native Peak Temp Bytes"]


def hash_join_metrics(connection, query):
    nodes, temp = explain_plan_nodes(connection, query)
    for node in nodes:
        if node["Node Type"] == "Hash Join":
            return node, temp
    raise AssertionError(nodes[0])


def verify_hash_join_metrics(connection, query):
    memory, temp = hash_join_metrics(connection, query)
    assert temp == memory["Native Hash Spill Batches"] == 0, memory
    assert memory["Native Hash Build Blocks"] == 1, memory
    assert memory["Native Hash Candidates"] >= 3000, memory
    connection.query("SET LOCAL work_mem = '64kB'")
    spilled, temp = hash_join_metrics(connection, query)
    assert temp > 0, spilled
    assert 1 <= spilled["Native Hash Spill Batches"] <= 8, spilled
    assert spilled["Native Hash Build Blocks"] >= spilled["Native Hash Spill Batches"], spilled
    assert 0 < spilled["Native Hash Peak Build Bytes"] <= 64 * 1024, spilled
    assert spilled["Native Hash Peak Build Bytes"] < memory["Native Hash Peak Build Bytes"], spilled
    assert spilled["Native Hash Candidates"] == memory["Native Hash Candidates"], spilled


def verify_hash_spill_cost(connection):
    source = "FROM hash_left l JOIN hash_right r ON l.a = r.b"
    projection = "SELECT l.id, r.id " + source
    aggregate = "SELECT count(*) " + source + " LIMIT 1"
    costs = []
    for work_mem in ("4MB", "64kB"):
        connection.query(f"SET work_mem = '{work_mem}'")
        node, temp = hash_join_metrics(connection, aggregate)
        assert (temp > 0) == (work_mem == "64kB"), node
        assert connection.query(aggregate) == [["7200"]]
        # The second key selects one of six matches. The NULL pair still fails the first key.
        composite = "SELECT count(*) " + source + " AND r.id = l.id"
        paired, usage = hash_join_metrics(connection, composite)
        assert (usage > 0) == (work_mem == "64kB"), paired
        assert paired["Actual Rows"] == 1200, paired
        assert connection.query(composite) == [["1200"]]
        costs.append((node["Startup Cost"], node["Total Cost"]))
        limited = projection + " LIMIT 1"
        plan = explain_text(connection, "EXPLAIN " + limited)
        assert ("Nested Loop" if work_mem == "64kB" else "Hash Inner Join") in plan, plan
        [[left, right]] = connection.query(limited)
        assert int(left) % 200 == int(right) % 200
        ordered = projection + " ORDER BY l.id, r.id LIMIT 1"
        plan = explain_text(connection, "EXPLAIN " + ordered)
        assert "Hash Inner Join" in plan, plan
        assert connection.query(ordered) == [["0", "0"]]
    assert all(spill > fits for fits, spill in zip(*costs)), costs
    connection.query("RESET work_mem")


def verify_hash_rescans(server, connection):
    query = (
        "SELECT limits.cut, looked.n FROM "
        "(SELECT 0 AS cut UNION ALL SELECT 100 UNION ALL SELECT 201) limits "
        "CROSS JOIN LATERAL (SELECT count(*) AS n FROM hash_left l JOIN hash_right r ON l.a = r.b "
        "WHERE l.id < limits.cut) looked ORDER BY limits.cut"
    )
    before = spill_files(server)
    for work_mem in ("4MB", "64kB"):
        connection.query(f"SET work_mem = '{work_mem}'")
        assert connection.query(query) == [["0", "0"], ["100", "600"], ["201", "1206"]]
        node, temp = hash_join_metrics(connection, query)
        assert node["Actual Loops"] == 3, node
        assert (temp > 0) == (work_mem == "64kB"), node
        assert spill_files(server) == before
    connection.query("RESET work_mem")


def verify_hash_collisions_and_limit(server, connection, query):
    before = spill_files(server)
    # Both decoded rows and visible heap keys must enter the same bucket.
    server.control(
        "(let ((original (symbol-function 'pg::combine-join-hash))) "
        "  (setf (symbol-value 'pg::*hash-join-test-original-function*) original "
        "        (symbol-function 'pg::combine-join-hash) "
        "        (lambda (hash value) (declare (ignore hash value)) 0)))"
    )
    try:
        for work_mem in ("4MB", "64kB"):
            connection.query(f"SET work_mem = '{work_mem}'")
            assert connection.query(query) == [["3000"]]
            node, temp = hash_join_metrics(connection, query)
            assert node["Native Hash Candidates"] == 1200 * 1200, node
            assert node["Native Hash Spill Batches"] == (0 if work_mem == "4MB" else 1), node
            assert (temp > 0) == (work_mem == "64kB"), temp
        limited = query.replace("count(*)", "l.id, r.id") + " LIMIT 1"
        [[left, right]] = connection.query(limited)
        left, right = int(left), int(right)
        assert left < right and left % 200 == right % 200, (left, right)
        node, temp = hash_join_metrics(connection, limited)
        assert temp > 0 and node["Actual Rows"] == 1, node
        assert spill_files(server) == before
    finally:
        server.control(
            "(progn (setf (symbol-function 'pg::combine-join-hash) pg::*hash-join-test-original-function*) "
            "       (makunbound 'pg::*hash-join-test-original-function*))"
        )
        connection.query("RESET work_mem")


def verify_spill_probe_filter(connection):
    connection.query("CREATE TABLE hash_probe_misses (k int)")
    for start in range(0, 10000, 500):
        rows = ",".join(f"({row})" for row in range(start, start + 500))
        connection.query("INSERT INTO hash_probe_misses VALUES " + rows)
    connection.query("ANALYZE hash_probe_misses")
    connection.query("SET work_mem = '64kB'")
    summary = {}
    for kind, rows in (("INNER", "1200"), ("LEFT", "11000")):
        query = (
            f"SELECT count(*), count(r.id) FROM hash_probe_misses p {kind} JOIN hash_right r "
            "ON p.k = r.b"
        )
        assert connection.query(query) == [[rows, "1200"]]
        node, summary[kind] = hash_join_metrics(connection, query)
        assert node["Build Side"] == "Right", node
        assert node["Native Hash Spill Batches"] > 0, node
    # The compact probe records occupy nine bytes each. Measure how many
    # misses the filter avoids writing independently of the build record size.
    assert 0 < summary["INNER"] <= summary["LEFT"] - 9000 * 9, summary
    connection.query("RESET work_mem")
    connection.query("DROP TABLE hash_probe_misses")


@contextlib.contextmanager
def pause_hash_join_phase(server, function, calls, condition):
    """Stop a disposable backend at a specific executor boundary."""
    marker = server.root / "hash-join-cancel-ready"
    resume = server.root / "hash-join-resume"
    symbol = f"pg::{function}"
    original = "pg::*hash-join-test-original-function*"
    iterators = "pg::*hash-join-test-iterators*"
    server.control(
        f"(let ((original (symbol-function '{symbol})) (remaining {calls})) "
        f"  (setf (symbol-value '{original}) original "
        f"        (symbol-function '{symbol}) "
        "        (lambda (&rest args) "
        f"          (when (and {condition} (zerop (decf remaining))) "
        f"            (setf (symbol-value '{iterators}) pg::*sql-open-iterators*) "
        f"            (with-open-file (marker {json.dumps(str(marker))} :direction :output) "
        '              (write-line "ready" marker)) '
        f"            (loop until (probe-file {json.dumps(str(resume))}) "
        "                  do (pg::check-for-interrupts) (sleep 0.005))) "
        "          (apply original args))))"
    )
    try:
        yield marker, resume
    finally:
        resume.touch()
        server.control(
            f"(progn (setf (symbol-function '{symbol}) (symbol-value '{original})) "
            f"       (makunbound '{original}) (makunbound '{iterators}))"
        )
        marker.unlink(missing_ok=True)
        resume.unlink(missing_ok=True)


def wait_for_pause(marker, phase):
    deadline = time.monotonic() + 5
    while not marker.exists():
        assert time.monotonic() < deadline, phase
        time.sleep(0.005)


def verify_spill_decode_failure(server, connection, query):
    before = spill_files(server)
    with pause_hash_join_phase(server, "load-hash-join-build-block", 1, "t") as (marker, resume):
        connection.send(b"Q", query.encode() + b"\0")
        wait_for_pause(marker, "before replay decode")
        files = spill_files(server) - before
        assert files
        for path in files:
            with path.open("r+b") as spill:
                spill.write(b"#<")
        resume.touch()
        error = failed_query(connection)
        assert error.sqlstate == "XX000", error
        assert spill_files(server) == before
        assert "LIVE=0" in server.control(
            "(format t \"~&LIVE=~d~%\" (pg::sql-iterator-registry-count pg::*hash-join-test-iterators*))"
        )
    assert connection.query(query) == [["3000"]]


def verify_phase_cancellation(server, query, expected):
    unjoined = "(and (null (fifth args)) (simple-vector-p (third args)))"
    cases = (
        ("build", "retain-hash-join-row", 16, "t", "4MB"),
        ("spill", "append-hash-join-partition", 16, "t", "64kB"),
        ("repartition", "repartition-hash-join-side", 2, "t", "64kB"),
        ("load", "load-hash-join-build-block", 1, "t", "64kB"),
        # A matched candidate reaches the residual ON test. Null extensions skip it.
        ("probe", "emit-hash-join-row", 1, "(functionp (fifth args))", "64kB"),
        ("unmatched build", "emit-hash-join-row", 1,
         f"(and {unjoined} (zerop (length (third args))))", "64kB"),
        ("unmatched probe", "emit-hash-join-row", 1,
         f"(and {unjoined} (plusp (length (third args))))", "64kB"),
    )
    before = spill_files(server)
    for phase, function, calls, condition, work_mem in cases:
        with contextlib.closing(CancelConnection(server.port)) as connection:
            connection.query(f"SET work_mem = '{work_mem}'")
            with pause_hash_join_phase(server, function, calls, condition) as (marker, _):
                connection.send(b"Q", query.encode() + b"\0")
                wait_for_pause(marker, phase)
                cancel_request(connection)
                assert spill_files(server) == before, phase
                output = server.control(
                    "(format t \"~&LIVE=~d~%\" "
                    "  (pg::sql-iterator-registry-count pg::*hash-join-test-iterators*))"
                )
                assert "LIVE=0" in output, (phase, output)
            assert connection.query(query) == [expected], phase


def verify_adaptive_full_join(server, connection):
    for name, lower in (("split_left", 0), ("split_right", 2000)):
        connection.query(f"CREATE TABLE {name} (k int, id int)")
        for start in range(lower, lower + 4000, 500):
            values = ",".join(
                f"({key},{key if lower == 0 else key + (1 if key % 2 == 0 else -1)})"
                for key in range(start, start + 500)
            )
            connection.query(f"INSERT INTO {name} VALUES " + values)
        connection.query(f"INSERT INTO {name} VALUES (NULL, 7000)")
        connection.query(f"ANALYZE {name}")
    projection = "SELECT count(*), count(l.id), count(r.id), count(l.k), count(r.k) FROM "
    queries = [
        projection + inputs + " ON l.k = r.k AND l.id < r.id"
        for inputs in ("split_left l FULL JOIN split_right r", "split_right r FULL JOIN split_left l")
    ]
    expected = ["7002", "4001", "4001", "4000", "4000"]
    for query in queries:
        for work_mem in ("4MB", "64kB"):
            connection.query(f"SET work_mem = '{work_mem}'")
            assert connection.query(query) == [expected]
            # COUNT(*) alone can skip row construction. Rejected candidates
            # still leave unmatched rows on both sides, including after spill.
            count_query = query.replace(projection, "SELECT count(*) FROM ")
            assert connection.query(count_query) == [[expected[0]]]
            node, temp = hash_join_metrics(connection, query)
            assert node["Native Hash Candidates"] >= 2000, node
            if work_mem == "64kB":
                assert 8 < node["Native Hash Spill Batches"] == node["Native Hash Build Blocks"], node
                assert temp > 0, node
            else:
                assert temp == 0, node
    # Keep equality and residual results while concentrating the initial
    # hash bits, so the cancellation fixture still reaches repartition.
    for name in ("split_left", "split_right"):
        connection.query(f"UPDATE {name} SET k = k * 64")
    connection.query("SET work_mem = '64kB'")
    repartitioned, _ = hash_join_metrics(connection, queries[0])
    server.control("(setf pg::*query-temp-file-limit-bytes* 4194304)")
    try:
        assert connection.query(queries[0]) == [expected]
        node, temp = hash_join_metrics(connection, queries[0])
        assert 0 < node["Native Hash Spill Batches"] < repartitioned["Native Hash Spill Batches"], node
        assert node["Native Spill Written Bytes"] < repartitioned["Native Spill Written Bytes"], node
        assert 0 < temp < 4194304, node
    finally:
        server.control("(setf pg::*query-temp-file-limit-bytes* nil)")
    verify_phase_cancellation(server, queries[0], expected)
    connection.query("RESET work_mem")
    connection.query("DROP TABLE split_left, split_right")


def verify_left_join(connection, memory, spilling):
    connection.query(f"SET work_mem = '{memory}'")
    source = "FROM hash_left l LEFT JOIN hash_right r ON l.a = r.b AND l.id < r.id"
    query = "SELECT count(*), count(r.id) " + source
    assert "Hash Left Join" in explain_text(connection, "EXPLAIN " + query)
    assert connection.query(query) == [["3201", "3000"]]
    assert connection.query("SELECT count(*) " + source + " WHERE r.id IS NULL") == [["201"]]
    assert (peak_temp_bytes(connection, query) > 0) == spilling


def verify_right_and_full_joins(connection):
    connection.query("INSERT INTO hash_left VALUES (1201, 998)")
    connection.query("INSERT INTO hash_right (id, b) VALUES (1201, 999)")
    for memory in ("4MB", "64kB"):
        connection.query(f"SET work_mem = '{memory}'")
        for kind, predicate, expected in (
            ("Right", "l.a = r.b AND l.id < r.id", ["3202", "3000", "3202"]),
            ("Full", "l.a = r.b", ["7204", "7202", "7202"]),
        ):
            query = (f"SELECT count(*), count(l.id), count(r.id) FROM hash_left l "
                     f"{kind} JOIN hash_right r ON {predicate}")
            assert f"Hash {kind} Join" in explain_text(connection, "EXPLAIN " + query)
            assert connection.query(query) == [expected]
            assert (peak_temp_bytes(connection, query) > 0) == (memory == "64kB")


def verify_smaller_build_side(server):
    with contextlib.closing(fixture["Connection"](server.port)) as connection:
        connection.query("DELETE FROM hash_left WHERE id >= 200 AND id < 1200")
        connection.query("ANALYZE hash_left")
        connection.query("ANALYZE hash_right")
        connection.query("SET work_mem = '64kB'")
        for join, expected in (
            ("INNER", ["1000", "1000", "1000"]),
            ("LEFT", ["1002", "1002", "1000"]),
            ("RIGHT", ["1202", "1000", "1202"]),
            ("FULL", ["1204", "1002", "1202"]),
        ):
            query = (
                f"SELECT count(*), count(l.id), count(r.id) FROM hash_left l {join} "
                "JOIN hash_right r ON l.a = r.b AND l.id < r.id"
            )
            plan = connection.query("EXPLAIN (FORMAT JSON) " + query)[0][0]
            assert '"Build Side":"Left"' in plan, plan
            assert connection.query(query) == [expected]
            assert peak_temp_bytes(connection, query) == 0
        for start in (200, 400):
            rows = ",".join(f"({row},{row % 200})" for row in range(start, start + 200))
            connection.query("INSERT INTO hash_left VALUES " + rows)
        connection.query("ANALYZE hash_left")
        plan = connection.query("EXPLAIN (FORMAT JSON) " + query)[0][0]
        assert '"Build Side":"Left"' in plan, plan
        assert connection.query(query) == [["2604", "2402", "2602"]]
        assert peak_temp_bytes(connection, query) == 0
        # A FULL join must retain null keys even when they cross the memory limit.
        connection.query("INSERT INTO hash_left SELECT generate_series(600, 1149), NULL")
        connection.query("ANALYZE hash_left")
        plan = connection.query("EXPLAIN (FORMAT JSON) " + query)[0][0]
        assert '"Build Side":"Left"' in plan, plan
        assert connection.query(query) == [["3154", "2952", "2602"]]
        assert peak_temp_bytes(connection, query) > 0


def verify_width_aware_build_side(server):
    def retained_width():
        output = server.control(
            "(let ((pg::*backend* (pg::make-backend :database \"postgres\"))) "
            "  (format t \"~&WIDTH=~d~%\" "
            "    (pg::pg-table-statistics-average-tuple-bytes "
            "      (pg::pg-class-statistics (pg::lookup-table \"width_wide\")))))"
        )
        return int(output.split("WIDTH=", 1)[1].split()[0])

    with contextlib.closing(fixture["Connection"](server.port)) as connection:
        connection.query("CREATE TABLE width_wide (id int, payload text)")
        connection.query("CREATE TABLE width_narrow (id int)")
        payload = "x" * 1500
        for start in range(0, 100, 20):
            values = ",".join(f"({row},'{payload}')" for row in range(start, start + 20))
            connection.query("INSERT INTO width_wide VALUES " + values)
        # Put the dead pages before the live tail so total heap size would
        # rank the narrow build as larger if the planner ignored ANALYZE.
        for start in range(400, 8400, 200):
            values = ",".join(f"({row})" for row in range(start, start + 200))
            connection.query("INSERT INTO width_narrow VALUES " + values)
        connection.query("INSERT INTO width_narrow VALUES " + ",".join(f"({row})" for row in range(400)))
        connection.query("DELETE FROM width_narrow WHERE id >= 400")
        connection.query("ANALYZE width_wide")
        connection.query("ANALYZE width_narrow")

    width_before_restart = retained_width()
    assert width_before_restart >= 1500
    server.stop(immediate=True)
    server.start()
    assert retained_width() == width_before_restart
    with contextlib.closing(fixture["Connection"](server.port)) as connection:
        connection.query("SET work_mem = '128kB'")
        # Either build would spill. Keep the small nested loop even though
        # hashing the unique key could reject nearly all candidate pairs.
        guarded = ("SELECT l.payload, r.payload FROM width_wide l JOIN width_wide r "
                   "ON l.id = r.id AND length(l.payload) <= length(r.payload)")
        assert "Nested Loop" in explain_text(connection, "EXPLAIN " + guarded)
        connection.query("SET work_mem = '4MB'")
        assert "Hash Inner Join" in explain_text(connection, "EXPLAIN " + guarded)
        connection.query("SET work_mem = '128kB'")
        query = ("SELECT w.id, length(w.payload) FROM width_wide w "
                 "JOIN width_narrow n ON w.id = n.id")
        for width in (1500, 6400):
            if width > 1500:
                payload = "".join(random.Random(19).choices("0123456789abcdefghijklmnopqrstuvwxyz", k=width))
                connection.query("ALTER TABLE width_wide ALTER COLUMN payload SET STORAGE EXTERNAL")
                connection.query(f"UPDATE width_wide SET payload = '{payload}'")
                connection.query("ANALYZE width_wide")
                assert retained_width() < 100
            plan = connection.query("EXPLAIN (FORMAT JSON) " + query)[0][0]
            assert '"Build Side":"Right"' in plan, plan
            assert sorted((int(row), int(length)) for row, length in connection.query(query)) == [
                (row, width) for row in range(100)
            ]
            peak = peak_temp_bytes(connection, query)
            assert peak == 0, (width, peak, plan)


def populate_reference_keys(connection, name, key_type, literals, padded=False):
    extra = ", payload text" if padded else ""
    connection.query(f"CREATE TABLE {name} (id int, k {key_type}{extra})")
    rows = []
    for idx in range(320):
        payload = f",'{idx:0160d}'" if padded else ""
        rows.append(f"({idx},{literals[idx % len(literals)]}{payload})")
        # Consecutive duplicates can share a bucket head's row. Keep the
        # integer LATERAL fixture's unique ids and original row count.
        if key_type != "integer" and idx < len(literals):
            rows.append(rows[-1])
    connection.query(f"INSERT INTO {name} VALUES " + ",".join(rows))
    connection.query(f"ANALYZE {name}")


def verify_reference_lateral(connection, reference):
    query = (
        "SELECT l.id, r.id FROM diff_left l LEFT JOIN LATERAL "
        "(SELECT d.id FROM diff_right d WHERE d.k = l.k AND d.id > l.id ORDER BY d.id LIMIT 1) r "
        "ON true ORDER BY l.id"
    )
    for work_mem in ("4MB", "64kB"):
        for peer in (connection, reference):
            peer.query(f"SET work_mem = '{work_mem}'")
        plan = explain_text(connection, "EXPLAIN " + query)
        assert "Nested Loop" in plan and "Hash Join" not in plan, plan
        assert connection.query(query) == reference.query(query), work_mem
    for peer in (connection, reference):
        peer.query("CREATE INDEX diff_right_probe ON diff_right(k)")
    # On this small table a single lookup favors a sequential scan. Repeated
    # probes can reuse the same heap and index pages across outer rows.
    single = explain_text(connection, "EXPLAIN SELECT id FROM diff_right WHERE k = 1")
    assert "Seq Scan on diff_right" in single, single
    plan = explain_text(connection, "EXPLAIN " + query)
    assert "Index Scan using diff_right_probe" in plan, plan
    assert connection.query(query) == reference.query(query)
    for restricted in (query.replace("ON true", "ON true WHERE l.id = 1"), query + " LIMIT 1"):
        plan = explain_text(connection, "EXPLAIN " + restricted)
        assert "Seq Scan on diff_right" in plan, plan
        assert connection.query(restricted) == reference.query(restricted)
    for peer in (connection, reference):
        for start in range(320, 4320, 400):
            rows = ",".join(f"({i},{i})" for i in range(start, start + 400))
            peer.query("INSERT INTO diff_right VALUES " + rows)
        peer.query("ANALYZE diff_right")
    for predicate in ("d.k = l.k", "l.k = d.k"):
        indexed = query.replace("d.k = l.k", predicate)
        plan = explain_text(connection, "EXPLAIN " + indexed)
        assert "Index Scan using diff_right_probe" in plan, plan
        assert connection.query(indexed) == reference.query(indexed), predicate
    verify_reordered_probes(connection, reference)
    for peer in (connection, reference):
        peer.query("DROP INDEX diff_right_probe")
        peer.query("DELETE FROM diff_right WHERE id >= 320")


def verify_reordered_probes(connection, reference):
    """Keep the indexed inner on both sides of the original column numbering."""
    for peer in (connection, reference):
        peer.query("CREATE INDEX diff_right_id ON diff_right(id)")
    # Repeated keys interleaved with misses and NULLs, a duplicate posting
    # list, then successive distinct hits. Sort retains rows across probes.
    for predicate, index in (("r.id = l.k", "diff_right_id"), ("r.k = l.id", "diff_right_probe"),
                             ("r.id = l.id", "diff_right_id")):
        for source in ("diff_right r JOIN diff_left l", "diff_left l JOIN diff_right r"):
            query = f"SELECT l.id,r.k,r.id FROM {source} ON {predicate} ORDER BY l.id,r.id"
            plan = explain_text(connection, "EXPLAIN " + query)
            assert "Nested Loop Inner Join" in plan and f"Index Scan using {index}" in plan, plan
            assert connection.query(query) == reference.query(query), query
    # Start with the last input. The first index depends on that high
    # slot and the second must wait for the middle relation's key.
    chain = ("SELECT r.id,l.id,s.k FROM diff_right r JOIN diff_right s ON r.id=s.id "
             "JOIN diff_left l ON s.id=l.id ORDER BY l.id")
    plan = explain_text(connection, "EXPLAIN " + chain)
    assert plan.count("Index Scan using diff_right_id") == 2, plan
    assert connection.query(chain) == reference.query(chain)
    # Park without a sort between the join and the portal, both inside a
    # duplicate posting list and between hits separated by misses and NULLs.
    for predicate in ("r.k = l.id", "r.id = l.k"):
        query = f"SELECT r.id FROM diff_right r JOIN diff_left l ON {predicate}"
        plan = explain_text(connection, "EXPLAIN " + query)
        assert "Nested Loop Inner Join" in plan and "Index Scan using diff_right" in plan, plan
        bind_join_portal(connection, query.encode())
        rows = []
        assert pull_join_portal(connection, rows) == b"s"
        while pull_join_portal(connection, rows) == b"s":
            pass
        connection.send(b"C", b"Shash_stmt\0")
        connection.send(b"S", b"")
        assert connection.receive()[0] == b"3"
        assert connection.receive()[0] == b"Z"
        assert sorted(rows) == sorted(int(row[0]) for row in reference.query(query))
    for peer in (connection, reference):
        peer.query("DROP INDEX diff_right_id")


def verify_composite_estimates(connection, reference):
    """Keep the full distribution within the ANALYZE sample on both servers."""
    for peer in (connection, reference):
        for side in ("left", "right"):
            peer.query(f"CREATE TABLE keys_{side} (id int, k int)")
            peer.query(f"INSERT INTO keys_{side} SELECT id % 3, k FROM diff_{side} WHERE id < 240")
            peer.query(f"ANALYZE keys_{side}")
    # Two shared non-NULL keys with three independent buckets of 20 rows each.
    keyed = "SELECT l.id, r.k FROM keys_left l JOIN keys_right r ON l.k = r.k"
    sql = keyed + " AND r.id = l.id"
    for suffix in ("", " AND r.k = l.k", " LIMIT 1"):
        node, _ = hash_join_metrics(connection, sql + suffix)
        assert node["Plan Rows"] == 2400, node
        assert node["Actual Rows"] == (1 if "LIMIT" in suffix else 2400), node
    plan = json.loads(reference.query("EXPLAIN (FORMAT JSON) " + sql)[0][0])[0]["Plan"]
    assert plan["Plan Rows"] == 2400, plan
    verify_computed_comparisons(connection, reference, keyed)
    # A negated inequality exposes the equality key even with NULLs on both sides.
    for kind in ("INNER", "LEFT", "FULL"):
        query = (f"SELECT count(*), count(l.k), count(r.k) FROM keys_left l {kind} JOIN keys_right r "
                 "ON NOT (l.k <> r.k)")
        node, _ = hash_join_metrics(connection, query)
        expected = reference.query(query)
        assert node["Actual Rows"] == int(expected[0][0]), node
        assert connection.query(query) == expected, (query, expected)
    # Leave only the right-only key. The pure equality plan stays unchanged.
    for peer in (connection, reference):
        peer.query("DELETE FROM keys_right WHERE k IS NULL OR k <> 4")
        peer.query("ANALYZE keys_right")
    outer = sql.replace(" JOIN ", " LEFT JOIN ")
    nodes, _ = explain_plan_nodes(connection, outer)
    node = next(n for n in nodes if n["Node Type"] == "Nested Loop")
    assert node["Plan Rows"] == node["Actual Rows"] == 240, node
    assert node["Total Cost"] > node["Startup Cost"], node
    assert sorted(connection.query(outer)) == sorted(reference.query(outer))
    verify_small_residual_choice(connection, reference, keyed)
    for peer in (connection, reference):
        peer.query("DROP TABLE keys_left, keys_right")


def verify_small_residual_choice(connection, reference, keyed):
    """Keep 240 × 60 rows fixed while changing how many pairs share a key."""
    filtered = keyed + " AND l.id < r.id"
    for sql in (filtered, filtered.replace("keys_left l JOIN keys_right r", "keys_right r JOIN keys_left l")):
        node, _ = hash_join_metrics(connection, sql)
        assert node["Actual Rows"] == 0 and node["Native Hash Spill Batches"] == 0, node
        assert connection.query(sql) == reference.query(sql) == []
    for peer in (connection, reference):
        peer.query("UPDATE keys_right SET k = 1")
        peer.query("ANALYZE keys_right")
    for sql in (filtered, filtered.replace(" JOIN ", " LEFT JOIN ")):
        node, _ = hash_join_metrics(connection, sql)
        assert node["Actual Rows"] > 0, node
        ordered = sql + " ORDER BY l.id, r.k"
        assert connection.query(ordered) == reference.query(ordered)
    assert "Nested Loop" in explain_text(connection, "EXPLAIN " + filtered + " LIMIT 1")
    for peer in (connection, reference):
        peer.query("UPDATE keys_left SET k = 1")
        peer.query("ANALYZE keys_left")
    # Every pair reaches the inequality even with a hash table.
    assert "Nested Loop" in explain_text(connection, "EXPLAIN " + filtered)
    count = filtered.replace("l.id, r.k", "count(*)")
    assert connection.query(count) == reference.query(count) == [["4800"]]


def verify_computed_comparisons(connection, reference, keyed):
    """Compare selectivity and incremental cost on the same candidate pairs."""
    # Hashing the division before the guard would raise on the zero IDs.
    guarded = keyed.replace("l.k = r.k", "r.id <> 0 AND l.id = 2 / r.id")
    for sql in (guarded, guarded + " AND l.k = r.k"):
        expected = reference.query(sql)
        assert expected and sorted(connection.query(sql), key=repr) == sorted(expected, key=repr)
    # Only the right input contains k=4. Keep arithmetic behind the bare-key
    # match when the restriction belongs to an enclosing query.
    child = keyed + " AND l.id = -2 / (r.k - 4)"
    for sql in (f"WITH x AS ({child}) SELECT * FROM x WHERE k <> 4",
                f"SELECT * FROM ({child} UNION ALL {child}) AS x WHERE k <> 4"):
        expected = reference.query(sql)
        assert expected and sorted(connection.query(sql), key=repr) == sorted(expected, key=repr)
    for peer in (connection, reference):
        peer.query("CREATE TABLE guarded_keys (id int, k int)")
        peer.query(f"WITH x AS ({child}) INSERT INTO guarded_keys SELECT * FROM x WHERE k <> 4")
    result = "SELECT id, k, count(*) FROM guarded_keys GROUP BY id, k ORDER BY id, k"
    expected = reference.query(result)
    assert expected and connection.query(result) == expected
    for peer in (connection, reference):
        peer.query("TRUNCATE guarded_keys")
        peer.query("INSERT INTO guarded_keys VALUES (0,1)")
        peer.query("UPDATE guarded_keys SET id=1 FROM keys_left l JOIN keys_right r "
                   "ON l.k=r.k AND l.id = -2 / (r.k - 4) WHERE r.k <> 4")
        assert peer.query(result) == [["1", "1", "1"]]
        peer.query("DROP TABLE guarded_keys")

    for term in ("l.k < r.k", "r.k <= l.k", "l.k::bigint * 2 > r.id + 1",
                 "r.k::bigint - 1 >= l.k", "l.k::bigint + r.k < r.id",
                 "l.k <> r.k", "r.k::bigint - 1 <> l.k", "l.id + 1 = r.id * 2"):
        sql = "SELECT count(*) FROM keys_left l JOIN keys_right r ON " + term
        assert connection.query(sql) == reference.query(sql), sql

    computed = ("l.id::bigint < r.id", "abs(l.id) < r.id", "l.id::bigint + 2 < abs(r.id)",
                "gcd(l.id, 2) <= abs(r.id)", "NOT (l.id < r.id)",
                "NOT (l.id < r.id OR l.k > r.k)", "NOT (l.id < r.id AND r.id + 1 > l.id)",
                "l.id + 1 <> r.id * 2", "l.id::bigint <> r.id", "gcd(l.id, 2) <> abs(r.id)",
                "l.id + 1 <> r.k", "r.k <> l.id + 1", "l.k <> abs(r.id)", "abs(r.id) <> l.k",
                "l.id + 1 <> r.id * 2 AND l.k < r.k", "(l.id + 1 <> r.id * 2 OR l.k < r.k)")
    for kind, base, terms in (
        ("Hash Join", keyed, ("r.id <> l.id", "l.id + 1 < r.id", "r.id * 2 >= l.id + 1",
                               "l.id + 1 < r.id AND r.id - 2 <= l.id",
                               "(l.id < r.id OR l.id > r.id + 1)",
                               "(l.id < r.id OR (l.id >= r.id AND r.id + 2 > l.id))",
                               "coalesce(l.id, 0) < r.id", "greatest(l.id, l.k) < r.id",
                               "l.id::numeric < r.id::numeric")),
        ("Nested Loop", keyed.replace("l.k = r.k", "l.id < r.id"),
         ("l.id <> r.id", "l.k <> r.k", "l.id * 2 < r.id + 1", "(l.id < r.id OR r.id + 1 < l.id)")),
    ):
        for term in (None, *terms, *computed):
            sql = base
            if term:
                sql = base + " AND " + term if kind == "Hash Join" else base.replace("l.id < r.id", term)
            nodes, _ = explain_plan_nodes(connection, sql)
            actual = next(n for n in nodes if n["Node Type"] == kind)
            expected = json.loads(reference.query(
                "EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) " + sql)[0][0])[0]["Plan"]
            assert expected["Node Type"] == kind, (sql, expected)
            if kind == "Nested Loop":
                # The 240 inner tuples fit in 64kB with one shared scan identity.
                assert actual["Native Spill Written Bytes"] == actual["Native Spill Read Bytes"] == 0, actual
            for field in ("Plan Rows", "Actual Rows"):
                assert actual[field] == expected[field], (sql, field, actual, expected)
            difference = actual["Total Cost"] - expected["Total Cost"]
            if term is None:
                base_difference = difference
            else:
                assert abs(difference - base_difference) <= 0.02, (sql, actual, expected)

    # C can choose a merge join. The executor should hash both input expressions.
    for sql in (keyed + " AND l.id + 1 = r.id * 2", keyed.replace("l.k = r.k", "l.id + 1 = r.id * 2"),
                keyed.replace("l.k = r.k", "l.k = abs(r.id)")):
        actual, _ = hash_join_metrics(connection, sql)
        expected = json.loads(reference.query(
            "EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) " + sql)[0][0])[0]["Plan"]
        for field in ("Plan Rows", "Actual Rows"):
            assert actual[field] == expected[field], (sql, field, actual, expected)
        assert sorted(connection.query(sql), key=repr) == sorted(reference.query(sql), key=repr)

    # One bare slot is shared. Check both orientations and conjunct orders.
    for condition, probes in (("l.k = r.k AND l.k = abs(r.id)", 180),
                              ("abs(l.id) = r.k AND l.k = r.k", 20)):
        sql = keyed.replace("l.k = r.k", condition)
        node, _ = hash_join_metrics(connection, sql)
        filtered = next(child for child in node["Plans"] if child["Node Type"] == "Filter")
        # Only k=1 matches ABS(id), since the other shared key is 2000000000.
        assert filtered["Plan Rows"] == 1 and filtered["Actual Rows"] == 20, filtered
        expected = json.loads(reference.query(
            "EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) " + sql)[0][0])[0]["Plan"]
        assert node["Plan Rows"] == expected["Plan Rows"] == 30
        assert sorted(connection.query(sql), key=repr) == sorted(reference.query(sql), key=repr)
        count = sql.replace("l.id, r.k", "count(*)")
        # With the unfiltered build, 64 kB plans a spill even though the
        # actual rows fit. Preserve that path and exercise resident COUNT too.
        if probes == 20:
            fallback, _ = hash_join_metrics(connection, count)
            assert fallback["Native Hash Candidates"] == 1200, fallback
            connection.query("SET work_mem = '4MB'")
        counted, temp = hash_join_metrics(connection, count)
        child = next(child for child in counted["Plans"] if child["Node Type"] == "Filter")
        assert child["Actual Rows"] == 20 and child["Plans"][0]["Actual Rows"] == 240, child
        assert counted["Native Hash Key Probes"] == probes, counted
        assert temp == 0 and counted["Actual Rows"] == 1200, counted
        assert connection.query(count) == reference.query(count) == [["1200"]]

    # An empty build must still suppress division on the larger probe input.
    connection.query("CREATE TABLE null_build (id int, k int)")
    connection.query("INSERT INTO null_build VALUES " + ",".join(["(1,NULL)"] * 200))
    connection.query("ANALYZE null_build")
    sql = ("SELECT l.k FROM null_build l JOIN keys_right r "
           "ON l.k = r.k AND l.k = 1 / (r.k - 4)")
    node, _ = hash_join_metrics(connection, sql)
    assert node["Build Side"] == "Left" and connection.query(sql) == [], node
    count = sql.replace("SELECT l.k", "SELECT count(*)")
    counted, _ = hash_join_metrics(connection, count)
    assert counted["Native Hash Key Probes"] == 0 and connection.query(count) == [["0"]], counted
    connection.query("DROP TABLE null_build")
    connection.query("SET work_mem = '64kB'")


def verify_cross_type_keys(connection, reference):
    """Keep both source types through equality, unmatched output and spill."""
    for left, right, shared, a, b in (
        ("integer", "bigint", ("1", "-3"), "2147483647", "9000000000000000000"),
        ("bigint", "smallint", ("1", "-3"), "9000000000000000000", "4"),
        ("varchar", "text", ("'λ'", "'abc'"), "'A'", "'a'"),
    ):
        for peer in (connection, reference):
            populate_reference_keys(peer, "diff_left", left, (*shared, a, "NULL"), True)
            populate_reference_keys(peer, "diff_right", right, (*shared, b, "NULL"), True)
        for memory in ("4MB", "64kB"):
            for peer in (connection, reference):
                peer.query(f"SET work_mem = '{memory}'")
            for extra in ("", " AND l.id = r.id"):
                query = ("SELECT l.k, r.k, pg_typeof(l.k)::text, pg_typeof(r.k)::text, "
                         "count(l.id), count(r.id) FROM diff_left l "
                         "FULL JOIN diff_right r ON r.k = l.k" + extra + " GROUP BY l.k, r.k")
                node, _ = hash_join_metrics(connection, query)
                assert (node["Native Hash Spill Batches"] > 0) == (memory == "64kB"), node
                assert sorted(connection.query(query), key=repr) == sorted(reference.query(query), key=repr)
            # Direct wire projection reorders and repeats slots, including
            # NULL-extended fields. Keep the root free of Sort and Aggregate.
            rows = ("SELECT r.k, l.id, r.id, l.k, r.k FROM diff_left l "
                    "FULL JOIN diff_right r ON r.k = l.k AND l.id = r.id")
            node, _ = hash_join_metrics(connection, rows)
            assert (node["Native Hash Spill Batches"] > 0) == (memory == "64kB"), node
            assert sorted(connection.query(rows), key=repr) == sorted(reference.query(rows), key=repr)
            computed = ("SELECT l.k, r.k FROM diff_left l JOIN diff_right r "
                        "ON r.id * 2 = l.id + 1")
            node, _ = hash_join_metrics(connection, computed)
            assert (node["Native Hash Spill Batches"] > 0) == (memory == "64kB"), node
            assert sorted(connection.query(computed), key=repr) == sorted(reference.query(computed), key=repr)
        for peer in (connection, reference):
            peer.query("DROP TABLE diff_left, diff_right")
            peer.query("RESET work_mem")
    print("12 grouped and 6 projected cross-type join cases matched PostgreSQL C", flush=True)

    for peer in (connection, reference):
        peer.query("CREATE TABLE merge_widths (k bigint, v int)")
        peer.query("INSERT INTO merge_widths VALUES (-3,0),(4294967297,0),(NULL,0)")
        peer.query("MERGE INTO merge_widths t USING (VALUES (-3),(1),(NULL)) s(k) "
                   "ON s.k = t.k WHEN MATCHED THEN UPDATE SET v = 1 "
                   "WHEN NOT MATCHED THEN INSERT (k,v) VALUES (s.k,2)")
    query = "SELECT k,v FROM merge_widths ORDER BY k,v"
    assert connection.query(query) == reference.query(query)
    for peer in (connection, reference):
        peer.query("DROP TABLE merge_widths")


def verify_reference_keys(connection, reference):
    constants = {
        "smallint": ("1", "2", "-3", "4"),
        "integer": ("1", "2000000000", "-3", "4"),
        "bigint": ("1", "9000000000000000000", "-3", "4"),
        "date": ("'2000-01-01'", "'2024-02-29'", "'1999-12-31'", "'2030-05-01'"),
        "time": ("'00:00:00'", "'12:30:10.100'", "'21:00:00'", "'01:02:03'"),
        "timestamp": ("'2000-01-01 00:00:00'", "'2024-02-29 10:00:00'",
                      "'1999-12-31 21:00:00'", "'2030-05-01 01:02:03'"),
        "timestamptz": ("'2000-01-01 00:00:00+00'", "'2024-02-29 10:00:00+00'",
                        "'1999-12-31 21:00:00+00'", "'2030-05-01 01:02:03+00'"),
        "text": ("'a'", "'A'", "'left-only'", "'right-only'"),
        "varchar": ("'a'", "'A'", "'left-only'", "'right-only'"),
        "numeric": ("1.00", "'NaN'", "-7.25", "200.0"),
    }
    source = "FROM diff_left l FULL JOIN diff_right r ON l.k = r.k AND l.id < r.id"
    queries = (
        f"SELECT l.id, r.id {source} ORDER BY l.id, r.id",
        f"SELECT l.id, r.id {source} WHERE r.id IS NULL ORDER BY l.id, r.id",
    )
    covered = (
        "SELECT count(l.k), sum(r.id), min(l.id), max(r.id), count(*) "
        "FROM diff_right r FULL JOIN diff_left l ON l.k = r.k",
        "SELECT count(*), count(l.id), count(r.id) FROM diff_left l "
        "FULL JOIN diff_right r ON l.k = r.k",
        "SELECT count(*), count(l.id), count(r.id) FROM diff_left l "
        "FULL JOIN diff_right r ON l.k = r.k AND l.id = r.id",
    )
    for key_type, (first, second, left_only, right_only) in constants.items():
        first_right = "1.0" if key_type == "numeric" else first
        # Exercise ordinary, compact and forced spill builds on the same keys.
        for work_mem, padded in (("64kB", True), ("4MB", False), ("64kB", False)):
            for peer in (connection, reference):
                if work_mem == "4MB":
                    peer.query("DROP TABLE diff_left, diff_right")
                if work_mem == "4MB" or padded:
                    populate_reference_keys(peer, "diff_left", key_type, (first, second, left_only, "NULL"), padded)
                    populate_reference_keys(peer, "diff_right", key_type, (first_right, second, right_only, "NULL"), padded)
                peer.query(f"SET work_mem = '{work_mem}'")
            projected = (f"SELECT l.id, r.id, l.payload, r.payload {source} ORDER BY l.id, r.id"
                         if padded else queries[0])
            node, _ = hash_join_metrics(connection, projected)
            assert (node["Native Hash Spill Batches"] > 0) == padded, (key_type, node)
            for query in (projected, queries[1]):
                plan = explain_text(connection, "EXPLAIN " + query)
                assert "Hash Full Join" in plan, (key_type, plan)
                assert connection.query(query) == reference.query(query), (key_type, work_mem, query)
            # COUNT(*) can discard both payloads and avoid spilling. Unmatched
            # rows and NULL keys must still count.
            count = "SELECT count(*) FROM diff_left l FULL JOIN diff_right r ON l.k = r.k"
            expected = reference.query(count)
            node, _ = hash_join_metrics(connection, count)
            assert node["Actual Rows"] == int(expected[0][0]), (key_type, work_mem, node)
            assert connection.query(count) == expected, (key_type, work_mem, count)
            for query in covered:
                node, _ = hash_join_metrics(connection, query)
                assert (node["Native Hash Spill Batches"] > 0) == padded, (key_type, node)
                assert connection.query(query) == reference.query(query), (key_type, work_mem, query)
            if key_type in ("smallint", "integer", "bigint"):
                # Large equal keys subtract safely but fail the absolute bound.
                # Replaying such a row must not double count earlier transitions.
                cross = ("SELECT count(*), sum(l.id * r.id), sum(l.id + r.k), "
                         "sum(l.k - r.k), sum(r.k - l.k) FROM diff_left l CROSS JOIN diff_right r")
                assert "Nested Loop" in explain_text(connection, "EXPLAIN " + cross)
                assert connection.query(cross) == reference.query(cross), (key_type, work_mem)
                if key_type != "smallint":
                    for peer in (connection, reference):
                        try:
                            peer.query("SELECT sum(l.k + r.k) FROM diff_left l CROSS JOIN diff_right r")
                        except WireError as error:
                            assert error.sqlstate == "22003", error
                        else:
                            raise AssertionError("Cartesian addition missed integer overflow")
        if key_type == "integer":
            verify_reference_lateral(connection, reference)
            verify_composite_estimates(connection, reference)
            for statement in ("UPDATE diff_left SET k = NULL", "DELETE FROM diff_left"):
                for peer in (connection, reference):
                    peer.query(statement)
                for query in queries:
                    assert connection.query(query) == reference.query(query), (statement, query)
        for peer in (connection, reference):
            peer.query("DROP TABLE diff_left, diff_right")
    connection.query("RESET work_mem")
    print(f"Join differential cases matched PostgreSQL C across {len(constants)} key types", flush=True)


def verify_added_join_key(connection, reference):
    query = "SELECT count(*) FROM added_probe p JOIN added_build b ON p.k = b.k"
    for default, old_value in (("", None), (" DEFAULT 7", "7")):
        for peer in (connection, reference):
            peer.query("CREATE TABLE added_build (CHECK (true))")
            peer.query("INSERT INTO added_build DEFAULT VALUES")
            peer.query("ALTER TABLE added_build ADD COLUMN k int" + default)
            assert peer.query("SELECT k FROM added_build") == [[old_value]]
            peer.query("CREATE TABLE added_probe (k int)")
            for table, rows in (("added_build", 256), ("added_probe", 512)):
                peer.query(f"INSERT INTO {table} VALUES " + ",".join(["(7)"] * rows))
                peer.query(f"ANALYZE {table}")
        for budget in ("4MB", "64kB"):
            connection.query(f"SET work_mem = '{budget}'")
            assert connection.query(query) == reference.query(query) == [[str(512 * (256 + bool(default)))]]
            plan, _ = hash_join_metrics(connection, query)
            # The projected reader deforms old tuples to supply the missing default.
            if default and budget == "64kB":
                assert "Native Hash Key Probes" not in plan, plan
            else:
                assert plan["Native Hash Key Probes"] == 512, plan
            assert plan["Actual Rows"] == 512 * (256 + bool(default)), plan
        for peer in (connection, reference):
            peer.query("DELETE FROM added_build WHERE k = 7")
            assert peer.query("SELECT k FROM added_build") == ([] if default else [[None]])
            peer.query("DROP TABLE added_probe, added_build")
    connection.query("RESET work_mem")


def verify_projected_hash_counts(connection, reference):
    """Count duplicate signed keys after a nullable, variable-width prefix."""
    for left, right, key in (("int2", "int4", -32768), ("int4", "int8", -2147483648),
                             ("int8", "int8", 6442450944), ("int8", "int8", -9223372036854775808)):
        for peer in (connection, reference):
            for name, kind, n in (("probe_keys", left, 128), ("build_keys", right, 64)):
                peer.query(f"CREATE TABLE {name} (prefix text, k {kind}, suffix int)")
                rows = ",".join([f"('abc',{key},0),(NULL,{key},1),('z',0,2),('q',NULL,3)"] * n)
                peer.query(f"INSERT INTO {name} VALUES " + rows)
                peer.query(f"ANALYZE {name}")
        for tables in ("probe_keys p JOIN build_keys b", "build_keys b JOIN probe_keys p"):
            query = f"SELECT count(*) FROM {tables} ON p.k = b.k"
            assert connection.query(query) == reference.query(query) == [["40960"]]
            plan, temp = hash_join_metrics(connection, query)
            assert temp == 0 and plan["Native Hash Key Probes"] == 384, plan
            assert sorted(scan["Actual Rows"] for scan in plan["Plans"]) == [256, 512]
        # Only the first copy of each nonzero build key has suffix zero.
        filtered = ("SELECT count(*) FROM probe_keys p JOIN build_keys b "
                    "ON p.k = b.k AND p.k = b.k + b.suffix")
        assert connection.query(filtered) == reference.query(filtered) == [["16384"]]
        plan, temp = hash_join_metrics(connection, filtered)
        assert temp == 0 and plan.get("Native Hash Key Probes") == 384, plan
        assert any(child["Node Type"] == "Filter" and child["Actual Rows"] == 64
                   for child in plan["Plans"]), plan
        # Leave the build's statistics stale. No hashable keys means no probe scan.
        for peer in (connection, reference):
            peer.query("UPDATE build_keys SET k = NULL")
            assert peer.query(query) == [["0"]]
        plan, _ = hash_join_metrics(connection, query)
        scans = {scan["Relation Name"]: scan for scan in plan["Plans"]}
        assert plan["Native Hash Key Probes"] == 0 and scans["build_keys"]["Actual Rows"] == 256, plan
        assert scans["probe_keys"]["Actual Loops"] == scans["probe_keys"]["Actual Rows"] == 0, plan
        for peer in (connection, reference):
            peer.query("DROP TABLE probe_keys, build_keys")


def verify_resident_hash_counts(connection, reference):
    query = "SELECT count(*) FROM resident_probe p JOIN resident_build b ON p.k = b.k"
    for kind, a, b, c in (
        ("int4", "-2147483648", "-2147483648", "2147483647"),
        ("int8", "-9223372036854775808", "-9223372036854775808", "0"),
        ("float4", "'-0.0'", "'0.0'", "'NaN'"),
        ("float8", "'0.0'", "'-0.0'", "'NaN'"),
        ("interval", "'1 month'", "'30 days'", "'-1 microsecond'"),
    ):
        for peer in (connection, reference):
            for table, key, repeats in (("resident_probe", a, 128), ("resident_build", b, 64)):
                peer.query(f"CREATE TABLE {table} (k {kind})")
                values = ",".join([f"({key}),({key}),({c}),(NULL)"] * repeats)
                peer.query(f"INSERT INTO {table} VALUES " + values)
                peer.query(f"ANALYZE {table}")
        for budget in ("4MB", "64kB"):
            connection.query(f"SET work_mem = '{budget}'")
            assert connection.query(query) == reference.query(query) == [["40960"]], kind
            plan, temp = hash_join_metrics(connection, query)
            assert temp == plan["Native Hash Spill Batches"] == 0, plan
            assert plan["Native Hash Key Probes"] == (384 if plan["Build Side"] == "Right" else 192), plan
            assert [scan["Actual Rows"] for scan in plan["Plans"]] == [512, 256], plan
        for peer in (connection, reference):
            peer.query("DROP TABLE resident_probe, resident_build")
    connection.query("RESET work_mem")


def verify_compact_hash_count(server, connection, reference=None, key_type="int4"):
    expected = [["1619"]]
    query = "SELECT count(*) FROM compact_probe p JOIN compact_build b ON p.k = b.k"
    before = spill_files(server)
    width = 4 if key_type == "int4" else 8
    offset = 0 if width == 4 else 1 << 62
    low, high = -(1 << (width * 8 - 1)), (1 << (width * 8 - 1)) - 1
    for peer in (connection, reference):
        if peer is None:
            continue
        peer.query("SET work_mem = '64kB'")
        for table, start_key, extra in (
            ("compact_build", 0, [None, low, low, high, offset + 7, offset + 7]),
            ("compact_probe", 1600, [None, low, low, low, high, *([offset + 7] * 4)]),
        ):
            peer.query(f"CREATE TABLE {table} (k {key_type})")
            keys = list(range(offset + start_key, offset + start_key + 3200)) + extra
            for start in range(0, len(keys), 500):
                rows = ",".join(f"({key if key is not None else 'NULL'})" for key in keys[start:start + 500])
                peer.query(f"INSERT INTO {table} VALUES " + rows)
            peer.query(f"ANALYZE {table}")
        assert peer.query(query) == expected
        assert peer.query(query + " AND p.k >= 0") == [["1613"]]
    plan, temp = hash_join_metrics(connection, query)
    assert plan["Actual Rows"] == 1619 and temp > 0, plan
    assert plan["Native Hash Peak Build Bytes"] == (48 if width == 4 else 40) * 1024, plan
    assert plan["Native Hash Key Probes"] == 3208, plan
    assert plan["Native Spill Written Bytes"] == (3205 + 3208) * width, plan
    assert spill_files(server) == before
    if key_type == "int8":
        connection.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
        try:
            assert connection.query(query) == expected
            with contextlib.closing(fixture["Connection"](server.port)) as writer:
                writer.query(f"INSERT INTO compact_build VALUES ({offset + 3200})")
            snapshot_plan, _ = hash_join_metrics(connection, query)
            assert snapshot_plan["Native Hash Key Probes"] == 3208, snapshot_plan
            assert snapshot_plan["Actual Rows"] == 1619, snapshot_plan
            connection.query(f"DELETE FROM compact_build WHERE k = {offset + 1600}")
            assert connection.query(query) == [["1618"]]
        finally:
            connection.query("ROLLBACK")
        assert connection.query(query) == [["1620"]]
        connection.query(f"DELETE FROM compact_build WHERE k = {offset + 3200}")
    with contextlib.closing(CancelConnection(server.port)) as active:
        active.query("SET work_mem = '64kB'")
        with pause_hash_join_phase(server, f"map-{key_type}-hash-spill-keys", 1, "t") as (marker, _):
            active.send(b"Q", query.encode() + b"\0")
            wait_for_pause(marker, "before compact hash replay")
            assert spill_files(server) - before
            cancel_request(active)
            assert spill_files(server) == before
        assert active.query(query) == expected
    for table in ("compact_build", "compact_probe"):
        connection.query(f"UPDATE {table} SET k = -5 WHERE k IS NOT NULL")
    expected_skew = 3205 * 3208
    assert connection.query(query) == [[str(expected_skew)]]
    skew, _ = hash_join_metrics(connection, query)
    probes = 3208 if skew["Build Side"] == "Right" else 3205
    assert skew["Actual Rows"] == expected_skew and skew["Native Hash Key Probes"] == probes, skew
    assert spill_files(server) == before
    for peer in (connection, reference):
        if peer is not None:
            peer.query("DROP TABLE compact_build, compact_probe")
            peer.query("RESET work_mem")


def verify_compact_temporal_counts(connection, reference):
    epoch = dt.datetime(2030, 1, 1, tzinfo=dt.timezone.utc)
    east = dt.timezone(dt.timedelta(hours=5, minutes=30))

    def literal(type_name, i, right):
        instant = epoch + dt.timedelta(seconds=2 * i, microseconds=17 * i)
        if type_name == "date":
            value = epoch.date() + dt.timedelta(days=i)
        elif type_name == "time":
            value = instant.time()
        elif type_name == "timestamp":
            value = instant.replace(tzinfo=None)
        else:
            value = instant.astimezone(east) if right else instant
        return "'" + value.isoformat() + "'"

    query = "SELECT count(*) FROM temporal_probe p JOIN temporal_build b ON p.k = b.k"
    for type_name, width in (("date", 4), ("time", 8), ("timestamp", 8), ("timestamptz", 8)):
        for peer in (connection, reference):
            peer.query("SET work_mem = '64kB'")
            for table, start, right in (("temporal_probe", 0, False), ("temporal_build", 1200, True)):
                peer.query(f"CREATE TABLE {table} (k {type_name})")
                keys = [literal(type_name, i, right) for i in range(start, start + 2400)]
                keys.extend([literal(type_name, 1200, right), "NULL"])
                for offset in range(0, len(keys), 400):
                    rows = ",".join(f"({key})" for key in keys[offset:offset + 400])
                    peer.query(f"INSERT INTO {table} VALUES " + rows)
                peer.query(f"ANALYZE {table}")
            assert peer.query(query) == [["1203"]], type_name
        plan, _ = hash_join_metrics(connection, query)
        assert "Native Hash Key Probes" in plan and plan["Actual Rows"] == 1203, plan
        assert plan["Native Hash Peak Build Bytes"] == (48 if width == 4 else 40) * 1024, plan
        for peer in (connection, reference):
            peer.query("DROP TABLE temporal_probe, temporal_build")
            peer.query("RESET work_mem")


def verify_fixed_float_counts(connection, reference):
    query = "SELECT count(*) FROM fixed_probe p JOIN fixed_build b ON p.k = b.k"
    rows_query = "SELECT count(p.k) FROM fixed_probe p JOIN fixed_build b ON p.k = b.k"
    for type_name, width in (("float4", 4), ("float8", 8)):
        exceptional = ["'Infinity'", "'-Infinity'", "'NaN'", "'-0.0'", "'0.0'"]
        expected = 1207
        for peer in (connection, reference):
            peer.query("SET work_mem = '64kB'")
            for table, start in (("fixed_probe", 0), ("fixed_build", 1200)):
                peer.query(f"CREATE TABLE {table} (k {type_name})")
                keys = [str(i + 0.125) for i in range(start, start + 2400)]
                keys.extend([*exceptional, "NULL"])
                for offset in range(0, len(keys), 400):
                    rows = ",".join(f"({value})" for value in keys[offset:offset + 400])
                    peer.query(f"INSERT INTO {table} VALUES " + rows)
                peer.query(f"ANALYZE {table}")
            assert peer.query(query) == [[str(expected)]], type_name
            assert peer.query(rows_query) == [[str(expected)]], type_name
        plan, _ = hash_join_metrics(connection, query)
        assert "Native Hash Key Probes" in plan and plan["Actual Rows"] == expected, plan
        assert plan["Native Hash Peak Build Bytes"] == (48 if width == 4 else 40) * 1024, plan
        generic, _ = hash_join_metrics(connection, rows_query)
        assert generic["Native Hash Spill Batches"] > 0 and generic["Actual Rows"] == expected, generic
        for peer in (connection, reference):
            peer.query("DROP TABLE fixed_probe, fixed_build")
            peer.query("RESET work_mem")


def verify_interval_hash_equality(connection, reference):
    query = "SELECT count(*) FROM span_probe p JOIN span_build b ON p.k = b.k"
    rows_query = "SELECT count(p.k) FROM span_probe p JOIN span_build b ON p.k = b.k"
    for peer in (connection, reference):
        peer.query("SET work_mem = '64kB'")
        for table, start in (("span_probe", 0), ("span_build", 1200)):
            peer.query(f"CREATE TABLE {table} (k interval)")
            equivalent = ("1 month", "30 days") if start == 0 else ("720 hours", "30 days")
            keys = [f"'{i - 1800} microseconds'" for i in range(start, start + 2400)]
            keys.extend(f"'{span}'" for span in (*equivalent, "2147483647 months", "-2147483648 days"))
            keys.append("NULL")
            for offset in range(0, len(keys), 400):
                rows = ",".join(f"({value})" for value in keys[offset:offset + 400])
                peer.query(f"INSERT INTO {table} VALUES " + rows)
            peer.query(f"ANALYZE {table}")
        assert peer.query(query) == [["1206"]]
        assert peer.query(rows_query) == [["1206"]]
    plan, _ = hash_join_metrics(connection, query)
    assert plan["Native Hash Peak Build Bytes"] == 48 * 1024 and plan["Actual Rows"] == 1206, plan
    generic, _ = hash_join_metrics(connection, rows_query)
    assert generic["Native Hash Spill Batches"] > 0 and generic["Actual Rows"] == 1206, generic
    for peer in (connection, reference):
        peer.query("DROP TABLE span_probe, span_build")
        peer.query("RESET work_mem")


def verify_interval_hash_skew(connection, reference):
    query = "SELECT count(*) FROM span_probe p JOIN span_build b ON p.k = b.k"
    for peer in (connection, reference):
        peer.query("SET work_mem = '64kB'")
        for table in ("span_probe", "span_build"):
            peer.query(f"CREATE TABLE {table} (k interval)")
            # These distinct spans share the interval router's mixed 64 bits.
            rows = ",".join(["('0 seconds')", "('1 day 01:11:34.967296')"] * 200)
            for _ in range(9):
                peer.query(f"INSERT INTO {table} VALUES " + rows)
            peer.query(f"ANALYZE {table}")
        assert peer.query(query) == [["6480000"]]
    plan, _ = hash_join_metrics(connection, query)
    assert plan["Native Hash Build Blocks"] == 2, plan
    assert plan["Native Hash Spill Batches"] <= 4, plan
    for peer in (connection, reference):
        peer.query("DROP TABLE span_probe, span_build")
        peer.query("RESET work_mem")


def verify_network_and_uuid_hash_equality(connection, reference):
    # Keep one matching row per side above the compact spill record limit.
    wide_payload = "'" + "w" * 9000 + "'"
    query = (
        "SELECT count(*), count(p.k), count(b.k), "
        "sum(length(p.payload)), sum(length(b.payload)) "
        "FROM address_probe p FULL JOIN address_build b ON p.k = b.k"
    )
    for kind in ("inet", "uuid"):
        for peer in (connection, reference):
            for table, start in (("address_probe", 0), ("address_build", 600)):
                peer.query(f"CREATE TABLE {table} (k {kind}, payload text)")
                keys = []
                for i in range(start, start + 1200):
                    if kind == "uuid":
                        keys.append(f"'00000000-0000-0000-0000-{i:012x}'")
                    elif i % 2:
                        keys.append(f"'2001:db8::{i:x}/64'")
                    else:
                        keys.append(f"'192.0.{i // 256}.{i % 256}/24'")
                if kind == "inet":
                    keys.extend(("'::ffff:192.0.2.129/120'", "'192.0.2.129/25'",
                                 "'192.0.2.129/24'" if start == 0 else "'192.0.2.129/26'"))
                keys.append("NULL")
                for offset in range(0, len(keys), 300):
                    rows = []
                    for item, key in enumerate(keys[offset:offset + 300], offset):
                        payload = wide_payload if item == 650 - start else "'月'"
                        if item == 651 - start:
                            payload = "NULL"
                        rows.append(f"({key}, {payload})")
                    peer.query(f"INSERT INTO {table} VALUES " + ", ".join(rows))
                peer.query(f"ANALYZE {table}")
        for memory, spilling in (("4MB", False), ("64kB", True)):
            for peer in (connection, reference):
                peer.query(f"SET work_mem = '{memory}'")
            assert connection.query(query) == reference.query(query), (kind, memory)
            # The build may replace a non-key payload with one strict length.
            # Exercise unmatched rows, real NULLs and incompatible length modes.
            for args in ("sum(length(b.payload)), max(char_length(b.payload))",
                         "sum(octet_length(b.payload))",
                         "sum(length(b.payload)), sum(octet_length(b.payload))"):
                lengths = (f"SELECT count(*), count(b.payload), {args} "
                           "FROM address_probe p FULL JOIN address_build b ON p.k = b.k")
                assert connection.query(lengths) == reference.query(lengths), (kind, memory, args)
            plan, _ = hash_join_metrics(connection, query)
            assert (plan["Native Hash Spill Batches"] > 0) == spilling, (kind, memory, plan)
        for peer in (connection, reference):
            peer.query("DROP TABLE address_probe, address_build")
            peer.query("RESET work_mem")


def uuid_key(i):
    return f"'80000000-0000-0000-0000-{i:012x}'"


def insert_join_keys(peer, table, values):
    for offset in range(0, len(values), 200):
        part = values[offset:offset + 200]
        peer.query(f"INSERT INTO {table} VALUES " + ",".join(f"({k})" for k in part))


def verify_scalar_hash_build(connection, reference):
    """Keep projected UUIDs stable across later probes and a compact build spill."""
    query = "SELECT l.k, r.k FROM key_build l LEFT JOIN key_probe r ON l.k = r.k"
    for peer in (connection, reference):
        peer.query("SET work_mem = '64kB'")
        peer.query("CREATE TABLE key_build (k uuid)")
        peer.query("CREATE TABLE key_probe (k uuid)")
        insert_join_keys(peer, "key_build", ["NULL", uuid_key(7), uuid_key(7), uuid_key(5000)] +
                         [uuid_key(i * 301 % 887) for i in range(887)])
        insert_join_keys(peer, "key_probe", [uuid_key(i) for i in range(2300)] + [uuid_key(7), "NULL"])
        peer.query("CREATE INDEX key_probe_idx ON key_probe (k)")
        peer.query("ANALYZE key_build")
        peer.query("ANALYZE key_probe")
    for spilling in (False, True):
        if spilling:
            for peer in (connection, reference):
                peer.query("DROP INDEX key_probe_idx")
                insert_join_keys(peer, "key_build", [uuid_key(i) for i in range(900, 1400)])
                peer.query("ANALYZE key_build")
        plan, temp = hash_join_metrics(connection, query)
        assert plan["Join Type"] == plan["Build Side"] == "Left", plan
        assert 0 < plan["Native Hash Peak Build Bytes"] <= 65536, plan
        assert (temp > 0) == spilling and (plan["Native Hash Spill Batches"] > 0) == spilling, plan
        ordered = query + " ORDER BY l.k, r.k"
        assert connection.query(ordered) == reference.query(ordered)
    for peer in (connection, reference):
        peer.query("DROP TABLE key_build, key_probe")
        peer.query("RESET work_mem")


def verify_uuid_merge(server, connection, reference):
    """Exercise ordered input, a late inversion, duplicate replay and sort overflow."""
    query = "SELECT l.k, r.k FROM ordered_keys l LEFT JOIN uuid_probe r ON l.k = r.k"
    for peer in (connection, reference):
        peer.query("SET work_mem = '64kB'")
        peer.query("CREATE TABLE ordered_keys (k uuid)")
        peer.query("CREATE TABLE uuid_probe (k uuid)")
        insert_join_keys(peer, "ordered_keys", [uuid_key(i) for i in range(1, 801)])
        insert_join_keys(peer, "uuid_probe", [uuid_key(i) for i in range(2400)] + [uuid_key(7), "NULL"])
        peer.query("CREATE INDEX uuid_probe_key ON uuid_probe (k)")
        peer.query("ANALYZE uuid_probe")
    for phase in ("ordered", "inversion", "overflow", "sparse"):
        for peer in (connection, reference):
            if phase == "inversion":
                insert_join_keys(peer, "ordered_keys",
                                 [uuid_key(7), "NULL", uuid_key(7), "'7fffffff-ffff-ffff-ffff-ffffffffffff'"])
            elif phase == "overflow":
                insert_join_keys(peer, "ordered_keys", [uuid_key(i) for i in range(1499, 800, -1)] + [uuid_key(7)])
            elif phase == "sparse":
                # Perfect correlation still requires a descent per key.
                peer.query("DROP TABLE ordered_keys")
                peer.query("CREATE TABLE ordered_keys (k uuid)")
                insert_join_keys(peer, "ordered_keys", [uuid_key(i) for i in range(2, 2400, 3)])
            peer.query("ANALYZE ordered_keys")
        if phase == "sparse":
            plan, temp = hash_join_metrics(connection, query)
            assert plan["Join Type"] == plan["Build Side"] == "Left", plan
            assert temp == plan["Native Hash Spill Batches"] == 0, plan
        else:
            assert "Merge Left Join" in explain_text(connection, "EXPLAIN " + query)
        expected = Counter(map(tuple, reference.query(query)))
        if phase == "overflow":
            verify_spill_quota_cleanup(server, connection, query, expected)
        else:
            assert Counter(map(tuple, connection.query(query))) == expected
    for peer in (connection, reference):
        peer.query("DROP TABLE ordered_keys, uuid_probe")
        peer.query("RESET work_mem")


def verify_ordered_left_join(server, connection, reference):
    """Compare both sides of duplicate groups, NULL extension and sort overflow."""
    for peer in (connection, reference):
        peer.query("SET work_mem='64kB'")
        peer.query("CREATE TABLE merge_keys (k bigint)")
        peer.query("CREATE TABLE merge_payload (v int, k smallint)")
        peer.query("INSERT INTO merge_keys SELECT 3000-i FROM generate_series(1,3000) g(i)")
        peer.query("INSERT INTO merge_keys VALUES (NULL),(-5),(12),(12),(-5000000000)")
        peer.query("INSERT INTO merge_payload SELECT i+90,i FROM generate_series(0,5999) g(i)")
        peer.query("INSERT INTO merge_payload VALUES (101,12),(102,12),(103,NULL)")
        peer.query("CREATE INDEX merge_payload_key ON merge_payload(k)")
        peer.query("ANALYZE merge_keys")
        peer.query("ANALYZE merge_payload")
    query = "SELECT l.k,r.k,r.v FROM merge_keys l LEFT JOIN merge_payload r ON r.k=l.k"
    expected = Counter(map(tuple, reference.query(query)))
    assert Counter(map(tuple, connection.query(query))) == expected
    nodes, temp = explain_plan_nodes(connection, query)
    merge, = (n for n in nodes if n["Node Type"] == "Merge Join")
    assert merge["Join Type"] == "Left" and merge["Actual Rows"] == sum(expected.values()), merge
    sort, scan = merge["Plans"]
    assert sort["Node Type"] == "Sort" and sort["Actual Rows"] == 3005 and temp > 0, sort
    assert scan["Node Type"] == "Index Scan" and scan["Actual Loops"] == 1, scan
    assert "Nested Loop" in explain_text(connection, "EXPLAIN " + query + " LIMIT 1")
    portal = query.replace("l.k,r.k,r.v", "coalesce(l.k,-1)")
    assert "Merge Left Join" in explain_text(connection, "EXPLAIN " + portal)
    before = spill_files(server)
    bind_join_portal(connection, portal.encode())
    rows = []
    for _ in range(25):
        assert pull_join_portal(connection, rows) == b"s"
    assert rows.count(12) == 9, rows
    assert spill_files(server) - before
    connection.send(b"C", b"Phash_portal\0")
    connection.send(b"C", b"Shash_stmt\0")
    connection.send(b"S", b"")
    assert [connection.receive()[0] for _ in range(3)] == [b"3", b"3", b"Z"]
    assert spill_files(server) == before
    for peer in (connection, reference):
        peer.query("DROP TABLE merge_keys, merge_payload")
        peer.query("RESET work_mem")


def main(reference_bin=None):
    server = fixture["OwnedLisp"]()
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            if reference_bin is not None:
                reference_server = runpy.run_path(str(Path(__file__).with_name("btree-range.py")))["reference_server"]
                with reference_server(reference_bin) as reference:
                    verify_ordered_left_join(server, connection, reference)
                    verify_scalar_hash_build(connection, reference)
                    verify_uuid_merge(server, connection, reference)
                    verify_reference_keys(connection, reference)
                    verify_cross_type_keys(connection, reference)
                    verify_added_join_key(connection, reference)
                    verify_projected_hash_counts(connection, reference)
                    verify_resident_hash_counts(connection, reference)
                    verify_compact_hash_count(server, connection, reference)
                    verify_compact_hash_count(server, connection, reference, key_type="int8")
                    verify_compact_temporal_counts(connection, reference)
                    verify_fixed_float_counts(connection, reference)
                    verify_interval_hash_equality(connection, reference)
                    verify_interval_hash_skew(connection, reference)
                    verify_network_and_uuid_hash_equality(connection, reference)
            else:
                verify_compact_hash_count(server, connection)
                verify_compact_hash_count(server, connection, key_type="int8")
            query = verify_join(connection)
            verify_outer_hash_candidate_cost(connection)
            verify_stored_hash_filter(server, connection)
            assert connection.query("SHOW work_mem") == [["4MB"]]
            connection.query("BEGIN")
            verify_hash_join_metrics(connection, query)
            connection.query("ROLLBACK")
            verify_hash_spill_cost(connection)
            verify_hash_rescans(server, connection)
            verify_hash_collisions_and_limit(server, connection, query)
            verify_spill_probe_filter(connection)
            verify_adaptive_full_join(server, connection)
            connection.query("BEGIN")
            connection.query("SET LOCAL work_mem = 64")
            assert connection.query("SHOW work_mem") == [["64kB"]]
            assert peak_temp_bytes(connection, query) > 0
            connection.query("ROLLBACK")
            assert connection.query("SHOW work_mem") == [["4MB"]]
            connection.query("BEGIN")
            connection.query("SET LOCAL work_mem = '128kB'")
            connection.query("SET work_mem = '256kB'")
            connection.query("COMMIT")
            assert connection.query("SHOW work_mem") == [["256kB"]]
            connection.query("SET work_mem = '64kB'")
            assert connection.query(
                "SELECT setting, unit FROM pg_settings WHERE name = 'work_mem'"
            ) == [["64", "kB"]]
            with contextlib.closing(fixture["Connection"](server.port)) as observer:
                assert observer.query("SHOW work_mem") == [["4MB"]]
            assert connection.query(query) == [["3000"]]
            verify_suspended_join(server, connection)
            verify_early_close(server, connection)
            verify_disconnect_cleanup(server)
            verify_spill_quota_cleanup(server, connection, query, Counter({("3000",): 1}))
            verify_spill_decode_failure(server, connection, query)
            verify_cancel_cleanup(server, query, ["3000"])
            verify_cancel_cleanup(
                server, "SELECT count(l.id), sum(r.id) FROM hash_left l JOIN hash_right r ON l.a = r.b",
                ["7200", str(6 * sum(range(1200)))],
            )
            verify_left_join(connection, "4MB", False)
            verify_left_join(connection, "64kB", True)
            verify_right_and_full_joins(connection)
            payload = "".join(random.Random(19).choices("0123456789abcdefghijklmnopqrstuvwxyz", k=100000))
            connection.query(f"UPDATE hash_right SET payload = '{payload}' WHERE id = 207")
            wide = query.replace("count(*)", "count(*), max(length(r.payload))")
            assert "Hash Inner Join" in explain_text(connection, "EXPLAIN " + wide)
            assert connection.query(wide) == [["3000", "100000"]]
            connection.query("RESET work_mem")
            assert connection.query("SHOW work_mem") == [["4MB"]]
            selective = (
                "SELECT r.id FROM hash_left l JOIN hash_right r ON l.a = r.b "
                "WHERE l.id = 7 ORDER BY r.id"
            )
            connection.query("CREATE INDEX hash_left_id ON hash_left(id)")
            connection.query("CREATE INDEX hash_right_key ON hash_right(b)")
            plan = explain_text(connection, "EXPLAIN " + selective)
            assert "Nested Loop" in plan and "Index Scan" in plan, plan
            assert connection.query(selective) == [[str(row)] for row in range(7, 1200, 200)]
            connection.query("DROP INDEX hash_left_id, hash_right_key")
        verify_crash_cleanup(server, query)
        verify_smaller_build_side(server)
        verify_width_aware_build_side(server)
    finally:
        server.stop()
        shutil.rmtree(server.root)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-bin", type=Path, help="run differential cases against these PostgreSQL binaries")
    main(parser.parse_args().reference_bin)
