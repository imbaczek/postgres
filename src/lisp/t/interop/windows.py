"""Window SQL and resource behavior against the repository C implementation."""
import json
import re
import random
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from binary_values import parse
from returning_portals import bind, close_portal, compare, describe, execute, expect_kinds
from subqueries import QueryConnection
from subqueries_concurrency import control, spill_counter, assert_no_spill_files


SETUP = (
    "CREATE TABLE win_input(id int,g int,v int,label varchar(20))",
    "INSERT INTO win_input VALUES(1,1,10,'a'),(2,1,20,'b'),(3,1,20,'c'),(4,2,NULL,NULL),(5,2,5,'e'),(6,NULL,7,'f')",
    "CREATE SEQUENCE win_seq",
)

# Before 230af8217c1, C kept evaluating NTILE's argument after a first
# NULL. On such servers the equivalent constant keeps the rest of the
# window intact, including nextval calls in the other columns.
FIRST_NULL_REFERENCE = {}


def first_null_ntile(statement, argument):
    sql = statement.format(argument)
    FIRST_NULL_REFERENCE[sql] = statement.format("NULL::int4")
    return sql


def ntile_reference(peer):
    # Both versions report 20devel. Probe the actual partition behavior.
    rows = peer.query("SELECT ntile(NULLIF(id, 1)) OVER (ORDER BY id) "
                      "FROM win_input WHERE id <= 2 ORDER BY id")
    if rows == [[None], [None]]:
        return {}
    assert rows == [[None], ["1"]], rows
    return FIRST_NULL_REFERENCE


