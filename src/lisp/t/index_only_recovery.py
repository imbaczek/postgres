"""Crash cuts, standby restrictions and logical copy of covering B-trees."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import random
import re

from bitmap import analyze, load_hooks, plans
from index_only import index_only_node
from index_recovery import COUNT, check_serial_leaf, crash, index_state, logical_copy, recovery, replay_changes
from interop.control_client import ControlClient
from partitioning import Connection, copy_into, fixture, owned_server, wait_for


CREATE = "CREATE INDEX events_cover ON events(tenant_id) INCLUDE(id,status)"
LOOKUP = "SELECT id,status FROM events WHERE id=1"
GROUP = "SELECT id,status FROM events WHERE tenant_id=1 ORDER BY id"
UPDATE = "UPDATE events SET status='changed' WHERE id=1"
DELETE = "DELETE FROM events WHERE id=2"
NEW = "INSERT INTO events VALUES(4002,1,NULL,'new')"


def seed(db, *, external=False):
    status = "text" if external else "varchar(127)"
    db.query(f"CREATE TABLE events(id int, tenant_id int, status {status}, note varchar(192), "
             "PRIMARY KEY(id) INCLUDE(status)) WITH (autovacuum_enabled=false)")
    if external:
        db.query("ALTER TABLE events ALTER COLUMN status SET STORAGE EXTERNAL")
    data = "".join(f"{i}\t{i%101}\t" + (r"\N" if i % 2 else "old") +
                   "\t" + "x"*190 + "\n" for i in range(1, 4002))
    assert copy_into(db, "events", data.encode()) == b"COPY 4001\0"
    db.query("VACUUM ANALYZE events")


def metadata(db, name="events_cover"):
    for index, row in (("events_pkey", ["2", "1", "1 3", "t"]),
                       (name, ["3", "1", "2 1 3", "f"])):
        attrs = db.query("SELECT indnatts,indnkeyatts,indkey,indisunique FROM pg_index "
                         f"WHERE indexrelid='{index}'::regclass")
        assert attrs == [row], (index, attrs)


def check(db, *, changed=False, deleted=False, added=False, name="events_cover",
          standby=False, clean=None):
    """Check the primary key, duplicated prefix and all matching values before maintenance."""
    metadata(db, name)
    expected = [[str(i), "old" if i % 2 == 0 else None] for i in range(1, 4002, 101)]
    if changed:
        expected[0][1] = "changed"
    if added:
        expected.append(["4002", None])
    assert db.query(COUNT) == [[str(4001 + added - deleted)]]
    assert db.query("SELECT status FROM events WHERE id=2") == ([] if deleted else [["old"]])
    for sql, index, result in ((LOOKUP, "events_pkey", expected[:1]), (GROUP, name, expected)):
        got = db.query(sql)
        assert got == result, (sql, got, result)
        if standby:
            tree = list(plans(analyze(db, sql)))
            assert all(p["Node Type"] != "Index Only Scan" for p in tree), tree
            assert any(p.get("Index Name") == index and p["Node Type"] == "Index Scan" for p in tree), tree
        elif clean is not None:
            node = index_only_node(db, sql, index, zero=clean)
            if not clean:
                assert node["Heap Fetches"] >= 1, (sql, node)


def relation(db, name):
    return int(db.query(f"SELECT relfilenode FROM pg_class WHERE relname='{name}'")[0][0])


def assert_vm(server, db, visible):
    node = relation(db, "events")
    assert f"VM={int(visible)}" in ControlClient(server.control_socket).control(
        f'(format t "~&VM=~d~%" (logand 1 (visibilitymap-status {node} 0)))')


def load_coverage_hooks(server):
    control = load_hooks(server)
    control(f'(load "{fixture["LISP"]}/t/index-only-measurement.lisp")')
    return control


def pause_on_page(server, db, point):
    control = load_coverage_hooks(server)
    heap, index = relation(db, "events"), relation(db, "events_cover")
    control(f"(index-only-test-crash :{point} {heap} {index})")


def lease_race(cancel):
    """Observe a copied VM page, then block a real index writer behind a live return."""
    with owned_server() as server, closing(Connection(server.port)) as writer, \
            closing(Connection(server.port)) as reader, closing(Connection(server.port)) as observer, \
            ThreadPoolExecutor(2) as pool:
        seed(writer)
        writer.query(CREATE)
        expected = writer.query(GROUP)
        [[pid]] = reader.query("SELECT pg_backend_pid()")
        control = load_coverage_hooks(server)
        node = relation(writer, "events_pkey")
        output = control(f"""(format t "~&BLOCK=~d~%"
                        (caar (btree-search {node} (encode-index-key '(102) '(:int4)))))""")
        block = int(re.search(r"BLOCK=(\d+)", output)[1])
        assert block > 0
        # Bound both strings to avoid a TOAST index. Leave only the
        # covering index so the actual writer queues on that lease.
        writer.query("ALTER TABLE events DROP CONSTRAINT events_pkey")
        writer.query("VACUUM ANALYZE events")
        if cancel:
            # This older deletion is already reclaimable at the reader's snapshot.
            writer.query("DELETE FROM events WHERE id=4001")
        index_only_node(reader, GROUP, "events_cover", zero=not cancel)
        marker, resume = [server.data / "pg_wal" / f"test-{op}-index-only-return" for op in ("paused", "resume")]
        control("(index-only-test-arm)")
        pending = pool.submit(reader.observe, GROUP)
        try:
            wait_for("live index return", lambda: marker.exists() or pending.done(), timeout=12)
            assert marker.exists(), pending.result()[:2]
            inspect = f"(index-only-test-inspect {block})"
            assert "VM=1" in control(inspect)
            pool.submit(writer.query, "DELETE FROM events WHERE id=102").result(timeout=8)
            assert "VM=0" in control(inspect)
            action = "VACUUM events" if cancel else UPDATE
            queued = pool.submit(writer.query, action)
            wait_for(action + " blocked on the read lease",
                     lambda: queued.done() or "WAITING=1" in control(inspect), timeout=8)
            assert not queued.done(), queued.result()
            if cancel:
                assert observer.query(f"SELECT pg_cancel_backend({pid})") == [["t"]]
        finally:
            resume.touch()
        result = pending.result(10)
        queued.result(10)
        if cancel:
            assert result == ("error", "57014"), result[:2]
        else:
            assert result[0] == "rows" and result[2] == expected, result
            expected[0][1] = "changed"
        assert "CLOSED" in control("(index-only-test-check)")
        del expected[1]
        assert reader.query(GROUP) == expected
        writer.query("VACUUM events")
        index_only_node(reader, GROUP, "events_cover")
        assert reader.query(GROUP) == expected
        print(f"PASS pinned VM across DELETE and queued {action}, cancel={cancel}", flush=True)


def leases():
    for cancel in (False, True):
        lease_race(cancel)


def spill():
    """Recover a real multi-run build plus a subsequent indexed COPY."""
    expected = [[] for _ in range(101)]
    extra = []
    for i in range(1, 4514):
        if i <= 4001:
            value = "old" if i % 2 == 0 else None
        else:
            value = f"added-{i}" if i % 3 else None
            field = value or r"\N"
            extra.append(f"{i}\t{i%101}\t{field}\t{'y'*190}\n")
        expected[i % 101].append([str(i), value])

    with owned_server() as server:
        with closing(Connection(server.port)) as db:
            seed(db)
            db.query("CHECKPOINT")
            db.query("SET work_mem = '512kB'")
            control = load_coverage_hooks(server)
            control("(index-only-test-watch-merge)")
            db.query(CREATE)
            node = relation(db, "events_cover")
            assert "MERGED" in control(
                f"""(when (equal *index-only-test-merged* '({node} 4001))
                       (format t "~&MERGED~%"))""")
            assert copy_into(db, "events", "".join(extra).encode()) == b"COPY 512\0"
        server.stop(immediate=True)
        server.start()
        with closing(Connection(server.port)) as db:
            metadata(db)
            for clean in (False, True):
                if clean:
                    db.query("VACUUM ANALYZE events")
                for tenant, rows in enumerate(expected):
                    sql = f"SELECT id,status FROM events WHERE tenant_id={tenant} ORDER BY id"
                    assert db.query(sql) == rows, (clean, tenant)
                node = index_only_node(db, GROUP, "events_cover", zero=clean)
                if not clean:
                    assert node["Heap Fetches"] >= 1, node
    print("PASS typed spill, indexed COPY, immediate restart and 4,513 covering values", flush=True)


def crashes():
    def absent(db):
        assert not index_state(db, "events_cover")
        assert db.query(LOOKUP) == [["1", None]] and db.query(COUNT) == [["4001"]]

    def original(db):
        check(db, clean=True)
        assert_vm(server, db, True)

    def committed(db):
        check(db, changed=True, deleted=True, clean=False)
        assert_vm(server, db, False)

    with owned_server() as server:
        with closing(Connection(server.port)) as db:
            seed(db)
            db.query("CHECKPOINT")
            crash(server, db, "after-ordinary-index-build", CREATE, absent)
        for point, verify in (("after-page-images", absent),
                              ("after-catalog-transaction-wal-flush", original)):
            with closing(Connection(server.port)) as db:
                db.query("BEGIN")
                db.query(CREATE)
                crash(server, db, point, "COMMIT", verify)

        for point, action in (("after-visibility-clear", DELETE), ("after-cover-leaf", UPDATE),
                              ("after-page-stage", UPDATE)):
            with closing(Connection(server.port)) as db:
                if point != "after-page-stage":
                    pause_on_page(server, db, point)
                crash(server, db, point, action, original)

        for point, verify in (("after-page-images", original), ("after-wal-flush", committed)):
            with closing(Connection(server.port)) as db:
                db.query("VACUUM events")
                original(db)
                db.query("BEGIN")
                db.query(UPDATE)
                db.query(DELETE)
                crash(server, db, point, "COMMIT", verify)

        def pruned(db):
            assert_vm(server, db, False)
            check(db, changed=True, deleted=True)

        for point in ("after-vacuum-dead-tids", "after-vacuum-index-cleanup",
                      "after-vacuum-indexes-before-reuse", "after-visibility-set"):
            with closing(Connection(server.port)) as db:
                if point == "after-visibility-set":
                    assert_vm(server, db, False)
                    pause_on_page(server, db, point)
                crash(server, db, point, "VACUUM events", pruned)

        def preserved(db):
            assert_vm(server, db, True)
            check(db, changed=True, deleted=True, clean=True)

        with closing(Connection(server.port)) as db:
            db.query("VACUUM events")
            preserved(db)
            crash(server, db, "after-vacuum-full-build", "VACUUM FULL events", preserved)

        def visible(db):
            assert_vm(server, db, True)
            check(db, changed=True, deleted=True, added=True, clean=True)

        with closing(Connection(server.port)) as db:
            db.query(NEW)
            db.query("VACUUM events")
            crash(server, db, "after-checkpoint-control", "CHECKPOINT", visible)
    print("PASS covering B-tree catalog, leaf, VM clear/set, cleanup and checkpoint", flush=True)


def replay_cover(replay_set):
    with owned_server() as source, closing(Connection(source.port)) as writer:
        seed(writer)
        writer.query(CREATE)
        check(writer, clean=True)
        with recovery["backup"](source, "cover_base") as standby:
            with closing(Connection(standby.port)) as reader:
                assert reader.query("SELECT pg_is_in_recovery()") == [["t"]]
                assert_vm(standby, reader, True)
                check(reader, standby=True)

            def change():
                writer.query("BEGIN")
                for statement in (UPDATE, DELETE, NEW):
                    writer.query(statement)
                writer.query("COMMIT")
                if replay_set:
                    writer.query("VACUUM events")

            replay_changes(source, standby, change)
            delta = dict(changed=True, deleted=True, added=True)
            with closing(Connection(standby.port)) as reader:
                assert reader.query("SELECT pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn()") == [["t"]]
                assert_vm(standby, reader, replay_set)
                check(reader, standby=True, **delta)
                reader.query("CHECKPOINT")
            standby.stop(immediate=True)
            standby.start()
            with closing(Connection(standby.port)) as reader:
                check(reader, standby=True, **delta)
                assert reader.query("SELECT pg_promote(true,10)") == [["t"]]
                assert reader.query("SELECT pg_is_in_recovery()") == [["f"]]
                if not replay_set:
                    check(reader, clean=False, **delta)
                    reader.query("VACUUM events")
                check(reader, clean=True, **delta)


def physical():
    for replay_set in (False, True):
        replay_cover(replay_set)
    print("PASS covering physical backup, heap-only standby, redo crash, restartpoint and promotion", flush=True)


def logical():
    with owned_server() as source, owned_server() as target, closing(Connection(source.port)) as writer:
        seed(writer, external=True)
        status = "SELECT status FROM events WHERE id=4"
        publisher = random.Random(1704).randbytes(1150).hex()
        subscriber = random.Random(2704).randbytes(1150).hex()
        writer.query(CREATE)
        delta = dict(changed=True, deleted=True, added=True, name="streamed_cover")

        def verify(reader, until):
            check(reader)
            reader.query("VACUUM ANALYZE events")
            check(reader, clean=True)
            # Diverge only the included columns locally. Matching on the old
            # included value would miss both these changes.
            reader.query("UPDATE events SET status='local' WHERE id=1 OR id=2")
            writer.query(UPDATE)
            until(LOOKUP, [["1", "changed"]])
            writer.query("UPDATE events SET status=NULL WHERE id=1")
            until(LOOKUP, [["1", None]])
            writer.query(UPDATE)
            writer.query(DELETE)
            until("SELECT id FROM events WHERE id=2", [])
            # An unchanged-TOAST marker must preserve the subscriber's
            # local value. A full UPDATE image would replace it instead.
            writer.query(f"UPDATE events SET status='{publisher}' WHERE id=4")
            until(status, [[publisher]])
            reader.query(f"UPDATE events SET status='{subscriber}' WHERE id=4")
            writer.query("UPDATE events SET note='unchanged' WHERE id=4")
            until("SELECT note FROM events WHERE id=4", [["unchanged"]])
            assert writer.query(status) == [[publisher]]
            assert reader.query(status) == [[subscriber]]
            writer.query("DROP INDEX events_cover")
            writer.query(CREATE.replace("events_cover", "streamed_cover"))
            writer.query(NEW)
            until("SELECT status FROM events WHERE id=4002", [[None]])
            assert not index_state(reader, "events_cover")
            check(reader, **delta)
            reader.query("VACUUM ANALYZE events")
            check(reader, clean=True, **delta)
            index_only_node(reader, status, "events_pkey")
            assert reader.query(status) == [[subscriber]]

        logical_copy(source, target, verify)
        target.stop(immediate=True)
        target.start()
        with closing(Connection(target.port)) as reader:
            check(reader, clean=True, **delta)
            index_only_node(reader, status, "events_pkey")
            assert reader.query(status) == [[subscriber]]
    print("PASS covering logical clone, key-only UPDATE/DELETE, NULL, unchanged TOAST, streamed DROP/CREATE and restart", flush=True)


def claim_table(db, load=True):
    db.query("CREATE TABLE events(id int, tenant_id int, status varchar(127), note varchar(384)) "
             "WITH (autovacuum_enabled=false)")
    if load:
        claim_data(db)
    db.query(CREATE)
    return relation(db, "events")


def claim_data(db):
    data = "".join(f"{i}\t{i%101}\told\t" + "x"*365 + "\n" for i in range(1, 4002))
    assert copy_into(db, "events", data.encode()) == b"COPY 4001\0"


def check_claim_rows(db, operation, *, query=None):
    rows = (sorted(db.query(query), key=lambda row: int(row[0])) if query else
            db.query("SELECT id,status FROM events ORDER BY id"))
    expected = [[str(i), "new" if operation == "update" and i % 16 == 0 else "old"]
                for i in range(1, 4002) if operation != "delete" or i % 16]
    assert rows == expected, (len(rows), rows[:20])


def check_claim_wal(server, node, expected, block=0):
    control = ControlClient(server.control_socket)
    control.control(f'(load "{fixture["LISP"]}/t/wal-heap-claims.lisp")')
    result = control.control(f'(test-last-page-wal {node} {block})')
    match = re.search(rf"PAGE-WAL={expected} END=(\d+)", result)
    assert match, result
    return int(match[1])


def insert_series(db, first, stop):
    for i in range(first, stop):
        db.query(f"INSERT INTO inserted VALUES ({i},'entry-{i}')")


def insert_pages(db):
    db.query("CREATE TABLE inserted(k integer PRIMARY KEY, v text) WITH (autovacuum_enabled=false)")
    return relation(db, "inserted"), relation(db, "inserted_pkey")


def check_insert_series(server, db, keys, absent):
    assert db.query("SELECT k,v FROM inserted ORDER BY k") == [[str(i), f"entry-{i}"] for i in sorted(keys)]
    check_serial_leaf(server, db, "inserted_pkey", keys, absent)


def check_insert_record(server, pages, kind):
    heap, index = pages
    end = check_claim_wal(server, heap, kind)
    assert end == check_claim_wal(server, index, kind, 1)
    return end


def insert_crash(point):
    """Lose both home pages. Recovery must rebuild the last complete transaction."""
    with owned_server() as server:
        with closing(Connection(server.port)) as db:
            pages = insert_pages(db)
            insert_series(db, 0, 5)
            db.query("CHECKPOINT")
            # Put the highest key in the full anchor. Every later insertion
            # must move old line pointers while retaining its tuple bytes.
            insert_series(db, 12, 13)
            anchor = check_insert_record(server, pages, "FULL")
            insert_series(db, 6, 12)
            prior = check_insert_record(server, pages, "INSERT")
            assert prior > anchor
            fixture["crash_during_statement"](server, db, point, "INSERT INTO inserted VALUES (5,'entry-5')")
        for block, node in enumerate(pages):
            with (server.data / "base" / str(node)).open("r+b") as home:
                home.seek(block * 8192)
                assert any(home.read(8192))
                home.seek(block * 8192)
                home.write(bytes(8192))
        committed = point == "after-wal-flush"
        keys = [*range(5), 12, *range(6, 12)]
        if committed:
            keys.append(5)
        for attempt in range(2):
            server.start()
            with closing(Connection(server.port)) as db:
                check_insert_series(server, db, keys, 13 if committed else 5)
                if committed:
                    assert check_insert_record(server, pages, "INSERT") > prior
            if not attempt:
                server.stop(immediate=True)
    print(f"PASS INSERT {point}, missing heap and primary leaf, two restarts", flush=True)


def insert_wal():
    for point in ("after-page-images", "after-wal-flush"):
        insert_crash(point)
    with owned_server() as source, closing(Connection(source.port)) as writer:
        pages = insert_pages(writer)
        insert_series(writer, 0, 32)
        with recovery["backup"](source, "inserts_base") as standby:
            writer.query("CHECKPOINT")
            replay_changes(source, standby, lambda: insert_series(writer, 32, 36))
            check_insert_record(source, pages, "INSERT")
            with closing(Connection(standby.port)) as reader:
                check_insert_series(standby, reader, range(36), 36)
                reader.query("CHECKPOINT")
            # A single edit here must refer to a full image before the restartpoint.
            replay_changes(source, standby, lambda: insert_series(writer, 36, 37))
            check_insert_record(source, pages, "INSERT")
            standby.stop(immediate=True)
            standby.start()
            with closing(Connection(standby.port)) as reader:
                check_insert_series(standby, reader, range(37), 37)
    print("PASS INSERT physical redo across a restartpoint and standby crash", flush=True)


def insert_batch():
    """Rebuild the P29 workload from WAL and compare every affected home byte."""
    for grouped in (False, True):
        with owned_server() as server:
            with closing(Connection(server.port)) as db:
                db.query("CREATE TABLE batch_write(k integer PRIMARY KEY) WITH (autovacuum_enabled=false)")
                db.query("INSERT INTO batch_write VALUES " + ",".join(f"({i})" for i in range(32)))
                nodes = [relation(db, name) for name in ("batch_write", "batch_write_pkey")]
                db.query("CHECKPOINT")
                if grouped:
                    db.query("BEGIN")
                for i in range(32, 288):
                    db.query(f"INSERT INTO batch_write VALUES ({i})")
                if grouped:
                    db.query("COMMIT")
                control = ControlClient(server.control_socket)
                control.control(f'(load "{fixture["LISP"]}/t/wal-heap-claims.lisp")')
                counts = control.control("(test-insert-batch-wal)")
                match = re.search(r"BATCH-WAL=(\d+),(\d+),(\d+)", counts)
                assert match, counts
                full, edits, rebases = map(int, match.groups())
                if grouped:
                    assert (full, edits, rebases) == (1, 0, 0), counts
                else:
                    assert full + edits == 256 and 0 < rebases < full < edits, counts
            server.stop(immediate=True)
            saved = {}
            for block, node in enumerate(nodes):
                path = server.data / "base" / str(node)
                saved[path] = path.read_bytes()
                # The index metapage predates the checkpoint. Preserve that
                # block but erase the leaf and both heap blocks.
                offset = block * 8192
                assert len(saved[path]) == 2 * 8192
                with path.open("r+b") as home:
                    home.seek(offset)
                    home.write(bytes(len(saved[path]) - offset))
            server.start()
            for path, expected in saved.items():
                assert path.read_bytes() == expected, path
            with closing(Connection(server.port)) as db:
                assert db.query("SELECT k FROM batch_write ORDER BY k") == [[str(i)] for i in range(288)]
        print(f"PASS 256 indexed INSERTs grouped={grouped} full={full} edits={edits} "
              f"early_rebases={rebases}, byte-exact restart", flush=True)


def insert_fault():
    """Damage just the wire form. A healthy local spool must not authorize commit."""
    for mode, cause in (("full", "compact WAL page image gap disagrees"),
                        ("xid", "WAL insert record changed while appending"),
                        ("edit", "WAL insert record changed while appending")):
        with owned_server() as server:
            with closing(Connection(server.port)) as db:
                pages = insert_pages(db)
                insert_series(db, 0, 4)
                db.query("CHECKPOINT")
                prior = 4
                if mode == "edit":
                    insert_series(db, 4, 5)
                    check_insert_record(server, pages, "FULL")
                    prior += 1
                control = ControlClient(server.control_socket)
                control.control(f'(load "{fixture["LISP"]}/t/wal-heap-claims.lisp")')
                control.control(f"(test-damage-insert-append :{mode})")
                db.send(b"Q", b"INSERT INTO inserted VALUES (9,'entry-9')\0")
                try:
                    frame = db.receive()
                except (EOFError, ConnectionResetError):
                    pass
                else:
                    raise AssertionError(f"damaged {mode} emitted {frame!r}")
            server.process.wait(timeout=15)
            log = (server.root / "server.log").read_text()
            assert cause in log, log[-1200:]
            server.stop()
            server.start()
            with closing(Connection(server.port)) as db:
                check_insert_series(server, db, range(prior), 9)
        print(f"PASS damaged {mode} INSERT WAL failed before commit and recovered", flush=True)


def insert_slot():
    """Decode edits without requiring a logical slot to retain their full image."""
    from compact_wal_wire import verify_compact_wal_slot

    with owned_server() as source:
        with closing(Connection(source.port)) as db:
            db.query("CREATE TABLE events (id integer PRIMARY KEY) WITH (autovacuum_enabled=false)")
            pages = relation(db, "events"), relation(db, "events_pkey")
            db.query("CREATE PUBLICATION compact_wal_pub FOR TABLE events")
            db.query("INSERT INTO events VALUES (10)")
            db.query("CHECKPOINT")
            db.query("INSERT INTO events VALUES (30)")
            check_insert_record(source, pages, "FULL")
            [[before]] = db.query("SELECT pg_current_wal_flush_lsn()")
            [[_, start]] = db.query(
                "SELECT * FROM pg_create_logical_replication_slot('compact_wal_slot','pgoutput')")
            assert db.query(f"SELECT '{start}'::pg_lsn >= '{before}'::pg_lsn") == [["t"]]
            for key in (20, 5):
                db.query(f"INSERT INTO events VALUES ({key})")
                check_insert_record(source, pages, "INSERT")
        source.stop(immediate=True)
        source.start()
        with closing(Connection(source.port)) as db:
            check_serial_leaf(source, db, "events_pkey", [10, 30, 20, 5], 40)
            verify_compact_wal_slot(source.port, start, [(b"I", [20]), (b"I", [5])], acknowledge_with=db)
        source.stop(immediate=True)
        source.start()
        verify_compact_wal_slot(source.port, start, [(b"I", [5])])
    print("PASS INSERT logical slot after full image, restart before and after acknowledgment", flush=True)


def claim_crash(operation, point, checkpoint=False):
    """The first claimed page must be recoverable even with its tuple bytes lost."""
    with owned_server() as server:
        with closing(Connection(server.port)) as db:
            node = claim_table(db)
            db.query("VACUUM ANALYZE events")
            if checkpoint:
                db.query("CHECKPOINT")
            # Exercise mixed spilled receipts and full page images.
            ControlClient(server.control_socket).control(
                "(setf *wal-dirty-resident-limit-pages* 1 *wal-transaction-spool-memory-bytes* 1)")
            action = ("UPDATE events SET status='new'" if operation == "update" else "DELETE FROM events")
            fixture["crash_during_statement"](server, db, point, action + " WHERE id%16=0")
        committed = point == "after-wal-flush"
        if committed:
            with (server.data / "base" / str(node)).open("r+b") as heap:
                heap.seek(4096)
                assert any(heap.read(4096))
                heap.seek(4096)
                heap.write(bytes(4096))
        for attempt in range(2):
            server.start()
            with closing(Connection(server.port)) as db:
                check_claim_rows(db, operation if committed else None)
                if committed:
                    check_claim_wal(server, node, "FULL" if checkpoint else "CLAIM")
            if not attempt:
                server.stop(immediate=True)
    print(f"PASS {operation} {point}, checkpoint={checkpoint}, two restarts", flush=True)


def claims():
    for operation in ("delete", "update"):
        claim_crash(operation, "after-page-images")
        claim_crash(operation, "after-wal-flush")
    claim_crash("delete", "after-wal-flush", checkpoint=True)

    for restartpoint in (False, True):
        claim_after_backup(restartpoint)


def claim_vacuum_crash(point):
    """Recover a missing page in each durable state of the two heap passes."""
    with owned_server((("autovacuum", "off"),)) as server:
        with closing(Connection(server.port)) as db:
            node = claim_table(db, load=False)
            claim_data(db)
            db.query("DELETE FROM events WHERE id%16=0")
            check_claim_wal(server, node, "CLAIM")
            if point:
                fixture["crash_during_statement"](server, db, point, "VACUUM events")
            else:
                db.query("VACUUM events")
                check_claim_wal(server, node, "VACUUM")
                server.stop(immediate=True)
        with (server.data / "base" / str(node)).open("r+b") as heap:
            assert any(heap.read(8192))
            heap.seek(0)
            heap.write(bytes(8192))
        for attempt in range(2):
            server.start()
            with closing(Connection(server.port)) as db:
                check_claim_rows(db, "delete")
                check_claim_wal(server, node, "VACUUM")
                assert_vm(server, db, point is None)
                if attempt:
                    db.query("VACUUM events")
                    check_claim_rows(db, "delete")
                    assert_vm(server, db, True)
            if not attempt:
                server.stop(immediate=True)
    print(f"PASS compact VACUUM, {point or 'after reaping'}, missing home page and two restarts", flush=True)


def claim_vacuum():
    for point in ("after-vacuum-dead-tids", "after-vacuum-index-cleanup", None):
        claim_vacuum_crash(point)


def leaf_vacuum_crash(operation, checkpoint=False):
    """Restore a missing covering leaf from a DDL or mixed DML batch."""
    block = 1
    with owned_server((("autovacuum", "off"),)) as server:
        with closing(Connection(server.port)) as db:
            heap = claim_table(db)
            index = relation(db, "events_cover")
            original = check_claim_wal(server, index, "FULL", block)
            if checkpoint:
                db.query("CHECKPOINT")
            action = "DELETE FROM events" if operation == "delete" else "UPDATE events SET status='new'"
            db.query(action + " WHERE id%16=0")
            check_claim_wal(server, heap, "FULL" if checkpoint else "CLAIM")
            prior = check_claim_wal(server, index, "FULL", block)
            # UPDATE installs a new full image alongside its heap edits.
            assert (prior > original) == (operation == "update"), (prior, original)
            db.query("VACUUM events")
            end = check_claim_wal(server, index, "FULL" if checkpoint else "VACUUM", block)
            assert end > prior, (prior, end)
        server.stop(immediate=True)
        path = server.data / "base" / str(index)
        with path.open("r+b") as leaf:
            leaf.seek(8192 * block)
            expected = leaf.read(8192)
            assert len(expected) == 8192 and any(expected)
            leaf.seek(8192 * block)
            leaf.write(bytes(8192))
        for attempt in range(2):
            server.start()
            with path.open("rb") as leaf:
                leaf.seek(8192 * block)
                assert leaf.read(8192) == expected
            with closing(Connection(server.port)) as db:
                query = "SELECT id,status FROM events WHERE tenant_id>=0 ORDER BY tenant_id"
                index_only_node(db, query, "events_cover")
                check_claim_rows(db, operation, query=query)
            if not attempt:
                server.stop(immediate=True)
    print(f"PASS covering leaf after {operation}, checkpoint={checkpoint}, exact bytes and two restarts",
          flush=True)


def leaf_vacuum():
    leaf_vacuum_crash("delete")
    leaf_vacuum_crash("update")
    leaf_vacuum_crash("delete", checkpoint=True)


def claim_after_backup(restartpoint):
    with owned_server() as source, closing(Connection(source.port)) as writer:
        node = claim_table(writer, load=False)
        with recovery["backup"](source, "claims_base") as standby:
            if restartpoint:
                replay_changes(source, standby, lambda: claim_data(writer))
                with closing(Connection(standby.port)) as reader:
                    check_claim_rows(reader, None)
                    reader.query("CHECKPOINT")
                control = ControlClient(standby.control_socket)
                result = control.control('(format t "AT-FLOOR=~a" '
                                         '(= *last-replay-lsn* (physical-store-floor-lsn *physical-receive-store*)))')
                assert "AT-FLOOR=T" in result, result

            def change():
                if not restartpoint:
                    claim_data(writer)
                writer.query("UPDATE events SET status='new' WHERE id%16=0")
                check_claim_wal(source, node, "CLAIM")
                writer.query("VACUUM events")
                check_claim_wal(source, node, "VACUUM")

            replay_changes(source, standby, change)
            with closing(Connection(standby.port)) as reader:
                check_claim_rows(reader, "update")
            standby.stop(immediate=True)
            standby.start()
            with closing(Connection(standby.port)) as reader:
                check_claim_rows(reader, "update")
    print(f"PASS compact UPDATE and VACUUM after backup, restartpoint={restartpoint}, redo crash and restart", flush=True)


def claim_slot():
    """Start logical decoding after the full-image batch. Recover before ACK."""
    from compact_wal_wire import verify_compact_wal_slot

    slot = ("SELECT active,restart_lsn,confirmed_flush_lsn FROM pg_replication_slots "
            "WHERE slot_name='compact_wal_slot'")
    with owned_server((("autovacuum", "off"),)) as source:
        with closing(Connection(source.port)) as db:
            db.query("CREATE TABLE events (id integer PRIMARY KEY)")
            node = relation(db, "events")
            db.query("CREATE PUBLICATION compact_wal_pub FOR TABLE events")
            db.query("INSERT INTO events SELECT generate_series(1,6000)")
            [[before]] = db.query("SELECT pg_current_wal_flush_lsn()")
            [[_, start]] = db.query(
                "SELECT * FROM pg_create_logical_replication_slot('compact_wal_slot','pgoutput')")
            db.query("DELETE FROM events WHERE id%256=1")
            check_claim_wal(source, node, "CLAIM")
            db.query("VACUUM events")
            check_claim_wal(source, node, "VACUUM")
            [[active, restart, confirmed]] = db.query(slot)
            assert active == "f" and confirmed == start, (active, restart, confirmed, start)
            assert db.query(f"SELECT '{restart}'::pg_lsn >= '{before}'::pg_lsn") == [["t"]]
        source.stop(immediate=True)
        source.start()
        with closing(Connection(source.port)) as db:
            assert db.query(slot) == [["f", restart, start]], db.query(slot)
            db.query("INSERT INTO events VALUES (6001)")
            ack = verify_compact_wal_slot(
                source.port, start, [(b"D", range(1, 6001, 256)), (b"I", [6001])], acknowledge_with=db)
        source.stop(immediate=True)
        source.start()
        with closing(Connection(source.port)) as db:
            [[active, _, confirmed]] = db.query(slot)
            assert active == "f"
            assert db.query(f"SELECT '{confirmed}'::pg_lsn = '{ack}'::pg_lsn") == [["t"]]
        verify_compact_wal_slot(source.port, start, [(b"I", [6001])])
    print("PASS compact DELETE and VACUUM with later slot start, crash before ACK and restart after ACK", flush=True)


def pending_retirements(server):
    """Check durable promotion cleanup, including the acknowledgment of remote release."""
    reply = ControlClient(server.control_socket).control(
        '(sb-thread:with-mutex (*physical-follow-command-lock*) '
        '  (let ((config (physical-follow-read-config))) '
        '    (assert (physical-follow-cleanup-only-p config)) '
        '    (format t "PENDING=~d~%" (length (getf (physical-follow-controller-state config) :cleanup)))))')
    pending = re.search(r"PENDING=(\d+)", reply)
    assert pending, reply
    return int(pending[1])


def claim_follow(collect=None):
    """Reconnect live follow across a restartpoint, then promote the replayed standby."""
    with owned_server((("autovacuum", "off"),)) as source, closing(Connection(source.port)) as writer:
        node = claim_table(writer, load=False)
        with recovery["backup"](source, "claims_follow", expect_retirement=True) as standby:
            standby.control(f'(physical-follow-start "127.0.0.1" {source.port} "claims_follow")')

            def catch_up(reader):
                [[point]] = writer.query("SELECT pg_current_wal_flush_lsn()")
                predicate = f"SELECT pg_last_wal_replay_lsn() >= '{point}'::pg_lsn"
                wait_for("claim replay through " + point, lambda: reader.query(predicate) == [["t"]], timeout=15)

            receiver = ("SELECT status,received_tli,written_lsn>=flushed_lsn "
                        "FROM pg_stat_get_wal_receiver() WHERE pid IS NOT NULL")
            claim_data(writer)
            with closing(Connection(standby.port)) as reader, closing(Connection(standby.port)) as observer:
                catch_up(reader)
                assert reader.query(receiver) == [["streaming", "1", "t"]]
                check_claim_rows(reader, None)
                reader.query("CHECKPOINT")
                reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
                check_claim_rows(reader, None)
                writer.query("DELETE FROM events WHERE id%16=0")
                check_claim_wal(source, node, "CLAIM")
                catch_up(observer)
                check_claim_rows(observer, "delete")
                check_claim_rows(reader, None)
                writer.query("VACUUM events")
                check_claim_wal(source, node, "VACUUM")
                check_claim_wal(source, relation(writer, "events_cover"), "VACUUM", block=1)
                [[end]] = writer.query("SELECT pg_current_wal_flush_lsn()")
                received = f"SELECT pg_last_wal_receive_lsn() >= '{end}'::pg_lsn"
                wait_for("standby received compact cleanup", lambda: observer.query(received) == [["t"]], timeout=15)
                assert observer.query(f"SELECT pg_last_wal_replay_lsn() < '{end}'::pg_lsn") == [["t"]]
                check_claim_rows(reader, None)
                reader.query("COMMIT")
                catch_up(observer)
                check_claim_rows(reader, "delete")
            if collect:
                collect(standby, "standby")
            standby.stop(immediate=True)
            standby.start()
            with closing(Connection(standby.port)) as reader:
                writer.query("CREATE TABLE reconnected(k integer)")
                writer.query("INSERT INTO reconnected VALUES (42)")
                catch_up(reader)
                assert reader.query("SELECT k FROM reconnected") == [["42"]]
                if collect:
                    collect(source, "streaming-source")
                # Make retirement impossible until after the promotion crash.
                source.stop(immediate=True)
                check_claim_rows(reader, "delete")
                assert reader.query("SELECT pg_promote(true,10)") == [["t"]]
                assert reader.query("SELECT pg_is_in_recovery()") == [["f"]]
                check_claim_rows(reader, "delete")
                index_only_node(reader, GROUP, "events_cover")
                expected = [[str(i), "old"] for i in range(1, 4002, 101) if i % 16]
                assert reader.query(GROUP) == expected
                assert reader.query(receiver) == []
                reader.query("BEGIN")
                reader.query("UPDATE events SET status='promoted' WHERE id=1")
                reader.query("SAVEPOINT branch")
                reader.query("DELETE FROM events WHERE id=1")
                assert reader.commands == ["DELETE 1"]
                reader.query("ROLLBACK TO branch")
                reader.query("COMMIT")
            assert pending_retirements(standby) == 1
            if collect:
                collect(standby, "promoted")
            standby.stop(immediate=True)
            source.start()
            source.control('(with-wal-critical '
                           '  (assert (gethash "claims_follow" *physical-source-pins*)) '
                           '  (assert (probe-file (physical-source-pin-path "claims_follow"))))')
            standby.start()
            with closing(Connection(standby.port)) as reader:
                assert reader.query("SELECT pg_is_in_recovery()") == [["f"]]
                assert reader.query(receiver) == []
                assert reader.query(GROUP) == [["1", "promoted"], *expected[1:]]
            wait_for("promotion to acknowledge pin release", lambda: pending_retirements(standby) == 0, timeout=15)
            with closing(Connection(source.port)) as original:
                assert original.query(GROUP) == expected
            if collect:
                collect(standby, "restarted")
        if collect:
            collect(source, "source")
    print("PASS compact DELETE and VACUUM, live snapshot, restartpoint, promotion and independent writes", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cases", nargs="*")
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    cases = {"leases": leases, "spill": spill, "crashes": crashes, "claims": claims,
             "claim-slot": claim_slot, "claim-follow": claim_follow, "claim-vacuum": claim_vacuum,
             "leaf-vacuum": leaf_vacuum, "insert-wal": insert_wal, "insert-batch": insert_batch,
             "insert-slot": insert_slot, "insert-fault": insert_fault,
             "physical": physical, "logical": logical}
    for selected in args.cases or cases:
        if selected not in cases:
            parser.error(f"choose from {', '.join(cases)}")
        cases[selected]()


if __name__ == "__main__":
    main()
