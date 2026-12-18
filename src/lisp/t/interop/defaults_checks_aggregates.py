"""Defaults, CHECKs, and basic aggregate behavior against the owned C peer."""
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from pathlib import Path
from subqueries import QueryConnection

JSON_PREDICATE_CATALOG_PROBES = (
    "SELECT doc FROM dc_json_object_view ORDER BY doc",
    "SELECT pg_get_viewdef('dc_json_object_view'::regclass, true)",
    "SELECT pg_get_constraintdef(oid, true) FROM pg_constraint WHERE conname = 'dc_json_document_check'",
    "SELECT pg_get_indexdef('dc_json_array_idx'::regclass)",
    "SELECT pg_get_indexdef('dc_json_array_idx'::regclass, 0, true)",
    "INSERT INTO dc_json_documents VALUES ('broken')",
    "SELECT doc FROM dc_json_documents WHERE doc IS JSON ARRAY ORDER BY doc",
)


CASES = (
    "SELECT pg_catalog.random(max=>7, min=>7)",
    "SELECT pg_catalog.setseed(0)",
    "SELECT pg_catalog.setseed(min=>0)",
    "SELECT octet_length(pg_catalog.pg_read_binary_file('PG_VERSION',0,1,false)) = 1",
    "SELECT (pg_catalog.pg_stat_file('base',false)).isdir",
    "SELECT pg_read_binary_file(NULL::text) IS NULL",
    "SELECT count(*) FROM pg_catalog.pg_ls_dir(NULL::text,false,false)",
    "SELECT pg_catalog.pg_promote(wait_seconds=>NULL), pg_promote(false,NULL::integer)",
    "SELECT pg_promote(wait=>false)",
    "SELECT pg_promote('bad', wait_seconds=>1::bigint)",
    "SELECT slot_name, lsn IS NULL AS unreserved FROM pg_catalog.pg_create_physical_replication_slot(temporary=>false, slot_name=>'dc_registry_slot')",
    "SELECT count(*) FROM pg_get_replication_slots() WHERE slot_name = 'dc_registry_slot'",
    "SELECT pg_drop_replication_slot('dc_registry_slot')",
    "SELECT count(*) FROM pg_get_replication_slots() WHERE slot_name = 'dc_registry_slot'",
    "SELECT pg_create_physical_replication_slot(NULL) IS NULL",
    "SELECT pg_replication_slot_advance(upto_lsn=>'bad')",
    "CREATE TABLE dc_registry_pub_table (id int PRIMARY KEY)",
    "CREATE PUBLICATION dc_registry_pub FOR TABLE dc_registry_pub_table",
    "SELECT count(*) FROM pg_catalog.pg_get_publication_tables('dc_registry_pub')",
    "SELECT count(*) FROM pg_get_publication_tables('dc_registry_pub', 'missing')",
    "SELECT count(*) FROM pg_get_publication_tables(VARIADIC ARRAY['dc_registry_pub'])",
    "SELECT count(*) FROM pg_get_publication_tables(ARRAY['dc_registry_pub', 'missing'], (SELECT oid FROM pg_catalog.pg_class WHERE relname = 'dc_registry_pub_table'))",
    "SELECT count(*) FROM pg_get_publication_tables(VARIADIC NULL::text[])",
    "SELECT count(*) FROM pg_get_publication_tables()",
    "SELECT count(*) FROM pg_catalog.pg_get_replication_slots()",
    "SELECT pg_get_replication_slots(bogus=>1)",
    "SELECT pg_get_replication_slots(bogus=>1,bogus=>2)",
    "SELECT pg_get_replication_slots(bogus=>1,2)",
    "SELECT (pg_catalog.pg_get_publication_tables('dc_registry_pub')).relid IS NOT NULL",
    "SELECT (pg_catalog.pg_get_replication_slots()).slot_name",
    "SELECT pid = pg_backend_pid() AS own_pid FROM pg_catalog.pg_stat_get_activity(pg_backend_pid())",
    "SELECT pid = pg_backend_pid() AS own_pid FROM pg_stat_get_activity(NULL) WHERE pid = pg_backend_pid()",
    "SELECT count(*) FROM pg_catalog.pg_stat_get_wal_senders()",
    "SELECT * FROM pg_stat_get_activity(1::bigint)",
    "SELECT pg_stat_get_activity(DISTINCT 'bad')",
    "CREATE SEQUENCE dc_minmax_default_seq",
    "CREATE TABLE dc_minmax_default (v bigint DEFAULT greatest(NULL, nextval('dc_minmax_default_seq')), w numeric DEFAULT least(NULL,2.500,3))",
    "INSERT INTO dc_minmax_default DEFAULT VALUES RETURNING v,w",
    "SELECT currval('dc_minmax_default_seq')",
    "SELECT 1 HAVING greatest(NULL,2) = 2",
    "SELECT pg_catalog.to_json(ARRAY[1,NULL,3]), pg_catalog.to_jsonb('null'::json), row_to_json(r), array_to_json(ARRAY[[1,2],[3,4]], true) FROM (SELECT 1 AS id, 'a'::text AS label) r",
    "SELECT to_json(NULL::int), to_jsonb(NULL::int), row_to_json(r,NULL), array_to_json(ARRAY[1],NULL) FROM (SELECT 1 AS id) r",
    "SELECT pg_catalog.array_to_json(DISTINCT NULL)",
    "SELECT pg_catalog.to_jsonb(NULL)",
    "CREATE TABLE dc_typed_json_default (a json DEFAULT to_json(ARRAY[1,NULL]), b jsonb DEFAULT to_jsonb('null'::json))",
    "CREATE TABLE dc_json_documents (doc text CONSTRAINT dc_json_document_check CHECK (doc IS JSON))",
    """INSERT INTO dc_json_documents VALUES ('{"k":1}'), ('{"k":1,"k":2}'), ('[]')""",
    "CREATE VIEW dc_json_object_view AS "
    "SELECT doc FROM dc_json_documents WHERE doc IS JSON OBJECT WITH UNIQUE KEYS",
    "CREATE INDEX dc_json_array_idx ON dc_json_documents (doc) WHERE doc IS JSON ARRAY",
    *JSON_PREDICATE_CATALOG_PROBES,
    "SELECT pg_catalog.round('1.234', 2::smallint), pg_catalog.log('2', 8), power(2, 3::numeric), 2 ^ 3::numeric",
    "SELECT pg_catalog.round('bad', 2::bigint)",
    "SELECT pg_catalog.log10('bad', 10)",
    "SELECT pg_catalog.abs(-2::smallint), pg_catalog.abs('-0'::real), pg_catalog.abs(-2.000::numeric), @ '-2.5', round(2.5), round(2.5, 0)",
    "CREATE TABLE dc_overloaded_math_default (a real DEFAULT abs('-0'::real), b numeric DEFAULT round(2.555,2), c numeric DEFAULT log(2,8))",
    "CREATE SEQUENCE dc_array_to_string_strict_seq",
    "CREATE TABLE dc_array_to_string_strict (v text DEFAULT array_to_string(NULL::int[], nextval('dc_array_to_string_strict_seq')::text))",
    "INSERT INTO dc_array_to_string_strict DEFAULT VALUES RETURNING v",
    "SELECT nextval('dc_array_to_string_strict_seq')",
    "CREATE TABLE dc_array_to_string_nonstrict (v text DEFAULT array_to_string(NULL::int[], nextval('dc_array_to_string_strict_seq')::text, NULL))",
    "INSERT INTO dc_array_to_string_nonstrict DEFAULT VALUES RETURNING v",
    "SELECT currval('dc_array_to_string_strict_seq')",
    "SELECT nextval('dc_array_to_string_strict_seq')",
    "SELECT pg_catalog.array_length(ARRAY[[1,2],[3,4]], '2'), array_length(ARRAY[1], 1::smallint), array_length(ARRAY[1], 0), array_length(ARRAY[1], 2)",
    "SELECT array_length(''::int2vector, 1), array_length('1 2'::int2vector, 1), array_length(ARRAY[]::int[], 1), array_length(ARRAY[1], NULL)",
    "SELECT array_length(ARRAY[1], 1::bigint)",
    "SELECT array_length(NULL, 1)",
    "SELECT array_length(DISTINCT NULL, 1)",
    "CREATE TABLE dc_array_length_restart (v int DEFAULT array_length(''::int2vector, 1))",
    "SELECT pg_catalog.substr('aéΣ', 2::smallint), substr('aéΣ', '2', '1'), substr(NULL,1)",
    "SELECT pg_catalog.substring('aéΣ'::varchar, 2, 1), substring('aéΣ', 2, NULL)",
    "SELECT substring('aéΣ', 2, -1)",
    "SELECT pg_catalog.jsonb_set('{}', ARRAY['a'::varchar], '1'), jsonb_set('{}', '{a}', '1', false)",
    "SELECT jsonb_insert('[1,2]', '{0}', '3'), jsonb_insert('[1,2]', '{0}', '3', true)",
    "SELECT jsonb_set('{}', '{a}', '1', NULL), jsonb_insert('{}', '{a}', 'null')",
    "SELECT jsonb_insert(DISTINCT 'invalid', '{a}', '1')",
    "CREATE SEQUENCE dc_jsonb_strict_seq",
    "CREATE TABLE dc_jsonb_strict_default(v jsonb DEFAULT jsonb_set(NULL::jsonb, '{a}', to_jsonb(nextval('dc_jsonb_strict_seq'))))",
    "INSERT INTO dc_jsonb_strict_default DEFAULT VALUES RETURNING v",
    "SELECT nextval('dc_jsonb_strict_seq')",
    "CREATE TABLE dc_registry_replica_no_index (id int)",
    "CREATE TABLE dc_registry_replica (id int PRIMARY KEY)",
    "SELECT relname, pg_catalog.pg_get_replica_identity_index(oid) IS NULL FROM pg_catalog.pg_class WHERE relname IN ('dc_registry_replica_no_index', 'dc_registry_replica') ORDER BY relname",
    "SELECT pg_catalog.pg_get_expr(NULL, 0::smallint), pg_get_replica_identity_index(NULL) IS NULL",
    "SELECT pg_get_expr()",
    "CREATE TABLE dc_array_access_default (element int DEFAULT (ARRAY[10,20,30])[2], prefix text DEFAULT ((ARRAY[10,20,30])[:2])::text, suffix text DEFAULT ((ARRAY[10,20,30])[2:])::text)",
    "INSERT INTO dc_array_access_default DEFAULT VALUES RETURNING element, prefix, suffix",
    "CREATE TABLE dc_array_bound_error (v text DEFAULT ((ARRAY[10,20])[get_bit('\\x00'::bytea, 8):(1 / 0)])::text)",
    "INSERT INTO dc_array_bound_error DEFAULT VALUES",
    "SELECT pg_catalog.length('éΣ'), octet_length('éΣ'), char_length('éΣ'::varchar), character_length('éΣ'::name)",
    "SELECT length('éΣ'::varchar), octet_length('éΣ'::name), length(NULL), octet_length(NULL::bytea)",
    "SELECT length('\\x0001ff'::bytea), octet_length('\\x0001ff'::bytea)",
    "SELECT char_length('\\x00'::bytea)",
    "SELECT 1 HAVING get_bit('\\x00'::bytea, 8) = 0 AND false",
    "SELECT 1 HAVING false AND get_bit('\\x00'::bytea, 8) = 0",
    "CREATE TABLE dc_registry_default(k int, s text DEFAULT current_setting(NULL, true), v text DEFAULT set_config('application_name', NULL, false))",
    "SELECT set_config('application_name', 'before default', false)",
    "INSERT INTO dc_registry_default(k) VALUES (1) RETURNING s, v",
    "SELECT current_setting('application_name')",
    "CREATE SEQUENCE dc_registry_strict_seq",
    "CREATE TABLE dc_registry_strict_default(v int DEFAULT get_bit(NULL::bytea, nextval('dc_registry_strict_seq')))",
    "INSERT INTO dc_registry_strict_default DEFAULT VALUES RETURNING v",
    "SELECT nextval('dc_registry_strict_seq')",
    "SELECT pg_catalog.pg_reload_conf(1)",
    "SELECT pg_catalog.set_config('application_name'::name, 'registry'::varchar, 'false')",
    "SELECT current_setting('application_name')",
    "SELECT set_config('application_name', 'registry null scope', NULL)",
    "SELECT current_setting('application_name')",
    "SELECT set_config('application_name', NULL, false)",
    "SELECT set_config(NULL, 'registry', false)",
    "SELECT set_config('application_name', 'registry', 0)",
    "SELECT pg_catalog.lower('PORT ÄΣ'), lower('AbC'::varchar), lower(NULL::text)",
    "SELECT lower(42)",
    "SELECT pg_catalog.current_setting('server_encoding'::name), current_setting('server_encoding', 'true')",
    "SELECT current_setting('missing.setting', true), current_setting('server_encoding', NULL)",
    "SELECT current_setting('missing.setting')",
    "SELECT current_setting('server_encoding', 1)",
    "SELECT pg_catalog.version() IS NOT NULL, pg_catalog.current_database() = CURRENT_CATALOG",
    "SELECT pg_catalog.current_schema() IS NOT NULL, CURRENT_USER = SESSION_USER, USER = CURRENT_USER",
    "SELECT version(1)",
    "SELECT pg_catalog.current_database(1)",
    "SELECT pg_catalog.pg_export_snapshot(1)",
    "SELECT pg_catalog.pg_wal_lsn_diff('FFFFFFFF/FFFFFFFF', '0/0')",
    "SELECT pg_wal_lsn_diff(NULL::pg_lsn, '0/1'), pg_wal_lsn_diff('0/1', '0/2')",
    "SELECT pg_wal_lsn_diff(1, 2)",
    "SELECT length(pg_catalog.pg_walfile_name('0/1')), pg_walfile_name(NULL::pg_lsn)",
    "SELECT pg_walfile_name()",
    "SELECT pg_catalog.chr(233::smallint), chr('65'), chr(NULL::int4)",
    "SELECT chr(65::bigint)",
    "SELECT chr()",
    "SELECT chr(55296)",
    "SELECT 1 HAVING chr(0) = 'x' AND false",
    "SELECT 1 HAVING false AND chr(0) = 'x'",
    "CREATE TABLE dc_chr_default(v text DEFAULT chr(0))",
    "INSERT INTO dc_chr_default VALUES ('supplied')",
    "INSERT INTO dc_chr_default DEFAULT VALUES",
    "SELECT v FROM dc_chr_default",
    "SELECT pg_catalog.pg_wal_replay_pause()",
    "SELECT pg_catalog.pg_wal_replay_resume()",
    "SELECT pg_catalog.pg_is_wal_replay_paused()",
    "SELECT pg_catalog.pg_get_wal_replay_pause_state()",
    "SELECT pg_get_wal_replay_pause_state(1)",
    "SELECT pg_catalog.pg_is_in_recovery(), pg_catalog.pg_last_wal_receive_lsn() IS NULL, pg_catalog.pg_last_wal_replay_lsn() IS NULL, pg_catalog.pg_last_xact_replay_timestamp() IS NULL",
    "SELECT pg_catalog.pg_postmaster_start_time() IS NOT NULL, pg_current_wal_lsn() >= pg_current_wal_flush_lsn()",
    "SELECT pg_is_in_recovery(1)",
    "SELECT pg_last_xact_replay_timestamp(1)",
    "SELECT pg_catalog.pg_backend_pid() > 0, pg_catalog.txid_current() = txid_current()",
    "SELECT pg_backend_pid(1)",
    "SELECT txid_current(1)",
    "SELECT oid, typname, typlen, typalign, typstorage FROM pg_catalog.pg_type "
    "WHERE oid IN (16,17,18,19,20,21,22,23,25,26,28,114,194,199,700,701,869,"
    "1000,1001,1002,1003,1005,1006,1007,1009,1015,1016,1021,1022,1028,1043,"
    "1082,1083,1114,1115,1182,1183,1184,1185,1186,1187,1231,1266,1270,"
    "1560,1561,1700,2249,2278,3220,3221,3802,3807,6437) ORDER BY oid",
    "SELECT CAST('é漢字' AS varchar(2)), 'é漢字'::character varying(2)",
    "SELECT 'x'::varchar(0)",
    "SELECT 'x'::varchar(10485761)",
    "CREATE TABLE dc_bad_varchar(v varchar(0))",
    "CREATE TABLE dc_bad_varchar(v varchar(10485761))",
    "CREATE TABLE dc_varchar_rules(v varchar(2))",
    "INSERT INTO dc_varchar_rules VALUES ('é漢 ')",
    "INSERT INTO dc_varchar_rules VALUES ('é漢字')",
    "UPDATE dc_varchar_rules SET v = '漢字 '",
    "UPDATE dc_varchar_rules SET v = '漢字é'",
    "SELECT v FROM dc_varchar_rules",
    r"SELECT get_byte('\x00ff'::bytea,1),get_bit('\x0081'::bytea,8),get_bit('\x0081'::bytea,15)",
    r"SELECT set_byte('\x00ff'::bytea,0,258),set_bit('\x0081'::bytea,9,1)",
    "SELECT get_bit(B'101',0),set_bit(B'101',1,1),get_bit('101',0)",
    r"SELECT pg_catalog.get_bit('\x80',7::bigint), pg_catalog.set_bit('\x00',7::bigint,1::smallint)",
    r"SELECT get_bit(B'1',0::smallint), get_bit('\x80'::bytea,'7'), set_bit(B'0','0','1')",
    "SELECT get_bit('101','0')",
    "SELECT get_bit(B'101',0::bigint)",
    "SELECT get_bit(NULL::bit,1/0)",
    "SELECT set_bit(NULL::bytea,0,1), set_bit(NULL::bit,0,1)",
    r"CREATE TABLE dc_bit_index(first_bit integer DEFAULT get_bit(set_bit(B'0',0,1),0), "
    r"octets bytea DEFAULT set_bit('\x00'::bytea,7,1) CHECK (get_bit(octets,7) = 1))",
    r"SELECT get_byte('\x00'::bytea,-1)",
    r"SELECT set_bit('\x00'::bytea,8,3)",
    r"SELECT get_byte('\x'::bytea,0)",
    r"SELECT get_bit('\x00'::bytea,9223372036854775807)",
    r"SELECT set_byte('\x00'::bytea,0,-1)",
    r"SELECT set_bit('\x00'::bytea,0,3)",
    "SELECT get_bit('101',0::smallint)",
    "SELECT set_bit('101',0::smallint,1::bigint)",
    "SELECT set_bit('101','0',true)",
    "SELECT get_byte(NULL::bytea,1/0)",
    r"SELECT pg_catalog.get_byte('\x00ff',1::smallint), set_byte('\x00',0::smallint,258::smallint)",
    r"SELECT get_byte('\x00'::bytea,0::bigint)",
    r"SELECT set_byte('\x00'::bytea,0,1::bigint)",
    r"SELECT get_byte('\x00'::bytea)",
    "CREATE TABLE dc_byte_op(v bytea)",
    r"INSERT INTO dc_byte_op VALUES ('\x00ff'::bytea)",
    "SELECT v,set_byte(v,0,42),set_bit(v,15,0),v FROM dc_byte_op",
    "SELECT v FROM dc_byte_op",
    'SELECT json_build_array(' + ','.join(['1'] * 100) + ')',
    'SELECT json_build_array(' + ','.join(['1'] * 101) + ')',
    'SELECT json_build_array(' + ','.join(['1'] * 100 + ['missing_column']) + ')',
    'SELECT json_build_array(VARIADIC ARRAY[' + ','.join(['1'] * 101) + '])',
    "SELECT to_json(42),to_json(NULL::text),to_json(ARRAY[1,2,NULL])",
    "SELECT json_build_object(true,1,false,2),jsonb_build_object(true,1,false,2)",
    "SELECT to_json('1e+20'::float8),json_build_array('1e-20'::float8)",
    "SELECT to_json('1 2'::int2vector),json_build_array('1 2'::int2vector)",
    "SELECT json_build_object('1 2'::int2vector,0)",
    "SELECT to_json(' {\"a\":1,\"a\":2} '::json),to_json('{\"a\":1,\"a\":2}'::jsonb)",
    "SELECT json_build_array(),json_build_object(),jsonb_build_array(),jsonb_build_object()",
    "SELECT json_build_array(NULL,true,1,'x',ARRAY[1,2,NULL])",
    "SELECT json_build_array(NULL::int[]),jsonb_build_object('x',NULL::text[])",
    "SELECT json_build_array(VARIADIC ARRAY[1,NULL,2]),json_build_array(VARIADIC NULL::int[])",
    "SELECT jsonb_build_object(VARIADIC ARRAY['a','1','b','2'])",
    "SELECT json_build_array(VARIADIC ARRAY[[1,2],[3,4]])",
    "SELECT json_build_array(VARIADIC NULL)",
    "SELECT json_build_array(VARIADIC (1/0))",
    "SELECT json_build_array(VARIADIC '1 2'::int2vector)",
    "SELECT json_build_array(1,VARIADIC ARRAY[2,3])",
    "SELECT json_build_object(VARIADIC ARRAY[1,2,3])",
    "CREATE TABLE dc_json_constructor(v jsonb DEFAULT jsonb_build_array(VARIADIC ARRAY[1,2]))",
    "INSERT INTO dc_json_constructor DEFAULT VALUES RETURNING v",
    "SELECT json_build_object('x',1,'x',2),jsonb_build_object('x',1,'x',2)",
    "SELECT json_build_array(' {\"a\":1,\"a\":2} '::json),jsonb_build_array(' {\"a\":1,\"a\":2} '::json)",
    "SELECT json_build_object(NULL,1)",
    "SELECT jsonb_build_object(NULL,1)",
    "SELECT json_build_object('x')",
    "SELECT json_build_object(ARRAY[1],2)",
    "SELECT to_json(NULL)",
    "CREATE SEQUENCE dc_seq",
    "CREATE VIEW dc_mode_view AS SELECT mode() WITHIN GROUP (ORDER BY v DESC) AS winner FROM (VALUES (1),(2)) s(v)",
    "SELECT winner FROM dc_mode_view",
    "CREATE VIEW dc_percentile_view AS SELECT percentile_disc(f) WITHIN GROUP (ORDER BY v) AS result FROM (VALUES (0,0.75::float8,1),(0,0.75::float8,2)) s(unused,f,v) GROUP BY f",
    "SELECT result FROM dc_percentile_view",
    "CREATE VIEW dc_cont_percentile_view AS SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY v) AS result FROM (VALUES ('1 day'::interval),('3 days'::interval)) s(v)",
    "SELECT result FROM dc_cont_percentile_view",
    "CREATE VIEW dc_array_percentile_view AS SELECT percentile_disc('[0:1]={1,0}'::float8[]) WITHIN GROUP (ORDER BY v) AS result FROM (VALUES (1),(2)) s(v)",
    "SELECT result FROM dc_array_percentile_view",
    "CREATE VIEW dc_hypothetical_view AS SELECT rank(g,2) WITHIN GROUP (ORDER BY a,b DESC) AS result FROM (VALUES (1,1,3),(1,1,2)) s(g,a,b) GROUP BY g",
    "SELECT result FROM dc_hypothetical_view",
    "CREATE TABLE dc_rows(id int PRIMARY KEY,a int DEFAULT 2+3 CHECK(a>0),b int DEFAULT nextval('dc_seq')+10,label varchar(12) DEFAULT lower('OK'),CONSTRAINT ordered CHECK(b>=a))",
    "INSERT INTO dc_rows(id) VALUES(1),(2) RETURNING *",
    "INSERT INTO dc_rows VALUES(3,NULL,DEFAULT,DEFAULT) RETURNING *",
    "UPDATE dc_rows SET a=DEFAULT,b=DEFAULT WHERE id=1 RETURNING *",
    "INSERT INTO dc_rows VALUES(4,-1,30,'bad')",
    "INSERT INTO dc_rows VALUES(1,-1,30,'bad') ON CONFLICT DO NOTHING",
    "INSERT INTO dc_rows VALUES(1,1,30,'x') ON CONFLICT(id) DO UPDATE SET a=-1",
    "UPDATE dc_rows SET b=1 WHERE id=1 RETURNING *",
    "SELECT * FROM dc_rows ORDER BY id",
    "ALTER TABLE dc_rows ALTER COLUMN a SET DEFAULT 7+1",
    "INSERT INTO dc_rows(id) VALUES(4) RETURNING *",
    "ALTER TABLE dc_rows ALTER a DROP DEFAULT",
    "INSERT INTO dc_rows(id) VALUES(5) RETURNING *",
    "ALTER TABLE dc_rows ADD CONSTRAINT old_bad CHECK(id<4)",
    "ALTER TABLE dc_rows ADD CONSTRAINT old_bad CHECK(id<4) NOT VALID",
    "INSERT INTO dc_rows(id) VALUES(6)",
    "UPDATE dc_rows SET label='other' WHERE id=4",
    "ALTER TABLE dc_rows VALIDATE CONSTRAINT old_bad",
    "DELETE FROM dc_rows WHERE id>=4",
    "ALTER TABLE dc_rows VALIDATE CONSTRAINT old_bad",
    "ALTER TABLE dc_rows VALIDATE CONSTRAINT old_bad",
    "ALTER TABLE dc_rows RENAME CONSTRAINT old_bad TO limited",
    "ALTER TABLE dc_rows DROP CONSTRAINT limited",
    "ALTER TABLE dc_rows VALIDATE CONSTRAINT dc_rows_pkey",
    "ALTER TABLE dc_rows ADD CONSTRAINT dc_rows_pkey CHECK(a>0)",
    "CREATE TABLE dc_other(a int,CONSTRAINT ordered CHECK(a>0))",
    "CREATE TABLE dc_cross(a int CHECK(a<b), b int)",
    "INSERT INTO dc_cross VALUES(1,2),(NULL,1)",
    "INSERT INTO dc_cross VALUES(2,1)",
    "CREATE TABLE dc_unknown(a int CHECK(NULL))",
    "INSERT INTO dc_unknown VALUES(1)",
    "CREATE TABLE dc_reject1(a int DEFAULT a+1)",
    "CREATE TABLE dc_reject2(a int DEFAULT (SELECT 1))",
    "CREATE TABLE dc_reject3(a int DEFAULT sum(1))",
    "CREATE TABLE dc_reject4(a int DEFAULT row_number() OVER())",
    "CREATE TABLE dc_reject5(a int CHECK(1))",
    "CREATE TABLE dc_reject6(a int CHECK((SELECT true)))",
    "CREATE TABLE dc_reject7(a int CHECK(sum(a)>0))",
    "CREATE TABLE dc_reject8(a int CHECK(row_number() OVER()>0))",
    "ALTER TABLE dc_rows ALTER a SET DEFAULT true",
    "ALTER TABLE dc_rows ALTER a SET DEFAULT 'bad'",
    "ALTER TABLE dc_rows ALTER label SET DEFAULT 'long default text'",
    "INSERT INTO dc_rows(id) VALUES(8)",
    "ALTER TABLE dc_rows ALTER label SET DEFAULT 'ok'",
    "DROP SEQUENCE dc_seq",
    "CREATE TABLE dc_notvalid(a int CHECK(a>0) NOT VALID)",
    "CREATE TABLE dc_ag(g int,x int,s varchar(12))",
    "INSERT INTO dc_ag VALUES(1,1,'b'),(1,2,'a'),(1,NULL,NULL),(2,0,'z'),(2,-1,'x')",
    "SELECT count(*),count(x),min(x),max(x),avg(x),min(s),max(s) FROM dc_ag",
    "SELECT g,count(x),min(x),max(x),avg(x) FROM dc_ag GROUP BY g ORDER BY g",
    "SELECT count(x),min(x),max(x),avg(x) FROM dc_ag WHERE false",
    "SELECT count(NULL),count(false),count(0),min(NULL),max(NULL)",
    "SELECT avg(NULL)",
    "SELECT min(true),max(false)",
    "SELECT avg(s) FROM dc_ag",
    "SELECT g FROM dc_ag GROUP BY g HAVING avg(x)>0 ORDER BY max(x)",
    "SELECT x,count(x) OVER(ORDER BY x),min(x) OVER(),max(s) OVER(),avg(x) OVER(ORDER BY x) FROM dc_ag ORDER BY x,s",
    "WITH q AS MATERIALIZED(SELECT g,avg(x) AS a FROM dc_ag GROUP BY g) SELECT g,a,a::integer,a+a,a*2,a/2 FROM q ORDER BY a",
    "WITH q AS(SELECT g,avg(x) AS a FROM dc_ag GROUP BY g) SELECT sum(a),avg(a),min(a),max(a),count(a) FROM q",
    "SELECT avg(x)::integer FROM (SELECT 0 AS x UNION ALL SELECT -1) d",
    "SELECT avg(x) FROM (SELECT 9223372036854775807::bigint AS x UNION ALL SELECT -9223372036854775808::bigint) d",
    "SELECT avg(x) FROM (SELECT 9999 AS x UNION ALL SELECT 10000) d",
    "SELECT avg(x) FROM (SELECT 1 AS x UNION ALL SELECT -1) d",
    "SELECT avg(x) FROM (SELECT 1 AS x UNION ALL SELECT 0 UNION ALL SELECT 0) d",
    "SELECT avg(x) FROM (SELECT -1 AS x UNION ALL SELECT 0 UNION ALL SELECT 0) d",
    "SELECT avg(x),sum(x),min(x),max(x) FROM (SELECT '1.00'::numeric AS x UNION ALL SELECT '2.0'::numeric) d",
    "CREATE TABLE dc_derived_sum (id int, b bytea, c varchar(127))",
    r"INSERT INTO dc_derived_sum VALUES (1,'\x010203','abcd'),(2,NULL,NULL),(3,'\x00','z')",
    "SELECT sum(octet_length(x)) FROM (SELECT b FROM dc_derived_sum) d(x)",
    "SELECT sum(length(x)) FROM (SELECT c || 'x' FROM dc_derived_sum) d(x)",
    "SELECT sum(x) FROM (SELECT id::bigint+1 FROM dc_derived_sum WHERE id>1) d(x)",
    "SELECT sum(length(x)) FROM (SELECT b FROM dc_derived_sum ORDER BY id LIMIT 1) d(x)",
    "SELECT sum(length(x)) FROM (SELECT b FROM dc_derived_sum WHERE false) d(x)",
    "SELECT DISTINCT x FROM (SELECT '1.0'::numeric AS x UNION ALL SELECT '1.00'::numeric) d",
    "SELECT x,count(*) FROM (SELECT '1.0'::numeric AS x UNION ALL SELECT '1.00'::numeric) d GROUP BY x",
    "SELECT '1.5'::numeric::integer,'-1.5'::numeric::integer,'0.5'::numeric::smallint",
    "SELECT '2147483647.5'::numeric::integer",
    "SELECT '-2147483648.5'::numeric::integer",
    "SELECT '9223372036854775807.5'::numeric::bigint",
    "SELECT avg(x)>'1' FROM (SELECT 1 AS x UNION ALL SELECT 2) d",
    "SELECT 1::numeric/3::numeric,1::numeric+2,1::numeric*2,1::numeric%2",
    "SELECT abs(ALL NULL), abs(ALL -3), sum(ALL 3)",
    "SELECT abs(DISTINCT NULL)",
    "SELECT sin(DISTINCT 'bad')",
    "SELECT sin('bad' ORDER BY 1)",
    "SELECT sin(1 ORDER BY 1 NULLS FIRST)",
    "SELECT sin(1 ORDER BY 1 USING <)",
    "SELECT sin(1 ORDER BY 1 USING OPERATOR(pg_catalog.<))",
    "SELECT sin(1 ORDER BY 1 USING OPERATOR(<))",
    "SELECT sin(1 ORDER BY 1 USING OPERATOR(a.b.<))",
    "SELECT sin(1 ORDER BY 1 ASC USING <)",
    "SELECT width_bucket(DISTINCT ARRAY[1], NULL)",
    "SELECT width_bucket(DISTINCT true, ARRAY[1])",
    "SELECT trunc(DISTINCT 'bad')",
    "SELECT sin(ALL VARIADIC 1)",
    "SELECT sin(DISTINCT VARIADIC 1)",
    "SELECT abs(NULL ORDER BY NULL)",
    "SELECT abs(DISTINCT NULL ORDER BY NULL)",
    "SELECT abs(DISTINCT 1, 2)",
    "SELECT abs(-1.230::numeric),numeric_abs(-3),sign(-2.0::numeric),ceil(-1.2::numeric),ceiling(1.2::numeric),floor(-1.2::numeric)",
    "SELECT 5 & 3, 5 | 2 # 3, 1 << 3 + 1, @ -2 + 1, ~ 1 + 2",
    "SELECT 1::int2 & 3::int4, 1::int8 | 2::int2, 1::int2 << 15, -8::int8 >> 2",
    "SELECT 1 << 31, -2147483648 >> 31, 1::int8 << 63, -9223372036854775808::int8 >> 63",
    "SELECT int2and(3::int2,1::int2),int4or(2,1),int8xor(7,3),int4not(0),int2shl(1::int2,15),int8shr(-8,2),int4abs(-3)",
    "SELECT pg_catalog.int2mod('7','3'), pg_catalog.int8shl('1', 40::smallint), int2not(NULL), int2abs('-32767')",
    "SELECT pg_catalog.int8shl('bad',1::bigint)",
    "CREATE TABLE dc_integer_alias_default (a smallint DEFAULT int2mod('7','3'), b bigint DEFAULT int8shl('1',40))",
    "SELECT @ NULL::int4, ~ NULL::int8, 1 & NULL::int4, NULL::int2 << 1, |/ NULL::float8, ||/ NULL::float8",
    "SELECT @ '2'",
    "SELECT ~ '2'",
    "SELECT 2 & '1', '2' << 1",
    "SELECT 5&~1",
    "SELECT 1 &-- comment\n 2, @-- comment\n -2",
    "SELECT 1 &/* comment */ 2, @/* comment */ -2",
    "SELECT 1 +-- comment\n 2, 1 +/* comment */ 2",
    "SELECT 1+-2, 6*-2, 1>=-2",
    "SELECT 5*~1",
    "SELECT 1 ^+ 2 + 3",
    "SELECT / 1",
    "SELECT ^ 2",
    "SELECT % 2",
    "SELECT != 1",
    "SELECT => 1",
    "SELECT :: 1",
    "SELECT 1<<@ 2",
    "SELECT @-2",
    "SELECT |/-9",
    "SELECT NULL & NULL",
    "SELECT NULL << NULL",
    "SELECT '2' << 1::int2",
    "SELECT 'bad' << 1::int8",
    "SELECT 'bad' & true",
    "SELECT |/ 9::numeric, ||/ -8::float8, @ -1.25::numeric, |/ 'Infinity'::float8, ||/ 'NaN'::float8",
    "SELECT @ -2147483648::int4",
    "SELECT |/ -1",
    "SELECT 1 << 1::int8",
    "SELECT 1.0 & 1",
    "SELECT ~ true",
    "SELECT round(1.25::numeric,1),round(-1.25::numeric,1),trunc(-1.29::numeric,1),round(1450::numeric,-2),trunc(-1450::numeric,-2)",
    "SELECT round(1::numeric,-2147483648),trunc(1::numeric,-2147483648),length(round(1::numeric,2147483647)::text)",
    "SELECT round('NaN'::numeric),trunc('Infinity'::numeric),abs('-Infinity'::numeric),sign('NaN'::numeric)",
    "SELECT abs((-32768)::smallint)",
    "SELECT abs((-2147483648)::integer)",
    "SELECT abs((-9223372036854775808)::bigint)",
    "SELECT abs((-2)::smallint),abs((-2)::integer),abs((-2)::bigint),abs((-2)::real),abs((-2)::float8)",
    "SELECT round(2.5::float8),round(3.5::float8),trunc((-1.9)::float8),ceil((-0.2)::float8),floor((-0.2)::float8)",
    "SELECT sign('NaN'::float8),sign('NaN'),round('Infinity'::float8),abs('-Infinity'::float8)",
    "SELECT substr('\\x01020304'::bytea,2,2),substring('\\x01020304'::bytea,3),substr('\\x01020304'::bytea,0,2),substr('\\x01020304'::bytea,2147483647,2147483647)",
    "SELECT substr(NULL::bytea,1,1),substring('\\x01'::bytea,NULL,1)",
    "SELECT substr('\\x01'::bytea,1,-1)",
    "SELECT '[1e1000000, invalid]'::jsonb",
    "SELECT '[\"\\u0000\", invalid]'::jsonb",
    "SELECT '[1e1000000 invalid]'::jsonb",
    "SELECT '[1e1000000 \"\\u0000\"]'::jsonb",
    "SELECT '[1e1000000, \"\\u0000\"]'::jsonb",
    "SELECT '[1e1000000 true]'::jsonb",
    "SELECT '{\"a\":1e1000000,\"a\":0}'::jsonb",
    "SELECT '[1e1000000, invalid]'::json",
    "SELECT '[\"\\u0000\", invalid]'::json",
    "SELECT '[1e1000000x]'::jsonb",
    "SELECT '[\"\\u0000\\q\"]'::jsonb",
    "SELECT '[true \"\\u0000\"]'::jsonb",
    "SELECT '[\"ok\" \"\\u0000\"]'::jsonb",
    "SELECT '[1e1000000\"\\u0000\"]'::jsonb",
    "SELECT '{\"a\" \"\\u0000\"}'::jsonb",
    "SELECT '[1e1000000 true\"ok\"]'::jsonb",
    "SELECT '{\"a\":[1e1000000, invalid]}'::jsonb",
    "SELECT '{\"a\":[true \"\\u0000\"]}'::jsonb",
    "SELECT '{\"a\":1e1000000 true}'::jsonb",
    "SELECT '[1e1000000 !]'::jsonb",
    "SELECT '[{} \"\\u0000\"]'::jsonb",
    "SELECT '{\"a\":{\"x\":1},\"b\":1}'::jsonb || '{\"a\":{\"y\":2},\"c\":3}', '[1,2]'::jsonb || '[3,4]', 'null'::jsonb || '[1]'",
    "SELECT '{}'::jsonb || '[]', '[]'::jsonb || '1', '1'::jsonb || '2'::jsonb, NULL || '{}'::jsonb",
    "SELECT '1'::jsonb || '2'::text, '2'::text || '1'::jsonb, '1' || '2'",
    "SELECT '{}'::jsonb || 1",
    "SELECT '{}'::jsonb || ARRAY[1]",
    "SELECT ARRAY[1] || '{}'::jsonb",
    "SELECT '{}'::jsonb || 'not-json'",
    "SELECT '[[] \"\\u0000\"]'::jsonb",
    "SELECT '[{\"a\":1} \"\\u0000\"]'::jsonb",
    "SELECT '[[true] \"\\u0000\"]'::jsonb",
    "SELECT '\\x0001'::bytea || '\\xff'::bytea, '\\x01'::bytea || '\\x0203', '\\x01' || '\\x0203'::bytea, '\\x'::bytea || '\\x00'::bytea",
    "SELECT NULL || '\\x01'::bytea, '\\x01'::bytea || NULL, 'x' || 'y', 'x'::bytea || 'y'::text, 'y'::text || 'x'::bytea",
    "SET bytea_output = 'escape'",
    "SELECT '\\x00ff'::bytea || 'x'::text, 'x'::text || '\\x00ff'::bytea",
    "RESET bytea_output",
    "SELECT '\\x01'::bytea || 1",
    "SELECT '\\x01'::bytea || ARRAY[1]",
    "SELECT ARRAY[1] || '\\x01'::bytea",
    "SELECT '\\x01'::bytea || '\\x0'",
    "SELECT 42,substr('\\x01020304'::bytea,1,2),substring('\\x01020304'::bytea,3,2),length('\\x01020304'::bytea)",
    "SELECT substr('\\x01020304'::bytea,-1,4),substr('\\x01020304'::bytea,(-2147483647-1),2147483647),substr('\\x01020304'::bytea,2::int2,2::int2),substr('\\x01020304'::bytea,2,2147483647)",
    "SELECT substr('\\x01'::bytea,1::bigint,1)",
    "SELECT substr(DISTINCT '\\x01'::bytea,'bad')",
    "SELECT substr('\\x01'::bytea,'bad' ORDER BY 1)",
    "SELECT float4abs('-2.5'),float8abs(-2),dround(2.5),dtrunc(-1.9),dsqrt(9),dexp(0),dlog1(1),dlog10(100)",
    "SELECT float4abs(NULL),float8abs('-Infinity'),dround('NaN'),dtrunc('-0'),dsqrt(NULL),dlog10('Infinity')",
    "SELECT float4abs(1::float8)",
    "SELECT dsqrt(true)",
    "SELECT dsqrt(-1)",
    "SELECT dlog1(0)",
    "SELECT DISTINCT dround(x) FROM (SELECT 1 AS x UNION ALL SELECT 2) t ORDER BY round(x)",
    "SELECT DISTINCT round(x) FROM (SELECT 1 AS x UNION ALL SELECT 2) t ORDER BY dround(x)",
    "SELECT float4abs(1.234567890123456789::numeric),float4abs('1.234567890123456789')",
    "SELECT float4abs(NULL),float8abs(NULL),dround(NULL),dtrunc(NULL),dsqrt(NULL),dexp(NULL),dlog1(NULL),dlog10(NULL)",
    "SELECT dsqrt('4'),dround('2.5'),dlog10('100')",
    "SELECT dsqrt('4'::text)",
    "SELECT float4abs()",
    "SELECT dround(1,2)",
    "SELECT dexp(1000)",
    "SELECT dexp(-1000)",
    "SELECT round(1::integer,2::smallint),numeric_abs(1::bigint),round(NULL::numeric,1),round(1::numeric,NULL::integer)",
    "SELECT width_bucket(-1,0,10,5),width_bucket(0,0,10,5),width_bucket(2,0,10,5),width_bucket(10,0,10,5)",
    "SELECT pg_catalog.width_bucket('9007199254740993','9007199254740992','9007199254740994',2), pg_catalog.width_bucket(9007199254740993::numeric,9007199254740992,9007199254740994,2)",
    "CREATE TABLE dc_bucket_registry_default (a int DEFAULT width_bucket(9007199254740993::numeric,9007199254740992,9007199254740994,2), b int DEFAULT width_bucket('b', ARRAY['a','b','c']))",
    "SELECT width_bucket(11,10,0,5),width_bucket(10,10,0,5),width_bucket(8,10,0,5),width_bucket(0,10,0,5)",
    "SELECT width_bucket(0.3::numeric,0::numeric,1::numeric,10),width_bucket('NaN'::numeric,0,1,3),width_bucket(NULL::numeric,0,1,3)",
    "SELECT width_bucket(0::float8,'-1e308'::float8,'1e308'::float8,10),width_bucket('NaN'::float8,0,1,3)",
    "SELECT width_bucket('Infinity'::numeric,0,1,3),width_bucket('-Infinity'::numeric,0,1,3),width_bucket('Infinity'::float8,0,1,3),width_bucket('-Infinity'::float8,0,1,3)",
    "SELECT width_bucket(0,'-Infinity'::numeric,1,3)",
    "SELECT width_bucket(0,0,'Infinity'::numeric,3)",
    "SELECT width_bucket(0::float8,'-Infinity'::float8,1,3)",
    "SELECT width_bucket(0::float8,0,'Infinity'::float8,3)",
    "SELECT width_bucket(0.299999999999999999999999999999999999,0::numeric,1,10),width_bucket(0.300000000000000000000000000000000001,0::numeric,1,10)",
    "SELECT width_bucket(0.299999999999999999999999999999999999,1::numeric,0,10),width_bucket(0.300000000000000000000000000000000001,1::numeric,0,10)",
    "SELECT width_bucket(1,0,1,0)",
    "SELECT width_bucket(1,1,1,2)",
    "SELECT width_bucket(1,'NaN'::numeric,1,2)",
    "SELECT width_bucket(1,0,1,2147483647)",
    "SELECT width_bucket('b'::text,ARRAY['a','b','b','c']),width_bucket('z'::text,ARRAY[]::text[])",
    "SELECT width_bucket('b'::varchar,ARRAY['a','b']),width_bucket('b'::name,ARRAY['a','b']),width_bucket('b'::text,'{a,b}'),width_bucket('b'::text,NULL)",
    "SELECT width_bucket('b','{a,b}'),width_bucket(NULL,NULL)",
    "SELECT width_bucket('a'::text,ARRAY['a',NULL])",
    "SELECT width_bucket(2,ARRAY[1,2,2,4]),width_bucket(2.5,ARRAY[1,2,3]),width_bucket(1,ARRAY[]::int4[])",
    "SELECT width_bucket(2,'[0:2]={1,2,3}'::int4[]),width_bucket('NaN'::float8,ARRAY[1::float8,'NaN'::float8])",
    "SELECT width_bucket(2::bigint,ARRAY[1::int4,2::int4]),width_bucket(2::numeric,ARRAY[1::int4,2::int4])",
    "SELECT ARRAY[1,2.5],ARRAY[1,2]::bigint[],'[0:2]={1,2,3}'::int4[]",
    "SELECT '{{1,2},{3,4}}'::int4[],array_length('{{1,2},{3,4}}'::int4[],2)",
    "SELECT width_bucket(1,'{{1,2},{3,4}}'::int4[])",
    "SELECT width_bucket(1,ARRAY[1,NULL])",
    "SELECT ARRAY[1,'1.5']::numeric[],ARRAY['1','2']::int4[],ARRAY[ARRAY[],ARRAY[]]::int4[][]",
    "SELECT ARRAY[NULL,ARRAY[1]]",
    "SELECT ARRAY[ARRAY[1],NULL]",
    "SELECT ARRAY(SELECT 1),ARRAY(SELECT 1 WHERE false),width_bucket(1,ARRAY(SELECT 1))",
    "SELECT ARRAY(SELECT 'a')::text[],ARRAY(SELECT 1)::bigint[],ARRAY(SELECT 1)=ARRAY[1]",
    "SELECT '{{},{}}'::int4[], '[3]={1,2,3}'::int4[], '[0:1] [2:3] = {{1,2},{3,4}}'::int4[]",
    "SELECT width_bucket(1,ARRAY['a'])",
    "SELECT width_bucket('bad', ARRAY[1,2])",
    "SELECT ARRAY[1]+1",
    "SELECT -ARRAY[1]",
    "SELECT array_agg(x),array_length(array_agg(x),1),width_bucket('b'::text,array_agg(x)) FROM (SELECT 'a'::text AS x UNION ALL SELECT 'b'::text) t",
    "SELECT '[2:1]={}'::int4[]",
    "SELECT '[2147483648:2147483649]={1,2}'::int4[]",
    "SELECT '[1:1][1:1][1:1][1:1][1:1][1:1][1:1]={{{{{{{1}}}}}}}'::int4[]",
    "SELECT '{{1},{2,3}}'::int4[]",
    "SELECT ARRAY[ARRAY[1],ARRAY[2,3]]",
    "SELECT ARRAY[ARRAY[]::int4[],ARRAY[1]]",
    "SELECT array_agg(x) OVER (ORDER BY x) FROM (SELECT 'a'::text AS x UNION ALL SELECT 'b'::text) t",
    "SELECT '[2147483647:2147483647]={1}'::int4[]",
    "SELECT '[ 1 : 2 ]={1,2}'::int4[]",
    "SELECT ARRAY[[[[[[[1]]]]]]]",
    "SELECT ARRAY[1.26]::numeric(3,1)[], '{1.26,2.34}'::numeric(3,1)[]",
    "SELECT '{1234}'::numeric(3,1)[]",
    "SELECT ARRAY[1]=ARRAY[1]::bigint[],ARRAY[1]=ARRAY[1.0]::numeric[]",
    "SELECT '{{{{{{{}}}}}}}'::int4[]",
    "SELECT ARRAY[ARRAY[[[[[[1]]]]]],ARRAY[[[[[1]]]]]]",
    "SELECT ARRAY[ARRAY[[[[[1]]]]],ARRAY[[[[[[1]]]]]]]",
    "CREATE SEQUENCE dc_math_fold_seq",
    "CREATE TABLE dc_math_fold(a bigint DEFAULT nextval('dc_math_fold_seq') + abs('-9223372036854775808'::bigint))",
    "INSERT INTO dc_math_fold DEFAULT VALUES",
    "SELECT currval('dc_math_fold_seq')",
    "SELECT sqrt(0::numeric),sqrt(2::numeric),sqrt(4.00::numeric),numeric_sqrt(9),sqrt(NULL::numeric)",
    "SELECT pi(),degrees(pi()),radians(180),cbrt(-8),dcbrt(-8),sin(0),cos(0),tan(0),cot(0)",
    "SELECT sind(30),sind(180),sind(270),cosd(60),cosd(180),tand(45),tand(90),cotd(45),cotd(0)",
    "SELECT asind(-0.5),acosd(-0.5),atand(1),atan2d(1,-1),atan2d(-1,-1)",
    "SELECT atan2('-0'::float8,'-0'::float8),atan2d('-0'::float8,'-0'::float8)",
    "SELECT pg_catalog.atan2(NULL::float8,1), pg_catalog.atan2d(1,'NaN'), ||/ '8', |/ '9'",
    "SELECT pg_catalog.atan2(DISTINCT 'bad',1)",
    "CREATE TABLE dc_trig_registry_default (v float8 DEFAULT atan2d(1,-1), w float8 DEFAULT ||/ 27)",
    "SELECT asind('-0'::float8),sind('-0'::float8),cotd('-0'::float8),radians('1e-320'::float8)",
    "SELECT asin(0.5),acos(0.5),atan(1),atan2(1,-1),degrees(1),radians(1)",
    "SELECT atanh(-1),atanh(1),acosh(1),asinh('-Infinity'::float8),cbrt('-Infinity'::float8)",
    "SELECT asind(2)",
    "SELECT cotd('Infinity'::float8)",
    "SELECT sinh(1),cosh(1),tanh(1),asinh(1),acosh(2),atanh(0.5)",
    "SELECT sinh(1000),cosh(1000),tanh('Infinity'::float8),asinh('-Infinity'::float8),sin('NaN'::float8),sin(NULL)",
    "SELECT asin(2)",
    "SELECT acosh(0)",
    "SELECT atanh(2)",
    "SELECT cos('Infinity'::float8)",
    "SELECT sqrt(9999::numeric),sqrt(10000::numeric),sqrt(99999999::numeric),sqrt(100000000::numeric)",
    "SELECT sqrt(0.0001::numeric),sqrt(0.00009999::numeric),sqrt('1e-100'::numeric),sqrt('1e100'::numeric)",
    "SELECT sqrt('2.2500000000000000000000000000000001'::numeric),sqrt('2.2499999999999999999999999999999999'::numeric)",
    "SELECT sqrt('NaN'::numeric),sqrt('Infinity'::numeric),sqrt('NaN'::float8),sqrt('Infinity'::float8)",
    "SELECT sqrt('-Infinity'::numeric)",
    "SELECT sqrt((-1)::numeric)",
    "SELECT sqrt((-1)::float8)",
    "SELECT sqrt('4'),sqrt(4),sqrt(4::real),sqrt(4::float8)",
    "SELECT length(sqrt('1e-16383'::numeric)::text),length(sqrt('1e131071'::numeric)::text)",
    "CREATE SEQUENCE dc_sqrt_fold_seq",
    "CREATE TABLE dc_sqrt_fold(a bigint DEFAULT nextval('dc_sqrt_fold_seq') + sqrt((-1)::numeric))",
    "INSERT INTO dc_sqrt_fold DEFAULT VALUES",
    "SELECT currval('dc_sqrt_fold_seq')",
    *(f"SELECT sqrt('{((2 * 10**1000 + 1)**2 * 25) + delta}e-2002'::numeric)"
      for delta in (-1, 0, 1)),
    "SELECT sqrt('-0'::float8),sqrt('5e-324'::float8),sqrt('1.7976931348623157e308'::float8)",
    "SELECT sqrt('-Infinity'::float8)",
    "SELECT exp(0::numeric),exp(1::numeric),exp((-1)::numeric),exp(10.000::numeric),numeric_exp(1)",
    "SELECT exp(0.01::numeric),exp(0.0100001::numeric),exp((-0.01)::numeric),exp((-0.0100001)::numeric)",
    "SELECT exp('1e-30'::numeric),exp('2.302585092994045684'::numeric),exp((-10.000)::numeric)",
    "SELECT exp('NaN'::numeric),exp('Infinity'::numeric),exp('-Infinity'::numeric),exp(NULL::numeric)",
    "SELECT exp(4),exp('4'),exp(1::real),exp('NaN'::float8),exp('Infinity'::float8),exp('-Infinity'::float8)",
    "SELECT exp(6000::numeric)",
    "SELECT exp((-6000)::numeric)",
    "SELECT exp((-100)::numeric),exp((-200)::numeric),exp((-1000)::numeric)",
    "SELECT exp((-170)::numeric),exp((-180)::numeric),exp((-2300)::numeric),exp((-2302)::numeric),exp((-2303)::numeric)",
    "SELECT exp('1e-16383'::numeric),exp('-1e-16383'::numeric)",
    "SELECT exp(1000::float8)",
    "SELECT exp((-1000)::float8)",
    "SELECT exp((-710)::float8)",
    "CREATE SEQUENCE dc_exp_fold_seq",
    "CREATE TABLE dc_exp_fold(a bigint DEFAULT nextval('dc_exp_fold_seq') + exp(6000::numeric))",
    "INSERT INTO dc_exp_fold DEFAULT VALUES",
    "SELECT currval('dc_exp_fold_seq')",
    "SELECT ln(1::numeric),ln(2::numeric),numeric_ln(3),ln('Infinity'::numeric),ln('NaN'::numeric)",
    "SELECT ln(0::numeric)",
    "SELECT ln((-1)::numeric)",
    "SELECT ln('-Infinity'::numeric)",
    "SELECT ln(0::float8)",
    "SELECT ln((-1)::float8)",
    "SELECT ln(2),ln('2'),ln(2::real),ln(2::float8),ln('Infinity'::float8),ln('NaN'::float8)",
    "SELECT ln(0.9::numeric),ln(1.1::numeric),ln(0.9001::numeric),ln(1.0999::numeric)",
    "SELECT ln('1.000000000000000000000000000000000000001'::numeric),ln('0.999999999999999999999999999999999999999'::numeric)",
    "SELECT ln('1e-1000'::numeric),ln('1e1000'::numeric)",
    "SELECT log(100::numeric),log10(1000::numeric),log(2::numeric,8::numeric),numeric_log(3,27)",
    "SELECT pg_catalog.numeric_abs('-Infinity'), pg_catalog.numeric_sqrt(NULL), pg_catalog.numeric_exp(0::smallint), pg_catalog.numeric_ln('NaN')",
    "SELECT pg_catalog.numeric_log(10)",
    "SELECT pg_catalog.numeric_ln(DISTINCT 'bad')",
    "CREATE TABLE dc_numeric_math_alias_default (a numeric DEFAULT numeric_abs(-1.2300), b numeric DEFAULT numeric_log(10,100))",
    "SELECT log(1::numeric,2::numeric)",
    "SELECT log(0::numeric,(-1)::numeric)",
    "SELECT log('Infinity'::numeric,'Infinity'::numeric),log('Infinity'::numeric,2::numeric),log(0.5::numeric,'Infinity'::numeric)",
    "SELECT log(1::numeric,'Infinity'::numeric)",
    "SELECT log(2::float8),log10(2::float8),log('NaN'::float8),log('Infinity'::float8)",
    f"SELECT ln('1.{'0' * 16382}1'::numeric),ln('0.{'9' * 16383}'::numeric)",
    f"SELECT log('1.{'0' * 1000}1'::numeric,2::numeric),log('1.{'0' * 1000}1'::numeric,'1.{'0' * 1002}1'::numeric)",
    "CREATE SEQUENCE dc_ln_fold_seq",
    "CREATE TABLE dc_ln_fold(a bigint DEFAULT nextval('dc_ln_fold_seq') + ln((-1)::numeric))",
    "INSERT INTO dc_ln_fold DEFAULT VALUES",
    "SELECT currval('dc_ln_fold_seq')",
    "SELECT 2^3^2, -2^2, 2*3^2,2^(-3),2.0^3,2::real^3::real",
    "SELECT 2^-1",
    "SELECT 2^+3",
    "SELECT 2^*3",
    "SELECT 2^^3",
    "SELECT 2^?3",
    "SELECT 2^`3",
    "SELECT 2^/*comment*/3",
    "SELECT 2 ^ -1, 2 ^ +3",
    "SELECT DISTINCT x^2 FROM (SELECT 2 AS x UNION ALL SELECT 3) t ORDER BY power(x,2)",
    "SELECT DISTINCT power(x,2) FROM (SELECT 2 AS x UNION ALL SELECT 3) t ORDER BY x^2",
    "SELECT power(2,3),pow(2::numeric,3::numeric),numeric_power(2,3),dpow(2,3)",
    "SELECT pg_catalog.dpow(2::numeric,'3'), pg_catalog.numeric_power(2::smallint,'3')",
    "SELECT pg_catalog.numeric_power(2::real,3)",
    "SELECT pg_catalog.dlog1(DISTINCT 'bad')",
    "CREATE ROLE pg_reserved_probe",
    "ALTER ROLE pg_reserved_probe LOGIN",
    "ALTER ROLE pg_read_all_stats LOGIN",
    "ALTER ROLE none LOGIN",
    "CREATE ROLE CURRENT_USER",
    "CREATE ROLE CURRENT_ROLE",
    "CREATE ROLE SESSION_USER",
    'ALTER ROLE "current_user" LOGIN',
    "ALTER ROLE CURRENT_USER LOGIN",
    "ALTER ROLE CURRENT_ROLE LOGIN",
    "ALTER ROLE SESSION_USER LOGIN",
    "DO $$BEGIN RAISE SQLSTATE '22023' USING MESSAGE = 'outer', DETAIL = 'detail', HINT = 'hint'; END$$",
    "DO $$BEGIN RAISE EXCEPTION 'value %', 7 USING DETAIL = 'detail'; END$$",
    "DO $$BEGIN RAISE USING MESSAGE = 'default state'; END$$",
    "DO $$BEGIN RAISE USING ERRCODE = 'unique_violation'; END$$",
    "DO $$BEGIN RAISE USING ERRCODE := '23505'; END$$",
    "DO $$BEGIN RAISE EXCEPTION 'value %', 7 USING ERRCODE = '23' || '505'; END$$",
    "DO $$BEGIN RAISE USING ERRCODE = '00000'; END$$",
    "DO $$BEGIN RAISE USING ERRCODE = '2350a'; END$$",
    "DO $$BEGIN RAISE SQLSTATE '22023' USING ERRCODE = '23505'; END$$",
    "DO $$DECLARE s text; BEGIN BEGIN RAISE USING ERRCODE = '23' || '505'; "
    "EXCEPTION WHEN unique_violation THEN GET STACKED DIAGNOSTICS s = RETURNED_SQLSTATE; "
    "IF s <> '23505' THEN RAISE 'lost SQLSTATE'; END IF; END; END$$",
    "DO $$BEGIN RAISE USING MESSAGE = 'null detail', DETAIL = NULL; END$$",
    "DO $$BEGIN RAISE USING HINT = 'first', HINT = 'second'; END$$",
    "DO $$BEGIN IF false THEN RAISE 'missing %'; END IF; END$$",
    "DO $$BEGIN IF false THEN RAISE 'literal %%', 1; END IF; END$$",
    "DO $$BEGIN IF false THEN RAISE 'literal %%%', 1; END IF; END$$",
    "DO $$DECLARE i integer := 0; total integer := 0; BEGIN "
    "WHILE i < 4 LOOP i := i + 1; CONTINUE WHEN i % 2 = 0; "
    "CONTINUE WHEN NULL; total := total + i; END LOOP; "
    "IF total <> 4 THEN RAISE 'unexpected total %', total; END IF; END$$",
    "DO $$DECLARE i integer := 0; j integer := 0; BEGIN LOOP i := i + 1; "
    "LOOP j := j + 1; IF j = 1 THEN CONTINUE; END IF; EXIT; END LOOP; EXIT; END LOOP; "
    "IF i <> 1 OR j <> 2 THEN RAISE 'continued wrong loop'; END IF; END$$",
    "DO $$BEGIN CONTINUE; END$$",
    "CREATE TABLE dc_loop_control (id integer)",
    "DO $$DECLARE i integer := 0; BEGIN LOOP i := i + 1; BEGIN "
    "EXECUTE 'INSERT INTO dc_loop_control VALUES ($1)' USING i; CONTINUE WHEN i < 3; EXIT; "
    "EXCEPTION WHEN OTHERS THEN RAISE 'unexpected handler'; END; END LOOP; END$$",
    "SELECT id FROM dc_loop_control ORDER BY id",
    "DO $$DECLARE i integer := 0; BEGIN BEGIN LOOP i := i + 1; BEGIN "
    "EXECUTE 'INSERT INTO dc_loop_control VALUES ($1)' USING i + 10; CONTINUE WHEN i < 3; EXIT; "
    "EXCEPTION WHEN OTHERS THEN RAISE 'unexpected inner handler'; END; END LOOP; "
    "RAISE 'rollback outer block'; EXCEPTION WHEN raise_exception THEN NULL; END; END$$",
    "SELECT id FROM dc_loop_control ORDER BY id",
    "DROP TABLE dc_loop_control",
    "CREATE TABLE dc_procedural_dml (id integer)",
    "DO $$DECLARE v integer := 7; BEGIN INSERT INTO dc_procedural_dml VALUES(v); "
    "IF NOT FOUND THEN RAISE 'insert did not set FOUND'; END IF; "
    "UPDATE dc_procedural_dml SET id = v + 1 WHERE id = v; "
    "IF NOT FOUND THEN RAISE 'update did not set FOUND'; END IF; "
    "DELETE FROM dc_procedural_dml WHERE id = v; "
    "IF FOUND THEN RAISE 'empty delete set FOUND'; END IF; END$$",
    "SELECT id FROM dc_procedural_dml",
    "DO $$BEGIN BEGIN INSERT INTO dc_procedural_dml VALUES (9); RAISE 'rollback'; "
    "EXCEPTION WHEN raise_exception THEN NULL; END; END$$",
    "SELECT id FROM dc_procedural_dml",
    "CREATE FUNCTION dc_stable_write() RETURNS integer LANGUAGE plpgsql STABLE AS "
    "$$BEGIN INSERT INTO dc_procedural_dml VALUES (99); RETURN 1; END$$",
    "SELECT dc_stable_write()",
    "DROP FUNCTION dc_stable_write()",
    "DO $$BEGIN INSERT INTO dc_procedural_dml VALUES (99) RETURNING id; END$$",
    "DO $$BEGIN DELETE FROM dc_procedural_dml WHERE id = 8; "
    "IF NOT FOUND THEN RAISE 'delete did not set FOUND'; END IF; END$$",
    "SELECT id FROM dc_procedural_dml",
    "CREATE FUNCTION dc_stable_reader() RETURNS integer LANGUAGE sql STABLE AS "
    "$$SELECT count(*)::integer FROM dc_procedural_dml$$",
    "CREATE FUNCTION dc_volatile_writer() RETURNS integer LANGUAGE plpgsql VOLATILE AS "
    "$$BEGIN INSERT INTO dc_procedural_dml VALUES (1); RETURN dc_stable_reader(); END$$",
    "SELECT (SELECT count(*) FROM dc_procedural_dml), dc_volatile_writer(), dc_volatile_writer()",
    "SELECT count(*) FROM dc_procedural_dml",
    "DROP FUNCTION dc_volatile_writer()",
    "DROP FUNCTION dc_stable_reader()",
    "DELETE FROM dc_procedural_dml",
    "DROP TABLE dc_procedural_dml",
    "CREATE FUNCTION dc_literal_target(integer) RETURNS integer LANGUAGE sql AS 'SELECT $1'",
    "CREATE VIEW dc_literal_view AS SELECT 'dc_literal_target(integer)'::regprocedure AS n",
    "CREATE FUNCTION dc_literal_default(n regproc DEFAULT 'dc_literal_target'::regproc) "
    "RETURNS boolean LANGUAGE sql AS 'SELECT $1 = ''dc_literal_target''::regproc'",
    "SELECT n = 'dc_literal_target(integer)'::regprocedure FROM dc_literal_view",
    "SELECT dc_literal_default()",
    "CREATE OR REPLACE FUNCTION dc_literal_target(integer) RETURNS integer LANGUAGE sql AS 'SELECT $1 + 1'",
    "DROP FUNCTION dc_literal_target(integer)",
    "DROP FUNCTION dc_literal_target(integer) CASCADE",
    "SELECT n FROM dc_literal_view",
    "SELECT dc_literal_default()",
    "CREATE TABLE dc_procedural_returning (id integer)",
    "DO $$DECLARE a bigint; b integer; BEGIN "
    "INSERT INTO dc_procedural_returning VALUES (7) RETURNING id, id + 1 INTO STRICT a, b; "
    "IF NOT FOUND OR a <> 7 OR b <> 8 THEN RAISE 'bad returning row'; END IF; "
    "UPDATE dc_procedural_returning SET id = id + 1 RETURNING id INTO a; "
    "IF NOT FOUND OR a <> 8 THEN RAISE 'bad update return'; END IF; "
    "DELETE FROM dc_procedural_returning WHERE id = 7 RETURNING id INTO a; "
    "IF FOUND OR a IS NOT NULL THEN RAISE 'bad empty result'; END IF; "
    "BEGIN DELETE FROM dc_procedural_returning WHERE id = 7 RETURNING id INTO STRICT a; "
    "RAISE 'expected strict error'; EXCEPTION WHEN no_data_found THEN NULL; END; END$$",
    "DO $$DECLARE a integer; BEGIN BEGIN "
    "INSERT INTO dc_procedural_returning VALUES (9), (10) RETURNING id INTO a; "
    "RAISE 'expected multiple row error'; EXCEPTION WHEN too_many_rows THEN NULL; END; END$$",
    "SELECT id FROM dc_procedural_returning ORDER BY id",
    "DO $$DECLARE a integer; BEGIN "
    "EXECUTE 'INSERT INTO dc_procedural_returning VALUES ($1), ($2) RETURNING id' INTO a USING 11, 12; "
    "IF FOUND OR a IS DISTINCT FROM 11 THEN RAISE 'bad dynamic returning row'; END IF; "
    "PERFORM 1; EXECUTE 'DELETE FROM dc_procedural_returning WHERE id = 99 RETURNING id' INTO a; "
    "IF NOT FOUND OR a IS NOT NULL THEN RAISE 'bad dynamic empty result'; END IF; END$$",
    "DO $$DECLARE a integer; BEGIN BEGIN "
    "EXECUTE 'INSERT INTO dc_procedural_returning VALUES (13), (14) RETURNING id' INTO STRICT a; "
    "RAISE 'expected multiple row error'; EXCEPTION WHEN too_many_rows THEN NULL; END; END$$",
    "DO $$DECLARE a integer; BEGIN "
    "EXECUTE 'DELETE FROM dc_procedural_returning WHERE id = 99 RETURNING id' INTO STRICT a; END$$",
    "DO $$DECLARE a integer; BEGIN EXECUTE 'INSERT INTO dc_procedural_returning VALUES (15)' INTO a; END$$",
    "SELECT id FROM dc_procedural_returning ORDER BY id",
    "CREATE SEQUENCE dc_invalid_destination_sequence",
    "DO $$DECLARE a integer; BEGIN BEGIN "
    "EXECUTE 'INSERT INTO dc_procedural_returning VALUES (nextval(''dc_invalid_destination_sequence''))' INTO a; "
    "RAISE 'expected INTO error'; EXCEPTION WHEN SQLSTATE '42601' THEN "
    "IF FOUND OR currval('dc_invalid_destination_sequence') <> 1 THEN RAISE 'bad dynamic effects'; END IF; "
    "END; END$$",
    "DO $$BEGIN BEGIN INSERT INTO dc_procedural_returning "
    "VALUES (nextval('dc_invalid_destination_sequence')) RETURNING id; "
    "RAISE 'expected destination error'; EXCEPTION WHEN SQLSTATE '42601' THEN "
    "IF NOT FOUND OR currval('dc_invalid_destination_sequence') <> 2 THEN RAISE 'bad static effects'; END IF; "
    "END; END$$",
    "SELECT id FROM dc_procedural_returning ORDER BY id",
    "DROP SEQUENCE dc_invalid_destination_sequence",
    "DROP TABLE dc_procedural_returning",
    "CREATE TABLE dc_returning_retention (id integer)",
    "CREATE SEQUENCE dc_returning_retention_seq",
    "SET work_mem = '64kB'",
    "DO $$DECLARE n bigint; BEGIN "
    "EXECUTE 'INSERT INTO dc_returning_retention SELECT generate_series(1, 4096) "
    "RETURNING nextval(''dc_returning_retention_seq'')' INTO n; "
    "IF n IS DISTINCT FROM 1 THEN RAISE 'wrong retained row'; END IF; END$$",
    "SELECT count(*), currval('dc_returning_retention_seq') FROM dc_returning_retention",
    "RESET work_mem",
    "DROP TABLE dc_returning_retention",
    "DROP SEQUENCE dc_returning_retention_seq",
    "SELECT trim(' x '), trim(LEADING FROM ' x '), trim(TRAILING FROM ' x '), "
    "trim(BOTH 'é' FROM 'éabcé'), trim(TRAILING ';' FROM 'end;;'), "
    "trim(FROM ' x '), trim('ábá', 'á'), trim('x',''), trim(NULL::text)",
    "SELECT trim(BOTH '\\x00ff'::bytea FROM '\\x00ff1200ff'::bytea), "
    "ltrim('\\x00ff1200ff'::bytea, '\\x00ff'::bytea), "
    "rtrim('\\x00ff1200ff'::bytea, '\\x00ff'::bytea)",
    "SELECT oid, prosrc, obj_description(oid, 'pg_proc') FROM pg_catalog.pg_proc "
    "WHERE proname IN ('btrim', 'ltrim', 'rtrim') ORDER BY oid",
    "CREATE FUNCTION public.btrim(text) RETURNS text LANGUAGE sql AS 'SELECT ''stored''::text'",
    "SET search_path TO public, pg_catalog",
    "SELECT btrim(' x '), trim(' x '), trim(\"leading\") "
    "FROM (VALUES (' y ')) AS inputs(\"leading\")",
    "RESET search_path",
    "DROP FUNCTION public.btrim(text)",
    "SELECT NULLIF(1, 1), NULLIF(1, NULL), NULLIF(NULL, 1), NULLIF('a', 'b'), "
    "NULLIF(1, 2::numeric), NULLIF(1::real, 2::double precision), "
    "NULLIF(16777216::real, 16777217::integer), NULLIF(1::real, 2::numeric), "
    "NULLIF(date '2024-01-01', timestamp '2024-01-02 00:00:00'), "
    "NULLIF('one'::varchar(4), 'two'::varchar(4))",
    "CREATE SEQUENCE dc_nullif_once",
    "SELECT NULLIF(nextval('dc_nullif_once'), nextval('dc_nullif_once'))",
    "SELECT currval('dc_nullif_once')",
    "DROP SEQUENCE dc_nullif_once",
    "CREATE TABLE dc_nullif_default (i integer DEFAULT NULLIF(1, 2))",
    "INSERT INTO dc_nullif_default DEFAULT VALUES RETURNING i",
    "ALTER TABLE dc_nullif_default ADD COLUMN j integer DEFAULT NULLIF(2, 1)",
    "SELECT j, NULLIF(i, 0)::integer FROM dc_nullif_default",
    "SELECT NULLIF(i, 0), NULLIF(i, 1) FROM dc_nullif_default",
    "CREATE UNIQUE INDEX dc_nullif_index ON dc_nullif_default ((NULLIF(i, 0)))",
    "INSERT INTO dc_nullif_default VALUES (0), (0)",
    "INSERT INTO dc_nullif_default VALUES (1)",
    "DROP TABLE dc_nullif_default",
    "CREATE TABLE dc_nullif_temporal (d date, ts timestamptz)",
    "CREATE INDEX dc_nullif_temporal_index ON dc_nullif_temporal ((NULLIF(d, ts)))",
    "DROP TABLE dc_nullif_temporal",
    "CREATE VIEW dc_xid_expr AS SELECT NULLIF('4294967295'::xid, -1) AS matched, "
    "NULLIF('42'::xid, -1) AS survivor",
    "SELECT * FROM dc_xid_expr",
    "DROP VIEW dc_xid_expr",
    "SELECT overlay('a世界z' PLACING '🐘' FROM 2), "
    "overlay('abc' PLACING 'X' FROM 2 FOR -1), "
    "overlay('abc' PLACING 'X' FROM 8 FOR 2), "
    "overlay('abc' PLACING '' FROM 2 FOR 1), "
    "overlay(NULL::text PLACING 'X' FROM 1)",
    "SELECT overlay('\\x000102'::bytea PLACING '\\xff'::bytea FROM 2), "
    "pg_catalog.overlay('\\x000102'::bytea, '\\xff'::bytea, 2, 0)",
    "SELECT overlay(B'0110' PLACING B'10' FROM 2), "
    "overlay(B'0110' PLACING B'10' FROM 2 FOR 0)",
    "SELECT overlay('abc' PLACING 'X' FROM 0)",
    "SELECT overlay('abc' PLACING 'X' FROM 2147483647)",
    "SELECT oid, proargtypes::text, prosrc, obj_description(oid, 'pg_proc') "
    "FROM pg_catalog.pg_proc WHERE proname = 'overlay' ORDER BY oid",
    "CREATE FUNCTION public.overlay(text,text,integer) RETURNS text "
    "LANGUAGE sql AS 'SELECT ''stored''::text'",
    "SET search_path TO public, pg_catalog",
    "SELECT overlay('abc', 'X', 2), overlay('abc' PLACING 'X' FROM 2)",
    "RESET search_path",
    "DROP FUNCTION public.overlay(text,text,integer)",
    "CREATE SEQUENCE dc_raise_values",
    "DO $$BEGIN RAISE 'escaped %%: %, %, %', nextval('dc_raise_values'), NULL, "
    "nextval('dc_raise_values'); END$$",
    "SELECT currval('dc_raise_values')",
    "DROP SEQUENCE dc_raise_values",
    "CREATE FUNCTION dc_invalid_raise() RETURNS integer LANGUAGE plpgsql AS "
    "$$BEGIN IF false THEN RAISE 'missing %'; END IF; RETURN 1; END$$",
    "DO $$DECLARE d text; h text; BEGIN BEGIN RAISE EXCEPTION 'value' USING DETAIL = 'd', HINT = 'h'; "
    "EXCEPTION WHEN raise_exception THEN GET STACKED DIAGNOSTICS d = PG_EXCEPTION_DETAIL, h = PG_EXCEPTION_HINT; "
    "IF d <> 'd' OR h <> 'h' THEN RAISE 'lost diagnostics'; END IF; END; END$$",
    "SELECT oid,proname,proargtypes,prorettype,prosrc,provolatile,proparallel,proisstrict,"
    "pg_function_is_visible(oid),obj_description(oid,'pg_proc') "
    "FROM pg_catalog.pg_proc "
    "WHERE oid IN (720,721,722,723,724,870,1317,1369,1374,1381,2010,2963,3032,3033,3412) ORDER BY oid",
    "SELECT oid,proname,proargtypes,prorettype,prosrc,provolatile,proparallel,proisstrict,"
    "proretset,prorows,pg_get_function_arguments(oid),pg_get_function_result(oid),"
    "pg_function_is_visible(oid),obj_description(oid,'pg_proc') "
    "FROM pg_catalog.pg_proc "
    "WHERE oid IN (376,384,394,395,1066,1067,1068,1069,1387,1643,1716,2091,2092,2176,2331,2507,2508,2509,3259,3260) "
    "ORDER BY oid",
    "SELECT generate_series(1.0,1.201,0.100)",
    "SELECT n FROM generate_series(1.00,-0.4,-0.5) AS n",
    "SELECT generate_series(1,2.5)",
    "SELECT generate_series(1.0,2.0,-1.0)",
    "SELECT generate_series(NULL::numeric,2.0,0.0)",
    "SELECT generate_series('NaN'::numeric,2.0)",
    "SELECT generate_series(1.0,'Infinity'::numeric)",
    "SELECT generate_series(1.0,2.0,'-Infinity'::numeric)",
    "SELECT generate_series(1.0,2.0,0.0)",
    "SELECT oid,typname,typlen,typalign,typstorage,typcollation,format_type(oid,NULL),"
    "obj_description(oid,'pg_type'),"
    "pg_type_is_visible(oid) FROM pg_catalog.pg_type WHERE oid IN (2277,2283) ORDER BY oid",
    "CREATE TABLE dc_float_alias_default (a real DEFAULT float4abs('-0'), b float8 DEFAULT dpow(2,3), c numeric DEFAULT numeric_power(2,3))",
    "SELECT power(0::numeric,0::numeric),power(2.00::numeric,0.0::numeric),power((-2)::numeric,3::numeric),power((-2)::numeric,4::numeric)",
    "SELECT power(2::numeric,(-3)::numeric),power(9::numeric,0.5::numeric),power(0::numeric,0.5::numeric)",
    "SELECT power(0::numeric,(-1)::numeric)",
    "SELECT power((-2)::numeric,0.5::numeric)",
    "SELECT power('NaN'::numeric,0),power(1::numeric,'NaN'::numeric),power('NaN'::numeric,2)",
    "SELECT power((-1)::numeric,'Infinity'::numeric),power(0.5::numeric,'Infinity'::numeric),power(2::numeric,'-Infinity'::numeric)",
    "SELECT power('-Infinity'::numeric,3),power('-Infinity'::numeric,4),power('-Infinity'::numeric,-3)",
    "SELECT power('-Infinity'::numeric,0.5::numeric)",
    "SELECT power(1::numeric,2147483648::numeric),power((-1)::numeric,2147483649::numeric),power(2::numeric,2147483648::numeric)",
    "SELECT power(2::numeric,-2147483648::numeric),power(2::numeric,10000::numeric)",
    "SELECT power('NaN'::float8,0::float8),power(1::float8,'NaN'::float8),power('-Infinity'::float8,-3::float8)",
    "SELECT power(0::float8,(-1)::float8)",
    "SELECT power((-2)::float8,0.5::float8)",
    *(f"SELECT power('{base}.125'::numeric,'{exponent}'::numeric)" for base in range(1, 12) for exponent in (-7,-2,0,1,2,3,7)),
    *(f"SELECT power('{base}.12345'::numeric,'{exponent}.25'::numeric)" for base in range(1, 12) for exponent in (-7,-2,0,1,2,7)),
    *(f"SELECT power('{base}'::numeric,{exponent}::numeric)" for base in ('0.0001','0.001','0.01','0.1','1','10','100','1000','10000','1.0000','100.0100') for exponent in (-5,-1,0,1,2,3,5)),
    "SELECT power(2::numeric,'3'),power('2',3::numeric),power(2::float8,3::numeric),power(NULL::numeric,2),power(2,NULL)",
    "SELECT power('1.00000000000000000000000000000000001'::numeric,2147483648::numeric),power(2::numeric,'1e-1000'::numeric)",
    "SELECT power('1e-1000'::numeric,0.5::numeric),power('1e1000'::numeric,0.5::numeric)",
    "CREATE SEQUENCE dc_power_fold_seq",
    "CREATE TABLE dc_power_fold(a bigint DEFAULT nextval('dc_power_fold_seq') + power(0::numeric,-1::numeric))",
    "INSERT INTO dc_power_fold DEFAULT VALUES",
    "SELECT currval('dc_power_fold_seq')",
    "SELECT scale(1.2300::numeric),min_scale(1.2300::numeric),trim_scale(1.2300::numeric)",
    "SELECT scale(0.0000::numeric),min_scale(0.0000::numeric),trim_scale(0.0000::numeric)",
    "SELECT scale('NaN'::numeric),min_scale('Infinity'::numeric),trim_scale('-Infinity'::numeric)",
    "SELECT scale(1),min_scale('1.200'),trim_scale('001.200'),scale(NULL::numeric)",
    "SELECT pg_catalog.min_scale(DISTINCT 'bad')",
    "SELECT pg_catalog.factorial('bad' ORDER BY 1)",
    "SELECT scale(1::float8)",
    "SELECT div(7::numeric,2::numeric),div((-7)::numeric,2::numeric),numeric_div_trunc(7,2),mod((-7),3)",
    "SELECT mod(1::smallint,2::smallint),mod(5::bigint,3::integer),mod(5::integer,2::smallint)",
    "SELECT pg_catalog.mod(7::smallint,'3'), pg_catalog.gcd(24::integer,'18'), pg_catalog.lcm(21::bigint,'6')",
    "CREATE TABLE dc_arithmetic_registry_default (v smallint DEFAULT mod(7::smallint,'3'), w numeric DEFAULT numeric_div_trunc(7,2))",
    "SELECT mod('7','3')",
    "SELECT mod('7',3),mod(7,'3'),mod(7.50::numeric,2),numeric_mod(7.50,2)",
    "SELECT numeric_add(1.20,2),numeric_sub(1,2),numeric_mul(1.20,2),numeric_div(1,2)",
    "SELECT numeric_eq('NaN','NaN'),numeric_ne(1,2),numeric_gt('Infinity',1),numeric_ge(1,1),numeric_lt('-Infinity','NaN'),numeric_le(1,1),numeric_cmp('NaN','Infinity')",
    "SELECT numeric_inc(1.20),numeric_inc('Infinity'),numeric_uminus('-Infinity'),numeric_uplus(1.00)",
    "SELECT numeric_smaller(1.0,1.000),numeric_larger(1.0,1.000),numeric_smaller('NaN','Infinity'),numeric_larger('-Infinity',0)",
    "SELECT numeric_eq(NULL,1),numeric_cmp(1,NULL),numeric_inc(NULL),numeric_smaller(NULL,1),numeric_uminus(NULL)",
    "SELECT numeric_eq(1::float8,1),numeric_inc(1::float8)",
    "SELECT pg_catalog.numeric_cmp('NaN'::numeric, 'Infinity'), pg_catalog.numeric_larger(1.0,1.000)",
    "SELECT pg_catalog.numeric_eq(DISTINCT 'bad', 1)",
    "CREATE TABLE dc_numeric_helper_default (v numeric DEFAULT numeric_smaller(1.0,1.000))",
    # PostgreSQL numeric.sql division and carry/borrow regression cases.
    "SELECT 999999999999999999999::numeric/1000000000000000000000,div(999999999999999999999::numeric,1000000000000000000000),mod(999999999999999999999::numeric,1000000000000000000000)",
    "SELECT div(-9999999999999999999999::numeric,1000000000000000000000),mod(-9999999999999999999999::numeric,1000000000000000000000),div(-9999999999999999999999::numeric,1000000000000000000000)*1000000000000000000000+mod(-9999999999999999999999::numeric,1000000000000000000000)",
    "SELECT 12345678901234567890::numeric/123,div(12345678901234567890::numeric,123),mod(12345678901234567890::numeric,123)",
    "SELECT 9999.9999::numeric+0.0001::numeric,10000.0000::numeric-0.0001::numeric,9999.9999::numeric*9999.9999::numeric",
    *(f"SELECT {a}::numeric/{b}::numeric,div({a}::numeric,{b}::numeric),mod({a}::numeric,{b}::numeric),div({a}::numeric,{b}::numeric)*{b}::numeric+mod({a}::numeric,{b}::numeric)" for a in ('-10000.0001','0.00001','9999.9999') for b in ('-0.003','3.00','10000.0000')),
    "SELECT div('NaN'::numeric,0),div('Infinity'::numeric,'Infinity'::numeric),div(2::numeric,'Infinity'::numeric)",
    "SELECT mod('NaN'::numeric,0),mod(1.230::numeric,'Infinity'::numeric),mod('Infinity'::numeric,2)",
    "SELECT div('Infinity'::numeric,0)",
    "SELECT mod('Infinity'::numeric,0)",
    "SELECT numeric_div(NULL::numeric,0::numeric),div(NULL::numeric,0::numeric)",
    "SELECT mod(1::float8,2::float8)",
    "CREATE SEQUENCE dc_div_fold_seq",
    "CREATE TABLE dc_div_fold(a bigint DEFAULT nextval('dc_div_fold_seq') + div(1::numeric,0::numeric))",
    "INSERT INTO dc_div_fold DEFAULT VALUES",
    "SELECT currval('dc_div_fold_seq')",
    "SELECT gcd(24,18),lcm(-24,18),gcd(1.20::numeric,0.45::numeric),lcm(1.20::numeric,0.45::numeric)",
    "SELECT gcd(0.000::numeric,0::numeric),lcm(0.000::numeric,2::numeric),gcd('Infinity'::numeric,0),lcm('NaN'::numeric,0)",
    "SELECT gcd((-2147483648)::integer,0)",
    "SELECT gcd((-2147483648)::integer,-1),lcm((-2147483648)::integer,0)",
    "SELECT lcm((-2147483648)::integer,1)",
    "SELECT gcd((-9223372036854775808)::bigint,0)",
    "SELECT gcd(2::smallint,3::smallint)",
    "SELECT gcd(2::smallint,'3')",
    "SELECT lcm(2::bigint,3::integer),gcd('2',3),gcd(NULL::integer,2)",
    "SELECT gcd('2','3')",
    "SELECT factorial(0),factorial(1),factorial(10),factorial(20::bigint),factorial(NULL::bigint)",
    "SELECT factorial(-1)",
    "SELECT factorial(32178)",
    "SELECT length(factorial(32177)::text)",
    "SELECT factorial(1.0::numeric)",
    *(f"SELECT gcd('{a}.25'::numeric,'{b}.125'::numeric),lcm('{a}.25'::numeric,'{b}.125'::numeric)" for a in range(-4,5) for b in (-3,0,4)),
    "WITH q AS (SELECT mod(15,4) AS n) SELECT n FROM q",
    "SELECT scale('1.00000000000000000000'::numeric),min_scale('1.00000000000000000000'::numeric),trim_scale('1.00000000000000000000'::numeric)",
    f"SELECT min_scale('1.{'0' * 16383}'::numeric),trim_scale('1.{'0' * 16383}'::numeric)",
    "CREATE TABLE dc_power_expr (a numeric DEFAULT 2::numeric^3::numeric CHECK(a<3::numeric^2::numeric))",
    "INSERT INTO dc_power_expr DEFAULT VALUES RETURNING a",
    "INSERT INTO dc_power_expr VALUES(10)",
    "SELECT length((10::numeric^131071::numeric)::text)",
    "SELECT 10::numeric^131072::numeric",
    f"SELECT power('1.{'0' * 399}1'::numeric,0.5::numeric),power('0.{'9' * 400}'::numeric,2147483648::numeric)",
    *(f"SELECT power('{base}'::float8,'{exponent}'::float8)" for base in ('-Infinity','-10','-1','-0','0','0.01','1','2','Infinity','NaN') for exponent in ('-Infinity','-3','-0.5','0','0.5','3','Infinity','NaN')),
    *(f"SELECT ln('{i}.{(i * 7919) % 1000000:06d}'::numeric)" for i in range(1, 31)),
    *(f"SELECT exp('{sign}{i}.{(i * 7919) % 1000000:06d}'::numeric)"
      for sign in ('', '-') for i in range(0, 25)),
    "SELECT length((('1e131071'::numeric)*10)::text)",
    "SELECT length((('1e-10000'::numeric)*('1e-10000'::numeric))::text)",
    "CREATE TABLE dc_named(a int CONSTRAINT named_pk PRIMARY KEY, b int CONSTRAINT named_u UNIQUE, CONSTRAINT named_check CHECK(a>0))",
    "ALTER TABLE dc_named RENAME CONSTRAINT named_pk TO named_check",
    "ALTER TABLE dc_named RENAME CONSTRAINT named_check TO named_u",
    "ALTER TABLE dc_named ADD CONSTRAINT named_check UNIQUE(b)",
    "CREATE UNIQUE INDEX dc_standalone ON dc_named(b)",
    "ALTER TABLE dc_named ADD CONSTRAINT named_check UNIQUE USING INDEX dc_standalone",
    "ALTER TABLE dc_named ADD CONSTRAINT dc_standalone CHECK(b>0)",
    "CREATE TABLE dc_duplicate_unique(a int, UNIQUE(a,a))",
    "CREATE TABLE dc_duplicate_primary(a int, PRIMARY KEY(a,a))",
    "CREATE TABLE dc_duplicate_unique(a int, b int)",
    "ALTER TABLE dc_duplicate_unique ADD UNIQUE(a,b,a)",
    "ALTER TABLE dc_duplicate_unique ADD PRIMARY KEY(a,b,a)",
    "CREATE UNIQUE INDEX dc_repeated_key ON dc_duplicate_unique(a,a)",
    "ALTER TABLE dc_duplicate_unique ADD CONSTRAINT dc_attach_unique UNIQUE USING INDEX dc_repeated_key",
    "ALTER TABLE dc_duplicate_unique ADD CONSTRAINT dc_attach_primary PRIMARY KEY USING INDEX dc_repeated_key",
    "ALTER TABLE dc_duplicate_unique ADD CONSTRAINT dc_original_primary PRIMARY KEY(b)",
    "ALTER TABLE dc_duplicate_unique DROP CONSTRAINT dc_original_primary, ADD PRIMARY KEY USING INDEX dc_repeated_key",
    "INSERT INTO dc_duplicate_unique VALUES(1,1)",
    "INSERT INTO dc_duplicate_unique VALUES(2,1)",
    "DROP INDEX dc_repeated_key",
    "CREATE TABLE dc_qualified(a int CHECK(other.a>0))",
    "CREATE TABLE dc_validqual(a int CHECK(dc_validqual.a>0))",
    "SELECT sum('1.0'::numeric),sum('1.00'::numeric),min('1.0'::numeric),min('1.00'::numeric)",
    "SELECT DISTINCT '1.0'::numeric ORDER BY '1.00'::numeric",
    "CREATE TABLE dc_decimal(a int DEFAULT '1.5'::numeric CHECK(a<'4.25'::numeric))",
    "CREATE TABLE dc_signed_scale(v numeric(2,-3) DEFAULT 1450::numeric(3,-2))",
    "INSERT INTO dc_signed_scale DEFAULT VALUES RETURNING v",
    "CREATE TABLE dc_interval_range(v interval hour to minute DEFAULT "
    "'1 hour 2 minutes 3.123 seconds'::pg_catalog.interval(3072,2))",
    "INSERT INTO dc_interval_range DEFAULT VALUES RETURNING v",
    "INSERT INTO dc_decimal DEFAULT VALUES RETURNING *",
    "ALTER TABLE dc_decimal ADD CONSTRAINT decimal_later CHECK(a>'0.50'::numeric) NOT VALID",
    "INSERT INTO dc_decimal VALUES(5)",
    "CREATE SEQUENCE dc_order_seq",
    "CREATE TABLE dc_order(a int NOT NULL,CONSTRAINT z_last CHECK(nextval('dc_order_seq')>0),CONSTRAINT a_first CHECK(a>0))",
    "INSERT INTO dc_order VALUES(-1)",
    "SELECT currval('dc_order_seq')",
    "INSERT INTO dc_order VALUES(NULL)",
    "SELECT currval('dc_order_seq')",
    "INSERT INTO dc_order VALUES(1)",
    "SELECT currval('dc_order_seq')",
    "ALTER TABLE dc_order ADD CONSTRAINT volatile_validation CHECK(nextval('dc_order_seq')>0)",
    "SELECT currval('dc_order_seq')",
    "CREATE TABLE dc_default_notnull(a int DEFAULT 4 NOT NULL,b int DEFAULT 5 CHECK(b>0))",
    "INSERT INTO dc_default_notnull DEFAULT VALUES RETURNING *",
    "CREATE TABLE dc_bad_default_in(a int DEFAULT 1 IN (1,2))",
    "SELECT min('x'::name),max('x'::name),min('1'::oid),max('1'::oid)",
    "SELECT min(x),max(x) FROM (SELECT '1.0'::numeric AS x UNION ALL SELECT '1.00'::numeric) d",
    "SELECT '0e200001'::numeric",
    "SELECT '\v1\v'::numeric",
    "SELECT length(avg(x)::text) FROM (SELECT '9e131071'::numeric AS x UNION ALL SELECT '9e131071'::numeric) d",
    "SELECT length(sum(x)::text) FROM (SELECT '9e131071'::numeric AS x UNION ALL SELECT '9e131071'::numeric) d",
    "CREATE TABLE dc_fold(id int DEFAULT nextval('dc_seq'),v varchar(3) DEFAULT 'long')",
    "INSERT INTO dc_fold DEFAULT VALUES",
    "INSERT INTO dc_fold(id) SELECT 2 WHERE false",
    "UPDATE dc_fold SET v=DEFAULT WHERE false",
    "INSERT INTO dc_fold(v) VALUES(NULL) RETURNING *",
    "ALTER TABLE dc_fold ALTER v SET DEFAULT 'ok'",
    "CREATE TABLE dc_math(v int DEFAULT (nextval('dc_seq')+1/0))",
    "INSERT INTO dc_math DEFAULT VALUES",
    "INSERT INTO dc_math SELECT 1 WHERE false",
    "ALTER TABLE dc_math ALTER v SET DEFAULT CASE WHEN false THEN 1/0 ELSE 7 END",
    "INSERT INTO dc_math DEFAULT VALUES RETURNING *",
    "ALTER TABLE dc_math ALTER v SET DEFAULT CASE WHEN nextval('dc_seq')>0 THEN 7 ELSE 1/0 END",
    "INSERT INTO dc_math DEFAULT VALUES",
    "ALTER TABLE dc_math ALTER v SET DEFAULT COALESCE(7,1/0)",
    "INSERT INTO dc_math DEFAULT VALUES RETURNING *",
    "ALTER TABLE dc_math ALTER v SET DEFAULT CASE WHEN nextval('dc_seq')>0 AND false THEN 9 ELSE 7 END",
    "INSERT INTO dc_math DEFAULT VALUES RETURNING *",
    "SELECT currval('dc_seq')",
    "ALTER TABLE dc_math ALTER v SET DEFAULT length(substr(NULL,nextval('dc_seq')::int))",
    "INSERT INTO dc_math DEFAULT VALUES RETURNING *",
    "SELECT currval('dc_seq')",
    "INSERT INTO dc_rows(id) VALUES(1) ON CONFLICT(id) DO UPDATE SET label=DEFAULT WHERE false",
    "CREATE TABLE dc_plan_order(a int PRIMARY KEY DEFAULT 1/0,b varchar(1) DEFAULT 'long')",
    "INSERT INTO dc_plan_order(a) VALUES(1) ON CONFLICT(a) DO UPDATE SET a=DEFAULT",
    "INSERT INTO dc_plan_order(a,b) VALUES(1,DEFAULT),(2,DEFAULT) ON CONFLICT(a) DO UPDATE SET a=DEFAULT",
    "CREATE TABLE dc_strict(a int DEFAULT nextval('dc_seq'),b varchar(1) DEFAULT COALESCE(NULL::text || nextval('dc_seq')::text,'long'))",
    "INSERT INTO dc_strict DEFAULT VALUES",
    "ALTER TABLE dc_strict ALTER b SET DEFAULT (NULL::text || (1/0)::text)",
    "INSERT INTO dc_strict DEFAULT VALUES",
    "ALTER TABLE dc_strict ALTER b SET DEFAULT 'ok'",
    "CREATE TABLE dc_nullseq(a int DEFAULT setval('dc_seq',NULL::bigint),b int DEFAULT nextval(NULL))",
    "INSERT INTO dc_nullseq DEFAULT VALUES RETURNING *",
    "SELECT currval('dc_seq')",
    "CREATE TABLE dc_value_order(a int DEFAULT 1/0,b varchar(1) DEFAULT 'long')",
    "INSERT INTO dc_value_order(b,a) VALUES(DEFAULT,DEFAULT)",
    "INSERT INTO dc_value_order(b,a) VALUES(DEFAULT,DEFAULT),(DEFAULT,DEFAULT)",
    "INSERT INTO dc_value_order(b) VALUES(DEFAULT),(DEFAULT)",
    "INSERT INTO dc_value_order(a) VALUES(DEFAULT),(DEFAULT)",
    "CREATE TABLE dc_array_fold(a int DEFAULT nextval('dc_seq'),b varchar(1) DEFAULT COALESCE(array_length(NULL::text[],nextval('dc_seq')::int)::text,'long'))",
    "INSERT INTO dc_array_fold DEFAULT VALUES",
    "CREATE TABLE dc_admin_fold(a int DEFAULT (pg_cancel_backend(NULL::int))::int)",
    "INSERT INTO dc_admin_fold DEFAULT VALUES RETURNING *",
    "CREATE TABLE dc_checknull(a int CHECK(setval('dc_seq',NULL::bigint)>0))",
    "INSERT INTO dc_checknull VALUES(1)",
    "SELECT .5,1.,1_0.2_0e-1,-0.00,1.5+2,1.5::integer",
    # Quoted input exercises numeric_in rather than the SQL numeric lexer.
    *(f"SELECT '{value}'::numeric" for value in ('12_000.123_456', '23_000_000_000e-1_0', '.000_000_000_123e+1_1', '0b10001110111100111100001001010', '-0B_1010_1011', '+0o112402761777', '-0x0000000deadbeef', '0X_30b1_F33a')),
    *(f"SELECT '{value}'::numeric" for value in ('_123', '123_', '12__34', '123_.456', '123._456', '1.2e_34', '1.2e34_', '0b1112', '0o12345678', '0x1eg', '0x12.34', '0x__1234', '0x1234_', '0x12__34')),
    f"SELECT length(('0x{'f' * 108853}'::numeric)::text)",
    f"SELECT '0x{'f' * 110000}g'::numeric",
    "SELECT 1.245::numeric(5,2),(-1.245)::numeric(5,2),1500::numeric(2,-3),0.00123::numeric(2,4)",
    "SELECT 9.995::numeric(3,2)",
    "SELECT 99500::numeric(2,-3)",
    "SELECT 0.00999::numeric(2,4)",
    "CREATE TABLE dc_numeric(id int PRIMARY KEY,n numeric(6,2) DEFAULT 1.25 UNIQUE)",
    "INSERT INTO dc_numeric(id,n) VALUES(1,2.345),(2,-1.1),(3,10) RETURNING *",
    "INSERT INTO dc_numeric(id) VALUES(4) RETURNING *",
    "UPDATE dc_numeric SET n=8.765 WHERE id=4 RETURNING *",
    "INSERT INTO dc_numeric VALUES(5,2.350)",
    "SELECT n FROM dc_numeric WHERE n=2.350",
    "CREATE TABLE dc_numeric_raw(n numeric)",
    "INSERT INTO dc_numeric_raw VALUES(1.00),(1.0),(2.50)",
    "ANALYZE dc_numeric_raw",
    "CREATE INDEX dc_numeric_raw_idx ON dc_numeric_raw(n)",
    "SELECT n,count(*) FROM dc_numeric_raw GROUP BY n ORDER BY n",
    "SELECT 'NaN'::numeric, 'inf'::numeric, '-Infinity'::numeric",
    "SELECT '+NaN'::numeric",
    "SELECT 'Infinity'::numeric(2)",
    "SELECT 'NaN'::numeric(2)",
    "SELECT 'NaN'::numeric/0, 'NaN'::numeric%0, 'Infinity'::numeric-'Infinity'::numeric",
    "SELECT 1.230/'Infinity'::numeric,1.230%'Infinity'::numeric,'Infinity'::numeric*0",
    "SELECT '-Infinity'::numeric<0,'Infinity'::numeric<'NaN'::numeric,'NaN'::numeric='NaN'::numeric",
    "SELECT 'Infinity'::numeric/0",
    "SELECT 'NaN'::numeric::integer",
    "CREATE TABLE dc_numeric_special(n numeric UNIQUE)",
    "INSERT INTO dc_numeric_special VALUES('-Infinity'),(0),('Infinity'),('NaN')",
    "INSERT INTO dc_numeric_special VALUES('NaN')",
    "SELECT n FROM dc_numeric_special ORDER BY n",
    "SELECT min(n),max(n),sum(n),avg(n) FROM dc_numeric_special",
    "CREATE TABLE dc_smallint(id int PRIMARY KEY,n smallint UNIQUE)",
    "INSERT INTO dc_smallint VALUES(1,-32768),(2,32767),(3,0) RETURNING *",
    "INSERT INTO dc_smallint VALUES(4,32768)",
    "INSERT INTO dc_smallint VALUES(4,0)",
    "SELECT n FROM dc_smallint WHERE n=32767",
    "UPDATE dc_smallint SET n=-1 WHERE id=3 RETURNING *",
    "SELECT sum(n),avg(n),min(n),max(n) FROM dc_smallint",
    "CREATE TABLE dc_scalar_scan(t varchar, n bigint)",
    "ALTER TABLE dc_scalar_scan ALTER COLUMN t SET STORAGE EXTERNAL",
    "SELECT count(*),count(n),sum(n),avg(n),min(n),max(n) FROM dc_scalar_scan WHERE t >= 'b'",
    "INSERT INTO dc_scalar_scan VALUES ('b',9223372036854775807),('c',1),('z',NULL),"
    f"(NULL,7),('a',-3),('λ',12),('{'x' * 6000}',27)",
    "CREATE VIEW dc_scalar_view AS SELECT * FROM dc_scalar_scan",
    "SELECT count(*) FROM dc_scalar_view WHERE t >= 'x'",
    "SELECT count(*) FROM dc_scalar_view WHERE t < 'a'",
    "DROP VIEW dc_scalar_view",
    "SELECT count(*),count(n),sum(n),avg(n),min(n),max(n) FROM dc_scalar_scan WHERE 'b' <= t",
    "SELECT count(*),count(n),sum(n),min(n),max(n) FROM dc_scalar_scan WHERE t = 'z'",
    "ALTER TABLE dc_scalar_scan ADD COLUMN k smallint DEFAULT -17",
    "INSERT INTO dc_scalar_scan VALUES ('d',19,37)",
    "SELECT sum(k),min(k),max(k),count(k) FROM dc_scalar_scan WHERE t >= 'c'",
    "SELECT sum(k),sum(n),count(*) FROM dc_scalar_scan WHERE t >= 'c'",
    "DROP TABLE dc_scalar_scan",
    "CREATE TABLE dc_count_scan(n integer, u uuid)",
    "INSERT INTO dc_count_scan VALUES (1,'00000000-0000-0000-0000-000000000001'),"
    "(NULL,'00000000-0000-0000-0000-000000000002'),(2,NULL),(3,'ffffffff-ffff-ffff-ffff-ffffffffffff')",
    "SELECT count(*) FROM dc_count_scan WHERE u >= '00000000-0000-0000-0000-000000000002'::uuid",
    "SELECT count(*) FROM dc_count_scan WHERE 2 >= n",
    "SELECT count(*) FROM dc_count_scan WHERE n <> 2 AND u IS NOT NULL",
    "DROP TABLE dc_count_scan",
    "SELECT '1.25'::real,'-0'::double precision,'Infinity'::float8,'NaN'::float4",
    "SELECT 2.5::float8::int,3.5::float8::int,(-2.5)::float8::int",
    "SELECT '0.0001'::float8,'0.00001'::float8,'1000000'::float4,'1000000000000000'::float8",
    "SELECT '1e-50'::float4",
    "SELECT '1.25'::real+'2.5'::real,'NaN'::float8/0::float8,'Infinity'::float8-'Infinity'::float8",
    "SELECT 'NaN'::float8='NaN'::float8,'NaN'::float8>'Infinity'::float8",
    "SELECT 1::float8/0::float8",
    "CREATE TABLE dc_float(id int PRIMARY KEY,f real,g double precision)",
    "INSERT INTO dc_float VALUES(1,'1.25','2.50'),(2,'-0','Infinity'),(3,'NaN','-Infinity') RETURNING *",
    "SELECT id,f,g FROM dc_float ORDER BY id",
    "SELECT '1.23456789'::real::numeric,'1.2345678901234567'::float8::numeric,'NaN'::float8::numeric",
    "SELECT DISTINCT x FROM (SELECT 'NaN'::float8 AS x UNION ALL SELECT 'NaN'::float8 UNION ALL SELECT '-0'::float8 UNION ALL SELECT '0'::float8) d ORDER BY x",
    "SELECT '1'::float4+16777217,'1'::float4+1.125,'16777216'::float4=16777217",
    "SELECT coalesce('1'::float4,2::float8),x FROM (SELECT '1'::float4 AS x UNION ALL SELECT 2::float8) d ORDER BY x",
    "SELECT min(f),max(f),sum(f),avg(f),min(g),max(g),sum(g),avg(g) FROM dc_float",
    "SET extra_float_digits=0",
    "SELECT '1.23456789'::real,'1.2345678901234567'::float8,'1e20'::float8",
    "SET extra_float_digits=-3",
    "SELECT '1.23456789'::real,'1.2345678901234567'::float8",
    "RESET extra_float_digits",
    "SELECT '1e-45'::float4,'1e-320'::float8,'-0e-10000'::float8",
    "SELECT '0x1.8p+1'::float8",
    "SELECT 'NaN'::float8%1::float8 WHERE false",
    "SELECT 1::float,1::float(24),1::float(25),1::float(53)",
    "SELECT 1::float(0)",
    "SELECT 1::float(54)",
    "SELECT '0e-999999'::float8,'-0e999999'::float4",
    "SELECT '1e-999999'::float8",
    "SELECT x FROM (SELECT 1::int AS x) a JOIN (SELECT 1::float4 AS x) b USING (x)",
    "SELECT x FROM (SELECT 1::float4 AS x) a FULL JOIN (SELECT 1::float8 AS x) b USING (x)",
    "SELECT 1::real+'2',1::real+NULL",
    "SELECT '2000-01-01'::date,'1970-01-01'::date,'0001-01-01 BC'::date,'infinity'::date",
    "SELECT '01/02/2003'::date,'03/04/05'::date,'01/02/69'::date,'01/02/70'::date",
    "SELECT '19990108'::date,'990108'::date,'Jan 8 1999'::date,'08-Jan-1999'::date,'1999-Jan-08'::date",
    "SELECT '2000-060'::date,'2001.366'::date,'2000-060 04:05:06'::timestamp",
    "SELECT 'JanXYZ 1 2024'::date",
    "SELECT '-2024-01-01'::date",
    "SELECT '2024-01-01-'::date",
    "SELECT 'Jan 8 1999 04:05:06'::timestamp,'01/02/2003 04:05:06+02'::timestamptz",
    "SELECT '2024-01-01 12:00:00 AD'::timestamp,'2024-01-01 12:00:00+00 AD'::timestamptz",
    "SET DateStyle TO 'ISO, DMY'",
    "CREATE TABLE dc_date_defaults(id int PRIMARY KEY,d date DEFAULT '01/02/2024' CHECK (d >= '01/02/2024'))",
    "CREATE TABLE dc_date_complex(d date CHECK(d >= DATE '2024-01-01' AND array_length(ARRAY['a'],1)>0))",
    "CREATE TABLE dc_date_empty_array(d date CHECK(d >= DATE '2024-01-01' AND array_length(ARRAY[]::text[],1) IS NULL))",
    "CREATE TABLE dc_date_node(d date CHECK(d >= DATE '2024-01-01' AND pg_get_expr(NULL,0) IS NULL))",
    "CREATE TABLE dc_date_any(d date, i int, CHECK(d >= DATE '2024-01-01' AND i=ANY('{1,2}')), CHECK(DATE '2024-01-01'=ANY(NULL)))",
    "SELECT '01/02/2003'::date,'03/04/05'::date,'2003-01-02'::date",
    "SELECT '08/01/1999 04:05:06'::timestamp,'08-Jan-1999 04:05:06'::timestamp",
    "SET DateStyle TO 'ISO'",
    "SELECT current_setting('DateStyle')",
    "SET DateStyle TO 'YMD'",
    "SELECT '03/04/05'::date,'03-Jan-04'::date",
    "SET DateStyle TO 'ISO, DEFAULT'",
    "SELECT current_setting('DateStyle')",
    "SET DateStyle TO 'DEFAULT, DMY'",
    "SELECT current_setting('DateStyle')",
    "SET DateStyle TO 'DMY, DEFAULT'",
    "SELECT current_setting('DateStyle')",
    "SET DateStyle TO 'ISO, MDY'",
    "INSERT INTO dc_date_defaults(id) VALUES(1) RETURNING *",
    "INSERT INTO dc_date_defaults VALUES(2,DATE '2024-01-31')",
    "SET TimeZone TO 'Europe/Warsaw'",
    "SET DateStyle TO 'SQL, DMY'",
    "SELECT DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05.123', TIMESTAMPTZ '2024-01-02 03:04:05+00'",
    "SELECT TIMESTAMPTZ '2050-07-02 03:04:05+00', TIME '12:34:56', '12:34:56+02'::timetz",
    "SELECT (TIMESTAMPTZ '2024-01-02 03:04:05+00'::text)::timestamptz, (TIMESTAMPTZ '2024-07-02 03:04:05+00'::text)::timestamptz",
    "SET DateStyle TO 'SQL, YMD'",
    "SELECT DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05'",
    "SET DateStyle TO 'German'",
    "SELECT current_setting('DateStyle'), DATE '2024-01-02', TIMESTAMPTZ '2024-01-02 03:04:05+00'",
    "SET DateStyle TO 'Postgres, DMY'",
    "SELECT DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', TIMESTAMPTZ '2024-07-02 03:04:05+00'",
    "SELECT TIMESTAMP '0001-01-01 01:02:03 BC', TIMESTAMP '10000-01-01 01:02:03'",
    "SELECT (TIMESTAMP '2024-01-02 03:04:05'::text)::timestamp, (TIMESTAMPTZ '2024-07-02 03:04:05+00'::text)::timestamptz",
    "SET DateStyle TO 'Postgres, MDY'",
    "SELECT DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05'",
    "SET DateStyle TO 'ISO, MDY'",
    "SET TimeZone TO 'UTC'",
    "SELECT '2024-07-01 12:00 EST'::timestamptz, '2024-07-01 12:00 EDT'::timestamptz, '2024-07-01 12:00 CST'::timestamptz, '2024-07-01 12:00 IST'::timestamptz",
    "SELECT '12:34:56 EST'::timetz, '12:34:56 EDT'::timetz, '12:34:56 CST'::timetz, '12:34:56 IST'::timetz",
    "SELECT '12:00 MEZ'::timetz, '12:00 MESZ'::timetz, '12:00 Z'::timetz",
    "SELECT 'allballs CET'::timetz",
    "SELECT '2024-01-01 12:00+02 CET'::timestamptz",
    "SELECT '2024-01-01 12:00Z CET'::timestamptz",
    "SELECT '1900-01-01 12:00 MSK'::timestamptz, '2010-01-01 12:00 MSK'::timestamptz, '2024-01-01 12:00 MSK'::timestamptz",
    "SET TimeZone TO 'Asia/Shanghai'",
    "SELECT '2024-07-01 12:00 CST'::timestamptz",
    "SET TimeZone TO 'America/New_York'",
    "SELECT '2024-11-03 01:30 EST'::timestamptz, '2024-11-03 01:30 EDT'::timestamptz, '2024-07-01 12:00 EST'::timestamptz",
    "SET TimeZone TO 'UTC'",
    "SELECT '2024-02-29'::date,'1900-02-29'::date",
    "CREATE TABLE dc_dates(id integer PRIMARY KEY,d date UNIQUE)",
    "INSERT INTO dc_dates VALUES(1,'2024-02-29'),(2,'0001-01-01 BC'),(3,'infinity') RETURNING *",
    "SELECT d FROM dc_dates ORDER BY d",
    "SELECT min(d),max(d) FROM dc_dates",
    "SELECT '2000-01-01'::date+1,'2000-01-01'::date-1,'2000-01-02'::date-'2000-01-01'::date",
    "SELECT 'infinity'::date+1,'infinity'::date-'2000-01-01'::date",
    "SELECT DATE '2000-02-29'+1,DATE '2000-03-01'-DATE '2000-02-29'",
    "SELECT '23:59:59.999999'::time,'24:00:00'::time,'12:34'::time,'12:34:56.555'::time(2)",
    "SELECT '24:00:01'::time",
    "SELECT '12:00:00+02'::timetz,'10:00:00+00'::time with time zone",
    "SELECT '12:00:00'::timetz",
    "SELECT '12:00:00+123'::timetz,'2000-01-01 12:00:00+123'::timestamptz",
    "SELECT '12:00:00+123456'::timetz",
    "SELECT '12:00:00+02'::timetz='10:00:00+00'::timetz,'12:00:00+02'::timetz<'10:00:00+00'::timetz",
    "CREATE TABLE dc_timetz(id integer PRIMARY KEY,t timetz UNIQUE)",
    "INSERT INTO dc_timetz VALUES (1,'12:00:00+02'),(2,'10:00:00+00'),(3,'09:00:00-01') RETURNING *",
    "SELECT id,t FROM dc_timetz ORDER BY t",
    "SELECT '00:00:60.5'::time,'24:00:00.0000001'::time",
    "SELECT '00:00:00.0001255'::time,'00:00:00.0001265'::time",
    "SELECT '12:34:56.'::time",
    "CREATE TABLE dc_times(id int PRIMARY KEY,t time(2) UNIQUE)",
    "INSERT INTO dc_times VALUES(1,'12:34:56.555'),(2,'24:00:00'),(3,'00:00:00') RETURNING *",
    "SELECT t FROM dc_times ORDER BY t",
    "SELECT TIME '12:34:56.5'",
    "SELECT '2000-01-01 12:34:56.123456'::timestamp,'2000-01-01 12:34:56+02'::timestamptz",
    "SELECT '1999-12-31 23:59:59.75'::timestamp(0),'infinity'::timestamp",
    "CREATE TABLE dc_stamps(id int PRIMARY KEY, t timestamp(2),z timestamptz)",
    "INSERT INTO dc_stamps VALUES(1,'1999-12-31 23:59:59.125','2000-01-01 12:34:56+02'),(2,'infinity','-infinity') RETURNING *",
    "SELECT id,t,z FROM dc_stamps ORDER BY id",
    "SELECT TIMESTAMP '2000-01-01 00:00:00'",
    "SELECT '4714-11-23 23:00:00-01 BC'::timestamptz",
    "SELECT '4714-11-24 00:00:59.999999+00:01 BC'::timestamptz(0)",
    "SELECT '2000-01-01T00:00:00 +02'::timestamptz",
    "SELECT '2000-01-01 12:00:00+0230'::timestamptz",
    "SELECT '2024-07-15 12:00:00 Europe/Warsaw'::timestamptz,'2024-01-15 12:00:00 America/New_York'::timestamptz",
    "SELECT '2024-01-15 12:00:00 america/new_york'::timestamptz",
    "SELECT '2050-03-27 02:30:00 Europe/Warsaw'::timestamptz,'2050-10-30 02:30:00 Europe/Warsaw'::timestamptz",
    "SET TIME ZONE 'Europe/Warsaw'",
    "SET TIME ZONE 'europe/warsaw'",
    "SELECT '12:00:00'::timetz",
    "SELECT '2024-01-15 12:00:00'::timestamptz,'2024-07-15 12:00:00'::timestamptz",
    "SELECT 'epoch'::timestamp,'epoch'::timestamptz",
    "SELECT 'today'::date='now'::date,'tomorrow'::date-'today'::date,'today'::date-'yesterday'::date",
    "SELECT 'today 12:34:56'::timestamp::date='today'::date,'today 12:34:56'::timestamp::time=TIME '12:34:56'",
    "SELECT 'now'::timestamp='now'::timestamp,'now'::timestamptz='now'::timestamptz,'now'::time='now'::time,'now'::timetz='now'::timetz",
    "SELECT 'now+02'::timetz IS NOT NULL",
    "SELECT 'nowZ'::timetz IS NOT NULL",
    "SELECT 'allballs'::time,'allballs'::timetz,'2000-01-01 allballs'::timestamptz",
    "SELECT 'allballs +02'::timetz",
    "SELECT 'allballs Z'::timetz",
    "SELECT 'today'::time",
    "SELECT 'allballs'::timestamp",
    "SELECT '2024-03-31 02:30:00'::timestamptz,'2024-10-27 02:30:00'::timestamptz",
    "SELECT '2024-03-30 12:00:00'::timestamptz+INTERVAL '1 day','2024-03-30 12:00:00'::timestamptz+INTERVAL '24 hours'",
    "SELECT '2024-10-26 12:00:00'::timestamptz+INTERVAL '1 day','2024-10-28 12:00:00'::timestamptz-INTERVAL '1 day'",
    "SELECT '2024-02-29 02:30:00'::timestamptz+INTERVAL '1 month 1 day',INTERVAL '1 day'+'2024-03-30 12:00:00'::timestamptz",
    "SELECT '2024-03-31 12:00:00'::timestamptz-'2024-03-30 12:00:00'::timestamptz",
    "SELECT 'infinity'::timestamptz+INTERVAL '-infinity'",
    "SELECT '2024-01-01 23:30:00+00'::timestamptz::date,'2024-07-01 23:30:00+00'::timestamptz::time",
    "SELECT '2024-01-15 12:00:00'::timestamp::timestamptz,'2024-07-15'::date::timestamptz",
    "SELECT '2050-01-15 12:00:00'::timestamptz,'2050-07-15 12:00:00'::timestamptz",
    "SELECT '2050-03-27 02:30:00'::timestamptz,'2050-10-30 02:30:00'::timestamptz",
    "SELECT '2100-01-15 12:00:00'::timestamptz,'2100-07-15 12:00:00'::timestamptz",
    "SET TIME ZONE 'Australia/Lord_Howe'",
    "SELECT '2050-01-15 12:00:00'::timestamptz,'2050-07-15 12:00:00'::timestamptz",
    "SET TIME ZONE 'Europe/Warsaw'",
    "SELECT 'infinity'::timestamptz,'-infinity'::timestamptz",
    "SET TIME ZONE 'Etc/GMT+12'",
    "SELECT TIMESTAMP '294276-12-31 23:59:59'::timestamptz",
    "SET TIME ZONE 'Etc/GMT-12'",
    "SELECT '294276-12-31 23:59:59+00'::timestamptz::timestamp",
    "SET TIME ZONE 'Etc/GMT-14'",
    "SELECT TIMESTAMPTZ '294276-12-30 23:00:00+00' + INTERVAL '1 day'",
    "SET TIME ZONE 'UTC'",
    "BEGIN",
    "SET TIME ZONE 'Europe/Warsaw'",
    "SELECT '2024-07-15 12:00:00+00'::timestamptz",
    "ROLLBACK",
    "SELECT '2024-07-15 12:00:00+00'::timestamptz",
    "SET TIME ZONE 'right/America/New_York'",
    "SELECT DATE '2000-01-01'::timestamp, TIMESTAMP '2000-01-01 12:00:00'::date, TIMESTAMP '2000-01-01 12:00:00'::time",
    "SELECT DATE '2000-01-01'=TIMESTAMP '2000-01-01 00:00:00'",
    "SELECT '1 year 2 mons 3 days 04:05:06.7'::interval,'-1 mon 2 days -03:00:00'::interval",
    "SELECT 'P1Y2M3DT4H5M6.7S'::interval,'P1.5Y'::interval,'P2W'::interval",
    "SELECT 'P00010203T040506'::interval,'P1-2-3T4:05:06.7'::interval",
    "SELECT 'PT1e2S'::interval,'PT1H1H'::interval,'PT'::interval",
    "SELECT 'P00010203T040506.5'::interval",
    "SELECT 'PT0.0000005S'::interval,'PT0.0000015S'::interval,'P0.25M'::interval,'P-1.5Y'::interval",
    "SELECT 'P1-2T04:05'::interval,'PT123456'::interval,'P2024'::interval",
    "SELECT 'P1Y2D3Y'::interval,'P1DT2DT3H'::interval",
    "SELECT 'P178956971Y-2147483647M'::interval,'P178956971Y'::interval",
    "SELECT 'P0x1Y'::interval,'PT0x1.8p1S'::interval",
    "SELECT 'PT1e-310S'::interval",
    "SELECT 'PT0x1p-1023S'::interval,'PT0x1p-1074S'::interval",
    "SELECT 'PT0x1.0000000000001p-1023S'::interval",
    f"SELECT 'PT{5 ** 1074}e-1074S'::interval",
    "SELECT 'PT-NaNS'::interval",
    "SELECT ' P1D'::interval",
    "SELECT 'P1D '::interval",
    "SELECT 'P2147483647M2147483647DT9223372036854S0.775807S'::interval",
    "SELECT INTERVAL '1' YEAR, INTERVAL '1' YEAR TO MONTH, INTERVAL '1' DAY TO HOUR",
    "SELECT '1'::interval, '1'::interval day, '1'::interval::interval day",
    "SELECT ('2'::text)::interval minute, '2'::interval minute",
    "SELECT INTERVAL '1 year 2 mons 3 days 04:05:06' DAY, INTERVAL '-1 year -11 mons' YEAR",
    "SELECT INTERVAL '-00:59:59' HOUR, INTERVAL '23:59:59.999999' SECOND(0)",
    "SELECT INTERVAL '1.25 seconds' SECOND(1), INTERVAL '-1.25 seconds' SECOND(1), INTERVAL(1) '1.25 seconds'",
    "SELECT INTERVAL 'infinity' DAY, 'infinity'::interval(1)",
    "SELECT INTERVAL '1 mon 2 days 03:04:05' * 1.5, 2 * INTERVAL '1 day', INTERVAL '1 mon' / 2",
    "SELECT INTERVAL '-1 mon -1 day -03:00:00' * 0.5, INTERVAL '1 mon 2 days' / 3.0",
    "SELECT INTERVAL '1 day' * 'Infinity'::float8, INTERVAL '1 day' / 'Infinity'::float8",
    "SELECT INTERVAL 'infinity' * -2, INTERVAL '-infinity' / -2",
    "SELECT INTERVAL '1 day' / 0",
    "SELECT INTERVAL '0' * 'Infinity'::float8",
    "SELECT INTERVAL 'infinity' * 0",
    "SELECT INTERVAL 'infinity' / 'Infinity'::float8",
    "SELECT INTERVAL '1 day' * 'NaN'::float8",
    "SELECT INTERVAL '1 microsecond' * 0.5, INTERVAL '3 microseconds' / 2, INTERVAL '24 hours' * 2",
    "SELECT INTERVAL '5849 months 1570 days' * 65.59506384011272",
    "SELECT INTERVAL '1.0000015 seconds', INTERVAL '-1.0000015 seconds', INTERVAL '1.5 milliseconds', INTERVAL '2 microseconds'",
    "SELECT INTERVAL '1 mon -30 days' * 'Infinity'::float8",
    "CREATE TABLE dc_interval_agg(id int PRIMARY KEY, i interval)",
    "INSERT INTO dc_interval_agg VALUES (1,INTERVAL '1 mon'),(2,INTERVAL '0'),(3,NULL)",
    "SELECT sum(i),avg(i) FROM dc_interval_agg",
    "SELECT sum(i),avg(i) FROM dc_interval_agg WHERE id>2",
    "SELECT id,sum(i) OVER (ORDER BY id),avg(i) OVER (ORDER BY id) FROM dc_interval_agg ORDER BY id",
    "INSERT INTO dc_interval_agg VALUES (4,INTERVAL 'infinity'),(5,INTERVAL '-infinity')",
    "SELECT sum(i),avg(i) FROM dc_interval_agg WHERE id<5",
    "SELECT sum(i) FROM dc_interval_agg",
    "CREATE TABLE dc_interval_overflow(id int PRIMARY KEY, i interval)",
    "INSERT INTO dc_interval_overflow VALUES (1,INTERVAL 'infinity'),(2,INTERVAL '2147483647 months'),(3,INTERVAL '1 month'),(4,INTERVAL '-1 month')",
    "SELECT sum(i) FROM dc_interval_overflow",
    "SELECT avg(i) FROM dc_interval_overflow",
    "SELECT INTERVAL '12:34' HOUR TO MINUTE, INTERVAL '12:34' MINUTE TO SECOND, INTERVAL '12:34.5'",
    "SELECT INTERVAL '1 02:03' DAY TO MINUTE, INTERVAL '-1 -02:03:04' DAY TO SECOND",
    "SELECT INTERVAL '1-2' YEAR TO MONTH, INTERVAL '-1-2' YEAR TO MONTH, INTERVAL '1-2 3 04:05:06'",
    "SELECT INTERVAL '2 days 1-2' YEAR TO MONTH",
    "SELECT INTERVAL '1-12' YEAR TO MONTH",
    "SELECT INTERVAL '1' YEAR TO YEAR",
    "SELECT '1 year 2 mons'::\"interval\"(4), '1.25 seconds'::pg_catalog.interval(32767,1)",
    "SELECT '1'::\"interval\"(1000)",
    "CREATE TABLE dc_interval_mods(id int PRIMARY KEY, a interval year to month, b interval day to second(2), c interval(0))",
    "INSERT INTO dc_interval_mods VALUES (1,'1 year 3 mons 7 days','1 day 02:03:04.125','-1.5 seconds') RETURNING *",
    "SELECT id,a,b,c FROM dc_interval_mods ORDER BY id",
    "CREATE TABLE dc_interval_minute(id int PRIMARY KEY, m interval minute)",
    "CREATE TABLE dc_interval_generic(id int PRIMARY KEY, i \"interval\"(4,3))",
    "INSERT INTO dc_interval_generic VALUES(1,'1 year 2 mons') RETURNING *",
    "INSERT INTO dc_interval_minute SELECT 1,'2' RETURNING *",
    "UPDATE dc_interval_minute SET m = (SELECT '3') WHERE id=1 RETURNING *",
    "SELECT '1_0 days'::interval",
    "SELECT '1e2 days'::interval",
    "SELECT '1 month'::interval='30 days'::interval,'0'::interval",
    "CREATE TABLE dc_intervals(id int PRIMARY KEY,v interval UNIQUE)",
    "INSERT INTO dc_intervals VALUES(1,'1 month'),(2,'2 days'),(3,'-03:04:05') RETURNING *",
    "INSERT INTO dc_intervals VALUES(4,'30 days')",
    "SELECT id,v FROM dc_intervals ORDER BY v",
    "SELECT TIMESTAMP '2024-01-31 12:00:00'+INTERVAL '1 month',DATE '2024-02-29'+INTERVAL '1 year'",
    "SELECT TIMESTAMP '2000-01-02 01:00:00'-TIMESTAMP '2000-01-01 00:00:00', TIME '00:00:00'-TIME '01:00:00'",
    "SELECT INTERVAL '1 month 2 days'+INTERVAL '3 days', TIME '23:30:00'+INTERVAL '2 hours'",
    "SELECT INTERVAL '0.1 year', INTERVAL '0.01 year', INTERVAL '0.0001255 seconds'",
    "SELECT INTERVAL '1 day 2 days'",
    "SELECT INTERVAL 'NaN days'",
    "SELECT INTERVAL 'infinity', INTERVAL '-infinity', -INTERVAL 'infinity'",
    "SELECT INTERVAL 'infinity'+INTERVAL '1 day'",
    "SELECT INTERVAL 'infinity'+INTERVAL '-infinity'",
    "SELECT TIMESTAMP 'infinity'-TIMESTAMP '2000-01-01'",
    "SELECT TIME '12:00:00'+INTERVAL 'infinity'",
    "SELECT TIMESTAMP '294276-12-31 12:00:00'+INTERVAL '1 day -24 hours'",
)


