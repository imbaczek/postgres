"""Exercise autovacuum and mandatory freeze on owned test servers."""

import argparse
import contextlib
import os
import random
import re
import runpy
import shutil
import signal
import struct
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch


def read_dead_counter(server, table):
    form = (f'(let ((node (pg::pg-class-relfilenode {table}))) '
            '(sb-thread:with-mutex (pg::*maintenance-counters-lock*) '
            '(let ((entry (gethash node pg::*maintenance-counters*))) '
            '(when entry (pg::maintenance-counters-dead entry)))))')
    return next((int(line) for line in server.control(form).splitlines() if line.isdigit()), None)


def wait_for_dead_counter(server, table, expected):
    deadline = time.monotonic() + 15
    while read_dead_counter(server, table) != expected:
        assert time.monotonic() < deadline, server.control("(pg::autovacuum-status)")
        time.sleep(0.1)


def table_form(name):
    return f'(gethash "{name}" (pg::database-tables (gethash "postgres" (pg::catalog-databases pg::*catalog*))))'


def verify_alter_table_policy(server, connection):
    table = table_form("disabled_probe")
    node = server.control(f'(pg::pg-class-relfilenode {table})')
    definition = f'(pg::catalog-table-definition-sql {table})'
    connection.query("BEGIN")
    connection.query("ALTER TABLE disabled_probe SET (autovacuum_enabled = true), "
                     "RESET (autovacuum_vacuum_threshold)")
    assert "autovacuum_enabled = false" in server.control(definition)
    connection.query("ROLLBACK")
    assert "autovacuum_enabled = false" in server.control(definition)
    assert "autovacuum_vacuum_threshold = 0" in server.control(definition)
    connection.query("ALTER TABLE disabled_probe RESET (autovacuum_enabled)")
    assert "autovacuum_enabled" not in server.control(definition)
    assert server.control(f'(pg::pg-class-relfilenode {table})') == node
    deadline = time.monotonic() + 10
    while read_dead_counter(server, table):
        assert time.monotonic() < deadline, "reset policy did not make the table eligible for vacuum"
        time.sleep(0.25)
    assert connection.query("SELECT id FROM disabled_probe") == [["2"]]
    connection.query("ALTER TABLE disabled_probe SET (autovacuum_enabled = false)")
    connection.query("UPDATE disabled_probe SET id = 3")
    time.sleep(1.25)
    assert "autovacuum_enabled = false" in server.control(definition)
    assert read_dead_counter(server, table) == 1


def verify_retained_dead_estimate(fixture):
    server = fixture["OwnedLisp"]()
    try:
        server.start()
        connect = fixture["Connection"]
        with contextlib.closing(connect(server.port)) as writer:
            writer.query("CREATE TABLE feedback_probe (id integer PRIMARY KEY) WITH (autovacuum_enabled = false)")
            writer.query("INSERT INTO feedback_probe VALUES (1), (2), (3)")
            writer.query("DELETE FROM feedback_probe WHERE id = 1")
        server.stop(immediate=True)
        server.start()
        table = table_form("feedback_probe")
        wait_for_dead_counter(server, table, 1)
        with contextlib.closing(connect(server.port)) as reader, contextlib.closing(connect(server.port)) as writer:
            reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
            assert reader.query("SELECT id FROM feedback_probe ORDER BY id") == [["2"], ["3"]]
            writer.query("DELETE FROM feedback_probe WHERE id = 2")
            assert read_dead_counter(server, table) == 2
            writer.query("VACUUM feedback_probe")
            assert read_dead_counter(server, table) == 1
            index_check = (f'(let ((node (pg::pg-index-relfilenode (first (pg::table-indexes '
                           f'{table} (pg::get-database "postgres")))))) '
                           '(and (null (pg::btree-search node (pg::encode-index-key \'(1) \'(:int4)))) '
                           '(not (null (pg::btree-search node (pg::encode-index-key \'(2) \'(:int4)))))))')
            assert "T" in server.control(index_check).splitlines()
            assert reader.query("SELECT id FROM feedback_probe ORDER BY id") == [["2"], ["3"]]
            reader.query("COMMIT")
            writer.query("VACUUM feedback_probe")
            assert read_dead_counter(server, table) == 0
            assert writer.query("SELECT id FROM feedback_probe") == [["3"]]
    finally:
        server.stop()


def verify_canceled_job(server, connection):
    connection.query("CREATE TABLE canceled_probe (id integer PRIMARY KEY) WITH (autovacuum_enabled = false)")
    connection.query("INSERT INTO canceled_probe VALUES (1), (2)")
    connection.query("DELETE FROM canceled_probe WHERE id = 1")
    probe = f"""(let* ((db (gethash "postgres" (pg::catalog-databases pg::*catalog*)))
                       (table {table_form("canceled_probe")})
                        (node (pg::pg-class-relfilenode table))
                         (job (list db table node (pg::autovacuum-job-key db table node)))
                          (active nil)
                          (phases nil))
                  (pg::call-with-autovacuum-status
                    job (lambda ()
                           (let* ((reporter pg::*vacuum-progress-function*)
                                  (pg::*vacuum-progress-function*
                                    (lambda (phase node scanned total horizon cutoff reclaimed)
                                      (push (list phase scanned reclaimed) phases)
                                      (funcall reporter phase node scanned total horizon cutoff reclaimed))))
                             (pg::run-autovacuum-job
                              job (lambda ()
                                    (setf active (getf (pg::autovacuum-status) :current))
                                    (and (eq (getf active :phase) :scan-heap)
                                         (plusp (getf active :heap-blocks-scanned 0))))))))
                    (assert (equal (reverse phases)
                                   '((:scan-heap 0 0) (:vacuum-indexes 1 0)
                                     (:vacuum-heap 1 0) (:scan-heap 1 1))))
                   (assert (equal (getf active :relation) "canceled_probe"))
                   (assert (eq (getf active :phase) :scan-heap))
                   (assert (= (getf active :heap-relfilenode) node))
                   (assert (= 1 (getf active :heap-blocks-scanned)
                                (getf active :heap-blocks-total)))
                   (assert (<= pg::+first-normal-xid+ (getf active :freeze-cutoff)
                               (getf active :oldest-xmin)))
                   (assert (sb-thread:with-mutex (pg::*relation-lock-mutex*)
                             (null (gethash node pg::*relation-maintainers*))))
                  (let ((status (pg::autovacuum-status)))
                    (list (getf status :current)
                          (getf (getf status :last) :outcome)
                          (getf (getf status :last) :tuples-reclaimed))))"""
    status = server.control(probe)
    assert "(NIL :STOPPED 1)" in status, status
    assert read_dead_counter(server, table_form("canceled_probe")) == 1
    connection.query("VACUUM canceled_probe")
    assert read_dead_counter(server, table_form("canceled_probe")) == 0
    assert connection.query("SELECT id FROM canceled_probe") == [["2"]]


def verify_busy_retry(server, connection):
    connection.query("CREATE TABLE busy_probe (id integer PRIMARY KEY) WITH "
                     "(autovacuum_vacuum_threshold = 0, autovacuum_vacuum_insert_threshold = -1)")
    connection.query("CREATE TABLE busy_unrelated (id integer)")
    connection.query("INSERT INTO busy_probe VALUES (1), (2)")
    table = table_form("busy_probe")
    hold_index = f"""(let* ((db (gethash "postgres" (pg::catalog-databases pg::*catalog*)))
                            (index (first (pg::table-indexes {table} db)))
                            (node (pg::pg-index-relfilenode index)))
                     (multiple-value-bind (nodes token)
                         (pg::acquire-relation-maintenance-locks (list node))
                       (setf (symbol-value 'pg::*busy-probe-release*)
                             (lambda () (pg::release-relation-maintenance-locks nodes token)))
                       :held))"""
    assert ":HELD" in server.control(hold_index)
    outcome = """(let ((job (getf (pg::autovacuum-status) :last)))
                     (when (equal (getf job :relation) "busy_probe")
                       (list (getf job :outcome) (getf job :tuples-reclaimed))))"""
    try:
        connection.query("DELETE FROM busy_probe WHERE id = 1")
        deadline = time.monotonic() + 10
        while "(:BUSY 0)" not in (status := server.control(outcome)):
            assert time.monotonic() < deadline, status
            time.sleep(0.1)
        heap_unowned = f"""(sb-thread:with-mutex (pg::*relation-lock-mutex*)
                             (null (gethash (pg::pg-class-relfilenode {table})
                                            pg::*relation-maintainers*)))"""
        assert "T" in server.control(heap_unowned).splitlines()
        connection.query("INSERT INTO busy_unrelated VALUES (3)")
        assert connection.query("SELECT id FROM busy_unrelated") == [["3"]]
    finally:
        server.control("(unwind-protect (funcall (symbol-value 'pg::*busy-probe-release*)) "
                       "(makunbound 'pg::*busy-probe-release*))")
    deadline = time.monotonic() + 12
    while "(:COMPLETED 1)" not in (status := server.control(outcome)):
        assert time.monotonic() < deadline, status
        time.sleep(0.25)
    assert read_dead_counter(server, table) == 0
    assert connection.query("SELECT id FROM busy_probe") == [["2"]]


def verify_multiple_vacuum_batches(server, connection):
    deleted = 135000
    survivor = deleted + 1
    connection.query("CREATE TABLE batch_probe (id integer PRIMARY KEY) WITH "
                     "(autovacuum_vacuum_threshold = 0, autovacuum_vacuum_insert_threshold = -1)")
    connection.query("CREATE INDEX batch_probe_secondary ON batch_probe (id)")
    for start in range(1, survivor + 1, 500):
        values = ",".join(f"({number})" for number in range(start, min(start + 500, survivor + 1)))
        connection.query("INSERT INTO batch_probe VALUES " + values)
    connection.query(f"DELETE FROM batch_probe WHERE id <= {deleted}")
    completed = f"""(let ((job (getf (pg::autovacuum-status) :last)))
                     (and (equal (getf job :relation) "batch_probe")
                          (eq (getf job :outcome) :completed)
                          (= (getf job :tuples-reclaimed) {deleted})))"""
    deadline = time.monotonic() + 15
    while "T" not in (status := server.control(completed)).splitlines():
        assert time.monotonic() < deadline, status
        time.sleep(0.25)
    table = table_form("batch_probe")
    keys = f"""(let ((db (pg::get-database "postgres")))
                 (loop for index in (pg::table-indexes {table} db)
                       for node = (pg::pg-index-relfilenode index)
                       collect (loop for id in '(1 {deleted} {survivor})
                                     collect (length (pg::btree-search
                                                       node (pg::encode-index-key (list id) '(:int4)))))))"""
    result = server.control(keys)
    assert "((0 0 1) (0 0 1))" in result.splitlines(), result
    assert connection.query("SELECT id FROM batch_probe") == [[str(survivor)]]


def verify_autovacuum_visibility_replay(fixture, *, committed):
    """The last visibility pages and estimates must survive or disappear together."""
    server = fixture["OwnedLisp"]()
    catalog = server.data / "global/pg_catalog.dat"
    point = "after-catalog-wal-flush" if committed else "after-catalog-page-images"
    marker = server.data / f"pg_wal/test-paused-{point}"
    counts = ("SELECT relpages, relallvisible, relallfrozen, reltuples::integer "
              "FROM pg_class WHERE relname='visible_batch'")
    status = f"""
        (let* ((node (pg::pg-class-relfilenode {table_form('visible_batch')}))
               (pages (pg::buf-nblocks node)))
          (when (loop for block below pages
                      always (= (pg::visibilitymap-status node block) {int(committed)}))
            pages))"""
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as db:
            db.query("CREATE TABLE visible_batch (i integer PRIMARY KEY) WITH "
                     "(autovacuum_analyze_threshold=5000, autovacuum_vacuum_insert_threshold=0, "
                     "autovacuum_vacuum_insert_scale_factor=0)")
            [[path]] = db.query("SELECT pg_relation_filepath('visible_batch'::regclass)")
            vm = server.data / (path + ".vm")
            initial = db.query(counts)
            before = catalog.read_bytes()
            server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
            db.query("INSERT INTO visible_batch SELECT i FROM generate_series(1,4000) AS g(i)")
            fixture["wait_for_file"](marker, server.process)
            # A separate maintenance flush would already have applied this page.
            assert not vm.exists() or not vm.stat().st_size
            assert catalog.read_bytes() == before
            server.stop(immediate=True)
        marker.unlink()
        server.parameters = (("autovacuum", "off"),)
        for restart in range(2):
            server.start()
            with contextlib.closing(fixture["Connection"](server.port)) as db:
                result = server.control(status).splitlines()
                [pages] = [line for line in result if line.isdecimal()]
                assert int(pages) > 1
                assert db.query(counts) == ([[pages, pages, "0", "4000"]] if committed else initial)
                assert db.query("SELECT count(*),sum(i) FROM visible_batch") == [["4000", "8002000"]]
                lookup = "SELECT i FROM visible_batch WHERE i=20"
                assert any("visible_batch_pkey" in row[0] for row in db.query("EXPLAIN " + lookup))
                assert db.query(lookup) == [["20"]]
                assert db.observe("INSERT INTO visible_batch VALUES (20)") == ("error", "23505")
                if not restart:
                    db.query("CHECKPOINT")
            server.stop(immediate=True)
    finally:
        server.stop()


def verify_autovacuum_visibility_retry(fixture):
    """A rejected estimate leaves the inserts eligible and publishes the accepted map."""
    server = fixture["OwnedLisp"]()
    table = table_form("visible_retry")
    counts = ("SELECT relpages, relallvisible, reltuples::integer "
              "FROM pg_class WHERE relname='visible_retry'")
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as db:
            db.query("CREATE TABLE visible_retry (i integer) WITH "
                     "(autovacuum_vacuum_insert_threshold=0, autovacuum_vacuum_insert_scale_factor=0)")
            [[path]] = db.query("SELECT pg_relation_filepath('visible_retry'::regclass)")
            initial = db.query(counts)
            server.control(f"""
              (let ((encode #'pg::catalog-image-bytes)
                    (node (pg::pg-class-relfilenode {table})))
                (setf (symbol-value 'pg::*saved-encoder*) encode
                      (symbol-function 'pg::catalog-image-bytes)
                      (lambda (&rest args)
                        (when (and pg::*vacuum-stop-requested-p* (pg::wal-visibility-batch-p node))
                          (error "injected visibility estimate failure"))
                        (apply encode args))))""")
            try:
                db.query("INSERT INTO visible_retry VALUES (1), (2), (3)")
                deadline = time.monotonic() + 15
                while b"injected visibility estimate failure" not in (server.root / "server.log").read_bytes():
                    assert time.monotonic() < deadline, server.control("(pg::autovacuum-status)")
                    time.sleep(.1)
                assert db.query(counts) == initial
                assert read_change_counters(server, table)[:2] == (3, 0)
                assert (server.data / (path + ".vm")).stat().st_size > 0
                state = server.control(f"""
                  (let ((node (pg::pg-class-relfilenode {table})))
                    (list (pg::visibilitymap-status node 0) (pg::wal-visibility-batch-p node)))""")
                assert "(1 NIL)" in state.splitlines(), state
            finally:
                server.control("""(progn
                  (setf (symbol-function 'pg::catalog-image-bytes) (symbol-value 'pg::*saved-encoder*))
                  (makunbound 'pg::*saved-encoder*))""")
            deadline = time.monotonic() + 15
            while db.query(counts) != [["1", "1", "3"]]:
                assert time.monotonic() < deadline, server.control("(pg::autovacuum-status)")
                time.sleep(.1)
            assert read_change_counters(server, table)[:2] == (0, 0)
    finally:
        server.stop()


def verify_ordinary_vacuum(fixture):
    server = fixture["OwnedLisp"]()
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            # Keep reltuples unknown through the 50/51 dead-tuple boundary.
            connection.query("CREATE TABLE ordinary_probe (id integer PRIMARY KEY) WITH "
                             "(autovacuum_analyze_threshold = 101)")
            values = ", ".join(f"({identifier})" for identifier in range(1, 51))
            connection.query("INSERT INTO ordinary_probe VALUES " + values)
            connection.query("UPDATE ordinary_probe SET id = id")
            table = table_form("ordinary_probe")
            time.sleep(1.25)
            assert read_dead_counter(server, table) == 50
            connection.query("UPDATE ordinary_probe SET id = id WHERE id = 1")
            deadline = time.monotonic() + 10
            while read_dead_counter(server, table):
                assert time.monotonic() < deadline, "ordinary vacuum did not reclaim tracked dead tuples"
                time.sleep(0.25)
            assert connection.query("SELECT count(*) FROM ordinary_probe") == [["50"]]
            progress = """(let ((job (getf (pg::autovacuum-status) :last)))
                          (when (equal (getf job :relation) "ordinary_probe")
                            (list (getf job :outcome)
                                  (getf job :tuples-reclaimed)
                                  (and (plusp (getf job :heap-blocks-total))
                                       (= (getf job :heap-blocks-scanned)
                                          (getf job :heap-blocks-total)))
                                  (integerp (getf job :oldest-xmin))
                                  (integerp (getf job :freeze-cutoff)))))"""
            while True:
                status = server.control(progress)
                if "(:COMPLETED 51 T T T)" in status:
                    break
                assert time.monotonic() < deadline, status
                time.sleep(0.1)
            connection.query("CREATE TABLE override_probe (id integer) WITH "
                             "(autovacuum_vacuum_threshold = 0, autovacuum_vacuum_scale_factor = 0.25, "
                             "autovacuum_vacuum_insert_threshold = -1)")
            connection.query("INSERT INTO override_probe VALUES (1)")
            connection.query("UPDATE override_probe SET id = 2")
            deadline = time.monotonic() + 10
            while read_dead_counter(server, table_form("override_probe")):
                assert time.monotonic() < deadline, "zero table threshold did not trigger vacuum"
                time.sleep(0.25)
            connection.query("BEGIN")
            connection.query("CREATE TABLE disabled_probe (id integer) WITH "
                             "(autovacuum_enabled = false, autovacuum_vacuum_threshold = 0)")
            connection.query("COMMIT")
        server.stop(immediate=True)
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            definition = server.control(f'(pg::catalog-table-definition-sql {table_form("disabled_probe")})')
            assert "autovacuum_enabled = false" in definition, definition
            override = server.control(f'(pg::catalog-table-definition-sql {table_form("override_probe")})')
            assert "autovacuum_vacuum_scale_factor = 0.25" in override, override
            connection.query("INSERT INTO disabled_probe VALUES (1)")
            connection.query("UPDATE disabled_probe SET id = 2")
            time.sleep(1.25)
            assert read_dead_counter(server, table_form("disabled_probe")) == 1
            verify_canceled_job(server, connection)
            verify_alter_table_policy(server, connection)
            verify_busy_retry(server, connection)
            verify_multiple_vacuum_batches(server, connection)
            verify_owned_toast(server, connection, fixture)
    finally:
        server.stop()


def verify_server_vacuum_thresholds(fixture):
    server = fixture["OwnedLisp"](parameters=(
        ("autovacuum_vacuum_threshold", "2"),
        ("autovacuum_vacuum_insert_threshold", "-1"),
        ("autovacuum_vacuum_max_threshold", "-1"),
        ("autovacuum_vacuum_scale_factor", "1"),
        ("autovacuum_vacuum_insert_scale_factor", "0.5"),
    ))
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            assert connection.query("SHOW autovacuum_vacuum_insert_threshold") == [["-1"]]
            assert connection.query("SHOW autovacuum_vacuum_max_threshold") == [["-1"]]
            assert connection.query("SHOW autovacuum_vacuum_scale_factor") == [["1"]]
            assert connection.query("SHOW autovacuum_vacuum_insert_scale_factor") == [["0.5"]]
            connection.query("CREATE TABLE global_threshold (id integer)")
            connection.query(
                "CREATE TABLE local_threshold (id integer) WITH (autovacuum_vacuum_threshold = 100)"
            )
            for name in ("global_threshold", "local_threshold"):
                connection.query(f"INSERT INTO {name} VALUES (1), (2), (3)")
                connection.query(f"ANALYZE {name}")
                connection.query(f"UPDATE {name} SET id = id")
            time.sleep(1.25)
            assert read_dead_counter(server, table_form("global_threshold")) == 3
            connection.query("UPDATE global_threshold SET id = id WHERE id <= 2")
            time.sleep(1.25)
            assert read_dead_counter(server, table_form("global_threshold")) == 5
            connection.query("UPDATE global_threshold SET id = id WHERE id = 3")
            deadline = time.monotonic() + 10
            while read_dead_counter(server, table_form("global_threshold")):
                assert time.monotonic() < deadline, "autovacuum did not honor the server threshold"
                time.sleep(0.25)
            assert read_dead_counter(server, table_form("local_threshold")) == 3
            connection.query(
                "CREATE TABLE insert_scale (id integer) WITH "
                "(autovacuum_enabled = false, autovacuum_vacuum_insert_threshold = 1)"
            )
            connection.query("INSERT INTO insert_scale VALUES (1), (2), (3), (4)")
            connection.query("ANALYZE insert_scale")
            connection.query("VACUUM insert_scale")
            connection.query("ALTER TABLE insert_scale SET (autovacuum_enabled = true)")
            table = table_form("insert_scale")
            connection.query("INSERT INTO insert_scale VALUES (5), (6), (7)")
            time.sleep(1.25)
            assert read_change_counters(server, table)[0] == 3
            connection.query("INSERT INTO insert_scale VALUES (8)")
            deadline = time.monotonic() + 10
            while read_change_counters(server, table)[0]:
                assert time.monotonic() < deadline, "autovacuum did not honor the insert scale factor"
                time.sleep(0.25)
            assert connection.query("SELECT count(*) FROM insert_scale") == [["8"]]
    finally:
        server.stop()


