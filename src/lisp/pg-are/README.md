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

Measured on a 12th Gen Intel Core i7-12700K (x86-64, AVX2), SBCL 2.6.11.47,
and `rustc 1.100.0` (`regex` 1.13.2) via `src/lisp/t/regex-benchmark.sh 10`
(median wall time in milliseconds across 3 samples of 3 executions each;
`pg-are` conses 0 bytes per execution on all cases):

| Case | Pattern | `pg-are` | `CL-PPCRE` | `nightmare+simd` | `rust (rg)` | `pg C` |
|---|---|---:|---:|---:|---:|---:|
| `literal` | `needle` | 0.366 | 104.946 | 0.644 | **0.230** | 23.278 |
| `fixed` | `id=[0-9][0-9]` | **0.316** | 111.021 | 0.549 | 0.377 | 23.180 |
| `dense` | `^[a-z]+![0-9]` | **0.195** | 56.178 | 3.474 | 13.832 | 23.219 |
| `holdout-dense` | `(a\|b)c+d` | 0.313 | 13.041 | 4.744 | **0.292** | 23.209 |
| `holdout-span` | `(xy\|xz)[0-9]+` | **0.190** | 135.255 | 0.530 | 0.746 | 23.367 |
| `holdout-mixed` | `^[a-z]+![0-9]` | **0.215** | 56.632 | 3.576 | 14.009 | 23.366 |
| `holdout-range` | `[0-9]+!` | **0.207** | 62.617 | 0.627 | 0.280 | 23.317 |
| `holdout-dense-range` | `[a-z]z` | 0.349 | 13.002 | 0.397 | **0.173** | 23.279 |
| `dense-range-tail` | `[a-z]z` | **0.225** | 90.949 | 0.447 | 0.238 | 23.562 |
| `dense-range-class` | `[a-z][0-9]` | **0.211** | 85.090 | 0.536 | 13.850 | 23.215 |
| `dense-range-reverse` | `[0-9]a` | **0.241** | 80.821 | 0.407 | 0.407 | 23.264 |
| `dense-range-fold` | `(?i)[a-z]z` | **0.315** | 150.805 | 0.607 | 0.372 | 23.415 |
| `dense-range-reject` | `[a-z][^a][a-z]` | **0.271** | 93.235 | 0.484 | 13.889 | 23.363 |
| `rebar-alt` | `Sherlock\|Holmes\|Watson\|Irene\|Adler` | 0.607 | 205.452 | **0.598** | 0.871 | 23.331 |
| `rebar-words` | `[A-Za-z]+ing` | **6.901** | 516.591 | 9.532 | 13.773 | 23.397 |
| `rebar-bounded` | `[a-q][^u-z]{13}x` | **0.205** | 311.355 | N/A | 0.206 | 674.024 |
| `rebar-date` | `[0-9]{4}-[0-9]{2}-[0-9]{2}` | 0.626 | 65.894 | **0.603** | 0.641 | 23.229 |
| `redux-dna` | `agggtaaa\|tttaccct` | **0.613** | 114.014 | 10.573 | 0.810 | 23.354 |
| `redux-dna-class` | `[cgt]gggtaaa\|tttaccc[acg]` | **0.442** | 182.761 | 7.664 | 0.821 | 23.266 |
| `mariomka-email` | `[A-Za-z0-9._%+-]+@...` | 0.322 | 541.434 | 10.575 | **0.287** | 23.224 |
| `mariomka-ipv4` | `[0-9]{1,3}\.[0-9]{1,3}...` | **0.284** | 56.570 | 0.546 | 6.482 | 23.123 |

`one-more-re-nightmare` reports `N/A` on `rebar-bounded` because compiling
`[a-q][^u-z]{13}x` exceeds its DFA state limit. PostgreSQL's native C
engine (`pg C`) clusters tightly around `~23.3 ms` across 20 of the 21
cases not because of fixed startup overhead — it scales linearly at
`~2.3 ms/MiB` (`~2.22 ns/char`, verified at 1 MiB vs 10 MiB) — but because
Spencer's engine has no SIMD or literal/range pre-filtering: once its lazy
DFA cache warms up, every pattern that fits in the cache executes the same
scalar color-map + transition-table loop over 4-byte `pg_wchar`s (40 MiB
per 10M characters). Its sole outlier (`rebar-bounded` at `674 ms`) is
where the DFA cache thrashes on the exponential subset state space of
`[a-q][^u-z]{13}x`.

Across these 21 workloads, `pg-are` is fastest overall on **15 / 21** (and
**19 / 21** among the pure-Lisp engines), outperforming CL-PPCRE on every
case and staying competitive with or ahead of Rust's `regex` crate on most
large-subject scans while remaining within PostgreSQL ARE semantics.

### Scaling beyond L3 cache (100 MiB, 1 GiB, 10 GiB)

Once the subject exceeds the i7-12700K's 25 MiB L3 cache, the SIMD pre-filtered
paths saturate single-core DRAM bandwidth (~17–20 GiB/s) and scale linearly all
the way to 10 GiB with 0 bytes consed per execution (~10.34 GiB peak RSS on a
10 GiB subject with `--dynamic-space-size 16384`):

- **100 MiB** (full 21-case × 5-engine sweep): `pg-are` is fastest on **21 / 21**
  pure-Lisp workloads and **17 / 21** overall (5.06–8.26 ms on all SIMD cases,
  69.15 ms on `rebar-words`; `pg C` stays linear at ~230 ms, 6581 ms on
  `rebar-bounded`).
- **1 GiB (`1024 MiB`)** (21 cases across `pg-are`, `nightmare+simd`, and
  `rust (rg)`): `pg-are` wins **19 / 21** pure-Lisp and **12 / 21** overall,
  sustaining 11–20 GiB/s on all 20 SIMD cases (e.g., `dense` 50.4 ms,
  `mariomka-ipv4` 65.4 ms vs 92.7 ms `nightmare` and 103.9 ms `rust`).
- **10 GiB (`10240 MiB`)** (median wall time in **seconds**, 3 samples each):

| Case | `pg-are` (s) | `nightmare+simd` (s) | `rust (rg)` (s) | `pg-are` GiB/s |
|---|---:|---:|---:|---:|
| `literal` | 0.589 | 0.849 | **0.571** | 16.97 |
| `dense` | **0.514** | 4.614 | 14.153 | 19.45 |
| `holdout-range` | 0.585 | 0.580 | **0.493** | 17.11 |
| `rebar-alt` | 0.870 | **0.757** | 0.987 | 11.49 |
| `rebar-bounded` | 0.506 | N/A | **0.474** | 19.76 |
| `rebar-date` | **0.578** | 0.820 | 0.766 | 17.30 |
| `redux-dna` | **0.722** | 10.968 | 0.983 | 13.85 |
| `mariomka-email` | 0.509 | 10.166 | **0.478** | 19.65 |
| `mariomka-ipv4` | **0.564** | 0.823 | 7.242 | 17.73 |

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
