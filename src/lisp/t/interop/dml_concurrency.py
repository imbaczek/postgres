"""Controlled writer and relation-lock comparisons with C."""
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from time import monotonic, sleep

from subqueries import QueryConnection
from subqueries_concurrency import control, wait_for_lock


def reset(admin, rows):
    admin.query("DROP TABLE IF EXISTS dml_concurrent")
    admin.query("CREATE TABLE dml_concurrent(id int PRIMARY KEY,v int)")
    if rows:
        admin.query("INSERT INTO dml_concurrent VALUES " + ",".join(
            f"({key},{value})" for key, value in rows))


def finish(connection, outcome):
    connection.query("ROLLBACK" if outcome[0] == "error" else "COMMIT")


def rows(admin):
    return admin.query("SELECT id,v FROM dml_concurrent ORDER BY id")


def clean_registry(native, base, socket):
    if native:
        output = control(base, socket,
            '(sb-thread:with-mutex (pg::*on-conflict-row-lock-mutex*) '
            '(format t "DML_LOCKS=~d/~d~%" '
            '(hash-table-count pg::*on-conflict-row-locks*) '
            '(hash-table-count pg::*on-conflict-xid-row-locks*)))')
        assert "DML_LOCKS=0/0" in output, output


def cleanup(peers, admin, pool, pending):
    # Roll back an idle holder before joining a mutation that may still wait.
    busy = {id(connection) for future, connection in pending if not future.done()}
    for connection in peers:
        if id(connection) not in busy and connection is not admin:
            try:
                connection.query("ROLLBACK")
            except Exception:
                pass
    for future, connection in pending:
        if not future.done():
            try:
                admin.query(f"SELECT pg_cancel_backend({connection.backend_pid})")
            except Exception:
                pass
    for future, connection in pending:
        try:
            future.result(timeout=20)
        except Exception:
            pass
        if future.done():
            try:
                connection.query("ROLLBACK")
            except Exception:
                pass
    pool.shutdown(wait=True, cancel_futures=True)
    for connection in peers:
        connection.close()


def insert_wait(port, native, base, socket, action, release, isolation):
    writer, mutation, admin = peers = [QueryConnection(port, "dml-insert-wait") for _ in range(3)]
    pool = ThreadPoolExecutor(max_workers=1)
    pending = []
    try:
        reset(admin, [])
        mutation.query("BEGIN ISOLATION LEVEL REPEATABLE READ" if isolation == "rr" else "BEGIN")
        mutation.query("SELECT count(*) FROM dml_concurrent")
        writer.query("BEGIN")
        writer.query("INSERT INTO dml_concurrent VALUES(1,10)")
        update = ("UPDATE SET v=dml_concurrent.v+excluded.v" +
                  (" WHERE false" if action == "update-false" else "")
                  if action.startswith("update") else "NOTHING")
        sql = f"INSERT INTO dml_concurrent VALUES(1,30) ON CONFLICT(id) DO {update} RETURNING id,v"
        future = pool.submit(mutation.observe, sql)
        pending.append((future, mutation))
        wait_for_lock(admin, future, mutation.backend_pid, native, base, socket)
        writer.query(release)
        outcome = future.result(timeout=20)
        if isolation == "rr" and release == "COMMIT":
            assert outcome == ("error", "40001"), outcome
            expected = [["1", "10"]]
        else:
            assert outcome[0] == "rows", outcome
            expected = [["1", "30" if release == "ROLLBACK" else "40" if action == "update" else "10"]]
        finish(mutation, outcome)
        actual = rows(admin)
        assert actual == expected, (action, release, isolation, actual)
        clean_registry(native, base, socket)
        return outcome, actual
    finally:
        cleanup(peers, admin, pool, pending)


def changed_conflict(port, native, base, socket, kind):
    writer, mutation, admin = peers = [QueryConnection(port, "dml-changed-conflict") for _ in range(3)]
    pool = ThreadPoolExecutor(max_workers=1)
    pending = []
    try:
        reset(admin, [(1, 10)])
        writer.query("BEGIN")
        writer.query({
            "key": "UPDATE dml_concurrent SET id=2,v=20 WHERE id=1",
            "value": "UPDATE dml_concurrent SET v=20 WHERE id=1",
            "delete": "DELETE FROM dml_concurrent WHERE id=1",
        }[kind])
        mutation.query("BEGIN")
        future = pool.submit(mutation.observe,
            "INSERT INTO dml_concurrent VALUES(1,30) ON CONFLICT(id) DO UPDATE SET v=dml_concurrent.v+excluded.v RETURNING id,v")
        pending.append((future, mutation))
        wait_for_lock(admin, future, mutation.backend_pid, native, base, socket)
        writer.query("COMMIT")
        outcome = future.result(timeout=20)
        assert outcome[0] == "rows", outcome
        finish(mutation, outcome)
        actual = rows(admin)
        expected = {"key": [["1", "30"], ["2", "20"]],
                    "value": [["1", "50"]], "delete": [["1", "30"]]}[kind]
        assert actual == expected, (kind, actual)
        clean_registry(native, base, socket)
        return outcome, actual
    finally:
        cleanup(peers, admin, pool, pending)


