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

Run the standalone smoke tests with `(asdf:test-system "pg-are")`.
See [LICENSE](LICENSE) and the Spencer notice in [are.lisp](are.lisp).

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
uses the same x86-64 host with AVX2 disabled.

| Suite | Cases | Within 2× | Worst ratio |
|---|---:|---:|---:|
| AVX2, 10 MiB fixtures | 21 | 21 | 1.67× |
| AVX2, checked-in holdouts | 12 | 12 | 1.69× |
| AVX2, real-text rows | 8 | 8 | 1.49× |
| AVX2, PostgreSQL C-source rows | 4 | 4 | 1.23× |
| SWAR, checked-in fixtures and holdouts | 33 | 33 | 1.98× |
| SWAR, real-text rows | 8 | 8 | 1.93× |
| SWAR, PostgreSQL C-source rows | 4 | 4 | 1.26× |

The real-text samples use CPython and Rust source, log lines, and UnicodeData
records from the pinned Rebar checkout. The C-source samples use PostgreSQL
backend source. The additional samples compare Boolean results or all capture
spans before timing. AVX2 times below are median nanoseconds per row.

| Case | Rows | pg-are | Rust regex | PCRE2 JIT | Ratio |
|---|---:|---:|---:|---:|---:|
| `rust-error-macro` | 213,755 | 31.26 | 25.71 | 30.36 | 1.22× |
| `python-decorator` | 760,159 | 16.47 | 28.05 | 15.51 | 1.06× |
| `python-f-string` | 760,159 | 24.98 | 33.77 | 16.81 | 1.49× |
| `python-def` | 760,159 | 30.16 | 42.71 | 21.86 | 1.38× |
| `rust-test-attribute` | 213,755 | 19.89 | 31.27 | 16.16 | 1.23× |
| `rebar-ruff` | 760,159 | 33.56 | 23.78 | 66.71 | 1.41× |
| `rebar-log-5-captures` | 100 | 186.40 | 2262.69 | 136.51 | 1.37× |
| `rebar-ucd-15-captures` | 34,924 | 85.10 | 159.96 | 65.90 | 1.29× |
| `c-preprocessor` | 290,288 | 14.51 | 19.44 | 18.26 | 0.79× |
| `c-call-error` | 290,288 | 26.20 | 24.49 | 21.36 | 1.23× |
| `c-macro-name` | 290,288 | 20.19 | 22.80 | 18.49 | 1.09× |
| `c-function-end` | 290,288 | 22.62 | 23.65 | 18.80 | 1.20× |

## Large-subject benchmarks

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
with SBCL 2.6.11.47, Rust regex 1.13.2 (`rustc 1.100.0`), and the
Quicklisp 2026-01-01 builds of CL-PPCRE and `one-more-re-nightmare`
with its SIMD extension. The table shows median wall time in milliseconds
from three samples of three executions each using `regex-benchmark.lisp`.
Bold marks the fastest median before rounding. SBCL recorded zero bytes
allocated during pg-are execution in these samples.

