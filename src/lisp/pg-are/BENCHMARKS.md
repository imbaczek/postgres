# Benchmark methodology

The [README](README.md#performance) reports measurements from one logical CPU
of an Intel Core i7-12700K. The warm comparison used SBCL 2.6.11.47, Rust
`regex` 1.13.2, and PCRE2 10.47 with JIT. AVX2 and SWAR results use the same
host with different pg-are backends.

## Warm matching

The comparison covered 21 shared 10 MiB fixtures, 12 holdouts, eight real-text
row suites, and four PostgreSQL C-source row suites. The holdouts exercised
short records, captures, assertions, wide strings, and scans with many false
candidates. Real-text inputs included CPython and Rust source, log lines, and
UnicodeData records. Rust was omitted for patterns with lookahead or
backreferences.

The harness compiled patterns and prepared subjects before timing. It warmed
each engine, checked the expected hit count, and compared the per-subject
results across engines. Row suites checked Boolean results or capture spans
according to the workload.

After calibration, the harness measured nine interleaved batches, shuffling
the engine order for each batch. It divided elapsed time by the number of
subject searches and used the median for each engine and workload.
The reported ratio divides the pg-are median by the fastest available
competitor's median. Allocation figures use the change in SBCL heap bytes
consed per subject. Foreign allocations fall outside that count. The
UnicodeData comparison measures the effect of using caller-supplied capture
buffers with `scan-into`.

The README also includes a 36-case AVX2 re-run at commit `53563b8` (SBCL
2.6.11.396, Rust `regex` 1.13.2, PCRE2 10.42 JIT) covering the 21 stock
10 MiB fixtures, 5 holdouts, 4 C-source suites, and 6 row suites (using
4,096 synthetic UnicodeData-shaped rows and 1,024 synthetic log rows).
In that re-run, Rust was omitted on lookahead and backreference cases as
well as the 5 multi-capture row suites (`python-def`, `rust-test-attribute`,
`c-function-end`, `rebar-log-5-captures`, and `rebar-ucd-15-captures`).

## Large-subject throughput

The sweep compared pg-are with CL-PPCRE, one-more-re-nightmare with SIMD, Rust
`regex` in byte mode with Unicode disabled, and PostgreSQL's native C regex
engine. The workloads used deterministic ASCII subjects with late hits,
anchored misses, alternation, character classes, and capture extraction.
Some workloads were modeled on Rebar, Benchmarks Game `regex-redux`, and
`mariomka/regex-benchmark`. The README reports 21 workloads at 10 MiB,
100 MiB, and 1 GiB, and a nine-workload subset at 10 GiB.

The harness prepared each subject and checked the expected match or capture
offsets before timing. It reported the median wall time from three samples.
Each 10 MiB sample ran three searches and reported time per search. Larger
samples ran one search each. The throughput figures divide subject size by
median wall time.

Peak RSS measures the whole process, including runtime startup and prepared
subjects. For these ASCII fixtures, the Lisp and Rust engines used
one-byte subject representations and PostgreSQL's C engine used four-byte
characters. The SBCL allocation figure measures Lisp heap allocation during
the timed searches, so it excludes subject preparation.

## Multi-Lisp microbenchmark (`v1.2.0`)

The non-SBCL comparison in the README warmed each scanner once, verified
identical match counts across all five implementations, and took the minimum
wall time across three batches of fixed iteration counts on ASCII
`base-string` log subjects (`needle_not_present_xyz`, `(?i)postgresql`, and
`\merror\M|\mwarning\M|\mnotice\M`).