def false_where_lock(port, native, base, socket, operation, release):
    writer, mutation, admin = peers = [QueryConnection(port, "dml-false-where-lock") for _ in range(3)]
    pool = ThreadPoolExecutor(max_workers=1)
    pending = []
    try:
        reset(admin, [(1, 10)])
        writer.query("BEGIN")
        skipped = writer.observe(
            "INSERT INTO dml_concurrent VALUES(1,99) ON CONFLICT(id) DO UPDATE SET v=excluded.v WHERE false RETURNING id,v")
        assert skipped[0] == "rows" and skipped[2] == [] and skipped[3] == ["INSERT 0 0"], skipped
        mutation.query("BEGIN")
        sql = ("UPDATE dml_concurrent SET v=v+1 WHERE id=1 RETURNING id,v" if operation == "update" else
               "DELETE FROM dml_concurrent WHERE id=1 RETURNING id,v")
        future = pool.submit(mutation.observe, sql)
        pending.append((future, mutation))
        wait_for_lock(admin, future, mutation.backend_pid, native, base, socket)
        writer.query(release)
        outcome = future.result(timeout=20)
        assert outcome[0] == "rows", outcome
        assert outcome[2] == ([["1", "11"]] if operation == "update" else [["1", "10"]]), outcome
        finish(mutation, outcome)
        actual = rows(admin)
        assert actual == ([["1", "11"]] if operation == "update" else []), actual
        clean_registry(native, base, socket)
        return skipped, outcome, actual
    finally:
        cleanup(peers, admin, pool, pending)


def repeated_claim_savepoint(port, native, base, socket):
    """Retry a prior claim in a subtransaction and release only its new lock."""
    writer, mutation, admin = peers = [QueryConnection(port, "dml-repeated-claim") for _ in range(3)]
    pool = ThreadPoolExecutor(max_workers=1)
    pending = []
    try:
        reset(admin, [(1, 10), (2, 20)])
        writer.query("BEGIN")
        claim = " ON CONFLICT(id) DO UPDATE SET v=excluded.v WHERE false RETURNING id"
        first = writer.observe("INSERT INTO dml_concurrent VALUES(1,99)" + claim)
        writer.query("SAVEPOINT s")
        again = writer.observe("INSERT INTO dml_concurrent VALUES(1,99),(2,99),(1,99),(2,99)" + claim)
        assert first == again and again[0] == "rows" and again[3] == ["INSERT 0 0"], (first, again)
        mutation.query("BEGIN")

        def waiting_update(key):
            sql = f"UPDATE dml_concurrent SET v=v+1 WHERE id={key} RETURNING id,v"
            future = pool.submit(mutation.observe, sql)
            pending.append((future, mutation))
            wait_for_lock(admin, future, mutation.backend_pid, native, base, socket)
            return future

        later = waiting_update(2)
        writer.query("ROLLBACK TO s")
        released = later.result(timeout=20)
        assert released[0] == "rows" and released[2] == [["2", "21"]], released
        earlier = waiting_update(1)
        writer.query("COMMIT")
        retained = earlier.result(timeout=20)
        assert retained[0] == "rows" and retained[2] == [["1", "11"]], retained
        mutation.query("COMMIT")
        actual = rows(admin)
        assert actual == [["1", "11"], ["2", "21"]], actual
        clean_registry(native, base, socket)
        return again, released, retained, actual
    finally:
        cleanup(peers, admin, pool, pending)


