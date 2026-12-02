#!/bin/sh
# Build a minimal cdylib wrapping Rust's `regex` crate (ripgrep's engine) for benchmarking.
set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    printf 'Usage: %s OUTPUT [LOCKFILE]\n' "$0" >&2
    exit 2
fi

OUTPUT=$1
LOCKFILE=${2:-}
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
use regex::bytes::{CaptureLocations, Regex, RegexBuilder};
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

// The compiled object owns reusable capture locations until bench_rust_free;
// execution borrows the caller's buffers only for the duration of the call.
pub struct BenchmarkRegex {
    regex: Regex,
    captures: CaptureLocations,
}

#[no_mangle]
pub unsafe extern "C" fn bench_rust_compile(
    pattern: *const u8,
    length: usize,
    unicode: i32,
    _capture: i32,
) -> *mut BenchmarkRegex {
    let Ok(source) = std::str::from_utf8(slice::from_raw_parts(pattern, length)) else {
        return std::ptr::null_mut();
    };
    let Ok(regex) = RegexBuilder::new(source)
        .unicode(unicode != 0)
        .dot_matches_new_line(true)
        .build()
    else {
        return std::ptr::null_mut();
    };
    let captures = regex.capture_locations();
    Box::into_raw(Box::new(BenchmarkRegex { regex, captures }))
}

#[no_mangle]
pub unsafe extern "C" fn bench_rust_free(compiled: *mut BenchmarkRegex) {
    drop(Box::from_raw(compiled));
}

#[no_mangle]
pub unsafe extern "C" fn bench_rust_exec(
    compiled: *mut BenchmarkRegex,
    subject: *const u8,
    offsets: *const usize,
    rows: usize,
    repetitions: usize,
    output: *mut usize,
    capture: i32,
) -> i32 {
    // Row boundaries index the concatenated byte subject.  Each result uses
    // two words: MAX for no match, 0 for a boolean hit, or byte offsets for
    // capture 1.  The second word is meaningful only for a capture hit.
    let BenchmarkRegex { regex, captures } = &mut *compiled;
    let offsets = slice::from_raw_parts(offsets, rows + 1);
    let subject = slice::from_raw_parts(subject, offsets[rows]);
    let output = slice::from_raw_parts_mut(output, rows * 2);
    for _ in 0..repetitions {
        for (bounds, result) in offsets.windows(2).zip(output.chunks_exact_mut(2)) {
            let text = black_box(&subject[bounds[0]..bounds[1]]);
            result[0] = usize::MAX;
            if capture == 0 {
                if regex.is_match(text) {
                    result[0] = 0;
                }
            } else if regex.captures_read(captures, text).is_some() {
                let Some((start, end)) = captures.get(1) else {
                    return -2;
                };
                result[0] = start;
                result[1] = end;
            }
        }
        black_box(&output);
    }
    0
}
EOF

set -- --manifest-path "$BUILD_DIR/Cargo.toml" --release --quiet
if [ -n "$LOCKFILE" ]; then
    cp "$LOCKFILE" "$BUILD_DIR/Cargo.lock"
    set -- "$@" --locked
fi
cargo build "$@" --offline 2>/dev/null || cargo build "$@"

case $(uname -s) in
    Darwin) LIB="$BUILD_DIR/target/release/libpg_rust_regex_bench.dylib" ;;
    *)      LIB="$BUILD_DIR/target/release/libpg_rust_regex_bench.so" ;;
esac
cp "$LIB" "$OUTPUT"
