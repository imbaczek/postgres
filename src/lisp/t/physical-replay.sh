#!/bin/sh
# Actual standby redo using manually transported native frames, not network streaming.
set -eu
BASE=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$BASE/t/test-support.sh"
SBCL=${SBCL:-sbcl}
PSQL=${PSQL:-psql}
PORT=${PORT:-5874}
TARGET_PORT=$((PORT + 1))
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pg-physical-replay.XXXXXX")
SOURCE= TARGET= TX=
cleanup() {
    status=$?
    trap - EXIT
    for pid in "$TX" "$TARGET" "$SOURCE"; do
        if [ -n "$pid" ]; then kill -INT "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
    done
    echo "physical-replay: artifacts=$TMP"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM
sql() {
    PGCONNECT_TIMEOUT=2 "$PSQL" -X -h 127.0.0.1 -p "$1" -U postgres -d postgres \
        -qAt -v ON_ERROR_STOP=1 -c "$2"
}
control() {
    test_lisp_control "$TMP/$1.sock" "$2"
}
checked() {
    test_lisp_control_checked "$TMP/$1.sock" "$2" "$TMP/$3.log"
}
start_target() {
    test_launch_lisp_server "$TARGET_PORT" "$TMP/copy" "$TMP/target.sock" "$TMP/target.log"
    TARGET=$!
    test_wait_owned_sql_server "$TARGET" "$TARGET_PORT" "$PSQL"
    checked target "(load \"$BASE/t/physical-replay-native.lisp\")" target-hooks
}
compare() {
    sql "$PORT" 'SELECT id,label FROM data ORDER BY id' >"$TMP/source.rows"
    sql "$TARGET_PORT" 'SELECT id,label FROM data ORDER BY id' >"$TMP/target.rows"
    diff -u "$TMP/source.rows" "$TMP/target.rows"
    sql "$PORT" 'SELECT id,body,document FROM toast_replay ORDER BY id' >"$TMP/source.toast"
    sql "$TARGET_PORT" 'SELECT id,body,document FROM toast_replay ORDER BY id' >"$TMP/target.toast"
    cmp "$TMP/source.toast" "$TMP/target.toast"
    for port in "$PORT" "$TARGET_PORT"; do
        PGCONNECT_TIMEOUT=2 "$PSQL" -X -h 127.0.0.1 -p "$port" -U postgres -d postgres \
            -qAt -v ON_ERROR_STOP=1 -f "$TMP/compressed-index-query.sql" >"$TMP/index-$port.rows"
    done
    cmp "$TMP/index-$PORT.rows" "$TMP/index-$TARGET_PORT.rows"
    sql "$PORT" 'SELECT k,v FROM rewrite_replay ORDER BY k' >"$TMP/source.rewrite"
    sql "$TARGET_PORT" 'SELECT k,v FROM rewrite_replay ORDER BY k' >"$TMP/target.rewrite"
    cmp "$TMP/source.rewrite" "$TMP/target.rewrite"
    test "$(sql "$TARGET_PORT" 'SELECT pg_is_in_recovery()')" = t
}
check_rewritten_index() {
    test "$(sql "$TARGET_PORT" 'SELECT v FROM rewrite_replay WHERE k=4294967296')" = 1
    sql "$TARGET_PORT" 'EXPLAIN SELECT v FROM rewrite_replay WHERE k=512' >"$TMP/rewrite-plan"
    grep -q 'Index Scan' "$TMP/rewrite-plan"
    test "$(sql "$TARGET_PORT" 'SELECT v FROM rewrite_replay WHERE k=512')" = -512
}
export_wal() {
    cursor=$(sql "$TARGET_PORT" 'SELECT pg_last_wal_replay_lsn()')
    checked source "(physical-test-export-wal (parse-replication-lsn \"$cursor\") \"$TMP/frames.bin\")" export
}
receive_all() {
    checked target "(physical-test-receive-file \"$TMP/frames.bin\")" receive
}
mkdir -m 700 "$TMP/copy"
test_launch_lisp_server "$PORT" "$TMP/source" "$TMP/source.sock" "$TMP/source.log"
SOURCE=$!
test_wait_owned_sql_server "$SOURCE" "$PORT" "$PSQL"
sql "$PORT" "CREATE TABLE data (id integer PRIMARY KEY,label varchar(32)); INSERT INTO data VALUES (1,'base'); CREATE SEQUENCE replay_seq START WITH 7; CREATE TABLE base_empty (id integer); CREATE TABLE base_drop (id integer); INSERT INTO base_drop VALUES (10)"
sql "$PORT" 'CREATE TABLE toast_replay (id integer PRIMARY KEY, body text, document jsonb); ALTER TABLE toast_replay ALTER COLUMN body SET STORAGE EXTERNAL; ALTER TABLE toast_replay ALTER COLUMN document SET STORAGE EXTERNAL'
sql "$PORT" 'CREATE TABLE compressed_index_replay (id integer, value text UNIQUE)'
python3 - "$TMP" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
value = 'x' * 20000
(root / 'compressed-index-insert.sql').write_text(
    f"INSERT INTO compressed_index_replay VALUES (1, '{value}');\n", encoding='utf-8')
(root / 'compressed-index-query.sql').write_text(
    f"SELECT id FROM compressed_index_replay WHERE value = '{value}';\n", encoding='utf-8')
PY
awk 'BEGIN { for (row=1;row<=2;row++) { printf "INSERT INTO toast_replay VALUES (%d, \047", row; for (i=0;i<10000;i++) printf "%c", 97+(i%23); printf "\047, \047{\"value\":\""; for (i=0;i<10000;i++) printf "%c", 65+(i%23); print "\"}\047::jsonb);" } }' >"$TMP/toast-seed.sql"
PGCONNECT_TIMEOUT=2 "$PSQL" -X -h 127.0.0.1 -p "$PORT" -U postgres -d postgres -qAt -v ON_ERROR_STOP=1 -f "$TMP/toast-seed.sql" >/dev/null
# Multiple base heap pages ensure that later updates do not carry every base
# page in post-base WAL. Recreating a lost heap from those records would lose rows.
base_rows=$(python3 - <<'PY'
print(",".join(f"({i},'untouched')" for i in range(1000, 1200)))
PY
)
sql "$PORT" "INSERT INTO data VALUES $base_rows"
rewrite_rows=$(python3 - <<'PY'
print(",".join(f"({i},{-i})" for i in reversed(range(1024))))
PY
)
sql "$PORT" "CREATE TABLE rewrite_replay (k integer PRIMARY KEY, v integer); INSERT INTO rewrite_replay VALUES $rewrite_rows"
base_count=$(sql "$PORT" 'SELECT count(*) FROM data')
checked source "(load \"$BASE/t/physical-replay-native.lisp\")" source-hooks
checked source "(physical-base-backup \"$TMP/copy/\" \"redo_base\")" backup
start_target
checked target '(physical-recovery-enable-streaming)' enable
compare
# The first receive store has no reclaimed prefix, so its current fields
# can supply a valid witness in the retired 52-byte receive format.
kill -INT "$TARGET"
wait "$TARGET"
TARGET=
receive_control="$TMP/copy/pg_physical_receive/receive.control"
cp -p "$receive_control" "$TMP/receive-current"
PYTHONPATH="$BASE/t/interop${PYTHONPATH:+:$PYTHONPATH}" python3 - "$TMP" <<'PY'
import struct
import sys
from pathlib import Path

from crc32c_reference import crc32c

root = Path(sys.argv[1])
current = bytearray((root / "receive-current").read_bytes())
assert len(current) == 68 and current[:8] == b"PGPHYS03"
checksum = struct.unpack_from("<I", current, 64)[0]
struct.pack_into("<I", current, 64, 0)
assert checksum == crc32c(current)
base, flush, _, floor, seed = struct.unpack_from("<QQQQQ", current, 24)
assert floor == base <= flush and seed == 0xCBF29CE484222325
retired = current[:48] + b"\0" * 4
retired[:8] = b"PGPHYS02"
struct.pack_into("<I", retired, 48, crc32c(retired))
(root / "receive-retired").write_bytes(retired)
PY
cp "$TMP/receive-retired" "$receive_control"
status=0
timeout 30 "$BASE/pg-lisp.sh" -p "$TARGET_PORT" -D "$TMP/copy" \
    >"$TMP/retired-receive.log" 2>&1 || status=$?
test "$status" -eq 1
grep -Fq 'invalid physical receive control length' "$TMP/retired-receive.log"
cmp "$TMP/receive-retired" "$receive_control"
cp -p "$TMP/receive-current" "$receive_control"
start_target
compare
# Primary SELECTs use real transaction IDs and may leave empty commit batches.
# Drain those before isolating the intentionally incomplete INSERT batch below.
export_wal
receive_all
checked target '(physical-recovery-replay)' drain-read-batches
before=$(sql "$TARGET_PORT" 'SELECT pg_last_wal_replay_lsn()')
sql "$PORT" "INSERT INTO data VALUES (2,'first')"
export_wal
partial_boundary=$(python3 - "$TMP/frames.bin" <<'PY'
import struct
import sys
data = open(sys.argv[1], "rb").read()
offset = 0
snapshots = []
while offset < len(data):
    start, length = struct.unpack_from("<QI", data, offset)
    offset += 12
    record = data[offset:offset + length]
    assert len(record) == length and record[:4] == b"PGWL"
    if struct.unpack_from("<H", record, 6)[0] == 14:
        assert record[32:40] == b"PGRUNX01"
        snapshots.append(start + length)
    offset += length
assert len(snapshots) == 1
end = snapshots[0]
print(f"{end >> 32:X}/{end & 0xffffffff:08X}")
PY
)
checked target "(physical-test-receive-file \"$TMP/frames.bin\" :omit-last t)" partial
checked target '(physical-recovery-replay)' partial-replay
# Metadata is independently complete; the missing row terminal publishes no rows.
test "$(sql "$TARGET_PORT" 'SELECT pg_last_wal_replay_lsn()')" = "$partial_boundary"
test "$(sql "$TARGET_PORT" "SELECT pg_last_wal_replay_lsn() > '$before'::pg_lsn")" = t
test "$(sql "$TARGET_PORT" 'SELECT count(*) FROM data')" = "$base_count"
PGCONNECT_TIMEOUT=2 "$PSQL" -X \
    -d "host=127.0.0.1 port=$TARGET_PORT user=postgres dbname=postgres replication=database" \
    -qAt -v ON_ERROR_STOP=1 -c IDENTIFY_SYSTEM >"$TMP/identify-received"
test "$(awk -F'|' '{print $3}' "$TMP/identify-received")" = "$(sql "$TARGET_PORT" 'SELECT pg_last_wal_receive_lsn()')"
checked target "(physical-test-receive-file \"$TMP/frames.bin\" :only-last t)" terminal
checked target '(physical-recovery-replay)' first-replay
checked target '(physical-test-verify-source-xids)' first-membership
compare
test "$(sql "$TARGET_PORT" 'SELECT pg_last_wal_receive_lsn()')" = "$(sql "$TARGET_PORT" 'SELECT pg_last_wal_replay_lsn()')"
checked target '(reload)' live-reload
grep -q 'reload complete' "$TMP/live-reload.log"
# A safe row prefix advances; retained transactions still delay catalog replay.
mkfifo "$TMP/tx.fifo"
old_toast=$(sql "$PORT" 'SELECT count(*), sum(length(body)), sum(length(document::text)) FROM toast_replay')
sql "$PORT" 'SELECT id,body,document FROM toast_replay ORDER BY id' >"$TMP/old-toast.rows"
PGCONNECT_TIMEOUT=2 "$PSQL" -X -h 127.0.0.1 -p "$TARGET_PORT" -U postgres -d postgres \
    -qAt -v ON_ERROR_STOP=1 <"$TMP/tx.fifo" >"$TMP/tx.log" 2>&1 &
TX=$!
exec 7>"$TMP/tx.fifo"
printf 'BEGIN ISOLATION LEVEL REPEATABLE READ;\nSELECT count(*) FROM data;\nSELECT count(*), sum(length(body)), sum(length(document::text)) FROM toast_replay;\nSELECT id,body,document FROM toast_replay ORDER BY id;\n' >&7
attempt=0
while ! grep -q "^$((base_count + 1))$" "$TMP/tx.log"; do
    attempt=$((attempt + 1)); test "$attempt" -lt 100; sleep 0.1
done
attempt=0
while ! grep -Fxq "$old_toast" "$TMP/tx.log"; do
    attempt=$((attempt + 1)); test "$attempt" -lt 100; sleep 0.1
done
PGCONNECT_TIMEOUT=2 "$PSQL" -X -h 127.0.0.1 -p "$PORT" -U postgres -d postgres -qAt -v ON_ERROR_STOP=1 -f "$TMP/compressed-index-insert.sql" >/dev/null
# Each simple-query message is one implicit transaction. Commit the row
# changes separately so replay can advance up to the deferred catalog change.
sql "$PORT" "UPDATE data SET label='updated' WHERE id=1; INSERT INTO data VALUES (3,'next'); UPDATE toast_replay SET body=body || body WHERE id=1; DELETE FROM toast_replay WHERE id=2"
sql "$PORT" "SELECT nextval('replay_seq'); CREATE TABLE extra (id integer); INSERT INTO extra VALUES (42); CREATE TABLE empty_after_base (id integer); DROP TABLE base_drop"
export_wal
receive_all
checked target '(physical-recovery-replay)' deferred
grep -q ':DEFERRED' "$TMP/deferred.log"
test "$(sql "$TARGET_PORT" 'SELECT count(*) FROM data')" = "$((base_count + 2))"
test "$(sql "$TARGET_PORT" 'SELECT count(*), sum(length(body)) FROM toast_replay')" = '1|20000'
printf 'SELECT count(*) FROM data;\nSELECT count(*), sum(length(body)), sum(length(document::text)) FROM toast_replay;\nSELECT id,body,document FROM toast_replay ORDER BY id;\n' >&7
attempt=0
while [ "$(grep -c "^$((base_count + 1))$" "$TMP/tx.log")" -lt 2 ]; do
    attempt=$((attempt + 1)); test "$attempt" -lt 100; sleep 0.05
done
attempt=0
while [ "$(grep -Fxc "$old_toast" "$TMP/tx.log")" -lt 2 ]; do
    attempt=$((attempt + 1)); test "$attempt" -lt 100; sleep 0.05
done
while IFS= read -r old_row; do
    attempt=0
    while [ "$(grep -Fxc "$old_row" "$TMP/tx.log")" -lt 2 ]; do
        attempt=$((attempt + 1)); test "$attempt" -lt 100; sleep 0.05
    done
done <"$TMP/old-toast.rows"
printf 'COMMIT;\n\\q\n' >&7
exec 7>&-
wait "$TX"
TX=
checked target '(physical-recovery-replay)' catchup
compare
test "$(cat "$TMP/index-$TARGET_PORT.rows")" = 1
checked target '(let* ((db (gethash "postgres" (catalog-databases *catalog*))) (idx (gethash "compressed_index_replay_value_key" (database-indexes db))) (key (encode-index-key (list (make-string 20000 :initial-element #\x)) (list :text)))) (assert (= 1 (length (btree-search (pg-index-relfilenode idx) key)))))' compressed-index-replay
test "$(sql "$TARGET_PORT" 'SELECT id FROM extra')" = 42
test "$(sql "$TARGET_PORT" "SELECT pg_lisp_sequence_state('replay_seq')")" = "$(sql "$PORT" "SELECT pg_lisp_sequence_state('replay_seq')")"
# Kill after the authoritative pointer is durable, before receive-floor publication.
checked target '(setf *physical-restartpoint-test-hook* (lambda (point) (when (eq point :after-pointer) (sb-posix:kill (sb-posix:getpid) sb-posix:sigkill))))' pointer-crash-hook
control target '(physical-recovery-restartpoint)' >"$TMP/pointer-crash.log" 2>&1 || :
crash_status=0
wait "$TARGET" 2>/dev/null || crash_status=$?
test "$crash_status" -eq 137
TARGET=
start_target
compare
checked target '(assert (< (physical-store-floor-lsn *physical-receive-store*) *last-replay-lsn*))' old-floor-new-pointer
checked target '(physical-test-verify-source-xids :generation t)' restored-pointer-membership
checked target '(physical-recovery-restartpoint)' first-restartpoint
checked target '(physical-test-verify-source-xids :generation t)' first-generation-membership
# Drain read-only source transactions so the next page-bearing batch is the
# TOAST update. Both old and new bodies span multiple external chunks.
export_wal
receive_all
checked target '(physical-recovery-replay)' drain-before-toast-crash
sql "$PORT" "UPDATE toast_replay SET body=body || body WHERE id=1"
export_wal
receive_all
checked target '(physical-test-crash-after-redo)' crash-hook
control target '(physical-recovery-replay)' >"$TMP/crash.log" 2>&1 || :
crash_status=0
wait "$TARGET" 2>/dev/null || crash_status=$?
test "$crash_status" -eq 137
TARGET=
start_target
compare
test "$(sql "$TARGET_PORT" 'SELECT length(body) FROM toast_replay WHERE id=1')" = 40000
checked target '(let* ((db (gethash "postgres" (catalog-databases *catalog*))) (idx (gethash "compressed_index_replay_value_key" (database-indexes db))) (key (encode-index-key (list (make-string 20000 :initial-element #\x)) (list :text)))) (assert (= 1 (length (btree-search (pg-index-relfilenode idx) key)))))' compressed-index-after-crash
checked target '(physical-test-verify-source-xids)' redo-crash-membership
test "$(sql "$TARGET_PORT" 'SELECT id FROM extra')" = 42
test "$(sql "$TARGET_PORT" 'SELECT count(*) FROM base_empty')" = 0
test "$(sql "$TARGET_PORT" 'SELECT count(*) FROM empty_after_base')" = 0
# Kill with the new floor durable but before segment deletion/generation GC.
checked target '(setf *physical-store-test-hook* (lambda (point store) (declare (ignore store)) (when (eq point :after-floor-publication) (sb-posix:kill (sb-posix:getpid) sb-posix:sigkill))))' floor-crash-hook
control target '(physical-recovery-restartpoint)' >"$TMP/floor-crash.log" 2>&1 || :
crash_status=0
wait "$TARGET" 2>/dev/null || crash_status=$?
test "$crash_status" -eq 137
TARGET=
start_target
compare
checked target '(physical-test-verify-source-xids :generation t)' restored-floor-membership
# Replay the replacement heap and all levels of its rebuilt primary key.
# A post-rewrite key beyond int4 also checks the standby's column descriptor.
sql "$PORT" 'ALTER TABLE rewrite_replay ALTER COLUMN k TYPE bigint'
sql "$PORT" 'INSERT INTO rewrite_replay VALUES (4294967296,1)'
export_wal
receive_all
checked target '(physical-recovery-replay)' rewrite-replay
compare
check_rewritten_index
checked target '(physical-recovery-restartpoint)' second-restartpoint
checked target '(assert (= 1 (length (directory (merge-pathnames "*.rp" (physical-restartpoint-directory))))))' generation-gc
# A Lisp error must not reopen SQL over partially applied state.
sql "$PORT" "INSERT INTO data VALUES (5,'error-restart')"
export_wal
receive_all
checked target '(physical-test-error-after-redo)' error-hook
control target '(physical-recovery-replay)' >"$TMP/error-replay.log"
grep -q 'injected redo failure' "$TMP/error-replay.log"
if PGCONNECT_TIMEOUT=2 "$PSQL" -X -h 127.0.0.1 -p "$TARGET_PORT" -U postgres -d postgres \
    -qAt -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate -c 'SELECT * FROM data' >"$TMP/failed-sql.log" 2>&1; then exit 1; fi
grep -q 57P03 "$TMP/failed-sql.log"
kill -KILL "$TARGET"
wait "$TARGET" 2>/dev/null || :
TARGET=
start_target
compare
check_rewritten_index
if sql "$TARGET_PORT" "INSERT INTO data VALUES (9,'forbidden')" >"$TMP/write.log" 2>&1; then exit 1; fi
grep -q 'during recovery' "$TMP/write.log"
checked target '(format t "BASEHEAP=~d~%" (pg-class-relfilenode (gethash "data" (database-tables (gethash "postgres" (catalog-databases *catalog*))))))' base-heap
base_heap=$(awk -F= '/BASEHEAP=/{print $2}' "$TMP/base-heap.log")
test -n "$base_heap"
kill -INT "$TARGET"
wait "$TARGET"
TARGET=
for damage in missing truncated catalog-hidden; do
    python3 - "$TMP" "$damage" "$base_heap" <<'PY'
from pathlib import Path
import shutil
import sys
root, damage, rel = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
image = root / ("damaged-" + damage)
shutil.copytree(root / "copy", image)
heap = image / "base" / rel
if damage != "truncated":
    heap.unlink()
else:
    with heap.open("r+b") as stream:
        stream.truncate(0)
PY
    if [ "$damage" = catalog-hidden ]; then
        checked source "(physical-test-hide-disk-table \"$TMP/damaged-$damage/\" \"data\")" hidden-catalog
    fi
    "$BASE/pg-lisp.sh" -p "$TARGET_PORT" -D "$TMP/damaged-$damage" >"$TMP/damaged-$damage.log" 2>&1 &
    TARGET=$!
    attempt=0
    while kill -0 "$TARGET" 2>/dev/null; do
        case $(ps -o stat= -p "$TARGET" 2>/dev/null || :) in Z*) break;; esac
        attempt=$((attempt + 1)); test "$attempt" -lt 100; sleep 0.1
    done
    if wait "$TARGET"; then TARGET=; exit 1; fi
    TARGET=
    grep -q 'still-live base relation fork' "$TMP/damaged-$damage.log"
done
echo 'physical-replay: PASS'
