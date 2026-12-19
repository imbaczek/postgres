"""Compare pg-lisp partial and expression index semantics with PostgreSQL C."""

import argparse
import concurrent.futures
import contextlib
import json
import runpy
import shutil
import time
from pathlib import Path


range_fixture = runpy.run_path(str(Path(__file__).with_name("btree-range.py")))
OwnedLisp, Connection = (range_fixture[key] for key in ("OwnedLisp", "Connection"))
from parking_wire import WireError, explain_text


def outcome(connection, statement):
    try:
        return connection.query(statement)
    except WireError as error:
        return error.sqlstate


def compare(peers, statement, expected):
    results = [outcome(peer, statement) for peer in peers]
    assert results == [expected, expected], (statement, results, expected)


def verify_definition_errors(peers):
    compare(peers, "CREATE TABLE expression_errors (id int, divisor int)", [])
    compare(peers, "INSERT INTO expression_errors VALUES (1,0),(2,2)", [])
    for statement, state in (
        ("CREATE INDEX invalid_expr ON expression_errors ((random()))", "42P17"),
        ("CREATE INDEX invalid_pred ON expression_errors (id) WHERE random() < 0.5", "42P17"),
        ("CREATE INDEX invalid_cast ON expression_errors ((CAST('invalid' AS integer)))", "22P02"),
        ("CREATE INDEX invalid_div ON expression_errors ((10 / divisor))", "22012"),
    ):
        compare(peers, statement, state)
    compare(peers, "SELECT relname FROM pg_class WHERE relname IN "
            "('invalid_expr','invalid_pred','invalid_cast','invalid_div') ORDER BY relname", [])
    compare(peers, "CREATE INDEX safe_div ON expression_errors ((10 / divisor)) WHERE divisor > 0", [])
    compare(peers, "UPDATE expression_errors SET divisor=0 WHERE id=2", [])
    compare(peers, "INSERT INTO expression_errors VALUES (3,0)", [])
    compare(peers, "SELECT id FROM expression_errors WHERE divisor > 0 AND 10/divisor = 5", [])


def verify_fixed_build(peers):
    compare(peers, "CREATE TABLE fixed_build (id int, k int, flag int)", [])
    compare(peers, "INSERT INTO fixed_build VALUES " +
            ",".join(f"({i},{-i},{i % 3})" for i in range(4000)), [])
    minimum = "'-2147483648'::int"
    compare(peers, f"INSERT INTO fixed_build VALUES (4000,{minimum},0),"
            "(4001,NULL,1),(4002,-7,NULL),(4003,-7,0)", [])
    compare(peers, "CREATE INDEX overflow_key ON fixed_build (abs(k))", "22003")
    compare(peers, "BEGIN", [])
    compare(peers, "SAVEPOINT before_minimum", [])
    compare(peers, f"INSERT INTO fixed_build VALUES (4004,{minimum},1)", [])
    compare(peers, "ROLLBACK TO before_minimum", [])
    compare(peers, "RELEASE SAVEPOINT before_minimum", [])
    compare(peers, "INSERT INTO fixed_build VALUES (4005,-7,1)", [])
    compare(peers, "CREATE INDEX fixed_key ON fixed_build (abs(k)) WHERE flag=1", [])
    compare(peers, "COMMIT", [])
    compare(peers, "ANALYZE fixed_build", [])
    verify_fixed_probes(peers)


def verify_fixed_probes(peers):
    query = "SELECT id FROM fixed_build WHERE flag=1 AND abs(k)=7"
    plan = explain_text(peers[0], "EXPLAIN " + query)
    assert "Index Scan using fixed_key" in plan, plan
    for peer in peers:
        assert sorted(int(row[0]) for row in peer.query(query)) == [7, 4005]