CASES = [
    "SELECT lead(NULLIF(v,20),2,42) IGNORE NULLS OVER (ORDER BY id) FROM win_input ORDER BY id",
    "SELECT lag(v,-1,42) IGNORE NULLS OVER (PARTITION BY g ORDER BY id) FROM win_input ORDER BY g,id",
    "SELECT lead(10/(id-1)) IGNORE NULLS OVER (ORDER BY id) FROM win_input ORDER BY id",
    "SELECT lead(10/(id-CASE WHEN g=1 THEN 1 WHEN g=2 THEN 4 ELSE 6 END),1,42) "
    "IGNORE NULLS OVER (PARTITION BY g ORDER BY id) FROM win_input ORDER BY g,id",
    "SELECT lead(v,2,-id) IGNORE NULLS OVER (ORDER BY id) FROM win_input ORDER BY id",
    "SELECT row_number() OVER (),rank() OVER (),dense_rank() OVER ()",
    "SELECT g,v,row_number() OVER w,sum(v) OVER w FROM win_input "
    "WINDOW w AS (PARTITION BY g ORDER BY v RANGE BETWEEN CURRENT ROW AND CURRENT ROW) "
    "ORDER BY g,v,3",
    "SELECT id,row_number() OVER w,sum(v) OVER w FROM win_input "
    "WINDOW w AS (PARTITION BY g ORDER BY id ROWS UNBOUNDED PRECEDING) ORDER BY id",
    "SELECT g,v,rank() OVER w,dense_rank() OVER w,count(*) OVER w FROM win_input "
    "WINDOW w AS (PARTITION BY g ORDER BY v DESC NULLS LAST RANGE UNBOUNDED PRECEDING) ORDER BY g,v",
    "SELECT id,rank() OVER (),dense_rank() OVER () FROM win_input ORDER BY id",
    "SELECT id, rank() OVER (ORDER BY v DESC NULLS LAST, id), "
    "sum(id) OVER (ORDER BY v DESC NULLS LAST) FROM win_input ORDER BY id",
    "SELECT id, rank() OVER (ORDER BY v NULLS LAST), "
    "sum(id) OVER (ORDER BY v NULLS FIRST) FROM win_input ORDER BY id",
    "SELECT id, row_number() OVER (ORDER BY id), "
    "sum(v) OVER (ORDER BY id DESC) FROM win_input ORDER BY id",
    "SELECT sum(10/(id-5)) OVER (ORDER BY id ROWS UNBOUNDED PRECEDING), "
    "count(*) OVER (ORDER BY id) FROM win_input LIMIT 1",
    "SELECT sum(10/(id-5)) OVER (ORDER BY id ROWS UNBOUNDED PRECEDING), "
    "count(*) OVER (ORDER BY id) FROM win_input",
    "SELECT id, min(u) OVER w, max(u) OVER w FROM (VALUES "
    "(1,'ff000000-0000-0000-0000-000000000000'::uuid), (2,NULL), "
    "(3,'00000000-0000-0000-0000-000000000002'::uuid), "
    "(4,'00000000-0000-0000-0000-000000000001'::uuid), (5,NULL), (6,NULL)) d(id,u) "
    "WINDOW w AS (ORDER BY id RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY id",
    "SELECT sum(v) OVER w, min(v) OVER w, sum(v) OVER w FROM win_input "
    "WINDOW w AS (PARTITION BY g ORDER BY id DESC RANGE BETWEEN 2 FOLLOWING AND 3 FOLLOWING)",
    "SELECT max(v) OVER w, avg(v) FILTER (WHERE id > 1) OVER w FROM win_input "
    "WINDOW w AS (ORDER BY v RANGE BETWEEN UNBOUNDED PRECEDING AND 2 FOLLOWING)",
    "SELECT id, min(v) OVER w, max(v) OVER w, sum(v) OVER w, count(*) OVER w "
    "FROM win_input WINDOW w AS (ORDER BY id RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY id",
    "SELECT id, min(v*2) FILTER (WHERE g=1) OVER w, max(v::bigint) OVER w, avg(v) OVER w "
    "FROM win_input WINDOW w AS (ORDER BY id DESC RANGE BETWEEN 1 FOLLOWING AND 2 FOLLOWING) ORDER BY id",
    "SELECT id, min(v) OVER w, max(v) OVER w FROM win_input "
    "WINDOW w AS (PARTITION BY g ORDER BY id RANGE BETWEEN 1 PRECEDING AND 1 PRECEDING) ORDER BY id",
    "SELECT id, min(id) OVER w, max(id) OVER w FROM win_input "
    "WINDOW w AS (ORDER BY v RANGE BETWEEN 5 PRECEDING AND 5 FOLLOWING) ORDER BY id",
    "SELECT id, first_value(v) OVER w, last_value(v) OVER w, nth_value(v, 2) OVER w FROM win_input WINDOW w AS (PARTITION BY g ORDER BY id) ORDER BY id",
    "SELECT id, first_value(v) OVER w, last_value(v) OVER w, nth_value(v, id % 3 + 1) OVER w FROM win_input WINDOW w AS (ORDER BY id ROWS CURRENT ROW) ORDER BY id",
    "SELECT id, first_value((id + 1) / 2) OVER w, last_value((id + 1) / 2) OVER w, nth_value((id + 1) / 2, 2) OVER w FROM win_input WINDOW w AS (ORDER BY (id + 1) / 2 RANGE BETWEEN CURRENT ROW AND CURRENT ROW) ORDER BY id",
    "SELECT id, first_value(v) OVER w, last_value(v) OVER w, nth_value(v, 2) OVER w, lag(v) OVER w, sum(v) OVER w FROM win_input WINDOW w AS (ORDER BY id RANGE BETWEEN 2 PRECEDING AND 1 PRECEDING) ORDER BY id",
    "SELECT id, first_value(v) OVER w, last_value(v) OVER w, nth_value(v, 2) OVER w FROM win_input WINDOW w AS (ORDER BY id DESC RANGE BETWEEN 1 FOLLOWING AND 2 FOLLOWING) ORDER BY id",
    "SELECT id, first_value(label) OVER (), last_value(label) OVER (), nth_value(label, NULL) OVER () FROM win_input ORDER BY id",
    "SELECT nth_value(v, 0) OVER () FROM win_input",
    "SELECT id, nth_value(id, CASE WHEN id = 1 THEN NULL ELSE 1 END) OVER (ORDER BY 1::integer RANGE CURRENT ROW) FROM win_input ORDER BY id",
    "SELECT nth_value(1 / (id - id), 2) OVER (ORDER BY id ROWS CURRENT ROW) FROM win_input",
    "SELECT id, lead(abs(id - 4), 1, 25 / (id - 1)) OVER (ORDER BY id) FROM win_input ORDER BY id",
    "SELECT id, lead(v, 1, 42) IGNORE NULLS OVER w, lag(v, 1, 42) IGNORE NULLS OVER w, lead(v) RESPECT NULLS OVER w FROM win_input WINDOW w AS (ORDER BY id) ORDER BY id",
    "SELECT id, lead(v, -1) IGNORE NULLS OVER w, lag(v, -1) IGNORE NULLS OVER w, lead(v, 0, 42) IGNORE NULLS OVER w FROM win_input WINDOW w AS (ORDER BY id) ORDER BY id",
    "SELECT id, lead(v, 2, -id) IGNORE NULLS OVER w, lag(label, -2, id::text) IGNORE NULLS OVER w "
    "FROM win_input WINDOW w AS (ORDER BY id) ORDER BY id",
    "SELECT id, first_value(v) IGNORE NULLS OVER w, last_value(v) IGNORE NULLS OVER w, nth_value(v, 2) IGNORE NULLS OVER w FROM win_input WINDOW w AS (ORDER BY id RANGE BETWEEN 2 PRECEDING AND 1 FOLLOWING) ORDER BY id",
    "SELECT first_value(NULL::int) IGNORE NULLS OVER (), nth_value(NULL::int, 2) IGNORE NULLS OVER () FROM win_input",
    "SELECT rank() RESPECT NULLS OVER () FROM win_input WHERE false",
    "SELECT rank() RESPECT NULLS OVER () FROM win_input",
    "SELECT nth_value(id, 0) OVER w, rank() RESPECT NULLS OVER w FROM win_input WINDOW w AS ()",
    "SELECT sum(v) IGNORE NULLS OVER () FROM win_input",
    "SELECT sum(v) IGNORE NULLS OVER missing_window FROM win_input",
    "SELECT sum(v) RESPECT NULLS FROM win_input",
    "SELECT abs(1) IGNORE NULLS",
    "SELECT setval('win_seq',1,false)",
    "SELECT id, lead(CASE WHEN nextval('win_seq') % 3 = 0 THEN NULL ELSE id END, 1, -1) IGNORE NULLS OVER (ORDER BY id) FROM win_input ORDER BY id",
    "SELECT currval('win_seq')",
    "SELECT setval('win_seq',1,false)",
    "SELECT id, first_value(CASE WHEN nextval('win_seq') % 3 = 0 THEN NULL ELSE id END) IGNORE NULLS OVER (ORDER BY id) FROM win_input ORDER BY id",
    "SELECT currval('win_seq')",
    "SELECT last_value(1)",
    "SELECT g, first_value(sum(v)) OVER (ORDER BY g NULLS LAST), nth_value(sum(v), 2) OVER (ORDER BY g NULLS LAST) FROM win_input GROUP BY g ORDER BY g NULLS LAST",
    "SELECT setval('win_seq',1,false)",
    "SELECT nth_value(v, 3) OVER (ROWS CURRENT ROW) FROM (SELECT nextval('win_seq') AS v FROM generate_series(1,8)) s LIMIT 1",
    "SELECT currval('win_seq')",
    "SELECT id, lead(v) OVER w, lag(label) OVER w FROM win_input WINDOW w AS (PARTITION BY g ORDER BY id) ORDER BY id",
    "SELECT id, lead(v, -1, 42) OVER w, lag(v, -1, 42) OVER w, lead(v, 0) OVER w, lag(v, NULL, 42) OVER w FROM win_input WINDOW w AS (ORDER BY id) ORDER BY id",
    "SELECT id, lead(v, 1, 1::bigint) OVER (ORDER BY id ROWS CURRENT ROW), lag(v, id % 3, 42) OVER (ORDER BY id) FROM win_input ORDER BY id",
    "SELECT id, lead(v, 1, CASE WHEN id = 6 THEN 42 ELSE 1 / (id - id) END) OVER (ORDER BY id) FROM win_input ORDER BY id",
    "SELECT id, lead(v) OVER w, rank() OVER w, sum(v) OVER w FROM win_input WINDOW w AS (ORDER BY id ROWS UNBOUNDED PRECEDING) ORDER BY id",
    "SELECT id, lag(v) OVER w, sum(v) OVER w FROM win_input WINDOW w AS (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) ORDER BY id",
    "SELECT id, lead(v, g) OVER (), sum(v) OVER () FROM win_input ORDER BY id",
    "SELECT id, lag(label, g) IGNORE NULLS OVER w, lead(v, g, 42) OVER w, count(*) OVER w "
    "FROM win_input WINDOW w AS (PARTITION BY g ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) ORDER BY id",
    "SELECT id, lead(v, 1, 1/(id-1)) OVER (), sum(v) OVER () FROM win_input ORDER BY id",
    "SELECT g, lead(sum(v), 1, count(*)) OVER (ORDER BY g NULLS LAST) FROM win_input GROUP BY g ORDER BY g NULLS LAST",
    "SELECT id, lead(v) OVER w, cume_dist() OVER w, sum(v) OVER w FROM win_input WINDOW w AS (ORDER BY id RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY id",
    "SELECT setval('win_seq',1,false)",
    "SELECT lead(v, (nextval('win_seq') % 3)::integer, 99) OVER (), ntile(2) OVER () FROM (SELECT nextval('win_seq') AS v FROM generate_series(1,6)) s",
    "SELECT setval('win_seq',1,false)",
    "SELECT lead(v, 1) OVER () FROM (SELECT nextval('win_seq') AS v FROM generate_series(1,1000)) s LIMIT 1",
    "SELECT currval('win_seq')",
    "SELECT setval('win_seq',1,false)",
    "SELECT lead(v, 0) OVER (ORDER BY 1::integer RANGE BETWEEN 0 PRECEDING AND CURRENT ROW) FROM (SELECT nextval('win_seq') AS v FROM generate_series(1,8)) s LIMIT 1",
    "SELECT currval('win_seq')",
    "SELECT lead(1)",
    "SELECT lag(1) OVER (ORDER BY id RANGE (-1) PRECEDING) FROM win_input",
    "SELECT percent_rank() OVER (), cume_dist() OVER ()",
    "SELECT percent_rank() OVER (), cume_dist() OVER () WHERE false",
    "SELECT id, ntile(3) OVER (ORDER BY id), ntile(20) OVER (ORDER BY id) FROM win_input ORDER BY id",
    "SELECT id, ntile(NULL) OVER (ORDER BY id), ntile(2) OVER (PARTITION BY g ORDER BY id) FROM win_input ORDER BY id",
    first_null_ntile("SELECT id, ntile({}) OVER (ORDER BY id) FROM win_input ORDER BY id",
                     "CASE WHEN id = 1 THEN NULL WHEN id = 2 THEN 3 ELSE 0 END"),
    "SELECT id, ntile(CASE WHEN id = 1 THEN 3 ELSE 3 / (id - id) END) OVER (ORDER BY id) FROM win_input ORDER BY id",
    "SELECT id, ntile(0) OVER (ORDER BY id) FROM win_input",
    "SELECT id, ntile(-1) OVER (ORDER BY id) FROM win_input",
    "SELECT id, ntile(0) OVER (ORDER BY id) FROM win_input WHERE false",
    "SELECT ntile()",
    "SELECT ntile(1)",
    "SELECT ntile('abc')",
    "SELECT ntile(1.0)",
    "SELECT id, ntile(3) OVER w, cume_dist() OVER w, sum(v) OVER w FROM win_input WINDOW w AS (ORDER BY id ROWS BETWEEN CURRENT ROW AND CURRENT ROW) ORDER BY id",
    "SELECT setval('win_seq',1,false)",
    "SELECT id, sum(nextval('win_seq')) OVER (), ntile(nextval('win_seq')::int4) OVER () FROM win_input ORDER BY id",
    "SELECT setval('win_seq',1,false)",
    "SELECT id, sum(nextval('win_seq')) OVER (ORDER BY id ROWS UNBOUNDED PRECEDING), ntile(nextval('win_seq')::int4) OVER (ORDER BY id) FROM win_input ORDER BY id",
    "SELECT setval('win_seq',1,false)",
    "SELECT id, ntile(nextval('win_seq')::int4) OVER b, sum(nextval('win_seq')) OVER a FROM win_input WINDOW a AS (ORDER BY id), b AS (ORDER BY id) ORDER BY id",
    "SELECT rank() OVER (ORDER BY id RANGE (1 / 0) PRECEDING) FROM win_input",
    "SELECT rank() OVER (ORDER BY id) FROM win_input WINDOW unused AS (ORDER BY id RANGE (1 / 0) PRECEDING)",
    "SELECT id FROM win_input WINDOW unused AS (ORDER BY id RANGE (1 / 0) PRECEDING)",
    "SELECT rank() OVER (ORDER BY id RANGE BETWEEN (1 / 0) PRECEDING AND (2147483647 + 1) FOLLOWING) FROM win_input",
    "SELECT setval('win_seq',1,false)",
    first_null_ntile("SELECT id, sum(nextval('win_seq')) OVER w, ntile({}) OVER w "
                     "FROM win_input WINDOW w AS (ORDER BY id ROWS UNBOUNDED PRECEDING) ORDER BY id",
                     "CASE WHEN id = 1 THEN NULL ELSE nextval('win_seq')::int4 END"),
    "SELECT setval('win_seq',1,false)",
    first_null_ntile("SELECT id, sum(nextval('win_seq')) OVER w, ntile({}) OVER w "
                     "FROM win_input WINDOW w AS (ORDER BY (id + 1) / 2) ORDER BY id",
                     "CASE WHEN (id + 1) / 2 = 1 THEN NULL ELSE nextval('win_seq')::int4 END"),
    "SELECT id, cume_dist() OVER w, array_agg((id + 1) / 2) OVER w FROM win_input WINDOW w AS (ORDER BY (id + 1) / 2 RANGE BETWEEN CURRENT ROW AND CURRENT ROW) ORDER BY id",
    "SELECT setval('win_seq',1,false)",
    first_null_ntile("SELECT id, sum(nextval('win_seq')) OVER w, ntile({}) OVER w FROM win_input "
                     "WINDOW w AS (ORDER BY id RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY id",
                     "CASE WHEN id = 1 THEN NULL ELSE nextval('win_seq')::int4 END"),
    "SELECT id, percent_rank() OVER (PARTITION BY g ORDER BY v) FROM win_input ORDER BY id",
    "SELECT id, percent_rank() OVER (PARTITION BY g ORDER BY v), cume_dist() OVER (PARTITION BY g ORDER BY v) FROM win_input ORDER BY id",
    "SELECT id, percent_rank() OVER (ORDER BY g NULLS FIRST, v DESC), cume_dist() OVER (ORDER BY g NULLS FIRST, v DESC) FROM win_input ORDER BY id",
    "SELECT id, percent_rank() OVER w, cume_dist() OVER w, sum(v) OVER w FROM win_input WINDOW w AS (ORDER BY id RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY id",
    "SELECT id, percent_rank() OVER w, cume_dist() OVER w, count(*) OVER w FROM win_input WINDOW w AS (PARTITION BY g ORDER BY v ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) ORDER BY id",
    "SELECT row_number() OVER () WHERE false",
    "SELECT count(*) OVER () WHERE false",
    "SELECT count(*) OVER (),sum(v) OVER () FROM win_input ORDER BY id",
    "SELECT id,rank() OVER (PARTITION BY g ORDER BY v),dense_rank() OVER (PARTITION BY g ORDER BY v) FROM win_input ORDER BY id",
    "SELECT id,row_number() OVER (PARTITION BY g ORDER BY v,id) FROM win_input ORDER BY id",
    "SELECT id,sum(v) OVER (ORDER BY v DESC),rank() OVER (ORDER BY v DESC) FROM win_input ORDER BY id",
    "SELECT id,sum(v) OVER (ORDER BY v),sum(v) OVER (ORDER BY id DESC) FROM win_input ORDER BY id",
    "SELECT id,count(*) OVER w,sum(v) OVER w FROM win_input WINDOW w AS (PARTITION BY g ORDER BY v) ORDER BY id",
    "SELECT id,rank() OVER (w ORDER BY v) FROM win_input WINDOW w AS (PARTITION BY g) ORDER BY id",
    "SELECT sum(v) FROM win_input GROUP BY g WINDOW w AS (ORDER BY id)",
    "SELECT sum(v),count(*) OVER () FROM win_input GROUP BY g WINDOW w AS (PARTITION BY id)",
    "SELECT g,sum(v) FROM win_input GROUP BY g WINDOW w AS (ORDER BY g + 1) ORDER BY g",
    "SELECT g FROM win_input GROUP BY g WINDOW w AS (ORDER BY (SELECT win_input.id))",
    "SELECT sum(v) FROM win_input WINDOW w AS (ORDER BY v)",
    "SELECT g, (SELECT 1 WINDOW w AS (ORDER BY o.id)) FROM (VALUES (1, 2)) o(g,id) GROUP BY g",
    "SELECT g FROM (VALUES (1, 2)) o(g,id) GROUP BY g HAVING EXISTS (SELECT row_number() OVER () WINDOW w AS (ORDER BY o.id))",
    "SELECT g, (SELECT 1 WINDOW w AS (ORDER BY o.g)) FROM (VALUES (1, 2)) o(g,id) GROUP BY g",
    "SELECT g, (SELECT (SELECT 1 WINDOW w AS (ORDER BY o.id))) FROM (VALUES (1, 2)) o(g,id) GROUP BY g",
    "SELECT count(*) OVER (w PARTITION BY missing_column) WINDOW w AS ()",
    "SELECT count(*) OVER (w ORDER BY missing_column) WINDOW w AS (ORDER BY 1)",
    "SELECT count(*) OVER w2 WINDOW w AS (ROWS UNBOUNDED PRECEDING), w2 AS (w ORDER BY missing_column)",
    "SELECT count(*) OVER (w PARTITION BY 1) WINDOW w AS ()",
    "SELECT count(*) OVER (w ORDER BY 1) WINDOW w AS (ORDER BY 1)",
    "SELECT count(*) OVER (w ORDER BY 1/0) WINDOW w AS (ORDER BY 1)",
    """SELECT count(*) OVER (w ORDER BY a || b)
       FROM (SELECT 'x'::text COLLATE "C" AS a, 'y'::text COLLATE "POSIX" AS b) s
       WINDOW w AS (ORDER BY 1)""",
    """SELECT count(*) OVER (ORDER BY a || b)
       FROM (SELECT 'x'::text COLLATE "C" AS a, 'y'::text COLLATE "POSIX" AS b) s""",
    "SELECT count(*) OVER (w) WINDOW w AS (ROWS UNBOUNDED PRECEDING)",
    "SELECT pg_catalog.length('a') OVER (missing_window ORDER BY 1)",
    "SELECT missing_function(1) OVER missing_window",
    "SELECT length(missing_column) OVER missing_window",
    "SELECT count(*) OVER missing_window",
    "SELECT count(*) OVER (missing_window ORDER BY 1), missing_function(1)",
    "SELECT count(*) OVER missing_window, missing_function(1)",
    "SELECT count(*) OVER w, missing_function(1) WINDOW w AS (missing_window)",
    "SELECT count(*) OVER w WINDOW w AS (missing_window)",
    "SELECT missing_function(1) WINDOW w AS (), w AS ()",
    "SELECT 1 WINDOW w AS (), w AS ()",
    "SELECT DISTINCT count(*) OVER w WINDOW w AS () ORDER BY count(*) OVER ()",
    "SELECT DISTINCT count(*) OVER w WINDOW w AS () ORDER BY count(*) OVER (w)",
    "SELECT DISTINCT count(*) OVER w1 WINDOW w1 AS (), w2 AS () ORDER BY count(*) OVER w2",
    "SELECT lead(v) OVER missing_window FROM win_input",
    "SELECT pg_catalog.percent_rank(1) OVER missing_window",
    "SELECT cume_dist(missing_column) OVER missing_window",
    "SELECT cume_dist() FILTER (WHERE true) OVER missing_window",
    "SELECT percent_rank() OVER missing_window",
    "SELECT cume_dist(DISTINCT 1) OVER missing_window",
    "SELECT ntile('abc') OVER missing_window",
    "SELECT ntile(1.0) OVER missing_window",
    "SELECT ntile(1) FILTER (WHERE true) OVER missing_window",
    "SELECT ntile(1::smallint) OVER missing_window",
    "SELECT first_value('x') OVER missing_window",
    "SELECT last_value(missing_column) OVER missing_window",
    "SELECT first_value() OVER missing_window",
    "SELECT last_value(1) FILTER(WHERE true) OVER missing_window",
    "SELECT nth_value(1, 'abc') OVER missing_window",
    "SELECT nth_value('x', 1) OVER missing_window",
    "SELECT nth_value(1, 1::bigint) OVER missing_window",
    "SELECT nth_value(1, 1::smallint) OVER missing_window",
    "SELECT lead() OVER missing_window",
    "SELECT lead('x') OVER missing_window",
    "SELECT lag(1, 'abc') OVER missing_window",
    "SELECT lag(1, 1, 'bad') OVER missing_window",
    "SELECT lead('x', 1, 'y') OVER missing_window",
    "SELECT lead(1, 1, 'x'::text) OVER missing_window",
    "SELECT lead(1, 1, 1::bigint) OVER missing_window",
    "SELECT lag(missing_column, 1, 0) OVER missing_window",
    "SELECT pg_catalog.lag(1, 1, 0) FILTER (WHERE true) OVER missing_window",
    "SELECT sum('a'::text) OVER missing_window",
    "SELECT row_number(1) OVER missing_window",
    "SELECT count(*) FILTER (WHERE 1) OVER missing_window",
    "SELECT length('a') OVER w WINDOW w AS (ORDER BY 1)",
    "SELECT id,count(*) OVER w FROM win_input WINDOW w AS (ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) ORDER BY id",
    "SELECT id,rank() OVER w2 FROM win_input WINDOW w AS (PARTITION BY g),w2 AS (w ORDER BY v) ORDER BY id",
    "SELECT id, sum(v) OVER (ORDER BY id RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) FROM win_input ORDER BY id",
    "SELECT id, max(v) OVER (ORDER BY id RANGE BETWEEN CURRENT ROW AND 1 FOLLOWING) FROM win_input ORDER BY id",
    "SELECT sum(sum(v)) OVER (),count(*) OVER () FROM win_input GROUP BY g ORDER BY g",
    "SELECT g,rank() OVER (ORDER BY sum(v)) FROM win_input GROUP BY g ORDER BY g",
    "SELECT DISTINCT rank() OVER (ORDER BY g) FROM win_input ORDER BY rank() OVER (ORDER BY g)",
    "SELECT id FROM win_input ORDER BY row_number() OVER (ORDER BY id DESC)",
    "SELECT (SELECT sum(i.v) OVER () FROM win_input i WHERE i.id=o.id) FROM win_input o ORDER BY o.id",
    "SELECT (SELECT sum(o.v) OVER ()) FROM win_input o ORDER BY o.id",
    "SELECT EXISTS(SELECT rank() OVER (ORDER BY 1/0) FROM win_input)",
    "SELECT 1 WINDOW w AS (ORDER BY missing)",
    "SELECT row_number() OVER (ORDER BY 1)",
    "SELECT row_number() OVER (ORDER BY alias) AS alias",
    "SELECT 1 WHERE row_number() OVER ()=1",
    "SELECT sum(row_number() OVER ())",
    "SELECT sum(rank() OVER ()) OVER ()",
    "SELECT rank() OVER (ORDER BY row_number() OVER ())",
    "SELECT 1 GROUP BY row_number() OVER ()",
    "SELECT rank() OVER w WINDOW w AS (w)",
    "SELECT rank() OVER w WINDOW w AS (),w AS ()",
    "SELECT rank() OVER (w) WINDOW w AS (ROWS UNBOUNDED PRECEDING)",
    "SELECT rank() OVER (w PARTITION BY g) FROM win_input WINDOW w AS ()",
    "SELECT rank() OVER (w ORDER BY v) FROM win_input WINDOW w AS (ORDER BY id)",
    "SELECT rank() OVER ()+1",
    "SELECT row_number() OVER () = ANY (SELECT 1::bigint)",
    "SELECT DISTINCT row_number() OVER (ORDER BY id) = ANY (SELECT 1::bigint) FROM win_input ORDER BY row_number() OVER (ORDER BY id) = ANY (SELECT 1::bigint)",
    "SELECT id, row_number() OVER (ORDER BY id) <> ALL (SELECT 2::bigint) FROM win_input ORDER BY id",
    "SELECT id, row_number() OVER (ORDER BY id) = ANY (SELECT row_number() OVER () FROM win_input LIMIT 2) FROM win_input ORDER BY id",
    "SELECT count(*) OVER ()::text",
    "SELECT setval('win_seq',1,false)",
    "SELECT sum(nextval('win_seq')) OVER () FROM win_input LIMIT 1",
    "SELECT currval('win_seq')",
    "SELECT setval('win_seq',1,false)",
    "SELECT sum(nextval('win_seq')) OVER (ROWS UNBOUNDED PRECEDING) FROM win_input LIMIT 1",
    "SELECT currval('win_seq')",
    "SELECT setval('win_seq',1,false)",
    "SELECT row_number() OVER (ORDER BY nextval('win_seq')),rank() OVER (ORDER BY nextval('win_seq')) FROM win_input ORDER BY id",
    "SELECT currval('win_seq')",
    "SELECT setval('win_seq',1,false)",
    "SELECT sum(nextval('win_seq')) OVER (ORDER BY id ROWS UNBOUNDED PRECEDING),sum(nextval('win_seq')) OVER (ORDER BY id ROWS UNBOUNDED PRECEDING) FROM win_input ORDER BY id",
    "SELECT currval('win_seq')",
    "SELECT setval('win_seq',1,false)",
    "SELECT sum(nextval('win_seq')) OVER (ORDER BY id ROWS UNBOUNDED PRECEDING) AS s FROM win_input ORDER BY sum(nextval('win_seq')) OVER (ORDER BY id ROWS UNBOUNDED PRECEDING)",
    "SELECT currval('win_seq')",
    "SELECT setval('win_seq',1,false)",
    "SELECT 1 FROM win_input WINDOW w AS(ORDER BY nextval('win_seq'))",
    "SELECT currval('win_seq')",
    "SELECT 1 FROM win_input WINDOW w AS(ORDER BY 1/0)",
    # Ordered partitions ending in NULL and a late inversion of a volatile key.
    "SELECT id, lead(label) OVER (PARTITION BY g ORDER BY -id DESC) FROM win_input ORDER BY id",
    "SELECT setval('win_seq',1,false)",
    "SELECT id, lead(label) OVER (ORDER BY nextval('win_seq') - CASE WHEN id=6 THEN 10 ELSE 0 END) "
    "FROM win_input ORDER BY id",
    "SELECT currval('win_seq')",
]