def delete_recheck(port, native, base, socket, kind, queued=False):
    writer, mutation, admin = peers = [QueryConnection(port, "dml-delete-recheck") for _ in range(3)]
    pool = ThreadPoolExecutor(max_workers=1)
    pending = []
    try:
        # A conflicting middle TID rejects the whole page. Scalar recheck must
        # return each neighbor exactly once, in scan order, with the right tag.
        reset(admin, [(0, 10), (1, 10), (2, 10)] if queued else [(1, 10)])
        mutation.query("BEGIN ISOLATION LEVEL REPEATABLE READ" if kind == "rr" else "BEGIN")
        mutation.query("SELECT count(*) FROM dml_concurrent")
        writer.query("BEGIN")
        writer.query("UPDATE dml_concurrent SET v=20 WHERE id=1")
        condition = "id <= 2" if queued else "id=1"
        if kind == "skip":
            condition += " AND v=10"
        future = pool.submit(mutation.observe,
                             f"DELETE FROM dml_concurrent WHERE {condition} RETURNING id,v")
        pending.append((future, mutation))
        wait_for_lock(admin, future, mutation.backend_pid, native, base, socket)
        writer.query("COMMIT")
        outcome = future.result(timeout=20)
        if kind == "rr":
            assert outcome == ("error", "40001"), outcome
        else:
            assert outcome[0] == "rows", outcome
            expected = [] if kind == "skip" else [["1", "20"]]
            if queued:
                expected = [["0", "10"], *expected, ["2", "10"]]
            assert outcome[2] == expected, outcome
        finish(mutation, outcome)
        actual = rows(admin)
        remaining = [] if kind == "new-version" else [["1", "20"]]
        if queued and kind == "rr":
            remaining = [["0", "10"], *remaining, ["2", "10"]]
        assert actual == remaining, actual
        clean_registry(native, base, socket)
        return outcome, actual
    finally:
        cleanup(peers, admin, pool, pending)


def cancel_row_lock(port, native, base, socket):
    writer, mutation, admin = peers = [QueryConnection(port, "dml-row-lock-cancel") for _ in range(3)]
    pool = ThreadPoolExecutor(max_workers=1)
    pending = []
    try:
        reset(admin, [(1, 10)])
        writer.query("BEGIN")
        writer.query("INSERT INTO dml_concurrent VALUES(1,99) ON CONFLICT(id) DO UPDATE SET v=excluded.v WHERE false")
        mutation.query("BEGIN")
        future = pool.submit(mutation.observe,
            "INSERT INTO dml_concurrent VALUES(1,30) ON CONFLICT(id) DO UPDATE SET v=excluded.v RETURNING id,v")
        pending.append((future, mutation))
        wait_for_lock(admin, future, mutation.backend_pid, native, base, socket)
        assert admin.query(f"SELECT pg_cancel_backend({mutation.backend_pid})") == [["t"]]
        cancelled = future.result(timeout=20)
        assert cancelled == ("error", "57014"), cancelled
        mutation.query("ROLLBACK")
        recovered = mutation.observe("SELECT 42")
        assert recovered[2] == [["42"]], recovered
        writer.query("ROLLBACK")
        deleted = mutation.observe("DELETE FROM dml_concurrent RETURNING id,v")
        assert deleted[0] == "rows" and deleted[2] == [["1", "10"]], deleted
        clean_registry(native, base, socket)
        return cancelled, recovered, deleted, rows(admin)
    finally:
        cleanup(peers, admin, pool, pending)


def opposite_lock_wait(port, native, base, socket, short_timeout, deadlock_timeout=None):
    first, second, admin = peers = [QueryConnection(port, "dml-opposite-lock") for _ in range(3)]
    pool = ThreadPoolExecutor(max_workers=2)
    pending = []
    try:
        reset(admin, [(1, 10), (2, 20), (3, 30)])
        for connection, key in ((first, 1), (second, 2)):
            connection.query("BEGIN")
            connection.query(f"INSERT INTO dml_concurrent VALUES({key},99) ON CONFLICT(id) DO UPDATE SET v=excluded.v WHERE false")
        if deadlock_timeout is not None:
            for connection in (first, second):
                connection.query(f"SET deadlock_timeout='{deadlock_timeout}ms'")
                assert connection.query("SHOW deadlock_timeout") == [[f"{deadlock_timeout}ms"]]
        long_timeout = 500 if deadlock_timeout is not None else 5000
        first.query(f"SET statement_timeout={2000 if short_timeout else long_timeout}")
        second.query(f"SET statement_timeout={200 if short_timeout else long_timeout}")
        left = pool.submit(first.observe,
            "INSERT INTO dml_concurrent VALUES(2,99) ON CONFLICT(id) DO UPDATE SET v=dml_concurrent.v+1 RETURNING id,v")
        pending.append((left, first))
        wait_for_lock(admin, left, first.backend_pid, native, base, socket)
        right = pool.submit(second.observe,
            "INSERT INTO dml_concurrent VALUES(1,99) ON CONFLICT(id) DO UPDATE SET v=dml_concurrent.v+1 RETURNING id,v")
        pending.append((right, second))
        if short_timeout:
            victim, survivor = right, left
        else:
            # Committing unrelated writers wakes relation waiters on pg-lisp.
            deadline = monotonic() + 10
            done = set()
            while not done and monotonic() < deadline:
                admin.query("UPDATE dml_concurrent SET v=v WHERE id=3")
                done, _ = wait((left, right), timeout=.025, return_when=FIRST_COMPLETED)
            assert done, "neither row-lock waiter finished"
            # C may deliver the survivor's row before the victim's error.
            victim = next(iter(done))
            survivor = right if victim is left else left
            if victim.result()[0] != "error":
                victim, survivor = survivor, victim
        error = victim.result(timeout=20)
        assert error == ("error", "57014" if short_timeout else "40P01"), error
        connections = {left: first, right: second}
        connections[victim].query("ROLLBACK")
        expected = [["1", "10"], ["2", "20"], ["3", "30"]]
        updated = 1 if survivor is left else 0
        expected[updated][1] = str(int(expected[updated][1]) + 1)
        unblocked = survivor.result(timeout=20)
        assert unblocked[0] == "rows" and unblocked[2] == [expected[updated]], unblocked
        connections[survivor].query("COMMIT")
        assert rows(admin) == expected
        clean_registry(native, base, socket)
        return error
    finally:
        cleanup(peers, admin, pool, pending)


