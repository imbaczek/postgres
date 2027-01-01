#!/bin/sh
# Compare INSERT SELECT, RETURNING and ON CONFLICT with task-owned C servers.
set -eu
BASE=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$BASE/t/test-support.sh"
PG_C_BINDIR=${PG_C_BINDIR:?set PG_C_BINDIR to the repository C PostgreSQL bin directory}
PYTHON=${PYTHON:-python3}
PORT=${PORT:-6752}
REFERENCE_PORT=${REFERENCE_PORT:-6753}
test_require_disk_space "${TMPDIR:-/tmp}" /tmp
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pg-dml.XXXXXX")
ROOT=$(cd "$ROOT" && pwd -P)
NATIVE= C_RUNNING=
CONTROL_DIR=
cleanup() {
    status=$?
    trap - EXIT
    trap 'status=130' HUP INT TERM
    if [ -n "$NATIVE" ]; then
        "$PYTHON" "$BASE/t/interop/signal-owned-server.py" \
            "$NATIVE" "$ROOT/native" INT 20 || \
        "$PYTHON" "$BASE/t/interop/signal-owned-server.py" \
            "$NATIVE" "$ROOT/native" KILL 5 || :
        wait "$NATIVE" 2>/dev/null || :
    fi
    if [ -n "$C_RUNNING" ]; then
        "$PG_C_BINDIR/pg_ctl" -D "$ROOT/c" -m fast -w stop >"$ROOT/c-stop.log" 2>&1 || {
            [ "$status" -ne 0 ] || status=1
        }
    fi
    if [ -n "$CONTROL_DIR" ]; then
        rm -f "$CONTROL_DIR/native.sock" || :
        rmdir "$CONTROL_DIR" || :
    fi
    if [ "$status" -eq 0 ]; then
        rm -rf -- "$ROOT/native" "$ROOT/c" || status=1
    fi
    echo "dml: artifacts=$ROOT"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM
# Keep the Unix socket independent of the artifact path and its length.
CONTROL_DIR=$(mktemp -d /tmp/pg-wire-control.XXXXXX)
CONTROL_SOCKET=$CONTROL_DIR/native.sock
export PG_TEST_NATIVE_DATA="$ROOT/native"
export LD_LIBRARY_PATH="${PG_C_LIBDIR:-$PG_C_BINDIR/../lib}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
"$PG_C_BINDIR/initdb" -D "$ROOT/c" -U postgres -A trust --no-locale -E UTF8 >"$ROOT/c-init.log"
C_RUNNING=1
"$PG_C_BINDIR/pg_ctl" -D "$ROOT/c" -l "$ROOT/c.log" \
    -o "-h 127.0.0.1 -p $REFERENCE_PORT -c wal_level=logical -c unix_socket_directories=''" -w -t 20 start >"$ROOT/c-start.log"
read -r C_PID <"$ROOT/c/postmaster.pid"
test_wait_owned_sql_server "$C_PID" "$REFERENCE_PORT" "${PSQL:-psql}"
"$BASE/pg-lisp.sh" -p "$PORT" -D "$ROOT/native" \
    --control-socket "$CONTROL_SOCKET" >"$ROOT/native.log" 2>&1 &
NATIVE=$!
test_wait_owned_sql_server "$NATIVE" "$PORT" "${PSQL:-psql}"
timeout --foreground --kill-after=5 120 "$PYTHON" \
    "$BASE/t/interop/dml.py" "$REFERENCE_PORT" "$PORT" "$BASE" "$CONTROL_SOCKET"
timeout --foreground --kill-after=5 120 "$PYTHON" \
    "$BASE/t/interop/returning_portals.py" "$REFERENCE_PORT" "$PORT"
timeout --foreground --kill-after=5 60 "$PYTHON" \
    "$BASE/t/interop/publication_stream.py" "$REFERENCE_PORT" "$PORT" prepare "$BASE" "$CONTROL_SOCKET"
"$PYTHON" "$BASE/t/interop/signal-owned-server.py" "$NATIVE" "$ROOT/native" INT 20
wait "$NATIVE"
NATIVE=
"$BASE/pg-lisp.sh" -p "$PORT" -D "$ROOT/native" \
    --control-socket "$CONTROL_SOCKET" >>"$ROOT/native.log" 2>&1 &
NATIVE=$!
test_wait_owned_sql_server "$NATIVE" "$PORT" "${PSQL:-psql}"
timeout --foreground --kill-after=5 30 "$PYTHON" \
    "$BASE/t/interop/dml.py" "$REFERENCE_PORT" "$PORT" "$BASE" "$CONTROL_SOCKET" restart
timeout --foreground --kill-after=5 60 "$PYTHON" \
    "$BASE/t/interop/publication_stream.py" "$REFERENCE_PORT" "$PORT" restart
