"""Compare storage, routine, DDL and portal behavior against a disposable C server."""

import argparse
from contextlib import closing
import os
from pathlib import Path
import random
import struct

from bitmap import analyze, plans
from index_only import copy_checks, copy_frame_checks, index_description, index_only_node
from interop.binary_values import bind, cycle, frame, parse, verify_spilled_binary_fetch_runs
from partitioning import (Connection, ControlClient, Pair, c_server, copy_into, copy_out, owned_server,
                          verify_literal_bounds)


def copy_default_order(db):
    """Match CopyFromTextLikeOneRow and NextCopyFrom on a short or bad row."""
    db("CREATE SEQUENCE load_id")
    db("CREATE TABLE cseq(id bigint DEFAULT nextval('load_id'), k int, v text)")
    for payload, expected in ((b"bad\n", "22P02"), (b"42\n", "22P04"),
                              (b"bad\ta\tb\n", "22P04"), (b"bad\tx\n", "22P02"),
                              (b"42\tx\n", b"COPY 1\0")):
        for peer in (db.local, db.reference):
            result = copy_into(peer, "cseq(k,v)", payload)
            assert result == expected, (payload, result)
    # nextval is nontransactional. Only the valid row may advance it.
    assert db("SELECT id,k,v FROM cseq") == [["1", "42", "x"]]
    db("DROP TABLE cseq")
    db("DROP SEQUENCE load_id")


def heap_copy(db):
    """Flush by count and byte size. Abort after several batches have published."""
    db("CREATE TABLE load_rows (k int NOT NULL, v varchar(127))")
    fields = ("", "p" * 126, "q" * 127, "ó" * 63, "犬" * 43, "😃" * 127, r"\N", r"a\tb\\c")
    data = "".join(f"{i}\t{fields[i % len(fields)]}\n" for i in range(-600, 600)).encode()
    # Take the 512-row cutoff before a wide batch reaches the byte limit.
    data = b"".join(b"%d\t\n" % i for i in range(-1113, -600)) + data
    chunks = [data[i:i + 4093] for i in range(0, len(data), 4093)]
    for suffix, state in ((b"2147483648\tx\n", "22003"), (b"\\N\tx\n", "23502"),
                          (b"800\t" + b"x" * 128 + b"\n", "22001"),
                          (b"800\t\\xFF\n", "22021"), (b"bad\tx\ty\n", "22P04")):
        for peer in (db.local, db.reference):
            result = copy_into(peer, "load_rows", *chunks, suffix)
            assert result == state, (suffix, result)
        assert db("SELECT count(*) FROM load_rows") == [["0"]]
    for peer in (db.local, db.reference):
        assert copy_into(peer, "load_rows", *chunks) == b"COPY 1713\0"
        assert copy_into(peer, "load_rows(v,k)", b"last\t2000") == b"COPY 1\0"
    sql = "COPY (SELECT k,v FROM load_rows ORDER BY k) TO STDOUT"
    expected = copy_out(db.reference, sql)
    assert expected == copy_out(db.local, sql)
    assert expected[-2] == (b"C", b"COPY 1714\0")
    assert b"".join(body for kind, body in expected if kind == b"d") == data + b"2000\tlast\n"
    db("CREATE INDEX load_inc ON load_rows(k) INCLUDE (v)")
    db("VACUUM ANALYZE load_rows")
    db("SELECT k,v FROM load_rows WHERE k BETWEEN -11 AND 11 ORDER BY k")