FK_WAITERS = {
    "parent-read": "SELECT id FROM wait_parent",
    "child-read": "SELECT ref FROM wait_child",
    "parent-delete": "DELETE FROM wait_parent RETURNING id",
    "parent-update": "UPDATE wait_parent SET id=2 RETURNING id",
    "child-insert": "INSERT INTO wait_child VALUES(2) RETURNING ref",
    "child-update": "UPDATE wait_child SET ref=2 RETURNING ref",
    "retire-parent": "INSERT INTO wait_child VALUES(2) RETURNING ref",
    "late-add": "ALTER TABLE wait_child DROP CONSTRAINT fk",
    "late-add-optional": "ALTER TABLE wait_child DROP CONSTRAINT IF EXISTS fk",
}


def expect_relation_wait(admin, future, connection, action, event="relation"):
    deadline = monotonic() + 10
    while monotonic() < deadline:
        assert not future.done(), (action, future.result())
        if admin.query("SELECT wait_event_type,wait_event FROM pg_stat_activity "
                       f"WHERE pid={connection.backend_pid}") == [["Lock", event]]:
            return
        sleep(.01)
    raise AssertionError((action, "did not wait on the relation"))


def added_constraint_wait(port, native, base, socket, definition, optional):
    holder, ddl, waiter, admin = peers = [QueryConnection(port, "dml-constraint") for _ in range(4)]
    pool = ThreadPoolExecutor(max_workers=2)
    pending = []
    try:
        reset(admin, [])
        holder.query("BEGIN")
        holder.query("INSERT INTO dml_concurrent VALUES(1,1)")
        for connection, change in (
                (ddl, "ADD CONSTRAINT chosen " + definition),
                (waiter, "DROP CONSTRAINT " + ("IF EXISTS " if optional else "") + "chosen")):
            future = pool.submit(connection.observe, "ALTER TABLE dml_concurrent " + change)
            pending.append((future, connection))
            event = "transactionid" if native and connection is ddl else "relation"
            expect_relation_wait(admin, future, connection, change, event)
        holder.query("COMMIT")
        outcomes = [future.result(timeout=20) for future, _ in pending]
        remaining = admin.query("SELECT conname FROM pg_constraint WHERE "
                                "conrelid='dml_concurrent'::regclass AND conname='chosen'")
        assert all(result[0] == "rows" for result in outcomes) and not remaining, (outcomes, remaining)
        admin.query("INSERT INTO dml_concurrent VALUES(2,1),(3,-1)")
        return outcomes, rows(admin)
    finally:
        cleanup(peers, admin, pool, pending)


