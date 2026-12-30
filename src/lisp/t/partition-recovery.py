"""Crash, native standby and logical boundaries for single-level RANGE tables."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing, contextmanager
from pathlib import Path
import random
import shutil
import string
import subprocess

from partitioning import Connection, OwnedLisp, Pair, c_server, fixture, owned_server, wait_for
from parking_wire import RawConnection, WireError


BODY = "".join(random.Random(170501).choices(string.ascii_letters + string.digits, k=12000))
RELATIONS = "'ledger','ledger_pkey','ledger_value','low','low_pkey','candidate','candidate_pkey'," \
            "'cold','cold_pkey','fresh','fresh_pkey','obsolete','obsolete_k_idx'"
ROWS = "SELECT k, v, body, tableoid::regclass FROM ledger ORDER BY k"
LINKS = ("SELECT inhrelid::regclass::text, inhparent::regclass::text FROM pg_inherits "
         "WHERE inhparent IN (SELECT oid FROM pg_class WHERE relname IN ('ledger','ledger_pkey','ledger_value')) "
         "ORDER BY 1")
PHYSICAL = ("SELECT relname, oid, relkind, reltype, relfilenode, reltoastrelid, relispartition FROM pg_class "
            f"WHERE relname IN ({RELATIONS}) OR relname LIKE '%_v_k_idx' ORDER BY relname")


def seed(query):
    query("CREATE TABLE ledger(k bigint PRIMARY KEY, v int, body text) PARTITION BY RANGE(k)")
    query("CREATE TABLE low PARTITION OF ledger FOR VALUES FROM(0) TO(10)")
    query("CREATE TABLE cold PARTITION OF ledger FOR VALUES FROM(20) TO(30)")
    query("CREATE TABLE candidate(body text, v int, k bigint NOT NULL)")
    query("CREATE TABLE obsolete(k bigint, body text)")
    query("CREATE INDEX obsolete_k_idx ON obsolete(k)")
    query(f"INSERT INTO ledger VALUES(3,30,'{BODY}'),(7,70,'stay'),(22,220,'winter')")
    query("INSERT INTO candidate VALUES('preexisting',110,11)")
    query(f"INSERT INTO obsolete VALUES(1,'{BODY}')")


def change(query):
    query("BEGIN")
    query("DROP TABLE obsolete")
    query("ALTER TABLE ledger DETACH PARTITION cold")
    query("UPDATE cold SET k=99")
    query("ALTER TABLE ledger ATTACH PARTITION candidate FOR VALUES FROM(10) TO(20)")
    query("CREATE TABLE fresh PARTITION OF ledger FOR VALUES FROM(20) TO(30)")
    query("UPDATE ledger SET k=14, v=v+1 WHERE k=3 RETURNING old.tableoid::regclass, new.tableoid::regclass")
    query("INSERT INTO ledger VALUES(21,210,'spring')")
    query("CREATE INDEX ledger_value ON ledger(v,k)")


def contents(query):
    result = [query(sql) for sql in (
        ROWS, "SELECT k,v,body FROM candidate ORDER BY k", "SELECT k,v,body FROM cold ORDER BY k",
        LINKS, "SELECT k FROM ledger WHERE k=14", "SELECT k FROM ledger WHERE v=210 AND k=21",
        "SELECT relname FROM pg_class WHERE relname='obsolete'")]
    result.append(query("SELECT k,body FROM obsolete ORDER BY k") if result[-1] else [])
    return result


def verify_catalog(server, expected, generation, absent_nodes=(), present_nodes=()):
    with closing(Connection(server.port)) as db:
        assert contents(db.query) == expected[0]
        identity = db.query(PHYSICAL)
        assert identity == expected[1], (identity, expected[1])
        for node in absent_nodes:
            assert not list((server.data / "base").glob(node + "*")), node
        for node in present_nodes:
            assert (server.data / "base" / node).exists(), node
        for name, oid, kind, _, node, toast, _ in identity:
            if kind in ("p", "I"):
                assert node == toast == "0", name
                assert not list((server.data / "base").glob(oid + ".*")), name
                assert not (server.data / "base" / oid).exists(), name
    server.control(f"""(with-write-lock
      (let* ((database (get-database "postgres"))
             (table (gethash "ledger" (database-tables database))))
        (validate-partition-catalog database)
        (assert (= {generation} (partition-descriptor-generation (pg-class-partitioning table))))))""")


def obsolete_forks(query, inventory):
    nodes = [row[4] for row in inventory if row[0] in ("obsolete", "obsolete_k_idx")]
    toast_oid = next(row[5] for row in inventory if row[0] == "obsolete")
    nodes += [row[0] for row in query(f"SELECT relfilenode FROM pg_class WHERE oid={toast_oid}")]
    nodes += [row[0] for row in query(
        "SELECT c.relfilenode FROM pg_class c JOIN pg_index i ON i.indexrelid=c.oid "
        f"WHERE i.indrelid={toast_oid}")]
    assert len(nodes) == 4 and len(set(nodes)) == 4 and "0" not in nodes, nodes
    return nodes


def fork_names(server):
    return {entry.name for entry in (server.data / "base").iterdir() if entry.is_file()}


def crash_cuts(port, points):
    """Compare with explicit C rollback or commit, then repeat native restart."""
    with owned_server() as server, closing(Connection(port)) as reference:
        with closing(Pair(server, reference)) as pair:
            seed(pair)
            before = contents(pair), pair.local.query(PHYSICAL)
        with closing(Connection(server.port)) as db:
            obsolete_nodes = obsolete_forks(db.query, before[1])
        before_forks = fork_names(server)
        verify_catalog(server, before, 3, present_nodes=obsolete_nodes)
        for point, commit in points:
            with closing(Pair(server, reference)) as pair:
                change(pair)
                after = contents(pair), pair.local.query(PHYSICAL)
                assert len(after[0][3]) == 9
                reference.query("COMMIT" if commit else "ROLLBACK")
                fixture["crash_during_statement"](server, pair.local, point, "COMMIT")
            server.start()
            for attempt in range(2):
                verify_catalog(server, after if commit else before, 6 if commit else 3,
                               obsolete_nodes if commit else (), () if commit else obsolete_nodes)
                if not commit:
                    assert fork_names(server) == before_forks
                with closing(Pair(server, reference)) as pair:
                    contents(pair)
                    pair("INSERT INTO ledger VALUES(7,0,'duplicate')", "23505")
                    if commit:
                        pair("INSERT INTO candidate VALUES('wrong leaf',0,24)", "23514")
                    else:
                        pair("INSERT INTO ledger VALUES(15,0,'gap')", "23514")
                if not attempt:
                    server.stop(immediate=True)
                    server.start()
            print(f"PASS {point} with two restarts and C {'commit' if commit else 'rollback'}", flush=True)


@contextmanager
def backup(source, name, *, expect_retirement=False):
    """A promoted follower retires its own pin asynchronously, including across restart."""
    standby = OwnedLisp()
    standby.data.mkdir(mode=0o700)
    try:
        with ExitStack() as cleanup:
            source.control(f'(physical-base-backup "{standby.data}/" "{name}")')
            if not expect_retirement:
                cleanup.callback(source.control, f'(physical-source-pin-release "{name}")')
            cleanup.callback(standby.stop)
            standby.start()
            yield standby
            if expect_retirement:
                source.control('(with-wal-critical '
                               f'  (assert (not (gethash "{name}" *physical-source-pins*))) '
                               f'  (assert (not (gethash "{name}" *physical-source-senders*))) '
                               f'  (assert (not (probe-file (physical-source-pin-path "{name}")))))')
    except BaseException:
        print(f"Retained standby in {standby.root}", flush=True)
        raise
    else:
        shutil.rmtree(standby.root)


def crash_replay(standby):
    standby.control("(physical-test-crash-after-redo)")
    try:
        standby.control("(physical-recovery-replay)")
    except (AssertionError, subprocess.SubprocessError, OSError):
        pass
    assert standby.process.wait(timeout=10) == -9
    standby.stop()
    standby.start()


def replay():
    with owned_server() as source, closing(Connection(source.port)) as writer:
        seed(writer.query)
        before = contents(writer.query), writer.query(PHYSICAL)
        obsolete_nodes = obsolete_forks(writer.query, before[1])
        with backup(source, "range_base") as standby:
            verify_catalog(standby, before, 3, present_nodes=obsolete_nodes)
            before_forks = fork_names(standby)
            for server in (source, standby):
                hooks = fixture["LISP"] / "t/physical-replay-native.lisp"
                server.control(f'(load "{hooks}")')
            standby.control("(physical-recovery-enable-streaming)")
            with closing(Connection(standby.port)) as reader:
                assert reader.query("SELECT pg_is_in_recovery()") == [["t"]]
                [[cursor]] = reader.query("SELECT pg_last_wal_replay_lsn()::text")
                change(writer.query)
                after = contents(writer.query), writer.query(PHYSICAL)
                writer.query("COMMIT")
                frames = source.root / "ledger.bin"
                source.control(f'(physical-test-export-wal (parse-replication-lsn "{cursor}") "{frames}")')
                receive = f'(physical-test-receive-file "{frames}"'
                standby.control(receive + " :omit-last t)")
                standby.control("(physical-recovery-replay)")
                assert reader.query("SELECT pg_last_wal_receive_lsn() > pg_last_wal_replay_lsn()") == [["t"]]
                verify_catalog(standby, before, 3, present_nodes=obsolete_nodes)
                assert fork_names(standby) == before_forks
            standby.stop(immediate=True)
            standby.start()
            verify_catalog(standby, before, 3, present_nodes=obsolete_nodes)
            assert fork_names(standby) == before_forks
            standby.control(f'(load "{hooks}")')
            standby.control("(physical-recovery-enable-streaming)")
            with closing(Connection(standby.port)) as reader:
                assert reader.query("SELECT pg_last_wal_receive_lsn() > pg_last_wal_replay_lsn()") == [["t"]]
                reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
                assert contents(reader.query) == before[0]
                standby.control(receive + " :only-last t)")
                deferred = standby.control("(physical-recovery-replay)")
                assert ":DEFERRED" in deferred, deferred
                assert contents(reader.query) == before[0]
                reader.query("COMMIT")
            assert fork_names(standby) == before_forks
            crash_replay(standby)
            verify_catalog(source, after, 6)
            verify_catalog(standby, after, 6, obsolete_nodes)
            with closing(Connection(standby.port)) as reader:
                assert reader.query("SELECT pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn()") == [["t"]]
                reader.query("CHECKPOINT")
            standby.stop(immediate=True)
            standby.start()
            verify_catalog(standby, after, 6, obsolete_nodes)
            with closing(Connection(standby.port)) as promoted:
                assert promoted.query("SELECT pg_promote(true,10)") == [["t"]]
                assert promoted.query("SELECT pg_is_in_recovery()") == [["f"]]
                assert promoted.observe("INSERT INTO ledger VALUES(14,0,'again')") == ("error", "23505")
                promoted.query("UPDATE ledger SET k=25 WHERE k=14")
                assert promoted.query("SELECT body,tableoid::regclass FROM ledger WHERE k=25") == [[BODY, "fresh"]]
                promoted.query("ALTER TABLE ledger DETACH PARTITION candidate")
                promoted.query("INSERT INTO candidate VALUES('local',0,33)")
                final = contents(promoted.query), promoted.query(PHYSICAL)
            standby.stop(immediate=True)
            standby.start()
            verify_catalog(standby, final, 7, obsolete_nodes)
            with backup(standby, "range_after_promotion") as clone:
                verify_catalog(clone, final, 7, obsolete_nodes)
            verify_catalog(source, after, 6)
    print("PASS partial catalog replay, reader barrier, redo crash, restartpoint, promotion and new backup", flush=True)


CLAIM = "SELECT pg_lisp_acquire_subscription('p17')"
CREATE = "CREATE TABLE incoming(k bigint) PARTITION BY RANGE(k)"
SLOT = "SELECT pg_create_logical_replication_slot('range_slot','pgoutput')"
CAPTURE = "(sb-thread:with-mutex (*wal-lock*) (wal-logical-capture-required-under-lock-p))"
UNOWNED = "(sb-thread:with-mutex (*logical-subscription-owner-lock*) (zerop (hash-table-count *logical-subscription-owners*)))"
TARGET_STATE = ("SELECT relname FROM pg_class WHERE relname IN "
                "('pg_lisp_subscription_progress','pg_lisp_subscription_config',"
                "'pg_lisp_standard_subscriptions')")


def verify_no_target_subscription(target, reader):
    assert reader.query(TARGET_STATE) == []
    assert "\nT\n" in target.control(UNOWNED)


def reject_replication():
    """Decline both sides of the logical contract before slot or copy effects."""
    with owned_server() as server, closing(Connection(server.port)) as writer:
        seed(writer.query)
        before = contents(writer.query)
        relations = "SELECT relname FROM pg_class ORDER BY relname"
        names = writer.query(relations)
        for sql in (CLAIM, SLOT, "SELECT pg_lisp_replication_bootstrap()",
                    "CREATE PUBLICATION bad FOR TABLE ledger", "CREATE PUBLICATION bad FOR TABLE low",
                    "CREATE PUBLICATION bad FOR ALL TABLES"):
            assert writer.observe(sql) == ("error", "0A000"), sql
        for plugin in ("pg_lisp", "pg_lisp_transactional", "pgoutput NOEXPORT_SNAPSHOT"):
            with closing(RawConnection(server.port, replication="database")) as client:
                try:
                    client.query("CREATE_REPLICATION_SLOT blocked LOGICAL " + plugin)
                except WireError as error:
                    assert error.sqlstate == "0A000", error
                else:
                    raise AssertionError(plugin)
        for mode in ([], ["--mode", "standard", "--publication", "pub"]):
            result = subprocess.run(
                [str(fixture["LISP"] / "pg-lisp-subscribe"), "--slot", "slot", "--source-port", str(server.port),
                 "--target-port", str(server.port), "--table", "ledger", *mode],
                capture_output=True, text=True, timeout=30)
            assert result.returncode == 1 and "0A000: logical subscription" in result.stderr, result
        assert "\nNIL\n" in server.control(CAPTURE)
        assert "\nT\n" in server.control(UNOWNED)
        assert writer.query("SELECT slot_name FROM pg_replication_slots") == []
        assert writer.query("SELECT pubname FROM pg_publication") == []
        assert writer.query(relations) == names
        assert contents(writer.query) == before
        # A failed export must also release the schema lease.
        writer.query("DROP TABLE ledger")
    print("PASS logical slots, bootstrap, publications and both apply workers rejected without effects", flush=True)


def race_replication():
    """Force an activation between the creation and publication of a parent."""
    with owned_server() as server, closing(Connection(server.port)) as writer:
        writer.query("BEGIN")
        writer.query(CREATE)
        assert writer.observe(CLAIM) == ("error", "0A000")
        writer.query("ROLLBACK")
        assert "\nT\n" in server.control(UNOWNED)
        with closing(Connection(server.port)) as target:
            writer.query("BEGIN")
            writer.query(CREATE)
            assert target.query(CLAIM) == [["t"]]
            assert writer.observe("COMMIT") == ("error", "0A000")
            writer.query("ROLLBACK")
            assert writer.observe(CREATE) == ("error", "0A000")
            assert writer.query("SELECT oid FROM pg_class WHERE relname='incoming'") == []
        wait_for("subscription release", lambda: "\nT\n" in server.control(UNOWNED))
        with closing(Connection(server.port)) as publisher, ThreadPoolExecutor(1) as pool:
            writer.query("BEGIN")
            writer.query(CREATE)
            slot = pool.submit(publisher.query, SLOT)
            try:
                wait_for("first slot activation", lambda: "\nT\n" in server.control(CAPTURE))
                assert not slot.done()
                assert writer.observe("COMMIT") == ("error", "0A000")
            finally:
                writer.query("ROLLBACK")
            assert slot.result(timeout=10)[0][0].startswith("(range_slot,")
            assert writer.observe(CREATE) == ("error", "0A000")
            assert writer.query("SELECT oid FROM pg_class WHERE relname='incoming'") == []
            publisher.query("SELECT pg_drop_replication_slot('range_slot')")
    print("PASS active and racing subscription owners and first-slot activation", flush=True)


def reject_publisher(port):
    """Reject unsupported sources before target state or source slot mutation."""
    command = fixture["LISP"] / "pg-lisp-subscribe"
    with owned_server() as source, owned_server() as target, \
            closing(Connection(source.port)) as writer, closing(Connection(target.port)) as reader:
        writer.query("CREATE TABLE ledger(k bigint)")
        writer.query("SELECT pg_create_physical_replication_slot('p17')")
        native = [str(command), "--slot", "p17", "--source-port", str(source.port),
                  "--target-port", str(target.port), "--table", "ledger"]
        result = subprocess.run(native, capture_output=True, text=True, timeout=30)
        assert result.returncode == 1 and "not a replaceable native copy slot" in result.stderr, result
        assert writer.query("SELECT slot_name,slot_type FROM pg_replication_slots") == [["p17", "physical"]]
        verify_no_target_subscription(target, reader)
        with closing(RawConnection(source.port, replication="database")) as client:
            for value, state in (("true", "55006"), ("false", "42710")):
                try:
                    client.query("CREATE_REPLICATION_SLOT p17 LOGICAL pg_lisp_transactional "
                                 f"(snapshot 'export', replace_pending '{value}')")
                except WireError as error:
                    assert error.sqlstate == state, error
                else:
                    raise AssertionError(value)
        assert writer.query("SELECT slot_name,slot_type FROM pg_replication_slots") == [["p17", "physical"]]
        writer.query("SELECT pg_drop_replication_slot('p17')")
        writer.query("DROP TABLE ledger")
        writer.query("CREATE TABLE plain(k bigint)")
        writer.query("CREATE PUBLICATION pub FOR TABLE plain")
        seed(writer.query)
        writer.query("SELECT pg_create_physical_replication_slot('p17')")
        result = subprocess.run(native, capture_output=True, text=True, timeout=30)
        assert result.returncode == 1 and "0A000:" in result.stderr and "partition hierarchy" in result.stderr, result
        assert writer.query("SELECT slot_name,slot_type FROM pg_replication_slots") == [["p17", "physical"]]
        verify_no_target_subscription(target, reader)
        standard_native = [str(command), "--slot", "plain_slot", "--source-port", str(source.port),
                           "--target-port", str(target.port), "--table", "plain",
                           "--mode", "standard", "--publication", "pub"]
        result = subprocess.run(standard_native, capture_output=True, text=True, timeout=30)
        assert result.returncode == 1 and "0A000: logical subscription publisher" in result.stderr, result
        assert writer.query("SELECT slot_name FROM pg_replication_slots") == [["p17"]]
        verify_no_target_subscription(target, reader)
    with closing(Connection(port)) as writer, owned_server() as target, closing(Connection(target.port)) as reader:
        seed(writer.query)
        writer.query("CREATE PUBLICATION pub FOR TABLE ledger")
        standard = [str(command), "--slot", "p17", "--source-port", str(port),
                    "--target-port", str(target.port), "--table", "ledger",
                    "--mode", "standard", "--publication", "pub"]
        result = subprocess.run(standard, capture_output=True, text=True, timeout=30)
        assert result.returncode == 1 and "unsupported standard publication relation" in result.stderr, result
        assert writer.query("SELECT slot_name FROM pg_replication_slots") == []
        verify_no_target_subscription(target, reader)
    print("PASS publisher preflight and guarded native slot replacement", flush=True)


def binary_copy_slot():
    """Exercise the worker's parenthesized slot command and binary copy profile."""
    with owned_server() as source, owned_server() as target, \
            closing(Connection(source.port)) as writer, closing(Connection(target.port)) as reader:
        ddl = "CREATE TABLE plain(k bigint PRIMARY KEY, payload bytea)"
        writer.query(ddl)
        reader.query(ddl)
        writer.query("INSERT INTO plain VALUES(1,'\\xff00')")
        command = [str(fixture["LISP"] / "pg-lisp-subscribe"), "--slot", "binary_slot",
                   "--source-port", str(source.port), "--target-port", str(target.port),
                   "--table", "plain", "--binary-bytea", "--binary-copy"]
        with subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True) as worker:
            try:
                wait_for("binary initial copy", lambda: worker.poll() is not None or
                         reader.query("SELECT count(*) FROM plain") == [["1"]], timeout=20)
                assert worker.poll() is None, worker.stderr.read()
                writer.query("INSERT INTO plain VALUES(2,'\\x0102')")
                wait_for("binary stream", lambda: worker.poll() is not None or
                         reader.query("SELECT count(*) FROM plain") == [["2"]], timeout=20)
                assert worker.poll() is None, worker.stderr.read()
                assert reader.query("SELECT k FROM plain WHERE payload='\\xff00'::bytea") == [["1"]]
                assert reader.query("SELECT k FROM plain WHERE payload='\\x0102'::bytea") == [["2"]]
            finally:
                if worker.poll() is None:
                    worker.terminate()
                worker.communicate(timeout=10)
    print("PASS native binary-bytea slot and binary copy", flush=True)