class NumericErrorConnection(QueryConnection):
    def receive(self):
        kind, body = super().receive()
        if kind == b"E":
            fields = self.error_fields(body)
            self.numeric_error = tuple(fields.get(key) for key in ("C", "M", "D", "H"))
        return kind, body

    def observe_numeric_error(self, sql):
        self.numeric_error = None
        self.observe(sql)
        return self.numeric_error


def check_json_array_diagnostics(reference, native):
    cases = (
        ("SELECT DISTINCT 'null'::json", "equality", "json"),
        ("SELECT DISTINCT ARRAY['null'::json]", "equality", "json[]"),
        ("SELECT ARRAY['null'::json] GROUP BY 1", "equality", "json[]"),
        ("SELECT ARRAY['null'::json] UNION SELECT ARRAY['null'::json]", "equality", "json[]"),
        ("SELECT ARRAY['null'::json] ORDER BY 1", "ordering", "json[]"),
        ("SELECT DISTINCT ARRAY['null'::json] ORDER BY 1", "ordering", "json[]"),
        ("SELECT row_number() OVER (PARTITION BY ARRAY['null'::json])", "equality", "json[]"),
        ("SELECT row_number() OVER (PARTITION BY ARRAY['null'::json] ORDER BY 'null'::json)", "ordering", "json"),
        ("SELECT ARRAY['null'::json] = ARRAY['null'::json]", "equality", "json"),
        ("SELECT ARRAY['null'::json] < ARRAY['null'::json]", "comparison function", "json"),
    )
    peers = [NumericErrorConnection(port, "json-array-diagnostics")
             for port in (reference, native)]
    try:
        for sql, operation, type_name in cases:
            message = (f"could not identify a {operation} for type {type_name}"
                       if operation == "comparison function" else
                       f"could not identify an {operation} operator for type {type_name}")
            outcomes = [peer.observe_numeric_error(sql)[:2] for peer in peers]
            assert outcomes == [("42883", message)] * 2, (sql, outcomes)
        print(f"json-array: {len(cases)} C diagnostic comparisons PASS", flush=True)
    finally:
        for peer in peers:
            peer.close()