| Case | Pattern | `pg-are` | `CL-PPCRE` | `nightmare+simd` | Rust regex | `pg C` |
|---|---|---:|---:|---:|---:|---:|
| `literal` | `needle` | 0.278 | 107.707 | 0.740 | **0.269** | 23.236 |
| `fixed` | `id=[0-9][0-9]` | **0.254** | 109.716 | 0.565 | 0.448 | 23.177 |
| `dense` | `^[a-z]+![0-9]` | **0.271** | 55.823 | 4.544 | 13.741 | 23.095 |
| `holdout-dense` | `(a\|b)c+d` | **0.303** | 12.687 | 4.795 | 0.349 | 23.343 |
| `holdout-span` | `(xy\|xz)[0-9]+` | **0.281** | 132.272 | 0.390 | 0.622 | 23.080 |
| `holdout-mixed` | `^[a-z]+![0-9]` | **0.266** | 57.498 | 4.327 | 13.723 | 23.327 |
| `holdout-range` | `[0-9]+!` | 0.318 | 60.784 | 0.276 | **0.223** | 23.117 |
| `holdout-dense-range` | `[a-z]z` | 0.248 | 13.034 | 0.410 | **0.247** | 23.037 |
| `dense-range-tail` | `[a-z]z` | 0.347 | 87.338 | 0.411 | **0.203** | 23.151 |
| `dense-range-class` | `[a-z][0-9]` | **0.295** | 85.848 | 0.476 | 13.848 | 22.837 |
| `dense-range-reverse` | `[0-9]a` | **0.285** | 79.919 | 0.416 | 0.390 | 23.226 |
| `dense-range-fold` | `(?i)[a-z]z` | 0.461 | 149.066 | 0.454 | **0.230** | 23.060 |
| `dense-range-reject` | `[a-z][^a][a-z]` | **0.263** | 89.487 | 0.432 | 13.696 | 23.088 |
| `rebar-alt` | `Sherlock\|Holmes\|Watson\|Irene\|Adler` | **0.511** | 202.228 | 0.556 | 0.786 | 23.507 |
| `rebar-words` | `[A-Za-z]+ing` | **0.352** | 509.699 | 10.445 | 13.681 | 23.056 |
| `rebar-bounded` | `[a-q][^u-z]{13}x` | 0.248 | 302.110 | N/A | **0.226** | 675.110 |
| `rebar-date` | `[0-9]{4}-[0-9]{2}-[0-9]{2}` | **0.219** | 62.268 | 0.428 | 0.509 | 23.794 |
| `redux-dna` | `agggtaaa\|tttaccct` | **0.384** | 109.091 | 10.663 | 0.762 | 23.117 |
| `redux-dna-class` | `[cgt]gggtaaa\|tttaccc[acg]` | **0.407** | 177.276 | 7.568 | 0.846 | 23.035 |
| `mariomka-email` | `[A-Za-z0-9._%+-]+@...` | 0.265 | 545.671 | 10.653 | **0.231** | 23.272 |
| `mariomka-ipv4` | `[0-9]{1,3}\.[0-9]{1,3}...` | **0.352** | 55.962 | 0.496 | 6.514 | 23.516 |

`one-more-re-nightmare` could not compile `rebar-bounded` within its DFA
state limit. The native C engine processes four-byte `pg_wchar` values
and took 22.8–23.8 ms on 20 of the 21 cases.
Its DFA cache is too small for the `rebar-bounded` workload, which took
675 ms.

`pg-are` posted the fastest median in **14 of 21** cases overall and
**19 of 21** among the pure-Lisp engines. It was within 2× of the
fastest competitor in **20 of 21** cases, with a worst ratio of
2.01× on `dense-range-fold`.

### Scaling beyond L3 cache

The 10 GiB runs used the same host and engine versions. Each case
ran directly through `regex-benchmark.lisp` with `10240` MiB and
`--dynamic-space-size 16384`. Times are median wall seconds across three
one-execution samples. `pg-are` scanned at 11.94–19.65 GiB/s,
with zero bytes allocated during the measured executions and up to
10.30 GiB peak process RSS.

| Case | `pg-are` (s) | `nightmare+simd` (s) | Rust regex (s) | `pg-are` GiB/s |
|---|---:|---:|---:|---:|
| `literal` | **0.509** | 0.840 | 0.577 | 19.65 |
| `dense` | **0.535** | 3.846 | 14.072 | 18.68 |
| `holdout-range` | 0.664 | 0.578 | **0.501** | 15.05 |
| `rebar-alt` | 0.837 | **0.790** | 1.015 | 11.94 |
| `rebar-bounded` | 0.517 | N/A | **0.468** | 19.35 |
| `rebar-date` | **0.539** | 0.784 | 0.676 | 18.56 |
| `redux-dna` | **0.662** | 10.765 | 1.046 | 15.10 |
| `mariomka-email` | 0.577 | 9.841 | **0.527** | 17.32 |
| `mariomka-ipv4` | **0.621** | 0.861 | 6.610 | 16.09 |

Earlier sweeps reported at `f2a2d23c50b` used 100 MiB and 1 GiB subjects.

- **100 MiB** (full 21-case × 5-engine sweep): `pg-are` is fastest on **21 / 21**
  pure-Lisp workloads and **17 / 21** overall (5.06–8.26 ms on all SIMD cases,
  69.15 ms on `rebar-words`; `pg C` stays linear at ~230 ms, 6581 ms on
  `rebar-bounded`).
- **1 GiB (`1024 MiB`)** (21 cases across `pg-are`, `nightmare+simd`, and
  Rust regex): `pg-are` wins **19 / 21** pure-Lisp and **12 / 21** overall,
  sustaining 11–20 GiB/s on all 20 SIMD cases (e.g., `dense` 50.4 ms,
  `mariomka-ipv4` 65.4 ms vs 92.7 ms `nightmare` and 103.9 ms `rust`).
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