def rewrite_rollback(db):
    """An aborted rewrite must restore both column metadata and the old index."""
    columns = ("SELECT attname,atttypid,atttypmod FROM pg_attribute "
               "WHERE attrelid='load_rows'::regclass AND attnum>0 AND NOT attisdropped ORDER BY attnum")
    keys = "SELECT k,v FROM load_rows WHERE k BETWEEN -3 AND 3 ORDER BY k"
    old_columns, old_rows = db(columns), db(keys)
    old_index = index_description(db, "load_inc")
    db("BEGIN")
    db("ALTER TABLE load_rows ADD COLUMN active boolean DEFAULT true")
    db("ALTER TABLE load_rows ALTER COLUMN k TYPE bigint")
    db("UPDATE load_rows SET active=false WHERE k<0")
    assert db(columns) != old_columns
    db("SELECT active,count(*) FROM load_rows GROUP BY active ORDER BY active")
    db("ROLLBACK")
    assert db(columns) == old_columns
    assert index_description(db, "load_inc") == old_index
    index_only_node(db.local, keys, "load_inc", zero=False)
    assert db(keys) == old_rows
    db("ALTER TABLE load_rows ALTER COLUMN k TYPE bigint")
    assert db(keys) == old_rows
    db("ALTER TABLE load_rows ADD COLUMN n text DEFAULT '7'")
    db("ALTER TABLE load_rows ALTER COLUMN n DROP DEFAULT")
    db("UPDATE load_rows SET n='oversized' WHERE k=0")
    db("BEGIN")
    db("ALTER TABLE load_rows ALTER COLUMN n TYPE int USING n::int", "22P02")
    db(keys, "25P02")
    db("ROLLBACK")
    assert db(keys) == old_rows
    db("UPDATE load_rows SET n=NULL WHERE k=0")
    db("ALTER TABLE load_rows ALTER COLUMN n TYPE int USING n::int")
    assert db("SELECT count(n),sum(n) FROM load_rows") == [["1713", "11991"]]
    db("DROP TABLE load_rows")


def staged_ddl(db):
    """Check dependency cleanup, relation reuse and both outcomes of transactional DDL."""
    objects = ("SELECT relname,relkind FROM pg_class WHERE relname IN "
               "('ddl_parent','ddl_child','ddl_key','ddl_v','ddl_copy') ORDER BY relname")
    db("BEGIN")
    db("CREATE TABLE ddl_parent(k int NOT NULL, v text)")
    db("CREATE UNIQUE INDEX ddl_key ON ddl_parent(k)")
    db("INSERT INTO ddl_parent VALUES (7,'seven'),(8,'eight')")
    db("CREATE VIEW ddl_v AS SELECT k,v FROM ddl_parent")
    db("SELECT * FROM ddl_v ORDER BY k")
    assert len(db(objects)) == 3
    db("ROLLBACK")
    assert db(objects) == []
    db("BEGIN")
    db("CREATE TABLE ddl_parent(k int NOT NULL, v text)")
    db("CREATE UNIQUE INDEX ddl_key ON ddl_parent(k)")
    db("CREATE TABLE ddl_child(id int, pid int REFERENCES ddl_parent(k))")
    db("INSERT INTO ddl_parent VALUES (7,'seven'),(8,'eight')")
    db("INSERT INTO ddl_child VALUES (26,7)")
    db("CREATE VIEW ddl_v AS SELECT k,v FROM ddl_parent")
    db("COMMIT")
    before = db(objects)
    assert len(before) == 4
    for sql in ("DROP INDEX ddl_key", "ALTER TABLE ddl_parent DROP COLUMN k",
                "DROP TABLE ddl_parent"):
        db("BEGIN")
        db(sql, "2BP01")
        db("ROLLBACK")
        assert db(objects) == before
    for sql in ("DROP INDEX ddl_key CASCADE", "ALTER TABLE ddl_parent DROP COLUMN k CASCADE",
                "DROP TABLE ddl_parent CASCADE"):
        db("BEGIN")
        db(sql)
        assert db(objects) != before
        db("INSERT INTO ddl_child VALUES (27,999)")
        db("ROLLBACK")
        assert db(objects) == before
        db("INSERT INTO ddl_child VALUES (27,999)", "23503")
        assert db("SELECT k,v FROM ddl_v ORDER BY k") == [["7", "seven"], ["8", "eight"]]
    db("BEGIN")
    db("DROP VIEW ddl_v")
    db("ALTER TABLE ddl_parent RENAME COLUMN v TO descr")
    db("ALTER TABLE ddl_parent ALTER COLUMN descr SET NOT NULL")
    db("ALTER TABLE ddl_parent ALTER COLUMN descr SET DEFAULT 'new'")
    db("ALTER TABLE ddl_parent DROP COLUMN IF EXISTS missing")
    db("CREATE INDEX ddl_copy ON ddl_parent(descr)")
    db("INSERT INTO ddl_parent(k) VALUES (9)")
    db("COMMIT")
    assert db("SELECT descr FROM ddl_parent WHERE k=9") == [["new"]]
    db("BEGIN")
    db("DROP TABLE ddl_parent CASCADE")
    db("DROP TABLE ddl_child")
    db("COMMIT")
    assert db(objects) == []