CASES += [
    "SELECT setval('win_seq',1,false)",
    "SELECT DISTINCT sum(nextval('win_seq')) OVER (ORDER BY id ROWS UNBOUNDED PRECEDING) FROM win_input ORDER BY sum(nextval('win_seq')) OVER (ORDER BY id ROWS UNBOUNDED PRECEDING)",
    "SELECT currval('win_seq')",
    "SELECT setval('win_seq',1,false)",
    "SELECT sum(nextval('win_seq')) OVER (ORDER BY v) FROM win_input LIMIT 1",
    "SELECT currval('win_seq')",
    "SELECT setval('win_seq',1,false)",
    "SELECT row_number() OVER () FROM (SELECT nextval('win_seq') AS x FROM win_input) d LIMIT 1",
    "SELECT currval('win_seq')",
    "SELECT id,rank() OVER (PARTITION BY (SELECT g) ORDER BY (SELECT v)) FROM win_input ORDER BY id",
    "SELECT g,sum(v) OVER () FROM win_input GROUP BY g",
    "SELECT rank() OVER (ORDER BY v) FROM win_input GROUP BY g",
    "SELECT row_number() OVER (ORDER BY pg_get_publication_tables('unused'))",
    "SELECT rank() OVER w FROM win_input WINDOW w AS (ORDER BY v),unused AS (PARTITION BY missing)",
]

