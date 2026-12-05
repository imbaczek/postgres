-- Run against an isolated database with psql -X -At -f.
\set ON_ERROR_STOP on
\set QUIET on
CREATE TABLE sublink_target (id int PRIMARY KEY, a int, b int);
CREATE TABLE sublink_source (id int, value int);
CREATE SEQUENCE sublink_calls;
BEGIN;
INSERT INTO sublink_target VALUES (1, 10, 11), (2, 20, 21), (3, 30, 31);
INSERT INTO sublink_source VALUES (1, 42), (2, 53), (2, 54);

UPDATE sublink_target AS t SET (a,b) =
  (SELECT s.value + t.a, nextval('sublink_calls') FROM sublink_source AS s WHERE s.id = t.id)
  WHERE t.id <> 2;
SELECT id, a, b FROM sublink_target ORDER BY id;

SAVEPOINT before_cardinality_error;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
UPDATE sublink_target AS t SET (a,b) =
  (SELECT s.value, t.a FROM sublink_source AS s WHERE s.id = t.id);
\echo :SQLSTATE
\set ON_ERROR_STOP on
ROLLBACK TO before_cardinality_error;
SELECT id, a, b FROM sublink_target ORDER BY id;
-- An uncorrelated volatile source runs once for the statement.
UPDATE sublink_target SET (a,b) = (SELECT nextval('sublink_calls'), 100);
SELECT id, a, b FROM sublink_target ORDER BY id;

-- A correlated source runs once for each updated row, even with two targets.
UPDATE sublink_target AS t SET (a,b) = (SELECT t.id, nextval('sublink_calls'));
SELECT b FROM sublink_target WHERE a = id ORDER BY b;

INSERT INTO sublink_target VALUES (1, 200, 300), (2, 400, 500)
  ON CONFLICT (id) DO UPDATE SET (a,b) = (SELECT excluded.a, excluded.b);
SELECT id, a, b FROM sublink_target WHERE id IN (1, 2) ORDER BY id;
UPDATE sublink_target AS t SET id=nextval('sublink_calls'),
  (a,b)=(SELECT nextval('sublink_calls'), t.a) WHERE id=1 RETURNING id,a,b;
ROLLBACK;
DROP TABLE sublink_target, sublink_source;
DROP SEQUENCE sublink_calls;
