# pg-are

`pg-are` is an SBCL library for PostgreSQL advanced regular expressions
using C-collation character semantics. This directory is self-contained.
It needs SBCL and ASDF. The PostgreSQL server, SQL integration, and native
regex fallback stay in the server.

Put this directory on ASDF's source registry or load its system definition.

```lisp
(require :asdf)
(asdf:load-asd #P"/path/to/pg-are/pg-are.asd")
(asdf:load-system "pg-are")
```

```lisp
(let* ((pattern (pg-are:compile-pattern "(a+)b"))
       (scratch (pg-are:make-workspace pattern 128)))
  (pg-are:match-p pattern "xaaab" :workspace scratch) ; true
  (pg-are:match-span pattern "xaaab" :workspace scratch)) ; values 1, 4
```

- `compile-pattern` accepts `:ignore-case` and `:capture`. Use
  `:capture nil` for Boolean-only compilation.
- `match-p` searches anywhere in the subject. `match-span` returns the
  half-open character offsets of the first capture or, if the pattern has
  no captures, the whole match. It returns two NIL values if no match was
  found or the first capture did not participate.
- Both matching functions accept an optional zero-argument `:poll`
  callback. A nonlocal exit from the callback cancels the match.
- A compiled pattern can be shared. A workspace belongs to one compiled
  pattern and one active match at a time. Use separate workspaces for
  concurrent or nested matches. Workspace capacity is in characters.
- Warm matches on simple strings can avoid allocation with supplied scratch.
  Some backreference patterns can grow repeat scratch. Non-simple strings
  can require a copy.
- `invalid-pattern` carries a PostgreSQL syntax diagnostic. The engine
  signals `unsupported-pattern` if it cannot compile a pattern or complete
  a match within its supported paths and work limits. Both inherit from
  `regex-error`.

Use `create-scanner-into` and `scan-into` to reuse capture buffers across
subjects. Supply distinct simple vectors with room for every capture.

```lisp
(let ((scanner (pg-are:create-scanner-into "([A-Z]+):([0-9]+)"))
      (starts (make-array 2))
      (ends (make-array 2)))
  (pg-are:scan-into scanner "AB:42" starts ends))
;; Returns 0, 5, 2. STARTS holds #(0 3) and ENDS holds #(2 5).
```

The return values on a hit are the whole-match start, end, and capture count.
Capture offsets are absolute character offsets in the subject, and an
unmatched group has NIL in both vectors. A miss returns NIL and leaves both
vectors untouched. Entries beyond the capture count are preserved. Share a
compiled scanner across calls and supply separate vectors for concurrent
scans. Supported fixed-field scans write directly into the buffers. Other
patterns use the regular scanner and copy its captures.

Run the standalone smoke tests with `(asdf:test-system "pg-are")`.
See [LICENSE](LICENSE) and the Spencer notice in [are.lisp](are.lisp).

## Engine design

