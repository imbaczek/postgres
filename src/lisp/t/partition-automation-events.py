"""Compare scheduled UTC month/day RANGE maintenance with explicit C partition DDL."""

import argparse
from contextlib import closing, contextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path

from interop.control_client import ControlClient
from partitioning import Connection, c_server, owned_server, selected_partition_job, wait_for


EPOCH = datetime(2000, 1, 1, tzinfo=timezone.utc)
MICROSECOND = timedelta(microseconds=1)


@contextmanager
def policy_clock(server):
    """Advance the scheduler's policy input without changing lock or WAL timestamps."""
    control = ControlClient(server.control_socket).control
    control("""
        (progn
          (defvar *event-time* 0)
          (defparameter *event-clock* #'partition-auto-policy-clock)
          (setf (symbol-function 'partition-auto-policy-clock)
                (lambda (policy ignored)
                  (declare (ignore ignored))
                  (funcall *event-clock* policy *event-time*))))
    """)

    def advance(when):
        control(f"(setf *event-time* {(when - EPOCH) // MICROSECOND})")

    try:
        yield advance
    finally:
        control("(setf (symbol-function 'partition-auto-policy-clock) *event-clock*)")


def members(db, parent):
    rows = db.query(
        "SELECT pg_get_expr(c.relpartbound, c.oid), c.relname FROM pg_class c "
        "JOIN pg_inherits i ON i.inhrelid=c.oid "
        f"WHERE i.inhparent='{parent}'::regclass"
    )
    assert len(dict(rows)) == len(rows), rows
    return dict(rows)


def advance_reference(db, parent, grid, active, cell):
    # Keep one previous cell. Moving back never discards precreated future leaves.
    for i in sorted(active.copy()):
        if i < cell - 1:
            db.query(f"ALTER TABLE {parent} DETACH PARTITION {parent}_{i}")
            active.remove(i)
    for i in range(cell, cell + 3):
        if i not in active:
            db.query(f"CREATE TABLE {parent}_{i} PARTITION OF {parent} "
                     f"FOR VALUES FROM ('{grid[i]}') TO ('{grid[i+1]}')")
            active.add(i)


def witnesses(db, relation):
    return db.query(f"SELECT id, k FROM {relation} ORDER BY id")


def play(local, reference, advance, kind, day, stride):
    parent = f"events_{kind}"
    origin = f"'{day} 00:00:00+00'::{kind}"
    grid = [row[0] for row in reference.query(
        f"SELECT ({origin} + interval '{stride}' * i)::text "
        "FROM generate_series(0,8) i ORDER BY i"
    )]
    instants = [datetime.fromisoformat(s).replace(tzinfo=timezone.utc) for s in grid]
    advance(instants[0])
    for db in (local, reference):
        db.query(f"CREATE TABLE {parent}(k {kind}, id integer) PARTITION BY RANGE(k)")
    local.query(f"SELECT configure_partition_maintenance('{parent}'::regclass, "
                f"{origin}, interval '{stride}', 2)")
    local.query(f"SELECT configure_partition_retention('{parent}'::regclass, 1, 'detach')")
    local.query(f"SELECT configure_partition_automation('{parent}'::regclass, true)")
    active = set()
    detached = {}
    inserted = 0
    for cell in (0, 1, 2, 1, 2, 4, 5):
        old = members(reference, parent)
        prior = members(local, parent)
        advance_reference(reference, parent, grid, active, cell)
        expected = members(reference, parent)
        advance(instants[cell])
        wait_for(f"{parent} at {grid[cell]}", lambda: local.query(
            "SELECT queue_status, retry_count, pending_analyze "
            f"FROM partition_maintenance_status('{parent}'::regclass)"
        ) == [["idle", "0", "0"]] and members(local, parent).keys() == expected.keys())
        for bound in old.keys() - expected.keys():
            detached[prior[bound]] = old[bound]

        # Send both sides of the next boundary before advancing the policy clock.
        # Also hit the final microsecond of the precreation horizon.
        edge = instants[cell + 1]
        for instant in (edge - MICROSECOND, edge, edge + MICROSECOND,
                        instants[cell + 3] - MICROSECOND):
            inserted += 1
            value = instant.isoformat(" ") if kind == "timestamptz" else instant.replace(tzinfo=None).isoformat(" ")
            sql = f"INSERT INTO {parent} VALUES ('{value}', {inserted})"
            for db in (reference, local):
                db.query(sql)

        current = witnesses(local, parent)
        assert current == witnesses(reference, parent), (cell, current)
        actual_leaves = members(local, parent)
        for bound, name in expected.items():
            assert witnesses(local, actual_leaves[bound]) == witnesses(reference, name), (cell, bound)
        total = len(current)
        for actual, wanted in detached.items():
            rows = witnesses(local, actual)
            assert rows == witnesses(reference, wanted), (cell, actual, rows)
            total += len(rows)
        assert total == inserted, (cell, total, inserted)
    local.query(f"SELECT configure_partition_automation('{parent}'::regclass, false)")
    print(f"{kind}, {stride}: 7 clock positions, {inserted} boundary rows, "
          f"{len(detached)} detached leaves matched C")