def cascade_references(db):
    """Keep independent and self-referencing keys intact on an index cascade."""
    db("CREATE TABLE fk_target(a int PRIMARY KEY,b int NOT NULL,c int)")
    db("CREATE UNIQUE INDEX fk_b ON fk_target(b)")
    db("ALTER TABLE fk_target ADD CONSTRAINT fk_self FOREIGN KEY (c) REFERENCES fk_target(b)")
    db("CREATE TABLE fk_ref (x int REFERENCES fk_target(b),y int REFERENCES fk_target(b),"
       "z int REFERENCES fk_target(a))")
    db("INSERT INTO fk_target VALUES (1,2,NULL)")
    db("INSERT INTO fk_ref VALUES (2,2,1)")
    catalog = ("SELECT conname FROM pg_constraint WHERE contype='f' "
               "AND conrelid IN ('fk_ref'::regclass,'fk_target'::regclass) ORDER BY conname")
    original = db(catalog)
    assert len(original) == 4
    db("DROP INDEX fk_b", "2BP01")
    db("DROP INDEX fk_target_pkey CASCADE", "2BP01")
    assert db(catalog) == original
    db("BEGIN")
    db("DROP INDEX fk_b CASCADE")
    assert len(db(catalog)) == 1
    db("INSERT INTO fk_ref VALUES (3,4,1)")
    db("UPDATE fk_target SET c=4")
    db("ROLLBACK")
    assert db(catalog) == original
    db("INSERT INTO fk_ref VALUES (2,4,1)", "23503")
    db("UPDATE fk_target SET c=4", "23503")
    db("DROP INDEX fk_b CASCADE")
    assert len(db(catalog)) == 1
    db("INSERT INTO fk_ref VALUES (3,4,1)")
    db("UPDATE fk_target SET c=4")
    db("INSERT INTO fk_ref VALUES (3,4,5)", "23503")
    db("DROP TABLE fk_target CASCADE")
    db("INSERT INTO fk_ref VALUES (3,4,5)")
    assert db("SELECT * FROM fk_ref ORDER BY z,x") == [["2", "2", "1"], ["3", "4", "1"], ["3", "4", "5"]]
    db("DROP TABLE fk_ref")