def verify_freeze_reloption_bounds(connection):
    from parking_wire import WireError

    connection.query("CREATE TABLE freeze_option_bounds (id integer) WITH (autovacuum_freeze_max_age = 100000)")
    connection.query("ALTER TABLE freeze_option_bounds SET (autovacuum_freeze_max_age = 2000000000)")
    connection.query("ALTER TABLE freeze_option_bounds SET (autovacuum_freeze_max_age = '+100000')")
    connection.query("ALTER TABLE freeze_option_bounds SET (autovacuum_vacuum_threshold = +3)")
    for value in ("'0x186a0'", "'100000.49'", "'100000\v'", "1e5", "99999.5"):
        connection.query(f"ALTER TABLE freeze_option_bounds SET (autovacuum_freeze_max_age = {value})")
    for value in (99999, 2000000001, -1, "'100000oops'", "'99999.49'"):
        try:
            connection.query(f"ALTER TABLE freeze_option_bounds SET (autovacuum_freeze_max_age = {value})")
        except WireError as error:
            assert error.sqlstate == "22023", error
        else:
            raise AssertionError(f"accepted invalid freeze age {value}")
    connection.query("ALTER TABLE freeze_option_bounds RESET (autovacuum_freeze_max_age)")
    for value in ("+0.3", "-0.0", "'0.3'"):
        connection.query(f"ALTER TABLE freeze_option_bounds SET (autovacuum_vacuum_scale_factor = {value})")
    for value in ("-0.3", "'0.3oops'", "'NaN'", "'Infinity'"):
        try:
            connection.query(f"ALTER TABLE freeze_option_bounds SET (autovacuum_vacuum_scale_factor = {value})")
        except WireError as error:
            assert error.sqlstate == "22023", error
        else:
            raise AssertionError(f"accepted invalid scale factor {value}")
    connection.query("DROP TABLE freeze_option_bounds")


def verify_reloption_boolean_syntax(connection):
    from parking_wire import WireError

    connection.query("CREATE TABLE option_boolean_syntax (id integer) WITH (autovacuum_enabled)")
    connection.query("ALTER TABLE option_boolean_syntax RESET (autovacuum_enabled, autovacuum_enabled)")
    for options in (
        "autovacuum_vacuum_threshold",
        "autovacuum_enabled = bogus",
        "autovacuum_enabled = ' true '",
        "autovacuum_enabled = 1.0",
        "autovacuum_enabled = -1",
        '"Autovacuum_enabled" = false',
        "autovacuum_enabled = true, autovacuum_enabled = false",
    ):
        try:
            connection.query(f"ALTER TABLE option_boolean_syntax SET ({options})")
        except WireError as error:
            assert error.sqlstate == "22023", error
        else:
            raise AssertionError(f"accepted invalid relation options {options}")
    connection.query("DROP TABLE option_boolean_syntax")


def verify_reloptions_catalog(connection):
    connection.query("CREATE TABLE visible_policy (payload text) WITH "
                     "(autovacuum_enabled=false, toast.autovacuum_freeze_max_age=100000)")
    sql = ("SELECT heap.reloptions::text, toast.reloptions::text FROM pg_class heap "
           "JOIN pg_class toast ON toast.oid=heap.reltoastrelid WHERE heap.relname='visible_policy'")
    original = [["{autovacuum_enabled=false}", "{autovacuum_freeze_max_age=100000}"]]
    assert connection.query(sql) == original
    connection.query("BEGIN")
    connection.query("ALTER TABLE visible_policy RESET (autovacuum_enabled, toast.autovacuum_freeze_max_age)")
    assert connection.query(sql) == [[None, None]]
    connection.query("ROLLBACK")
    assert connection.query(sql) == original
    connection.query("DROP TABLE visible_policy")


def verify_reloptions(connection):
    verify_reloptions_catalog(connection)
    verify_freeze_reloption_bounds(connection)
    verify_reloption_boolean_syntax(connection)
    connection.query("CREATE TABLE option_toast_age (payload text) WITH "
                     "(autovacuum_freeze_max_age = 200000, toast.autovacuum_freeze_max_age = 100000)")
    connection.query("ALTER TABLE option_toast_age SET (toast.autovacuum_freeze_max_age = 150000)")
    connection.query("ALTER TABLE option_toast_age RESET (toast.autovacuum_freeze_max_age)")
    connection.query("DROP TABLE option_toast_age")


VACUUM_FULL_ESTIMATE = ("SELECT reltuples::integer FROM pg_class "
                        "WHERE relname='vacuum_full_analyze_probe'")


def verify_vacuum_full_result(connection):
    assert connection.query("SELECT id FROM vacuum_full_analyze_probe ORDER BY id") == [["1"], ["3"]]
    assert connection.query(VACUUM_FULL_ESTIMATE) == [["2"]]
    assert connection.query(
        "SELECT relpages, relallvisible, relallfrozen FROM pg_class "
        "WHERE relname='vacuum_full_analyze_probe'"
    ) == [["1", "0", "0"]]


def verify_full_freeze_analyze(connection):
    connection.query("CREATE TABLE vacuum_full_analyze_probe (id integer PRIMARY KEY)")
    assert connection.query(VACUUM_FULL_ESTIMATE) == [["-1"]]
    connection.query("INSERT INTO vacuum_full_analyze_probe VALUES (1), (2), (3)")
    connection.query("DELETE FROM vacuum_full_analyze_probe WHERE id=2")
    connection.query("VACUUM (FULL, FREEZE, ANALYZE) vacuum_full_analyze_probe")
    verify_vacuum_full_result(connection)


def verify_frozen_page_catalog(connection, pages, visible, frozen):
    assert connection.query(
        "SELECT relpages, relallvisible, relallfrozen FROM pg_class "
        "WHERE relname='vacuum_frozen_catalog_probe'"
    ) == [[str(pages), str(visible), str(frozen)]]


def verify_toast_page_catalog(connection, table, pages, visible, frozen, *, tuples=None):
    observed = connection.query(
        "SELECT toast.relpages, toast.relallvisible, toast.relallfrozen, toast.reltuples FROM pg_class heap "
        "JOIN pg_class toast ON toast.oid = heap.reltoastrelid "
        f"WHERE heap.oid = '{table}'::regclass"
    )
    row, = observed
    assert row[:3] == [str(pages), str(visible), str(frozen)], (table, observed)
    if tuples is not None:
        assert float(row[3]) == tuples, (table, observed)


FROZEN_CATALOG_PAYLOAD = "PgLisp!" * 700


def verify_analyze_refreshes_visibility_counts(connection):
    connection.query("INSERT INTO vacuum_frozen_catalog_probe VALUES (2, 'new row')")
    connection.query("ANALYZE vacuum_frozen_catalog_probe")
    verify_frozen_page_catalog(connection, 1, 0, 0)


def verify_delete_external_values(connection):
    connection.query("CREATE TABLE delete_external_probe (id integer, payload text, spare text)")
    connection.query("ALTER TABLE delete_external_probe ALTER COLUMN payload SET STORAGE EXTERNAL")
    connection.query("ALTER TABLE delete_external_probe ALTER COLUMN spare SET STORAGE EXTERNAL")
    payload = FROZEN_CATALOG_PAYLOAD
    connection.query(
        f"INSERT INTO delete_external_probe VALUES (1, '{payload}', '{payload}'), "
        f"(2, '{payload}', '{payload}'), (3, 'alive', '{payload}'), (4, 'return me', '{payload}')"
    )
    connection.query("DELETE FROM delete_external_probe WHERE id = 1")
    connection.query(f"DELETE FROM delete_external_probe WHERE payload = '{payload}'")
    assert connection.query(
        "DELETE FROM delete_external_probe WHERE id = 4 RETURNING spare"
    ) == [[payload]]
    assert connection.query("SELECT id, payload, spare FROM delete_external_probe") == [
        ["3", "alive", payload]
    ]
    connection.query("DROP TABLE delete_external_probe")


def verify_delete_rechecks_external_predicate(fixture, port, admin, server=None):
    from subqueries_concurrency import wait_for_lock

    name = "delete_external_recheck"
    payload = FROZEN_CATALOG_PAYLOAD
    admin.query(f"CREATE TABLE {name} (id integer PRIMARY KEY, marker integer, payload text) "
                "WITH (autovacuum_enabled = false)")
    admin.query(f"ALTER TABLE {name} ALTER COLUMN payload SET STORAGE EXTERNAL")
    admin.query(f"INSERT INTO {name} VALUES (1, 0, '{payload}')")
    with (contextlib.closing(fixture["Connection"](port)) as writer,
          contextlib.closing(fixture["Connection"](port)) as reader,
          ThreadPoolExecutor(max_workers=1) as pool):
        writer.query("BEGIN")
        writer.query(f"UPDATE {name} SET marker = 1 WHERE id = 1")
        deleting = pool.submit(reader.observe, f"DELETE FROM {name} WHERE payload = '{payload}'")
        try:
            wait_for_lock(admin, deleting, reader.backend_pid, server is not None,
                          Path(__file__).resolve().parents[1], server.control_socket if server else None)
            writer.query("COMMIT")
        finally:
            writer.query("ROLLBACK")
        assert deleting.result(timeout=10)[-1] == ["DELETE 1"]
    assert admin.query(f"SELECT id FROM {name}") == []
    admin.query(f"VACUUM {name}")
    if server:
        table = table_form(name)
        slots = server.control(f"""
          (let ((node (pg::pg-toast-relfilenode (pg::pg-class-toast {table}))))
            (loop for block below (pg::buf-nblocks node)
                  sum (pg::with-buf-read-page (page node block)
                        (loop for slot from 1 to (pg::page-lp-count page)
                              count (/= (nth-value 1 (pg::page-get-lp page slot)) pg::+lp-unused+)))))
        """)
        assert "0" in slots.splitlines(), slots
    admin.query(f"DROP TABLE {name}")


def frozen_catalog_horizons(connection):
    rows = connection.query(
        "SELECT heap.relfrozenxid, toast.relfrozenxid FROM pg_class heap "
        "JOIN pg_class toast ON toast.oid=heap.reltoastrelid "
        "WHERE heap.relname='vacuum_frozen_catalog_probe'"
    )
    assert len(rows) == 1
    return tuple(map(int, rows[0]))


def prepare_frozen_page_catalog(fixture, port, connection):
    connection.query("CREATE TABLE vacuum_frozen_catalog_probe (id integer, payload text)")
    connection.query("ALTER TABLE vacuum_frozen_catalog_probe ALTER COLUMN payload SET STORAGE EXTERNAL")
    with contextlib.closing(fixture["Connection"](port)) as reader:
        reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
        assert reader.query("SELECT id FROM vacuum_frozen_catalog_probe") == []
        connection.query(f"INSERT INTO vacuum_frozen_catalog_probe VALUES (1, '{FROZEN_CATALOG_PAYLOAD}')")
        verify_frozen_page_catalog(connection, 0, 0, 0)
        connection.query("VACUUM vacuum_frozen_catalog_probe")
        verify_frozen_page_catalog(connection, 1, 0, 0)
        assert reader.query("SELECT id FROM vacuum_frozen_catalog_probe") == []
        reader.query("COMMIT")
    connection.query("VACUUM vacuum_frozen_catalog_probe")
    verify_frozen_page_catalog(connection, 1, 1, 0)
    before = frozen_catalog_horizons(connection)
    connection.query("VACUUM FREEZE vacuum_frozen_catalog_probe")
    verify_frozen_page_catalog(connection, 1, 1, 1)
    verify_toast_page_catalog(connection, "vacuum_frozen_catalog_probe", 1, 1, 1, tuples=3)
    after = frozen_catalog_horizons(connection)
    assert all(3 <= old < new for old, new in zip(before, after, strict=True)), (before, after)
    return after


def verify_analyze_revalidates_relation(fixture, server, connection, *, replace,
                                        pause="before-vacuum-analyze"):
    connection.query("CREATE TABLE vacuum_reused_name (id integer)")
    connection.query("INSERT INTO vacuum_reused_name VALUES (1)")
    wal = server.data / "pg_wal"
    marker = wal / f"test-paused-{pause}"
    resume = wal / f"test-resume-{pause}"
    marker.unlink(missing_ok=True)
    resume.unlink(missing_ok=True)
    server.control(f'(setf pg::*wal-test-pause-at* "{pause}")')
    with contextlib.closing(fixture["Connection"](server.port)) as worker:
        with ThreadPoolExecutor(max_workers=1) as pool:
            vacuum = pool.submit(worker.query, "VACUUM ANALYZE vacuum_reused_name")
            try:
                deadline = time.monotonic() + 10
                while not marker.exists():
                    if vacuum.done():
                        vacuum.result()
                        raise AssertionError("VACUUM did not pause before ANALYZE")
                    assert time.monotonic() < deadline, "VACUUM did not reach the ANALYZE boundary"
                    time.sleep(0.05)
                if replace:
                    connection.query("DROP TABLE vacuum_reused_name")
                    connection.query("CREATE TABLE vacuum_reused_name (id integer)")
                    connection.query("INSERT INTO vacuum_reused_name VALUES (2), (3)")
                else:
                    connection.query("ALTER TABLE vacuum_reused_name ADD COLUMN revision bigint DEFAULT 7")
            finally:
                resume.touch()
            vacuum.result(timeout=10)
        assert connection.query(
            "SELECT reltuples::integer FROM pg_class WHERE relname='vacuum_reused_name'"
        ) == [["-1" if replace else "1"]]
        if not replace:
            assert connection.query("SELECT id, revision FROM vacuum_reused_name") == [["1", "7"]]
        connection.query("DROP TABLE vacuum_reused_name")


def verify_scale_factor_rounding(connection, server=None):
    table = "vacuum_round_probe"
    # Keep both engines' row estimates stable while the dead count is at equality.
    connection.query(f"CREATE TABLE {table} (id integer) WITH (autovacuum_enabled = false, "
                     "autovacuum_vacuum_threshold = 0, autovacuum_vacuum_max_threshold = -1, "
                     "autovacuum_vacuum_scale_factor = 0.7, autovacuum_vacuum_insert_threshold = -1, "
                     "autovacuum_analyze_threshold = 10000)")
    try:
        connection.query(f"INSERT INTO {table} VALUES " + ",".join(f"({row})" for row in range(1, 91)))
        connection.query(f"ANALYZE {table}")
        assert connection.query(
            f"SELECT reltuples::integer FROM pg_class WHERE relname = '{table}'") == [["90"]]

        def read_count():
            if server is not None:
                return read_dead_counter(server, table_form(table))
            return int(connection.query(
                f"SELECT n_dead_tup FROM pg_stat_user_tables WHERE relname = '{table}'")[0][0])

        connection.query(f"DELETE FROM {table} WHERE id <= 63")
        if server is None:
            connection.query("SELECT pg_stat_force_next_flush()")
        connection.query(f"ALTER TABLE {table} RESET (autovacuum_enabled)")
        time.sleep(2.5)
        assert (count := read_count()) == 63, count
        connection.query(f"DELETE FROM {table} WHERE id = 64")
        if server is None:
            connection.query("SELECT pg_stat_force_next_flush()")
        deadline = time.monotonic() + 20
        while (count := read_count()) != 0:
            assert time.monotonic() < deadline, count
            time.sleep(0.1)
        assert connection.query(f"SELECT count(*) FROM {table}") == [["26"]]
    finally:
        connection.query(f"DROP TABLE {table}")


def verify_freeze_with_external_snapshot(fixture, port, writer):
    table = "vacuum_snapshot_external"
    payload = FROZEN_CATALOG_PAYLOAD
    writer.query(
        f"CREATE TABLE {table} (id integer PRIMARY KEY, payload text) "
        "WITH (autovacuum_enabled = false)"
    )
    writer.query(f"ALTER TABLE {table} ALTER COLUMN payload SET STORAGE EXTERNAL")
    writer.query(f"INSERT INTO {table} VALUES (1, '{payload}'), (2, 'survivor')")
    catalog = f"SELECT relallvisible, relallfrozen FROM pg_class WHERE oid = '{table}'::regclass"
    with contextlib.closing(fixture["Connection"](port)) as reader:
        reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
        assert reader.query(f"SELECT id FROM {table} WHERE id = 1") == [["1"]]
        writer.query(f"DELETE FROM {table} WHERE id = 1")
        writer.query(f"VACUUM (FREEZE) {table}")
        assert writer.query(catalog) == [["0", "0"]]
        assert reader.query(f"SELECT payload FROM {table} WHERE id = 1") == [[payload]]
        assert writer.query(f"SELECT id, payload FROM {table} ORDER BY id") == [["2", "survivor"]]
        reader.query("COMMIT")
    writer.query(f"VACUUM (FREEZE) {table}")
    assert writer.query(catalog) == [["1", "1"]]
    assert writer.query(f"SELECT id, payload FROM {table} ORDER BY id") == [["2", "survivor"]]
    writer.query(f"DROP TABLE {table}")


def prepare_full_toast_rewrite(connection):
    name = "vacuum_full_toast_probe"
    connection.query(f"CREATE TABLE {name} (id integer PRIMARY KEY, payload text) "
                     "WITH (autovacuum_enabled = false)")
    connection.query(f"ALTER TABLE {name} ALTER COLUMN payload SET STORAGE EXTERNAL")
    connection.query(f"INSERT INTO {name} VALUES (1, '{FROZEN_CATALOG_PAYLOAD}'), "
                     f"(2, '{FROZEN_CATALOG_PAYLOAD}')")
    connection.query(f"VACUUM (FREEZE) {name}")
    verify_toast_page_catalog(connection, name, 2, 2, 2, tuples=6)
    identity = (
        "SELECT toast.relfilenode FROM pg_class heap JOIN pg_class toast ON toast.oid = heap.reltoastrelid "
        f"WHERE heap.oid = '{name}'::regclass"
    )
    old_node = connection.query(identity)
    connection.query(f"DELETE FROM {name} WHERE id = 2")
    connection.query(f"VACUUM (FULL, FREEZE) {name}")
    assert connection.query(identity) != old_node
    verify_toast_page_catalog(connection, name, 0, 0, 0, tuples=-1)


def verify_full_toast_rewrite(connection):
    name = "vacuum_full_toast_probe"
    verify_toast_page_catalog(connection, name, 0, 0, 0, tuples=-1)
    assert connection.query(f"SELECT id, payload FROM {name}") == [["1", FROZEN_CATALOG_PAYLOAD]]
    connection.query(f"VACUUM (FREEZE) {name}")
    verify_toast_page_catalog(connection, name, 1, 1, 1, tuples=3)


def verify_new_heap_freeze_horizons(fixture, port, connection):
    payload = "".join(random.Random(14).choices("abcdefghijklmnopqrstuvwxyz0123456789", k=5000))
    horizon_query = (
        "SELECT heap.relfrozenxid, toast.relfrozenxid FROM pg_catalog.pg_class heap "
        "JOIN pg_catalog.pg_class toast ON toast.oid = heap.reltoastrelid "
        "WHERE heap.oid = 'vacuum_new_heap_horizon'::regclass"
    )
    connection.query("CREATE TABLE vacuum_horizon_anchor (id integer)")
    connection.query("BEGIN")
    connection.query("INSERT INTO vacuum_horizon_anchor VALUES (1)")
    [[creator]] = connection.query("SELECT txid_current()")
    connection.query("CREATE TABLE vacuum_new_heap_horizon (id integer, payload text)")
    connection.query(f"INSERT INTO vacuum_new_heap_horizon VALUES (1, '{payload}')")
    [horizons] = connection.query(horizon_query)
    assert all(3 <= int(horizon) <= int(creator) for horizon in horizons), (creator, horizons)
    connection.query("COMMIT")
    connection.query("BEGIN")
    connection.query("INSERT INTO vacuum_horizon_anchor VALUES (2)")
    [[writer]] = connection.query("SELECT txid_current()")
    with contextlib.closing(fixture["Connection"](port)) as rewriter:
        rewriter.query("ALTER TABLE vacuum_new_heap_horizon ALTER COLUMN id TYPE bigint")
        [horizons] = rewriter.query(horizon_query)
        assert all(3 <= int(horizon) <= int(writer) for horizon in horizons), (writer, horizons)
    connection.query(f"INSERT INTO vacuum_new_heap_horizon VALUES (2, '{payload[::-1]}')")
    connection.query("COMMIT")
    assert connection.query("SELECT id, payload FROM vacuum_new_heap_horizon ORDER BY id") == [
        ["1", payload], ["2", payload[::-1]]
    ]
    connection.query("DROP TABLE vacuum_new_heap_horizon, vacuum_horizon_anchor")


def verify_reloptions_on_servers(fixture, postgres_bin):
    client_fixture = runpy.run_path(str(Path(__file__).with_name("interop") / "client-capabilities.py"))
    with client_fixture["owned_c_server"](postgres_bin) as (port, restart):
        with contextlib.closing(fixture["Connection"](port)) as connection:
            verify_new_heap_freeze_horizons(fixture, port, connection)
            verify_reloptions(connection)
            verify_full_freeze_analyze(connection)
            prepare_full_toast_rewrite(connection)
            reference_horizon = prepare_frozen_page_catalog(fixture, port, connection)
            # Make C's in-place catalog estimates durable before immediate shutdown.
            connection.query("CHECKPOINT")
        restart()
        with contextlib.closing(fixture["Connection"](port)) as connection:
            verify_vacuum_full_result(connection)
            verify_full_toast_rewrite(connection)
            verify_frozen_page_catalog(connection, 1, 1, 1)
            verify_toast_page_catalog(connection, "vacuum_frozen_catalog_probe", 1, 1, 1, tuples=3)
            assert frozen_catalog_horizons(connection) == reference_horizon
            assert connection.query("SELECT payload FROM vacuum_frozen_catalog_probe") == [[FROZEN_CATALOG_PAYLOAD]]
            verify_analyze_refreshes_visibility_counts(connection)
            verify_delete_external_values(connection)
            verify_delete_rechecks_external_predicate(fixture, port, connection)
            verify_freeze_with_external_snapshot(fixture, port, connection)
            verify_reference_threshold_reload(connection)
            verify_reference_toast_dispatch(connection)
            verify_scale_factor_rounding(connection)
        restart()
        with contextlib.closing(fixture["Connection"](port)) as connection:
            assert connection.query(autovacuum_freeze_setting_query()) == [["100000", "f"]]

    server = fixture["OwnedLisp"]()
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            verify_new_heap_freeze_horizons(fixture, server.port, connection)
            verify_reloptions(connection)
            verify_full_freeze_analyze(connection)
            prepare_full_toast_rewrite(connection)
            lisp_horizon = prepare_frozen_page_catalog(fixture, server.port, connection)
        server.stop(immediate=True)
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            verify_vacuum_full_result(connection)
            table = table_form("vacuum_full_toast_probe")
            estimate = server.control(f"(pg::pg-toast-vacuum-page-estimate (pg::pg-class-toast {table}))")
            assert "NIL" in estimate.splitlines(), estimate
            verify_full_toast_rewrite(connection)
            verify_frozen_page_catalog(connection, 1, 1, 1)
            verify_toast_page_catalog(connection, "vacuum_frozen_catalog_probe", 1, 1, 1, tuples=3)
            assert frozen_catalog_horizons(connection) == lisp_horizon
            assert connection.query("SELECT payload FROM vacuum_frozen_catalog_probe") == [[FROZEN_CATALOG_PAYLOAD]]
            verify_analyze_refreshes_visibility_counts(connection)
            verify_delete_external_values(connection)
            verify_delete_rechecks_external_predicate(fixture, server.port, connection, server)
            verify_freeze_with_external_snapshot(fixture, server.port, connection)
            verify_analyze_revalidates_relation(fixture, server, connection, replace=True)
            verify_analyze_revalidates_relation(fixture, server, connection, replace=False)
            verify_analyze_revalidates_relation(
                fixture, server, connection, replace=True, pause="after-vacuum-analyze-lookup")
            verify_analyze_revalidates_relation(
                fixture, server, connection, replace=False, pause="after-vacuum-analyze-lookup")
            verify_scale_factor_rounding(connection, server)
            verify_lisp_toast_dispatch(server, connection)
    finally:
        server.stop()
    verify_threshold_reload(fixture)


