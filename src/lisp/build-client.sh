#!/bin/sh
# Package the checkout's client tools for SCRAM without changing the system
# library search path. A configured build directory can be reused (e.g. CI).
set -eu

BASE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
SOURCE=$(CDPATH= cd -- "$BASE/../.." && pwd -P)
DEST="$BASE/libexec/pg-client"
if [ "$#" -gt 1 ]; then
    echo "usage: $0 [postgresql-build-directory]" >&2
    exit 2
fi
umask 022
mkdir -p "$DEST"
STAGE=$(mktemp -d "$DEST/.build.XXXXXX")
trap 'rm -rf -- "$STAGE"' EXIT
if [ "$#" -eq 1 ] || [ -f "$SOURCE/src/Makefile.global" ]; then
    BUILD=$(CDPATH= cd -- "${1:-$SOURCE}" && pwd -P)
    configured=$(sed -n 's/^abs_top_srcdir = //p' "$BUILD/src/Makefile.global")
    if [ ! "$configured" -ef "$SOURCE" ]; then
        echo "build-client: use a PostgreSQL build from this checkout" >&2
        exit 1
    fi
else
    BUILD="$STAGE/build"
    mkdir "$BUILD"
    (cd "$BUILD" && "$SOURCE/configure" --without-readline --without-icu --without-zlib)
fi

# Parallel psql object builds need the generated catalog headers up front.
make -C "$BUILD/src/backend" -j"${JOBS:-4}" generated-headers
# libpq has an order-only dependency on libpgcommon_shlib. A change to
# saslprep.c alone can otherwise leave an old libpq in a reused build.
set --
if [ -f "$BUILD/src/interfaces/libpq/fe-auth-scram.o" ]; then
    set -- -W fe-auth-scram.o
fi
make -C "$BUILD/src/interfaces/libpq" -j"${JOBS:-4}" "$@" all
make -C "$BUILD/src/bin/psql" -j"${JOBS:-4}" all
install -m 755 "$BUILD/src/interfaces/libpq/libpq.so.5" "$STAGE/libpq.so.5"
install -m 755 "$BUILD/src/bin/psql/psql" "$STAGE/psql"
"${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror \
    -I"$SOURCE/src/interfaces/libpq" -I"$SOURCE/src/include" \
    "$BASE/port/libpq-helper.c" -L"$STAGE" -l:libpq.so.5 \
    -Wl,--disable-new-dtags,-rpath,'$ORIGIN' -o "$STAGE/pg-libpq-helper"

# Replace, never truncate, files which may be mapped by a running process.
for file in libpq.so.5 psql pg-libpq-helper; do
    mv -f -- "$STAGE/$file" "$DEST/$file"
done
