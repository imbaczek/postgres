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