def check_numeric_prefix_errors(reference, native):
    peers = [NumericErrorConnection(port, "numeric-prefix-errors")
             for port in (reference, native)]
    try:
        for operator in ("@", "|/", "||/", "~"):
            for operand, type_name in (("true", "boolean"), ("'x'::text", "text"),
                                       ("NULL::text", "text"), ("ARRAY[1]", "integer[]"),
                                       ("'1'::oid", "oid")):
                sql = f"SELECT {operator} {operand}"
                expected = ("42883", f"operator does not exist: {operator} {type_name}",
                            "No operator of that name accepts the given argument type.",
                            "You might need to add an explicit type cast.")
                outcomes = [peer.observe_numeric_error(sql) for peer in peers]
                assert outcomes == [expected, expected], (sql, outcomes)
            for operand, state in (("missing_prefix_operand", "42703"),
                                   ("'bad'::integer", "22P02"),
                                   ("'bad'", "42725" if operator == "~" else "22P02")):
                sql = f"SELECT {operator} {operand}"
                outcomes = [peer.observe_numeric_error(sql) for peer in peers]
                assert all(error is not None and error[0] == state for error in outcomes), (sql, outcomes)
        for operator in ("&", "|", "#", "<<", ">>", "^"):
            for left, right, signature in (("true", "1", f"boolean {operator} integer"),
                                           ("'1'", "true", f"unknown {operator} boolean"),
                                           ("'x'::text", "1", f"text {operator} integer")):
                sql = f"SELECT {left} {operator} {right}"
                expected = ("42883", f"operator does not exist: {signature}",
                            "No operator of that name accepts the given argument types.",
                            "You might need to add explicit type casts.")
                outcomes = [peer.observe_numeric_error(sql) for peer in peers]
                assert outcomes == [expected, expected], (sql, outcomes)
        for left, right, signature in (
                ("NULL::text", "NULL", "text ^ unknown"),
                ("NULL", "NULL::boolean", "unknown ^ boolean"),
                ("true", "'bad'", "boolean ^ unknown"),
                ("1::oid", "2", "oid ^ integer"),
                ("1", "ARRAY[2]", "integer ^ integer[]")):
            sql = f"SELECT {left} ^ {right}"
            expected = ("42883", f"operator does not exist: {signature}",
                        "No operator of that name accepts the given argument types.",
                        "You might need to add explicit type casts.")
            outcomes = [peer.observe_numeric_error(sql) for peer in peers]
            assert outcomes == [expected, expected], (sql, outcomes)
        for name in ("trunc", "pg_catalog.trunc"):
            for argument in ("'2'", "'bad'", "NULL"):
                sql = f"SELECT {name}({argument})"
                expected = ("42725", f"function {name}(unknown) is not unique",
                            "Could not choose a best candidate function.",
                            "You might need to add explicit type casts.")
                outcomes = [peer.observe_numeric_error(sql) for peer in peers]
                assert outcomes == [expected, expected], (sql, outcomes)
        for sql, state, message in (
                ("SELECT missing_power_operand ^ true", "42703",
                 'column "missing_power_operand" does not exist'),
                ("SELECT 'bad'::numeric ^ true", "22P02",
                 'invalid input syntax for type numeric: "bad"'),
                ("SELECT 'bad' ^ '2'", "22P02",
                 'invalid input syntax for type double precision: "bad"'),
                ("SELECT 0 ^ (-1)", "2201F",
                 "zero raised to a negative power is undefined")):
            outcomes = [peer.observe_numeric_error(sql) for peer in peers]
            assert outcomes == [(state, message, None, None)] * 2, (sql, outcomes)
        ambiguous = [("SELECT ~ '1'", "~ unknown"), ("SELECT ~ NULL", "~ unknown")]
        ambiguous.extend((f"SELECT '1' {operator} '2'", f"unknown {operator} unknown")
                         for operator in ("&", "|", "#", "<<", ">>"))
        ambiguous.extend((f"SELECT '1' {operator} 1::smallint", f"unknown {operator} smallint")
                         for operator in ("<<", ">>"))
        for sql, signature in ambiguous:
            expected = ("42725", f"operator is not unique: {signature}",
                        "Could not choose a best candidate operator.",
                        "You might need to add explicit type casts.")
            outcomes = [peer.observe_numeric_error(sql) for peer in peers]
            assert outcomes == [expected, expected], (sql, outcomes)
        for operator in ("<<", ">>"):
            sql = f"SELECT '1' {operator} 1::bigint"
            expected = ("42883", f"operator does not exist: unknown {operator} bigint",
                        "No operator of that name accepts the given argument types.",
                        "You might need to add explicit type casts.")
            outcomes = [peer.observe_numeric_error(sql) for peer in peers]
            assert outcomes == [expected, expected], (sql, outcomes)
        for sql in ("SELECT @ NULL,|/ NULL,||/ NULL",
                    "SELECT @ (-4)::numeric,|/ 4::numeric,||/ 8::numeric",
                    "SELECT |/ (-1)::numeric", "SELECT '1' << 1::integer,'1' >> 1::integer",
                    "SELECT 5 % '2','5' % 2::int2,5::int8 % '2','5.5' % 2::numeric,NULL % 2",
                    "SELECT '-9223372036854775808'::int8 % '-1'"):
            outcomes = [peer.observe(sql) for peer in peers]
            assert outcomes[0] == outcomes[1], (sql, outcomes)
        for sql, signature, state in (
                ("SELECT '3' % '2'", "unknown % unknown", "42725"),
                ("SELECT NULL % NULL", "unknown % unknown", "42725"),
                ("SELECT NULL::boolean % 2", "boolean % integer", "42883"),
                ("SELECT 2 % NULL::text", "integer % text", "42883"),
                ("SELECT 2::float8 % 1", "double precision % integer", "42883")):
            ambiguous = state == "42725"
            expected = (state,
                        f"operator {'is not unique' if ambiguous else 'does not exist'}: {signature}",
                        "Could not choose a best candidate operator." if ambiguous else
                        "No operator of that name accepts the given argument types.",
                        "You might need to add explicit type casts.")
            outcomes = [peer.observe_numeric_error(sql) for peer in peers]
            assert outcomes == [expected, expected], (sql, outcomes)
        for sql, signature, wrong_count in (
                ("SELECT int4mod('x',true)", "int4mod(unknown, boolean)", False),
                ("SELECT pg_catalog.int4mod('x',true)", "pg_catalog.int4mod(unknown, boolean)", False),
                ("SELECT int2mod(7,2)", "int2mod(integer, integer)", False),
                ("SELECT int8and('x',true)", "int8and(unknown, boolean)", False),
                ('SELECT int4mod(ARRAY[1], NULL::"char")', 'int4mod(integer[], "char")', False),
                ("SELECT int4mod(NULL::timestamp with time zone, true)",
                 "int4mod(timestamp with time zone, boolean)", False),
                ("SELECT int4mod()", "int4mod()", True)):
            expected = ("42883", f"function {signature} does not exist",
                        "No function of that name accepts the given number of arguments." if wrong_count else
                        "No function of that name accepts the given argument types.",
                        None if wrong_count else "You might need to add explicit type casts.")
            outcomes = [peer.observe_numeric_error(sql) for peer in peers]
            assert outcomes == [expected, expected], (sql, outcomes)
        for sql, state, message in (
                ("SELECT nonexistent.abs(NULL)", "3F000", 'schema "nonexistent" does not exist'),
                ("SELECT public.abs(NULL)", "42883", "function public.abs(unknown) does not exist"),
                ("SELECT public.random(min=>1,max=>2)", "42883", "function public.random(min => integer, max => integer) does not exist"),
                ("SELECT public.abs(DISTINCT NULL)", "42883", "function public.abs(unknown) does not exist"),
                ("SELECT nonexistent.random(x=>1,2)", "42601", "positional argument cannot follow named argument"),
                ("SELECT public.abs(x=>1,x=>2)", "42601", 'argument name "x" used more than once')):
            outcomes = [peer.observe_numeric_error(sql) for peer in peers]
            assert outcomes == [(state, message, None, None)] * 2, (sql, outcomes)
        sql = "SELECT nonexistent.abs(x=>1,x=>no_such_numeric_argument())"
        outcomes = [peer.observe_numeric_error(sql) for peer in peers]
        assert all(error[:2] == ("42883", "function no_such_numeric_argument() does not exist")
                   for error in outcomes), (sql, outcomes)
        sql = "SELECT public.abs(1 ORDER BY 1,2)"
        expected = ("42883", "function public.abs(integer) does not exist",
                    "No aggregate function matches the given name and argument types.",
                    "Perhaps you misplaced ORDER BY; ORDER BY must appear after all regular arguments of the aggregate.")
        outcomes = [peer.observe_numeric_error(sql) for peer in peers]
        assert outcomes == [expected, expected], (sql, outcomes)
        sql = "SELECT nonexistent.abs(1 ORDER BY 1,2)"
        outcomes = [peer.observe_numeric_error(sql) for peer in peers]
        assert outcomes == [("3F000", 'schema "nonexistent" does not exist', None, None)] * 2, (sql, outcomes)
        print("numeric-operators: exact SQLSTATE/message/detail/hint and coercion order PASS", flush=True)
    finally:
        for peer in peers:
            peer.close()


