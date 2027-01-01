#!/bin/sh
# Verify the two configuration-only reload requests used by SQL and Patroni.
set -eu

BASE=$(cd "$(dirname "$0")/.." && pwd)
PORT=${PORT:-5466}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pg-config-reload.XXXXXX")
LOG="$TMP/server.log"
SRV=
. "$BASE/t/test-support.sh"
test_debug_setup config-reload "$PORT" "$TMP" "$LOG"

cleanup() {
    kill "$SRV" 2>/dev/null || true
    wait "$SRV" 2>/dev/null || true
    rm -rf "$TMP"
}
test_debug_install_traps cleanup

fail() {
    echo "config-reload: FAIL $1" >&2
    tail -80 "$LOG" >&2
    exit 1
}

query() {
    PGPASSWORD=x timeout 10 psql -X -h 127.0.0.1 -p "$PORT" -U postgres -d postgres \
        -q -A -t -v ON_ERROR_STOP=1 -c "$1"
}

wait_setting() {
    expected=$1
    i=0
    while [ "$i" -lt 100 ]; do
        actual=$(query 'SHOW checkpoint_timeout') || fail "SHOW failed"
        [ "$actual" = "$expected" ] && return
        i=$((i + 1))
        sleep 0.1
    done
    fail "checkpoint_timeout remained $actual, expected $expected"
}

test_debug_start_server "$LOG" -p "$PORT" -D "$TMP/data"
test_wait_owned_sql_server "$SRV" "$PORT" psql 900 || fail "server did not start"

printf 'CHECKPOINT_TIMEOUT = bad\ncheckpoint_timeout = 61\n' > "$TMP/data/postgresql.conf"
[ "$(query 'SELECT pg_reload_conf()')" = t ] || fail "SQL reload request failed"
wait_setting 61s

printf 'checkpoint_timeout = 63\nCheckpoint_Timeout = bad\n' > "$TMP/data/postgresql.conf"
[ "$(query 'SELECT pg_reload_conf()')" = t ] || fail "SQL reload request failed"
i=0
until grep -Fq 'configuration reload failed:' "$LOG"; do
    i=$((i + 1))
    [ "$i" -lt 100 ] || fail "invalid winning value was not rejected"
    sleep 0.1
done
grep -Fq 'postgresql.conf:2:' "$LOG" || fail "wrong failure location"
[ "$(query 'SHOW checkpoint_timeout')" = 61s ] || fail "invalid reload changed setting"

printf "CHECKPOINT_TIMEOUT = bad\ninclude = 'override.conf'\n" > "$TMP/data/postgresql.conf"
printf 'checkpoint_timeout = 62\n' > "$TMP/data/override.conf"
"$BASE/bin/pg_ctl" reload -D "$TMP/data" || fail "pg_ctl reload request failed"
wait_setting 62s
sleep 0.5
if grep -Fq 'pg-lisp: reloading code...' "$LOG"; then
    fail "a configuration request started code reload"
fi

echo "config-reload: PASS (SQL and pg_ctl config requests applied without code reload)"