def cascade_pending_checks(db):
    """Only fire the deferred checks whose constraints survive the DDL."""
    db("CREATE TABLE fk_p (k int NOT NULL)")
    db("CREATE UNIQUE INDEX fk_p_key ON fk_p(k)")
    db("CREATE TABLE fk_q (k int PRIMARY KEY)")
    db("CREATE TABLE fk_c (p int CONSTRAINT fk_named REFERENCES fk_p(k) DEFERRABLE INITIALLY DEFERRED,"
       "q int REFERENCES fk_q(k) DEFERRABLE INITIALLY DEFERRED)")
    db("INSERT INTO fk_p VALUES (1)")
    db("INSERT INTO fk_c VALUES (1,NULL)")
    # RenameConstraint has its own path, separate from AlterTable.
    db("BEGIN")
    db("INSERT INTO fk_c VALUES (2,NULL)")
    db("ALTER TABLE fk_c RENAME CONSTRAINT fk_named TO fk_moved")
    db("SET CONSTRAINTS fk_moved IMMEDIATE", "23503")
    db("ROLLBACK")
    for command in ("DROP TABLE fk_c", "ALTER TABLE fk_c DROP COLUMN p",
                    "CREATE INDEX fk_pending ON fk_c(q)"):
        db("BEGIN")
        db("INSERT INTO fk_c VALUES (2,NULL)")
        db(command, "55006")
        db("ROLLBACK")
    db("BEGIN")
    db("DELETE FROM fk_p")
    db("DROP TABLE fk_p CASCADE", "55006")
    db("ROLLBACK")
    for command in ("DROP TABLE fk_p CASCADE", "ALTER TABLE fk_p DROP COLUMN k CASCADE",
                    "DROP INDEX fk_p_key CASCADE"):
        db("BEGIN")
        db("INSERT INTO fk_c VALUES (2,3)")
        db(command)
        db("SET CONSTRAINTS ALL IMMEDIATE", "23503")
        db("ROLLBACK")
        db("BEGIN")
        db("INSERT INTO fk_c VALUES (2,3)")
        db(command)
        db("INSERT INTO fk_q VALUES (3)")
        db("SET CONSTRAINTS ALL IMMEDIATE")
        db("ROLLBACK")
    db("BEGIN")
    db("DECLARE fk_read NO SCROLL CURSOR FOR SELECT p FROM fk_c")
    db("DROP TABLE fk_p CASCADE")
    assert db("FETCH ALL FROM fk_read") == [["1"]]
    db("ROLLBACK")
    db("BEGIN")
    db("DELETE FROM fk_p")
    db("DROP INDEX fk_p_key CASCADE")
    db("COMMIT")
    assert db("SELECT p FROM fk_c") == [["1"]]
    db("DROP TABLE fk_p,fk_c,fk_q")


def cascade_shared_descriptor(db):
    """A later action must see earlier edits to the same table descriptor."""
    db("CREATE TABLE fk_node (id int PRIMARY KEY, pid int REFERENCES fk_node, label text)")
    db("INSERT INTO fk_node VALUES (1,NULL,'a'),(2,1,'b')")
    db("ALTER TABLE fk_node DROP COLUMN id, DROP COLUMN pid", "2BP01")
    db("ALTER TABLE fk_node DROP COLUMN pid, DROP COLUMN id")
    assert db("SELECT * FROM fk_node ORDER BY label") == [["a"], ["b"]]
    db("DROP TABLE fk_node")
    db("CREATE TABLE fk_set (k int PRIMARY KEY)")
    db("CREATE TABLE fk_deps (k int REFERENCES fk_set, r oid DEFAULT 'fk_set'::regclass::oid)")
    db("DROP TABLE fk_set CASCADE")
    db("INSERT INTO fk_deps(k) VALUES (9)")
    assert db("SELECT k,r IS NULL FROM fk_deps") == [["9", "t"]]
    db("DROP TABLE fk_deps")