for sql in (
    "SELECT nextval('win_seq') AS n,row_number() OVER(ORDER BY nextval('win_seq')) FROM win_input ORDER BY n",
    "SELECT nextval('win_seq')+1 AS n,row_number() OVER(ORDER BY nextval('win_seq')) FROM win_input ORDER BY n",
    "SELECT id,sum(v) OVER(ORDER BY nextval('win_seq') ROWS UNBOUNDED PRECEDING),sum(v) OVER(ORDER BY nextval('win_seq') ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) FROM win_input ORDER BY id",
    "SELECT sum(nextval('win_seq')) OVER(ORDER BY nextval('win_seq')) FROM win_input ORDER BY id",
    "SELECT sum(nextval('win_seq')+1) OVER(ORDER BY nextval('win_seq')) FROM win_input ORDER BY id",
    "SELECT rank() OVER(PARTITION BY nextval('win_seq') ORDER BY nextval('win_seq')) FROM win_input ORDER BY id",
    "SELECT sum(nextval('win_seq')),rank() OVER(ORDER BY sum(nextval('win_seq'))) FROM win_input",
    "SELECT rank() OVER(ORDER BY sum(nextval('win_seq'))),sum(nextval('win_seq')) FROM win_input",
    "SELECT sum(nextval('win_seq')) AS a,sum(nextval('win_seq')) AS b,rank() OVER(ORDER BY sum(nextval('win_seq'))) FROM win_input",
    "SELECT sum(nextval('win_seq')) AS a,rank() OVER w FROM win_input WINDOW w AS(ORDER BY sum(nextval('win_seq')))",
    "SELECT (SELECT nextval('win_seq')+o.id*0)+1,row_number() OVER(ORDER BY (SELECT nextval('win_seq')+o.id*0)) FROM win_input o ORDER BY o.id",
    "SELECT sum((SELECT nextval('win_seq')::int4+o.id*0)) OVER(ORDER BY (SELECT nextval('win_seq')::int4+o.id*0)) FROM win_input o ORDER BY o.id",
    "SELECT (SELECT nextval('win_seq')+o.id*0) AS n,row_number() OVER(ORDER BY (SELECT nextval('win_seq')+o.id*0)) FROM win_input o ORDER BY o.id",
    "SELECT sum(sum(nextval('win_seq')::int4)) OVER(),sum(sum(nextval('win_seq')::int4)) OVER() FROM win_input",
):
    CASES.extend(("SELECT setval('win_seq',1,false)", sql, "SELECT currval('win_seq')"))

CASES += [
    "CREATE FUNCTION public.lead(integer) RETURNS integer LANGUAGE SQL AS 'SELECT $1 + 100'",
    "SELECT lead(1) OVER ()",
    "SELECT pg_catalog.lead(1) OVER ()",
    "DROP FUNCTION public.lead(integer)",
    'SELECT row_number() OVER ("partition") WINDOW "partition" AS ()',
    'SELECT row_number() OVER "order" WINDOW "order" AS ()',
    "SELECT row_number()",
    "SELECT row_number(1)",
    "SELECT length('x') filter",
    "SELECT length('x') AS filter",
    'SELECT length(\'x\') "filter"',
    "SELECT filter.id FROM win_input filter ORDER BY filter.id",
    "SELECT length('x') OVER ()",
    "SELECT no_such_function() OVER ()",
    "SELECT setval('win_seq',1,false)",
    "SELECT row_number() OVER(ORDER BY 1) FROM (SELECT nextval('win_seq') AS x FROM win_input) d LIMIT 1",
    "SELECT currval('win_seq')",
    "SELECT setval('win_seq',1,false)",
    "SELECT row_number() OVER(ORDER BY (SELECT 1)) FROM (SELECT nextval('win_seq') AS x FROM win_input) d LIMIT 1",
    "SELECT currval('win_seq')",
    "SELECT sum(DISTINCT v) OVER() FROM win_input",
]

for datatype, high in (("int2", 32767), ("int4", 2147483647), ("int8", 9223372036854775807)):
    # The first peer total exceeds the input width, including for bigint.
    source = (f"(VALUES (1,1,{high}::{datatype}),(2,1,{high}::{datatype}),"
              f"(3,2,NULL::{datatype}),(4,4,(-7)::{datatype}),(5,5,2::{datatype}),"
              f"(6,5,1::{datatype})) s(id,k,v)")
    for frame in ("1 PRECEDING AND CURRENT ROW", "1 FOLLOWING AND 2 FOLLOWING"):
        CASES.append(f"SELECT id,avg(v) OVER w,avg(v) FILTER (WHERE id > 2) OVER w,"
                     f"sum(v) OVER w,count(v) OVER w FROM {source} "
                     f"WINDOW w AS (ORDER BY k RANGE BETWEEN {frame}) ORDER BY id")
        # At key 3 the frame retains key 2 while removing both key-1 peers.
        # FILTER must also protect outgoing rows from overflowing v + 1.
        overlapping = source.replace("(4,4,", "(4,3,")
        CASES.append(f"SELECT id,avg(v + 1) FILTER (WHERE id > 2) OVER w,"
                     f"sum(coalesce(v - 1,-1)) OVER w,count(v * 1) OVER w FROM {overlapping} "
                     f"WINDOW w AS (ORDER BY k RANGE BETWEEN {frame}) ORDER BY id")

for mode in ("ROWS", "RANGE"):
    for tail in ("CURRENT ROW", "UNBOUNDED FOLLOWING"):
        for expression in ("sum(v)", "count(*)", "array_agg(v::text)"):
            ordering = "v,id" if mode == "ROWS" else "v"
            CASES.append(f"SELECT id,{expression} OVER (PARTITION BY g ORDER BY {ordering} {mode} BETWEEN UNBOUNDED PRECEDING AND {tail}) FROM win_input ORDER BY id")

rng = random.Random(742103)
for trial in range(30):
    rows = [(i, rng.choice(("1", "2", "NULL::int4")), rng.choice(("-3", "0", "2", "2", "NULL::int4")))
            for i in range(1, rng.randrange(2, 10))]
    source = " UNION ALL ".join(f"SELECT {i} AS id,{g} AS g,{v} AS v" for i, g, v in rows)
    mode = rng.choice(("ROWS", "RANGE"))
    tail = rng.choice(("CURRENT ROW", "UNBOUNDED FOLLOWING"))
    ordering = "v,id" if mode == "ROWS" else "v"
    CASES.append(f"SELECT id,sum(v) OVER(PARTITION BY g ORDER BY {ordering} {mode} BETWEEN UNBOUNDED PRECEDING AND {tail}),rank() OVER(PARTITION BY g ORDER BY v),dense_rank() OVER(PARTITION BY g ORDER BY v) FROM ({source}) d ORDER BY id")


def check_resumed_windows(peers):
    name = b"window_portal"
    sql_prefix = "SELECT id,rank() OVER w,dense_rank() OVER w,sum(v) OVER w FROM win_input WINDOW w AS "
    for frame in ("ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW",
                  "RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW",
                  "ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING"):
        sql = sql_prefix + f"(PARTITION BY g ORDER BY v {frame}) ORDER BY g,v,id"
        expected = peers[0].query(sql)
        for peer in peers:
            peer.query("BEGIN")
        expect_kinds(compare(peers, [parse(sql, ()), bind((), portal=name)],
                             frame), [b"1", b"2", b"Z"])
        rows = []
        for _ in expected:
            result = compare(peers, [execute(1, name)], frame)
            expect_kinds(result, [b"D", b"s", b"Z"])
            rows.append(peers[0].data_row(result[0][1]))
        assert rows == expected, (frame, rows, expected)
        expect_kinds(compare(peers, [execute(1, name)], frame), [b"C", b"Z"])
        expect_kinds(compare(peers, [close_portal(name)], frame), [b"3", b"Z"])
        for peer in peers:
            peer.query("COMMIT")
    print("windows: resumed ROWS, RANGE peers and whole partitions PASS", flush=True)