def verify_maintenance_target_identity(fixture, server, connection):
    for name in ("maintenance_first", "maintenance_reused", "maintenance_rewritten"):
        connection.query(f"CREATE TABLE {name} (id integer PRIMARY KEY)")
        connection.query(f"INSERT INTO {name} VALUES (1)")
    catalog = "SELECT oid, reltuples::integer FROM pg_class WHERE oid = '{}'::regclass"
    old_oid = connection.query(catalog.format("maintenance_reused"))[0][0]
    rewritten_oid = connection.query(catalog.format("maintenance_rewritten"))[0][0]
    pause = "before-vacuum-analyze"
    wal = server.data / "pg_wal"
    marker = wal / f"test-paused-{pause}"
    resume = wal / f"test-resume-{pause}"
    marker.unlink(missing_ok=True)
    resume.unlink(missing_ok=True)
    server.control(f'(setf pg::*wal-test-pause-at* "{pause}")')
    with contextlib.closing(fixture["Connection"](server.port)) as worker:
        notices = []
        receive = worker.receive

        def capture_notice():
            kind, body = receive()
            if kind == b"N":
                fields = worker.error_fields(body)
                notices.append((fields.get("S"), fields.get("C"), fields.get("M")))
            return kind, body

        with patch.object(worker, "receive", capture_notice), ThreadPoolExecutor(max_workers=1) as pool:
            vacuum = pool.submit(
                worker.query,
                "VACUUM (FREEZE, ANALYZE) public.maintenance_first, "
                "public.maintenance_reused, public.maintenance_rewritten",
            )
            try:
                fixture["wait_for_file"](marker, server.process)
                connection.query("SET statement_timeout = '2s'")
                connection.query("DROP TABLE maintenance_reused")
                connection.query("CREATE TABLE maintenance_reused (id integer PRIMARY KEY)")
                connection.query("INSERT INTO maintenance_reused VALUES (10), (11)")
                connection.query("TRUNCATE maintenance_rewritten")
                connection.query("INSERT INTO maintenance_rewritten VALUES (20), (21)")
            finally:
                try:
                    server.control("(setf pg::*wal-test-pause-at* nil)")
                finally:
                    resume.touch()
            vacuum.result(timeout=10)
        assert notices == [
            ("WARNING", "42P01", 'skipping vacuum of "maintenance_reused" --- relation no longer exists')
        ]
    connection.query("RESET statement_timeout")
    new_oid, unchanged_estimate = connection.query(catalog.format("maintenance_reused"))[0]
    assert new_oid != old_oid and unchanged_estimate == "-1"
    assert connection.query(catalog.format("maintenance_rewritten")) == [[rewritten_oid, "2"]]
    pages, frozen = connection.query(
        "SELECT relpages, relallfrozen FROM pg_class WHERE oid = 'maintenance_rewritten'::regclass"
    )[0]
    assert int(pages) > 0 and pages == frozen
    assert connection.query("SELECT id FROM maintenance_reused ORDER BY id") == [["10"], ["11"]]
    assert connection.query("SELECT id FROM maintenance_rewritten ORDER BY id") == [["20"], ["21"]]


def verify_vacuum_relation_targets(fixture):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("CREATE TABLE vacuum_target_probe (id integer PRIMARY KEY, payload text)")
            connection.query("ALTER TABLE vacuum_target_probe ALTER COLUMN payload SET STORAGE EXTERNAL")
            connection.query(f"INSERT INTO vacuum_target_probe VALUES (1, '{FROZEN_CATALOG_PAYLOAD}')")
            table = table_form("vacuum_target_probe")
            inserted, dead, live = read_change_counters(server, table, toast=True)
            assert inserted == live and inserted > 1 and dead == 0
            outcome = server.control(f"""
              (let* ((database (pg::get-database "postgres"))
                     (table {table})
                     (node (pg::pg-class-relfilenode table))
                     (toast (pg::pg-class-toast table))
                     (heap-before (pg::pg-class-relfrozenxid table))
                     (toast-before (pg::pg-toast-relfrozenxid toast))
                     (cutoff (pg::next-full-xid)))
                (pg::vacuum-database-table database table node :forced-horizon cutoff :target :toast)
                (assert (= heap-before (pg::pg-class-relfrozenxid table)))
                (assert (< toast-before (pg::pg-toast-relfrozenxid toast)))
                (let ((toast-after (pg::pg-toast-relfrozenxid toast)))
                  (pg::vacuum-database-table database table node :forced-horizon cutoff :target :heap)
                  (assert (< heap-before (pg::pg-class-relfrozenxid table)))
                  (assert (= toast-after (pg::pg-toast-relfrozenxid toast))))
                :separate-targets)
            """)
            assert ":SEPARATE-TARGETS" in outcome, outcome
            verify_toast_page_catalog(connection, "vacuum_target_probe", 1, 1, 1)
            assert connection.query("SELECT payload FROM vacuum_target_probe") == [[FROZEN_CATALOG_PAYLOAD]]
            connection.query("CREATE TABLE vacuum_target_aux (id integer PRIMARY KEY)")
            connection.query("INSERT INTO vacuum_target_aux VALUES (1), (2)")
            before, = connection.query(
                "SELECT relfrozenxid FROM pg_class WHERE oid = 'vacuum_target_aux'::regclass"
            )[0]
            connection.query("VACUUM (FREEZE) public.vacuum_target_probe, public.vacuum_target_aux")
            after, pages, frozen = connection.query(
                "SELECT relfrozenxid, relpages, relallfrozen FROM pg_class "
                "WHERE oid = 'vacuum_target_aux'::regclass"
            )[0]
            assert int(after) > int(before) and int(pages) > 0 and pages == frozen
            assert connection.query("SELECT id FROM vacuum_target_aux ORDER BY id") == [["1"], ["2"]]
            verify_toast_page_catalog(connection, "vacuum_target_probe", 1, 1, 1, tuples=3)
            assert read_change_counters(server, table, toast=True) == (0, 0, inserted)
            connection.query("BEGIN")
            connection.query("DELETE FROM vacuum_target_probe WHERE id = 1")
            connection.query("ROLLBACK")
            assert read_change_counters(server, table, toast=True) == (0, 0, inserted)
            connection.query("BEGIN")
            connection.query("SAVEPOINT discard_value")
            connection.query(f"INSERT INTO vacuum_target_probe VALUES (2, '{FROZEN_CATALOG_PAYLOAD}')")
            connection.query("ROLLBACK TO SAVEPOINT discard_value")
            connection.query("COMMIT")
            assert read_change_counters(server, table, toast=True) == (0, inserted, inserted)
            connection.query("DELETE FROM vacuum_target_probe WHERE id = 1")
            assert read_change_counters(server, table, toast=True) == (0, 2 * inserted, 0)
            connection.query("VACUUM (FREEZE) vacuum_target_probe")
            assert read_change_counters(server, table, toast=True) == (0, 0, 0)
            connection.query(f"INSERT INTO vacuum_target_probe VALUES (3, '{FROZEN_CATALOG_PAYLOAD}')")
            connection.query("BEGIN")
            connection.query("TRUNCATE vacuum_target_probe")
            connection.query("ROLLBACK")
            assert read_change_counters(server, table, toast=True) == (inserted, 0, inserted)
            connection.query("BEGIN")
            connection.query("TRUNCATE vacuum_target_probe")
            connection.query(f"INSERT INTO vacuum_target_probe VALUES (4, '{FROZEN_CATALOG_PAYLOAD}')")
            connection.query(f"INSERT INTO vacuum_target_probe VALUES (5, '{FROZEN_CATALOG_PAYLOAD}')")
            connection.query("COMMIT")
            assert read_change_counters(server, table, toast=True) == (2 * inserted, 0, 2 * inserted)
            assert connection.query("SELECT id, payload FROM vacuum_target_probe ORDER BY id") == [
                ["4", FROZEN_CATALOG_PAYLOAD], ["5", FROZEN_CATALOG_PAYLOAD]
            ]
            connection.query("TRUNCATE vacuum_target_probe")
            assert read_change_counters(server, table, toast=True) == (0, 0, 0)
            verify_toast_page_catalog(connection, "vacuum_target_probe", 0, 0, 0)
            verify_maintenance_target_identity(fixture, server, connection)
    finally:
        server.stop()


def verify_toast_freeze_deadline(fixture, *, hold_parent_index=True):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    try:
        server.start()
        table = table_form("toast_age_probe")
        heap_horizon = f"(pg::pg-class-relfrozenxid {table})"
        horizon = f"(pg::pg-toast-relfrozenxid (pg::pg-class-toast {table}))"
        cached_deadline = "pg::*catalog-earliest-table-freeze-deadline*"
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("CREATE TABLE toast_age_probe (id integer PRIMARY KEY, payload text) WITH "
                             "(autovacuum_freeze_max_age = 300000, toast.autovacuum_freeze_max_age = 100000)")
            connection.query("ALTER TABLE toast_age_probe ALTER COLUMN payload SET STORAGE EXTERNAL")
            payload = "PgLisp!" * 1024
            connection.query(f"INSERT INTO toast_age_probe VALUES (1, '{payload}')")
            original_heap = next(int(line) for line in server.control(heap_horizon).splitlines()
                                 if line.isdigit())
            original = next(int(line) for line in server.control(horizon).splitlines() if line.isdigit())
            next_xid = next(int(line) for line in server.control("(pg::next-full-xid)").splitlines()
                            if line.isdigit())
            age_boundary = original + 100001
            explicit_deadline = str(original + 100000)
            assert explicit_deadline in server.control(cached_deadline).splitlines()
            connection.query("BEGIN")
            connection.query("ALTER TABLE toast_age_probe RESET (toast.autovacuum_freeze_max_age)")
            assert explicit_deadline in server.control(cached_deadline).splitlines()
            connection.query("ROLLBACK")
            assert explicit_deadline in server.control(cached_deadline).splitlines()
            if hold_parent_index:
                assert ":HELD" in server.control(f"""
              (let* ((database (pg::get-database "postgres"))
                     (index (first (pg::table-indexes {table} database)))
                     (node (pg::pg-index-relfilenode index)))
                (multiple-value-bind (nodes token)
                    (pg::acquire-relation-maintenance-locks (list node))
                  (setf (symbol-value 'pg::*toast-age-release-index*)
                        (lambda () (pg::release-relation-maintenance-locks nodes token)))
                  :held))
                """)
            server.control(f"(sb-thread:with-mutex (pg::*xid-lock*) (setf pg::*next-xid* {age_boundary}))")
            try:
                deadline = time.monotonic() + 15
                while True:
                    current = next(int(line) for line in server.control(
                        f"(pg::with-write-lock {horizon})").splitlines() if line.isdigit())
                    if current >= age_boundary - 50000:
                        break
                    assert time.monotonic() < deadline, (original, current, server.control("(pg::autovacuum-status)"))
                    time.sleep(0.25)
                assert connection.query("SELECT payload FROM toast_age_probe") == [[payload]]
                assert str(original_heap) in server.control(heap_horizon).splitlines()
                assert connection.query(
                    "SELECT relpages FROM pg_class WHERE oid = 'toast_age_probe'::regclass"
                ) == [["0"]]
            finally:
                server.control(f"(sb-thread:with-mutex (pg::*xid-lock*) (setf pg::*next-xid* {next_xid}))")
                if hold_parent_index:
                    server.control("(unwind-protect (funcall (symbol-value 'pg::*toast-age-release-index*)) "
                                   "(makunbound 'pg::*toast-age-release-index*))")
                server.control(f"(pg::with-write-catalog-locks "
                               f"(setf {horizon} {original} {heap_horizon} {original_heap}) (pg::save-catalog))")
        server.stop(immediate=True)
        server.start()
        assert explicit_deadline in server.control(cached_deadline).splitlines()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            assert connection.query("SELECT payload FROM toast_age_probe") == [[payload]]
            connection.query("ALTER TABLE toast_age_probe RESET (toast.autovacuum_freeze_max_age)")
            inherited = str(min(original, original_heap) + 300000)
            assert inherited in server.control(cached_deadline).splitlines()
    finally:
        server.stop()


def autovacuum_freeze_setting_query():
    return (
        "SELECT setting, pending_restart FROM pg_settings "
        "WHERE name = 'autovacuum_freeze_max_age'"
    )


RELOAD_TABLES = (
    ("threshold_reload", "autovacuum_vacuum_max_threshold = -1", 3),
    ("cap_reload", "autovacuum_vacuum_threshold = 100", 3),
    ("dead_scale_reload", "autovacuum_vacuum_threshold = 2, autovacuum_vacuum_max_threshold = -1", 20),
)
INSERT_RELOAD_ROWS = {"insert_reload": 3, "insert_scale_reload": 23}
RELOAD_SETTINGS = (
    "autovacuum_vacuum_threshold = 2",
    "autovacuum_vacuum_scale_factor = 0",
    "autovacuum_vacuum_max_threshold = 2",
    "autovacuum_vacuum_insert_threshold = 2",
    "autovacuum_vacuum_insert_scale_factor = 0",
    "autovacuum_freeze_max_age = 100000",
)


def populate_threshold_reload_tables(connection, *, reference=False):
    for name, option, row_count in RELOAD_TABLES:
        connection.query(f"CREATE TABLE {name} (id integer) "
                         f"WITH ({option}, autovacuum_vacuum_insert_threshold = -1)")
        rows = ", ".join(f"({value})" for value in range(1, row_count + 1))
        connection.query(f"INSERT INTO {name} VALUES {rows}")
        connection.query(f"ANALYZE {name}")
        connection.query(f"UPDATE {name} SET id = id WHERE id <= 3")
    connection.query("CREATE TABLE insert_reload (id integer)")
    connection.query("CREATE TABLE insert_scale_reload (id integer) "
                     "WITH (autovacuum_enabled = false, autovacuum_vacuum_insert_threshold = 2)")
    rows = ", ".join(f"({value})" for value in range(1, 21))
    connection.query(f"INSERT INTO insert_scale_reload VALUES {rows}")
    if reference:
        connection.query("SELECT pg_stat_force_next_flush()")
    connection.query("VACUUM ANALYZE insert_scale_reload")
    connection.query("ALTER TABLE insert_scale_reload SET (autovacuum_enabled = true)")
    for name in INSERT_RELOAD_ROWS:
        connection.query(f"INSERT INTO {name} VALUES (21), (22), (23)")


def assert_reloaded_thresholds(connection):
    for setting in RELOAD_SETTINGS[:-1]:
        name, value = setting.split(" = ")
        assert connection.query(f"SHOW {name}") == [[value]]


def verify_reference_threshold_reload(connection):
    connection.query("ALTER SYSTEM SET autovacuum_naptime = '1s'")
    populate_threshold_reload_tables(connection, reference=True)
    connection.query("SELECT pg_stat_force_next_flush()")
    for name, _, _ in RELOAD_TABLES:
        assert connection.query(
            f"SELECT n_dead_tup, last_autovacuum IS NULL FROM pg_stat_user_tables WHERE relname='{name}'"
        ) == [["3", "t"]]
    insert_stats = {
        name: ("SELECT n_ins_since_vacuum, last_autovacuum IS NOT NULL "
               f"FROM pg_stat_user_tables WHERE relname='{name}'")
        for name in INSERT_RELOAD_ROWS
    }
    for name, query in insert_stats.items():
        stats = connection.query(query)
        assert stats == [["3", "f"]], (name, stats)
    for setting in RELOAD_SETTINGS:
        connection.query(f"ALTER SYSTEM SET {setting}")
    connection.query("SELECT pg_reload_conf()")
    deadline = time.monotonic() + 30
    while connection.query(autovacuum_freeze_setting_query()) != [["200000000", "t"]]:
        assert time.monotonic() < deadline, "reference freeze setting did not report pending restart"
        time.sleep(0.25)
    assert_reloaded_thresholds(connection)
    for name, _, row_count in RELOAD_TABLES:
        query = f"SELECT n_dead_tup, last_autovacuum IS NOT NULL FROM pg_stat_user_tables WHERE relname='{name}'"
        while connection.query(query) != [["0", "t"]]:
            assert time.monotonic() < deadline, f"reference worker did not vacuum {name} after reload"
            time.sleep(0.25)
        assert connection.query(f"SELECT count(*) FROM {name}") == [[str(row_count)]]
    for name, query in insert_stats.items():
        while connection.query(query) != [["0", "t"]]:
            assert time.monotonic() < deadline, f"reference worker did not vacuum {name} after reload"
            time.sleep(0.25)
        assert connection.query(f"SELECT count(*) FROM {name}") == [[str(INSERT_RELOAD_ROWS[name])]]


TOAST_DISPATCH_CASES = (
    ("vacuum_heap_only", "true", 0, {"autovacuum_enabled": "false"}, True),
    ("vacuum_toast_only", "false", 100,
     {"autovacuum_enabled": "true", "autovacuum_vacuum_threshold": "0"}, False),
    ("vacuum_toast_cap", "true", 100, {"autovacuum_vacuum_max_threshold": "0"}, False),
    ("vacuum_toast_inherited", "true", 1, {}, False),
)


def populate_toast_dispatch_probe(connection, table, heap_enabled, base, overrides):
    toast_options = "".join(f", toast.{key} = {value}" for key, value in overrides.items())
    connection.query(
        f"CREATE TABLE {table} (id integer PRIMARY KEY, payload text) WITH ("
        f"autovacuum_enabled = {heap_enabled}, "
        f"autovacuum_vacuum_threshold = {base}, autovacuum_vacuum_scale_factor = 0, "
        f"autovacuum_vacuum_insert_threshold = -1{toast_options})"
    )
    connection.query(f"ALTER TABLE {table} ALTER COLUMN payload SET STORAGE EXTERNAL")
    connection.query(f"INSERT INTO {table} VALUES (1, '{FROZEN_CATALOG_PAYLOAD}'), (2, 'survivor')")
    connection.query(f"DELETE FROM {table} WHERE id = 1")


def verify_reference_toast_dispatch(connection):
    """Observe independent heap and TOAST eligibility."""
    for table, heap_enabled, base, overrides, heap_runs in TOAST_DISPATCH_CASES:
        populate_toast_dispatch_probe(connection, table, heap_enabled, base, overrides)
        connection.query("SELECT pg_stat_force_next_flush()")
        stats = (
            "SELECT heap_stats.autovacuum_count > 0, heap_stats.n_dead_tup > 0, "
            "toast_stats.autovacuum_count > 0, toast_stats.n_dead_tup > 0 "
            "FROM pg_catalog.pg_class heap "
            "JOIN pg_catalog.pg_stat_all_tables heap_stats ON heap_stats.relid = heap.oid "
            "JOIN pg_catalog.pg_stat_all_tables toast_stats ON toast_stats.relid = heap.reltoastrelid "
            f"WHERE heap.oid = '{table}'::regclass"
        )
        expected = [["t", "f", "f", "t"]] if heap_runs else [["f", "t", "t", "f"]]
        deadline = time.monotonic() + 15
        while (observed := connection.query(stats)) != expected:
            assert time.monotonic() < deadline, (table, observed, expected)
            time.sleep(0.25)
        assert connection.query(f"SELECT id, payload FROM {table}") == [["2", "survivor"]]
        connection.query(f"DROP TABLE {table}")


def verify_lisp_toast_dispatch(server, connection):
    for name, heap_enabled, base, overrides, heap_runs in TOAST_DISPATCH_CASES:
        populate_toast_dispatch_probe(connection, name, heap_enabled, base, overrides)
        table = table_form(name)
        options = (
            "SELECT toast.reloptions FROM pg_class heap JOIN pg_class toast ON toast.oid = heap.reltoastrelid "
            f"WHERE heap.oid = '{name}'::regclass"
        )
        expected = connection.query(options)
        option_text, = expected[0]
        if overrides:
            assert set(option_text.strip("{}").split(",")) == {
                f"{key}={value}" for key, value in overrides.items()
            }
        else:
            assert option_text is None
        deadline = time.monotonic() + 15
        while True:
            heap_dead = read_dead_counter(server, table)
            _, toast_dead, _ = read_change_counters(server, table, toast=True)
            if (heap_dead == 0, toast_dead == 0) == (heap_runs, not heap_runs):
                break
            assert time.monotonic() < deadline, (name, heap_dead, toast_dead)
            time.sleep(0.25)
        assert connection.query(f"SELECT id, payload FROM {name}") == [["2", "survivor"]]
        if overrides:
            connection.query("BEGIN")
            reset = ", ".join(f"toast.{key}" for key in overrides)
            connection.query(f"ALTER TABLE {name} RESET ({reset})")
            assert connection.query(options) == [[None]]
            connection.query("ROLLBACK")
            assert connection.query(options) == expected
            connection.query(f"ALTER TABLE {name} RESET ({reset})")
            assert connection.query(options) == [[None]]
        connection.query(f"DROP TABLE {name}")