def cursor_frames(db):
    """Check suppressed rows, frame boundaries, NULLs and atomic errors in binary FETCH."""
    db("CREATE TABLE wire_v (id int PRIMARY KEY, keep int, v varchar(127))")
    fields = ("a", "é", "猫", "🙂", "")
    lines, expected = [], []
    for i in range(1500):
        keep = int(i % 7 != 3)
        v = (fields[i % len(fields)] * 123 + f"{i:04d}").encode() if i % 23 else None
        lines.append(b"%d\t%d\t%s\n" % (i, keep, v if v is not None else b"\\N"))
        if keep:
            field = struct.pack("!i", len(v)) + v if v is not None else struct.pack("!i", -1)
            expected.append((b"D", b"\0\1" + field))
    execute = frame(b"E", bytes(5))
    for peer in (db.local, db.reference):
        assert copy_into(peer, "wire_v", *lines) == b"COPY 1500\0"
    db("ANALYZE wire_v")
    sql = "SELECT v FROM wire_v WHERE id>=0 AND keep=1 ORDER BY id"
    scans = [n for n in plans(analyze(db.local, sql)) if n["Node Type"] == "Index Scan"]
    assert [n["Index Name"] for n in scans] == ["wire_v_pkey"], scans
    for memory, options in ((64, "NO SCROLL"), (192, "NO SCROLL"), (4096, "NO SCROLL"),
                            (64, "SCROLL")):
        db("BEGIN")
        db(f"SET LOCAL work_mem='{memory}kB'")
        db(f"DECLARE wire_batch {options} CURSOR FOR {sql}")
        offset = 0
        for size in (513, 512, 800, 1):
            part = expected[offset:offset + size]
            fetch = [parse(f"FETCH {size} FROM wire_batch"), bind(results=(1,)), execute]
            for peer in (db.local, db.reference):
                rows = cycle(peer, fetch, portal_control=True)
                assert rows == [*part, (b"C", b"FETCH %d\0" % len(part))], (memory, options, size)
            offset += len(part)
        assert offset == len(expected)
        if options == "SCROLL":
            db("FETCH BACKWARD 8 FROM wire_batch")
            db("FETCH RELATIVE 0 FROM wire_batch")
            db("FETCH ABSOLUTE -1 FROM wire_batch")
        db("COMMIT")
    # An error after several good rows must not expose any of those rows.
    db("BEGIN")
    db("DECLARE wire_fail NO SCROLL CURSOR FOR SELECT 1/(id-127) FROM wire_v ORDER BY id")
    for peer in (db.local, db.reference):
        frames = [parse("FETCH ALL FROM wire_fail"), bind(results=(1,)), execute]
        assert cycle(peer, frames, portal_control=True) == [(b"E", "22012")]
    db("ROLLBACK")
    db("DROP TABLE wire_v")


def delete_returning(db):
    """Compare scan order, copied values and scalar side effects over many pages."""
    db("CREATE TABLE ret(id int, k bigint, label varchar(127), b boolean) WITH (autovacuum_enabled=false)")
    data = "".join(f"{i}\t{i * 88888888}\t{('é' if i % 2 else 'b') * 60}\t"
                   + ("\\N" if i % 7 == 0 else str(i % 3 == 0)) + "\n" for i in range(1, 2022))
    for peer in (db.local, db.reference):
        assert copy_into(peer, "ret", data.encode()) == b"COPY 2021\0"
    db("SET work_mem = '64kB'")
    db("BEGIN")
    db("SAVEPOINT s")
    rows = db("DELETE FROM ret WHERE id%3=0 RETURNING b,label,id,k,id")
    assert len(rows) == 673 and rows[6][0] is None
    db("SELECT count(*),sum(id) FROM ret")
    db("ROLLBACK TO s")
    assert len(db("DELETE FROM ret RETURNING id")) == 2021
    db("ROLLBACK TO s")
    db("INSERT INTO ret VALUES (2022,1,'fresh',NULL)")
    db("DELETE FROM ret WHERE id>=2018 RETURNING id,b,k")
    db("ROLLBACK")
    db("RESET work_mem")
    db("CREATE UNIQUE INDEX ret_id ON ret(id)")
    db("DELETE FROM ret WHERE id=2021 RETURNING *")
    db("DELETE FROM ret WHERE id>2000 RETURNING id, old.label, new.label")
    db("CREATE SEQUENCE ret_seq")
    db("DELETE FROM ret WHERE id%17=0 RETURNING nextval('ret_seq'),id")
    assert db("SELECT currval('ret_seq')") == [["117"]]
    db("DELETE FROM ret WHERE id<=20 RETURNING 1/(id-11)", "22012")
    db("SELECT count(*),sum(id) FROM ret")
    db("DROP TABLE ret")
    db("DROP SEQUENCE ret_seq")