def check_moving_extrema_spill(peers, base, socket):
    # Two bigint queues fit at most 4,080 candidates apiece. Start with
    # narrow frames, then add a single large peer group and remove it.
    sql = (
        "SELECT i,min(v) OVER w,max(v) FILTER (WHERE v>3) OVER w,count(v) OVER w "
        "FROM (SELECT i,CASE WHEN i BETWEEN 501 AND 4700 THEN 501 ELSE i END AS k,"
        "CASE WHEN i%4=0 THEN NULL ELSE (i%19)::bigint END AS v "
        "FROM generate_series(1,5000) g(i)) s "
        "WINDOW w AS (ORDER BY k RANGE BETWEEN 23 PRECEDING AND CURRENT ROW) ORDER BY i"
    )
    before = spill_counter(base, socket)
    for peer in peers:
        peer.query("BEGIN")
        peer.query("SET LOCAL work_mem = '64kB'")
    expected, actual = [peer.query(sql) for peer in peers]
    assert len(expected) == 5000 and expected == actual
    assert spill_counter(base, socket) > before
    # A private scan can pass the source slots and aggregate results
    # straight to the final sort. Exercise both spill and resident replay.
    for peer in peers:
        peer.query("CREATE TABLE win_extrema(i integer, v bigint)")
        peer.query("INSERT INTO win_extrema SELECT i, CASE WHEN i%4=0 THEN NULL ELSE i%19 END "
                   "FROM generate_series(1,5000) g(i)")
    sql = ("SELECT i, v, min(v) OVER w, max(v) FILTER (WHERE v>3) OVER w, i, count(v) OVER w "
           "FROM win_extrema WINDOW w AS (PARTITION BY i%10 ORDER BY i DESC "
           "RANGE BETWEEN 23 PRECEDING AND 2 FOLLOWING) ORDER BY i")
    # Reorder and repeat window outputs. The final sort reads i from
    # the current scan row even though it is absent from the projection.
    endpoints = ("SELECT nth_value(v, 3) OVER w, first_value(i) OVER w, last_value(v) OVER w, "
                 "nth_value(v, 3) OVER w FROM win_extrema "
                 "WINDOW w AS (PARTITION BY i%10 ORDER BY i DESC) ORDER BY i")
    mixed = ("SELECT rank() OVER w, lag(v, 0) OVER w, sum(i) FILTER (WHERE v>3) OVER w, "
             "dense_rank() OVER w, rank() OVER w FROM win_extrema "
             "WINDOW w AS (PARTITION BY v ORDER BY i/70) ORDER BY i")
    stacked = ("SELECT i, rank() OVER (PARTITION BY i%10 ORDER BY i DESC), "
               "sum(v) OVER (PARTITION BY i%10 ORDER BY i DESC), "
               "lag(v) OVER (PARTITION BY i%10 ORDER BY i DESC ROWS UNBOUNDED PRECEDING) "
               "FROM win_extrema ORDER BY i%10, i DESC")
    # Keep the buffered LEAD result intact while a second stage reorders
    # and fills another slot in the same row.
    reordered = ("SELECT i, v, lead(v, 7) OVER (ORDER BY i), "
                 "sum(i) OVER (ORDER BY i DESC ROWS UNBOUNDED PRECEDING) "
                 "FROM win_extrema ORDER BY i")
    incremental = ("SELECT i, sum(i) OVER (PARTITION BY i%2 ORDER BY i DESC), "
                   "count(*) OVER (PARTITION BY i%2 ORDER BY i) FROM win_extrema "
                   "ORDER BY i%2, i LIMIT 2701")
    for memory in ("64kB", "4MB"):
        for peer in peers:
            peer.query(f"SET LOCAL work_mem = '{memory}'")
        for statement in (sql, endpoints, mixed, stacked, reordered):
            expected, actual = [peer.query(statement) for peer in peers]
            assert len(expected) == 5000 and expected == actual, statement
        expected, actual = [peer.query(incremental) for peer in peers]
        assert len(expected) == 2701 and expected == actual, incremental
    for peer in peers:
        peer.query("COMMIT")
    assert_no_spill_files(base, socket)


def check_resumed_distribution_windows(peers, base, socket):
    name = b"distribution_window"
    sql = (
        "SELECT rank() OVER w, percent_rank() OVER w, cume_dist() OVER w, ntile($1) OVER w, sum(id) OVER w "
        "FROM generate_series(1,2048) AS rows(id) "
        "WINDOW w AS (PARTITION BY id % 2 ORDER BY id % 29 RANGE BETWEEN CURRENT ROW AND CURRENT ROW)"
    )
    for peer in peers:
        peer.query("BEGIN")
        peer.query("SET LOCAL work_mem = '64kB'")
    expect_kinds(compare(peers, [
        parse(sql, ()), describe(b"S"), bind((1,), (b"13",), portal=name), describe(b"P" + name),
    ], "distribution binary description"), [b"1", b"t", b"T", b"2", b"T", b"Z"])
    expect_kinds(compare(peers, [execute(701, name)], "distribution binary first execute"),
                 [b"D"] * 701 + [b"s", b"Z"])
    # The first Execute prepares the sort. The second crosses into the next
    # 1024-row partition, so its spill delta witnesses partition replay.
    before_second_partition = spill_counter(base, socket)
    expect_kinds(compare(peers, [execute(701, name)], "distribution binary second execute"),
                 [b"D"] * 701 + [b"s", b"Z"])
    assert spill_counter(base, socket) > before_second_partition
    expect_kinds(compare(peers, [execute(701, name)], "distribution binary completion"),
                 [b"D"] * 646 + [b"C", b"Z"])
    for peer in peers:
        peer.query("COMMIT")
    assert_no_spill_files(base, socket)
    print("windows: spilled distribution windows, binary Describe and resume PASS", flush=True)


def check_resumed_relative_windows(peers, base, socket):
    name = b"relative_window"
    sql = (
        "SELECT lead(id, 17, -1) OVER w, "
        "lead(CASE WHEN id % 2 = 1 AND id % 101 = 0 THEN id END, 2, -id) IGNORE NULLS OVER w, "
        "lag(CASE WHEN id % 7 = 0 THEN NULL ELSE payload END, id % 23) IGNORE NULLS OVER w, "
        "first_value(payload) RESPECT NULLS OVER w, last_value(id) OVER w, nth_value(id, 4) OVER w, "
        "avg(id) FILTER (WHERE id % 3 <> 0) OVER w "
        f"FROM (SELECT id, '{'x' * 500}'::text || id::text AS payload "
        "FROM generate_series(1,2048) AS rows(id)) AS input "
        "WINDOW w AS (PARTITION BY id % 2 ORDER BY id RANGE BETWEEN 9 PRECEDING AND 5 FOLLOWING)"
    )
    for peer in peers:
        peer.query("BEGIN")
        peer.query("SET LOCAL work_mem = '64kB'")
    expect_kinds(compare(peers, [parse(sql, ()), bind((1,), portal=name)], "relative bind"),
                 [b"1", b"2", b"Z"])
    expect_kinds(compare(peers, [execute(701, name)], "relative first execute"),
                 [b"D"] * 701 + [b"s", b"Z"])
    before_second_partition = spill_counter(base, socket)
    expect_kinds(compare(peers, [execute(701, name)], "relative second execute"),
                 [b"D"] * 701 + [b"s", b"Z"])
    assert spill_counter(base, socket) > before_second_partition
    expect_kinds(compare(peers, [execute(701, name)], "relative completion"),
                 [b"D"] * 646 + [b"C", b"Z"])
    sql = ("SELECT lead(id, distance) OVER w, lag(id, distance) OVER w, sum(id) OVER w "
           "FROM (SELECT id, id % 19 AS distance FROM generate_series(1,2048) AS rows(id)) AS input "
           "WINDOW w AS (PARTITION BY id % 2 ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)")
    name = b"whole_relative_window"
    before_first_partition = spill_counter(base, socket)
    expect_kinds(compare(peers, [parse(sql, ()), bind((1,), portal=name), execute(701, name)], "whole relative start"),
                 [b"1", b"2"] + [b"D"] * 701 + [b"s", b"Z"])
    assert spill_counter(base, socket) > before_first_partition
    expect_kinds(compare(peers, [execute(0, name)], "whole relative completion"),
                 [b"D"] * 1347 + [b"C", b"Z"])
    # This sort fits in one packed run. Expanded partition replay would spill.
    sql = ("SELECT lead(id, id % 17) OVER w, lag(id, id % 23) OVER w, "
           "nth_value(id, 9) OVER w FROM generate_series(1,800) AS rows(id) "
           "WINDOW w AS (ORDER BY id DESC)")
    name = b"resident_relative_window"
    before = spill_counter(base, socket)
    expect_kinds(compare(peers, [parse(sql, ()), bind((1,), portal=name), execute(397, name)],
                         "resident window start"), [b"1", b"2"] + [b"D"] * 397 + [b"s", b"Z"])
    expect_kinds(compare(peers, [execute(0, name)], "resident window completion"),
                 [b"D"] * 403 + [b"C", b"Z"])
    assert spill_counter(base, socket) == before
    # Resume three rows before the boundary and cross it in a single Execute.
    sql = ("SELECT id, lead(id, id % 17, -1) OVER w, lag(id, id % 23, -id) OVER w, "
           "sum(id) OVER w FROM generate_series(1,800) AS rows(id) "
           "WINDOW w AS (PARTITION BY id % 2 ORDER BY id DESC)")
    name = b"resident_partitions"
    expect_kinds(compare(peers, [parse(sql, ()), bind((1,), portal=name), execute(397, name)],
                         "first resident partition"), [b"1", b"2"] + [b"D"] * 397 + [b"s", b"Z"])
    expect_kinds(compare(peers, [execute(13, name)], "cross resident partition"),
                 [b"D"] * 13 + [b"s", b"Z"])
    expect_kinds(compare(peers, [execute(0, name)], "finish resident partitions"),
                 [b"D"] * 390 + [b"C", b"Z"])
    assert spill_counter(base, socket) == before
    # The final sort keeps each projected result and reads the unprojected
    # tie breaker before the window reader advances to another row.
    sql = ("SELECT lead(id % 7, 2, -1) OVER w, lag(id, id % 23, -id) OVER w "
           "FROM generate_series(1,4096) AS rows(id) "
           "WINDOW w AS (PARTITION BY id % 5 ORDER BY id) ORDER BY 1, id DESC")
    name = b"sorted_relative_window"
    expect_kinds(compare(peers, [parse(sql, ()), bind((1,), portal=name), execute(0, name)],
                         "sorted relative results"), [b"1", b"2"] + [b"D"] * 4096 + [b"C", b"Z"])
    expect_kinds(compare(peers, [close_portal(name)], "close sorted results"), [b"3", b"Z"])
    assert spill_counter(base, socket) > before
    before = spill_counter(base, socket)
    # Compare the synchronous wire projection with the resumable path.
    # Suspend inside a peer group and resume across a partition.
    sql = ("SELECT sum(id) OVER w, min(id) OVER w, sum(id) OVER w "
           "FROM generate_series(1,4096) AS rows(id) "
           "WINDOW w AS (PARTITION BY id % 2 ORDER BY id % 29 RANGE BETWEEN 3 PRECEDING AND CURRENT ROW)")
    name = b"aggregate_range"
    expect_kinds(compare(peers, [parse(sql, ()), bind((1,), portal=name), execute(0, name)],
                         "range aggregate unbounded"), [b"1", b"2"] + [b"D"] * 4096 + [b"C", b"Z"])
    expect_kinds(compare(peers, [close_portal(name)], "close range aggregate"), [b"3", b"Z"])
    expect_kinds(compare(peers, [parse(sql, ()), bind((1,), portal=name), execute(2045, name)],
                         "range aggregate start"), [b"1", b"2"] + [b"D"] * 2045 + [b"s", b"Z"])
    expect_kinds(compare(peers, [execute(13, name)], "range aggregate boundary"),
                 [b"D"] * 13 + [b"s", b"Z"])
    expect_kinds(compare(peers, [execute(0, name)], "range aggregate finish"),
                 [b"D"] * 2038 + [b"C", b"Z"])
    assert spill_counter(base, socket) > before
    for peer in peers:
        peer.query("COMMIT")
    assert_no_spill_files(base, socket)
    print("windows: indexed relative and frame windows, binary resume and cleanup PASS", flush=True)


