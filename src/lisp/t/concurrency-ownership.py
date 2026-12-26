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


PAGE_TABLE = "p16_page_claims"


def page_control(counters, form, marker):
    result = counters.control(form)
    check(f":{marker}" in result, (form, result))


def race_page_delete(connections, counters, case):
    """Stop Lisp after private preparation. On C order the same rival first."""
    writer, rival, observer = connections
    observer.query(f"TRUNCATE {PAGE_TABLE}")
    observer.query(f"INSERT INTO {PAGE_TABLE} SELECT i,i FROM generate_series(1,4096) s(i)")
    observer.query(f"VACUUM FREEZE {PAGE_TABLE}")
    other = TABLE if case == "separate" else PAGE_TABLE
    target = {"separate": 1, "shared-vm": 3000, "same-row": 1}.get(case, 2)
    held = case in ("claim", "rollback") or (case == "cancel" and not counters)
    claim = held and case != "rollback"
    sql = f"DELETE FROM {PAGE_TABLE} WHERE id=1"
    expected = "DELETE 0" if case == "same-row" else "DELETE 1"
    retries = int(case in ("same-page", "same-row", "rollback", "update-neighbor"))
    mode = case if case in ("separate", "shared-vm", "extension", "update-neighbor") else (
        "same" if retries else "unchanged")
    last = 8192 if case == "extension" else 4096

    with ThreadPoolExecutor(max_workers=1) as pool:
        if counters:
            page_control(counters, "(page-test-arm)", "ARMED")
        completed = False
        try:
            if counters:
                pending = pool.submit(writer.observe, sql)
                page_control(counters, "(and (sb-thread:wait-on-semaphore "
                             "(page-test-gate-entered *page-test-gate*) :timeout 5) :paused)", "PAUSED")
                if case == "shared-vm":
                    page_control(counters, "(page-test-map 0)", "VERIFIED")
            if held:
                rival.query("BEGIN")
            if claim:
                # ExecOnConflictUpdate locks the tuple even when WHERE rejects the update.
                rival.query(f"INSERT INTO {other} VALUES (1,0) ON CONFLICT(id) "
                            "DO UPDATE SET v=0 WHERE false")
                check(rival.commands == ["INSERT 0 0"], rival.commands)
            elif case == "update-neighbor":
                rival.query(f"UPDATE {other} SET v=-id WHERE id={target}")
                check(rival.commands == ["UPDATE 1"], rival.commands)
            elif case == "extension":
                rival.query(f"INSERT INTO {PAGE_TABLE} SELECT i,i FROM generate_series(4097,{last}) s(i)")
                check(rival.commands == ["INSERT 0 4096"], rival.commands)
            elif case != "cancel":
                rival.query(f"DELETE FROM {other} WHERE id={target}")
                check(rival.commands == ["DELETE 1"], rival.commands)
            if counters:
                check(not pending.done(), ("private edit escaped barrier", case))
                if case == "shared-vm":
                    page_control(counters, "(page-test-map 1)", "VERIFIED")
                if case == "cancel":
                    check(observer.query(f"SELECT pg_cancel_backend({writer.backend_pid})") == [["t"]], case)
                page_control(counters, f"(page-test-resume :{mode})", "RESUMED")
            else:
                pending = pool.submit(writer.observe, sql)
            if claim:
                wait_for("the row claim", lambda: waiting(observer, writer, pending))
                if counters:
                    page_control(counters, "(with-smgr-lock (when (null *pinned-page-locks*) :free))", "FREE")
                if case == "cancel":
                    check(observer.query(f"SELECT pg_cancel_backend({writer.backend_pid})") == [["t"]], case)
                    check(pending.result(timeout=5) == ("error", "57014"), case)
                rival.query("ROLLBACK")
                held = False
            result = pending.result(timeout=5)
            if case == "cancel":
                expected = "57014"
                check(result == ("error", expected), (case, result))
            else:
                check(result == ("rows", [], [], [expected]), (case, result))
                if counters and case == "shared-vm":
                    page_control(counters, "(page-test-map 2)", "VERIFIED")
            completed = True
        except Exception as error:
            if counters:
                error.add_note(counters.control("(page-test-owners)"))
            raise
        finally:
            if held:
                rival.query("ROLLBACK")
            if counters:
                page_control(counters, f"(page-test-finish {retries if completed else 'nil'})", "CLEAN")

    gone = set() if case == "cancel" else {1}
    if case in ("same-page", "shared-vm"):
        gone.add(target)

    def value(key):
        return str(-key if case == "update-neighbor" and key == target else key)

    rows = observer.query(f"SELECT id,v FROM {PAGE_TABLE} ORDER BY id")
    check(rows == [[str(i), value(i)] for i in range(1, last + 1) if i not in gone],
          (case, len(rows), rows[:5]))
    for key in (1, 2, 3000, last):
        check(writer.query(f"SELECT v FROM {PAGE_TABLE} WHERE id={key}") ==
              ([] if key in gone else [[value(key)]]), (case, key))
    if case == "separate":
        check(not observer.query(f"SELECT id FROM {TABLE} WHERE id=1"), case)
    return dict(case=case, tag=expected, rows=len(rows), removed=sorted(gone))


def page_races(connections, counters):
    if counters:
        source = json.dumps(str(HERE / "page-mutation-concurrency.lisp"))
        page_control(counters, f"(progn (load {source}) :loaded)", "LOADED")
    observer = connections[2]
    observer.query(f"DELETE FROM {TABLE}")
    observer.query(f"INSERT INTO {TABLE} VALUES (1,1)")
    observer.query(f"CREATE TABLE {PAGE_TABLE} (id int PRIMARY KEY, v int) "
                   "WITH (autovacuum_enabled=false)")
    cases = ("separate", "shared-vm", "extension", "same-page", "update-neighbor",
             "same-row", "rollback", "claim", "cancel")
    results = [race_page_delete(connections, counters, case) for case in cases]
    observer.query(f"DROP TABLE {PAGE_TABLE}")
    return results


def run(connections, control, cases):
    for db in connections:
        db.socket.settimeout(15)
    counters = perf["bench"]["matrix"]["RangeCounters"](control) if control else None
    connections[0].query(f"CREATE TABLE {TABLE} (id int PRIMARY KEY, v int)")
    results = []
    try:
        for case in cases:
            for outcome in ("commit", "rollback", "cancel"):
                results.append(exercise(connections, case, outcome))
        if "delete" in cases:
            results.extend(page_races(connections, counters))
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
    parser.add_argument("--control-port", type=int, help="native server control REPL on loopback")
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
            control = ("127.0.0.1", args.control_port) if args.control_port else None
            print(json.dumps(run(dbs, control, cases)))
        return
    with perf["reference"]["paired_servers"](args.postgres_bin, 1, 3) as engines:
        for connections, server in engines:
            results = run(connections, server.control_socket if server else None, cases)
            print(json.dumps(dict(engine="lisp" if server else "c", conflicts=results)), flush=True)


if __name__ == "__main__":
    main()