def verify_threshold_reload(fixture):
    server = fixture["OwnedLisp"]()
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            populate_threshold_reload_tables(connection)
            for name, _, _ in RELOAD_TABLES:
                assert read_dead_counter(server, table_form(name)) == 3
            for name in INSERT_RELOAD_ROWS:
                assert read_change_counters(server, table_form(name))[:2] == (3, 0)
            (server.data / "postgresql.auto.conf").write_text(
                "\n".join(RELOAD_SETTINGS) + "\n"
            )
            server.process.send_signal(signal.SIGHUP)
            connection.socket.settimeout(60)
            deadline = time.monotonic() + 60
            while connection.query("SHOW autovacuum_vacuum_threshold") != [["2"]]:
                assert time.monotonic() < deadline, "threshold reload did not become visible"
                time.sleep(0.25)
            assert_reloaded_thresholds(connection)
            freeze_setting = autovacuum_freeze_setting_query()
            assert connection.query(freeze_setting) == [["200000000", "t"]]
            for name, _, row_count in RELOAD_TABLES:
                while read_dead_counter(server, table_form(name)):
                    assert time.monotonic() < deadline, f"worker did not vacuum {name} after reload"
                    time.sleep(0.25)
                assert connection.query(f"SELECT count(*) FROM {name}") == [[str(row_count)]]
            for name, rows in INSERT_RELOAD_ROWS.items():
                while read_change_counters(server, table_form(name))[0]:
                    assert time.monotonic() < deadline, f"worker did not vacuum {name} after reload"
                    time.sleep(0.25)
                assert connection.query(f"SELECT count(*) FROM {name}") == [[str(rows)]]
        server.stop()
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            assert connection.query(freeze_setting) == [["100000", "f"]]
    finally:
        server.stop()


def prepare_frozen_insert_scale(connection):
    connection.query("CREATE TABLE frozen_scale_probe (id integer) WITH "
                     "(autovacuum_enabled = false, autovacuum_vacuum_insert_threshold = 2, "
                     "autovacuum_vacuum_insert_scale_factor = 1)")
    connection.query("INSERT INTO frozen_scale_probe VALUES " +
                     ", ".join(f"({number})" for number in range(1, 21)))
    connection.query("ANALYZE frozen_scale_probe")
    connection.query("VACUUM (FREEZE) frozen_scale_probe")


def verify_frozen_insert_scale(server, connection):
    table = table_form("frozen_scale_probe")
    node = f'(pg::pg-class-relfilenode {table})'
    form = f"""(let* ((table {table})
                     (estimate (pg::pg-class-vacuum-page-estimate table)))
                (sb-thread:with-mutex (pg::*maintenance-counters-lock*)
                  (let ((entry (gethash {node} pg::*maintenance-counters*)))
                    (list (if estimate (second estimate) 1)
                          (and entry (pg::maintenance-counters-inserted entry))))))"""
    wait_for_dead_counter(server, table, 0)
    assert "(0 0)" in server.control(form)
    connection.query("ALTER TABLE frozen_scale_probe SET (autovacuum_enabled = true)")
    connection.query("INSERT INTO frozen_scale_probe VALUES (21), (22)")
    time.sleep(1.25)
    assert "(0 2)" in server.control(form)
    connection.query("INSERT INTO frozen_scale_probe VALUES (23)")
    deadline = time.monotonic() + 10
    while "(1 0)" not in (status := server.control(form)):
        assert time.monotonic() < deadline, status
        time.sleep(0.25)
    assert connection.query("SELECT count(*) FROM frozen_scale_probe") == [["23"]]


def prepare_frozen_toast_insert_scale(connection):
    connection.query(
        "CREATE TABLE toast_frozen_scale_probe (id integer PRIMARY KEY, payload text) WITH ("
        "autovacuum_enabled = false, toast.autovacuum_enabled = false, "
        "toast.autovacuum_vacuum_insert_threshold = 3, toast.autovacuum_vacuum_insert_scale_factor = 1)"
    )
    connection.query("ALTER TABLE toast_frozen_scale_probe ALTER COLUMN payload SET STORAGE EXTERNAL")
    connection.query(f"INSERT INTO toast_frozen_scale_probe VALUES (1, '{FROZEN_CATALOG_PAYLOAD}')")
    connection.query("VACUUM (FREEZE) toast_frozen_scale_probe")
    verify_toast_page_catalog(connection, "toast_frozen_scale_probe", 1, 1, 1)


def verify_frozen_toast_insert_scale(server, connection):
    name = "toast_frozen_scale_probe"
    table = table_form(name)
    verify_toast_page_catalog(connection, name, 1, 1, 1)
    connection.query(f"ALTER TABLE {name} SET (toast.autovacuum_enabled = true)")
    score = server.control(f"""
      (let* ((original {table})
             (copy (pg::copy-pg-class original))
             (toast (pg::copy-pg-toast (pg::pg-class-toast original)))
             (activity (pg::make-maintenance-counters :inserted 6 :live-delta 6)))
        (setf (pg::pg-class-toast copy) toast
              (pg::pg-toast-vacuum-page-estimate toast) nil)
        (assert (pg::ordinary-vacuum-score original activity t))
        (assert (null (pg::ordinary-vacuum-score copy activity t)))
        :persisted-frozen-fraction)
    """)
    assert ":PERSISTED-FROZEN-FRACTION" in score, score
    connection.query(f"INSERT INTO {name} VALUES (2, '{FROZEN_CATALOG_PAYLOAD}')")
    time.sleep(1.25)
    assert read_change_counters(server, table, toast=True) == (3, 0, 3)
    connection.query(f"INSERT INTO {name} VALUES (3, '{FROZEN_CATALOG_PAYLOAD}')")
    deadline = time.monotonic() + 15
    while (counters := read_change_counters(server, table, toast=True)) != (0, 0, 6):
        assert time.monotonic() < deadline, counters
        time.sleep(0.25)
    assert read_change_counters(server, table) == (2, 0, 2)
    assert connection.query(f"SELECT id, payload FROM {name} ORDER BY id") == [
        [str(identifier), FROZEN_CATALOG_PAYLOAD] for identifier in (1, 2, 3)
    ]


def verify_frozen_insert_scale_after_restart(fixture):
    server = fixture["OwnedLisp"]()
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            prepare_frozen_insert_scale(connection)
            prepare_frozen_toast_insert_scale(connection)
        server.stop(immediate=True)
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            verify_frozen_insert_scale(server, connection)
            verify_frozen_toast_insert_scale(server, connection)
    finally:
        server.stop()


def verify_truncate_estimates(fixture):
    server = fixture["OwnedLisp"]()
    table = table_form("frozen_scale_probe")
    generation_form = f"(pg::pg-class-heap-generation {table})"

    def heap_generation():
        return next(int(line) for line in server.control(generation_form).splitlines() if line.isdigit())

    estimates = f"""(let ((table {table}))
                      (list (not (null (pg::pg-class-vacuum-page-estimate table)))
                            (not (null (pg::pg-class-statistics table)))))"""
    counters = f"""(let ((node (pg::pg-class-relfilenode {table})))
                     (sb-thread:with-mutex (pg::*maintenance-counters-lock*)
                       (let ((entry (gethash node pg::*maintenance-counters*)))
                         (list (pg::maintenance-counters-dead entry)
                               (pg::maintenance-counters-inserted entry)
                               (pg::maintenance-counters-live-delta entry)))))"""
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            prepare_frozen_insert_scale(connection)
            generation = heap_generation()
            assert "(T T)" in server.control(estimates)
            connection.query("UPDATE frozen_scale_probe SET id = id WHERE id = 1")
            assert "(1 0 20)" in server.control(counters)
            connection.query("CREATE PUBLICATION truncate_estimates_pub FOR TABLE frozen_scale_probe")
            connection.query("SELECT pg_create_logical_replication_slot('truncate_estimates','pgoutput')")
            connection.query("BEGIN")
            connection.query("INSERT INTO frozen_scale_probe VALUES (99)")
            connection.query("TRUNCATE frozen_scale_probe")
            assert connection.query("SELECT count(*) FROM frozen_scale_probe") == [["0"]]
            connection.query("INSERT INTO frozen_scale_probe VALUES (100)")
            connection.query("ROLLBACK")
            assert heap_generation() == generation
            assert "(T T)" in server.control(estimates)
            assert "(2 0 20)" in server.control(counters)
            assert connection.query("SELECT count(*) FROM frozen_scale_probe") == [["20"]]
            connection.query("BEGIN")
            connection.query("TRUNCATE frozen_scale_probe")
            connection.query("INSERT INTO frozen_scale_probe VALUES (100)")
            connection.query("TRUNCATE frozen_scale_probe")
            connection.query("SAVEPOINT after_truncate")
            connection.query("INSERT INTO frozen_scale_probe VALUES (101)")
            connection.query("ROLLBACK TO after_truncate")
            connection.query("INSERT INTO frozen_scale_probe VALUES (21)")
            connection.query("COMMIT")
            assert heap_generation() == generation + 1
            assert "(NIL NIL)" in server.control(estimates)
            assert "(1 1 1)" in server.control(counters)
            changes = """(pg::call-with-logical-replication-slot "truncate_estimates"
                           (lambda (slot)
                             (declare (ignore slot))
                             (pg::call-with-logical-reader-spools
                              (lambda ()
                                (loop for transaction in
                                      (pg::wal-logical-slot-read-transactions "truncate_estimates")
                                      collect
                                      (let ((kinds nil))
                                        (pg::logical-transaction-map-changes
                                         transaction
                                         (lambda (change) (push (pg::logical-change-kind change) kinds)))
                                        (nreverse kinds)))))))"""
            assert "((:TRUNCATE :INSERT :TRUNCATE :INSERT))" in server.control(changes)
        server.stop(immediate=True)
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            assert heap_generation() == generation + 1
            assert "(NIL NIL)" in server.control(estimates)
            assert connection.query("SELECT id FROM frozen_scale_probe") == [["21"]]
            connection.query("BEGIN")
            connection.query("SAVEPOINT before_truncate")
            connection.query("INSERT INTO frozen_scale_probe VALUES (22)")
            connection.query("ROLLBACK TO before_truncate")
            connection.query("RELEASE SAVEPOINT before_truncate")
            connection.query("TRUNCATE frozen_scale_probe")
            connection.query("INSERT INTO frozen_scale_probe VALUES (23)")
            connection.query("COMMIT")
            assert heap_generation() == generation + 2
            assert "(0 1 1)" in server.control(counters)
            assert connection.query("SELECT id FROM frozen_scale_probe") == [["23"]]
    finally:
        server.stop()


def verify_promotion_dispatch(fixture):
    source = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    target = fixture["OwnedLisp"]()
    try:
        source.start()
        with contextlib.closing(fixture["Connection"](source.port)) as connection:
            connection.query("CREATE TABLE promotion_probe (id integer PRIMARY KEY, "
                             "CONSTRAINT promotion_positive CHECK (id > 0)) WITH "
                             "(autovacuum_vacuum_threshold = 0, autovacuum_vacuum_insert_threshold = -1, "
                             "autovacuum_analyze_threshold = 0)")
            connection.query("INSERT INTO promotion_probe VALUES (1), (2)")
            connection.query("DELETE FROM promotion_probe WHERE id = 1")
            check_catalog = "SELECT oid FROM pg_constraint WHERE conname = 'promotion_positive'"
            checks = connection.query(check_catalog)
            assert len(checks) == 1 and int(checks[0][0]) > 0
        table = table_form("promotion_probe")
        target.data.mkdir(mode=0o700)
        source.control(f'(pg::physical-base-backup "{target.data}/" "scheduler_promotion")')
        target.start()
        target.control(f'(pg::physical-follow-start "127.0.0.1" {source.port} "scheduler_promotion")')
        with contextlib.closing(fixture["Connection"](source.port)) as connection:
            connection.query("INSERT INTO promotion_probe VALUES (3)")
        with contextlib.closing(fixture["Connection"](target.port)) as connection:
            assert connection.query("SELECT pg_is_in_recovery()") == [["t"]]
            deadline = time.monotonic() + 10
            while connection.query("SELECT id FROM promotion_probe ORDER BY id") != [["2"], ["3"]]:
                assert time.monotonic() < deadline, "the promotion probe did not replay the source insert"
                time.sleep(0.1)
            assert connection.query(check_catalog) == checks
            target.control("""(setf (symbol-value 'pg::*promotion-probe-scheduler*)
                                  pg::*maintenance-scheduler*)""")
            time.sleep(1.25)
            assert "(:CURRENT NIL :LAST NIL)" in target.control("(pg::autovacuum-status)")
            assert "T" in target.control(
                "(sb-thread:with-mutex (pg::*maintenance-counters-lock*) "
                "(zerop (hash-table-count pg::*maintenance-counters*)))"
            ).splitlines()
            activity = ("SELECT n_mod_since_analyze, autoanalyze_count FROM pg_stat_user_tables "
                        "WHERE relname='promotion_probe'")
            assert connection.query(activity) == [["0", "0"]]
            assert connection.query("SELECT pg_promote(true, 10)") == [["t"]]
            assert connection.query("SELECT pg_is_in_recovery()") == [["f"]]
            assert connection.query(check_catalog) == checks
            deadline = time.monotonic() + 10
            outcome = """(let ((job (getf (pg::autovacuum-status) :last)))
                             (when (equal (getf job :relation) "promotion_probe")
                               (list (getf job :outcome) (getf job :tuples-reclaimed))))"""
            while "(:COMPLETED 1)" not in (status := target.control(outcome)):
                assert time.monotonic() < deadline, status
                time.sleep(0.25)
            assert read_dead_counter(target, table) == 0
            assert "T" in target.control(
                "(and (symbol-value 'pg::*promotion-probe-scheduler*) "
                "(eq (symbol-value 'pg::*promotion-probe-scheduler*) (pg::start-maintenance-scheduler)))"
            ).splitlines()
            assert connection.query("SELECT id FROM promotion_probe ORDER BY id") == [["2"], ["3"]]
            connection.query("INSERT INTO promotion_probe VALUES (4)")
            deadline = time.monotonic() + 10
            while connection.query(activity) != [["0", "1"]]:
                assert time.monotonic() < deadline, "automatic analysis did not start after promotion"
                time.sleep(0.1)
            assert connection.query("SELECT reltuples::int FROM pg_class "
                                    "WHERE relname='promotion_probe'") == [["3"]]
    finally:
        target.stop()
        source.stop()


def verify_compact_vacuum_logical_wire(port, start, expected, *, acknowledge_with=None):
    from parking_wire import RawConnection, WireError

    sql = (f"START_REPLICATION SLOT compact_vacuum_slot LOGICAL {start} "
           "(proto_version '1', publication_names 'compact_vacuum_pub')")
    body = sql.encode() + b"\0"
    with contextlib.closing(RawConnection(port, replication="database")) as connection:
        connection.socket.settimeout(15)
        connection.socket.sendall(b"Q" + struct.pack("!I", len(body) + 4) + body)
        kind, payload = connection.receive()
        if kind == b"E":
            raise WireError(connection.error_fields(payload))
        assert kind == b"W", (kind, payload)
        counts = {b"D": 0, b"I": 0}
        transactions = []
        while len(transactions) < len(expected):
            kind, body = connection.receive()
            if kind == b"E":
                raise WireError(connection.error_fields(body))
            assert kind == b"d", kind
            if body[:1] == b"k":
                continue
            assert body[:1] == b"w", body[:1]
            payload = body[25:]
            action = payload[:1]
            if action in counts:
                counts[action] += 1
                if action == b"I":
                    assert payload[5:] == b"N" + struct.pack("!HcI", 1, b"t", 4) + b"6001"
            elif action == b"C":
                transactions.append((counts[b"D"], counts[b"I"]))
                if acknowledge_with is not None and len(transactions) == 1:
                    point = struct.unpack_from("!Q", payload, 10)[0]
                    status = struct.pack("!cQQQqB", b"r", point, point, point, 0, 0)
                    connection.socket.sendall(b"d" + struct.pack("!I", len(status) + 4) + status)
                    confirmed = f"{point >> 32:X}/{point & 0xFFFFFFFF:X}"
                    query = (f"SELECT confirmed_flush_lsn = '{confirmed}'::pg_lsn "
                             "FROM pg_replication_slots "
                             "WHERE slot_name='compact_vacuum_slot'")
                    deadline = time.monotonic() + 10
                    while acknowledge_with.query(query) != [["t"]]:
                        assert time.monotonic() < deadline, confirmed
                        time.sleep(0.05)
                counts = {b"D": 0, b"I": 0}
        assert transactions == expected, transactions
        if acknowledge_with is not None:
            return confirmed


def verify_compact_vacuum_standby_promotion(fixture):
    source = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    target = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    select = "SELECT count(*),sum(id) FROM compact_promotion_probe"
    expected = [["3001", "9006001"]]
    read_slot = """(call-with-logical-replication-slot "compact_vacuum_slot"
      (lambda (slot)
        (declare (ignore slot))
        (call-with-logical-reader-spools
         (lambda ()
           (assert
             (equal '((:delete) (:insert))
                    (loop for transaction in
                          (wal-logical-slot-read-transactions "compact_vacuum_slot")
                          collect (let ((kinds nil))
                                    (logical-transaction-map-changes
                                     transaction (lambda (change)
                                                   (pushnew (logical-change-kind change) kinds)))
                                    kinds))))))))"""
    try:
        source.start()
        with contextlib.closing(fixture["Connection"](source.port)) as writer:
            writer.query("CREATE TABLE compact_promotion_probe (id integer PRIMARY KEY)")
            writer.query("INSERT INTO compact_promotion_probe SELECT generate_series(1,6000)")
            writer.query("CREATE PUBLICATION compact_vacuum_pub FOR TABLE compact_promotion_probe")
            target.data.mkdir(mode=0o700)
            source.control(f'(physical-base-backup "{target.data}/" "compact_promotion")')
            target.start()
            target.control(f'(physical-follow-start "127.0.0.1" {source.port} "compact_promotion")')
            _, slot_start = writer.query(
                "SELECT * FROM pg_create_logical_replication_slot('compact_vacuum_slot','pgoutput')"
            )[0]
            writer.query("DELETE FROM compact_promotion_probe WHERE id % 2 = 0")
            writer.query("CHECKPOINT")
            source.control("(setf *vacuum-track-page-anchors-p* t)")
            writer.query("VACUUM (FREEZE) compact_promotion_probe")
            writer.query("INSERT INTO compact_promotion_probe VALUES (6001)")
            source.control(read_slot)
            confirmed = verify_compact_vacuum_logical_wire(
                source.port, slot_start, [(3000, 0), (0, 1)], acknowledge_with=writer
            )
            position = writer.query("SELECT pg_current_wal_flush_lsn()")[0][0]
            source.control(
                """(let ((pages 0))
                      (wal-scan (lambda (record)
                        (when (= (wal-record-type record) +wal-record-vacuum-pages+)
                          (incf pages (wal-u32 (wal-record-payload record) 0))))
                        *wal-checkpoint-lsn* :end-lsn *wal-durable-lsn*)
                      (assert (plusp pages)))"""
            )
        replayed = f"SELECT pg_last_wal_replay_lsn() >= '{position}'::pg_lsn"
        with contextlib.closing(fixture["Connection"](target.port)) as reader:
            deadline = time.monotonic() + 15
            while reader.query(replayed) != [["t"]]:
                assert time.monotonic() < deadline, position
                time.sleep(0.1)
            assert reader.query(select) == expected
        target.stop(immediate=True)
        target.start()
        with contextlib.closing(fixture["Connection"](target.port)) as reader:
            assert reader.query(replayed) == [["t"]]
            assert reader.query(select) == expected
            assert reader.query("SELECT pg_promote(true,10)") == [["t"]]
            assert reader.query("SELECT pg_is_in_recovery()") == [["f"]]
            assert reader.query(select) == expected
        source.stop(immediate=True)
        source.start()
        with contextlib.closing(fixture["Connection"](source.port)) as writer:
            assert writer.query(
                f"SELECT confirmed_flush_lsn = '{confirmed}'::pg_lsn FROM pg_replication_slots "
                "WHERE slot_name='compact_vacuum_slot'"
            ) == [["t"]]
        verify_compact_vacuum_logical_wire(source.port, slot_start, [(0, 1)])
    except Exception:
        for server in (source, target):
            log = server.root / "server.log"
            if log.exists():
                print(log.read_text()[-6000:], flush=True)
        raise
    finally:
        target.stop()
        source.stop()
        shutil.rmtree(target.root)
        shutil.rmtree(source.root)