def check_named_window_view_round_trip(peers):
    cases = (
        ("win_named", "b", "a", "a AS (ORDER BY id), b AS (ORDER BY id)"),
        ("win_inherited", "(b ORDER BY id)", "(a ORDER BY id)", "a AS (), b AS ()"),
        (
            "win_inherited_volatile",
            "(b)",
            "(a)",
            "a AS (ORDER BY nextval('win_seq') % 3), "
            "b AS (ORDER BY nextval('win_seq') % 4)",
        ),
        (
            "win_inheritance_chain",
            "child",
            "(parent ORDER BY id)",
            "parent AS (PARTITION BY g), child AS (parent ORDER BY id)",
        ),
    )
    for name, bucket_window, sum_window, declarations in cases:
        observations = []
        for peer in peers:
            peer.query(
                f"CREATE VIEW {name} AS SELECT id, "
                f"ntile(nextval('win_seq')::int4) OVER {bucket_window}, "
                f"sum(nextval('win_seq')) OVER {sum_window} FROM win_input "
                f"WINDOW {declarations} ORDER BY id"
            )
            definition, = peer.query(f"SELECT pg_get_viewdef('{name}'::regclass)")[0]
            peer.query("SELECT setval('win_seq',1,false)")
            original = peer.query(f"SELECT * FROM {name}")
            peer.query("SELECT setval('win_seq',1,false)")
            restored = peer.query(definition)
            assert restored == original, (definition, original, restored)
            observations.append(restored)
        assert observations[0] == observations[1], (name, observations)
    for peer in peers:
        peer.query(
            "CREATE VIEW win_grouped_cte AS WITH grouped AS ("
            "SELECT g, sum(v) AS total, rank() OVER (w) AS position "
            'FROM win_input GROUP BY g WINDOW "Order" AS (ORDER BY sum(v)), w AS ("Order")'
            ") SELECT * FROM grouped ORDER BY g"
        )
        definition, = peer.query("SELECT pg_get_viewdef('win_grouped_cte'::regclass)")[0]
        assert peer.query(definition) == peer.query("SELECT * FROM win_grouped_cte"), definition
    for peer in peers:
        peer.query("CREATE TABLE win_unused_input(id int, unused_key int)")
        peer.query(
            "CREATE VIEW win_unused AS SELECT id FROM win_unused_input "
            "WINDOW unused AS (ORDER BY unused_key RANGE (1 / 0) PRECEDING)"
        )
        for pretty in ("false", "true"):
            definition, = peer.query(f"SELECT pg_get_viewdef('win_unused'::regclass, {pretty})")[0]
            assert peer.observe(definition) == ("error", "22012"), definition
        drop = "ALTER TABLE win_unused_input DROP COLUMN unused_key"
        assert peer.observe(drop) == ("error", "2BP01"), drop
    print("windows: named view definition round trip PASS", flush=True)