def check_smallint_casts(reference, native):
    peers = [NumericErrorConnection(port, "smallint-casts") for port in (reference, native)]
    try:
        for sql in ("SELECT 32767::bigint::smallint, (-32768)::bigint::smallint",
                    "SELECT 2147483647::bigint::integer, (-2147483648)::bigint::integer",
                    "SELECT (-32768)::smallint::bigint, 2147483647::integer::bigint, "
                    "NULL::bigint::integer",
                    "SELECT 32766.5::float8::smallint, (-32768.5)::float4::smallint",
                    "SELECT 32766.5::numeric::smallint, (-32768.4)::numeric::smallint"):
            outcomes = [peer.observe(sql) for peer in peers]
            assert outcomes[0] == outcomes[1], (sql, outcomes)
        for sql, state, message in (
                ("SELECT 9223372036854775807::bigint::smallint", "22003", "smallint out of range"),
                ("SELECT (-9223372036854775808)::bigint::smallint", "22003", "smallint out of range"),
                ("SELECT 2147483648::bigint::integer", "22003", "integer out of range"),
                ("SELECT (-2147483649)::bigint::integer", "22003", "integer out of range"),
                ("SELECT 1e30::numeric::smallint", "22003", "smallint out of range"),
                ("SELECT 32767.5::numeric::smallint", "22003", "smallint out of range"),
                ("SELECT (-32768.5)::numeric::smallint", "22003", "smallint out of range"),
                ("SELECT 32767.5::float8::smallint", "22003", "smallint out of range"),
                ("SELECT (-32769)::float4::smallint", "22003", "smallint out of range"),
                ("SELECT 1e30::float8::smallint", "22003", "smallint out of range"),
                ("SELECT 1e30::float4::smallint", "22003", "smallint out of range"),
                ("SELECT 'NaN'::numeric::smallint", "0A000", "cannot convert NaN to smallint"),
                ("SELECT '-Infinity'::numeric::smallint", "0A000", "cannot convert infinity to smallint"),
                ("SELECT 'NaN'::float8::smallint", "22003", "smallint out of range"),
                ("SELECT 'Infinity'::float4::smallint", "22003", "smallint out of range")):
            outcomes = [peer.observe_numeric_error(sql) for peer in peers]
            assert outcomes == [(state, message, None, None)] * 2, (sql, outcomes)
        print("smallint-casts: values and exact errors PASS", flush=True)
    finally:
        for peer in peers:
            peer.close()


