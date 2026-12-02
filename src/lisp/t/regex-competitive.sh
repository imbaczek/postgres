#!/bin/sh
# Usage: regex-competitive.sh [all|stock|holdouts|compile] [REBAR_CHECKOUT]
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
suite=${1:-all}
corpus=${2:-}
if [ "$#" -gt 2 ]; then
    printf '%s\n' 'Usage: regex-competitive.sh [all|stock|holdouts|compile] [REBAR_CHECKOUT]' >&2
    exit 2
fi
case "$suite" in
    all|holdouts)
        if [ ! -r "$corpus/benchmarks/haystacks/sherlock.txt" ] ||
           [ ! -r "$corpus/benchmarks/haystacks/opensubtitles/ru-medium.txt" ]; then
            printf '%s\n' 'Supply a rebar checkout for the holdout corpora.' >&2
            exit 2
        fi
        ;;
    stock) ;;
    compile)
        exec "${SBCL:-sbcl}" --script "$here/regex-competitive.lisp" compile
        ;;
    *)
        printf '%s\n' 'Usage: regex-competitive.sh [all|stock|holdouts|compile] [REBAR_CHECKOUT]' >&2
        exit 2
        ;;
esac

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# Allow separate compiler and linker flags for nonstandard PCRE2 installs.
if [ -z "${PCRE2_CFLAGS+x}" ]; then
    PCRE2_CFLAGS=$(pkg-config --cflags libpcre2-8)
fi
if [ -z "${PCRE2_LIBS+x}" ]; then
    PCRE2_LIBS=$(pkg-config --libs libpcre2-8)
fi
case $(uname -s) in
    Darwin) shared=-dynamiclib ;;
    *) shared=-shared ;;
esac
"${CC:-cc}" -O3 -fPIC "$shared" $PCRE2_CFLAGS "$here/regex-benchmark-pcre2.c" \
    -o "$scratch/pcre2.so" $PCRE2_LIBS
lockfile="$here/regex-benchmark-rust.lock"
TMPDIR="$scratch" sh "$here/build-rust-regex-support.sh" "$scratch/rust.so" "$lockfile"
printf '%s\n' "$(rustc --version)" >&2
awk '$0 == "name = \"regex\"" { getline; gsub(/"/, "", $3); print "Rust regex " $3; exit }' "$lockfile" >&2
"${SBCL:-sbcl}" --dynamic-space-size 3000 --script "$here/regex-competitive.lisp" \
    "$suite" "$scratch/pcre2.so" "$scratch/rust.so" "$corpus"