def verify_spill_lz4_standby_promotion(fixture):
    """Replay receipt-backed compressed WAL with the encoder disabled on the standby."""
    workload = runpy.run_path(str(Path(__file__).with_name("vacuum-performance.py")))
    source = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    target = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    select = "SELECT id, payload FROM vacuum_probe WHERE id IN (1, 2, 1199) ORDER BY id"
    expected = [[str(row), workload["random_bytea_payload"](row)] for row in (1, 1199)]

    def verify_rows(reader):
        assert reader.query(select) == expected
        assert reader.query("SELECT count(*) FROM vacuum_probe") == [["600"]]

    try:
        with patch.dict(os.environ, {"PG_LISP_EXPERIMENTAL_WAL_LZ4": "spill"}):
            source.start()
        with patch.dict(os.environ, {"PG_LISP_EXPERIMENTAL_WAL_LZ4": "0"}):
            with contextlib.closing(fixture["Connection"](source.port)) as writer:
                workload["populate"](writer, "external_bytea_random", 1200)
                target.data.mkdir(mode=0o700)
                source.control(f'(physical-base-backup "{target.data}/" "spill_lz4_promotion")')
                target.start()
                target.control(f'(physical-follow-start "127.0.0.1" {source.port} "spill_lz4_promotion")')
                writer.query("DELETE FROM vacuum_probe WHERE id % 2 = 0")
                writer.query("CHECKPOINT")
                # Exercise receipts even when VACUUM publishes at the dirty-page watermark
                # (capped below one 512-page maintenance record, under the 4 MiB default).
                source.control(
                    "(setf pg::*wal-dirty-resident-limit-pages* 1024"
                    " pg::*logical-capture-memory-bytes* (* 2 1024 1024))"
                )
                writer.query("VACUUM (FREEZE) vacuum_probe")
                result = source.control("""(let ((compressed 0))
                  (wal-scan (lambda (record)
                    (when (= (wal-record-type record) +wal-record-pages+)
                      (let ((payload (wal-record-payload record)))
                        (when (and (> (length payload) 8) (plusp (wal-u32 payload 0))
                                   (logtest +wal-page-image-lz4-flag+ (wal-u32 payload 8)))
                          (incf compressed)))))
                    *wal-checkpoint-lsn* :end-lsn *wal-durable-lsn*)
                  (assert (plusp compressed))
                  (format t "~&COMPRESSED=~d~%" compressed))""")
                assert re.search(r"^COMPRESSED=[1-9][0-9]*$", result, re.MULTILINE), result
                # Subcase: unwatermarked VACUUM FULL at the default 4 MiB threshold must emit
                # >= 2 compressed page records in one maintenance commit, exercising
                # compression-buffer reuse and multi-receipt LZ4 iteration.
                multi_start = source.control(
                    "(setf pg::*logical-capture-memory-bytes* (* 4 1024 1024))"
                    " (format t \"~&START_LSN=~d~%\" pg::*wal-durable-lsn*)"
                )
                multi_match = re.search(r"^START_LSN=([0-9]+)$", multi_start, re.MULTILINE)
                assert multi_match, multi_start
                start_lsn = multi_match.group(1)
                writer.query("VACUUM FULL vacuum_probe")
                multi_result = source.control(f"""(let ((batch 0) (max-batch 0))
                  (wal-scan (lambda (record)
                    (let ((kind (wal-record-type record)))
                      (cond
                        ((= kind +wal-record-pages+)
                         (let ((payload (wal-record-payload record)))
                           (when (and (>= (length payload) 12) (plusp (wal-u32 payload 0))
                                      (logtest +wal-page-image-lz4-flag+ (wal-u32 payload 8)))
                             (incf batch))))
                        ((= kind +wal-record-maintenance+)
                         (setf max-batch (max max-batch batch)
                               batch 0))
                        (t
                         (setf batch 0)))))
                    {start_lsn} :end-lsn *wal-durable-lsn*)
                  (assert (>= max-batch 2))
                  (format t "~&MAX_BATCH=~d~%" max-batch))""")
                max_batch_match = re.search(r"^MAX_BATCH=([0-9]+)$", multi_result, re.MULTILINE)
                assert max_batch_match and int(max_batch_match.group(1)) >= 2, multi_result
                [[position]] = writer.query("SELECT pg_current_wal_flush_lsn()")
            replayed = f"SELECT pg_last_wal_replay_lsn() >= '{position}'::pg_lsn"
            with contextlib.closing(fixture["Connection"](target.port)) as reader:
                deadline = time.monotonic() + 20
                while reader.query(replayed) != [["t"]]:
                    assert time.monotonic() < deadline, position
                    time.sleep(0.1)
                verify_rows(reader)
            target.stop(immediate=True)
            target.start()
            with contextlib.closing(fixture["Connection"](target.port)) as reader:
                assert reader.query(replayed) == [["t"]]
                verify_rows(reader)
                assert reader.query("SELECT pg_promote(true,10)") == [["t"]]
                assert reader.query("SELECT pg_is_in_recovery()") == [["f"]]
                verify_rows(reader)
    except Exception:
        for server in (source, target):
            log = server.root / "server.log"
            if log.exists():
                print(log.read_text()[-6000:], flush=True)
        raise
    finally:
        target.stop()
        source.stop()
        shutil.rmtree(target.root)
        shutil.rmtree(source.root)


def verify_visibilitymap_range(server, connection):
    connection.query("CREATE TABLE survey_vm_probe (id integer)")
    table = table_form("survey_vm_probe")
    result = server.control(f"""
          (let* ((node (pg::pg-class-relfilenode {table}))
                 (boundary pg::+vm-heap-blocks-per-page+)
                 (start (- boundary 2))
                 (end (+ boundary 3))
                 (seen nil)
                 (absent nil))
            (assert (eq :aborted
                        (catch 'abandon-map-extension
                          (pg::with-wal-page-batch
                            (pg::visibilitymap-mark-visible node (* 3 boundary))
                            (throw 'abandon-map-extension :aborted)))))
            (assert (zerop (pg::buf-nblocks node :visibility)))
            (pg::visibilitymap-set-status node (* 3 boundary) pg::+vm-all-visible-bit+)
            (assert (= 4 (pg::buf-nblocks node :visibility)))
            (assert (zerop (pg::visibilitymap-status node (* 2 boundary))))
            (pg::visibilitymap-mark-visible node (1+ (* 3 boundary)) t)
            (assert (= 1 (pg::visibilitymap-status node (* 3 boundary))))
            (pg::visibilitymap-clear node (* 3 boundary))
            (assert (= 3 (pg::visibilitymap-status node (1+ (* 3 boundary)))))
            (pg::visibilitymap-set-status node (1- boundary) pg::+vm-all-visible-bit+)
            (pg::visibilitymap-set-status node boundary
                 (logior pg::+vm-all-visible-bit+ pg::+vm-all-frozen-bit+))
            (pg::map-visibilitymap-range node start end
              (lambda (block status)
                (push (list (- block boundary) status) seen)))
            (let ((missing (* 4 boundary)))
              (pg::map-visibilitymap-range node missing (+ missing 2)
                (lambda (block status)
                  (push (list (- block missing) status) absent))))
            (pg::wal-commit-maintenance)
            (list (nreverse seen) (nreverse absent)))
        """)
    assert "(((-2 0) (-1 1) (0 3) (1 0) (2 0)) ((0 0) (1 0)))" in result, result


def verify_visibilitymap_gap_after_restart(server, connection):
    table = table_form("survey_vm_probe")
    result = server.control(f"""
        (let ((node (pg::pg-class-relfilenode {table}))
              (boundary pg::+vm-heap-blocks-per-page+))
          (list (pg::buf-nblocks node :visibility)
                (pg::visibilitymap-status node (* 2 boundary))
                (pg::visibilitymap-status node (* 3 boundary))
                (pg::visibilitymap-status node (1+ (* 3 boundary)))))
    """)
    assert "(4 0 0 3)" in result, result
    connection.query("DROP TABLE survey_vm_probe")


def verify_startup_dead_tuple_survey(fixture):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            verify_visibilitymap_range(server, connection)
            # A single recovered dead tuple must qualify even after the
            # initial vacuum has published the full 16,000-row estimate.
            connection.query("CREATE TABLE startup_probe (id integer PRIMARY KEY, payload varchar(127)) WITH "
                             "(autovacuum_vacuum_threshold = 0, autovacuum_vacuum_scale_factor = 0, "
                             "autovacuum_vacuum_insert_threshold = -1)")
            payload = "a" * 127
            for start in range(1, 16001, 500):
                values = ",".join(f"({number}, '{payload}')" for number in range(start, start + 500))
                connection.query("INSERT INTO startup_probe VALUES " + values)
            table = table_form("startup_probe")
            multiple_slices = f"""(let* ((db (pg::get-database "postgres"))
                                         (index (first (pg::table-indexes {table} db)))
                                         (key (pg::encode-index-key '(16000) '(:int4)))
                                         (tid (first (pg::btree-search (pg::pg-index-relfilenode index) key))))
                                    (>= (car tid) pg::+maintenance-survey-pages-per-pass+))"""
            assert "T" in server.control(multiple_slices).splitlines()
            server.control(
                f'(pg::vacuum-database-table (pg::get-database "postgres") {table} '
                f' (pg::pg-class-relfilenode {table}) :forced-horizon (pg::next-full-xid))'
            )
            assert connection.query("SELECT reltuples::int FROM pg_class WHERE relname='startup_probe'") == [["16000"]]
            assert "T" in server.control(
                f'(logtest pg::+vm-all-frozen-bit+ '
                f' (pg::visibilitymap-status (pg::pg-class-relfilenode {table}) 0))'
            ).splitlines()
            connection.query("DELETE FROM startup_probe WHERE id = 16000")
            assert read_dead_counter(server, table) == 1
        server.stop(immediate=True)
        server.parameters = ()
        server.start()
        outcome = """(let ((job (getf (pg::autovacuum-status) :last)))
                         (when (equal (getf job :relation) "startup_probe")
                           (list (getf job :outcome) (getf job :tuples-reclaimed))))"""
        deadline = time.monotonic() + 12
        while "(:COMPLETED 1)" not in (status := server.control(outcome)):
            assert time.monotonic() < deadline, status
            time.sleep(0.25)
        assert read_dead_counter(server, table_form("startup_probe")) == 0
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            assert connection.query("SELECT max(id) FROM startup_probe") == [["15999"]]
            verify_visibilitymap_gap_after_restart(server, connection)
    finally:
        server.stop()


def verify_startup_survey_of_disabled_table(fixture):
    server = fixture["OwnedLisp"]()
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("CREATE TABLE startup_disabled_probe (id integer PRIMARY KEY) WITH "
                             "(autovacuum_enabled = false, autovacuum_vacuum_threshold = 0, "
                             "autovacuum_vacuum_scale_factor = 0, autovacuum_vacuum_insert_threshold = -1)")
            connection.query("INSERT INTO startup_disabled_probe VALUES (1), (2)")
            connection.query("DELETE FROM startup_disabled_probe WHERE id = 2")
        server.stop(immediate=True)
        server.start()
        table = table_form("startup_disabled_probe")
        wait_for_dead_counter(server, table, 1)
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("ALTER TABLE startup_disabled_probe RESET (autovacuum_enabled)")
            outcome = """(let ((job (getf (pg::autovacuum-status) :last)))
                           (when (equal (getf job :relation) "startup_disabled_probe")
                             (list (getf job :outcome) (getf job :tuples-reclaimed))))"""
            deadline = time.monotonic() + 15
            while "(:COMPLETED 1)" not in server.control(outcome):
                assert time.monotonic() < deadline, server.control("(pg::autovacuum-status)")
                time.sleep(0.1)
            assert connection.query("SELECT id FROM startup_disabled_probe") == [["1"]]
    finally:
        server.stop()


def verify_startup_toast_survey(fixture):
    # Keep the startup survey from establishing the counters before the CREATE check.
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    name = "toast_survey_probe"
    table = table_form(name)
    observed = f"""
        (let ((table {table}))
          (sb-thread:with-mutex (pg::*maintenance-counters-lock*)
            (loop for node in (list (pg::pg-class-relfilenode table)
                                    (pg::pg-toast-relfilenode (pg::pg-class-toast table)))
                  for entry = (gethash node pg::*maintenance-counters*)
                  collect (when entry
                            (list (pg::maintenance-counters-survey-next-block entry)
                                  (pg::maintenance-counters-dead entry))))))
    """
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query(
                f"CREATE TABLE {name} (id integer PRIMARY KEY, payload text) WITH ("
                "autovacuum_enabled = false, autovacuum_vacuum_threshold = 0, "
                "autovacuum_vacuum_scale_factor = 0, autovacuum_vacuum_insert_threshold = -1)"
            )
            result = server.control(observed)
            assert "((:COMPLETE 0) (:COMPLETE 0))" in result, result
            connection.query(f"ALTER TABLE {name} ALTER COLUMN payload SET STORAGE EXTERNAL")
            connection.query(f"INSERT INTO {name} VALUES (1, '{FROZEN_CATALOG_PAYLOAD}'), (2, 'survivor')")
            connection.query(f"DELETE FROM {name} WHERE id = 1")
        server.stop(immediate=True)
        server.parameters = ()
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            deadline = time.monotonic() + 15
            while "(:COMPLETE 3))" not in (result := server.control(observed)):
                assert time.monotonic() < deadline, result
                time.sleep(0.25)
            connection.query(f"ALTER TABLE {name} SET (toast.autovacuum_enabled = true)")
            while "(:COMPLETE 0))" not in (result := server.control(observed)):
                assert time.monotonic() < deadline, result
                time.sleep(0.25)
            assert read_dead_counter(server, table) == 1
            assert connection.query(f"SELECT id, payload FROM {name}") == [["2", "survivor"]]
    finally:
        server.stop()


def verify_startup_counter_merge(fixture):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    table = table_form("pressure_probe")
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("CREATE TABLE pressure_probe (id int PRIMARY KEY, payload varchar(127))")
            payload = "a" * 127
            for start in range(1, 16001, 500):
                values = ",".join(f"({number}, '{payload}')" for number in range(start, start + 500))
                connection.query("INSERT INTO pressure_probe VALUES " + values)
            connection.query("DELETE FROM pressure_probe WHERE id=1 OR id >= 15996")
            connection.query("CREATE TABLE pressure_interrupted (id int PRIMARY KEY)")
            connection.query("INSERT INTO pressure_interrupted VALUES (1), (2)")
            connection.query("DELETE FROM pressure_interrupted WHERE id=1")
            connection.query("CREATE TABLE pressure_aborted (id integer)")
            connection.query("INSERT INTO pressure_aborted VALUES (1)")
            connection.query("DELETE FROM pressure_aborted WHERE id = 1")
        server.stop(immediate=True)
        server.start()
        server.control(
            f"(defparameter pg::*pressure-survey* (find {table} (pg::maintenance-survey-inventory) "
            " :key #'pg::maintenance-survey-target-table))"
        )
        scan = "(pg::scan-maintenance-survey-target pg::*pressure-survey*)"
        assert "T" in server.control(scan).splitlines()
        assert read_dead_counter(server, table) == 1
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("DELETE FROM pressure_probe WHERE id=2 OR id=15995")
        assert read_dead_counter(server, table) == 3
        assert "NIL" in server.control(scan).splitlines()
        assert read_dead_counter(server, table) == 8
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("DELETE FROM pressure_interrupted WHERE id=2")
        interrupted = table_form("pressure_interrupted")
        assert read_dead_counter(server, interrupted) == 1
        result = server.control(f"""
          (let ((table {interrupted}))
            (catch 'pressure-interrupt
              (pg::vacuum-database-table
                (pg::get-database "postgres") table (pg::pg-class-relfilenode table)
                :after-page-function
                (lambda (node block)
                  (declare (ignore node block))
                  (throw 'pressure-interrupt :interrupted)))))
        """)
        assert ":INTERRUPTED" in result, result
        assert read_dead_counter(server, interrupted) == 2
        aborted = table_form("pressure_aborted")
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("BEGIN")
            connection.query("INSERT INTO pressure_aborted VALUES (2)")
            connection.query("ROLLBACK")
        assert read_dead_counter(server, aborted) == 1
        server.control(f"""
          (let ((target (find {aborted} (pg::maintenance-survey-inventory)
                              :key #'pg::maintenance-survey-target-table)))
            (pg::scan-maintenance-survey-target target))
        """)
        assert read_dead_counter(server, aborted) == 2
        server.control(f"""
          (let ((target (find {interrupted} (pg::maintenance-survey-inventory)
                              :key #'pg::maintenance-survey-target-table)))
            (pg::scan-maintenance-survey-target target))
        """)
        assert read_dead_counter(server, interrupted) == 2
    finally:
        server.stop()


def feedback_storage_probe(table, tid=None):
    bindings = (f'((table {table}) (heap (pg::pg-class-relfilenode table)) '
                '(index (pg::pg-index-relfilenode '
                '(first (pg::table-indexes table (pg::get-database "postgres"))))) '
                '(entries (pg::btree-search index (pg::encode-index-key \'(1) \'(:int4)))))')
    if tid is None:
        return f'(let* {bindings} (first entries))'
    block, offset = tid
    return (f'(let* {bindings} '
            f'(list (not (null (pg::heapam-get-tuple heap {block} {offset} (pg::pg-class-columns table)))) '
            f'(not (null entries)) (pg::visibilitymap-status heap {block}) '
            '(pg::pg-class-relfrozenxid table)))')


def verify_local_snapshot_vacuum(fixture):
    server = fixture["OwnedLisp"]()
    try:
        server.start()
        with (contextlib.closing(fixture["Connection"](server.port)) as writer,
              contextlib.closing(fixture["Connection"](server.port)) as reader):
            writer.query("CREATE TABLE local_feedback_probe (id integer PRIMARY KEY) WITH "
                         "(autovacuum_enabled = false)")
            writer.query("INSERT INTO local_feedback_probe VALUES (1), (2)")
            table = table_form("local_feedback_probe")
            tid_line = next(line for line in server.control(feedback_storage_probe(table)).splitlines()
                            if line.startswith("(") and " . " in line)
            probe = feedback_storage_probe(table, tuple(map(int, tid_line.strip("()").split(" . "))))
            reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
            assert reader.query("SELECT id FROM local_feedback_probe ORDER BY id") == [["1"], ["2"]]
            writer.query("DELETE FROM local_feedback_probe WHERE id = 1")
            writer.query("VACUUM local_feedback_probe")
            manual = next(line for line in server.control(probe).splitlines() if line.startswith("(T T 0 "))
            run_job = f"""(let* ((db (pg::get-database "postgres"))
                                  (table {table})
                                  (node (pg::pg-class-relfilenode table))
                                  (job (list db table node (pg::autovacuum-job-key db table node))))
                             (pg::call-with-autovacuum-status
                              job (lambda () (pg::run-autovacuum-job job (constantly nil))))
                             (let ((last (getf (pg::autovacuum-status) :last)))
                               (list (getf last :outcome) (getf last :tuples-reclaimed))))"""
            assert "(:COMPLETED 0)" in server.control(run_job)
            assert manual in server.control(probe).splitlines()
            assert reader.query("SELECT id FROM local_feedback_probe WHERE id = 1") == [["1"]]
            reader.query("COMMIT")
            assert "(:COMPLETED 1)" in server.control(run_job)
            reclaimed = next(line for line in server.control(probe).splitlines() if line.startswith("(NIL NIL "))
            assert int(reclaimed.split()[2]) & 1, reclaimed
    finally:
        server.stop()


def crash_vacuum(fixture, server, table_name, point, *, freeze=False):
    marker = server.data / f"pg_wal/test-paused-{point}"
    with contextlib.closing(fixture["Connection"](server.port)) as writer:
        server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
        command = "VACUUM FREEZE" if freeze else "VACUUM"
        writer.send(b"Q", f"{command} {table_name}\0".encode())
        fixture["wait_for_file"](marker, server.process)
        server.stop(immediate=True)
    marker.unlink()
    server.start()


def verify_unindexed_slot_reuse(fixture):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    table = table_form("unindexed_reuse")
    slot_unused = f"""
      (pg::with-buf-read-page (page (pg::pg-class-relfilenode {table}) 0)
        (= (nth-value 1 (pg::page-get-lp page 1)) pg::+lp-unused+))
    """
    page_visible = f"""
       (logtest pg::+vm-all-visible-bit+
                (pg::visibilitymap-status (pg::pg-class-relfilenode {table}) 0))
      """
    survivor_frozen = f"""
      (let ((node (pg::pg-class-relfilenode {table})))
        (pg::with-buf-read-page (page node 0)
          (list (= (pg::page-u32 page (+ (pg::page-get-lp page 2) pg::+heap-tuple-xmin-off+))
                   pg::+frozen-xid+)
                (logtest pg::+vm-all-frozen-bit+ (pg::visibilitymap-status node 0)))))
    """
    try:
        server.start()
        with (contextlib.closing(fixture["Connection"](server.port)) as writer,
              contextlib.closing(fixture["Connection"](server.port)) as reader):
            writer.query("CREATE TABLE unindexed_reuse (id integer) WITH (autovacuum_enabled = false)")
            writer.query("INSERT INTO unindexed_reuse VALUES (1), (2)")
            reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
            assert reader.query("SELECT id FROM unindexed_reuse ORDER BY id") == [["1"], ["2"]]
            writer.query("DELETE FROM unindexed_reuse WHERE id = 1")
            writer.query("VACUUM unindexed_reuse")
            assert "NIL" in server.control(slot_unused).splitlines()
            assert reader.query("SELECT id FROM unindexed_reuse ORDER BY id") == [["1"], ["2"]]
            reader.query("COMMIT")
        stopped = server.control(f"""
          (let* ((database (pg::get-database "postgres"))
                 (table {table})
                 (publisher 'pg::try-vacuum-page-publication)
                 (original (symbol-function publisher))
                 (attempts 0)
                 (pg::*vacuum-stop-requested-p* (lambda () (plusp attempts))))
            (unwind-protect
                 (progn
                   (setf (symbol-function publisher)
                         (lambda (&rest arguments)
                           (declare (ignore arguments))
                           (incf attempts)
                           nil))
                   (list (catch 'pg::stop-autovacuum
                           (pg::vacuum-database-table database table (pg::pg-class-relfilenode table)))
                         attempts))
              (setf (symbol-function publisher) original)))
        """)
        assert "(:STOPPED 1)" in stopped.splitlines(), stopped
        assert "NIL" in server.control(slot_unused).splitlines()
        crash_vacuum(fixture, server, "unindexed_reuse", "after-maintenance-page-images")
        assert "NIL" in server.control(slot_unused).splitlines()
        assert "NIL" in server.control(page_visible).splitlines()
        assert "(NIL NIL)" in server.control(survivor_frozen).splitlines()
        with contextlib.closing(fixture["Connection"](server.port)) as reader:
            assert reader.query("SELECT id FROM unindexed_reuse") == [["2"]]
        crash_vacuum(fixture, server, "unindexed_reuse", "after-wal-flush")
        assert "T" in server.control(slot_unused).splitlines()
        assert "T" in server.control(page_visible).splitlines()
        assert "(T T)" in server.control(survivor_frozen).splitlines()
        with contextlib.closing(fixture["Connection"](server.port)) as writer:
            writer.query("INSERT INTO unindexed_reuse VALUES (3)")
            assert "NIL" in server.control(slot_unused).splitlines()
            assert "NIL" in server.control(page_visible).splitlines()
            assert writer.query("SELECT id FROM unindexed_reuse ORDER BY id") == [["2"], ["3"]]
    finally:
        server.stop()


