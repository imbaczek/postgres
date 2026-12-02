#!/bin/sh
# Build a minimal cdylib wrapping Rust's `regex` crate (ripgrep's engine) for benchmarking.
set -eu

if [ "$#" -ne 1 ]; then
    printf 'Usage: %s OUTPUT\n' "$0" >&2
    exit 2
fi

OUTPUT=$1
BUILD_DIR=${TMPDIR:-/tmp}/pg-rust-regex-bench
mkdir -p "$BUILD_DIR/src"

cat >"$BUILD_DIR/Cargo.toml" <<'EOF'
[package]
name = "pg_rust_regex_bench"
version = "0.1.0"
edition = "2021"

[lib]
crate-type = ["cdylib"]

[dependencies]
regex = "1"
EOF

cat >"$BUILD_DIR/src/lib.rs" <<'EOF'
use regex::bytes::RegexBuilder;
use std::hint::black_box;
use std::slice;

#[no_mangle]
pub unsafe extern "C" fn pg_rust_regex_repeat(
    pattern_ptr: *const u8,
    pattern_len: usize,
    text_ptr: *const u8,
    text_len: usize,
    span_ptr: *mut usize,
    executions: usize,
) -> i32 {
    let pat = match std::str::from_utf8(slice::from_raw_parts(pattern_ptr, pattern_len)) {
        Ok(s) => s,
        Err(_) => return -1,
    };
    let text = slice::from_raw_parts(text_ptr, text_len);
    let re = match RegexBuilder::new(pat).unicode(false).build() {
        Ok(r) => r,
        Err(_) => return -1,
    };
    let mut matched = false;
    if span_ptr.is_null() {
        for _ in 0..executions {
            matched = black_box(re.is_match(black_box(text)));
        }
        if matched { 0 } else { 1 }
    } else {
        let mut start = 0usize;
        let mut end = 0usize;
        for _ in 0..executions {
            if let Some(caps) = black_box(re.captures(black_box(text))) {
                let m = caps.get(1).or_else(|| caps.get(0));
                if let Some(m) = m {
                    matched = true;
                    start = m.start();
                    end = m.end();
                } else {
                    matched = false;
                }
            } else {
                matched = false;
            }
        }
        if matched {
            *span_ptr = start;
            *span_ptr.add(1) = end;
            0
        } else {
            1
        }
    }
}
EOF

cargo build --manifest-path "$BUILD_DIR/Cargo.toml" --release --offline --quiet 2>/dev/null \
    || cargo build --manifest-path "$BUILD_DIR/Cargo.toml" --release --quiet

case $(uname -s) in
    Darwin) LIB="$BUILD_DIR/target/release/libpg_rust_regex_bench.dylib" ;;
    *)      LIB="$BUILD_DIR/target/release/libpg_rust_regex_bench.so" ;;
esac
cp "$LIB" "$OUTPUT"
