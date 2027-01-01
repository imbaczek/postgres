"""DML result metadata, statement snapshots, coercions and conflict semantics."""
import sys
from pathlib import Path
from subqueries import QueryConnection
import database_ddl
import dml_arbiters
import driver_metadata
import dml_copy
import dml_foreign_keys
import information_schema
import publication_filters
from dml_resources import check as check_resources
from dml_concurrency import check as check_concurrency
from subqueries_concurrency import control

# One-digit IDs keep the tuple inline. Longer IDs cross the TOAST target.
TOAST_BOUNDARY_PAYLOAD = "a" * 2002

SETUP = (
    "CREATE SEQUENCE dml_seq",
    "CREATE TABLE dml_source(id int,label varchar(5),v int)",
    "INSERT INTO dml_source VALUES(1,'one',10),(2,'two',20),(3,NULL,30)",
    "CREATE INDEX dml_source_id ON dml_source(id)",
    "CREATE TABLE dml_target(id int PRIMARY KEY,label varchar(5) UNIQUE,v int DEFAULT nextval('dml_seq'))",
    "CREATE TABLE dml_nullable(id int UNIQUE NULLS NOT DISTINCT,v int)",
    "CREATE TABLE dml_varchar(v varchar(2))",
    "CREATE TABLE dml_self(id int PRIMARY KEY,v int)",
    "INSERT INTO dml_self VALUES(1,10),(2,20)",
    "CREATE TABLE dml_successor(id int PRIMARY KEY,v int)",
    "INSERT INTO dml_successor VALUES(1,10)",
    "CREATE TABLE dml_generated(id smallint)",
    "CREATE TABLE dml_projected(k bigint NOT NULL, v double precision)",
    "CREATE TABLE dml_generated_toast(payload text,id text)",
)