def verify_build_order(peers):
    # Cross multiple batches, then collide with a flushed or still pending key.
    compare(peers, "CREATE TABLE build_order (k int)", [])
    compare(peers, "INSERT INTO build_order VALUES " +
            ",".join(f"({i})" for i in range(600)), [])
    for duplicate in (10, 590):
        compare(peers, f"INSERT INTO build_order VALUES ({-duplicate})", [])
        compare(peers, "CREATE UNIQUE INDEX build_abs ON build_order (abs(k))", "23505")
        compare(peers, "DELETE FROM build_order WHERE k < 0", [])
    compare(peers, "INSERT INTO build_order VALUES (900),(700),(NULL),(NULL)", [])
    compare(peers, "ANALYZE build_order", [])
    compare(peers, "CREATE UNIQUE INDEX build_abs ON build_order (abs(k))", [])
    compare(peers, "CREATE TABLE build_groups (k int, id int)", [])
    compare(peers, "INSERT INTO build_groups VALUES " +
            ",".join(f"({i % 4},{i})" for i in range(1600)), [])
    # Include a distinct tail so the planner selects an ordered index scan.
    compare(peers, "INSERT INTO build_groups VALUES " +
            ",".join(f"({i},{i})" for i in range(1600, 5600)), [])
    compare(peers, "CREATE INDEX CONCURRENTLY build_groups_k ON build_groups(k)", [])
    compare(peers, "ANALYZE build_groups", [])
    verify_build_probes(peers)


def verify_build_probes(peers):
    for key in (0, 255, 256, 511, 512, 599, 700, 900):
        query = f"SELECT k FROM build_order WHERE abs(k)={key}"
        plan = explain_text(peers[0], "EXPLAIN " + query)
        assert "Index Scan using build_abs" in plan, plan
        compare(peers, query, [[str(key)]])
    compare(peers, "INSERT INTO build_order VALUES (-700)", "23505")
    for key in range(4):
        # Ask for index order and one extra row to catch duplicate TIDs.
        query = f"SELECT id FROM build_groups WHERE k={key} ORDER BY k LIMIT 401"
        plan = explain_text(peers[0], "EXPLAIN " + query)
        assert "Index Scan using build_groups_k" in plan, plan
        for peer in peers:
            ids = sorted(int(row[0]) for row in peer.query(query))
            assert ids == list(range(key, 1600, 4)), ids


def verify_sparse_writes(peers):
    compare(peers, "CREATE TABLE sparse_keys (id int PRIMARY KEY, k int, flag int)", [])
    compare(peers, "CREATE UNIQUE INDEX sparse_abs ON sparse_keys (abs(k)) WHERE flag=1", [])
    compare(peers, "CREATE INDEX sparse_other ON sparse_keys (k) WHERE flag=2", [])
    # Descending keys exercise individual uniqueness probes across several batches.
    values = ",".join(f"({i},{i-2000},{i % 3})" for i in range(1200))
    compare(peers, "INSERT INTO sparse_keys VALUES " + values, [])
    compare(peers, "INSERT INTO sparse_keys SELECT i, i, "
            "CASE WHEN i%3=0 THEN 0 WHEN i%3=1 THEN 1 ELSE 2 END "
            "FROM generate_series(3000,3099) AS g(i)", [])
    # The excluded minimum integer would overflow if key evaluation came first.
    compare(peers, "INSERT INTO sparse_keys VALUES (1300,-2147483648,0),"
            "(1301,-2147483648,NULL),(1302,NULL,1),(1303,NULL,1)", [])
    compare(peers, "INSERT INTO sparse_keys VALUES (1304,1999,0),(1305,1999,1),"
            "(1306,-2147483648,1)", "23505")
    compare(peers, "INSERT INTO sparse_keys VALUES (1304,42,1),(1305,-42,1)", "23505")
    compare(peers, "INSERT INTO sparse_keys VALUES (1304,42,1),(1305,-2147483648,1)", "22003")
    compare(peers, "UPDATE sparse_keys SET flag=flag+1 WHERE id<600", [])
    compare(peers, "ANALYZE sparse_keys", [])
    verify_sparse_probes(peers)


