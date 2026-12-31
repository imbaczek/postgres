#!/bin/sh
# An UPDATE of another column must not log two copies of a large TOAST value.
set -eu
BASE=$(cd "$(dirname "$0")/.." && pwd)
. "$BASE/t/test-support.sh"
PORT_BASE=${PORT_BASE:-5896}
SOURCE_PORT=$PORT_BASE
TARGET_PORT=$((PORT_BASE + 1))
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pg-logical-unchanged-toast.XXXXXX")
SOURCE_PID=
TARGET_PID=
WORKER_PID=
cleanup() {
    status=$?
    trap - EXIT
    for pid in "$WORKER_PID" "$SOURCE_PID" "$TARGET_PID"; do
        [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
    done
    for pid in "$WORKER_PID" "$SOURCE_PID" "$TARGET_PID"; do
        [ -z "$pid" ] || wait "$pid" 2>/dev/null || true
    done
    if [ "$status" -ne 0 ]; then
        echo "logical-unchanged-toast: artifacts $TMP" >&2
    else
        rm -rf "$TMP"
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
sql() {
    psql -X -qAt -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$1" -U postgres -d postgres -c "$2"
}
start_source() {
    "$BASE/pg-lisp.sh" -p "$SOURCE_PORT" -D "$TMP/source" >>"$TMP/source.log" 2>&1 &
    SOURCE_PID=$!
    test_wait_owned_sql_server "$SOURCE_PID" "$SOURCE_PORT" psql 300
}
start_target() {
    "$BASE/pg-lisp.sh" -p "$TARGET_PORT" -D "$TMP/target" >>"$TMP/target.log" 2>&1 &
    TARGET_PID=$!
    test_wait_owned_sql_server "$TARGET_PID" "$TARGET_PORT" psql 300
}
start_worker() {
    "$BASE/pg-lisp-subscribe" --slot unchanged_toast --source-port "$SOURCE_PORT" --target-port "$TARGET_PORT" \
        --table unchanged_toast --table unchanged_arrays >>"$TMP/worker.log" 2>&1 &
    WORKER_PID=$!
}
stop_worker() {
    kill "$WORKER_PID"
    wait "$WORKER_PID" 2>/dev/null || true
    WORKER_PID=
}
start_source
start_target
sql "$SOURCE_PORT" 'CREATE TABLE unchanged_toast (id int PRIMARY KEY, marker int, v text)' >/dev/null
sql "$SOURCE_PORT" 'ALTER TABLE unchanged_toast ALTER COLUMN v SET STORAGE EXTERNAL' >/dev/null
sql "$SOURCE_PORT" 'CREATE TABLE unchanged_arrays (id int PRIMARY KEY, marker int, v int[])' >/dev/null
sql "$SOURCE_PORT" 'ALTER TABLE unchanged_arrays ALTER COLUMN v SET STORAGE EXTERNAL' >/dev/null
sql "$SOURCE_PORT" 'INSERT INTO unchanged_arrays SELECT 1, 0, array_agg(i ORDER BY i) FROM generate_series(1,4096) AS g(i)' >/dev/null
sql "$SOURCE_PORT" 'SELECT v FROM unchanged_arrays' >"$TMP/array"
start_worker
i=0
until [ "$(sql "$TARGET_PORT" "SELECT state FROM pg_lisp_subscription_progress WHERE source_slot='unchanged_toast'" 2>/dev/null || true)" = ready ]; do
    kill -0 "$WORKER_PID" 2>/dev/null || { cat "$TMP/worker.log" >&2; exit 1; }
    i=$((i + 1)); [ "$i" -lt 1200 ] || { echo 'logical-unchanged-toast: copy timed out' >&2; exit 1; }
    sleep 0.25
done
stop_worker
i=0
until [ "$(sql "$SOURCE_PORT" "SELECT active FROM pg_replication_slots WHERE slot_name='unchanged_toast'")" = f ]; do
    i=$((i + 1)); [ "$i" -lt 1200 ] || { echo 'logical-unchanged-toast: slot release timed out' >&2; exit 1; }
    sleep 0.25
done
slot_floor=$(sql "$SOURCE_PORT" "SELECT confirmed_flush_lsn FROM pg_replication_slots WHERE slot_name='unchanged_toast'")
sql "$TARGET_PORT" 'ALTER TABLE unchanged_toast ALTER COLUMN v SET STORAGE EXTERNAL' >/dev/null
# A non-key array can carry the same unchanged marker as external text.
sql "$SOURCE_PORT" 'UPDATE unchanged_arrays SET marker=1 WHERE id=1' >/dev/null
awk 'BEGIN { printf "INSERT INTO unchanged_toast VALUES (1, 0, \047"; for (i=0;i<41943040;i++) printf "x"; printf "\047);\n" }' >"$TMP/insert.sql"
psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$SOURCE_PORT" -U postgres -d postgres -f "$TMP/insert.sql" >/dev/null
before_update=$(sql "$SOURCE_PORT" 'SELECT pg_current_wal_lsn()')
sql "$SOURCE_PORT" 'UPDATE unchanged_toast SET marker=1 WHERE id=1' >/dev/null
after_update=$(sql "$SOURCE_PORT" 'SELECT pg_current_wal_lsn()')
[ "$(sql "$SOURCE_PORT" "SELECT pg_wal_lsn_diff('$after_update'::pg_lsn, '$before_update'::pg_lsn) < 1048576")" = t ]
sql "$SOURCE_PORT" 'INSERT INTO unchanged_toast VALUES (1,2,NULL) ON CONFLICT (id) DO UPDATE SET marker=excluded.marker' >/dev/null
sql "$SOURCE_PORT" 'UPDATE unchanged_toast SET id=4 WHERE id=1' >/dev/null
sql "$SOURCE_PORT" 'INSERT INTO unchanged_toast VALUES (2, 2, NULL)' >/dev/null
sql "$SOURCE_PORT" "BEGIN; INSERT INTO unchanged_toast VALUES (3,0,'same transaction'); UPDATE unchanged_toast SET marker=3 WHERE id=3; COMMIT" >/dev/null
[ "$(sql "$SOURCE_PORT" "SELECT confirmed_flush_lsn FROM pg_replication_slots WHERE slot_name='unchanged_toast'")" = "$slot_floor" ]
# The subscriber is stopped: recovery must reconstruct the retained marker
# before the slot is reopened, without relying on a clean shutdown.
kill -KILL "$SOURCE_PID"; wait "$SOURCE_PID" 2>/dev/null || true; SOURCE_PID=
start_source
[ "$(sql "$SOURCE_PORT" "SELECT confirmed_flush_lsn FROM pg_replication_slots WHERE slot_name='unchanged_toast'")" = "$slot_floor" ]
[ "$(sql "$SOURCE_PORT" 'SELECT marker, length(v) FROM unchanged_toast WHERE id=4')" = '2|41943040' ]
start_worker
i=0
until [ "$(sql "$TARGET_PORT" 'SELECT count(*) FROM unchanged_toast' 2>/dev/null || true)" = 3 ] &&
      [ "$(sql "$TARGET_PORT" 'SELECT marker FROM unchanged_toast WHERE id=4' 2>/dev/null || true)" = 2 ]; do
    kill -0 "$WORKER_PID" 2>/dev/null || { cat "$TMP/worker.log" >&2; exit 1; }
    i=$((i + 1)); [ "$i" -lt 1200 ] || { echo 'logical-unchanged-toast: apply timed out' >&2; exit 1; }
    sleep 0.25
done
applied_lsn=$(sql "$TARGET_PORT" "SELECT source_lsn FROM pg_lisp_subscription_progress WHERE source_slot='unchanged_toast' AND state='ready'")
i=0
until [ "$(sql "$SOURCE_PORT" "SELECT confirmed_flush_lsn >= '$applied_lsn'::pg_lsn FROM pg_replication_slots WHERE slot_name='unchanged_toast'" 2>/dev/null || true)" = t ]; do
    kill -0 "$WORKER_PID" 2>/dev/null || { cat "$TMP/worker.log" >&2; exit 1; }
    i=$((i + 1)); [ "$i" -lt 1200 ] || { echo 'logical-unchanged-toast: acknowledgment timed out' >&2; exit 1; }
    sleep 0.25
done
stop_worker
kill "$TARGET_PID"; wait "$TARGET_PID" 2>/dev/null || true; TARGET_PID=
start_target
[ "$(sql "$TARGET_PORT" 'SELECT marker, length(v) FROM unchanged_toast WHERE id=4')" = '2|41943040' ]
sql "$TARGET_PORT" 'SELECT v FROM unchanged_arrays WHERE id=1 AND marker=1' >"$TMP/array-after-restart"
cmp "$TMP/array" "$TMP/array-after-restart"
[ "$(sql "$TARGET_PORT" 'SELECT v IS NULL FROM unchanged_toast WHERE id=2')" = t ]
[ "$(sql "$TARGET_PORT" 'SELECT marker, v FROM unchanged_toast WHERE id=3')" = '3|same transaction' ]
start_worker
sql "$SOURCE_PORT" "INSERT INTO unchanged_toast VALUES (5,5,'resume barrier')" >/dev/null
i=0
until [ "$(sql "$TARGET_PORT" 'SELECT count(*) FROM unchanged_toast' 2>/dev/null || true)" = 4 ]; do
    kill -0 "$WORKER_PID" 2>/dev/null || { cat "$TMP/worker.log" >&2; exit 1; }
    i=$((i + 1)); [ "$i" -lt 1200 ] || { echo 'logical-unchanged-toast: resume timed out' >&2; exit 1; }
    sleep 0.25
done
[ "$(sql "$TARGET_PORT" 'SELECT marker, v FROM unchanged_toast WHERE id=5')" = '5|resume barrier' ]
[ "$(sql "$TARGET_PORT" 'SELECT count(*) FROM unchanged_toast WHERE id=4 AND marker=2')" = 1 ]
awk 'BEGIN { for (i=0;i<41943040;i++) printf "x"; printf "\n" }' >"$TMP/expected"
sql "$TARGET_PORT" 'SELECT v FROM unchanged_toast WHERE id=4' >"$TMP/actual"
cmp "$TMP/expected" "$TMP/actual"
sql "$SOURCE_PORT" 'DELETE FROM unchanged_toast WHERE id=4' >/dev/null
i=0
until [ "$(sql "$TARGET_PORT" 'SELECT count(*) FROM unchanged_toast WHERE id=4' 2>/dev/null || true)" = 0 ]; do
    kill -0 "$WORKER_PID" 2>/dev/null || { cat "$TMP/worker.log" >&2; exit 1; }
    i=$((i + 1)); [ "$i" -lt 1200 ] || { echo 'logical-unchanged-toast: delete apply timed out' >&2; exit 1; }
    sleep 0.25
done
[ "$(sql "$TARGET_PORT" 'SELECT count(*) FROM unchanged_toast')" = 3 ]
stop_worker
echo 'logical-unchanged-toast: PASS'