CASES = [
    # Alternate between leaves of two unique indexes, then revisit the first
    # key after several splits. A late conflict must undo the entire statement.
    "CREATE TABLE dml_probe(id int PRIMARY KEY, label text UNIQUE)",
    "INSERT INTO dml_probe VALUES " + ",".join(
        f"({i * 193 % 512},'{i * 317 % 512:0127d}')" for i in range(512)
    ),
    f"INSERT INTO dml_probe VALUES (513,'new'),(514,'{0:0127d}')",
    "SELECT count(*),sum(id) FROM dml_probe",
    f"INSERT INTO dml_probe VALUES (513,'new'),(514,'{317:0127d}'),(515,'last') "
    "ON CONFLICT DO NOTHING RETURNING id",
    "SELECT id FROM dml_probe WHERE label IN ('new','last') ORDER BY id",
    "CREATE TABLE dml_adopted_index(id int)",
    "INSERT INTO dml_adopted_index VALUES(1),(2)",
    "CREATE UNIQUE INDEX dml_adopted_key ON dml_adopted_index(id)",
    "ALTER TABLE dml_adopted_index ADD PRIMARY KEY USING INDEX dml_adopted_key",
    "DROP INDEX dml_adopted_key",
    "INSERT INTO dml_adopted_index VALUES(1)",
    "INSERT INTO dml_adopted_index VALUES(NULL)",
    "CREATE TABLE dml_adoption_collision(id int)",
    "CREATE UNIQUE INDEX dml_adoption_collision_id_not_null ON dml_adoption_collision(id)",
    "ALTER TABLE dml_adoption_collision ADD PRIMARY KEY USING INDEX dml_adoption_collision_id_not_null",
    "INSERT INTO dml_adoption_collision VALUES(NULL)",
    "ALTER TABLE dml_adoption_collision ADD PRIMARY KEY USING INDEX dml_adoption_collision_id_not_null",
    "CREATE TABLE dml_adoption_name_taken(i int)",
    "ALTER TABLE dml_adoption_collision ADD CONSTRAINT dml_adoption_name_taken "
    "PRIMARY KEY USING INDEX dml_adoption_collision_id_not_null",
    "ALTER TABLE dml_adoption_collision ADD CONSTRAINT dml_adoption_unused_name "
    "PRIMARY KEY USING INDEX dml_adoption_collision_id_not_null",
    "SELECT to_regclass('dml_adoption_unused_name')",
    "INSERT INTO dml_adoption_collision VALUES(NULL)",
    "DROP INDEX dml_adoption_collision_id_not_null",
    "CREATE TABLE dml_duplicate_implicit(a int,b int, CONSTRAINT dml_dup UNIQUE(a), CONSTRAINT dml_dup UNIQUE(b))",
    "BEGIN",
    "CREATE TABLE dml_duplicate_staged(a int,b int, CONSTRAINT dml_dup UNIQUE(a), CONSTRAINT dml_dup UNIQUE(b))",
    "ROLLBACK",
    "SELECT to_regclass('dml_duplicate_implicit'), to_regclass('dml_duplicate_staged')",
    "CREATE TABLE dml_constraint_collision(i int, CONSTRAINT dml_check_key CHECK (i>0), "
    "CONSTRAINT dml_check_key UNIQUE(i))",
    "UPDATE dml_successor SET v=20 WHERE id=1 RETURNING old.v,new.v",
    "INSERT INTO dml_successor VALUES(1,30) ON CONFLICT(id) DO UPDATE SET v=excluded.v RETURNING old.v,new.v",
    "INSERT INTO dml_varchar VALUES ('éλ  ') RETURNING v",
    "UPDATE dml_varchar SET v = 'λé  ' RETURNING v",
    "UPDATE dml_varchar SET v = 'éλx' RETURNING v",
    "INSERT INTO dml_varchar VALUES ('éλx'::varchar(2)) RETURNING v",
    "INSERT INTO dml_target SELECT * FROM dml_source ORDER BY id RETURNING *",
    "INSERT INTO dml_target SELECT 9,'nine',90 WHERE false RETURNING id,label",
    "INSERT INTO dml_target(id) SELECT 4 RETURNING id,label,v",
    "INSERT INTO dml_target SELECT 5 RETURNING id,label,v",
    "INSERT INTO dml_target(id,label,v) SELECT '6','six','60' RETURNING id,v",
    "INSERT INTO dml_target(id,label) WITH q AS(SELECT 7 AS id,'seven' AS label) SELECT * FROM q RETURNING *",
    "INSERT INTO dml_target AS d(id,label) VALUES(8,'eight') RETURNING d.*,old.id,new.id,id+1 AS next_id",
    "INSERT INTO dml_target(id) VALUES(9) RETURNING WITH(OLD AS o,NEW AS n) o.id,n.id",
    "INSERT INTO dml_target(id) SELECT 10 RETURNING id,(SELECT count(*) FROM dml_target) AS before_count",
    "INSERT INTO dml_target(id) VALUES(11),(12) RETURNING id,(SELECT count(*) FROM dml_target) AS before_count",
    "INSERT INTO dml_target(id) VALUES(13) RETURNING (SELECT dml_target.id+1)",
    "INSERT INTO dml_target(id) SELECT 14 RETURNING missing",
    "SELECT id FROM dml_target WHERE id=14",
    "INSERT INTO dml_target(id,label) SELECT 14,'too long' RETURNING *",
    "SELECT id FROM dml_target WHERE id=14",
    "INSERT INTO dml_target(id,label) SELECT 14,'four   ' RETURNING label",
    "INSERT INTO dml_target(id,label) SELECT 15,'fifth'::varchar RETURNING id,label",
    "INSERT INTO dml_target(id,label) SELECT 16,'bad'::text RETURNING count(*)",
    "INSERT INTO dml_target(id,label) SELECT 16,'bad'::text RETURNING row_number() OVER()",
    "INSERT INTO dml_target(id,label) SELECT 16,'bad'::text RETURNING pg_get_publication_tables('x')",
    "INSERT INTO dml_target(id) SELECT 16,17",
    "INSERT INTO dml_target(id,label) SELECT 16",
    "INSERT INTO dml_target(id,id) SELECT 16,17",
    "INSERT INTO dml_target(id) SELECT 'bad'",
    "INSERT INTO dml_target(id) SELECT '17'::text",
    "INSERT INTO dml_target(id) SELECT 2147483648::bigint",
    "INSERT INTO dml_self SELECT id+10,v FROM dml_self ORDER BY id RETURNING *",
    "SELECT id,v FROM dml_self ORDER BY id",
    "INSERT INTO dml_generated SELECT id FROM generate_series(1,150) AS input(id)",
    "SELECT count(*),sum(id) FROM dml_generated",
    "INSERT INTO dml_projected SELECT id::bigint + 4000000000, id::float8 / 2 FROM dml_generated",
    "INSERT INTO dml_projected SELECT id, 100 / (id - 130) FROM dml_generated",
    "SELECT k,v FROM dml_projected ORDER BY k",
    "BEGIN",
    "INSERT INTO dml_projected SELECT id, id::float8 FROM dml_generated",
    "SELECT count(*),count(v) FROM dml_projected",
    "ROLLBACK",
    "BEGIN",
    "SAVEPOINT generated_batch",
    "INSERT INTO dml_generated SELECT generate_series(151,350)::smallint",
    "SELECT count(*),sum(id) FROM dml_generated",
    "ROLLBACK TO SAVEPOINT generated_batch",
    "INSERT INTO dml_generated SELECT generate_series(32700,32800)::smallint",
    "ROLLBACK TO SAVEPOINT generated_batch",
    "COMMIT",
    "SELECT count(*),sum(id) FROM dml_generated",
    f"INSERT INTO dml_generated_toast SELECT '{TOAST_BOUNDARY_PAYLOAD}'::text, generate_series(1,100)",
    f"SELECT id,payload = '{TOAST_BOUNDARY_PAYLOAD}' FROM dml_generated_toast ORDER BY id::integer",
    "INSERT INTO dml_target(id) VALUES(20),(21) RETURNING 1/(21-id)",
    "SELECT id FROM dml_target WHERE id>=20 ORDER BY id",
    "UPDATE dml_target AS d SET v=v+1 WHERE id=1 RETURNING d.*,old.v,new.v",
    "UPDATE dml_target SET v=0 WHERE false RETURNING *",
    "DELETE FROM dml_target AS d WHERE id=2 RETURNING d.*,old.id,new.id",
    "DELETE FROM dml_target WHERE false RETURNING id,label",
    "DELETE FROM dml_target WHERE id=3 RETURNING WITH(OLD AS o,NEW AS n) o.*,n.id",
    "DELETE FROM dml_target WHERE id=4 RETURNING (SELECT dml_target.id),id,(SELECT count(*) FROM dml_target)",
    "DELETE FROM dml_target WHERE id=5 RETURNING 1/0",
    "SELECT id FROM dml_target WHERE id=5",
    "INSERT INTO dml_target(id,label,v) VALUES(1,'other',99) ON CONFLICT DO NOTHING RETURNING *",
    "INSERT INTO dml_target(id,label,v) VALUES(30,'other',99) ON CONFLICT DO NOTHING RETURNING *",
    "INSERT INTO dml_target(id,label,v) VALUES(1,'changed',99) ON CONFLICT(id) DO NOTHING RETURNING *",
    "INSERT INTO dml_target(id,label,v) VALUES(1,'other',99) ON CONFLICT(id) DO UPDATE SET v=excluded.v RETURNING id,v,old.v,new.v",
    "INSERT INTO dml_target AS d(id,label,v) SELECT 1,'x',100 ON CONFLICT(id) DO UPDATE SET v=d.v+excluded.v WHERE excluded.v>0 RETURNING d.*,old.v,new.v",
    "INSERT INTO dml_target(id,v) VALUES(1,0) ON CONFLICT(id) DO UPDATE SET v=excluded.v WHERE false RETURNING id,v",
    "INSERT INTO dml_target(id,v) VALUES(1,101) ON CONFLICT ON CONSTRAINT dml_target_pkey DO UPDATE SET v=excluded.v RETURNING id,v",
    "INSERT INTO dml_target(id,v) VALUES(1,102) ON CONFLICT(label) DO NOTHING RETURNING id",
    "INSERT INTO dml_target(id,v) VALUES(1,102) ON CONFLICT(v) DO NOTHING RETURNING id",
    "INSERT INTO dml_target(id,v) VALUES(1,102) ON CONFLICT DO UPDATE SET v=excluded.v",
    "INSERT INTO dml_target(id,v) VALUES(40,1),(40,2) ON CONFLICT(id) DO NOTHING RETURNING id,v",
    "INSERT INTO dml_target(id,v) VALUES(41,1),(41,2) ON CONFLICT(id) DO UPDATE SET v=excluded.v RETURNING id,v",
    "SELECT id,v FROM dml_target WHERE id=41",
    "INSERT INTO dml_target(id,v) VALUES(1,1),(1,2) ON CONFLICT(id) DO UPDATE SET v=excluded.v RETURNING id,v",
    "SELECT id,v FROM dml_target WHERE id=1",
    "INSERT INTO dml_target(id,v) VALUES(1,0),(1,200) ON CONFLICT(id) DO UPDATE SET v=excluded.v WHERE excluded.v>0 RETURNING id,v",
    "INSERT INTO dml_target(id,v) VALUES(1,201) ON CONFLICT(id) DO UPDATE SET v=(SELECT excluded.v+1) RETURNING id,v",
    "INSERT INTO dml_target(id,v) VALUES(1,202) ON CONFLICT(id) DO UPDATE SET v=excluded.v RETURNING excluded.v",
    "INSERT INTO dml_nullable VALUES(NULL,1) ON CONFLICT(id) DO UPDATE SET v=excluded.v RETURNING *",
    "INSERT INTO dml_nullable VALUES(NULL,2) ON CONFLICT(id) DO UPDATE SET v=excluded.v RETURNING old.v,new.v",
    "INSERT INTO dml_target(id,v) SELECT id,1000 FROM dml_source WHERE true ON CONFLICT(id) DO UPDATE SET v=excluded.v RETURNING id,v",
    "SELECT id,v FROM dml_target ORDER BY id",
    "BEGIN",
    "INSERT INTO dml_target(id) VALUES(50),(51)",
    "UPDATE dml_target SET v=9 WHERE id=50 RETURNING id,(SELECT count(*) FROM dml_target)",
    "DELETE FROM dml_target WHERE id=51 RETURNING id,(SELECT count(*) FROM dml_target)",
    "SELECT id FROM dml_target WHERE id>=50 ORDER BY id",
    "ROLLBACK",
    "WITH q AS(SELECT 55 AS id) INSERT INTO dml_target(id) SELECT id FROM q RETURNING id,(SELECT id FROM q)",
    "WITH q AS(SELECT 55 AS id) UPDATE dml_target SET v=99 WHERE id=(SELECT id FROM q) RETURNING id,v",
    "WITH q AS(SELECT 55 AS id) DELETE FROM dml_target WHERE id=(SELECT id FROM q) RETURNING id",
    "INSERT INTO dml_target(id) VALUES(56) ON CONFLICT(id) DO UPDATE SET v=v+1",
    "UPDATE dml_target SET v=1,v=2 RETURNING id",
    "CREATE TABLE dml_defaults(a int,b int)",
    "INSERT INTO dml_defaults VALUES(1)",
    "SELECT * FROM dml_defaults",
    "BEGIN",
    "INSERT INTO dml_target(id,v) VALUES(70,1),(71,2)",
    "UPDATE dml_target SET v=123 WHERE id=70 RETURNING id,old.v,new.v,(SELECT count(*) FROM dml_target)",
    "DELETE FROM dml_target WHERE id=71 RETURNING id,(SELECT count(*) FROM dml_target)",
    "COMMIT",
    "SELECT id,v FROM dml_target WHERE id>=70 ORDER BY id",
    "SELECT setval('dml_seq',1,false)",
    "WITH q AS MATERIALIZED(SELECT nextval('dml_seq') AS n) INSERT INTO dml_target(id) SELECT n+100 FROM q RETURNING id,(SELECT n FROM q)",
    "SELECT currval('dml_seq')",
    "WITH q AS(SELECT 1/0) INSERT INTO dml_target(id) VALUES(102) RETURNING id",
    "WITH RECURSIVE q(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM q WHERE n<3) INSERT INTO dml_target(id) SELECT n+110 FROM q RETURNING id",
    "CREATE TABLE dml_order(a int DEFAULT nextval('dml_seq'),b int)",
    "SELECT setval('dml_seq',1,false)",
    "INSERT INTO dml_order(b,a) VALUES(nextval('dml_seq'),nextval('dml_seq')) RETURNING *",
    "SELECT setval('dml_seq',1,false)",
    "INSERT INTO dml_order(b) VALUES(nextval('dml_seq')) RETURNING *",
    "SELECT setval('dml_seq',1,false)",
    "UPDATE dml_order SET b=nextval('dml_seq'),a=nextval('dml_seq') RETURNING *",
    "SELECT setval('dml_seq',1,false)",
    "INSERT INTO dml_order(b,a) VALUES(nextval('dml_seq'),nextval('dml_seq')),(nextval('dml_seq'),nextval('dml_seq')) RETURNING *",
    "SELECT setval('dml_seq',1,false)",
    "INSERT INTO dml_order(b) VALUES(nextval('dml_seq')),(nextval('dml_seq')) RETURNING *",
    "SELECT setval('dml_seq',1,false)",
    "INSERT INTO dml_order(b,a) SELECT nextval('dml_seq'),nextval('dml_seq') RETURNING *",
    "SELECT setval('dml_seq',1,false)",
    "INSERT INTO dml_order(b) SELECT nextval('dml_seq') RETURNING *",
    "SELECT setval('dml_seq',1,false)",
    "INSERT INTO dml_order(b,a) VALUES(nextval('dml_seq'),DEFAULT),(nextval('dml_seq'),DEFAULT) RETURNING *",
]