def check_window_costs(peers):
    """Compare WindowAgg estimates on ten equally sized groups."""
    for peer in peers:
        peer.query("CREATE TABLE win_cost(k integer, v integer)")
        peer.query("INSERT INTO win_cost SELECT i%10,i FROM generate_series(1,1000) g(i)")
        peer.query("ANALYZE win_cost")
        # OFFSET keeps C from inlining this routine and losing its declared cost.
        peer.query("CREATE FUNCTION win_add(integer) RETURNS integer LANGUAGE SQL "
                   "VOLATILE COST 7 AS 'SELECT $1 + 1 OFFSET 0'")

    def window_plan(peer, sql, analyze=True):
        prefix = "EXPLAIN (ANALYZE, FORMAT JSON) " if analyze else "EXPLAIN (FORMAT JSON) "
        node = json.loads(peer.query(prefix + sql)[0][0])[0]["Plan"]
        while node["Node Type"] == "Project":
            node = node["Plans"][0]
        assert node["Node Type"] == "WindowAgg", node
        return node

    def window_node(peer, expression, table="win_cost", rows=1000):
        node = window_plan(peer, f"SELECT {expression} FROM {table}")
        assert node["Plan Rows"] == node["Actual Rows"] == rows, node
        return node

    def costs(peer, expression, table="win_cost", rows=1000):
        node = window_node(peer, expression, table, rows)
        return node["Startup Cost"], node["Total Cost"]

    # Compare the WindowAgg below Limit, including the first prefix group's sort.
    limited = ("EXPLAIN (FORMAT JSON) SELECT sum(v) OVER (PARTITION BY k ORDER BY v), "
               "count(*) OVER (PARTITION BY k ORDER BY v DESC) FROM win_cost LIMIT 1")
    plans = [json.loads(peer.query(limited)[0][0])[0]["Plan"]["Plans"][0] for peer in peers]
    for key in ("Startup Cost", "Total Cost"):
        assert abs(plans[0][key] - plans[1][key]) <= 0.02, (key, plans)

    for expression in (
        "count(*) OVER ()",
        "sum(v) OVER (PARTITION BY k)",
        "sum(v) OVER (PARTITION BY k*2+1)",
        "sum(v) OVER (ORDER BY k+1 DESC)",
        "sum(v) OVER (ORDER BY k+1, k+1)",
        "sum(v) OVER (PARTITION BY abs(k) ORDER BY v+1)",
        "sum(v) OVER (ORDER BY k::bigint)",
        "sum(v) OVER (ORDER BY k+v)",
        "sum(v) OVER (ORDER BY k>3)",
        "sum(v) OVER (ORDER BY win_add(1))",
        "sum(v) OVER (ORDER BY win_add(k))",
        "sum(v) OVER (ORDER BY k+1), max(v) OVER (ORDER BY k+1)",
        "sum(v) OVER (ORDER BY k+1), max(v) OVER (ORDER BY k+1 DESC)",
        "sum(v) OVER (ORDER BY v), max(v) OVER (ORDER BY v DESC), count(*) OVER ()",
        "count(*) OVER (ORDER BY k)",
        "last_value(v) OVER ()",
        "first_value(v) OVER (ORDER BY k), lag(v) OVER (ORDER BY k)",
        "lead(v + 1, 3, k * 2) OVER (ORDER BY k)",
        "nth_value(v, 20) OVER (ORDER BY k)",
        "nth_value(v, 300) IGNORE NULLS OVER (ORDER BY k)",
        "lead(k) OVER (ORDER BY k RANGE BETWEEN 10 PRECEDING AND CURRENT ROW)",
        "first_value(k) OVER (ORDER BY k RANGE BETWEEN CURRENT ROW AND 2 FOLLOWING)",
        "last_value(k) OVER (ORDER BY k RANGE BETWEEN 1 FOLLOWING AND 2 FOLLOWING)",
        "nth_value(k,120) OVER (ORDER BY k RANGE BETWEEN 1 FOLLOWING AND 2 FOLLOWING)",
        "last_value(v) OVER (ORDER BY v DESC RANGE BETWEEN 10 PRECEDING AND CURRENT ROW)",
        "last_value(v) OVER (ORDER BY v RANGE BETWEEN 2 PRECEDING AND 2000 FOLLOWING)",
        "lead(v) OVER (), sum(v) OVER ()",
        "lead(v, k) OVER (), sum(v) OVER ()",
        "first_value(v) IGNORE NULLS OVER (), count(*) OVER ()",
        "last_value(v) IGNORE NULLS OVER ()",
        "count(*) FILTER (WHERE v > 100 AND k < 5) OVER ()",
        "sum(v * 2 + k) FILTER (WHERE v > 100) OVER (PARTITION BY k)",
        "sum(v + k) OVER (ORDER BY k), count(*) FILTER (WHERE k IS NOT NULL) OVER (ORDER BY k)",
        "max(abs(k + v)::bigint) OVER ()",
        "sum(mod(abs(v), k + 1)) FILTER (WHERE abs(k) > 1) OVER (PARTITION BY k)",
        "sum(abs(win_add(v))) OVER ()",
        "count(v::oid) OVER (), count(v::smallint) OVER (), avg(v::numeric) OVER ()",
        "sum(length(v::text)) OVER ()",
        "count(v::bigint::text::integer) OVER (PARTITION BY k)",
        "count(v::varchar(4)) OVER ()",
        "count(v::varchar(4)::varchar(6)) OVER ()",
        "count(v::varchar(6)::varchar(4)) OVER ()",
        "count(v::numeric(6,1)::numeric(8,1)) OVER ()",
        "count(v::numeric(8,1)::numeric(6,1)) OVER ()",
        "count(v::numeric(6,1)::numeric(8,2)) OVER ()",
        "count(*) FILTER (WHERE (k > 0)::text = 'true') OVER ()",
        "sum(CASE WHEN k > 0 THEN abs(v) ELSE coalesce(k, v) END) OVER ()",
        "sum(CASE abs(k) WHEN 1 THEN v ELSE k + 1 END) OVER ()",
        "max(greatest(k, least(v, k + 1))) OVER ()",
        "lead(abs(k), 1, abs(v)) OVER (ORDER BY k)",
    ):
        reference, native = [costs(peer, expression) for peer in peers]
        assert all(abs(a - b) <= 0.02 for a, b in zip(reference, native)), (expression, reference, native)
    # The upper ROWS prefix can emit the first row immediately. PostgreSQL
    # includes another input row for lookahead in its startup estimate.
    stacked = ("sum(v) OVER (ORDER BY k+1), "
               "max(v) OVER (ORDER BY k+1 ROWS UNBOUNDED PRECEDING)")
    reference, native = [costs(peer, stacked) for peer in peers]
    assert abs(reference[1] - native[1]) <= 0.02, (reference, native)
    assert native[0] == costs(peers[1], "sum(v) OVER (ORDER BY k+1)")[0], native
    # A new blocking sort consumes the whole lower stage. PostgreSQL may
    # schedule the stages in reverse, so check native first-peer demand
    # separately. The two sorts have identical CPU costs on this fixture.
    for lower, upper, extra_target in (("k", "v", 0), ("v", "k", 0), ("k+1", "v+1", 1000 * 0.0025)):
        expression = f"sum(v) OVER (ORDER BY {lower}), max(v) OVER (ORDER BY {upper})"
        reference, native = [costs(peer, expression) for peer in peers]
        assert abs(reference[1] - native[1]) <= 0.02, (expression, reference, native)
        alone = costs(peers[1], f"max(v) OVER (ORDER BY {upper})")
        # Computed keys are projected together below the stack and their
        # target costs are charged again after startup at each level.
        assert abs((native[1] - native[0]) - (alone[1] - alone[0]) - extra_target) <= 0.02, (
            expression, native, alone)
    # Native distribution functions read the partition before emitting a row.
    # C estimates startup from the normalized ROWS frame alone.
    reference, native = [costs(peer, "cume_dist() OVER (PARTITION BY k ORDER BY v)") for peer in peers]
    assert reference[0] < native[0] < native[1] and abs(reference[1] - native[1]) <= 0.02, (reference, native)
    # Stay below the native 300-row reservoir so both halves are sampled exactly.
    for peer in peers:
        peer.query("CREATE TABLE win_nulls(e integer, o integer, z integer, d integer, "
                   "step integer, skew integer, seq integer, mixed integer, rare integer, delta integer)")
        peer.query("INSERT INTO win_nulls SELECT CASE WHEN i%2=0 THEN i END, "
                   "CASE WHEN i%2=1 THEN i END, NULL, CASE WHEN i%5<3 THEN i END, "
                   "40, CASE i%4 WHEN 0 THEN -20 WHEN 1 THEN 500 WHEN 2 THEN 0 END, i, "
                   "CASE WHEN i<=100 THEN -1 ELSE i-100 END, CASE WHEN i=1 THEN 1 ELSE 2 END, "
                   "CASE WHEN i%8<4 THEN 10 ELSE -10 END "
                   "FROM generate_series(1,200) g(i)")
        peer.query("ANALYZE win_nulls")

    def check_demand(expression, demand, table="win_cost", rows=1000, estimated=None):
        # Native lookup reads through the furthest requested row, capped at
        # partition cardinality. C estimates the whole unordered frame.
        reference, native = [costs(peer, expression, table, rows) for peer in peers]
        assert abs(reference[1] - native[1]) <= 0.02, (expression, reference, native)
        sql = f"EXPLAIN (ANALYZE, FORMAT JSON) SELECT {expression} FROM {table} LIMIT 1"
        scan = json.loads(peers[1].query(sql)[0][0])[0]["Plan"]
        while scan.get("Plans"):
            scan = scan["Plans"][0]
        assert scan["Node Type"] == "Seq Scan" and scan["Actual Rows"] == demand, (expression, scan)
        expected = demand if estimated is None else estimated
        # A half-row mean may round either way with floating-point frequencies.
        tolerance = 0.006 + abs(expected - round(expected)) * native[1] / rows
        assert abs(native[0] - native[1] * (expected - 1) / rows) <= tolerance, (expression, native)

    for expression, demand in (
        ("first_value(v) OVER ()", 1),
        ("lag(v, -101) OVER ()", 102),
        ("lead(v, 300) OVER (), nth_value(v, 501) OVER ()", 501),
        ("lead(v, 2000) OVER ()", 1000),
        ("first_value(v) IGNORE NULLS OVER ()", 1),
        ("first_value(v + k) IGNORE NULLS OVER ()", 1),
    ):
        check_demand(expression, demand)
    # The exact means require all ten k values to have equal weight.
    # ANALYZE samples only 300 of win_cost's 1,000 rows.
    for peer in peers:
        peer.query("CREATE TABLE win_offsets(k integer, v integer)")
        peer.query("INSERT INTO win_offsets SELECT i%10,i FROM generate_series(1,200) g(i)")
        peer.query("ANALYZE win_offsets")
    check_demand("lead(v, k * 2) OVER ()", 3, "win_offsets", 200, estimated=10)
    check_demand("lead(v, k + 1) OVER ()", 3, "win_offsets", 200, estimated=6.5)
    # A full period contributes residues 0..16. Offsets read forward
    # for LEAD, while LAG never looks ahead for positive dividends.
    check_demand("lead(v, v % 17) OVER ()", 2, estimated=9)
    check_demand("lag(v, v % 17) OVER ()", 1)
    check_demand("lead(o, seq % 17) IGNORE NULLS OVER ()", 3, "win_nulls", 200, estimated=17)
    for expression, demand in (
        ("first_value(e) IGNORE NULLS OVER ()", 2),
        ("nth_value(e, 40) IGNORE NULLS OVER ()", 80),
        ("lead(o, 40) IGNORE NULLS OVER ()", 81),
        ("lead(o, step) IGNORE NULLS OVER ()", 81),
        ("lead(o + 1, step + 1) IGNORE NULLS OVER ()", 83),
        ("lead(o + o, step / 2) IGNORE NULLS OVER ()", 41),
        ("lead(o, step % 17) OVER ()", 7),
        ("lag(o, 1 - step) IGNORE NULLS OVER ()", 79),
        ("lag(o, step) OVER ()", 1),
        ("lead(o, z) OVER ()", 1),
        ("lag(o, -40) IGNORE NULLS OVER ()", 81),
        ("lead(z, 0) IGNORE NULLS OVER ()", 1),
        ("lead(z, 2) IGNORE NULLS OVER ()", 200),
        ("first_value(d) IGNORE NULLS OVER (ROWS UNBOUNDED PRECEDING)", 1),
        ("nth_value(e, 40) IGNORE NULLS OVER (ROWS UNBOUNDED PRECEDING)", 2),
    ):
        check_demand(expression, demand, "win_nulls", 200)
    # Equal masses at -20, 500, zero and NULL. Cap the 500 offset
    # before averaging. The first actual offset is always 500.
    for expression, actual, estimated in (
        ("lead(o, skew) OVER ()", 200, 51),
        ("lag(o, skew) OVER ()", 1, 6),
        ("lead(o, 10 - skew) OVER ()", 1, 11),
        ("lag(o, skew - 10) OVER ()", 1, 11),
        # Cross the four skew values with both signs of delta. Only
        # 500 +/- 10 and 0 + 10 read forward, adding 199, 199 and 10.
        ("lead(o, skew + delta) OVER ()", 200, 52),
        ("lag(o, skew - step) OVER ()", 1, 26),
        ("lead(o, skew - skew) OVER ()", 1, 1),
        ("lead(o, seq - seq) OVER ()", 1, 1),
        ("lead(o, delta * delta) OVER ()", 101, 101),
        ("lead(o, seq) OVER ()", 2, 101),
        # Half of the sample is a backward lookup, the rest spans 1..100.
        ("lead(o, mixed) OVER ()", 1, 26),
    ):
        check_demand(expression, actual, "win_nulls", 200, estimated)
    # C prices 101 rows through the first peer boundary. A 300-row
    # lookahead leaves 700 of those 900 remaining rows after startup.
    reference, native = [costs(peer, "lead(v, 300) OVER (ORDER BY k)") for peer in peers]
    assert abs(reference[1] - native[1]) <= 0.02, (reference, native)
    assert abs((native[1] - native[0]) - (reference[1] - reference[0]) * 700 / 900) <= 0.02, (reference, native)
    # C prices the frame end. Native LEAD and NTH_VALUE can pull beyond
    # that end, while FIRST_VALUE need not fetch an unbounded tail.
    for expression, reference_rows, native_rows in (
        ("lead(v,300) OVER (ORDER BY v RANGE BETWEEN 1 PRECEDING AND 2 FOLLOWING)", 4, 301),
        ("nth_value(v,25) OVER (ORDER BY v RANGE BETWEEN 10 FOLLOWING AND 12 FOLLOWING)", 14, 35),
        ("first_value(v) OVER (ORDER BY v RANGE BETWEEN 10 FOLLOWING AND UNBOUNDED FOLLOWING)", 1000, 11),
    ):
        reference, native = [costs(peer, expression) for peer in peers]
        assert abs(reference[1] - native[1]) <= 0.02, (expression, reference, native)
        assert abs(native[0] - reference[0] - (native_rows - reference_rows) * 0.0175) <= 0.02, (
            expression, reference, native)
    # Dynamic and noninteger FOLLOWING bounds use C's default inequality
    # selectivity. Compare estimates separately from actual result rows.
    for peer in peers:
        peer.query("CREATE TABLE win_extra(v int, f double precision, n numeric, d date, ts timestamp)")
        peer.query("INSERT INTO win_extra SELECT i, i::float8, i::numeric, date '2020-01-01'+i, "
                   "timestamp '2020-01-01'+i*interval '1 day' FROM generate_series(1,1000) g(i)")
        peer.query("ANALYZE win_extra")
    for key, offset in (("v", "win_add(2)"), ("f", "2.5"), ("n", "3.5"),
                        ("d", "interval '2 days'"), ("ts", "interval '4 days'")):
        for value, bounds in (("first_value", f"{offset} PRECEDING AND CURRENT ROW"),
                              ("last_value", f"CURRENT ROW AND {offset} FOLLOWING")):
            expression = f"{value}(v) OVER (ORDER BY {key} RANGE BETWEEN {bounds})"
            reference, native = [costs(peer, expression, "win_extra") for peer in peers]
            assert all(abs(a - b) <= 0.02 for a, b in zip(reference, native)), (expression, reference, native)
            sql = f"SELECT {expression} FROM win_extra"
            assert peers[0].query(sql) == peers[1].query(sql), sql
    # EXPLAIN must price a volatile bound without advancing its sequence.
    sql = ("SELECT last_value(v) OVER (ORDER BY v RANGE BETWEEN CURRENT ROW AND "
           "nextval('win_offset') FOLLOWING) FROM win_cost")
    for peer in peers:
        peer.query("CREATE SEQUENCE win_offset START 2")
        node = window_plan(peer, sql, analyze=False)
        assert 0 < node["Startup Cost"] < node["Total Cost"], node
        assert peer.query(sql) == [[str(min(i + 2, 1000))] for i in range(1, 1001)]
        assert peer.query("SELECT currval('win_offset')") == [["2"]]
    for call in ("avg(v) FILTER (WHERE k > 1)", "avg(v + k) FILTER (WHERE k > 1)",
                  "sum(v * 2)", "count(v - k)", "min(v)", "max(k + v) FILTER (WHERE k > 1)"):
        moving = call + " OVER (ORDER BY v RANGE BETWEEN 10 PRECEDING AND CURRENT ROW)"
        reference, native = [costs(peer, moving) for peer in peers]
        assert abs(reference[1] - native[1]) <= 0.02, (moving, reference, native)
    node = window_node(peers[1], "sum(win_add(v)) OVER (ORDER BY v RANGE BETWEEN 1 PRECEDING AND CURRENT ROW)")
    assert "Total Cost" not in node, node
    reference, native = [costs(peer, "lead(v, k + v) OVER ()") for peer in peers]
    assert 0 < native[0] < native[1] and abs(reference[1] - native[1]) <= 0.02, (reference, native)
    for expression in ("lead(v, v / v) OVER ()", "lead(v, v % v) OVER ()"):
        node = window_node(peers[1], expression)
        assert "Startup Cost" not in node and "Total Cost" not in node, node
    node = window_node(peers[1], "first_value(e + o) IGNORE NULLS OVER ()", "win_nulls", 200)
    assert "Startup Cost" not in node and "Total Cost" not in node, node
    # A single non-MCV observation cannot form a histogram bucket.
    for offset in ("rare", "seq + rare"):
        node = window_node(peers[1], f"lead(o, {offset}) OVER ()", "win_nulls", 200)
        assert "Startup Cost" not in node and "Total Cost" not in node, node
    print("windows: buffered startup and total costs PASS", flush=True)