def returning_toast(db):
    """Mix inline, compressed and external rows on both sides of a spill."""
    db("CREATE TABLE ret_toast(id int, s text) WITH (autovacuum_enabled=false)")
    rng = random.Random(173)
    large = "".join(rng.choices("abcdefghiJKLMNO0123456789", k=80000))
    values = ["one", "é" * 8000, "three", large, "five", large[::-1], "last"]
    data = "".join(f"{i}\t{s}\n" for i, s in enumerate(values, 1)).encode()
    for peer in (db.local, db.reference):
        assert copy_into(peer, "ret_toast", data) == b"COPY 7\0"
    db("SET work_mem = '64kB'")
    db("BEGIN")
    rows = db("DELETE FROM ret_toast RETURNING s,id,s")
    assert rows == [[s, str(i), s] for i, s in enumerate(values, 1)]
    db("ROLLBACK")
    db("DELETE FROM ret_toast WHERE id <= 4 RETURNING id")
    db("DELETE FROM ret_toast RETURNING id,s")
    db("RESET work_mem")
    db("DROP TABLE ret_toast")


def merge_from_partitions(db):
    """Retry a MERGE after rolling back attachment of a reordered source."""
    db("CREATE TABLE moves(k bigint PRIMARY KEY, label text, n int CHECK(n>=0)) PARTITION BY RANGE(k)")
    db("CREATE TABLE minus PARTITION OF moves FOR VALUES FROM (MINVALUE) TO (0)")
    db("CREATE TABLE plus(n int, label text, k bigint PRIMARY KEY)")
    db("INSERT INTO moves VALUES(-3,'gone',2),(-2,'hold',3),(-1,'left',1)")
    db("INSERT INTO plus VALUES(0,'wrong',-4),(2,'right',2)")
    db("ALTER TABLE plus ADD CONSTRAINT moves_n_check CHECK(n>=0)")
    attach = "ALTER TABLE moves ATTACH PARTITION plus FOR VALUES FROM (0) TO (10)"
    db(attach, "23514")
    db("DELETE FROM plus WHERE k=-4")
    db("CREATE INDEX moves_by_n ON moves(n) INCLUDE(k,label)")
    db("CREATE INDEX existing ON plus(n) INCLUDE(k,label)")
    links = ("SELECT inhparent::regclass FROM pg_inherits "
             "WHERE inhrelid='existing'::regclass")
    rows = "SELECT k,label,n FROM merge_copy ORDER BY k"
    db("CREATE TABLE merge_copy(k bigint PRIMARY KEY,label text,n int CHECK(n>=0))")
    db("INSERT INTO merge_copy SELECT * FROM moves")
    db("INSERT INTO merge_copy VALUES(8,'prior',8)")
    db("BEGIN")
    db("SAVEPOINT before_attach")
    db(attach)
    assert db(links) == [["moves_by_n"]]
    db("SELECT k,label,n,tableoid::regclass FROM moves ORDER BY k")
    db("UPDATE moves SET k=3 WHERE k=-2 RETURNING old.k,new.k,old.tableoid::regclass,new.tableoid::regclass")
    db("ROLLBACK TO before_attach")
    assert db(links) == []
    db("SELECT k,label,n,tableoid::regclass FROM moves ORDER BY k")
    db("SELECT * FROM plus ORDER BY k")
    db(attach)
    db("SAVEPOINT batch")
    before = db(rows)
    template = ("MERGE INTO merge_copy t USING {source} ON t.k=s.k "
                "WHEN MATCHED AND s.n=2 THEN DELETE "
                "WHEN MATCHED AND s.n>2 THEN DO NOTHING "
                "WHEN MATCHED THEN UPDATE SET n=t.n+s.n "
                "WHEN NOT MATCHED BY TARGET THEN INSERT VALUES(s.k,s.label,s.n) "
                "WHEN NOT MATCHED BY SOURCE THEN UPDATE SET label='old'")
    for source, code in (("(VALUES(-3,'gone',2),(2,'bad',-1)) s(k,label,n)", "23514"),
                         ("(VALUES(-3,'gone',2),(-3,'gone',1)) s(k,label,n)", "21000")):
        db(template.format(source=source), code)
        db("ROLLBACK TO batch")
        assert db(rows) == before
    publish = template.format(source="moves s")
    db(publish)
    result = db(rows)
    assert result == [["-2", "hold", "3"], ["-1", "left", "2"], ["2", "right", "2"], ["8", "old", "8"]]
    db("ROLLBACK TO batch")
    assert db(rows) == before
    db(publish)
    db("COMMIT")
    assert db(rows) == result
    check_moved_view(db)
    db("MERGE INTO merge_copy t USING (VALUES(6,'fresh',8)) s(k,label,n) ON t.k=s.k "
       "WHEN MATCHED THEN DO NOTHING WHEN NOT MATCHED THEN INSERT VALUES(s.k,s.label,s.n) "
       "RETURNING merge_action(),old.k,new.k,s.label")
    db("MERGE INTO merge_copy t USING (VALUES(6,'next',8)) s(k,label,n) ON t.k=s.k "
       "WHEN MATCHED THEN UPDATE SET label=s.label "
       "RETURNING merge_action(),old.label,new.label,s.k")
    db("MERGE INTO merge_copy t USING (VALUES(6)) s(k) ON t.k=s.k "
       "WHEN MATCHED THEN DELETE RETURNING merge_action(),old.k,new.k,s.k")
    db("DROP TABLE merge_copy")
    db("DROP TABLE moves")


