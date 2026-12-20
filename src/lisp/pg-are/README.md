# cl-pg-are

`pg-are` is a fast, standalone Common Lisp library implementing PostgreSQL
Advanced Regular Expressions (ARE) with C-collation character semantics.
The library and test suite use ASDF and require no third-party Lisp libraries.

The portable matcher uses scalar scans. SBCL can also use SWAR or AVX2
acceleration on supported platforms. The test suite has passed on Linux
x86-64 with SBCL 2.6.11.47, Clozure CL (CCL) 1.14, ECL 21.2.1, ABCL 1.9.2
on OpenJDK 21, and GNU CLISP 2.49.93+.

**AI usage disclosure.** This project was built primarily by GPT 6.2 Sol,
with a substantial contribution from Gemini 4 Neon.

## Loading and testing

Run the following from the repository root. If your Lisp ships without ASDF
(as with Ubuntu's CLISP), replace `(require :asdf)` with
`(load "/path/to/asdf.lisp")`.

```lisp
(require :asdf)
(asdf:load-asd (merge-pathnames "pg-are.asd" (uiop:getcwd)))
(asdf:load-system "pg-are")
```

Run `(asdf:test-system "pg-are")` in the same REPL to run the full suite.
The separate `pg-are/tests` system includes PostgreSQL regression cases and
reduced Rebar workloads. Loading `pg-are` alone leaves the tests and fixtures
unloaded.

### Running the suite from a shell

From the repository root, set these two shell variables once.

```sh
load_asd='(asdf:load-asd (merge-pathnames "pg-are.asd" (uiop:getcwd)))'
run_tests='(asdf:test-system "pg-are")'
```

Then run the command for your implementation in the same shell.

```sh
sbcl --no-userinit --no-sysinit --non-interactive \
  --eval '(require :asdf)' \
  --eval '(declaim (sb-ext:muffle-conditions sb-ext:compiler-note))' \
  --eval "$load_asd" --eval "$run_tests"

ccl -n -b -e '(require :asdf)' -e "$load_asd" -e "$run_tests" -e '(quit)'

ecl -norc -eval '(require :asdf)' -eval "$load_asd" -eval "$run_tests" -eval '(quit)'

abcl --noinit --batch --eval '(require :asdf)' --eval "$load_asd" --eval "$run_tests"

clisp -q -norc -i "$HOME/.local/share/clisp/asdf.lisp" -x "$load_asd" -x "$run_tests"
```

- **SBCL** hides compiler optimization notes for this invocation. Remove
  the `muffle-conditions` line to see them.
- **ABCL** 1.9.2 passed on OpenJDK 21 with the JVM option
  `--add-opens=java.base/java.lang=ALL-UNNAMED`. Ubuntu 24.04's ABCL 1.9.0
  failed to create threads on this JDK.
- **CLISP** loads ASDF explicitly. Adjust the `-i` path to your copy of
  `asdf.lisp`. CLISP may warn that ASDF is adding a method to the already
  called generic function `PERFORM` when it registers the test system.

The suite checks how matching time scales with subject length on all five
implementations. The 250 ms limit for the 64,000-character case applies
only to SBCL. The shared-scanner concurrency test runs on threaded SBCL,
CCL, threaded ECL, and ABCL.

### Refreshing PostgreSQL cases

Each row in [postgres-cases.lisp](postgres-cases.lisp) records the source
SQL line number, pattern, subject, case-folding flag and expected result.
The [importer](tools/import-postgres-tests.py) reads PostgreSQL's checked-in
results, so it needs no running database. To reproduce the table with Python
3.10+ and a PostgreSQL checkout containing the [pinned source files](https://github.com/postgres/postgres/tree/45762084545ec14dbbe66ace1d69d7e89f8978ac/src/test/modules/test_regex),
run

```sh
python3 tools/import-postgres-tests.py ../postgres/src/test/modules/test_regex \
  > postgres-cases.lisp.new && mv postgres-cases.lisp.new postgres-cases.lisp
```

The table covers 618 of 669 calls in `test_regex.sql`. The remaining 51 use
partial-match reporting (28), execution flags unavailable through this API
(12), synthetic collation rules (6), or invalid harness flag combinations (5).

When updating the upstream revision, review changes to both input files,
update `SOURCE_COMMIT` and `SOURCE_HASHES` in the importer, then regenerate
the table and run the suite. Add local regressions to `tests.lisp` so they
survive regeneration.

### Coverage-guided testing

The optional [fuzz runner](tools/fuzz.sh) uses SBCL's `sb-cover` to guide
case generation. It starts with bounded PostgreSQL examples and local
regressions, generates patterns together with candidate subjects, and
mutates cases that reach new code. Run it separately from benchmarks,
since instrumentation changes the cost of matching.

```sh
tools/fuzz.sh --seed 42 --iterations 1000
tools/fuzz.sh --seed 42 --seconds 60 --postgres ../postgres --coverage fuzz-coverage/
tools/fuzz.sh --postgres ../postgres --replay fuzz-findings/
```

The runner checks Boolean matches, capture offsets, captured strings and
diagnostics across the public APIs, including workspace and slice variants.
It tests ASCII subjects as both base and wide strings. Dedicated generators
exercise ambiguous capture splits, delimited fields and matches around
vector and short-string boundaries.

To measure the fast paths separately, give each backend its own report directory.

```sh
for backend in auto swar swar-bmi2; do
  tools/fuzz.sh --backend "$backend" --seed 42 --iterations 1000 \
    --postgres ../postgres --coverage "fuzz-coverage/backends/$backend" || break
done
```

The runner prints the selected backend. The default `auto` uses normal
dispatch. Check for `Backend: avx2` when measuring SIMD. Both SWAR modes
disable AVX2 in the runner's private build. `swar` uses portable field
validation and `swar-bmi2` requires BMI2 support from both SBCL and the CPU.
An unavailable explicit backend exits with status 2. Omit `--postgres
../postgres` to run only the Lisp comparisons.

Every third iteration draws from a fixed set of probe cases until it is
exhausted. These include long misses, false delimiters and matches at
different offsets within a vector. In each `cover-index.html`, compare
expression and branch coverage separately for `simd.lisp` (AVX2),
`simd-swar.lisp` (SWAR) or `field-bits.lisp` (BMI2 field validation).
Coverage feedback can select different mutations across backends even with
the same seed.

Patterns and subjects are limited to 384 characters each. Use a seed and an
iteration limit to repeat a run on the same build. Coverage depends on the
SBCL version and the code being compiled. Each run uses a temporary ASDF
cache and an in-memory corpus.

The runner exits with status 0 on agreement, 1 on a discrepancy or 2 on
setup or usage errors. It stops at the first discrepancy and saves a reduced
case in `fuzz-findings/` (override with `--output DIR`). Replay one `.sexp`
file or a directory with the same reference settings. Once confirmed, add
the reduced example to `tests.lisp`. Use `--coverage-report` to write HTML
to `fuzz-coverage/`, or `--coverage DIR` to choose another location.

For an independent reference, pass `--postgres ../postgres` with a configured
pg-lisp PostgreSQL checkout. The [adapter](tools/fuzz/reference.c) uses
`src/lisp/port/regex-support.c` from that checkout and builds the PostgreSQL
regex engine locally with `CC` (default `cc`). A stock PostgreSQL checkout
lacks that support file. For an out-of-tree build, set `PG_INCLUDE_DIR`
to the build's `src/include` directory containing the generated headers.
No database server is needed.

## Usage

`pg-are` exposes two matching interfaces: a low-level pattern/workspace API for
workspace reuse and backreferences, and a CL-PPCRE-style scanner API
for multi-group extraction.

### Pattern matching (`compile-pattern`, `match-p`, `match-span`)

```lisp
(let* ((pattern (pg-are:compile-pattern "(a+)b"))
       (scratch (pg-are:make-workspace pattern 128)))
  (pg-are:match-p pattern "xaaab" :workspace scratch)    ; => T
  (pg-are:match-span pattern "xaaab" :workspace scratch)) ; => 1, 4
```

- `compile-pattern` accepts `:ignore-case` and `:capture` (pass `:capture nil`
  for Boolean-only compilation).
- `match-p` searches anywhere in the subject. `match-span` returns the
  half-open character offsets of the first capture group—or the whole match if
  the pattern has no captures—and `(values nil nil)` on a miss or unparticipating
  group.
- Both functions accept an optional zero-argument `:poll` callback; a nonlocal
  exit from the callback cancels the match.
- Compiled patterns are immutable and safe to share across threads. A
  `workspace` (sized in characters) is bound to one compiled pattern and one
  active match at a time; supply separate workspaces for concurrent or nested
  matches. On SBCL, warm matches on simple strings with a supplied workspace
  avoid heap allocation, though some backreference patterns may grow repeat
  scratch and non-simple strings may require a copy.

### CL-PPCRE-style scanning (`create-scanner`, `scan`, `scan-into`)

```lisp
(let ((scanner (pg-are:create-scanner "([a-z]+)=([0-9]+)")))
  (pg-are:scan scanner "xx id=42" :start 3))
;; => 3, 8, #(3 6), #(5 8)
```

`create-scanner` compiles a pattern string into a reusable scanner. SBCL,
CCL, threaded ECL, and ABCL synchronize access to shared scanner caches.
On implementations without a lock adapter, including CLISP, scans build
lazy data privately and use the NFA instead of the shared branch DFA.

`scan` returns the whole-match start and end plus vectors of capture starts
and ends (`nil` for unmatched groups). `scan-to-strings` returns the matched
substring and a vector of captured substrings. Both accept `:start` and `:end`
to match within a half-open slice (treated as the full subject for anchors and
assertions, with returned offsets relative to the original string).

To avoid allocating capture vectors on every hit, use `create-scanner-into` and
`scan-into` with distinct preallocated simple vectors:

```lisp
(let ((scanner (pg-are:create-scanner-into "([A-Z]+):([0-9]+)"))
      (starts (make-array 2))
      (ends (make-array 2)))
  (pg-are:scan-into scanner "AB:42" starts ends))
;; => 0, 5, 2; STARTS is #(0 3), ENDS is #(2 5)
```

On a hit, `scan-into` returns the whole-match start, end, and capture count,
writing absolute character offsets into `starts` and `ends` (`nil` for
unmatched groups) while leaving entries beyond the capture count untouched. A
miss returns `nil` without modifying either vector. Supported fixed-field scans
write directly into the supplied buffers with zero allocation on SBCL.
Other patterns fall back to the regular scanner and copy captures.

The scanner interface covers a regular subset of PostgreSQL ARE using
PostgreSQL match selection, and accepts CL-PPCRE mode keywords for case
folding, multiline anchors, dot matching newlines, and expanded patterns.
Perl-only escapes follow PostgreSQL dialect rules. Use `compile-pattern` and
`match-span` for patterns with backreferences.

### Errors

Both error conditions inherit from `regex-error`:

- `invalid-pattern` — signaled on syntax errors; carries a PostgreSQL-compatible
  diagnostic (`invalid-pattern-diagnostic`).
- `unsupported-pattern` — signaled when a valid pattern falls outside `pg-are`'s
  supported subset or execution work limits.

## How it works

`pg-are` implements [PostgreSQL's ARE matching rules](https://www.postgresql.org/docs/18/functions-matching.html#POSIX-MATCHING-RULES):
at the earliest matching position, it chooses the longest or shortest match
according to PostgreSQL's preference rules (for example, `a|ab` on `ab` selects
`ab`).

Rather than routing every pattern through one general matcher, `compile-pattern`
selects a specialized execution plan:

- **Prefiltering and fast paths** — literal and fixed-width matchers, plus
  prefilters that skip directly to required text anywhere in the pattern
  (prefix, interior, or suffix).
- **General matching** — an NFA paired with a stack-local lazy ASCII DFA for
  Boolean searches, lazy bounded-width lookarounds, and stable-run skipping.
  When possible, the engine locates the whole-match span before resolving
  capture groups, and short fixed-field scanners write offsets straight into
  reusable buffers.
- **Hardware backends** — on x86-64 SBCL with `sb-simd` AVX2 support,
  vectorized scans accelerate range checks, literal/class pairs, 2-byte Teddy
  (`VPSHUFB`) alternations, and start-set probes (with scalar BMI2 validation
  for short capture records when available). Other 64-bit little-endian SBCL
  builds use portable SWAR probes; remaining platforms use scalar scans.

### Comparison with other engines

- **[one-more-re-nightmare](https://applied-langua.ge/posts/omrn-compiler.html)**
  compiles a full deterministic state machine to native code via the Lisp
  compiler (with POSIX match selection and AVX2 prefix skipping), trading
  higher up-front compilation cost for fast repeated scans.
- **[Rust `regex`](https://docs.rs/regex-automata/latest/regex_automata/meta/struct.Regex.html#composition)**
  composes literal search, lazy DFAs, and capture-aware NFAs with leftmost-first
  semantics (`a|ab` selects `a`), linear-time [search guarantees](https://docs.rs/regex/latest/regex/#untrusted-input),
  and no lookaround or backreferences.
- **[PCRE2 JIT](https://www.pcre.org/current/doc/html/pcre2jit.html)** compiles
  Perl-style leftmost-first backtracking to native code with required-character
  prefiltering; it supports lookaround and backreferences, though ambiguous
  patterns can still revisit input text.

## Performance

Benchmarks below were measured on one logical CPU of an Intel Core i7-12700K
(x86-64, AVX2). Ratios divide the `pg-are` median by the faster available
competitor (Rust is omitted on lookahead and backreference cases).

### Warm matching vs. Rust `regex` and PCRE2 JIT

Original 45-case baseline (SBCL 2.6.11.47, Rust `regex` 1.13.2, PCRE2 10.47
JIT)—21 shared 10 MiB fixtures, 12 holdouts (short records, captures,
assertions, wide strings, false-candidate scans), 8 real-text row suites
(CPython/Rust source, logs, UnicodeData), and 4 PostgreSQL C-source suites:

| Backend & suite | Cases | Within 1.2× | Within 1.4× | Within 2× | Worst ratio |
|---|---:|---:|---:|---:|---:|
| AVX2, 10 MiB fixtures & holdouts | 33 | 27 | 31 | 33 | 1.51× |
| AVX2, real-text & C-source rows | 12 | 7 | 10 | 12 | 1.42× |
| SWAR, 10 MiB fixtures & holdouts | 33 | 22 | 27 | 33 | 1.86× |
| SWAR, real-text & C-source rows | 12 | 4 | 9 | 12 | 1.54× |

On all 34,924 real 15-capture UnicodeData rows in that baseline, switching
from `scan` to `scan-into` cuts AVX2 median time from 110 ns to **70 ns/row**
(vs. 73 ns for PCRE2 10.47 JIT) and eliminates Lisp heap allocation
(288 B/row → 0 B/row).

A 36-case AVX2 re-run at `53563b8` (SBCL 2.6.11.396, Rust `regex` 1.13.2,
PCRE2 10.42 JIT; measured before the later `v1.1.0` fast paths) covered 21
stock 10 MiB fixtures, 5 holdouts, 4 C-source suites, and 6 row suites (using
`scan-into` on multi-capture rows, with Rust omitted on lookahead,
backreference, and the 5 multi-capture row suites):

| Suite (AVX2) | Cases | Within 1.2× | Within 1.4× | Within 2× | Worst ratio |
|---|---:|---:|---:|---:|---:|
| 10 MiB stock fixtures | 21 | 21 | 21 | 21 | 1.03× |
| Extra holdouts & C-source rows | 9 | 8 | 9 | 9 | 1.35× |
| Row suites (multi-capture: `scan-into`) | 6 | 5 | 6 | 6 | 1.36× |

On 4,096 synthetic UnicodeData-shaped 15-capture rows in that re-run,
`scan-into` cuts AVX2 median time from **61.6 ns** to **48.6 ns/row**
(vs. **54.6 ns** for PCRE2 10.42 JIT), again with 288 B/row → 0 B/row Lisp
heap allocation.

### Large-subject throughput (10 MiB – 10 GiB)

Against `CL-PPCRE`, `one-more-re-nightmare` (+SIMD), Rust `regex`, and
PostgreSQL's native C engine across 21 large-haystack workloads (9 at 10 GiB):

- **Win rate**: fastest median in 15/21 cases at 10 MiB, 14/21 at 100 MiB,
  15/21 at 1 GiB, and 5/9 at 10 GiB; within **1.42×** of the fastest engine in
  every case at every size.
- **Throughput & memory**: **10.1–17.8 GiB/s** at 10 GiB (up to 10.3 GiB peak
  RSS), with **0 bytes** of Lisp heap allocation during measured `pg-are` runs
  at all four sizes.

### Non-SBCL performance (`v1.2.0`)

Without SBCL's AVX2/SWAR backends, `v1.2.0` adds portable ASCII
Boyer-Moore-Horspool literal search and pre-flattened 128-byte 2-/3-byte Teddy
prefilter masks for `simple-base-string` (same warmed best-of-3 microbenchmark,
identical iteration counts; `SBCL` keeps its existing AVX2/SWAR paths):

| Case | SBCL 2.6.11.396 | CCL 1.14 | ECL 21.2.1 | ABCL 1.9.2 | CLISP 2.49.93+ |
|---|---:|---:|---:|---:|---:|
| `lit-miss` (`50× 184 KB`) | 0.12 ms | 37.8 → **3.2 ms** (12×) | 125 → **4.0 ms** (31×) | 362 → **51 ms** (7.1×) | 185 → **47 ms** (3.9×) |
| `lit-ci` (`20× 184 KB`) | 0.05 ms | 35.3 → **2.0 ms** (18×) | 118 → **3.0 ms** (39×) | 308 → **39 ms** (7.9×) | 168 → **47 ms** (3.5×) |
| `word-boundary` (`5× 92 KB`) | 0.30 ms | 38.8 → **3.1 ms** (13×) | 135 → **4.0 ms** (34×) | 1,289 → **23 ms** (56×) | 831 → **35 ms** (24×) |

See [Benchmark methodology](BENCHMARKS.md) for workload selection,
correctness checks, and measurement details.

## License

See [LICENSE](LICENSE) for the PostgreSQL License and [are.lisp](are.lisp)
for the Henry Spencer and Tcl notices that apply to adapted code and tests.