def foreign_key_drop_wait(port, native, base, socket, action, release, change="drop"):
    ddl, waiter, admin = peers = [QueryConnection(port, "dml-fk-drop") for _ in range(3)]
    pool = ThreadPoolExecutor(max_workers=1)
    pending = []
    try:
        adding = action.startswith("late-add") or change == "add"
        column = "ref int" if adding else "ref int CONSTRAINT fk REFERENCES wait_parent"
        for sql in ("DROP TABLE IF EXISTS wait_child", "DROP TABLE IF EXISTS wait_parent",
                    "CREATE TABLE wait_parent(id int PRIMARY KEY)",
                    f"CREATE TABLE wait_child({column})",
                    "INSERT INTO wait_parent VALUES(1)", "INSERT INTO wait_child VALUES(1)"):
            admin.query(sql)
        ddl.query("BEGIN")
        if change == "cascade":
            ddl.query("DROP TABLE wait_parent CASCADE")
        elif change == "replace":
            ddl.query("ALTER TABLE wait_child DROP CONSTRAINT fk, "
                      "ADD CONSTRAINT fk FOREIGN KEY(ref) REFERENCES wait_parent")
        elif adding:
            ddl.query("ALTER TABLE wait_child ADD CONSTRAINT fk FOREIGN KEY(ref) REFERENCES wait_parent")
        else:
            ddl.query("ALTER TABLE wait_child DROP CONSTRAINT fk")
        if action == "retire-parent":
            ddl.query("DROP TABLE wait_parent")
        future = pool.submit(waiter.observe, FK_WAITERS[action])
        pending.append((future, waiter))
        expect_relation_wait(admin, future, waiter, action)
        ddl.query(release)
        result = future.result(timeout=20)
        if action.startswith("late-add"):
            if release == "ROLLBACK" and action == "late-add":
                assert result == ("error", "42704"), result
            else:
                assert result[0] == "rows" and result[3] == ["ALTER TABLE"], result
            assert admin.query("SELECT conname FROM pg_constraint "
                               "WHERE conrelid='wait_child'::regclass") == []
            admin.query("INSERT INTO wait_child VALUES(2)")
        elif not action.endswith("-read") and (
                change == "replace" or (adding and release == "COMMIT")
                or (not adding and release == "ROLLBACK")):
            assert result == ("error", "23503"), result
        else:
            assert result[0] == "rows" and len(result[2]) == 1, result
        return result, admin.query("SELECT ref FROM wait_child ORDER BY ref")
    finally:
        cleanup(peers, admin, pool, pending)


def check(reference, native, base, socket):
    cases = []
    for isolation in ("rc", "rr"):
        for release in ("COMMIT", "ROLLBACK"):
            for action in ("nothing", "update", "update-false"):
                cases.append((f"insert-{action}-{release.lower()}-{isolation}", insert_wait,
                              (action, release, isolation)))
    cases += [(f"changed-{kind}", changed_conflict, (kind,)) for kind in ("key", "value", "delete")]
    cases += [(f"false-where-{operation}-{release.lower()}", false_where_lock, (operation, release))
              for operation in ("update", "delete") for release in ("COMMIT", "ROLLBACK")]
    cases += [(f"delete-{kind}", delete_recheck, (kind,)) for kind in ("new-version", "skip", "rr")]
    cases += [(f"delete-batch-{kind}", delete_recheck, (kind, True))
              for kind in ("new-version", "skip", "rr")]
    cases += [(f"fk-drop-{action}-{release.lower()}", foreign_key_drop_wait, (action, release))
              for action in FK_WAITERS for release in ("COMMIT", "ROLLBACK")]
    cases += [(f"fk-{change}-{action}-{release.lower()}", foreign_key_drop_wait,
               (action, release, change))
              for change in ("add", "replace")
              for action in ("child-read", "child-insert", "parent-delete")
              if change == "replace" or action != "child-read"  # C ADD permits concurrent reads
              for release in ("COMMIT", "ROLLBACK")]
    cases += [(f"fk-cascade-{action}-{release.lower()}", foreign_key_drop_wait,
               (action, release, "cascade"))
              for action in ("child-read", "child-insert") for release in ("COMMIT", "ROLLBACK")]
    cases += [(f"constraint-wait-{kind}-{optional}", added_constraint_wait, (definition, optional))
              for kind, definition in (("check", "CHECK (v>0)"), ("unique", "UNIQUE(v)"))
              for optional in (False, True)]
    cases += [("repeated-claim-savepoint", repeated_claim_savepoint, ()),
              ("row-lock-cancel", cancel_row_lock, ()),
               ("opposite-lock-timeout", opposite_lock_wait, (True,)),
               ("opposite-lock-deadlock", opposite_lock_wait, (False,)),
               ("opposite-lock-configured-deadlock", opposite_lock_wait, (False, 50))]
    for name, scenario, arguments in cases:
        expected = scenario(reference, False, base, socket, *arguments)
        actual = scenario(native, True, base, socket, *arguments)
        assert expected == actual, (name, expected, actual)
        print(f"dml: concurrency {name}: C differential PASS", flush=True)
    print(f"dml: {len(cases)} controlled concurrency cases PASS", flush=True)