def standard_c_binary_copy(port):
    """Keep the C publisher's imported copy snapshot usable after preflight."""
    with closing(Connection(port)) as writer, owned_server() as target, closing(Connection(target.port)) as reader:
        ddl = "CREATE TABLE plain(k bigint PRIMARY KEY, payload bytea)"
        writer.query(ddl)
        reader.query(ddl)
        writer.query("CREATE PUBLICATION pub FOR TABLE plain")
        writer.query("INSERT INTO plain VALUES(1,'\\xff00')")
        command = [str(fixture["LISP"] / "pg-lisp-subscribe"), "--slot", "standard_binary",
                   "--source-port", str(port), "--target-port", str(target.port),
                   "--table", "plain", "--mode", "standard", "--publication", "pub", "--binary-copy"]
        with subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True) as worker:
            try:
                wait_for("C standard initial copy", lambda: worker.poll() is not None or
                         reader.query("SELECT count(*) FROM plain") == [["1"]], timeout=20)
                assert worker.poll() is None, worker.stderr.read()
                writer.query("INSERT INTO plain VALUES(2,'\\x0102')")
                wait_for("C standard stream", lambda: worker.poll() is not None or
                         reader.query("SELECT count(*) FROM plain") == [["2"]], timeout=20)
                assert worker.poll() is None, worker.stderr.read()
                assert reader.query("SELECT k FROM plain WHERE payload='\\xff00'::bytea") == [["1"]]
                assert reader.query("SELECT k FROM plain WHERE payload='\\x0102'::bytea") == [["2"]]
                writer.query("CREATE TABLE shadow(k bigint) PARTITION BY RANGE(k)")
                writer.query("CREATE TABLE shadow_leaf PARTITION OF shadow FOR VALUES FROM(0) TO(10)")
                writer.query("ALTER PUBLICATION pub ADD TABLE shadow")
                writer.query("BEGIN")
                writer.query("UPDATE plain SET payload='\\xabcd' WHERE k=1")
                writer.query("INSERT INTO shadow VALUES(3)")
                writer.query("COMMIT")
                wait_for("C publication drift rejection", lambda: worker.poll() is not None, timeout=20)
                assert "unconfigured relation shadow_leaf" in worker.stderr.read()
                assert reader.query("SELECT count(*) FROM plain") == [["2"]]
                assert reader.query("SELECT k FROM plain WHERE payload='\\xff00'::bytea") == [["1"]]
                assert reader.query("SELECT relname FROM pg_class WHERE relname IN ('shadow','shadow_leaf')") == []
            finally:
                if worker.poll() is None:
                    worker.terminate()
                worker.communicate(timeout=10)
    print("PASS C standard source binary copy, stream and publication drift rejection", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("checks require Python assertions")
    with c_server(args.postgres_bin.resolve()) as port:
        crash_cuts(port, (("after-page-images", False),
                          ("after-catalog-transaction-wal-flush", True)))
    with c_server(args.postgres_bin.resolve()) as port:
        crash_cuts(port, (("after-wal-flush", True),))
    with c_server(args.postgres_bin.resolve()) as port:
        reject_publisher(port)
    replay()
    reject_replication()
    race_replication()
    binary_copy_slot()
    with c_server(args.postgres_bin.resolve()) as port:
        standard_c_binary_copy(port)


if __name__ == "__main__":
    main()