def corrupt_first_heap_page_tail(heap_file):
    with heap_file.open("r+b") as heap:
        heap.seek(7680)
        sector = heap.read(512)
        assert len(sector) == 512
        heap.seek(7680)
        heap.write(bytes(byte ^ 0xff for byte in sector))
        heap.flush()
        os.fsync(heap.fileno())


def verify_indexed_visibility_reap(fixture, *, compact=False, before_terminal=False):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    table = table_form("indexed_reap")
    status = f"""(let ((node (pg::pg-class-relfilenode {table})))
      (pg::with-buf-read-page (page node 0)
        (list (nth-value 1 (pg::page-get-lp page 1))
              (pg::visibilitymap-status node 0))))"""
    def page_upper():
        response = server.control(f"""(let ((node (pg::pg-class-relfilenode {table})))
          (pg::with-buf-read-page (page node 0)
            (pg::page-upper page)))""")
        return int(next(line for line in response.splitlines() if line.isdecimal()))

    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as writer:
            writer.query("CREATE TABLE indexed_reap (i integer PRIMARY KEY)")
            writer.query("CREATE INDEX indexed_reap_secondary ON indexed_reap (i)")
            writer.query("INSERT INTO indexed_reap VALUES (1), (2)")
            writer.query("DELETE FROM indexed_reap WHERE i = 1")
            [[heap_path]] = writer.query("SELECT pg_relation_filepath('indexed_reap'::regclass)")
            heap_file = (server.data / heap_path).resolve()
            assert heap_file.is_relative_to(server.data.resolve()) and heap_file.is_file()
        upper_before_vacuum = page_upper()
        stopped = server.control(f"""
          (let* ((database (pg::get-database "postgres"))
                 (table {table})
                 (first-index (first (pg::table-indexes table database)))
                 (pages (pg::buf-nblocks (pg::pg-index-relfilenode first-index)))
                 (visited 0)
                 (pg::*vacuum-stop-requested-p* (lambda () (> (incf visited) pages))))
            (catch 'pg::stop-autovacuum
              (pg::vacuum-database-table database table (pg::pg-class-relfilenode table))))
        """)
        assert ":STOPPED" in stopped.splitlines(), stopped
        assert "(3 0)" in server.control(status).splitlines()
        upper_after_prune = page_upper()
        assert upper_after_prune > upper_before_vacuum
        crash_vacuum(fixture, server, "indexed_reap", "after-vacuum-indexes-before-reuse")
        assert "(3 0)" in server.control(status).splitlines()
        assert page_upper() == upper_after_prune
        with contextlib.closing(fixture["Connection"](server.port)) as writer:
            writer.query("VACUUM FREEZE indexed_reap")
            assert "(0 3)" in server.control(status).splitlines()
            assert page_upper() > upper_before_vacuum
            assert writer.query(
                "SELECT relallvisible, relallfrozen FROM pg_class WHERE relname='indexed_reap'"
            ) == [["1", "1"]]
            writer.query("INSERT INTO indexed_reap VALUES (1)")
            assert writer.query("SELECT i FROM indexed_reap ORDER BY i") == [["1"], ["2"]]
            writer.query("DELETE FROM indexed_reap WHERE i = 1")
            if compact:
                # Exercise a bitmap of reaped slots while keeping the same survivors.
                writer.query("INSERT INTO indexed_reap VALUES (3), (4), (5), (6), (7)")
                writer.query("DELETE FROM indexed_reap WHERE i >= 4")
                writer.query("CHECKPOINT")
                server.control("(setf *vacuum-track-page-anchors-p* t)")
            point = "after-vacuum-indexes-before-reuse"
            wal = server.data / "pg_wal"
            marker = wal / f"test-paused-{point}"
            release = wal / f"test-resume-{point}"
            flush_point = "after-maintenance-page-images" if before_terminal else "after-wal-flush"
            flush_marker = wal / f"test-paused-{flush_point}"
            server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
            with contextlib.closing(fixture["Connection"](server.port)) as worker:
                worker.send(b"Q", b"VACUUM FREEZE indexed_reap\0")
                try:
                    fixture["wait_for_file"](marker, server.process)
                    if not compact:
                        writer.query("INSERT INTO indexed_reap VALUES (3)")
                        # Checkpoint both heap writes so neither can supply a redo base.
                        writer.query("CHECKPOINT")
                    assert "(3 0)" in server.control(status).splitlines()
                    server.control(f'(setf pg::*wal-test-pause-at* "{flush_point}")')
                    release.touch()
                    fixture["wait_for_file"](flush_marker, server.process)
                finally:
                    server.stop(immediate=True)
        flush_marker.unlink()
        # Recovery must repair the torn sector from the last completed batch.
        corrupt_first_heap_page_tail(heap_file)
        server.start()
        recovered = "(3 0)" if before_terminal else ("(0 3)" if compact else "(0 0)")
        assert recovered in server.control(status).splitlines()
        if compact:
            found = "nil" if before_terminal else "t"
            server.control(f"""(let ((found nil) (pending nil) (completed nil))
              (wal-scan (lambda (record)
                (let ((type (wal-record-type record)))
                  (cond ((= type +wal-record-batch-start+) (setf pending nil))
                        ((= type +wal-record-vacuum-pages+) (setf found t pending t))
                        ((and pending (= type +wal-record-maintenance+))
                         (setf completed t pending nil)))))
                *wal-checkpoint-lsn* :end-lsn *wal-durable-lsn*)
              (assert found)
              (assert (eq completed {found})))""")
        with contextlib.closing(fixture["Connection"](server.port)) as reader:
            assert reader.query("SELECT i FROM indexed_reap ORDER BY i") == [["2"], ["3"]]
            if before_terminal:
                reader.query("VACUUM FREEZE indexed_reap")
                assert "(0 3)" in server.control(status).splitlines()
    finally:
        server.stop()


def verify_multi_batch_vacuum_recovery(fixture):
    """Crash after the first index of the second batch has reached WAL."""
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    name = "batch_recovery"
    table = table_form(name)
    point = "after-vacuum-index-cleanup"
    # Leave room for the first batch's final page to exceed the TID limit.
    late_key = 134000
    deleted = 135000
    survivor = deleted + 1

    def index_entries_form(key):
        return f"""(loop for index in (pg::table-indexes {table} (pg::get-database "postgres"))
                         collect (pg::btree-search (pg::pg-index-relfilenode index)
                                    (pg::encode-index-key '({key}) '(:int4))))"""

    def slot_status(tids):
        pairs = " ".join(f"({block} . {offset})" for block, offset in tids)
        return server.control(f"""(let ((node (pg::pg-class-relfilenode {table})))
          (loop for (block . offset) in '({pairs})
                collect (pg::with-buf-read-page (page node block)
                          (nth-value 1 (pg::page-get-lp page offset)))))""").splitlines()

    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as writer:
            writer.query(f"CREATE TABLE {name} (id integer PRIMARY KEY)")
            writer.query(f"CREATE INDEX batch_recovery_secondary ON {name} (id)")
            writer.query(f"INSERT INTO {name} SELECT generate_series(1, {survivor})")
            tids = []
            for key in (1, late_key):
                result = server.control(f"(caar {index_entries_form(key)})")
                match = re.search(r"^\((\d+) \. (\d+)\)$", result, re.MULTILINE)
                assert match, result
                tids.append(tuple(map(int, match.groups())))
            writer.query(f"DELETE FROM {name} WHERE id <= {deleted}")
            writer.query("CHECKPOINT")
        server.control(f"""(let ((pause (symbol-function 'pg::wal-test-pause))
                                  (index-boundaries 0))
          (setf (symbol-function 'pg::wal-test-pause)
                (lambda (current &rest options)
                  (unless (and (eq current :{point}) (= 1 (incf index-boundaries)))
                    (apply pause current options)))))""")
        crash_vacuum(fixture, server, name, point, freeze=True)
        flags = slot_status(tids)
        assert "(0 3)" in flags, flags
        early = server.control(index_entries_form(1))
        assert "(NIL NIL)" in early.splitlines(), early
        late_block, late_offset = tids[1]
        remaining = server.control(f"""(let ((entries {index_entries_form(late_key)}))
          (list (sort (mapcar #'length entries) #'<)
                (equal (apply #'append entries) '(({late_block} . {late_offset})))))""")
        assert "((0 1) T)" in remaining.splitlines(), remaining
        with contextlib.closing(fixture["Connection"](server.port)) as writer:
            assert writer.query(f"SELECT id FROM {name}") == [[str(survivor)]]
            writer.query(f"VACUUM FREEZE {name}")
            flags = slot_status(tids)
            assert "(0 0)" in flags, flags
            reaped = server.control(index_entries_form(late_key))
            assert "(NIL NIL)" in reaped.splitlines(), reaped
            writer.query(f"INSERT INTO {name} VALUES ({late_key})")
            entries = server.control(f"""(destructuring-bind (first second) {index_entries_form(late_key)}
              (list (length first) (length second) (equal first second)))""")
            assert "(1 1 T)" in entries.splitlines(), entries
            assert writer.query(f"SELECT id FROM {name} ORDER BY id") == [[str(late_key)], [str(survivor)]]
    finally:
        server.stop()
        shutil.rmtree(server.root)


def verify_deferred_vacuum_recovery(fixture, point, layout):
    """Crash while a durable indexed heap or TOAST prune is absent from its home file."""
    mixed = layout != "empty-toast"
    width = {"empty-toast": 7168, "mixed-toast": 3584, "mixed-heap": 1024}[layout]
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    expected_page = server.data / "pg_wal/test-deferred-toast-page"
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as writer:
            writer.query("CREATE TABLE deferred_toast (id integer PRIMARY KEY, payload text)")
            writer.query("ALTER TABLE deferred_toast ALTER COLUMN payload SET STORAGE EXTERNAL")
            payload = "x" * width
            writer.query(f"INSERT INTO deferred_toast SELECT i, '{payload}'::text FROM generate_series(1, 1000) i")
            predicate = "id % 2 = 0" if mixed else "id <= 500"
            writer.query(f"DELETE FROM deferred_toast WHERE {predicate}")
            writer.query("CHECKPOINT")
            if layout == "mixed-heap":
                node_sql = "SELECT relfilenode FROM pg_catalog.pg_class WHERE oid = 'deferred_toast'::regclass"
            else:
                node_sql = ("SELECT t.relfilenode FROM pg_catalog.pg_class p JOIN pg_catalog.pg_class t "
                            "ON t.oid = p.reltoastrelid WHERE p.oid = 'deferred_toast'::regclass")
            node = int(writer.query(node_sql)[0][0])
        server.control(f"""(let ((pause (symbol-function 'pg::wal-test-pause)))
          (setf (symbol-function 'pg::wal-test-pause)
                (lambda (current &rest options)
                  (if (eq current :{point})
                      (let ((entry
                              (sb-thread:with-mutex (pg::*smgr-lock*)
                                (let ((owner (pg::smgr-deferred-relation-owner {node} :main)))
                                  (when owner
                                    (loop for block being the hash-keys of (pg::smgr-deferred-page-owner-images owner)
                                          using (hash-value image)
                                          when ({"consp" if mixed else "vectorp"} image)
                                            return (cons block (pg::smgr-restore-deferred-page
                                                                image (pg::make-page)))))))))
                        (when entry
                          (let ((block (car entry)) (expected (cdr entry)))
                            (assert (not (equalp expected (pg::smgr-read {node} block))))
                            (assert (equalp expected (pg::wal-buffer-read {node} block)))
                            (pg::with-buf-read-page (page {node} block)
                              (assert (equalp expected page)))
                            (with-open-file (stream (merge-pathnames "test-deferred-toast-page"
                                                                     (pg::wal-directory))
                                                   :element-type '(unsigned-byte 8)
                                                   :direction :output :if-exists :supersede)
                              (write-sequence expected stream)
                              (dotimes (i 4) (write-byte (ldb (byte 8 (* i 8)) block) stream)))
                            (apply pause current options))))
                      (apply pause current options)))))""")
        crash_vacuum(fixture, server, "deferred_toast", point, freeze=True)
        expected, block = struct.unpack("<8192sI", expected_page.read_bytes())
        if not mixed:
            assert not any(expected[128:])
        recovered = server.control(f"""(with-open-file
            (stream (merge-pathnames "test-deferred-toast-page" (pg::wal-directory))
                    :element-type '(unsigned-byte 8))
          (let ((expected (pg::make-page)))
            (assert (= 8192 (read-sequence expected stream)))
            (assert (equalp expected (pg::smgr-read {node} {block})))
            :deferred-page-replayed))""")
        assert ":DEFERRED-PAGE-REPLAYED" in recovered.splitlines(), recovered
        with contextlib.closing(fixture["Connection"](server.port)) as reader:
            survivors = [[str(i)] for i in (range(1, 1001, 2) if mixed else range(501, 1001))]
            assert reader.query("SELECT id FROM deferred_toast ORDER BY id") == survivors
            reader.query("VACUUM FREEZE deferred_toast")
            assert reader.query(f"SELECT id FROM deferred_toast WHERE length(payload) = {len(payload)} ORDER BY id") == survivors
    finally:
        server.stop()
        shutil.rmtree(server.root)


def verify_vacuum_pressure_publication(fixture):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    table = table_form("pressure_reap")
    dead_slots = f"""(let* ((node (pg::pg-class-relfilenode {table}))
                            (last (1- (pg::buf-nblocks node))))
                       (loop for block in (list 0 last)
                             collect (pg::with-buf-read-page (page node block)
                                       (loop for i from 1 to (pg::page-lp-count page)
                                             count (= (nth-value 1 (pg::page-get-lp page i))
                                                      pg::+lp-dead+)))))"""
    dead_keys = f"""(loop for index in (pg::table-indexes {table} (pg::get-database "postgres"))
                          collect (let ((matches 0))
                                    (pg::btree-scan-equal
                                     (pg::pg-index-relfilenode index)
                                     (pg::encode-index-key '(1) '(:int4))
                                     (lambda (tid) (declare (ignore tid)) (incf matches)))
                                    matches))"""
    def page_counts():
        response = server.control(dead_slots)
        match = re.search(r"^\((\d+) (\d+)\)$", response, re.MULTILINE)
        assert match, response
        return tuple(map(int, match.groups()))

    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as writer:
            writer.query("CREATE TABLE pressure_reap (id integer PRIMARY KEY, payload varchar(127))")
            writer.query("CREATE INDEX pressure_lookup ON pressure_reap (id)")
            payload = "x" * 127
            writer.query("INSERT INTO pressure_reap VALUES " + ",".join(
                f"({i},'{payload}')" for i in range(1, 481)
            ))
            writer.query("DELETE FROM pressure_reap WHERE id % 2 = 1")
            [[heap_path]] = writer.query("SELECT pg_relation_filepath('pressure_reap'::regclass)")
            heap_file = (server.data / heap_path).resolve()
            assert heap_file.is_relative_to(server.data.resolve()) and heap_file.is_file()
            writer.query("CHECKPOINT")
        for point in ("after-maintenance-page-images", "after-wal-flush"):
            server.control("(setf pg::*wal-dirty-resident-limit-pages* 8)")
            crash_vacuum(fixture, server, "pressure_reap", point, freeze=True)
            first, last = page_counts()
            assert last == 0, (point, first, last)
            assert (first > 0) == (point == "after-wal-flush"), (point, first, last)
            assert "(1 1)" in server.control(dead_keys).splitlines()
        server.control("(setf pg::*wal-dirty-resident-limit-pages* 8)")
        wal = server.data / "pg_wal"
        point = "after-vacuum-indexes-before-reuse"
        server.control(f'(setf pg::*wal-test-pause-at* "{point}")')
        with contextlib.closing(fixture["Connection"](server.port)) as worker:
            worker.send(b"Q", b"VACUUM FREEZE pressure_reap\0")
            fixture["wait_for_file"](wal / f"test-paused-{point}", server.process)
            assert "(0 0)" in server.control(dead_keys).splitlines()
            first, last = page_counts()
            assert first > 0 and last > 0, (first, last)
            server.control('(setf pg::*wal-test-pause-at* "after-wal-flush")')
            (wal / f"test-resume-{point}").touch()
            fixture["wait_for_file"](wal / "test-paused-after-wal-flush", server.process)
            assert "T" in server.control("(vectorp pg::*vacuum-dirty-page-recycle-owner*)").splitlines()
            server.stop(immediate=True)
        (wal / "test-paused-after-wal-flush").unlink()
        corrupt_first_heap_page_tail(heap_file)
        server.start()
        assert "(0 0)" in server.control(dead_keys).splitlines()
        first, last = page_counts()
        assert first == 0 and last > 0, (first, last)
        server.control("(setf pg::*wal-dirty-resident-limit-pages* 2)")
        point = "before-pressure-page-compare"
        server.control(f"""(progn
          (defvar *pressure-retries* 0)
          (defvar *pressure-saw-pool* nil)
            (defvar *pressure-saw-page-events* nil)
          (defvar *pressure-test-stop-p* nil)
          (let ((publisher (symbol-function 'try-vacuum-page-publication))
                (node (pg-class-relfilenode {table})))
            (setf *wal-test-pause-at* "{point}"
                  (symbol-function 'try-vacuum-page-publication)
                  (lambda (relfilenode block source &rest options)
                    (declare (dynamic-extent options))
                    (let ((target (and (= node relfilenode) (zerop block))))
                      (when target (wal-test-pause-once :{point}))
                      (let ((accepted (apply publisher relfilenode block source options)))
                        (when (and target (not accepted)) (incf *pressure-retries*))
                        (when (and accepted *wal-dirty-page-recycle-pool*)
                          (setf *pressure-saw-pool* t)
                            (when (cdr *wal-maintenance-page-event-pool*)
                              (setf *pressure-saw-page-events* t))
                          (when *pressure-test-stop-p* (throw 'stop-autovacuum :stopped)))
                        accepted))))))""")
        with (contextlib.closing(fixture["Connection"](server.port)) as writer,
              contextlib.closing(fixture["Connection"](server.port)) as worker):
            writer.query("UPDATE pressure_reap SET payload='before' WHERE id=2")
            with ThreadPoolExecutor(max_workers=1) as pool:
                vacuum = pool.submit(worker.query, "VACUUM FREEZE pressure_reap")
                try:
                    fixture["wait_for_file"](wal / f"test-paused-{point}", server.process)
                    writer.query("UPDATE pressure_reap SET payload='concurrent' WHERE id=4")
                finally:
                    (wal / f"test-resume-{point}").touch()
                vacuum.result(timeout=30)
            assert "1" in server.control("*pressure-retries*").splitlines()
            assert "T" in server.control(
                "(and *pressure-saw-pool* *pressure-saw-page-events* "
                "(null *vacuum-dirty-page-recycle-owner*))"
            ).splitlines()
            assert writer.query("SELECT payload FROM pressure_reap WHERE id=4") == [["concurrent"]]
            assert writer.query("SELECT id FROM pressure_reap ORDER BY id") == [
                [str(i)] for i in range(2, 481, 2)
            ]
            writer.query("UPDATE pressure_reap SET payload='stop' WHERE id=2")
            stopped = server.control(f"""(let* ((database (get-database "postgres"))
                                                (table {table})
                                                (*pressure-test-stop-p* t))
              (list (catch 'stop-autovacuum
                      (vacuum-database-table database table (pg-class-relfilenode table)))
                      (null *vacuum-dirty-page-recycle-owner*)
                      (null *wal-maintenance-page-event-pool*)))""")
            assert "(:STOPPED T T)" in stopped.splitlines(), stopped
            writer.query("VACUUM FREEZE pressure_reap")
            pages, frozen = writer.query(
                "SELECT relpages, relallfrozen FROM pg_class WHERE relname='pressure_reap'"
            )[0]
            assert int(pages) > 6 and pages == frozen
            writer.query("INSERT INTO pressure_reap VALUES (1,'reused')")
            assert writer.query("SELECT payload FROM pressure_reap WHERE id=1") == [["reused"]]
    finally:
        server.stop()
        shutil.rmtree(server.root)


def verify_vacuum_clean_page_retry(fixture):
    """A concurrent update supersedes a proposal made from a clean scratch page."""
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    table = table_form("compare_probe")
    point = "before-clean-page-compare"
    expected = [["1", "after"]]
    try:
        server.start()
        wal = server.data / "pg_wal"
        with (contextlib.closing(fixture["Connection"](server.port)) as writer,
              contextlib.closing(fixture["Connection"](server.port)) as worker):
            writer.query("CREATE TABLE compare_probe (id int, payload varchar(127))")
            writer.query("INSERT INTO compare_probe VALUES (1, 'before'), (2, 'seed')")
            writer.query("DELETE FROM compare_probe WHERE id = 2")
            writer.query("CHECKPOINT")
            server.control(f"""(progn
              (defvar *clean-page-attempts* 0)
              (defvar *clean-page-first-result* :pending)
              (let ((publish (symbol-function 'try-vacuum-page-publication))
                    (node (pg-class-relfilenode {table})))
                ;; DELETE can leave the written page in the clean cache
                ;; even after CHECKPOINT. Force the scratch read under test.
                (with-smgr-lock (smgr-invalidate-clean-relation-locked node :main))
                (setf *wal-test-pause-at* "{point}"
                      (symbol-function 'try-vacuum-page-publication)
                      (lambda (relfilenode block source &rest options)
                        (if (and (= node relfilenode) (zerop block)
                                 (= 1 (incf *clean-page-attempts*)))
                            (progn
                              (assert (eq source *vacuum-source-page*))
                              (wal-test-pause-once :{point})
                              (setf *clean-page-first-result*
                                    (apply publish relfilenode block source options)))
                            (apply publish relfilenode block source options))))))""")
            with ThreadPoolExecutor(max_workers=1) as pool:
                vacuum = pool.submit(worker.query, "VACUUM FREEZE compare_probe")
                try:
                    fixture["wait_for_file"](wal / f"test-paused-{point}", server.process)
                    writer.query("UPDATE compare_probe SET payload = 'after' WHERE id = 1")
                    # The resumed compare must detect the change in the physical page.
                    writer.query("CHECKPOINT")
                    visible = server.control(f"""(with-wal-page-state-lock
                      (not (null (wal-visible-page-reference-under-lock
                                  (wal-page-key (pg-class-relfilenode {table}) 0 :main)))))""")
                    assert "NIL" in visible.splitlines(), visible
                finally:
                    (wal / f"test-resume-{point}").touch()
                vacuum.result(timeout=30)
            result = server.control("(list *clean-page-attempts* *clean-page-first-result*)")
            assert "(2 NIL)" in result.splitlines(), result
            assert writer.query("SELECT id, payload FROM compare_probe") == expected

        server.stop(immediate=True)
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as reader:
            assert reader.query("SELECT id, payload FROM compare_probe") == expected
    finally:
        server.stop()
        shutil.rmtree(server.root)