def check_integer_input_errors(reference, native):
    peers = [NumericErrorConnection(port, "integer-input-errors")
             for port in (reference, native)]
    try:
        for type_name, sql_type, minimum, maximum in (
                ("smallint", "int2", -(2 ** 15), 2 ** 15 - 1),
                ("integer", "int4", -(2 ** 31), 2 ** 31 - 1),
                ("bigint", "int8", -(2 ** 63), 2 ** 63 - 1)):
            overflow = str(maximum + 1)
            syntax_inputs = ("bad", "  bad  ", 'a"b\\c', "bad\nvalue", "", "1_",
                             overflow + "x")
            range_inputs = (overflow, str(minimum - 1), f"  {overflow}  ",
                            overflow + "0x")
            for input_text in syntax_inputs + range_inputs:
                expected = (("22P02", f'invalid input syntax for type {type_name}: "{input_text}"',
                             None, None) if input_text in syntax_inputs else
                            ("22003", f'value "{input_text}" is out of range for type {type_name}',
                             None, None))
                for sql in (f"SELECT '{input_text}'::{sql_type}",
                            f"SELECT {sql_type}and('{input_text}', 1::int2)",
                            f"SELECT 1::{sql_type} & '{input_text}'"):
                    outcomes = [peer.observe_numeric_error(sql) for peer in peers]
                    assert outcomes == [expected, expected], (sql, outcomes)
            sql = f"SELECT '{minimum}'::{sql_type}, '{maximum}'::{sql_type}"
            outcomes = [peer.observe(sql) for peer in peers]
            assert outcomes[0] == outcomes[1], (sql, outcomes)
        for sql in ("SELECT 1::int2 << 'bad'", "SELECT int8shr(1, 'bad')"):
            expected = ("22P02", 'invalid input syntax for type integer: "bad"', None, None)
            outcomes = [peer.observe_numeric_error(sql) for peer in peers]
            assert outcomes == [expected, expected], (sql, outcomes)
        print("integer-input: exact SQLSTATE/message/detail/hint and error order PASS", flush=True)
    finally:
        for peer in peers:
            peer.close()


