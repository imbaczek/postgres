#!/bin/sh
# Usage: regex-benchmark.sh [MiB sizes...]
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
"${SBCL:-sbcl}" --noinform --no-userinit --no-sysinit --non-interactive \
    --eval '(require :asdf)' \
    --eval '(unless (asdf:find-system "cl-ppcre" nil)
              (error "Put CL-PPCRE on ASDF’s source registry before running this benchmark."))'
sh "$HERE/build-regex-support.sh" "$scratch/regex.so" ${PG_INCLUDE_DIR:+"$PG_INCLUDE_DIR"}

engines="are ppcre"
if "${SBCL:-sbcl}" --noinform --no-userinit --no-sysinit --non-interactive \
    --eval '(require :asdf)' \
    --eval '(unless (asdf:find-system "one-more-re-nightmare" nil) (uiop:quit 1))' 2>/dev/null; then
    engines="$engines nightmare"
fi
if command -v cargo >/dev/null 2>&1; then
    if sh "$HERE/build-rust-regex-support.sh" "$scratch/rust_regex.so" 2>/dev/null; then
        export RUST_REGEX_SO="$scratch/rust_regex.so"
        engines="$engines rust"
    fi
fi
engines="$engines c"

if [ "$#" -eq 0 ]; then
    set -- 1 10 100 1024
fi
printf '%s\n' 'engine,case,MiB,sample,cpu_seconds,wall_seconds,lisp_bytes,peak_rss_KiB'
for size do
    for workload in literal fixed dense holdout-dense holdout-span holdout-mixed \
                    holdout-range holdout-dense-range dense-range-tail dense-range-class \
                    dense-range-reverse dense-range-fold dense-range-reject \
                    rebar-alt rebar-words rebar-bounded rebar-date \
                    redux-dna redux-dna-class mariomka-email mariomka-ipv4; do
        for engine in $engines; do
            /usr/bin/time -f '%M' -o "$scratch/rss" \
                "${SBCL:-sbcl}" --dynamic-space-size 6400 --script "$HERE/regex-benchmark.lisp" \
                "$scratch/regex.so" "$engine" "$workload" "$size" >"$scratch/samples"
            awk -v rss="$(cat "$scratch/rss")" '{print $0 "," rss}' "$scratch/samples"
        done
    done
done