def verify_sparse_probes(peers):
    compare(peers, "SELECT count(*) FROM sparse_keys", [["1304"]])
    for i in (0, 1, 63, 64, 255, 256, 598, 599, 600, 601, 1198, 3001, 3002, 3097):
        key = i - 2000 if i < 1200 else i
        flag = i % 3 + int(i < 600)
        for name, condition, target in (("sparse_abs", f"abs(k)={abs(key)}", 1),
                                        ("sparse_other", f"k={key}", 2)):
            query = f"SELECT id FROM sparse_keys WHERE {condition} AND flag={target}"
            plan = explain_text(peers[0], "EXPLAIN " + query)
            assert f"Index Scan using {name}" in plan, plan
            compare(peers, query, [[str(i)]] if flag == target else [])


def verify_expression_widths(peers):
    compare(peers, "CREATE TABLE expr_width (id int, s smallint, w bigint, flag int)", [])
    for start in range(0, 4000, 500):
        compare(peers, "INSERT INTO expr_width VALUES " +
                ",".join(f"({i},{-i},{-i},{i % 3})" for i in range(start, start + 500)), [])
    compare(peers, "CREATE INDEX expr_small ON expr_width (abs(s))", [])
    compare(peers, "CREATE INDEX expr_wide ON expr_width (abs(w)) WHERE flag=1", [])
    compare(peers, "ANALYZE expr_width", [])
    verify_expression_width_probes(peers)


def verify_expression_width_probes(peers):
    query = "SELECT id FROM expr_width WHERE "
    for name, condition in (("expr_small", "abs(s)=7"), ("expr_small", "7::bigint=abs(s)"),
                            ("expr_wide", "flag=1 AND abs(w)=7"),
                            ("expr_wide", "7::bigint=abs(w) AND flag=1")):
        plan = explain_text(peers[0], "EXPLAIN " + query + condition)
        assert f"Index Scan using {name}" in plan, plan
        compare(peers, query + condition, [["7"]])
    compare(peers, query + "abs(s)=65543", [])
    compare(peers, query + "abs(s)=65543::smallint", "22003")
    compare(peers, query + "abs(w)=8", [["8"]])


def verify_probe_width(peers):
    compare(peers, "CREATE TABLE probe_width (k int PRIMARY KEY)", [])
    compare(peers, "INSERT INTO probe_width VALUES (32768)," +
            ",".join(f"({i})" for i in range(500)), [])
    compare(peers, "ANALYZE probe_width", [])
    query = "SELECT k FROM probe_width WHERE "
    assert "Index Scan" in explain_text(peers[0], "EXPLAIN " + query + "k = 7")
    compare(peers, query + "k = 7", [["7"]])
    compare(peers, query + "k = 4294967303", [])  # Same low 32 bits as 7.
    overflow = "k = -('-32768'::smallint)"
    compare(peers, query + overflow, "22003")
    compare(peers, query + "false AND " + overflow, [])