def check_numeric_input_errors(reference, native):
    peers = [NumericErrorConnection(port, "numeric-input-errors")
             for port in (reference, native)]
    try:
        overflow_inputs = ("1e131072", "1e-16384", "0e-16384", "-1e-16384",
                           "1e1073741824", "0e1073741824", "1e-1073741824",
                           "1e1073741824junk", "1e1073741824_")
        syntax_inputs = ("1e131072junk", "1e-16384junk", "0e-16384junk",
                         "1e1073741823junk", "1e131072_")
        for input_text in overflow_inputs + syntax_inputs:
            sql = f"SELECT '{input_text}'::numeric"
            expected = (("22003", "value overflows numeric format", None, None)
                        if input_text in overflow_inputs else
                        ("22P02", f'invalid input syntax for type numeric: "{input_text}"',
                         None, None))
            outcomes = [peer.observe_numeric_error(sql) for peer in peers]
            assert outcomes == [expected, expected], (sql, outcomes)
        sql = "SELECT '0e1073741823'::numeric::text, scale('1e-16383'::numeric)::text"
        outcomes = [peer.observe(sql) for peer in peers]
        assert outcomes[0] == outcomes[1], (sql, outcomes)
        print("numeric-input: exact SQLSTATE/message/detail/hint and error order PASS", flush=True)
    finally:
        for peer in peers:
            peer.close()