def rewind_during_drop(server, db, advance):
    """Rewind during admission and again after staging, before publication."""
    current = datetime(2024, 3, 1, tzinfo=timezone.utc)
    previous = current - timedelta(days=1)
    advance(current)
    db.query("CREATE TABLE reversing(k timestamp, witness integer) PARTITION BY RANGE(k)")
    db.query("CREATE TABLE rewind_old PARTITION OF reversing "
             "FOR VALUES FROM ('2024-02-29') TO ('2024-03-01')")
    db.query("CREATE TABLE rewind_today PARTITION OF reversing "
             "FOR VALUES FROM ('2024-03-01') TO ('2024-03-02')")
    db.query("INSERT INTO reversing VALUES ('2024-02-29', 1), ('2024-03-01', 2)")
    db.query("SELECT configure_partition_maintenance('reversing'::regclass, "
             "timestamp '2024-02-29', interval '1 day', 0)")
    db.query("SELECT configure_partition_retention('reversing'::regclass, 0, 'drop')")
    [[node]] = db.query("SELECT relfilenode FROM pg_class WHERE relname='rewind_old'")
    with closing(Connection(server.port)) as reader:
        with selected_partition_job(server, db, "reversing") as control:
            reader.query("BEGIN")
            assert reader.query("SELECT witness FROM rewind_old") == [["1"]]

        def gated():
            reply = control(f"(with-relation-registry () "
                            f"(nth-value 1 (gethash {node} *relation-reader-blockers*)))")
            return "T" in reply.splitlines()

        wait_for("DROP waiting for the old leaf", gated, timeout=4)
        advance(previous)
        reader.query("COMMIT")
        wait_for("DROP releasing the old leaf", lambda: not gated())

    def unchanged():
        rows = db.query("SELECT witness FROM reversing ORDER BY witness")
        assert rows == [["1"], ["2"]], ("rewind lost active witness", rows)
        assert db.query("SELECT work_performed, retry_count, queue_status, last_error "
                        "FROM partition_maintenance_status('reversing'::regclass)") == [
                            ["0", "0", "idle", None]]

    unchanged()
    point = "after-partition-auto-staging"
    marker = server.data / "pg_wal" / f"test-paused-{point}"
    resume = server.data / "pg_wal" / f"test-resume-{point}"
    control(f'(setf *wal-test-pause-at* "{point}")')
    try:
        advance(current)
        wait_for("DROP staged before commit", marker.exists)
        assert gated()
        advance(previous)
    finally:
        control("(setf *wal-test-pause-at* nil)")
        if marker.exists():
            resume.touch()
    wait_for("rollback of staged DROP", lambda: not gated())
    unchanged()
    advance(current)
    wait_for("eligible DROP", lambda: db.query("SELECT to_regclass('rewind_old')") == [[None]])
    assert db.query("SELECT witness FROM reversing") == [["2"]]
    print("automatic DROP rechecked the clock after a reader wait and after staging")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("checks require Python assertions")
    with c_server(args.postgres_bin.resolve()) as port, owned_server() as server, \
            closing(Connection(port)) as reference, closing(Connection(server.port)) as local, \
            policy_clock(server) as advance:
        for db in (local, reference):
            db.query("SET TIME ZONE 'UTC'")
        play(local, reference, advance, "timestamp", "2024-02-27", "1 day")
        play(local, reference, advance, "timestamptz", "2024-01-31", "1 month")
        rewind_during_drop(server, local, advance)


if __name__ == "__main__":
    main()