def check_moved_view(db):
    """The stored routine must follow the renamed parent and the current set of leaves."""
    db("CREATE VIEW moved AS SELECT k,label,n FROM moves WHERE n > 0")
    db("CREATE FUNCTION moved_rows() RETURNS SETOF bigint LANGUAGE SQL STABLE "
       "BEGIN ATOMIC SELECT k FROM moved ORDER BY k; END")
    db("SELECT * FROM moved_rows()")
    db("BEGIN")
    db("ALTER TABLE moves RENAME TO new_moves")
    db("SELECT * FROM moved ORDER BY k")
    db("SELECT * FROM moved_rows()")
    db("SELECT pg_get_viewdef('moved'::regclass, true)")
    db("ALTER TABLE new_moves DETACH PARTITION plus")
    db("SELECT * FROM moved_rows()")
    db("ROLLBACK")
    db("DROP VIEW moved", "2BP01")
    db("DROP VIEW moved CASCADE")
    db("SELECT * FROM moved_rows()", "42883")


def routine_writes(db):
    """Check that limiting a DML function consumes its effects and survives savepoints."""
    db("CREATE TABLE workq(k int PRIMARY KEY, label text)")
    db("INSERT INTO workq SELECT i,'row' FROM generate_series(1,4099) i")
    db("""CREATE FUNCTION take_rows(n int) RETURNS SETOF int LANGUAGE SQL AS $$
          DELETE FROM workq WHERE k <= n RETURNING k
          $$""")
    db("BEGIN")
    db("SAVEPOINT call")
    db("SELECT count(*) FROM (SELECT * FROM take_rows(10) LIMIT 1) limited")
    assert db("SELECT min(k),count(*) FROM workq") == [["11", "4089"]]
    db("ROLLBACK TO call")
    db("SELECT * FROM take_rows(4) ORDER BY 1")
    db("SELECT min(k),count(*) FROM workq")
    db("ROLLBACK")
    db("""CREATE FUNCTION remaining(lo int) RETURNS SETOF int LANGUAGE plpgsql AS $$
          BEGIN
            RETURN QUERY SELECT k FROM workq WHERE k < lo ORDER BY k;
            RETURN QUERY EXECUTE 'SELECT k FROM workq WHERE k >= $1 ORDER BY k DESC' USING lo;
          END $$""")
    db("SELECT * FROM remaining(20)")
    db("""CREATE PROCEDURE retag(lo int) LANGUAGE plpgsql AS $$
          BEGIN
            EXECUTE 'UPDATE workq SET label=$1 WHERE k >= $2' USING 'updated',lo;
          END $$""")
    db("SET work_mem = '64kB'")
    db("BEGIN")
    db("DECLARE retained SCROLL CURSOR WITH HOLD FOR SELECT * FROM remaining(20)")
    db("FETCH FORWARD 3 FROM retained")
    db("MOVE RELATIVE 5 FROM retained")
    db("SAVEPOINT s")
    db("FETCH BACKWARD 4 FROM retained")
    db("ROLLBACK TO s")
    db("COMMIT")
    db("SELECT count(*) FROM take_rows(10)")
    assert db("FETCH ABSOLUTE 7 FROM retained") == [["7"]]
    db("FETCH RELATIVE -2 FROM retained")
    db("MOVE ALL FROM retained")
    db("FETCH BACKWARD 4 FROM retained")
    db("CLOSE retained")
    db("RESET work_mem")
    db("CALL retag(20)")
    db("SELECT label,count(*) FROM workq GROUP BY label ORDER BY label")
    db("DO $$ BEGIN CALL retag(12); END $$")
    db("SELECT label,count(*) FROM workq GROUP BY label ORDER BY label")
    db("""CREATE FUNCTION careful(i int) RETURNS int LANGUAGE plpgsql AS $$
          DECLARE touched int;
          BEGIN
            UPDATE workq SET label = 'dirty' WHERE k = i;
            GET DIAGNOSTICS touched = ROW_COUNT;
            INSERT INTO workq VALUES(i,'new');
            RETURN touched;
          EXCEPTION WHEN unique_violation THEN
            RETURN -touched;
          END $$""")
    assert db("SELECT careful(20)") == [["-1"]]
    assert db("SELECT label FROM workq WHERE k=20") == [["updated"]]
    assert db("SELECT careful(1)") == [["0"]]
    assert db("SELECT label FROM workq WHERE k=1") == [["new"]]
    db("DROP FUNCTION careful(int)")
    db("DROP PROCEDURE retag(int)")
    db("DROP FUNCTION take_rows(int),remaining(int)")
    db("DROP TABLE workq")


