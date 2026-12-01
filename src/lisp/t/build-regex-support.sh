#!/bin/sh
# Build the native regex adapter without linking a PostgreSQL server.
set -eu

if [ "$#" -gt 2 ]; then
    printf 'Usage: %s [OUTPUT [CONFIGURED_INCLUDE_DIR]]\n' "$0" >&2
    exit 2
fi

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
INCLUDE=${2:-"$ROOT/src/include"}
case $(uname -s) in
    Darwin)
        OUTPUT=${1:-"$ROOT/src/lisp/port/libpg-lisp-regex.dylib"}
        set -- -dynamiclib -Wl,-undefined,error
        ;;
    *)
        OUTPUT=${1:-"$ROOT/src/lisp/port/libpg-lisp-regex.so"}
        set -- -D_GNU_SOURCE -shared -Wl,--no-undefined
        ;;
esac

exec "${CC:-cc}" -O2 -fPIC -fvisibility=hidden -pthread "$@" \
    -I "$INCLUDE" -I "$ROOT/src/include" -o "$OUTPUT" \
    "$ROOT/src/lisp/port/regex-support.c" \
    "$ROOT/src/backend/regex/regcomp.c" "$ROOT/src/backend/regex/regexec.c" \
    "$ROOT/src/backend/regex/regfree.c" "$ROOT/src/backend/regex/regerror.c" \
    "$ROOT/src/backend/utils/mb/wstrncmp.c" "$ROOT/src/port/qsort.c" \
    "$ROOT/src/port/snprintf.c" "$ROOT/src/port/strerror.c"