def verify_maintenance(peers):
    compare(peers, "CREATE TABLE expression_rows (id int, label text, flag int)", [])
    compare(peers, "INSERT INTO expression_rows VALUES "
            "(1,'Alpha',1),(2,'ALPHA',0),(3,'Beta',NULL),(4,NULL,1),(5,NULL,0)", [])
    ddl = "CREATE UNIQUE INDEX expression_lookup ON expression_rows (lower(label)) WHERE flag > 0"
    compare(peers, ddl, [])
    for statement, expected in (
        ("INSERT INTO expression_rows VALUES (6,'aLpHa',1)", "23505"),
        ("INSERT INTO expression_rows VALUES (6,'aLpHa',1) ON CONFLICT DO NOTHING", []),
        ("INSERT INTO expression_rows VALUES (6,'aLpHa',1) ON CONFLICT (lower(label)) DO NOTHING", "42P10"),
        ("UPDATE expression_rows SET flag=1 WHERE id=2", "23505"),
        ("UPDATE expression_rows SET label='Other' WHERE id=2", []),
        ("UPDATE expression_rows SET flag=0 WHERE id=1", []),
        ("UPDATE expression_rows SET flag=1 WHERE id=2", []),
        ("UPDATE expression_rows SET label='Gamma' WHERE id=2", []),
        ("UPDATE expression_rows SET flag=1 WHERE id=3", []),
        ("INSERT INTO expression_rows VALUES (6,'gAmMa',1)", "23505"),
        ("INSERT INTO expression_rows VALUES (6,NULL,1)", []),
        ("BEGIN", []),
        ("UPDATE expression_rows SET label='Temp' WHERE id=2", []),
        ("INSERT INTO expression_rows VALUES (7,'Gamma',1)", []),
        ("ROLLBACK", []),
        ("INSERT INTO expression_rows VALUES (7,'Gamma',1)", "23505"),
        ("DELETE FROM expression_rows WHERE id=3", []),
        ("VACUUM expression_rows", []),
        ("INSERT INTO expression_rows VALUES (8,'BETA',1)", []),
    ):
        compare(peers, statement, expected)
    for expression, expected in (
        ("lower(label) = 'gamma' AND flag > 0", [["2"]]),
        ("lower(label) = 'gamma' AND flag >= 1", [["2"]]),
        ("lower(label) = 'beta' AND (flag > 0 OR flag IS NULL)", [["8"]]),
        ("lower(label) IS NULL AND flag > 0", [["4"], ["6"]]),
        ("lower(label) = 'alpha'", [["1"]]),
        ("lower(label || '') = 'gamma' AND flag > 0", [["2"]]),
    ):
        compare(peers, "SELECT id FROM expression_rows WHERE " + expression + " ORDER BY id", expected)


def verify_copy_and_null_uniqueness(peers):
    compare(peers, "CREATE TABLE expression_copy (id int, label text, flag int)", [])
    compare(peers, "INSERT INTO expression_copy SELECT * FROM expression_rows WHERE id <> 6", [])
    compare(peers, "CREATE UNIQUE INDEX copied_expression ON expression_copy ((lower(CAST(label AS text)))) "
            "NULLS NOT DISTINCT WHERE flag > 0", [])
    compare(peers, "INSERT INTO expression_copy VALUES (12,NULL,1)", "23505")
    compare(peers, "INSERT INTO expression_copy VALUES (12,NULL,NULL)", [])
    compare(peers, "INSERT INTO expression_copy VALUES (13,'gamma',1)", "23505")
    compare(peers, "SELECT id FROM expression_copy WHERE lower(CAST(label AS text))='gamma' "
            "AND flag > 0 ORDER BY id", [["2"]])


def verify_unique_waits(peers):
    for observer in peers:
        port = observer.socket.getpeername()[1]
        with contextlib.closing(Connection(port)) as blocker, contextlib.closing(Connection(port)) as contender:
            contender.query("SET statement_timeout = '10s'")
            for action, expected in (("COMMIT", "23505"), ("ROLLBACK", [])):
                label = "conflict_" + action.lower()
                blocker.query("BEGIN")
                blocker.query(f"INSERT INTO expression_rows VALUES (20,'{label}',1)")
                with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                    pending = pool.submit(
                        outcome, contender, f"INSERT INTO expression_rows VALUES (21,'{label}',1)"
                    )
                    try:
                        deadline = time.monotonic() + 5
                        while observer.query(
                            f"SELECT wait_event_type FROM pg_stat_activity WHERE pid={contender.backend_pid}"
                        ) != [["Lock"]]:
                            assert not pending.done() and time.monotonic() < deadline, action
                            time.sleep(0.005)
                        # Predicate-false rows do not compete for the same arbiter.
                        observer.query(f"INSERT INTO expression_rows VALUES (22,'{label}',0)")
                        blocker.query(action)
                    finally:
                        blocker.query("ROLLBACK")
                    assert pending.result(timeout=10) == expected, action
    compare(peers, "SELECT id FROM expression_rows WHERE lower(label)='conflict_commit' ORDER BY id",
            [["20"], ["22"]])
    compare(peers, "SELECT id FROM expression_rows WHERE lower(label)='conflict_rollback' ORDER BY id",
            [["21"], ["22"]])