def verify_network_index_vacuum_replay(fixture):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    table = table_form("network_reap")
    count_dead_keys = f"""
      (let* ((database (pg::get-database "postgres"))
             (indexes (pg::table-indexes {table} database)))
        (loop for index in indexes
              for type = (if (string= (pg::pg-index-name index) "network_reap_address")
                             :inet :inet-array)
              for value = (pg::sql-cast-value (if (eq type :inet) "10.0.0.1/8" "{{10.0.0.1/8}}")
                                              :text type -1)
              for count = 0
              do (pg::btree-scan-equal (pg::pg-index-relfilenode index)
                                       (pg::encode-index-key (list value) (list type))
                                       (lambda (tid) (declare (ignore tid)) (incf count)))
              collect count))"""
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as writer:
            writer.query("CREATE TABLE network_reap (address inet, routes inet[])")
            writer.query("CREATE UNIQUE INDEX network_reap_address ON network_reap (address)")
            writer.query("CREATE UNIQUE INDEX network_reap_routes ON network_reap (routes)")
            writer.query("INSERT INTO network_reap VALUES ('10.0.0.1/8','{10.0.0.1/8}'), "
                         "('2001:db8::1/64','{2001:db8::1/64,NULL}')")
            writer.query("DELETE FROM network_reap WHERE address = inet '10.0.0.1/8'")
        assert "(1 1)" in server.control(count_dead_keys).splitlines()
        crash_vacuum(fixture, server, "network_reap", "after-vacuum-indexes-before-reuse", freeze=True)
        reaped = server.control(count_dead_keys)
        assert "(0 0)" in reaped.splitlines(), reaped
        with contextlib.closing(fixture["Connection"](server.port)) as reader:
            assert reader.query("SELECT address, routes FROM network_reap") == [
                ["2001:db8::1/64", "{2001:db8::1/64,NULL}"],
            ]
            reader.query("VACUUM FREEZE network_reap")
            assert reader.query("SELECT relallfrozen FROM pg_class WHERE relname='network_reap'") == [["1"]]
            reader.query("INSERT INTO network_reap VALUES ('10.0.0.1/8','{10.0.0.1/8}')")
        assert "(1 1)" in server.control(count_dead_keys).splitlines()
    finally:
        server.stop()


def verify_segmented_index_vacuum_replay(fixture):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    payload = "abcde" * 180
    table = table_form("segmented_reap")
    probe_index = f"""
      (let* ((database (pg::get-database "postgres"))
             (index (find "segmented_reap_payload" (pg::table-indexes {table} database)
                          :key #'pg::pg-index-name :test #'equal))
             (node (pg::pg-index-relfilenode index))
             (segments 0))
        (dotimes (block (pg::buf-nblocks node))
          (pg::with-buf-read-page (page node block)
            (when (and page (= (pg::btree-page-type page) pg::+btree-page-leaf+))
              (pg::do-live-page-items (page slot offset size)
                 (multiple-value-bind (field count) (pg::btree-leaf-item-shape page offset size)
                   (when (logbitp 15 field)
                     (incf segments count)))))))
        (cons segments
              (loop for id in '(1 2)
                    for count = 0
                    do (pg::btree-scan-equal
                        node (pg::encode-index-key (list "{payload}" id) '(:text :int4))
                        (lambda (tid) (declare (ignore tid)) (incf count)))
                    collect count)))"""
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as writer:
            writer.query("CREATE TABLE segmented_reap (id int PRIMARY KEY, payload text)")
            writer.query("CREATE UNIQUE INDEX segmented_reap_payload ON segmented_reap(payload, id)")
            writer.query(f"INSERT INTO segmented_reap VALUES (1, '{payload}'), (2, '{payload}')")
            writer.query("DELETE FROM segmented_reap WHERE id = 2")
        before = server.control(probe_index)
        assert "(2 1 1)" in before.splitlines(), before
        crash_vacuum(fixture, server, "segmented_reap", "after-vacuum-indexes-before-reuse", freeze=True)
        after = server.control(probe_index)
        assert "(1 1 0)" in after.splitlines(), after
        with contextlib.closing(fixture["Connection"](server.port)) as reader:
            assert reader.query("SELECT id, payload FROM segmented_reap") == [["1", payload]]
            reader.query("VACUUM FREEZE segmented_reap")
            assert reader.query(
                "SELECT relallfrozen FROM pg_class WHERE relname = 'segmented_reap'"
            ) == [["1"]]
    finally:
        server.stop()
        shutil.rmtree(server.root)


def verify_aborted_insert_reap(fixture):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    table = table_form("abort_horizon")
    slot_unused = f"""(pg::with-buf-read-page (page (pg::pg-class-relfilenode {table}) 0)
        (= (nth-value 1 (pg::page-get-lp page 2)) pg::+lp-unused+))"""
    try:
        server.start()
        with (contextlib.closing(fixture["Connection"](server.port)) as reader,
              contextlib.closing(fixture["Connection"](server.port)) as writer):
            writer.query("CREATE TABLE abort_horizon (i integer PRIMARY KEY)")
            writer.query("INSERT INTO abort_horizon VALUES (1)")
            reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
            assert reader.query("SELECT i FROM abort_horizon") == [["1"]]
            writer.query("BEGIN")
            writer.query("INSERT INTO abort_horizon VALUES (2)")
            writer.query("ROLLBACK")
            assert "NIL" in server.control(slot_unused).splitlines()
            writer.query("VACUUM abort_horizon")
            assert "T" in server.control(slot_unused).splitlines()
            assert reader.query("SELECT i FROM abort_horizon") == [["1"]]
            reader.query("COMMIT")
            writer.query("INSERT INTO abort_horizon VALUES (2)")
            assert writer.query("SELECT i FROM abort_horizon WHERE i = 2") == [["2"]]
    finally:
        server.stop()


def verify_standby_feedback(fixture):
    source = fixture["OwnedLisp"]()
    target = fixture["OwnedLisp"](parameters=(("hot_standby_feedback", "on"),
                                              ("wal_receiver_status_interval", "1")))
    try:
        source.start()
        target.data.mkdir(mode=0o700)
        with contextlib.closing(fixture["Connection"](source.port)) as primary:
            primary.query("CREATE TABLE feedback_probe (id integer PRIMARY KEY) WITH "
                          "(autovacuum_enabled = false, autovacuum_vacuum_threshold = 0, "
                          "autovacuum_vacuum_insert_threshold = -1)")
            primary.query("INSERT INTO feedback_probe VALUES (1), (2)")
            table = table_form("feedback_probe")
            tid_line = next(line for line in source.control(feedback_storage_probe(table)).splitlines()
                            if line.startswith("(") and " . " in line)
            tid = tuple(map(int, tid_line.strip("()").split(" . ")))
            probe = feedback_storage_probe(table, tid)
            source.control(f'(pg::physical-base-backup "{target.data}/" "scheduler_feedback")')
            target.start()
            target.control(f'(pg::physical-follow-start "127.0.0.1" {source.port} "scheduler_feedback")')
            with contextlib.closing(fixture["Connection"](target.port)) as standby:
                standby.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
                assert standby.query("SELECT id FROM feedback_probe ORDER BY id") == [["1"], ["2"]]
                primary.query("DELETE FROM feedback_probe WHERE id = 1")
                deadline = time.monotonic() + 15
                with contextlib.closing(fixture["Connection"](target.port)) as replay_probe:
                    while replay_probe.query("SELECT id FROM feedback_probe ORDER BY id") != [["2"]]:
                        assert time.monotonic() < deadline, "the standby did not replay the delete"
                        time.sleep(0.25)
                held = """(let ((next (pg::next-full-xid)))
                            (< (pg::wal-limit-xmin-by-physical-feedback next :include-senders t) next))"""
                deadline = time.monotonic() + 15
                while "T" not in source.control(held).splitlines():
                    assert time.monotonic() < deadline, "the primary did not receive a standby horizon"
                    time.sleep(0.25)
                primary.query("VACUUM feedback_probe")
                assert read_dead_counter(source, table) == 1
                manual = next(line for line in source.control(probe).splitlines() if line.startswith("(T T "))
                assert manual.split()[2] == "0", manual
                primary.query("ALTER TABLE feedback_probe SET (autovacuum_enabled = true)")
                outcome = """(let ((job (getf (pg::autovacuum-status) :last)))
                                 (when (equal (getf job :relation) "feedback_probe")
                                   (list (getf job :outcome) (getf job :tuples-reclaimed))))"""
                deadline = time.monotonic() + 10
                while "(:COMPLETED 0)" not in (status := source.control(outcome)):
                    assert time.monotonic() < deadline, status
                    time.sleep(0.25)
                assert read_dead_counter(source, table) == 1
                assert manual in source.control(probe).splitlines()
                assert standby.query("SELECT id FROM feedback_probe WHERE id = 1") == [["1"]]
                standby.query("COMMIT")
                deadline = time.monotonic() + 15
                while "(:COMPLETED 1)" not in (status := source.control(outcome)):
                    assert time.monotonic() < deadline, status
                    time.sleep(0.25)
                assert read_dead_counter(source, table) == 0
                reclaimed = next(line for line in source.control(probe).splitlines() if line.startswith("(NIL NIL "))
                assert int(reclaimed.split()[2]) & 1, reclaimed
    finally:
        target.stop()
        source.stop()


def verify_default_freeze_before_xid_stop(fixture):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("CREATE TABLE default_freeze_probe (id integer PRIMARY KEY)")
            connection.query("INSERT INTO default_freeze_probe VALUES (1)")
            horizon = f"(pg::pg-class-relfrozenxid {table_form('default_freeze_probe')})"
            original = next(int(line) for line in server.control(horizon).splitlines() if line.isdigit())
            # The next real write must cross the default age and trigger mandatory scheduling.
            server.control(f"(sb-thread:with-mutex (pg::*xid-lock*) "
                           f"  (setf pg::*next-xid* (+ {original} pg::+autovacuum-freeze-max-age+)))")
            connection.query("INSERT INTO default_freeze_probe VALUES (2)")
            deadline = time.monotonic() + 15
            while True:
                current = next(int(line) for line in server.control(
                    f"(pg::with-write-lock {horizon})").splitlines() if line.isdigit())
                if current > original:
                    break
                assert time.monotonic() < deadline, server.control("(pg::autovacuum-status)")
                time.sleep(0.25)
            assert connection.query("SELECT id FROM default_freeze_probe ORDER BY id") == [["1"], ["2"]]
    finally:
        server.stop()


def verify_live_xid_rollover(fixture):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    table = table_form("live_wrap_probe")
    tuple_epochs = f"""
        (let* ((table {table})
               (heap (pg::pg-class-relfilenode table))
               (db (pg::get-database "postgres"))
               (index (pg::pg-index-relfilenode (first (pg::table-indexes table db)))))
          (flet ((xmin (id)
                   (let* ((key (pg::encode-index-key (list id) '(:int4)))
                          (tid (first (pg::btree-search index key))))
                     (pg::htup-xmin
                      (pg::heapam-get-tuple heap (car tid) (cdr tid) (pg::pg-class-columns table))))))
            (and (= (xmin 1) pg::+frozen-xid+)
                 (>= (xmin 7) (+ (ash 1 32) pg::+first-normal-xid+)))))
    """
    expected = [[str(row)] for row in range(1, 8)]
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            # Seed the disposable server before any user relation exists.
            # The allocator still makes its normal durable reservations.
            server.control("(sb-thread:with-mutex (pg::*xid-lock*) "
                           "  (setf pg::*next-xid* (- (ash 1 32) 5)))")
            connection.query("CREATE TABLE live_wrap_probe (id integer PRIMARY KEY)")
            for row in range(1, 8):
                connection.query(f"INSERT INTO live_wrap_probe VALUES ({row})")
            assert connection.query("SELECT id FROM live_wrap_probe ORDER BY id") == expected
            assert "T" in server.control(tuple_epochs).splitlines()
        server.stop(immediate=True)
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            assert connection.query("SELECT id FROM live_wrap_probe ORDER BY id") == expected
            assert "T" in server.control(tuple_epochs).splitlines()
            connection.query("INSERT INTO live_wrap_probe VALUES (8)")
            assert connection.query("SELECT id FROM live_wrap_probe WHERE id = 8") == [["8"]]
    finally:
        server.stop()


def verify_owned_toast(server, connection, fixture):
    connection.query("CREATE TABLE toast_probe (id integer PRIMARY KEY, payload text) WITH "
                     "(autovacuum_vacuum_threshold = 0, autovacuum_vacuum_insert_threshold = -1)")
    connection.query("ALTER TABLE toast_probe ALTER COLUMN payload SET STORAGE EXTERNAL")
    connection.query("CREATE TABLE toast_probe_child (parent_id integer REFERENCES toast_probe(id))")
    payload = "PgLisp!" * 1024
    connection.query(f"INSERT INTO toast_probe VALUES (1, '{payload}'), (2, 'alive')")
    table = table_form("toast_probe")
    toast_node = f"(pg::pg-toast-relfilenode (pg::pg-class-toast {table}))"
    outcome = f"""(let ((job (getf (pg::autovacuum-status) :last)))
                    (when (and (equal (getf job :relation) "toast_probe")
                               (eq (getf job :outcome) :completed))
                      (let ((reclaimed (getf job :tuples-reclaimed)))
                        (list (eql (getf job :heap-relfilenode) {toast_node})
                              (zerop reclaimed) (> reclaimed 1)))))"""
    with contextlib.closing(fixture["Connection"](server.port)) as reader:
        reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
        assert reader.query("SELECT payload FROM toast_probe WHERE id = 1") == [[payload]]
        connection.query("DELETE FROM toast_probe WHERE id = 1")
        deadline = time.monotonic() + 10
        while "(T T NIL)" not in (status := server.control(outcome)):
            assert time.monotonic() < deadline, status
            time.sleep(0.25)
        assert read_dead_counter(server, table) == 1
        assert reader.query("SELECT payload FROM toast_probe WHERE id = 1") == [[payload]]
        reader.query("COMMIT")
    deadline = time.monotonic() + 12
    while "(T NIL T)" not in (status := server.control(outcome)):
        assert time.monotonic() < deadline, status
        time.sleep(0.25)
    wait_for_dead_counter(server, table, 0)
    assert connection.query("SELECT id, payload FROM toast_probe") == [["2", "alive"]]


def read_change_counters(server, table, *, toast=False):
    node = (f"(pg::pg-toast-relfilenode (pg::pg-class-toast {table}))" if toast
            else f"(pg::pg-class-relfilenode {table})")
    form = (f'(let ((node {node})) '
            '(sb-thread:with-mutex (pg::*maintenance-counters-lock*) '
            '(let ((counters (gethash node pg::*maintenance-counters*))) '
            '(list (pg::maintenance-counters-inserted counters) '
            '(pg::maintenance-counters-dead counters) '
            '(pg::maintenance-counters-live-delta counters)))))')
    return next(tuple(map(int, line[1:-1].split())) for line in server.control(form).splitlines()
                if line.startswith("(") and line.endswith(")"))


def verify_transaction_counters(server, connection, table):
    connection.query("BEGIN")
    connection.query("INSERT INTO scheduler_probe VALUES (3)")
    connection.query("UPDATE scheduler_probe SET id = id WHERE id = 2")
    connection.query("ROLLBACK")
    connection.query("BEGIN")
    connection.query("SAVEPOINT vacuum_counters")
    connection.query("INSERT INTO scheduler_probe VALUES (5)")
    connection.query("ROLLBACK TO vacuum_counters")
    connection.query("DELETE FROM scheduler_probe WHERE id = 1")
    connection.send(b'Q', b'COPY scheduler_probe FROM STDIN\0')
    assert connection.receive()[0] == b'G'
    connection.send(b'd', b'1\n')
    connection.send(b'c', b'')
    assert connection.receive() == (b'C', b'COPY 1\0')
    assert connection.receive() == (b'Z', b'T')
    connection.query("INSERT INTO scheduler_probe VALUES (2) ON CONFLICT (id) DO UPDATE SET id = EXCLUDED.id")
    connection.query("COMMIT")
    assert read_change_counters(server, table) == (3, 5, 2)
    # The two original rows, one delete, one COPY row and the conflict update.
    assert connection.query("SELECT n_mod_since_analyze FROM pg_stat_user_tables "
                            "WHERE relname='scheduler_probe'") == [["5"]]


def verify_partial_statement_counters(server, connection):
    table = table_form("scheduler_partial")
    connection.query("CREATE TABLE scheduler_partial (id integer PRIMARY KEY) "
                     "WITH (autovacuum_enabled = false)")
    connection.query("INSERT INTO scheduler_partial VALUES (1), (2)")
    assert connection.observe("INSERT INTO scheduler_partial VALUES (3), (1)") == ("error", "23505")
    assert read_dead_counter(server, table) == 1

    connection.query("BEGIN")
    connection.query("SAVEPOINT partial_update")
    assert connection.observe(
        "UPDATE scheduler_partial SET id = CASE WHEN id=1 THEN 3 ELSE 1/(id-2) END"
    ) == ("error", "22012")
    connection.query("ROLLBACK TO partial_update")
    connection.query("COMMIT")
    assert read_dead_counter(server, table) == 2

    connection.send(b'Q', b'COPY scheduler_partial FROM STDIN\0')
    assert connection.receive()[0] == b'G'
    connection.send(b'd', b'3\n')
    connection.send(b'd', b'1\n')
    connection.send(b'c', b'')
    kind, body = connection.receive()
    assert kind == b'E' and connection.error_fields(body).get('C') == '23505'
    assert connection.receive() == (b'Z', b'I')
    assert read_dead_counter(server, table) == 3
    assert connection.query("SELECT id FROM scheduler_partial ORDER BY id") == [['1'], ['2']]

    connection.query("BEGIN")
    connection.query("TRUNCATE scheduler_partial")
    assert connection.observe("INSERT INTO scheduler_partial VALUES (4), (4)") == ("error", "23505")
    connection.query("ROLLBACK")
    assert read_dead_counter(server, table) == 3
    assert connection.query("SELECT id FROM scheduler_partial ORDER BY id") == [['1'], ['2']]

    connection.query("BEGIN")
    connection.query("TRUNCATE scheduler_partial")
    connection.query("SAVEPOINT writes")
    assert connection.observe("INSERT INTO scheduler_partial VALUES (4), (4)") == ("error", "23505")
    connection.query("ROLLBACK TO writes")
    connection.query("COMMIT")
    assert read_dead_counter(server, table) == 1
    assert connection.query("SELECT id FROM scheduler_partial") == []

    connection.query("BEGIN")
    connection.query("CREATE TABLE scheduler_partial_new (id integer PRIMARY KEY) "
                     "WITH (autovacuum_enabled = false)")
    connection.query("INSERT INTO scheduler_partial_new VALUES (1)")
    connection.query("SAVEPOINT writes_new")
    assert connection.observe("INSERT INTO scheduler_partial_new VALUES (2), (1)") == ("error", "23505")
    connection.query("ROLLBACK TO writes_new")
    connection.query("COMMIT")
    assert read_change_counters(server, table_form("scheduler_partial_new")) == (1, 1, 1)
    assert connection.query("SELECT id FROM scheduler_partial_new") == [['1']]

    connection.query("CREATE TABLE scheduler_partial_batch (id integer NOT NULL) "
                     "WITH (autovacuum_enabled = false)")
    rows = ", ".join(["(1)"] * 64 + ["(NULL)"])
    assert connection.observe("INSERT INTO scheduler_partial_batch VALUES " + rows) == ("error", "23502")
    assert read_dead_counter(server, table_form("scheduler_partial_batch")) == 64
    assert connection.query("SELECT count(*) FROM scheduler_partial_batch") == [['0']]
    # Failed writes create dead versions but never count towards ANALYZE.
    assert connection.query("SELECT relname, n_mod_since_analyze FROM pg_stat_user_tables "
                            "WHERE relname IN ('scheduler_partial', 'scheduler_partial_batch', "
                            "'scheduler_partial_new') ORDER BY relname") == [
        ["scheduler_partial", "2"], ["scheduler_partial_batch", "0"], ["scheduler_partial_new", "1"]]


def verify_partial_toast_statement_counters(server, connection):
    name = "scheduler_partial_toast"
    table = table_form(name)
    connection.query(f"CREATE TABLE {name} (id integer PRIMARY KEY, payload text) "
                     "WITH (autovacuum_enabled = false)")
    connection.query(f"ALTER TABLE {name} ALTER COLUMN payload SET STORAGE EXTERNAL")
    connection.query(f"INSERT INTO {name} VALUES (1, '{FROZEN_CATALOG_PAYLOAD}')")
    assert read_change_counters(server, table, toast=True) == (3, 0, 3)
    duplicate = f"INSERT INTO {name} VALUES (2, '{FROZEN_CATALOG_PAYLOAD}'), (1, 'duplicate')"
    assert connection.observe(duplicate) == ("error", "23505")
    assert read_change_counters(server, table, toast=True) == (3, 3, 3)

    connection.query("BEGIN")
    connection.query("SAVEPOINT partial_toast")
    assert connection.observe(duplicate) == ("error", "23505")
    connection.query("ROLLBACK TO SAVEPOINT partial_toast")
    connection.query("COMMIT")
    assert read_change_counters(server, table, toast=True) == (3, 6, 3)

    connection.query(f"VACUUM (FREEZE) {name}")
    assert read_change_counters(server, table, toast=True) == (0, 0, 3)
    assert connection.query(f"SELECT id, payload FROM {name}") == [["1", FROZEN_CATALOG_PAYLOAD]]