def check(reference, native):
    peers = [QueryConnection(port, "defaults-checks-aggregates") for port in (reference, native)]
    failures = []
    try:
        for peer in peers:
            peer.observe("SET TIME ZONE 'UTC'")
            for sql in CASES:
                if sql.startswith("CREATE TABLE "):
                    peer.observe("DROP TABLE IF EXISTS " + sql.split("(")[0].split()[2])
            for name in ("dc_seq", "dc_order_seq", "dc_registry_strict_seq"):
                peer.observe("DROP SEQUENCE IF EXISTS " + name)
        for index, sql in enumerate(CASES, 1):
            outcomes = [peer.observe(sql) for peer in peers]
            if outcomes[0] != outcomes[1]:
                failures.append((index, sql, outcomes))
                print("defaults-checks-aggregates: FAIL", failures[-1], flush=True)
        assert not failures, failures
        print(f"defaults-checks-aggregates: {len(CASES)} C comparisons PASS", flush=True)
    finally:
        for peer in peers:
            peer.close()


def check_datestyle_sessions(reference, native):
    barrier = Barrier(4)

    def worker(port, order):
        peer = QueryConnection(port, "datestyle-isolation")
        try:
            peer.observe("SET DateStyle TO 'ISO, " + order + "'")
            barrier.wait(timeout=10)
            return [peer.observe("SELECT '01/02/2003'::date") for _ in range(10)]
        finally:
            peer.close()

    with ThreadPoolExecutor(max_workers=4) as pool:
        tasks = [pool.submit(worker, port, order)
                 for port in (reference, native) for order in ("MDY", "DMY")]
        results = [task.result() for task in tasks]
    assert results[0] == results[2] and results[1] == results[3], results
    assert results[0] != results[1], results
    print("datestyle: concurrent session isolation PASS", flush=True)