def check_successor_chain(base, socket):
    # Read heap line pointers directly so a successful index lookup cannot
    # mask a missing link to the replacement tuple.
    expression = """
    (let* ((table (gethash "dml_successor" (database-tables (get-database "postgres"))))
           (rel (pg-class-relfilenode table))
           (columns (pg-class-columns table))
           (versions nil))
      (dotimes (block (smgr-nblocks rel))
        (do-live-page-items ((buf-read rel block) offnum offset length)
          (push (heapam-get-tuple rel block offnum columns) versions)))
      (destructuring-bind (original updated upserted)
          (sort versions #'< :key (lambda (tuple) (aref (htup-values tuple) 1)))
        (assert (equal '(10 20 30)
                       (mapcar (lambda (tuple) (aref (htup-values tuple) 1))
                               (list original updated upserted))))
        (flet ((points-to-p (from to)
                 (and (= (htup-ctid-block from) (htup-block to))
                      (= (htup-ctid-offnum from) (htup-offnum to)))))
          (assert (points-to-p original updated))
          (assert (= (htup-xmax original) (htup-xmin updated)))
          (assert (points-to-p updated upserted))
          (assert (= (htup-xmax updated) (htup-xmin upserted)))
          (assert (points-to-p upserted upserted)))))
    """
    control(base, socket, " ".join(expression.splitlines()))


