#!/bin/sh
# Launcher for the Lisp PostgreSQL-compatible server.
set -e

BASE=$(cd "$(dirname "$0")" && pwd)
SBCL=${SBCL:-sbcl}

if ! command -v "$SBCL" >/dev/null 2>&1; then
    echo "pg-lisp: cannot find SBCL executable '$SBCL' (set SBCL to override)" >&2
    exit 127
fi

# Storage validation expects server-created paths to exclude unowned writers.
umask g-w,o-w
if [ -n "${PG_LISP_CORE:-}" ]; then
    exec "$SBCL" --core "$PG_LISP_CORE" --script "$BASE/boot.lisp" "$@"
fi
exec "$SBCL" --script "$BASE/boot.lisp" "$@"
