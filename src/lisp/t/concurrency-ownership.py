"""Compare ownership handoffs against PostgreSQL and exercise native lifecycle barriers."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing, contextmanager
import json
from pathlib import Path
import random
import runpy
import string
import time

HERE = Path(__file__).resolve().parent
perf = runpy.run_path(str(HERE / "concurrency-performance.py"))
ddl = runpy.run_path(str(HERE / "concurrent-index-ddl.py"))
from control_client import control_on_error

wait_for = ddl["wait_for"]
check = perf["check"]
ranges = perf["bench"]["matrix"]["matrix"]
explain_text = ranges["explain_text"]
range_probe = ranges["range_probe"]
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
            delete_pids = [writer.backend_pid]
            if not claim and case not in ("update-neighbor", "extension", "cancel"):
                delete_pids.append(rival.backend_pid)
            pids = " ".join(map(str, delete_pids))
            page_control(counters, f"(page-test-arm {pids})", "ARMED")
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
            perf["note_owners"](error, counters, "(page-test-owners)")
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


@contextmanager
def paused_writer(pool, writer, counters, table, phase, sql):
    """Stop Lisp before WAL. On C run the first statement in its open XID."""
    if counters:
        page_control(counters, f'(dml-test-arm {writer.backend_pid} "{table}" :{phase})', "ARMED")
    completed = False
    try:
        pending = pool.submit(writer.observe if phase == "cancel" else writer.query, sql)
        if counters:
            page_control(counters, "(dml-test-await-pause)", "PAUSED")
        elif phase != "cancel":
            pending.result(timeout=5)
        yield pending
        check(not counters or not pending.done(), ("writer escaped barrier", phase))
        completed = True
    except Exception as error:
        perf["note_owners"](error, counters, "(page-test-owners)")
        raise
    finally:
        if counters:
            page_control(counters, f"(dml-test-release {'nil' if completed else 't'})", "RELEASED")
    result = pending.result(timeout=5)
    if phase == "cancel":
        check(result == ("error", "57014"), result)


def verify_dml_pages(counters):
    if counters:
        page_control(counters, "(with-smgr-lock (when (null *pinned-page-locks*) :free))", "FREE")


def parallel_indexed_writes(connections, counters, phase):
    """Check both indexes and the complete row while another writer is stopped."""
    writer, rival, observer = connections
    tables = ("p16_dml_left", "p16_dml_right")
    # Keep external values incompressible and distinct across both TOAST indexes.
    rng = random.Random(1604)
    payloads = ["".join(rng.choices(string.ascii_letters, k=10631)) if phase == "toast" else str(i)
                for i in range(4)]
    for i, table in enumerate(tables):
        observer.query(f"CREATE TABLE {table} (id int PRIMARY KEY, v int UNIQUE, payload text)")
        observer.query(f"INSERT INTO {table} VALUES (1,11,'{payloads[i]}')")

    def statement(i):
        table = tables[i]
        if phase == "insert":
            return f"INSERT INTO {table} VALUES (2,22,'{payloads[i+2]}') RETURNING id"
        return f"UPDATE {table} SET v=22,payload='{payloads[i+2]}' WHERE id=1 RETURNING id"

    def verify(i):
        table = tables[i]
        row = ["2" if phase == "insert" else "1", "22", payloads[i+2]]
        expected = ([["1", "11", payloads[i]]] if phase == "insert" else []) + [row]
        check(observer.query(f"SELECT * FROM {table} ORDER BY id") == expected, (phase, table))
        for predicate in (f"id={row[0]}", "v=22"):
            check(observer.query(f"SELECT * FROM {table} WHERE {predicate}") == [row],
                  (phase, table, predicate))
        check(observer.query(f"SELECT * FROM {table} WHERE v=11") == expected[:-1], (phase, table))
        # Small heaps can legitimately use sequential plans for both probes.
        # Each insertion below must find the new TID in a different index.
        for key in (f"{row[0]},33", "3,22"):
            result = observer.observe(f"INSERT INTO {table} VALUES ({key},'duplicate')")
            check(result == ("error", "23505"), (phase, table, key, result))

    tag = "INSERT 0 1" if phase == "insert" else "UPDATE 1"
    writer.query("BEGIN")
    with ThreadPoolExecutor(max_workers=1) as pool:
        with paused_writer(pool, writer, counters, tables[0], phase, statement(0)):
            rival.query(statement(1))
            check(rival.commands == [tag], (phase, rival.commands))
            verify(1)
    check(writer.commands == [tag], (phase, writer.commands))
    writer.query("COMMIT")
    verify_dml_pages(counters)
    verify(0)
    for table in tables:
        observer.query(f"DROP TABLE {table}")
    return dict(case=f"parallel-{phase}", tag=tag, bytes=len(payloads[2]))


def shared_heap_writers(connections, counters, phase, commit=True):
    """Exercise disjoint blocks, append, undo and claim versus a scalar xmax."""
    writer, rival, observer = connections
    table = "p16_dml_shared"
    indexed = phase == "claim"
    vacuum = phase == "vacuum"
    n = {"disjoint": 4096, "vacuum": 4096, "extension": 0, "claim": 2, "undo": 3}[phase]
    observer.query(f"CREATE TABLE {table} (id int {'PRIMARY KEY' if indexed else ''}, v int) "
                   "WITH (autovacuum_enabled=false)")
    if n:
        observer.query(f"INSERT INTO {table} SELECT i,i FROM generate_series(1,{n}) s(i)")
    if not vacuum:
        writer.query("BEGIN")
    sql = f"DELETE FROM {table} WHERE id=1 RETURNING id"
    # Pair a batchable projection with a scalar DELETE on a different page.
    # Both must reach installation under their own content locks.
    other = (f"DELETE FROM {table} WHERE id={n} RETURNING id + 0" if phase == "disjoint"
             else f"DELETE FROM {table} WHERE id=2 RETURNING id")
    tag = rival_tag = "DELETE 1"
    expected = [[str(i), str(i)] for i in range(2, n)]
    if vacuum:
        observer.query(sql)
        sql, tag = f"VACUUM FREEZE {table}", "VACUUM"
        expected = expected[1:]
    elif phase == "extension":
        sql = f"INSERT INTO {table} VALUES (1,1)"
        other = f"INSERT INTO {table} VALUES (2,2)"
        tag = rival_tag = "INSERT 0 1"
        expected = [["1", "1"], ["2", "2"]]
    elif phase == "undo":
        writer.query("SAVEPOINT keep")
        writer.query(sql)
        sql, tag = "ROLLBACK TO keep", "ROLLBACK"
        expected = [["1", "1"], ["3", "3"]]
    elif indexed:
        other = f"INSERT INTO {table} VALUES (1,11) ON CONFLICT(id) DO UPDATE SET v=12"
        rival_tag = "INSERT 0 1"
        expected = [["1", "11" if commit else "12"], ["2", "2"]]

    with ThreadPoolExecutor(max_workers=2) as pool:
        with paused_writer(pool, writer, counters, table, phase, sql):
            pending = pool.submit(rival.query, other)
            if phase == "disjoint":
                check(pending.result(timeout=5) == [[str(n)]], phase)
            elif counters:
                def queued():
                    if pending.done():
                        raise AssertionError(("rival escaped mutex", phase, pending.result()))
                    return ":QUEUED" in counters.control(f"(dml-test-waiter {rival.backend_pid})")
                wait_for(f"{phase} content owner", queued)
            # Require a full commit while the first writer owns the mutex.
            if vacuum:
                check(observer.query(f"DELETE FROM {table} WHERE id={n} RETURNING id") == [[str(n)]], phase)
            else:
                observer.query(f"INSERT INTO {TABLE} VALUES (41,1)")
                check(observer.query(f"SELECT v FROM {TABLE} WHERE id=41") == [["1"]], phase)
                observer.query(f"DELETE FROM {TABLE} WHERE id=41")
        try:
            check(writer.commands == [tag], (phase, writer.commands))
            if indexed:
                wait_for("the claimed TID's transaction", lambda: waiting(observer, rival, pending))
                verify_dml_pages(counters)
            else:
                pending.result(timeout=5)
        finally:
            if not vacuum:
                writer.query("COMMIT" if commit else "ROLLBACK")
        pending.result(timeout=5)
    check(rival.commands == [rival_tag], (phase, rival.commands))
    verify_dml_pages(counters)
    rows = observer.query(f"SELECT id,v FROM {table} ORDER BY id")
    check(rows == expected, (phase, len(rows), rows[:5]))
    if indexed:
        check(observer.query(f"SELECT id,v FROM {table} WHERE id=1") == expected[:1], phase)
    if counters and vacuum:
        node = int(observer.query(f"SELECT relfilenode FROM pg_class WHERE relname='{table}'")[0][0])
        page_control(counters, f"(and (zerop (visibilitymap-status {node} 0)) :cleared)", "CLEARED")
    observer.query(f"DROP TABLE {table}")
    return dict(case=f"held-{phase}", outcome="commit" if commit else "rollback",
                tag=tag, rival=rival_tag, rows=len(rows), first=rows[0])


def cancelled_private_edit(connections, counters):
    """Rollback must preserve an UPDATE that committed after a canceled DELETE."""
    writer, rival, observer = connections
    table = "p16_cancelled_edit"
    observer.query(f"CREATE TABLE {table} (id int PRIMARY KEY, v int)")
    observer.query(f"INSERT INTO {table} VALUES (1,1)")
    writer.query("BEGIN")
    writer.query("SAVEPOINT keep")
    update = f"UPDATE {table} SET v=2 WHERE id=1"
    if not counters:
        rival.query("BEGIN")
        rival.query(update)
    with ThreadPoolExecutor(max_workers=1) as pool:
        with paused_writer(pool, writer, counters, table, "cancel",
                           f"DELETE FROM {table} WHERE id=1 RETURNING id") as pending:
            if not counters:
                wait_for("the C updater", lambda: waiting(observer, writer, pending))
            check(observer.query(f"SELECT pg_cancel_backend({writer.backend_pid})") == [["t"]], table)
    rival.query(update if counters else "COMMIT")
    writer.query("ROLLBACK TO keep")
    writer.query("COMMIT")
    verify_dml_pages(counters)
    rows = observer.query(f"SELECT id,v FROM {table} ORDER BY id")
    check(rows == [["1", "2"]], rows)
    check(observer.query(f"SELECT v FROM {table} WHERE id=1") == [["2"]], table)
    observer.query(f"DROP TABLE {table}")
    return dict(case="private-edit-cancel", tag="57014", rows=rows)


def dml_races(connections, counters):
    results = [parallel_indexed_writes(connections, counters, phase)
               for phase in ("insert", "update", "toast")]
    results.extend(shared_heap_writers(connections, counters, phase)
                   for phase in ("disjoint", "extension", "undo", "claim"))
    results.append(shared_heap_writers(connections, counters, "claim", commit=False))
    results.append(cancelled_private_edit(connections, counters))
    return results


RANGE_TABLE = "p16_range"
RANGE_INDEX = "p16_range_ix"


def setup_range(db, postings=False):
    db.query(f"CREATE TABLE {RANGE_TABLE} (tenant int,id int,mark int) WITH (autovacuum_enabled=false)")
    if postings:
        values = ",".join(f"(0,{i},{i * 10000 + j})" for j in range(120) for i in (398, 400))
    else:
        values = ",".join(f"(0,{i},{i * 10000})" for i in range(2, 401, 2)) + ",(0,null,-1),(1,9,-2)"
    db.query(f"INSERT INTO {RANGE_TABLE} VALUES " + values)
    db.query(f"CREATE INDEX {RANGE_INDEX} ON {RANGE_TABLE}(tenant,id)")
    db.query(f"ANALYZE {RANGE_TABLE}")
    if not postings:
        # Keep stale TIDs in the initial leaf until the reader stops.
        db.query(f"DELETE FROM {RANGE_TABLE} WHERE id>=10 AND id<=256")


def ordered_range(direction, limit=100):
    bounds = "id>=2 AND id<402" if direction == "ASC" else "id>0 AND id<=400"
    return f"SELECT mark FROM {RANGE_TABLE} WHERE tenant=0 AND {bounds} ORDER BY id {direction} LIMIT {limit}"


def check_range_plan(db, query):
    plan = explain_text(db, "EXPLAIN " + query)
    check([line.strip().split()[0] for line in plan.splitlines()] == ["Limit", "Project", "Filter", "Index"]
            and f"Index Scan using {RANGE_INDEX} on {RANGE_TABLE}" in plan, plan)


def check_c_range_plan(db, statement, *, cursor):
    """Match the cursor plan itself. A sorted bitmap result cannot exercise suspended index traversal."""
    plan = explain_text(db, "EXPLAIN (COSTS OFF) " + statement)
    index = f"using {RANGE_INDEX} on {RANGE_TABLE}"
    ordered = f"Index Scan {index}" in plan or f"Index Scan Backward {index}" in plan
    if cursor:
        check(ordered and "Sort" not in plan, plan)
    else:
        check(ordered or f"Bitmap Index Scan on {RANGE_INDEX}" in plan, plan)


def heap_order(db):
    sql = f"SELECT mark FROM {RANGE_TABLE} WHERE tenant+0=0 AND id+0>=2 AND id+0<=400 ORDER BY id+0,mark"
    check("Seq Scan" in explain_text(db, "EXPLAIN " + sql), sql)
    return [int(row[0]) for row in db.query(sql)]


def check_bag(rows, wanted, direction):
    # Equal keys can have a different TID order after a split.
    marks = [int(row[0]) for row in rows]
    keys = [value // 10000 for value in marks]
    check(sorted(marks) == wanted and keys == sorted(keys, reverse=direction == "DESC"),
            (direction, len(marks), len(wanted), marks[:6], marks[-6:]))


def split_range(writer, counters, edge):
    def layout(phase):
        if counters:
            page_control(counters, f"(range-test-layout :{phase} {edge})", "VERIFIED")

    layout("before")
    writer.query(f"DELETE FROM {RANGE_TABLE} WHERE id=270")
    writer.query(f"UPDATE {RANGE_TABLE} SET id=281, mark=2810000 WHERE id=280")
    writer.query(f"VACUUM {RANGE_TABLE}")
    layout("vacuum")
    writer.query(f"INSERT INTO {RANGE_TABLE} VALUES (0,11,110000)")
    values = ",".join(f"(0,{edge},{edge * 10000 + i})" for i in range(1, 1801))
    writer.query(f"INSERT INTO {RANGE_TABLE} VALUES " + values + ",(0,402,4020000),(0,0,0)")
    layout("after")


@contextmanager
def paused_reader(counters, future):
    """Keep the original reader or DDL failure if the control service is also lost."""
    release = "(range-test-release)"
    try:
        page_control(counters, "(range-test-await)", "PAUSED")
        yield
    except BaseException as error:
        if not future.done():
            control_on_error(error, counters, release)
        raise
    else:
        if not future.done():
            page_control(counters, release, "RELEASED")


def paused_query(reader, counters, sql, mutate):
    if not counters:
        reader.query("BEGIN")
        try:
            declare = "DECLARE p16_scan NO SCROLL CURSOR FOR " + sql
            check_c_range_plan(reader, declare, cursor=True)
            reader.query(declare)
            first = reader.query("FETCH 4 FROM p16_scan")
            check(len(first) == 4, first)
            mutate()
            return first + reader.query("FETCH ALL FROM p16_scan")
        finally:
            reader.query("ROLLBACK")
    check_range_plan(reader, sql)
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(reader.query, sql)
        with paused_reader(counters, pending):
            mutate()
            check(not pending.done(), "reader escaped before writer commit")
        return pending.result(timeout=10)


def split_case(connections, counters, direction):
    reader, writer, observer = connections
    setup_range(observer)
    edge = 400 if direction == "ASC" else 2
    before = heap_order(observer)
    check(len(before) == 76, len(before))
    with range_probe(counters, reader, 4) as observed:
        rows = paused_query(reader, counters, ordered_range(direction), lambda: split_range(writer, counters, edge))
    check_bag(rows, before, direction)
    if counters:
        check(observed == dict(opened=1, pulls=2000, private=199, refills=1, restored=0), observed)

    after = sorted([value for value in before if value not in (2700000, 2800000)]
                   + [2810000, 110000] + [edge * 10000 + i for i in range(1, 1801)])
    check(heap_order(observer) == after, "heap after committed split")
    observer.query(f"ANALYZE {RANGE_TABLE}")
    refreshed = []
    for order in ("ASC", "DESC"):
        sql = ordered_range(order, 2400)
        if counters:
            check_range_plan(reader, sql)
        with range_probe(counters, reader) as stats:
            check_bag(reader.query(sql), after, order)
        if counters:
            check(stats["opened"] == 1 and stats["pulls"] >= len(after), stats)
        refreshed.append(stats)
    observer.query(f"DROP TABLE {RANGE_TABLE}")
    return dict(case="split-" + direction, original=len(before), committed=len(after),
                observed=observed, refreshed=refreshed)


def posting_case(connections, counters, direction, remove_edge=False):
    """Stop four TIDs into one posting. Its neighbor is the restart key."""
    reader, writer, observer = connections
    setup_range(observer, postings=True)
    edge = 400 if direction == "ASC" else 398
    if remove_edge:
        observer.query(f"DELETE FROM {RANGE_TABLE} WHERE id={edge}")
    before = heap_order(observer)

    def mutate():
        if counters:
            page_control(counters, f"(range-test-layout :postings {edge})", "VERIFIED")
        if remove_edge:
            writer.query(f"VACUUM {RANGE_TABLE}")
            writer.query(f"INSERT INTO {RANGE_TABLE} VALUES (0,401,4010000)")
        else:
            values = ",".join(f"(0,{edge},{edge * 10000 + i})" for i in range(120, 1920))
            writer.query(f"INSERT INTO {RANGE_TABLE} VALUES " + values)
        if counters:
            phase = "gap" if remove_edge else "split"
            page_control(counters, f"(range-test-layout :{phase} {edge})", "VERIFIED")

    with range_probe(counters, reader, 4) as observed:
        rows = paused_query(reader, counters, ordered_range(direction, 241), mutate)
    check_bag(rows, before, direction)
    if counters:
        check(observed == dict(opened=1, pulls=121 if remove_edge else 2040, private=120, refills=1, restored=0),
              observed)
    after = before if remove_edge else sorted(before + [edge * 10000 + i for i in range(120, 1920)])
    check(heap_order(observer) == after, "heap after posting change")
    if remove_edge:
        check(observer.query(f"SELECT mark FROM {RANGE_TABLE} WHERE id=401") == [["4010000"]], edge)
    observer.query(f"DROP TABLE {RANGE_TABLE}")
    return dict(case="missing-edge" if remove_edge else "posting-" + direction,
                original=len(before), committed=len(after) + int(remove_edge), observed=observed)


def wait_for_range_refill(reader, observer):
    wait_for("the reader to queue for B-tree refill",
             lambda: observer.query("SELECT wait_event_type,wait_event FROM pg_stat_activity "
                                    f"WHERE pid={reader.backend_pid}") ==
             [["LWLock", "BtreeRelation"]])


def cancelled_range(connections, counters, queued):
    """Cancel during a private prefix or while a known writer prevents refill."""
    reader, writer, observer = connections
    setup_range(observer)
    observer.query(f"CREATE UNIQUE INDEX p16_mark ON {RANGE_TABLE}(mark)")
    query = ordered_range("ASC")
    check_range_plan(reader, query)

    def cancel():
        check(observer.query(f"SELECT pg_cancel_backend({reader.backend_pid})") == [["t"]], queued)
        check(pending.result(timeout=5) == ("error", "57014"), queued)

    with range_probe(counters, reader, 4) as observed, ThreadPoolExecutor(max_workers=2) as pool:
        pending = pool.submit(reader.observe, query)
        with paused_reader(counters, pending):
            if queued:
                sql = f"INSERT INTO {RANGE_TABLE} VALUES (0,404,4040000)"
                with paused_writer(pool, writer, counters, RANGE_TABLE, "insert", sql):
                    page_control(counters, "(range-test-release)", "RELEASED")
                    wait_for_range_refill(reader, observer)
                    cancel()
            else:
                cancel()
    check(observed["opened"] == 1 and observed["refills"] == int(queued) and not observed["restored"], observed)
    check(observed["private"] == (199 if queued else 4), observed)
    reader.query(f"INSERT INTO {RANGE_TABLE} VALUES (0,11,110000)")
    check_bag(reader.query(query), heap_order(observer), "ASC")
    observer.query(f"DROP TABLE {RANGE_TABLE}")
    return dict(case="cancel-refill" if queued else "cancel-prefix", tag="57014", observed=observed)


def range_admission(reader, counters):
    """The same SQL under an unbounded Execute must keep ordinary portal ownership."""
    setup_range(reader)
    query = ordered_range("ASC", 4)
    check_range_plan(reader, query)
    expected = [[str(i * 10000)] for i in (2, 4, 6, 8)]
    with range_probe(counters, reader) as short:
        check(reader.query(query) == expected, query)
    check(short == dict(opened=1, pulls=4, private=4, refills=0, restored=0), short)
    with range_probe(counters, reader) as excluded:
        for other in (query.replace("mark", "mark+0"), query.replace("id ASC", "id+0 ASC"),
                      f"WITH earlier AS ({query}) SELECT * FROM earlier"):
            check(reader.query(other) == expected, other)
        both = query.replace("SELECT mark", "SELECT id,mark")
        check(reader.query(both) == [[str(i), str(i * 10000)] for i in (2, 4, 6, 8)], both)
        point = query.replace("id>=2 AND id<402", "id=4")
        check(reader.query(point) == expected[1:2], point)
        check("Index Scan" in explain_text(reader, "EXPLAIN ANALYZE " + query), query)
        reader.send(b"P", b"\0" + query.encode() + bytes(3))
        reader.send(b"B", bytes(8))
        reader.send(b"E", bytes(5))
        reader.send(b"S", b"")
        frames = ddl["utility_frames"](reader)
        check([kind for kind, _ in frames] == [b"1", b"2"] + [b"D"] * 4 + [b"C", b"Z"], frames)
        check([reader.data_row(body) for kind, body in frames if kind == b"D"] == expected, frames)
    check(excluded["opened"] == 0, excluded)
    reader.query(f"DROP TABLE {RANGE_TABLE}")
    return dict(case="range-admission", limit=short, excluded=excluded)


def queued_range(connections, counters, query, changed, cancel=False):
    """Force one condition wait, then finish the scan or cancel with its replacement lease held."""
    reader, writer, observer = connections
    with range_probe(counters, reader, 4) as queued, ThreadPoolExecutor(max_workers=2) as pool:
        pending = pool.submit(reader.observe if cancel else reader.query, query)
        with paused_reader(counters, pending):
            if changed:
                sql = f"INSERT INTO {RANGE_TABLE} VALUES (0,4001,0,12001)"
                with paused_writer(pool, writer, counters, RANGE_TABLE, "insert", sql):
                    page_control(counters, "(range-test-release)", "RELEASED")
                    wait_for_range_refill(reader, observer)
            elif cancel:
                page_control(counters, "(range-test-unchanged-writer t)", "QUEUED")
                page_control(counters, "(range-test-await)", "PAUSED")
                check(observer.query(f"SELECT pg_cancel_backend({reader.backend_pid})") == [["t"]], query)
            else:
                page_control(counters, "(range-test-unchanged-writer)", "QUEUED")
            rows = pending.result(timeout=10)
            if cancel:
                check(rows == ("error", "57014"), rows)
    return rows, queued


def trailing_keys(connections, counters):
    """Check a full resume key longer than ORDER BY, with varying NULL encodings."""
    reader, writer, observer = connections
    reader.query(f"CREATE TABLE {RANGE_TABLE}(tenant smallint,id bigint,suffix int,mark int) "
                 "WITH (autovacuum_enabled=false)")
    reader.query(f"INSERT INTO {RANGE_TABLE} SELECT 0,(i-1)/3+1,CASE WHEN i%3=0 THEN NULL ELSE i%3 END,i "
                 "FROM generate_series(1,12000) AS s(i)")
    reader.query(f"CREATE INDEX {RANGE_INDEX} ON {RANGE_TABLE}(tenant,id,suffix)")
    reader.query(f"ANALYZE {RANGE_TABLE}")
    writer.query("CREATE TABLE p16_unrelated(id int) WITH (autovacuum_enabled=false)")
    reader.query("CHECKPOINT")
    observed = []
    ordered = {}

    def verify(rows, direction="ASC", offset=0):
        marks = [int(row[0]) for row in rows]
        start = offset + 1 if direction == "ASC" else 6001 - offset
        keys = [(mark - 1) // 3 for mark in marks]
        check(sorted(marks) == list(range(start, start + 6000)) and
              keys == sorted(keys, reverse=direction == "DESC"),
              (direction, offset, marks[:5], marks[-5:]))

    for direction in ("ASC", "DESC"):
        for offset in (0, 3):
            sql = (f"SELECT mark FROM {RANGE_TABLE} WHERE tenant=0 AND id>=1 AND id<=4000 "
                   f"ORDER BY id {direction} LIMIT 6000" + (" OFFSET 3" if offset else ""))
            if counters:
                if offset:
                    # select-scan-order-request leaves the full sort in place with OFFSET.
                    check("Sort" in explain_text(reader, "EXPLAIN " + sql), sql)
                else:
                    check_range_plan(reader, sql)
            with range_probe(counters, reader) as stats:
                verify(reader.query(sql), direction, offset)
            if not offset:
                ordered[direction] = sql
            if counters:
                if offset:
                    check(not stats["opened"], stats)
                else:
                    check(stats["opened"] == 1 and stats["pulls"] == 6000 and
                          stats["restored"] == stats["refills"] > 1, stats)
            observed.append(stats)
    ascending = ordered["ASC"]
    # Even an unrelated write expires the initial clean token. No later refill may revive it.
    with range_probe(counters, reader, 4) as invalidated:
        verify(paused_query(reader, counters, ascending,
                            lambda: writer.query("INSERT INTO p16_unrelated VALUES (1)")))
    reader.query("BEGIN")
    try:
        reader.query("INSERT INTO p16_unrelated VALUES (2)")
        with range_probe(counters, reader) as dirty:
            verify(reader.query(ascending))
    finally:
        reader.query("ROLLBACK")
    for stats in (invalidated, dirty):
        if counters:
            check(stats["pulls"] == 6000 and stats["refills"] > 1 and not stats["restored"], stats)
        observed.append(stats)
    if counters:
        # Reuse the clean path in DESC and force a fresh root descent in ASC.
        observer.query(f"CREATE UNIQUE INDEX p16_mark ON {RANGE_TABLE}(mark)")
        observer.query("CHECKPOINT")
        for changed, direction, baseline in ((False, "DESC", observed[2]), (True, "ASC", observed[0])):
            query = ordered[direction]
            check_range_plan(reader, query)
            rows, queued = queued_range(connections, counters, query, changed)
            verify(rows, direction)
            # With a root descent the reserved slot occupies one of the
            # 15 frames. With reuse it belongs to the already checked leaf.
            held = 14 if changed else 15
            check(queued["pulls"] == 6000 and 1 < queued["refills"] == baseline["refills"] - held, queued)
            check(queued["restored"] == (0 if changed else queued["refills"]), queued)
            observed.append(queued)
        observer.query("CHECKPOINT")
        _, cancelled = queued_range(connections, counters, ordered["DESC"], False, cancel=True)
        check(cancelled["refills"] == cancelled["restored"] == 1 and
              cancelled["pulls"] == cancelled["private"] + 1, cancelled)
        verify(reader.query(ordered["DESC"]), "DESC")
        observed.append(cancelled)
    writer.query("DROP TABLE p16_unrelated")
    reader.query(f"DROP TABLE {RANGE_TABLE}")
    return dict(case="nullable-trailing-key", observed=observed)


def load_fixture(counters, name):
    source = json.dumps(str(HERE / name))
    page_control(counters, f"(progn (load {source}) :loaded)", "LOADED")


def replace_during_range(connections, counters, operation, *, before=False, rollback=False):
    """Stop a registered reader with no tree credit and wait for the real DDL dependency."""
    reader, dropper, observer = connections
    setup_range(observer)
    expected = heap_order(observer)
    sql = ordered_range("ASC")
    statement, phase = {
        "drop-during-range": (f"DROP INDEX CONCURRENTLY {RANGE_INDEX}", "retired"),
        "drop-index": (f"DROP INDEX {RANGE_INDEX}", "unchanged" if rollback else "retired"),
        "drop-table": (f"DROP TABLE {RANGE_TABLE}", "unchanged" if rollback else "retired"),
        "truncate": (f"TRUNCATE {RANGE_TABLE}", "reset"),
        "rewrite": (f"VACUUM FULL {RANGE_TABLE}", "retired"),
    }[operation]
    observer.query("CREATE TABLE p16_witness (id int)")
    if rollback:
        dropper.query("BEGIN")
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = None

        def invalidate():
            nonlocal pending
            pending = pool.submit(dropper.query, statement)
            if counters:
                probe = f"(range-test-blocks-ddl-p {dropper.backend_pid})"
                wait_for("the paused reader to block DDL", lambda: "\nT\n" in counters.control(probe))
                page_control(counters, "(range-test-check-node :unchanged)", "VERIFIED")
            else:
                wait_for("the C cursor to block DDL", lambda: observer.query(
                    f"SELECT {reader.backend_pid}=ANY(pg_blocking_pids({dropper.backend_pid}))") == [["t"]])
            if operation == "drop-during-range":
                state = ddl["index_state"](observer, RANGE_INDEX)
                check(state == [["f", "t", "t"]], state)
            observer.query("INSERT INTO p16_witness VALUES (1)")
            check(not pending.done(), "DDL escaped before the reader resumed")

        with range_probe(counters, reader, ":before" if before else 4) as observed:
            rows = paused_query(reader, counters, sql, invalidate)
            pending.result(timeout=10)
            if rollback:
                dropper.query("ROLLBACK")
            if counters:
                page_control(counters, f"(range-test-check-node :{phase})", "VERIFIED")

    check_bag(rows, expected, "ASC")
    if counters:
        check(observed["refills"] == 1 and observed["private"] == 199, observed)
    check(reader.query("SELECT id FROM p16_witness") == [["1"]], "missing unrelated commit")
    observer.query("DROP TABLE p16_witness")
    missing = not rollback and operation in ("drop-during-range", "drop-index", "drop-table")
    state = ddl["index_state"](observer, RANGE_INDEX)
    check(state == ([] if missing else [["t", "t", "t"]]), state)
    if not rollback and operation in ("truncate", "drop-table"):
        expected = []
    if not rollback and operation == "drop-table":
        observer.query(f"CREATE TABLE {RANGE_TABLE} (tenant int,id int,mark int)")
    check_bag(reader.query(sql), expected, "ASC")
    if missing:
        observer.query(f"CREATE INDEX {RANGE_INDEX} ON {RANGE_TABLE}(tenant,id)")
    dropper.query(f"INSERT INTO {RANGE_TABLE} VALUES (0,5,50000)")
    # Rebuild enough statistics to select the replacement index even after TRUNCATE.
    dropper.query(f"INSERT INTO {RANGE_TABLE} SELECT 1,i,-i FROM generate_series(500,2499) AS s(i)")
    dropper.query(f"ANALYZE {RANGE_TABLE}")
    if counters:
        check_range_plan(reader, sql)
    else:
        check_c_range_plan(reader, sql, cursor=False)
    wanted = sorted(expected + [50000])
    check(heap_order(observer) == wanted, operation)
    with range_probe(counters, reader) as fresh:
        check_bag(reader.query(sql), wanted, "ASC")
    if counters:
        check(fresh["opened"] == 1 and fresh["pulls"] >= len(wanted), fresh)
    observer.query(f"DROP TABLE {RANGE_TABLE}")
    return dict(case=("rollback-" if rollback else "") + operation, rows=len(rows), observed=observed)


def lifecycle_races(connections, counters, server):
    if counters:
        load_fixture(counters, "btree-range-concurrency.lisp")
    results = [
        replace_during_range(connections, counters, "drop-index", before=True),
        replace_during_range(connections, counters, "drop-table"),
        replace_during_range(connections, counters, "rewrite", before=True),
        replace_during_range(connections, counters, "truncate"),
        replace_during_range(connections, counters, "drop-index", rollback=True),
        replace_during_range(connections, counters, "drop-table", before=True, rollback=True),
        replace_during_range(connections, counters, "truncate", before=True, rollback=True),
        replace_during_range(connections, counters, "drop-during-range"),
    ]
    if server:
        results.append(reload_during_range(connections, counters, server))
    return results


def reload_during_range(connections, counters, server):
    """Make an actual reload drain the reader while its tree lease is absent."""
    reader, writer, observer = connections
    setup_range(observer)
    expected = heap_order(observer)
    sql = ordered_range("ASC")
    check_range_plan(reader, sql)
    pid = server.process.pid
    with range_probe(counters, reader, ":reload") as observed:
        with ThreadPoolExecutor(max_workers=1) as pool:
            query = pool.submit(reader.query, sql)
            with paused_reader(counters, query):
                page_control(counters, "(range-test-check-node :unchanged)", "VERIFIED")
                check(not query.done(), "reader escaped before reload")
                result = server.control("(reload)", timeout=180)
                check("reload complete" in result and server.process.poll() is None, result)
            rows = query.result(timeout=10)
        page_control(counters, f"(when (= {pid} (sb-posix:getpid)) :same-pid)", "SAME-PID")
        page_control(counters, "(range-test-check-node :reloaded)", "VERIFIED")
    check(observed["opened"] == 1 and observed["private"] == 199, observed)
    check_bag(rows, expected, "ASC")
    writer.query(f"INSERT INTO {RANGE_TABLE} VALUES (0,5,50000)")
    with range_probe(counters, reader) as fresh:
        check_bag(reader.query(sql), sorted(expected + [50000]), "ASC")
    check(fresh["opened"] == 1 and fresh["refills"] > 0, fresh)
    observer.query(f"DROP TABLE {RANGE_TABLE}")
    return dict(case="reload-during-range", rows=len(rows), observed=observed)


def range_races(connections, counters):
    """C holds a partially fetched cursor. Lisp stops inside the simple-query iterator."""
    if counters:
        for name in ("btree-range-concurrency.lisp", "page-mutation-concurrency.lisp", "dml-page-concurrency.lisp"):
            load_fixture(counters, name)
    results = [split_case(connections, counters, direction) for direction in ("ASC", "DESC")]
    results.extend(posting_case(connections, counters, direction) for direction in ("ASC", "DESC"))
    results.append(posting_case(connections, counters, "ASC", remove_edge=True))
    results.append(replace_during_range(connections, counters, "drop-during-range"))
    results.append(trailing_keys(connections, counters))
    if counters:
        results.append(range_admission(connections[0], counters))
        results.extend(cancelled_range(connections, counters, queued) for queued in (False, True))
    return results


def run(connections, control, cases, server=None):
    for db in connections:
        db.socket.settimeout(15)
    counters = perf["bench"]["matrix"]["RangeCounters"](control) if control else None
    results = []
    try:
        if cases == ["range"]:
            return range_races(connections, counters)
        if cases == ["lifecycle"]:
            return lifecycle_races(connections, counters, server)
        connections[0].query(f"CREATE TABLE {TABLE} (id int PRIMARY KEY, v int)")
        if counters and ("delete" in cases or "vacuum" in cases):
            for fixture in ("page-mutation-concurrency.lisp", "dml-page-concurrency.lisp"):
                load_fixture(counters, fixture)
        for case in cases:
            if case == "vacuum":
                results.append(shared_heap_writers(connections, counters, case))
                continue
            for outcome in ("commit", "rollback", "cancel"):
                results.append(exercise(connections, case, outcome))
        if "delete" in cases:
            results.extend(page_races(connections, counters))
            results.extend(dml_races(connections, counters))
    except Exception as error:
        perf["note_owners"](error, counters)
        raise
    else:
        connections[0].query(f"DROP TABLE {TABLE}")
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--postgres-bin", type=Path)
    source.add_argument("--port", type=int, help="already running disposable native fixture")
    parser.add_argument("--kind", choices=("unique", "row", "vacuum", "range", "lifecycle"))
    parser.add_argument("--control-port", type=int, help="native server control REPL on loopback")
    args = parser.parse_args()
    cases = []
    if args.kind in (None, "unique"):
        cases.extend(("unique", "nothing", "upsert"))
    if args.kind in (None, "row"):
        cases.extend(("update", "delete"))
    if args.kind in (None, "vacuum"):
        cases.append("vacuum")
    if args.kind == "lifecycle":
        if args.port:
            parser.error("lifecycle reload tests require disposable servers from --postgres-bin")
        cases.append("lifecycle")
    if args.kind == "range":
        cases.append("range")
        if args.port and not args.control_port:
            parser.error("range tests on an existing native server require --control-port")
    if args.port:
        with ExitStack() as stack:
            connect = perf["reference"]["memory"]["MeasuredConnection"]
            dbs = [stack.enter_context(closing(connect(args.port, None))) for _ in range(3)]
            control = ("127.0.0.1", args.control_port) if args.control_port else None
            print(json.dumps(run(dbs, control, cases)))
        return
    with perf["reference"]["paired_servers"](args.postgres_bin, 1, 3) as engines:
        for connections, server in engines:
            results = run(connections, server.control_socket if server else None, cases, server)
            print(json.dumps(dict(engine="lisp" if server else "c", conflicts=results)), flush=True)


if __name__ == "__main__":
    main()