def check(reference, native, base, socket):
    peers = [QueryConnection(port, "dml") for port in (reference, native)]
    try:
        for sql in SETUP:
            outcomes = [peer.observe(sql) for peer in peers]
            assert outcomes[0] == outcomes[1], (sql, outcomes)
        failures = []
        for index, sql in enumerate(CASES, 1):
            outcomes = [peer.observe(sql) for peer in peers]
            if outcomes[0] != outcomes[1]:
                failures.append((index, sql, outcomes))
                print(f"dml: FAIL {failures[-1]!r}", flush=True)
            else:
                print(f"dml: {index}: PASS", flush=True)
        assert not failures, failures
        dml_arbiters.check(peers)
        driver_metadata.check(peers)
        # FOR ALL TABLES requires ordinary tables. COPY adds a partition tree.
        publication_filters.check(peers)
        dml_copy.check(peers)
        dml_foreign_keys.check(peers)
        information_schema.check(peers)
        database_ddl.check(peers, (reference, native))
        print(f"dml: {len(CASES)} C differential cases PASS", flush=True)
    finally:
        for peer in peers:
            peer.close()
    check_successor_chain(base, socket)
    check_concurrency(reference, native, base, socket)
    check_resources(reference, native, base, socket)


def check_restart(reference, native, base, socket):
    check_successor_chain(base, socket)
    print("dml: UPDATE and ON CONFLICT heap successor links survive restart PASS", flush=True)
    peers = [QueryConnection(port, "dml-restart") for port in (reference, native)]
    try:
        dml_arbiters.check_restart(peers)
        driver_metadata.check_saved(peers)
        dml_copy.check_restart(peers)
        dml_foreign_keys.check_restart(peers)
        information_schema.check_restart(peers)
        database_ddl.check_restart(peers, (reference, native))
        publication_filters.check_restart(peers)
        for sql in ("SELECT id,label,v FROM dml_target ORDER BY id",
                    "SELECT * FROM dml_nullable", "SELECT * FROM dml_self ORDER BY id",
                    "SELECT count(*),sum(id) FROM dml_generated",
                    "SELECT k,v FROM dml_projected ORDER BY k",
                    "SELECT count(*) FROM dml_sink", "SELECT count(*) FROM dml_cancel",
                    "SELECT id FROM dml_adopted_index ORDER BY id",
                    f"SELECT id FROM dml_probe WHERE label='{317:0127d}'",
                    "SELECT id FROM dml_probe WHERE id>=513 ORDER BY id",
                    "INSERT INTO dml_adopted_index VALUES(1) ON CONFLICT ON CONSTRAINT dml_adopted_key DO NOTHING",
                    "INSERT INTO dml_adopted_index VALUES(NULL)",
                    "INSERT INTO dml_target(id) VALUES(70) ON CONFLICT(id) DO UPDATE SET v=excluded.id RETURNING id,old.v,new.v",
                    "DELETE FROM dml_target WHERE id=70 RETURNING id,v"):
            outcomes = [peer.observe(sql) for peer in peers]
            assert outcomes[0] == outcomes[1], (sql, outcomes)
    finally:
        for peer in peers:
            peer.close()
    print("dml: committed heap, indexes, combo CIDs and conflict updates survive restart PASS", flush=True)


if __name__ == "__main__":
    if len(sys.argv) == 6 and sys.argv[5] == "restart":
        check_restart(int(sys.argv[1]), int(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4]))
    else:
        check(int(sys.argv[1]), int(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4]))