def run(db):
    copy_frame_checks(db)
    copy_checks(db)
    copy_default_order(db)
    heap_copy(db)
    delete_returning(db)
    returning_toast(db)
    rewrite_rollback(db)
    staged_ddl(db)
    cascade_references(db)
    cascade_pending_checks(db)
    cascade_shared_descriptor(db)
    verify_literal_bounds(db)
    merge_from_partitions(db)
    routine_writes(db)
    verify_spilled_binary_fetch_runs((db.reference, db.local))
    cursor_frames(db)


def save_coverage(server, name):
    """Snapshot the counters before a crash cut loses this process."""
    control = ControlClient(server.control_socket, timeout=120).control
    control("(require :sb-cover)")
    control(f'(progn (sb-cover:save-coverage-in-file (merge-pathnames "{name}.cover" '
            '(sb-ext:posix-getenv "PG_LISP_CLIENT_COUNTERS"))) (values))')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--save-coverage", type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    if args.save_coverage:
        args.save_coverage.mkdir(mode=0o700)
        os.environ["PG_LISP_CLIENT_COUNTERS"] = str(args.save_coverage.resolve()) + os.sep
    with c_server(args.postgres_bin.resolve()) as port, closing(Connection(port)) as reference:
        with owned_server() as server, closing(Pair(server, reference)) as db:
            run(db)
            if args.save_coverage:
                save_coverage(server, "sql")
            print(f"PASS {db.count} paired SQL statements and COPY frame checks", flush=True)
    if args.save_coverage:
        from index_only_recovery import claim_follow
        claim_follow(collect=save_coverage)


if __name__ == "__main__":
    main()
