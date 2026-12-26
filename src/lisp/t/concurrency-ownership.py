"""Check XID wait handoff against the local C server or a native test server."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
import json
from pathlib import Path
import runpy
import time

HERE = Path(__file__).resolve().parent
perf = runpy.run_path(str(HERE / "concurrency-performance.py"))
wait_for = runpy.run_path(str(HERE / "concurrent-index-ddl.py"))["wait_for"]
check = perf["check"]
TABLE = "p16_arbitration"


def conflict(case, commit):
    """Match the two orderings in the C INSERT ON CONFLICT isolation cases."""
    insert = f"INSERT INTO {TABLE} VALUES (1,20)"
    if case == "unique":
        return insert, "23505" if commit else "INSERT 0 1", 10 if commit else 20
    if case == "nothing":
        return (insert + " ON CONFLICT DO NOTHING", "INSERT 0 0" if commit else "INSERT 0 1",
                10 if commit else 20)
    if case == "upsert":
        return insert + " ON CONFLICT (id) DO UPDATE SET v=excluded.v", "INSERT 0 1", 20
    if case == "delete":
        return f"DELETE FROM {TABLE} WHERE id=1", "DELETE 1", None
    if case == "update":
        return f"UPDATE {TABLE} SET v=v+10 WHERE id=1", "UPDATE 1", 21 if commit else 20
    raise ValueError(case)


def waiting(observer, waiter, pending):
    rows = observer.query(f"SELECT wait_event_type,wait_event FROM pg_stat_activity "
                          f"WHERE pid={waiter.backend_pid}")
    if pending.done():
        raise AssertionError(("contender returned before release", pending.result(), rows))
    return rows == [["Lock", "transactionid"]]


def exercise(connections, case, outcome):
    winner, waiter, observer = connections
    commit = outcome == "commit"
    sql, tag, value = conflict(case, commit)
    observer.query(f"DELETE FROM {TABLE}")
    changing = case in ("update", "delete")
    if changing:
        observer.query(f"INSERT INTO {TABLE} VALUES (1,10)")
    winner.query("BEGIN")
    winner.query(f"UPDATE {TABLE} SET v=11 WHERE id=1" if changing else
                 f"INSERT INTO {TABLE} VALUES (1,10)")
    with ThreadPoolExecutor(max_workers=1) as pool:
        start = time.monotonic_ns()
        pending = pool.submit(waiter.observe, sql)
        try:
            wait_for("the contender's transaction ID wait", lambda: waiting(observer, waiter, pending))
            began = time.monotonic_ns()
            # This writer needs the very same index and heap. A leaked B-tree
            # writer lease or heap guard in the waiter would stop it.
            observer.query(f"INSERT INTO {TABLE} VALUES (2,30)")
            progress = time.monotonic_ns() - began
            check(observer.commands == ["INSERT 0 1"], observer.commands)
            # A commit can wake waiters on other XIDs. Allow the contender
            # to recheck the still-active transaction and resume its wait.
            wait_for("the contender to resume waiting", lambda: waiting(observer, waiter, pending))
            if outcome == "cancel":
                check(observer.query(f"SELECT pg_cancel_backend({waiter.backend_pid})") == [["t"]], case)
                check(pending.result(timeout=5) == ("error", "57014"), case)
                value, tag = (10 if changing else None), "57014"
        finally:
            winner.query("COMMIT" if commit else "ROLLBACK")
        result = pending.result(timeout=10)
        elapsed = time.monotonic_ns() - start
    expected = ("error", tag) if tag.isdecimal() else ("rows", [], [], [tag])
    check(result == expected, (case, outcome, expected, result))
    rows = waiter.query(f"SELECT id,v FROM {TABLE} ORDER BY id")
    wanted = ([["1", str(value)]] if value is not None else []) + [["2", "30"]]
    check(rows == wanted, (case, outcome, rows, wanted))
    # Reuse the former waiter's connection and the same index key.
    waiter.query(f"DELETE FROM {TABLE} WHERE id=1")
    waiter.query(f"INSERT INTO {TABLE} VALUES (1,99)")
    check(observer.query(f"SELECT v FROM {TABLE} WHERE id=1") == [["99"]], case)
    return dict(case=case, outcome=outcome, tag=tag, rows=rows,
                contender_ns=elapsed, progress_ns=progress)


def run(connections, server, cases):
    for db in connections:
        db.socket.settimeout(15)
    counters = perf["bench"]["matrix"]["RangeCounters"](server.control_socket) if server else None
    connections[0].query(f"CREATE TABLE {TABLE} (id int PRIMARY KEY, v int)")
    results = []
    try:
        for case in cases:
            for outcome in ("commit", "rollback", "cancel"):
                results.append(exercise(connections, case, outcome))
    except Exception as error:
        if counters:
            error.add_note(perf["owners"](counters))
        raise
    else:
        connections[0].query(f"DROP TABLE {TABLE}")
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--postgres-bin", type=Path)
    source.add_argument("--port", type=int, help="already running disposable native fixture")
    parser.add_argument("--kind", choices=("unique", "row"))
    args = parser.parse_args()
    cases = []
    if args.kind != "row":
        cases.extend(("unique", "nothing", "upsert"))
    if args.kind != "unique":
        cases.extend(("update", "delete"))
    if args.port:
        with ExitStack() as stack:
            connect = perf["reference"]["memory"]["MeasuredConnection"]
            dbs = [stack.enter_context(closing(connect(args.port, None))) for _ in range(3)]
            print(json.dumps(run(dbs, None, cases)))
        return
    with perf["reference"]["paired_servers"](args.postgres_bin, 1, 3) as engines:
        for connections, server in engines:
            results = run(connections, server, cases)
            print(json.dumps(dict(engine="lisp" if server else "c", conflicts=results)), flush=True)


if __name__ == "__main__":
    main()
