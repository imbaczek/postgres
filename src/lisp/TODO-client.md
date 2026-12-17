[Development TODO](TODO.md) · [Benchmarking](BENCHMARKING.md)

## P13 — Client protocol and tooling compatibility

The local client matrices for `977b2355b3a` passed with the startup
timeout check enabled. Each engine passed 190 scenarios with psql
20devel and 183 with psql 16.16, plus seven matching diagnostics on
16.16. Both runs used psycopg2 2.9.11 and psycopg 3.2.9. The local
reports are `/var/tmp/p13.vvElT5/final20/report.json` and
`/var/tmp/p13.vvElT5/final16/report.json`.

- [x] Capture a versioned client capability matrix for psql, psycopg2 2.9.11
  and a pinned psycopg 3 release. Compare actual SQL and wire traces with C
  PostgreSQL and classify unsupported workflows by protocol, SQL, catalog or codec.
   [Client matrix](t/interop/CLIENT-CAPABILITIES.md) records 100 paired
  scenarios for psql 20devel, psycopg2 2.9.11, and psycopg 3.2.9. The
  fixture captures SQL and libpq traces for diagnosis and repeat verification.
- [x] Preserve analyzed literal coercions and contextual parameter types in
  prepared statements. Verify omitted or zero OIDs, ambiguous types, repeated
  Bind metadata and supported text and binary formats.
  The prepared-call audit found missing native text-side overloads.
  `left(text, integer)` and `right(text, integer)` now use C's catalog
  OIDs and match its character counts for multibyte text, negative
  counts and both int4 boundaries. A named wire statement checks inferred
  OIDs followed by repeated mixed-format Binds, binary results and NULL.
  Strict compilation and the paired projection and inference checks
  passed. Logs are under `/var/tmp/pg-lisp-p13-text-side.jKEBQI/`.
  The updated Parse and Describe audit matched 68 of 70 cases.
  Logs are under `/var/tmp/pg-lisp-p13-bind-inference-final.wTJjPX/`.
  The remaining audit cases now match as well. INTERSECT and EXCEPT
  resolve target parameters pairwise, including their ALL variants and
  combinations with UNION. The executor reuses bounded hash grouping and
  sort spill. Paired checks cover duplicate and NULL counts, zero-column
  inputs, equality-only xid and aclitem keys, inet keys, incompatible
  ordering and hashing requirements, recursive CTE restrictions, and
  repeated mixed-format Binds. The shared grouping hash visits the entire
  typed key so low-memory spills distribute across partitions. Strict
  compilation, seven paired wire suites and all 70 Parse and Describe
  comparisons passed. A final paired rerun also verifies that the public
  schema ACL keeps its text and matches an equivalent aclitem array.
  Logs are under `/var/tmp/pg-lisp-p13-setop-fixed.zf8DIB/` and
  `/var/tmp/pg-lisp-p13-setop-verified.dplEi8/`.
  The full paired binary wire suite passed the same strict build in
  `/var/tmp/pg-lisp-p13-setop-full-wire.0C3twH/`.
  Reusing the binary hash spill codec reduced median CPU by 57–75%
  at 64 KiB across int4, int8 and ASCII varchar(127), each with
  INTERSECT, EXCEPT ALL and a DISTINCT holdout. Allocation fell
  18–71% and peak RSS changed by less than 1%. Results also improved
  at 4 MiB, with 29–73% lower CPU. Across both budgets the final
  comparisons used 6.1–19.9× C CPU and 4.8–6.2× C peak RSS.
  Two fresh paired runs per case and budget used 20,000 rows on the
  larger input. Logs are under
  `/var/tmp/pg-lisp-p13-setop-spill-final.KjMzBB/`.
  Forcing a sorted plan in the REPL helped distinct permuted keys
  at 64 KiB, but used 3.2–3.9× the CPU of hashing when the same input
  had only 100 keys. Both effects held for int4, int8 and ASCII
  varchar(127). Plans keep hashing when both strategies are available.
  An 18-case C comparison scoped SELECT DISTINCT ON. C accepts referents
  by alias and ordinal, hidden keys, a reordered or shorter ORDER BY
  prefix, grouped and windowed inputs, and FETCH WITH TIES. A mismatched
  ORDER BY prefix or an out-of-range ordinal reports 42P10. The Lisp
  parser now retains the clause and its analyzer resolves those references
  and matches the tested diagnostics. Two output slots with equal
  expressions retain separate SQL92 ordinal identities. The planner keeps
  explicit ORDER BY direction and NULL placement and appends any missing
  distinct keys. The spill-capable Sort selects the first item for each
  key before deferred projection. FETCH WITH TIES compares only the
  explicit ordering prefix. Paired tests cover inferred parameter OIDs,
  repeated mixed-format Binds, grouped and windowed inputs, set-returning
  projection timing, cursor resume after a confirmed 64 KiB spill, and
  view recreation. Both
  engines recovered a view created after the last checkpoint. The full
   paired wire and defaults suite passed. The C oracle uses HashAggregate for
   xid and xid[] even with enable_hashagg off. An explicit sortable
   DISTINCT ON prefix adds a Sort above the hash step, and FETCH WITH
   TIES compares only that prefix. An unrelated ORDER BY expression
   after a prefix that omits an equality-only key reports 42P10, while
   explicitly ordering xid reports 42883. The spill oracle used 64 KiB
   work_mem, 4,096 groups and 127-character payloads. Both key types
   spilled and retained each group's first input row. Logs are under
   `/var/tmp/pg-lisp-p13-hash-oracle.37Lqmd/` and
   `/var/tmp/pg-lisp-p13-hash-spill-oracle.WaO32x/`.
   The Lisp planner routes implicit xid and xid[] keys through bounded
   hash batches. The batches detach and charge the representative
   payload. A Rove test reuses the source row and verifies first-row
   retention in memory, after partition spill, and through stable sort
   fallback. The paired wire test verifies spill for both types at
   64 KiB, array lower bounds, NULL groups, ordered ProjectSet, and
   FETCH WITH TIES.
     Hash DISTINCT ON now shares the existing scan demand analysis.
     It keeps hidden grouping keys, skips unused TOAST values, and
     permits terminal text in a forward-only cursor to use UTF-8 bytes.
     Paired binary FETCH checks cover mixed UTF-8 through a 64 KiB
     hash spill, bounded pulls, and exhaustion. Logs are under
     `/var/tmp/pg-lisp-p13-hash-demand.f7n1Et/`.
   The follow-up normalizes repeated ORDER
  BY references to the same target, preserves explicit ordinal identity
  through window analysis, and compares typed constants without erasing
  explicit COLLATE. Folded Boolean keys deparse with their type so they
   can be parsed again. A simple DISTINCT ON view now matches C's pretty
   output byte for byte. A grouped single-table view with direct grouping
   columns and an aggregate sort key now matches C's pretty output and
   recreates with the same results. The view formatter also emits C's
   parenthesized FETCH WITH TIES count. A ten-case paired probe verified
   results after recreating grouped, windowed, hashed, set-returning,
     join and CTE views from ordinary and pretty definitions. Exact
     pretty layout matches the tested single-table inline and named
     windows and set-returning target. Integer, boolean and numeric
     window constants receive the casts C emits in PARTITION BY and
     ORDER BY. Nested window arguments resolve cached input columns
     through the same slots as the explicit deparser. The paired tests
     compare exact definitions and expected rows before and after view
     recreation. The binary-wire suite, 1,649 SQL comparisons and
     paired DISTINCT ON restart check passed. Exact pretty layout now
     covers the tested ON, USING, left, cross and comma joins and named
     CTEs with nesting, column aliases, and materialization options.
     The tests recreate views with qualified catalog attributes, a
     shadowed base table, and a multiline literal. When a USING column
     is renamed and its old name is reused, the general deparser keeps
     the saved attribute binding. The nested deparser now assigns unique
     aliases in FROM order using names from enclosing queries. Paired
     checks cover ASCII conflicts, UTF-8 clipping before a numeric
     suffix, and an output alias shadowing a grouped CTE sort input.
     Deep CTE formatting now follows C's scaled, wrapped indentation.
     A seven-level paired test crosses the 40-column threshold and
     compares the full definition and recreated rows. Pretty UNION
     rendering now covers the tested recursive CTE bodies, nested arms
     that mix UNION with UNION ALL, and set-level ORDER BY and LIMIT.
     Tests compare view column aliases, the inferred integer cast on
     a NULL input, and preservation of an explicitly collated literal.
     A recursive view created after the last checkpoint
     deparses and recreates after an immediate restart on both engines.
     The C formatting probe is under
     `/var/tmp/pg-lisp-p13-view-pretty-oracle.AuTjCd/`. Qualification
     logs are under `/var/tmp/pg-lisp-p13-view-pretty-bindings-final.oe7lls/`
     and `/var/tmp/pg-lisp-p13-nested-view-aliases-final.ksIBST/`.
     Deep CTE qualification is under
     `/var/tmp/pg-lisp-p13-deep-cte-indentation.i2JajE/`.
     UNION and recursive CTE qualification is under
     `/var/tmp/pg-lisp-p13-recursive-view-collation.Pz71R1/`.
     Unnamed UNION projections retain the default alias on the leftmost
     arm and match C's omitted alias throughout right subtrees. The
     paired wire fixture compares the definition and recreates both
     simple and nested UNION views from it. The extended-wire suite and
     1,649 paired SQL comparisons passed on the saved image, with logs
     under `/var/tmp/pg-lisp-p13-union-arm-labels.guCRlU/`.
   EXPLAIN shows Unique above Sort and counts candidate rows at Sort and accepted
   rows at Unique, including during external merge. Both EXPLAIN formats
   place a deferred ProjectSet above Unique, where it expands the
    winning rows. Ordinary ordered queries also show ProjectSet above
    Sort when expansion is deferred. LIMIT is applied after expansion,
    and the paired EXPLAIN test counts one row at Sort and two rows at
    ProjectSet for LIMIT 2. Early close releases the instrumented
    reader wrappers and spill files. Paired logs are under
   `/var/tmp/pg-lisp-p13-distinct-on.sg8q9q/` and
   `/var/tmp/pg-lisp-p13-unique.SuBquU/`,
    with ProjectSet coverage under `/var/tmp/pg-lisp-p13-project-set.lsyrKH/`
    and `/var/tmp/pg-lisp-p13-plain-project-set.L1zfkV/`.
  Extended EXPLAIN over SELECT now shares the existing planner and
  infers parameter types from the contained query. The paired fixture
  verifies Describe, text and binary Bind, both result formats, bounded
  TEXT and JSON output, and preservation of suspended or failed portal
  state across rollback to a savepoint.
  An explicit UNKNOWNOID (705) now enters the same inference path as
  an omitted or zero OID. Paired Parse/Describe and Bind cover text
  projections, aggregate ambiguity, integer arrays, and unused or
  underconstrained parameters that must report SQLSTATE 42P18.
  The paired wire regression also checks SQLSTATE 42P08 across scalar
  subquery boundaries and through COALESCE. When the first occurrence
  fixes the type, Describe reports int4 and repeated text, binary and
  NULL Binds return the expected binary rows with omitted, zero and
  explicit UNKNOWNOID metadata. The complete binary suite passed in
  the CI launcher's C-first order after the RANGE spill assertion was
  directed to the Lisp peer. A differential probe still found an
  unsupported aggregate FILTER clause, which requires parser and
  aggregate execution support before its parameter ordering can match C.
  The C oracle distinguishes argument analysis from function resolution.
  `sum($1) FILTER (WHERE $1::integer > 1)` raises 42725 because the
  argument was already analyzed as unknown. `count($1::integer) FILTER
  (WHERE $1 > 1)` describes int4, and `count(*) FILTER (WHERE $1)`
  describes bool. C reports 42809 on a scalar function with FILTER and
  42803 on an aggregate at the same query level inside the predicate.
  At execution, false or NULL skips the transition and all argument and
  sort-key evaluation, while leaving its group and window-frame positions
  intact. C returns zero for an excluded COUNT and omits excluded inputs
  from ordered ARRAY_AGG, including a rejected row whose argument would
  divide by zero. The Lisp aggregate descriptor must carry the analyzed
  predicate through ownership, expression rewrites, semantic identity and
  deparsing. Grouped spill must retain the distinction between an excluded
  transition and a SQL NULL argument. The moving window path must apply
  the same eligibility to forward and inverse transitions while retaining
  the original frame boundaries.
  The grouped executor now accepts an analyzed predicate in its transition
  descriptor. A rejected row keeps its group key and skips argument and
  sort-key evaluation. The Rove regression verifies the input marker after
  a spill-codec round trip and distinguishes it from an eligible NULL in
  ARRAY_AGG. Grouped SQL now parses and analyzes FILTER, tracks predicate
  references in ownership and prepared-query rewrites, and preserves the
  predicate in view definitions. The paired binary suite covers COUNT,
  ordered ARRAY_AGG, rejected division by zero, ambiguous SUM, BOOL
  parameter inference, and scalar and nested-aggregate errors. Wire
  checks verify that invalid arguments are reported before FILTER,
  and that an invalid FILTER is reported before scalar lookup or ranking
  arity and decoration errors.
  A paired test also reparses the stored view definition and confirms the
  same result. Window FILTER now works for the admitted frame shapes,
  including full partitions, current-row ROWS and moving RANGE. Paired
  wire checks verify repeated BOOL binds and 150 moving frames over wide
  rows at 64 KiB `work_mem`; Lisp EXPLAIN confirms partition spill.
  Moving RANGE now uses integer inverse transitions for COUNT and SUM
  when the predicate can be evaluated from the stored row values alone.
  The frame-cardinality shortcut still requires unfiltered COUNT.
  Predicates requiring general replay and ROWS offsets remain outside
  the inverse path. In five alternating samples per case at 2,500 rows
  and `RANGE 500 PRECEDING`, filtered COUNT, int4 SUM and int8 SUM fell
  from 342–356 ms of CPU to 4.9–5.0 ms and from about 156 MiB of
  allocation to 2.9 MiB. All per-row results matched C PostgreSQL.
  C used 1.22–1.39 ms of CPU, leaving Lisp at 3.5–4.1× on these cases.
  The same-process peak RSS was 120–123 MiB compared with C's 15–16 MiB
  backend peaks. An unfiltered SUM control stayed on the inverse path
  under both settings and allocated 2.92 MiB in each.
  A short SBCL CPU profile of filtered int4 SUM found samples in replay
  row sizing and copying as well as filter evaluation. The inverse path
  now reuses its result vector across frame pulls. Each caller copies the
  aggregate values into the output row before advancing either reader.
  In 60 same-image alternating pairs at 2,500 rows, reuse saved 96 KiB
  per query in the paired allocation median for filtered COUNT, int4 SUM,
  int8 SUM and the unfiltered SUM holdout. Median CPU changed by −0.6%,
  +0.7%, −1.8% and +3.4%, respectively. The cumulative process high-water
  mark was unchanged across modes. Both modes matched all C rows for
  every case. The reuse change reduces allocation across the holdouts;
  these samples do not establish an end-to-end CPU or peak RSS gain.
  Parse now allocates inferred slots for OIDs omitted from the wire frame,
  including a partially specified OID list. The binary-values wire fixture
  compares omitted, partial and zero OIDs in cast contexts and untyped
  parameters in an IS NULL test. Bare parameters in DML assignments infer
  their type from the target column and preserve explicit parameter OIDs.
  Wire coverage checks INSERT VALUES, UPDATE SET, and ON CONFLICT DO UPDATE.
  UPDATE and ON CONFLICT DO UPDATE also accept multi-column SET
  with explicit row fields and qualified stars. The parser lowers them to the same
  simultaneous assignments as scalar SET, including DEFAULT and
  subscript targets. Paired checks cover inferred integer and varchar
  OIDs, repeated mixed-format Binds, old-row swaps, and the excluded
  row. Star expansion is checked before target coercion and supports
  repeated source column names. A stored SQL routine retains its expanded
  fields after the source gains a column and an expanded column is renamed.
  The paired test recreates the routine from pg_get_functiondef and
  checks the updated values. The client pipeline migration updates two columns through
  this path and verifies both after Sync and error recovery.
  The psql 16.15 and 20devel client matrices each passed 163
  scenarios per engine.
  A 276-case scalar and subscript Parse probe matched the C
  parameter metadata and primary errors. UPDATE and ON CONFLICT SET
  have a shared result for multi-output subqueries. The owned-server
  client matrix verifies one evaluation per target row for correlated sources,
  statement-level reuse for uncorrelated sources, NULL fields for zero
  rows, and rollback on 21000 for more than one result row. The paired
  extended-protocol test covers int4 inference within the subquery, a
  bare output parameter resolved to text, mixed binary and text Bind,
  width errors, and assignment rejection when a bare text output would
  feed an int4 destination. A cast in an earlier SET expression can
  resolve a parameter before the grouped subquery uses it. Correlated
  producers run before scalar SET expressions, as verified with a
  sequence advanced by both expressions.
  pg_get_functiondef reconstructs the grouped
  subquery assignment. The paired test recreates a stored SQL routine and
  verifies that output positions still map to the specified target order.
  An ON CONFLICT routine also round-trips a correlated whole-row
  excluded reference and a scalar excluded column in the same subquery.
  SET source positions also preserve the order of writes to an array
  subscript shared by two groups. The recreation test verifies the last
  write still wins on both engines.
  Statement statistics distinguish subquery producers and output indexes
  while continuing to group assignments that differ only by literals.
  Subscripts validate an untyped container before inferring index types.
  Catalog-vector slices retain zero-based input bounds, return ordinary
  arrays, and infer integer bounds. JSONB read subscripts infer text
  keys from unknown inputs, accept integer indices, and share JSONB path
  extraction with `#>`. Paired wire tests cover repeated mixed-format
  Binds, JSONB binary results, missing paths, and invalid index types.
  UPDATE and ON CONFLICT DO UPDATE infer JSONB replacement values and
  retain integer indices for array creation on SQL NULL input. They
  create missing paths, pad arrays with JSON null, and reject NULL
  indices and attempts to traverse scalars. Paired tests cover repeated
  text and binary Binds, error recovery, and unchanged rows after errors.
  When another expression fixes a replacement parameter to an incompatible
  type, Parse reports the required subscript assignment type and cast hint.
  SET and concatenation share a depth check that allocates no traversal
  worklist. In an isolated SBCL probe, 16 checks of a 65,536-element
  null array went from 32 MiB to zero bytes consed, and 16 checks of a
  4,096-element array of nested objects went from 6 MiB to zero.
  INSERT target-column lists support array and JSONB subscripts.
  Assignment to fields of stored composite columns remains open.
  UPDATE and ON CONFLICT SET resolve a dotted destination's base
  column before diagnosing the field. Paired checks cover a missing
  base column, relation and alias qualifiers, multi-column SET syntax,
  a non-composite base type, and field assignment from DEFAULT.
  A 15-case paired probe on the rebased image isolated that gap. C
  initializes partial array and JSONB assignments from typed NULL, even
  when the column has a default. It combines repeated partial targets
  left to right, allows the last assignment to the same element to win,
  and rejects a whole-column target mixed with a partial target for that
  column (`42701`). The probe also covers negative slice bounds,
  multidimensional element construction, multirow VALUES, INSERT SELECT,
  prepared parameter inference, and nested JSONB creation. C rejects an
  explicit element DEFAULT with `0A000` and a field or subscript on an
  integer with `42804`. The pre-change pg-lisp image reported `42601`
  at the target list in all 15 cases. C builds a typed NULL base in
  `transformAssignedExpr`. The existing pg-lisp UPDATE assignment
  evaluator can supply the nested array and JSONB writes, while INSERT
  needs its own typed base and source-column coercion.
  The shared subscript analyzer now takes the base expression and input
  coercion separately. UPDATE and ON CONFLICT keep reading the old
  row. A focused Rove case builds nested JSONB from typed NULL and
  verifies left-to-right overwrite and merge semantics. The array
  element and slice tests and the paired binary JSONB UPDATE and ON
  CONFLICT fixture passed.
  INSERT now uses the shared analyzer for VALUES and SELECT. The values
  path materializes multirow inputs in source order before applying
  subscript bounds and keeps explicit defaults on that input path.
  All 18 paired probes matched values or SQLSTATE and primary message,
  including sequence calls that distinguish single-row and multirow
  ordering. The binary wire regression also checks parameter inference,
  bound int4 inputs, explicit defaults, and recovery after Parse errors.
  The psql 20devel client matrix passed all 161 scenarios per engine
  on the same saved image as the binary wire regression.
  Follow-up review found that indirect multirow VALUES must evaluate
  subscript bounds and omitted defaults together in physical column
  order after materializing the inputs. A paired `nextval()` regression
  now covers that ordering with the targets reversed. Field diagnostics
  follow duplicate-target checking and distinguish a subfield DEFAULT.
  All 19 paired INSERT probes and the binary regression passed on the
  updated image. UPDATE and ON CONFLICT use the same subscript parser,
  and plain INSERT columns retain their existing name-list representation.
  The psql 16.15 client matrix passed all 161 scenarios per engine.
  The repeat on the native pg-are image passed 163 scenarios per engine
  with psql 16.15, including 95 psql, 63 psycopg 3, and five psycopg 2
  scenarios. The C regex adapter was unset for the Lisp server.
  SELECT FETCH FIRST or NEXT ROWS ONLY shares LIMIT count analysis and
  execution for numeric literals, parameters, and primary expressions.
  The prepared-query walker registers scalar subqueries in row counts,
  including counts on VALUES and UNION results. Paired checks cover
  omitted Parse OIDs, inferred bigint, text and binary Binds, NULL and
  negative counts, omitted count, duplicate LIMIT, and parameterized
  OFFSET before FETCH, parenthesized arithmetic and casts, untyped
  string and NULL counts, and scalar pg_class reads in ordinary SELECT,
  VALUES and a prepared UNION with a binary Bind. Multirow counts
  report SQLSTATE 21000. LIMIT ALL accepts a parameterized OFFSET and
  still counts as a LIMIT clause for duplicate-clause diagnostics.
  LIMIT and OFFSET also accept parenthesized counts, untyped string
  counts, and NULL. The paired fixture combines a string LIMIT with a
  scalar subquery OFFSET that reads pg_class.
  Row counts use the same assignment-cast predicate as DML. Paired
  prepared FETCH checks preserve explicit numeric, real, double
  precision, and OID parameter OIDs and match C rounding at execution.
  LIMIT and OFFSET use the regular expression grammar. Literal counts
  still reach planning as integers so scans and sorts can use the bound.
  The paired wire fixture verifies arithmetic in both clauses, integer
  inference inside a bound count expression, and a signed decimal FETCH.
  OFFSET with a ROW or ROWS suffix uses the same restricted expression
  syntax as FETCH. Paired checks reject unparenthesized arithmetic and
  postfix casts and accept parenthesized arithmetic and signed literals.
  Ordinary SELECT checks LIMIT and OFFSET references against the current
  query level, including references inside scalar count subqueries. The
  paired fixture verifies SQLSTATE 42P10 for local integer references,
  42804 for an incompatible count type, and per-row evaluation of a
  correlated outer count.
  Row counts use a dedicated analysis context. Paired checks reject
  aggregate, window, and set-returning calls at the count's own query
  level and permit aggregate and window calls inside scalar subqueries.
  VALUES and UNION count expressions also see the outer scope. Their
  row counts participate in correlation and grouped-column rewrites,
  so a cached scalar result cannot be reused for a different outer row.
  FETCH WITH TIES reads evaluated keys from the final sort and keeps
  the boundary across pulls. Rove covers hidden keys, boundary ownership,
  NULL peers, and a zero count that leaves the input unopened. Paired
  wire checks cover SELECT, VALUES, UNION, OFFSET, bound counts, NULL
  ordering, ProjectSet, and a stored view. The planner uses a full sort
  for ties. A sequence-backed hidden ORDER BY expression ran once per
  source row and a zero count left the sequence unchanged. At 64 KiB
  work_mem, both engines exceeded a zero temp-file quota, then returned
  all 1,024 peers through a portal suspended before, at, and after the
  cutoff. The following Execute returned no rows and completed.
  The paired wire fixture also reparses stored view output and verifies
  ties inside a rebased UNION arm. Hidden ProjectSet sort slots keep
  their source typmod and collation, including explicit C collation.
  Stored SELECT and UNION views with scalar count subqueries now
  deparse with the row-count query scope. Paired checks re-execute
  pretty view definitions, including a correlated UNION count.
  FETCH distinguishes an omitted count from a column named ROWS.
  Bare NULL WITH TIES is checked during analysis, after target
  resolution. Grouping and FETCH use the same NULL-safe key equality.
  An OFFSET attached outside a parenthesized FETCH replaces its
  inherited tie mode. OFFSET in the same tail retains that mode.
  The paired fixture also orders by a set-returning function's output.
  LIMIT and WITH TIES share offset skipping, including early input
  exhaustion.
  The catalogued `strpos(text,text)` signature resolves both untyped
  arguments to text and shares the SQL POSITION evaluator. Paired checks
  cover omitted, partial, zero and explicit OIDs, binary Bind and DataRow,
  character offsets for multibyte text, and the bootstrap routine OID.
  Both text search spellings report 42P22 at execution when their inputs
  have conflicting implicit collations. An explicit COLLATE resolves the
  conflict in both spellings.
  Both `regexp_like` overloads infer text for omitted parameter OIDs
  and return binary Boolean results via the native ARE matcher.
  The flag parser preserves PostgreSQL's external option ordering and
  pattern directive precedence, including the pinned C build's basic
  interpretation of external `e` and extended interpretation of
  embedded `(?e)`. The paired check covers strict NULLs, repeated
  Bind, global and invalid options, malformed patterns, and the two
  bootstrap procedure identities and descriptions. A separate
  comparison matched results and diagnostics across 1,050 cases.
  The prepared fixture checks conflicts across all three text inputs,
  flag errors before collation errors, and explicit COLLATE recovery.
  FILTER and OVER still reject the scalar signature before reporting
  any conflicting explicit collations.
  Prior to that final collation change, both full 173-scenario matrices
  passed and both psql versions rendered `\df+ pg_catalog.regexp_like`
  byte for byte against C. The final strict build, prepared fixture,
  and 1,050-case comparison passed again. The final window suite passed
  172 C differential cases, resume, forced spill, and cancellation.
  Window calls now resolve the routine, arguments, and FILTER before
  looking up a named window. Nine prepared probes matched C's
  SQLSTATE and primary diagnostic, including qualified scalar calls,
  unresolved routines, invalid arguments and filters, and a valid
  COUNT with a missing window. The expanded window suite passed 181
  C differential cases. The stored-overload fixture verifies that a
  scalar `sum(text)` still raises 42809 with a missing window name.
  The analyzer checks bare `OVER w` names when it resolves the call.
  It resolves inline inheritance and validates `WINDOW` declarations
  after ordinary SELECT clauses. Inline specifications reuse the first
  declaration with matching syntax for SELECT DISTINCT checks. The
  190-case differential suite covers that matching, competing SELECT
  target errors, and duplicate declarations.
  Child key resolution now precedes inheritance conflicts. Sort-key
  collation checks and constant evaluation follow those conflicts.
  Override and frame-copy errors include the referenced name, and a
  bare `OVER (w)` suggests omitting the parentheses when the named
  window has a frame. The 199-case differential suite passed, and
  ten prepared inheritance and key-error cases matched C SQLSTATEs,
  primary messages, and hints. Implicit collation errors still omit
  the two collation names. Explicit collation mismatches that arise
  while resolving the key expression can precede inheritance errors.
  Grouping validation now checks unused named window keys without
  scheduling their evaluation. All 208 window differential cases
  passed, including correlated keys and queries with an active window
  alongside an unused declaration. SQLSTATE matches for ungrouped keys.
  Diagnostic wording for correlated keys and recognition of primary-key
  functional dependencies still differ from C's grouped-column checks.
  Grouped subplans also check retained window keys in child queries,
  including references two levels out and children with active windows.
   The distribution windows `percent_rank` and `cume_dist`
   check arguments and FILTER before resolving a named window. Five
   added paired cases matched C for unresolved columns, WITHIN GROUP,
   FILTER and missing windows. All 213 window differential cases passed.
   The same diagnostic path now resolves the integer bucket argument
   for `ntile` before checking the referenced window. The 217-case
   differential suite checks bad numeric types, bad integer literals,
   implicit smallint coercion, and FILTER. Extended Parse checks cover
   omitted, zero, and explicit integer parameter OIDs.
   The shared signature check also covers the polymorphic input to
   `first_value`, `last_value`, and `nth_value`, together with the integer
   offset to `nth_value`. All 225 differential window cases passed,
   along with the additional extended Parse checks for the offset.
   The `lead` and `lag` check covers one- and two-argument anyelement
   signatures and the three-argument common-type signature. The paired
   cases exercise unknown defaults, incompatible value/default types,
   integer offset coercion, and omitted, zero, and explicit Parse OIDs.
   The full differential window suite passed 234 cases.
   Offset RANGE execution now uses a shared, spillable partition reader
   that transfers a sealed store and closes an incomplete store on error.
   The paired suite passed 236 cases, including moving integer SUM and
   MAX frames through the partition replay path.
   `percent_rank` and `cume_dist` now use that reader to obtain the
   partition size and compute peer positions. The 243-case differential
   suite passed, along with a binary portal test that forces partition
   spill at 64 KiB, resumes twice, and checks cleanup after commit.
   `ntile` now reuses the bounded partition reader. It retries the bucket
   argument after leading NULLs and uses the first non-NULL count for the
   rest of that partition. Paired coverage includes invalid counts,
   omitted `OVER`, multiple bucket expressions, and an inferred integer
   bind carried across binary portal fetches and partition spill. The
   strict build and all 255 differential cases passed.
   Distribution functions and aggregates that share keys and frame now
   share one spillable partition and evaluate ordinary window functions
   before each output row's aggregate frame. Paired sequence cases cover
   whole partitions, ROWS prefixes, RANGE peers, and offset RANGE. The
   six-row `sum(nextval(...))` and `ntile(nextval(...)::int4)` regression
   now returns sum 27 and bucket 1 on every row on both servers.
   All 264 differential cases passed. A binary portal forced a spill,
   resumed twice through a moving peer frame, and cleaned up after commit.
   Frame-independent functions now normalize to a ROWS prefix in the
   planner and can join an existing prefix stage. Explicit BETWEEN
   clauses and retained offset expressions distinguish otherwise identical
   frames, matching the C WindowAgg counts. The volatile normalized-frame
   case passed, bringing the paired suite to 266 cases. View deparsing
   retains implicit, shorthand and BETWEEN frame syntax so reloading a
   view preserves its window stage identity. Selected Rove tests covered
   frame syntax, stage identity, streaming and stored routine bindings.
   Bare named window references now retain their separate declaration
   identities until normalization. The paired view round trip preserves
   the order of volatile work across those clauses. Planning folds
   immutable numeric RANGE offset expressions before comparing them,
   while view deparsing retains the original expressions. Inline windows
   inherited from distinct named clauses now also retain their parent
    identity through planning and view deparsing. Unused named clauses
    with constant offsets receive planning-time checks in standalone
    queries whether or not a window function is present.
    View deparsing now emits the typed declarations in their original
    order, including unused declarations and the local clauses of
    inherited windows. Paired coverage checks volatile inherited keys,
    a grouped CTE with a quoted window name, and a column dependency used
    only in an unused window. Both forms of pg_get_viewdef preserve the
    unused declaration's planning-time offset error when replayed as SQL.
    The strict build, three selected Rove tests, and all 325 differential
    window cases passed.
   All 272 differential cases passed. The wire check confirmed a bad
   constant offset succeeds at Parse and fails at Bind, and the paired
   SQL case confirmed error precedence for a bad start and end bound.
   Compact replay can now opt into a quota-accounted byte-offset index
   for spilled rows. Ordinal bookmarks remain valid through the switch
   from memory to disk. A forward seek pulls only through the requested
   row, and backward seeks use the cached records. The index is created
   only when an indexed spool spills.
   `lead` and `lag` now use indexed replay. The offset and default are
   evaluated on the current row, and the value on the target row. Paired
   coverage includes NULL and negative offsets, common-type coercion,
   grouped arguments, bounded no-sort LIMIT pulls, and a binary portal
   that resumes across partition spill and cleans up after commit.
   All 290 differential cases passed. Indexed replay currently retains
   the full consumed prefix even for a fixed small lookback.
   `first_value`, `last_value`, and `nth_value` now use the same ordinal
   replay. FIRST and NTH fetch their candidate from the frame head before
   testing membership, while LAST locates the tail first. Paired coverage
   includes moving, empty and peer frames, grouping, volatile-source
   lookahead, and binary portal resume across partition spill. All 306
   differential cases and four focused Rove tests passed.
   LEAD, LAG and frame-value functions now accept explicit RESPECT and
   IGNORE NULLS. IGNORE counts non-NULL rows and uses a quota-accounted
   cache for stable value expressions, reevaluating volatile expressions
   and subplans as C does. Paired coverage checks zero offsets, error
   precedence, binary resume, and a NULL nth argument on the first row
   of a RANGE CURRENT ROW peer group. A focused Rove case forces the
   nullness cache to spill and verifies cached skips and file cleanup.
   All 325 differential cases passed.
  The native `starts_with(text,text)` signature resolves unknowns to
  text when a stored integer overload is also visible. The paired wire
  fixture verifies the native and stored winners, binary binds, strict
  NULL handling, input collation conflicts, and pg_proc OIDs for the
  function and its planner support reference. The `^@` operator shares
  the prefix evaluator and the comparison path for parameters, quantified
  operands, and collation checks. The paired fixture also checks qualified
  syntax, invalid operand types, and the pg_operator identity and linked
  selectivity routine OIDs. The client matrix compares the verbose
  `\\do+ ^@ text text` listing against C. The focused run matched byte
  for byte with psql 16.15 and 20devel.
  The paired publication-helper fixture checks inferred text and text[]
  parameter OIDs for ordinary and explicit VARIADIC calls. It binds real
  publication names and verifies the returned table.
  Prepared statements retain resolved string literal inputs across Bind and
  Describe. Shared wire tests change DateStyle between Parse and Bind and
  verify explicit casts, implicit comparisons, and INSERT assignments.
  The paired client fixture covers delayed invalidation after peer DDL
  inside an open transaction. A successful no-lock name lookup and a
  cached miss persist until relation access, while an uncached name
  sees the new catalog immediately. Prepared literals track the selected
  catalog across BEGIN. A paired case prepares in autocommit, verifies
  that peer DDL after BEGIN waits for relation access, and verifies that
  peer DDL before BEGIN is already visible on the first reuse.
  The paired fixture also warms two missing names in autocommit and
  checks the same boundaries for a table created before BEGIN and a
  table created after it.
  Prepared literals also track the selected
  OID and its definition, including same-OID ALTER, and live relation
  access refreshes cached answers independently of the data snapshot.
  At transaction entry a changed catalog generation revalidates the cached
  observations individually. Unrelated DDL leaves previously observed names
  warm. The cache keeps observations past the old 256-key cutoff:
  the paired fixture warms more than 256 misses, then verifies that a
  peer CREATE stays hidden until the reader opens another relation.
  A disposable 50,000-miss probe retained 6.90 MiB of additional Lisp
  heap after a full collection. Resident memory grew 6.59 MiB for the
  Lisp server and 24.13 MiB for the C reader backend. Both preserved
  a warmed prepared miss until relation access. That accepting query
  took 7.93 ms on Lisp and 0.51 ms on C in this single run. Long-lived
  sessions can retain observations, and accepting a new catalog
  generation currently rechecks every cached key.
  Reconciliation now resolves the database once and skips private
  catalog checks when the backend has no staged names or replacement
  storage. The full paired invalidation fixture passed. Three fresh
  50,000-miss runs took 3.10–3.50 ms to accept the peer change on Lisp
  and 0.41–0.53 ms on C. The earlier 7.93 ms Lisp baseline was one run.
  A cached string miss with no private changes now checks membership
  in the committed table, index and sequence maps without resolving
  a definition. All three 50,000-miss probes accepted the peer change
  in 2.43–2.55 ms on Lisp and 0.49–0.61 ms on C. The paired fixture
  verifies that all three kinds of name stay cached until acceptance.
  Prepared casts retain either their name key or their numeric OID
  key. A cast can reuse a name first observed by to_regclass and still
  reparse when the defining relation changes, even when a separate numeric
  cast has observed the dropped OID. Relation access reconciles the cache
  by key, and private index changes and heap replacements bypass committed
  observations for the affected relation. Published physical-replay catalog terminals
  advance the same generation. The physical-readers fixture verifies that
  an idle standby connection refreshes both a cached relation and a cached
  miss after replayed DDL. Reusing an already-held prepared SELECT read lock
  preserves cached observations. The paired fixture confirms that opening
  a different relation in the same transaction accepts the pending changes.
  Target-only prepared UPDATE also preserves cached catalog observations
  while it reuses its target's write mode. Paired checks cover both orders of
  acquiring read and write modes on the same relation. A repeated
  prepared statement retains a cached observation, and the first
  acquisition of the other mode accepts the peer change. A fresh UPDATE
  Parse accepts the change even with the target write lock already held.
  Prepared UPDATE with a separate source relation now checks both
  the target write lock and saved source read locks before validating
  cached literals. Paired checks cover repeating UPDATE FROM and
  opening a new source while the target lock is held. A paired
  RETURNING probe confirms regclass and DateStyle coercions are
  retained during reuse and refreshed after acceptance.
  Self-joined UPDATE now records both lock modes for its target.
  Paired checks cover reuse of both modes and a first self-join
  after a target-only UPDATE. Prepared SELECT and DML track virtual
  catalog source reads by OID for the transaction. A paired pg_namespace
  probe verifies that reusing the source retains saved regclass and
  date coercions and that a first open accepts pending changes.
  The paired savepoint fixture opens pg_namespace either before
  the savepoint or inside it, with peer DDL before or after rollback.
  In all four cases, the saved no-lock lookup retains its earlier
  OID until the prepared catalog query runs again.
  Stored view expansion records the view and its virtual catalog
  sources at the same open boundary as named sources. Paired checks
  verify first opens and repeated prepared UPDATE FROM through a
  pg_namespace view, including saved regclass and date coercions.
  The paired fixture warms a miss, opens a relation to accept unrelated
  DDL, then verifies that a later peer CREATE stays hidden until the
  reader opens a different relation. The transactional catalog fixture
  passed with selective acceptance. Review confirmed that relation
  registration releases its mutex before acquiring the catalog write
  lock for reconciliation.
  Staged ALTER TABLE reloptions changes advance a relation revision in
  the catalog image, including a same-value RESET. Paired checks cover
  rolled-back changes, separate SET and RESET commits that restore the
  original definition, and a RESET of an absent option. The prepared
  date literal reparses only after relation access accepts a committed
  change. The physical-readers fixture also keeps an idle prepared
  standby connection across both commits and verifies that replay
  refreshes the date while preserving the original OID. Sequence definition
  revisions also persist in the existing catalog image. The standby fixture
  checks a same-value RESTART and verifies that changing DateStyle alone
  preserves the prepared result on the standby. The codec test verifies that sequence
  value changes do not affect the definition token. Staged table alters
  and committed stored-expression changes now advance the table
  definition revision. The catalog codec retains its previous serialized
  key. Paired checks cover a column rename and a default change that
  each commit and then restore the original definition. Rolled-back DDL
  leaves the prepared date literal intact in both cases.
  The fixture also verifies reanalysis when both operations commit in
  the same transaction and publish the original visible definition.
  The physical-readers fixture verifies both reversible changes on an
  idle prepared standby connection. After replay, the relation keeps
  its OID and the prepared date is reanalyzed using the new DateStyle.
  Separately committed CHECK addition and removal also invalidate the
  prepared value. A redundant DROP DEFAULT preserves it on both
  engines for standalone execution and explicit transactions.
  The paired fixture confirms that unrelated staged DDL preserves cached
  answers to peer lookups while local CREATE and DROP are visible immediately.
  The paired sequence check verifies that nextval preserves prepared
  coercions and accepting ALTER SEQUENCE RESTART refreshes them.
  Table reloption changes and ANALYZE with changed pg_class estimates
  also refresh the binding. A second ANALYZE with identical pg_class
  estimates preserves the prepared coercion on both engines.
  DML target analysis accepts catalog changes before analyzing assignments
  and RETURNING expressions. Paired checks cover INSERT, UPDATE, and DELETE
  through both named and unnamed extended-protocol statements.
  A local TRUNCATE refreshes prepared named and numeric table dependencies
  when it first replaces storage and again at publication. Repeated
  truncation in the same transaction preserves the existing coercion
  on both engines.
  Staged CREATE INDEX and DROP INDEX refresh prepared table dependencies
  using visible index membership before the table catalog is published.
  SQL regclass output keeps a cached relation name through peer replacement
  until the reader accepts invalidation, then renders the old OID numerically.
  Text output uses PostgreSQL's minimal identifier quoting.
  Sequence value access and relation size measurement also accept pending
  catalog changes. Paired checks cover nextval and pg_table_size without
  a FROM clause in the opening statement.
  Bind of a prepared SELECT with a saved relation dependency refreshes
  catalog observations before rechecking literals. A paired test warms a
  no-FROM lookup, replaces the relation from a peer, then verifies that
  the first SELECT relation open in the transaction reparses the literal.
  A paired named-statement test checks byte-exact ParameterDescription and
  RowDescription across text and binary Binds, including a NULL input.
  A prepared current_setting call also checks that a partial zero-OID
  list resolves to text and boolean. Repeated Binds use both input formats
  and verify binary output, a missing setting and a NULL parameter.
  Malformed Boolean text raises 22P02 at Parse for a literal and at
  Bind for a parameter. A successful binary Bind reuses the statement
  after the Bind error.
  Ordinary SELECT projections resolve a bare unknown parameter to text
  after analyzing sibling targets. Paired tests verify its text metadata,
  a parameter typed by an earlier target, and a conflicting later cast.
  Standalone VALUES infers bare parameters from the common type across
  each column. Paired tests cover all-unknown columns, typed rows on either
  side of the parameter, and conflicting use of one parameter across columns.
  UNION and UNION ALL resolve bare arm output parameters at the common-type
  boundary, including nested UNION. Paired tests cover typed and all-unknown
  arms and cross-column conflicts. Recursive UNION keeps the seed's
  worktable type and resolves a bare recursive-arm parameter against it.
  Paired tests cover integer and text cases and rejection of a conflicting
  recursive result type. Bare SELECT output parameters are finalized
  after HAVING, ORDER BY and window analysis. Paired tests check conflicting
  HAVING and ORDER BY casts and ordering by the output alias or the same
  bare parameter. Bare LIMIT
  parameters infer bigint and use the bound value at execution. Paired
  tests cover sorting, UNION, VALUES, NULL, zero and invalid limits.
  Bare OFFSET parameters also infer bigint. Paired tests cover OFFSET-only
  queries, NULL and negative offsets, and LIMIT/OFFSET in either order.
  ORDER BY resolves a selected unknown parameter to text when it needs
  a comparison type, including inside a deferred UNION arm. Paired
  tests cover sorting by parameter, alias or ordinal and the resulting
  conflict with an integer peer arm. A paired Parse and Describe probe
  identified a GROUP BY gap that the grouping inference below closes.
  C infers text for a grouping parameter,
  including references by output alias and ordinal. Pg-lisp now resolves
  aliases and ordinals to supported column keys. Paired checks cover star
  expansion, local input columns taking precedence, equivalent duplicate
  aliases, and the errors for ambiguous aliases and out-of-range ordinals.
  Duplicate alias checks compare analyzed expressions, so qualified and
  unqualified references to the same column can appear inside a key.
  Bare grouping parameters now infer text and retain explicit OIDs, whether
  named directly or selected by alias or ordinal. Paired wire checks cover
  NULL bindings, duplicate keys, and empty input without a spurious group.
  Scalar grouping expressions can use bound parameters. The paired wire
  fixture groups by a parameterized remainder and checks the corresponding
  output, HAVING and ORDER BY results. It also verifies that an explicit
  integer cast can follow a grouping key that resolved the parameter to
  text. For leading literal and parameter projections, paired tests verify
  SQLSTATE 42P08 when a grouping cast conflicts with an earlier bare
  projection. A leading explicit projection cast instead supplies the
  parameter type to the grouping key. The same behavior holds when a
  parameter-free aggregate expression precedes the parameter projection.
  A paired bigint Bind checks the inferred OID and binary DataRow for a
  value above the integer range.
  SELECT targets, WHERE, HAVING, and ORDER BY now assign parameter types
  before GROUP BY. Group keys reuse analyzed alias and ordinal targets,
  including implicit labels, and DISTINCT checks ORDER BY membership after
  GROUP BY. Paired wire tests cover inference in each earlier clause,
  conflicting untyped occurrences, and a correlated aggregate whose output
  slot follows deduplicated group keys. Window keys now infer parameter
  types after GROUP BY, DISTINCT, OFFSET, and LIMIT. Named definitions
  precede inline definitions, including unused named windows. Paired
  Describe and Bind checks cover grouping, HAVING, LIMIT, a window call
  in ORDER BY, and an aggregate introduced by a window key. Window ORDER
  BY now transforms before PARTITION BY. Paired volatile sequence cases
  verify evaluation order for inline windows, named windows referenced in a
  different order, and projected expressions reused as window keys. Correlated
  subqueries match whole grouped expressions before checking outer column
  references. Paired wire cases cover typed parameters, multiple nesting
  levels, shadowed columns, and a volatile sequence key evaluated once per
  input row. Grouping keys containing scalar subqueries use scope-relative
  comparison keys. Paired cases cover local columns inside the key's
  subquery, CTEs declared inside and outside it, and rejection of a
  different correlated expression.
  Grouping reuses the computed value for whole-row references and
  correlated scalar subqueries, including subqueries nested in scalar
  arithmetic. Paired checks cover these forms and
  verify that a volatile sequence key referenced in the output, HAVING,
  and ORDER BY advances only once per input row.
  Bare non-integer grouping literals raise 42601. Paired tests cover
  decimal, Boolean, bit and NULL literals and integers outside the
  scanner's ordinal range. An explicit integer cast remains an
  expression key.
  SELECT targets are analyzed before
  WHERE, and bare Boolean operands in WHERE, HAVING and Boolean operators
  infer boolean. Paired tests verify filter execution and conflicting
  projection or explicit types. Standard comparison operators infer bare
  parameters for supported same-type operands, including numeric,
  Boolean and temporal types. Unknown pairs and varchar comparisons use
  text. The paired fixture checks the inferred OIDs and WHERE conflicts.
  Scalar IN and NOT IN subqueries, and quantified ANY and ALL comparisons,
  infer a bare parameter from the subquery output. Paired checks cover
  omitted and zero OIDs, repeated text, binary and NULL binds, an earlier
  unresolved occurrence, and rejection of JSON equality. Paired inet
  comparisons infer OID 869 from a typed peer and cover family, prefix,
  host-bit and NULL comparisons, plus `IN` and `ORDER BY`. The activity
  catalog returns the same inet representation as literals and Bind.
  A binary Bind compares against the live address in `pg_stat_activity`.
  The paired wire suite also checks all six inet comparison rows in
  `pg_operator` and `pg_proc`, including C OIDs, estimator references,
  merge and hash flags, signature lookup, and a call to `network_lt`.
  The psql client matrix also checks `\do+ = inet inet`, including
  visibility, the bootstrap description, and the leakproof flag on
  psql 20devel. Its output matches C byte for byte with psql 20devel and
  16.15. Both paired matrices passed all 93 scenarios on each engine.
  SELECT output parameters wrapped in COLLATE defer text inference until
  output finalization. ORDER BY and GROUP BY can resolve the parameter
  earlier and retain its explicit collation. Paired checks cover omitted
  and zero OIDs, nested collations, explicit integer rejection, and a
  conflicting later cast. Explicit casts and scalar comparisons resolve
  collated unknown parameters against the selected input type. For a
  noncollatable result, Parse records that it removed the wrapper so Bind
  and Describe can repeat the coercion with the fixed parameter type.
  Paired checks cover both comparison operand orders, retained varchar
  collation, repeated binary and text binds, and rejection when the
  parameter was already typed as integer. Type-neutral NULL tests keep
  collated occurrences unknown and distinguish 42P18 from 42P08 when
  another occurrence determines the slot's type. A set-operation arm
  keeps a collated parameter occurrence unresolved unless its own
  ORDER BY or GROUP BY selects the output. VALUES instead coerces the
  parameter to the column's common type. Paired checks cover omitted and
  zero OIDs, text and integer VALUES columns, and conflicting types and
  collations across UNION arms.
  INSERT VALUES, UPDATE SET and ON CONFLICT DO UPDATE infer collated
  parameters from their destination columns. Paired checks verify
  ParameterDescription and RETURNING on integer and text assignments.
  INSERT SELECT now preserves the projected collated unknown through
  assignment analysis. Paired checks cover XX000 for a direct integer
  destination, 42P18 for text and UNION output, and 42804 when ORDER BY
  gives the output a text type. An explicit integer cast still infers
  the parameter and returns the inserted row.
  Boolean clauses, LIMIT and OFFSET, CASE, COALESCE, GREATEST, array
  constructors, IN, scalar-array and subquery comparisons, LIKE,
  binary operators, and ordinary positional routine lookup now accept
  collated parameters through their contextual coercion paths. Paired
  checks verify inferred OIDs and execution, including integer arithmetic
  and shifts, a JSONB key lookup, and a numeric overload. Simple CASE
  also resolves collated parameters in its test expression and WHEN
  operands, retaining the test expression's collation for comparison.
  Quantified comparisons infer collated parameters on the array side
  from the scalar operand. Paired checks cover text[] and integer[].
  Row comparisons defer collated parameter fields until they see the
  corresponding field type. Paired cases cover equality, ordering and
  IS DISTINCT FROM. Native random(min, max) infers plain and collated
  parameters after binding the named or positional arguments to the
  admitted numeric overloads. Paired checks cover reversed names,
  explicit pg_catalog qualification, and 42725 for two unknown bounds.
  Date, timestamp and timestamptz bounds use the same integer PRNG range
  with PostgreSQL's temporal infinity checks. Paired checks cover
  ParameterDescription, binary binds and results, and ordering of the
  reversed-range and infinite-bound diagnostics.
  The Parse slot scan also visits derived relations. Paired checks cover
  parameter metadata and execution through a lateral join with omitted,
  partial, and zero OID lists.
  Scalar IS DISTINCT FROM and IS NOT DISTINCT FROM reuse equality
  inference and return Boolean results even for NULL inputs. Bare NULL
  uses a null test, including for types that lack equality. Paired
  fixtures cover inferred OIDs, comparison precedence, NULL bindings,
  composite values tested against bare NULL, and constant column
  defaults. Explicit and implicit row constructors support equality,
  inequality and `IS [NOT] DISTINCT FROM` with field-by-field operator
  resolution. Nested row fields use record comparison, which checks
  reached fields for matching types and supported operators.
  Paired wire tests cover inferred parameters, NULL fields, empty rows,
  field access, correlated nested rows and record comparison errors.
  Row constructor ordering uses the same field resolution and evaluates
  pairs in order, stopping on the first unequal or NULL pair. Paired
  tests cover inferred types, correlated references, and short-circuiting
  a volatile field.
  Row constructors expand qualified stars before resolving field
  operators and enforce the 1,664-field limit. Paired tests cover star
  output, parameter inference and correlated row ordering.
  A prefix NOT on the right of a comparison uses SQL Boolean precedence.
  Paired fixtures check parameter inference and rejection of unparenthesized
  NOT in POSITION's restricted grammar.
  Array comparisons infer the concrete type of the known array operand.
  Paired tests check integer-array equality, text-array ordering, and JSONB
  equality. Array containment and overlap, and JSONB containment, infer
  bare parameters from a concrete peer operand. Paired tests cover
  containment in both directions and overlap. JSONB key-existence
  operators infer jsonb on the left and text or text[] on the right.
  The paired fixture verifies both inputs and rejects conflicting
  inference from reusing one bare parameter on both sides. JSON and JSONB
  path extraction with `#>` and `#>>` infer `text[]` for a bare path
  parameter when the document type is known. Paired tests also verify
  SQLSTATE 42725 for a bare document parameter, where both document types
  are candidates. JSONB path deletion with `#-` infers `jsonb` and
  `text[]` for bare inputs and rejects a conflicting repeated parameter.
  JSON and JSONB field extraction with `->` and `->>` prefers `text`
  for an untyped selector when the document type is known. Paired tests
  distinguish an ambiguous document type from an unsupported selector type.
  The inet operators `<<`, `<<=`, `>>`, `>>=`, and `&&` compare the
  common network prefix and reject mixed address families. Paired wire
  tests cover typed peers, two bare inputs to the inclusive operator,
  binary boolean output, mixed families, NULL, and the integer-shift and
  array-overlap overloads. The same fixture checks the operator OIDs,
  commutators, estimator and planner support links, regoperator lookup,
  and direct calls to the five implementing routines. Ambiguous unknown
  operands report 42725 and missing typed overloads report 42883. The
  wire fixture exercises schema-qualified overlap and repeated parameters
  in inclusive containment and in conflicting shift expressions. The inet
  bitwise operators `~`, `&`, and `|` operate on all address bits.
  Complement retains the prefix and binary operators keep the longer prefix.
  Paired tests check catalog identities, binary results and SQLSTATE 22023
  for mixed-family binary operands. The native `set_masklen(inet,integer)`
  and `inet_same_family(inet,inet)` retain C's OIDs. Paired checks cover
  host-bit preservation, default full-width masks, invalid lengths,
  binary results, NULL propagation and IPv4-mapped IPv6 addresses.
  `abbrev(inet)` uses the ordinary inet output format and exposes its
  C procedure OID. The wire fixture checks full-width mask omission,
  IPv4-mapped IPv6, NULL and binary Bind with inferred inet input.
  `inet_send(inet)` exposes OID 2497 and shares the binary field encoder
  with DataRow. The paired fixture sends IPv4 and IPv6 values in binary
  Bind and verifies identical bytes in both the inet and bytea columns.
  `inet_in(cstring)` and `inet_out(inet)` expose the C procedure OIDs and
  reuse cast input and DataRow text output. The paired fixture checks NULL,
  inferred cstring input, IPv4 and mapped IPv6, and an invalid bound prefix.
  Subtracting two inet values uses the address bits regardless of prefix.
  The paired fixture checks OIDs 2640 and 2633, inference and binary bigint
  output, mixed-family and range errors, and C's fixed-width IPv6 subtraction.
  Bigint offsets preserve the inet prefix and check address-width overflow.
  Paired checks cover both addition orders, subtraction, the three operator
  OIDs and callable implementations, and binary bigint inference for addition.
  Subtraction keeps C's inet overload for an unknown peer and its fixed-width
  negation of the minimum bigint when the offset is explicitly typed.
  The psql 16 and 20devel `\do+` fixtures match C byte for byte for all
  14 inet/inet operators and the three mixed bigint offset signatures.
  Polymorphic
  calls such as `array_length` and `to_jsonb` report 42804 when a
  concrete input type cannot be inferred. Untyped `unnest` reports
  overload ambiguity. Paired wire tests also cover inference from typed
  array and JSONB peers and an integer dimension sent in binary format.
  Scalar concatenation infers `text` for untyped inputs and uses `jsonb`
  or `bytea` when the other operand selects that overload. The paired
  fixture checks inferred OIDs and execution for these scalar cases.
  Integer bitwise operators infer the known operand's width. Shifts infer
  an integer count and preserve the typed operand's width. Paired tests
  confirm ambiguous untyped pairs and an unknown left operand with a
  smallint shift count.
  Remainder (`%`) infers the known integer or numeric type. Paired wire
  tests verify inferred OIDs, execution, ambiguous unknown pairs and
  rejection of an unsupported Boolean operand.
  Exponentiation (`^`) infers double precision by default and numeric
  with a numeric peer. Paired wire tests cover both types, execution and
  the operator error for Boolean input.
  Basic arithmetic (`+`, `-`, `*`, `/`) infers a bare operand from its
  typed numeric peer. Paired tests verify integer widths, real and numeric
  types, execution and ambiguity when both operands are untyped.
  Prefix minus now rejects unsupported typed operands at Parse and
  reports ambiguous operator resolution for unknown text, NULL and omitted
  parameter OIDs. Paired checks cover the exact diagnostics and binary
  Bind and result values for admitted integer, floating-point and interval
  signatures, with a separate numeric scale check.
  The shared integer range check now reports bigint overflow by name.
  Paired binary tests cover minimum-width negation and bigint arithmetic
  overflow. Interval cases verify each independent field limit and
  infinity negation, and a float8 case verifies the sign bit of zero.
  Prepared unary `trunc` preserves overload ambiguity for an unknown
  argument. The array form of `width_bucket` infers a compatible scalar
  and threshold-array type before Bind. Paired cases cover text defaults,
  integer and bigint thresholds, binary integer input, and conflicting
  reuse of one parameter for both inputs.
  Temporal arithmetic infers supported date, time, timestamp, interval
  and interval-scaling operands. Paired tests cover both operand orders
  and reject ambiguous date addition with SQLSTATE 42725.
  `time with time zone` supports interval arithmetic with midnight wrap
  and an unchanged UTC offset. Paired tests verify interval inference
  for subtraction and ambiguity for addition with an untyped operand.
  Unsupported temporal arithmetic overloads with a bare operand return
  SQLSTATE 42883. Paired tests include reversed `timetz` subtraction and
  division by a typed time or interval.
  JSONB deletion with `-` prefers a text key for an untyped right operand
  and infers JSONB on the left for typed text keys or text-array key lists.
  Paired tests also reject a JSONB right operand with SQLSTATE 42883.
  `COALESCE` resolves bare parameters at the common-type boundary. Paired
  tests cover typed and all-unknown argument lists, NULL bindings and
  consistent or conflicting reuse of a parameter.
  `GREATEST` and `LEAST` use the same common-type boundary. Paired wire
  tests cover omitted, zero and explicit parameter OIDs, bigint values
  above the integer range, NULL operands and conflicting parameter reuse.
  `NULLIF` infers bare parameters through equality resolution and
  returns the first operator input's type. Paired checks cover binary
  bigint Bind and results, NULL operands, cross-type comparisons, a
  column default, an ALTER TABLE fast default, and single evaluation of
  volatile operands. Casts preserve the implicit column name. Expression
  indexes accept immutable equality and reject timezone-dependent
  comparisons. Mixed real and integer comparisons preserve the real
  result and use double precision for equality. Both `NULLIF` and
  ordinary equality infer bit from a known bit operand.
  Equality and ordering also infer `pg_lsn` from a typed peer.
  Wire cases cover `NULLIF`, ordering, and binary Bind and result data.
  PostgreSQL's internal `"char"` type also infers from a typed peer.
  Paired wire cases cover `NULLIF` and unsigned ordering of binary bytes.
  Typed `int2vector` operands also drive inference. Paired checks cover
  ordering and text and binary Bind and results, including int16 limits.
  `xid` expressions support text input and prepared equality and
  inequality. Paired tests cover inferred OIDs, the unsigned upper bound
  over text and binary Bind, and the directional integer comparison.
  Ordering and reversed integer equality raise SQLSTATE 42883.
  A paired view case verifies that stored expressions retain the
  directional comparison when deparsed and analyzed again.
  Scalar `xid8` expressions preserve the full unsigned 64-bit value over
  text and binary Bind and results, including values above bigint's
  limit. Paired checks cover inferred equality and ordering, input
  overflow, the explicit cast to `xid`, and the current transaction ID
  functions' assignment behavior and native catalog metadata.
  `xid8[]` also uses the shared array codec. Paired wire checks cover
  inferred equality and ordering, NULL elements, nondefault lower
  bounds, unsigned values, and the type catalog rows.
  Comparisons with `regclass`, `regtype`, `regnamespace`, `regproc`,
  `regprocedure`, and `regoperator` infer a bare parameter as `oid`.
  Paired checks cover equality, ordering through the unsigned OID limit,
  and the unsigned OID result of `NULLIF`.
  Scalar `oid8` and `oid8[]` also infer from typed operands. Paired wire
  cases verify unsigned ordering, binary round trips at the unsigned
  limit, array bounds and NULL elements, and both type catalog rows.
  `CASE` uses the same common-type inference for `THEN` and `ELSE` results
  and infers Boolean for a bare searched `WHEN` condition. Paired tests
  cover both forms of `CASE` and conflicting reuse across result arms.
  Array constructors infer bare parameters from their other elements or
  an explicit array cast. Paired tests cover all-unknown constructors,
  multidimensional construction and conflicting parameter reuse.
  Array subscripts and slice bounds infer integer for bare parameters.
  Paired tests cover multidimensional indexing, omitted slice bounds
  and a NULL index. Paired UPDATE tests verify integer indices and
  slice bounds alongside bigint element and bigint[] slice assignments.
  Like C PostgreSQL, the parser requires parentheses around an
  `ARRAY[...]` or `ARRAY(SELECT ...)` constructor before a subscript
  or slice. The wire fixture checks SQLSTATE 42601 on the bare forms,
  parameter inference and repeated Bind on the parenthesized forms.
  The focused Rove array subscript and slice tests and the paired
  extended-protocol comparison fixture passed.
  The grammar check also covers a bare constructor followed by
  `COLLATE` before the bracket.
  `IS JSON` now infers text for a bare parameter and accepts text,
  JSON, JSONB and UTF-8 bytea. The paired fixture checks repeated
  text and binary Bind, NULL, root kinds, escaped duplicate keys
  in nested objects, and syntax validation without JSONB numeric
  limits. All 36 scalar Parse/Describe probes match C. Nine focused
  Rove tests and the full paired binary protocol fixture passed,
  alongside paired HAVING, CHECK, view and partial-index probes.
  The full fixture also exposed and now verifies the C strictness
  flags for the window routines from `ntile` through `nth_value`.
  Probe and logs are under `/var/tmp/pg-lisp-p13-is-json.21gqKI/`.
  The catalog fixture compares JSON predicate views, CHECK constraints,
  and partial-index definitions before and after restart. A separate
  paired test checkpointed before DDL and immediately stopped both
  servers after committed changes. Recovery retained all three
  definitions, enforcement, and results. The recovered view's SQL
  recreated a view with the same result. Stock psql 16.15 and 20devel
  produced identical table and view descriptions on both engines.
  Probe and logs are under `/var/tmp/pg-lisp-p13-json-restart.fOHrVU/`.
  `array_ndims` and `cardinality` expose their bootstrap routine identities.
  Paired tests verify that bare parameters remain polymorphically ambiguous
  and that a prepared integer array works with text and binary Bind.
  The cases include nondefault bounds, NULL elements, empty arrays and a
  NULL input.
  The rank, cardinality, and bounds functions accept catalog vectors.
  The paired wire fixture checks prepared int2vector input and live
  oidvector arguments from pg_proc, including empty vectors with one
  dimension and a zero lower bound.
  Prepared comparisons infer oidvector from a typed peer. Catalog values,
  text input and binary Bind use the length-first oidvector ordering.
  Paired checks cover ORDER BY, element order on equal lengths and the
  distinct oid[] ordering after an explicit cast. The catalog codec
  preserves oidvector ordering for new literals and older typed constants.
  An immediate restart verified a routine default recovered from WAL.
  Binary array Bind diagnostics include the dimension limit and both
  element type OIDs and names, matching C. The paired fixture covers
  ordinary arrays and catalog vectors, including invalid flags and
  C's rejection of empty binary catalog vectors. It also checks that
  an element OID outside the bootstrap range is accepted.
  Binary array element receivers now report the element position for
  trailing bytes and preserve the short-input protocol error. Paired
  tests cover the second element of integer, date, numeric and bit arrays,
  oidvector and int2vector, followed by a scalar Bind with trailing bytes.
  Query replay retains the oidvector distinction when copying rows
  into sort memory or decoding a spill file. A low-work-mem paired
  sort checks length-first ordering on 3,000 rows, and Rove covers
  the replay copy and spill codec directly.
  `array_dims` exposes its bootstrap OID and returns the bounds as text.
  Paired checks cover one-based arrays, negative and nondefault bounds,
  binary results, NULL for an empty ordinary array, and `[0:-1]` for an
  empty catalog vector.
  `array_position` and `array_positions` expose their three bootstrap
  routine identities and resolve a compatible array and element type.
  Paired checks cover negative lower bounds, NULL matches, a start
  index, empty and multidimensional arrays, incompatible types and
  Bind inference for both array and element parameters. The full paired
  binary suite passed, including the native catalog inventory.
  The fixture also covers zero-based int2vector and oidvector inputs,
  name/text coercion, explicit collation conflicts, missing equality for
  json, byte-exact binary array results, and competition with an exact
  stored overload.
  `array_remove` and `array_replace` use the same compatible input
  resolution and publish their bootstrap routine identities. Replace
  preserves all dimensions and lower bounds. Remove preserves a
  surviving one-dimensional array's lower bound and rejects
  multidimensional inputs. Paired checks cover NULL and empty arrays,
  numeric widening, collation conflicts, inferred binary Bind and
  byte-exact binary array output. The full paired binary suite passed.
  A persisted-view fixture checks conflicting implicit collations across
  all four array routines. Non-NULL comparisons raise 42P22, NULL
  matches do not require a collation, and an explicit replacement
  collation resolves the conflict and becomes the result collation.
  CREATE TABLE and ALTER TABLE ADD COLUMN accept explicit collations on
  collatable columns, including arrays. Paired checks cover DEFAULT clause
  precedence, UPDATE RETURNING, B-tree key metadata, and clearing collation
  on rewrite to a noncollatable type. Column collations and row data survive
  an immediate restart, and psql renders the same table description on both
  engines for the restart fixture.
  Canonical SQL preserves explicit COLLATE clauses when coercion folds
  untyped literals in routine arguments and comparison operands. The
  paired fixture renames the stored routine, recreates its defaults from
  pg_get_expr, and checks their behavior. The nested native function
  fixture verifies that both the inner and overriding COLLATE clauses
  survive. A restart check replays the generated table DDL with distinct
  column and argument collations.
  The stored-view client scenario also checks the five canonical
  `pg_get_viewdef` OIDs, argument signatures, internal names, descriptions
  and parallel restriction. The OID/Boolean signature resolves through
  `regprocedure` on both engines.
  The fixture re-executes definitions from all five overloads, including
  folded and quoted name references. It checks SQL NULL for ordinary
  tables, a missing OID and NULL options, plus 42P01 for a missing relation
  name and 42602 for a malformed name. Exact pretty-printing and line
   wrapping remain open for more complex views. The paired fixture checks
   wrapping and alias omission for direct single-relation projections,
   including reserved identifiers and search-path qualification.
   The same formatter handles direct Boolean filters and column sort keys.
   A sort key is qualified when an output alias would otherwise shadow it.
   The paired fixture recreates that view from its definition and
   verifies that both versions filter and sort the same rows.
   The paired fixture reuses a prepared definition query after a source
   column rename. The old view output name becomes an explicit alias,
   while the sort key uses the new column name. Relation rename is
   still unsupported and remains a migration dependency.
   The formatter now admits simple comparison and NULL-test filters.
   Paired checks verify parentheses in the ordinary definition and
   the unparenthesized form in pretty output.
   The same paired checks cover compound AND, OR and NOT filters
   with grouping preserved in both display modes.
   The fixture re-executes both forms against rows with NULL values
   and checks the resulting row IDs on both servers.
  `IN` and `NOT IN` lists infer bare parameters using the common type
  for supported grouped operands or equality for separate comparisons.
  Paired tests cover integer widening, all-untyped lists, NULL and
  conflicting parameter reuse.
  Grouped `IN` tests also verify that numeric or real inputs can set the
  parameter type and that a column before grouped constants does not
  override the group's type.
  `ANY` and `ALL` infer a bare scalar from the array's element type.
  Paired tests include a typed array, an untyped array literal and two
  bare operands that resolve to text and text[].
  `BETWEEN` uses comparison inference for its value and bounds. Paired
  tests cover `NOT BETWEEN` and both symmetric variants.
  `IS TRUE`, `IS FALSE` and `IS UNKNOWN` variants infer Boolean for a
  bare parameter. Paired wire tests verify Boolean and NULL bindings
  and rejection of a non-Boolean input to `IS UNKNOWN`.
  The postfix ISNULL and NOTNULL spellings share ordinary null-test
  behavior. Paired tests verify typed Bind and SQLSTATE 42P18 for bare
  parameters, as well as comparison precedence and quoted aliases.
  Bare `JOIN ... ON` parameters infer Boolean. Paired tests cover a
  matching inner join and NULL producing an unmatched left-join row.
  Bare predicates in `UPDATE`, `DELETE` and `ON CONFLICT DO UPDATE`
  infer Boolean. Paired tests verify `RETURNING` and the NULL no-op case.
  DML `RETURNING` resolves bare output parameters to text after analyzing
  sibling targets. UPDATE analyzes `RETURNING` before assignment coercion,
  so a typed output can determine a reused assignment parameter's type.
  `INSERT ... SELECT` defers bare source output parameters to destination
  column coercion. Paired tests cover an independent Boolean source
  predicate and conflict handling with `RETURNING`.
  INSERT VALUES analyzes each row before destination coercion. Paired
  tests verify `42P08` for conflicting repeated parameters in VALUES and
  SELECT sources, and successful reuse in a Boolean SELECT predicate.
  Scalar SET expressions in UPDATE and ON CONFLICT DO UPDATE also defer
  bare parameters until destination coercion. Paired tests verify 42P08
  for repeated inputs with conflicting destination types.
  Array assignments use the same two-phase SET analysis. Paired tests
  cover conflicts between an index and a bare assigned value, and
  reuse of an explicitly typed bigint value as an index.
  Unary plus, absolute value, square root and cube root infer double
  precision for a bare operand. Paired tests also verify ambiguity for
  unary minus and bitwise complement.
  Paired wire Describe checks verify text OIDs for regular-expression
  operands, including explicit default collation and a varchar pattern.
  Case-insensitive matches use PostgreSQL's native regex compile flag.
  Paired checks cover both operators, NULLs, literal patterns, and a
  pattern that overrides the flag to match case-sensitively. The driver
  fixture also binds an invalid pattern to a previously prepared !~*
  statement and verifies successful execution after savepoint rollback.
  A raw-wire probe sends the second Bind to the original named statement
  after rollback, without another Parse. It checks ReadyForQuery status
  transitions from active to aborted, back to active, then idle.
  Qualified `OPERATOR(pg_catalog.…)` calls verify the same parameter
  metadata and return Boolean values over binary Bind and Execute.
  LIKE and ILIKE with the default escape infer text, or bytea for
  LIKE with a bytea operand. Paired checks cover UTF-8 character
  wildcards, negation, NULL and a qualified operator spelling.
  Text and bytea patterns also match PostgreSQL's trailing-escape error
  when adjacent percent and underscore wildcards consume the input.
  Explicit ESCAPE uses the PostgreSQL text and bytea `like_escape`
  signatures. Paired cases check inferred escape parameters, an empty
  escape, multibyte escapes, NULL and SQLSTATE 22025 for invalid length.
  LIKE and ILIKE accept ANY, SOME and ALL over arrays and single-column
  subqueries, using the scalar operator's text or bytea coercions.
  Paired cases cover binary-protocol parameter descriptions, empty and
  NULL-containing arrays, negation, and qualified operator syntax.
  The same element-type lookup admits oidvector operands and infers
  OID 26 for bare scalar parameters in paired ANY and ALL checks.
  Repeated binary binds cover the maximum unsigned OID, a miss, and
  NULL after Parse with either an omitted or zero parameter OID.
  Binary oidvector input covers a zero lower bound, a typed NULL, and
  22P03 for a nonzero lower bound followed by reuse of the statement.
  SIMILAR TO and NOT SIMILAR TO use the same SQL-regex translation as
  SUBSTRING and the native PostgreSQL regex engine. Paired Bind cases
  verify pattern and escape inference, alternation, whole-string matching,
  and an explicitly NULL escape.
  Untyped `min` and `max` inputs resolve to text, including in window
  calls. Paired Parse, Describe and Bind cases cover omitted and zero
  parameter OIDs, binary text and bigint inputs, NULL, and casts on either
  side of the aggregate in the target list. Untyped `sum`, `avg`, and
  `array_agg` report ambiguous overloads, and `json_agg` reports an
  unresolved polymorphic type. Extended Parse tracks individual untyped
  occurrences in null tests and `count`. An occurrence that remains
  untyped after another occurrence determines its slot's type reports
  42P08. An unresolved slot reports 42P18. Paired cases cover subqueries,
  CASE, windowed count, reversed target order, and the text type assigned
  by aggregate DISTINCT or ORDER BY when it uses the untyped occurrence.
  Anonymous row constructors preserve untyped field occurrences through
  Parse. Paired cases cover nested rows, row null tests, a typed occurrence
  before or after the constructor, and row field selection with a known
  parameter type. Row comparison still infers bare fields from their peers.
  Fixed-bit AND, OR and XOR infer a bit parameter from a typed peer.
  Paired binary checks cover both operand positions, schema qualification,
  packed result bytes, NULLs, unequal lengths and two unknown inputs.
  The AND, OR and XOR operators expose their canonical catalog OIDs,
  self-commutators and callable source symbols. Prepared bitand, bitor
  and bitxor calls infer bit for both inputs and return bit. The paired
  wire suite checks binary output, strict NULL handling, exact unequal
  length diagnostics, and reusing a named statement after the error.
  Fixed-bit shifts infer an integer count and retain the left operand's
  width. Paired checks cover both directions, negative and oversized
  counts, NULL and the minimum integer count. A generated property checks
  both directions against masked integer arithmetic.
  The bit shift operators and the named bitshiftleft and bitshiftright
  calls expose their canonical C catalog identities. The paired wire
  suite checks the operator descriptions alongside inet's distinct
  signatures, inferred bit and integer input OIDs, the bit result
  OID, binary results and strict NULL handling. Named calls also
  accept varbit through the existing implicit coercion.
  Fixed-bit complement supports typed Bind values and preserves width and
  NULL. An untyped complement remains ambiguous. Concatenation infers
  and returns scalar varbit even with a fixed-bit peer. Paired checks
  verify OID 1562 in ParameterDescription and RowDescription, both Bind
  formats, binary padding, NULLs, and explicit length coercion. The
  varbit operator and bitcat callable expose the canonical catalog
  identities and descriptions. The paired wire suite verifies that
  named calls preserve the same coercion and result metadata, including
  empty inputs. Both psql versions match C's verbose bitcat listing. Varbit
  arrays use OID 1563 and preserve dimensions, lower bounds, empty
  elements, mixed widths and NULLs through binary Bind and DataRow.
  Bit substring supports both canonical overloads with the shared SQL
  bounds rules. Paired checks cover omitted and explicit lengths,
  varbit coercion, inferred integer parameters, packed partial bytes,
  NULL, overflow, and 22011 followed by reuse of the prepared statement.
  Bit position exposes its canonical signature and returns a one-based
  match or zero, including C's empty-source behavior. Paired checks
  cover binary parameters, varbit coercion, empty needles and NULL.
  Both preexisting bit overlay overloads also pass paired checks for
  result metadata, negative replacement lengths, past-end offsets,
  and the exact start and integer overflow diagnostics. Both now share
  concatenation's maximum bit-length check before allocating the result.
  A focused test checks the exact limit and the 54000 diagnostic one
  bit above it using lengths alone.
  The paired fixture also checks text Bind, bitwise coercion from varbit
  to bit and mixed bit/varbit comparison. Scalar varbit columns use the
  C heap payload layout with a bit count and MSB-first bytes. Paired
  tests cover defaults, wide values, and rejection of oversized
  assignments to a bounded column. The native recovery fixture rechecks
  wide values after crash restart. Varbit array columns use the shared
  heap array format. Paired tests cover defaults, nondefault bounds,
  NULLs, subscript updates and length checks on whole-array and element
  assignments. The recovery fixture also rechecks those stored arrays.
  Fixed-bit scalar and array columns share the same packed format.
  Paired checks cover the default one-bit width, exact-width assignment
  errors, subscript updates and explicit casts that pad to a wider width.
  Bit-string length and octet-length functions expose their canonical
  signatures, along with the bit, bytea and text `bit_length` overloads.
  Paired checks cover UTF-8, empty and NULL inputs and inference for a bare
  parameter. The recovery fixture checks lengths on wide stored varbit rows.
  Both `bit_count` overloads expose their canonical routine OIDs. Paired
  checks cover bit, varbit and bytea binary inputs, unused padding bits,
  bigint results, NULLs, and ambiguity with an untyped parameter.
  The shared heap decoder rejects nonzero data offsets on empty arrays,
  matching the layout emitted by C PostgreSQL.
  B-tree indexes accept scalar `bit` and `varbit` keys. Their key encoding
  preserves PostgreSQL bit and prefix ordering. Paired SQL checks cover
  fixed-bit equality, composite variable-bit ranges, uniqueness, and NULL
  keys. Lisp EXPLAIN checks cover both index paths, and the restart fixture
  repeats the reads after recovery, including a 4,900-bit prefix and two
  extensions. The key format packs seven bits into each byte and preserves
  the first differing bit and prefix ordering across composite columns.
  Indexes made with the earlier uncommitted one-byte-per-bit format need
  rebuilding. The default B-tree class registry backs index type admission,
  `pg_opclass`, `pg_opfamily`, and `pg_index.indclass`. Paired SQL checks
  cover bit-string metadata, visibility and rollback of an expression index.
  SQL `format()` supports typed and explicit VARIADIC substitutions,
  positional arguments and widths, and PostgreSQL's string, identifier,
  and literal conversions. Paired tests check Parse inference and binary
  Bind, and the client matrix checks `\dAc`, `\dAc+`, and `\dAf+` for
  the bit-string catalog rows.
  Native `bitcmp`, `varbitcmp`, and `btequalimage` expose the support-function
  signatures in `pg_proc`. Paired tests verify proper prefixes, NULLs,
  and leakproof metadata. Direct `bitcmp` and `varbitcmp` return the
  pinned C peer's first differing packed-byte delta, including when a
  shared byte is only partly filled. Length breaks ties between equal
  shared packed bytes.
  The bit-string `pg_amproc` rows expose the C support-function identities.
  Paired tests verify `regproc` name resolution, search-path shadowing and
  binary Bind and DataRow. The psql matrix checks `\dAp btree bit_ops`.
  `regprocedure` resolves exact routine signatures, including overloaded
  native calls, and supports text and binary Bind. Verbose
  `\dAp+ btree varbit_ops` matches C PostgreSQL. The bit comparison registry
  backs `pg_operator`, the five search strategies in each family's
  `pg_amop`, and the leakproof implementations in `pg_proc`. Paired tests
  cover `regoperator` signatures and wire values, and `\dAo+ btree bit_ops`
  matches C. All 73 paired client scenarios pass locally. The linked
  estimator OIDs resolve as `regproc` and `regprocedure`, and their
  `internal` input type is visible in `pg_type`. The estimator entries
  expose planner metadata. Support rows for other families remain open.
  Exact wide-key size parity remains open.
  The paired psql matrix checks `\d+` for bounded varbit columns and
  arrays and `\dT+` for the bootstrap type description.
  The Boolean B-tree family exposes all five search strategies and
  three support callbacks with their bootstrap identities. Boolean
  comparison routines share the SQL comparator. Paired psql 16 and
  20devel checks match verbose operator and support-function listings,
  direct comparator and NULL behavior, and callback strictness.
  The full paired client matrix passed 111 scenarios per engine with
  each psql version, and the focused raw-wire operator check passed.
  The bytea family now exposes its five search operators and three
  support functions. Its verbose psql 16 and 20devel listings matched
  C byte for byte. Paired raw-wire checks cover unsigned byte order,
  proper prefixes, equality, and NULL propagation. Direct `byteacmp`
  returns the same first differing byte delta as the pinned C peer.
  Prefix comparisons remain normalized.
  One named byteacmp statement infers both bytea parameter OIDs
  from a partial Parse OID list and returns matching text, binary,
  and NULL results across repeated Binds. Each psql version passed
  all 113 scenarios per engine in the full matrix.
  The OID B-tree family exposes its five search operators and four
  support functions. Verbose psql 16 and 20devel listings matched
  C byte for byte. Paired wire checks cover compare order across
  the signed 32-bit boundary, maximum OID, equality, and NULLs.
  The full paired scalar Bind and DataRow fixture also passed.
  The UUID family exposes five search operators and four support
  functions. The paired wire fixture checks unsigned leading-byte
  order, a difference in the last byte, equality, and NULLs. Direct
  `uuid_cmp` matches the pinned C peer's first differing byte delta,
  including after a shared leading word. Both psql
  versions rendered the OID and UUID listings byte for byte against
  C and passed all 117 scenarios per engine.
  The floating-point family exposes 20 search members and eight support
  functions, including both directions of real and double precision
  comparisons. Both psql versions matched C for the verbose listings.
  The two floating `in_range` overloads handle NaN ordering, opposing
  infinities, finite overflow, and invalid offsets. The paired Bind
  and DataRow fixture also checks mixed precision, signed zero, and NULLs.
  The floating `in_range` functions are callable directly. Window
  frame offsets still report 0A000 at parse time.
  The full paired client matrix passed 119 scenarios per engine
  with each psql version.
  The numeric B-tree family exposes five search members and three
  support functions. Its existing comparison signatures now come
  from the shared registry and keep their numeric coercion behavior.
  The numeric `in_range` routine compares the exact decimal bound
  and follows C's NaN and infinity rules. Both psql versions matched
  C for the verbose listings. The full scalar Bind and DataRow
  fixture passed, including decimal precision, special values,
  invalid offsets, NULL propagation, and leakproof metadata.
  The range check also handles an exact bound beyond the storable
  numeric limit. Both full paired client matrices passed 121
  scenarios per engine.
  The bit and varbit support rows now use the same registry as
  the other B-tree families. The registry preserves varbitcmp's
  distinct SQL name and its shared bitcmp catalog source.
  Routine argument and result display use the no-typmod spelling
  from C's ruleutils, including unquoted `bit`. Both psql versions
  matched C for the focused bit support and routine listings.
  The full paired client matrices passed 122 scenarios per engine.
  The paired wire fixture also verifies argument, identity-argument
  and result declarations for a stored routine using `bit` and `bit[]`.
    The time B-tree family exposes five search members and three
    support functions. Its range helper uses a non-wrapping bound
    and only the interval's time component. Both psql versions
    matched the verbose listings and passed 126 scenarios per engine.
    The paired wire fixture checks comparisons, midnight boundaries,
    ignored day components, strict NULLs, and SQLSTATE 22013.
    The timetz B-tree family exposes five search members and three
    support functions. Its range helper preserves the base zone,
    distinguishes local bound overflow from UTC key wrap, and uses
    the C zone tie-breaker. Paired binary Bind checks both sides of
    the int64 limit. Both psql versions matched the verbose listings
    and passed 128 scenarios per engine.
    The interval B-tree family exposes five search members and two
    support functions. RANGE uses checked interval arithmetic and
    preserves the reference behavior for indeterminate infinite
    bounds. Paired checks cover mixed-sign intervals, subtraction,
    strict NULLs, and SQLSTATE 22013 and 22008. Both psql versions
    matched the verbose listings and passed 130 scenarios per engine.
    The JSONB B-tree family exposes five search members and its
    comparator. Native comparison functions retain C's non-leakproof
    metadata. Direct jsonb_cmp reproduces the pinned C peer's UTF-8
    byte differences for strings and object keys. Both psql versions
    matched the verbose listings and passed 132 scenarios per engine.
    The array B-tree family exposes five search members and its
    comparator with the canonical anyarray signatures. Paired calls
    verify concrete type inference, integer[] ParameterDescription,
    catalog vectors, shape and lower bounds, NULLs, collation errors,
    non-orderable xid elements, and non-leakproof catalog flags.
    SQL ordering operators and the direct comparison routines return
    42883 for non-NULL xid arrays, including empty and all-NULL arrays.
    Paired checks preserve xid array equality and top-level NULL handling.
    Default SELECT, UNION ALL and window ordering reject xid[] during
    analysis. Row constructors reject a reached non-NULL xid[] pair,
    while record ordering checks field support before inspecting NULLs.
    Paired checks cover these distinctions and row short-circuiting.
    Aggregate ORDER BY and DISTINCT require default ordering support.
    Explicit USING < on xid[] resolves the array operator and raises
    42883 only if the sort compares two non-NULL arrays. Paired checks
    cover the empty input, runtime comparison, and invalid USING =.
    The equality operators and direct routines check shape before comparing
    elements and can compare record fields that support equality alone.
    Paired checks cover both behaviors with arrays of records.
    Array comparisons defer indeterminate collation errors until they
    reach a pair of non-NULL elements requiring comparison. Paired checks
    cover shape mismatch, equal and unequal NULL pairs, 42P22 for a
    reached text pair, and row ordering with an array field.
    Binary-bound cstring arrays check the declared element type before
    comparing decoded values. Paired checks cover 42883 for equality
    and ordering on empty arrays and the equality shape-mismatch fast path.
    Sort, grouping, and duplicate-elimination analysis reject cstring[]
    keys with 42883. Composite record comparisons check the declared
    cstring[] field type even when both field values are NULL.
    Both psql versions matched the verbose listings and passed 134
    scenarios per engine.
    The datetime B-tree family exposes its same-type date, timestamp,
    and timestamptz search operators and comparison, sort, equal-image,
    and skip support rows. Each shared support procedure has one
    pg_proc row. Paired checks cover native comparisons, infinity,
    strict NULLs, binary parameters, and the same-type catalog rows.
    Mixed datetime search and comparison support entries use the pinned
    catalog identities. Direct calls preserve finite overflow ordering,
    session-zone interpretation, and stable volatility where appropriate.
    Scalar and row comparisons retain their operand types and use the
    same mixed datetime comparator. Scan qualifications avoid comparing
    date days directly with timestamp microseconds. Paired checks cover
    binary Bind and an indexed date column with a timestamp predicate.
    Prepared NULLIF and simple CASE preserve mixed datetime operand
    types. Paired rebinds cover a finite date beyond timestamp range,
    date infinity, and NULL with unchanged result formats.
    Prepared ANY and ALL compare mixed date and timestamp arrays without
    casting finite out-of-range dates. Paired repeated Bind cases cover
    short-circuit results, NULL elements, and empty-array identities.
    Subquery ANY, ALL, IN and NOT IN retain mixed datetime comparison
    types as well. Paired checks cover empty subqueries, NULL results,
    and pairwise IN/NOT IN predicates with a finite date outside timestamp range.
    JOIN USING applies the mixed comparison to the source keys and
    coerces the merged output to the common datetime type. Paired checks
    cover an out-of-range date in an inner join and unmatched rows on
    both sides of a full join.
    The range planner translates date and unzoned timestamp literal bounds
    into index storage units. Paired EXPLAIN and row checks cover a
    selective timestamp bound on a date index and sub-day rounding in
    both operand orders. Prepared unzoned bounds use the same conversion
    at cursor initialization. Paired binary rebinds cover a matching
    bound, a sub-day bound excluding that row, and a NULL bound.
    Rove verifies runtime range endpoints around midnight and a
    single-column equality index probe that becomes empty between dates.
    On a timestamptz index, date and timestamp bounds resolve in the
    session TimeZone when the cursor opens. Paired checks cover index
    selection and rebinding the same wall time across a TimeZone change
    at a DST gap. A zoned bound on a local-time index uses the general
    comparison path because wall-clock conversion can be nonmonotone.
    The three direct datetime `in_range` overloads use the existing
    calendar arithmetic and expose the pinned support procedure identities.
    Paired checks cover month-end clamping, calendar days across a DST
    transition, elapsed hours, infinities, NULLs, and SQLSTATE 22013 and
    22008. Window RANGE offsets now resolve through the same B-tree
    type pairs. Paired Parse/Describe and repeated binary Binds infer
    integer offsets for integer keys and interval offsets for date
    keys, including NULL Binds for ranking functions whose frames
    do not affect the result. Paired parser errors cover absent or
    multiple sort keys, references to input columns directly and
    through correlated subqueries, aggregate calls inside offsets,
    and unsupported key and offset types. A ranking view recreated
    from `pg_get_viewdef` preserves its results on both engines.
    Aggregate RANGE frames evaluate offsets once and advance the
    two boundaries using the existing `in_range` support routines.
    Partitions use the query replay store and spill under work_mem.
    Frame transitions extend an existing prefix while the head is
    fixed and replay from a saved position when the head moves.
    Paired checks cover binary rebinds, bound errors, ascending and
    descending NULL ordering, date intervals, empty frames and peer
    ranking. A 2,000-row paired check at 64 KiB covers disk replay.
    Forty generated frame combinations also matched C. Twenty-four
    paired 20,000-row measurements cover a six-row moving sum and
    an unbounded-prefix sum at 64 KiB and 4 MiB. Moving-frame CPU
    was 57–70× C with 116–118 MiB allocated, and prefix CPU was
    32–40× with 55–57 MiB allocated. Peak RSS was 6.7–7.2× C.
    Moving RANGE frames now use inverse transitions for COUNT and
    integer SUM over columns or constants. The paired wire suite
    covers NULL eviction, disjoint frames, exact bigint sums, and
    fallback when another aggregate cannot remove inputs. At 20,000
    rows the six-row moving sum used 41% less CPU and about 44 MiB
    less allocation at both work_mem settings. It still used
    33.0–40.5× C CPU and 6.8–7.3× C peak RSS. Same-image holdouts
    at 64 KiB and 4 MiB cut CPU by 88–89% for a 64-row bigint SUM
    plus COUNT and left the append-only prefix within 4.3%.
    COUNT(*)-only RANGE frames derive their result from the frame
    bounds and skip aggregate replay. Stages without ranking functions
    skip rank state, and partition comparisons reuse the current key.
    In 48 alternating same-image measurements at 20,000 rows, moving
    COUNT(*) CPU fell 27–29% and allocated about 22 MiB less at both
    budgets. The partitioned COUNT(*) holdout fell 10–28%, moving SUM
    fell 3–7%, and prefix SUM was within 0.4%. Peak RSS changed by at
    most 0.61 MiB except for partitioned COUNT(*) at 4 MiB, which saved
    2.52 MiB. The paired wire suite covers empty COUNT(*) frames
    and stages shared with ranking functions.
    Moving small-integer SUM checks each addition for bigint
    overflow and wraps inverse subtraction like C. A seeded Rove
    test covers both signed limits and an intermediate overflow
    that would cancel by the end of the frame. The C int2 and int4
    transition functions confirmed the same forward and inverse
    behavior with seeded states. Bigint SUM retains exact arithmetic.
    Across 48 same-image measurements, moving SUM CPU rose 4.9%
    at 64 KiB and 1.9% at 4 MiB. Control medians moved from −6.4%
    to +4.0%, with no material allocation or peak RSS changes.
    RANGE replay uses bounded binary spill records and the existing
    general format for wide or unsupported values. The paired suite
    covers a spilled partition with narrow rows, 5,000-byte values,
    and disjoint frames that reposition the aggregate readers.
    A Rove check restores bookmarks from another reader on both
    sides of a multibyte text-fallback record.
    Across 48 alternating same-image measurements, the three
    unpartitioned workloads used 75–81% less CPU and allocated
    20–32 MiB less at 20,000 rows. The partitioned COUNT(*) workload
    used 69% less CPU when spilling at 64 KiB. Seven same-image
    pairs at 4 MiB measured 47.50 versus 48.24 ms for the in-memory
    partitioned workload, with flat allocation. A fresh comparison
    against C put moving SUM at 6.9–7.9× CPU and prefix SUM at
    8.4–9.7× CPU. Peak RSS remained 6.7–7.1× C.
    Replay append now copies buffered fields directly into the
    metadata record and writes already-spilled rows synchronously
    from their input values. Mutation-after-append tests verify
    the recorded row and presence remain owned in both file formats
    and in memory. In 48 same-image measurements across four RANGE
    workloads at 20,000 rows, CPU fell 1.7–15.9% and allocation fell
    0.9–3.4 MiB. The paired binary-wire suite, 88 hash-join
    differential cases, and focused recursive CTE and replay tests passed.
    Inverse transitions for other aggregate types and further
    RANGE-specific tuning remain open.
    Window frames from CURRENT ROW to CURRENT ROW now return the row
    under ROWS and its peer group under RANGE. Ranking continues across
    peer frames. Paired checks cover named windows, partitions, and
    RANGE without ordering, where the whole partition is one peer group.
    Both psql versions match all 45 operator and 21 support entries in
    the verbose datetime family listings. Both full paired client
    matrices passed 136 scenarios per engine.
    The network B-tree family exposes its five inet search members and
    three support routines. Paired checks cover exact comparator results
    for IPv4/IPv6 family order, full and partial bytes, prefix lengths,
    and binary Bind. Scalar inet columns use the C heap payload for
    family, prefix and address. Paired checks cover a stored default,
    IPv6 with a prefix, NULL, and binary UPDATE RETURNING. The inet
    opclass supports composite B-tree keys ordered by family, network
    prefix, and host address. Paired checks cover range results and
    unique enforcement. Both psql versions match the verbose network
    operator and support listings. Stored inet arrays reuse the
    PostgreSQL ArrayType payload and the scalar inet element encoding.
    Paired checks cover a default, binary writes and reads, negative
    lower bounds, NULL elements, and a subscript update.
    The array opclass also supports inet[] keys. Paired checks cover
    range results, lower-bound ordering, NULL elements, and composite
    unique enforcement.
    Both psql versions match verbose table and index inspection for inet
    and inet[] columns. The catalog displays stored network constants
    using PostgreSQL's postfix type syntax. Both full paired client
    matrices passed 140 scenarios per engine.
    Native host, family and masklen expose their C routine identities.
    Paired checks cover inferred inet parameters, binary Bind and
    results, mapped IPv6 hosts, and NULL propagation. The cast and
    wire-output checks preserve the difference in full-width prefixes.
    The exact text(inet) function uses PostgreSQL's native routine OID.
    For the tested untyped calls text(value) uses text coercion instead.
    Paired Parse and Bind cover explicit inet and inferred text OIDs.
    A visible stored text(text) overload wins for an explicitly typed
    input. Paired checks confirm that an untyped literal or omitted
    parameter OID instead selects the text coercion, which survives Bind.
    Netmask, hostmask and broadcast expose their native inet signatures.
    Paired checks cover zero and full prefixes, partial IPv4 and IPv6
    octets, NULL, and binary broadcast output with its original prefix.
    The native network_larger, network_smaller, min(inet), and max(inet)
    identities reuse the existing network comparison ordering. Paired
    checks cover mixed address families, prefix ordering, inferred binary
    arguments and results, NULL inputs, and regular and window aggregates.
    The native `hashinet` and `hashinetextended` identities use the C
    address payload and share the PostgreSQL octet hash with UUID.
    Paired checks cover IPv4 and IPv6, prefix changes, negative and
    high-word seeds, NULLs, and inferred binary Bind. A separate C
    differential matched the shared hash for byte lengths 0 through
    47 at three seeds. A little-endian Rove fixture retains C vectors
    for every tail length and two complete blocks. Strict compilation
    and the paired wire suite passed. Hash index access remains open.
    INET and UUID equijoins now use the general hash join, with the
    same content hashes and equality rules as ANALYZE. Compact replay
    copies UUID bytes, and general replay restores an owned, specialized
    INET address. Paired full joins verify both memory and disk builds,
    including NULL keys, mixed families and prefixes, and rows too
    wide for compact replay. Focused Rove checks cover hash equivalence
    after buffer reuse and truncated or invalid replay payloads.
    In 72 alternating 800-row-per-side measurements, admitting the
    two key types reduced warmed CPU by more than 99% compared with
    the previous nested-loop plans. The new joins measured 3.86× C
    CPU for INET and 2.89× for UUID at 4 MiB, and 9.96× and 6.39×
    respectively at 64 KiB. Allocation fell from 59–462 MiB to
    0.46–1.25 MiB. Integer and bigint kept the existing hash path.
    Separate fresh first-query runs measured 7.19–7.60× C peak RSS.
    Their 64 KiB joins used more CPU than the warmed samples.
    Strict compilation, the full paired hash-join suite, and the
    paired wire, defaults, CHECK and aggregate suite passed.
    Adding octet and accumulator types to the existing content hash
    reduced warmed CPU by 3.5% for spilled INET and 6.9–9.0% for
    UUID. Profiles then put compact encoding and buffered spill reads
    and writes among the largest remaining costs. Compact hash spills
    now copy spans through the existing I/O buffers. The bytes on disk
    and quota accounting are unchanged.
    In 168 alternating measurements with 3,600 rows per side,
    bulk copying cut 64 KiB CPU by 6.5% for INET and 12.5% for UUID,
    with flat allocation. The integer and bigint controls were within
    4.6% at both budgets. The warmed address joins still measured
    12.8–13.6× C CPU at 64 KiB and 4.2–5.0× at 4 MiB.
    At 64 KiB, warmed peak RSS was 119.6–120.1 MiB for Lisp and
    19.2–21.8 MiB for C. Strict compilation, focused Rove boundary
    tests, the paired hash-join suite and the paired wire suite passed.
    Single-key UUID and INET hash records with one source identity and
    no datum origins now use direct binary layouts. The existing
    compact and general formats handle other rows. A focused Rove
    check covers exact tags and lengths, an I/O buffer crossing,
    prefix and host-bit preservation, unsigned source identity, and
    a truncated source field.
    In another 168 alternating measurements at 3,600 rows per side,
    the direct layout reduced warmed 64 KiB CPU by 22.3% for INET
    and 18.1% for UUID, with flat allocation. The integer holdouts
    were within 2.4% at both budgets. The warmed address joins used
    10.4–11.1× C CPU and 5.4–6.1× C peak RSS at 64 KiB.
    Strict compilation, focused Rove tests, the paired hash-join
    suite, and the paired wire suite passed.
    The direct INET writer now checks the address vector before
    emitting a tag. Adjustable octet vectors use the existing compact
    format. The Rove regression checks the compact tag, host bits,
    prefix, source identity and end of stream. It reproduced a type
    error before the guard and passed alongside the direct-tag test.
    In 120 alternating measurements at 3,600 rows per side, 64 KiB
    INET and UUID CPU stayed within 0.3% of the prior image, with
    flat allocation and peak RSS. The 4 MiB INET and UUID cases
    measured 4.2% and 7.5% higher CPU in the same run. At 64 KiB,
    INET and UUID used 10.51× and 9.18× C CPU.
    Strict compilation, 88 paired join cases and the full paired
    extended-wire suite passed. A fresh CPU profile at 64 KiB
    across INET, UUID, int4 and int8 collected 376–517 samples per
    case. Replay readers accounted for 19–22% inclusive, spool
    append for 25–27%, and open plus unlink for 10–13% self.
    Spilled joins now emit unmatched probe rows during the first
    pass when the initial build load admits the sealed partition's
    entire row count. The executor checks the residual predicate
    before classifying a row, emits unmatched build rows at block
    end, and keeps the match map for partitions with multiple
    build blocks. This follows the probe and build fill order in
    C's hash join executor. The focused Rove case forces two
    single-block spill batches and checks the result multiset and
    that positive spill read and write byte counts are equal.
    In 168 alternating measurements at 3,600 rows per side, the
    64 KiB INET, UUID, int4 and int8 joins used 5.5–8.9% less CPU
    and 12.1–12.6% less allocation than the control image. Process
    read bytes fell about 20%, writes stayed identical, and peak
    RSS fell 1.5–1.7%. The 4 MiB holdouts changed by −1.7% to
    +2.9% CPU. The four 64 KiB cases still used 7.26–9.72× C CPU
    and 4.44–5.26× C peak RSS.
    EXPLAIN confirmed 20% fewer native spill bytes read in all four
    64 KiB cases, with equal reads and writes in the candidate.
    Spill writes, peak temporary bytes, build block and batch
    counts, and candidate counts matched the control. Neither
    image spilled at 4 MiB.
    Strict compilation, focused spill and skew regressions, 88
    paired join cases, and the full extended-wire suite passed.
    C's default hash memory multiplier is 2. A 112-run comparison
    also measured C at multiplier 1 and Lisp at 128 KiB to compare
    equal nominal hash budgets. C selected four batches at 64 KiB
    and two at 128 KiB. Lisp selected 32 and 16 build blocks
    respectively and wrote the same spill bytes at both budgets.
    At equal nominal 64 KiB the four Lisp cases used 6.79–8.94×
    C CPU, and at 128 KiB they used 6.71–8.99×.
    The planner now passes its estimated build bytes to the
    executor. The executor can start with up to 32 power-of-two
    partitions, bounded by the reserve for concurrently open
    writers. Build writers seal before probe writers open, and
    recursive repartitioning still handles skew and estimate misses.
    The first version reserved more initial writer memory for
    wider fanout, so a stale estimate could lower the in-memory cutoff.
    Deleting all but 180 rows per side after ANALYZE reproduced
    this tradeoff. At 64 KiB the control stayed in memory and the
    candidate spilled 3,240 bytes, with identical join results.
    In 168 alternating measurements with 3,600 rows per side,
    all four 64 KiB joins used 32 initial batches and avoided the
    second partition write. EXPLAIN showed half the spill bytes
    read and written, with 1,800 candidates and 32 build blocks
    in each case. CPU fell 23–31% and allocation fell 33–34%.
    The 4 MiB holdouts stayed within 0.9% CPU. Peak RSS increased
    1.3–3.1% at 64 KiB. The four 64 KiB cases still used 5.64–7.30×
    C CPU and 4.56–5.37× C peak RSS at matching work_mem settings.
    Another 42 measurements used 127-byte ASCII keys. At 64 KiB,
    CPU fell 32.1%, allocation fell 34.3%, and process spill I/O
    roughly halved. The 4 MiB ASCII control rose 2.6% in CPU.
    Strict compilation, seven Rove tests, 88 differential join
    cases, and the full extended-wire suite passed. The skewed
    fixture checks cancellation during repartition and confirms
    that a hard quota avoids the extra partition writes.
    A fresh 64 KiB profile collected 243–351 CPU samples per
    address or integer case. Replay readers accounted for 13–15%
    inclusive, spool append for 23–28%, and open plus unlink for
    11–17% self.
    The executor now chooses spill fanout after actual build overflow.
    A wider spill drains retained build rows in descending partition
    charge order before consuming more input. It reuses the bucket
    list cells and releases the initial table. The shrinking row
    charge leaves room for each writer while preserving the original
    in-memory cutoff and avoiding an intermediate spill. The stale
    180-row case returned to a single in-memory block with no
    spill writes and identical results.
    In a repeat of 210 alternating measurements with 16 queries
    per sample, the 64 KiB INET, UUID, int4, int8 and ASCII127
    cases stayed within 1.7% CPU and 1.0% allocation of the prior
    wide-fanout image. Process read and write bytes were identical
    on all five cases. The 4 MiB controls changed by −4.1% to
    −0.2% CPU. The 64 KiB cases used 6.81–9.28× C CPU in this
    repeated-query run.
    Strict compilation, eight focused Rove tests, the 88 paired
    join cases, and the extended-wire suite passed.
    A follow-up tried carrying the initial build's hash and charge
    summaries into the wider drain to avoid recomputing them per row.
    In 210 alternating measurements the 64 KiB cases changed by
    −0.2% to +1.3% CPU with flat allocation and equal spill I/O.
    Measured peak RSS rose 0.5–5.1%. The trial was reverted after
    strict compilation, focused Rove checks and paired joins passed.
    Other operator families remain open.
- [x] Qualify named and unnamed statements and portals, bounded Execute,
  Describe, Close, Flush and Sync. Check ReadyForQuery status, aborted
  pipelines, cancel, disconnect and resource cleanup.
  The paired raw-wire fixture checks named portal Flush, two bounded pulls,
  Close and the ReadyForQuery states after Sync. It verifies unnamed portal
  replacement, per-Bind result formats, cleanup at Sync, and invalidation
  of the unnamed statement by simple Query. The pinned psycopg 3
  pipeline verifies that queued work after an error is skipped and that
  rollback restores the connection for reuse.
  The paired fixture sends a CancelRequest during a blocked portal Execute
  and verifies SQLSTATE 57014, aborted ReadyForQuery, and portal removal.
  It also disconnects a suspended RETURNING portal and verifies rollback
  and release of the inserted keys. The Lisp portal lifecycle fixture
  checks retained snapshot and spill-file cleanup.
- [x] Support version-specific psql table and database inspection with real
  catalog rows and functions. Add binary codecs required by the admitted types.
  The pinned-client qualification ran 110 psql scenarios per engine
  and client, including table descriptions and direct database
  catalog queries. All 110 passed with psql 20devel. With psql 16.15,
  103 passed and seven used matching C diagnostics for removed
  catalog columns. Reports are under
  `/var/tmp/pg-lisp-p13-shdescription-final.iRCiAF/`.
  A paired binary audit enumerated all 84 expression type OIDs
  from the active Lisp registry. Seventy-eight wrote identical
  binary results and rebound those bytes identically. Record and
  record-array output also matched. The paired wire suite separately
  checks the C receiver restrictions for anonymous records, scalar and
  array ACLs, the void codec, and pg_node_tree input and output.
  Audit evidence is under `/var/tmp/pg-lisp-p13-codec-audit.2LYrOP/`.
  `pg_type` exposes `typcategory` and `typispreferred` at C's
  physical attribute numbers. A paired probe matched both fields
  for all 95 admitted type OIDs, including the pseudo category of
  record arrays. The wire fixture checks binary category and flag
  values as well as inference and repeated Bind with the preferred
  bit varying overload. Verbose type inspection of bit, bit varying,
  inet, integer, record, and text matched byte for byte with psql
  16.15 and 20devel. Both client matrices passed 181 scenarios per
  engine. Strict compilation, five focused Rove tests, the
  transactional catalog suite, and paired extended protocol and SQL
  checks passed.
  `pg_language` projects language handlers and validators with descriptions
  and matching `pg_proc` signatures. PL/pgSQL callback OIDs are reserved
  locally. The paired `\dL` and `\dLS` outputs match C with psql 16 and
  20devel. The prepared binary probe checks all six callback signatures.
  The nullable `pg_language.lanacl` column uses C's `aclitem[]` type.
  Both psql versions match `\dL+` and `\dLS+` for built-in languages.
  The wire probe checks the ACL type OID, NULL binary results, and
  SQLSTATE 42883 on a non-NULL binary array. Trusted-language GRANT and
  REVOKE use the per-database catalog transaction, and the six
  `has_language_privilege` signatures read its transaction-visible ACL.
  A paired test checks savepoint rollback, grant options, inherited usage,
  binary diagnostics, and recovery after an immediate restart. The
  grant path supports `GRANTED BY` with role names and SQL identity
  keywords. Grantees accept the same identity keywords.
  Dependent revocation applies the requested CASCADE or RESTRICT policy
  and preserves grants backed by an alternate grant option. A LOGIN
  role with an effective grant option in the requested database can
  execute language ACL changes and savepoint controls through the scoped
  SQL path. The executor selects the current role or the nearest
  inherited role with a grant option when no grantor is named. The
  paired trust-authenticated wire fixture checks simple GRANT, extended
  REVOKE, and savepoints under an ordinary login. An extended command
  prepared before revocation fails when executed after losing the final
  grant option. The SCRAM wire fixture verifies login before and after
  a committed grant option and its revocation, with file reads denied.
  Language ACL changes under pg-lisp's logical DDL capture extension
  remain open. C PostgreSQL logical replication excludes DDL.
  The database, tablespace, type, schema, and routine ACL columns now
  also describe `aclitem[]` (OID 1034). Built-in schema ACLs and
  restricted function grants retain their existing canonical text
  rendering. The prepared probe covers binary NULLs, the canonical
  text, and the same 42883 diagnostic as C for non-NULL arrays.
  The psql 16 verbose schema listings both match byte for byte.
  All four `pg_read_binary_file` overloads expose their C OIDs,
  signatures, descriptions, and per-signature ACLs. The two- and
  three-argument variants use the existing rewind file scope and
  enforce their own EXECUTE grants. Native rewind admission uses
  the four grants required by the client. Reads of permitted files
  under child directories resolve against the held child descriptor.
  A Rove test checks every binary file overload against every read
  grant. Paired checks cover range reads, NULL, a missing path and an
  invalid length, together with grant and rollback visibility.
  The full paired binary, defaults and aggregate suite passed.
  `\df+ pg_catalog.pg_read_binary_file` matched both servers in
  psql 16 and 20devel.
  `pg_stat_file` now uses the same held descriptors for authorized
  child files. The paired fixture checks `global/pg_control` and
  NULL for an absent `base/` leaf with `missing_ok`.
  Scalar `aclitem` accepts text Bind, casts and typed literals.
  The input binds grantee and grantor OIDs and renders canonical
  privilege order. The paired fixture covers quoted Unicode names,
  PUBLIC, the default grantor and malformed input. A Rove check
  verifies that output follows a new name for the same role OID
  and falls back to the numeric OID when the role is absent.
  Strict compilation and the full paired binary, defaults and
  aggregate suite passed.
  Binary scalar input raises 42883 at Bind for NULL and non-NULL.
  Text `aclitem[]` Bind uses the scalar parser for each element
  and preserves lower bounds, NULL members and multidimensional
  shape. Binary Bind accepts a whole-array NULL. For a non-NULL
  array, it validates the header before returning 42883 for the
  missing element receiver. Paired checks cover zero dimensions,
  an all-NULL array, mismatched element OIDs and truncated bounds.
  `aclexplode` streams one record per privilege with C's order,
  grantability, PUBLIC identity, and catalog signature. Paired
  queries expand explicit arrays and the catalog ACL of the
  `public` namespace, check binary records and reject invalid
  dimensions and NULL members. A Rove check verifies that a
  suspended iterator retains the role identities of catalog ACLs.
  `acldefault` supplies the built-in PUBLIC and owner masks for all
  13 C object abbreviations, independently of configurable default
  grants. It keeps C's one-dimensional empty column ACL, so it
  composes with `aclexplode`. Paired checks cover the masks,
  catalog identity, NULL, unknown owner OIDs and octal diagnostics.
  Strict compilation and the full paired binary, defaults and
  aggregate suite passed.
  `makeaclitem` constructs a scalar ACL from role OIDs, privileges,
  and a grantable flag. It uses the same canonical bit order as ACL
  input, output and expansion. Paired checks cover `TEMP`, mixed
  case, duplicate privileges, unknown OIDs, and invalid privilege
  names, as well as text Bind and composition with `aclexplode`.
  Strict compilation and the full paired binary, defaults and
  aggregate suite passed.
  ACL equality compares grantee, grantor, privilege bits, and grant
  options for constructed values and catalog ACL entries. The
  `aclitemeq` function and `=` operator use PostgreSQL's OIDs 1062
  and 974. The paired fixture includes NULL, IN, ANY, array equality,
  and errors for unsupported scalar and array operators. The Lisp
  hash join still uses its existing list of supported key types.
  `hash_aclitem` and `hash_aclitem_extended` expose C's signed
  32-bit and 64-bit results. The paired fixture checks NULL, OID
  overflow, grant options, zero and nonzero seeds, and catalog ACLs.
  `aclcontains` and `aclitem[] @> aclitem` require one entry with the
  same grantee and grantor and all requested privileges and grant options.
  Array-to-array containment still uses element equality. The paired
  fixture covers both operator forms, catalog ACLs, inferred Bind types,
  and PostgreSQL's shape and NULL-member diagnostics.
  The legacy ACL mutation operators and routines retain their C catalog
  signatures and descriptions. Strict NULL inputs return NULL. Non-NULL
  calls raise C's feature-not-supported diagnostics.
  The polymorphic `arrayoverlap`, `arraycontains` and `arraycontained`
  functions share the existing generic array operator implementation.
  The catalog exposes the C operator and routine OIDs, commutators,
  descriptions, and selectivity procedure references. Paired checks cover
  literal coercion, NULL members, multidimensional arrays, ACL arrays,
  mixed element types and element types without equality.
  A binary scalar result describes as OID 1033 before Execute.
  The first row raises 42883
  even when its ACL is NULL. An empty result completes normally.
  Binary records skip
  the sender lookup for NULL ACL members and report 42883 for
  non-NULL ACL members, as on C.
  The full binary inventory checks the three virtual PL/pgSQL
  callbacks by signature. It still compares the remaining fields,
  with a NULL module path for Lisp's built-in runtime and
  `$libdir/plpgsql` for the C extension.
  The expanded psql 20devel client matrix passed all 179 scenarios on both servers.
  The UTF-8 builtin collation `ucs_basic` exposes its C catalog metadata
  and uses the existing code-point ordering and ASCII case mapping.
  Paired driver checks cover qualified ordering and collation display.
  The registered collation expression type and array now round-trip
  through text and binary Bind. `to_regcollation(text)` softens malformed
  identifiers and misses, and retains hard qualification errors.
  The input clips name components at the UTF-8 identifier byte limit.
  All seven cast rows and both type OIDs match C. The integer conversion
  functions also complete the function-backed cast rows for OID and
  the other admitted registered aliases. The paired comparison matched
  all 121 projected cast rows. Both psql versions render the verbose
  lookup and cast listings byte for byte. Scalar and array columns
  now retain unsigned OIDs in heap storage. Scalar keys use the
  existing `oid_ops` B-tree encoding. The paired checks cover text
  COPY, prepared binary INSERT, RETURNING and reads, named and numeric
  OIDs through the unsigned maximum, and NULL array elements. Both
  psql versions match verbose table inspection, including typed
  defaults, and both drivers recover the stored defaults after an
  immediate restart.
  Storage DDL reuses the qualified cast-type parser for schema and
  database qualification and checks the resolved type against the
  heap layouts. Paired CREATE and ALTER checks distinguish missing
  schemas, absent types in existing schemas, and cross-database
  references. Scalar OID columns reuse the existing unsigned heap
  encoding and preserve an added default of 4,294,967,295.
  Stored `oid[]` columns retain unsigned elements and array bounds.
  The paired binary fixture compares a value synthesized for an old
  row by ADD COLUMN with the same value physically stored by INSERT.
  A paired text COPY probe round-tripped 700 elements via EXTERNAL
  storage, and the reconnect fixture also checks the array default
  after immediate restart. Both psql versions display the typed
  array default.
  Functional casts now consult the catalog's binary cast entries after
  exact-signature lookup and before implicit overload resolution.
  The paired wire checks distinguish OID text input and int4 relabeling
  from the range-checked bigint function. Prepared `oid($1)` infers
  bigint and returns binary OID. Untyped `int8($1)` remains ambiguous
  on both engines.
  Functional casts also use the registered OID alias type inventory.
  The paired wire suite exercises all seven aliases, including text
  I/O, binary relabels, and a prepared binary `regcollation` result.
  Calls with no candidates retain unresolved argument types in their
  undefined-function diagnostic. A bare parameter in an unavailable
  call therefore reports 42883, as in C.
  Functional casts cover varchar, bit, varbit, bytea literal input
  and oid8. The parser distinguishes bare BIT and VARCHAR type
  literals with a length modifier from quoted and qualified calls.
  Paired wire checks cover literal lengths, relabeling, and prepared
  varchar and oid8 parameters. The `oid8(oid)` function and integer
  cast rows complete the OID8 cast listing. Both psql versions match
  C byte for byte, and all 124 projected cast rows match the C catalog.
  The shared cast registry also exposes bytea conversion functions
  for all three integer widths and UUID, in both directions. The
  paired wire checks preserve two's-complement bytes, short-input
  zero extension, UUID byte order, and ambiguity for `bytea($1)`.
  Typed bytea literals share the existing input codec and produce
  the same integer overflow and UUID length errors as C.
  All 132 projected cast rows match C. The eight conversion rows in
  both psql bytea listings match, while C also lists three casts
  from statistics types that Lisp does not expose.
  Four callable casts connect `name`, text and varchar. Their
  prepared binary checks cover UTF-8 identifier clipping and inferred
  `name` input. Functional string casts also use the existing output
  codecs for typed arguments, including numeric and bytea values.
  All 136 projected cast rows match C. Both psql name listings agree
  on the admitted rows. Casts involving fixed-width character remain
  outside the supported types.
  The psql 20devel `\dO+ pg_catalog.ucs_basic` output matches byte for byte.
  The `pg_cast` projection exposes 39 bootstrap rows with supported
  types and cast procedures, including binary, function, and I/O
  methods. All projected rows matched the pinned C catalog. Both psql
  versions render `\dC json` byte for byte. Listings that include
  unavailable types or cast procedures still show fewer rows than C.
  Five more cast rows cover integer/boolean, boolean/text and
  varchar, and JSONB/boolean. They resolve to four canonical native
  procedures. The paired fixture checks their leakproof flags, binary
  results, SQL and JSON nulls, and the four JSONB input-kind errors.
  A functional boolean cast applies literal coercion before implicit
  overload selection. Untyped parameters retain the normal overload
  rules. Both psql versions match verbose inspection of the integer
  to boolean procedure. The fixed-width character cast is still absent.
  The six JSONB numeric casts and the 30 distinct numeric-width casts
  bring the projection to 80 rows. All 80 matched the pinned C catalog.
  The numeric-width registry supplies both procedure metadata and
  cast rows from one source. The paired fixture checks binary result
  OIDs, numeric and float rounding, JSON nulls, range errors, and
  JSONB diagnostics by input kind. Untyped parameters to the seven
  cast functions report SQLSTATE 42725 with the qualified function
  name on both engines. Both psql versions match `\dC+ jsonb`.
  The 13 casts between distinct temporal types bring the projection
  to 93 rows. The paired checks cover summer and winter offsets,
  interval time-of-day wrapping, assignment conversion, and the
  different timestamp and interval infinity cases. Reusing the same
  prepared call after a TimeZone change uses the new zone. Both psql
  versions match verbose description of `timetz(timestamptz)`.
  Prepare/Describe inferred the same input and result OIDs for
  `date`, `timetz`, `timestamp`, and `interval` calls with an omitted
  parameter type. The `time` and `timestamptz` calls were ambiguous
  on both engines.
  `SET LOCAL TIME ZONE` and `set_config('TimeZone', value, true)` use
  the transaction setting stack. The paired driver checks
  ParameterStatus through savepoint rollback, RESET, commit, and
  transaction abort, as well as warning 25P01 and no change outside a
  transaction block. Prepared temporal casts observe the local zone.
  Savepoint rollback restores all six settings supported by the
  transaction setting stack. Restoring `application_name` republishes
  backend activity, and restoring `temp_file_limit` updates the live
  spill quota. The paired client fixture checks both prepared and simple
  setting commands and observes activity from a separate session.
  The psql 16.15 and 20devel matrices each passed 157 scenarios per engine.
  The compact savepoint snapshot stores the six values, sources, and
  LOCAL markers in one vector and preserves absent entries separately
  from explicit NILs. It retains its original key layout and restores
  older list snapshots held by idle transactions across a live reload.
  Three rotated samples of 20,000 PL/pgSQL
  EXCEPTION calls measured 32.4, 47.9, and 28.1 MB allocated for the
  two-setting list baseline, six-setting lists, and six-setting vector.
  Median CPU was 34.2, 43.0, and 40.2 ms, and peak RSS was 101,268,
  102,304, and 101,716 KiB. The PL/pgSQL branch and SQL int4/int8 holdouts
  stayed within 4% of baseline CPU and within 1% of baseline peak RSS
  and allocations with the vector. EXCEPTION CPU remains above baseline.
  C `NewGUCNestLevel` increments a counter and `push_old_value` saves
  state on mutation, avoiding eager setting capture in read-only
  subtransactions.
  Lisp likewise defers the vector until a setting first changes.
  Nested pending savepoints share that immutable snapshot, while
  checkpoints created after a change capture the new values. The paired
  fixture exercises rollback of an ordinary setting assignment inside
  a PL/pgSQL EXCEPTION block and rollback of its local setting outside
  the block. Three rotated samples of the same EXCEPTION holdout moved
  from 40.2 to 30.9 ms CPU, 28.1 to 24.6 MB allocated, and 101,764 to
  101,060 KiB peak RSS with deferred capture. The branch and int8
  holdouts stayed within 3% of the eager six-setting vector CPU. In a
  separate nine-pair run against the original two-setting baseline,
  int4 CPU was 4.45 versus 4.92 ms and int8 was 5.78 versus 5.85 ms.
  Those scalar holdouts retained their earlier allocation and RSS
  levels. The source of the int4 CPU difference remains open.
  At 100,000 rows, three rotated samples of the two-setting, eager
  six-setting, and deferred six-setting images measured 17.4, 17.2,
  and 19.7 ms for SQL int4 addition and 18.7, 18.7, and 21.2 ms for
  SQL int4 negation. Int8 negation and ASCII varchar(127) set routines
  stayed within 2%. Four further pairs measured 17.3 versus 19.8 ms
  for the int4 routine and 14.8 versus 14.6 ms for the equivalent
  direct SQL expression. Direct int4 negation also held steady,
  narrowing the difference to routine execution on these images.
  In a separate three-pair comparison with C at 100,000 rows, current
  CPU ratios were 4.38× for int4, 5.24× for int8, and 3.30× for the
  ASCII set routine. Peak RSS ratios were 4.40×, 4.38×, and 3.14×.
  The compiled scalar SQL evaluator now uses the binary operator's
  existing width check when its integer result type matches the
  declared return type. Assignment casts still apply when types
  differ. The paired binary fixture covers int2, int4, and int8
  boundary values, SQL NULL, and overflow in both directions. Five
  alternating 100,000-row samples improved median int4 and int8
  addition CPU by 13.5% and 8.3%, and negation by 11.7% and 7.7%.
  ASCII varchar(127) set CPU changed by 0.7% and allocations were
  steady throughout. The trial image started measurement with roughly
  2.4 MiB more resident memory for all cases. Peak growth during each
  integer measurement was unchanged at 260 KiB.
  The new image's three-pair comparison with C measured 3.78×, 4.65×,
  and 3.27× CPU for int4, int8, and the ASCII set routine respectively.
  Peak RSS ratios were 4.49×, 4.43×, and 3.22×. Both psql matrices
  passed 158 scenarios per engine.
  Compiled SQL integer operators now resolve once when building the
  evaluator. Ordinary execution shares operand checks and operator
  resolution, including division and remainder errors. In five
  alternating 100,000-row samples, int4 and int8 addition improved
  another 4.7% and 3.5%, and negation improved 6.4% and 5.3%.
  Direct int4/int8 arithmetic and the ASCII varchar(127) set holdout
  stayed within 3% of prior CPU, and allocation and peak RSS changed
  by less than 1% in all seven cases.
  Three paired C samples measured 3.66×, 4.55×, and 3.24× CPU and
  4.52×, 4.49×, and 3.25× peak RSS for int4, int8 and the ASCII set
  routine. Both client matrices passed 158 scenarios per engine.
  Expression indexes use the cast registry for volatility and
  function-backed column names. The paired wire suite verifies that
  `interval::time` is accepted with column name `time_span` and that
  `timestamptz::timetz` reports 42P17. The direct callable forms
  produce the same accept/reject outcomes.
  The read-only `pg_description` catalog projects the existing bootstrap
  descriptions for procedures, operators, types, namespaces and collations.
  All 831 projected rows matched the pinned C catalog by object and class
  OID, subobject number and description, with no duplicate keys.
  The projected catalog base relations expose `tableoid` without adding
  it to star expansion. Binary results report the relation OID, signed
  attribute number −6, and type OID 26. Paired checks cover outer-join
  null extension, lexical scope, grouping, ambiguous names, and a view
  recreated from its deparsed definition. Both psql versions render
  `\dC+ json` byte for byte.
  The native to_regnamespace routine uses OID 4086 and the normal
  regnamespace input rules. Paired checks cover quoted names, missing
  and malformed names, numeric OIDs, inferred text and binary results.
  The native to_regtype routine uses OID 3493. Paired checks cover
  built-in aliases, qualified names, typmods, array bounds and binary
  OID results. It distinguishes syntactically valid unknown generic
  types from malformed arguments and preserves hard typmod errors.
  CHAR VARYING and the national varying-character spellings resolve to
  varchar through the same parser. The fixture verifies a stored routine
  signature using the national alias with a length modifier.
  The native to_regoperator routine uses OID 3476 and shares signature
  framing with regprocedure. Paired checks cover catalogued comparisons,
  numeric OIDs, inferred text, binary results and the distinction between
  soft signature errors and hard argument-type syntax errors. The same
  fixture covers quoted operator names with and without schema
  qualification and valid references to missing pseudo-type arrays.
  Lookup coverage follows the admitted pg_operator entries.
  The seven unary-minus signatures now expose their canonical
  pg_operator and pg_proc OIDs. The paired fixture resolves them
  through to_regoperator, verifies the catalog join and signature
  display, and calls the implementation functions directly. The
  operator and functions share the existing checked negation logic.
  The same catalog table covers the six absolute-value signatures and
  the two double-precision root operators. Their catalog rows reuse the
  identities of the existing procedure implementations.
  Unary plus and bitwise complement also expose their canonical
  signatures for the currently supported operand types. The paired
  fixture checks the catalog joins and invokes the unary-plus routines
  and bit-string complement directly.
  Expression indexes preserve unary plus in the analyzed expression.
  The paired fixture checks full index definitions for all supported
  prefix operator spellings, key-only output for unary plus, and an
  insert and lookup through the resulting expressions.
  Prefix numeric operations retain the numeric type and value scale
  while dropping the operand's typmod. The paired view test checks
  both pg_attribute metadata and returned values.
  The `pg_proc.prosupport` column uses PostgreSQL's regproc type and
  attribute number. Paired C and Lisp queries matched the support OIDs,
  names, and signatures for count, the admitted ranking functions,
  unnest, and the admitted generate_series overloads. They also checked
  the zero support OID for an ordinary native routine and a stored SQL
  function. The psql matrix compares the query output byte for byte.
  Paired DROP FUNCTION checks with and without a signature returned
  the same 2BP01 diagnostic for a pinned support routine.
  Index and key-constraint display uses PostgreSQL's minimal identifier
  quoting. Paired checks require exact definitions for ordinary keys and
  for identifiers with reserved words and embedded quotes. Bootstrap
  replay keeps its quoted identifiers and typed constants. Partial-index
  predicate display uses minimal quoting and natural nonnegative integer
  literals. Paired checks cover pretty and ordinary catalog output,
  column rename and rollback, and a byte-exact psql listing for the
  integer-comparison fixture. Literal text in index predicates uses
  PostgreSQL's postfix type label, including apostrophe escaping in both
  display modes. Paired numeric-predicate checks cover negative integer
  and bigint type labels and a naturally typed decimal literal.
  Function names, named arguments and record fields use
  minimal quoting in display expressions. Function-call index
  keys omit unnecessary parentheses. Paired checks cover a reserved
  column in a function-call key and predicate, and a pretty arithmetic key.
  Paired checks cover explicit casts of a column and an arithmetic expression,
  including the different parentheses in ordinary and pretty index definitions
  and when either operand of a partial-index comparison is cast.
  The fixture also compares casts of function-like operands, concatenation
  and unary minus, and chained casts in ordinary and pretty index definitions.
  Index cast display uses PostgreSQL's type spellings, checked for
  character varying with and without a length modifier.
  B-tree expression keys of type name use pg_catalog.name_ops. Paired
  checks verify its cstring storage metadata in pg_opclass and
  pg_attribute, expression collation, byte order, NULL, and a uniqueness
  conflict after name truncation. The pg_attribute projection derives
  attlen from type metadata, including the storage override for name_ops.
  The pg_index projection preserves the index keys' collation OIDs.
  Paired checks cover inherited default and explicit POSIX collations.
  Pg-lisp uses a fixed C database locale and admits only the default,
  C, and POSIX collations for expressions.
  New indexes retain their definition-time column names in the catalog.
  Paired checks cover ordinary and expression keys, function-backed
  casts, type modifiers, UTF-8 clipping before collision suffixes, and
  a source-column rename. A crash restart preserved
  the original names and both psql versions rendered the renamed
  expression index byte for byte. The Rove catalog round-trip checks
  snapshot ownership and accepts older indexes without saved names.
  Logical bootstrap still reconstructs names from CREATE INDEX SQL.
  Its validated envelope has no index attribute-name field, so a
  subscriber can derive different names after a source-column rename.
  Scalar name columns use the 64-byte, zero-padded heap representation.
  Paired checks cover quoted, unquoted and qualified declarations,
  defaults, NULL and empty values, UTF-8 clipping in text Bind,
  oversized binary Bind rejection, catalog width and collation, and
  unique B-tree keys. Both psql versions match verbose table inspection
  after immediate restart. Stored name arrays use the same fixed-width
  element codec with the array null bitmap. The paired wire check covers
  empty and NULL arrays, a negative lower bound, NULL and empty elements,
  exact binary payloads, and an aligned trailing bigint. An immediate
  restart preserved a 120-element array and the typed default, and
  both psql versions matched verbose table inspection.
  Pretty index keys follow C's precedence and associativity rules for
  nested arithmetic using +, -, *, /, and %.
  Pretty predicates also apply C's grouping rules for nested AND, OR,
  NOT, ordinary comparisons, and null tests in the paired fixture.
  Ordinary display also follows the C parser's left-associative
  flattening of Boolean chains while preserving explicit right groups.
  Quantified predicates display typed array literals in ANY and ALL,
  including arrays whose type is inferred from the comparison.
  Searched CASE at the root of an index key or partial-index predicate
  uses PostgreSQL's multiline display. The paired fixture checks ordinary,
  pretty, and key-only output. Simple CASE uses the same display rules.
  CASE under a Boolean operator uses the same renderer. The paired
  fixture verifies both ordinary and pretty predicates without trailing
  spaces before the CASE line.
  The paired key fixture also checks nested CASE in WHEN, THEN, and ELSE,
  including indentation and the comparison parentheses in both modes.
  The fixture also compares ordinary and pretty pg_get_expr output for
  cast comparisons and searched CASE predicates.
  The expression-index validator walks its input, comparison, and result
  expressions, and the paired fixture verifies its unique key across index
  creation and subsequent inserts. The fixture also expects 42P17 when a
  volatile function occurs in the CASE input, WHEN, THEN, or ELSE expression.
  Fixed native index calls use the cooked operand types to determine
  search-path qualification for display. A paired test changes whether
  a stored lower(text) overload hides the native index binding.
  The check covers indexes created with qualified and unqualified calls.
  An earlier lower(integer) overload leaves the native text call unqualified.
  More complex expression formatting and qualification for stored,
  variadic, or named calls remain open.
  The activity view exposes the captured TCP address and port as
  `client_addr` (`inet`) and `client_port` (`integer`). The paired
  extended-query fixture checks the current connection against its
  socket, including byte-exact binary IPv4 and port output. Rove checks
  the IPv6 host encoding and confirms that another unprivileged user
  sees NULL for both fields. The direct activity function also masks
  the address for another unprivileged user. Binary inet Bind now
  preserves IPv4 and IPv6 host bits and prefix lengths. Paired checks
  cover mixed text and binary output, malformed headers, truncated
  and trailing data, and reuse after a Bind error. Paired text Bind and
  literal checks cover abbreviated IPv4, compressed IPv6, embedded IPv4
  tails, prefix preservation, text casts, and invalid input SQLSTATEs.
  The view includes `leader_pid` and `client_hostname` in their C catalog
  positions. Paired checks verify all 22 attribute names, types and
  positions, plus NULL values for the two fields on ordinary serial
  connections with the default hostname settings. With `log_hostname`
  on, the connection thread resolves its peer before taking startup
  admission and exposes the stored name only to viewers allowed to see
  the address. The owned client matrix reloads the setting on and off,
  checks lookup on new connections and verifies that established
  connections retain their captured names or NULLs. Both engines return
  the same loopback hostname. With this case, all 94 scenarios passed
  on each engine using psql 16.15 and 20devel. Rove checks that another
  role cannot see the hostname.
  The activity view and direct function share an inherited-role
  visibility check. Membership in the target role or in
  `pg_read_all_stats` grants access through INHERIT edges, including
  `pg_monitor`'s bootstrap grant. SET-only grants leave protected
  fields masked. The C wire probe checks those transitions and
  revocation. Lisp's activity snapshot test checks both projections,
  including masking of the backend type. The statement-statistics
  fixture verifies SET-only, inherited, and revoked grants from the
  live role catalog. The stock-launcher client matrices with psql
  16.15 and 20devel each passed 181 scenarios per engine.
  Parallel-worker leader attribution
  remains open.
  The activity view records `backend_start` once per frontend connection
  and applies the same visibility rule as the peer fields. A paired
  binary check verifies that it stays fixed across statements and
  precedes the query start.
  The view also exposes `datid` from the catalog identity selected
  during startup. The paired fixture joins it to `pg_database` for
  an SQL session and verifies NULL `datid` and `datname` for a physical
  WAL sender. Before database selection, an admitted backend reports
  `starting` with NULL database fields. Its state and state-change
  timestamp switch to idle before the first ReadyForQuery. Rove checks
  the transition and the paired wire fixture checks the idle state.
  The view projects `backend_xid` from the backend's active top-level
  transaction registration. Paired checks cover a read-only transaction,
  binary XID output after a write, savepoint rollback, and clearing the
  field after commit or rollback. The row fixture covers cross-epoch
  truncation and visibility to another unprivileged user.
  `backend_xmin` reports the oldest registered snapshot horizon for
  each backend. The view captures the horizon while XID ownership
  is stable. Paired checks cover a repeatable-read transaction,
  binary output, and a suspended portal whose close releases the
  horizon. Rove checks selection of the oldest full XID across epochs.
  Binary Bind and DataRow support signed smallint, integer, and bigint.
  The pinned psycopg 3 fixture verifies the integer limits and repeated
  prepared execution with binary formats.
  Binary real and double precision preserve IEEE payloads. Paired raw-wire
  tests check signed zero, subnormals, infinity, NaN payloads, SQL NULL,
  and rejection of short or oversized Bind fields.
  The paired wire suite also covers binary date, time with and without time
  zone, timestamp with and without time zone, and interval. It verifies
  finite endpoints, infinity representations, time zone displacement bounds
  and field ordering.
  Binary bit strings match C's MSB-first format and normalize padding bits.
  Binary xid, oid8, and pg_lsn preserve the full unsigned wire range.
  Binary name and internal "char" pass paired tests for UTF-8 identifier
  byte limits, invalid name encodings, and all classes of single-byte values.
  Binary arrays reuse their element codecs and retain dimensions, lower
  bounds, and NULL elements. Paired raw-wire tests cover valid and rejected
  shapes, and psycopg 3 round-trips prepared integer and text arrays.
  The expression type registry includes PostgreSQL's `inet[]` OID 1041.
  The paired wire fixture checks inferred parameter metadata and rebinding
  the same statement in binary and text, with IPv4 and IPv6 prefixes, a
  NULL element and a negative lower bound. It also checks recovery from
  an invalid IPv4 prefix in an array element. The same fixture exercises
  heap storage for `inet[]`, including defaults and a subscript update.
  The expression type registry also includes `xid[]` (OID 1011).
  The paired wire fixture checks inferred metadata and text and binary
  rebinding for unsigned values through 4294967295, including NULL elements.
  The heap uses four-byte unsigned XID storage for scalar and array
  values. Paired coverage checks a qualified scalar type, array defaults,
  binary writes and reads, negative bounds, and a binary subscript update.
  An immediate restart replays both column types, preserves stored
  unsigned values, and applies the recovered array default to new rows.
  The psql 16.15 and 20devel table listings match C for both types
  and their typed defaults.
  Scalar and array `xid8` and `oid8` use the unsigned, eight-byte
  heap layouts. Paired Bind and DataRow checks cover all bits set,
  SQL NULL, zero array bounds, and array defaults. The expanded
  verbose psql descriptions and the two driver reconnect checks
  cover the 64-bit values and typed defaults as well.
  The same eight-byte layout supports `pg_lsn` and `pg_lsn[]`.
  Paired checks cover all bits set, NULL array elements, an explicit
  lower bound, and the zero-padded text form. Both psql versions match
  the verbose description, and both drivers recover the LSN defaults
  after an immediate restart on each engine.
  The `pg_lsn_ops` B-tree class stores unsigned keys in byte order
  and exposes the C bootstrap class, family, search and support
  identities. Both planners select the index for a bounded ordered
  range above the signed 64-bit boundary. Paired checks cover
  ascending and descending results, binary range bounds and unique
  enforcement. The index also retained its range results and reused
  a removed unique key after FREEZE and immediate restart.
  The `xid8_ops` and `oid8_ops` B-tree classes reuse the unsigned
  key layout. The paired fixture checks each class and family, all
  search and support members, ascending and descending ranges across
  the signed boundary, and unique violations. Both planners select
  ordered index scans. The two pg-lisp indexes preserve range results
  and admit deleted unique keys after FREEZE and immediate restart.
  Their array forms use `array_ops` and encode unsigned elements before
  dimensions and lower bounds. Paired checks cover empty arrays, NULLs,
  distinct lower bounds, multidimensional keys, unique violations, and
  ordered range plans. Each pg-lisp array index admits a previously
  deleted key after FREEZE and immediate restart.
  The unsigned array encoder now sizes the output once and writes each
  component in place. Standalone and composite key bytes match the
  prior encoder, including NULL elements and negative lower bounds.
  In isolated runs, 120-element keys used 61–64% less CPU and 72% less
  allocation. The whole 3,000-row index build saved 6.8 MiB per array
  workload, about 0.24% of total allocation, with CPU within 1.1%.
  Signed integer and text controls had unchanged allocation. This
  improves key formation; the measurements do not show a corresponding
  improvement in whole index-build CPU.
  The LSN arithmetic operators resolve to PostgreSQL's four callable
  signatures and expose their canonical operator and routine OIDs.
  Paired checks cover prepared numeric offsets, LSN subtraction,
  fractional rounding, NULLs, NaN and infinity, and unsigned overflow.
  A stored SQL function uses the same arithmetic from a binary Bind.
  The native `pg_lsn(numeric)` function exposes OID 6103 and shares
  the arithmetic rounding and range checks. Its function-call syntax
  admits numeric inputs, while an untyped string uses LSN input syntax.
  Paired tests distinguish those calls from the unsupported explicit
  casts between numeric and LSN and check inferred binary results.
  The built-in SQL wrapper also renders its canonical body in
  pg_get_functiondef. Paired checks recreate and execute that body
  under a new name. The five LSN routines expose their bootstrap
  descriptions, and both psql versions match `\df+` and `\sf` output.
  The six supported reg* OID aliases have their PostgreSQL array OIDs.
  The paired wire fixture checks type inference and both formats for
  `regproc[]`, `regprocedure[]`, `regoperator[]`, `regclass[]`,
  `regtype[]`, and `regnamespace[]`, including zero, NULL, and an
  unresolved unsigned OID. Text Bind also resolves live catalog names
  for all six aliases, including a quoted schema-qualified relation.
  The pinned psql 16.15 and 20devel matrices now check verbose
  type listings for regproc, regprocedure, regoperator, and
  regprocedure[]. The three scalar descriptions come from the C
  bootstrap catalog. Both matrices passed all 109 scenarios per
  engine, and both new listings matched C byte for byte.
  A paired inventory check matched names and bootstrap descriptions
  for all 88 types pg-lisp projects, after filling six pseudotype
  descriptions. The binary-values suite checks those descriptions.
  Length, alignment, storage and element OIDs matched the same
  inventory, including array OIDs. The cstring and cstring[] codecs
  share the existing UTF-8 input and output paths. The paired wire
  fixture verifies OID 1263, mixed result formats, quoted fields,
  empty and NULL members, and 22021 for malformed UTF-8 or NUL input.
  Malformed UTF-8 Bind diagnostics now match C in both formats.
  The paired fixture includes NUL, malformed continuations, overlong
  encodings, surrogates, out-of-range code points, and truncated input.
  A separate probe compared 1,536 Bind outcomes covering every lead
  byte, three continuation patterns, and both input formats. All
  outcomes and error diagnostics matched C.
  The paired fixture also checks the 42P16 diagnostic for view
  columns of type cstring, cstring[], or record[].
  The paired regclass array fixture distinguishes an analyzed array
  literal from an ARRAY constructor containing a scalar regclass cast.
  After peer table replacement and an explicit relation open, the
  prepared literal retains the old OID. A fresh parse of the literal
  and the prepared constructor both return the new OID. A cold
  relation-name lookup also accepts pending changes, as C's catalog
  cache miss opens `pg_class` for a scan. The paired fixture verifies
  that the prepared constructor refreshes after that lookup and that
  it retains the old OID when the transaction already holds a read lock
  on `pg_class`.
  A cold lookup to render a numeric regclass as text follows the same
  rule through PostgreSQL's RELOID cache. The paired fixture confirms
  that parsing the numeric input preserves the cached coercion and
  rendering the previously unseen OID accepts the peer DDL.
  Binary DataRow encodes anonymous records with each field's declared
  OID and length. Paired tests check nested records and arrays, unknown
  literals, typed NULLs and records exceeding the small-row buffer.
  Binary Bind for anonymous record accepts NULL. A non-NULL value
  returns SQLSTATE 0A000 on both engines.
  The catalog links record to PostgreSQL's record[] OID 2287.
  The paired wire fixture checks text and binary output for constructed
  record arrays. Bind accepts SQL NULL, empty arrays and arrays
  containing only NULLs, including explicit lower bounds. A non-NULL
  anonymous record element is rejected in both formats with the
  same diagnostic as C.
  Binary `void` distinguishes its empty payload from SQL NULL and
  rejects nonempty binary inputs. Binary `pg_node_tree` returns the
  server's own catalog serialization, which matches its text payload.
  Bind accepts NULL and rejects non-NULL input in either format. The
  paired fixture also checks the deparsed default from that catalog row.
  Binary int2vector and int2vector[] share the array wire format. Bind
  enforces C's zero-based, one-dimensional and non-NULL vector constraints.
  DataRow also encodes the live pg_index.indkey catalog values.
  Simple CASE now evaluates its input once. The paired wire fixture checks
  nested CASE, short-circuiting and SQL NULL. The scanner supports E-prefixed
  escape strings, including octal, hex and Unicode forms. `psql \l` now
  displays pg-lisp's live databases using the catalog's bootstrap owner,
  UTF-8 encoding and fixed locale metadata. The live database rows also
  reference `pg_default` in `pg_tablespace`, which exposes the two built-in
  tablespaces with their PostgreSQL OIDs and bootstrap owner. The paired
  fixture checks the join used by verbose database inspection.
  `pg_size_pretty` supports bigint and numeric. Paired checks cover
  unit boundaries, negative rounding, the minimum bigint, decimal scale,
  nonfinite numeric values, and NULL. `pg_database_size` resolves a database
  by name or OID and measures its committed heap, index, and TOAST files,
  including visibility-map forks. The paired fixture checks that a committed
  insert grows the reported size and that unknown names and OIDs return the
  corresponding SQLSTATEs. Empty pg-lisp databases report zero relation bytes.
   `pg_size_bytes(text)` exposes its bootstrap OID and description. It
   shares size units with `pg_size_pretty` and uses numeric multiplication
   and bigint cast rounding. The paired client fixture covers inferred text
   input, repeated Bind with binary bigint results, unit diagnostics, overflow,
   NULL and successful execution after savepoint rollback.
   The strict build and four numeric Rove tests passed. The paired client
   matrices passed 182 scenarios per engine with psql 16.15 and 20devel.
   Both psql versions rendered `\df+ pg_catalog.pg_size_bytes` identically
   against C and Lisp.
  Current-user `has_database_privilege` implements the implicit database ACL
  for name and OID arguments. Paired checks cover the bootstrap owner,
  comma-separated privileges, invalid privilege names, and the superuser
  bypass for unknown OIDs. A Lisp REPL probe covers ordinary roles, whose
  direct SQL connections are restricted in this milestone. The current-user
  and explicit-role forms of `has_database_privilege` share the implicit ACL rules.
  The four explicit-role signatures accept role names or OIDs with
  database names or OIDs. Paired checks cover PUBLIC, a transaction-local
  role, inferred Bind types, unknown identities, NULLs, and catalog OIDs.
  `pg_has_role` resolves both current-user and explicit-subject calls
  by role name or OID and evaluates self and superuser privileges.
  Paired checks cover transaction-local roles, rollback, inferred Bind
  types, administrator options, missing identities, and catalog OIDs.
  `pg_auth_members` exposes the three bootstrap grants to `pg_monitor`.
  The role privilege evaluator follows membership, inheritance, SET, and
  ADMIN grant options. Both psql versions match C on `\drgS pg_monitor`.
  The listing uses the native variadic `concat_ws` implementation.
  `concat_ws` propagates input collations and rejects conflicting
  explicit collations, as does the shared variadic `format` path.
  Bootstrap-administrator GRANT and REVOKE of role memberships stage
  inside role-only transactions. Grant options and stable membership OIDs
  are stored in the durable role image. The catalog and `pg_has_role`
  see staged grants only on the writer. Tests cover transitive privilege
  checks, cycles, savepoint rollback, commit visibility and crash replay.
  Option-specific REVOKE clears ADMIN, INHERIT, or SET and preserves the
  membership OID and its other flags. Revoking a missing grant emits
  PostgreSQL's warning without staging a new role record.
  Repeating an unchanged grant emits PostgreSQL's notice without
  staging a new role record.
  CREATE ROLE and ALTER ROLE persist INHERIT and NOINHERIT. New grants
  use the member's current default. Existing grants keep their flags
  until an explicit option changes them. Older role images retain the
  default INHERIT setting when decoded.
  `shobj_description` resolves the bootstrap database
  description by its live OID. The pinned `psql \l+` and `\l+ postgres` commands
  display the size, default tablespace, and bootstrap description on both
  engines. Delegated role grants, editable descriptions and per-database
  ACL overrides remain open.
  `pg_shdescription` exposes the live bootstrap database description
  under PostgreSQL's shared catalog OID and column numbers.
  `shobj_description` uses that same row source and matches the object
  and catalog OIDs together. The paired binary query checks the
  description, the class OID, and the NULL result for a different
  catalog. The full binary wire suite passed. The direct catalog join
  rendered identically through both pinned psql versions. Each engine
  passed 190 scenarios with psql 20devel and 183 with seven matching
  diagnostics on psql 16.15. Logs and reports are under
  `/var/tmp/pg-lisp-p13-shdescription-final.iRCiAF/`.
    The direct database catalog query now also resolves the database owner,
    encoding and shared description. It rendered byte for byte on both engines
    through psql 16.15 and 20devel. The focused run checked seven listings on
    each client and engine. The psql 20 listings rendered successfully, and
    psql 16 reported the expected 42703 diagnostics against both v20 catalogs.
    The matrix counts those diagnostics separately and fails if only one peer
    renders a listing. The verbose database checks validate the row shape,
    locale provider, formatted size, tablespace and description.
    The saved-image matrix rerun reported 185 successful scenarios per
    engine with psql 20devel and 178 successes plus seven matched diagnostics
    with psql 16.15. The final catalog assertions were checked in the focused
    run. Reports and traces are under `/var/tmp/pg-lisp-p13-client-recheck.BuCvXF/`.
  The pinned psql tablespace listings show both built-in entries and their
  owners, locations, and sizes in verbose mode. The paired client fixture
  verifies name and OID overloads, committed growth, and unknown identities.
  Pg-lisp measures its flat base and global layouts. User-created tablespaces
  remain outside the supported storage model. The expanded local client
  matrix passed all 76 scenarios on each engine.
  Verbose access-method inspection now resolves the heap and B-tree
  handlers through `pg_am.amhandler`, `pg_proc`, and the handler result
  pseudotypes. The rows use canonical C bootstrap OIDs and descriptions.
  The handler descriptors serve catalog lookups without entering the
  callable scalar registry. Both pinned psql versions match C byte for
  byte on `\dA+ (btree|heap)`. A paired prepared binary query checks
  both handler OIDs, names, result types, internal arguments, strictness,
  volatility, and the method and handler descriptions.
  The pinned psql schema listings use bootstrap owners, descriptions, and
  ACL text projected by the namespace catalog. The normal listing and
  verbose listings for public and pg_catalog matched C byte for byte.
  The expanded local matrix passed all 79 scenarios on each engine.
  Editable schema grants and general `aclitem` input remain open.
  The pinned psql collation listings for the database default and the C
  collation matched C byte for byte. The catalog exposes provider, locale
  fields, visibility, and bootstrap descriptions for those collations.
  All 80 encoding aliases from the pinned C source matched by numeric ID.
  Locale execution and user-defined collation inventory remain open.
  The expanded local matrix passed all 82 scenarios on each engine.
  The verbose POSIX listing now includes the canonical bootstrap
  description and matches C byte for byte. The current matrix passes
  all 85 scenarios on both engines.
  CREATE ROLE and ALTER ROLE reject reserved `pg_` names before
  checking whether the role exists. The paired fixture checks an
  absent reserved name, the built-in statistics role, and ALTER ROLE
  with the reserved name `none`.
  The pg_roles projection supplies the attributes used by `\du+`
  and masks the password field. The pinned command matches C byte for
  byte for the bootstrap role and a transaction-local replication role.
  The role catalog includes all 16 predefined roles with their C bootstrap
  OIDs. The pinned `\duS+` command matches C byte for byte. The current
  paired matrix passes all 89 scenarios.
  The psql 16.15 matrix checks its own table, routine, and operator listing
  formats. It verifies 34 successful commands and the six expected
  undefined-column responses on both PostgreSQL 20devel engines.
  A paired extended-protocol check verifies the role name parameter OID,
  projected column names and type OIDs, and binary values for the masked
  password, connection limit, role flags and nullable settings.
  Role DDL distinguishes quoted names from `CURRENT_USER`,
  `CURRENT_ROLE`, and `SESSION_USER`. The paired fixture verifies their
  rejection in CREATE ROLE and resolution to the active role in ALTER ROLE.
  Qualified `OPERATOR(...)` syntax follows PostgreSQL's generic precedence,
  and `COLLATE pg_catalog.default` resolves on collatable expressions.
  With the native regex adapter configured, `psql \d` finds the live table
  through `pg_table_is_visible(oid)`. The paired visibility probe covers
  search-path shadowing, index visibility, and unknown OIDs. The detail
  query uses the supported `regtype` casts and the heap and B-tree rows in
  `pg_am`. Its `pg_class` fields derive index and CHECK metadata from live
  relation definitions. Column inspection resolves type and typmod names
  through `format_type(oid, integer)`. It also reads live column defaults
  through `pg_attrdef` and `pg_get_expr`, and uses the built-in collation
  metadata. The index query parses comma-separated FROM items with explicit
  JOIN clauses and reads live B-tree definitions through `pg_get_indexdef`.
  The verbose general-info query now executes through `reloptions`, correlated
  single-array `unnest`, and array concatenation. The pinned `\d+` command
  renders column storage, default compression and statistics metadata,
  heap access method, and heap and TOAST options on both engines. Pg-lisp
  also supports the pinned psql `\dt+` listing through `pg_class.relowner`
  and `pg_table_size(regclass)`. The paired fixture verifies owner, heap
  access method and size for an empty table. Ownership reflects the
  bootstrap role, which is the only role admitted for general SQL DDL.
  The driver fixture verifies
  that committed heap and TOAST storage grow the size, an ordinary index
  does not change it, and an unknown OID returns NULL. Virtual catalog
  relations and sequences have no relation fork and report zero bytes.
  The paired `\di+` fixture checks the parent table and B-tree metadata.
  `pg_indexes_size` and `pg_total_relation_size` share the relation lookup.
  Paired checks verify that the total is the table size plus its ordinary
  index sizes, and that both functions return NULL for an unknown OID.
  `pg_relation_size` accepts both PostgreSQL signatures and measures one
  fork of the addressed relation, excluding attached storage. The paired
  driver fixture checks main and visibility sizes, zero for an absent init
  fork, the invalid-fork error and hint, and inclusion of the TOAST index
  in the parent table size. Pg-lisp has no persisted FSM or init forks.
  `pg_class.relfilenode` and `pg_relation_filenode` expose the live main
  forks for tables, indexes, and TOAST. The paired check verifies that
  VACUUM FULL changes the file identity and preserves the table OID, that
  views have no filenode, and that TRUNCATE rollback preserves the original
  identity. Pg-lisp can truncate in place, so its file identity need not
  change while a TRUNCATE is staged.
  `pg_filenode_relation` resolves live file identities in the default
  tablespace. Paired checks verify mappings for tables, indexes and
  TOAST, NULL for invalid lookups, and removal of the old mapping
  after VACUUM FULL.
  `pg_relation_filepath` returns the main fork's actual path relative to
  the data directory. The paired fixture checks table and index paths,
  NULL for views and unknown OIDs, and the new path after VACUUM FULL.
  Pg-lisp stores these files directly under `base/`.
  `pg_sequence` exposes the catalog-backed sequence definitions and their
  bigint type, bounds, increment, start, and fixed cache and cycle settings.
  Paired checks verify that advancing a descending sequence leaves its
  definition unchanged. The pinned `\ds+` lists the sequence and owner.
  The pinned `\d sequence` also shows the sequence's stored parameters.
  The pinned `\dv+` lists live views and `\d+ view` shows columns and
  the stored view definition. `pg_rewrite` derives each view's implicit
  `_RETURN` rule using its view OID as the projected rule OID.
  Both `pg_get_ruledef` signatures emit the same stored-source format.
  The pinned `\d+ index` reads key columns, immediacy and null treatment
  from the live index metadata. A paired partial unique index fixture
  verifies its predicate through `pg_get_expr` in the creating transaction.
  A paired driver scenario checks that a pending column rename changes
  the deparsed predicate and transaction rollback restores the old name.
  It also checks attribute and key counts and the zero `indkey` entry
  for an expression key.
  The pinned `\dT+` lists bootstrap type metadata, including the owner,
  storage length and description. Paired catalog checks verify registered
  element and array links for integer, name and the two catalog vectors.
  The paired client tests verify that an explicit integer array pattern
  retrieves its array type, while a wildcard pattern omits generated arrays
  and retains the separately defined catalog vector.
  The enum catalog is empty because enum DDL is outside the admitted types.
  `pg_depend` currently projects live internal TOAST dependencies.
  These sequences are standalone and have no column ownership rows.
  `quote_ident(text)` reuses the catalog's identifier quoting rules.
  Pg-lisp exposes default compression and statistics metadata and returns
  NULL for column descriptions. The verbose fixture also displays named NOT NULL
  rows for primary-key columns. Explicit inline names and generated names
  have durable OIDs. Paired tests cover rename, drop, and re-add, including
  direct rename and drop by constraint name. Renaming preserves the OID,
  rejects collisions with index-backed constraint names in either direction,
  and dropping restores nullability unless the column belongs to a primary
  key. The direct forms stage changes in explicit transactions. A paired
  probe verifies visibility of rename and drop before rolling both back.
  Dropping a column removes its constraint identity and leaves its name
  available for reuse. A paired test verifies lookup through the reused name.
  Adding or renaming a named NOT NULL constraint checks index-backed
  constraint names created earlier in the same transaction.
  A live
  restart probe verifies rollback, OID persistence, and migration of a column
  whose older descriptor only recorded its nullability flag.
  Generated names fit the 63-byte PostgreSQL limit without splitting UTF-8
  characters. Paired tests check a long multibyte name, suffix selection
  beside a CHECK constraint, and rejection of a conflicting primary key name.
  Table-level `NOT NULL column` declarations and named ALTER TABLE additions
  share the column's durable constraint identity. Paired cases check name
  merging, missing columns, incompatible names, and enforcement on INSERT.
  Paired cases also verify that a generated NOT NULL name collision during
  primary-key attachment or replacement restores the candidate index and
  prior constraints and permits a subsequent attachment with a distinct name.
  Adding a primary key that builds a new index rejects the same collision
  with SQLSTATE 42710 and leaves the column nullable after failure.
  Single-array `unnest` also accepts catalog vectors and returns the
  `smallint` or `oid` element OID on the wire. Named Parse infers bare
  parameters from the other operand of array concatenation, with paired
  checks for parameters on either side and successful Bind execution.
  It deparses foreign keys and index-backed key constraints through
  `pg_get_constraintdef`. New key constraints have an OID distinct from
  their supporting index, verified through immediate restart. Older catalog
  entries use the existing index OID as their stable constraint identifier.
   Foreign-key and NOT NULL definitions use PostgreSQL's minimal identifier
   quoting. The paired binary fixture covers a reserved column name,
   an embedded quote, an ordinary column, and search-path qualification
   in both formatting modes.
   The existing foreign-key enforcement hooks now have durable OIDs and
   appear in `pg_trigger` and `pg_depend`. The catalog uses the canonical
   callback OIDs and `pg_get_triggerdef` renders both definition modes.
   The paired binary fixture checks cascade and deferred no-action hooks,
   definitions, and ownership dependencies. The strict build and four
   Rove tests passed. A self-referential key retained all four identities
   through validation and immediate restart. A legacy catalog entry
   gained four identities at writable startup and retained them on restart.
   Foreign-key renames stage a private catalog descriptor and preserve the
   constraint OID and its four hook OIDs. Paired checks cover a collision
   with a NOT NULL name, savepoint rollback, and visibility before and
   after commit. A queued check still runs at `SET CONSTRAINTS` under the
   new name and uses that name in its error. Immediate restart retained
   the committed rename and all four hook identities. The psql 16.15
   client matrix passed 185 scenarios per engine.
   FROM-function `WITH ORDINALITY` emits a bigint counter per scan.
   Paired checks cover lateral rescans, NULL extension on an empty right
   side, view deparsing, and bounded cursor fetches. A Rove test checks
   numbering through a materialized CTE. The catalog sets `relhastriggers`
   for both sides of each visible foreign key, enabling the trigger
   ancestry query in psql. The quoted table's verbose listing matches
   C byte for byte with psql 16.15 and 20devel. Both client matrices passed
   184 scenarios per engine.
  New CHECK constraints allocate a durable OID, expose referenced columns
  through `pg_constraint.conkey`, and deparse through `pg_get_constraintdef`.
  The paired fixture checks rollback, validation and rename. Promotion and
  crash restart preserve the assigned OIDs. Foreign-key inspection uses
  `regclass` for table, index, and sequence names in the supported search path.
  Its text output uses safe identifier quoting. Binary Bind and DataRow share
  unsigned four-byte codecs for oid, regtype, regclass, and regnamespace.
  `pg_partition_ancestors` yields an empty set for non-partitioned relations.
  Row-level policy and extended-statistics inspection use typed empty catalogs
  because pg-lisp supports neither form of DDL.
  The queries exercise correlated `ANY` against an outer array and
  `regnamespace` casts. Publication inspection reads explicit table membership
  and row filters from the native catalog. Schema publication DDL remains open.
  The pinned query uses integer `generate_series` and zero-based `int2vector`
  subscripting, plus text `string_agg`. The bytea overload preserves binary
  values, uses the delimiter from each contributing row and infers an untyped
  prepared delimiter from a bytea value. Ordinary aggregate ORDER BY and
  DISTINCT use the existing spillable sort and reuse matching argument slots.
  Paired queries cover direction, NULL placement, argument-pair deduplication,
  ownership across query levels, and bytea DISTINCT. With 64 kB of work
  memory, an ordered aggregate returns all 4,096 values in order and
  fails with SQLSTATE 53400 when temporary files are forbidden.
  View deparsing retains aggregate sort keys across column renames.
  Paired tests verify one evaluation per row for a volatile argument reused
  as a sort key, and independent sort keys whose text literals differ by case.
  Statement fingerprints preserve direction and DISTINCT while normalizing
  literals.
  Inheritance inspection uses the empty
  `pg_inherits` catalog and NULL bounds for non-partitioned relations. The
  pinned psql 20devel `\d` fixture succeeds on both engines and verifies
  rendered columns, a stored default, and the primary-key index. RIGHT and FULL
  JOIN in an independent later comma item execute in their own subtree.
  Paired tests cover preserved rows, an empty preceding item, USING, and
  whole-row presence when every column is NULL. A dependent item captures the
  preceding comma rows once for each execution. LATERAL can refer to those
  rows, and the right operand of a RIGHT or FULL JOIN rejects references to
  its immediate left operand with SQLSTATE 42P10. Regtype
  resolves names, arrays and OIDs for the supported type catalog and reports
  its PostgreSQL OID on the wire. Regtype and regclass use the catalog’s implicit OID coercion edges.
  Column assignment also follows the supported `pg_cast` assignment edges
  from OID aliases to integer and bigint, from oid to oid8, and from oid8
  to bigint. Paired INSERT and UPDATE cases verify signed and unsigned
  boundary values. A Rove test verifies that these edges are assignment-only.
  Schema-qualified INSERT, UPDATE and DELETE resolve their target outside
  the search path and preserve target names and aliases in RETURNING.
  The paired case checks that an explicit missing target reports its schema.
  Psycopg 3.2.9 sends SQL `DEALLOCATE ALL` after rolling back a savepoint
  with a cached prepared statement. Its paired trace now shows the expected
  completion tag and successful subsequent work. Named `DEALLOCATE`
  accepts the optional `PREPARE` keyword and works through extended query.
  SQL deallocation preserves already-bound portals. `DEALLOCATE ALL`
  also preserves the unnamed protocol statement when executed through an
  extended portal. Paired raw-wire tests verify both lifetimes, reject new
  binds to the removed name, and check simple-query `DEALLOCATE ALL` after
  extended Execute and Flush with Sync still pending.
  An opposite row-lock wait now gives the 200 ms statement timeout
  (`57014`) priority over the default one-second deadlock delay. The full
  paired DML suite passes, including 26 controlled concurrency cases.
  The persistent-cycle case uses a five-second statement timeout and
  unrelated commits to wake the waiters. It verifies `40P01`, survivor
  completion, and committed rows on both engines. Superuser sessions can
  set `deadlock_timeout`. A paired case verifies that 50 ms beats a 500 ms
  statement timeout. Pg-lisp arms the timer when an acquisition first waits
  and keeps the deadline across admission rechecks and blocker changes.
  The server default comes from startup configuration and updates on reload.
  A paired live probe verified that a session override survives reload and
  RESET adopts the new server value, including `pg_settings` provenance.
  Waiters check for cancellation and statement timeout after each wake
  before a caller can acquire the lock. A fresh acquisition gets a fresh
  timer, even if it waits on the same transaction in the same statement.
  An isolated adapter linked the upstream Spencer engine and matched C
  PostgreSQL's C-collation results and diagnostics on 14 patterns, including
  lookbehind, backreferences, word boundaries, non-ASCII classes, and
  supplementary Unicode. An out-of-tree build from unconfigured sources
  needed only generated headers and the four regex translation units.
  The native adapter now owns and releases each call's allocations, bounds
  native stack use, serializes the engine's locale state, and supports
  cooperative cancellation without unwinding into the foreign caller.
  `t/build-regex-support.sh` builds the shared library from configured C
  headers, and `t/regex-support.py` exercises its native API. The Lisp
  binding exposes `~` and `!~` for operands implicitly castable to text
  when `PG_LISP_REGEX_LIBRARY` names the built library. The binding defers
  asynchronous Lisp interrupts until C has released its resources.
  Pg-lisp discovers the built adapter relative to its ASDF system when
  `PG_LISP_REGEX_LIBRARY` is unset. The environment variable can override
  the installed path.
  The bundled Common Lisp ARE implementation now runs first. The client
  workflow exercises it without building or configuring the C adapter.
  The owned-server client matrix runs `t/regex-sql.sql` on both servers
  under C collation and retains psql output and diagnostics for byte-for-byte
  comparison. On `619f32d5155`, all 206 output lines and 19 diagnostic
  lines matched with no adapter installed.
  The same 206 output lines and 19 diagnostic lines matched byte for
  byte on the rebased `cea017a2638` image with the vacuum WAL buffer
  pool, using psql 16.15 and 20devel with no adapter installed or
  configured. Each full owned-server run passed all 161 scenarios on
  both engines (94 psql, 62 psycopg, and five psycopg2).
- [x] Run continuous client scenarios for parameterized SQL, DML RETURNING,
  transactions, error recovery, streaming and reconnection after restart.
  Hosted run 49411271168 on `sbcl` at `977b2355b3a` passed both
  matrices with the counts above, including the startup timeout
  scenario. The suspended portal, spill and restart checks also passed.
  Hosted runs 48121671430 and 48123244437 failed while resuming a
  suspended SELECT or INSERT RETURNING portal. The observer's SELECT
  created and closed a temporary owner, causing code reload to close
  admission again and reject Execute with 0A000. At `977b2355b3a`,
  reload waits for the captured owners to retire or become data-only
  and checks later arrivals on the next closed census. The registry
  regression covers both unrelated churn and later arrivals. The
  live fixture exercises Execute and Close during the wait. Three
  consecutive repeats passed with the pinned SBCL build, as did
  the paired extended-protocol and DML suites.
  At `5ea78a8962c`, a clean detached tmpfs checkout passed strict
  compilation, the Lisp regex suite, and both paired client matrices.
  Each engine passed 189 psql 20 cases and 182 psql 16 cases, with
  seven matching psql 16 diagnostics. Extended protocol, DML restart,
  portal lifecycle, 325 window differential cases, catalog recovery,
  autovacuum, paired reloptions and compressed standby promotion all
  passed. The three segmented and unsigned index cases on each engine
  wrote zero WAL on repeat FREEZE. Logs and reports are under
  `/var/tmp/pg-lisp-p13-exact-local-workflow.LuOOoS/`.

  A clean tmpfs checkout at `c0067b00998` reran the local workflow
  with compact sort scratch reuse. Strict compilation, Lisp regex,
  the two paired client matrices (189 psql 20 successes and 182
  psql 16 successes plus seven matched diagnostics), DML restart,
  portal and window lifecycle, transactional catalog, freeze scheduling,
  paired reloptions and compressed standby promotion all passed.
  Segmented text, segmented bytea and unsigned-index repeats wrote
  zero WAL on both engines. See
  `/var/tmp/pg-lisp-p13-spill-workspace-local-workflow.bI9oHc/`.

  A clean tmpfs checkout at `7aa4b2d1f92` passed the local workflow
  with the binary FETCH arena and its portal regression. Both client
  matrices, strict compilation, Lisp regex, restart, transactional
  catalog, portal and window lifecycle, freeze scheduling, reloptions
  and compressed standby promotion passed. All six segmented text,
  segmented bytea and unsigned-index repeat runs wrote zero WAL.
  See `/var/tmp/pg-lisp-p13-fetch-local-workflow.qqmJwN/`.

  A clean detached tmpfs checkout at `7bcdca655ed` passed strict
  compilation and the local workflow after WAL apply batching and
  compact preflight reuse. Both engines passed 189 psql 20 cases
  and 182 psql 16 cases with seven matching diagnostics. Extended
  protocol, DML restart, portal lifecycle, window spill and cancel,
  transactional catalog, autovacuum, paired reloptions reload and
  spill LZ4 promotion passed. Segmented text, segmented bytea and
  unsigned int8 VACUUM all wrote zero WAL on repeat FREEZE.
  The remote branch at `619f32d5155` lacked the workflow at that time. See
  `/var/tmp/pg-lisp-p13-wal-current-local-workflow.O1PoUa/`.

   A fresh detached tmpfs checkout at `5b7a94d5adb` passed strict
   compilation and the Common Lisp regex suite with the pinned SBCL.
   Both engines passed all 189 psql 20 client scenarios and 182 psql
   16 scenarios with seven matching diagnostics. Extended protocol,
   DML restart, portal lifecycle, window spill and cancellation,
   transactional catalog, autovacuum, relation-option reload, and
   spill LZ4 promotion passed. Segmented text, segmented bytea and
   unsigned int8 VACUUM all wrote zero WAL on repeat FREEZE.
   See `/var/tmp/pg-lisp-p13-latest-local-workflow.YQL8BP/`.

  At commit `6d92928e3f3`, the local tmpfs workflow matched both
  engines for 189 psql 20 scenarios and 182 psql 16 scenarios plus
  seven expected diagnostics. Extended wire, DML restart, portal
  lifecycle, windows and transactional catalog checks also passed.
  Reports are under `/var/tmp/pg-lisp-p12-p14-current-interop.AdhW5m/`.
  The local workflow passed again after the procedural EXPLAIN
  changes. Each engine passed 189 psql 20 scenarios and 182 psql 16
  scenarios plus seven matching diagnostics. Extended wire, DML and
  restart, portal lifecycle, windows, transactional catalog, and the
  paired segmented and unsigned index VACUUM checks passed.
  Reports are under
  `/var/tmp/pg-lisp-p13-post-return-explain-client-parity.7pbucC/`
  and `/var/tmp/pg-lisp-p13-post-return-explain-workflow.jkZJ8j/`.
  A subsequent local image passed required parity again. Both engines
  passed 189 scenarios with psql 20devel and 182 scenarios with seven
  expected diagnostics with psql 16.
  Logs are under `/var/tmp/pg-lisp-p12-p14-current-client-parity.c2KinP/`.
  The local workflow also passed at `c9a7363d733` from a clean
  pinned-SBCL cache. Both engines passed the same 189 psql 20 cases
  and 182 psql 16 cases with seven matching expected diagnostics.
  Extended wire, DML restart, portal reload and cleanup, window
  spill and cancellation, transactional catalog, autovacuum,
  reloptions reload, and standby restart and promotion passed.
  The segmented and unsigned-index VACUUM comparisons passed.
  See `/var/tmp/pg-lisp-p13-composite-commit-local-ci.dzCwsm/`.
  The same pinned-cache workflow passed at `445e54137a2` after
  the INSERT key layout change, including the psql 16 and 20
  comparisons and all restart, recovery and VACUUM checks.
  The segmented comparison log recorded no errors and the
  workflow removed its tmpfs checkout data. See
  `/var/tmp/pg-lisp-p13-compact-keys-local-ci.u1ZWzM/`.
  The clean-cache tmpfs workflow passed at `43419f7eca1`. Each engine
  passed 189 psql 20devel scenarios and 182 psql 16 scenarios with seven
  matching diagnostics. The startup-timeout scenario was deferred.
  Extended wire, DML restart, portal reload, windows, transactional
  catalog, mandatory freeze, reloptions reload, standby recovery and
  the segmented and unsigned-index VACUUM comparisons passed.
  The detached checkout and runtime fixtures were removed. See
  `/var/tmp/pg-lisp-p13-recycled-heap-current-local-workflow.lSbFkM/`.
  The subsequent oversized heap batch fix passed 2,210 Rove tests
  and paired DML, psql smoke and WAL crash recovery. See
  `/var/tmp/pg-lisp-p13-oversized-heap-batch-functional.NkBk1n/`.
  The clean-cache tmpfs workflow passed with wide CRC32C and the TOAST
  insertion route. Both engines passed 189 psql 20 cases and 182
  psql 16 cases with seven matching expected diagnostics. The local
  extended wire, DML restart, portal, window, transactional catalog,
  freeze, reloptions and LZ4 promotion checks also passed. Repeat
  FREEZE emitted zero Lisp WAL on both segmented cases and the
  unsigned multi-index case. See
  `/var/tmp/pg-lisp-p13-post-crc-toast-local-workflow.CtH1pN/`.
  The full clean-cache local workflow passed again at `39fea541599`.
  Both psql matrices retained the same results, and all three Lisp
  VACUUM holdouts again emitted zero WAL on repeat FREEZE. See
  `/var/tmp/pg-lisp-p13-settings-index-local-workflow.QrNZeU/`.
  The saved image with the P14 DELETE and visibility-map changes passed
  required local parity again. Each engine passed 189 psql 20devel matrix
  scenarios, and 182 psql 16.15 matrix scenarios plus seven matching
  diagnostics, with pinned psycopg and psycopg2. The startup-timeout
  scenario was deferred. See `/var/tmp/pg-lisp-p13-post-vm-client-parity.k4zLXG/`.
  The transactional catalog suite then exposed a nested bounded view
  that returned 64 copies of one row at both 64 KiB and 4 MiB. The
  canonical tuple decoder held on to the scan's initial row vector
  after Top-N took ownership of it. The decoder now uses the current
  destination on each read. The existing nested-view fixture passed
  both memory settings on C and Lisp, and focused Rove checks verified
  that moving to a new destination preserves the previously decoded
  row. Strict compilation, the full transactional catalog fixture,
  1,659 C comparisons, and 325 paired window cases passed. Logs are
  under `/var/tmp/pg-lisp-p13-bounded-view-sort-fixed.7OR3oo/`.
  The fixed image checked 72 paired shuffled-view operations at
  50,000 rows. Median bounded-view CPU was 1.22–2.38× C for int4,
  int8, UUID and ASCII127. Peak RSS was 2.74–3.98× C. The six
  64 KiB client holdouts also matched at 50,000 rows without ANALYZE. The two
  ordered aggregate CPU medians were 2.47× and 2.89× C; the four
  cursors were 3.86–5.74× C on this run. Logs are under
  `/var/tmp/pg-lisp-p13-bounded-view-sort-holdouts.N4Y5Gu/`.
  The regular-filesystem repeat ran ANALYZE to match the earlier
  50,000-row matrix. All 54 client pairs passed. CPU was 1.77–3.02×
  C with 17 of 18 medians within 3×. The 4 MiB indexed bytea case
  was 3.019×. Peak RSS was 2.08–3.96× C with five medians within 3×.
  Logs are under `/var/tmp/pg-lisp-p13-bounded-view-sort-matched-c.Z9QrRc/`.
  The borrowed adaptive-tail image passed required local parity.
  psql 20devel matched 189 successful scenarios. psql 16.15
  matched 182 successful scenarios and seven expected diagnostics.
  Binary wire, concurrency, and fresh-image restart also passed.
  Startup-timeout authentication was deferred. Reports are under
  `/var/tmp/pg-lisp-p13-borrowed-adaptive-tail-wire-client.k5flRq/`.
  The combined P12–P14 image with packed leaf splits and
  the octet decoder repeated both client runs on tmpfs.
  psql 20devel matched all 189 scenarios. psql 16.15 matched
  182 scenarios and seven expected diagnostics. Strict
  compilation, live cursor spill and cleanup, the 1,659
  SQL comparisons, binary wire, concurrency, and restart
  passed. The runner removed its workspace. Logs are under
  `/var/tmp/pg-lisp-p12-p14-current-ram-qualification.4NNBIh/`.
  The combined image with the PL/pgSQL evaluator and typed
  split comparator repeated the tmpfs qualification. Both
  engines matched 189 psql 20 scenarios and 182 psql 16
  scenarios plus seven expected diagnostics. Live cursor
  spill and cleanup, 1,659 C comparisons, binary wire,
  concurrency, and restart passed. Logs are under
  `/var/tmp/pg-lisp-p12-p14-typed-split-ram-client.hkdqVz/`.
  The adaptive detached-tail image passed required local parity.
  psql 20devel passed 189 scenarios on each engine. psql 16.15
  passed 182 scenarios and produced seven expected diagnostics
  on each engine. Startup-timeout authentication was deferred.
  Reports are under
  `/var/tmp/pg-lisp-p13-adaptive-portal-tail-client-matrix.j8BbS1/`.
  The current heap-layout image passed required local parity on both
  client versions. psql 20devel passed 189 scenarios on each engine.
  psql 16.15 passed 182 scenarios and produced seven expected diagnostics
  on each engine. Startup-timeout authentication was deferred.
  Reports are under
  `/var/tmp/pg-lisp-p13-heap-flags-client-matrix.kVWxxH/`.
  The local owned comparison after the range-buffer and STRING_AGG
  changes passed with psql 16.15, the pinned Python clients and
  required parity. Each engine passed 182 scenarios and produced
  seven expected diagnostics. The startup-timeout scenario used the
  existing deferral. The checked-in workflow passed actionlint.
  The run archived its reports and released its RAM workspace.
  Logs are under `/var/tmp/pg-lisp-p12-p13-final-psql16-parity.oHpi6r/`.
  The same source passed 189 scenarios on each engine with psql 20devel
  and required parity. Logs are under
  `/var/tmp/pg-lisp-p12-p13-final-psql20-parity.gMKjfu/`.
  The canonical indexed reader and direct STRING_AGG were also checked
  with required parity. Each engine passed 182 scenarios with seven
  expected diagnostics on psql 16.15 and 189 scenarios on psql 20devel.
  Logs are under `/var/tmp/pg-lisp-p13-canonical-aggregate-clients.Y7N0A8/`.
  The sequential canonical reader and packed binary FETCH changes passed
  the same local owned comparison with required parity. Each engine passed
  182 scenarios with seven expected diagnostics on psql 16.15 and 189
  scenarios on psql 20devel. Startup-timeout authentication was deferred.
  Logs are under `/var/tmp/pg-lisp-p13-canonical-seq-client-matrix.uD3DwH/`.
  Actionlint also passed at local
  checkpoint `67c60788331`. The hosted WIP branch was still at
  `619f32d5155`, and GitHub reported no runs for either SHA.
  The local source-loaded matrix after procedural transaction control
  passed 188 scenarios per engine with psql 20devel and 181 scenarios
  plus seven expected diagnostics per engine with psql 16.15. The
  authentication-timeout case was deferred. Reports and traces are
  under `/var/tmp/pg-lisp-p13-current-matrix.Tnhqly/`.
  The client workflow now also runs the paired window fixture and uploads
  both server logs. A local replay under a CI-style long artifact path
  passed all 325 differential cases, including binary portal resume,
  forced spill, cancellation, and recovery. The fixture keeps its control
  socket in a short private directory and removes both server data trees
  after a passing run. The same strict build passed 181 scenarios per
  engine with both psql 16.15 and 20devel and the pinned Python clients.
  The local CI matrix rerun used SBCL regex and required parity. Both engines
  passed 185 scenarios with psql 20devel and passed 178 with seven expected
  diagnostics on psql 16.15. After immediate restart both pinned psycopg
  adapters retrieved and recreated a recursive view and queried both views
  with a bound parameter. The workflow checks the devices used for build,
  cache, and disposable test files before starting. It passed actionlint
  before the first hosted run.
  The current index-cache build passed the local client matrix with
  189 successful non-auth scenarios per engine under psql 20devel.
  Under psql 16 it passed 182 scenarios and matched seven expected
  diagnostics per engine. Both runs used the pinned Python clients
  and deferred the authentication-timeout case. The first run's
  wrapper left that deferred entry in the parity calculation.
  Its saved report verifies all other scenarios passed. The
  corrected wrapper excluded the deferred entry for psql 16. Logs
  are under `/var/tmp/pg-lisp-p13-index-clog-client-qualification.oNo3qa/`
  and `/var/tmp/pg-lisp-p13-index-clog-psql16.YwQLbo/`.
  The continuous workflow now defers `startup_packet_timeout` through
  the owned client runner's explicit option. Both reports record that
  scenario under `deferred_scenarios`, and strict parity still checks
  each executed scenario. The local workflow commands passed with
  189 cases per engine on psql 20devel and 182 cases plus seven matched
  diagnostics on psql 16.15. Actionlint passed. The runner archives
  the Lisp server log before removing its disposable workspace after
  success or test failure. A log archive failure leaves the workspace
  available for inspection. Logs are under
  `/var/tmp/pg-lisp-p13-client-workflow-defer.fbNDHe/`.
  A clean-cache local workflow at `0c47d36675d` passed again after
  the procedural SQL syntax cache changes. Both engines passed
  189 psql 20 cases and 182 psql 16 cases with seven matched psql 16
  diagnostics. The extended, DML restart, portal, window, catalog,
  freeze, relation-option and standby recovery checks passed.
  Segmented text, segmented bytea and the unsigned multicolumn
  index fixtures emitted zero repeat FREEZE WAL on both engines.
  See `/var/tmp/pg-lisp-p13-procedural-syntax-local-workflow.TbcqRD/`.
  Extended Parse, Bind and Execute support CREATE FUNCTION,
  CREATE OR REPLACE FUNCTION and DROP FUNCTION. The paired wire fixture
  checks NoData and command tags, visibility after Sync, rollback of
  staged replacement and drop, and recovery after a pinned target error.
  Role creation, alteration, membership grants and membership revokes
  also use the extended utility path. The wire fixture checks NoData,
  C command tags, commit at Sync and rollback after a cycle error. A
  psycopg 3 pipeline reads its staged grant through a prepared binary
  call and restores it after rolling back to a savepoint. Role-only
  transaction admission rejects mixed data and catalog writes before
  either transaction path can publish.
  With the role changes, the full owned-server matrix passed 181 cases
  per engine with each of psql 16.15 and 20devel. Each run covered 108
  psql, 68 psycopg 3.2.9 and five psycopg2 2.9.11 cases, including
  RETURNING, streaming, error recovery and reconnect after immediate
  restart on both drivers. Both runs left the C regex adapter unset.
  The psycopg 3 matrix queues routine DDL and prepared binary SELECT in the
  same pipeline, checks invalidation after replacement, then verifies
  that a later pinned-object failure rolls back an earlier drop at Sync.
  The same Execute path accepts table, index and view DDL, including
  ALTER TABLE actions admitted by the catalog executor. A psycopg 3
  pipeline creates the table, inserts a bound value, adds a defaulted
  column, creates an index and view, and reads the new schema in binary
  before Sync. A duplicate-table error rolls back earlier view and index
  drops in the pipeline.
    The migration uses explicit `public` targets for CREATE and ALTER
    TABLE, CREATE INDEX ON, and DROP TABLE and INDEX. It runs with
    `pg_catalog` as the only search path entry and verifies that the failed
    pipeline restores both the view and index. ALTER TABLE, CREATE INDEX ON,
    DROP TABLE, and REFERENCES retain the qualifier through lookup. Catalog
    operations and logical replay retain their existing base-name keys.
    Rove covers quoted base names, a mixed qualified and unqualified DROP
    list, private metadata guards, and rejection of other mutation namespaces
    and dotted literal names.
    The full paired psql 16.15 and 20devel matrices each passed 161
    scenarios per engine with the qualified pipeline fixture.
    The tightened psql 20devel matrix also passed all 161 scenarios per
    engine. The constraint fixture checks that a qualified ALTER INDEX
    rename preserves its OID and that the renamed index can back a
    primary key. The foreign-key concurrency and recovery suite passed
    with an inline qualified REFERENCES target outside the search path.
    CREATE, ALTER and DROP SEQUENCE accept explicit `public` targets.
    The sequence client case runs with only `pg_catalog` on the path
    and checks that RESTART leaves the sequence OID and catalog
    definition intact while changing the next value. Captured CREATE
    SEQUENCE retains the existing base-name replay format.
    All 161 paired psql 20devel scenarios passed per engine. An immediate
    restart probe verified the qualified sequence's OID and pending restart
    value, then verified removal after a second immediate restart.
    A paired read-only transaction check verifies SQLSTATE 25006 for
    CREATE, ALTER and DROP SEQUENCE.
    A paired autocommit DROP test checks that a missing bare name does
    not suppress a later explicit public target with the same base name.
    The logical capture publishes only tables actually dropped. A
    live slot fixture verifies that a missing bare-name DROP leaves the
    public table intact and advances no WAL. The psql 20devel matrix
    passed all 161 scenarios per engine with the mixed DROP and qualified
    maintenance checks.
  Extended Execute requires these changes to use the staged catalog path.
  Other ALTER TABLE actions keep their transaction-support gate because
  their final DDL path cannot roll back on a later pipeline error.
  Extended Parse now admits empty and comment-only SQL. Describe emits
  NoData and preserves declared OIDs, and each Execute on an empty
  portal emits EmptyQueryResponse. Paired checks cover repeated Execute,
  parameter decoding, Parse and Bind in an aborted transaction, and
  SQLSTATE 42601 for more than one statement.
  Bind resolves the preserved OIDs in field order. The paired fixture
  checks the cache lookup error for a nonexistent OID even with a NULL
  value, error precedence across fields, and UTF-8 validation for binary
  input with UNKNOWNOID.
  Empty Execute retains the existing statement deadline until Sync or
  completion of a nonempty Execute. A paired test leaves the cycle open
  past the deadline and checks SQLSTATE 57014, followed by recovery.
  The two paired CI wrappers now keep the Lisp control socket in a short
  private directory and start the C reference over TCP only. Both
  wrappers passed locally with an artifact path beyond the Unix socket
  pathname limit, including spill confinement, concurrency and restart.
  The workflow now exercises nested artifact paths in both steps.
  Running the two workflow shell blocks locally passed, and both
  upload globs found their server logs. Hosted CI remains unverified.
  Add transactional migration scenarios after the required P07/P09 support
  and use P08 for newly admitted stored types.
  The migration fixture now adds a stored bit varying column to a populated
  table, changes its default in a separate statement in the same transaction,
  and rolls back a later default drop. Prepared binary output checks the
  original missing value, a bound update, and the default for a new row.
  Standalone SET and DROP DEFAULT in transaction blocks use the existing
  staged column-default implementation. The simple-protocol migration also
  verifies that a failed insert rolls back a preceding DROP DEFAULT in the
  same query string. Table migration DDL inside a savepoint remains gated
  on catalog storage rollback. Both paired client matrices passed all 94 scenarios
  per engine, and the transactional catalog and recovery suite passed.
  The owned-server client fixture verifies that both Python drivers reconnect
  after immediate restart and recover only committed writes. Psycopg 3
  also prepares a fresh binary query on the new connection.
  The pg-lisp client compatibility workflow is configured for source
  pushes and pull requests. It retains the paired matrix report, SQL
  and wire traces, and server logs. It also runs the binary-value and
  extended-query checks, the paired DML and RETURNING fixtures, and
  the suspended portal lifecycle and spill checks. The workflow passes
  actionlint 1.7.7. GitHub lists only the upstream workflow for this fork,
  and the client workflow is still local. After the Bind and relation
  lookup refactors, psql 16.15 and 20devel each passed all 109 scenarios
  per engine with parity required and the C regex adapter unset.
  The local psql 16.15 and 20devel matrices each
  passed 104 scenarios per engine after the catalog invalidation and
  named-call changes. Both matrices passed all 104 scenarios per engine
  again on the Common Lisp regex base with the C adapter absent.
  The local matrices then passed all 107 scenarios per engine with
  the planner-support query and the integer B-tree operator and support
  listings. All three rendered outputs matched C byte for byte with
  both psql versions.
   The full paired binary-values fixture passed on the current checkout,
   including prepared parameter inference, repeated binds and portal recovery.
   The extended-protocol workflow command passed again after selective
   catalog acceptance, with 1,614 paired comparisons, concurrent DDL
   checks, and persisted defaults and sequence state verified after restart.
   The same checkout passed 108 paired DML cases, 26 controlled
   concurrency cases, RETURNING portal and restart checks, and the
   suspended portal lifecycle fixture.
  The local workflow command now also fails on byte differences in stable
  psql rendered output. The matrix retains rendered output separately from
  echoed SQL and diagnostics. All 94 scenarios passed per engine, with
  exact rendering for 34 scenarios on psql 20devel and 31 on psql 16.15.
  The text-signature `\df+` listing for initcap, lower, and upper checks
  their canonical metadata and exact rendering on both clients. Remaining
  rendering differences include complex view definition formatting, database
  bootstrap and locale metadata, physical relation sizes, and the set of
  available types in wildcard listings.
  Pretty view definitions for constant projections without FROM use the
  PostgreSQL target layout and catalog literal and identifier spellings.
  Both psql matrices compare a multiline view containing integer, boolean,
  text, numeric, NULL, an explicit cast, and quoted aliases byte for byte.
  The fixture also covers DISTINCT, a constant WHERE, and OFFSET before
  LIMIT in the generated SQL.
  Constant ORDER BY keys render the resolved expression also when the input
  used an alias or ordinal. Integer sort literals retain their type labels
  to distinguish them from ordinals. Paired checks cover both DISTINCT and
  ordinary SELECTs, descending order, explicit NULL placement, and
  clause ordering through the psql listing.
  The integer-width pg_get_viewdef overload wraps these targets by UTF-8
  byte length, including exact fit, overflow, and disabled wrapping.
  The ordinary and false forms use the same target layout for supported
  constant projections and preserve PostgreSQL's extra cast parentheses.
  The bound query renderer still supplies SQL for more complex views.
  Bootstrap now creates the replication-slot root with private permissions
  under a group-writable umask. A live check under umask 0002 confirmed
  fresh startup and rejection of an existing group-writable slot root.
  The launcher also masks group and other write permissions for the rest
  of the server-created paths. Both 94-case client matrices passed under
  inherited umask 0002, as did the extended-wire, DML, RETURNING, portal
  lifecycle and transactional catalog workflow fixtures.
  The current worktree passes the workflow's 67-case local parity run
  with the pinned clients, along with the paired extended-wire and
  DML/RETURNING suites and suspended portal lifecycle checks. The same
  local run passed the workflow's native regex, scheduler, restart,
  promotion, mandatory freeze, and paired relation-option checks.
  The workflow also runs the transactional catalog and routine suite,
  including crash recovery of committed functions and typed defaults.
   The current local matrices passed all 92 scenarios on each engine with
   psql 20devel and psql 16.15, using psycopg 3.2.9 and psycopg2 2.9.11
   in both runs. The psql 16.15 matrix passed again after aggregate
   binding and deparsing changes.
  The workflow force-compiles pg-lisp with compiler warnings treated as
  errors and checks the launcher before the server readiness timers start.
  It retains both outputs in the build log. The shell fixtures use the
  same pinned Python interpreter as the client matrix.
  The workflow fixes the process locale to C for reproducible client
  diagnostics. Its definition passed actionlint. A local replay with
  the latest inet signatures passed all 169 scenarios per engine under
  both psql 16.15 and 20devel with the pinned Python clients. On both
  runs, native Lisp regex matched all 206 output lines and 19 diagnostic
  lines from C.
  The workflow retains the native regex test log and both client matrix
  summaries as artifacts even when a command fails. Actionlint and a
  shell check confirmed the logging pipelines preserve failure status.
  Both psql versions passed all 169 scenarios per engine again after
  the frozen-range startup survey change, with identical regex output
  and diagnostics against C.
  A clean-cache strict build on the pinned SBCL exposed a logical DDL
  flag referenced before its declaration by index analysis. The
  declaration now precedes its earliest consumer. The strict build and
  launcher check passed from a second empty cache.
  The transactional catalog and routine recovery suite passed from that
  cache. The workflow kept its logs in the artifact directory and used a
  short temporary path for the protected Unix-domain socket.
  The paired DML suite also passed from that cache with the workflow's
  long artifact directory, including 108 DML cases, 26 controlled
  concurrency cases, RETURNING portal checks and restart recovery.
  The local strict compile and launcher check passed with the workflow's
  pinned SBCL 2.6.10.334-ab0880140 and with SBCL 2.6.11.47-a591e0ae1.
  Against a clean C PostgreSQL 20devel build, both client matrices passed
  94 scenarios per engine with psql 20devel and 16.15 and the pinned
  Python clients. The paired extended-wire, DML and RETURNING checks,
  suspended portal fixture, routine recovery, and both maintenance
  fixtures also passed in the same local build.
  After the executor module split, the owned-server matrices with psql
  20devel and 16.15 each passed 99 scenarios per engine with psycopg 3.2.9
  and psycopg2 2.9.11. All selected psql outputs matched byte-for-byte
  (36 with 20devel and 33 with 16.15).
  After moving the bit codec ahead of the heap module in ASDF, an
  empty-cache local build reported no compilation warnings. The same cache
  passed all 67 paired client scenarios and the native transactional catalog
  and crash-recovery suite.
  The 87-scenario catalog and wire baseline was also checked locally with
  the paired extended-wire, DML and RETURNING suites, the suspended portal
  lifecycle suite, and the paired relation-option and threshold-reload suite.
  The scheduler, restart, promotion and mandatory freeze suite also passed.
  The transactional catalog and routine recovery suite exited successfully
  after a separate ASDF cache was warmed before launch. The initial parallel
  run in the default cache failed to load a FASL while servers were starting.
  DML RETURNING Bind validates its result shape and chooses output formats
  from the same prepared plan that Execute will use.
  Live instrumentation counted one analysis per Bind for integer and
  varchar(127) INSERT RETURNING statements.
  A Bind-only run used three fresh samples of 2,048 Binds per engine.
  Integer and varchar(127) INSERT RETURNING and a joined UPDATE RETURNING
  used 20.5×, 21.9× and 29.3× C CPU. Lisp allocated 21.6, 24.4 and
  43.1 MiB, respectively, and peak RSS was 143–158 MiB (9.1×–10.0× C).
  Its server log is copied out before the disposable data directory is
  removed.
  The matrix report retains the scenario name and source location for
  driver assertion failures, alongside the captured trace. The runner
  collects the other scenarios and returns a failing parity status.
  A paired migration scenario verifies rollback of an added bigint column,
  commit of a backfilled default, NOT NULL enforcement and an index, and
  continued use of a prepared binary query across the committed change.
  Inline ADD COLUMN NOT NULL preserves a named constraint and uses the
  immutable non-NULL missing value for old rows. Without a non-NULL
  missing value, it validates old rows before publishing the descriptor.
  The paired migration changes the insert default in the same ALTER TABLE
  and verifies that it neither replaces the original missing value nor
  makes a new NOT NULL column valid when old rows would read NULL.
  Forward-only transaction cursors share the wire portal registry. Both
  Python drivers can declare and fetch a table-backed cursor with a bound
  parameter, and psycopg 3 can describe the SQL-declared portal. Both also
  pass the original inline multi-row VALUES cursor scenario. VALUES resolves
  a common type across each full column before planning the row append.
  NO SCROLL cursors support forward absolute FETCH and MOVE, including
  the initial zero-position no-op. The paired cursor scenario checks
  streaming and cached cursors, end-of-cursor positioning, and failure
  after a backward absolute request. A negative target drains the
  remaining rows before the backward-scan error, matching C.
  Psycopg 3 can fetch binary integer results from a declared cursor. FETCH's
  protocol formats override the cursor's default for that command only.
  A preexisting SQL cursor keeps its position after unrelated errors and
  rollback to a savepoint. Rollback removes cursors declared later, and a
  cursor that failed during FETCH remains failed until closed, including
  a rejected scan direction. The same savepoint rules retain an already
  suspended protocol SELECT portal. Paired wire tests verify resumption,
  removal of a later portal and persistence of an execution failure.
  Protocol RETURNING and materialized FETCH portals also retain their
  unread rows after an unrelated savepoint error. The paired test checks
  RETURNING streams started on both sides of a savepoint, including
  retained output when rollback removes the underlying inserted tuples.
  A protocol portal materializes its SQL FETCH once in a spillable store. Paired wire
  tests check bounded delivery, exact-limit suspension, and resumption
  after the SQL cursor advances and closes. Explicit SCROLL cursors cache rows
  on demand and support backward traversal, absolute and relative positioning,
  and MOVE. The live fixture verifies reverse reads after spill and independent
  ownership when a spilled wire FETCH outlives its SCROLL cursor.
  WITH HOLD spools outstanding rows before commit and releases the live
  snapshot. The held cursor survives later transactions and retains its
  position. Rollback of its declaring transaction and failed materialization
  prevent publication. Forward-only held cursors store only unread rows.
  A logical offset preserves absolute positioning and zero-count MOVE
  after commit. The lifecycle fixture checks a partially and fully
  consumed wide cursor at 64 KiB work memory with spilling disabled.
  The paired fixture covers explicit and automatic
  commit, scrolling after commit, and recovery from a failed materialization.
  The lifecycle fixture forces a spill at commit, verifies that the live
  snapshot is released, truncates the source from another backend, reads the
  original rows, and checks that CLOSE removes the temporary files.
  A materialized held cursor stays registered for cleanup without blocking
  code reload. The lifecycle fixture reloads the server while the spilled
  cursor remains open, then reads from it.
  Omitting SCROLL defaults according to the plan's backward-scan support.
  Paired cases cover table scans, FROM functions, VALUES, sorted LIMIT,
  SELECT-list set-returning functions, constant results, and aggregates.
- [x] Tune binary cursor delivery and ordered aggregates against the 3× CPU
  and ready-relative RSS growth targets.
     At `977b2355b3a`, the qualified image settings below passed all
     32 groups across disk and tmpfs with 50,000 rows, ANALYZE and
     64 KiB or 4 MiB work_mem. The 128 fresh pairs used five samples
     per disk group and three per tmpfs group. Median client CPU was
     1.93–2.77× C and RSS growth was 0.42–1.39× C. Median ready,
     peak and growth ranges in MiB were 13.75–13.96, 26.65–80.89 and
     12.77–67.06 for C and 64.72–64.83, 75.82–95.64 and 11.04–30.89
     for Lisp. Lisp allocated 1.94–32.55 MiB in the client phase.
     A 20,000-row holdout added UTF-8, shared bytea and interleaved
     text aggregates. All ten analyzed groups passed. Without ANALYZE,
     seven exceeded 3× CPU on both the parent and the revised image.
     Keep unanalyzed plan selection as a separate performance follow-up.
     See `/var/tmp/p13.vvElT5/` for the reports and phase measurements.
     The `7aa4b2d1f92` benchmark image built with
     `--server-image --defer-simd --gc-threshold-kib 9728`
     met both targets in all 16 groups on disk and tmpfs.
     The matrix covers int4, int8, ASCII127, mixed and dense
     UTF-8 cursors, and ordered bytea aggregates at 64 KiB
     and 4 MiB work_mem. This is the qualified benchmark
     setting.
     At `b7d6014241b`, 30 fresh pairs across five client cases and
     two work-memory budgets passed exact results after ANALYZE.
     Median client CPU was 1.97–2.91× C and median peak RSS was
     2.84–3.84× C. Both ASCII127 cursor groups met both targets.
     In the other eight groups, setup had already exceeded the
     peak RSS budget. See
     `/var/tmp/pg-lisp-p12-p13-exact-baseline.jSBcuS/summary.txt`.

     The posting-scratch commit passed 30 fresh pairs across int4,
     int8 and ASCII127 cursors and two ordered bytea cases at
     64 KiB and 4 MiB work_mem. Median client CPU was
     1.91–3.0044× C, with only the 4 MiB int4 cursor just
     above 3×. Peak RSS was 2.87–3.83× C. Both ASCII127
     cursor budgets met the RSS target. Most peak RSS was
     already present before fetching or aggregation.
     See `/var/tmp/pg-lisp-p13-posting-cell-client-matrix.cVnhXl/`.

     A follow-up `smaps` census ran one C/Lisp pair each for the int4,
     int8 and ASCII127 cursors and the interleaved bytea aggregate, with
     50,000 rows, 64 KiB work_mem and ANALYZE. Before setup, the Lisp
     process had 51.45 MiB of RSS in the core mapping and 11.84–11.96 MiB
     in unnamed anonymous mappings. Setup raised the core mapping to
     58.20 MiB and anonymous RSS to 36.90–48.56 MiB. By the end of the
     client phase, the core mapping was 58.39–58.64 MiB and total peak
     RSS was 101.96–110.24 MiB. These mapping totals include private
     pages in the core mapping. The census separates the persistent
     image footprint from setup growth and gives both independent
     measurements for evaluating an image-size or allocation change.
     See `/var/tmp/pg-lisp-p13-rss-maps.wFyUWw/`.

     A client-phase allocation census at `6d6131dd41a` covered four
     cursors and three ordered aggregates at 64 KiB and 4 MiB.
     All fourteen 50,000-row result checks passed. In the ASCII127
     aggregate, result UTF-8 conversion accounted for 37–47% of
     sampled allocation and heap-row text decoding for 24–31%.
     The client raised the observed peak from about 116 MiB to
     123–124 MiB. Short bytea and UTF-8 aggregates added at most
     1.5 MiB above their setup peak. These are profiler runs, so
     their timing and RSS should be compared only against runs
     with equivalent instrumentation. Logs and replay are under
     `/var/tmp/pg-lisp-p13-current-client-allocation-profile.2Nygcs/`.

     A wire-output trial reused a bounded UTF-8 scratch vector to
     preflight and send rendered strings while preserving byte counts,
     CRCs, and encoding errors. The REPL matched 90 combinations of
     character widths, displaced strings and chunk boundaries; three
     existing Rove checks passed. The first 56 same-image pairs
     matched all client results. ASCII127 allocated 12.25 MiB less
     and used 8.5–10.6% less CPU. A 25% CPU increase for short UTF-8
     at 4 MiB did not repeat in the 40-pair holdout run.
     In the holdouts, ASCII127 and wide Latin text used 7.0–7.4% and
     2.4–3.6% less CPU, respectively. Wide mixed UTF-8 allocated
     10.16 MiB less but used 2.6–2.7% more CPU at both budgets. Peak
     RSS increased by 1.31 MiB for ASCII127 at 64 KiB and changed
     by less than 0.1 MiB elsewhere. The trial stayed out of production.
     The replay and reversible patch are under
     `/var/tmp/pg-lisp-p13-rendered-wire-scratch-ab.KToaFK/` and
     `/var/tmp/pg-lisp-p13-rendered-wire-scratch-holdouts.wLAKRq/`.

     A flat in-memory store for bounded scalar FETCH saved
     2.37–2.40 MiB of client allocation in each admitted group,
     across 60 same-image pairs at 50,000 rows. Median client CPU
     fell 5.78–7.88% for the int4 and int8 cursors at both memory
     budgets, 4.27% for ASCII127 at 4 MiB, and 2.78% for mixed UTF-8
     at 4 MiB. Peak RSS changed by at most 0.10 MiB in those groups.
     The narrower memory budget kept both text cursors on the
     spool path, and the ordered-aggregate controls kept their
     existing path. The trial passed bounded replay after cursor
     close, binary int8 endpoints and NULL, failure before the
     first DataRow, and a checked spill of a wide unbounded result.
     See `/var/tmp/pg-lisp-p13-scalar-fetch-owner-qualified-ab.j1pejS/`.

     The production build passed 36 fresh C/Lisp pairs. All twelve
     groups met the CPU target at 1.90–2.70× C. Peak RSS was
     2.11–3.85× C, with only the ASCII127 and mixed UTF-8 cursors
     meeting the RSS target at both budgets. The runtime lends a
     reusable projection row only to the exact scalar receiver.
     The SCROLL cache retains independent rows, and its forward
     and backward results match C. The live comparison also covered
     growth when a large FETCH request returned fewer rows, binary
     int8 and NULL, and an error before any DataRow. All 2,222
     Rove checks and the portal lifecycle suite passed, including
     reload, snapshot, shared temp quota, and cleanup.
     See `/var/tmp/pg-lisp-p13-scalar-fetch-production-ab.nP6fyA/`.

     The scalar FETCH budget now accounts for the one-column scratch
     row and both value vectors during growth. The projection scratch
     lives only for the matching receiver's slice, so a suspended
     source cursor does not retain its last value through that scratch.
     The boundary test covers both sides of the 64 KiB budget and
     keeps the 512-row int8 case admitted. All 2,223 Rove checks and
     36 fresh C/Lisp performance pairs passed. Client CPU medians
     were 1.90–2.74× C and peak RSS was 2.11–3.87× C.
     See `/var/tmp/pg-lisp-p13-scalar-fetch-boundary-ab.TGnOLC/`.

      Twelve fresh C/Lisp pairs measured mappings at each phase
      boundary. The Lisp server began population at 65.7–65.8 MiB.
      The two integer cursors and two short ordered aggregates
      peaked at 97.3–97.6 MiB during setup and 101.4–102.3 MiB by
      the end of the client phase. Their 3× C ceilings were
      79.8–85.9 MiB. Full GC after all timed work reduced current
      RSS to 67.0–70.5 MiB across all cases, reclaiming 32.6–43.3
      MiB in anonymous mappings. The post-GC reading is current
      RSS and does not change the recorded peak. All client result
      checks passed. Replay and maps are under
      `/var/tmp/pg-lisp-p13-rss-reclaim.feqM0D/`.

      A same-image sweep set the GC interval to 16, 32, or 64 MiB
      before population. All 72 exact-result runs passed across the
      six workloads and both work_mem settings. Relative to the
      32 MiB benchmark-image default, 16 MiB lowered median peak
      RSS by 6.7–16.1 MiB in every group. The integer cursors and
      short aggregates still exceeded their measured C ceilings at
      3.19–3.38× peak RSS. The 64 KiB ASCII127 client used 40.7%
      more CPU in the two pairs. The 64 MiB arm raised the two wide
      cursor peaks by 24.2–26.8 MiB. The sweep left the default in
      place. The C ratios use the preceding one-sample-per-group
      census. See `/var/tmp/pg-lisp-p13-gc-interval-ab.c3ypzm/`.

      A setup-only sweep used 12, 16, or 32 MiB for population and
      restored 32 MiB before ANALYZE and the client phase. All 72 runs
      passed exact result checks. At 12 MiB, peak RSS through the client
      fell 7.0–18.1 MiB across all twelve groups. The narrow groups
      still used 3.06–3.28× the earlier C peak RSS. Combined setup and
      client CPU changed −1.65% to +3.14%, although the short bytea
      client phase used 27.5% more CPU at 4 MiB work_mem. Defaults
      stayed in place. See `/var/tmp/pg-lisp-p13-setup-gc-ab.1sYmd4/`.

      A follow-up used 8, 10, 12, and 32 MiB for setup and fresh C
      controls. All 120 runs passed. At 8 MiB, the peak fell
      11.0–20.0 MiB across all twelve groups. The four integer cursor
      groups peaked at 81.9–82.8 MiB, or 3.03–3.07× C. The four
      short aggregate groups still reached 3.09–3.18× C. Client CPU
      remained within 3× C in eleven groups. The mixed UTF-8 cursor
      at 4 MiB work_mem reached 3.14×. The int4 groups already hit
      their final peak during setup. See
      `/var/tmp/pg-lisp-p13-setup-gc-qualification.vnLAAZ/`.

      All 120 runs passed in a second comparison with 6 or 7 MiB
      retained through the client phase. At 6 MiB, both targets
      held in six of twelve groups. The four integer cursor groups
      still used 3.05–3.16× C peak RSS. The two short aggregates
      met both targets at 4 MiB work_mem and missed peak RSS at
      64 KiB. At 7 MiB, three groups met both targets. The 6 MiB
      arm also used 21.5% more combined setup and client CPU for
      the 64 KiB int4 cursor. Defaults stayed in place. See
      `/var/tmp/pg-lisp-p13-runtime-gc-qualification.gp8TuP/`.

      Each of the six 50,000-row fixtures made 135 packed B-tree leaf
      splits during population. The statement's retired WAL page pool
      was active but empty at every split. Reusing the available pool
      at those call sites would have saved none of the 270 sibling
      page allocations per fixture. All six client result checks passed.
      See `/var/tmp/pg-lisp-p13-split-pool-census.JxJoLm/`.

      A scratch buffer for directly encoded B-tree leaf entries
      matched page bytes through 96 mixed-key REPL inserts and passed
      five focused Rove checks. All 36 same-image pairs returned
      exact results. Setup allocation fell 1.47–1.56 MiB per 50,000
      rows on the five workloads using the indexed generated-insert
      path. The mixed UTF-8 expression remained on the scalar path.
      Setup peak RSS stayed within 0.16 MiB on the admitted groups,
      but the two int8 client CPU medians rose 13.4% and 13.8%.
      The prototype was reverted. Replay and patch are under
      `/var/tmp/pg-lisp-p13-leaf-entry-scratch-ab.knGaZZ/`.

      Generated INSERT SELECT can batch built-in text concatenation
      with integer-to-text conversion. The plan still rejects table
      sources and routine calls inside those expressions. In 36
      same-image pairs the mixed UTF-8 cursor setup allocated about
      133 MiB less and used about 60% less CPU at both memory settings.
      In 24 corrected C/Lisp/Lisp holdout trios covering int4 and int8
      indexes and an unindexed heap, setup allocation fell 58–111 MiB
      and total CPU including setup fell 51–60%. Client peak RSS
      changed by −4.7 to +4.9 MiB. All result checks passed.
      The first holdout run used an arithmetic series bound that
      kept both Lisp arms on the scalar path.
      See `/var/tmp/pg-lisp-p13-inline-text-expressions-ab.hhbNKt/` and
      `/var/tmp/pg-lisp-p13-inline-text-holdout-ab.3aPFTS/`.

      The enabled code passed 24 fresh C/Lisp pairs, all 2,228
      Rove tests and paired DML recovery. Client CPU medians were
      1.86–3.99× C and peak RSS was 2.47–3.90× C. The wide ASCII
      and wide UTF-8 cases met both targets at both work_mem settings.
      The two short UTF-8 cases still exceeded the RSS target.
      See `/var/tmp/pg-lisp-p13-inline-text-production-c.b1rCHi/`.

     Allocation sampling during population on a fresh image found
     `make-page` in 12.6–13.8% and `buf-read` page copies in about 11%
     of samples for the int4, int8 and interleaved bytea and text cases.
     For the int4 case, list allocation inside the batched heap insert
     accounted for 6.1% of all samples. This includes the returned TIDs
     and offsets collected for page publication. The mixed UTF-8 cursor
     spent a larger share on string concatenation and UTF-8 encoding.
     The six profile runs also passed exact client result checks.
     See `/var/tmp/pg-lisp-p13-current-setup-allocation-profile.ucwzJo/`.

     A heap batch trial counted inserted rows directly and retained
     per-page offsets only for savepoint undo. Both focused Rove tests
     and 36 paired Lisp client comparisons passed with separate saved
     images, six workloads, and 64 KiB and 4 MiB work_mem. Setup
     allocation fell 0.74–0.77 MiB on the five workloads using the
     batch path. All twelve client peak RSS medians rose by 0.08–5.38
     MiB. Client CPU rose by 8.81% and 9.35% for int8 at the two
     budgets. The ordinary heap publisher stays in place. The report
     and replayable patch are in
     `/var/tmp/pg-lisp-p13-heap-batch-offsets-ab.cEa0ur/`.

     A second trial reused the unchanged private leaf from a failed
     insertion probe when the full B-tree descent reached that same
     block under the writer lock. Four focused Rove tests passed,
     including byte-for-byte comparison of routed and ordinary trees.
     In 36 cold pairs with separate images, setup allocated 1.01–1.06
     MiB less across all six cases. Client peak RSS changed by −4.57
     to +0.43 MiB. Int8 client CPU rose by 8.45–10.87%, a similar
     change to the unrelated heap-offset trial. These CPU results
     need a same-image control to isolate the source change. See
     `/var/tmp/pg-lisp-p13-btree-failed-probe-reuse-ab.AiaPIn/`.

     A 24-pair control built the same server revision from the main
     checkout and a detached tmpfs checkout. Int8 client CPU differed
     by +1.66% at 64 KiB and −0.56% at 4 MiB. Peak RSS differed by
     0.55–0.69 MiB across all eight groups. The checkout path alone
     did not reproduce the int8 slowdown.
     See `/var/tmp/pg-lisp-p13-image-path-control-ab.OOJOw6/`.

     Sixty same-image pairs isolated the failed-probe reuse and
     recorded GC CPU. Exact client results passed across all six
     cases and both memory budgets. Setup allocated 1.00–1.09 MiB
     less and median peak RSS during the client phase changed by
     −0.30 to +1.00 MiB. Int8 client CPU still rose 4.92% and
     7.29%, with a median 1.89 and 1.99 ms more client-phase GC.
     The trial stays out of production. Its report and replayable
     patch are in
     `/var/tmp/pg-lisp-p13-btree-failed-probe-same-image-ab.D4JoAX/`.

     A 72-run diagnostic compared maintaining the fixture's primary-key
     index during population with loading the same rows first and
     building an equivalent unique index afterward. Both engines
     passed the six exact-result client workloads in three samples
     per setup. Building after population reduced C setup CPU by
     about 32–40%. Lisp setup CPU rose 118–300% and allocated another
     486–498 MiB, with peak RSS changing by −4.69 to +7.44 MiB.
     Keep incremental index maintenance in the qualification fixture.
     See `/var/tmp/pg-lisp-p13-client-index-population-order.5AYptR/`.

     Ordinary index builds now reuse retired WAL page copies and the
     per-batch scratch maps across inserted entries. In 18 same-image
     comparisons per variant, recycling saved about 430 MiB per
     50,000-row build across all six fixtures. Setup CPU fell
     8.2–10.9% in five cases and rose 1.6% in the sixth. Peak RSS
     rose by 0.05–1.66 MiB. A separate maximum-key trial saved
     about 38 MiB and 13.9–27.5% setup CPU while increasing peak
     RSS by 4.6–6.7 MiB. The build retains the existing uniqueness
     scan. All 54 runs passed exact client checks, and all 2,213 Rove
     tests, index-build contention, uniqueness concurrency and WAL crash recovery passed
     with recycling compiled in. See
     `/var/tmp/pg-lisp-p13-deferred-index-max-key-ab.hXJ15O/` and
     `/var/tmp/pg-lisp-p13-index-build-recycle-verified.lbBvDN/` and
     `/var/tmp/pg-lisp-p13-index-contention-current.kCa0N3/`.

     With recycling enabled in both arms, the maximum-key check
     passed 36 more exact client pairs. Ascending heap order saved
     29.3–32.9% setup CPU and about 37.6 MiB of allocation. Shuffled
     order kept setup CPU within 0.8% and allocated another
     2.7–2.8 MiB. Ascending setup peak RSS rose 4.5–5.0 MiB, and
     shuffled peak RSS rose in five of six workloads. The maximum-key
     trial stayed out of production. See
     `/var/tmp/pg-lisp-p13-recycled-index-max-key-ab.IR7qGT/`.

     Inlining the canonical heap-row layout guard in a matched
     same-image trial passed 30 exact client pairs. Median client
     CPU changed by −1.9% to +1.8% with flat allocation. The guard
     remains a separate call. See
     `/var/tmp/pg-lisp-p13-inline-canonical-row-gate.Nj4Rts/`.

     A follow-up inlined the existing XID-field reader inside the
     heap visibility callback. All 30 pairs passed exact checks.
     Client CPU changes ranged from −2.8% to +1.0%, with ordered
     bytea down 1.8%. Peak RSS rose 0.48–1.55 MiB in every group.
     The trial stayed out of production. See
     `/var/tmp/pg-lisp-p13-inline-page-visibility-word.SEjdJc/`.

     Unbounded x86-64 range cursors now decode up to 32 plain
     singleton TIDs under one pin. Posting lists, segmented entries,
     dead slots and malformed entries use the scalar path at the next
     pull. The refill stores only packed TIDs and advances the frame
     as each is consumed, so a detached clone starts at the unread
     slot without retaining the original leaf. In same-image
     prototype comparisons, indexed single and shared bytea used
     23.6% and 19.0% less client CPU. Indexed int4, int8 and UTF-8
     text used 11.0–18.4% less across both budgets. Indexed ASCII127
     changed by −6.1% and +0.2%, and bytea127 used 1.7–4.9% less.
     Allocation was effectively flat and paired peak RSS usually
     increased. All completed pairs passed exact-result checks.
     See `/var/tmp/pg-lisp-p13-live-leaf-refill-ab.hTbVJ9/`,
     `/var/tmp/pg-lisp-p13-live-leaf-refill-indexed-holdouts.t0fvJA/`,
     `/var/tmp/pg-lisp-p13-live-leaf-refill-wide-holdouts.CMNQ3I/`
     and `/var/tmp/pg-lisp-p13-live-leaf-refill-bytea127-holdout.HhE1xq/`.
     The page-free puller passed all 2,214 Rove tests, the
     100,000-row range and writer probes, portal lifecycle and
     DML restart. All 60 paired C comparisons passed exact results
     at 50,000 rows. Indexed ordered bytea measured 2.58–2.59× C
     CPU and shared ordered bytea measured 2.29–2.42×. Eleven of
     twelve groups met the CPU target. The int4 cursor at 4 MiB
     used 3.06× C. Only the two interleaved ASCII127 groups met the
     peak RSS target. See
     `/var/tmp/pg-lisp-p13-leaf-batch-final.XrvAwW/`.
     A 54-pair exact-commit confirmation put the int4 cursor at
     2.89× C CPU at 64 KiB and 2.96× at 4 MiB. Int8 and ASCII127
     also met CPU at both budgets. The integer cases still missed
     peak RSS. A one-column packed binary FETCH encoder matched
     96 direct comparisons and 20 live pairs. Median CPU rose
     4.2% on int4 and 0.6% on int8, and fell 6.8% on ASCII127.
     The existing encoder stays in place. See
     `/var/tmp/pg-lisp-p13-leaf-batch-cursor-cpu-confirmation.0a07Hc/`
     and `/var/tmp/pg-lisp-p13-one-field-binary-fetch-ab.gViyq6/`.

     At `078a314dae7`, the five default client workloads passed 50
     cold pairs against C at 64 KiB and 4 MiB. Indexed ordered bytea
     used 3.10× and 3.12× C CPU. The other eight medians met the
     CPU target at 1.89–3.00×. Only the two ASCII127 groups met the
     peak RSS target, at 2.90–2.91×. All other groups exceeded their
     workload's 3× RSS ceiling during setup. See
     `/var/tmp/pg-lisp-p13-index-recycle-client-qualification.XdLsud/`.

     At `7bcdca655ed`, 48 paired client checks at 50,000 rows
     passed with 64 KiB and 4 MiB work memory. Autovacuum was disabled
     for the test tables. CPU medians were 1.82–3.16× C. Ordered
     bytea at 64 KiB reached 3.16× and measured 3.01× in a five-sample
     repeat. The integer cursors and ordered short text all met
     the CPU target in the repeat. Six of sixteen workload and
     budget groups met the 3× peak RSS target. In every missed group,
     populating the table had already exceeded that group's complete
     client-workload memory budget. See
     `/var/tmp/pg-lisp-p12-p13-current-performance.D20s39/`,
     `/var/tmp/pg-lisp-p13-current-client-holdouts.6moQwv/`, and
     `/var/tmp/pg-lisp-p13-current-close-cpu-repeat.y89BWY/`.

     A 24-run RSS census checked int4, int8, ordered bytea and
     ASCII127 at 2,000, 20,000 and 50,000 rows. At 50,000 rows,
     populating the three narrow tables increased Lisp anonymous
     PSS by 25.1–25.4 MiB and shared PSS by 6.2 MiB. ASCII127 added
     36.8 MiB anonymous and 6.5 MiB shared PSS. File-backed PSS was
     stable. The C backend added about 0.5 MiB anonymous PSS for
     each input. Lisp RSS after the narrow client operations was
     102.1–102.7 MiB, up from 97.9–98.1 MiB after population.
     See `/var/tmp/pg-lisp-p13-current-client-rss-census.srdrdg/`.

     An isolated saved-image trial replayed the same pinned FASLs while
     deferring the full SB-SIMD contrib. Both images started, passed the
     regex smoke check, and matched exact results in 18 client pairs at
     50,000 rows. Deferred loading in a separate process also passed.
     The replay image was 14.0 MiB smaller and reached readiness with
     3.0 MiB less peak RSS. Client high-water fell 4.2–4.4 MiB in five
     groups and rose 0.5 MiB for mixed UTF-8. Median client CPU changed
     by −4.9% to +0.8%. This was an attribution trial using identical
     FASLs, with no change to the production loader. See
     `/var/tmp/pg-lisp-p13-simd-client-pairs.HKpCGU/`.
     Removing the contrib from a production image must preserve the ARE
     vector probes, mixed-width UTF-8 validation and all native WAL CRC
     paths. The current qualified references span seven source files.
     The replay result measures image residency with identical kernels.
     The replay prototype left ASDF compilation and reload unverified.
     The explicit FASL load mode built a 14.0 MiB smaller image from
     unchanged compiler outputs without intercepting REQUIRE. Both
     Lisp arms used an 8 MiB setup collection interval and restored
     32 MiB before ANALYZE. Across 36 fresh C/Lisp/Lisp trios, the
     replay image lowered ready peak RSS by 2.68–2.76 MiB and client
     peak by 3.32–3.71 MiB. Nine of twelve groups met both targets.
     Mixed UTF-8 CPU was 3.01× and 3.22× C, and interleaved bytea at
     4 MiB peaked at 3.01× C. The native CRC smoke matched scalar
     verification, and the regex and exact binary client checks
     passed. See `/var/tmp/pg-lisp-p13-explicit-simd-client.kkDlRA/`.
     The supported `--defer-simd` builder passed a fresh ASDF
     compile, live SQL and code reload, and abrupt restart. The
     server started with the native kernels available and loaded
     the full contrib during code reload. See
     `/var/tmp/pg-lisp-p13-simd-live-reload.qFDsrY/`.
     An independent 36-trio run using images built by the command-line
     tool and the same collection intervals lowered ready peak RSS by
     2.68–2.73 MiB and client peak by 2.94–3.29 MiB across all twelve
     groups. Ten groups met both targets. Mixed UTF-8 at 4 MiB took
     3.17× C CPU and interleaved bytea at 4 MiB peaked at 3.002× C.
     See `/var/tmp/pg-lisp-p13-simd-builder-client.C4F9wo/`.
     Another 36 trios kept a 12 MiB collection interval from startup
     through client delivery. Ready peak fell by 3.51–4.16 MiB and
     client peak by 3.61–6.22 MiB across all twelve groups. All met
     the CPU target at 1.83–2.86× C. The 64 KiB int4, int8 and
     interleaved bytea groups still peaked at 3.035×, 3.034× and
     3.127× C respectively. See
     `/var/tmp/pg-lisp-p13-simd-builder-steady-gc.bWmLq0/`.
     Fixed 16, 24 and 32 MiB intervals met both targets in four,
     four and two of twelve groups respectively. At 16 MiB, all
     twelve met the CPU target and four met the RSS target. See
     `/var/tmp/pg-lisp-simd-gc-holdouts.uzaYP7/summary.txt`.
     A 36-trio comparison of exact commits `a7f9aad6a81` and
     `1e62ba56b76` used deferred SIMD and a fixed 12 MiB interval
     for both Lisp images. The later commit met both targets in
     eleven of twelve groups. Across all measured phases, its
     64 KiB int4 cursor peaked at 3.036× C, about 0.96 MiB above
     budget. Mixed UTF-8 peak RSS
     grew 2.75–3.93 MiB and remained within budget. Ordered bytea
     client CPU rose 14.3–17.6% and remained below 2.37× C. The
     native-kernel and exact result checks passed. See
     `/var/tmp/pg-lisp-p13-slim-exact.A5S9AI/summary.txt`.
     Forty follow-up trios measured GC time across four workloads
     and both work-memory budgets. Ordered bytea client CPU rose
     1.00 ms at 64 KiB and 0.76 ms at 4 MiB. The median client GC
     time delta was zero in both groups. The int4 cursor at 64 KiB
     peaked at 3.014× C, about 0.36 MiB over budget. All other
     measured groups met both targets. See
     `/var/tmp/pg-lisp-p13-exact-gc-attribution.gKCrse/summary.txt`.
     Commit `bc76d2cc4d0` staged indexed INSERT entries in the
     publisher's format and saved 1.48–1.54 MiB of setup
     allocations across 60 fresh trios.
     Median setup CPU changed by −2.77% to +2.24%, and peak RSS
     changed by −1.16 to +0.46 MiB. The 64 KiB int4 cursor still
     peaked at 3.026× C. The other eleven groups met both targets.
     Native kernel and exact result checks passed. See
     `/var/tmp/pg-lisp-p13-indexed-batch.w2FT55/summary.txt`.
     Reusing the terminal output vector for ordinary projections
     saved 2.24–2.38 MiB of setup allocations across 60 fresh
     trios. The int4 cursor peak grew 2.04 and 2.46 MiB at 64 KiB
     and 4 MiB. Ordered bytea client CPU reached 3.26× and 3.20× C,
     with 3.61 and 4.13 ms more client GC time in the paired medians.
     Exact results passed and the trial was reverted. See
     `/var/tmp/pg-lisp-p13-borrow-generated-projection.XjSpjt/summary.txt`.
     Reusing the indexed publisher's prepared list for tuple storage
     saved 0.71–0.86 MiB of setup allocation in each of 12 groups
     (36 fresh trios). The ordered bytea cursor at 64 KiB reached
     3.17× C client CPU and used 2.84 ms more client GC CPU. Exact
     results, paired DML restart and TOAST checks passed. The trial
     was reverted. See
     `/var/tmp/pg-lisp-p13-indexed-tuple-spine.Rkkgew/summary.txt`.
     Local workflow qualification with batched B-tree root metadata
     passed all 189 client scenarios on psql 20 and all 182 scenarios
     plus seven expected diagnostics on psql 16. Defaults and CHECK
     constraints, DML restart, portal lifecycle, window spill and
     cancellation, transactional catalog, freeze scheduling, reloptions,
     and LZ4 standby restart and promotion also passed. Logs are in
     `/var/tmp/pg-lisp-p13-indexed-route-local-workflow.fhOCgM/`.
     Phase accounting on the fixed 12 MiB route-cache holdouts
     found that the int4 cursors at both work-memory budgets and
     int8 at 64 KiB first crossed the RSS budget during setup in
     every failed sample. Median final overruns were 0.11–0.66 MiB.
     The other nine groups passed. See
     `/var/tmp/pg-lisp-p13-btree-batch-root.fr2P1U/peak-phases.txt`.
     Current 50,000-row setup profiles at 10 MiB attribute
     23–49% of allocation samples to B-tree insertion, 8–11%
     to batch key preparation, and 3–19% to heap-page compaction
     (inclusive call stacks). All six exact client results passed.
     The earlier compaction and key-reuse comparisons above
     measured the end-to-end effects of reducing those allocations.
     See `/var/tmp/pg-lisp-p13-current-setup-profile.KM2adw/`.
     At `bd7ba1bfaf5`, 60 fresh C/10 MiB/11 MiB trios paired
     all twelve client groups, five per group, with deferred
     SIMD and the selected interval from startup through delivery.
     The 10 MiB image met both targets in all twelve groups:
     1.98–2.75× CPU and 1.72–2.99× peak RSS. The smallest
     RSS margin was 0.40 MiB on the 64 KiB interleaved bytea
     group. At 11 MiB, all CPU targets passed, and the 64 KiB
     int8 and interleaved bytea groups were 0.25 and 0.39 MiB
     over the RSS budget. Exact client results and native runtime
     checks passed. These were opt-in benchmark images. See
     `/var/tmp/pg-lisp-p13-steady-gc10-11.INQZun/summary.txt`.
     A 60-pair backing-filesystem recheck of the same 10 MiB
     image met both targets in ten of twelve groups. The
     4 MiB mixed UTF-8 cursor used 3.059× C CPU; the 64 KiB
     interleaved bytea group peaked at 3.021× C RSS, 0.57 MiB
     over budget. Both integer widths passed at both work-memory
     budgets. Exact results passed and the runner cleaned its
     owned scratch directory. See
     `/var/tmp/pg-lisp-p13-steady-gc10-disk.TS2nIB/summary.txt`.
     In the disk client-phase allocation profiles, copying
     canonical heap fields into owned values accounted for
     82.6% of mixed UTF-8 samples. In interleaved bytea,
     the canonical reader accounted for 22.9%, sort-item creation
     for 18.9%, and compact spill-buffer creation for 13.8%.
     These are inclusive call-stack shares. The disk interleaved
     RSS overrun first appeared in client execution. All six
     profiled exact client checks passed. See
     `/var/tmp/pg-lisp-p13-disk-client-residual-profile.SqilA8/`.
     Commit `56d05f9c7cd` reused the compact run's spill buffer and saved
     0.28 MiB of client allocation, 1.34 MiB of peak RSS and
     2.30 ms of client CPU for interleaved bytea at 64 KiB in
     the 60-trio disk comparison. This group remained 0.09 MiB
     over the RSS target. At 4 MiB client allocation fell
     0.035 MiB. The unchanged narrow 64 KiB paths still exceeded
     the target in this run. Exact client results passed. See
     `/var/tmp/pg-lisp-p13-sort-spill-workspace.V7AYVg/summary.txt`.
     In 24 additional text and shared-aggregate holdout trios,
     64 KiB client allocation fell 0.12 MiB for multibyte text,
     0.28 MiB for bytea and 0.93 MiB for ASCII127. Their paired
     CPU changes were +0.55, −3.08 and −1.24 ms, respectively.
     At 4 MiB those three saved 0.035–0.047 MiB. Shared bytea
     was allocation-neutral. Seven of the eight groups met both
     targets, with the 64 KiB multibyte text group 0.03 MiB over
     budget. Exact results passed. See
     `/var/tmp/pg-lisp-p13-sort-spill-holdouts.KG6y9s/summary.txt`.
     A 60-trio disk comparison with the same 10 MiB image
     isolated the effect of the allocation and GC probes.
     With probes off, all RSS targets passed, with 0.035 MiB
     of headroom on the 64 KiB int4 cursor. The 4 MiB mixed
     UTF-8 cursor still missed CPU at 3.083× C. With probes on,
     all CPU targets passed and the 64 KiB int8 and interleaved
     bytea RSS cases missed by 0.08 and 0.14 MiB. Exact client
     checks passed. See
     `/var/tmp/pg-lisp-p13-measurement-overhead.D1uGOE/summary.txt`.
     An isolated 50,000-field REPL check kept UTF-8 validation
     and compared the existing owned subsequence, a speed-declared
     subsequence, and a typed byte vector filled by REPLACE. The
     ASCII and two-, three-, and four-byte fields matched exactly.
     The median copy variants saved at most 0.19 ms including
     validation, so the existing copy remains in place.
     Ten disk profiles each for mixed UTF-8, ASCII127 and int8
     kept the exact client result checks. Of 457 mixed UTF-8
     samples, packed prefix validation accounted for 7.2% of
     self samples and small DataRow encoding accounted for
     2.4%. See
     `/var/tmp/pg-lisp-p13-disk-client-cpu-repeat.BaTFHk/summary.txt`.
     Reusing the validation result for identical UTF-8 words
     sped up repeated two-, three- and four-byte runs in the
     REPL, but slowed nonrepeating inputs of the same widths.
     A single guarded prefix probe also slowed genuinely mixed
     spans. Keep the existing validator and pursue removing
     the allocation and copy between the scan and FETCH output.
     The initial reusable wire-buffer trial passed all exact
     client checks in 80 disk trios with allocation probes off.
     At 4 MiB, mixed UTF-8 FETCH fell from 3.064× C CPU to
     2.245×, ASCII127 from 2.747× to 2.127×, dense three-byte
     UTF-8 from 2.941× to 2.516× and dense four-byte UTF-8 from
     2.629× to 2.228×. All 16 trial groups met the CPU target.
     The 64 KiB int4 and int8 groups bypassed the buffer and
     exceeded peak RSS by 0.57 and 0.80 MiB respectively.
     The UTF-8 allocation pilot fell from 17.55 to 2.61 MiB.
     See `/var/tmp/pg-lisp-p13-fetch-arena-paired.9tZp2Y/summary.txt`
     and `/var/tmp/pg-lisp-p13-fetch-arena.Vgs72B/report.jsonl`.
     The reviewed path limits staging to compatible index scans
     and keeps the first row and fallback values in ordinary wire
     order. All 2,233 Rove tests passed. A binary portal regression
     passed on Lisp and C with empty text, NULL, external text and
     bounded replay after closing the SQL cursor. A targeted Lisp
     wire probe also verified rejection of a non-final varchar column
     and an injected error before any DataRow was sent.
     The reviewed source repeated those 80 trios on disk. At
     4 MiB, mixed UTF-8 ran at 2.250× C CPU, ASCII127 at
     2.069×, dense three-byte at 2.430× and dense four-byte
     at 2.236×. All 16 CPU groups passed. The two 64 KiB
     integer holdouts still missed peak RSS by 0.25 and
     0.22 MiB. See
     `/var/tmp/pg-lisp-p13-fetch-qualified.gBwcA0/summary.txt`.
     An 80-trio disk comparison on `7aa4b2d1f92` tested
     9 and 10 MiB collection intervals. All CPU groups passed
     at both settings. At 9 MiB the 64 KiB int4 and int8 groups
     had 2.02 and 1.62 MiB of RSS headroom, but interleaved
     bytea missed by 1.42 MiB. At 10 MiB only the 64 KiB int4
     group missed RSS, by 0.17 MiB. Exact client checks passed.
     See `/var/tmp/pg-lisp-p13-fetch-gc9-10.DeA4on/summary.txt`.
     A second set of 80 disk trios on the same revision passed
     both targets in all 16 groups at 9.5 MiB. The slowest group
     was dense three-byte UTF-8 at 2.845× C CPU. The smallest
     peak RSS margin was 1.77 MiB on the 64 KiB int8 cursor.
     The paired 10 MiB arm missed CPU on 64 KiB mixed UTF-8 at
     3.031× C, and passed all RSS groups. Exact client checks
     passed. See
     `/var/tmp/pg-lisp-p13-fetch-gc9p5-10.cxKUrG/summary.txt`.
     The tmpfs rerun used the same two images across 48
     trios. The 9.5 MiB interval met both targets in every
     group, with CPU at 1.881–2.761× C and peak RSS at
     1.139–2.946× C. The smallest RSS margin was 1.45 MiB
     for 64 KiB int8. Exact client checks passed.
     See `/var/tmp/pg-lisp-p13-fetch-gc9p5-tmpfs.9W0j3m/summary.txt`.
     Two follow-ups paired six 50,000-row workloads with fresh C.
     Replay with a 16 MiB collection interval during population reduced
     peak RSS by 12.8–15.8 MiB relative to the ordinary Lisp image.
     At 8 MiB, the reduction was 16.8–24.4 MiB. The ordinary 32 MiB
     interval was restored before ANALYZE. All six client CPU medians
     met 3× C in both follow-ups. Five of six client peak RSS medians
     met 3× C with the 8 MiB interval, and int4 remained at 3.10×.
     Setup CPU changed by −1.6% to +7.0% at 8 MiB. These experiments
     used an isolated replay image and benchmark-only collection
     settings. See `/var/tmp/pg-lisp-p13-simd-setup-gc-c.NKhRgS/`
     and `/var/tmp/pg-lisp-p13-simd-setup-gc-low-c.t1e7Cu/`.
     Reusing a statement-owned plain B-tree entry buffer removed
     1.46–1.58 MiB of setup allocation in each of six workloads.
     The trial reused the buffer for 49,865 leaf insertions per run,
     and all 30 five-arm comparisons matched C. The ordinary image's
     client peak changed by −2.31 to +0.08 MiB. On the replay image
     at 8 MiB setup GC, peak changed by −0.85 to +0.09 MiB and the
     ordered bytea client used 27.2% more CPU. The buffer trial stays
     experimental. See `/var/tmp/pg-lisp-p13-leaf-entry-scratch-c.m3106G/`.
     A current-image census found 50,000 scalar equality probes during
     mixed UTF-8 population and zero in the other five batched workloads.
     A successful scalar insert and a rejected duplicate each reached
     the counter. Reusing scalar probe handles would target the mixed
     workload and leave the int4 RSS shortfall unaffected. See
     `/var/tmp/pg-lisp-p13-probe-handle-checked-census.MZj41V/`.

     Six current CPU profiles checked 36 operations each at 50,000
     rows and 64 KiB. The indexed ordered-bytea query spent 60 of 79
     samples inside index scanning, including 14 in canonical heap
     row decoding. Interrupt polling had 6 self samples there, 10
     of 225 on the int4 cursor, 13 of 241 on int8, and 1.6–2.9%
     in the three interleaved aggregates. See
     `/var/tmp/pg-lisp-p13-current-client-cpu-profile.iGaTTj/`.

     A same-image fast path routed idle interrupt polls around the
     existing handler. All 54 pairs returned exact results, with
     four operations per measurement and nine pairs per workload.
     Median paired CPU changes ranged from −1.3% to +1.2% and
     allocation stayed within 0.05 MiB. The fast path stayed out of
     production. See
     `/var/tmp/pg-lisp-p13-interrupt-fastpath-ab.mrNgHz/`.

     Direct range iterators now reuse a private TID pair before
     copying its fields into the existing row vector. Across nine
     same-image pairs per case, indexed STRING_AGG saved
     3.03–3.06 MiB per four 50,000-row operations for one-byte
     bytea, 127-byte bytea, short UTF-8 and ASCII127. Exact binary
     result checks passed for all four. Median CPU changed by
     −4.7% to +3.2% across the indexed cases. The standard
     interleaved aggregates and integer cursor controls stayed
     within 0.07 MiB of baseline allocation. See
     `/var/tmp/pg-lisp-p13-index-tid-scratch-ab.qXZDkn/`,
     `/var/tmp/pg-lisp-p13-index-tid-scratch-indexed-holdouts.nDw63x/`,
     and `/var/tmp/pg-lisp-p13-index-tid-scratch-wide-repeat.RIqJnh/`.

     All 2,213 Rove tests passed, including caller-owned scratch
     over forward and backward plain and posting entries. A direct
     range counter saw all 10,000 TIDs and returned the expected
     aggregate. The older range-memory matrix stopped at its
     forced-index plan assertion for the equality case. Portal
     lifecycle and DML restart passed. The 25 cold C/Lisp pairs
     passed exact results, with ordered bytea at 3.06× C CPU and
     3.78× C peak RSS. The other four CPU medians met the target.
     See `/var/tmp/pg-lisp-p13-index-tid-scratch-qualified.C2pLU4/`
     and `/var/tmp/pg-lisp-p13-index-tid-scratch-functional.iKgJva/`.

     The range-memory harness now biases sequential-scan cost at the
     planner hook used by filtered and ordered scans. The writer
     probe pauses the current sequential heap reader. All 45 range
     cases and all three writer overlaps passed at both 10,000 and
     100,000 rows. At 100,000 rows and 10% selectivity, the bounded
     index returned 10 rows after visiting 10 TIDs on one heap
     page. The equality index visited 50,000 TIDs and 443 heap
     pages to return the same rows. See
     `/var/tmp/pg-lisp-p13-range-memory-qualified.FZrxVZ/`.

     The detached range spool now reuses a TID pair in both its
     compact and raw encoders. A same-image REPL comparison covered
     consecutive, mixed and shuffled TIDs with resident and forced
     spill budgets. Both directions replayed exactly, including
     the compact-to-raw fallback. Across six pairs per group, each
     measurement encoded 18,240 TIDs. Paired median allocation
     fell 272–291 KiB and CPU fell 2.2–6.5%. All 45 range cases
     and three writer overlaps passed at 100,000 rows, as did
     portal lifecycle with reload, snapshot and quota checks. See
     `/var/tmp/pg-lisp-p13-detached-tid-scratch-functional.xMASOQ/`.

     The TOAST probe and key encoding image passed 36 fresh paired
     client checks at 50,000 rows, with 64 KiB and 4 MiB work memory.
     All twelve CPU medians met the target at 1.63–2.82× C. Both
     ASCII127 workloads met both targets at each budget. Int4, int8,
     short text and bytea used 3.58–3.85× C peak RSS. Their setup
     medians were 101.35–102.26 MiB and the client added no more than
     1.48 MiB, so population remains the largest source of the peak.
     See `/var/tmp/pg-lisp-p13-current-cold-client.m5amoR/`.
     Setup-only profiles on the same image attributed 10.3–10.8% of
     allocation samples to copying pages before WAL ownership on
     int4, int8, short text and bytea, and 6.2% on both ASCII127
     workloads. The profiles excluded ANALYZE and client delivery.
     See `/var/tmp/pg-lisp-p13-current-setup-only-profile.2VBGfm/`.
     Giving WAL ownership of private B-tree split, rebuild and new
     root pages saved 3.11–3.23 MiB of setup allocation in each of
     the twelve workload groups across 36 baseline, trial and C
     trios. Setup peak RSS changed by −4.60 to +1.04 MiB. Setup CPU
     medians ranged from 4.6% lower to 22.4% higher, with the largest
     rise in the 64 KiB ordered ASCII127 case. All client queries
     stayed within the CPU target at 1.73–2.90× C. All 2,204 Rove
     tests and the WAL crash suite passed, including the split-page
     write fault boundary. See
     `/var/tmp/pg-lisp-p13-index-built-page-transfer.OrsiGg/` and
     `/var/tmp/pg-lisp-p13-index-built-page-transfer-crash.0S6pkT/`.
     Thirty same-image pairs at 64 KiB confirmed 3.16–3.18 MiB less
     setup allocation in all six workloads. The ordered ASCII127
     setup CPU change was +0.8%. Across the matrix setup CPU changed
     by −4.3% to +4.8% and client CPU by −12.9% to +8.5%. Ordered
     ASCII127 setup peak fell 4.25 MiB, while the other workload
     peaks rose 0.09–1.60 MiB. The ownership transfer addresses
     allocation, with mixed peak RSS results. See
     `/var/tmp/pg-lisp-p13-index-built-page-same-image.4wBPD1/`.
     After the ownership change, six cold setup probes added
     29.4–36.5 MiB of proportional anonymous memory and 7.3–7.4 MiB
     of proportional shared memory per workload. Proportional
     file-backed memory changed by at most 36 KiB. WAL page-key creation
     accounted for 6.6–11.5% of setup allocation samples. In 30
     same-image pairs at 50,000 rows and 64 KiB, stack allocation of
     read-side keys saved 2.31–2.34 MiB of setup allocation and
     reduced median paired setup peak RSS by 2.96–8.09 MiB in all
     six groups. Setup CPU changed by −4.0% to +4.2%. See
     `/var/tmp/pg-lisp-p13-post-ownership-residency.wdGpIS/` and
     `/var/tmp/pg-lisp-p13-wal-read-key-ab.wN9z36/`.
     All 2,207 Rove tests and the crash-and-restart suite passed
     on the read-key change, including the WAL batch, B-tree split,
     and checkpoint boundaries. See
     `/var/tmp/pg-lisp-p13-wal-read-key-crash.sLPOSR/`.
     In 36 fresh comparisons against C at 64 KiB and 4 MiB, all
     twelve workload groups passed exact result checks and met the
     client CPU target at 1.57–2.92× C using ratios of engine medians.
     Both ASCII127 shapes met the
     peak RSS target at both budgets. The other eight groups
     measured 3.57–3.85× C peak RSS. See
     `/var/tmp/pg-lisp-p13-wal-read-key-c-qualification.1WAPOF/`.
     A follow-up stores prepared index keys in row-major order with
     a parallel bit vector for uniqueness checks. In 36 trios
     with the WAL change present in both Lisp arms, each group saved
     1.85–1.89 MiB of setup allocation and 7.88–8.61 MiB of paired
     setup peak RSS. Eleven of twelve groups met the client CPU
     target against C. The 4 MiB int4 cursor measured 3.03× C.
     In 30 additional trios at 4 MiB, all six groups met the CPU
     target at 1.57–2.91× C. Peak RSS still exceeded 3× C for int4,
     int8, short text and bytea. GC shifted into the timed client
     phase for the trial's int4, text, and bytea workloads. Client
     CPU excluding recorded GC changed by −6.8% to +1.8% across
     all six groups. All 2,207 Rove tests passed with the updated
     strided uniqueness fixture. Paired DML, portal continuation,
     and restart passed on the first compact-key image. See
     `/var/tmp/pg-lisp-p13-compact-keys-with-wal-c.cSXzZN/`,
     `/var/tmp/pg-lisp-p13-compact-keys-gc-recheck.QEmiBi/`, and
     `/var/tmp/pg-lisp-p13-compact-index-keys-dml.cahgQF/`.
     A follow-up profile of the compact-key build attributed 17.0–30.8%
     of setup allocation samples to page creation. Heap compaction alone
     accounted for 3.0–10.1%, through the indexed INSERT SELECT heap
     batch publisher. See
     `/var/tmp/pg-lisp-p13-post-compact-setup-profile.Zl1pNb/`.
     Passing the existing statement-owned compaction workspace through
     that publisher saved 1.66–6.01 MiB of setup allocation across 36
     same-image trios with C, with exact client results at both work
     memory settings. Setup peak RSS fell by at most 0.15 MiB in the
     narrow groups and rose 4.65–4.83 MiB in the four ASCII127 groups.
     The ASCII127 cursor crossed from 2.93–2.94× to 3.05–3.06× C peak
     RSS. The workspace extension was reverted. See
     `/var/tmp/pg-lisp-p13-indexed-heap-compaction-ab.5E2ilD/`.
     A second candidate skipped compaction on a failed page insertion
     when every line pointer already matched the compacted layout.
     The focused fixture verified that packed pages avoided scratch
     allocation and fragmented pages still reclaimed space. All 2,208
     Rove tests, the paired DML checks, psql smoke, and WAL crash recovery
     passed. Across 96 benchmark trios against C at both
     work memory settings, the client returned exact results and setup
     allocation fell 1.64–5.99 MiB. In the five-sample repeat, setup peak
     RSS fell by 2.10–7.61 MiB across all twelve groups. The 4 MiB int4
     cursor rose from 2.95× to 3.06× C CPU and narrow peak RSS remained
     above 3× C. More GC ran during client delivery in the trial. The
     candidate was reverted. See
     `/var/tmp/pg-lisp-p13-packed-page-functional.GTOBmj/`,
     `/var/tmp/pg-lisp-p13-packed-page-compaction-typed-ab.qe7qpI/`, and
     `/var/tmp/pg-lisp-p13-packed-page-compaction-typed-repeat.mCQhqP/`.
     A follow-up used the same loaded function in both arms and enabled
     the packed-page check through a shared wrapper. After the integer
     index filter change, 60 trios still saved 1.69–5.99 MiB of setup
     allocation, with exact client results. Setup peak RSS improved by
     only 0.10–0.49 MiB across the twelve groups, and the 4 MiB int4
     cursor still measured 3.002× C CPU. The bypass remains experimental.
     See `/var/tmp/pg-lisp-p13-packed-page-current-index-filter-ab.JTfCGV/`.
     A page-pool census found a retired WAL buffer at almost every
     heap extension. With reuse enabled, int4, int8, short text and
     short bytea each avoided one allocation per reused heap page and
     incurred exactly one additional WAL page-copy allocation in its
     place. ASCII127 saved 915 new heap-page allocations and incurred
     only 342 additional page-copy allocations, for a net 573 pages
     in each layout. See `pool-use.log` in
     `/var/tmp/pg-lisp-p13-insert-recycled-heap-page-ab.JI9skt/`.
     Heap batch extension now reinitializes retired private WAL
     buffers. Across 60 controlled trios, ASCII127 setup allocated
     about 4.48 MiB less and paired setup peak RSS fell 0.59–5.72 MiB.
     The narrower workloads stayed effectively flat on allocation.
     All 12 client CPU medians met 3× C. The initial UTF-8 holdout
     measured 3.018× C CPU. A five-sample repeat measured 2.88×.
     The repeated UTF-8 and 127-byte bytea holdouts allocated about
     4.47 MiB less and used 4.48 and 0.72 MiB less setup peak RSS,
     respectively. The 32-byte varchar holdout saved 0.30 MiB of
     setup allocation. All 2,209 Rove tests, paired DML and portal
     checks, psql smoke, and WAL crash recovery passed. See
     `/var/tmp/pg-lisp-p13-insert-recycled-heap-page-holdouts-repeat.NI1VUG/`
     and `/var/tmp/pg-lisp-p13-insert-recycled-heap-page-functional.lBtJer/`.
     Terminal wire projections now reuse the index scan's scratch row
     through filters that consume it before advancing. The projection
     still hands FETCH an owned result vector. In 60 controlled trios
     against C at both work memory settings, int4, int8 and ASCII127
     cursors allocated 1.51–1.54 MiB less during delivery. Cold peak
     RSS changed by at most 0.1 MiB. All 12 client CPU medians were
     within 3× C. The eight narrow or short-value groups still used
     3.60–3.86× C peak RSS. Exact binary results also passed for
     50,000 mixed-width UTF-8 values. All 2,207 Rove tests and paired
     DML, portal continuation, restart and psql smoke checks passed.
     See `/var/tmp/pg-lisp-p13-filtered-index-row-scratch-control.nEwvmR/`
     and `/var/tmp/pg-lisp-p13-filtered-index-row-scratch-functional.AXf4h9/`.
     In 18 sustained trios with eight executions per setup at 4 MiB,
     the cursors allocated 12.20–12.25 MiB less. Their median paired
     CPU changed by −1.72 to +1.60 ms across all eight executions,
     and peak RSS changed by −0.01 to +1.24 MiB. See
     `/var/tmp/pg-lisp-p13-filtered-index-row-scratch-sustained.PiZnwj/`.
     After executor admission, a filter can pass through an ordinary
     index scan when its signed integer comparisons are all enforced
     by the admitted B-tree range. The physical plan retains the
     predicate for sequential fallback. A Rove regression verifies
     that fallback, and C comparisons cover 510 queries with NULLs,
     integer boundaries and multicolumn ranges, plus a protocol-prepared
     query across index drop and recreation. All 2,208 Rove tests
     passed, along with paired DML, portal continuation, restart and
     psql smoke. In 60 controlled trios,
     median paired client CPU changed by −1.38 to +0.09 ms across the
     six cursor groups. All 12 client CPU medians met the 3× target
     at 1.52–2.97× C. The eight narrow or short-value groups still used
     3.65–3.92× C peak RSS. With the expression and partial index
     guard, another 36 trios measured 1.59–2.92× C client CPU and
     3.63–3.94× C peak RSS for the same eight groups. See
     `/var/tmp/pg-lisp-p13-runtime-index-filter-control.EqpKOd/`,
     `/var/tmp/pg-lisp-p13-runtime-index-filter-guarded.YB5rYB/` and
     `/var/tmp/pg-lisp-p13-runtime-index-filter-guarded-functional.gTsr4c/`.
    Unbounded SELECT now shares the materialized FETCH DataRow batch
    writer. It flushes the first row as before and drains pending
    frames before protocol notices and other messages on the same
    connection. Nested encoders use separate scratch when the outer
    batch owns the backend buffer. Rove checks frame ordering through
    a nested scratch use, a notice, a 70,000-byte streaming row, and a
    late producer error. Binary output, spill/quota cleanup, and
    suspended portal lifecycle checks pass. See
    `/var/tmp/pg-lisp-p12-select-datarow-p13-final.U3we9H/`.
    In the P12 fixed-record profile, wire delivery accounted for
    19.7–38.9% of CPU samples across int4, int8, ASCII127 and bytea127.
    Batching used 7.1–15.4% less median paired CPU in 96 same-image
    comparisons at 20,000 rows, with allocation effectively flat.
    See `/var/tmp/pg-lisp-p12-return-query-current-profile.pLMVIF/`
    and `/var/tmp/pg-lisp-p12-select-datarow-batch-warm.ox85YH/`.
    The final 24 pinned cold trios reduced CPU by 2.0–10.2% and
    peak RSS by 0.16–0.35 MiB across all eight P12 cases. CPU was
    3.004–5.46× C and peak RSS was 3.69–4.28× C. See
    `/var/tmp/pg-lisp-p12-select-datarow-batch-final-cold.B87UCX/`.
    In the 36 fresh comparisons from the small B-tree key encoding build,
    all twelve client CPU medians met 3× C and the four ASCII127 groups
    also met peak RSS. The other eight groups had median RSS budgets of
    79–87 MiB based on 3× C. Lisp peaked at 102–103 MiB during population
    in those groups, from about 66 MiB before setup. ANALYZE added at most
    0.1 MiB and the client added at most 2.8 MiB beyond the setup peak.
    The peak target in these groups requires earlier memory savings or
    a change in retained setup memory. See
    `/var/tmp/pg-lisp-p13-index-key-encoding-cold.JEEB5B/report.jsonl`.
    A statement-local WAL key cache reused immutable relation, fork,
    and block keys during INSERT. A collision test retained old keys
    in a shared map after their cache slots were replaced. All 2,192
    Rove tests and 36 fresh benchmark trios against C passed. The cache
    saved 4.80–4.87 MiB of setup allocation per workload. Setup peak
    fell 3.3–3.5 MiB for ASCII127 and rose 4.1–5.5 MiB for the integers,
    short text and bytea. Setup CPU ranged from 6% lower to 10% higher.
    The cache stayed experimental. See
    `/var/tmp/pg-lisp-p13-setup-wal-key-cache-cold.zgz7AI/`.
  At 50,000 rows and 64 KiB work_mem, the tmpfs benchmark's 72 MiB
  launcher exhausted its dynamic heap growing the ASCII127 ordered
  STRING_AGG result from about 4 MiB to 8 MiB. The same core with a
  96 MiB launcher returned the exact C result and reached 100.1 MiB
  peak RSS in the client phase. The server logs and measurements are
  under `/var/tmp/pg-lisp-p13-ordered-aggregate-heap-check.vIqog9/`.
  Inlining the existing inline-varlena decoder reduced median REPL
  decoder CPU by 5.5–13.5% across six bytea, varchar and text inputs
  with effectively unchanged allocation. The 96 MiB tmpfs run matched
  all 84 C/Lisp result pairs across both code versions. Comparing
  per-version medians at 64 KiB, the five ordered aggregates used
  0.5–7.5% less Lisp CPU. At
  4 MiB four used 0.8–1.7% less CPU and interleaved bytea used 1.2%
  more. The fixed-width cursor controls, outside the inlined path,
  varied by −2.7% to +4.8% in Lisp and −8.1% to +10.3% in C. The
  candidate met 3× CPU in 10 of 14 groups and 3× peak RSS in 12 of
  14. Logs are under `/var/tmp/pg-lisp-p13-inline-varlena-paired.CuWwZJ/`.
  An experimental STRING_AGG transition retained completed 512 Ki
  element spans. The REPL prototype matched the original results and
  reduced allocation 17–38% on four larger bytea and text inputs.
  At 72 MiB the ASCII127 SQL case reached finalization at both work
  memory settings, then exhausted the heap allocating its contiguous
  6.4 MB result. The terminal allocation is smaller than the 8.4 MB
  growth allocation that previously failed. Server logs are under
  `/var/tmp/pg-lisp-p13-string-spans-heap-check.6Dqs12/`.
  The first CPU-pinned A/B completed five exact ASCII127 comparisons
  at 20,000 rows and 64 KiB. Median Lisp client CPU fell 8.1%,
  allocation fell 4.5 MiB, and peak RSS fell 3.9 MiB. The following
  bytea setup used an unavailable SQL `repeat(text, integer)`
  overload, so the repeat constructs equivalent bytea literals
  before sending the SQL. The partial report is under
  `/var/tmp/pg-lisp-p13-string-spans-paired.bc8iPa/`.
  The corrected pinned matrix matched C in all 60 baseline and
  60 candidate runs. Across the two work memory settings, the
  candidate saved 8.36–8.40 MiB of allocation and 4.73–6.42 MiB
  of peak RSS on ASCII127. Bytea127 saved 4.46–4.52 MiB of
  allocation and 2.92–3.19 MiB of peak RSS. Wide text saved
  0.62–3.26 MiB of peak RSS with flat allocation, though its
  64 KiB CPU rose 5.8%. Small bytea CPU fell 11.4% at 64 KiB
  and rose 8.1% at 4 MiB. The follow-up puts the existing short
  append ahead of the rollover check. The first corrected matrix
  is under `/var/tmp/pg-lisp-p13-string-spans-paired.sZkKx6/`.
  The reordered path again matched C in all 40 baseline and 40
  candidate runs. Small bytea used 4.0–8.5% less CPU and the
  fixed-width cursor control used 1.0–2.3% less. ASCII127 saved
  5.34–6.65 MiB peak RSS and 8.39–8.43 MiB of allocation. Wide
  text used 1.4–3.7% less CPU and saved 0.08–1.41 MiB peak RSS,
  but still used 3.22–3.32× C CPU. The 72 MiB launcher remains
  below the heap needed for that ASCII127 result. Logs are under
  `/var/tmp/pg-lisp-p13-string-spans-short-path.D5hc5U/`.
  The current heap-layout image passed all 27 client pairs at 64 KiB.
  Eight of nine CPU medians met the target. The int8 cursor measured
  3.076× C, with Lisp samples at 29.29–31.39 ms and C samples at
  9.69–10.52 ms. Peak RSS was 2.233–3.898× C, within target in
  two cases. The Lisp process had already reached 102.0–118.8 MiB
  before the timed client operation. The operation added up to
  1.57 MiB in eight cases and 13.91 MiB for the interleaved ASCII127
  aggregate. Logs are under
  `/var/tmp/pg-lisp-p12-heap-flags-milestone-recheck.zO8W8U/`.
  The same image passed all 27 client pairs at 4 MiB. Eight of nine
  CPU medians met the target. The int4 cursor measured 3.071× C.
  Peak RSS was 2.213–3.779× C, within target in two cases.
  At seven samples per group on another pinned CPU, all 84 pairs
  passed across the four cursor workloads and two interleaved
  aggregates. The int4 cursor measured 3.060× C at 64 KiB and
  3.054× C at 4 MiB. The other ten CPU medians met the target.
  Four of twelve peak RSS medians met the target at an overall
  range of 2.147–3.912× C. Logs are under
  `/var/tmp/pg-lisp-p13-heap-flags-cursor-confirm.axF2dV/`.
  A CPU profile checked 24 complete 50,000-row FETCH runs per
  cursor type at 64 KiB, covering int4, int8, ASCII127 and mixed UTF-8.
  The int4 and int8 profiles contained 169 and 160 samples. Their
  index-scan iterators were on 19.5–20.0% of sampled stacks,
  and small DataRow encoding was on 6.9–7.1%. Logs are under
  `/var/tmp/pg-lisp-p13-heap-flags-cursor-profile.6Sxuer/`.
  A same-server trial moved the origin-capture binding from each TID
  visit into the fallback heap decoder. All 48 result pairs matched.
  Median int4 CPU rose 2.26%, int8 fell 0.99%, and the two text
  controls changed less than 0.35%. Allocation and peak RSS were
  effectively flat. The trial stays outside production. Logs are
  under `/var/tmp/pg-lisp-p13-index-origin-binding-ab.v1vYiY/`.
  Reusing a temporary TID in the active range iterator reached only
  the initial 512 rows of each 50,000-row cursor. Reusing the TID
  while packing the saved tail instead reduced allocation by
  0.73–0.77 MiB across four cursor types in 48 exact-result pairs.
  Peak RSS was unchanged. Median CPU fell 1.64–1.97% for the two
  text cases and rose 0.34–1.10% for int4 and int8. Log directories
  are `/var/tmp/pg-lisp-p13-borrowed-index-tid-coverage.49htwh/`
  and `/var/tmp/pg-lisp-p13-borrowed-index-spool-tid-ab.cPLUJh/`.
  Passing a packed integer to the tail writer saved 0.74–0.77 MiB
  across another 48 exact-result pairs. Int4 and ASCII127 used
  1.47% and 1.07% less CPU, respectively. Int8 and mixed UTF-8
  stayed within 0.21%. Peak RSS was unchanged. The REPL checked
  zero and the maximum unsigned 32-bit block and 16-bit offset.
  Logs are under `/var/tmp/pg-lisp-p13-packed-index-spool-tid-ab.0zCdqy/`.
  At 4 MiB on another pinned CPU, all 48 result pairs matched
  and allocation again fell 0.74–0.78 MiB. Peak RSS was unchanged.
  Int4 CPU rose 2.11% and the other cases stayed within 0.62%.
  The representation change stays outside production because the
  int4 CPU gain did not carry over. Logs are under
  `/var/tmp/pg-lisp-p13-packed-index-spool-tid-4m-ab.NAsMYf/`.
  Copying each six-byte TID directly from the B-tree page matched
  forward and backward posting-list reads in the REPL. All 96 SQL
  pairs across both budgets matched and allocation fell 0.74–0.77 MiB.
  CPU rose 0.86–5.54% across the eight workload and budget groups.
  Peak RSS was unchanged. The direct copy stays outside production.
  Logs are under `/var/tmp/pg-lisp-p13-direct-index-spool-tid-ab.SnUbhU/`.
  The detach operation built one tail in every one of 56 verified
  50,000-row FETCH runs. Its median CPU was 3.66–4.02 ms, or
  13.1–13.5% for both integer cursors and 5.8–11.1% for the text
  cursors. It allocated 1.08–1.11 MiB. Logs are under
  `/var/tmp/pg-lisp-p13-index-detach-attribution.ecXQkc/`.
  An ordered-heap census found 49,488 TIDs in each saved tail.
  Consecutive slots on the same heap page formed 220 int4 runs,
  269 int8 runs, 1,011 ASCII127 runs and 4,952 mixed UTF-8 runs.
  All eight results matched, including the shuffled-heap controls.
  Those controls used a different plan and produced no detached
  tail, so they do not establish coverage for shuffled index scans.
  Logs are under `/var/tmp/pg-lisp-p13-index-tid-run-census.p4X9yH/`.
  A trial encoded runs in compact tail chunks and expanded them
  into the existing six-byte TID layout during replay. All 96
  comparisons matched, but CPU rose 0.81–3.88% across both
  budgets and peak RSS was unchanged. Logs are under
  `/var/tmp/pg-lisp-p13-portal-index-tail-runs-ab.BrCmm2/`.
  Streaming the compressed runs during replay also matched all
  96 comparisons and saved 0.20–0.32 MiB of allocation. At 64 KiB,
  int4 and int8 CPU fell 0.72% and 2.06%, while the text cases
  rose by up to 1.34%. At 4 MiB all four CPU medians increased.
  Logs are under
  `/var/tmp/pg-lisp-p13-portal-index-tail-streamed-runs-ab.jdExRc/`.
  Writing the runs directly, with ordinary chunks as the size
  fallback, matched 96 ordered-heap comparisons. At 64 KiB
  int4 CPU fell 3.67%, int8 fell 5.18% and both text cases fell
  by up to 0.94%. At 4 MiB CPU fell 0.68–2.70%. Allocation
  fell 0.47–0.58 MiB across both budgets and peak RSS was flat.
  Logs are under
  `/var/tmp/pg-lisp-p13-portal-index-tail-direct-runs-ab.M1i0yG/`.
  A holdout shuffled physical row order inside 512-key bands
  while retaining an index scan in all eight plans. All 96
  comparisons matched, but direct run encoding raised CPU
  2.24–8.45% and allocation 0.34–0.39 MiB. Peak RSS was flat.
  Logs are under
  `/var/tmp/pg-lisp-p13-portal-index-tail-direct-runs-block-shuffle-ab.9AbzVL/`.
  The adaptive writer switched permanently to ordinary chunks
  after the first full chunk that did not compress. All 192
  ordered and shuffled pairs matched. At 64 KiB the ordered
  int4 and int8 medians fell 2.73% and 4.27%, and ordered
  allocation fell 0.48–0.59 MiB across both budgets. Shuffled
  CPU stayed within 1.81% of baseline and peak RSS was flat.
  Six REPL cases matched forward and backward replay across
  chunk boundaries with ordered and mixed runs. Logs are under
  `/var/tmp/pg-lisp-p13-portal-index-tail-adaptive-runs-ab.1eD4w4/`.
  The integrated decoder and writer passed 90 pairs against C.
  At 64 KiB the only CPU miss was interleaved bytea at 3.042× C.
  At 4 MiB the only CPU miss was int4 at 3.174× C. Both int4
  sample sets used a different C baseline from the earlier
  managed-spool run. Relative to that run, absolute median Lisp
  int4 CPU was 1.33 ms lower at 64 KiB and 1.16 ms higher at 4 MiB.
  Peak RSS across both budgets was 2.145–3.938× C. Logs are under
  `/var/tmp/pg-lisp-p13-adaptive-portal-tail-qualified.1rCDEI/`.
  Strict compilation passed. The live ordered int4 cursor
  retained all 194 compressed chunks in memory at both 64 KiB
  and 4 MiB. A finite-quota run used 194 raw chunks and
  removed its spill file after the cursor closed. Binary wire
  parity, all 1,659 paired SQL comparisons, quota cleanup,
  concurrency and fresh-image restart passed. Logs are
  under `/var/tmp/pg-lisp-p13-adaptive-portal-tail-lifetime.ikxjHC/`.
  A same-image comparison enabled and disabled the integrated
  run writer while retaining the same shared reader. All 192
  results matched. Ordered int4 and int8 CPU fell 3.12% and 3.88%
  at 64 KiB, and 2.67% and 1.64% at 4 MiB. Ordered allocation
  fell 0.48–0.61 MiB. Shuffled CPU ranged from 2.49% lower to
  1.93% higher, with effectively unchanged peak RSS and allocation.
  Logs are under
  `/var/tmp/pg-lisp-p13-portal-index-tail-production-adaptive-ab.MMzQAy/`.
  The pull reader now borrows sealed memory chunks while it
  decodes their bytes. All 192 same-image result pairs matched.
  At 4 MiB, shuffled cursor allocation fell 0.28–0.30 MiB
  across both integer widths and both text types. The other
  groups changed by at most 0.06 MiB. CPU was mixed and peak
  RSS was flat. Logs are under
  `/var/tmp/pg-lisp-p13-portal-index-tail-borrow-ab.0YKYKq/`.
  The borrowed reader passed strict compilation and the live
  50,000-row replay at 64 KiB and 4 MiB. Both budgets retained
  all 194 chunks in memory. The forced-spill case retained no
  chunks in memory, replayed all rows, and removed the spill
  at cursor close. The same image passed binary wire parity,
  1,659 paired SQL comparisons, quota cleanup, concurrency,
  and fresh-image restart. The local psql 20 client passed
  all 189 scenarios on both servers. The local psql 16 client
  matched 182 successful scenarios and seven expected
  diagnostics on each server. Logs are under
  `/var/tmp/pg-lisp-p13-borrowed-adaptive-tail-wire-client.k5flRq/`.
  The final borrowed-reader image passed 90 exact-result
  pairs on the regular filesystem. All nine CPU medians
  met 3× C at 4 MiB. At 64 KiB, eight met it and
  interleaved bytea measured 3.108×. Peak RSS ranged from
  2.130× to 3.899× C across both budgets, with four of the
  eighteen groups meeting 3×. Logs are under
  `/var/tmp/pg-lisp-p13-borrowed-adaptive-portal-tail-qualified.ujjGrv/`.
  A current-image RAM-disk profile verified interleaved bytea,
  text and ASCII127 at 64 KiB, bytea at 4 MiB, and the indexed
  bytea control. At 64 KiB, the sort-spill encoder and decoder
  were on 15.6% and 13.7% of interleaved bytea CPU stacks,
  and their value routines were on 12.8% and 13.3% of
  interleaved text stacks. The bytea value routines were
  on 19.0% and 19.4% of stacks at 4 MiB. The indexed control
  had no spill-code samples. Logs are under
  `/var/tmp/pg-lisp-p13-current-interleaved-profile.YK9VjI/`.
  A spill codec trial combined length-prefix bounds checks and
  specialized ordinary byte-vector copies. All 2,979 boundary
  comparisons matched, and all 30 live pairs passed. Interleaved
  bytea CPU fell 1.8% at 64 KiB and 3.8% at 4 MiB. Text rose
  1.0–1.1%, ASCII127 changed by +1.7% and −2.4%, and the
  indexed controls varied despite bypassing this codec. Allocation
  and peak RSS were effectively flat. The trial stayed out of
  production. Logs are under
  `/var/tmp/pg-lisp-p14-p13-spill-header-codec-ab.pNdZxa/`.
  An isolated octet-field trial used a typed subsequence for
  owned fields and kept displaced arrays for borrowed fields.
  All 104 comparisons matched both bytes and storage ownership.
  At 100,000 calls, seven-byte fields fell from 2.86 to 1.67 ms
  and 127-byte fields from 5.98 to 4.93 ms. Allocation was
  unchanged. All 30 live pairs passed. Interleaved bytea CPU
  fell 3.78% at 64 KiB and 2.92% at 4 MiB. Interleaved text
  fell 1.95% and 1.53%, and ASCII127 fell 0.74% and 0.58%.
  Indexed controls varied from −0.77% to +2.50%. Allocation
  was flat, and peak RSS changed by at most 0.16 MiB. The
  production decoder now uses the typed subsequence. Logs
  are under `/var/tmp/pg-lisp-p14-p13-spill-octet-subseq-ab.i3hKFU/`.
  The resulting decoder passed strict compilation, five
  focused Rove checks and the paired wire and SQL suite.
  Logs are under
  `/var/tmp/pg-lisp-p13-spill-octet-subseq-strict-wire.izICo7/`.
  The resulting image passed all 90 pairs against C on the
  regular filesystem. All nine CPU medians met 3× at 4 MiB.
  At 64 KiB, eight met it and interleaved bytea measured
  3.034×. Peak RSS ranged from 2.129× to 3.880× across both
  budgets, with five of eighteen groups meeting 3×. Logs
  are under `/var/tmp/pg-lisp-p13-spill-octet-subseq-c-matrix.5ZIRAE/`.
  A trial that read ordered-aggregate input shape from a
  transition slot passed the vector-input benchmark cases,
  but interleaved bytea CPU rose 1.9% at 64 KiB and 3.9% at
  4 MiB. The focused scalar test also caught unset shape
  metadata on its constructor path. The trial was reverted.
  Logs are under
  `/var/tmp/pg-lisp-p14-p13-ordered-shape-cache-ab.wqQOc2/`.
  The combined image passed all 126 client pairs on the
  regular filesystem. Fourteen of 18 CPU medians met 3× C.
  At 64 KiB the misses were ordered bytea (3.214×),
  interleaved bytea (3.317×), and interleaved text (3.039×).
  At 4 MiB ordered bytea measured 3.138×. Peak RSS was
  2.151–4.019× and four groups met 3×. Logs are under
  `/var/tmp/pg-lisp-p13-combined-client-c-matrix.jspeFu/`.
  A same-image packed split toggle passed 60 pairs. Setup
  allocation fell by about 13 MiB per sample. Client CPU
  rose 10.5–13.0% for bytea at the two budgets and fell
  8.1–8.3% for interleaved ASCII. Both interleaved bytea and
  text spent about 1.8–2.0 ms more in client GC. Ordered
  bytea had no median client GC difference. Combined setup,
  ANALYZE and client CPU fell 0.2–4.8% in all twelve groups.
  Logs are under
  `/var/tmp/pg-lisp-p14-p13-packed-split-setup-holdout-ab.rwJla1/`.
  The typed-split image passed all 126 client pairs. Fourteen
  of eighteen CPU medians met 3× C. At 64 KiB, ordered
  bytea measured 3.131×, interleaved bytea 3.729×, and
  interleaved text 3.102×. At 4 MiB only ordered bytea
  missed, at 3.022×. Four groups met 3× peak RSS and the
  ratios ranged from 2.146× to 3.980×. Logs are under
  `/var/tmp/pg-lisp-p13-typed-split-client-c-matrix.WnHDaX/`.
  A radix trial skipped histogram passes for constant key
  bytes. It matched 5,284,680 permutation positions across
  signed widths, sort directions, ties, limits and empty
  input. Cancellation passed at entry and across 65,536
  positions. All 80 live 50,000-row pairs matched. The
  sorter processed 50,000 positions per interleaved query
  and none on indexed controls. Client CPU fell 1.6–1.7%
  for ordinary interleaved bytea and 2.6–3.2% for its
  narrow-range bigint keys. Dense bigint and ASCII127
  moved in both directions. The 64 KiB text case rose 2.4%,
  and untouched controls varied by up to 3.3%. The sorter
  retains its existing histogram passes. Logs are under
  `/var/tmp/pg-lisp-p13-radix-varied-digits-ab.48CCZi/`.
  A line-pointer count trial declared the raw header
  field as an unsigned 16-bit value. It preserved both
  FLOOR results for all 65,536 field values. The trial
  passed strict compilation, five focused Rove tests
  and the paired wire and VACUUM recovery fixtures.
  In a 42-pair run with matched control requests it
  reduced indexed bytea CPU by 2.4–2.9% and interleaved
  bytea by 3.0–8.5%. Interleaved ASCII127 used 5.3–5.5%
  more CPU and about 4 MiB more peak RSS at both budgets,
  and the 64 KiB int8 cursor rose 8.0%. The type declaration
  stays experimental. Logs are under
  `/var/tmp/pg-lisp-p13-typed-page-lp-count-matched.EeLcLf/`
  and `/var/tmp/pg-lisp-p12-p14-typed-page-lp-qualification.bTRYzw/`.
  A 70-pair repeat on a second CPU recovered the int8 cursor
  regression and reduced its median CPU by 3.4–3.8%.
  Int4 and indexed bytea also improved. Interleaved
  ASCII127 and text still used 0.4–1.7% more CPU, and
  interleaved bytea changed by −4.1% and +1.8% across
  budgets. Logs are under
  `/var/tmp/pg-lisp-p13-typed-page-lp-count-matched-repeat.23p9Ck/`.
  The current saved-image profile verified 80 CPU and
  12 allocation repetitions per group at 100,000 rows.
  The canonical heap reader was on 27.9% of indexed bytea
  CPU stacks and 21.1% for shared bytea. B-tree leaf reads
  were on 12.6% and 15.1%, respectively. The spill decoder
  was on 11.4% of interleaved bytea and 13.6% of interleaved
  text stacks at 64 KiB. Logs are under
  `/var/tmp/pg-lisp-p13-post-checkpoint-aggregate-deep-profile.YgLu9E/`.
  A typed aggregate pair accessor matched 216 comparisons
  across widths, NULLs, and simple, adjustable and
  displaced pairs. All 80 live pairs matched. Indexed
  bytea CPU rose 0.9–2.9%; shared bytea rose 0.4–3.8%.
  Interleaved bytea changed by less than 0.3% in either
  direction. The existing accessor stays in place. Logs
  are under `/var/tmp/pg-lisp-p13-typed-aggregate-pair-ab.jpfIh5/`.
  Specializing the canonical varlena reader for simple
  octet buffers matched 384 direct comparisons across
  both integer prefix widths, bytea, text and varchar,
  NULLs, varying widths and nonzero tuple offsets. The
  reader returns the existing fallback result for
  displaced pages. The first 80 live pairs lowered
  indexed bytea CPU by 3.1–9.2% and shared-bytea CPU by
  3.0–3.2%. Allocation and peak RSS were effectively
  flat. Logs are under
  `/var/tmp/pg-lisp-p13-typed-canonical-page-ab.Px0qVM/`.
  The 90-pair repeat on a second CPU reduced indexed
  bytea CPU by 7.1–8.0% and shared bytea by 2.7–3.8%.
  Interleaved text fell 0.8–3.0% and interleaved bytea
  moved by +2.2% and −2.8%. The unchanged int4 cursor
  varied by up to 7.1%. The production canonical reader
  uses the typed varlena path. Logs are under
  `/var/tmp/pg-lisp-p13-typed-canonical-page-repeat.iiF6Tm/`.
  The resulting image passed 90 fresh client pairs
  against C. Sixteen of eighteen CPU medians met 3×.
  Indexed bytea used 2.845× at 64 KiB and 2.836× at
  4 MiB. All 4 MiB groups met the CPU target. The two
  64 KiB misses were interleaved bytea at 3.516× and
  interleaved text at 3.010×. Five groups met 3× peak
  RSS and ratios ranged from 2.004× to 4.009×.
  Strict compilation, three focused Rove checks,
  binary Bind and DataRow and 1,659 C comparisons
  passed. Logs are under
  `/var/tmp/pg-lisp-p13-typed-canonical-page-c.BngzCA/`
  and `/var/tmp/pg-lisp-p13-typed-canonical-page-strict-wire.jAEtWX/`.
  The combined tmpfs client checks matched 189 scenarios
  under psql 20 and 182 scenarios plus seven expected
  diagnostics under psql 16. Live cursor spill and cleanup,
  binary wire, concurrency, and restart passed. Logs are
  under `/var/tmp/pg-lisp-p13-typed-canonical-page-qualification.1abuIB/`.
  The sole ungrouped ordered STRING_AGG now binds its input readers
  once. FILTER runs before its arguments and sort keys, and each
  accepted input projects an owned row. Grouped, multiple-transition,
  and datum-origin capture paths use the ordinary evaluator.
  At 50,000 rows, 80 alternating same-image pairs reduced interleaved
  bytea CPU by 8.2–12.3%, text by 11.0–14.9%, and ASCII127 by 3.7–6.3%
  across both budgets. The ordinary and dense bigint-key bytea
  cases used 6.6–14.2% less CPU. Allocation was effectively flat.
  The indexed bytea control moved by at most 1.5%, and the two
  integer cursor controls moved between −3.0% and +4.5%.
  Logs are under `/var/tmp/pg-lisp-p13-bound-ordered-string-final-ab.RqNRj9/`.
  All 18 CPU medians across 90 fresh pairs met 3× C, ranging from
  1.682× to 2.969×. The former 64 KiB misses measured 2.855× for
  interleaved bytea and 2.807× for interleaved text. Median peak
  RSS met 3× in five groups, ranging from 2.135× to 3.999×. In
  the two former CPU misses Lisp had already peaked at about
  103 MiB before the query, against a roughly 81 MiB RSS budget.
  Logs are under `/var/tmp/pg-lisp-p13-bound-ordered-string-final-c.LNNxGa/`.
  The 100,000-row holdout repeated all eighteen groups in 54 fresh
  pairs. All CPU medians stayed within 3×, with interleaved ASCII127
  at 64 KiB on the threshold. The 64 KiB bytea and text medians were
  2.643× and 2.680×. Median peak RSS met 3× in six groups. Logs are
  under `/var/tmp/pg-lisp-p13-bound-ordered-string-100k-c.6F6Fda/`.
  Strict compilation, seven Rove tests, 1,659 C comparisons, and
  binary Bind and DataRow passed. A separate C comparison verified
  volatile argument and delimiter order, six sequence calls across
  two admitted rows, DISTINCT delimiters, and bytea with bigint
  sort keys. Logs are under
  `/var/tmp/pg-lisp-p13-bound-ordered-string-final-wire.FFiefj/`
  and `/var/tmp/pg-lisp-p13-bound-ordered-string-paired.88Jlgu/`.
  All 141 Rove tests in the aggregate test file passed. The full
  unit-suite worker exited twice before returning a result.
  The local client matrix matched all 189 scenarios under psql 20
  and 182 scenarios plus seven expected diagnostics under psql 16.
  Logs are under
  `/var/tmp/pg-lisp-p13-bound-ordered-string-client-qualification.RO5tjP/`.
  A sorted STRING_AGG replay trial called its transition directly
  after the DISTINCT check. The separate 80-pair screen changed
  bytea and text CPU by less than 1% at both budgets. The generic
  replay remains in place. Logs are under
  `/var/tmp/pg-lisp-p13-plain-ordered-string-replay-ab.Q92ujS/`.
  A live range-scan trial returned the heap block and
  offset as separate values. Sixteen REPL scan comparisons
  matched postings, page holes, bound combinations and both
  directions. All 180 live pairs matched. Indexed bytea
  allocated 0.74–0.77 MiB less, and shared bytea allocated
  0.80 MiB less. Indexed bytea CPU fell 10.8–16.1%, with
  about 2.3 ms less client GC in the first run. Shared bytea
  CPU rose 2.4–6.1%. The multiple-value path stays
  experimental. Logs are under
  `/var/tmp/pg-lisp-p13-live-index-offset-values-ab.YsTDHt/`
  and `/var/tmp/pg-lisp-p13-live-index-offset-values-repeat.bu5JpL/`.
  A spill decoder trial recognized the projected sort
  record with an int4 sequence and reused the ordinary
  row decoder. It matched 6,336 direct comparisons,
  including truncated frames, bigint sequences and
  nonzero offsets. The explicit tag and packed-header
  checks each passed 80 live pairs. Interleaved text
  improved 2.0–9.3% with explicit tag checks, but
  interleaved bytea changed by less than 1%. Packed
  checks did not reproduce the text gain. The existing
  decoder stays in place. Logs are under
  `/var/tmp/pg-lisp-p13-projected-envelope-decoder-ab.CWCONh/`
  and `/var/tmp/pg-lisp-p13-projected-envelope-decoder-word-ab.koV5QG/`.
  A corrected range-scan trial wrote the heap block and
  offset into the caller's existing reusable TID vector.
  Sixteen REPL scan comparisons and all 90 live pairs
  matched. Indexed and shared bytea allocated 0.75–0.78
  MiB less, but indexed bytea CPU rose 0.3–2.3% and
  int4 cursor CPU rose 2.3–2.4%. The existing TID return
  path stays in place. Logs are under
  `/var/tmp/pg-lisp-p13-live-index-tid-destination-corrected-ab.KyH23L/`.
  The restored scalar, percentile, ordered and string-aggregate
  paths passed all five focused Rove checks. A separate decoder
  trial isolated the length-prefix check from the earlier combined
  codec experiment. It matched valid and truncated frames, but
  median CPU rose for bytea, short text, ASCII127 and integer
  rows. The decoder kept its existing length-prefix reader.
  Successful portal suspension now gives the existing compact TID
  spool its work_mem budget when temp files are unlimited. The
  finite-quota and live-operation parking paths continue to spill
  by default. In 96 same-server pairs at 50,000 rows, 4 MiB CPU
  fell 4.33% for int4, 3.59% for int8, 2.30% for ASCII127 and
  0.86% for mixed UTF-8. At 64 KiB all four CPU changes stayed
  within 1.40%. Row results matched and peak RSS was unchanged
  in the same-server test. Logs are under
  `/var/tmp/pg-lisp-p13-portal-index-tail-memory-ab.eKxjFK/`.
  The resulting image passed all 90 pairs against C on the
  regular filesystem. At 4 MiB all nine CPU medians met the
  target at 2.140–2.941× C. At 64 KiB eight met it and the
  int4 cursor used 3.057× C CPU. Peak RSS was 2.142–3.910× C
  across both budgets and met the target in five of 18 groups.
  Logs are under `/var/tmp/pg-lisp-p13-managed-portal-tail-qualified.SlIG6R/`.
  Strict compilation passed. The live 50,000-row cursor produced
  194 tail chunks under each setting. At 64 KiB the tail spilled,
  at 4 MiB with unlimited temp files it stayed in memory, and
  at 4 MiB with a finite quota it spilled. Both spill files had
  been removed after cursor close. The focused forward/backward
  replay and five physical index detachment tests also passed.
  The paired wire suite passed binary Bind and DataRow parity,
  all 1,659 SQL comparisons, quota cleanup, concurrency and
  fresh-image restart.
  Logs are under `/var/tmp/pg-lisp-p13-managed-portal-tail-lifetime.DX8CrB/`.
  At 50,000 rows on the regular filesystem, all nine client cases
  passed three fresh pairs at both 64 KiB and 4 MiB work_mem. Median
  CPU was 2.45–5.90× C and peak RSS was 2.04–4.35× C. The 4 MiB
  interleaved ASCII aggregate met both gates. The indexed ordered
  bytea cases were the largest CPU misses at 5.59–5.90× C, and the
  interleaved UTF-8 case took 3.70–4.22×. Before the client operation,
  median Lisp peak RSS was already 103.3–122.1 MiB. The operation
  added 0.23–0.38 MiB on the binary cursors and up to 11.30 MiB
  on the ordered aggregate cases. The data device was space-checked,
  and only the image and test artifacts used bounded tmpfs.
  Logs are under `/var/tmp/pg-lisp-p13-client-regular-50000.6NzLjH/`.
  A saved-image profile at 50,000 rows and 64 KiB verified each
  indexed and interleaved aggregate during 32 CPU-profile and eight
  allocation-profile executions. Heap deformation was on 22–32%
  of indexed bytea CPU stacks. In indexed single-aggregate bytea,
  B-tree leaf copies accounted for 40% of allocation samples and
  tuple deformation's subsequences for 37%. The interleaved bytea
  and UTF-8 cases spent 17–18% of CPU samples in the compact spill
  value decoder. The decoder accounted for 53–54% of allocation
  samples there. Logs are under
  `/var/tmp/pg-lisp-p13-ordered-50000-profile.BdixWH/`.
  A frame-count probe checked sixteen runs at 50,000 rows. At 64 KiB,
  intermediate passes decoded and rewrote 41,580–45,046 compact
  frames for the three interleaved aggregates, in addition to the
  50,000 frames per query consumed by the final pass. At 4 MiB, the
  same cases used only the final pass. Indexed aggregate controls
  did no spill decoding. A REPL prefix decoder for evaluated signed
  integer and NULL sort keys recovered the existing sequence and key
  values on 27 frames and rejected all tested truncated prefixes.
  Logs are under `/var/tmp/pg-lisp-p13-merge-frame-count.7eTVCH/`.
  A same-format intermediate-merge prototype retains one reusable
  512-byte frame per input stream and compares existing decoded keys.
  It forwards eligible original bytes with the same temporary-file
  accounting. The final pass decodes the complete frame. A REPL
  check verified two inputs retain independent bytes after reuse of
  the source buffer, that refilling one input preserves the other,
  and that unsupported keys and oversized frames use the full codec.
  The two-budget paired comparison is under
  `/var/tmp/pg-lisp-p13-forward-sort-frame-ab.Uu0K9l/`.
  The first trial's reader reached evaluated-key cursor frames. It
  did not reach aggregate frames, whose sort keys are projected slots
  in the argument vector. A REPL extension located numeric and NULL
  keys in that vector, preserved out-of-order and repeated key slots,
  and rejected truncations across text, bytea, and integer payloads.
  A file-backed merge checked stable ties, NULL keys, unsupported
  nested values, oversized fallback records, and quota release after
  the final run was exhausted. Three eligible frames passed through
  unchanged. In the 64-run comparison, the projected path forwarded
  every intermediate frame of the three 64 KiB interleaved workloads.
  CPU fell 2.6–6.0% and allocation fell 3.04–8.11 MiB. The sorted
  binary int4 and int8 controls saved about 1 MiB and used 0.3–1.4%
  more CPU. The 4 MiB cases forwarded zero frames. Indexed and 4 MiB
  controls also showed timing variation with zero hits. Logs are under
  `/var/tmp/pg-lisp-p13-forward-sort-frame-projected-ab.sDfwyU/`.
  A separate direct ordered-STRING_AGG replay trial calls the existing
  transition after the existing DISTINCT check. A REPL comparison with
  the generic path passed sixteen combinations of text and bytea,
  small and large budgets, DISTINCT and ordinary replay, and empty
  and nonempty input with NULL values and delimiters. The live comparison
  is under `/var/tmp/pg-lisp-p13-ordered-direct-transition-ab.VRvSAD/`.
  A REPL prototype appended borrowed bytea and UTF-8 field spans
  directly to the existing STRING_AGG transition storage. It matched
  the owning transition after 65 combinations of NULL and empty
  fields, ASCII, multibyte text, and bytea. The check overwrote the
  source after each append. A malformed UTF-8 sequence split across
  two fields raised an error and preserved the existing result prefix.
  The disposable final-merge reader retained one encoded frame per
  input and consumed the winning row before advancing its input.
  Sixteen REPL comparisons matched the owning path and exercised 160
  borrowed rows. DISTINCT and unsupported order keys used normal
  decoding. The 64-run comparison with the same direct transition in
  both arms is under `/var/tmp/pg-lisp-p13-terminal-aggregate-ab.vdjytm/`.
  A mixed-format REPL comparison added 70,000-byte fallback fields
  to the same merges and matched the owning path in all sixteen
  cases, with 320 borrowed rows. The live SQL comparison recorded
  zero borrow hits, so its timings do not measure the proposed
  optimization. The follow-up traces merge eligibility, decoded key
  prefixes, projected-row offsets and accepted field pairs.
  The trace reached the final merge and saw all 50,000 compact frames
  per query. In the clean image, three workspace specials were
  declared after the wrapper's definition, causing its LET bindings
  to be lexical. The warm REPL already had the special declarations.
  The corrected comparison asserts 50,000 borrowed frames for every
  targeted trial and zero for controls. Logs are under
  `/var/tmp/pg-lisp-p13-terminal-aggregate-checked-ab.sXSu8Z/`.
  All 64 result and hit-count checks passed. Borrowing saved
  3.30–9.13 MiB of allocation. At 4 MiB, CPU rose 8.5% for bytea,
  16.4% for UTF-8 and 3.7% for ASCII127. At 64 KiB, bytea and UTF-8
  CPU rose 7.9% and 8.5%, while ASCII127 fell 3.9%. The borrowing
  trial stayed out of production.
  A REPL capacity check measured 32, 33 and 158 encoded bytes per
  representative row for bytea, short UTF-8 and ASCII127. Adding a
  hypothetical 20-byte typed index per row gives 2.60, 2.65 and
  8.90 MB at 50,000 rows, before slab and sort scratch overhead.
  The current projected-run charges are 12.50, 10.40 and 16.15 MB.
  The first two cases can justify testing a compact arena at 4 MiB;
  ASCII127 would still spill at that budget. A typed two-key index
  sorter matched 16,384 result positions against the ordinary
  comparator across four direction combinations with duplicate keys.
  A 4 MiB arena REPL prototype staged and replayed all 50,000 bytea
  and short UTF-8 frames, and 19,887 ASCII127 frames before refusing
  the next append with no change to the arena. All 119,887 retained
  rows matched payload and stable key order. The capacity check
  included the reserved index backing, encoded bytes, and codec scratch.
  The arena can write its encoded frames as ordinary sort runs. At
  64 KiB, a file-backed REPL fixture wrote 11 runs and replayed all
  3,000 rows with their original sequence across ties. Stream and file
  quota charges were released. A separate executor REPL check matched
  sixteen text and bytea aggregate cases and staged 2,000 rows. The live
  comparison asserts the expected admission and spill paths at both
  budgets. Logs are under `/var/tmp/pg-lisp-p13-compact-sort-arena-ab.bnIZg8/`.
  An executor REPL check inserted a NULL key after four staged rows.
  It matched generic output at both budgets for text and bytea and
  verified one compact spill per handoff. A separate 50-byte quota
  check failed the second frame of a spill with SQLSTATE 53400,
  registered no finished run, and released all temporary charges.
  The live comparison passed all 64 result and path checks. At 4 MiB,
  short bytea and UTF-8 staged all 50,000 rows without spills and
  ASCII127 wrote three runs. Nevertheless, the three cases used
  11.4–19.8% more CPU and allocated about 5.4 MiB more. At 64 KiB,
  CPU changed by −3.8% to +0.9%. The arena stayed experimental.
  The first profiling harness stopped after the baseline CPU report
  because shell quoting removed the string quotes in its hit-count
  assertion. The corrected 4 MiB CPU and allocation profiling run is
  under `/var/tmp/pg-lisp-p13-compact-sort-arena-profile.gl1Rdm/`.
  A REPL codec trial reads and writes compact frames at their offsets
  inside the arena, skipping the scratch copy in both directions. It
  matched 24 zero-offset reference cases byte for byte, including
  unaligned offsets, NULLs, UTF-8, nested values, near-limit bytea,
  oversized fallback, and unchanged bytes bordering successful writes.
  The completed profiles attributed 27.7% of bytea, 30.2% of UTF-8,
  and 16.2% of ASCII127 arena CPU samples to generic vector SORT,
  including its comparator. A stable signed-key radix pass matched
  all 16,384 comparison checks. In six alternating REPL trials per
  arm at 50,000 rows, median CPU fell from 18.3 to 0.88 ms for narrow
  keys and from 17.5 to 0.83 ms for wide signed keys. The live arena
  comparison adds in-place codec access and budgets both index arrays
  and radix counters. Logs are under
  `/var/tmp/pg-lisp-p13-radix-compact-sort-arena-ab.ki529y/`.
  Boundary testing matched another 39,184 positions across empty,
  constant and mixed-key inputs, including signed int4 limits,
  repeated keys, and all four direction combinations.
  The checked live trials measured 5.3–21.8% less CPU for the three
  interleaved aggregates at 64 KiB and 8.1–40.4% less at 4 MiB.
  Allocation fell 1.75–5.78 MiB at 64 KiB and rose about 3.1 MiB
  at 4 MiB. Short bytea and UTF-8 ran without spilling at 4 MiB.
  The prototype's fallback writes a run even when the ordinary sort
  could keep the same rows in memory. Production must preserve
  in-memory handoff in that case, including at temp_file_limit=0.
  The quota-safe REPL revision transfers already evaluated items in
  encounter order before accepting the unsupported row. It matched
  all sixteen text and bytea cases with temp_file_limit=0, including
  the four arena handoffs. Those handoffs wrote no runs.
  The executor integration keeps the compact state on the existing
  run buffer and uses its ordinary merge and cleanup. Growth reserves
  key and frame replacement overlap, both radix index arrays, the
  histogram, and codec scratch. Five focused Rove tests passed. A
  production-path REPL check confirmed stable replay when the third
  row had a NULL key, with zero temp-file allowance and zero I/O.
  Two focused Rove regressions now cover the zero-quota handoff and
  complete replay and cleanup after merging spilled compact runs.
  Matched live results are under
  `/var/tmp/pg-lisp-p13-production-compact-sort-arena-ab.5HJwJW/`.
  The 64-run comparison passed its result, admission, and spill checks.
  At 64 KiB, bytea and UTF-8 CPU fell 13.5% and 19.6% and allocation
  fell 3.70 and 4.60 MiB. ASCII127 CPU was flat. At 4 MiB, CPU fell
  24.1%, 28.4%, and 6.5%, respectively, with 4.10–5.10 MiB more
  allocation. Peak RSS on 4 MiB ASCII127 rose 6.38 MiB. Short bytea
  and UTF-8 staged all 50,000 rows without spills at 4 MiB. The
  paired C qualification is under
  `/var/tmp/pg-lisp-p13-compact-sort-arena-qualified.3FSVud/`.
  The paired client timings put the 4 MiB interleaved bytea and UTF-8
  cases at 2.63× and 2.66× C CPU and 3.83× and 3.84× peak RSS.
  ASCII127 measured 1.99× CPU and 2.06× peak RSS. At 64 KiB the
  same cases still measured 3.22–3.47× C CPU.
  The fallback now spills a prefix directly when its ordinary row
  charge already fills work_mem. A smaller prefix releases its key
  arrays before decoding frames into the ordinary buffer. Its backing
  frame array stays live until the transfer completes, temporarily
  overlapping the ordinary rows. Three focused Rove tests passed.
  A REPL test transferred 400 previously staged rows through the
  direct-spill fallback on a NULL key and verified order and cleanup.
  The first paired C campaign completed all 108 client cases and
  passed binary Bind/DataRow, old heap layouts, external TOAST,
  portal reload, snapshot, shared temp quota, and cleanup fixtures.
  Injecting SQLSTATE 57014 after the first compact spill write left
  both staged rows available for retry and released the incomplete
  run's file and quota. Review also found excessive singleton-group
  allocation. The initial 8 KiB of ordinary row charges now stays
  with the ordinary list before it can be transferred to the arena.
  Four focused Rove tests passed. Three 10,000-singleton REPL pairs
  measured about 6.1 MB allocated on both paths and no arena created.
  A focused regression checks that a NULL key at the activation
  boundary preserves the full ordinary prefix charge.
  The updated large-query comparison is under
  `/var/tmp/pg-lisp-p13-delayed-compact-sort-arena-ab.dtfXu8/`.
  All 64 delayed-activation results and path checks passed. At 4 MiB,
  interleaved bytea, UTF-8 and ASCII127 CPU fell 23.5%, 25.7% and
  7.7%, respectively. At 64 KiB the first two improved by 14.5%
  and 18.6%, and ASCII127 rose 3.2%. The arena sizing comparison
  adds a mixed-width UTF-8 holdout at 64 KiB and is under
  `/var/tmp/pg-lisp-p13-rebalanced-sort-arena-ab.hk0ZVu/`.
  The sizing comparison reduced CPU 2.3–10.1% and allocation
  0.79–3.24 MiB across four interleaved aggregates. Mixed-width
  peak RSS rose 7.36 MiB. The prototype remains experimental.
  The ordinary and arena spill writers share frame writes and quota
  accounting. Four focused Rove tests and an interrupt-and-retry
  REPL check passed after this refactor. The larger sizing repeat is
  under `/var/tmp/pg-lisp-p13-rebalanced-sort-arena-holdouts.9zkrwd/`.
  The repeat passed all 84 result and path checks. At 128 KiB, the
  sizing change reduced CPU 1.2–9.1% across the four aggregates.
  Mixed-width peak RSS fell 2.27 MiB at 128 KiB. At 64 KiB, its
  11.92 MiB peak increase included 4.02 MiB already present before
  the query, and the query added a median 13.32 MiB with the sizing
  change versus 5.35 MiB without it. A diagnostic repeat forces a
  full collection before measurement in both arms. Logs are under
  `/var/tmp/pg-lisp-p13-rebalanced-sort-arena-rss-attribution.3RCGmf/`.
  All 36 diagnostic checks passed. Mixed-width pre-query RSS was
  within 0.02 MiB across variants. Peak RSS fell 5.87 MiB at 64 KiB
  and 3.91 MiB at 128 KiB. ASCII127 peak RSS was flat at 64 KiB and
  rose 2.91 MiB at 128 KiB. The ordinary startup behavior remains
  the performance gate.
  The signed 64-bit radix prototype matched 39,184 boundary and tie
  checks, including keys outside the fixnum range. Across six
  alternating REPL trials per arm at 50,000 rows, narrow bigint keys
  sorted in 1.57 ms versus 18.61 ms for vector comparison. Full-range
  keys sorted in 1.84 ms versus 17.96 ms. The production arena still
  admits int2 and int4 keys.
  The live bigint trial uses signed keys near both bigint limits
  and checks complete aggregate output plus arena admissions. The
  first run stopped before timing on an unavailable delimiter helper.
  The retry uses a bytea literal and is under
  `/var/tmp/pg-lisp-p13-bigint-arena-checked-ab.hmYxve/`.
  A mixed int4/bigint REPL spill check matched all 1,800 rows against
  the ordinary comparator, including bigint limit keys and stable
  ties. A shared-width radix kernel prototype also matched all
  39,184 signed bigint boundary and tie checks.
  All 36 checked bigint queries matched the expected result and
  admitted all 50,000 rows per trial. CPU fell 5.5–25.0% at 64 KiB
  and 17.8–33.1% at 4 MiB. Peak RSS changed by −3.05 to +0.30 MiB.
  The shared typed radix kernel supports signed 32-bit and 64-bit
  arrays, with each pass compiled for its key width. The executor now
  selects 64-bit arrays when either projected key is bigint. Growth
  charges the wider arrays and their replacement overlap. Five focused
  Rove tests passed in a fresh Lisp worker, including mixed int4/bigint
  ordered spill replay. The integrated bigint comparison is under
  `/var/tmp/pg-lisp-p13-production-bigint-arena-ab.q8MlEQ/`.
  A capacity probe checked the reserved backing after every append
  for both key widths at 64 KiB, 128 KiB and 4 MiB. Both widths held
  50,000 short UTF-8 frames at 4 MiB. ASCII127 reached the first run
  boundary at 13,273 rows with 32-bit keys and 12,945 with 64-bit keys.
  The integrated 36-run matrix passed every result and admission
  check. CPU fell 2.9–22.5% at 64 KiB and 31.9–42.1% at 4 MiB.
  At 4 MiB, allocation rose 4.31–5.81 MiB while peak RSS fell
  0.23–1.83 MiB. Short bytea and UTF-8 ran without spilling. The
  direct C comparison is under
  `/var/tmp/pg-lisp-p13-bigint-arena-paired-c.KD3oPB/`.
  A REPL spill holdout checked 500 single-key rows each for int2,
  int4 and int8. All used the ordinary run, preserved ties, and
  released temporary quota on exhaustion.
  All 36 direct C comparisons matched full-range bigint output.
  At 64 KiB, median CPU was 3.57–5.64× C. At 4 MiB, bytea, UTF-8
  and ASCII127 measured 3.39×, 3.02× and 2.21× C CPU and 3.91×,
  3.83× and 2.11× peak RSS, respectively. Independent review checked
  65,536 positions across both widths, both directions, and mixed-width
  pairs. Its two 3,000-row ordered spill checks also passed.
  The saved-image CPU and allocation profiles use the same checked
  full-range bigint queries at both budgets. Logs are under
  `/var/tmp/pg-lisp-p13-bigint-arena-profile.4MAmyR/`.
  All twelve profile cells completed. At 64 KiB, frame encoding and
  decoding appeared on 6.7–13.5% of CPU stacks each, and binary
  expression evaluation appeared on 11.9–13.5% for short bytea and
  UTF-8. The arena now uses the configured memory budget up to the
  bounds of its 32-bit offsets and Lisp arrays. An 8 MiB REPL case
  retained and replayed all 80,000 mixed int4/bigint rows in order
  with temp_file_limit=0.
  A signed decode trial reused the existing signed heap readers on
  bounded spill spans. At 240,000 REPL frame decodes per sample,
  median signed-limit CPU fell from 25.13 to 20.75 ms and allocation
  fell from 48.03 to 42.26 MB. Narrow-key CPU fell from 21.03 to
  19.13 ms with similar allocation. The matched live comparison is
  under `/var/tmp/pg-lisp-p13-signed-sort-decoder-ab.jTw8P6/`.
  The signed reader matched all 78 integer and offset combinations
  and rejected truncations at each frame boundary. A separate
  x86-64 signed store matched the existing encoder in 8,192 writes
  and cut isolated frame encoding CPU from 16.70 to 15.59 ms per
  240,000 frames. It has not been included in the live comparison.
  The decoder comparison passed all 72 result checks. Full-range
  bigint CPU fell 0.2–3.5% and allocation fell 1.14–2.18 MiB across
  both budgets. Int4 CPU changes were mixed. The compact decoder
  now uses the existing signed 64-bit reader only for bigint frames.
  Three focused Rove tests passed, including mixed-width spill replay.
  The combined image passed strict compilation and all 108 paired
  client measurements at 64 KiB and 4 MiB. Median Lisp-to-C CPU ratios
  spanned 2.72–3.57× and 2.20–3.18×, respectively. Peak RSS ratios
  spanned 2.10–4.15× and 2.17–4.08×. Live binary Bind and DataRow,
  indexed old tuples and external TOAST, and portal reload, snapshot,
  shared quota and cleanup checks passed. Logs are under
  `/var/tmp/pg-lisp-p13-final-arena-qualified.Cn2nL1/`.
  A REPL aggregate-key evaluator reused the checked integer callbacks
  already used by SQL routines. It matched 48 ordinary evaluations
  for modulo, comparisons, addition, subtraction and searched CASE,
  including NULL inputs, bigint overflow and division by zero.
  Median CPU for 240,000 evaluations fell from 12.65 to 3.29 ms for
  int4 modulo and from 67.27 to 13.71 ms for the full-range bigint CASE.
  The live per-row callback lookup passed all 72 result checks across
  bytea, short UTF-8 and ASCII127. Each trial used two bound callbacks
  for all 50,000 rows. Median bigint CPU fell 6.0–18.7% across both
  budgets. Int4 CPU rose 3.7–9.4%. A follow-up binds the callbacks once
  when the sorted aggregate iterator is built. First-trial logs are
  under `/var/tmp/pg-lisp-p13-bound-sort-key-eval-ab.qJgwR0/`.
  The iterator-bound trial passed all 72 result checks in the same
  matrix. Bigint CPU fell 11.5–26.5%. Int4 CPU fell 3.6–6.5% in five
  cells and rose 0.7% in 64 KiB ASCII127. Allocation differences stayed
  within 0.03 MiB. Peak RSS changes ranged from 1.69 MiB lower to
  7.29 MiB higher, with the largest increase in 64 KiB ASCII127 int4.
  A REPL comparison covered mixed bound and ordinary keys on twelve
  grouped and ungrouped rows, including NULL and a rejected FILTER whose
  order key would raise division by zero. Logs are under
  `/var/tmp/pg-lisp-p13-iterator-bound-sort-key-ab.F3gT69/`.
  The executor now binds eligible integer key readers with the sorted
  aggregate iterator. The focused Rove run passed ordered FILTER and
  fallback key evaluation, ordinary MIN origins, and mixed-width spill
  replay. The first integrated build passed strict compilation and all
  108 paired client measurements. Median CPU spanned 2.40–3.45× C at
  64 KiB and 1.64–3.19× at 4 MiB. Peak RSS spanned 2.08–4.14× and
  2.16–4.08×. Live binary Bind and DataRow, indexed old tuples and
  TOAST, and portal lifecycle checks also passed. Logs are under
  `/var/tmp/pg-lisp-p13-bound-keys-qualified.MPfOfD/`.
  The shared evaluator matched values and SQLSTATEs for 2,112 int2,
  int4 and int8 arithmetic and comparison inputs, including NULLs and
  signed limits. Reader storage now allocates only when a key binds.
  Across three REPL samples of 300,000 reader preparations for two
  unordered descriptors, allocation fell from 9.6 MB to zero per sample.
  Independent review matched results and errors in nine prepared-query
  comparisons, including joins, grouped parameters, FILTER and CASE.
  The lazy-reader image passed 72 paired result checks covering
  full-range bigint and smallint CASE with NULLs and an independent
  third sort key. Across bytea, short UTF-8 and ASCII127, median CPU
  ranged from 2.84–3.60× C at 64 KiB and 2.03–3.35× at 4 MiB. Peak
  RSS ranged from 2.17–4.29× and 2.12–3.86×. Corrected holdout logs
  are under `/var/tmp/pg-lisp-p13-bound-key-holdouts-checked.iKvI1w/`.
  The first holdout run's expected order erroneously used the integer
  value to distinguish rows whose CASE results were both NULL.
  Radix histogram, scatter and index initialization now poll between
  chunks of 65,536 positions in large runs. The small-run loop keeps
  its original polling cadence. Both key widths matched the previous
  permutation at sizes from 1,024 to 262,144, including either side
  of the chunk boundary. Four Rove checks passed, including an injected
  cancel after the first histogram chunk and both spill replay cases.
  The updated radix image passed strict compilation, 108 paired
  client results, binary protocol checks and portal lifecycle. The
  4 MiB short-UTF-8 aggregate had Lisp CPU samples of 36.2, 72.0
  and 87.5 ms, giving 4.91× the C median. A five-sample repeat with
  bytea and ASCII127 holdouts checks that variation. Qualification
  logs are under `/var/tmp/pg-lisp-p13-radix-polls-qualified.yOjY7t/`.
  The five-sample repeat passed all 60 result checks. At 4 MiB,
  short UTF-8 and bytea each measured 2.52× C CPU, and ASCII127
  measured 2.09×. At 64 KiB the ratios were 3.15×, 3.41× and 2.92×.
  Peak RSS ratios were 3.79×, 3.82× and 2.16× at 4 MiB, and 4.00×,
  3.97× and 2.29× at 64 KiB. Logs are under
  `/var/tmp/pg-lisp-p13-radix-outlier-repeat.tmcZW0/`.
  A same-image rerun of intermediate spill-frame forwarding passed
  all 72 result checks with the compact arena and bound key evaluation.
  At 64 KiB, it forwarded 20,538–45,046 frames per query, cut CPU by
  2.0–5.8%, saved 1.47–8.04 MiB of allocation, and changed peak RSS
  by −0.07 to +0.52 MiB across both key widths and all three payloads.
  The 4 MiB controls forwarded none. A REPL check matched 25 framed
  key combinations, rejected their truncated prefixes, and checked a
  shared decoder call at a nonzero offset. The overlay still carries
  its own prefix parser. Logs are under
  `/var/tmp/pg-lisp-p13-current-forward-frames-ab.D9MVDz/`.
  A follow-up REPL variant uses the ordinary spill decoder's byte,
  size, field and position checks for projected intermediate reads.
  It matched 25 framed cases, the existing error messages for 730
  truncations, and ordinary acceptance or errors on 256 byte mutations
  in an unprojected UTF-8 field. C's `readtup_heap` and `writetup_heap`
  retain the minimal tuple body across an intermediate tape merge and
  extract its first sort key separately. The live shared-decoder trial
  is running with the same Lisp input and output formats.
  The shared-decoder trial passed all 72 checks. At 64 KiB, median
  CPU changed from 5.4% lower to 0.4% higher, with 1.55–8.08 MiB less
  allocation. Peak RSS changed by at most 0.18 MiB for short values
  and rose 6.20–8.79 MiB for ASCII127. The 4 MiB controls still
  forwarded no frames. Logs are under
  `/var/tmp/pg-lisp-p13-shared-forward-decoder-ab.loqUls/`.
  A REPL variant then read short frames directly into input-owned
  buffers. Interleaving two input streams preserved the first frame's
  bytes and both key vectors. An oversized frame used the ordinary
  owning decoder. The live comparison is running on that variant.
  The input-owned variant passed all 72 checks. At 64 KiB, median
  CPU fell 3.3–8.6% and allocation fell 1.55–8.18 MiB. Peak RSS
  changed by −0.03 to +0.57 MiB in five cells. In the ASCII127 int4
  case it rose 8.33 MiB, of which 8.05 MiB was growth during the query.
  The 4 MiB cases still forwarded no frames. An on-disk REPL merge
  also preserved stable ties, used ordinary replay for an oversized
  frame and released all temp quota. Logs are under
  `/var/tmp/pg-lisp-p13-forward-owned-input-ab.CM7mn6/`.
  A 72-check collection diagnostic separated the 64 KiB query from its
  setup. In its ordinary-start ASCII127 int4 sample, the 7.73 MiB
  peak difference included 5.86 MiB already present before the query.
  Both arms collected during ASCII127. The full-GC-before-query arm
  kept the process's existing RSS high-water mark, so it alone cannot
  establish the query-phase peak. Logs are under
  `/var/tmp/pg-lisp-p13-forward-owned-input-rss.JRF7v1/`.
  The next variant reuses one key vector and one sort item for each
  input stream. The file-backed merge still matched order and quota
  cleanup. Its diagnostic saves the prior high-water mark and resets
  the kernel counter before the measured query to capture that phase.
  The reusable-item trial passed 72 result checks at 64 KiB. With
  ordinary startup, median CPU fell 4.34–7.79% and allocation fell
  3.12–11.50 MiB across the six cases. Query-phase peak RSS fell
  2.21–4.51 MiB in three cases and changed by +0.01 MiB for UTF-8
  bigint. ASCII127 peaks rose 4.95 MiB with int4 and 0.85 MiB with
  bigint. With a full GC before the query, isolated peak RSS fell
  3.16–6.03 MiB in all six cases. The full-GC arm is diagnostic and
  the ordinary-start peaks remain the deployment comparison. Logs
  are under `/var/tmp/pg-lisp-p13-forward-reusable-item-rss.644X8c/`.
  Intermediate projected-integer merges now use one bounded encoded
  frame and comparison item per input. The reader shares the normal
  codec and charges reads and writes through the existing temp-file
  helpers. Output beyond that intermediate merge still uses ordinary
  owning reads. Ineligible frames leave their input on owning replay.
  The merge budget reserves slot storage and one box per bigint key.
  The first strict build found a call to a later inline accessor.
  The frame now holds the reusable key vector directly, and the fresh
  strict build passed. Independent review replayed mixed compact and
  ordinary frames, full-range bigint, NULL, duplicated key slots and
  oversized input. Injected quota and cancellation failures removed
  every intermediate file and returned its quota.
  The paired build after the bigint budget correction passed all 108
  client results, live binary and TOAST checks, and portal lifecycle.
  Median CPU at 64 KiB was 3.21× C for interleaved bytea, 3.01× for
  short UTF-8, and 2.70× for ASCII127. At 4 MiB those ratios were
  2.55×, 2.67× and 2.12×. Peak RSS ratios were 3.92×, 3.98× and
  2.33× at 64 KiB. Logs are under
  `/var/tmp/pg-lisp-p13-forwarded-spill-strict.xdzcu3/`.
  The standalone crash fixture now requests 64 KiB for the initial
  sort, forwards every argument through its merge fault wrapper, and
  checks the temp device before creating its cluster. It reclaimed
  the abandoned spill after killing the server, preserved all 30,000
  committed rows, and checked sort, FULL JOIN and intermediate-merge
  quota errors. Logs are under
  `/var/tmp/pg-lisp-p13-spill-crash-explicit-work-mem.Q8scbc/`.
  A focused Rove check placed a valid bigint encoding of sequence zero
  in an intermediate input and verified that the raw frame survived
  the merge. Ordinary re-encoding would have written an int4 field.
  The integrated forwarding A/B passed 72 timed and 72 result replays.
  At 64 KiB, int4 bytea, UTF-8 and ASCII127 and bigint bytea forwarded
  20,538–44,919 frames and saved 4.6–7.1% CPU and 3.15–11.55 MiB
  of allocation. Bigint UTF-8 and ASCII127 forwarded none. The
  capacity probe found 38-byte and 162-byte frames against budgets
  of 24 and 139 bytes. A smaller three-slot frame, aligned array
  charges and the observed 16-byte boxes admit those frames within
  the original charge. The REPL checked 192 frame sizes against
  actual retained object sizes. Evidence is under
  `/var/tmp/pg-lisp-p13-forwarded-spill-ab.iegKWY/` and
  `/var/tmp/pg-lisp-p13-forwarded-spill-capacity.MQCnSx/`.
  The intermediate reader now uses the smaller frame, derives the
  retained length from its original header, and charges aligned arrays
  and the Lisp object size for boxed keys. Four focused Rove tests
  passed, including a 232-byte-budget bigint reader. Strict compilation
  passed and the live admission comparison is running.
  The new frame passed 72 timed and 72 result replays. All six 64 KiB
  cases forwarded 20,538–45,046 frames, saved 4.3–6.3% CPU, and saved
  3.16–11.62 MiB of allocation. Peak RSS changed by −0.97 to +1.96 MiB.
  All 4 MiB controls forwarded zero frames. Logs are under
  `/var/tmp/pg-lisp-p13-bounded-forwarding-qualified.FRVsZx/`.
  Independent review matched the per-input sizing formula against
  1,536 SBCL object layouts and confirmed that oversized and ineligible
  frames still return owned rows. The new image is also being measured
  with relation and spill files on a space-checked regular filesystem.
  The regular-filesystem comparison passed all 108 result checks.
  At 64 KiB, median CPU for interleaved bytea, short UTF-8 and ASCII127
  was 3.24×, 3.10× and 2.70× C. At 4 MiB it was 2.54×, 2.48× and
  2.01×. Mixed UTF-8 cursor CPU at both budgets and several peak RSS
  ratios remain above 3×. Logs are under
  `/var/tmp/pg-lisp-p13-forwarding-disk.fSUZI9/`.
  A width-aware arena sizing trial uses the first completed run's
  observed frame size and the existing per-row index and permutation
  charges. It resizes only after successful spill when the projected
  capacity is at least one eighth higher. In 5,000-row REPL checks at
  64 KiB, int4 spills fell from 6 to 5 for short UTF-8, 25 to 16 for
  ASCII127 and 12 to 9 for mixed widths. Bigint spills fell from 7 to 6,
  25 to 17 and 13 to 10. Every case matched the same stable order and
  returned all temp quota.
  The one-time sizing trial passed all 96 live result checks. At
  64 KiB, median CPU fell 1.7–8.5%. At 128 KiB it fell up to 8.2%,
  with effectively flat short UTF-8 int4. Allocation fell 0.06–2.32 MiB
  and peak RSS changed by −9.41 to +3.09 MiB. The REPL exposed a skew
  where switching from wide to short values after the first run raised
  spill counts from 11 to 16 for int4 and 14 to 17 for bigint.
  An adaptive trial resizes only on the spill path that retries an
  incoming row. It allows a later change after two similar observations
  indicate sustained width drift. Under the same wide-to-short skew,
  it had nine int4 admission spills versus ten in the control and ten
  bigint admission spills versus thirteen. Alternating width blocks
  exposed one extra bigint spill in the small REPL probe.
  All 168 live runs matched the exact 50,000-row ordered aggregate.
  At 64 KiB, median CPU fell 0.8–8.1% and allocation fell 0.22–2.31 MiB.
  At 128 KiB, CPU changed by −7.0% to +0.3%. Alternating width blocks
  allocated 0.86–0.99 MiB more at 128 KiB after 13 resizes, even though
  their spill count fell. Every case used fewer spill runs. Median peak
  RSS changed by −5.63 to +6.61 MiB across both budgets. Logs are under
  `/var/tmp/pg-lisp-p13-adaptive-arena-width-ab.0VEX1v/` and
  `/var/tmp/pg-lisp-p13-width-aware-arena-retune-ab.KosTUf/`.
  All 96 larger-arena samples also matched the exact 120,000-row
  results. Every case used fewer spill runs at 512 KiB and 4 MiB.
  Median CPU changed by −17.2% to +10.8% at 512 KiB and by −20.9%
  to +7.8% at 4 MiB. At 4 MiB, reallocation increased cumulative
  allocation by 3.65–7.46 MiB, with up to 7.75 MiB more peak RSS.
  Adaptive resizing stays experimental. Logs are under
  `/var/tmp/pg-lisp-p13-adaptive-arena-larger-ab.GaTRl5/`.
  A fresh profile prepared and analyzed the 50,000-row indexed binary
  cursor at 64 KiB, then checked 16 CPU and six allocation repetitions
  for each of int4, int8, ASCII127 and mixed UTF-8. On mixed UTF-8,
  `copy-validated-utf8-span` accounted for 62 of 367 CPU samples in
  the function itself and 39.7% of sampled allocation paths. No such
  CPU hotspot appeared on the three controls. PostgreSQL's `textsend`
  passes the detoasted bytes to `pq_sendtext`. The Lisp wire projection
  validates the bounded heap span before it copies the octets into an
  independent value for delivery. Profiles are under
  `/var/tmp/pg-lisp-p13-current-cursor-profile.MEKoQf/`.
  A trial validated eight-byte prefixes containing either ASCII or
  four two-byte scalars, then resumed the scalar validator at the
  first unmatched boundary. The prefix check matched all 262,144
  substitutions in individual two-byte lanes. The complete copy
  matched 131,768 slices at multiple offsets and all single-byte
  mutations in five test strings. All 42 live cursor samples passed
  with exact results, including dense three- and four-byte holdouts
  and a payload that mixes all three multibyte widths. Median mixed
  cursor CPU changed by +0.7%, and allocations were effectively flat.
  The ASCII and two-byte prefix trial stays experimental. Logs are
  under `/var/tmp/pg-lisp-p13-packed-utf8-cursor-ab.NQYT0z/`.
  The terminal wire reader now also validates complete three- and
  four-byte UTF-8 groups at a time on x86-64. It hands the first
  unmatched boundary to the existing scalar validator and copies the
  original bounded span only after validation. The two allocating
  copy and decode wrappers now live in `pqcomm.lisp`. The hot source
  and runtime allocation checks passed, including 18 new packed
  validator argument cases with zero allocation and a wire-copy
  fixture with malformed and truncated groups.
  In a pinned comparison alternating validators in the same server,
  all 132 samples returned exact 50,000-row cursor results. Median
  paired CPU fell 7.5% for mixed UTF-8, 8.6–12.0% for dense two-,
  three- and four-byte payloads, and 2.4–9.0% in the other multibyte
  holdouts. Int4, int8 and ASCII127 changed by +0.5–1.1%, and measured
  allocation was effectively flat. Logs are under
  `/var/tmp/pg-lisp-p13-packed-utf8-paired-ab.TYld6t/`.
  Strict compilation passed. The paired C run returned exact results
  in 140 client measurements. Mixed UTF-8 CPU was 3.06× C at 64 KiB
  and 2.90× at 4 MiB, with peak RSS of 2.09× and 2.08×. At 64 KiB
  ASCII127 and dense three-byte text were 3.37× and 3.28× C CPU.
  Int4 and int8 CPU medians were below 3× at both budgets, with peak
  RSS of 3.82–4.09× C. Logs are under
  `/var/tmp/pg-lisp-p13-production-packed-wire-qualified.x7UFH1/` and
  `/var/tmp/pg-lisp-p13-production-packed-wire-strict.7lpgqY/`.
  An unbounded binary FETCH now groups complete small DataRows after
  a one-column spool crosses its ordinary spill threshold. It keeps
  the initial row and oversized values on the typed path, writes each
  packed run from reused scratch and seals the spool before sending
  any row. Finite temp quotas retain ordinary spill accounting. The
  final run drains within the source cursor's statement observation.
  Low-memory integer FETCH remains in the ordinary in-memory store.
  The gated same-server trial checked all 48 samples at 64 KiB. Median
  paired CPU fell 14.6–19.2% on ASCII127 and the three UTF-8 workloads.
  Allocation fell 17.0–19.8 MiB per 250,000 rows, with within 2% CPU
  change on the int4 and int8 controls. Logs are under
  `/var/tmp/pg-lisp-p13-gated-spill-only-fetch-ab.BjNAbP/`.
  The integrated build returned exact results in 140 paired C
  measurements. At 64 KiB, all seven CPU medians were 2.54–2.91× C.
  Mixed UTF-8 was 2.54× and ASCII127 was 2.62×. At 4 MiB, dense
  three- and four-byte workloads were 3.15× and 3.10×, and the other
  five were below 3×. Peak RSS across both budgets was 1.45–4.10× C.
  Logs are under `/var/tmp/pg-lisp-p13-production-fetch-spill-performance.piHzUI/`.
  Strict compilation, five focused Rove checks and the paired wire
  suite passed. The wire fixture covered mixed narrow and oversized
  rows, exact NULLs and Unicode, unlimited and resumed completion
  counts, and zero-quota failure before any DataRow. The Rove check
  also verified physical record counts and borrowed replay for both
  record widths. The paired rerun passed all 1,659 SQL comparisons
  and restart checks. Logs are under
  `/var/tmp/pg-lisp-p13-production-fetch-spill-qualified.SK1Qty/`.
  An additional 80-sample same-server comparison checked variable-width
  bytea and text spools containing mostly or entirely oversized rows.
  At 64 KiB, CPU fell 16.7–19.7% on variable bytea, ASCII127 and mixed
  UTF-8. Oversized cases changed by +0.4–0.7% CPU and +1.2 MiB allocated
  per 150,000 rows. At 4 MiB, the in-memory controls changed by at most
  1.1% CPU and 0.05 MiB allocation. All cursor contents matched. Logs
  are under `/var/tmp/pg-lisp-p13-production-fetch-spill-holdouts.WRZeSW/`.
  A follow-up trial lets already encoded binary text and bytea use
  any available frame space. The old 1,024 limit counted characters
  before spill and bytes after replay, forcing many wide UTF-8 rows
  through the streaming sender and its per-row flush. In 112 exact
  comparisons, the trial reduced wide text CPU 92.6–92.7% at 64 KiB
  and 29.1–30.6% at 4 MiB. Variable bytea CPU fell 5.5–12.1% and the
  integer controls were within 1.6%. The wide text cases allocated
  28.7–32.8 MiB less per 40,000 rows. Logs are under
  `/var/tmp/pg-lisp-p13-raw-wide-wire-ab.vKt6Pv/`.
  The binary encoder now uses frame capacity for raw text and bytea
  while retaining the bounded renderer for strings. Strict compilation,
  focused Rove capacity and spill tests, paired wire and SQL comparisons,
  and restart checks passed. The wire fixture exercises both the former
  1,024-byte cutoff and values wider than the full frame. In 140 paired
  C measurements at 20,000 rows, wide text CPU was 3.02–3.30× C at
  64 KiB and 3.98–4.07× at 4 MiB. Wide text peak RSS was 1.28–1.33× C.
  The other five cases were within 3× CPU at 64 KiB, and four at 4 MiB.
  Logs are under `/var/tmp/pg-lisp-p13-production-wide-wire-qualified.KXwxBS/`
  and `/var/tmp/pg-lisp-p13-production-wide-wire-performance.9CiTK1/`.
  The UTF-8 validator now uses AVX2 for long mixed-width spans that the
  existing word scanner cannot consume. It resumes at the lead of an
  unfinished scalar and uses the scalar walker from the first unmatched
  boundary. Heap projection and compact spill replay share the check.
  A build without the required SIMD exports passed valid and malformed
  mixed-span checks using the fallback. Strict compilation, eight
  focused Rove checks and the paired wire and restart suite passed on
  the SIMD-enabled build. Logs are under
  `/var/tmp/pg-lisp-p13-production-avx2-wire-portable-qualified.NL7LMV/`.
  In the 126-sample comparison, AVX2 reduced median wide-text CPU
  28.5–30.5% at 4 MiB. SSE2 reduced it 10.3–16.2% and stays experimental.
  After integration, the two 20,000-row wide-text cases measured
  2.27–2.50× C CPU at 64 KiB and 2.65–2.79× at 4 MiB, with peak RSS
  1.28–1.33× C. The variable bytea holdout still measured 3.25× C CPU
  at 4 MiB. Logs are under `/var/tmp/pg-lisp-p13-mixed-vector-utf8-ab.1ykQlN/`
  and `/var/tmp/pg-lisp-p13-production-avx2-wire-performance.sllAtX/`.
  The current checkout passed another 108 paired cursor and ordered
  aggregate measurements at 50,000 rows on the regular filesystem.
  All nine CPU medians were within 3× C at 4 MiB. At 64 KiB, seven
  were within 3×, with interleaved bytea at 3.27× and interleaved short
  UTF-8 at 3.01×. Mixed UTF-8 cursor CPU was 2.65× at 64 KiB and 2.75×
  at 4 MiB. Peak RSS still exceeded 3× on the narrow cursors and on
  several bytea and text aggregates. Logs are under
  `/var/tmp/pg-lisp-p13-latest-disk-ordered-cursor-qualified.Gj2lsY/`.
  A 64 KiB ordered-aggregate profile verified every result across 30
  CPU and six allocation repetitions per payload. Compact spill encoding
  and decoding accounted for 10.4% and 13.1% inclusive CPU on bytea,
  and 13.7% and 11.7% on short text. Heap deformation accounted for
  12.9% and 9.7%. A two-key merge comparator matched 80,000 comparisons
  across both order directions, NULL placement, ties, projected and
  cached keys, and full-width bigint. Its median CPU improvements were
  concentrated on short text at 64 KiB and ASCII127 at 4 MiB. Bytea
  changed by at most 2% and allocation was flat, so it remains experimental.
  Logs are under `/var/tmp/pg-lisp-p13-current-ordered-profile.e5fCYs/`
  and `/var/tmp/pg-lisp-p13-integral-merge-comparator-ab.4bkni7/`.
  Plain sequential scans now reuse the canonical fixed-prefix reader
  for a final inline bytea, text or varchar column. Unreadable canonical
  layouts and scans with wire, slot, origin or TOAST demand keep their
  existing decoding. A direct check matched 1,728 layouts across NULLs,
  nonzero tuple offsets and short and long varlena values. In 96 live
  paired samples, ordered bytea, short text and ASCII127 used 4.7–10.6%
  less median CPU at 64 KiB and 4 MiB. Allocation changed by at most
  0.11 MiB per three 50,000-row operations, and the int8 cursor control
  was effectively flat. Six focused Rove tests, strict compilation and
  the paired wire, SQL and restart checks passed. Logs are under
  `/var/tmp/pg-lisp-p13-canonical-seq-reader-ab.8oOhSN/` and
  `/var/tmp/pg-lisp-p13-production-canonical-seq-qualified.n3krLh/`.
  A stack-allocated sort item trial saved 6.83–6.87 MiB per three
  50,000-row ordered aggregate calls across bytea, short UTF-8 and
  ASCII127 with int4 and bigint sort keys. A forced NULL key exercised
  the switch from compact runs to the owning fallback at three offsets.
  Median paired CPU fell 0.3–6.9% at 64 KiB and rose 1.6–5.1% at 4 MiB
  across the five aggregate cases. The int8 cursor allocation control
  was effectively flat. The trial remains experimental. Logs are under
  `/var/tmp/pg-lisp-p13-transient-active-sort-item-ab.N2OI0M/`.
  A reusable-item variant passed 144 result checks and six forced fallback
  cases across int4 and int8 keys. It saved 6.84–6.92 MiB per three
  50,000-row aggregates. At 64 KiB, bytea improved and short text rose
  5.7%. At 4 MiB, bytea and short text rose 4.9–7.7% while ASCII127
  improved. The reusable item stays experimental. Logs are under
  `/var/tmp/pg-lisp-p13-reusable-active-sort-item-ab.gujLy2/`.
  A separate compact-frame encoder scratch trial matched the exact bytes
  and status of 288 staged items, including full runs and unsupported rows.
  It also passed six forced spill fallbacks and 144 live result checks.
  At 64 KiB, allocation fell 0.64–2.90 MiB per three aggregates and CPU
  changed from −4.5% to +0.6%. At 4 MiB, allocation fell 0.11–0.15 MiB
  and int4 bytea CPU rose 7.7%. A same-function follow-up isolates reuse
  from recompilation of the stage function. Logs for the first trial are
  under `/var/tmp/pg-lisp-p13-packed-run-frame-scratch-ab.dQExgS/`.
  The same-function follow-up again passed all 144 result checks. At
  64 KiB, reuse saved 0.63–2.90 MiB per three aggregates. At 4 MiB,
  int4 bytea and short-text CPU rose 4.6% and 5.5%, respectively, while
  allocation fell by at most 0.16 MiB. The scratch reuse remains
  experimental. Logs are under
  `/var/tmp/pg-lisp-p13-balanced-frame-scratch-ab.yUhfVC/`.
  A projected-frame encoder trial matched 2,160 frame and boundary
  cases and all 144 live results. At 64 KiB, int4 and bigint bytea CPU
  fell 3.7% and 2.4%. At 4 MiB, short-text CPU rose 3.8%, with
  allocation effectively flat across the matrix. The encoder remains
  experimental. Logs are under
  `/var/tmp/pg-lisp-p13-projected-frame-encoder-ab.JJUjjD/`.
  The projected-frame decoder matched 19,227 valid and malformed cases
  and all 144 live results. At 4 MiB, short text and ASCII127 used
  3.9–4.8% less CPU, while int4 bytea used 2.7% more. At 64 KiB,
  short-text CPU rose 3.2%. Allocation was effectively flat. The decoder
  remains experimental. Logs are under
  `/var/tmp/pg-lisp-p13-projected-frame-decoder-ab.PCG9jG/`.
  The current production image passed 90 regular-filesystem pairs at
  50,000 rows. All nine CPU medians met 3× at 4 MiB, and eight of nine
  met it at 64 KiB. Interleaved bytea measured 3.087× at 64 KiB and
  2.231× at 4 MiB. All six narrow groups that exceeded 3× RSS at each
  budget were already above their budgets before the client operation.
  Lisp peak RSS at readiness was about 67.6 MiB. The narrow client
  cases added 0.3–3.8 MiB after setup and ANALYZE. Logs are under
  `/var/tmp/pg-lisp-p13-current-disk-qualified.3LvzTI/`.
  The checkpoint image at `53e8a8d7495` passed the same 90 paired
  disk runs. All nine CPU medians met 3× at both budgets. Interleaved
  bytea measured 2.995× at 64 KiB and 2.117× at 4 MiB. Peak RSS
  ranged from 2.17–3.87× C across both budgets. The six cases over
  3× at 64 KiB and seven at 4 MiB had already exceeded that threshold
  before client execution. Among those cases, the client operation
  added at most 1.52 MiB to the median Lisp peak. Logs are under
  `/var/tmp/pg-lisp-p13-posting-checkpoint-disk-qualified.4PRNkQ/`.
  A process trace on the same checkpoint verified 15 loads of 50,000
  rows across integer, bytea, ASCII127 and mixed UTF-8. Median peak
  RSS was 64.3–64.4 MiB at readiness, 69.6–69.7 MiB after table
  creation, and 101.0–112.8 MiB after the insert. Inserts allocated
  156.2–271.2 MiB. ANALYZE added at most 0.1 MiB to the median peak
  and client execution added at most 2.3 MiB. The trace separates
  anonymous, file and shared resident memory. Logs are under
  `/var/tmp/pg-lisp-p13-checkpoint-rss-attribution.1YKGAg/`.
  The matching allocation profiles verified all 50,000 rows per
  payload. The inclusive B-tree insertion path accounted for
  15.6–24.8% of samples and TOAST tuple preparation for 3.7–9.5%.
  WAL page contributor bookkeeping accounted for 1.6–2.4%. Logs
  are under `/var/tmp/pg-lisp-p13-checkpoint-setup-allocation-profile.oXAd6G/`.
  A same-image trial shared read-only WAL contributor list tails.
  The REPL matched 96 contributor combinations. All 30 loads
  passed, saving 2.97–3.10 MiB of allocation per insert workload.
  Median peak RSS moved between 2.31 MiB lower and 0.91 MiB higher.
  Median CPU moved between 1.5% lower and 2.4% higher. The trial stays
  outside production. Logs are under
  `/var/tmp/pg-lisp-p13-wal-contributor-tails-ab.5uWi2F/`.
  A trial put stack-local page keys on the owned read and borrowed
  read paths. The dirty maps, references and clean-page provenance
  kept their existing heap-owned keys. In a REPL probe, 100,000 visible-page
  lookups went from allocating 4.81 MB to zero. The same-image trial
  passed all 30 population and client checks and saved 13.67–13.80 MiB
  of allocation per insert workload. Median CPU changed between
  1.2% lower and 1.0% higher. Median peak RSS moved between 1.52 MiB
  lower and 1.23 MiB higher. Twelve focused Rove tests passed across
  spill, cache identity, borrow, recovery and B-tree paths. Logs
  are under `/var/tmp/pg-lisp-p13-wal-stack-lookups-ab.NlFPxy/`.
  Strict compilation, WAL crash recovery and segmented index replay
  passed. With a 32-page dirty limit, five paired workloads rejected a
  late secondary-index duplicate, rolled back the entire insert and
  matched all 12,128 binary rows per payload before and after immediate
  restart. REPL checks on the two-path image confirmed zero allocation for
  100,000 visible-page lookups and 100,000 resident borrows with a
  reused handle. Logs are under
  `/var/tmp/pg-lisp-p13-stack-wal-read-qualified.6eC7Il/` and
  `/var/tmp/pg-lisp-p13-stack-wal-forced-spill-recovery.O4aXDr/`.
  The new image passed all 90 disk pairs. Six of nine CPU medians met
  3× at 64 KiB and eight of nine at 4 MiB. Bytea, interleaved bytea and
  interleaved text measured 3.080×, 3.231× and 3.026× at 64 KiB.
  At 4 MiB only bytea exceeded the threshold, at 3.111×. Peak RSS
  ranged from 2.15–3.98× C. The comparison against C was a separate run
  from the previous checkpoint and does not isolate the lookup change.
  Logs are under `/var/tmp/pg-lisp-p13-stack-wal-final-disk-qualified.5PPlmL/`.
  An alternating same-image comparison passed 70 client pairs. Stack
  keys saved 13.67–13.78 MiB in setup. Cursor CPU fell 1.7–9.0%, while
  ordered bytea CPU rose 33.0–33.4% and interleaved bytea and text
  rose 2.2–9.7%. A separate 64-run comparison chose lookup modes
  independently for setup and client execution. With stack keys
  during setup, all 24 aggregate runs collected during the client
  operation, using about 1.7–2.1 ms of GC CPU. None collected after
  setup with heap keys. The int4 cursor showed the reverse pattern.
  Switching only the client lookup mode did not move the GC boundary.
  For ordered bytea, median client CPU was 10.3–10.4 ms after setup
  with heap keys and 13.8 ms after setup with stack keys. Logs are
  under `/var/tmp/pg-lisp-p13-stack-wal-client-ab.GoSKMn/` and
  `/var/tmp/pg-lisp-p13-stack-wal-setup-client-factorial.dVXaKD/`.
  A narrower trial used stack keys only in the owned WAL read.
  The borrowed reader kept its previous lookup. All 42 same-image
  disk pairs passed at 64 KiB and 4 MiB. Every setup saved
  4.52–4.61 MiB of allocation, setup CPU stayed within 1.4%, and
  client CPU fell 0.2–9.4% across all fourteen case/budget groups.
  Peak RSS moved between 5.11 MiB lower and 2.46 MiB higher. Logs
  are under `/var/tmp/pg-lisp-p13-stack-owned-wal-client-ab.n4nEhh/`.
  The owned-read image passed all 90 C comparisons. Peak RSS ranged
  from 2.13–3.87× C and ordered bytea reached 3.49× CPU at both
  budgets. An alternating comparison of separately built committed
  and trial images passed 70 client pairs without switching code at
  runtime. The trial saved 4.41–4.61 MiB per setup, while ordered bytea
  client CPU rose 24.7–26.8%. Other client CPU changes ranged from
  2.8% lower to 8.3% higher. The WAL lookup change was reverted.
  Logs are under `/var/tmp/pg-lisp-p13-stack-owned-wal-final-disk-qualified.VdglI3/`
  and `/var/tmp/pg-lisp-p13-stack-owned-wal-two-image-ab.XUCJU9/`.
  Reusing the uniqueness probe's encoded key for a fixed-width index
  matched 18 REPL encodings and passed 21 same-image setup and client
  pairs. It saved 8.3–9.9 MiB per single-key load and 17.6 MiB for
  the two-column fixed-width key. Allocation was effectively flat in
  the variable-width control. Setup CPU changed between 3.9% lower
  and 2.3% higher. The int8 cursor collected during all three client
  trials with reuse and during none of its controls. Its median
  client CPU rose 17.4%. Int4, ASCII127 and mixed UTF-8 cursors saw
  the reverse shift in collection timing. The trial remains outside
  production. Logs are under
  `/var/tmp/pg-lisp-p13-fixed-index-key-reuse-ab.Lrka8F/`.
  The key-reuse review confirmed that eligibility must cover every
  physical key column. A fixed-width expression beside a compressible
  text column cannot justify skipping its storage encoding. An
  eligible encoded key is still usable when a separator makes the
  insertion leaf ambiguous. Both the key and the leaf hint belong to
  the current locked uniqueness attempt.
  A 63-run diagnostic compared 16, 32 (the default) and 64 MiB
  between SBCL collections on seven 50,000-row holdouts at 64 KiB
  work_mem. At 16 MiB, median client peak RSS fell by 10.9–14.9 MiB
  across all seven. Median client CPU rose about 19% for ordered
  bytea and 7% for interleaved bytea as collections moved into the
  query. At 64 MiB, peak RSS rose by 21.8–33.6 MiB across all seven.
  The runtime settings were diagnostic only. Logs are under
  `/var/tmp/pg-lisp-p13-gc-interval-diagnostic.GC0sZw/`.
  Applying the 3× RSS ceiling to the production disk comparison
  puts int4, int8 and the bytea/text aggregate cases at ceilings of
  79.3–86.0 MiB. Their measured peaks need another 16.2–23.5 MiB
  reduction. The ASCII127 cursor at 4 MiB needs 2.9 MiB. The
  remaining cursor and aggregate cases already meet that ceiling.
  A REPL trial carried the next reusable line-pointer search position
  inside a private heap batch page. It returned the same TIDs, reuse
  flags and page bytes as the current implementation across 18
  different sparse layouts, including the final failed insert.
  A page-only timing used about 45% less CPU for sparse refill
  and 60% less CPU for appending to a page with no holes. The broad
  SQL comparison measures this separately from VACUUM trimming.
  At 30,000 rows, 36 compared SQL pairs verified the row counts,
  sums, and heap batch path. Int4 and int8 refill CPU fell
  6.2–11.3% across both deletion layouts. ASCII127, bytea127,
  inet, and the indexed control changed by 3.6% lower to 0.6%
  higher. Paired refill WAL matched in every case. Median refill
  peak RSS differed by at most 0.15 MiB. Logs are under
  `/var/tmp/pg-lisp-p12-p14-heap-refill-cursor-checked-ab.KTF2ez/`.
  The production change advances the search only on the current
  private batch page and keeps the remaining-slot capacity check
  before publication. In 36 pairs with separately built baseline
  and production cores, int4 and int8 setup CPU fell 3.7–7.3%
  and refill CPU fell 6.2–8.8%. Other setup and refill medians
  moved by at most 1.9%. WAL matched in both phases in all
  pairs, with effectively flat allocation and peak RSS. Logs are
  under `/var/tmp/pg-lisp-p12-p14-heap-refill-cursor-production-ab.3ElKqj/`.
  The Rove publication fixture fills two separate batches on the
  same heap page and checks the published TIDs, tuple CTIDs, FSM
  capacity before and after the last hole, and the retained LP_DEAD
  slot. It passed with four existing FSM, compaction and executor
  batch checks.
  Clean-cache strict compilation and the paired autovacuum
  relation-option and threshold-reload check against C passed.
  Logs are under `/var/tmp/pg-lisp-heap-refill-qualification.zrNoI9/`.
  The paired wire recheck passed 1,659 C comparisons, binary
  Bind and DataRow checks, 26 controlled DML concurrency cases,
  and RETURNING portal, spill and restart coverage. Logs are
  under `/var/tmp/pg-lisp-p12-p13-heap-cursor-wire-qualification.dLMpCl/`.
  The current production core also passed 108 result-checked
  client measurements at 50,000 rows on the regular filesystem.
  At 64 KiB, the interleaved bytea median was 3.039× C CPU and
  the other eight were 2.474–2.939×. At 4 MiB all nine were
  2.019–2.930×. Median peak RSS across the two budgets was
  2.136–3.910× C. Logs are under
  `/var/tmp/pg-lisp-p13-heap-cursor-client-recheck.AgXryc/`.
  The local client parity matrix on the production heap layout
  passed 189 scenarios per engine with psql 20devel. With
  psql 16.15, both engines had 182 successes and seven
  expected diagnostics. The owned startup-timeout scenario
  was deferred in both runs. Logs are under
  `/var/tmp/pg-lisp-p13-heap-layout-client-matrix.sHQxXb/`.
  The saved image at `566bbe1cdf1`, after the indexed INSERT changes,
  reproduced those results with psycopg2 2.9.11 and psycopg 3.2.9.
  The same image passed the local extended-protocol, DML and
  RETURNING, portal lifecycle, window spill, and transactional catalog
  checks. The segmented text, segmented bytea, and unsigned index
  VACUUM comparisons passed with zero Lisp repeat FREEZE WAL. The
  pg-are ASDF suite also passed. See the matrix and workflow logs in
  `/var/tmp/pg-lisp-p13-current-client-parity.Yr9js3/` and
  `/var/tmp/pg-lisp-p13-current-workflow.9D8ebV/`.
  The saved image with the subsequent DELETE and TOAST prefix changes
  passed both matrices again, with the startup-timeout scenario deferred.
  See `/var/tmp/pg-lisp-p13-post-prefix-client-parity.RFFBsG/`.
  A separate REPL trial reused up to 64 assignment vectors within
  generated INSERT SELECT batches. The 150-row rejection fixture
  preserved order and values, including all 86 retained scalar
  fallback vectors. A mixed-width fixture kept an oversized scalar
  row valid after later batches reused their workspace. Across 36
  pairs at 30,000 rows, eligible int4, int8 and bytea127 setup
  allocated 1.3–1.4 MiB less, and their refills allocated 0.6–0.7
  MiB less. WAL volumes matched. The uncast ASCII literal, inet,
  and the indexed case bypassed the batch path in this test.
  Logs are under `/var/tmp/pg-lisp-p12-p13-inline-batch-rows-ab.vMvDzU/`.
  The 48-pair holdout at 50,000 rows included typed ASCII127,
  smallint and UUID through the batch path. Eligible refills
  allocated 1.1–1.2 MiB less, with matching WAL. Alternating
  ASCII127 refill used 21.4% more CPU and spent 4.25 ms more
  CPU in collection. The workspace remains experimental.
  Logs are under `/var/tmp/pg-lisp-p12-p13-inline-batch-rows-holdout-ab.5GuT0f/`.
  A separate scratch trial reuses formed tuple buffers only after
  the preceding private batch has copied their bytes into heap
  pages. A REPL check matched all 288 tuples byte for byte,
  including NULL bitmaps and variable-width header boundaries,
  and reused 260 buffers.
  The 48-pair SQL check preserved all WAL volumes and results.
  Eligible refills allocated 1.1–4.2 MiB less. Alternating
  ASCII127 had 10.4 MiB lower peak RSS and used 24.0% more CPU,
  including 4.4 ms more collection CPU. Alternating bytea127
  used 12.0% less CPU while peak RSS rose 8.7 MiB. UUID refill
  CPU rose 16.3% in the alternating layout. Tuple reuse also
  remains experimental. Logs are under
  `/var/tmp/pg-lisp-p12-p13-inline-tuple-workspace-ab.2oiXre/`.
  A separate text-encoding trial keeps the previous string
  identity and its UTF-8 bytes for each target attribute
  within one generated INSERT SELECT statement. In 288 REPL
  tuple checks, all physical bytes matched across short and
  wide strings, NULLs, varying identities and mixed non-text
  attributes. The check verified 160 reuses of the same encoded
  vector. Tuple publication continued to copy its input bytes.
  At 50,000 rows, all 54 SQL pairs passed with matching WAL.
  Dense and mixed UTF-8 refills saved 7.6–9.5 MiB of allocation
  and used 8.9–19.7% less CPU. Their peak RSS rose by 2.5–17.4 MiB.
  ASCII127 saved 3.4 MiB of refill allocation, with CPU within
  2.1% and peak RSS moving between 2.7 MiB lower and 1.0 MiB
  higher. The trial remains experimental. Logs are under
  `/var/tmp/pg-lisp-p12-p13-inline-text-cache-ab.ClL6VU/`.
  A projected-item charge trial matched 416 checks against the generic
  charge and passed six forced spill fallbacks and 144 live checks.
  All five aggregate CPU medians fell 0.7–2.6% at 64 KiB. At 4 MiB,
  int4 bytea and short-text CPU rose about 2%, while the other three
  aggregates improved. Allocation stayed flat. The trial remains
  experimental. Logs are under
  `/var/tmp/pg-lisp-p13-projected-sort-charge-ab.mdLwsd/`.
  Computing the same charge directly in the ordered aggregate appender
  passed six forced fallbacks and 144 live checks. At 64 KiB, int4 bytea
  CPU was flat and the other aggregate medians fell 0.6–2.0%. At 4 MiB,
  short-text CPU rose 2.6%, and allocation stayed flat throughout.
  The direct appender charge also remains experimental. Logs are under
  `/var/tmp/pg-lisp-p13-fixed-row-charge-ab.vl2Opn/`.
  Strict compilation and the paired wire and SQL suite passed again
  after the generated INSERT and stored-routine SUM changes. This run
  checked 1,659 C comparisons, binary Bind and DataRow parity, and
  restart. Logs are under
  `/var/tmp/pg-lisp-p12-p13-current-strict-wire-qualified.RkrpPe/`.
  The regular-filesystem comparison passed all 108 paired measurements.
  Interleaved aggregates at 64 KiB used 3.07× C CPU for bytea, 2.92× for
  short UTF-8 and 2.71× for ASCII127. The other six cases were below 3×.
  At 4 MiB, all nine cases were below 3× CPU, including the three
  interleaved aggregates at 2.28×, 2.29× and 1.96×. Peak RSS remains
  above 3× for several narrow and aggregate cases. Logs are under
  `/var/tmp/pg-lisp-p13-canonical-seq-disk-qualified.7dT5g6/`.
  A 126-sample comparison of 4, 16 and 32 KiB reusable DataRow buffers
  at 4 MiB work_mem found median CPU changes between −2.3% and +2.1%
  across int4, int8, ASCII127, mixed and wide UTF-8, and variable bytea.
  Allocation was effectively flat. The larger buffers stay experimental.
  Logs are under `/var/tmp/pg-lisp-p13-larger-datarow-buffer-ab.9C32en/`.
  A 64 KiB REPL sizing probe rebalanced the arena once, after its first
  flush, using the observed mean frame width. It reduced the run count
  from 70 to 44 for bytea, 51 to 45 for short UTF-8, and 242 to 150 for
  ASCII127 at 50,000 rows. The probe counted runs in memory. A live
  trial needs to release the empty old arena before allocating its
  replacement and measure mixed-width rows as a holdout.
  Live SELECT range scans now reuse a private buffer across B-tree
  leaves. Detaching a live scan borrows its current frame for the
  first leaf and retains a separate decode buffer for later leaves.
  At 50,000 rows, 48 pairs across separately built images saved
  1.86–1.90 MiB on the indexed bytea variants and reduced CPU there
  14.3–16.2% at both work_mem budgets. Peak RSS on those variants
  fell 4.50–5.24 MiB. The binary and interleaved controls changed
  by −4.3% to +2.1% CPU and by at most 0.03 MiB of allocation.
  A failed detach also deletes its unpublished spool promptly, so
  the original cursor can resume without holding extra temp quota.
  The focused Rove fixture injected failure at the seal after the
  detaching clone crossed leaf boundaries in both directions. It
  verified that the spool file was removed, the group lease and
  live leaf stayed intact, and the original resumed with the exact
  remaining TIDs while reusing its buffer. A separate REPL check
  interleaved two real range scans under one group lease and
  verified distinct buffers and exact detached replay. Equality
  and spool-only scans construct no leaf scratch cell.
  Logs are under `/var/tmp/pg-lisp-p13-live-index-leaf-buffers-ab.fz69o0/`.
  Strict compilation and all 108 paired client runs at 50,000 rows
  passed with the range-only constructor and failed-spool cleanup.
  Indexed shared and single bytea used 4.66–5.01× C CPU and
  3.74–3.81× peak RSS. The indexed aggregate operation added
  0.43–0.75 MiB to the pre-operation peak. Interleaved ASCII met
  both 3× targets at both work_mem budgets. The portal lifecycle,
  binary Bind and DataRow, and external TOAST checks passed.
  Five physical Rove tests covered backward scans across a writer,
  nested parking, survival of an inner detach after outer spool
  failure, seal failure and interruption during stream acquisition.
  The legacy interruption fixture now forwards the spool opener's
  arguments so the test reaches the intended cancellation.
  Logs are under `/var/tmp/pg-lisp-p13-live-index-leaf-buffers-qualified.bkQazj/`.
  A REPL trial loaded the adjacent attribute count and infomask in one
  32-bit read using the existing page reader. All 240 comparisons of
  values and metadata matched across three modes, five type combinations,
  NULL and non-NULL inputs, and 16 tuple offsets. Across seven alternating
  batches of 240,000 deformations per type, median CPU fell 4.4% for int8
  and 2.0% for varchar(127). Int4, wide text, and bytea moved by less
  than 1%. The independent header reads stay in place.
  Two further REPL variants copied inline bytea into a typed output
  vector using REPLACE or an explicit loop for spans up to 16 bytes.
  All 432 value and metadata comparisons passed. With seven alternating
  batches of 240,000 deformations per case, REPLACE was within 2.2%
  of SUBSEQ throughout. The loop saved about 3% on widths 0 and 1,
  was flat at 8, and cost 1.8% at 15. The int4 and varchar(127)
  holdouts also regressed. The inline bytea path keeps SUBSEQ.
  A 50,000-row profile on the current checkpoint checked the single and
  shared indexed bytea aggregates and the interleaved bytea and text
  aggregates. Each case verified 32 CPU-profile and eight allocation-profile
  executions at 64 KiB. Heap deformation accounted for 34.2% and 22.4% of
  the indexed CPU samples when callees were included. The indexed TOAST and
  dropped-column materializer accounted for 1.4% and 2.4%. In both
  interleaved cases, heap deformation accounted for less than 9%.
  Logs are under `/var/tmp/pg-lisp-p13-ordered-50000-current-profile.Wl8CdW/`.
  An indexed trial mirrored the sequential scan's materialization gate.
  It skipped the second row walk when the descriptor had no dropped
  columns, origins were disabled, and deformation ruled out external
  values. All 64 result checks passed at 50,000 rows across both budgets.
  The trial alone compiled the overlay, though, and entered the timed
  query with 1.5–8.8 MiB more RSS across the case medians. CPU varied
  in both directions. Use a matched compilation for any further A/B.
  Logs are under `/var/tmp/pg-lisp-p13-index-materialize-gate-ab.aeLbc5/`.
  A second trial reused the immutable heap page's line-pointer count as
  the sequential scan does. An isolated REPL test matched normal, dead,
  and out-of-range slots and cut line-pointer fetch CPU from 14.32 ms to
  9.39 ms per batch of 870,000 fetches. In the matched-compilation A/B,
  all 64 query results passed and allocation stayed within 0.06 MiB.
  Indexed aggregate CPU fell 11.8–30.3% at 64 KiB and varied by up to
  1.3% at 4 MiB. The unchanged interleaved ASCII control moved 35.7%
  at 4 MiB, so those timings do not establish an end-to-end benefit.
  Logs are under `/var/tmp/pg-lisp-p13-index-cached-lp-ab.dhmOJ4/`.
  An isolated fixed-prefix reader trial reused the existing fixed field
  plan plus the bounded reader for a final inline bytea, text, or varchar.
  On 128 rows including NULLs and nonzero tuple starts, decoded values
  matched. In seven alternating batches of 240,000 rows per type, median
  CPU fell 24–26% for int4 and int8, 29–31% for bytea widths 0–127, and
  18–21% for wide text and varchar(127). The indexed executor trial also
  keeps the general fallback for origin capture and noncanonical rows.
  Direct REPL checks confirmed fallback on NULL, old tuple descriptors,
  compressed values, external TOAST pointers, and dropped columns.
  The existing wire UTF-8 value matched for five text inputs, including
  empty, non-ASCII, and both sides of the short varlena boundary.
  The matched-compilation executor trial passed 64 checks at 50,000 rows.
  Indexed aggregate CPU fell 17.8–38.1% and int4/int8 cursor CPU fell
  13.7–19.0% at both budgets. The varchar(127) cursor moved +2.6% and
  −29.2%. Allocation stayed within 0.06 MiB. Peak RSS varied, including
  a 6.9 MiB increase for the 64 KiB varchar cursor with a matching rise
  before the timed query. Logs are under
  `/var/tmp/pg-lisp-p13-index-canonical-reader-ab.dJan1O/`.
  The indexed iterator now reuses the visible tuple's infomask and uses
  this reader where the descriptor supports it. The general decoder and
  materializer handle fallback. The focused Rove ownership and fallback
  test and three existing heap deformation regressions passed.
  A separate REPL trial bound plain STRING_AGG argument slots and
  constant delimiters once and stepped the existing transitions directly.
  Empty, all-NULL, and mixed inputs matched with one or two aggregates.
  Isolated CPU fell 58–72% for bytea widths 1 and 15 and text width 8
  in the single-aggregate cases, and 22% for text width 127. The live
  comparison tests both optimizations independently and together.
  The matched-compilation four-way comparison verified all 128 results.
  Counters confirmed both paths ran for the indexed bytea cases and
  neither ran for the interleaved controls. The direct transition alone
  cut indexed bytea CPU by 19.5–35.8%. Together the two paths cut CPU by
  24.6–52.1%, with allocation within 0.03 MiB. The reader alone cut
  int4, int8 and varchar(127) cursor CPU by 10.8–18.4% at both budgets.
  Interleaved controls varied widely, including an increase of 96.7%
  in an unchanged path. These data describe the alternating run and do
  not establish attainment of the C performance targets. Logs are under
  `/var/tmp/pg-lisp-p13-index-aggregate-four-arm.6Miks2/`.
  The direct transition now handles eligible ungrouped, already ordered
  STRING_AGG calls while retaining the general path for FILTER, computed
  arguments, argument sorts and origin capture. The ownership review
  matched 747 fixed and varlena rows after zeroing their source pages.
  Among 164,511 shortened tuple comparisons it found 18 diagnostic
  differences, all for the same truncated fixed header. The fixed
  validator now reports the general decoder's header error in that case.
  Strict compilation passed. Five focused Rove tests covered direct
  transition results on reused input, NULL and empty handling, the
  origin-aware fallback, canonical row ownership, short-span growth,
  and the fixed tuple boundary diagnostic. The first Rove worker ran
  out of immobile code space. A fresh worker completed the selection.
  The strict image completed 108 paired 50,000-row measurements across
  both work-memory budgets. Indexed bytea aggregates now use 2.61–2.98×
  C CPU and 3.74–3.85× C peak RSS. The timed queries added 0.32–0.71 MiB
  to the Lisp peak. Ten of eighteen cases met the CPU target and both
  interleaved ASCII cases met both targets. Interleaved bytea and text
  still used 3.59–4.34× C CPU and 3.74–3.92× peak RSS. Logs are under
  `/var/tmp/pg-lisp-p13-canonical-aggregate-qualified.qmR2DJ/`.
  In that matrix, the median pre-query peak was 20–22 MiB above the
  indexed bytea RSS budget and 23–32 MiB above it for the indexed integer
  cursors. The pre-query peak was already 17–22 MiB above the budget for
  narrow interleaved bytea and text. This attributes the shortfall to
  startup and fixture setup as well as query execution.
  A `/proc` trace of three fresh 50,000-row runs per payload measured
  roughly 64.8 MiB peak at readiness and 70.3 MiB after table creation.
  Inserting rows raised the peak to 101.6 MiB for int4, 114.6 MiB for
  int8, 105.0 MiB for bytea, 120.1 MiB for varchar(127), and 115.0 MiB
  for mixed UTF-8. Resident anonymous pages rose by 27.7–46.3 MiB.
  The narrow inserts allocated 179–203 MiB and the varchar inserts
  allocated roughly 707–904 MiB. ANALYZE moved the peak by at most
  0.03 MiB and the checked client operation added less than 1 MiB.
  Logs are under `/var/tmp/pg-lisp-p13-setup-rss-attribution.85Vh9I/`.
  The current insert allocation profiles verified 50,000 rows per case.
  Spilled WAL page reads accounted for 78.7% of the varchar(127) samples
  and 81.4% of the mixed UTF-8 samples. The varchar stack attributed two
  nearly equal shares to the pinned B-tree uniqueness root and the leaf
  reader. Narrow int4 and bytea had far fewer samples in page allocation.
  A trial supplies separate, statement-owned root and leaf scratch pages
  and keeps the existing key and spill checksum validation. Profiles are
  under `/var/tmp/pg-lisp-p13-setup-allocation-current-profile.chnAB6/`.
  The 30 matching runs at the default dirty-page bound verified result
  rows after insert. Median insert allocation fell from 707.0 to 238.3
  MiB for varchar(127) and from 904.1 to 300.2 MiB for mixed UTF-8.
  Their peaks fell 3.3 and 7.9 MiB. Int4 and bytea allocation was flat
  with peaks 1.6–1.8 MiB higher. Int8 allocation fell 13.4 MiB while
  its peak rose 5.6 MiB. The overlay's read handles finish before either
  scratch page is reused, and a nested equality probe cannot borrow the
  active pair. Logs are under
  `/var/tmp/pg-lisp-p13-unique-spill-scratch-ab.p9ljYX/`.
  At a 32-page dirty resident limit, all 30 checked runs reached the spill
  path. Reusing the buffers saved 738–772 MiB of insert allocation and
  5.6–7.4% of median insert CPU across the five payloads. Insert peak RSS
  fell 5.2–12.9 MiB in four cases and rose 3.9 MiB in mixed UTF-8. Logs
  are under `/var/tmp/pg-lisp-p13-unique-spill-scratch-forced-ab.PFNhph/`.
  Streaming INSERT SELECT now supplies a lazy private root and leaf
  workspace to the equality probe. Read handles use caller scratch for
  spilled pages after validating the exact WAL key and checksum, and
  do not mark a spilled read as a clean storage-manager read.
  Strict compilation and five focused Rove tests passed. The new
  spill-read regression checks distinct simultaneous buffers, reuse
  after release, clean-read provenance, and checksum failure cleanup.
  Review reproduced a same-probe reentry case in which a predicate
  moved the cached leaf to a sibling and skipped an outer match. A
  nested call through the same probe now uses an independent leaf
  reader for its whole predicate walk. The forced-spill test covers
  both outer matches across this nested call.
  The reentry regression and both spill-read regressions passed on the
  fixed source. With the Lisp dirty cache capped at 32 pages, a paired
  fixture rejected a late duplicate on the secondary unique index and
  rolled back its full insert. All 12,128 rows per type matched C
  before and after immediate restart. The five types include int4,
  int8, bytea, ASCII varchar(127), and mixed UTF-8. Logs are under
  `/var/tmp/pg-lisp-p13-insert-spill-recovery.GendX9/`.
  The new strict image checked 108 paired 50,000-row cases and recorded
  setup and ANALYZE separately. In both budgets, setup allocated about
  239 MiB for ASCII varchar(127) and 301 MiB for mixed UTF-8, consistent
  with the spill-buffer comparison. The indexed shared bytea aggregate
  used 2.75–2.95× C CPU and the single aggregate used 3.17–3.26× C CPU.
  Indexed bytea peak RSS was 3.72–3.92× C. The 4 MiB ASCII cursor and
  interleaved ASCII aggregate met both targets. Logs are under
  `/var/tmp/pg-lisp-p13-spilled-read-rss-qualified.SvHax4/`.
  The same image passed paired binary values, older indexed tuples,
  external TOAST aggregation, and live portal reload, snapshot,
  shared-quota, and cleanup checks.
  A disk-backed read counter verified ten 50,000-row populations. At
  the default resident limit, int4 and bytea made no spilled probe
  reads, while the two varchar cases reread the same root 29,859 and
  38,385 times. At a 32-page limit, each format reread an unchanged
  root 47,114–49,144 times. None reused the preceding leaf reference.
  Logs are under `/var/tmp/pg-lisp-p13-unique-root-reference-count.36f6Hb/`.
  An A/B trial reuses private root bytes only when the current WAL
  reference is identical and the destination has not been overwritten.
  All 40 A/B runs checked 50,000 rows. At the default resident limit,
  the two varchar cases used 2.7–3.7% less setup CPU. The int4 and
  bytea controls recorded no cache hits and varied by 1.4–3.1%.
  At a 32-page limit, all five types used 4.9–5.6% less setup CPU.
  Logs are under `/var/tmp/pg-lisp-p13-unique-root-memo-ab.Vjqoja/`.
  The root now retains a validated private page between probes. The
  buffer manager reuses it only for the same current reference and
  key, and clears the saved reference before any new acquisition.
  A leaf still uses plain scratch and nested reads stay independent.
  Four focused Rove tests covered replacement, clean overwrite, wrong
  keys, reentry, and the original spill-read paths. With a 32-page dirty
  limit, the production root cache also passed paired late-duplicate
  rollback and immediate restart. All 12,128 rows per payload matched
  C before and after restart across all five types. Logs are under
  `/var/tmp/pg-lisp-p13-insert-root-cache-recovery.CqPrvY/`.
  The current root-cache source also passed strict compilation, 108
  C differential DML cases, 26 controlled concurrency cases, resumable
  RETURNING and spill cases, and heap/index recovery after restart.
  The separate TOAST, unique-index concurrency, and UPDATE concurrency
  scripts passed. Logs are under
  `/var/tmp/pg-lisp-p13-root-cache-dml-qualification.6jU6nr/`.
  The run also passed paired scalar Bind and DataRow, indexed traversal
  of older tuple layouts, indexed aggregation with external TOAST, and
  the live portal reload, snapshot, shared-quota, and cleanup fixture.
  A spill codec REPL trial checked a two-byte length once per read or
  write and passed the recursive decoder's arguments explicitly. The
  encoded bytes, decoded values, and truncated-frame rejection matched.
  In seven alternating batches of 100,000 frames per case, decode CPU
  fell by up to 4.9%, with mixed results across integer, bytea, ASCII,
  and wider UTF-8 fields. Encoding varied from 4.6% lower to 3.5% higher.
  The existing codec stays in place.
  A merge REPL trial cached the best competing child while the same
  run stayed at the heap root and invalidated it after a sift or EOF.
  All 21,504 positions matched the stable reference across clustered,
  interleaved, mixed, and tied keys in eight to twenty-four runs.
  Median CPU fell 5.2% on clustered runs and 12.7% on ties, but rose
  4.1% on interleaved runs and 0.8% on mixed runs. The merge heap
  retains its existing comparisons.
  A temporary tournament merge matched all 21,504 stable positions as
  well. It cut isolated CPU 12.4% on interleaved runs and 21.2% on mixed
  runs, but cost 28.4% on ties. A variant cached the best competing run
  after repeated wins and skipped tree updates with one active run.
  That variant cut isolated clustered, interleaved, and mixed CPU by
  14.1%, 13.2%, and 19.8% respectively and was within 0.5% on ties.
  These tests timed existing spill files and have yet to measure full
  query cost or allocation.
  Direct edge checks also covered no input, empty runs, an uneven
  merge closed early, and exhaustion with one active run. Owned files
  were removed in both early-close and exhaustion cases.
  The matched-compilation tournament comparison passed all 64 query
  checks at 50,000 rows. The forced-sort cursors delivered exact order
  and counters confirmed the tree ran on those and the interleaved
  aggregates. Interleaved bytea and text CPU fell 0.9–3.1%, and sort
  cursor CPU moved between 9.4% lower and 0.4% higher. Allocation was
  within 0.06 MiB throughout. One indexed control moved 15.9% despite
  never using the tree. The query gains do not justify replacing the
  merge heap. Logs are under `/var/tmp/pg-lisp-p13-spill-tournament-ab.hvu201/`.
  An isolated STRING_AGG transition probe compared 50,000 appends
  with identical result bytes. Reserving the span once and copying
  into the typed byte buffer used 0.60, 0.85 and 1.17 ms for 1-, 8-
  and 15-byte inputs with a one-byte delimiter, against 1.21, 3.36
  and 6.07 ms with the general transition. The typed loop regressed
  at 127 bytes (7.22 vs. 4.30 ms), so the SQL trial kept the existing
  large-input path. These are isolated transition timings.
  The first SQL overlay ran 30 pairs across indexed and interleaved
  bytea plus the two interleaved text controls. Bytea CPU changed by
  −1.3% to +1.2% and allocation rose 0.06–0.13 MiB. The overlay
  duplicated length work and changed when the buffer was grown,
  so it stayed experimental. The wide-character transition showed
  a similar isolated speedup at widths 1, 8 and 15, with a slowdown
  at 127. A follow-up prototype leaves reallocation to the existing
  push path. Its REPL checks matched both bytea and wide text at
  widths 0, 1, 8, 15, 16 and 127, including NULL inputs and
  delimiters. Logs are under
  `/var/tmp/pg-lisp-p13-small-bytea-append-ab.XJ8j4o/`.
  The reserved-capacity overlay passed another 30 SQL pairs. Across
  the two budgets, the three bytea cases changed −4.2% to −0.1% CPU
  and the interleaved text cases changed −0.9% to +0.9%. Allocation
  stayed within 0.04 MiB, while peak RSS varied from −0.16 to
  +5.82 MiB. The largest apparent CPU saving was the 4 MiB shared
  bytea case. The one-byte SQL inputs still need wider holdouts to
  establish a general benefit. Logs are under
  `/var/tmp/pg-lisp-p13-small-reserved-span-ab.exNDFv/`.
  The wider SQL sweep passed all 30 pairs. Indexed bytea CPU fell
  9.1–11.0% at eight bytes and 15.3–15.4% at fifteen. Interleaved
  wide text fell 0.6–13.5% across both widths and budgets. The
  unchanged 127-byte control varied by 2.3–9.3% CPU and roughly
  ±6 MiB peak RSS, so individual timing and RSS shifts still have
  a noise floor. Allocation moved by less than 0.06 MiB throughout.
  The production path uses typed copying only for short values in
  already reserved space. Logs are under
  `/var/tmp/pg-lisp-p13-short-span-width-literal-sweep.glVC7y/`.
  The paired client qualification passed all 108 cases at 30,000
  rows, the portal lifecycle fixture, binary Bind and DataRow, and
  external TOAST. Indexed bytea CPU was 4.44–4.75× C. Interleaved
  ASCII met the CPU and RSS targets at both work_mem settings.
  Five focused Rove tests passed with the final fixnum declarations.
  After loading the final helper into the saved test image, a further
  24 paired binary cases matched C across both memory settings,
  six input widths, NULL values and delimiters, FILTER and distinct
  orderings. Logs are under
  `/var/tmp/pg-lisp-p13-short-string-agg-qualified.KKK9rU/`.
  An isolated UTF-8 trial decoded into a reused character buffer and
  copied the exact result out. It matched valid two-, three- and
  four-byte scalars and mixed strings at widths 1, 8, 15 and 127.
  At one scalar per field, all three non-ASCII cases were slower
  (1.27–1.76 ms versus 0.82–1.25 ms for 50,000 decodes). Larger
  fields showed mixed changes depending on width and byte density.
  This kept the existing exact-size allocation and light scalar
  count in the production spill decoder.
  In a pinned profile of analyzed 50,000-row indexed binary cursors,
  copying unread TIDs during suspension accounted for 36.8% and 36.7%
  of allocation samples for int4 and int8. Most of those samples were
  in the B-tree frame setup, which copied every leaf. The detaching
  range cursor now copies subsequent leaves into one private scratch
  page, allocated on the first new leaf. The cloned cursor's initial
  leaf remains shared and read-only. Source scans and equality scans
  keep their existing page ownership. Profile logs are under
  `/var/tmp/pg-lisp-p13-indexed-cursor-current-profile.fy1j2M/`.
  A pinned comparison on the final saved image used three fresh
  servers per mode for each case. The four cursors saved 1.83–1.91 MiB
  per run. Median CPU changed by −6.5% for int4, −0.9% for int8,
  −4.5% for ASCII127, and +0.5% for mixed UTF-8. Whole-process
  peak RSS changes ranged from −7.0 to +4.6 MiB and include fixture
  population. Every cursor verified all 50,000 result rows. Logs are
  under `/var/tmp/pg-lisp-p13-detach-leaf-qualification.STB639/`.
  Strict compilation, four focused Rove checks, and the live
  index-parking test passed. A separate REPL check exercised a backward
  composite range with compressed keys. A missing leaf raised XX001,
  and cancellation after the first spill chunk raised 57014, removed the
  partial spool, and left the original cursor usable for retry.
  The fresh paired PostgreSQL matrix passed all 72 result checks,
  along with the paired binary Bind and DataRow suite. At 192 KiB with
  ANALYZE, median cursor CPU was 3.12× C for int4, 3.34× for int8,
  3.55× for ASCII127, and 5.14× for mixed UTF-8. Shared and interleaved
  bytea aggregates took 5.59× and 4.31× C CPU. Across the six cases,
  peak RSS was 2.24–4.29× C with ANALYZE and 2.93–4.58× without it.
  Logs are under `/var/tmp/pg-lisp-p13-detach-leaf-paired.ZEiGDM/`.
  A terminal SELECT portal with one direct column now passes an owned
  projected vector to the wire consumer or FETCH spool. Ordinary plan
  consumers continue to receive the environment alongside the values.
  At 50,000 rows, three pinned same-image samples per mode saved
  0.75–0.78 MiB per cursor. Median CPU fell 5.9% for int4, 6.4% for
  int8, 1.4% for ASCII127, and 3.1% for mixed UTF-8. Two ordered bytea
  controls moved within 0.7% CPU with identical allocation. Peak RSS
  moved by −3.6 to +4.1 MiB across the six cases. Strict compilation
  and the paired binary Bind and DataRow suite passed. Logs are under
  `/var/tmp/pg-lisp-p13-terminal-projection-verified.qpmIs1/`.
  Five focused Rove checks and bounded Execute checks covered vector
  ownership, NULLs, binary and text formats, result shape, and exact
  FETCH boundaries. Code reload waits for a live portal to retire,
  while that portal can continue on its original iterator. The live
  portal lifecycle suite also passed snapshot, shared quota and cleanup
  checks.
  A fresh analyzed C comparison passed 60 result checks. Median CPU
  ratios for int4, int8, ASCII127, and mixed UTF-8 were 3.22×, 3.28×,
  3.36×, and 5.35×. Shared and interleaved bytea measured 5.59× and
  4.44×. Peak RSS across all six cases ranged from 2.26× to 4.19× C.
  Logs are under `/var/tmp/pg-lisp-p13-terminal-projection-paired.44xQPy/`.
  After the shared sequential-scan page change, a fresh comparison
  checked 50,000 rows at 192 KiB work_mem with three samples per engine.
  Median cursor CPU ratios were 3.93× for int4, 3.71× for int8,
  2.55× for ASCII127, and 5.13× for mixed-width UTF-8. Ordered bytea
  was 7.80× clustered, 4.50× interleaved, and 12.40× for two
  aggregates sharing the same ordering. Peak RSS was 3.92–4.45× C.
  Lisp allocation ranged from 18.95 to 34.63 MiB. All result checks
  passed. Logs are under `/var/tmp/pg-lisp-p13-client-scan-baseline.l0UtPL/`.
  The shared-order run omitted ANALYZE. The current unbounded index
  path requires an index-key correlation statistic. In a separate
  profile on the same fixture, spill encoding and decoding accounted
  for 85 of 692 self samples in the shared case, 42 of 368 in the
  clustered case, and 110 of 723 in the interleaved case. Logs are
  under `/var/tmp/pg-lisp-p13-ordered-aggregate-profile.Fvyn6O/`.
  The first shared-sort prototype materialized both evaluated argument
  pairs for each row. At 50,000 rows and 192 KiB, median Lisp CPU for
  the shared case changed from 68.54 to 65.82 ms in separate builds,
  but allocation grew from 34.63 to 39.74 MiB. All seven workload
  checks passed. Logs are under
  `/var/tmp/pg-lisp-p13-shared-string-sort.75YYv2/`.
  The narrower projection stores the referenced columns once and
  keeps constant delimiters in the transition descriptors. In the next
  seven-workload comparison, median shared bytea CPU was 41.29 ms
  versus 68.54 ms in the prior baseline, and allocation was 16.53 MiB
  versus 34.63 MiB. The shared case still used 7.51× C CPU and 4.21×
  peak RSS. The full paired wire suite passed the spill, quota rollback,
  NULL argument, and empty input cases. Logs are under
  `/var/tmp/pg-lisp-p13-shared-projection-verified.iG5WC3/`.
  Four alternating same-image samples confirmed the shared-bytea change
  at 50,000 rows and 192 KiB. Median CPU fell from 65.87 to 41.46 ms
  and allocation fell from 32.80 to 14.68 MiB. Both outputs matched in
  every sample. These measurements share one process high-water mark.
  Logs are under `/var/tmp/pg-lisp-p13-shared-projection-ab.2lDLAw/`.
  The second same-image run used 127-character text with bigint keys.
  Four alternating 50,000-row samples per mode reduced median CPU
  from 526.97 to 491.05 ms and allocation from 250.20 to 226.23 MiB.
  The interleaved bytea and three cursor controls changed within
  2.0% CPU and 0.3% allocation. All outputs matched. The process
  high-water mark was cumulative across workloads. Logs are under
  `/var/tmp/pg-lisp-p13-shared-projection-ab-text.YKbySE/`.
  An unconditional bulk-append trial used one capacity check per
  STRING_AGG row and copied each span with REPLACE. Median CPU improved
  from 481.76 to 433.93 ms for long text, but rose from 42.19 to
  44.83 ms for shared short bytea and from 72.52 to 73.70 ms for
  interleaved bytea. Logs are under
  `/var/tmp/pg-lisp-p13-string-aggregate-bulk-ab.BOY4DG/`.
  Keeping the element loop for spans of at most 16 elements retained
  the text improvement, from 481.29 to 435.00 ms. Short shared bytea
  rose from 40.36 to 41.69 ms. Interleaved bytea and the cursor controls
  moved within 0.9% CPU, with nearly flat allocation. Logs are under
  `/var/tmp/pg-lisp-p13-string-aggregate-range-ab.cvyZ8c/`.
  The final short-span path also defers the fill-pointer read. In
  four alternating samples per mode, long-text CPU fell from 483.57
  to 436.29 ms. Shared short bytea rose 2.4%, with flat allocation.
  Interleaved bytea and the three cursor controls changed within
  0.7% CPU and 0.3% allocation. Strict compilation and the full paired
  wire suite passed, including multibyte and binary appends, empty
  values and NULL delimiters. Logs are under
  `/var/tmp/pg-lisp-p13-string-aggregate-range-verified.jvMqu4/`.
  A 100,000-row call-graph pass attributed 141 of 226 inclusive
  samples in the long text aggregate to the character stream's
  string writer. Its default method called the character writer for
  each character. The bulk method now encodes complete UTF-8 spans
  directly and preserves byte order and the existing 4,096-character
  flush boundaries when writes mix strings and individual characters.
  At 50,000 rows and 192 KiB work_mem, same-image medians fell from
  426.46 to 182.08 ms for ASCII and from 699.23 to 351.72 ms for
  multibyte text, with allocation unchanged. Six bytea and cursor
  holdouts ranged from 4.2% lower to 2.9% higher CPU. Fresh paired
  runs measured 7.64× C CPU and 2.81× peak RSS for ASCII and 4.20×
  CPU and 1.42× peak RSS for multibyte text. Strict compilation,
  focused Rove and the paired wire suite passed. Logs are under
  `/var/tmp/pg-lisp-p13-client-scan-callgraph.GDERdy/`,
  `/var/tmp/pg-lisp-p13-bulk-utf8-ab.fAQqiQ/` and
  `/var/tmp/pg-lisp-p13-bulk-utf8-c-matrix.LIyiaY/`.
  Bulk output preserves the character hooks on client-query and JSONB
  array-count streams. Focused tests cover rejection of SQL NUL and
  enforcement of the array size limit during string writes.
  Text STRING_AGG now starts with an ASCII accumulator and widens at
  the first non-ASCII value or delimiter. At 50,000 rows, the
  same-image ASCII median fell from 191.02 to 95.24 ms and allocation
  from 225.71 to 93.57 MiB. Multibyte text CPU fell 2.0% with unchanged
  allocation, and six bytea and cursor holdouts ranged from 1.5% lower
  to 2.6% higher CPU. Fresh paired runs measured ASCII at 3.32× C CPU
  and 1.68× peak RSS and multibyte text at 4.50× CPU and 1.42× peak
  RSS. Strict compilation, six focused Rove checks and the full paired
  binary suite passed. Logs are under
  `/var/tmp/pg-lisp-p13-compact-string-aggregate-ab.5DRCKb/` and
  `/var/tmp/pg-lisp-p13-text-aggregation-verified.GyVoNS/`.
  Text bytea delivery now emits bounded ASCII spans in both hex and
  escape formats. Small values use the existing encoded row cache.
  At 50,000 rows, same-image CPU fell 82–88% and allocation fell 90–97%
  across the 32-byte and 127-byte cursor cases. Ordered bytea aggregate
  CPU fell 6–10%, and binary bytea, ASCII, int4 and int8 holdouts stayed
  within 4%. The fresh paired matrix measured 7.83–14.01× C CPU for
  cursor delivery and 4.31–4.35× for ordered aggregates, with peak RSS
  at 3.86–4.49× C across all six cases. Strict compilation, focused
  Rove coverage and the full paired binary suite passed. Logs are under
  `/var/tmp/pg-lisp-p13-bytea-text-ab-boundary.1dLlwp/` and
  `/var/tmp/pg-lisp-p13-bytea-text-verified.J9rxf2/`.
  A same-image trial read projected sort columns by slot instead of
  evaluating the bound column expressions. The ASCII aggregate rose
  2.5% in median CPU. Multibyte text fell 4.1% and shared bytea fell
  3.0%, with allocation effectively unchanged. All eight queries
  checked their results. The trial was reverted since the gain did
  not hold across text cases. Logs are under
  `/var/tmp/pg-lisp-p13-direct-shared-projection-ab.f25fov/`.
  The pinned C reference used a backward primary-key index scan for
  two bytea aggregates sharing an order at 192 KiB work_mem, with
  both clustered and shuffled inserts and before and after ANALYZE.
  None of the four plans reported temporary I/O. Logs are under
  `/var/tmp/pg-lisp-p13-ordered-aggregate-plan-oracle.z1Wufs/`.
  A same-image trial forced the matching index before ANALYZE at
  50,000 rows and 192 KiB work_mem. Clustered bytea, ASCII127 and
  int8 CPU fell 44%, 42% and 58%. With shuffled inserts, bytea CPU
  was flat and int8 fell 32%, but ASCII127 rose from 202 to 334 ms
  and allocated 486 MiB instead of 145 MiB. All 24 timed results
  matched. The planner still requires correlation statistics for
  this path. Logs are under
  `/var/tmp/pg-lisp-p13-ordered-index-ab.FwVMQC/` and
  `/var/tmp/pg-lisp-p13-ordered-index-ab.K9NZxc/`.
  Reusing a private page across index reads cut shuffled ASCII127
  allocation from 486 to 94 MiB, but cache misses no longer admitted
  pages. Shuffled bytea and int8 CPU rose from 70 to 130 ms and from
  63 to 127 ms. The index iterator retains its normal cache admission
  behavior. Logs are under
  `/var/tmp/pg-lisp-p13-index-read-scratch-ab.jGtvbr/`.
  The clean page cache can now reuse an unborrowed page vector when
  admitting a validated block. It removes the victim's old lookup
  before reading into the vector, and it copies an unregistered read
  under the storage lock when the borrow registry is full. A missing
  visibility fork leaves the cache resident. Focused Rove checks
  cover borrowed and owned reads, victim reuse, and invalid block
  reads without publishing either cache key.
  The final same-image matrix verified all 48 ordered-index samples.
  At 200,000 rows, shuffled bytea, int4 and int8 CPU fell 33%, 39%
  and 36%, with allocation falling from 1.60–1.61 GiB to 76–86 MiB.
  At 50,000 rows, shuffled ASCII127 fell from 317 to 218 ms and
  from 486 to 98 MiB allocated. Shuffled peak RSS fell 14–17%.
  Clustered CPU stayed within 4.1% and allocation fell in all four
  cases. The matrix forced the index in both modes. Planner selection
  was unchanged. Strict compilation, six focused Rove checks and the
  paired binary suite passed. Logs are under
  `/var/tmp/pg-lisp-p13-clean-cache-reuse-holdouts.ayDCCJ/`.
  An index-scan trial reused the terminal CLOG status cache across
  heap page readers. In the 50,000-row ordered-index cases, shuffled
  bytea, ASCII127, int4 and int8 CPU fell 35%, 18%, 39% and 34%.
  The clustered cases stayed within 1.3%. A follow-up deferred
  allocation until the eighth successful page acquisition. With
  mixed updates, shuffled ASCII127 fell from 232 to 187 ms and
  shuffled int8 from 116 to 50 ms. Four-row index ranges kept the
  same allocation and read counts. All result checks passed. Logs
  are under `/var/tmp/pg-lisp-p13-index-clog-ab.dRcZdB/` and
  `/var/tmp/pg-lisp-p13-index-clog-mixed-short-ab.8yyHpT/`.
  The index iterator now allocates its terminal cache on the eighth
  successful heap-page acquisition and releases it on exhaustion
  or close. Strict compilation, five focused Rove checks, the paired
  binary suite, and the spilled index parking fixture passed. The
  parking fixture covers replay, promotion, later index splits and
  reload before resuming the cursor. In the paired performance
  refresh, the 50,000-row cases without ANALYZE used 3.89–9.92×
  C CPU and 3.99–4.68× peak RSS. The two analyzed ordered bytea cases
  used 5.02–5.03× CPU and 3.87× peak RSS. All result checks passed.
  Logs are under `/var/tmp/pg-lisp-p13-index-clog-verified.V0htAR/`,
  `/var/tmp/pg-lisp-p13-index-clog-parking.8wz4Sv/`, and
  `/var/tmp/pg-lisp-p13-index-clog-client-qualification.oNo3qa/`.
  After the CLOG change, a pinned comparison forced the ordered
  index and compared it with scan-plus-sort before ANALYZE. Across
  both 192 KiB and 4 MiB work_mem, clustered bytea, ASCII127 and
  int8 improved, as did shuffled bytea and int8. The shuffled
  ASCII127 case was close at 192 KiB and slower with the index
  at 4 MiB (194 ms versus 139 ms). Logs are under
  `/var/tmp/pg-lisp-p13-index-clog-order-policy-ab.qg1RJM/`.
  A cost-model trial assumed zero correlation for unanalyzed
  aggregate inputs only when the physical heap and index fit the
  clean cache. With a 0.05 charge per extra page switch, it chose
  the index for shuffled bytea and int8 at both work_mem settings
  and kept the sequential path in the wider ASCII127 cases.
  An unguarded holdout showed a regression for predicates that
  leave very little sorting to do. At 192 KiB, an aggregate FILTER
  case rose from 40 to 65 ms and a selective WHERE case rose from
  24 to 51 ms. Both all-NULL and sparse-input STRING_AGG cases
  improved. All result checks passed. Logs are under
  `/var/tmp/pg-lisp-p13-cache-fit-order-policy-ab.ngecqY/` and
  `/var/tmp/pg-lisp-p13-cache-fit-order-holdout-ab.Dfovv4/`.
  Guarding selective WHERE, aggregate FILTER, nullable strict inputs,
  and nonempty TOAST storage still left a shared-cache regression.
  Two concurrent shuffled int8 aggregates over different 50,000-row
  tables raised median combined CPU from 211 to 474 ms and read
  calls from 1,132 to about 17,800 at 192 KiB work_mem. Each heap
  and index fit when considered alone. All result checks passed.
  The missing-correlation trial stayed out of production. Logs are
  under `/var/tmp/pg-lisp-p13-cache-fit-concurrent-ab.Y7m39c/`.
  Randomizing victim selection reduced median concurrent index
  reads from about 15,100 to 9,100 in a recheck, and CPU from
  436 to 368 ms. The two sequential plans used 210 ms and 1,132
  reads in the same recheck. The eviction trial stayed out of
  production. Logs are under
  `/var/tmp/pg-lisp-p13-cache-fit-eviction-ab.lNQajN/`.
  Reading unbounded B-tree leaves into private pages also failed
  the concurrent holdout. Median CPU rose from 437 to 635 ms and
  read calls rose from about 18,200 to 27,900, despite bypassing
  leaf admission to the shared cache. The sequential baseline
  used 200 ms. All results matched. Logs are under
  `/var/tmp/pg-lisp-p13-cache-fit-leaf-scratch-ab.y9SxT3/`.
  The updated cache also passed ordinary vacuum, clean-page retry,
  multi-batch vacuum recovery, and segmented index vacuum replay.
  Logs are under `/var/tmp/pg-lisp-p14-clean-cache-reuse-qualification.IpFxl3/`.
  Ordered aggregate finalization now shares one scoped reader for the
  run-buffer and replay-spool paths. Strict compilation, four focused
  Rove tests, 1,649 paired SQL comparisons, and the spill, quota-cleanup,
  binary and restart fixtures passed. See
  `/var/tmp/pg-lisp-p13-ordered-replay-verified.0akSwX/`.
  The mode finalizer reduces sorted inputs with constant transition
  state, skips NULLs and returns the first value in sort order on
  ties. Rove exercises in-memory, external-run and replay-spool
  inputs. Strict compilation and the full
  paired regression fixture passed. See
  `/var/tmp/pg-lisp-p13-ordered-mode-transition.h1m2r5/`.
  SQL MODE now binds to the grouped transition and publishes the
  native routine OID 3984. Paired checks cover integer and text
  results, descending ties, NULL groups, FILTER, replay of deparsed
  view SQL, and a persisted view after restart. Strict compilation and
  1,651 paired SQL comparisons passed. See
  `/var/tmp/pg-lisp-p13-mode-sql.HWi7qN/`.
  The discrete percentile transition reads its fraction from the completed
  group and seeks the corresponding non-NULL rank in sorted replay.
  Focused Rove checks cover both spill paths, NULL fractions, boundary
  ranks, and invalid fractions on empty input.
  See `/var/tmp/pg-lisp-p13-discrete-percentile-transition.0NVtE3/`.
  Ordered-set finalizers retain the sort transition when a matching
  index exists. The planner regression and the paired indexed MODE
  query passed with the full fixture. See
  `/var/tmp/pg-lisp-p13-ordered-index-verified.4lvryl/`.
  Scalar PERCENTILE_DISC binds to native OID 3972 and rewrites direct
  arguments against the final group layout. The direct operands participate
  in aggregate identity and correlated query rewrites. Paired checks
  cover distinct fractions on one sort input, grouped and lifted
  fractions, inferred float8 parameters, binary Bind, view replay and
  restart. See `/var/tmp/pg-lisp-p13-percentile-disc-sql.d7Hudv/`.
  The final paired build also covers computed group keys, invalid
  fractions on empty input, and C's detail and hint for ungrouped
  columns and set-returning functions in direct arguments. See
  `/var/tmp/pg-lisp-p13-percentile-disc-scope.iijACD/`.
  Lifted aggregates reject references to CTE declarations below their
  semantic owner during analysis. Paired checks cover a percentile
  direct argument, a sort operand, and a SUM operand, and still admit
  a CTE that is local to an argument's subquery.
  Statement statistics skip unsupported fingerprints for aggregate
  subqueries. The fingerprint tests check direct and sort operands
  and ordinary SUM. Four focused Rove checks and the full paired
  fixture passed. See `/var/tmp/pg-lisp-p13-aggregate-scope-verified.MBYhBT/`.
  Scalar PERCENTILE_CONT publishes native OIDs 3974 and 3976 and shares
  sorted replay with the discrete percentile. Paired checks cover
  floating-point and interval interpolation, descending order, grouped
  fractions, NULL cases, and a persisted interval view after restart.
  Three focused Rove checks and 1,655 paired SQL comparisons passed.
  See `/var/tmp/pg-lisp-p13-percentile-cont-verified.tEqVZN/`.
  The three array percentile signatures publish native OIDs 3978,
  3980, and 3982. One forward sorted scan handles unsorted fractions
  and repeated ranks while preserving result dimensions and lower
  bounds. Paired checks cover NULL and empty arrays, invalid fractions,
  interval interpolation, and restart. Four focused Rove checks and
  1,657 paired SQL comparisons passed. See
  `/var/tmp/pg-lisp-p13-percentile-array-sql.Dda5cS/`.
  The hypothetical finalizers count rows or peer groups from the
  sorted transition and evaluate the hypothetical row once in the
  completed group. A two-key spill case and empty input match values
  captured from C. Four focused Rove checks and the full paired
  regression fixture passed. See
  `/var/tmp/pg-lisp-p13-hypothetical-replay.vUgKO8/`.
  The four hypothetical signatures now execute through SQL using
  native OIDs 3986, 3988, 3990, and 3992. Direct arguments are coerced
  with their corresponding sort operands. The paired fixture checks
  multiple sort keys, mixed integer types, FILTER, empty input, views
  deparsed to executable SQL, and a persisted view after restart.
  Strict compilation and 1,659 paired SQL comparisons passed. See
  `/var/tmp/pg-lisp-p13-hypothetical-sql.uYf4Ft/`.
  The ordered-set matrix ran three alternating samples per engine on
  20,000 rows at 192 KiB work_mem. Each query phase ran three
  executions following one warmup, with result parity checked for
  int4, int8, ASCII varchar(127), mixed UTF-8, and bytea.
  Baseline logs are under
  `/var/tmp/pg-lisp-p13-ordered-set-baseline.fFsxDD/`.
  Using the existing unsigned-byte comparator for simple SQL octet
  vectors reduced bytea percentile CPU by 92.8% and hypothetical
  CPU by 92.0%. The Lisp/C ratios fell from 52.49× and 49.71× to
  3.56× and 3.89×. Other Lisp CPU medians changed by −1.2% to +4.0%.
  Bytea allocation stayed near 27 and 73 MiB per three executions.
  Peak RSS across the five cases remained 4.32–5.41× C after warmup.
  Trial logs are under
  `/var/tmp/pg-lisp-p13-ordered-set-octet-compare.VPrWQ4/`.
  Dense rank and ordered DISTINCT now compare already evaluated
  key slots in least-significant-first order. Five alternating pairs
  per case in the same Lisp image compared the old and new finalizers
  on the five workloads above. Per three executions, allocation fell
  0.45–1.33 MiB for hypothetical ranking and 1.80–1.84 MiB for DISTINCT.
  Median paired CPU fell 0.14–3.11%. Median peak RSS changed by at most
  0.09 MiB. See `/var/tmp/pg-lisp-p13-peer-slots-ab.qq736D/`.
  Strict compilation, four focused Rove checks and the full paired
  regression fixture passed with this change. See
  `/var/tmp/pg-lisp-p13-peer-slots-verified.fLCePJ/`.
  One-column buffered sort items now store the datum directly. This
  follows C's datum-sort path while retaining the existing sort and
  spill machinery. The five-type matrix at 192 KiB passed result parity.
  Median Lisp CPU fell 4.7–16.9% and allocation fell 0.88–6.34 MiB per
  three executions. Median peak RSS moved by −0.62 to +0.59 MiB.
  See `/var/tmp/pg-lisp-p13-ordered-set-scalar-items.F9BCB2/`.
  Charging the scalar marker as an immediate value reduced the
  estimated fixnum item size from 96 to 64 bytes. With that correction,
  CPU fell 5.9–20.6% and allocation fell 1.38–6.97 MiB per three
  executions relative to the preceding peer-slot build. The int4 and
  int8 hypothetical cases ran at 2.90× and 3.02× C CPU. Peak RSS
  remained 4.26–5.40× C across the matrix. See
  `/var/tmp/pg-lisp-p13-scalar-sort-charge.kuY0Us/`.
  Single-datum transitions now pass the evaluated value directly to the
  run buffer and box it only when the replay spool needs a row. Across
  five types at 192 KiB work memory, three repeated percentile queries
  allocated 1.79–1.83 MiB less and three repeated rank/dense-rank queries
  allocated 3.66–3.78 MiB less. Median CPU changed by −1.1% to +1.6%.
  CPU remained 2.87×–9.22× C and peak RSS remained 4.31×–5.45× C.
  Strict compilation, six focused Rove tests, and all 1,659 paired SQL
  comparisons passed. See `/var/tmp/pg-lisp-p13-scalar-sort-input.ikBbeV/`.
  CPU profiles over 50 prepared executions per case and phase collected
  125–2,210 samples at 192 KiB work memory. The sort-item comparator
  accounted for 13.1–17.6% of int4 and int8 samples. SBCL string
  comparison accounted for 61.4–63.0% on ASCII varchar(127) and
  29.4–33.5% on mixed UTF-8. The bytea comparator accounted for
  22.1–23.3% inclusive on bytea. Every execution matched its warmup
  result. See `/var/tmp/pg-lisp-p13-ordered-set-cpu-profile.qpSSke/`.
  Same-layout simple strings now skip equal packed words through the
  bytea prefix helper before comparing the first differing character.
  At 192 KiB work memory, median Lisp CPU fell 53.0–55.9% on ASCII
  varchar(127) and 13.1–15.1% on mixed UTF-8. Integer CPU changed
  −4.1% to −1.6% and bytea CPU changed +3.1% to +3.3% across the two
  separate runs. Allocation and peak RSS were essentially flat.
  ASCII CPU remained 4.06×–4.34× C and mixed UTF-8 remained
  5.40×–7.76× C. All paired benchmark results matched.
  A comparator-only probe found a few nanoseconds of overhead per call
  when the first character differed. See
  `/var/tmp/pg-lisp-p13-packed-text-compare.gBsDk1/`.
  Strict compilation, three focused Rove tests, and 1,659 paired SQL
  comparisons passed. See `/var/tmp/pg-lisp-p13-packed-text-verified.GEthwf/`.
  A same-image comparison alternated the original and packed string
  comparisons five times for each workload. The packed comparison
  reduced median paired CPU by 53.9–55.1% for long-prefix ASCII and
  9.2–10.7% for long-prefix mixed UTF-8. Integer and bytea medians
  shifted by −1.9% to +1.8%. See
  `/var/tmp/pg-lisp-p13-packed-text-holdout-ab.tpb8Ox/` for the
  five completed workloads.
  Two holdouts populated with deterministic varied-prefix ASCII showed a
  1.4–3.2% CPU increase at length 12 and a 6.4–7.0% increase at
  length 127. Median paired allocations shifted by less than 0.05 MiB
  in the holdouts. All query results matched between the two comparisons.
  See `/var/tmp/pg-lisp-p13-packed-text-holdout-varied-ab.fGBKKW/`.
  A first-character gate recovered 2.4–4.6% CPU on short ASCII, but
  shifted the varied-prefix 127-character result by −0.7% to +1.2%
  and increased CPU by 1.2–2.9% across the long-prefix workloads.
  The gate was dropped. All query results matched in five same-image
  pairs per workload. See `/var/tmp/pg-lisp-p13-packed-text-early-gate-ab.lgX4Cb/`.
  Sorted aggregates now skip per-row transition-origin bookkeeping if
  capture is disabled or no ordinary MIN/MAX transition can return
  an input origin. Across five same-image pairs per case, three queries
  per measurement and seven input distributions, CPU medians fell
  0.1–4.3% over the 14 percentile and hypothetical cases. The int4 and
  int8 hypothetical cases improved 4.3% and 4.2%. Median paired
  allocations shifted by at most 0.06 MiB and query results matched.
  See `/var/tmp/pg-lisp-p13-ordered-aggregate-origin-ab.JqAHnp/`.
  Strict compilation, three focused Rove tests, and all 1,659 paired SQL
  comparisons passed. Rove checks origin capture at iterator pull with
  the opposite setting at construction. See
  `/var/tmp/pg-lisp-p13-ordered-aggregate-origin-verified.QFdWBc/`.
  The octet-ordering tests cover word boundaries and unequal lengths.
  Four focused Rove tests and the full paired fixture also passed.
  See `/var/tmp/pg-lisp-p13-octet-sql-verified.vRIz5w/`.
  A fresh disk-backed run at 20,000 rows and 192 KiB work_mem with ANALYZE
  completed 84 phase measurements across two alternating samples per
  engine. Median client CPU was 3.78× C for int4, 4.06× for int8, 3.44×
  for ASCII varchar(127), 5.64× for mixed UTF-8, and 4.68×, 5.93× and
  4.09× for ordered, shared-order and interleaved bytea. Peak RSS was
  3.31–4.70× C. The client phases allocated 3.41–24.81 MiB in Lisp.
  A trial reused the buffered row writer for direct bounded FETCH.
  Across another 84 disk-backed measurements, cursor CPU varied from
  −1.8% to +4.8% and allocation changed by at most 0.1%. The client
  drives extended FETCH, which materializes its slice and already
  writes its replay rows in batches. The direct-FETCH trial was removed.
  Separate SBCL CPU and allocation profiles each verified six complete
  20,000-row FETCH runs per case at 192 KiB. CPU sampling was sparse.
  Allocation attribution for int4, ASCII varchar(127), and mixed UTF-8
  covered 870, 1,452, and 5,177 samples, respectively. Result-row
  projection accounted for 27.6%, 20.1%, and 4.3%. Validated UTF-8 copies
  accounted for 22.7% of ASCII and 36.9% of mixed UTF-8. Sort spill decode
  accounted for 24.8% of mixed UTF-8. FETCH row-spool append accounted for
  3.7–7.5%. C's extended utility portal also materializes its result
  before returning rows, so further tuning should preserve that boundary.
  Borrowing wide octet fields from the terminal FETCH replay buffer
  while writing each DataRow reduced mixed UTF-8 allocation by 19.0% in
  84 disk-backed measurements. Median CPU rose 6.9% and peak RSS changed
  by 0.1% from the earlier baseline. An alternating same-image comparison
  toggled borrowing in the spill decoder for five paired samples per case.
  Median paired allocation fell 19.0% for mixed UTF-8, 21.3% for dense
  three-byte UTF-8 and 23.3% for dense four-byte UTF-8. CPU moved +3.3%,
  −0.8% and −9.7%, respectively. Integer and ASCII holdout CPU varied
  from −2.9% to +1.4%, with allocation and peak RSS within 0.3%.
  The portal lifecycle suite verified mixed-format spill, suspension,
  resume after closing the source cursor, and spill cleanup.
  An explicit backing-array copy in the DataRow writer was also tried.
  In a separate disk run the mixed UTF-8 median remained at 41 ms of
  server CPU per 20,000 rows, with 20.09 MiB allocated. Dense three-byte
  CPU rose from 45.48 to 48.67 ms and dense four-byte CPU fell from
  52.58 to 51.65 ms. The writer kept the simpler vector copy.
  Extended row output now lazily reuses one 4 KiB scratch buffer per
  backend. C's printtup destination similarly reuses a DataRow buffer.
  In a separate disk run the change saved 142–167 KiB of allocation per
  20,000-row cursor across int4, int8, ASCII varchar(127), and mixed
  UTF-8. Median CPU moved by at most 2.3% for these cases. Ordered and
  interleaved bytea had no comparable allocation savings.
  The measured prototype stored scratch in the backend structure. The
  implementation stores it in a weak table keyed by backend so live code
  reload does not require changing the layout of existing backends.
  The fresh native pg-are image ran 126 phase measurements at 20,000
  rows and 192 KiB work_mem, with ANALYZE. Median Lisp/C client CPU was
  3.54× for int4, 3.35× for int8, 3.66× for ASCII varchar(127), 7.75× for
  mixed UTF-8, and 4.43×, 6.06× and 3.97× for the ordered, shared-order
  and interleaved bytea aggregates. Peak RSS was 3.82–4.80× C. The timed
  client operations allocated 3.46–26.32 MiB. Population alone used
  22.45–28.00× C CPU and allocated 539–560 MiB, reaching 108–111 MiB
  peak RSS before the measured client operation. The two text cursor
  cases added about 4 MiB to the high water mark during the remaining phases.
  Separate SBCL CPU and allocation profiles at the same row count
  reproduced population for int4, int8, ASCII varchar(127), mixed UTF-8,
  and bytea. All five loaded and verified 20,000 rows. The allocation
  profiles reached the 20,000-sample cap, with 43.8–46.6% of recorded
  samples under B-tree insertion and 41.9–44.2% under vector subsequence
  copying. The graph attributes those copies to several paths, including
  heap and index page reads and internal index entry decoding. For int4,
  internal branch decoding alone accounted for 9.4% of samples. The C
  B-tree insertion path uses pinned pages for descent. The Lisp path
  already borrows the branch page but decodes all its separators into
  detached entries before choosing a child, even when no split reaches
  that branch.
  Packed branch descent now finds the rightmost matching downlink
  inside the borrowed page. A child split still uses the decoded
  entries to rebuild the parent under the relation lock. In 50
  alternating Lisp runs, population median CPU fell 12.6–14.0%,
  allocation fell 15.7–16.3%, and peak RSS fell 1.7–6.3% across int4,
  int8, ASCII varchar(127), mixed UTF-8, and interleaved bytea.
  The separately measured client phase moved −13.0% to +4.0% CPU.
  The new image passed the full paired binary protocol suite and the
  focused Rove branch and split checks. A paired restart check inserted
  6,000 shuffled rows with duplicate 360-byte keys, deleted and vacuumed
  a quarter of the rows, then reinserted them. The Lisp index reached
  root level 3. Ordered results and indexed equality probes matched the
  expected rows both before and after the immediate restart of each engine.
  The same image passed the full P14 scheduler, restart, promotion and
  mandatory-freeze fixture, and paired relation option and threshold
  reload checks.
  The current saved image passed 42 paired client measurements at 20,000
  rows and 64 KiB with ANALYZE. Median Lisp/C client CPU was 3.54× for
  int4, 3.18× for int8, 4.19× for ASCII varchar(127), 5.37× for mixed
  UTF-8, and 4.74×, 5.69× and 5.29× for the ordered, shared-order and
  interleaved bytea aggregates. Peak RSS was 3.69–4.64× C.
  A second 126-measurement run used the client benchmark's
  `--measure-setup` option to time population, ANALYZE and the client
  operation separately. Population used 23.33–28.34× C CPU and
  539–560 MiB of cumulative Lisp allocation. The whole-server RSS high
  water mark was already 104.8–107.9 MiB after population and rose by
  0.2–3.9 MiB through client execution. Client-phase allocation ranged
  from 3.39 to 26.19 MiB. This distinguishes the fixture's dominant
  memory high water mark from the cursor and aggregate costs.

  A same-image trial reserved an in-memory replay index for bounded
  forward FETCH and transferred it directly to the wire portal. Across
  48 alternating measurements at each work_mem setting, it saved
  roughly 0.3 MiB per integer cursor at both 64 KiB and 4 MiB, and
  roughly 0.3 MiB for each text cursor at 4 MiB. The 64 KiB text cursors
  still spilled and allocated up to 0.11 MiB more. The 4 MiB ASCII
  median CPU rose 63.8% with collections observed during the timed
  phase. In a separate 40-measurement recheck after an explicit full
  collection before each timed phase, ASCII median CPU fell 3.0% while
  int4, int8 and mixed UTF-8 rose 0.6%, 1.6% and 4.0%. The trial was
  reverted because its allocation savings did not generalize to
  spilling cursors or produce a consistent CPU gain.

  Spill accounting now charges retained simple base strings at their
  one-byte storage width. General character strings retain the four-byte
  estimate. In a 36-measurement recheck at 192 KiB, the ASCII varchar(127)
  cursor went from 40 compact spool spills to one per run. Its median CPU
  fell 38.0% and allocation fell 33.3%, with flat peak RSS. The mixed UTF-8
  cursor still spilled 40 times and moved −4.4% CPU with flat allocation.
  The interleaved bytea holdout moved −0.4% CPU. In a separate 48-measurement
  run at 64 KiB, ASCII CPU fell 3.8%, with int4 and int8 within 1.3%.
  The full paired wire and three focused Rove tests passed, including
  in-memory ASCII and spilled Unicode replay in the original row order.
  A fresh image at 192 KiB passed 42 paired samples at 20,000 rows
  with ANALYZE. Median Lisp/C client CPU was 3.33× for int4, 3.30× for
  int8, 3.81× for ASCII varchar(127), 7.79× for mixed UTF-8, and
  4.45×, 6.04× and 3.85× for ordered, shared-order and interleaved bytea.
  ASCII allocation was 7.73 MiB, and peak RSS was 3.80–4.79× C across
  the seven cases. Both 3× targets remain open.

  A fresh saved image passed 60 paired samples at 20,000 rows with
  ANALYZE. At 64 KiB, median CPU was 3.77×–4.64× C for the three
  cursor cases, 10.83× for ordered bytea, and 5.43× for interleaved
  ordered bytea. At 4 MiB, the ratios were 3.68×–4.55×, 8.81× and
  4.46× respectively. Lisp CPU fell 14.8% and 25.0% on the two
  aggregates. Both engines improved about 35% on the ASCII cursor.
  Peak RSS ranged from 3.69× to 4.70× C across both memory budgets.
  At 64 KiB, C's ordered bytea plan uses a backward primary-key scan
  and writes no temporary blocks. Lisp scans the heap and writes and
  reads 540,000 bytes for the aggregate's private sort. The interleaved
  holdout needs a sort on both engines. In seven alternating samples
  on the C reference, disabling presorted aggregates increased median
  ordered-bytea CPU from 1.15 to 3.70 ms. That isolates the benefit of
  supplying aggregate order from the index. The planner reference is
  `adjust_group_pathkeys_for_groupagg` in C's `planner.c`.
  The ordered bytea benchmark now alternates payload bytes and
  verifies the full descending binary result after the timed query.
  Checking only octet length with identical input could miss a
  reversed scan. All 12 paired ordered and interleaved samples passed
  with this order-sensitive fixture.
  Index-order proof and costing now accept a requested order directly,
  separate from the top-level SELECT eligibility checks. The paired
  portal suite passed after extracting that planner step. Aggregate
  order reuse still needs its own guarantee at execution admission,
  since a stale index path can fall back to a heap scan.
  The post-routine-catalog run passed all 30 samples at 20,000 rows and
  64 KiB work_mem. Median CPU was 4.21×–8.49× C, peak RSS was
  6.05×–7.06×, and Lisp allocated 8.91–24.31 MiB. Lisp median CPU
  decreased 5.2–17.6% across these five cases relative to the earlier
  UTF-8 wire run. Multiple changes and separate process launches
  prevent attributing the difference to the portal catalog alone.
  A CPU profile sampled twelve timed-phase repetitions per workload
  after population, at a 1 ms interval. Spill value encoding accounted
  for 36 of 152 inclusive samples for the varchar cursor, 7 of 69 for
  bigint, 7 of 55 for ordered bytea, and 18 of 107 for interleaved bytea.
  Spill decoding accounted for 4 of 63 inclusive samples for int4 and
  14 of 107 for interleaved bytea. These profiles place sort spill work
  inside the measured phase across multiple types and both client paths.
  Specializing the spill ASCII loop for SBCL's two simple string
  representations passed all 30 benchmark samples. Median Lisp CPU
  changed by −0.2%, −3.4%, −5.6%, −1.0%, and +1.7% in case order,
  with effectively flat allocation and RSS. The trial was reverted
  because the gain was concentrated on the varchar case.
  Writing compact string, byte-vector and vector headers after a
  single capacity check also passed all 30 samples. Median Lisp CPU
  changed by +2.9%, −4.1%, +0.3%, +0.3%, and +1.0% in case order,
  with effectively flat allocation and RSS. The trial was reverted.
  A two-byte signed integer tag reduced frame size for small keys
  and payloads and passed all 30 samples. CPU changed by +0.9%, −4.8%,
  −0.8%, −1.6%, and +0.6% in case order, with flat allocation and RSS.
  The trial was reverted because the added encoding had no consistent
  measured benefit.
  The `t/client-performance.py --postgres-bin <directory>` command
  uses psycopg 3 binary cursor fetches for `int4`, `int8`, and `varchar(127)`,
  with a prepared ordered `bytea` aggregate as a holdout. Delivery batches
  unbounded Execute of FETCH and reuses the DataRow buffer for small binary
  and mixed-format rows. Short UTF-8 fields fit the bounded frame path,
  which encodes them to temporary octets before copying them into the frame.
  Ordered aggregates store each argument once in the sort row.
  The current 30-sample run after enabling the routine cache passed.
  CPU medians were 4.83×, 4.25×, 5.78×, 8.34× and 5.67× C in case
  order, with peak RSS 6.08×–7.06×. Lisp CPU moved +1.2%, −6.2%,
  −7.2%, +0.2% and −17.2% versus the earlier local run. These are
  checkout comparisons across several changes. Separate 60,000-row
  profiles sampled the sort spill encoder and decoder in both integer
  cursors, the ASCII cursor and the interleaved aggregate.
  A fresh paired baseline after the native-regex rebase measured
  5.22×, 4.58×, 6.13×, 8.36× and 5.54× C CPU in case order, with
  peak RSS 6.08×–7.05×. Explicit types and a running destination index
  in the compact spill ASCII copy loop moved text CPU by only −0.6%.
  The integer holdouts moved −3.5% and −3.8%, with essentially flat
  allocations across all five workloads. The edit was reverted.
  After the cold catalog lookup changes, a fresh 30-sample paired run
  measured 4.53×, 4.82×, 5.73×, 8.29× and 5.63× C CPU in case order.
  Peak RSS was 6.06×–7.10× and Lisp allocations were essentially flat
  against the post-rebase baseline. The transactional catalog suite
  also passed, including the WAL recovery cases.
  A later full paired run after the B-tree and wire changes measured
  4.74×, 5.26×, 5.63×, 8.43× and 5.49× C CPU in case order, with
  peak RSS of 6.05×–7.08×. Allocations remained within 0.04 MiB of
  the preceding run. This comparison spans several changes and
  does not isolate the valid UTF-8 Bind decoder.
  A DataRow trial deferred the binary capability lookup for fields
  handled by the bounded encoder. Against a fresh control, median
  CPU changed −0.8%, +3.3%, 0.0%, +1.7% and −1.7% in case order.
  All 60 paired measurements passed with essentially flat allocations
  and peak RSS. The trial was reverted.
  RSS sampled before and after the client operation was already
  151.2–154.5 MiB before execution and grew by at most 0.5 MiB
  in the five median samples. In a separate fresh-process screen,
  a full GC after startup dropped idle RSS from about 126 to 87 MiB,
  but fixture loading brought the peak back to 151–155 MiB.
  Using a 16 MiB allocation interval after the same idle GC brought
  the screen's peaks down to 126–127 MiB in all five cases, where the
  startup high-water mark dominated. The screen used one process per
  case and setting. It measured no CPU tradeoff, and the server's GC
  settings were left intact.
  A follow-up used three fresh processes per case for C, default Lisp,
  and Lisp with the same idle full collection and 16 MiB interval.
  The smaller interval lowered median peak RSS by 24.5–28.8 MiB
  and changed fixture CPU by −0.7% to −6.6%. Client CPU rose by
  1.3%, 22.3%, 28.6%, 8.3%, and 4.7% in case order. Lisp allocations
  for setup were within 0.1%; client allocations moved between
  −6.5% and +16.3%. The result kept the experiment out of the server
  defaults. The five client cases still used 4.94×–5.83× C peak RSS.
  Separate 60,000-row fixture-loading profiles found a shared cost
  across all five cases. B-tree insertion accounted for 41.5%–45.7%
  of the capped allocation samples and owned buffer reads accounted
  for 35.4%–37.6%, with overlapping call paths. Vector copies had
  41.6%–44.4% of allocation samples. B-tree leaf-slot search accounted
  for 9.4%–16.1% of CPU samples, including calls to the key comparator.
  Each fixture uses an integer primary key. These results identify a
  fixture-loading cost and do not establish parity for varied index
  key types or the measured client operations.
  Packed B-tree leaf insertion now validates the full line-pointer
  array, then binary-searches the insertion slot by key and heap TID.
  Three fresh samples per fixture reduced setup CPU by 6.5%–10.1%
  with essentially flat peak RSS and allocation. Two separate
  12,000-row holdouts compared both implementations. Median insert
  CPU fell from 475 to 466 ms for shuffled long varchar keys and from
  347 to 332 ms for duplicate bigint keys. The cursor and aggregate
  execution medians varied across builds.
  The full transactional catalog and autovacuum/freeze suites passed
  with this insertion path, including crash recovery, standby promotion,
  indexed cleanup and mandatory freeze.
  Three paired runs per case with 20,000 rows
  and 64 KiB `work_mem`, using PostgreSQL 20devel and SBCL
  2.6.10.334-ab0880140 with alternating engine order and no CPU affinity,
  gave the following medians. Peak RSS is for the whole Lisp server and
  the C connection backend. Allocation is measured over the operation on
  the Lisp server.

  The current paired repeat used three 20,000-row samples per case and
  64 KiB work_mem. All five workloads exceed both 3× targets. Values
  below are medians, and C allocation is unavailable.

  | Case | Lisp/C CPU | Lisp allocation MiB | Peak RSS MiB, Lisp / C |
  | --- | ---: | ---: | ---: |
  | Binary int4 cursor | 5.29× | 12.9 | 185.9 / 21.1 |
  | Binary int8 cursor | 5.12× | 13.0 | 186.1 / 21.5 |
  | Binary varchar(127) cursor | 6.00× | 28.9 | 193.1 / 25.0 |
  | Ordered bytea aggregate | 12.04× | 16.7 | 184.7 / 21.4 |
  | Interleaved ordered bytea aggregate | 6.61× | 21.8 | 185.1 / 21.4 |

  An experiment called the string aggregate transition directly during
  sorted replay. Three fresh-process samples measured 1.5% lower median
  Lisp CPU for clustered bytea and 1.6% higher for interleaved bytea.
  Allocations and peak RSS were essentially flat across the workloads,
  and the int4 cursor median also shifted across builds. The experiment
  was reverted because the measured CPU gain did not generalize.
  Spill instrumentation on the 20,000-row ordered aggregate cases
  counted 20,000 input-spool writes followed by another 20,000 writes
  to the initial sort runs at 64 KiB. Clustered input made 75 runs
  and required no intermediate merges. Interleaved input made 77 runs
  and wrote three intermediate merged runs. At 16 MiB neither workload
  spilled. C's ordered aggregate feeds its sort state directly.
  Ordered aggregates now also feed the shared run buffer directly for
  scalar keys. Each aggregate keeps its share of work_mem. Record keys
  retain deferred comparison, and the explicit sort arena still runs
  during finalization. Compared with the preceding 64 KiB repeat,
  median Lisp CPU fell 26.5% for clustered bytea and 12.3% for
  interleaved bytea. Allocation fell 27.5% and 21.2%, with peak RSS
  within 0.6% across workloads. Both aggregate cases still exceed the
  3× CPU target at 7.48× and 5.84× C. The int4 cursor median also
  shifted substantially across builds. All 84 paired client cases passed.
  Live instrumentation after the change counted zero input-spool writes
  for both bytea cases. Initial and intermediate run counts were unchanged
  at 64 KiB, and both cases still stayed in memory at 16 MiB.
  A paired wire regression exercises two aggregates with distinct sort
  requirements, checks ungrouped failures at zero and 64 KiB spill
  quotas, and verifies grouped results after rollback. A smaller query
  also spills successfully under the same 64 KiB quota after rollback
  to a savepoint. Both engines reject it at zero quota. The live sort-arena
  test also passed after releasing the heap batch as soon as its arena copy
  is ready.
  The paired wire suite also verifies a spilled aggregate ordered by a
  two-field record. Error precedence for record keys can differ from C's
  presorted aggregate plan. In a separate probe with a JSON record field
  and a division by zero in the last argument, C reported 42883 with
  presorting enabled and 22012 with it disabled. Pg-lisp reported 22012
  because it evaluates aggregate arguments before sorting record keys.
  Within an aggregate group, all ordered transitions now finish before
  any aggregate finalizer runs, matching C's executor phases. A Rove
  regression checks that a later ordered comparison error precedes an
  earlier JSON aggregate's final-size error. Sixteen aggregate and spill
  Rove tests passed, including explicit sort-key collation metadata,
  DISTINCT replay, and window snapshots.
  Replayed array and JSON transitions retain their original per-aggregate
  work_mem share until group finalization. A focused Rove check verifies
  the handoff for two ordered array aggregates. Window snapshots skip the
  ordered-transition completion pass.
  Aggregate input evaluation now visits each transition's arguments and
  ORDER BY-only expressions together. A paired sequence test verifies
  the order and single evaluation across two aggregate descriptors.
  Strict ordered transitions skip NULL arguments after evaluating the
  sort expressions. Paired zero-quota tests distinguish strict COUNT,
  MIN and the applicable SUM and AVG overloads from nonstrict integer
  SUM and ARRAY_AGG. A sort expression that divides by zero still fails
  for a NULL input to COUNT.
  DISTINCT string aggregates match ORDER BY against the argument before
  an inserted implicit cast. Unknown literals instead match their
  resolved type. Paired checks cover accepted and rejected name/text
  expressions and a resolved bytea literal.
  Failed intermediate merges release their initial, intermediate and
  partial output runs before propagating the error. A paired test calls
  a PL/pgSQL function that catches a spill quota error and runs a smaller
  ordered aggregate under the same quota in the same outer query.
  Record and arena fallback sorts now use the same per-aggregate budget
  as their input spool. An input error also releases the ordinary
  sort's previously written runs without touching sibling files.
  The run writer publishes each completed file to its buffer before
  admitting a pending interrupt. A Rove injection at that handoff
  verifies that the file and quota are released after cancellation.
  Final run readers also publish to the caller before admitting a
  pending interrupt. Their protected release callbacks close streams
  and delete owned runs. A Rove injection at reader construction
  verifies that cancellation leaves no files charged to the outer query.
  A qualification repeat after the ownership, collation and transition
  fixes used three fresh 20,000-row samples per engine at 64 KiB work_mem.
  Compared with the pre-optimization repeat, median Lisp CPU remained
  24.6% lower for clustered bytea and 15.6% lower for interleaved bytea.
  All five workloads still exceed both 3× targets.

  | Case | Lisp/C CPU | Lisp allocation MiB | Peak RSS MiB, Lisp / C |
  | --- | ---: | ---: | ---: |
  | Binary int4 cursor | 5.50× | 13.18 | 186.05 / 20.93 |
  | Binary int8 cursor | 5.40× | 13.31 | 186.21 / 21.47 |
  | Binary varchar(127) cursor | 5.49× | 29.14 | 197.65 / 24.93 |
  | Ordered bytea aggregate | 8.24× | 12.08 | 184.65 / 21.25 |
  | Interleaved ordered bytea aggregate | 5.57× | 17.16 | 185.26 / 21.37 |

  A qualification rerun after adding bit-string indexes used SBCL
  2.6.11.47-a591e0ae1, three paired 20,000-row samples per case, and
  64 KiB work_mem. Median CPU ratios for int4, int8, varchar(127),
  ordered bytea, and interleaved ordered bytea were 4.8×, 4.5×, 5.8×,
  11.7×, and 6.6× C. Lisp allocated 12.9, 13.1, 28.9, 16.7, and
  21.8 MiB respectively. Median peak RSS was 179–183 MiB for Lisp and
  21–25 MiB for C. The compiler changed since the earlier baseline, so
  this rerun qualifies the current worktree and does not isolate the
  effect of the index changes.

  The post-split repeat used the same five workloads, three paired
  20,000-row samples per case and 64 KiB work_mem. In case order, median
  Lisp/C CPU was 5.18×, 4.70×, 7.31×, 7.64×, and 5.80×. Lisp allocated
  8.91, 9.07, 24.27, 10.57, and 15.01 MiB. Peak RSS was 148.9–152.6 MiB
  for Lisp and 21.6–25.7 MiB for C. All result checks passed and both
  3× targets remain open.

  CPU profiles of 35 executions per workload at 64 KiB collected
  170–505 samples each. Sort spill encoding appeared in all five
  profiles. For varchar(127), encoding, write, directory creation, and
  unlink together accounted for 23.6% of sampled leaf frames. Both
  ordered bytea cases also showed spill decoding. These samples include
  the cursor's underlying ORDER BY sort and the aggregate's own sort.
  A trial wrote sized spill tags and lengths together after the existing
  capacity checks. Two focused Rove tests and all five paired workloads
  passed, but median Lisp CPU rose 4.4%–23.0% across the separate runs.
  Allocation was flat except for an increase on varchar(127). The trial
  was reverted.
  A separate trial attempted the exclusive scope mkdir first and created
  the private parent on ENOENT only. Four focused ownership and cleanup
  checks and all five paired client workloads passed. Median CPU did not
  improve on any workload in the separate repeat. Allocation and peak
  RSS changed by less than 1%. The trial was reverted.
  At 16 MiB work_mem, three fresh paired 20,000-row samples per case
  passed the same result checks. Relative to the 64 KiB baseline,
  median Lisp CPU fell 32.0%, 28.9%, 65.4%, 34.9%, and 27.7% in case
  order. Allocation fell 30.1%, 29.4%, 40.7%, 38.0%, and 50.3%, with
  less than 0.5% peak RSS change. Lisp/C CPU was 3.28×, 3.04×, 3.95×,
  5.32×, and 4.43×. The higher-memory run measures the cost difference
  when the workload can keep sort runs in memory. The bounded 64 KiB
  benchmarks remain the tuning gate.
  An off-timer probe counted initial sort runs, intermediate merges and
  bytes emitted by the shared sort-spill writer. At 64 KiB the integer
  cursors each wrote 40 runs and 520,000 bytes. Varchar(127) wrote 88
  runs and 5,715,680 bytes, including compact row-spool writes. Clustered
  bytea wrote 75 runs and 540,000 bytes. Interleaved bytea wrote 77 runs,
  made three intermediate merges, and wrote 1,280,000 bytes. At 16 MiB
  all three counters were zero on every workload.
  At 64 KiB, paired EXPLAIN ANALYZE of the query beneath each binary
  cursor showed sequential scan and external run concatenation on Lisp.
  C used primary-key index scans for both integer cases and an external
  sort for varchar(127). For clustered ordered bytea, C used a backward
  primary-key scan to supply the aggregate's order. Interleaved ordering
  required a sort on C as well. This distinguishes avoidable sorting
  from the spill path exercised when neither engine can reuse index order.
  An ordered-path diagnostic supplied a small LIMIT to the cost selector
  without adding a limit to the query. A standalone literal probe selected
  the index, but the live psycopg DECLARE still selected a sequential
  scan. The driver binds zero as int2 against an int4 key. An ordered
  index timing that uses an int4 literal therefore does not measure the
  production cursor path. The probe returned all expected rows.
  Runtime B-tree bounds now accept narrower integer inputs when the
  key can represent their full range. Paired bounded queries with
  int2 parameters on int4 keys and int4 parameters on int8 keys returned
  identical rows, including empty results for NULL and out-of-range
  inputs. The Lisp probe verified ordered index selection on the
  widening cases. Two focused Rove checks and all five paired client
  benchmark workloads passed. Unbounded ordered-path selection is
  still gated on the cost of heap fetches and detaching unread TIDs.
  The current saved image passed 36 analyzed client measurements at
  20,000 rows and 64 KiB work_mem, with three samples per engine and
  workload. Median CPU was 3.92×, 3.66×, and 4.41× C for the int4,
  int8, and ASCII cursors. The clustered, interleaved, and shared
  ordered bytea cases took 4.69×, 5.58×, and 5.63× C. Peak RSS was
  3.78×–4.73× C. At 16 MiB, 18 additional paired measurements showed
  that interleaved Lisp CPU fell from 34.61 to 19.59 ms and allocation
  fell from 13.28 to 6.02 MiB. Clustered and shared CPU stayed within
  2.0% and allocation stayed within 0.02 MiB. All six bounded cases
  still exceed both 3× targets.
  Profiles of 25 warm executions on the same image collected 219
  samples for interleaved bytea and 227 for the ASCII cursor.
  The interleaved sort comparator was the largest single Lisp
  self-cost (19 samples), followed by spill encoding and decoding
  (13 each). ASCII included 15 directory-creation and 12 write
  samples. Both analyzed integer cursors spent more time in ordered
  index and portal delivery than in sorting.
  A fixnum comparator trial matched all 144 REPL comparisons across
  direction, NULL placement, and fixnum boundaries. At 64 KiB with
  ANALYZE, median Lisp CPU fell 4.7% for interleaved bytea and 2.3%
  for clustered bytea, while shared bytea stayed flat. Cursor CPU
  increased 1.2%–4.6%. Without ANALYZE, scan-and-sort cursor CPU
  changed +3.9%, −1.4%, and −0.4% for int4, int8, and ASCII.
  The trial passed its paired workloads but was reverted because
  the CPU gain did not generalize to the cursor holdouts.
  Bounded DataRows now copy ASCII text directly into the frame.
  Non-ASCII fields retain the UTF-8 conversion path, including when
  their ASCII prefix already touched the private frame. Across 36
  analyzed 64 KiB measurements, Lisp varchar cursor allocation
  fell from 14.81 to 12.08 MiB and median CPU fell 2.7%. Median
  CPU changed +3.5% and +2.3% on int4 and int8 cursors, and
  −3.7% to −1.9% across the ordered bytea cases. Peak RSS moved
  by less than 0.6% across these separately launched builds.
  Four focused Rove frame tests and the full paired Bind/DataRow
  suite passed, including mixed formats and UTF-8 fallback near
  the private frame's capacity.
  An alternating same-image repeat ran four fresh processes per
  encoder mode for each of four workloads. ASCII cursor CPU fell
  3.1%, and allocation fell from 14.83 to 12.07 MiB. CPU moved
  +2.9% for int4, −1.4% for int8, and −1.0% for interleaved bytea.
  Holdout allocation changed by less than 0.6%.
  Sixteen more alternating runs used a 127-character varchar with a
  multibyte character at either end. Every cursor returned the expected
  text. The attempted ASCII copy changed median CPU by less than 0.8%
  and allocation by less than 0.03% in both UTF-8 fallback cases.
  DataRow and compact sort spill now share the bounded ASCII copy.
  The spill format is unchanged and still falls back to UTF-8
  for non-ASCII strings. The next 36 paired measurements passed.
  Median Lisp cursor CPU moved −0.7%, −0.1%, and +1.9% across
  builds. Ordered bytea CPU moved +0.9% to +6.2% on workloads
  that encode no strings. Allocation and peak RSS changed by
  less than 1% in every case.
  Four focused Rove tests passed, including exact spill bytes
  for an adjustable ASCII string and a UTF-8 fallback. The full
  paired Bind/DataRow suite also passed on the shared-helper image.
  The optional `cursor_utf8_127` holdout runs a varchar with a
  trailing multibyte character. At 64 KiB, 12 paired measurements
  put median Lisp CPU at 85.72 ms (9.87× C) and allocation at
  79.74 MiB, versus 36.62 ms (4.28× C) and 12.07 MiB for ASCII.
  Ten warm executions with allocation sampling reached the
  8,000-sample cap for both leading and trailing multibyte inputs.
  SBCL's UTF-8 decoder was on 81%–82% of their sampled stacks,
  mainly under heap deformation and sort-spill decode. These are
  inclusive sample shares. The ASCII profile used the compact
  decoder path.
  Valid compact UTF-8 spans up to 4 KiB now decode into one owned
  string, with malformed spans delegated to SBCL for the existing
  error behavior. The 42-measurement analyzed client run reduced
  median UTF-8 cursor CPU from 85.72 to 60.61 ms and allocation
  from 79.74 to 32.26 MiB. Across the six ASCII, integer and bytea
  holdouts, CPU changed by −2.5% to +3.2% and allocation by at most
  1.6% across builds. The ASCII result still uses a base string.
  Four focused Rove tests and the paired Bind/DataRow suite passed.
  The focused checks cover scalar boundaries, ownership of a decoded
  subspan, invalid continuations, overlong encodings, surrogates,
  out-of-range scalars and truncated input.
  An alternating same-image repeat disabled the bounded decoder in
  half of 32 cursor runs. Median CPU fell 29.2%, 1.8%, and 8.3%
  for ASCII with one two-byte character, dense three-byte text,
  and dense four-byte text respectively.
  Allocation fell 59.5%, 48.5%, and 44.9%. ASCII CPU changed
  +1.7% and allocation −0.4%. A REPL comparison covered all
  1,112,064 Unicode scalars and all 65,536 two-octet inputs,
  preserving SBCL output and error types.
  The new cl-spec property also passed 200 generated span comparisons
  under Rove, including adjustable, displaced and fill-pointer input
  vectors.
  The bounded decoder now counts non-continuation bytes to size
  the output and validates each scalar once while writing it.
  The count bounds writes even for malformed input because each
  valid prefix scalar consumes one non-continuation byte.
  Across four fresh samples per workload, median CPU fell from
  61.13 to 57.43 ms for mostly ASCII with one two-byte character,
  112.72 to 93.49 ms for dense three-byte text, and 140.65 to
  113.26 ms for dense four-byte text. ASCII CPU changed −2.3%.
  Allocation was flat across builds, and the exhaustive scalar
  and two-octet probes passed again.
  On x86-64, bounded UTF-8 sizing counts continuation bytes eight at
  a time, with scalar handling at short spans and word tails. Scalar
  validation remains in the decoding pass. In 56 alternating fresh
  processes at 20,000 rows, median CPU fell 6.4%, 12.0%, and 9.2%
  for mostly ASCII with one two-byte character, dense three-byte text,
  and dense four-byte text. ASCII varchar, int4, int8 and interleaved
  bytea controls moved between −1.5% and +1.9%. Allocation changed
  by less than 0.1% and peak RSS by less than 1.8% in all cases.
  Five focused Rove checks passed, including the generated decoding
  contract and unaligned word and tail boundaries.
  A profile on the word-count image attributed 44 of 209 dense-text
  CPU samples to UTF-8 encoding and 41 to the decoder itself. Sort-spill
  encoding and decoding appeared on 36 and 38 sampled stacks.
  A fresh profile of 20,000 distinct mixed varchar values attributed
  27 of 120 CPU samples to the decoder and 17 to the bounded encoder
  with 64 KiB work_mem. At 4 MiB those counts were 15 and 10 of 77.
  The decoder accounted for 1,458 of 2,921 allocation samples at
  64 KiB. Eliminating the spill alone therefore leaves the heap-to-wire
  conversion on the measured cursor path.
  The bounded encoder now checks capacity once for a simple wide string
  when its output could fit even at four bytes per remaining character.
  It still checks scalar validity, and tight spans retain per-character
  capacity checks. At 4 MiB, seven alternating pairs per case measured
  3.2–4.8% lower CPU for mixed, dense three-byte and dense four-byte text.
  At 64 KiB those cases moved 0.9–2.6% lower. Mostly ASCII with one
  wide character fell 2.8% at 64 KiB and 0.2% at 4 MiB. The ASCII
  control rose 3.0% at 64 KiB and fell 0.3% at 4 MiB. Integer and bytea
  controls moved −5.2% to +2.4%, with only three pairs for int8 and
  bytea. Allocation changed by less than 0.5%, and peak RSS was flat
  within 0.4% except for the dense four-byte case at 4 MiB, which rose 2.7%.
  Terminal FETCH replay now keeps validated, owned text and varchar bytes
  from compact spill records for direct DataRow output. Only marked
  top-level fields use this representation, and nested values and the
  ordinary spool decoder keep SQL values. In 96 alternating runs, at
  64 KiB the mixed, dense three-byte and dense four-byte cases used
  13.2–14.9% less CPU. The mostly ASCII UTF-8 case used 4.8% less CPU
  and 27.9% less allocation. Mixed and dense three-byte allocation fell
  6.2% and 7.1%; dense four-byte allocation was flat. The 4 MiB cases
  changed −2.6% to +3.7% CPU, including the integer and bytea controls.
  Peak RSS rose by less than 1% in every case. The lifecycle fixture
  verifies exact binary varchar and text-mode text bytes, NULL and empty
  values, and spill cleanup after a suspended FETCH outlives its cursor.
  At 64 KiB the mixed-value profile moved from 27/120 to 13/108
  samples in the decoder and from 17/120 to 11/108 in the encoder.
  With the word count enabled, a trial that checked continuation
  positions directly passed all Unicode scalar and two-byte comparisons
  and five Rove checks. In 36 same-image measurements it cut CPU 5.8%
  for dense three-byte text, but raised it 9.7% for mixed UTF-8 and
  6.9% for dense four-byte text. The trial was reverted.
  Bounded DataRows and sort spill also encode valid multibyte
  strings directly into their output buffers. Oversize or invalid
  strings use the general conversion. In 32 alternating same-image
  runs, UTF-8 cursor allocation fell 17.1%, 30.1%, and 34.4% for
  mostly ASCII, dense three-byte, and dense four-byte text.
  Median CPU changed −12.3%, +1.2%, and −7.6% respectively.
  The ASCII holdout changed +2.2% CPU and −0.4% allocation.
  Four focused Rove tests and the paired Bind/DataRow suite passed.
  The encoder test verifies byte equality at all scalar widths and
  checks the exact capacity and neighboring bytes.
  Local client matrices on the updated decoder image passed for
  psql 16.15 and 20devel. Each run passed 161 scenarios per
  engine (94 psql, 62 psycopg, 5 psycopg2), including exact regex
  SQL output with the native Lisp engine.
  With the widening fix and the diagnostic ordered path forced, the
  first FETCH detached 19,488 of 20,000 TIDs on each cursor workload.
  Switching that disk spool to the existing compact row format reduced
  allocation 29.8%, 23.9%, and 12.7% in three alternating same-image
  samples for int4, int8 and varchar(127). Median CPU changed −33.5%,
  −46.2%, and +12.6%, with flat peak RSS. Every FETCH returned its
  expected rows. These runs do not establish an ordered-path preference
  for unbounded cursors.
  A forced ordered scan exercised each live binary cursor on both
  key-ordered and shuffled heaps. Each read 20,000 TIDs and returned
  all expected rows. Switching heap blocks on demand would require
  89, 109, and 409 page acquisitions on ordered int4, int8 and varchar
  heaps, respectively, versus 20,000 on each shuffled heap. These are
  observed block transitions, not measured page-cache speedups.
  A trial index iterator now retains a single immutable heap page and
  releases it in protected iterator cleanup. It still uses the existing
  tuple decoding and visibility checks. The live portal lifecycle
  fixture passed. In three alternating 20,000-row samples, median CPU
  on ordered int4, int8 and varchar changed −6.8%, −23.8% and −13.4%.
  Shuffled results were mixed (−21.4%, +74.3%, −4.5%). The first ordered
  int4 samples overlapped a cold build, so their peak RSS is unsuitable
  for estimating the change. Every FETCH result matched.
  A warm-cache repeat confirmed CPU reductions of 14.1%, 24.1%, and
  17.6% on the three ordered heaps, with allocation down 21.0%, 28.4%,
  and 8.8%. Shuffled CPU changed −10.9%, −41.6%, and +15.7%.
  Peak RSS changed by at most 0.8%. Review confirmed the snapshot and
  cleanup path, and the iterator now releases the page when exhausted
  as well as on close. The lazy-fetch regression checks that two TIDs
  on one block acquire it once and that error cleanup releases the borrow.
  The regression also verifies that a normal EOF releases the borrow
  before close. The live portal lifecycle suite passed again with that
  release path in place.
  The index iterator now applies the shared heap-page visibility
  reader before deformation and materializes visible rows without
  constructing an intermediate heap tuple. The lazy-fetch and
  ordered-index replacement Rove checks passed. Forced index scans
  also returned all expected rows across ordered and shuffled int4,
  int8 and varchar heaps. Checkpoint review confirmed that MVCC, TOAST
  and datum-origin handling are preserved. Invisible rows' attribute
  payloads are no longer decoded by the scan.
  In a same-image comparison with the previous page-borrow iterator,
  median CPU fell 46.8%, 56.9%, and 38.3% on ordered int4, int8 and
  varchar heaps. Allocation fell 19.9%, 28.4%, and 8.4%. Shuffled CPU
  changed −21.9%, +1.0%, and −14.9%, with allocation up 19.8% on
  shuffled varchar. Peak RSS changed by at most 1%. All 36 forced
  cursor runs returned the expected rows. Unbounded index planning
  still needs a cost model that accounts for heap locality.
  ANALYZE now records integer key correlation with physical order.
  The reservoir keeps each retained tuple's original ordinal, so
  replacement cannot scramble the rank calculation. A 10,000-row paired
  check with ascending, descending and shuffled heaps measured +1, −1
  and near zero on both engines. The Lisp values survived immediate
  restart, and three focused Rove checks passed. The ordered index cost
  now blends random and sequential heap visits using squared correlation,
  following C's index cost model. Missing correlation keeps the prior
  cost. Four focused Rove checks passed, including catalog roundtrip,
  legacy missing statistics and ascending/descending cost symmetry.
  For unbounded ORDER BY, the planner now compares scan-plus-sort with
  ordered candidates that have a correlation statistic. The ordered
  estimate charges index pages, a worst-case page-switch count for
  runtime ranges, and detached TID spill. At 64 KiB, live psycopg cursors
  chose the ordered index on all three analyzed key-ordered heaps and
  retained sorting on their shuffled counterparts. All six returned
  the expected 20,000 rows. The paired `--analyze` client benchmark
  passed three 20,000-row samples per case. Median Lisp/C CPU in case
  order was 4.45×, 3.53×, 4.60×, 10.98×, and 7.06×. Lisp allocated
  6.15, 6.15, 15.48, 9.88, and 14.32 MiB. Peak RSS was
  148.9–152.4 MiB on Lisp and 23.2–31.0 MiB on C. Both targets remain open.
  The current 30-sample repeat confirmed that ANALYZE switches all
  three key-ordered cursor plans from scan plus sort to index order.
  Compared with the current run without ANALYZE, Lisp median cursor CPU
  fell 16.7%, 20.8%, and 26.0%. The ordered bytea holdouts changed
  +0.8% and +1.3%. Median Lisp/C CPU in case order was 4.04×, 4.03×,
  4.55×, 10.68×, and 5.92×. The shared sort path remains relevant
  for tables without statistics and queries that require a sort.
  A fresh 60-measurement comparison after the prefix catalog changes
  used three samples per engine, case, and ANALYZE setting. ANALYZE
  lowered Lisp CPU by 20.0%, 21.7%, and 24.4% for the int4, int8,
  and ASCII cursors. The ordered bytea cases changed +2.8% and −1.0%.
  With ANALYZE, median Lisp/C CPU in case order was 4.23×, 3.94×,
  4.35×, 10.27×, and 5.81×. Lisp allocated 6.18, 6.18, 15.44,
  9.88, and 13.58 MiB, and peak RSS was 5.02×–6.59× C.
  The stock-SBCL saved core with a 32 MiB GC interval passed a separate
  30-measurement analyzed run. Median CPU in case order was 3.90×,
  3.80×, 4.99×, 10.94×, and 5.73× C. Peak RSS was 3.65×–4.65× C,
  and Lisp allocated 6.15, 6.18, 15.49, 9.80, and 13.49 MiB.
  The runs used separate launches, so the ratios describe the measured
  configurations without isolating the packaging or GC interval effect.
  A same-image comparison of 32 and 36 MiB passed 30 additional
  analyzed measurements. Median CPU changed by at most 1.3% and
  allocation by at most 0.05 MiB across all five cases. Peak RSS
  rose by 2.9–4.8 MiB at 36 MiB.
  The transactional catalog suite now checks that an unbounded query
  sorts before ANALYZE, uses index order for an analyzed key-ordered
  heap, and keeps sorting an analyzed shuffled heap. It verifies all
  4,000 ordered results for both layouts. The full suite passed.
  The reservoir now tracks physical ordinals only for tables with a
  live integer column and builds the sort permutation directly in a
  vector. Its focused test verifies that rejecting a tuple leaves
  the ordinal intact and replacing a tuple updates it. The ordered
  cost charges the five-byte header per detached TID frame, including
  a partial final frame.
  The LIMIT comparison now includes the fallback's bounded sort cost.
  With the sort cost suppressed, the 3,000-of-4,000-row regression
  chooses a sequential scan and top-N sort. With the full comparison,
  it chooses index order and returns every expected row. The full
  transactional catalog suite passed with this change.
  A paired live test verifies that a suspended ordered index cursor
  retains its original snapshot across a concurrent UPDATE, DELETE,
  INSERT and VACUUM. It reads the original 6,000-byte external payload
  after resuming, while a fresh query sees the current rows.
  Detached index tails now store up to 256 six-byte TIDs per compact
  spool frame. The first FETCH wrote 77 frames for its 19,488 unread
  TIDs. Three 20,000-row runs per type and heap order returned all rows.
  Compared with the preceding build, median CPU fell 23.4%, 7.4%,
  and 46.1% on ordered heaps and changed −23.9%, +12.2%, and −38.3%
  on shuffled heaps. Allocation fell on all six, with flat peak RSS.
  The live index parking fixture passed replay, promotion, split,
  exactly-once effect and reload checks with packed tails.
  Checkpoint review identified a second replay path that still read
  the old format. The synchronous mapper now dispatches compact files
  to the binary decoder. A Rove check verifies order across frames and
  immediate stop within a spilled compact TID chunk.
   A three-sample trial reused the TID delivery vector for 20,000-row
   binary cursors. Median Lisp allocation dropped about 0.6 MiB for
   each integer workload, but increased 3.6 MiB for varchar(127).
   Median cursor CPU rose 14%, 60%, and 12%, respectively, while the
   two ordered bytea controls varied by −1% and −29%. Peak RSS was
   effectively flat. The trial was reverted because the measured
   improvement did not generalize across cursor workloads.

  | Case | CPU vs C, before → after | Lisp allocation MiB, before → after | Peak RSS MiB, Lisp / C |
  | --- | ---: | ---: | ---: |
  | `int4` cursor | 18.4× → 13.4× | 29.3 → 22.2 | 416 / 21 |
  | `int8` cursor | 18.7× → 12.7× | 29.5 → 22.4 | 416 / 21 |
  | `varchar(127)` cursor | 46.3× → 15.9× | 704.3 → 54.3 | 416 / 25 |
  | Ordered `bytea` aggregate | 263.4× → 149.9× | 120.7 → 68.6 | 416 / 21 |

  Small binary DataRows encode integers directly in the frame and skip
  per-field checksum work for short text and bytea. A new three-sample
  run measured Lisp CPU reductions of 4.1%, 5.0%, and 31.8% for the
  int4, int8, and varchar cursor cases. Lisp allocation fell 15.2%,
  14.9%, and 9.0%. Ordered bytea and peak RSS were essentially flat.
  The corresponding Lisp/C CPU ratios were 12.7×, 12.7×, 12.2×,
  and 153.6×. The 3× targets remain open.
  Ordered aggregates now sort their evaluated argument rows directly,
  reusing the argument slots as keys. The compact sort spill format also
  supports short bytea and signed bigint values. With three 20,000-row
  samples per engine, ordered bytea median Lisp CPU fell 61.5% and
  allocation fell from 68.5 to 39.7 MiB. The cursor cases varied within
  2.3% on CPU with effectively flat allocation. Peak RSS was flat across
  all four workloads. Ordered bytea still used 57.4× C CPU.
  Ordered aggregate input spools now use the same compact spill codec
  as the sort runs, with the existing general representation for rows
  that do not fit. In a matching three-sample run, ordered bytea median
  Lisp CPU fell a further 77.6%, to 12.8× C, and allocation fell to
  18.2 MiB. The cursor CPU medians varied by at most 2.4%, and peak RSS
  was essentially flat. Both 3× targets remain open.
  Aggregate input evaluation now fills its result slots directly,
  preserving group-key, argument, and ORDER BY-only evaluation order.
  Five alternating samples per mode in the same build measured 3.6%,
  0.7%, and 7.7% less allocation for ordered bytea, ordered text, and
  DISTINCT bigint sum. Median CPU varied within 1.5% and peak RSS was
  flat. The paired client matrix and focused spill tests passed.
  Portal delivery passes projected values directly to DataRow instead
  of constructing a row pair. A separate run measured 0.6–1.6% lower
  cursor allocation, with CPU varying by at most 2.2%.
  Materialized wire FETCH now uses compact spill records. The next
  three-sample run reduced median Lisp CPU by 38.6%, 37.7%, and 33.6%
  for the int4, int8, and varchar cursor cases. Allocation fell 15.6%,
  15.4%, and 5.8%, and peak RSS stayed flat. Cursor CPU was 8.1×, 7.6×,
  and 8.2× C, respectively. Ordered bytea CPU varied by 1.1% and
  allocation was essentially unchanged.
  Wire FETCH borrows read-only rows from its sealed in-memory spool.
  Five alternating samples per mode at 4 MiB work_mem reduced allocation
  by 4.8%, 4.6%, and 27.9% for int4, int8, and varchar cursors.
  Varchar CPU fell 10.7%, integer CPU varied within 0.6%, and peak RSS
  was flat. The 64 KiB run showed no consistent CPU change because
  it exercised the spill path.
  The launcher collects transient ASDF loader allocations at a 32 MiB
  interval, then enters the server at its existing 128 MiB ceiling.
  Median client benchmark peak RSS fell from about 417 MiB to 245–250
  MiB across all four cases. CPU changes ranged from −4.0% to +4.8%
  across separate builds. A cold ASDF cache still peaked at 438 MiB
  while compiling. The 3× memory target remains open.
  A 64 MiB server GC interval reduced the next client benchmark's
  median peak RSS to 178–186 MiB, down from 245–250 MiB. Across the
  four cases, CPU changes ranged from −3.2% to +1.7%.
  Sealed replay now indexes the existing row list without reversing a
  copy. Compact spool accounting charges the list cell and index slot
  once, letting a 512-row integer FETCH fit in 64 KiB work_mem. Three
  paired samples measured 23.1% and 22.9% less Lisp CPU for int4 and
  int8, with 11.7% less allocation for both. Median CPU was 6.6× and
  5.8× C, respectively. Varchar and ordered bytea still spilled. Their
  CPU changed by −3.6% and −1.8%, with essentially unchanged allocations.
  Peak RSS was flat across all cases.
  CPU profiles showed repeated comparison-operator dispatch in the
  cursor predicates. Moving array and record type guards ahead of the
  equality-operator checks also consolidated duplicate JSON-array checks.
  Three paired 20,000-row samples measured 6.2× and 6.0× C CPU for int4
  and int8 cursors, 8.2× for varchar, and 12.3× for ordered bytea.
  Changes in Lisp median CPU ranged from 0.1% to 4.4% lower across
  individual workloads, with essentially unchanged allocation. Median
  Lisp peak RSS was 178–185 MiB versus 21–25 MiB for C. These samples
  did not establish a consistent speedup across the cursor types.
  A follow-up experiment acquired the destination spill owner only when
  appending a row required I/O. A REPL probe verified ownership through
  the memory-to-disk transition, replay, and file deletion, and the paired
  44-case client matrix passed. Median Lisp CPU fell 4.0% for int4 but rose
  2.4% for int8 and 3.1% for varchar. Ordered bytea CPU varied by 0.4%,
  and peak RSS remained in the 178–185 MiB range. The experiment was
  reverted because the cursor improvement did not generalize.
  Compact spills decode ASCII into independently owned base strings.
  A REPL comparison at 16, 127 and 1,024 bytes found 41%, 73% and 74%
  lower allocation for ASCII decoding. Five paired 20,000-row samples
  measured 31.5 MiB of Lisp allocation for the varchar cursor, down
  from 46.1 MiB, and 63.9 ms median Lisp CPU, down from 68.9 ms. The
  int4, int8 and ordered bytea holdouts had flat allocation. Median CPU
  was 5.9× and 5.7× C for the integer cursors, 7.3× for varchar, and
  12.0× for ordered bytea. Median Lisp peak RSS was 179–184 MiB versus
  21–25 MiB for C. The paired 44-case client matrix and focused spill
  Rove tests passed.
  After the view inspection changes, a fresh three-sample client run measured
  6.3×, 5.8×, 7.1×, and 12.5× C CPU for int4, int8, varchar, and ordered bytea.
  Median Lisp allocation was 13.6, 13.8, 31.5, and 17.6 MiB, respectively.
  Median peak RSS was 179–182 MiB for Lisp and 21–25 MiB for C.
  The harness accepts `--work-mem-kib` to compare spill and in-memory
  execution. With 16 MiB, three paired samples measured 3.9×, 3.8×,
  6.3×, and 6.7× C CPU for the same cases. Lisp allocation fell to
  9.6, 9.8, 23.3, and 12.2 MiB, respectively. Peak RSS remained
  179–182 MiB for Lisp and 21–25 MiB for C.
  Bare typed integer parameters in column comparisons now reuse the scalar
  comparison filter. Each iterator captures its own Bind value. Paired
  cursor tests cover reversed operands, mixed widths, NULL and successive
  bindings. At 64 KiB, three samples per engine measured 15.4%, 14.7%, and
  8.0% lower median Lisp CPU for int4, int8, and varchar cursors. Their
  median CPU was 5.2×, 5.0×, and 6.8× C. The ordered bytea holdout was
  12.6× C. Allocation and peak RSS were essentially unchanged.
  Projected full sorts now charge vector reference slots, immediate values
  and base-string storage according to the objects held in a run. Complex
  values retain generic accounting. At 64 KiB, three paired samples measured
  4.9×, 4.5×, 5.5× and 11.9× C CPU for int4, int8, varchar and ordered
  bytea. Median Lisp allocation fell to 12.8, 13.0, 28.9 and 17.0 MiB,
  respectively. Median peak RSS was essentially unchanged. The 64-case
  paired client matrix passed, including a 4,096-row ordered aggregate
  with overlapping run ranges and a descending secondary key.
  The `ordered_bytea_interleaved` benchmark checks the complete binary
  result under overlapping sort runs. With 20,000 rows and three paired
  samples, median Lisp CPU was 44.9 ms at 64 KiB and 25.1 ms at 16 MiB
  (6.7× and 4.0× C). Allocation was 22.1 and 13.1 MiB, respectively.
  Median Lisp peak RSS was 179 MiB in both runs.
  Ordered aggregates now read projected vectors directly from the sorter.
  Both bytea workloads allocated about 0.3 MiB less per 20,000 rows.
  Median CPU and peak RSS were within 2% of the preceding runs.
  SQL sessions can set and reset `temp_file_limit`, including `SET LOCAL`
  before a savepoint. A paired check hits SQLSTATE 53400 with a zero
  quota, recovers, and reruns the full overlapping-run sort successfully.
  A second paired check covers session isolation, commit of a local
  override, startup-option reset and `pg_settings` provenance.
  A limit changed by `set_config` during sort input evaluation takes
  effect in the current executor spill scope. The paired check confirms
  SQLSTATE 53400 and restoration after rollback. Internal replication
  spools use their own quotas.
  `set_config` supports transaction-local resource settings for
  `temp_file_limit` and `work_mem` and returns the displayed value.
  Extended-protocol `SHOW` for an individual setting returns text or
  binary results and reads the current value on each new Bind/Execute.
  Paired tests verify prepared reuse across setting changes and the exact
  statement and portal descriptions, suspend, resume and completion
  messages for a one-row Execute limit.
  Ordinary session `SET`, `SET LOCAL` and `RESET` also work over the
  extended protocol. The paired driver fixture checks their command tags
  and the resulting setting across startup, commit and reset.
  The paired wire fixture verifies that Parse and Bind leave the setting
  alone, Execute applies it, and transaction rollback restores it.
  Parse and Bind of setting utilities leave snapshot selection open. A
  paired wire check prepares and binds SHOW, SET and RESET in repeatable
  read, then changes the isolation level before any snapshot is taken.
   Prepared SET LOCAL search_path and local set_config share the setting
   binding machinery. A paired psycopg 3 case checks the visible path,
   restoration on commit and savepoint rollback, and a session SET that
   supersedes the local value. A prepared length call switches between
   native and stored routines as the local path changes and rolls back.
   The expanded matrices passed all 90 cases on each engine with psql
   16.15 and psql 20devel.
   The paired search-path case also checks LOCAL DEFAULT and full rollback
   after a session SET followed by SET LOCAL.
  A three-sample client repeat with prepared routine bindings measured
  4.7×, 4.8× and 6.2× C CPU for int4, int8 and varchar cursors. The
  clustered and interleaved ordered-bytea cases measured 11.6× and 6.7×.
  Lisp peak RSS was 179–184 MiB, or 7.4×–8.5× C, and allocation was
  12.9, 13.1, 28.9, 16.7 and 21.8 MiB in case order.
  Queries without active window functions skip the window expression
  rewrite. Shared CTE definitions still retain unused named-window
  keys. Four alternating in-process samples of 20,000 preparations per
  variant reduced median CPU by 13.3%, 7.6%, and 13.0% for sorted scalar,
  grouped aggregate, and correlated-subquery plans. Allocation fell
  18.4%, 11.2%, and 13.8%. A windowed query with a window-free VALUES
  source used 3.5% less CPU and 4.1% less allocation. The comparison
  checked identical prepared-query signatures.
  The paired 20,000-row execution benchmark measured Lisp/C CPU of
  4.6×, 4.7×, 5.9×, 12.2× and 6.6× in the same case order. Peak RSS
  was 7.3×–8.7× C and Lisp allocation was 12.9, 13.1, 28.9, 16.7 and
  21.8 MiB. Both 3× targets remain open.
   The next paired run used three 20,000-row samples per case at 64 KiB.
   Median Lisp/C CPU in the same case order was 5.62×, 5.63×, 5.95×,
   8.68× and 5.67×. Peak RSS was 186.7/20.9, 187.1/21.3, 194.0/25.0,
   185.2/21.4 and 185.8/21.4 MiB. Lisp allocated 13.2, 13.4, 29.1,
   12.1 and 17.2 MiB. Neither 3× target was met.
   The bounded DataRow writer now keeps the callback for chunked fields
   outside its common path. In the next three-sample run, Lisp allocations
   fell to 11.6, 11.8 and 27.6 MiB for the three cursor cases and held at
   12.1 and 17.2 MiB for the ordered bytea cases. Peak RSS medians remained
   within 1 MiB. Sequential runs did not establish a CPU improvement.
   The paired extended-wire suite passed, including binary scalar Bind
   and DataRow comparisons. Rove verified an exact-fit interval DataRow
   and fallback when its last chunk exceeds the bounded buffer.
   A planner experiment used an ordered primary-key scan to avoid the
   unbounded cursor sort. Three paired samples put median Lisp cursor
   CPU at 84, 80 and 100 ms for int4, int8 and varchar, up from 26, 27 and
   58 ms in the preceding run. Allocation also rose in the three cases.
   The experiment was reverted. The planner still considers ordered
   index paths for queries with a finite LIMIT.
   The sort iterator now reuses its row-pull closure. In three fresh
   paired samples, median allocation was 9.5, 9.7 and 25.5 MiB for
   int4, int8 and varchar, down about 2.1 MiB per cursor. The ordered
   bytea cases stayed at 12.1 and 17.2 MiB. Median Lisp/C CPU in case
   order was 5.50×, 4.77×, 5.89×, 9.08× and 5.68×. Peak RSS stayed
   at 185–194 MiB on Lisp and 21–25 MiB on C. Six Rove checks passed,
   including interruption before sort handoff and quota cleanup.
   The subsequent ungrouped aggregate input reuse cut Lisp allocation
   from 12.1 to 11.2 MiB for clustered bytea and from 17.2 to 16.3 MiB
   for interleaved bytea. The three cursor cases stayed near 9.5, 9.6 and
   25.5 MiB. Paired CPU ranged from 5.08× to 8.72× C across all five cases,
   and peak RSS shifted less than 1 MiB from the preceding run.
   A fresh three-sample comparison tested constant-width integer writes
   and direct ASCII copying in the bounded DataRow writer. Lisp median
   CPU rose 21.0%, 4.5% and 13.3% for int4, int8 and varchar(127).
   Varchar allocation fell from 25.49 to 22.71 MiB. Integer and ordered
   bytea allocations were essentially flat, as was peak RSS. The two
   ordered bytea holdouts moved −0.6% and +3.3% in Lisp CPU.
   The trial was reverted. The baseline measured 4.61×–9.08× C CPU
   and 185–190 MiB Lisp peak RSS versus 21–25 MiB on C.
   A sort comparator trial bypassed NULL and array handling for pairs of
   fixnums, including integer sort keys on wide rows. Against the same
   three-sample baseline, Lisp CPU changed by −0.2%, −0.1%, +2.0%,
   −0.9%, and −2.6% in case order. Allocation and peak RSS were
   essentially flat. The trial was reverted.
   SB-SPROF sampled 238–649 CPU frames per case over 50 executions of
   the 20,000-row workloads at 64 KiB. Compact sort-run encoding and
   decoding appeared across all five cases. Together their inclusive
   shares were 14.7% in int4, 9.8% in int8, 30.5% in varchar(127),
   20.6% in clustered bytea and 27.0% in interleaved bytea.
   These shares cover the value encoder and decoder. They exclude
   their callers, including temporary-file write and quota handling.
   The next trial combined the bounds checks and byte operations for
   compact string, vector, and bytea headers, keeping the spill format
   unchanged. Across three paired samples, Lisp median CPU changed
   by −0.2%, +0.6%, +2.2%, +0.5%, and −0.8% in case order.
   Allocation and peak RSS were essentially flat. The trial was reverted.
   A monotone-run check skipped stable sorting for runs already in
   order or strictly reversed. CPU changed by +0.7%, +1.1%, −0.2%,
   −1.7%, and +1.5% in case order, with essentially flat allocation and
   peak RSS. The trial was reverted.
     A fresh qualification with the workflow's pinned SBCL and a clean
     C PostgreSQL 20devel build used three paired 20,000-row samples per
     case at 64 KiB. Median Lisp/C CPU in case order was 5.92×, 4.73×,
     6.24×, 12.57×, and 6.55×. Lisp allocated 9.51, 9.64, 29.65, 11.16,
     and 16.23 MiB. Peak RSS was 148.9/21.6, 148.7/21.9, 152.3/25.4,
     148.5/21.9, and 149.0/22.0 MiB. Both 3× targets remain open.
     The cursor harness now checks every value in each binary FETCH batch
     in order. A paired 2,001-row verification exercised a partial final
     batch and passed all five cases. Client-side checks are included in
     elapsed wall time, while CPU and allocation capture the server.
     After the pre-authentication changes, the same five workloads passed
     three fresh paired 20,000-row samples at 64 KiB. Median Lisp/C CPU in
     case order was 5.13×, 5.26×, 5.96×, 8.99×, and 5.75×. Lisp allocated
     9.51, 9.65, 25.48, 11.18, and 16.17 MiB. Peak RSS was 149.1/21.6,
     149.1/21.9, 152.5/25.5, 148.7/21.8, and 149.4/22.0 MiB.
     All five workloads remain above both 3× targets.
     Compact sort and replay reads now account using the validated frame
     length and reserve position sampling for general text frames. Median
     Lisp allocation fell by 6.3%, 6.0%, 4.8%, 5.7%, and 7.2% across the
     five 20,000-row workloads. Median CPU changed by −3.5%, −14.2%,
     −4.2%, −4.4%, and +1.1% across separate builds. Peak RSS was flat.
     Six focused Rove checks passed, covering exact mixed-frame byte totals,
     replay ownership, and sort and aggregate cleanup. The full paired
     binary protocol fixture passed on both engines.
     Checkpoint review confirmed that compact and general records retain
     success-only byte accounting, including the general-format marker.
     The six focused checks passed again after sharing prefix accounting
     with the general spill reader.
      After prepared-statement reanalysis, all 30 fresh samples passed the
      result checks using the same 20,000 rows and 64 KiB work_mem. Median
      Lisp/C CPU in case order was 5.59×, 5.63×, 6.08×, 6.43×, and 5.93×.
      Lisp allocated 8.91, 9.07, 24.27, 10.57, and 15.01 MiB. Peak RSS
      was 150.31/21.54, 150.50/21.97, 154.05/25.57, 150.07/22.03, and
      150.62/21.96 MiB. All five workloads remain above both 3× targets.
      After the catalog boundary fixes, all 30 fresh samples passed.
      Median Lisp/C CPU in case order was 4.99×, 5.27×, 5.91×, 8.46×,
      and 5.73×. Lisp allocated 8.91, 9.07, 24.25, 10.57, and 15.01
      MiB. Peak RSS was 150.41/21.59, 150.58/21.91, 153.94/25.77,
      149.76/21.84, and 150.33/22.14 MiB. Allocation stayed within
      0.02 MiB of the preceding run. CPU moved in both directions
      across the five workloads, with the largest increase in ordered
      bytea. Both 3× targets remain open.
      The compact spill codec now declares its bounded byte, size, and
      recursion ranges and inlines the compact header readers. Three
      spill regressions passed. Two fresh paired runs passed all 60
      samples. Lisp median CPU fell 3.3%–8.5% across both runs and all
      five workloads. Allocation stayed within 0.03 MiB. Peak RSS rose
      4.0 MiB for the ASCII cursor in both runs and stayed within
      0.13 MiB for the other four cases. The codec change is retained
      for its repeatable CPU improvement. Both 3× targets remain open.
      A decoder-only run passed all 30 samples and brought ASCII cursor
      peak RSS back to within 0.1 MiB of baseline. Median Lisp CPU was
      1.9%–10.8% higher than the full codec change across the five
      workloads. The encoder declarations were restored.
      A second variant kept the byte and length declarations and
      omitted the depth declaration. Its 30 samples passed. ASCII
      cursor peak RSS still rose 4.0 MiB and median CPU was 2.9%–9.1%
      higher across the five workloads than the full codec change.
      The full change was restored. Checkpoint review found that each
      declared bound follows from the existing capacity and depth guards.
      An accounting trial skipped work for an unlimited temporary-file
      limit and avoided calling the spill test hook when dormant. It
      kept live byte charges because a limit can be imposed while a
      portal still owns temporary files. All 30 samples passed. Median
      CPU changed by −3.8%, −3.2%, +7.5%, +1.3%, and +8.8% in case
      order. Allocation was essentially flat, and ASCII peak RSS fell
      4.1 MiB. The trial was reverted after CPU regressed on the ASCII
      cursor and both ordered aggregates.
      A fresh check after the Common Lisp regex rebase and selective
      catalog acceptance passed all 30 samples. Median Lisp/C CPU in case
      order was 4.50×, 4.59×, 5.84×, 6.34×, and 6.57×. Peak RSS was
      6.05×–7.05× C. Compared with the pre-rebase codec repeat, allocation
      stayed within 0.03 MiB and CPU changed by −5.8%, −8.0%, +13.1%,
      +0.8%, and +25.4%. This comparison spans the rebase and other
      changes, so it does not isolate the cost of catalog acceptance.

      A global, single non-DISTINCT aggregate can consume an admitted
      index scan directly when its integer keys and scan direction prove
      the aggregate order. Residual filters contribute to the proof.
      The interleaved expression still uses a private sort. With ANALYZE,
      20,000 rows, 64 KiB work_mem, and three ordinary-process samples per
      engine, median Lisp/C CPU in case order was 4.00×, 3.74×, 4.31×,
      5.61×, and 5.93×. Lisp allocated 6.15, 6.15, 15.49, 6.22, and
      13.59 MiB. Peak Lisp RSS was 152–155 MiB and C peak RSS was
      22–30 MiB. EXPLAIN measured zero temporary I/O for the indexed
      aggregate and 1,280,000 bytes read and written for the interleaved
      holdout. The paired wire test checks exact output in both scan
      directions under a zero temporary-file quota and SQLSTATE 53400
      for the holdout. A set-returning projection also checks that the
      final ORDER BY and LIMIT still select the last generated value.
      A nullable composite-key probe returned the expected ordered
      output with a residual filter and a sequential-scan fallback.
      A Rove regression verifies that a stale index plan downgraded at
      admission sorts the replacement scan's rows before aggregation.
      A second Rove test checks mixed directions with a fixed composite
      prefix, explicit and default NULL placement, and a residual
      predicate that excludes NULLs. Admission leaves the reusable
      descriptor intact. Both regressions and the paired portal lifecycle
      suite passed.
      An admitted index can also supply several ungrouped, non-DISTINCT
      aggregates when every requested order is a prefix of the longest.
      The paired wire case verifies both results with a zero temporary-file
      quota. The Rove fixture checks prefix compatibility and conflicting
      directions without mutating the reusable descriptors. The opt-in
      `ordered_bytea_shared` client benchmark checks both binary outputs.
      At 64 KiB with ANALYZE and two fresh source-launched samples per
      engine, median shared-aggregate CPU was 7.72× C, peak RSS was
      6.62×, and Lisp allocated 8.54 MiB. The interleaved aggregate and
      three cursor holdouts passed in the same 20-measurement run.
      A same-build comparison restored the former single-descriptor
      restriction in disposable servers and alternated it with the shared
      path. Across 60 timed samples at 64 KiB, median shared bytea CPU
      fell from 43.71 to 14.99 ms and allocation from 20.44 to 7.66 MiB.
      At zero temporary-file quota the previous path returned 53400,
      while the shared path returned both exact binary outputs. The
      interleaved and cursor medians moved within 3.9% CPU and 0.3%
      allocation. Both paths used the same processes per workload, so
      their identical peak RSS is a shared high-water mark.
      A saved server image passed 60 paired samples across 64 KiB and
      4 MiB of work_mem. At 64 KiB, median Lisp/C CPU in case order was
      4.05×, 3.98×, 4.62×, 5.60×, and 5.46×. At 4 MiB it was
      3.80×, 3.72×, 4.70×, 5.73×, and 4.43×. Median Lisp peak RSS
      was 105–113 MiB across both runs. At 64 KiB, compared with the
      preceding order-sensitive saved-image run, the indexed case went
      from 18.25 to 9.75 ms and from 9.86 to 6.22 MiB allocated.
      The interleaved holdout went from 34.71 to 33.88 ms with 13.55 MiB
      allocated in both runs. Both 3× targets remain open.
      A fresh saved image after the inet catalog changes passed 60
      measurements at 20,000 rows with ANALYZE. It used the pinned C
      PostgreSQL 20devel peer and SBCL 2.6.10.334-ab0880140. Moving from
      64 KiB to 4 MiB reduced Lisp CPU by 37% for the ASCII cursor and
      23% for interleaved bytea. The integer cursors and indexed bytea
      aggregate changed by at most 2.3%. Median Lisp peak RSS stayed
      at 107–114 MiB. Both 3× targets remain open.

      | Case | Lisp/C CPU, 64 KiB / 4 MiB | Lisp allocation MiB, 64 KiB / 4 MiB |
      | --- | ---: | ---: |
      | Binary int4 cursor | 3.84× / 4.11× | 6.15 / 6.15 |
      | Binary int8 cursor | 3.74× / 3.81× | 6.18 / 6.15 |
      | Binary varchar(127) cursor | 4.54× / 4.48× | 15.48 / 11.70 |
      | Ordered bytea aggregate | 5.57× / 5.58× | 6.22 / 6.22 |
      | Interleaved ordered bytea aggregate | 5.23× / 4.30× | 13.56 / 9.13 |

      A comparison trial deferred operand-type lookup unless the values
      could be mixed datetimes. Three paired 64 KiB samples per case
      passed. Median Lisp CPU changed −1.9%, −2.0%, +2.2%, +1.6%, and
      +3.4% in case order, with allocation and peak RSS within 0.6%.
      The trial was reverted after the gains failed to generalize.

      The saved image after the name-cast catalog changes passed 72
      measurements at 20,000 rows with ANALYZE. There were three samples
      per engine and work_mem setting. Both 3× targets remain open.

      | Case | Lisp/C CPU, 64 KiB / 4 MiB | Lisp/C peak RSS, 64 KiB / 4 MiB | Lisp allocation MiB, 64 KiB / 4 MiB |
      | --- | ---: | ---: | ---: |
      | Binary int4 cursor | 3.74× / 3.97× | 4.85× / 4.78× | 6.19 / 6.19 |
      | Binary int8 cursor | 3.94× / 3.61× | 4.79× / 4.73× | 6.18 / 6.18 |
      | Binary varchar(127) cursor | 4.46× / 4.44× | 3.84× / 3.83× | 15.42 / 11.70 |
      | Ordered bytea aggregate | 5.41× / 5.13× | 4.74× / 4.76× | 6.20 / 6.20 |
      | Interleaved ordered bytea aggregate | 5.41× / 4.20× | 4.73× / 4.74× | 13.28 / 9.14 |
      | Two ordered bytea aggregates with a common order | 7.01× / 6.50× | 4.76× / 4.74× | 8.53 / 8.53 |

      At 64 KiB, paired EXPLAIN runs confirmed that both engines use one
      index scan and no temporary I/O for the single and shared index-order
      cases. In the shared Lisp case the scan reported 189 clean cache hits
      and zero relation reads. Inspect transition input evaluation and
      accumulation to explain its CPU gap. The interleaved case instead
      scanned sequentially and spilled 1,280,000 bytes in each direction
      on Lisp. C reported 112 temporary blocks read and 128 written.

      Ungrouped STRING_AGG reuses an iterator-owned argument pair for
      rows consumed immediately. The analyzed array continues to carry
      both arguments through planning, and private sorts still receive
      owned input records. A Rove regression covers two independent
      transitions, row-dependent delimiters, and NULL values.
      In a fresh 64 KiB, 36-measurement comparison against the saved
      baseline, Lisp CPU fell 16.5% for one indexed bytea aggregate and
      19.4% for two. Allocation fell 34.7% and 50.2%, respectively.
      Their CPU was still 4.55× and 5.46× C. The cursor holdouts moved
      within 3.7% CPU and 0.5% allocation. Interleaved bytea initially
      ran 44.4% slower with stable allocation. An alternating recheck
      of both images measured medians of 33.43 ms baseline and 32.76 ms
      with this change. Peak RSS changed by less than 1% in all six cases.
      The same 36-measurement comparison at 4 MiB reduced single and
      shared indexed aggregate CPU by 14.3% and 17.2%, and allocations
      by 34.2% and 50.0%. The four holdouts moved within 1.4% CPU and
      0.5% allocation. Peak RSS again changed by less than 1%.

      CPU sampling on the saved image used 60,000 rows and 64 KiB
      work_mem. Inclusive heap tuple deformation accounted for 12/153
      samples for int4, 12/141 for int8, 35/358 for ASCII varchar(127),
      38/143 for single indexed bytea, 42/215 for shared indexed bytea,
      and 36/583 for interleaved bytea. The two indexed aggregates
      spent 95/143 and 91/215 samples in the index scan iterator, while
      their string accumulation used 5/143 and 10/215. This puts heap
      decoding on the shared path for the cursor and aggregate workloads.
      A trial moved fixed-width alignment into the type dispatch using
      registry constants, following the C slot deformer’s use of known
      layout. Six focused Rove tests and 36 paired measurements passed.
      Allocation and peak RSS moved within 0.8%. An alternating recheck
      of the two largest CPU swings measured int8 at 16.16 ms baseline
      and 16.13 ms with the trial, and interleaved bytea at 33.16 ms
      baseline and 33.45 ms with the trial. The trial was reverted after
      the CPU gains failed to generalize.

      An index scan trial had tuple decoding report external descriptors
      so rows without TOAST work, dropped columns, or datum origins could
      skip the second column walk. Five focused Rove tests and 36 paired
      measurements passed. A separate paired index scan returned exact
      inline, empty, NULL, and 12,000-byte external binary values before
      and after dropping a neighboring column. An alternating recheck
      measured 39.67 to 38.16 ms for varchar(127), 7.88 to 7.85 ms for one
      indexed bytea aggregate, and 11.94 to 11.65 ms for two. Allocations
      moved within 0.8% in that recheck. The trial was reverted because
      the gain was small and inconsistent across the indexed workloads.

      Live index pulls and detached replay now reuse one iterator-owned
      two-slot TID vector. The heap scan reads both slots before the next
      pull. Buffered producers still emit owned rows. C's B-tree returns
      its heap TID in the scan descriptor in `_bt_returnitem`.
      At 64 KiB and 4 MiB, 72 paired measurements checked cursor delivery
      and aggregate output. Allocations fell 10% for both integer cursors,
      4–5% for varchar(127), and 14–15% for both indexed bytea cases.
      The interleaved bytea holdout had flat allocation. Peak RSS moved
      within 0.2%. The allocation improvement is about 0.6 MiB per indexed
      workload at 20,000 rows.
      An alternating 4 MiB recheck measured int8 at 16.15 ms before and
      16.49 ms after, and shared indexed bytea at 11.84 ms before and
      11.85 ms after. Three focused Rove tests and the paired binary-wire,
      defaults, CHECK, aggregate, spill and restart suite passed.
      The checkpoint review confirmed that the sole consumer copies
      both slots to integer locals before another pull and that detached
      replay still owns and closes its spool across portal pauses.
      The client benchmark now disables ordinary autovacuum on its
      workload table to keep asynchronous maintenance out of the
      process-wide measurements. Explicit ANALYZE is still supported
      and was enabled in the 72-measurement comparison at 20,000 rows.
      The post-integer-cast image measured 3.58–5.53× C CPU at 64 KiB
      and 3.58–5.29× at 4 MiB. Peak RSS was 3.72–4.76× across both.
      Both 3× targets remain open.

      FETCH and WITH HOLD now enter the destination temporary-file scope
      only when an append opens or writes a spill. Memory-only appends
      retain their rows directly. Across 84 alternating measurements at
      20,000 rows, the four cursor workloads saved 0.58–0.63 MiB each.
      At 64 KiB, int4 and int8 CPU fell 10.6% and 11.0%, with the
      ASCII and UTF-8 cursor medians within 0.4%. At 4 MiB, all four
      cursor medians fell 6.0–11.5%. Peak RSS changed by at most 0.30 MiB.
      The interleaved bytea holdout rose 9.1% at 4 MiB in that sweep.
      A separate seven-pair recheck measured 25.55 versus 26.13 ms,
      with a 0.02 MiB allocation increase. The other ordered aggregate
      CPU medians moved within 2%. A fresh 42-measurement comparison
      at 64 KiB measured 3.44–5.66× C CPU and 3.83–4.79× peak RSS.
      The ownership Rove checks, portal lifecycle and paired binary
      suites passed.

      On x86-64 Unicode SBCL, bounded output and compact ASCII decode
      copy complete words between octets and base strings, then copy
      the remaining bytes. The paired binary suite and five Rove
      checks covered span boundaries, ownership and UTF-8 fallback.
      In 84 alternating measurements, ASCII varchar(127) cursor CPU
      fell 5.8% at 64 KiB and 6.1% at 4 MiB. A same-image 4 MiB recheck
      measured 22.00 versus 21.32 ms for ASCII, 15.37 versus 15.38 ms
      for int8, and 27.70 versus 28.34 ms for mixed UTF-8. Allocation
      was flat for the two text cursors. The 64 KiB paired C recheck
      measured 4.16× CPU and 3.80× peak RSS for ASCII and 5.62× CPU
      and 3.83× peak RSS for mixed UTF-8.

      Packing pairs of 32-bit character codes into ASCII bytes passed
      the paired binary suite and the prefix-boundary Rove check. The
      saved-image trial showed a 5.2% CPU gain for the mixed UTF-8
      cursor at 4 MiB, but the 60-measurement same-image recheck showed
      CPU changes of +0.1% at 64 KiB and +1.3% at 4 MiB. Dense
      four-byte text used 3.3% more CPU at 64 KiB. The packing trial
      was reverted. The benchmark now exposes repeatable dense
      three- and four-byte varchar(127) holdouts. On the retained
      image, three paired 20,000-row samples per engine at 64 KiB
      measured 8.06× and 7.40× C CPU, 3.06× and 2.48× peak RSS,
      and 34.62 and 37.70 MiB of Lisp allocation.

      Bounded UTF-8 decoding now reconstructs each scalar directly
      from its expected continuation bytes. C's `pg_utf8_islegal`
      applies the equivalent overlong, surrogate and maximum-scalar
      checks to the lead and first continuation. All 1,112,064 Unicode
      scalars round-tripped against SBCL's encoder. The Lisp decoder
      matched its predecessor for all 65,793 spans of up to two bytes.
      Nine focused Rove checks passed, including bad and out-of-span
      continuations at each position. The checkpoint review confirmed
      the input bound and the output capacity invariant.
      Across 84 alternating saved-image measurements at 20,000 rows,
      dense three- and four-byte cursor CPU fell 20.6% and 18.7% at
      64 KiB, and 13.7% and 13.9% at 4 MiB. Mixed UTF-8 fell 8.5%
      and 3.9%, respectively. ASCII was within 1.4%. Integer CPU
      varied from a 2.8% decrease to a 5.7% increase. Dense allocation
      changed by at most 0.023 MiB, and dense peak RSS rose by at most
      1.55 MiB. These saved images also differ in their pg-are version.
      A 36-measurement recheck loaded only the decoder module into the
      same server image. Dense three- and four-byte CPU fell 18.0% and
      19.6% at 64 KiB, and 15.0% and 17.9% at 4 MiB. The int4
      holdout moved −0.4% and +3.8%, respectively.
      The paired binary-wire suite passed with the updated image. A
      fresh 12-measurement comparison at 64 KiB put dense three- and
      four-byte delivery at 6.58× and 6.20× C CPU, 2.96× and 2.43×
      C peak RSS, and 34.62 and 37.71 MiB of Lisp allocation.

      A REPL trial inferred a single-scalar output size from the lead byte
      and span width before calling the existing validating decoder.
      Across nine alternating batches of 50,000 passes, median CPU fell
      16.6% for single two-, three-, and four-byte scalars. CPU rose 7.5%
      for the multi-scalar holdout and 4.7% across the combined set.
      The decoder stays on the general scalar-counting path.

      Compact FETCH spill replay can retain validated, owned text bytes
      through the wire writer for both PostgreSQL result formats. A
      forward-only cursor without HOLD can also copy validated inline
      text and varchar bytes directly from its heap scan. The executor
      binds that permission to the specific scan and excludes slots used
      by expressions, predicates, index rechecks, and sort keys. Compressed
      and external values continue through regular heap deformation. The
      paired raw-wire test checks mixed formats, empty and NULL values,
      external text, and a stored function that reads the same table.
      Three focused Rove tests cover encoder capacity, replay ownership,
      and binary framing. The paired binary-wire, defaults, CHECK and
      aggregate suite and the live portal lifecycle suite also passed.
      The checkpoint review confirmed scan identity and FETCH resume
      behavior. LIMIT and unsupported sort-output references fall back.
      In 96 alternating 20,000-row measurements against the spill-replay
      image, mixed and dense UTF-8 CPU fell 17–26% at 64 KiB and 15–21%
      at 4 MiB. The wide, mostly ASCII UTF-8 case fell 11% and 16% and
      allocated 38% and 49% less. The int4 holdout used 5.5% more CPU
      at 64 KiB and 0.7% less at 4 MiB. Peak RSS increased by at most
      1% in most cases and 3.5% for dense four-byte text at 4 MiB.
      A separate 96-measurement C comparison used the same eight cases
      with ANALYZE at 20,000 rows. Median Lisp-to-C ratios were
      3.26–5.48× CPU and 2.41–4.56× peak RSS at 64 KiB, and
      3.05–4.33× CPU and 2.47–4.51× peak RSS at 4 MiB. Mixed UTF-8
      measured 3.84× and 4.02× CPU, respectively. Dense four-byte text
      met the peak RSS target at both budgets. The overall target remains
      open.

      A trial prepared output type and format metadata once per batched
      DataRow writer, following C's printtup attribute setup. It used
      the existing field encoders and streaming fallback. Across 36
      alternating disk-backed measurements at 20,000 rows and 64 KiB,
      ASCII median paired CPU fell 4.8% and other cursor changes ranged
      from −2.4% to +0.5%. A 60-measurement saved-image recheck put
      int4, int8, ASCII and mixed UTF-8 CPU changes at −4.5%, −2.4%,
      −1.7% and −1.0%. Dense four-byte UTF-8 rose 2.0% and the
      interleaved bytea control rose 0.7%. Allocation moved by at most
      0.05% in the saved-image run. Every cursor verified its delivered
      rows and the aggregate verified its result bytes. The trial was
      reverted because its CPU gains did not extend to dense UTF-8.
      A fresh comparison on six 20,000-row workloads used three
      samples per engine at 64 KiB and 4 MiB. Ordered, shared-order,
      and interleaved bytea used 5.23×, 6.28×, and 5.82× C CPU
      at 64 KiB, and 5.03×, 6.27×, and 4.63× at 4 MiB. Peak RSS
      for those cases was 4.28–4.40× C. The integer and ASCII
      cursor controls used 3.37–3.84× C CPU across both budgets.
      Sparse CPU profiles put about one fifth of shared-order samples in
      result encoding, with the scalar checksum loop prominent.
      The interleaved low-budget case spent more time in sort
      spill encoding and decoding. Logs are under
      `/var/tmp/pg-lisp-p13-order-refresh.JlF50H/`.
      The shared encoding sink now sends large simple octet vectors
      through the existing CRC32C kernel while retaining its incremental
      checksum state between blocks. At 64 KiB and 4 MiB, 60 same-image
      pairs measured 22.0% and 22.3% lower CPU for shared-order bytea.
      Interleaved bytea changed by −0.6% and −5.3%. The single aggregate
      returning only a length and the cursor controls stayed within
      1.7% CPU. Allocation changed by at most 0.6%. Three focused Rove
      tests passed, including incremental checksum composition across
      scalar and block boundaries. Every paired run verified its rows
      or aggregate values. An initial binary-suite run lost its
      connection during the large Bind test. A fresh saved-image
      rerun with both server logs retained passed the complete suite.
      A follow-up trial combined the two byte reads and writes for compact
      spill lengths and specialized the octet reader. Four alternating pairs
      per case at 64 KiB verified all results. Median CPU rose 12.4% for
      interleaved bytea and 4.9%, 0.3%, and 2.5% for int4, int8, and ASCII127.
      Dense UTF-8 CPU fell 6.9% while peak RSS rose 3.1%. The trial was
      reverted. Logs are under `/var/tmp/pg-lisp-p13-spill-sizes.HmFKGQ/`.
        A current-tree RAM-backed baseline verified 56 measurements at
        20,000 rows, with two samples per engine at 64 KiB and 4 MiB.
        The int4, int8 and ASCII127 cursor cases used 3.41–3.85× C CPU.
        Mixed UTF-8 used 4.10× and 4.27×. Ordered, shared-order and
        interleaved bytea used 4.38–5.56×. Cumulative peak RSS was
        3.08–4.44× C, while the timed client phase increased the
        Lisp high-water mark by a median of 0.37–2.40 MiB across cases.
        Thus the baseline still misses both targets, and most of its
        peak RSS is already reached before the timed client operation.
        Logs are under `/var/tmp/pg-lisp-p13-current-performance.60gvl3/`.
        An 84-measurement follow-up split setup, ANALYZE, and client work
        at 64 KiB on the same seven workloads. Population alone raised
        the median Lisp peak by 33.7–51.8 MiB and allocated
        284.6–611.0 MiB. ANALYZE added at most 0.7 MiB to the median
        peak, and client work added at most 1.9 MiB. Logs are under
        `/var/tmp/pg-lisp-p13-setup-phases.GQbARE/`.
        Successful plain B-tree leaf insertion now transfers its private
        page to the existing WAL retirement pool. Fifteen same-image
        pairs covered int4, int8, ASCII127, mixed UTF-8 and interleaved
        bytea. Median paired population CPU fell 3.2–7.4% and allocation
        fell 14.4–54.7%. Total CPU across setup, ANALYZE and client work
        fell 2.9–7.1% across the five workloads. The paired DML suite
        checked spill, cancellation, rollback, and recovered index
        contents. A separate interleaved bytea recheck found higher
        timed client CPU with natural GC. In five more pairs, the
        medians were 35.25 and 41.36 ms, including 1.37 and 3.93 ms GC.
        After matched full collections before the client phase, the
        medians were 37.19 and 36.95 ms, with zero measured client GC
        and identical allocation to two decimals. Logs are under
        `/var/tmp/pg-lisp-p13-index-insert-recycle.GevPjr/`,
        `/var/tmp/pg-lisp-p13-index-recycle-recheck.3caJLb/`, and
        `/var/tmp/pg-lisp-p13-index-recycle-gc.hlFqvG/`.
        B-tree metapage reads need a two-block lower bound. Storage now
        checks private replacement extent or physical extent first.
        For WAL-backed pages it can also prove the bound from the exact
        dirty reference, with the original extent scan as fallback.
        Fifteen alternating pairs on the five indexed workloads put
        median paired population CPU 2.7–4.9% lower. Population
        allocations stayed within 0.02% and peak RSS within 0.3%.
        Logs are under `/var/tmp/pg-lisp-p13-index-extent-final.9GXamT/`.
        An equality-probe trial reused the borrowed-page TID walker
        under the existing INSERT index writer lease. It visited
        matching TIDs in order and preserved the conflict decision.
        Across 15 same-image pairs at 20,000 rows, setup CPU varied
        from −0.5% to +2.0% and allocation rose 0.2–0.8%. Client
        medians moved in both directions. The trial stayed out of
        production. It still performed separate tree descents for
        uniqueness and insertion. C's _bt_doinsert uses the leaf
        from _bt_search_insert for both. Logs are under
        `/var/tmp/pg-lisp-p13-unique-direct-probe.nJzr3S/`.
        INSERT now reuses the leaf block when the uniqueness probe and
        insertion share the index writer lock and every branch selects
        one child unambiguously. Full leaves and ambiguous positions use
        the existing descent and split path. Across 15 same-image pairs
        at 20,000 rows, setup CPU fell 5.5–6.4% for int4, int8 and
        ASCII varchar(127), 9.7% for mixed UTF-8, and 1.0% for interleaved
        bytea. Setup allocation fell 1.2–13.2% and peak RSS moved by
        at most 0.9%. Client CPU medians moved in both directions.
        Three Rove checks and the paired DML recovery and defaults
        suites passed on the updated source. Logs are under
        `/var/tmp/pg-lisp-p13-insert-leaf-hint.J6ZTCM/` and
        `/var/tmp/pg-lisp-p13-insert-leaf-qualification.HVSi7N/`.
        A fresh C comparison verified 40 client measurements at 20,000
        rows with two samples per engine and budget. At 64 KiB and
        4 MiB, int4, int8 and ASCII127 cursor CPU used 3.62–3.93× C.
        Ordered bytea used 4.97–5.14× and interleaved bytea used
        5.54–6.48×. Cumulative peak RSS was 3.46–4.43× C.
        Both performance targets remain open. Logs are under
        `/var/tmp/pg-lisp-p13-post-leaf-current-performance.lG7YeQ/`.

         Unlimited extended FETCH streams complete small DataRows in
         runs from its existing 4 KiB scratch buffer. The first row
         still flushes immediately and oversized rows use the ordinary
         sender. In same-image comparisons at 20,000 rows, five pairs per
         case at 64 KiB and two pairs per case at 4 MiB showed median
         CPU reductions of 2.5–4.8% for int4, 4.0–7.1% for int8 and
         2.6–3.9% for ASCII varchar(127). Mixed UTF-8 was flat at 64 KiB
         and 3.9% faster at 4 MiB. Ordered and interleaved bytea controls
         bypassed FETCH. Allocation was within 1% in every case. The
         2.7% higher mixed UTF-8 peak RSS median at 64 KiB tracked
         before-measurement RSS differences. A paired C wire fixture
         compares binary integers, text, NULLs and oversized UTF-8
         frames. Strict compilation, five focused Rove tests and the
         full paired RETURNING and FETCH wire suite passed. Logs are under
         `/var/tmp/pg-lisp-p13-packed-fetch-frames.6NGgA9/` and
         `/var/tmp/pg-lisp-p13-packed-fetch-recheck.pHt4bE/`. Final wire
         and compilation logs are under
         `/var/tmp/pg-lisp-p13-packed-fetch-verified.0aRqDt/`.
         The final build's 48 measurements against C at the same two
         budgets produced CPU ratios of 3.11–4.14× for cursor workloads
         and 4.82–6.56× for the ordered bytea workloads. Peak RSS ratios
         were 3.07–4.39× across the matrix. Both 3× targets remain open.
         Logs are under `/var/tmp/pg-lisp-p13-packed-fetch-c-reference.dzTsWy/`.
         An 84-run same-image trial called the existing STRING_AGG
         transition directly while replaying sorted rows. It kept the
         existing DISTINCT peer check and sort ownership. At 4 MiB,
         aggregate CPU changed by 0.1–1.7% lower across bytea and text.
         At 64 KiB, the indexed bytea case fell 3.1%, but interleaved
         bytea and ASCII rose 1.1% and 2.3%, and short UTF-8 rose
         28.6%. Cursor controls moved between −5.2% and +4.5%.
         All result checks passed. The trial stayed out of production.
         Logs are under `/var/tmp/pg-lisp-p13-direct-ordered-replay-ab.ZTNBHP/`.
         The client benchmark now includes explicit ordered TEXT and
         VARCHAR(127) holdouts with alternating values and exact result
         checks. A paired run checked 108 client operations at 20,000
         rows, using three fresh samples per engine, case and budget.
         At 64 KiB, short UTF-8 TEXT used 4.29× C CPU and 4.43× peak
         RSS, while ASCII VARCHAR(127) used 2.97× CPU and 3.19× peak
         RSS. At 4 MiB those ratios were 2.43× and 4.40× for short
         text and 2.51× and 2.85× for wide ASCII. Lisp allocation
         for short text was 11.47 MiB at 64 KiB and 4.37 MiB at
         4 MiB. Across the complete matrix, CPU ratios ranged from
         2.43× to 4.73× and peak RSS from 2.85× to 4.43×.
         Logs are under `/var/tmp/pg-lisp-p13-ordered-text-holdouts-qualified.tNgaBQ/`.
         A disposable intermediate merge trial wrote each validated
         compact frame directly from its source run's scratch buffer.
         It still decoded every row for comparison, and retained the
         existing writer for fallback frames. A forced REPL merge
         checked 180 rows with repeated keys and compact and oversized
         payloads, and released all temporary files. In 48 checked
         runs at 30,000 rows, each 64 KiB ordered aggregate trial
         copied 30,000 compact frames. The cursor controls and all
         4 MiB trials copied none. At 64 KiB, interleaved bytea and
         ASCII used 2.2% and 3.6% less CPU, respectively. Short UTF-8
         used 3.8% more, and allocation stayed within 0.04 MiB in all
         cases. The raw copy stayed experimental. Logs are under
         `/var/tmp/pg-lisp-p13-raw-sort-run-copy-ab.NhA3Qo/`.
         The sort merge now shares one decode buffer across its input
         runs. Each heap entry keeps the decoded owned item and its
         input stream. A forced merge retained 180 mixed text and
         bytea rows, including oversized fallback records, and
         verified exact stable order and temporary-file cleanup.
         Across 72 alternating runs at 30,000 rows, the 64 KiB
         interleaved bytea, ASCII and short UTF-8 aggregates saved
         0.42, 0.60 and 0.37 MiB of allocation. Their median CPU
         changed −5.9%, −2.1% and +0.4%, respectively. At 4 MiB,
         aggregate CPU changed −0.2% to −2.8% with at most 0.04 MiB
         saved. The 4 MiB cursor timings varied widely despite flat
         allocation. Logs are under
         `/var/tmp/pg-lisp-p13-shared-sort-read-buffer-ab.FbLLCc/`.
         Strict compilation, seven Rove tests and paired binary wire
         checks passed. The production implementation passed all 108
         client checks at 64 KiB and 4 MiB against C. Across the 18
         case and budget combinations, median CPU ranged from 2.39× to
         4.48× C and median peak RSS ranged from 2.82× to 4.39× C.
         Logs are under
         `/var/tmp/pg-lisp-p13-shared-sort-read-buffer-qualified.zGLUEg/`.
         A 128-input fan-in trial at 64 KiB removed one intermediate
         pass from the 30,000-row interleaved bytea and short UTF-8
         cases. Direct REPL counts were 115 and 96 initial runs.
         Wide ASCII started with 327 runs and still needed an
         intermediate pass at the effective fan-in of 92.
         In 72 checked SQL runs, bytea and short UTF-8 used 22.3%
         and 23.9% less median CPU at 64 KiB and allocated about
         4.62 MiB less each. ASCII used 2.5% more CPU with essentially
         flat allocation. The larger cap stays experimental. An
         SBCL bivalent input stream allocates a 32 KiB read buffer,
         and each Lisp run opens its own descriptor. C's logical
         tapes share a buffered file and budget prereads by merge order.
         Logs are under `/var/tmp/pg-lisp-p13-sort-fanin-ab.nhpSRI/`.
         A disposable reader adapted the existing spill-stream
         machinery to compact binary frames and UTF-8 fallback
         records with a 4 KiB input buffer per run. A file-backed
         REPL test checked stable order and mixed compact and
         oversized text. In 72 checked SQL runs, keeping fan-in at
         32 increased median CPU by 5.2–12.0% and allocation by
         1.96–2.14 MiB across the 64 KiB ordered aggregates.
         Pairing the reader with cap 128 recovered gains at 64 KiB,
         but the 4 MiB ordered cases still used 8.0–23.2% more CPU
         in the two reader modes. Both modes stayed experimental.
         Logs are under `/var/tmp/pg-lisp-p13-bounded-sort-input-ab.vhkwAF/`.
         A follow-up called the narrow reader's compact-frame
         operations directly. In the REPL, reading 30,000 raw frames
         used about 0.48 ms with the bounded reader and 0.85 ms with
         the native stream, with zero measured allocation in either
         path. Reading and decoding took 3.82 ms and 4.35 ms with
         about 4.8 MB allocated in each. The 72-run SQL comparison
         still measured 5.2–32.5% higher CPU and roughly 1.6 MiB
         more allocation on 4 MiB ordered workloads. Cap 128 used
         6.8–9.1% less CPU for all three 64 KiB ordered workloads.
         The direct reader also stayed experimental. Logs are under
         `/var/tmp/pg-lisp-p13-direct-bounded-sort-input-ab.Mwl22U/`.
         The production merge closes each exhausted input during
         iteration. In a REPL probe with three one-row runs,
         tracked input streams fell from three to zero across the
         pulls. Previously all three stayed open until teardown.
         The Rove regression checks stream retirement with both
         merged and carried runs and leaves file deletion to the
         existing ownership teardown. A separately injected EOF
         close failure propagated and the teardown reclaimed all
         stream registrations and temporary files.
         Strict compilation, seven Rove tests, the live portal
         lifecycle test, binary parity and all 108 paired client
         checks passed. Median CPU remained 2.57–4.85× C and
         peak RSS 2.56–4.11× C across both memory budgets.
         Logs are under
         `/var/tmp/pg-lisp-p13-sort-close-exhausted-qualified.xB9cml/`.
         The final merge now removes exhausted runs and releases
         their temp-file quota before returning the next row.
         Intermediate merges still leave deletion to the writer
         after its output closes. In the three-run REPL check,
         live files fell from three to zero along with the open
         streams. The Rove case checks file quota entries while
         consuming both carried and merged runs.
         An injected unlink failure retained the file and charge
         until close retried it. Strict compilation, seven Rove
         tests, the live portal lifecycle test, binary parity and
         108 paired client checks passed. Median CPU was 2.68–4.95×
         C and peak RSS was 2.52–4.08× C. The 64 KiB ordered ASCII
         case used 2.96× CPU and 2.88× peak RSS. Logs are under
         `/var/tmp/pg-lisp-p13-sort-release-exhausted-qualified.bexXj9/`.
         The bounded intermediate pass now merges only enough runs
         to reach the final fan-in when possible. Runs outside the
         selected groups carry forward as existing files, and the
         per-merge input bound stays 32. The REPL checked 4,077
         combinations of run count and fan-in. A file-backed check
         preserved equal-key sequence order and removed all runs
         when the final reader closed.
         Across 72 alternating SQL runs with 30,000 rows, 64 KiB
         interleaved bytea, ASCII and short UTF-8 CPU fell 11.6%,
         11.5% and 8.0%, with allocation down 1.16, 1.52 and
         1.40 MiB, respectively. Their median peak RSS rose no more
         than 0.14 MiB. The 4 MiB short-text CPU readings were noisy
         with flat allocation. The matching REPL shape made two
         initial runs at 4 MiB, below the intermediate-pass threshold.
         Logs are under `/var/tmp/pg-lisp-p13-partial-sort-merge-ab.2IGd3T/`.
         The updated source passed strict compilation, eight focused
         Rove tests, paired binary checks and 108 paired client
         checks at 30,000 rows. Median CPU was 2.57–4.99× C and
         peak RSS was 2.56–4.15× C. At 64 KiB the ordered ASCII
         case used 2.77× C CPU and 2.92× peak RSS. Short UTF-8 used
         3.99× CPU and 3.94× peak RSS. Logs are under
         `/var/tmp/pg-lisp-p13-partial-sort-merge-qualified.CcIpU2/`.

         Saved-image profiles repeated each ordered bytea query 50 times
         for CPU and eight times for allocation at both work_mem budgets.
         Heap tuple deformation accounted for 23–28% of indexed aggregate
         CPU samples inclusive. The interleaved aggregate spent 11–17%
         in the sort comparison inclusive. At 64 KiB, its spill decoder
         accounted for 44% of allocation samples and the temporary
         argument array constructor for 9%. These are sample counts.
         Reports are under
         `/var/tmp/pg-lisp-p13-ordered-profile-qualified.UC1jvq/`.
         Ordered STRING_AGG now evaluates its already-coerced value and
         delimiter directly into the sort row before evaluating the
         extra sort keys. This avoids constructing a temporary argument
         array. At 20,000 rows, three same-image pairs at 64 KiB and
         eight pairs at 4 MiB measured median allocation reductions of
         15.8–23.4% for interleaved bytea, 15.8–32.7% for short UTF-8
         text and 3.2–3.5% for ASCII varchar(127). Median CPU fell
         5.8–6.2%, 6.2–16.3%, and 1.4–2.0%, respectively. Median peak
         RSS moved between −2.9% and +2.0%. The raw C comparison checks
         that FILTER suppresses evaluation and accepted rows evaluate
         value, delimiter and sort key once in that order.
         Logs are under `/var/tmp/pg-lisp-p13-ordered-direct-arguments.TbClee/`
         and `/var/tmp/pg-lisp-p13-ordered-direct-recheck.PQQCpK/`.
         Strict compilation, five focused Rove tests and six paired wire
         fixtures passed with the change enabled. Final logs are under
         `/var/tmp/pg-lisp-p13-ordered-direct-final.9sLC3W/`.
          Fixed-width heap decoding now aligns and bounds-checks each
          datum in the same dispatch, using the SQL type registry's
          width and alignment. The varlena branch retains its
          padding-byte check and the tuple bitmap retains its on-disk
          layout. A same-image comparison at 30,000 rows completed
          six alternating pairs per case at both 64 KiB and 4 MiB.
          Median paired CPU fell 2.4–4.3% for int4, int8 and ASCII
          varchar(127), and 0.5–2.1% for ordered and interleaved bytea.
          Mixed UTF-8 moved −1.2% and +1.8%. Allocation changes stayed
          within 0.6%. Same-process peak RSS was flat. Logs are under
          `/var/tmp/pg-lisp-p13-deform-alignment.SE1heL/`.
          Fresh C comparisons at 30,000 rows used two runs per engine,
          case and budget. Cursor CPU was 3.13–4.04× C and ordered
          bytea CPU was 4.18–5.75× C. Peak RSS was 2.63–3.99× C.
          Strict compilation and the full paired wire suite passed.
          The targets remain open. Logs are under
          `/var/tmp/pg-lisp-p13-deform-verified.jW6MB9/`.
          In those 30,000-row runs, median Lisp peak RSS before the
          measured client operation was 99.8–121.6 MiB across the
          six cases. The client operation added a median 0.17–0.48 MiB
          to that peak, so the benchmark's RSS result mostly reflects
          server startup and table population.
          Sort runs now inline key access and compare two fixnums before
          the array and NULL ordering paths. At 30,000 rows, six
          alternating same-image pairs at both 64 KiB and 4 MiB checked
          cursor sorts and ordered aggregates. Cursor CPU fell 1.7–7.7%
          for sorted int4 and int8 and 0.4–10.9% for sorted ASCII
          varchar(127). Interleaved bytea CPU fell 3.3–6.3%. Mixed UTF-8
          moved −2.5% and +2.6%, and indexed ordered bytea moved 0.0%
          and +2.7%. Allocation varied within 0.3%. Same-process peak
          RSS was flat. Logs are under
          `/var/tmp/pg-lisp-p13-sort-comparator-ab.iR01nh/`.
          Fresh paired runs used two samples per engine, case and
          budget. The forced-sort cursor workloads used 2.18–5.40×
          C CPU and the ordered bytea cases used 4.09–5.71×. Peak RSS
          was 2.60–4.03× C. The 4 MiB ASCII sort reached the CPU goal.
          Strict compilation, focused Rove checks, and the full paired
          wire suite passed. Logs are under
          `/var/tmp/pg-lisp-p13-sort-comparator-verified.dezvTH/`.
          A separate RSS trace used two fresh runs per engine for int4,
          int8, ASCII varchar(127), mixed UTF-8, and ordered bytea at
          30,000 rows and 64 KiB. Lisp startup RSS was about 64 MiB.
          Population brought it to 99–121 MiB, and the client operations
          added less than 0.5 MiB. A diagnostic full GC after the client
          operation brought resident memory to 68–70 MiB. The trace
          records anonymous, file, and shared memory separately under
          `/var/tmp/pg-lisp-p13-rss-stages.0ShAhv/`.
          INSERT SELECT now extracts its planned assignments once.
          INSERT allocates compression and conflict-update origin
          vectors only when an assignment supplies relevant metadata.
          Three alternating fresh servers per variant in the same
          image saved 1.85–1.93 MiB of allocation per 30,000 rows
          across all five loads. Median population peak RSS fell
          1.33–1.75 MiB on integers and ASCII varchar, and rose 0.25
          MiB on ordered bytea and 0.95 MiB on mixed UTF-8. CPU
          changes ranged from −3.65% to +0.13%. Logs are under
          `/var/tmp/pg-lisp-p13-insert-allocations.9s1u9i/`.
          Six focused Rove checks, 108 paired DML cases, 26 controlled
          concurrency cases, restart and RETURNING checks, and the TOAST
          DML suite passed. Allocation profiles for the same population
          workloads are under
          `/var/tmp/pg-lisp-p13-population-profile.lHGi4E/`.
          The TOAST planner now returns when the computed layout reaches
          the normal size target, avoiding the remaining layout passes
          for rows that already fit. The same five population workloads
          saved 1.67–5.43 MiB of allocation per 30,000 rows. Median
          CPU changes ranged from −1.78% to +0.03%, and median peak RSS
          changes ranged from −3.57 to +2.98 MiB. Logs are under
          `/var/tmp/pg-lisp-p13-toast-layout-allocations.V5H92H/`.
          Six focused Rove checks and the paired DML and TOAST runs
          passed after the early exit. Verification logs are under
          `/var/tmp/pg-lisp-p13-toast-layout-verification.iewWNm/`.
          The text population profiles attributed 61.0% of ASCII
          and 64.7% of mixed UTF-8 allocation samples to allocating
          a fresh page for reads of spilled dirty WAL references.
          Owned spilled-page reads now refill an exclusively retired WAL
          page when the existing recycle pool can supply one. The read
          still validates the scratch key and checksum. At the default
          dirty-page limit, ASCII and mixed UTF-8 population allocated
          153 and 286 MiB less per 30,000 rows, respectively. Their
          median CPU fell 3.9% and 3.4% and median population peak RSS
          fell 0.4 and 4.5 MiB. At a 32-page dirty limit, the savings
          generalized to all five workloads. Each allocated 38–40%
          less, with median CPU 4.1–7.6% lower and median peak RSS
          4.4–10.9 MiB lower. Each comparison used three fresh,
          alternating same-image samples per variant. Logs are under
          `/var/tmp/pg-lisp-p13-wal-spill-reuse.BbAaVs/`.
          Seven focused Rove checks covered spill ownership, live
          reader isolation, corruption, and failure cleanup. Each
          of the five loads at a 32-page dirty limit held 254–1,321
          spilled references before commit. After DELETE and UPDATE,
          all 28,235 rows per workload matched C before and after
          an immediate Lisp restart. Logs are under
          `/var/tmp/pg-lisp-p13-wal-spill-recovery.fbXlEn/`.
          Fresh paired runs at both work_mem budgets used two samples
          per engine for the five workloads plus interleaved bytea.
          Median client CPU was 3.25–7.10× C and median peak RSS was
          2.51–3.93× C. The 64 KiB ASCII client CPU samples varied
          from 45 to 106 ms on Lisp. The population phase alone used
          16.97–23.62× C CPU and 3.71–4.47× C peak RSS. The full
          3× client targets remain open. Logs are under
          `/var/tmp/pg-lisp-p13-population-final-paired.cV0ZHI/`.
          Strict fresh compilation passed. Logs are under
          `/var/tmp/pg-lisp-p13-population-strict-compile.vxk1ic/`.
          INSERT now reuses the WAL page-batch and contributor maps
          within the statement. A completed batch can return each
          empty map to the statement when both capacities are at most
          64 entries. Three same-image samples per variant saved
          49.31–49.45 MiB of allocation across the five 30,000-row
          population workloads. Median CPU fell 0.9–5.2%. Median
          peak RSS moved between −2.79 and +4.89 MiB. The focused
          Rove suite covered reuse, abort and publication-failure
          ownership. Timing logs are under
          `/var/tmp/pg-lisp-p13-wal-batch-maps.WdB8NU/`.
          Strict compilation, 108 paired DML cases, 26 controlled
          concurrency cases, RETURNING and TOAST suites, and the five
          forced-spill comparisons across immediate restart passed
          with map reuse enabled. Logs are under
          `/var/tmp/pg-lisp-p13-wal-batch-maps-verified.SnZ61z/`.
          The whole-row DML Rove check passed after its fixture
          marked the empty unique index valid so ON CONFLICT could
          use it as an arbiter.
           A fresh CPU and allocation profile on the current image
           repeated each 20,000-row client operation 20 and five
           times, respectively. FETCH materialization appeared in
           25 of 55 int4, 27 of 48 int8, 52 of 97 ASCII127, and
           83 of 126 mixed UTF-8 CPU samples. The index iterator's
           inclusive allocation shares were 112/452, 133/440,
           628/1229, and 1081/2374. Interleaved bytea spill decoding
           appeared in 482 of 1,187 allocation samples at 64 KiB
           and 490 of 1,161 at 4 MiB. All results matched the
           fixture's expected rows or aggregate. Reports are under
           `/var/tmp/pg-lisp-p13-current-client-profile.8gi6WT/`.
           Reusing the range scan's TID cons saved 0.28–0.31 MiB
           in every affected 20,000-row workload at both work_mem
           settings. All 36 pairs matched the expected results.
           Median CPU varied from −8.4% to +5.9% across the affected
           groups, with int4 and int8 moving in opposite directions
           at 64 KiB. Median peak RSS fell 0.36–0.69 MiB except in the
           64 KiB mixed UTF-8 sample, where it fell 6.56 MiB. Reports
           are under `/var/tmp/pg-lisp-p13-index-tid-scratch.WWI4W0/`.
           Returning the block and slot as separate values saved
           0.75–0.78 MiB per affected 50,000-row workload. All 36
           pairs matched, but both indexed integer cursor medians
           used more CPU at both budgets. Peak RSS rose 1.27–1.73 MiB
           across the affected medians. Neither TID trial went into
           production. Reports are under
           `/var/tmp/pg-lisp-p13-index-tid-coordinates.0hz500/`.
           Posting lists had made the live parking fixture's 96
           matches fit on one leaf. The fixture now analyzes the
           selective indexed query first, then inserts enough
           duplicates to span multiple leaves. A fresh production
           build passed the spilled-tail, standby replay, promotion,
           concurrent splits, exactly-once effects and reload checks.
           Logs are under
           `/var/tmp/pg-lisp-p13-index-parking-qualified.AVTY6d/`.
           Reusing the consumed sort envelope and its immediate
           vectors saved about 22 MiB per 200,000 REPL decodes across
           int4, int8, ASCII127, UTF-8 and bytea. The live trial keeps
           a separate row for each input and only reuses it on that
           input's next read. It enables reuse only during final
           replay for non-DISTINCT STRING_AGG. All 42 same-image
           50,000-row pairs matched. The three spilling interleaved
           bytea, text and ASCII cases at 64 KiB saved 4.55–4.61 MiB
           with median CPU changes of +1.3%, −0.2%, and −3.6%.
           At 4 MiB, ASCII still spilled and saved 4.60 MiB of
           allocation and peak RSS. The other interleaved cases
           stayed within 0.03 MiB of baseline allocation. Reports
           are under `/var/tmp/pg-lisp-p13-sort-vector-replay.Tlrflj/`.
           An instrumented production-default run returned the
           expected ordered bytea result with 11,983 reused decodes
           on 12,000 rows. The DISTINCT query returned the expected
           result and recorded zero reuse. The focused merge test
           also checks that the two inputs maintain separate row
           identities. Logs are under
           `/var/tmp/pg-lisp-p13-sort-vector-replay-production.5HnRjP/`.
           Against the unchanged build on disk, the 64 KiB
           interleaved aggregates saved 4.55–4.63 MiB of allocation
           and 0.69–2.55 MiB of peak RSS. CPU changed by −1.0%,
           +1.5%, and −1.5% for bytea, text, and ASCII respectively.
           The disk run had large CPU swings in the 4 MiB integer
           cursor controls. Five fresh tmpfs pairs at 4 MiB put
           cursor CPU within −3.5% to +2.6%, and non-spilling bytea
           changed −0.3%. Spilling ASCII used 3.7% less CPU, allocated
           4.59 MiB less, and reached a 1.69 MiB lower peak RSS.
           All 61 pairs passed. Logs are under
           `/var/tmp/pg-lisp-p13-sort-vector-replay-exact.vWTOBX/`
           and `/var/tmp/pg-lisp-p13-sort-vector-replay-final.KJjOTm/`.
           The combined unit suite and the live binary, aggregate,
           quota, window, concurrency and restart checks passed,
           including 1,659 paired C comparisons. Logs are under
           `/var/tmp/pg-lisp-p13-sort-vector-wire.6IgxKp/`.
           A fresh 50,000-row matrix against C passed all 36 pairs.
           All twelve client CPU medians met the 3× target
           (1.87–2.87× C). Peak RSS was 1.98–3.94× C. The ASCII127
           cursor and ASCII127 aggregate met both targets at each
           work_mem setting. Logs are under
           `/var/tmp/pg-lisp-p13-sort-vector-c-paired.9GYx6P/`.
           A 48-run same-image test compared the default 512-page
           clean cache with a 128-page limit. Both arms had zero
           cached pages after population. After the measured client
           phase, the default cached 222–271 pages for integer
           cursors and the bytea aggregate, versus zero at the
           smaller limit because those scans used private scratch.
           Their client allocation fell 1.7–2.2 MiB with the lower
           limit. Integer peak RSS stayed within 0.12 MiB across
           limits, and the wide workloads had mixed results. The
           default stays at 512 pages. All 24 pairs passed result
           checks. See `/var/tmp/pg-lisp-p13-clean-page-cache-ab.dqgue5/`.
           A generated INSERT SELECT prototype reused the indexed
           VALUES publisher for independently generated rows. It
           batched all 50,000 rows for both integer cases. Setup CPU
           fell about 53% and allocation fell about 63 MiB. Paired
           C checks preserved duplicate-key precedence over later
           narrowing and zero-step errors, and savepoint rollback
           restored the original rows after a 64-row publication.
           Admitting folded constant assignments also batched all
           ASCII127 rows and cut setup CPU 41–43%, but added about
           139 MiB of allocation. In the ASCII allocation profile,
           9,480 of 12,520 candidate samples were inside B-tree
           branch descent, versus 21 of 5,977 in the scalar run.
           The branch repeatedly read a spilled dirty page. These
           experiments are under
           `/var/tmp/pg-lisp-p13-indexed-select-batch-ab.kGUN29/`,
           `/var/tmp/pg-lisp-p13-indexed-select-order.EvxeCf/`,
           `/var/tmp/pg-lisp-p13-indexed-select-constant-ab.cbAI69/`
           and `/var/tmp/pg-lisp-p13-indexed-select-alloc-profile.79lfkl/`.
           Reusing the existing spilled-page read buffer for B-tree
           branches fixed the allocation increase. In 72 warm runs,
           the combined prototype cut setup CPU 52–55% and allocation
           63–84 MiB across int4, int8 and ASCII127. Cold images
           completed 108 result-checked runs against the prior Lisp
           image and C, without ANALYZE. Setup CPU fell 49–54% and
           allocation fell 63–84 MiB. Peak setup RSS fell about
           1.4 MiB on int8, rose 2.2–2.5 MiB on int4, and rose
           2.7–2.9 MiB on ASCII127. The latter increase did not
           appear in the warm comparison. See
           `/var/tmp/pg-lisp-p13-indexed-select-branch-scratch-ab.ZCechI/`
           and `/var/tmp/pg-lisp-p13-indexed-select-cold.sRcl0c/`.
           The production path accepts independent generated
           sources, shares the existing uniqueness range proof
           and uses scalar replay for rejected batches. The 2,183
           Rove checks passed. C parity covered error order and
           savepoint rollback. A separate low-dirty-limit fixture
           published 6,000 rows, observed 10,502 spilled branch
           reads, and verified the same TIDs through the primary
           and expression indexes before and after immediate
           restart. The 36 analyzed C pairs passed both work
           memory settings, with client CPU at 1.61–2.88× C and
           peak RSS at 1.95–4.02× C. See
           `/var/tmp/pg-lisp-p13-indexed-select-production-order.UYXHEO/`,
           `/var/tmp/pg-lisp-p13-indexed-select-branch-restart.vs7U3x/`
           and `/var/tmp/pg-lisp-p13-indexed-select-analyzed.uYxt1a/`.
           Generated CASE now uses the same nonthrowing integer
           predicate check as DELETE. Indexed generated inputs
           can also batch fully inline rows on tables with TOAST.
           Row preparation still sends oversized or already
           external values through the normal scalar path. The
           mixed-row test batched 129 rows and stored one 2,400-byte
           multibyte value in TOAST, matching C and returning each
           exact value after an immediate restart.
           The 72-run warm and 108-run cold matrices passed.
           Cold ordered ASCII127, text and bytea setup used 53–57%
           less CPU and 78–84 MiB less allocation. Setup peak RSS
           fell 2.6–2.7 MiB on ASCII127 and rose 3.7–4.2 MiB on
           text and bytea. Analyzed client CPU was 1.69–2.79× C
           and peak RSS was 1.96–4.03× C over the full matrix.
           See `/var/tmp/pg-lisp-p13-indexed-select-case-ab.DeMYGE/`,
           `/var/tmp/pg-lisp-p13-indexed-select-case-production.p77oQY/`
           and `/var/tmp/pg-lisp-p13-indexed-select-case-cold.1SOVVo/`.
           Twelve profiles on the committed build rechecked all
           six analyzed client workloads at 50,000 rows. B-tree
           insertion accounted for 28–33% of allocation samples
           during setup. Heap batch insertion accounted for
           9–18%. Both are inclusive counts. Plain-leaf slot
           selection and 16-bit page reads were among the largest
           CPU samples in each case. All result checks passed.
           See `/var/tmp/pg-lisp-p13-indexed-case-population-profile.YyWlim/`.
           A 48-run trial staged the index writes for each accepted
           generated batch together. All 24 pairs matched setup WAL
           volume and SQL results. Setup CPU fell 5.2–7.8% on the
           integer cases and 2.3–4.2% on text and bytea, with less
           than 0.8 MiB of allocation saved. ASCII127 setup used
           1.5–8.3% more CPU and allocated 5.6 MiB more despite
           5.7–7.5 MiB lower peak RSS. An injected error after the
           fifth staged index mutation left both physical index
           counts unchanged. A retry and immediate restart preserved
           all 138 rows and both index counts. The existing per-entry
           index publication stays in use. See
           `/var/tmp/pg-lisp-p13-indexed-insert-wal-group-ab.Bu0ORQ/`
           and `/var/tmp/pg-lisp-p13-indexed-insert-wal-fault.cEMSg1/`.
           A four-row follow-up grouped at most two indexes under the
           existing writer locks and used per-entry staging when the
           resident WAL store approached its page limit. In the earlier
           64-row trial, all four ASCII127 groups had about 14,500 extra
           read calls and 14,100 extra write calls during setup, or
           113.53 MiB read and 110.09 MiB written. The headroom gate
           avoided those I/O increases across 36 same-image pairs.
           Setup CPU usually fell, but setup allocation savings
           were at most 0.58 MiB and the narrow cursor RSS was
           essentially unchanged. See
           `/var/tmp/pg-lisp-p13-indexed-insert-wal-headroom-ab.89RhwI/`.
           In 28 follow-up pairs, setup WAL volume matched at 512, 64
           and 32 resident pages. The 32-page arm formed zero groups.
           At 64 pages the ASCII127 cursor formed about 350 groups and
           used 6.05% more setup CPU with unchanged I/O counters.
           At 512 pages the int4 and int8 cursors used 4.87% and 3.81%
           less setup CPU. A direct stage fault discarded both private
           writes; a staged write at the headroom boundary completed
           before the group stopped. The current per-entry path stays
           in production. See the report and patch in
           `/var/tmp/pg-lisp-p13-indexed-insert-wal-pressure-confirmation-ab.sRfJiX/`.
           Passing the generated rows and preformed tuples directly to
           the indexed publisher avoided rebuilding lists at each
           batch. Forty direct comparisons matched encoded keys and
           uniqueness flags, including NULLs and multi-column keys.
           All 70 same-image pairs passed exact client checks. The
           six batched cases allocated 3.04–3.08 MiB less during setup
           at both memory budgets. The scalar mixed-UTF-8 control was
           unchanged on allocation. Int4 client peak RSS fell about
           3.4 MiB and CPU fell 7.79–10.09%. Int8 client peak RSS
           rose 2.14–2.29 MiB and CPU rose 15.31–16.11%, alongside
           2.43–2.55 ms more client-phase GC. The ordinary publisher
           input stays in production. See the report and patch in
           `/var/tmp/pg-lisp-p13-indexed-parallel-input-ab.9MhS9G/`.
           Direct pinned word reads during B-tree insert validate
           the same line pointers and posting shapes as the portable
           reader. The REPL matched 1,828 plain slot checks and 2,000
           posting probes, including malformed entries and adjustable
           arrays. All 24 warm pairs matched WAL and results, with
           setup CPU down 9.9–13.1%. In 36 cold trios with C, setup
           CPU fell 1.5–11.2% with effectively flat allocation and
           peak RSS. The full client peak rose 5.9 MiB in the
           4 MiB ordered ASCII127 case and stayed within 0.4 MiB in
           the other cases. All client CPU medians stayed below 3× C.
           All 2,184 Rove checks passed. The forced-spill test recovered
           both indexes with identical TIDs and 341 posting entries
           after immediate restart. See
           `/var/tmp/pg-lisp-p13-native-leaf-slot-ab.qiww4M/`,
           `/var/tmp/pg-lisp-p13-native-leaf-slot-cold.lWS2DN/` and
           `/var/tmp/pg-lisp-p13-native-leaf-slot-postings.gFzmLJ/`.
           A 72-run stock SBCL trial restored the 32 MiB GC interval
           before ANALYZE and client execution. A 16 MiB interval
           during setup reduced full client peak RSS by 7.7–17.1 MiB.
           Setup CPU changed by −2.2% to +6.6%. Client CPU rose by
           9.2–13.9% for ordered text and 6.1–9.9% for ordered bytea
           despite restoring the default. The 24 MiB setup interval
           saved less memory and had mixed CPU results. Every
           result check passed. The server default stays at 32 MiB.
           See `/var/tmp/pg-lisp-p13-setup-only-gc-ab.0LOZNV/`.
           The follow-up ran 108 checks against fresh C with 8
           and 16 MiB setup-only intervals. At 8 MiB all four
           integer cursor medians still used 3.22–3.29× C peak
           RSS, and both int4 and both ASCII127 cursor medians
           exceeded 3× C CPU. At 16 MiB every client CPU median
           met 3×, with both ASCII127 cursor and both ASCII127
           aggregate groups also meeting the RSS target. No
           interval met both targets across the matrix. See
           `/var/tmp/pg-lisp-p13-setup-gc-floor-c.Bv0EVp/`.
           At 64 KiB the Lisp servers peaked at 102.0–114.1 MiB
           during population. The client phase added 0.2–2.8 MiB.
           A subsequent 50,000-row population profile found the
           plain-leaf insertion slot search in 27 of 159 int4 CPU
           samples and 25 of 160 int8 samples. It also appeared in
           the ASCII, mixed UTF-8 and bytea CPU profiles. Tuple
           formation was prominent in mixed UTF-8 allocation, and
           WAL page-key construction appeared in every allocation
           profile. The allocation runs reached their 4,000-sample
           cap. Logs are under
           `/var/tmp/pg-lisp-p13-current-population-profile.mEGsVQ/`.
           A REPL trial reused the pinned line-pointer walker for
           the plain-leaf insertion checks. It matched the current
           slot decisions with int4 and int8 keys at four leaf
           sizes and rejected a malformed pointer in each case.
           At 128 and 256 slots, the isolated trials used about
           half the existing validation-and-search CPU.
           All 25 client pairs at 50,000 rows returned the expected
           results. Population used 3.2–11.4% less CPU. Allocation
           changed by no more than 0.03 MiB and the population peak
           rose 0.71–1.00 MiB. Nine further pairs with int4, int8 and
           network indexes used 6.6–9.2% less setup CPU. Their peak
           RSS changed by −0.62 to +1.17 MiB. Reports are under
           `/var/tmp/pg-lisp-p13-insert-leaf-validation.YzpNps/`
           and `/var/tmp/pg-lisp-p13-insert-leaf-key-holdouts.TAsyBN/`.
           Seven focused Rove tests and the paired DML, concurrency,
           RETURNING and immediate restart checks passed. Logs are
           under `/var/tmp/pg-lisp-p13-insert-leaf-dml.BVQ0cM/`.
           An indexed INSERT SELECT trial reused the tuple layout,
           UTF-8 scratch and exact-size destination after heap
           insertion copied the tuple. All 25 first comparison
           pairs matched result checks. Population allocated
           5.28–18.20 MiB less, with peak RSS down 2.87–7.11 MiB
           for the integer and ASCII127 loads and up 4.37 MiB for
           mixed UTF-8. Logs are under
           `/var/tmp/pg-lisp-p13-indexed-heap-tuple-reuse.469XUY/`.
           An eight-slot cache for varying tuple sizes saved
           another 9.82 MiB on the mixed UTF-8 load. All 75 runs
           across three modes matched the reference results.
           The cache reduced population peak by 3.28–7.13 MiB on
           integer and ASCII127 loads, and raised it by 0.42 MiB on
           mixed UTF-8. Population CPU changed −2.0% to +0.4%,
           but the following indexed integer cursor CPU rose
           23.9–27.6%. GC-attributed cold and warm runs are needed
           to check that regression. Reports are under
           `/var/tmp/pg-lisp-p13-indexed-heap-tuple-cache.LiWrva/`.
           The follow-up ran five cold and warm pairs each for
           int4, int8 and ASCII127. The cache shifted about 4 ms
           of GC CPU into the first integer fetch, which took
           25.8% and 22.8% more CPU. Warm integer fetches still
           took 9.9% and 8.2% more CPU with no recorded GC.
           The mixed-width live check reused 359 main tuples
           and made 600 separate TOAST inserts. Exact results
           held through savepoint rollback and immediate restart.
           Both tuple-reuse variants stayed out of production.
           Logs are under `/var/tmp/pg-lisp-p13-indexed-heap-tuple-gc.CIW603/`
           and `/var/tmp/pg-lisp-p13-indexed-heap-tuple-coverage.CNogpw/`.
           The unchanged build's population trace showed collections
           spaced by about 32 MiB of allocation. In representative
           int4, ASCII127 and mixed UTF-8 runs, SBCL reported roughly
           38 MiB of dynamic space after the first observed collection
           and 41–43 MiB after the last population collection. See
           `/var/tmp/pg-lisp-p13-population-gc-events.qZxqna/`.
           A benchmark-only stock SBCL interval sweep completed all
           54 result-checked runs across six workloads, using
           50,000 rows and 64 KiB work memory. Relative to 32 MiB,
           a steady 16 MiB interval reduced peak RSS by 8.55–16.36 MiB.
           Setup CPU changed by −0.68% to +2.16% and measured client
           CPU by −10.38% to +10.34%. An 8 MiB setup interval followed
           by 16 MiB reduced peak RSS by 10.48–21.58 MiB, but client CPU
           rose by 9.94–14.75% across the two integer cursors, mixed
           UTF-8 cursor and ordered ASCII127 aggregate. The smallest
           peaks for int4, int8 and ordered bytea were 83.69, 85.69
           and 83.61 MiB, respectively, and remained above three
           times their previously measured C peaks. The sweep did
           not rerun C. Production settings were left unchanged.
           See `/var/tmp/pg-lisp-p13-population-gc-intervals.Y18dMJ/`.