def verify_shared_scheduler(server, connection):
    connection.query("CREATE TABLE scheduler_source_probe (id integer)")
    server.control(
        "(progn (defparameter pg::*scheduler-source-probe* nil) "
        " (pg::register-maintenance-job-source :probe-selector-error "
        "  (let ((first-p t)) "
        "   (lambda () (when first-p (setf first-p nil) (error \"selector probe\"))))) "
        " (dolist (name '(:probe-first :probe-second)) "
        "  (let ((source name)) "
        "   (pg::register-maintenance-job-source "
        "    source "
        "    (lambda () "
        "      (unless (assoc source pg::*scheduler-source-probe*) "
        f"       (let* ((table {table_form('scheduler_source_probe')}) "
        '              (database (gethash "postgres" (pg::catalog-databases pg::*catalog*)))) '
        "        (values database table (pg::pg-class-relfilenode table) "
        "                (pg::pg-class-heap-generation table) "
        "          (lambda (stopping-p) "
        "            (assert (eq pg::*maintenance-scheduler* "
        "                        (pg::start-maintenance-scheduler))) "
        "            (assert (and (not (funcall stopping-p)) "
        '                         (string= (pg::backend-database pg::*backend*) "postgres") '
        "                         (null (pg::backend-xid pg::*backend*)))) "
         "            (when (eq source :probe-second) "
         "              (let ((first (assoc :probe-first pg::*scheduler-source-probe*))) "
         "                (assert (and first (= (pg::clog-get (cdr first)) pg::+clog-aborted+))))) "
        "            (push (cons source (pg::get-current-xid)) "
        "                  pg::*scheduler-source-probe*) "
        "            (when (eq source :probe-first) (error \"job probe\")))))))))))"
    )
    try:
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if "T" in server.control(
                "(let ((events pg::*scheduler-source-probe*)) "
                "  (and (equal (mapcar #'car events) '(:probe-second :probe-first)) "
                 "       (/= (cdar events) (cdadr events)) "
                "       (every (lambda (entry) (= (pg::clog-get (cdr entry)) pg::+clog-aborted+)) "
                "              events)))"
            ).splitlines():
                break
            time.sleep(0.05)
        else:
            raise AssertionError("shared maintenance sources did not run in order")
    finally:
        server.control("(progn (pg::unregister-maintenance-job-source :probe-first) "
                       "       (pg::unregister-maintenance-job-source :probe-second) "
                       "       (pg::unregister-maintenance-job-source :probe-selector-error))")


def verify_scheduler_relation_incarnation(server, connection, *, truncate=False):
    name = "scheduler_recreated"
    connection.query(f"CREATE TABLE {name} (id integer)")
    server.control(f"(progn (defparameter pg::*scheduler-retired-table* {table_form(name)}) "
                   "(defparameter pg::*scheduler-retired-generation* "
                   "  (pg::pg-class-heap-generation pg::*scheduler-retired-table*)) "
                   "(defparameter pg::*scheduler-retired-survey* "
                   "  (find pg::*scheduler-retired-table* (pg::maintenance-survey-inventory) "
                   "        :key #'pg::maintenance-survey-target-table)))")
    if truncate:
        connection.query(f"TRUNCATE {name}")
        assert "T" in server.control(
            f"(and (eq {table_form(name)} pg::*scheduler-retired-table*) "
            f"     (> (pg::pg-class-heap-generation {table_form(name)}) "
            "        pg::*scheduler-retired-generation*))"
        ).splitlines()
        assert "T" in server.control(
            "(let ((target pg::*scheduler-retired-survey*)) "
            "  (and target (not (pg::scan-maintenance-survey-target target)) "
            "       (null (pg::maintenance-survey-target-counters target))))"
        ).splitlines()
    else:
        connection.query(f"DROP TABLE {name}")
        connection.query(f"CREATE TABLE {name} (id integer)")
    server.control("""
      (progn
        (defparameter pg::*scheduler-incarnation-events* nil)
        (pg::register-maintenance-job-source
         :incarnation-probe
         (let ((stale-p t))
           (lambda ()
             (let* ((database (gethash "postgres" (pg::catalog-databases pg::*catalog*)))
                    (table (if stale-p
                               pg::*scheduler-retired-table*
                               (gethash "scheduler_recreated" (pg::database-tables database))))
                    (kind (if stale-p :stale :current)))
               (setf stale-p nil)
               (unless pg::*scheduler-incarnation-events*
                 (values database table (pg::pg-class-relfilenode table)
                         (if (eq kind :stale) pg::*scheduler-retired-generation*
                             (pg::pg-class-heap-generation table))
                         (lambda (stop-p)
                           (declare (ignore stop-p))
                           (push kind pg::*scheduler-incarnation-events*)))))))))
    """)
    try:
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            events = server.control("pg::*scheduler-incarnation-events*").splitlines()
            if "(:CURRENT)" in events:
                break
            assert "(:STALE)" not in events, events
            time.sleep(0.05)
        else:
            raise AssertionError("job for the current table did not run after discarding stale work")
    finally:
        server.control("(pg::unregister-maintenance-job-source :incarnation-probe)")
        connection.query(f"DROP TABLE {name}")


def verify_idle_maintenance_reader_cleanup(server, connection):
    connection.query("CREATE TABLE idle_maintenance_reader (id integer)")
    table = table_form("idle_maintenance_reader")
    result = server.control(f"""
      (let ((database (pg::get-database "postgres"))
            (table {table}))
        (loop for fail-p in '(nil t)
              always
              (let ((reader nil) (outcome nil))
                (setf outcome
                      (handler-case
                          (pg::call-with-maintenance-backend
                           database "maintenance reader test"
                           (lambda ()
                             (pg::with-registered-table (table node xid :read)
                               (setf reader xid)
                               (assert (and (minusp reader) (plusp node)
                                            (eq :idle (pg::backend-state pg::*backend*))
                                            (pg::relation-user-active-p reader)))
                               (if fail-p (error "injected reader failure") :returned))))
                        (simple-error (condition)
                          (unless (equal (simple-condition-format-control condition)
                                         "injected reader failure")
                            (error condition))
                          :failed)))
                (and reader (eq outcome (if fail-p :failed :returned))
                     (not (pg::relation-user-active-p reader))))))
    """)
    assert "T" in result.splitlines(), result
    connection.query("DROP TABLE idle_maintenance_reader")


def inject_scheduler_pass_error(server):
    install = """(let* ((name 'pg::maintenance-dispatch-pass)
                         (original (symbol-function name)))
                    (setf (symbol-function name)
                          (lambda (&rest arguments)
                            (declare (ignore arguments))
                            (setf (symbol-function name) original
                                  (symbol-value 'pg::*scheduler-pass-error-injected*) t)
                            (error "injected maintenance pass error")))
                    :armed)"""
    assert ":ARMED" in server.control(install)
    deadline = time.monotonic() + 10
    while "T" not in server.control("(boundp 'pg::*scheduler-pass-error-injected*)").splitlines():
        assert time.monotonic() < deadline
        time.sleep(0.1)


def verify_shutdown_during_index_vacuum(fixture):
    server = fixture["OwnedLisp"]()
    marker = server.data / "test-index-vacuum-active"
    table = table_form("shutdown_index_probe")
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query(
                "CREATE TABLE shutdown_index_probe (id integer PRIMARY KEY) WITH "
                "(autovacuum_vacuum_threshold = 0, autovacuum_vacuum_insert_threshold = -1)"
            )
            connection.query("INSERT INTO shutdown_index_probe SELECT generate_series(1, 16000)")
            index_entry = feedback_storage_probe(table)
            assert "(0 . 1)" in server.control(index_entry).splitlines()
            server.control("""
              (let* ((name 'pg::btree-vacuum-delete-page-tids)
                     (original (symbol-function name)))
                (setf (symbol-function name)
                      (lambda (&rest arguments)
                        (destructuring-bind (node block dead &rest scratch) arguments
                          (declare (ignore scratch))
                          (let* ((blocks (pg::buf-nblocks node))
                                 (delete-p
                                  (and pg::*vacuum-stop-requested-p*
                                       (<= (floor blocks 2) block (- blocks 2))
                                       (pg::with-buf-read-page (page node block)
                                         (and (= (pg::btree-page-type page) pg::+btree-page-leaf+)
                                                (pg::btree-vacuum-leaf-action page dead))))))
                            (prog1 (apply original arguments)
                              (when delete-p
                                (setf (symbol-function name) original)
                                (with-open-file (stream (pg::pgdata-path "test-index-vacuum-active")
                                                       :direction :output :if-exists :supersede)
                                  (write-line "index entry deleted with pages left to scan" stream))
                                (loop repeat 1000
                                      until (pg::shutdown-in-progress-p)
                                      do (sleep 0.01)))))))))
            """)
            connection.query("DELETE FROM shutdown_index_probe WHERE id <= 13000")
        fixture["wait_for_file"](marker, server.process)
        assert ":VACUUM-INDEXES" in server.control(
            "(getf (getf (pg::autovacuum-status) :current) :phase)"
        ).splitlines()
        server.process.send_signal(signal.SIGINT)
        assert server.process.wait(timeout=12) == 0, server.root / "server.log"
        server.stop()
        server.parameters = (("autovacuum", "off"),)
        server.start()
        slot = f"""
          (pg::with-buf-read-page (page
                                  (pg::pg-class-relfilenode {table}) 0)
            (nth-value 1 (pg::page-get-lp page 1)))
        """
        assert "3" in server.control(slot).splitlines()
        assert "NIL" in server.control(index_entry).splitlines()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("VACUUM shutdown_index_probe")
            assert "0" in server.control(slot).splitlines()
            assert connection.query("SELECT count(*), min(id), max(id) FROM shutdown_index_probe") == [
                ["3000", "13001", "16000"]
            ]
    finally:
        server.stop()


def verify_shutdown_while_index_vacuum_waits(fixture, method):
    columns, index, phase = {
        "btree": ("id integer PRIMARY KEY", None, ":VACUUM-INDEXES"),
        "gin": ("id integer, body jsonb DEFAULT '{\"k\":1}'::jsonb", "gin (body)", ":VACUUM-INDEXES"),
        "brin": ("id integer", "brin (id) WITH (pages_per_range = 1)", ":INDEX-CLEANUP"),
    }[method]
    server = fixture["OwnedLisp"]()
    marker = server.data / "test-index-reader-held"
    table = table_form("shutdown_index_wait_probe")
    try:
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query(
                f"CREATE TABLE shutdown_index_wait_probe ({columns}) WITH "
                "(autovacuum_vacuum_threshold = 0, autovacuum_vacuum_insert_threshold = -1)"
            )
            if index:
                connection.query(f"CREATE INDEX wait_probe_idx ON shutdown_index_wait_probe USING {index}")
            connection.query("INSERT INTO shutdown_index_wait_probe (id) VALUES (1), (2)")
            index_node = (f"(pg::pg-index-relfilenode "
                          f'(first (pg::table-indexes {table} (pg::get-database "postgres"))))')
            server.control(f"""
              (let ((node {index_node}))
                (sb-thread:make-thread
                 (lambda ()
                   (pg::call-with-btree-relation-read-lock
                    node
                    (lambda ()
                      (with-open-file (stream (pg::pgdata-path "test-index-reader-held")
                                             :direction :output :if-exists :supersede)
                        (write-line "reader owns the index" stream))
                      (loop (sleep 1)))))
                 :name "test retained {method} reader"))
            """)
            fixture["wait_for_file"](marker, server.process)
            connection.query("DELETE FROM shutdown_index_wait_probe WHERE id = 1")
        waiters = f"""
          (let ((state (pg::btree-relation-lock {index_node})))
            (sb-thread:with-mutex ((pg::btree-relation-lock-state-mutex state))
              (pg::btree-relation-lock-state-waiting-writers state)))
        """
        deadline = time.monotonic() + 15
        while "1" not in server.control(waiters).splitlines():
            assert time.monotonic() < deadline, server.control("(pg::autovacuum-status)")
            time.sleep(0.05)
        observed = server.control("(getf (getf (pg::autovacuum-status) :current) :phase)")
        server.process.send_signal(signal.SIGINT)
        assert server.process.wait(timeout=12) == 0, server.root / "server.log"
        assert phase in observed.splitlines(), (method, observed)
        server.stop()
        server.parameters = (("autovacuum", "off"),)
        server.start()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("VACUUM shutdown_index_wait_probe")
            assert connection.query("SELECT id FROM shutdown_index_wait_probe") == [["2"]]
    finally:
        server.stop()


def verify_scheduler_shutdown_with_closed_admission(fixture):
    server = fixture["OwnedLisp"](parameters=(("autovacuum", "off"),))
    try:
        server.start()
        server.control("""
          (sb-thread:make-thread
           (lambda ()
             (setf (symbol-value 'pg::*scheduler-closed-admission-result*)
                   (handler-case
                       (pg::call-with-live-operation-reload
                        (lambda ()
                          (let ((scheduler pg::*maintenance-scheduler*))
                            (assert (not (pg::live-operation-admitted-p nil)))
                            (sb-thread:signal-semaphore (pg::maintenance-scheduler-wake scheduler))
                            (sleep 1.1)
                            (pg::stop-maintenance-scheduler)
                            (if (sb-thread:thread-alive-p
                                 (pg::maintenance-scheduler-thread scheduler))
                                :still-running :stopped))))
                     (error (condition) (princ-to-string condition))))))
        """)
        deadline = time.monotonic() + 12
        probe = ("(when (boundp 'pg::*scheduler-closed-admission-result*) "
                 "(symbol-value 'pg::*scheduler-closed-admission-result*))")
        while "NIL" in (result := server.control(probe)).splitlines():
            assert time.monotonic() < deadline, result
            time.sleep(0.1)
        assert ":STOPPED" in result.splitlines(), result
    finally:
        server.stop()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    checks = parser.add_mutually_exclusive_group()
    checks.add_argument("--check-reloptions-with", type=Path, metavar="POSTGRES_BIN",
                        help="run paired relation options and reference reload checks with this C PostgreSQL bin directory")
    checks.add_argument("--check-spill-lz4-promotion", action="store_true",
                        help="check compressed-WAL standby replay, restart and promotion")
    args = parser.parse_args()
    fixture = runpy.run_path(str(Path(__file__).with_name("command-complete.py")))
    create_server = fixture["OwnedLisp"]
    roots = []

    def owned_server(*args, **kwargs):
        server = create_server(*args, **kwargs)
        roots.append(server.root)
        return server

    fixture["OwnedLisp"] = owned_server
    try:
        run_checks(fixture, args)
    except BaseException:
        for root in roots:
            if root.exists():
                print(f"autovacuum-freeze: retained artifacts={root}", file=sys.stderr)
        raise
    else:
        for root in roots:
            if root.exists():
                shutil.rmtree(root)


def run_checks(fixture, args):
    if args.check_spill_lz4_promotion:
        verify_spill_lz4_standby_promotion(fixture)
        print("autovacuum-freeze: spill LZ4 standby restart and promotion PASS")
        return
    if args.check_reloptions_with:
        verify_reloptions_on_servers(fixture, args.check_reloptions_with.resolve())
        print("autovacuum-freeze: paired relation options and threshold reload PASS")
        return
    verify_ordinary_vacuum(fixture)
    verify_autovacuum_visibility_replay(fixture, committed=False)
    verify_autovacuum_visibility_replay(fixture, committed=True)
    verify_autovacuum_visibility_retry(fixture)
    verify_server_vacuum_thresholds(fixture)
    verify_threshold_reload(fixture)
    verify_vacuum_relation_targets(fixture)
    verify_toast_freeze_deadline(fixture)
    verify_toast_freeze_deadline(fixture, hold_parent_index=False)
    verify_retained_dead_estimate(fixture)
    verify_frozen_insert_scale_after_restart(fixture)
    verify_truncate_estimates(fixture)
    verify_promotion_dispatch(fixture)
    verify_compact_vacuum_standby_promotion(fixture)
    if os.environ.get("PG_LISP_EXPERIMENTAL_WAL_LZ4") == "spill":
        verify_spill_lz4_standby_promotion(fixture)
    verify_startup_dead_tuple_survey(fixture)
    verify_startup_survey_of_disabled_table(fixture)
    verify_startup_toast_survey(fixture)
    verify_startup_counter_merge(fixture)
    verify_local_snapshot_vacuum(fixture)
    verify_unindexed_slot_reuse(fixture)
    verify_indexed_visibility_reap(fixture)
    verify_indexed_visibility_reap(fixture, compact=True)
    verify_indexed_visibility_reap(fixture, compact=True, before_terminal=True)
    verify_multi_batch_vacuum_recovery(fixture)
    if os.uname().sysname == "Linux":
        for point in ("after-vacuum-dead-tids", "after-vacuum-indexes-before-reuse"):
            for layout in ("empty-toast", "mixed-toast", "mixed-heap"):
                verify_deferred_vacuum_recovery(fixture, point, layout)
    verify_vacuum_pressure_publication(fixture)
    verify_vacuum_clean_page_retry(fixture)
    verify_network_index_vacuum_replay(fixture)
    verify_segmented_index_vacuum_replay(fixture)
    verify_aborted_insert_reap(fixture)
    verify_standby_feedback(fixture)
    verify_default_freeze_before_xid_stop(fixture)
    verify_live_xid_rollover(fixture)
    verify_scheduler_shutdown_with_closed_admission(fixture)
    verify_shutdown_during_index_vacuum(fixture)
    for method in ("btree", "gin", "brin"):
        verify_shutdown_while_index_vacuum_waits(fixture, method)
    server = fixture["OwnedLisp"](parameters=(
        ("max_worker_processes", "0"), ("autovacuum", "off"),
        ("autovacuum_freeze_max_age", "150000"),
    ))
    try:
        server.start()
        assert "T" in server.control(
            '(eq pg::*maintenance-scheduler* (pg::start-maintenance-scheduler))'
        ).splitlines()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            verify_reloptions(connection)
            connection.query(
                "CREATE TABLE scheduler_probe (id integer PRIMARY KEY) WITH "
                "(autovacuum_enabled = false, autovacuum_freeze_max_age = 120000)"
            )
            connection.query("INSERT INTO scheduler_probe VALUES (1), (2)")
            table = table_form("scheduler_probe")
            verify_transaction_counters(server, connection, table)
            verify_partial_statement_counters(server, connection)
            verify_partial_toast_statement_counters(server, connection)
            inject_scheduler_pass_error(server)
            verify_shared_scheduler(server, connection)
            verify_idle_maintenance_reader_cleanup(server, connection)
            verify_scheduler_relation_incarnation(server, connection)
            verify_scheduler_relation_incarnation(server, connection, truncate=True)
            for _ in range(26):
                connection.query("UPDATE scheduler_probe SET id = id")
            time.sleep(1.25)
            assert read_dead_counter(server, table) == 57
            original_horizon = next(
                int(line) for line in server.control(f'(pg::pg-class-relfrozenxid {table})').splitlines()
                if line.isdigit()
            )
            assert connection.query("SHOW autovacuum_freeze_max_age") == [["150000"]]
            deadline_form = "pg::*catalog-earliest-table-freeze-deadline*"
            original_deadline = str(original_horizon + 120000)
            assert original_deadline in server.control(deadline_form).splitlines()
            freeze_max_age = 100000
            alter_policy = f"ALTER TABLE scheduler_probe SET (autovacuum_freeze_max_age = {freeze_max_age})"
            connection.query("BEGIN")
            connection.query(alter_policy)
            assert original_deadline in server.control(deadline_form).splitlines()
            connection.query("ROLLBACK")
            assert original_deadline in server.control(deadline_form).splitlines()
            connection.query(alter_policy)
            freeze_deadline = original_horizon + freeze_max_age
            assert str(freeze_deadline) in server.control(deadline_form).splitlines()
            # Setup DDL consumes XIDs. Mandatory vacuum starts strictly past the table's deadline.
            original_xid = next(int(line) for line in server.control('(pg::next-full-xid)').splitlines()
                                if line.isdigit())
            synthetic_next_xid = freeze_deadline + 1
            expected_horizon = synthetic_next_xid - freeze_max_age // 2
            server.control(f"(sb-thread:with-mutex (pg::*xid-lock*) (setf pg::*next-xid* {synthetic_next_xid}))")
            deadline = time.monotonic() + 10
            form = f'(pg::with-write-lock (pg::pg-class-relfrozenxid {table}))'
            while True:
                result = server.control(form)
                if str(expected_horizon) in result.splitlines():
                    break
                assert time.monotonic() < deadline, (synthetic_next_xid, expected_horizon, result)
                time.sleep(0.25)
            assert connection.query("SELECT id FROM scheduler_probe ORDER BY id") == [["1"], ["2"]]
            # The synthetic age bypassed XID reservation. Restore it before checkpointing.
            server.control(f'(sb-thread:with-mutex (pg::*xid-lock*) (setf pg::*next-xid* {original_xid}))')
            server.control(f'(pg::with-write-catalog-locks '
                           f'(setf (pg::pg-class-relfrozenxid {table}) {original_horizon}) (pg::save-catalog))')
            assert str(freeze_deadline) in server.control(deadline_form).splitlines()
        server.stop(immediate=True)
        server.start()
        assert str(freeze_deadline) in server.control(deadline_form).splitlines()
        with contextlib.closing(fixture["Connection"](server.port)) as connection:
            connection.query("ALTER TABLE scheduler_probe RESET (autovacuum_freeze_max_age)")
            assert "NIL" in server.control(deadline_form).splitlines()
        process = server.process
        server.stop()
        assert process.returncode == 0, (server.root / "server.log").read_text()
    finally:
        # A failed control request can leave the synthetic XID installed. Never checkpoint it.
        server.stop(immediate=True)
    print("autovacuum-freeze: scheduler, restart, promotion and mandatory freeze PASS")


if __name__ == "__main__":
    main()
