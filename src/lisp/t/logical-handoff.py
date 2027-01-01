"""Hold a writer through logical activation and wake an idle pgoutput reader."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
from pathlib import Path

from compact_wal_wire import verify_compact_wal_slot
from partitioning import Connection, c_server, owned_server, wait_for


def handoff(port, server=None):
    with ExitStack() as stack:
        sql, old, create, writer = [stack.enter_context(closing(Connection(port))) for _ in range(4)]
        sql.query("CREATE TABLE probe(id int PRIMARY KEY)")
        sql.query("CREATE PUBLICATION compact_wal_pub FOR TABLE probe")
        old.query("BEGIN")
        old.query("INSERT INTO probe VALUES(1)")
        [[pid]] = create.query("SELECT pg_backend_pid()")
        [[actor]] = writer.query("SELECT pg_backend_pid()")
        wait = f"SELECT wait_event_type,wait_event FROM pg_stat_activity WHERE pid={pid}"
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        slot = pool.submit(create.query, "SELECT * FROM pg_create_logical_replication_slot("
                                         "'compact_wal_slot','pgoutput')")
        try:
            wait_for("older writer", lambda: sql.query(wait) == [["Lock", "transactionid"]])
            writer.query("BEGIN")
            writer.query("INSERT INTO probe VALUES(2)")
            if server:
                # The older XID cannot supply a prefix. A new writer has to
                # capture its changes before the first slot becomes visible.
                server.control("""(sb-thread:with-mutex (*xid-lock*)
                  (assert (= 1 (hash-table-count *logical-capture-arming*)))
                  (let ((modes (loop for x in *active-xids* collect (gethash x *logical-capture-xid-modes*))))
                    (assert (and (member :skip-written modes) (member :capture-written modes)))))""")
            old.query("COMMIT")
            if server:
                slot.result(timeout=5)
            else:
                # C waits for both transactions. The native slot can start
                # earlier, retaining the second writer's in-progress changes.
                wait_for("second writer", lambda: sql.query(
                    f"SELECT {actor}=ANY(pg_blocking_pids({pid}))") == [["t"]])
            writer.query("INSERT INTO probe VALUES(3)")
            writer.query("COMMIT")
            [[name, start]] = slot.result(timeout=5)
        finally:
            if not slot.done():
                old.query("ROLLBACK")
                writer.query("ROLLBACK")
        assert name == "compact_wal_slot"
        sql.query("INSERT INTO probe VALUES(4)")

        def final_commit():
            wait_for("caught-up logical sender", lambda: sql.query(
                "SELECT state FROM pg_stat_get_wal_senders()") == [["streaming"]])
            sql.query("INSERT INTO probe VALUES(5)")

        changes = [(b"I", [2, 3])] if server else []
        changes.extend([(b"I", [4]), (b"I", [5])])
        verify_compact_wal_slot(port, start, changes, acknowledge_with=sql, before_last=final_commit)
        assert sql.query("SELECT id FROM probe ORDER BY id") == [[str(i)] for i in range(1, 6)]
        print(f"PASS {'native' if server else 'C'} activation and idle sender, {len(changes)} commits", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("checks require Python assertions")
    with c_server(args.postgres_bin.resolve()) as port:
        handoff(port)
    with owned_server() as server:
        handoff(server.port, server)


if __name__ == "__main__":
    main()