**pg-are** compiles a pattern into a plan that selects reusable search
routines for PostgreSQL's ARE rules on SBCL. At the earliest match position,
it applies PostgreSQL's longest or shortest match preference. For example,
`a|ab` on `ab` selects `ab`. The engine can skip to required text
even in the middle or at the end of a pattern. Its general matcher uses an
NFA, with a small lazy DFA for some Boolean searches. It can find the whole
match before resolving the groups inside it, and some short record scanners
write capture offsets directly into reusable buffers.
[PostgreSQL matching rules](https://www.postgresql.org/docs/18/functions-matching.html#POSIX-MATCHING-RULES)

**one-more-re-nightmare** builds a deterministic state machine up front and
uses the Lisp compiler to turn it into native code for each supported string
representation. State transitions can record capture offsets as the machine
scans, following POSIX match selection. Its AVX2 path can skip to a fixed
prefix that includes character classes. Building the machine and compiling
it adds up-front work that repeated searches can amortize.
[Nightmare compiler](https://applied-langua.ge/posts/omrn-compiler.html)

**Rust regex** chooses among several built-in matchers. A literal can go
straight to substring search, while a more general pattern can use a lazy
DFA that builds states as it encounters them. For captures it often finds
the whole-match span with a fast matcher and runs a capture-aware NFA only
over that span. It uses leftmost-first matching, so `a|ab` on `ab` selects
`a`. Its syntax excludes lookaround and backreferences, and a single search
takes at most linear time in the input for a fixed pattern.
[Rust engine composition](https://docs.rs/regex-automata/latest/regex_automata/meta/struct.Regex.html#composition)
and [search guarantees](https://docs.rs/regex/latest/regex/#untrusted-input)

**PCRE2** uses Perl-style matching in its standard engine. It tries
alternatives in pattern order and backtracks when a choice fails. With JIT
enabled, it compiles the pattern's search and capture logic into native code.
Checks for required characters can rule out large parts of the input early.
Ambiguous patterns can still make the matcher revisit the same text.
[PCRE2 matching](https://www.pcre.org/current/doc/html/pcre2matching.html),
[JIT](https://www.pcre.org/current/doc/html/pcre2jit.html), and
[performance](https://www.pcre.org/current/doc/html/pcre2perform.html)

## Warm comparison with Rust and PCRE2 JIT

Run `src/lisp/t/regex-competitive.sh all /path/to/rebar > regex.csv` from
the repository root. The script needs SBCL, Cargo, a C compiler and the
PCRE2 8-bit development headers and library with JIT support. It discovers
PCRE2 through `pkg-config`. Set `PCRE2_CFLAGS` and `PCRE2_LIBS` to use
a different installation.

The `all` suite runs the 21 shared 10 MiB fixtures and 12 holdouts that cover
short records, captures, assertions, wide strings and scans with many
false candidates. Run `stock` for the shared fixtures or `holdouts` for
the extra cases. The holdouts use the Sherlock and Russian OpenSubtitles
fixtures from [rebar at `463d00f`](https://github.com/BurntSushi/rebar/tree/463d00f31887e84c38467805b9e3122c314b9521).
Pass a checkout of that revision as the second argument for `all` or
`holdouts`.

The runners compile patterns and prepare subjects once. The harness
checks the expected hit counts and compares per-subject results before
timing nine interleaved batches. It writes individual samples to stdout
and engine versions and median ratios to stderr. Cargo uses the checked-in
lockfile for this comparison. Rust is omitted for the lookahead and
backreference cases. To check the 2× warm-match target on a comparable
machine, set `PG_ARE_MAX_RATIO=2`. The timing threshold uses the median
for the faster available competitor.

Run `src/lisp/t/regex-competitive.sh compile` to measure `pg-are`
pattern compilation separately. Set `PG_ARE_ASD` to the absolute path
of another checkout's `pg-are.asd` to run any suite against that version.

### Sample warm results

Measured on one logical CPU of an Intel Core i7-12700K, with SBCL 2.6.11.47,
Rust regex 1.13.2, and PCRE2 10.47 JIT. The ratio divides the pg-are median
by the lowest available competitor median for each case. The SWAR run
selects the portable pg-are backend on the same host. SBCL and libc
can still use hardware-specific routines. Short capture records use
scalar BMI2 validation when available.

| Suite | Cases | Within 1.2× | Within 1.4× | Within 2× | Worst ratio |
|---|---:|---:|---:|---:|---:|
| AVX2, 10 MiB fixtures | 21 | 19 | 21 | 21 | 1.34× |
| AVX2, checked-in holdouts | 12 | 8 | 10 | 12 | 1.51× |
| AVX2, real-text rows | 8 | 3 | 6 | 8 | 1.42× |
| AVX2, PostgreSQL C-source rows | 4 | 4 | 4 | 4 | 1.18× |
| SWAR, checked-in fixtures and holdouts | 33 | 22 | 27 | 33 | 1.86× |
| SWAR, real-text rows | 8 | 2 | 5 | 8 | 1.54× |
| SWAR, PostgreSQL C-source rows | 4 | 2 | 4 | 4 | 1.24× |

The real-text samples use CPython and Rust source, log lines, and UnicodeData
records from the pinned Rebar checkout. The C-source samples use PostgreSQL
backend source. The additional samples compare Boolean results or all capture
spans before timing. AVX2 times below are median nanoseconds per row.

| Case | Rows | pg-are | Rust regex | PCRE2 JIT | Ratio |
|---|---:|---:|---:|---:|---:|
| `rust-error-macro` | 213,755 | 26.22 | 27.21 | 31.07 | 0.96× |
| `python-decorator` | 760,159 | 18.29 | 29.13 | 18.35 | 1.00× |
| `python-f-string` | 760,159 | 24.31 | 34.59 | 17.36 | 1.40× |
| `python-def` | 760,159 | 47.35 | 64.74 | 33.30 | 1.42× |
| `rust-test-attribute` | 213,755 | 32.54 | 50.41 | 27.85 | 1.17× |
| `rebar-ruff` | 760,159 | 47.02 | 38.14 | 90.23 | 1.23× |
| `rebar-log-5-captures` | 100 | 192.37 | 2260.71 | 139.94 | 1.37× |
| `rebar-ucd-15-captures` | 34,924 | 109.67 | 171.56 | 79.70 | 1.38× |
| `c-preprocessor` | 290,288 | 15.79 | 20.00 | 18.81 | 0.84× |
| `c-call-error` | 290,288 | 27.20 | 26.39 | 23.14 | 1.18× |
| `c-macro-name` | 290,288 | 21.61 | 23.14 | 19.35 | 1.12× |
| `c-function-end` | 290,288 | 24.59 | 24.78 | 21.43 | 1.15× |

### Cases investigated against PCRE2 JIT

Ratios divide the pg-are median by the PCRE2 JIT median on the same
dataset. Before uses `10cbae5ba6e`. Current uses the same samples as the
warm comparison above. Times are AVX2-run medians in nanoseconds per
subject. The UnicodeData row uses ordinary `scan`.

| Case | Subjects | pg-are (ns) | PCRE2 JIT (ns) | AVX2 before | AVX2 current | SWAR before | SWAR current |
|---|---:|---:|---:|---:|---:|---:|---:|
| `log-capture` | 4,096 | 16.35 | 17.25 | 1.69× | 0.95× | 1.62× | 0.84× |
| `record-backref` | 4,096 | 23.48 | 19.27 | 1.46× | 1.22× | 1.32× | 1.44× |
| `log-lookahead` | 4,096 | 35.86 | 24.17 | 1.37× | 1.48× | 1.39× | 1.36× |
| `sherlock-word-suffix` | 8,192 | 59.00 | 53.01 | 1.13× | 1.11× | 1.12× | 1.11× |
| `sherlock-literal` | 8,192 | 15.21 | 12.08 | 1.12× | 1.26× | 0.95× | 1.20× |
| `log-prefix` | 4,096 | 12.96 | 12.62 | 1.02× | 1.03× | 0.91× | 1.14× |
| `64m-literal-tail` | 1 | 4,321,511.14 | 4,926,250.88 | 0.88× | 0.88× | 1.04× | 1.38× |
| `rebar-date` | 1 | 321,711.55 | 389,953.85 | 0.80× | 0.82× | 1.12× | 1.17× |
| `python-decorator` | 760,159 | 18.29 | 18.35 | 1.06× | 1.00× | 1.11× | 1.09× |
| `python-f-string` | 760,159 | 24.31 | 17.36 | 1.49× | 1.40× | 1.48× | 1.45× |
| `python-def` | 760,159 | 47.35 | 33.30 | 1.38× | 1.42× | 1.38× | 1.43× |
| `rust-test-attribute` | 213,755 | 32.54 | 27.85 | 1.23× | 1.17× | 1.21× | 1.20× |
| `rebar-log-5-captures` | 100 | 192.37 | 139.94 | 1.37× | 1.37× | 1.38× | 1.36× |
| `rebar-ucd-15-captures` | 34,924 | 109.67 | 79.70 | 1.29× | 1.38× | 1.71× | 1.54× |
| `c-call-error` | 290,288 | 27.20 | 23.14 | 1.23× | 1.18× | 1.26× | 1.24× |
| `c-macro-name` | 290,288 | 21.61 | 19.35 | 1.09× | 1.12× | 1.04× | 1.09× |
| `c-function-end` | 290,288 | 24.59 | 21.43 | 1.20× | 1.15× | 1.15× | 1.23× |

### UnicodeData with reusable capture buffers

A separate paired run on all 34,924 UnicodeData rows compares ordinary
`scan` and `scan-into` with preallocated result vectors. Each runner writes
the same output spans. Times are median nanoseconds per row and allocation
counts Lisp heap bytes per row.

| Backend | `scan` ns | `scan-into` ns | PCRE2 JIT ns | `scan` bytes | `scan-into` bytes |
|---|---:|---:|---:|---:|---:|
| AVX2 | 110.30 | 69.80 | 72.90 | 288 | 0 |
| SWAR | 157.70 | 117.41 | 98.15 | 288 | 0 |

## Large-subject benchmarks

The scale tables below record the sweep at `be1ae2ced75`.

From the repository root, run `src/lisp/t/regex-benchmark.sh` to compare
pg-are, CL-PPCRE, `one-more-re-nightmare` (with `one-more-re-nightmare-simd`
when available), Rust's `regex` crate (`regex::bytes::Regex` with
`.unicode(false)`, ripgrep's engine, when `cargo` is available), and
PostgreSQL's native C regex engine at 1, 10, 100, and 1024 MiB. Pass sizes
in MiB to run a subset. The script requires SBCL, CL-PPCRE on ASDF's source
registry, a configured PostgreSQL checkout, a C compiler, and GNU time. The
1024 MiB run needs space for C's 4 GiB decoded subject plus runtime overhead.

The generated ASCII fixtures cover late literal and fixed-width hits,
an anchored repetition miss, and holdouts for an alternate-prefix miss
and first-capture extraction. Setup and the first checked execution
precede the three timed samples. The C and Rust adapters compile once per
sample and batch their executions in one foreign call. The CSV includes CPU
and wall seconds and SBCL bytes allocated per execution, plus peak
process RSS in KiB. RSS includes runtime startup and the prepared native
subject representation (one byte per character for the Lisp and Rust engines,
four for the C engine). The mixed-input and leading-range holdouts exercise
stable transitions across different characters, sparse character-class
candidates, and a class that matches at nearly every starting position.
The dense-range cases also cover late hits, later positive and negated
classes, a sparse leading class, and case folding. Additional workloads
mirror classic patterns from `rebar` (multi-branch alternation, suffix
words, bounded repeats, ISO dates), Benchmarks Game `regex-redux` (DNA
FASTA sequences), and `mariomka/regex-benchmark` (email and IPv4 matching)
on deterministic prose and FASTA haystacks.

On x86-64 with AVX2 enabled, pg-are uses the vector loads provided by recent
versions of SBCL's bundled `sb-simd`. Range scans (4x unrolled), dual-byte
literal pair scans, adjacent range+literal pair scans, 2-byte AVX2 Teddy
(`VPSHUFB` nibble-LUT) alternation scans, multi-byte start-set scans, and
2-branch triple scans check vectors of character codes at a time; the Boolean
NFA combines interior/suffix literal anchoring, required-literal pre-filtering,
a stack-local lazy ASCII DFA, lazy bounded-width lookarounds, and stable-run
skipping. Supported little-endian 64-bit SBCL builds without the AVX2
backend use SWAR probes. Remaining configurations use scalar scans.

### Sample 10 MiB results

Measured on one logical CPU of an Intel Core i7-12700K (x86-64, AVX2)
with SBCL 2.6.11.47, Rust regex 1.13.2 (`rustc 1.100.0`),
the 2025-06-22 CL-PPCRE snapshot, and the Quicklisp 2026-01-01 build of
`one-more-re-nightmare` with its SIMD extension. The tables show median
wall time from three samples. Each 10 MiB sample runs three executions
and reports time per execution. Each larger sample runs one execution.
Bold marks the fastest measured median before rounding. The nightmare
adapter uses unanchored forms of `dense` and `holdout-mixed`. The harness
checks the expected result for each engine.

| Case | Pattern | `pg-are` (ms) | `CL-PPCRE` (ms) | `nightmare+simd` (ms) | Rust regex (ms) | `pg C` (ms) |
|---|---|---:|---:|---:|---:|---:|
| `literal` | `needle` | **0.260** | 111.912 | 0.601 | 0.266 | 23.117 |
| `fixed` | `id=[0-9][0-9]` | **0.196** | 110.808 | 0.588 | 0.355 | 23.369 |
| `dense` | `^[a-z]+![0-9]` | **0.302** | 56.230 | 4.480 | 13.754 | 23.262 |
| `holdout-dense` | `(a\|b)c+d` | **0.251** | 13.051 | 4.548 | 0.382 | 23.164 |
| `holdout-span` | `(xy\|xz)[0-9]+` | **0.273** | 132.295 | 0.366 | 0.554 | 23.118 |
| `holdout-mixed` | `^[a-z]+![0-9]` | **0.235** | 56.123 | 4.423 | 13.873 | 23.101 |
| `holdout-range` | `[0-9]+!` | 0.326 | 60.644 | 0.272 | **0.230** | 23.281 |
| `holdout-dense-range` | `[a-z]z` | 0.241 | 13.163 | 0.408 | **0.174** | 23.363 |
| `dense-range-tail` | `[a-z]z` | 0.262 | 88.055 | 0.499 | **0.189** | 23.160 |
| `dense-range-class` | `[a-z][0-9]` | **0.245** | 83.968 | 0.434 | 13.690 | 23.050 |
| `dense-range-reverse` | `[0-9]a` | **0.225** | 80.084 | 0.550 | 0.438 | 23.336 |
| `dense-range-fold` | `(?i)[a-z]z` | 0.259 | 152.003 | 0.488 | **0.248** | 23.244 |
| `dense-range-reject` | `[a-z][^a][a-z]` | **0.277** | 93.172 | 0.691 | 13.947 | 23.299 |
| `rebar-alt` | `Sherlock\|Holmes\|Watson\|Irene\|Adler` | **0.493** | 206.273 | 0.710 | 0.896 | 23.383 |
| `rebar-words` | `[A-Za-z]+ing` | **0.365** | 525.909 | 10.445 | 13.861 | 23.405 |
| `rebar-bounded` | `[a-q][^u-z]{13}x` | 0.273 | 319.533 | N/A | **0.218** | 667.207 |
| `rebar-date` | `[0-9]{4}-[0-9]{2}-[0-9]{2}` | **0.266** | 64.742 | 0.450 | 0.448 | 23.486 |
| `redux-dna` | `agggtaaa\|tttaccct` | **0.497** | 113.138 | 11.117 | 0.825 | 23.379 |
| `redux-dna-class` | `[cgt]gggtaaa\|tttaccc[acg]` | **0.397** | 181.132 | 6.576 | 0.802 | 23.392 |
| `mariomka-email` | `[A-Za-z0-9._%+-]+@...` | 0.271 | 544.590 | 10.556 | **0.230** | 23.483 |
| `mariomka-ipv4` | `[0-9]{1,3}\.[0-9]{1,3}...` | **0.339** | 56.419 | 0.446 | 6.227 | 23.489 |

pg-are posted the fastest median in **15 of 21** cases.
It was within 2× of the fastest competitor in **21 of 21** cases.
The highest ratio was 1.42× on `holdout-range`.

### Scaling beyond L3 cache

The 100 MiB sweep uses the five engines above. The 1 GiB sweep uses
pg-are, nightmare with SIMD, and Rust regex on all 21 cases. The 10 GiB
sweep uses nine of those cases with the same three engines and
`--dynamic-space-size 16384`. Both sweeps use `regex-benchmark.lisp`
directly to select engines.

`rebar-bounded` exceeds the `one-more-re-nightmare` DFA state limit.

#### 100 MiB

| Case | `pg-are` (ms) | `CL-PPCRE` (ms) | `nightmare+simd` (ms) | Rust regex (ms) | `pg C` (ms) |
|---|---:|---:|---:|---:|---:|
| `literal` | **6.327** | 1,114.285 | 9.912 | 6.712 | 232.861 |
| `fixed` | **6.291** | 1,094.759 | 9.877 | 6.557 | 232.647 |
| `dense` | **6.655** | 565.417 | 45.211 | 137.586 | 232.823 |
| `holdout-dense` | 7.101 | 131.375 | 45.956 | **7.040** | 232.366 |
| `holdout-span` | **7.031** | 1,330.674 | 8.295 | 9.314 | 232.709 |
| `holdout-mixed` | **7.348** | 565.404 | 46.132 | 137.209 | 232.570 |
| `holdout-range` | 8.092 | 608.544 | 7.535 | **6.107** | 231.376 |
| `holdout-dense-range` | 7.403 | 130.682 | 7.993 | **6.167** | 231.381 |
| `dense-range-tail` | 7.249 | 879.865 | 7.918 | **6.168** | 228.392 |
| `dense-range-class` | **7.283** | 831.491 | 8.241 | 136.155 | 228.990 |
| `dense-range-reverse` | 8.045 | 794.024 | **7.973** | 8.041 | 228.838 |
| `dense-range-fold` | 8.366 | 1,509.204 | 9.779 | **5.975** | 231.229 |
| `dense-range-reject` | **7.830** | 923.233 | 8.819 | 137.371 | 233.199 |
| `rebar-alt` | 9.740 | 2,115.546 | **9.609** | 10.833 | 234.149 |
| `rebar-words` | **7.766** | 5,275.579 | 106.405 | 138.814 | 235.080 |
| `rebar-bounded` | **6.869** | 3,118.678 | N/A | 8.620 | 6,760.211 |
| `rebar-date` | **6.562** | 632.919 | 9.629 | 8.073 | 233.946 |
| `redux-dna` | **8.414** | 1,137.066 | 105.358 | 11.023 | 233.777 |
| `redux-dna-class` | **8.032** | 1,797.397 | 64.794 | 12.686 | 234.500 |
| `mariomka-email` | **7.986** | 5,588.141 | 139.447 | 10.307 | 233.720 |
| `mariomka-ipv4` | **7.649** | 569.294 | 10.415 | 12.039 | 233.295 |

pg-are posted the fastest median in **14 of 21** cases.
It was within 2× of the fastest competitor in **21 of 21** cases.
The highest ratio was 1.40× on `dense-range-fold`.

#### 1 GiB

| Case | `pg-are` (ms) | `nightmare+simd` (ms) | Rust regex (ms) |
|---|---:|---:|---:|
| `literal` | **56.627** | 89.550 | 64.395 |
| `fixed` | **61.152** | 88.122 | 66.092 |
| `dense` | **63.230** | 368.195 | 1,426.371 |
| `holdout-dense` | **58.474** | 512.358 | 66.582 |
| `holdout-span` | **62.656** | 82.650 | 88.198 |
| `holdout-mixed` | **58.914** | 369.246 | 1,415.855 |
| `holdout-range` | 65.300 | 64.855 | **55.368** |
| `holdout-dense-range` | 67.369 | 70.929 | **54.013** |
| `dense-range-tail` | 65.596 | 76.434 | **58.456** |
| `dense-range-class` | **60.348** | 80.156 | 1,425.636 |
| `dense-range-reverse` | **59.373** | 75.880 | 79.642 |
| `dense-range-fold` | 68.614 | 83.722 | **63.130** |
| `dense-range-reject` | **59.441** | 81.998 | 1,416.510 |
| `rebar-alt` | **78.791** | 87.325 | 107.150 |
| `rebar-words` | **70.444** | 1,024.952 | 1,416.051 |
| `rebar-bounded` | 59.845 | N/A | **58.507** |
| `rebar-date` | **61.326** | 87.702 | 77.275 |
| `redux-dna` | **82.272** | 1,064.838 | 110.505 |
| `redux-dna-class` | **75.580** | 643.644 | 114.121 |
| `mariomka-email` | 61.731 | 975.101 | **59.018** |
| `mariomka-ipv4` | **67.699** | 89.072 | 99.153 |

pg-are posted the fastest median in **15 of 21** cases.
It was within 2× of the fastest competitor in **21 of 21** cases.
The highest ratio was 1.25× on `holdout-dense-range`.

#### 10 GiB

| Case | `pg-are` (s) | `nightmare+simd` (s) | Rust regex (s) | `pg-are` GiB/s |
|---|---:|---:|---:|---:|
| `literal` | **0.610** | 1.292 | 0.634 | 16.40 |
| `dense` | **0.583** | 3.672 | 14.184 | 17.15 |
| `holdout-range` | 0.622 | 0.597 | **0.520** | 16.08 |
| `rebar-alt` | 0.991 | **0.830** | 1.035 | 10.09 |
| `rebar-bounded` | 0.582 | N/A | **0.505** | 17.17 |
| `rebar-date` | **0.561** | 0.822 | 0.713 | 17.84 |
| `redux-dna` | **0.749** | 10.709 | 1.046 | 13.35 |
| `mariomka-email` | 0.567 | 9.818 | **0.508** | 17.64 |
| `mariomka-ipv4` | **0.620** | 0.811 | 6.653 | 16.13 |

pg-are posted the fastest median in **5 of 9** cases.
It was within 2× of the fastest competitor in **9 of 9** cases.
The highest ratio was 1.20× on `holdout-range`.

pg-are scanned at 10.09–17.84 GiB/s in these runs, with up to
10.30 GiB peak process RSS.

SBCL recorded zero Lisp heap bytes during the measured pg-are executions
at all four sizes.

## CL-PPCRE-style scanning

`create-scanner` compiles a string to a reusable scanner function. `scan`
takes a scanner or pattern string and returns the whole match start and
end, followed by vectors of capture starts and ends. Unmatched captures
have NIL entries. `scan-to-strings` returns the whole match and a vector
of captured strings. Both functions accept `:start` and `:end` and
return offsets relative to the original string. The selected half-open slice
is the subject for matching, including anchors and assertions.

```lisp
(let ((scanner (pg-are:create-scanner "([a-z]+)=([0-9]+)")))
  (pg-are:scan scanner "xx id=42" :start 3)) ; values 3, 8, #(3 6), #(5 8)
```

This interface supports a regular subset of PostgreSQL ARE patterns and uses
PostgreSQL match selection. It signals `unsupported-pattern` for patterns whose
exact preference or capture dissection it cannot determine. Patterns with backreferences use `compile-pattern`
and `match-span`. The scanner accepts the CL-PPCRE mode keywords for
case folding, multiline anchors, dot matching newlines, and expanded
patterns. Perl-only escapes and constructs follow the PostgreSQL dialect
rules. Bounded scans may copy the requested substring. Capture vectors
are allocated for matches with captures.