def check_transaction_time(reference, native):
    def worker(port):
        peer = QueryConnection(port, "transaction-time")
        try:
            peer.observe("SET TimeZone TO 'UTC'")
            peer.observe("BEGIN")
            sql = "SELECT 'now'::date,'now'::time,'now'::timetz,'now'::timestamp,'now'::timestamptz"
            first = peer.observe(sql)
            time.sleep(1.1)
            peer.observe("SET TimeZone TO 'Europe/Warsaw'")
            peer.observe("SET TimeZone TO 'UTC'")
            second = peer.observe(sql)
            assert first == second, (first, second)
            peer.observe("ROLLBACK")
        finally:
            peer.close()

    with ThreadPoolExecutor(max_workers=2) as pool:
        tasks = [pool.submit(worker, port) for port in (reference, native)]
        for task in tasks:
            task.result()
    print("datetime: transaction-start stability PASS", flush=True)


def check_restart(reference, native):
    peers = [QueryConnection(port, "default-check-restart") for port in (reference, native)]
    try:
        for peer in peers:
            peer.observe("SET TIME ZONE 'UTC'")
        for sql in (*JSON_PREDICATE_CATALOG_PROBES,
                    "INSERT INTO dc_json_constructor DEFAULT VALUES RETURNING v",
                    "INSERT INTO dc_minmax_default DEFAULT VALUES RETURNING v,w",
                    "INSERT INTO dc_typed_json_default DEFAULT VALUES RETURNING a,b",
                    "INSERT INTO dc_overloaded_math_default DEFAULT VALUES RETURNING a,b,c",
                    "INSERT INTO dc_bucket_registry_default DEFAULT VALUES RETURNING a,b",
                    "INSERT INTO dc_numeric_math_alias_default DEFAULT VALUES RETURNING a,b",
                    "INSERT INTO dc_integer_alias_default DEFAULT VALUES RETURNING a,b",
                    "INSERT INTO dc_float_alias_default DEFAULT VALUES RETURNING a,b,c",
                    "INSERT INTO dc_trig_registry_default DEFAULT VALUES RETURNING v,w",
                    "INSERT INTO dc_arithmetic_registry_default DEFAULT VALUES RETURNING v,w",
                    "INSERT INTO dc_numeric_helper_default DEFAULT VALUES RETURNING v",
                    "INSERT INTO dc_array_length_restart DEFAULT VALUES RETURNING v",
                      "INSERT INTO dc_bit_index DEFAULT VALUES RETURNING first_bit, octets",
                    "INSERT INTO dc_decimal DEFAULT VALUES RETURNING a",
                    "INSERT INTO dc_signed_scale DEFAULT VALUES RETURNING v",
                    "INSERT INTO dc_interval_range DEFAULT VALUES RETURNING v",
                    "INSERT INTO dc_decimal VALUES(0)",
                    "INSERT INTO dc_decimal VALUES(5)",
                    "ALTER TABLE dc_decimal VALIDATE CONSTRAINT decimal_later",
                    "SELECT avg(a) FROM dc_decimal",
                      "SELECT winner FROM dc_mode_view",
                      "SELECT result FROM dc_percentile_view",
                      "SELECT result FROM dc_cont_percentile_view",
                      "SELECT result FROM dc_array_percentile_view",
                      "SELECT result FROM dc_hypothetical_view",
                     "INSERT INTO dc_rows(id) VALUES(9) RETURNING *",
                     "SELECT id,n FROM dc_numeric ORDER BY id",
                     "SELECT n,count(*) FROM dc_numeric_raw GROUP BY n ORDER BY n",
                     "SELECT n FROM dc_numeric_special ORDER BY n",
                     "SELECT n FROM dc_smallint ORDER BY n"):
            outcomes = [peer.observe(sql) for peer in peers]
            assert outcomes[0] == outcomes[1], (sql, outcomes)
        print("defaults-checks: fresh-image defaults/decimal AST/CHECK/NOT VALID/sequence state PASS", flush=True)
    finally:
        for peer in peers:
            peer.close()


if __name__ == "__main__":
    if "--restart" in sys.argv:
        check_restart(int(sys.argv[1]), int(sys.argv[2]))
    else:
        check(int(sys.argv[1]), int(sys.argv[2]))
        check_json_array_diagnostics(int(sys.argv[1]), int(sys.argv[2]))
        check_numeric_prefix_errors(int(sys.argv[1]), int(sys.argv[2]))
        check_smallint_casts(int(sys.argv[1]), int(sys.argv[2]))
        check_integer_input_errors(int(sys.argv[1]), int(sys.argv[2]))
        check_numeric_input_errors(int(sys.argv[1]), int(sys.argv[2]))
        check_datestyle_sessions(int(sys.argv[1]), int(sys.argv[2]))
        check_transaction_time(int(sys.argv[1]), int(sys.argv[2]))
        if len(sys.argv) >= 5:
            from default_check_concurrency import check as concurrency
            from basic_aggregate_resources import check as resources
            concurrency(int(sys.argv[1]), int(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4]))
            resources(int(sys.argv[1]), int(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4]))