def check(reference_port, native_port, base, socket):
    peers = [QueryConnection(reference_port, "windows"), QueryConnection(native_port, "windows")]
    try:
        for sql in SETUP:
            results = [peer.observe(sql) for peer in peers]
            assert results[0] == results[1], (sql, results)
        reference = ntile_reference(peers[0])
        for index, sql in enumerate(CASES, 1):
            results = [peers[0].observe(reference.get(sql, sql)), peers[1].observe(sql)]
            assert results[0] == results[1], (index, sql, results)
            print(f"windows: {index}: PASS", flush=True)
        print(f"windows: {len(CASES)} C differential cases PASS", flush=True)
        # A later row must never evaluate the division. The next partition
        # still gets its own bucket count.
        assert peers[1].query(
            "SELECT id, ntile(CASE WHEN id=1 THEN NULL WHEN id=4 THEN 2 ELSE 1/(id-id) END) "
            "OVER (PARTITION BY g ORDER BY id) FROM win_input WHERE id<=5 ORDER BY id"
        ) == [["1", None], ["2", None], ["3", None], ["4", "1"], ["5", "2"]]
        # A fresh unbounded Execute can repeat a shared result. Compare
        # the binary payload and row count, including an empty partition.
        for sql, count in (
            ("SELECT count(*) OVER () FROM win_input WHERE false", 0),
            ("SELECT last_value(v) IGNORE NULLS OVER () FROM win_input WHERE false", 0),
            ("SELECT first_value(v) IGNORE NULLS OVER (), count(*) OVER () FROM win_input", 6),
            ("SELECT last_value(v) IGNORE NULLS OVER (), nth_value(v, 2) OVER () "
             "FROM win_input WHERE id=4", 1),
            ("SELECT last_value(label) OVER w, first_value(v) IGNORE NULLS OVER w, "
             "nth_value(v, 4) IGNORE NULLS OVER w, nth_value(v, 4) RESPECT NULLS OVER w, "
             "last_value(label) OVER w FROM win_input "
             "WINDOW w AS (ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)", 6),
            ("SELECT array_agg(v) OVER () FROM win_input", 6),
            ("SELECT max(label) OVER w, sum(v) FILTER (WHERE id>2) OVER w, max(label) OVER w "
             "FROM win_input WINDOW w AS (ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)", 6),
            ("SELECT sum(v) OVER (ROWS UNBOUNDED PRECEDING) FROM win_input", 6),
        ):
            result = compare(peers, [parse(sql, ()), bind((1,)), execute()], sql)
            expect_kinds(result, [b"1", b"2"] + [b"D"] * count + [b"C", b"Z"])
        sql = "SELECT rank() OVER (ORDER BY id RANGE (1 / 0) PRECEDING) FROM win_input"
        expect_kinds(compare(peers, [parse(sql, ())], sql), [b"1", b"Z"])
        expect_kinds(compare(peers, [bind(())], sql), [b"E", b"Z"])
        sql = "SELECT ntile($1) OVER missing_window"
        for oids in ((), (0,), (23,)):
            expect_kinds(compare(peers, [parse(sql, oids)], (sql, oids)), [b"E", b"Z"])
        sql = "SELECT lead(1, $1, $2) OVER missing_window"
        for oids in ((), (0, 0), (23, 20)):
            expect_kinds(compare(peers, [parse(sql, oids)], (sql, oids)), [b"E", b"Z"])
        sql = "SELECT nth_value(1, $1) OVER missing_window"
        for oids in ((), (0,), (23,)):
            expect_kinds(compare(peers, [parse(sql, oids)], (sql, oids)), [b"E", b"Z"])
        check_resumed_windows(peers)
        check_moving_extrema_spill(peers, base, socket)
        check_resumed_distribution_windows(peers, base, socket)
        check_resumed_relative_windows(peers, base, socket)
        check_named_window_view_round_trip(peers)
        check_window_costs(peers)
    finally:
        for peer in peers:
            peer.close()
    results = [resources(port, native, base, socket)
               for port, native in ((reference_port, False), (native_port, True))]
    assert results[0] == results[1], results
    print("windows: forced spill, cancellation and same-connection recovery PASS", flush=True)


def resources(port, native, base, socket):
    connection, admin = [QueryConnection(port, "window-resources") for _ in range(2)]
    old_memory = None
    future = None
    pool = ThreadPoolExecutor(max_workers=1)
    try:
        admin.query("CREATE TABLE win_big(id int)")
        admin.query("INSERT INTO win_big VALUES " + ",".join(f"({i})" for i in range(300)))
        if native:
            output = control(base, socket, '(format t "WINDOW_MEMORY=~d~%" pg::*query-work-memory-bytes*)')
            old_memory = int(re.search(r"WINDOW_MEMORY=(\d+)", output)[1])
            control(base, socket, '(setf pg::*query-work-memory-bytes* 8192)')
            before = spill_counter(base, socket)
        observation = connection.observe(
            "SELECT id,sum(id) OVER (ORDER BY id),array_agg(id::text) OVER () FROM win_big ORDER BY id LIMIT 3")
        assert observation[0] == "rows", observation
        if native:
            assert spill_counter(base, socket) > before, "window query did not spill"
            assert_no_spill_files(base, socket)
            before = spill_counter(base, socket)
        future = pool.submit(connection.observe,
                             "SELECT sum(a.id) OVER () FROM win_big a CROSS JOIN win_big b CROSS JOIN win_big c LIMIT 1")
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            assert not future.done(), future.result()
            ready = (spill_counter(base, socket) > before if native else
                     admin.query(f"SELECT state FROM pg_stat_activity WHERE pid={connection.backend_pid}") == [["active"]])
            if ready:
                break
            time.sleep(0.02)
        else:
            raise AssertionError("window work did not start")
        assert admin.query(f"SELECT pg_cancel_backend({connection.backend_pid})") == [["t"]]
        cancelled = future.result(timeout=20)
        assert cancelled == ("error", "57014"), cancelled
        after = connection.observe("SELECT row_number() OVER ()")
        if native:
            assert_no_spill_files(base, socket)
        return observation, cancelled, after
    finally:
        if future is not None and not future.done():
            admin.query(f"SELECT pg_cancel_backend({connection.backend_pid})")
        pool.shutdown(wait=True, cancel_futures=True)
        if old_memory is not None:
            control(base, socket, f'(setf pg::*query-work-memory-bytes* {old_memory})')
        connection.close()
        admin.close()


if __name__ == "__main__":
    check(int(sys.argv[1]), int(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4]))
