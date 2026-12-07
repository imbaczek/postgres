# cl-pg-are

`pg-are` is a fast, standalone SBCL library implementing PostgreSQL Advanced Regular
Expressions (ARE) with C-collation character semantics. It depends only on SBCL
and ASDF.

**AI usage disclosure.** This project was built primarily by GPT 6.2 Sol,
with a substantial contribution from Gemini 4 Neon.

## Loading and testing

Add this directory to ASDF's source registry or run the following from the
repository root.

```lisp
(require :asdf)
(asdf:load-asd (merge-pathnames "pg-are.asd" (uiop:getcwd)))
(asdf:load-system "pg-are")
```

In that REPL, run `(asdf:test-system "pg-are")`. From a shell in the
repository root, run the full suite with:

```sh
sbcl --no-userinit --no-sysinit --non-interactive \
  --eval '(require :asdf)' \
  --eval '(declaim (sb-ext:muffle-conditions sb-ext:compiler-note))' \
  --eval '(asdf:load-asd (merge-pathnames "pg-are.asd" (uiop:getcwd)))' \
  --eval '(asdf:test-system "pg-are")'
```

On a fresh build, SBCL can emit optimization notes such as “Type assertion
too complex to check efficiently.” The `muffle-conditions` line hides those
notes for this invocation while leaving warnings, errors, and test failures
visible. Remove that line to see the optimization diagnostics.

## Usage

`pg-are` exposes two matching interfaces: a low-level pattern/workspace API for
zero-allocation matching and backreferences, and a CL-PPCRE-style scanner API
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
  matches. Warm matches on simple strings with a supplied workspace avoid heap
  allocation, though some backreference patterns may grow repeat scratch and
  non-simple strings may require a copy.

### CL-PPCRE-style scanning (`create-scanner`, `scan`, `scan-into`)

```lisp
(let ((scanner (pg-are:create-scanner "([a-z]+)=([0-9]+)")))
  (pg-are:scan scanner "xx id=42" :start 3))
;; => 3, 8, #(3 6), #(5 8)
```

`create-scanner` compiles a pattern string into a reusable scanner. `scan`
returns the whole-match start and end plus vectors of capture starts and ends
(`nil` for unmatched groups); `scan-to-strings` returns the matched substring
and a vector of captured substrings. Both accept `:start` and `:end` to match
within a half-open slice (treated as the full subject for anchors and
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
write directly into the supplied buffers with zero allocation; other patterns
fall back to the regular scanner and copy captures.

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
(x86-64, AVX2) with SBCL 2.6.11.47, Rust `regex` 1.13.2, and PCRE2 10.47 JIT.

### Warm matching vs. Rust `regex` and PCRE2 JIT

Across 45 warm-match cases—21 shared 10 MiB fixtures, 12 holdouts (short
records, captures, assertions, wide strings, false-candidate scans), 8
real-text row suites (CPython/Rust source, logs, UnicodeData), and 4 PostgreSQL
C-source suites—ratios divide the `pg-are` median by the faster available
competitor (Rust is omitted on lookahead and backreference cases):

| Backend & suite | Cases | Within 1.2× | Within 1.4× | Within 2× | Worst ratio |
|---|---:|---:|---:|---:|---:|
| AVX2, 10 MiB fixtures & holdouts | 33 | 27 | 31 | 33 | 1.51× |
| AVX2, real-text & C-source rows | 12 | 7 | 10 | 12 | 1.42× |
| SWAR, 10 MiB fixtures & holdouts | 33 | 22 | 27 | 33 | 1.86× |
| SWAR, real-text & C-source rows | 12 | 4 | 9 | 12 | 1.54× |

On all 34,924 15-capture UnicodeData rows, switching from `scan` to `scan-into`
cuts AVX2 median time from 110 ns to **70 ns/row** (vs. 73 ns for PCRE2 JIT)
and eliminates Lisp heap allocation (288 B/row → 0 B/row).

### Large-subject throughput (10 MiB – 10 GiB)

Against `CL-PPCRE`, `one-more-re-nightmare` (+SIMD), Rust `regex`, and
PostgreSQL's native C engine across 21 large-haystack workloads (9 at 10 GiB):

- **Win rate**: fastest median in 15/21 cases at 10 MiB, 14/21 at 100 MiB,
  15/21 at 1 GiB, and 5/9 at 10 GiB; within **1.42×** of the fastest engine in
  every case at every size.
- **Throughput & memory**: **10.1–17.8 GiB/s** at 10 GiB (up to 10.3 GiB peak
  RSS), with **0 bytes** of Lisp heap allocation during measured `pg-are` runs
  at all four sizes.

See [Benchmark methodology](BENCHMARKS.md) for workload selection,
correctness checks, and measurement details.

## License

See [LICENSE](LICENSE) for the PostgreSQL License and [are.lisp](are.lisp)
for the Henry Spencer and Tcl notices that apply to adapted code.