def verify_restored_indexes(peers):
    compare(peers, "SELECT indkey, indnkeyatts, indisvalid, indisunique FROM pg_index "
            "WHERE indexrelid = (SELECT oid FROM pg_class WHERE relname='copied_expression')",
            [["0", "1", "t", "t"]])
    compare(peers, "SELECT relname FROM pg_class WHERE relname='aborted_expression'", [])
    compare(peers, "SELECT id FROM expression_copy WHERE lower(CAST(label AS text))='gamma' "
            "AND flag > 0 ORDER BY id", [["2"]])
    compare(peers, "INSERT INTO expression_copy VALUES (23,NULL,1)", "23505")
    compare(peers, "INSERT INTO expression_rows VALUES (23,'CONFLICT_COMMIT',1)", "23505")


def verify_temporal_acceptance(peers):
    compare(peers, "CREATE TABLE events (id int, tenant_id int, created_at timestamp, "
            "zoned_at timestamptz, status text)", [])
    for start in range(0, 1200, 200):
        rows = ",".join(
            f"({i},{42 if i == 42 else 17},'2026-11-26 15:00:00',"
            "'2026-11-26 15:00:00+00','active')" for i in range(start, start + 200)
        )
        compare(peers, "INSERT INTO events VALUES " + rows, [])
    compare(peers, "CREATE INDEX active_tenant_bucket ON events (tenant_id, (created_at::date)) "
            "WHERE status = 'active'", [])
    compare(peers, "CREATE INDEX zoned_bucket ON events ((zoned_at::date))", "42P17")
    compare(peers, "ANALYZE events", [])
    query = ("SELECT id FROM events WHERE status = 'active' AND tenant_id = 42 "
             "AND created_at::date = '2026-11-26'::date")
    plan = explain_text(peers[0], "EXPLAIN " + query)
    assert "Index Scan using active_tenant_bucket" in plan, plan
    node = json.loads(peers[0].query("EXPLAIN (FORMAT JSON) " + query)[0][0])[0]["Plan"]
    while node["Node Type"] != "Index Scan":
        [node] = node["Plans"]
    assert node["Plan Rows"] <= 4, node
    compare(peers, query, [["42"]])
    compare(peers, "UPDATE events SET status='inactive' WHERE id=42", [])
    compare(peers, query, [])
    compare(peers, "UPDATE events SET status='active', created_at='2026-11-27 00:00:00' WHERE id=42", [])
    compare(peers, query, [])
    compare(peers, query.replace("'2026-11-26'::date", "'2026-11-27'::date"), [["42"]])


def main(reference_bin):
    server = OwnedLisp()
    try:
        server.start()
        with range_fixture["reference_server"](reference_bin) as c:
            with contextlib.closing(Connection(server.port)) as native:
                peers = (native, c)
                verify_definition_errors(peers)
                verify_fixed_build(peers)
                verify_build_order(peers)
                verify_sparse_writes(peers)
                verify_probe_width(peers)
                verify_expression_widths(peers)
                verify_maintenance(peers)
                verify_copy_and_null_uniqueness(peers)
                verify_unique_waits(peers)
                verify_temporal_acceptance(peers)
                compare(peers, "BEGIN", [])
                compare(peers, "CREATE INDEX aborted_expression ON expression_rows ((id + 1)) WHERE flag > 0", [])
                compare(peers, "ROLLBACK", [])
            server.stop(immediate=True)
            server.start()
            with contextlib.closing(Connection(server.port)) as native:
                verify_restored_indexes((native, c))
                verify_fixed_probes((native, c))
                verify_expression_width_probes((native, c))
                verify_build_probes((native, c))
                verify_sparse_probes((native, c))
        print("P04 index DDL and DML matched PostgreSQL C")
    finally:
        server.stop()
        shutil.rmtree(server.root)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-bin", type=Path, required=True)
    main(parser.parse_args().reference_bin)
