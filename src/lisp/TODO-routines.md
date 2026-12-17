[Development TODO](TODO.md) · [Benchmarking](BENCHMARKING.md)

## P12 — SQL functions and PL/pgSQL routines

Persistent routine DDL uses P07 object transactions, dependencies and plan
invalidation. PL/pgSQL exception handlers also need P07 subtransactions.

P12 is qualified for the routine workload below. The earlier reference
to P23 had no corresponding milestone or fixture. The checked-in upstream
SQL files now define the selection directly. Procedure transaction control
remains a separate capability.

- [x] Unify native and stored callable resolution around persistent signatures,
  dependency generations and routine catalog metadata. Verify overload and
  replacement rules and expose the registry for P22.
  The native identity catalog accepts name overrides on the same OID
  and preserves the existing encoding for namespace-only moves. Focused
  tests cover private lookup, savepoint rollback, exact signatures,
  catalog projection, conflict validation in either publication order,
  and serialization. A C probe verified stable OIDs for native scalar,
  aggregate and set-returning function renames, including the self-rename
  duplicate error and bound-view deparsing. C logs are under
  `/var/tmp/pg-lisp-p12-native-rename-oracle.f10XS8/`.
  Native scalar and set-returning function renames preserve dispatch
  under the same OID. Paired checks cover `abs`, `generate_series`,
  variadic `concat`, named `random`, duplicate destinations, views
  bound before and after a rename, and moving an already-replaced
  native routine after renaming it. The catalog fixture also checks a
  second rename of a published identity and conflict detection while
  restoring its original name. Strict compilation, focused Rove and
  the paired binary suite passed. Logs are under
  `/var/tmp/pg-lisp-p12-bootstrap-scalar-rename-repeat.CEbQOS/`.
  An owned server verified writer-only visibility before commit and OID,
  execution, and bound-view persistence after an immediate restart.
  The recovered routine could then move schemas and rename again.
  The 12-case routine matrix with three fresh samples per engine had
  median CPU of 2.22–3.12× C and peak RSS of 3.55–5.41× C. Only the
  20,000-row bytea case exceeded 3× CPU, at 3.12×. Compared with the
  previous Lisp matrix, the CPU medians ranged from 2.2% lower to 3.9%
  higher. Logs are under
  `/var/tmp/pg-lisp-p12-native-rename-recovery-and-perf.KvO2jb/`.
  Aggregate and window renames use the selected native OID after
  overload ranking. The paired tests exercise scalar, aggregate, and
  window names, ordered-set signatures, `count(*)`, FILTER and
  placement diagnostics, stored defaults, prepared calls, and views.
  The catalog tests reject conflicting publication when a native OID
  returns to its original name while a stored routine takes that
  signature. Strict compilation, focused Rove and the full paired
  binary suite passed. Logs are under
  `/var/tmp/pg-lisp-p12-native-call-rename-full-suite.flteah/`.
  A paired catalog audit matched 24 projected pg_proc fields for all
  973 shared native routine OIDs. The three PL/pgSQL support callbacks
  have local installation OIDs. Logs are under
  `/var/tmp/pg-lisp-p12-proc-audit.UoHX7T/`.
  Full-signature routine DDL now groups native and stored candidates by
  their transaction-visible schema. Paired checks reproduce a moved
  native `abs(integer)` and a procedure with one OUT integer in public.
  Both qualified and search-path `DROP ROUTINE` report SQLSTATE 42725,
  and the native scalar remains callable after rolling back each error.
  The pre-fix Lisp server selected the pinned native routine and
  returned 2BP01. See `/var/tmp/pg-lisp-p12-routine-full-signature-probe.ierFDs/`.
  The moved native `aclexplode` fixture also checks the kind filter.
  Qualified `DROP PROCEDURE` drops only the stored procedure, while
  unqualified `DROP PROCEDURE` and qualified `DROP ROUTINE` report
  ambiguity. Exact catalog lookups confirm which signatures remain.
  Strict compilation, two focused Rove tests and the full paired binary
  wire suite passed. See `/var/tmp/pg-lisp-p12-routine-full-signature-kind-verified.AViy7p/`.
  A cl-mcp catalog audit checked all 987 native signatures admitted by
  the Lisp registry before relocation, in the private transaction and
  after a serialized catalog round trip. Exact signature and regprocedure
  lookup found each OID only in its visible schema, and reverse OID lookup
  reported the same schema.
  Unqualified full-signature lookup now follows the C routine catalog's
  input-type index order. Equal full signatures in adjacent candidates
  prefer the earlier search-path schema. Another same-arity overload
  between them can leave both candidates visible and make lookup ambiguous.
  The paired wire fixture checks the adjacent `aclexplode` and separated
  `abs` cases after native relocation. Strict compilation, two focused
  Rove tests and the full paired binary wire suite passed. See
  `/var/tmp/pg-lisp-p12-routine-full-signature-order-verified.Yt38JA/`.
  A C 20devel probe established the bootstrap replacement contract.
  A plain duplicate CREATE fails with 42723. A same-signature
  CREATE OR REPLACE FUNCTION publishes a SQL body at the native OID.
  Fresh calls and an existing view use the new single-expression SQL
  body through inlining. Previously planned generic calls in the fixture
  retain their original result. A multi-statement SQL body and a PL/pgSQL
  body change catalog metadata, while their calls still execute the
  compiled builtins through C's fixed-OID function manager.
  The probe also covers rollback, replacement before and after a schema
  move, namespace dependency tracking, rejected kind and return type
  changes, and the pinned DROP error. Lisp currently rejects replacement
  of a native signature. See
  `oracle.log`, `prepared-generation.log`, and `prepared-runtime.log`
  under `/var/tmp/pg-lisp-p12-native-replacement-oracle.DRg6vs/`.
  A second C probe distinguishes constant folding, inlining, and OID
  dispatch. After an IMMUTABLE replacement of `abs(integer)`, literal
  calls still produce the bootstrap result, including NULL, while the
  column calls inline the new body. A VOLATILE replacement inlines for
  both. The bootstrap SQL routine `bit_length(text)` accepts a
  multi-statement SQL body and then a PL/pgSQL body at OID 1811. A generic
  call inlined before replacement retains its old result, while a generic
  call prepared against the multi-statement body picks up the later
  PL/pgSQL implementation. See
  `/var/tmp/pg-lisp-p12-native-runtime-oracle.yhGUTc/`.
  The Lisp replacement path now validates the existing bootstrap kind,
  return type, and set-returning flag before deciding whether it can
  publish a replacement. Paired extended-wire cases reject changing
  an aggregate or window function into an ordinary function, an ordinary
  function into a procedure, and `abs(integer)` into a bigint-returning
  function. They verify that OID 1397 still invokes the original body
  after the rejected statements. Strict compilation and the full paired
  binary suite passed under `/var/tmp/pg-lisp-p12-native-replace-guards.bYbIyY/`.
  The catalog layer now reads a staged same-OID descriptor through exact
  signature lookup, OID lookup, full-signature scans and `pg_proc` without
  returning the bootstrap row twice. DROP keeps the pin by OID, and
  `pg_depend` emits the moved namespace once. The image validator requires
  the replacement signature and native namespace to agree, including
  when a move and replacement are staged together. Two Rove cases cover
  publication, savepoint restoration, and catalog-image round trips.
  Strict compilation and the full paired binary suite passed under
  `/var/tmp/pg-lisp-p12-native-replace-catalog.qWf3PI/`. SQL replacement
  remains gated while execution and plan binding are wired to the catalog.
  Fresh overload ranking suppresses the replaced bootstrap candidate by
  OID. Saved native view bindings resolve the same OID after a schema move
  and bind the staged definition. The catalog validator rejects an entry
  keyed under an alias of its native signature, including an alias staged
  alongside the correct key. Both focused Rove tests, strict compilation,
  and the full paired binary suite passed. See
  `/var/tmp/pg-lisp-p12-native-replace-binding.gjpbfr/`.
  Staged scalar replacements now use the existing simple SQL inlining
  rules. Fixed internal builtins retain compiled dispatch when their
  replacement cannot inline, and immutable calls with constant inputs
  keep the compiled result. Non-inlined stored bootstrap calls look up
  the current descriptor by OID. Rove exercises inline results on fresh
  and saved-view calls, the multi-statement fallback, and the immutable
  literal case for `abs(integer)`. Strict compilation and the full paired
  binary suite passed under `/var/tmp/pg-lisp-p12-native-replace-execution.zFv8Fu/`.
  `CREATE OR REPLACE` now publishes ordinary scalar native replacements
  at the original OID and preserves their owner. The paired SQL fixture
  covers saved views, moving a replacement and moving it back, a single
  namespace dependency, pinned DROP, transaction rollback, and the
  difference between non-inlined internal `abs(integer)` and SQL-native
  `bit_length(text)`. Strict compilation and the full paired binary
  wire suite passed under `/var/tmp/pg-lisp-p12-native-replace-sql.tkZY03/`.
  Native set-returning replacement now admits signatures with an
  executable iterator. The paired fixture checks SELECT and FROM for
  integer and bigint `generate_series` and record-valued `aclexplode`.
  Their catalog bodies change at the original OIDs and execution keeps
  the compiled iterator, including NULL handling and ordinality. Strict
  compilation and the full paired binary suite passed under
  `/var/tmp/pg-lisp-p12-native-set-replace.DkSt0K/`. Variadic native
  replacements remain gated.
  VARIADIC declarations now reach type, position, and native result
  validation. Paired checks cover non-array inputs, arguments after
  a variadic slot, `format`'s `any` signature in SQL and PL/pgSQL, and
  rejection of a changed OUT shape for the typed variadic signature
  of `pg_get_publication_tables`. Strict compilation and the full
  paired suite passed under `/var/tmp/pg-lisp-p12-variadic-declarations.jG788y/`.
  Stored call analysis now packs expanded positional operands into the
  declared array slot and passes an explicit VARIADIC array through
  with its original value and bounds. Rove checks order, NULL elements,
  NULL arrays, a zero lower bound, and the absence of an implicit empty
  array. Strict compilation and the full paired wire suite passed under
  `/var/tmp/pg-lisp-p12-variadic-packing.GFMxTK/`.
  Positional overload ranking now scores the expanded element types and
  uses the declared array type for explicit VARIADIC calls. Rove and C
  probes verify that a fixed overload wins an identical effective
  signature within its schema and that an earlier schema wins before
  this tie-breaker. Strict compilation and the full paired wire suite
  passed under `/var/tmp/pg-lisp-p12-variadic-ranking.KpTjKu/`.
  Stored SQL and PL/pgSQL functions with concrete typed variadic arrays
  are now executable. `pg_proc` publishes the element OID and mode `v`,
  and a variadic `RETURNS TABLE` signature retains its `t` field modes.
  Paired wire cases cover the fixed overload, expanded calls, explicit
  NULL and empty arrays, and a non-default lower bound. Strict compilation
  and the full paired suite passed under
  `/var/tmp/pg-lisp-p12-stored-variadic.KY5KQb/`.
  Native typed variadic replacement now suppresses the replaced bootstrap
  candidate before arity filtering. The paired fixture replaces
  `pg_get_publication_tables` at OID 6119, checks implicit and explicit
  array calls, then changes the declaration to ordinary `text[]`.
  Expanded calls disappear, the fixed overload at OID 6435 remains
  visible, and the compiled iterator still raises the missing-publication
  diagnostic. Strict compilation and the full paired wire suite passed
  under `/var/tmp/pg-lisp-p12-native-variadic.A4A4IA/`.
  Newly saved positional view calls retain their canonical array syntax,
  including the packed tail of an expanded variadic call. Paired checks
  switch a stored signature from variadic to ordinary and back, and
  change the native publication signature to ordinary after saving a view
  with an expanded call. Strict compilation and the full paired wire
  suite passed under `/var/tmp/pg-lisp-p12-view-variadic.gHz4gY/`.
  Older views with a saved native signature recover implicit packing
  from the bootstrap descriptor when its replacement takes an ordinary
  array. The decoder uses the original binding as evidence and leaves
  explicit arrays intact. A focused Rove round trip loaded the legacy
  syntax with two text operands and resolved one packed array at OID
  6119. Strict compilation and the full paired wire suite passed under
  `/var/tmp/pg-lisp-p12-legacy-view-variadic.AzM5Cg/`.
  Older stored-routine view bindings recover the array when positional
  arity or the resolved final operand type distinguishes an expanded
  tail from an array argument. Unknown literals and named calls can
  remain ambiguous because those bindings do not save declaration mode.
  Three focused Rove checks passed, including a serialized legacy view
  round trip that preserves a zero array lower bound. Strict compilation
  and the full paired wire suite passed under
  `/var/tmp/pg-lisp-p12-legacy-stored-view-variadic.XYKKfA/`.
  Typed variadic procedures use the shared argument packer for CALL.
  A variadic input is the final formal slot even when OUT parameters
  precede it. Static PL/pgSQL CALL copies results only to OUT and INOUT
  destinations. The paired fixture covers expanded arguments, explicit
  NULL and nondefault array bounds, and a nested PL/pgSQL CALL. Strict
  compilation and the full paired wire suite passed under
  `/var/tmp/pg-lisp-p12-typed-variadic-procedure-final.usIqKl/`.
  Explicit VARIADIC lookup retains the array signature when a native
  overload exists. The paired fixture calls the stored `abs(int[])`
  procedure with an explicit array while native `abs(integer)` is visible.
  Strict compilation and the full paired wire suite passed under
  `/var/tmp/pg-lisp-p12-typed-variadic-overloads.QkB9ww/`.
  CALL checks the original operand count before packing the variadic
  tail and after analyzing operands. Paired checks accept 100 operands,
  reject 101 with 54023, and retain an undefined-column error in an
  oversized call. Logs are under `/var/tmp/pg-lisp-p12-call-arity.2cTNVz/`.
  A misplaced named VARIADIC operand reports the attempted procedure
  signature and the placement hint before checking the selected routine
  kind. The paired wire suite passed under
  `/var/tmp/pg-lisp-p12-named-variadic-placement.BwKLHX/`.
  Named CALL reports the missing-VARIADIC hint if the argument names
  and defaults fit a variadic declaration and no ordinary named layout
  survives. CALL also uses the shared native namespace lookup. The
  paired suite checks that a moved function produces 42809 from its
  current schema and 42883 from its former schema. Strict compilation
  and the full paired wire suite passed under
  `/var/tmp/pg-lisp-p12-call-native-relocation.XOljDJ/`.
  ALTER carries the catalog OID from lookup into native schema staging,
  because catalog-only routines can share a generic executable
  descriptor. Paired checks move `eqsel` at OID 101, resolve its exact
  signature in the new schema, and roll back the move. Strict
  compilation and the full paired wire suite passed under
  `/var/tmp/pg-lisp-p12-alter-native-catalog-oid.WYXnjU/`.
  SQL function declarations now admit OUT and INOUT modes, and composite
  expansion reads the selected callable's result fields. The paired
  fixture checks a named OUT record and its catalog declaration. It also
  checks that replacing the compiled `pg_control_checkpoint()` without
  its OUT shape fails with 42P13, while a matching SQL declaration keeps
  OID 3442 and the compiled result. Strict compilation and the full
  paired suite passed under `/var/tmp/pg-lisp-p12-native-record-replace.9NAILm/`.
  PL/pgSQL functions also return OUT and INOUT parameter values through
  their declaration-order frame. Paired checks cover scalar fallthrough,
  a record returned by bare RETURN, SETOF record with RETURN NEXT, NULL
  output, and rejection of RETURN with an expression. Strict compilation
  and the full paired binary suite passed under
  `/var/tmp/pg-lisp-p12-plpgsql-out.cqytn6/`.
  Direct prepared SELECT calls retain the native OID selected at Parse
  and resolve its current definition at the first successful Bind. In
  paired wire checks, a statement first bound before replacement kept
  its original result, a delayed first Bind saw the replacement, and an
  inlined replacement survived later DDL. A non-inlined prepared call
  to the SQL-native `bit_length(text)` used the current same-OID body.
  Strict compilation and the full paired binary suite passed under
  `/var/tmp/pg-lisp-p12-native-prepared-replace.b0m9v5/`.
  Prepared SELECTs through saved views also keep the bootstrap binding
  chosen at their first successful Bind. The paired fixture checks views
  created before and after the first replacement, a delayed first Bind,
  and repeat Bind after a second replacement and schema move. A fresh
  query against the same view resolves the current definition. Strict
  compilation and the full paired binary suite passed under
  `/var/tmp/pg-lisp-p12-native-prepared-view.PpSh44/`.
  A two-session probe verified that replacement and the schema move
  stayed private until commit. After immediate restart, the saved view,
  the moved signature at OID 1397, and its single public namespace
  dependency were recovered. Logs are under
  `/var/tmp/pg-lisp-p12-native-replace-recovery.viA8PG/`.
  When no routine candidate is visible, explicit-schema scalar and FROM
  calls now share argument analysis and distinguish a missing schema
  from a missing signature.
  The paired checks cover operand and FILTER error order, named
  arguments, and inferred and explicit parameter types. Missing
  signatures retain the argument types seen before FILTER.
  Logs are under `/var/tmp/pg-lisp-p12-qualified-lookup-verified.NC1G3u/`.
  Scalar lookup also retains those types when FILTER infers the type
  of a parameter shared with an operand. The paired Parse fixture
  checks native scalar, named, and variadic signatures, and reports
  ambiguity before functional-cast selection. A selected functional
  cast rejects FILTER before coercing an invalid literal. Strict
  compilation and the full paired binary wire suite passed. See
  `/var/tmp/pg-lisp-p12-scalar-filter-verified.A2mClh/`.
  Variadic-any scalar lookup now rejects FILTER before checking whether
  an explicitly variadic operand is an array. The paired fixture checks
  inferred and explicit Boolean OIDs and verifies that a call without
  FILTER still rejects a non-array operand. Qualified `pg_catalog.lower`
  and `pg_catalog.format` retain their schema in the missing-signature
  diagnostic. Strict compilation and the full paired binary wire suite
  passed under `/var/tmp/pg-lisp-p12-variadic-filter-verified.GFCdvS/`.
  Native aggregates and positional calls with competing stored overloads
  transform FILTER before resolving the signature or aggregate ORDER BY.
  A qualified stored scalar candidate is selected from the argument types
  seen before FILTER, then rejects the aggregate decoration. Paired checks
  cover the same aggregate name with and without a stored overload and
  preserve distinct unknown-parameter errors for count and array_agg.
  Strict compilation, the full paired wire suite, and four focused Rove
  cases passed. Logs are under
  `/var/tmp/pg-lisp-p12-aggregate-filter-final.RLEKE0/`.
  The follow-up applies the same FILTER ordering to windowed aggregate
  signatures and retains an untyped input wrapped in COLLATE. A stored
  scalar selected for an aggregate spelling rejects FILTER, DISTINCT or
  aggregate ORDER BY before coercing arguments. Routine kind is checked
  before those decorations, and a missing collation is reported before
  FILTER. Paired checks are under
  `/var/tmp/pg-lisp-p12-window-filter-verified.nuRbp3/`.
  Grouped aggregates and window calls now check their analyzed
  arguments for nested windows after FILTER and signature resolution.
  A missing named window is still reported before the outer FILTER,
  while an invalid key in an inline window specification is deferred.
  Paired Parse tests compare primary messages for both cases and for
  invalid FILTER predicates, invalid signatures and valid calls with
  illegal nesting. Strict compilation, focused Rove checks, 325
  paired window cases and the full binary wire suite passed. Logs are
  under `/var/tmp/pg-lisp-p12-nested-window-verified.MPKC4D/` for the
  strict build and `/var/tmp/pg-lisp-p12-nested-window-final.cURwZg/`
  for the final paired run.
  Follow-up Parse checks cover a window in aggregate ORDER BY with
  and without a failing FILTER. Both passed against C. Logs are under
  `/var/tmp/pg-lisp-p12-window-sort-probe.fwMFNP/`.
  Calls to single-input aggregates with the wrong number of operands
  now analyze their inputs before reporting the missing signature,
  even without FILTER. Paired Parse checks confirm the unknown-column
  error takes precedence and an explicit schema is retained in the
  missing-signature message. Strict compilation and the full binary
  wire suite passed. Logs are under
  `/var/tmp/pg-lisp-p12-window-arity-verified.jarfAZ/`.
  A paired Parse probe also matched the wrong-arity and FILTER
  diagnostics for LEAD, NTH_VALUE and ROW_NUMBER. Explicit WITHIN GROUP
  remains a gap. For SUM, C analyzes the sort expression and includes
  its type in routine lookup. C resolves COUNT(*) before rejecting the
  decoration on a non-ordered-set aggregate. The initial paired
  results are under `/var/tmp/pg-lisp-p12-routine-edge-probe.oAL39a/`.
  The grammar now recognizes the clause and reports its conflicts
  with an in-call ORDER BY, DISTINCT or VARIADIC. Well-formed
  clauses still report 0A000 pending routine lookup and execution.
  Strict compilation and the full paired binary wire suite passed
  with all three grammar conflicts. See
  `/var/tmp/pg-lisp-p12-within-group-grammar.mw8O2c/`.
  The parser checks those conflicts after reading the complete function
  suffix. Malformed FILTER and OVER clauses report the same primary
  syntax errors as C even when the call also has a DISTINCT conflict.
  The paired binary suite passed again. See
  `/var/tmp/pg-lisp-p12-within-group-precedence.DtkRnr/`.
  The parser retains the sort expressions and reports conflicts at
  WITHIN. The analyzer checks direct arguments, sort expressions and
  FILTER in that order. Paired Parse cases cover position, FROM syntax,
  a missing sort operand with FILTER or OVER, and an invalid FILTER
  after a valid sort operand. Strict compilation and the full paired
  binary wire suite passed. See
  `/var/tmp/pg-lisp-p12-within-group-inputs.o9gz0F/`.
  The shared callable ranking now selects ordinary, stored, window and
  ordered-set signatures from the combined direct and sort operands.
  Paired checks cover missing signatures, a selected procedure, an
  ordinary aggregate or scalar rejecting the clause, a window-only
  routine, and an ordered-set aggregate rejecting OVER. The ordered-set
  signatures are currently used for lookup. Catalog publication and
  execution remain open. The strict build and
  full paired binary suite passed. See
  `/var/tmp/pg-lisp-p12-within-group-lookup.WToXVd/`.
  The selected signature is checked against the direct-argument split.
  Hypothetical aggregates require one direct operand per sort operand
  and check each pair for a common type. Paired checks compare the
  count diagnostics and hints and the incompatible-type message.
  The full paired binary suite passed. See
  `/var/tmp/pg-lisp-p12-within-group-validation.9QgJ1e/`.
  An explicit-schema lookup with no visible name now omits the cast
  hint. The paired fixture checks SQLSTATE, message, detail and hint
  for absent names, bad signatures and misplaced ORDER BY.
  Positional MODE and percentile calls resolve the signature before
  reporting a missing WITHIN GROUP clause, including calls with OVER.
  The paired checks cover a qualified call, a wrong arity, and a
  stored scalar overload winning the lookup. The full fixture passed.
  See `/var/tmp/pg-lisp-p13-ordered-set-required.LuJ3ZF/`.
  Native-only scalar calls now use the same type ranking as calls
  with stored candidates. Ranking tracks the strongest candidates
  in one pass and refines unknown input types when the strongest
  score ties. The paired wire fixture checks that a bare database
  size literal selects the name overload with or without a stored
  integer overload. It also checks ambiguity for two unknown
  `pg_get_viewdef` inputs and resolution when the second input is
  typed boolean.
  Five alternating REPL pairs per case compared the old and shared
  resolution paths over 30,000 calls. Six typed inputs chose the
  same descriptor. Median resolver CPU fell 6–16% for overloaded
  octet_length, substr, and bit_length, with 17–51% less allocation.
  The single-descriptor pg_typeof and lower cases fell 67–79% and
  allocated no bytes. Strict compilation, focused native binding
  tests, the transactional catalog suite, and paired extended
  protocol and SQL comparisons passed.
  Callable ranking and the type catalog now share the PostgreSQL
  category and preference flags. Paired checks infer bit varying
  for an unknown argument competing between bit and bit varying,
  preserve the exact fixed-bit match, and choose oid for a
  smallint input competing between integer and oid.
  Named aggregate calls rank native catalog signatures with stored
  scalar overloads in caller argument order. The paired string_agg
  regression checks both search-path orders and explicit qualification.
  When native wins an ordinary call it reports 0A000. A named window
  call places the arguments in their formal slots, infers the delimiter
  parameter as text, and produces the same result as C. A winning
  scalar with OVER reports 42809.
  Saved window views retain the caller's named-argument order in
  pg_get_viewdef. The paired fixture reverses the search path and
  executes both the view and its deparsed SQL. An immediate restart
  preserves the same binding and replay result.
  Grouped aggregates and window calls now retain their native catalog
  OIDs in saved call syntax. The codec preserves the OID without
  adding a user-routine dependency. View and atomic SQL deparsing
  use the shared overload ranking to qualify calls shadowed by a
  stored overload, including zero-argument count and ranking calls.
  Noncompeting overloads leave exact integer SUM and reordered,
  named STRING_AGG calls unqualified.
  The codec test checks six canonical OIDs, including both ARRAY_AGG
  variants. Paired restart checks execute and replay the saved view
  definitions, atomic bodies with and without FROM, and a SQL
  RETURN expression containing COUNT. The transactional catalog
  suite and paired defaults, checks and aggregates suite passed.
  The shared callable diagnostic keeps argument names in caller order,
  uncoerced argument types, and explicit schema qualification. Paired
  extended-protocol checks compare the primary error text for invalid
  native aggregate signatures and missing or ambiguous stored overloads.
  Named aggregate operands are analyzed before FILTER, and FILTER before
  overload lookup. Paired checks cover invalid operands, invalid filters
  on valid and missing signatures, and text delimiter plus Boolean filter
  inference in a prepared binary window call.
  The paired wire suite verifies C PostgreSQL's 100-argument limit for
  routine identity input. A 100-argument signature resolves, while a
  101-argument signature raises 54023 on cast and yields NULL through
  `to_regprocedure`. CREATE FUNCTION and CREATE OR REPLACE FUNCTION share
  the limit and reject 101 inputs with 54023. The 100-argument function
  remains callable after both failed commands.
  The paired extended-protocol suite also checks the limit at scalar,
  FROM, aggregate and window call sites. Input and FILTER errors take
  precedence over the arity check, and named-argument validation follows
  it. GREATEST and COALESCE retain support for longer expression lists.
  The shared native scalar analyzer retains the complete selected input
  signature, including arguments filled by defaults. Older stored
  expressions can match a newly bound expression when their legacy
  dispatch selects the same signature. The paired wire suite verifies that
  expression indexes admit the immutable `timezone(text, timestamp)`
  overload and reject the stable `timezone(text, timetz)` overload with
  SQLSTATE 42P17. Views now retain an exact native signature when
  their analyzed call has one, including zero-argument signatures.
  Reanalysis selects only the saved overload and its projections for
  omitted defaults. Older views retain the existing native lookup.
  The catalog codec round-trips the binding without adding a user
  routine dependency. Saved sequence references retain their
  relation identity when matched against the regclass signature.
  The paired wire suite expands and deparses a view whose native
  `pg_database_size(name)` competes with a stored integer overload.
  The view also keeps `pg_catalog.set_masklen(inet,integer)` when a stored
  routine with the same signature shadows it for new calls. The paired
  fixture executes the saved view and its deparsed definition.
  It also checks that deparsing an omitted `jsonb_set` default keeps
  the call native under a search path with a full-arity shadow.
  Extended Parse now records the same exact native scalar binding,
  and Bind reuses it when the prepared statement's dependencies and
  search path still admit the saved analysis. The paired wire suite
  separates Parse from Bind for the competing `pg_database_size`
  overloads and verifies the binary Boolean result. The preceding
  saved image accepted Parse and returned SQLSTATE 42725 at Bind.
  The specialized scalar analyzers for `format`, JSON constructors,
  and the threshold-array form of `width_bucket` also retain the
  selected catalog signatures. Paired views exercise explicit
  VARIADIC calls, zero-argument JSON construction, and threshold arrays.
  Native set-returning calls now keep the selected signature and
  use the same runtime lookup as scalar calls. The paired fixture
  expands and deparses a saved native `unnest` view after a stored
  integer-array overload takes precedence for fresh calls. Older
  executable calls still use the existing arity and input-type fallback.
  Column-default folding now reads strictness from the chosen native
  descriptor. PL/pgSQL snapshot admission and expression-index
  validation share exact native volatility lookup and retain
  conservative family lookup for older saved calls. The paired wire
  fixture verifies both strict and non-strict `array_to_string` defaults.
  Native procedure metadata has shared OID and ordered name indexes.
  Exact signature lookup, named arguments, visibility, regprocedure
  resolution, and routine DROP use those indexes. Rove checks all
  metadata entries for unique identities and the original overload order.
  Exact regprocedure input can return a matching native signature
  before enumerating stored routines when pg_catalog is first. The
  comparison uses catalog type OIDs so aliases retain their meaning.
  The paired wire fixture checks the same-signature public shadow with
  both search path orders and with explicit qualification.
  In a saved-image run over 20,000 row-dependent lookups, with 160
  unrelated stored routines the native-first and stored-first paths
  resolved the same builtin and took 51.21 and 82.56 ms of Lisp CPU.
  Allocation was 21.87 and 30.65 MiB, and the SUM holdout was about
  5.08 ms at both catalog sizes. Native-first C CPU was 8.56 ms
  and peak RSS was 21.23 MiB against 105.76 MiB for Lisp.
  Exact regprocedure lookups now probe the transaction-visible signature
  key in each schema. The shared OID for `:any` and `:variadic-any`
  retains catalog-OID matching. The paired test checks a staged drop,
  a staged zero-argument create, and restoration after rollback.
  In a saved-image A/B with 160 unrelated routines, the stored-first
  case used 47.66 vs. 84.85 ms CPU and 21.84 vs. 30.66 MiB allocation
  for 20,000 calls. The integer SUM holdout was within 1% in CPU.
  The new stored-first lookup was 5.46× C CPU and peaked at 106.35 MiB
  vs. 21.09 MiB for C in that workload.
  Routine visibility and regprocedure rendering now share OID identity
  and exact search-path resolution. Known native OIDs are resolved
  without scanning stored routines. The paired fixture checks native
  and stored visibility, rendered qualification, and disappearance of
  the same stored OID during a staged drop.
  `sql-routine-by-oid` now exposes one catalog lookup for native and
  transaction-visible stored descriptors. Signature, argument and result
  display use it. It returns native catalog metadata alongside the native
  descriptor. Stored descriptors retain their existing signature and
  generation. A focused Rove check covers committed, staged replacement
  and staged drop lookup plus the canonical native signature.
  Exact `regprocedure` lookup and signature-qualified `DROP FUNCTION`
  share a schema-ordered descriptor and OID lookup. The paired fixture
  checks that the current search path selects the stored shadow for DROP,
  that a private drop exposes the native routine until rollback, and that
  exact native targets including `pg_typeof("any")` remain pinned.
  Name-only `regproc` lookup and routine DDL now walk the same visible
  descriptors in search-path order and deduplicate by catalog input
  type OIDs. The paired wire regression covers a transaction-local
  shadow of `pg_backend_pid()`, an ambiguous second overload, and
  native lookup after dropping the shadow without spelling its signature.
  Focused Rove checks cover replacement and staged tombstones.
  `DROP ROUTINE` now uses the same staged removal as `DROP FUNCTION`
  for supported stored functions. It retains its own command tag and
  ambiguity diagnostic. Paired checks cover prepared Execute, search-path
  shadows, pinned native routines, read-only transactions, missing names
  and schemas, `IF EXISTS`, and rollback of a dependency cascade.
  `DROP FUNCTION` and `DROP ROUTINE IF EXISTS` preserve admitted
  signature spelling for missing-object notices, including SQL type
  aliases, explicit catalog names, array suffixes, named inputs, and
  database-qualified names. The parser stores notice spelling separately
  from lookup signatures. Paired simple and extended wire checks cover
  SQLSTATE 00000, quoted missing schemas, command tags, and exclusion of
  OUT-only arguments. A multi-target DROP checks that notices retain
  their own signatures when a different target is successfully removed.
  Unresolved argument types now survive parsing for `IF EXISTS` and
  produce a missing-type or missing-schema notice at DROP execution.
  Paired checks cover array type names, qualified missing types, named
  inputs, unresolved OUT-only arguments, and mixed present and missing
  targets. The first input lookup failure controls the diagnostic.
  Later cross-database references and invalid varchar typmods do not
  override an earlier missing-type notice. Malformed argument syntax
  and invalid FLOAT grammar precision still raise errors.
  Required DROP shares the signature reader and reports argument lookup
  failures before resolving the routine schema. Paired checks cover
  42704 for missing argument types, 3F000 for missing schemas, and
  42883 for typed and name-only function lookups. Type names outside
  the Lisp catalog's admitted type set can still differ from C.
  Routine removal now checks the actor's catalog role attributes.
  An alternate superuser reaches the pinned-object check for a native
  routine while an ordinary role receives the ownership error. Native
  aggregates reject `DROP FUNCTION` with 42809 and the `DROP AGGREGATE`
  hint. `DROP ROUTINE` proceeds through ownership and dependency checks.
  The paired wire checks and direct catalog role tests passed. General
  inherited ownership through role memberships remains open.
  Routine CREATE, ALTER, COMMENT and DROP now participate in named
  savepoints. The savepoint retains a private name-overlay checkpoint
  and restores the original descriptors and DDL admission flags.
  Paired tests cover prepared calls across replacement and nested
  rollback, repeated rollback to one checkpoint, duplicate DDL error
  recovery, cascade rollback, and commit after release. An immediate
  restart recovered the released routine and discarded the rolled-back
  routine. Routine cascades retain provisional relation forks until
  final commit, so nested rollback can restore their descriptors and
  storage. Rollback releases relation gates acquired after the target
  savepoint after withdrawing its reader and writer registrations.
  The paired wire regression waits for an index build to enter a lock
  wait, then verifies it proceeds after rollback while the original
  transaction remains open. That fixture also reads a restored provisional
  expression index before commit and checks removal of a second provisional
  index and its routine. Lisp restart probes verified the retained index
  remains usable and a discarded provisional fork never reaches disk.
  A competing routine replacement made the cascade commit fail with
  40001 without publishing the index or leaving its savepoint restorable.
  Routine identity casts and soft lookup functions accept a
  database.schema.name prefix for the current database. An explicit
  different database reports 0A000, and a fourth name component
  reports 42601. The paired fixture checks quoted stored names,
  binary results, and errors across repeated Binds.
  Routine identity signatures also accept current-database-qualified
  argument types. The paired fixture covers a quoted database, a
  catalog pseudo-type, typmods and array suffixes, and hard errors
  for cross-database and overqualified type names.
  Casts, routine declarations, and `to_regtype` share validation of
  the database qualifier. Paired checks cover database-qualified
  function parameters and returns, ordinary casts, and soft lookups
  for missing types while retaining hard qualification errors.
  Function creation, drop, scalar calls, and FROM calls also accept
  current-database qualification. The parser normalizes the database
  component to the existing schema-qualified binding. Paired checks
  exercise quoted stored names, a native set-returning function and
  hard errors for foreign databases and overqualified calls.
  Published stored routines now have a derived OID index. Routine DDL
  prepares it with the updated signature map before WAL publication,
  and catalog decode reconstructs it from the saved routines. OID
  lookup checks staged entries before the committed index and honors
  staged tombstones. The paired wire suite checks same-OID replacement
  and retirement of the old OID after drop and recreate.
  A saved-image A/B measured 20,000 row-dependent
  `pg_get_function_arguments` calls with the stored target created
  after 160 unrelated routines. Stored and native OID CPU fell from
  35.37 and 31.92 ms to 25.21 and 21.90 ms. Allocation fell from
  4.47 and 3.84 MiB to 3.53 and 2.94 MiB. The integer SUM holdout
  was within 1% at that catalog size. The stored lookup still took
  6.41× C CPU and peaked at 106.60 MiB against 24.53 MiB for C.
  Routine declaration helpers now resolve known native OIDs before
  consulting the stored catalog. Zero- and one-input declarations
  without defaults, OUT fields, or typed VARIADIC use a direct renderer.
  In a subsequent saved-image A/B at 160 unrelated routines, stored
  and native argument rendering took 21.56 and 18.79 ms instead of
  24.71 and 22.34 ms. Allocation fell from 3.53 and 2.94 MiB to 2.94
  and 1.72 MiB. The SUM holdout moved by 2.2% and the stored case
  still used 5.54× C CPU and peaked at 107.09 MiB against 24.32 MiB.
  The native OID registry now retains the resolved descriptor alongside
  each catalog entry. pg_proc projection, regprocedure resolution and
  routine DROP use the same admitted entries. Rove checks all
  descriptor and metadata pairs against the catalog resolver.
  With 160 unrelated stored routines, native argument introspection
  took 8.19 vs. 18.74 ms CPU for 20,000 calls. C took 2.96 ms, so the
  new native path used 2.77× C CPU. Native allocation stayed at
  1.69 MiB. The stored case moved by 2.1%, the integer SUM holdout
  was flat, and Lisp peak RSS was 108.12 MiB vs. 24.51 MiB for C.
  Catalog identifier rendering now uses an indexed keyword set with
  the same quoting rules. In the 160-routine argument introspection
  workload, stored CPU fell from 24.18 to 10.74 ms over 20,000 calls
  (2.61× C). Native CPU stayed at 8.26 ms, or 2.78× C. Allocation
  was flat, the SUM holdout moved by 6.1%, and Lisp peak RSS was
  107.67 MiB against 24.79 MiB for C.
  The paired cursor and extended-portal review found a routine lifetime
  gap. After a peer replaces a routine between DECLARE or Bind and first
  execution, C can still use the old definition while Lisp uses the
  replacement. An explicit intervening SELECT from the source table
  distinguishes the C behaviors: inlined single-expression SQL keeps
  its original body, while multi-statement SQL and PL/pgSQL use the
  replacement on the next FETCH. A new SELECT uses the replacement in
  all three cases. Without the intervening relation read, raw protocol
  tests also saw the older body for multi-statement SQL and PL/pgSQL
  across suspended Executes, including after a peer drop and recreate.
  SELECT portal plans now retain the descriptor for eligible source-free
  scalar SQL calls. Query analysis and descriptor capture share the catalog
  writer lock. The paired cursor fixture verifies replacement both before
  first FETCH and between fetches, including a relation open before the
  second FETCH. Paired coverage includes a correlated subquery and a
  scalar SQL function in a LATERAL FROM item. The same fixture verifies that multi-statement SQL and
  PL/pgSQL refresh after a relation open and that a fresh query sees the
  replacement. Runtime calls in SELECT portals now use the backend's
  accepted routine catalog until a relation invalidation boundary.
  The checked-in paired wire fixture verifies that warmed multi-statement SQL and PL/pgSQL
  keep their bodies across suspended Executes without such a boundary,
  even after a peer drop and recreate. After acceptance, a running portal
  reports the same XX000 missing-function cache error for the old OID
  as C. The transaction end releases the
  observed catalog. The cold SQL and PL/pgSQL fixtures cover a replacement
  before the first invocation. The first Execute uses the admitted body,
  and the next sees the latest published definition. A cold invocation
  with no pending replacement did not trigger that refresh in the
  paired probes. Nested execution now analyzes overloads against the
  same accepted catalog it uses for calls. The paired fixture resolves
  a nested SQL or PL/pgSQL routine on first execution, then verifies
  that an unobserved drop and recreation preserves the accepted OID.
  Cursor plans now retain descriptors when a repeated argument is a cheap
  immutable expression in the simple-expression subset. Paired checks
  distinguish repeated `id + 1` from an argument with `nextval()`.
  The former keeps the admitted body after a peer replacement and
  relation open. The latter uses the replacement and advances the
  sequence once per fetched row. The full catalog-invalidation fixture
  passed on both engines. Paired boundary cases confirm descriptor
  retention at ten repeated operators and runtime replacement at eleven.
  Integer-width casts also qualify when their operands are cheap.
  The paired fixture confirms descriptor retention for
  `(id::bigint + 1)::integer`, with casts charged against the same budget.
  Simple SQL routine bodies can also compile integer-width casts. Paired
  coverage checks cursor descriptor retention across replacement,
  NULL propagation, and SQLSTATE 22003 when a narrowing cast overflows.
  Simple bodies also compile integer unary minus through the ordinary
  negation evaluator. The paired fixture confirms descriptor retention
  and SQLSTATE 22003 when negating the minimum int4 value.
  Simple bodies also compile integer unary plus as the operand evaluator,
  preserving NULL and signed values. The paired catalog fixture passed
  with unary plus in the captured body. The cursor plan now records
  unused argument slots for admitted non-STRICT routines, preserving
  parameter positions while skipping evaluation. Paired checks show
  SQLSTATE 55000 from currval after two fetches that omit the volatile
  argument. A STRICT holdout evaluates the argument on both fetches
  and observes the replacement after opening another relation.
  Simple and extended SELECT also skip the unused volatile argument.
  Before discarding an argument, planning now uses the existing
  literal-expression folder to preserve constant errors without
  invoking volatile work. Paired checks cover SQLSTATE 22012 for a
  wholly constant argument and constant subtrees beside a column or
  volatile call. The same fixture verifies that a discarded row-dependent
  division and an unreachable CASE branch do not raise an error.
  Prepared binary calls also preserve signature slot order when named
  arguments are reordered. The paired fixture checks repeated binds
  and confirms that an omitted `nextval()` default is skipped when
  its parameter is unused by the admitted body.
  Broader inline eligibility and other cold
  name lookup patterns remain open. A suspended
  runtime call consults its exact transaction-local routine entry before
  the accepted committed map. The paired wire fixture verifies that a
  local replacement is visible on the next Execute and rolls back.
  Persistent views and routine defaults record the identities of existing
  stored routines named by regproc and regprocedure literals. Paired checks
  cover literal execution, replacement, 2BP01 on a restricted drop, and
  removal of both dependents under CASCADE.
   The native to_regproc and to_regprocedure routines share ordinary
   routine identity resolution, including quoted names and search path.
   Paired wire checks cover canonical OIDs, inferred text parameters,
   binary OID results, native and stored overloads, and SQL NULL on
   ambiguous, missing or malformed routine identities.
   The paired fixture also distinguishes the result type OIDs in
   RowDescription from the routine OIDs in binary DataRow values.
   The regprocedure parser checks signature framing before resolving
   argument types. Paired checks distinguish soft failures for missing
   delimiters and empty argument positions from hard 42601 errors
   inside complete argument types. Unknown generic type names also
   get a syntax check before the lookup error is softened.
  Aggregate, CTE, window and joined DML planning now classify bound stored
  calls by routine identity and conservatively allow for a change in
  volatility after replacement.
  The wire fixture checks qualification, different arities, and a stored
  exact type match among unqualified calls that share a builtin's name.
  Ordinary positional calls rank both kinds of signatures together and hide
  matching signatures in later search-path schemas, including positional
  `random` overloads. `DROP FUNCTION` resolves catalogued native signatures
  alongside stored signatures, rejects pinned targets, and honors shadowing
  and ambiguity with or without a supplied signature. The paired wire fixture
  checks both search-path orders and multiple-target error precedence.
  Explicit DROP signatures also resolve catalog pseudotypes by OID, including
  the scalar and variadic uses of `"any"` and the polymorphic `anyarray`.
  DROP accepts mode markers before or after a parameter name, includes IN,
  INOUT and VARIADIC types in the lookup, and omits OUT types. CREATE still
  admits only IN parameters for stored SQL functions.
  Bare positional parameters can be inferred from the winning signature. The wire fixture
  checks ParameterDescription for inferred text, varchar, and double
  precision, including PostgreSQL's preference for the string category and
  preferred types. When those rules leave a tie, resolution can assume a
  common known input type if that yields a unique match. The wire fixture
  checks this fallback with a literal and an inferred integer parameter.
  Extended Parse records selected native and stored routines by raw call
  site. Bind and Describe keep their choices across unrelated overload
  additions, and repeat resolution after a change to the selected routine,
  search path or a referenced user relation. The paired fixture checks
  scalar SELECT, CTE, DML RETURNING, a declared cursor and result metadata.
  An index on a view's base table invalidates the binding of a prepared
  statement that reads through the view.
  Record expansion retains the original call site's binding for every field.
  A fresh local client matrix passed all 65 cases after the change.
  Named calls can bind stored signatures when the native overloads expose
  no named parameters. Stored-only calls use the same type ranking as
  mixed positional calls, with named inputs projected into caller order.
  The paired wire test covers qualified calls, argument reordering,
  defaults, preferred input types, and inferred protocol parameters in
  named arguments. Calls with names that match no known signature report
  42883 after argument analysis. The client matrix checks a native
  routine without names, a missing routine, and duplicate names (42601).
  Native routines with registered argument names and
  bounded `random` overloads enter the same named-call ranking. Paired
  tests cover both sides winning, omitted native defaults, reordering,
  and search-path precedence. Native random also checks that a named
  VARIADIC input maps to the final slot, with paired positive and negative
  checks. Ambiguous untyped bounds report 42725 before the placement
  check. With named VARIADIC on a final fixed input, stored and native
  signatures rank together before the slot check. The prepared fixture
  checks both search-path orders and an explicitly qualified stored call.
  When the first matching signature maps the final argument to an earlier
  slot, both engines reject it with 42883 even if a later signature fits.
   Native routines with registered named parameters also compete for
   positional calls. The paired pg_promote fixture checks projected
   defaults, an exact signature, and both search-path orders.
   The native pg_promote signature now exposes OID 3436 and both defaults.
   The named-parameter binder supplies its projected candidates once, so
   the catalog defaults do not add a second candidate for the same routine.
   The catalog also exposes the native pg_reload_conf and
   pg_drop_replication_slot signatures. Paired checks verify exact OIDs
   and search-path precedence for a stored slot-drop overload, using
   a NULL input to avoid changing replication state.
     The replica identity lookup now exposes its native regclass signature
     and result, OID 6120, and cost. The paired wire fixture checks inferred
     regclass input and binary output, the subscriber's primary-index
     query, and PostgreSQL's diagnostics for an index or missing relation.
     The lookup covers default replica identity. Explicit replica identity
     modes require catalog state and ALTER TABLE support.
     Views retain regclass literals resolved from strings and register dependencies
     on existing tables, indexes, and sequences. A paired test checks
     explicit and inferred literals while a stored overload shadows the
     native routine, including execution of the deparsed view definition.
     It verifies restricted table drops and cascading
     table and sequence drops. An immediate restart verified both
     checkpointed views and an index-literal view recovered from WAL.
     The stored expression walker also recognizes sequences named by
     regclass constants in routine and column defaults. Paired checks
     verify 2BP01 on a restricted drop and cascades that remove the
     routine and clear the column default. The transactional fixture
     checks a concurrent default published after a sequence drop was
     staged. The drop fails with 40001 and the committed default still
     resolves to the original sequence.
     Typed nextval defaults defer opening the sequence OID until evaluation.
     Paired checks cover quoted and unquoted missing OIDs, an insert that
     supplies its own value, and the exact XX000 error when DEFAULT runs.
     Both forms retained that behavior after immediate restart. Existing
     non-sequence relations named by regclass constants in stored defaults
     now retain their bound relation OIDs. Paired checks verify 2BP01
     for restricted table, index and view drops with a dependent routine
     in standalone statements and explicit transactions. The fixture
     also checks a nested regclass cast in a column default.
     CASCADE drops the dependent routine and clears the column default
     in the same catalog transaction. Paired checks cover table, index
     and view targets, including rollback of the cascade. Commit rechecks surviving
     expressions against displaced relation OIDs. A two-session test
     stages a table drop, publishes a new routine default from the
     second session, and verifies that the drop aborts with 40001.
     The inverse race also fails with 40001. A staged routine default
     cannot publish after a second session drops the referenced table.
     Both validations use the bound OID in the prepared catalog image.
     The transactional fixture also verifies that a cascade aborts
     if another session publishes a default that calls a routine in
     the drop set. Retrying includes the new dependency. Immediate
     restart preserves the restricted-drop dependency before CASCADE
     and the cleared column default and dropped routine afterward.
     Cascades that remove stored expressions or routines are gated
     during logical capture and replay.
     DROP INDEX CONCURRENTLY checks stored defaults before making the
     index invisible. The paired fixture confirms that rejection leaves
     the index valid, ready and live.
   The physical and logical slot creation functions and slot advance
   expose their native record signatures. The catalog derives OUT
   columns from the execution record fields. Paired checks verify
   input and output types, modes, names, defaults, and argument display.
   The same row projection exposes pg_stat_get_wal_receiver and
   pg_control_checkpoint. Paired checks verify that both have zero
   callable arguments and that their catalog argument modes are all OUT.
   The paired catalog fixture also checks the set-returning WAL sender
   and replication slot functions, including their row estimates and
   SETOF record result declarations.
   The backend signaling entries use PostgreSQL's native OIDs and strict
   NULL behavior. The terminate signature projects its bigint timeout
   default for positional and named calls. Paired checks cover the
   canonical signature and default display without signaling a backend.
   Extended-protocol checks verify inferred integer and bigint parameter
   OIDs and binary NULL results for positional and reordered named calls.
   The full shutdown suite passed after its reload checks allowed
   enough time for Lisp definition compilation.
  The slot check precedes deferred parameter typing. A paired Parse test
  repeats one parameter in differently typed slots and still gets 42883.
  The placement diagnostic shares PostgreSQL's hint across stored
  winners, native random, and native catalog named-call binding.
  Positional VARIADIC on a fixed input also ranks admitted fixed
  signatures together, verified with the same prepared search-path probe.
  Repeated bare protocol parameters reject
  conflicting inferred types with SQLSTATE 42P08, while an explicitly
  typed parameter can be implicitly coerced at each occurrence. The paired
  wire test covers both behaviors for positional and named routine inputs.
   Ordinary positional calls also rank registered native VARIADIC any
   signatures alongside stored signatures. Paired checks cover exact
   stored matches against format and jsonb_build_array, the native path
   for other input types, explicit VARIADIC, zero arguments, ambiguous
   unknown literals, and prepared format parameters with explicit or
   inferred OIDs. An explicit VARIADIC array ranks as one input before
   native packing. Paired checks cover a matching stored integer-array
   signature, the qualified native call, and a text-array native winner.
   Named operands also select the stored array signature when the
   native variadic routine has no catalog argument names. The paired
   fixture covers both reordered names and a final named VARIADIC input.
   The same wire test checks inferred text with an explicit integer-array
   parameter OID and ambiguity (42725) when both OIDs are omitted.
   Qualified native format and jsonb_build_array calls report 42804
   during Parse if the explicit VARIADIC operand has no array type.
   The same diagnostic applies when mixed ranking selects the native
   overload over a stored signature with an incompatible control type.
   JSON constructors and format share the packed element-type lookup.
   Paired checks cover oidvector and int2vector and verify that JSON
   preserves their distinct element representations.
   The one-argument format signature keeps its fixed execution path
   when marked VARIADIC. Paired checks cover native and stored winners.
   The prepared native call with an omitted OID infers text and binds
   an ordinary scalar control string.
   Explicit VARIADIC also preserves omitted defaults on fixed native
   signatures. The prepared jsonb_set check infers both jsonb inputs
   and uses the default create-if-missing value.
   Aggregate names also rank competing stored scalar
   signatures in ordinary expressions. Paired checks cover positional and
   named calls, WHERE, GROUP BY, defaults, CHECK expressions, a stored
   scalar wrapping count(*), and rejection of aggregate decorations on
   scalar winners. Prepared SUM retains the original native selection
   across an overload addition and reselects after search_path changes.
   Explicit VARIADIC calls to SUM also resolve stored scalar overloads.
   Paired checks cover positional and named inputs, both search path
   orders, and the qualified native aggregate.
   When a native aggregate wins, lowering uses the operands already
   analyzed for ranking. Paired checks reject same-query nested aggregates
   and accept the aggregate-as-input window form. A Rove check verifies
   nested aggregate depth through correlated subqueries. The full
   transactional catalog fixture passed after these changes.
   Views persist native aggregate and aggregate window bindings across
   later overload additions. The paired fixture queries both kinds of
   view, then fetches and executes their deparsed SQL with the competing
   stored overload still visible. The same view and deparse checks pass
   after an immediate pg-lisp restart.
   Named and positional calls share the earliest-schema signature filter.
   Paired overload and prepared-binding fixtures and the full pg-lisp
   transactional catalog suite passed after the extraction.
   The admitted ranking window functions share overload selection with
   stored calls. The paired rank() fixture checks implicit pg_catalog
   precedence, an earlier stored scalar, and explicit pg_catalog qualification.
   Both qualified and unqualified calls report 42809 when OVER selects a
   scalar. Qualified zero-argument routines also resolve in durable defaults.
   The ranking windows and both COUNT signatures expose the C OIDs and
   routine kinds in pg_proc and resolve by regprocedure. COUNT(*) also
   honors search-path precedence. A stored scalar that wins lookup gives
   SQLSTATE 42809, and pg_catalog.count(*) still selects the aggregate.
   The analyzer accepts the legacy COUNT(*) node in stored definitions.
   The supported SUM and AVG signatures share their input types and
   stable descriptors with the catalog registration. A paired fixture
   checks all 14 pg_proc rows against C PostgreSQL and exercises both
   regprocedure lookup and stored scalar overload precedence.
   The supported MIN and MAX overloads, JSON_AGG, and both STRING_AGG
   overloads use the same registration. The paired fixture checks
   representative regprocedure signatures, JSON_AGG volatility, and
   the STRING_AGG argument names. The scalar-input ARRAY_AGG signature
   uses PostgreSQL's anynonarray pseudotype and OID 2335. Execution
   admits scalar types with a registered array result. Paired checks
   cover int4, int8, inet, varchar, DISTINCT, NULL and empty input, and
   binary output after sorting and spilling at 64 KiB. A zero temporary
   file limit verifies that this last case exercises spill on both
   servers. The array-input overload is registered at OID 4053 and
   stacks matching inputs along a new leading dimension with lower
   bound 1. Paired checks cover existing lower bounds, NULL elements,
   DISTINCT and ordering, shape errors, the six-dimension limit,
   and binary results through a forced spill.
   The overload accepts catalog vectors as array inputs. Casts to
   ordinary arrays retain their zero-based inner bounds, while direct
   output of the multidimensional vector reports 42804. Paired checks
   also cover running and single-row windows and precedence of an
   exact stored signature over the polymorphic native overload.
   The transition retains the checked shape once and spools only the
   input element vectors. In 45 measurements at 20,000 rows and 64 KiB
   work_mem, this saved 3.65–3.76 MiB per array-input workload and
   reduced median CPU 15.5%, 14.6%, 6.1% and 5.8% for int4, int8,
   ASCII varchar(127) and inet. The scalar int4 holdout changed −1.7%.
   Peak RSS for the four array cases was 97–109 MiB versus 16–26 MiB
   on C. First-pass CPU was 43×–187× C, so ordered array aggregation
   has substantial work remaining. The local query-frame element cap
   also remains lower than C's MaxArraySize.
   At 64 MiB work_mem, the same four array inputs took 10–18 ms on
   Lisp versus 175–646 ms at 64 KiB before the compact spill change.
   C's tuplesort writes binary Datums. The compact sort-run codec now
   preserves arrays and inet values in binary, and the array-input
   transition uses compact spill records for its element vectors.
   Unsupported values and oversized rows retain the general spill format.
   In 45 paired measurements at 64 KiB, median Lisp CPU fell 80.9%,
   81.4%, 85.2% and 94.0% and allocation fell 12.2, 12.2, 123.2
   and 143.3 MiB in case order. The scalar int4 holdout changed
   +1.1% CPU. The four array cases took 7.8×–11.2× C CPU and
   94–111 MiB peak RSS. The full paired wire suite passed.
   The compact spool prefix reader also handles binary records while
   the writer is still open. Rove covers forced spill for scalar and
   array inputs, and the paired wire suite covers a 1,500-row running
   array aggregate at 64 KiB.
   At 64 KiB, median ordered/unordered CPU in ms was 34.5/10.8,
   32.2/16.5, 74.9/18.9 and 37.8/11.9 for the four array cases.
   At 64 MiB the ordered cases took 11.7, 15.3, 10.5 and 10.5 ms.
   The scalar int4 holdout took 16.8/10.4 ms at 64 KiB and 6.4 ms
   ordered at 64 MiB. Removing ordering cuts more CPU at 64 KiB than
   at 64 MiB across these inputs. The descending series produces
   disjoint run ranges, so these measurements emphasize run writing
   and reading without a heap merge.
   The sort reuses one scratch buffer across initial run writes and
   releases it before opening the run readers. At 64 KiB, reuse saved
   about 0.6 MiB each for int4 and int8 arrays, 1.9 MiB for ASCII
   varchar(127), 0.7 MiB for inet, and 0.1 MiB for scalar int4. In the
   six-sample run with the scalar case first, the process reached
   104.5 MiB peak RSS versus 112.8 MiB without reuse. CPU varied by case
   and execution order, with no consistent overall improvement.
   The permuted ordering key `i*7919%20000` makes runs overlap. At
   64 KiB the four array cases took 52–106 ms on Lisp and 5–8 ms
   on C. Sharing one decode buffer across all merge inputs saved
   0.6–1.9 MiB per array case, but raised peak process RSS by 5–7 MiB
   across two workload orders and did not consistently improve CPU.
   The merge therefore keeps per-input buffers. A paired binary wire
   test checks every output element when the run ranges overlap.
   The scalar binder also reads required input names from pg_proc
   metadata. Paired checks cover partitionid in pg_partition_ancestors
   and reordered arguments in the two-input pg_get_publication_tables.
   The mixed resolver also expands typed VARIADIC signatures during
   positional overload lookup. Paired checks cover both search-path
   orders, explicit VARIADIC arrays, multiple text operands, and the
   fixed two-input publication helper.
  Positional SUBSTRING FROM/FOR syntax binds to `pg_catalog`, including
  bytea and the FOR-only coercion. The paired fixture checks that an ordinary
  comma-separated call still follows the search path. Two-argument regex
  SUBSTRING reuses the native ARE bridge and returns the first capture or
  the whole match, including Unicode, empty, and unmatched captures.
  The paired fixture covers both comma and FROM syntax with the regex
  bridge enabled. Three-argument regex SUBSTRING and SIMILAR/ESCAPE use
  SQL pattern conversion before invoking the same matcher. Paired tests
  cover capture greediness, bracket classes, multibyte escapes and errors.
  POSITION IN syntax binds to `pg_catalog.position` for text and bytea.
  The paired prepared-query fixture covers parameter inference, character
  and byte offsets, empty and missing needles, null handling, native catalog
  identity, and search-path precedence for ordinary quoted calls.
  OVERLAY PLACING/FROM/FOR syntax binds to `pg_catalog.overlay` for text,
  bytea and bit. Paired tests cover prepared parameter types, Unicode and
  binary values, bounds errors, catalog metadata for all six overloads,
  and search-path precedence for ordinary comma-separated calls.
  TRIM binds to the catalog's directional trim functions. Paired tests
  cover Unicode, bytea, default spaces, NULL, prepared parameter inference,
  catalog metadata for the nine signatures, search-path precedence for a
  plain btrim call, and quoted identifiers that match trim keywords.
  NORMALIZE and IS [NOT] NORMALIZED bind to the catalog routines with
  Unicode form keywords and the NFC default. Paired checks cover all four
  forms, prepared text parameters, NULL, native defaults, and search-path
  shadowing for ordinary quoted calls. Normalization uses SBCL's Unicode
  tables.
  EXTRACT field FROM source now binds to the canonical TIME and TIMETZ
  routines. Paired tests cover exact numeric scale, the 24:00 endpoint,
  zone offsets, unsupported units, binary time parameters and search-path
  shadowing. The DATE overload covers calendar fields, both weekday
  numberings, ISO weeks and years, BC numbering, Unix epoch and Julian
  days, and infinity. Paired checks include binary date parameters.
  The INTERVAL overload covers signed fields, fractional precision, mixed
  calendar epoch conversion, and infinities. Paired checks include binary
  intervals with epochs beyond the signed 64-bit microsecond range.
  TIMESTAMP and TIMESTAMPTZ share date and clock field extraction. Paired
  checks cover fractional Julian days, pre-epoch microseconds, infinity,
  local date rollover, DST transitions, signed time-zone offsets, and
  PostgreSQL's numeric rounding for extreme binary timestamp epochs.
  SYSTEM_USER binds to pg_catalog.system_user. It is NULL for trust
  connections and exposes the login identity established by SCRAM for
  authenticated connections. Paired checks cover both authentication methods,
  the canonical catalog entry, and search-path shadowing for quoted calls.
  AT TIME ZONE and AT LOCAL bind to the nine catalogued timezone signatures.
  Paired checks cover DST gaps and folds, fixed abbreviations, named and
  POSIX zones, clock-only intervals, mixed date inputs, inferred parameters,
  NULL and infinity, and search-path shadowing for ordinary calls.
  Named zones use one TZif database per server. The server supports an
  installed share/timezone tree, a PG_LISP_TZDIR override, and the host
  directory for source checkouts without bundled timezone data.
  COLLATION FOR reports the collation derived by expression analysis,
  including through casts and for the implicit C collation of the name
  type. The coverage and remaining limitations are listed below.
    The projected bootstrap catalog table attributes now expose C collation
    for collatable fields, matching C's catalog generator. A paired probe
    verified pg_proc.prosrc, pg_class.relname and relnatts, and the default
    and zero collation OIDs on ordinary text and integer columns. Expression
    analysis still needs to carry the column and derived collation metadata.
    Explicit casts between collatable types now retain their input
    collation. A literal cast takes the destination type's collation.
    An explicit COLLATE "default" survives a later cast. A C probe and
    focused Rove check cover the name-to-text and text-to-name directions.
    COLLATION FOR and pg_catalog.pg_collation_for share PostgreSQL's native
    routine identity 3162. A paired probe checked untyped literals and NULL,
    typed NULL, casts that preserve C or default collation, and SQLSTATE
    42804 on an integer. Bootstrap catalog column references now preserve
    C collation through qualification and outer references. Paired checks
    cover pg_proc.prosrc and proargnames, pg_class.relpartbound, ordinary
    table columns, and explicit overrides. Derived-table and CTE columns
    retain the projected collation, with implicit strength at the outer
    reference. Paired checks cover aliases, catalog columns, casts and
    unknown literals coerced to text. Scalar and ARRAY subqueries inherit
    their target collation implicitly, even when execution yields NULL.
    Paired checks cover explicit collations, both cast directions, and
    unknown literals. Native scalar calls and common-type coercions
    propagate input collation. Explicit inputs override implicit ones,
    and C overrides the implicit database default. Paired lower and btrim
    checks cover both strengths, unknown literals and SQLSTATE 42P21
    for conflicting explicit inputs. Stored routine results take their
    collation from the supplied arguments, including named arguments.
    Omitted defaults supply values without choosing the call's collation.
    Paired checks cover positional and named arguments, an explicit
    conflict, and a set-returning call exposed as a FROM column. Named
    and positional parameters in SQL routine bodies now use the call's
    collation. Paired checks cover scalar calls, a boolean result with
    collatable inputs, target-list set calls and FROM materialization.
    Calls with nondefault collation use the regular scalar body executor
    because the cached fast evaluator assumes default parameter collation.
    PL/pgSQL named and positional parameters and ordinary local variables
    also use the caller's collation. A paired test alternates C and default
    calls and verifies that a local initializer's explicit collation does
    not replace the variable's collation. Native scalar set-returning
    calls propagate input collation too, verified through unnest in FROM.
    An explicit PL/pgSQL local declaration overrides the caller's
    collation and remains implicit at references. Paired checks cover
    qualified names, reassignment, NULLs, and SQLSTATEs 42804 and 42704.
    COALESCE, CASE, GREATEST and LEAST now merge the collations of their
    coerced result candidates. CASE comparison inputs do not choose its
    result collation. Paired checks cover both CASE forms, NULL inputs,
    stronger explicit collations, and explicit conflicts (42P21).
    Array constructors merge element collations, including nested arrays.
    Indexing and slicing inherit collation from the container, including
    an out-of-range element that evaluates to NULL. Paired checks cover
    casts, defaults, and conflicting explicit element collations.
    Text and array concatenation and NULLIF now merge operand
    collations. Paired checks cover implicit C, explicit overrides,
    NULL values and explicit conflicts.
    VALUES derives one collation per output column across all rows,
    independent of the internal append tree. Paired checks cover a later
    row choosing the collation, conflicting explicit inputs, a single
    row with distinct column collations, and a scalar VALUES subquery.
    UNION and UNION ALL now derive and expose output collations. Nested
    set operations and VALUES outputs contribute implicit collation.
    Recursive CTEs reject a result collation that differs from the seed.
    Paired checks cover both operators, nested inputs, single-row VALUES,
    recursive outputs, and conflicting explicit collations.
    Ordinary aggregates preserve argument collation through output slots,
    and grouped column references preserve the group key's collation.
    Paired checks cover min, array_agg, string_agg and GROUP BY. An
    ORDER BY-only input does not affect the string_agg result collation.
    Supported window aggregates now preserve argument collation through
    output-slot lowering and derived-table projection. Collation also
    survives reuse of a window key as an output. Paired checks cover
    min, string_agg, independent ordering keys, and explicit conflicts.
    An anonymous row field exposes its own collation implicitly.
    Paired checks cover distinct collations in adjacent fields, typed
    NULL, and an explicit override in an enclosing call.
    Stored views expose their projected collations with the view's own
    table and attribute identities. Paired checks cover nested views and
    explicit overrides, and a live probe verifies immediate restart.
    New view descriptors persist their column collations for pg_attribute
    and CREATE OR REPLACE VIEW. Paired checks cover unchanged replacement,
    a rejected collation change (42P16), and recovery after crash restart.
    Legacy view replacement derives missing collations from the original
    stored query. The check leaves the old descriptor untouched, and a
    successful replacement stores the OIDs. A live probe simulates a
    legacy descriptor and verifies rejection and successful replacement.
    Catalog metadata for an unreplaced legacy view uses the type default.
    The checked-in client matrix verifies view collation metadata, nested
    reads, and recovery after a rejected replacement. The matrix also
    verifies prepared SQL and PL/pgSQL routine calls over alternating
    collations, a NULL Bind, and set-returning output in FROM. All 84
    scenarios passed on both engines in the owned-server run.
    The paired extended-wire suite also verifies COLLATION FOR with
    omitted and zero OIDs, repeated text and binary binds, typed NULLs,
    and byte-exact parameter and row descriptions.
    Explicit
    COLLATE resolves the projected pg_catalog collations "C", "POSIX",
    and "default". POSIX uses its canonical identity 951. Conflicting
    implicit C and POSIX inputs yield an indeterminate collation for
    expressions that can evaluate without one, and an explicit choice
    can override them. Paired wire checks verify 42P21 during Parse
    for indeterminate keys in ORDER BY, GROUP BY, DISTINCT, window
    partitioning, and aggregate ordering. An explicit COLLATE resolves
    the key. Scalar equality, ordering and DISTINCT FROM reject explicit
    conflicts during Parse and report 42P22 for implicit conflicts when
    both operands are evaluated and non-NULL. Indeterminate comparisons
    stay out of index and join-key rewrites. The paired wire checks also
    cover NULL operands, a skipped CASE branch, and explicit overrides.
    LIKE, ILIKE and regex predicates apply the same conflict rules.
    Wire tests compare the operator-specific diagnostics, negated forms,
    a NULL regex operand, and an explicit override. Row equality and
    ordering track collation per field. Paired tests verify that a
    decisive earlier field skips an implicit conflict in a later field,
    while a reached conflict raises 42P22. Quantified subquery
    comparisons use the output column's implicit collation. Paired
    wire tests cover ANY, ALL, an explicit override, empty results,
    and NULL rows. Quantified array comparisons use the array's
    collation and check only reached non-NULL elements. Paired tests
    cover empty-array identities, NULL elements, LIKE ALL, explicit
    conflicts and overrides. ORDER BY on a projected column with
    indeterminate collation raises 42P22 when sorting begins. Paired
    wire tests cover a COLLATE override and LIMIT 0. GROUP BY defers
    projected conflicts to execution and reports 42P22 for string
    hashing or comparison, depending on the grouping path. Paired tests
    cover both paths, an override, and LIMIT 0. SELECT DISTINCT likewise
    defers projected conflicts to execution. Paired tests distinguish
    hash DISTINCT from ordered DISTINCT, including an empty input,
    a COLLATE override, and LIMIT 0. UNION accepts a collation from the
    other arm when a projected column has none. Paired tests cover
    untyped, typed, and explicitly collated siblings, a type-changing
    VARCHAR-to-TEXT coercion in either arm, execution failure when
    neither arm supplies a collation, and Parse failure when the arms
    introduce an implicit conflict. Collation merging treats an
    indeterminate projected column as having no preference. Paired
    tests cover compound grouping and ordering, scalar and row
    comparison with typed or inferred text, LIKE with an inferred
    pattern, ANY and ALL with an inferred operand, and execution
    failure when both comparison operands lack a collation. Inferred
    array literals preserve explicit collation for collatable element
    types. Paired checks cover conflicting and single explicit
    collations, and integer element inference. Lowercase
    conversion checks its input collation when called with a non-NULL
    value. Paired tests cover GROUP BY, an explicit override and NULL
      input. Native initcap(text) checks for indeterminate input collation and
      follows PostgreSQL's C/POSIX word boundaries and ASCII casing.
      The paired routine check covers prepared binary output, NULL,
      native catalog identity, and a stored overload earlier in search_path.
      A separate paired probe checks 42P22 and an explicit COLLATE override.
      Both psql matrices passed all 94 scenarios per engine.
      Native upper(text) uses the C/POSIX ASCII mapping and the same
      indeterminate-collation check as lower(text) and initcap(text).
      Paired checks cover prepared binary output, NULL, native catalog
      identity, and 42P22 and explicit overrides for all three routines.
      Two-argument regex SUBSTRING also checks input collation.
    Paired tests cover both syntaxes, an explicit override, a NULL
    pattern, and the three-argument SIMILAR wrapper's behavior.
    An ordered or DISTINCT aggregate preserves its sort key's collation
    through run collection. Paired checks cover execution-time 42P22,
    empty input, LIMIT 0, and a COLLATE override. Array sort keys with
    indeterminate collation raise 42P22 only when ordering compares
    two non-NULL elements. Scalar sort-key collation is checked before
    evaluating aggregate arguments. Paired wire tests verify 42P22 takes
    precedence over division by zero in both grouped and ungrouped
    aggregates. Paired checks cover ordered aggregation,
    empty input, NULL elements and bounded sorting. Other consumers remain
    open. Paired
    checks also cover qualified names, cast and override behavior, unknown
    collations, and rejection of a noncollatable operand.
  OVERLAPS with start and end values binds to the four native time,
  timetz, timestamp and timestamptz signatures in pg_catalog. The
  shared endpoint comparison handles reversed endpoints, coincident
  starts, exclusive ends and partial NULLs. The paired binary-wire
  suite verifies repeated time Binds, all four catalog identities,
  timetz ordering and timestamp infinity. An additional paired probe
  matched all 625 combinations of four representative TIME values
  and NULL across the endpoints. The nine duration overloads reuse
  temporal addition, including session-zone calendar arithmetic for
  timestamptz, and expose the canonical SQL bodies and metadata.
  The paired checks cover mixed endpoint/duration layouts, month-end
  clamping, midnight rollover, DST, preferred DATE coercion, binary
  finite-interval overflow, and source positions for wrong row arity.
  The parser distinguishes raw rows from grouped rows, matching C's
  diagnostics for scalar operands, missing rows, and extra grouping.
  The paired binary-wire suite covers these errors and nested valid calls.
  Other specialized builtin syntax remains open.
  The read-only `pg_catalog.pg_proc` projection exposes stored routine
  identity, source, flags, argument names and counts, and TABLE result
  metadata through the same transaction-private registry as call resolution.
  Paired tests cover private CREATE and replacement, rollback, stable OID
  and DROP. The Lisp restart fixture checks recovered metadata. Input
  signatures use PostgreSQL's zero-based `oidvector` for `proargtypes`.
  Paired tests cover text and binary Bind, binary results, malformed input,
  scalar subscripting and the explicit `oid[]` cast. The native projection
  matches admitted ABS, RANDOM and SUBSTRING signatures against canonical
  C OIDs and adds their rows alongside stored routines. Paired coverage
  checks OIDs, source names, volatility, parallel flags and argument names.
  Native `sqrt`, `cbrt`, `pow` and `power` overloads also expose their
  canonical OIDs. Paired tests check signatures, source names and visibility.
  Native `exp`, `ln`, `log` and `log10` signatures expose the canonical
  exponential and logarithm catalog rows, including SQL-wrapper metadata.
  Native `floor`, `ceil`, `ceiling`, `round` and `trunc` expose twelve
  numeric and double-precision catalog signatures checked against C.
  Native `sign`, `mod`, `div`, `factorial`, `gcd` and `lcm` expose fourteen
  additional signatures. The paired catalog test checks each OID, input
  signature and source name.
  Paired coverage also checks 25 native signatures spanning trigonometric
  functions, hyperbolic functions, angle conversions and `pi()`.
  The seven supported text and bytea length and lowercase signatures
  expose their canonical OIDs, source names, descriptions, and flags.
  The paired catalog query also checks return types and visibility.
  The same comparison covers byte and bit accessors and both UUID hash
  signatures, including the bigint bit offset for bytea.
  Array bounds, array length, delimited text conversions and `unnest`
  expose eight more native signatures. Paired checks verify catalog
  identities for `anyarray` and `anyelement`, plus `unnest`'s set-returning
  flag, estimated rows and rendered result declaration.
  Ten JSON conversion, type inspection and array-length signatures also
  expose canonical OIDs and descriptions. Paired checks verify argument and
  return types, flags, visibility and execution of schema-qualified calls.
  JSON and JSONB array and object constructors expose both their variadic
  and zero-argument identities. Paired checks cover the variadic any
  pseudo-type, argument modes, rendered signatures, and execution with
  empty, expanded and explicit VARIADIC arguments. The same psql binary
  reports identical `\df pg_catalog.json*build*` rows on both engines.
  `jsonb_set` and `jsonb_insert` each expose one canonical signature
  with a named boolean default. Paired checks verify both inspection
  formats and compare omitted and explicit boolean arguments. Named calls
  use the catalogued defaults, including reordered and mixed calls and
  resolution alongside a stored overload. Positional resolution projects
  the supplied input types from the same canonical signature, then adds
  defaults to the selected call. A paired wire test checks inferred JSONB
  and text-array parameter OIDs and repeats Bind with different inputs.
  Stored routine signatures accept supported array types for inputs and
  results, including TABLE columns. Paired tests cover array defaults,
  array results, and search-path precedence between a native defaulted
  call and a stored overload with the same supplied argument types.
  The paired query also covers the integer and bigint `generate_series` signatures
  and the two overloads each for index, constraint and expression deparsing.
  The client fixture checks prepared binary bigint series at the upper
  endpoint, descending iteration to the lower endpoint, and mixed-width
  overload selection.
  Both numeric `generate_series` overloads also stream exact decimal
  values and expose their canonical signatures. Paired checks verify
  display scale, descending and empty ranges, mixed inputs, NULL, and
  error messages for zero or nonfinite steps and nonfinite endpoints.
  `pg_proc` exposes PostgreSQL's default `procost` and `prorows` metadata
  for native, stored scalar and stored set-returning signatures.
  `pg_type_is_visible` returns true for admitted scalar and array types
  and NULL for an unknown OID. Paired tests verify explicit and implicit
  pg_catalog search paths and the visibility helpers' canonical cost.
  The registry also exposes canonical signatures for `pg_get_userbyid`,
  `format_type`, `pg_encoding_to_char` and `pg_table_is_visible`. Paired
  tests verify the owner lookup's known, unknown and NULL inputs.
  `pg_typeof(any)` returns regtype for typed expressions, including typed
  NULLs, arrays, records and binary protocol parameters. Untyped literals
  use the bootstrap unknown type. Paired checks cover argument evaluation,
  unresolved parameters, regprocedure lookup, and a stored SQL routine
  returning regtype. Routine declarations use the expression type parser.
  `obj_description(oid, name)` exposes bootstrap descriptions from the C
  catalog for admitted native routines and registered bootstrap types.
  COMMENT ON FUNCTION and COMMENT ON ROUTINE store descriptions for
  user-defined functions. The comments appear in obj_description,
  pg_description, and verbose psql inspection. Paired checks cover
  rollback, CREATE OR REPLACE retention, and removal with empty text
  or NULL. Prepared COMMENT and immediate restart preserved the
  description until DROP removed it. A two-session test verifies private
  visibility and rejects a stale comment at commit after another session
  replaces the function. Paired wire checks compare qualified missing
  names, overload ambiguity messages, and argument-list hints with C.
  Native comments remain open.
  ALTER FUNCTION and ALTER ROUTINE update stored volatility and
  NULL-input behavior transactionally. Both preserve the routine OID,
  body, and comment. A changed callable generation invalidates cached
  behavior. Paired checks cover prepared calls across private changes,
  rollback and commit, read-only rejection, exact command tags, and
  recovery after immediate restart. Other ALTER options and alteration
  of native routines remain open.
  Stored CREATE FUNCTION, ALTER FUNCTION, and ALTER ROUTINE accept
  LEAKPROOF and NOT LEAKPROOF. Only a superuser can set the flag.
  ALTER keeps the OID and publishes a new descriptor when the flag
  changes. The catalog codec defaults older entries to false.
  The paired wire fixture checks pg_proc, pg_get_functiondef option
  order, extended Execute diagnostics, rollback, and replacement
  defaults. Lisp immediate restart preserved both a checkpointed
  LEAKPROOF declaration and a WAL-replayed NOT LEAKPROOF alteration.
  Routine parameter defaults also accept C's equals-sign spelling.
  Stored routine CREATE and ALTER accept PARALLEL SAFE, RESTRICTED, and
  UNSAFE. The catalog exposes the declaration in pg_proc.proparallel,
  and pg_get_functiondef renders nondefault modes in PostgreSQL's option
  order. The paired wire suite checks rollback, deparse and recreation,
  duplicate and invalid options, and replacement resetting to UNSAFE.
  A crash upgrade from the previous saved image recovered an old routine
  with its original result and the UNSAFE default. The paired client
  matrix passed 163 scenarios per engine with psql 20devel. Both Python
  drivers saw the committed RESTRICTED declaration after restart and
  the uncommitted SAFE change was discarded. Parallel execution planning
  remains outside the metadata support.
  Routine option duplicates and invalid PARALLEL identifiers are rejected
  during DDL execution. The paired fixture checks receipt of ParseComplete
  and BindComplete before SQLSTATE 42601 from Execute for CREATE and ALTER.
  ALTER FUNCTION and ALTER ROUTINE OWNER TO transfer stored routines to
  an existing role without changing the routine OID or body. Owner
  checks use the current role's actual superuser flag. Paired checks
  cover extended Execute, transaction visibility, rollback, read-only
  rejection, an unknown role and current or session role specifiers.
  Both Python drivers recovered the committed owner after crash restart
  and saw the uncommitted transfer discarded. General SQL login as the
  recipient and role memberships remain outside the supported role model.
  A focused Rove test checks the executor's ordinary-role permissions.
  A C PostgreSQL probe with actual role logins matched both no-op cases
  and the exact 42501 diagnostics when a transfer requires SET ROLE or
  the caller does not own the function.
  The paired wire suite now compares 25 pg_proc columns for every native
  routine pg-lisp exposes in pg_catalog. All 861 admitted OIDs matched the
  C reference, including identity, argument and result types, planner
  attributes, flags and source metadata. Default and body trees and ACLs
  retain their separate checks.
  A paired two-session test also keeps a prepared call open across
  ALTER of a bound SQL function that writes a table. The reader can
  still write while STABLE is private, receives 0A000 without inserting
  after it commits, and resumes writing after VOLATILE is restored.
  ALTER FUNCTION and ALTER ROUTINE also rename the selected overload
  transactionally without changing its OID. Bound routine bodies,
  views, and stored column defaults continue to use that OID, and
  catalog inspection renders the current name. Paired checks cover
  rollback, prepared rename, collisions, and reusing the old name for
  a different function. Immediate restart preserves the renamed
  function and its bound view and default.
    ALTER FUNCTION and ALTER ROUTINE SET SCHEMA move a stored overload
    between public and pg_catalog through the same signature change as
    rename. They preserve its OID and project the new pg_proc namespace.
    The paired wire checks cover savepoint rollback, bound views, plain
    and qualified calls, native scalar and aggregate overload competition,
    duplicate signatures, a missing schema and the TOAST restriction.
    Immediately restarting both engines after the committed move
    preserved the new signature, OID and bound view. The complete paired
      wire and defaults suite passed. Native routine relocation remains open.
      A C probe moved `pg_catalog.pg_backend_pid()` to `public`.
      It kept its OID, existing prepared and view calls, and pinned DROP
      protection. New qualified lookups followed the new schema. A
      separate `abs(integer)` probe verified rollback. The Lisp native
      registry now has a sparse per-database namespace override keyed by
      native OID. Catalog images and the transaction overlay carry it
      through commit and restore. pg_proc, pg_depend, pg_get_functiondef
      and exact routine identity lookup read the transaction-visible
      namespace. CREATE checks the same visible signatures. The commit image
      rejects stored/native signature collisions in either publication
      order. SQL ALTER FUNCTION and ALTER ROUTINE SET SCHEMA now use
      the override for admitted executable native scalar and set-returning
      functions. Fresh calls follow the visible schema, while prepared
      calls and bound views retain the bootstrap implementation. Paired
      immediate restart checks preserve the namespace and view result.
      The paired fixture also exercises numeric overload fallback, a
      stored replacement at the former signature, record expansion,
      pinned DROP, and deparsed array_length views. Logs are under
      `/var/tmp/pg-lisp-p12-native-relocation-complete.BALO3v/`.
      ALTER AGGREGATE SET SCHEMA, qualified and unqualified aggregate
      and window calls, and catalog-only native routines use the same
      override. Paired checks cover sum overload fallback, a stored
      replacement at the former signature, count(*), bytea string_agg,
      row_number, and a generate_series planner support OID. Saved plans
      retain their routine identities. Immediate restart checks verify
      existing grouped and windowed views and the planner support binding.
      Fallback transitions preserve the original argument when matching
      DISTINCT and ORDER BY. A single visible polymorphic array_agg
      overload retains the unknown-input diagnostic. Strict compilation,
      the full paired wire suite, and the restart checks passed under
      `/var/tmp/pg-lisp-p12-native-aggregate-complete.PldTPk/`.
      The focused Rove check covers savepoint restore, catalog round-trip,
      discovery by stable OID, and both publication orders. Strict
      compilation and the full paired wire suite passed under
      `/var/tmp/pg-lisp-p12-namespace-catalog-verified.C5wXvd/`.
    Stored routines can also be created in pg_catalog explicitly or when
    pg_catalog is first in the explicit search path. The paired checks
    preserve OID on replacement, reject an existing native signature and
    reject a missing namespace. An exact stored text(integer) in pg_catalog
    takes precedence over function-style cast resolution. Inline $1 in a
    CREATE FUNCTION body belongs to the routine's signature, so extended
    Parse no longer allocates a protocol parameter slot for it. The paired
    checks create an inline function through Parse/Bind/Execute and verify
    that creation conflicts reach Execute. Evidence is under
    `/var/tmp/pg-lisp-p12-routine-schema.GoTMi4/`.
    Stored call resolution, name-only routine identity lookup and routine
    DDL now use a derived name index from the same immutable routine map
    as the OID index. Older accepted portal maps can still be searched,
    and private replacements and drops overlay either snapshot. Five
    alternating REPL pairs of 30,000 lookups with 512 unrelated routines
    reduced CPU from 51.7–61.8 ms to 1.0–11.1 ms across qualified and
    unqualified int4, int8 and text hits and the native-name miss. With
    no unrelated entries, all four results were within 0.2 ms.
    The saved-image extended-query comparison with 160 unrelated routines
    verified 1,536 results per measurement. Median within-pair CPU changed
    −1.9%, −0.2%, +2.1%, and −11.6% for stored int4, catalog int8, stored
    ASCII127 and native ASCII127 respectively. Allocation was flat. The
    indexed runs still used 8.5–10.3× C CPU and 5.9–6.3× peak RSS in these
    parse-heavy workloads. Peak RSS was cumulative in each reused server.
    Five focused Rove checks, paired crash recovery and the full wire
    and defaults suite passed. Logs are under
    `/var/tmp/pg-lisp-p12-routine-name-index.Wno8Wf/`.
  CREATE FUNCTION and ALTER FUNCTION or ROUTINE accept positive COST
  and ROWS estimates. The values persist in pg_proc and deparse in
  pg_get_functiondef. Retained stored set calls use declared estimates
  in FunctionScan and ProjectSet costing. The paired checks compare
  exact direct FROM estimates, private ALTER and rollback, definition
  recreation, and rejection of ROWS on a scalar function. After restart,
  both engines retain altered estimates and reset omitted estimates on
  CREATE OR REPLACE. A fractional ROWS probe verifies that ProjectSet
  rounds the per-call estimate before multiplying by input rows.
  Estimate literals follow C's float conversion at the range limits:
  values that round to zero report 22023, and positive overflow is
  stored as Infinity. Both fields survive restart and definition
  recreation. The planner clamps infinite ROWS and omits the
  nonfinite EXPLAIN cost. Paired EXPLAIN probes verify declared costs
  for retained scalar calls in projections and Boolean base-scan
  filters, including nested calls, AND/OR/NOT combinations of stored
  Boolean calls, and transaction-local ALTER. Scalar
  arguments to stored SETOF calls contribute to FunctionScan startup
  and ProjectSet per-input-row cost. Residual routine costs contribute
  to unordered base scan selection. A paired probe selects a
  sequential scan at COST 1 and an index scan at COST 200 with the
  same data, statistics, and predicates. With ORDER BY on a separately
  indexed column, both engines use the selective index and sort at
  COST 200. Ordered scan selection charges residual calls on both
  alternatives and uses their selectivity to size the sort. A routine
  predicate retained above a join is charged per candidate row. Over
  a 4-by-5 inner join, both engines estimate seven output rows and
  add 4.00 cost when the predicate changes from COST 120 to 200.
  A five-by-five left nested loop charges its routine ON clause per
  candidate pair and keeps the left-row cardinality floor. The same
  change adds 5.00 cost in both engines, and the result includes the
  null-extended left row. Single-key hash join costing now retains
  the physical key's statistics when an ON filter is present. A paired
  1,201-by-1,201 fixture produced 7,200 key matches and 3,000 rows
  after filtering on both engines. The pg-lisp candidate estimate
  dropped from 14,424 to 6,616, matching its key-only estimate. Bare
  cross-input inequalities now apply C's one-third output selectivity
  and charge one comparison per estimated hash match. Outer joins
  retain their preserved-side row floor in the output estimate.
  Their base match cost uses the candidate count, following C's
  `final_cost_hashjoin`. With two 1,200-row inputs and disjoint
  keys, the outer hash costs fell from 96.00 to the inner join's
  84.01, while the actual LEFT, RIGHT and FULL outputs remained
  1,200, 1,200 and 2,400. The inequality fixture estimates 2,205
  rows after filtering, versus 2,400 on C. Hash joins admit
  nonvolatile stored SQL predicates with an admitted body pinned to
  the plan. EXPLAIN uses the same descriptor binding without changing
  the backend's portal catalog. The hash cost charges the pinned
  routine's declared cost per candidate. A live test verifies the
  cost change, nested-loop fallback on VOLATILE, and a suspended hash
  portal finishing with its original body after concurrent replacement.
  Scalar SELECT planning pins admitted routines from the backend's
  accepted catalog. Paired simple and extended queries in an explicit
  transaction retain the old body and argument default after concurrent
  same-OID replacement until the reader opens a new relation. Separate
  paired queries confirm
  C's scalar inlining behavior for unused sequence arguments. A
  non-strict inline SQL body can omit the argument, while STRICT
  requires its evaluation.
  The full paired binary suite and 88 hash-join differential cases
  passed. Join path selection, general residual selectivity, and
  hash admission for stored routines without a pinned body remain open.
  C accepts immutable stored routines in expression index keys and
  partial-index predicates and records the selected function OIDs in
  `pg_depend`. Pg-lisp exposes the same normal dependency rows, with
  separate key and predicate entries and deduplication within each part.
  The routine-to-routine projection combines bound SQL body and argument
  default references into one row per callee, matching C's ProcedureCreate.
  Paired tests verify that raw SQL text bodies contribute no early-bound
  reference and that rollback restores the catalog rows after CASCADE.
  Stored routine declarations also expose normal `pg_depend` rows for
  the unpinned `public` namespace and PL/pgSQL language. The paired
  fixture checks SQL-to-PL/pgSQL replacement, a move into the pinned
  `pg_catalog` namespace, a drop, and savepoint restoration.
  Strict compilation and five paired catalog fixtures passed. Both
  declaration dependencies survived immediate restart on both engines.
  Logs are under `/var/tmp/pg-lisp-p12-declaration-recovery.T4cJ59/`
  and `/var/tmp/pg-lisp-p12-declaration-recovery-verified.YBlFSp/`.
  The catalog also projects stored routine dependencies on relations,
  columns, and sequences. Following C's address deduplication, column
  rows replace the whole-relation row for the same object. The paired
  test covers two column references plus a whole-relation default,
  COUNT with no referenced column, a standalone regclass default, a
  bound sequence call, and rollback and committed CASCADE.
  View dependency rows use the same `_RETURN` rule OID as `pg_rewrite`.
  The paired test matches its internal link to the view and normal links
  to referenced columns, a sequence, and a routine called twice. It also
  verifies row visibility during DROP FUNCTION CASCADE and after rollback.
  A fresh image passed the full paired binary suite and all 163 client
  scenarios per engine with psql 20devel, psycopg2, and psycopg 3.
  The paired wire test checks transaction-local CASCADE visibility and
  restoration after rollback. The C reference probe distinguished an unrelated
  bigint overload, a STABLE function rejected with 42P17, DROP RESTRICT
  rejected with 2BP01, and rollback of a DROP CASCADE that removed only
  the dependent index. Pg-lisp commit validation now walks stored index
  expressions for routine OIDs, rejecting dangling references on either
  side of a concurrent index creation and routine drop. Rove verifies
  that staging removal of both objects succeeds. DROP planning now follows
  routine-to-index edges transitively, locks dependent indexes and owning
  heaps before staging, and checks RESTRICT by bound routine OID. Rove
  exercised an index that depends on one overload and a further routine
  whose default depends on that index. Ordinary SQL index builds now
  accept bound routines declared IMMUTABLE. The paired fixture checks
  unique-index maintenance, selective expression and partial index paths,
  update, RESTRICT, CASCADE, rollback, and unrelated overload removal.
  Planner matching keeps the routine OID and discards query-private inline
  descriptors. A paired test renames both routines and confirms the same
  index paths, then recreates the old key function name with a different
  OID and body and verifies that the existing index cannot match it.
  Logical capture and bootstrap still reject routine-backed
  indexes because they cannot reproduce the function definitions.
  An immediate-restart probe recovered both index paths and their bound
  routine dependencies, then dropped both through CASCADE. The concurrent
  index fixture verifies unready and ready writes, unique enforcement,
  and routine DROP RESTRICT while a build is in progress. Concurrent
  publication rechecks the routine descriptors captured at reservation.
  A replacement after the build scan raises 40001 and leaves the index
  unready. Logical capture requested after validation leaves the index
  invalid and emits no schema event. Index validation now reuses the
  source-free scalar SQL proof to admit stable and volatile wrappers
  whose immutable bodies use every argument. Paired checks cover an
  expression key and partial predicate using such wrappers and reject
  a table-reading SQL function and a strict wrapper with unused input.
  The source-free proof also admits non-STRICT wrappers with unused
  arguments. The index retains the original call and its dependencies
  and records the routine generation and unused-argument bitmap. Index
  evaluation skips those arguments, and a generation change must still
  prove they can be skipped. The paired test uses a sequence-backed default
  and verifies that index build, INSERT, UPDATE, and unique enforcement
  leave the sequence untouched for both STABLE and IMMUTABLE wrappers.
  A crash restart of the Lisp server preserves the omission and unique
  enforcement. Replacing the wrapper with a body that uses the argument
  raises 42P17 on the next indexed write before advancing the sequence.
  Ordinary builds share the descriptor check. Autocommit rechecks at
  publication, and staged index builds carry their observed bindings to
  transaction commit. The phase fixture replaces the routine after the
  scan and again after staging in an explicit transaction. Both paths
  report 40001 without publishing the index. Replacing the routine and
  building the index against that replacement in one transaction works.
  An `ALTER COLUMN TYPE` rewrite now carries the same bindings for rebuilt
  indexes. The race fixture replaces a bound routine before commit and
  verifies that the old index file and column type survive the failed
  rewrite. Retrying rebuilds the index and preserves uniqueness, matching
  the successful rewrite checked on C PostgreSQL.
  VACUUM FULL also captures bindings when reserving replacement files
  and rechecks them before catalog publication. A routine replacement
  after the build raises 40001 and leaves the original heap and index
  relfilenodes in place. Retrying replaces both and preserves rows and
  unique enforcement.
  Single-table SELECT plans no longer recheck exact routine-backed
  conjuncts guaranteed by the chosen partial index. Costing uses the
  same residual list, including for ordered LIMIT. The paired fixture
  checks an ordered partial-index plan without a filter and verifies that
  an additional inequality still excludes rows. Broader predicate
  implication and join paths retain their existing filters.
  In 40 alternating pairs at 6,000 rows and LIMIT 256, both modes
  used the same partial index for each filtered case. Omitting the
  recheck reduced median CPU from 1.31 to 0.54 ms for int4, 1.48 to
  0.54 ms for int8, and 2.23 to 0.55 ms for varchar(127). Allocation
  fell from 469 to 222 KiB, 445 to 171 KiB, and 841 to 256 KiB,
  respectively. The C comparisons used 0.23–0.25 ms, putting all three
  new medians below 2.4× C CPU. Cumulative peak RSS stayed at roughly
  112–115 MiB, versus 20–23 MiB on the C backend. The control without
  the routine predicate retained its plan and allocation and measured
  0.84 to 0.88 ms CPU. Every sampled case matched the C results.
  Verbose psql routine inspection works with implicit privileges via
  a NULL text-array `proacl` projection.
  Editable database ACLs and general `aclitem` input remain open.
  Procedure owner OIDs join to the same visible roles used by `pg_roles`.
  `pg_proc.prolang` joins to `pg_language` for internal functions, SQL
  functions and the built-in PL/pgSQL runtime. The last uses a reserved
  Lisp OID because C assigns the extension language OID at installation.
  `pg_function_is_visible` checks exact signatures through search-path
  precedence, including transaction-local routines and known native OIDs.
  The paired fixture covers shadowing in both directions and absent OIDs.
  `pg_get_function_result` renders scalar, SETOF and TABLE declarations
  from visible routine metadata. Paired tests cover native and stored OIDs,
  identifier quoting and rollback of transaction-local routines.
  `pg_get_function_identity_arguments` exposes the declared input types
  and names through the same formatter. Paired tests cover named and
  unnamed inputs, omission of default expressions and TABLE output
  columns, and a zero-argument native signature.
  `pg_get_function_arguments` includes stored defaults without executing
  them. Paired tests check integer and typed NULL defaults. Other
  expressions use the existing SQL deparser and can differ in spelling
  from C. New defaults retain their typed definition-time expressions.
  The paired fixture changes DateStyle after CREATE and checks invocation
  and inspection, and the Lisp fixture repeats the checks after crash
  restart. Older catalog entries with raw defaults retain their prior
  behavior until replaced.
  `pg_get_functiondef` renders recreatable stored SQL and PL/pgSQL
  definitions, including defaults, TABLE results, and dollar quoting.
  Paired wire tests recreate the stored definitions, and psql 16 and
  20devel produce byte-identical `\sf` output for a transaction-local
  function. Internal native routines use their catalog source symbols.
  All 13 admitted native SQL routines have their deparsed RETURN or
  BEGIN ATOMIC bodies. The renderer uses the same native cost as
  `pg_proc`, including the SQL default cost for `shobj_description`.
  The paired binary-wire suite verified all 13 definitions and the
  catalog costs of the nine newly covered routines.
  The bodies qualify catalog references when a public relation or routine
  shadows them on the search path. The paired fixture checks exact routine
  signatures, overloads matched through omitted defaults, an unrelated
  overload, catalog relations and a regclass constant. Qualification is
  limited to the supported `public` and `pg_catalog` paths.
  `pg_proc` exposes `protrftypes`, `probin`, and `proconfig` at their
  canonical attribute numbers and types. Admitted routines have no
  transforms, secondary source, or routine-local settings. The paired
  suite checks the catalog declarations and representative native and
  stored rows. A separate live comparison matched the new values and
  names for all 839 shared native OIDs.
  `pg_proc.proargdefaults` exposes the recorded default list for native
  and transaction-visible stored routines. `pg_get_expr(proargdefaults, 0)`
  displays it without executing any default. This uses pg-lisp's existing
  SQL-text representation for catalog expression values. Paired checks
  cover absent defaults, a native Boolean default and a stored list
  with integer and text defaults. A live audit matched all eight
  deparsed native default lists across 839 shared native OIDs. A paired
  sequence probe confirmed that displaying a `nextval` default leaves
  the sequence untouched.
  The native registry now exposes pg_get_function_arg_default and
  pg_get_function_sqlbody at C's OIDs. The default helper uses one-based
  argument positions, returns NULL for missing defaults or output-only
  arguments, and does not execute defaults. The body helper renders
  bound SQL-standard bodies and returns NULL for string bodies.
  New bindings retain which casts were inserted by routine assignment
  and whether a parameter was written by name. This preserves C's
  spelling for the tested numeric defaults and source-free atomic
  SELECT targets. Older bindings can lack those distinctions. The same
  catalog expression renderer handles explicit casts and arithmetic in
  routine defaults. A paired immediate restart preserves both the
  emitted defaults and the named atomic SELECT target. The wire fixture
  covers binary parameter and result formats. Logs are under
  `/var/tmp/pg-lisp-p12-routine-helpers.wnqu03/` and
  `/var/tmp/pg-lisp-p12-routine-helper-restart.pmrOJv/`.
  `pg_proc.prosqlbody` exposes the canonical SQL-text bodies for the
  13 admitted native SQL routines. It stays NULL for internal routines
  and stored routines declared with an AS string body. The catalog
  value is independent of the search path. `pg_get_expr` rejects a query
  body with SQLSTATE 22023. The paired fixture checks these behaviors,
  and a live audit matched body presence for all 839 shared native OIDs.
  Both tree-valued columns use pg-lisp's display
  representation. Raw C tree serialization and stored SQL-standard body
  syntax remain open.
  A 16-case paired probe on the rebased image now covers SQL-standard
  routine bodies. C accepts `RETURN` without an explicit LANGUAGE,
  evaluates the last statement of a `BEGIN ATOMIC` body, and supports
  TABLE results. Its `prosrc` is empty, `prosqlbody` is present, and
  `pg_get_functiondef` preserves the respective body syntax. A bound
  table prevents DROP with `2BP01`; after renaming it the function
  still returns its row and the definition uses the new name. Creation
  reports a missing relation as `42P01`, and a return-type mismatch,
  non-SQL LANGUAGE, or duplicate AS/inline body as `42P13`. Pg-lisp
  rejected every inline definition at the parser and accepted the AS
  control. C's `interpret_AS_clause` analyzes the inline body at CREATE
  time. The persistent path needs bound object identities and commit-time
  dependency checks. Reusing the AS-string runtime without those bindings
  would change the observed DROP, rename, and creation behavior.
  The parser now represents RETURN expressions and atomic statement
  lists separately, and retains an explicitly empty atomic body. The
  focused parser tests cover inner and outer semicolons, CASE END,
  nested RETURN, the recursion bound, and the unchanged AS form.
  The live probe matched duplicate-body and wrong-language diagnostics
  against C. Valid inline bodies now reach an explicit 0A000 gate
  before catalog publication. Binding, persistence, execution and
  deparsing for these bodies remain open.
  The routine catalog codec now round-trips the parsed body form with
  bound syntax and relation, attribute, routine, and sequence identity
  metadata. AS-body descriptors omit the new field and retain their
  prior format. Callee identities from SQL bodies enter the same DROP
  dependency traversal and commit-image validation as routine defaults.
  Synthetic catalog tests cover serialization through the Lisp printer
  and reader, the legacy representation, and a removed callee. CREATE
  still needs to bind the body and populate those identities. Relation,
  column and sequence identities now share commit-image validation
  with view relation and column identities. The check rejects a missing
  relation, dropped attribute, or same-name sequence with a different
  OID, and accepts a relation rename that preserves its OID. Its tests
  cover both a staged routine whose dependency disappears and a staged
  drop whose dependent routine becomes visible before commit.
  Direct DROP dependency diagnostics and cascade planning remain open
  for relations, columns, and sequences referenced by these bodies.
  The SELECT/RETURN binder reuses view query analysis in the routine's
  argument scope. It retains bound source identities, referenced
  attributes, callee and sequence OIDs, and rewrites resolved named
  arguments to positional parameters. It uses the same result-type
  validation as the AS-body path. The binder is qualified through a
  catalog fixture. DML target binding, CREATE publication, execution,
  and deparsing remain open.
  CREATE now binds and publishes RETURN and SELECT-only BEGIN ATOMIC
  bodies. The scalar and set runtimes execute the stored bound syntax
  after immediate restart. The 13 paired outcomes match C for creation,
  results, simple function definitions, and creation diagnostics. The
  paired wire regression verifies the empty prosrc, present prosqlbody,
  `pg_get_expr` rejection, recreation from `pg_get_functiondef`, and
  2BP01 on table and sequence DROP. Stored prosqlbody uses an opaque
  catalog encoding. Deparsing a bound relation uses the general view
  renderer, whose qualification and aliases can differ from C.
  The psql 20devel client matrix passed 161 scenarios per engine
  on the same saved image.
  DML inside atomic bodies, remaining deparser shapes, relation rename
  DDL, and column DROP diagnostics and cascade remain open.
  The DML binder now shares persistent syntax analysis with SELECT
  and records the mutation target OID and read and written column
  identities. INSERT SELECT, UPDATE FROM and DELETE USING fixtures
  verify the target and source identities. Dependency collection omits
  unused columns from the execution-only joined DML projection.
  CREATE now publishes atomic bodies containing INSERT, UPDATE, and
  DELETE. The runtime resolves the stored target by OID, fixes implicit
  INSERT input columns at definition time, and rejects changes to a
  referenced target column's name or type before executing the write.
  Paired tests cover mutations followed by SELECT, a final DELETE
  RETURNING set, target DROP rejection, and execution after immediate
  restart. Both engines use the final statement's result when a RETURN
  statement appears earlier. A catalog fixture verifies that a new
  table occupying the old name cannot receive the stored mutation.
  Stored mutations map definition-time assignment names to live column
  names by attribute number, and read expressions resolve against the
  definition-time names at their physical slots. Paired checks cover
  INSERT, UPDATE, DELETE, ON CONFLICT and array subscript assignment
  after renaming columns and adding replacements with their old names.
  pg_get_functiondef renders ordinary INSERT (VALUES, SELECT, and
  DEFAULT VALUES), UPDATE, and DELETE against live names. The paired
  test recreates and executes a mutation body after a target rename.
  The renderer also handles correlated subqueries and RETURNING
  expressions over OLD and NEW, including explicit aliases. The paired
  fixture recreates an UPDATE that uses both forms after a column rename.
  INSERT deparsing includes ON CONFLICT with inferred or named arbiters,
  DO NOTHING, and DO UPDATE with an optional filter. The paired fixture
  recreates an upsert after renaming both the conflict key and an
  attribute used only by the inference predicate.
  UPDATE and ON CONFLICT DO UPDATE render subscripted assignments
  from the analyzed assignment chain. The paired fixture checks an
  element and a slice update on the same renamed array column.
  INSERT deparsing restores the original order of interleaved ordinary
  and subscripted targets for single-row VALUES, multirow VALUES, and
  SELECT inputs. Paired round trips cover positional preservation and
  a renamed array target. Joined UPDATE and DELETE render their source
  with positional columns. The paired fixture recreates both mutations
  after a source-column rename and verifies their RETURNING values.
  The source projection references only slots consumed by the mutation,
  so recreating a routine leaves unrelated source columns droppable.
  Stored mutations share CTE rendering with SELECT. Paired checks
  recreate a joined UPDATE using a materialized CTE with column aliases
  and an INSERT driven by a recursive CTE. Joined UPDATE also
  renders a whole-target-row expression in SET and uses the live
  descriptor for its fields, including columns not named individually.
  The paired test checks execution before and after recreation with
  such a column renamed. Joined DML source projections can also
  retain whole source rows and the admitted catalog tableoid
  system column. Paired checks recreate and execute both forms,
  including a renamed source field and the NULL-extended record
  on the missing side of a left join.
  Deparsing OID comparisons retains the inner registered type cast,
  so a regclass constant can render its relation name instead of a
  numeric OID. The paired joined-DML fixture checks the symbolic
  literal. A separate pg-lisp round trip recreated and executed the
  definition in an independent cluster with a different target OID.
  A source-free SELECT in BEGIN ATOMIC now prints declared argument
  names, matching C PostgreSQL. The paired fixture recreates the
  routine from pg_get_functiondef and verifies its result.
  DROP COLUMN now checks stored SQL-body attribute dependencies. The
  paired fixture leaves an unused column droppable, rejects a referenced
  column with 2BP01, and cascades through a calling routine, dependent
  view, and defaults on the modified table and another table. ROLLBACK
  restores the dependencies and committed CASCADE retains surviving
  row values. An immediate restart verified durable routine and view
  removal and the absence of the cascaded default.
  Bound routine attributes now retain their original type and typmod.
  ALTER COLUMN TYPE matches C's 0A000 diagnostic for a routine read or
  write target and allows an unused column to change. Commit checks
  reject a type rewrite that races with body publication in either
  order. The paired wire regression and four Rove cases passed.
  DROP COLUMN CASCADE now seeds the shared relation cascade planner
  with both the views and routines that depend on the exact attribute.
  It follows alternating view and routine dependencies to completion
  and preserves objects that reference other columns. The paired wire
  regression checks both ROLLBACK and commit. Immediate restart retains
  all four dependent drops and the surviving heap values.
  DROP FUNCTION and DROP SEQUENCE CASCADE now use the same mixed
  closure. Paired probes verify RESTRICT, a view-to-routine edge, and
  removal of dependent defaults. The sequence case covers both a
  direct nextval default and a default reached through the view and
  routine. Column cascades now acquire gates for affected tables in
  the initial relation-lock set and recheck that set before staging.
  A live writer kept an affected table locked until statement timeout.
  Retrying after the writer committed removed the default and retained
  its updated row.
  DROP COLUMN now also follows dependencies on indexes removed with the
  column. The paired wire test checks that RESTRICT rejects a stored
  routine with an index regclass reference, then checks that CASCADE
  removes the index, routine, dependent view, and downstream routine
  while preserving the surviving row. The same test checks direct
  DROP VIEW RESTRICT and rolls back a direct DROP VIEW CASCADE.
  The column cascade also removes foreign keys that use the dropped
  index and acquires the affected child tables' relation gates before
  staging. The paired fixture checks rollback and removal of two
  foreign keys on one child while preserving its existing row.
  Both current_setting overloads and set_config expose their canonical
  signatures and descriptions. Paired checks cover visibility, volatility,
  strictness, parallel flags, missing settings and transaction-local values.
   The existing pg_backend_pid implementation has its canonical pg_proc
   row and bootstrap description. A paired test checks regprocedure lookup,
   visibility, return type, volatility, strictness and parallel restriction.
   Eight existing server-status routines now expose their canonical
   identities and descriptions, including `version()`, postmaster start
   time, and the recovery and WAL position probes. The paired fixture
   checks exact catalog rows and qualified `regprocedure` lookup.
   The same registry now exposes `pg_current_wal_insert_lsn()` at OID
   2852. The paired fixture checks that the insert position advances
   after a logged write and orders at or above the write and flush
   positions. The static standby fixture checks SQLSTATE 55000 and
   the C recovery message and hint for all three position probes.
   The write probe samples the active WAL descriptor under the WAL lock
   and includes the explicit write and durable frontiers. Rove checks
   that a buffered record advances the insert position, that finishing
   output advances the write position, and that flush stays at the
   prior durable frontier. Automatic stream-buffer writes also advance
   the probe. Segment rotation preserves the previous segment's written
   end while the new segment is still buffered. The physical-reader
   suite passed with automatic maintenance disabled on its source,
   keeping the explicit VACUUM replay barrier deterministic.
   `pg_is_wal_replay_paused()` and `pg_get_wal_replay_pause_state()` expose
   their canonical native signatures and descriptions. The paired wire check
   verifies their `pg_proc` rows, visibility, and qualified `regprocedure`
   lookup.
   `pg_walfile_name(pg_lsn)` and `pg_wal_lsn_diff(pg_lsn, pg_lsn)` are
   also registered. The paired check covers the argument OIDs, result
   types, catalog descriptions, visibility, and qualified signatures.
   Paired catalog checks also cover the registered signatures for `chr`,
   `txid_current`, `pg_relation_is_publishable`, and
   `pg_get_statisticsobjdef_columns`.
   The registry also exposes `pg_export_snapshot()` at OID 3809. A
   paired check covers the catalog row and qualified execution in a
   read-only REPEATABLE READ transaction. Pg-lisp still requires that
   transaction mode for snapshot export.
   The paired catalog fixture also verifies the canonical `col_description`
   signature at OID 1216 and its NULL result for an uncommented column.
   The registry exposes `current_database()` at OID 861. Its result and
   the `CURRENT_CATALOG` SQL value use type `name`. The paired fixture
   checks the routine catalog row, both values, and byte-exact result
   descriptions.
   The same fixture verifies `current_schema()` at OID 1402 and type
   `name` for both the function and `CURRENT_SCHEMA`, including NULL
   when the explicit search path is empty.
   `current_schemas(boolean)` exposes OID 1403 and returns the supported
   explicit or effective search path as `name[]`. Paired wire tests check
   inferred Boolean metadata, a binary array result, NULL and empty
   inputs, and explicit ordering with duplicate and missing schemas.
   The role-valued SQL expressions `CURRENT_ROLE`, `CURRENT_USER`,
   `SESSION_USER`, and `USER` also report type `name`. The paired
   fixture checks their values and byte-exact result descriptions for
   the authenticated session role.
   The full paired defaults, CHECK and aggregates fixture passed after
   these type changes, including 1,614 SQL comparisons, extended-wire
   values, concurrency, spill cleanup and a fresh Lisp process reading
   persisted expressions.
   Both arities of `substr` for text and bytea now carry their native
   identities. The paired test checks the four qualified signatures and
   confirms that an untyped string still selects text while a bytea argument
   selects the matching bytea overload.
    All three `width_bucket` signatures now have canonical catalog OIDs.
    Paired checks cover `pg_proc` metadata, polymorphic signature lookup,
    and pinned DROP rejection.
  Broader native inventory and additional catalog columns remain open.
  An inventory pass matched 74 existing scalar signatures without
  registry metadata to live C pg_proc rows. The 34 fixed float and
  integer support functions now expose their canonical OIDs, argument
  types, return types, and descriptions, including generated operator
  descriptions. The paired binary fixture compares every row and also
  checks qualified regprocedure lookup and execution.
  The same fixture now qualifies the 27 fixed numeric signatures,
  including arithmetic, comparison, and scale functions. It compares
  their canonical metadata and descriptions, then checks that qualified
  calls retain numeric scale and return the expected values.
  Five more scalar signatures now expose their canonical identities:
  current_user, session_user, pg_wal_replay_pause, pg_wal_replay_resume,
  and pg_partition_root. The paired fixture checks their catalog metadata
  and regprocedure lookup, and calls the read-only identity and partition
  functions. The remaining matched rows need record, set, variadic,
  or restricted-file metadata qualification.
  pg_partition_ancestors now exposes its scalar SETOF regclass result
  and named OUT argument at OID 3425. The two-input publication table
  function exposes its record at OID 6435. Paired checks cover argument
  modes, OUT names and types, deparsed declarations, and regprocedure
  lookup. The partition fixture also checks the empty set for an
  ordinary relation.
  The one-input publication table function now exposes OID 6119 with
  VARIADIC text[] and its four OUT fields. Paired checks cover provariadic,
  argument modes and deparsed declarations, qualified signature lookup,
  and execution with an explicitly packed empty array.
  The four admitted rewind file signatures now expose their canonical
  routine rows, including strictness, the directory set estimate, and
  stat-file OUT fields. Their catalog ACL text reflects the session's
  visible grants. Paired checks cover the default ACL, a grant to one
  overload, rollback, and NULL execution. Pg-lisp still exposes the
  ACL through its text-array catalog representation.
  pg_stat_get_activity now exposes OID 2022 and PostgreSQL's 31 OUT
  fields. It shares the activity view's admitted-backend snapshot and
  detail-visibility policy. Provisional rows retain their PID and
  application name without an authenticated role OID. Plain transport
  flags and unavailable SSL, GSS, and leader details are projected in
  the corresponding fields. The paired fixture checks all catalog
  fields and the active session projection. This covers all 74 exact
  scalar-registry matches from the inventory pass.
  The repeated live scan found no missing exact native signature among
  descriptors with a C pg_catalog match. The 21 unmatched descriptors
  cover project-specific routines, SQL value aliases, extension functions,
  or intentional alternate sequence signatures. The focused activity
  snapshot test also verifies cross-role redaction.
  The nine ordered pairs of smallint, integer, and bigint expose their
  canonical callable identities, operators, estimators, and B-tree strategy
  entries through the shared comparison registry. Paired checks matched
  all 54 catalog entries, round-tripped their regoperator signatures,
  and evaluated less-than, equal, greater-than, and NULL inputs for
  each procedure.
  The integer B-tree family exposes nine ordering support routines
  and three equal-image entries. Paired checks cover their catalog
  identities, signed extrema, equality and NULL. The smallint
  comparator preserves PostgreSQL's full signed difference.
  The remaining integer B-tree support entries expose sort and skip
  callback identities and seven callable integer `in_range` overloads.
  Range checks match PostgreSQL when the mathematical bound exceeds
  bigint and reject negative offsets with SQLSTATE 22013. The full
  25-row integer support listing matches C in psql 16 and 20devel.
  The catalog now registers canonical regclass signatures for `nextval`,
  `currval`, and both `setval` arities. An explicit regclass argument preserves
  its OID through execution, and the sequence primitives check the identity
  before using the resolved name. The paired fixture checks explicit literals,
  a regclass column expression, and the existing explicit text path. Bare
  prepared parameters now infer regclass. The paired fixture verifies OID
  2205 in ParameterDescription and executes a text-format bind through that
  signature. Both setval arities infer regclass and bigint, with Boolean
  for the three-argument form. Paired binary Bind and result checks verify
  the value returned by setval and the next value consumed. Untyped literals
  now use regclass input and the prepared literal
  cache. A paired test resolves the sequence's numeric OID literal. The Lisp
  view fixtures still pass for sequence and nonsequence dependencies before
  and after immediate restart.
  The paired wire fixture also verifies wrong relation kind (42809) and a
  stale OID after drop/recreate (XX000). An explicit text input then reaches
  the replacement sequence and returns its initial value.
  Stored default and constraint dependency scans recognize typed regclass
  constants. Both engines reject dropping a sequence used by an explicit
  regclass column default without CASCADE, and CASCADE removes the default.
  The Lisp cascade and routine-default fixtures also pass with late-bound
  text defaults preserved.
  Logical bootstrap renders bound regclass defaults by qualified relation name. A
  replay test exports a default written with the source sequence's numeric
  OID, recreates the sequence with a different OID, and verifies that the
  exported table definition advances the replacement sequence. The export
  is byte-identical with `public` present or absent from `search_path`.
  The full transactional catalog fixture passed after the sequence dependency
  and bootstrap changes, before the schema-qualification follow-up.
- [x] Add transactional CREATE OR REPLACE FUNCTION and DROP FUNCTION for
  scalar SQL routines. Verify STRICT/NULL handling, coercion, volatility,
  rollback and restart against C PostgreSQL.
  The transactional catalog wire fixture covers scalar SELECT bodies,
  positional and named arguments, defaults, STRICT, private replacement,
  crash restart and overload-specific DROP. The shared transaction scenario
  also passes on the C reference. The same C fixture restarts immediately,
  rechecks the routine and overload-specific DROP, and verifies volatile
  writes and rejection of writes from a STABLE function.
  CREATE validates the body by default and supports deferred validation
  with `check_function_bodies = off`. The wire fixture also checks failed
  replacement, overload ambiguity and rebind after committed replacement.
  Staging now rechecks that body validation used the same routine
  descriptor that is visible under the writer lock. If a peer publishes
  a different descriptor in between, the operation returns 40001.
  A Rove test covers both absent and replaced baselines and verifies
  that a retry keeps the peer's OID and increments its generation.
- [x] Run multi-statement SQL bodies in the caller's transaction. Add named
  and default arguments, fixed RETURNS TABLE/SETOF results and resumable
  execution. Verify close, cancel, recursion limits and error cleanup.
  Scalar SQL bodies run SELECT, INSERT, UPDATE and DELETE in the caller's
  transaction, with a final SELECT or DML RETURNING result. Shared C and Lisp
  wire tests cover visibility between volatile statements, rollback after
  an error, and rejection of writes in read-only transactions.
  SQL routines with SETOF and fixed RETURNS TABLE now resume a final SELECT
  across bounded Execute. Wire checks cover target-list laziness, FROM
  materialization and spill, snapshot retention across a concurrent commit,
  Close, LIMIT, cancellation, and returning records. For a final DML RETURNING,
  mutations finish before the first result row and the caller can drain the
  spillable result over bounded Execute. A result cast failure on a later row
  aborts the mutation even when the caller uses LIMIT 1, matching C PostgreSQL
  for scalar and set results. The shared wire fixture also verifies shallow
  recursion, SQLSTATE 54001 when scalar and set recursion exceed the limit,
  and successful reuse of the transaction and routines after ROLLBACK TO.
- [x] Share the existing DO runtime with a bounded PL/pgSQL subset covering
  declarations, assignment, flow control, RETURN, PERFORM, SELECT INTO,
  FOUND, RAISE and parameterized dynamic EXECUTE.
  Anonymous blocks and stored scalar functions share these paths. The
  wire fixture compares control flow, STRICT SELECT INTO, FOUND and EXECUTE
  USING with C PostgreSQL, and checks stored PL/pgSQL recovery after restart.
  It verifies that dynamic SELECT INTO finishes all rows, checks variable
  scopes and assignment coercion, and checks invalid statement targets
  during CREATE when body validation is enabled.
  Unlabeled CONTINUE and CONTINUE WHEN target the innermost loop.
  Paired checks cover nested loops, NULL conditions and rejection outside
  a loop.
  Integer FOR supports inclusive bounds, REVERSE, BY, and a private
  int4 loop variable. Paired checks cover one-time bound evaluation,
  variable shadowing, EXIT and CONTINUE, FOUND, invalid steps, overflow
  boundaries, and statement timeout. A generated property checks the
  iteration values and order, and the recovery fixture exercises a
  stored integer FOR after restart.
  Labels on blocks and loops support named EXIT and CONTINUE and optional
  ending labels. Paired checks cover outer-loop control, quoted and
  shadowed labels, invalid targets, and writes preserved by exiting a
  block with an exception handler. The parser requires quotes around
  reserved label names. The recovery fixture exercises a
  labeled FOR. Expressions can read variables through block and integer-FOR
  labels and routine arguments through the function name. Paired checks cover
  repeated labels, shadowed names, and handler variables. Qualified write
  targets work in assignments, SELECT INTO, EXECUTE INTO, DML RETURNING INTO,
  and GET STACKED DIAGNOSTICS. Paired checks include unknown targets and
  attempts to assign to a constant handler variable. Routine invocations
  and anonymous DO blocks also expose their implicit outer labels. Paired
  checks cover qualified FOUND in DO and the SQLSTATEs for EXIT and
  CONTINUE targeting the implicit label. Qualified targets using contextual
  keywords as labels also work, including `get`, `exception` and
  `strict`. A paired check exercises both `INTO strict.x` and
  `INTO STRICT strict.x` and verifies that a reserved qualifier such as
  `"if"` requires quoting.
  Numbered targets such as `$1` update the same argument as its declared
  name. Paired checks cover named and unnamed arguments in assignment,
  multi-target SELECT INTO, EXECUTE INTO and RETURNING INTO. The recovery
  fixture checks a numbered write followed by a named read after restart.
  Quoted aliases such as `"$1"` also resolve when qualified. Paired checks
  cover lexical shadowing, exact spelling for procedural targets, and
  duplicate names that collide with numbered aliases. A quoted formal
  named `"$2"` in a one-argument routine resolves to the first argument
  when read or written. Dynamic DML RETURNING INTO updates the routine's
  argument binding with or without an EXECUTE USING clause.
  A paired subtransaction test verifies that CONTINUE and EXIT preserve
  writes made by dynamic EXECUTE inside exception blocks. A later error
  in an enclosing block still rolls those writes back. Static procedural
  INSERT, UPDATE and DELETE use the existing DML executor and set FOUND
  from the affected row count. Paired checks use local variables, verify
  visibility to the next command and roll back a failed block.
  Static RETURNING INTO assigns the first retained row to procedural
  variables and checks the full affected row count. Paired checks cover
  multiple target variables, assignment
  casts, FOUND, NULL assignment for no rows, STRICT no-data errors,
  and rollback when more than one row is returned.
  Dynamic EXECUTE with DML RETURNING also supports INTO and USING.
  The paired fixture verifies that the non-STRICT form assigns the
  first returned row and completes all writes, STRICT rejects zero or
  multiple rows, and both forms preserve FOUND. The executor retains at
  most one row for procedural INTO while evaluating every RETURNING
  expression. A paired 4,096-row fixture verifies sequence side effects.
  The DML resource fixture exercises procedural INTO under a spill quota.
  Invalid DML result destinations are diagnosed after execution. A paired
  exception probe verifies that row writes roll back, sequence increments
  survive, and static and dynamic commands retain their respective FOUND
  behavior.
- [x] Add EXCEPTION rollback, SQLSTATE matching and diagnostics using real
  subtransactions. Verify nested failures and routine-backed checks and defaults.
  A mutable simple expression in a volatile PL/pgSQL invocation takes a
  fresh statement snapshot. The paired fixture checks that a nested stable
  reader sees the invocation's own writes while the outer SELECT retains
  its original snapshot.
  Exception blocks use the heap, logical change and resource checkpoints
  behind SAVEPOINT. Shared wire tests cover rollback of writes before a
  caught violation, nested rethrow, SQLSTATE classes and stacked diagnostics.
  PL/pgSQL RAISE accepts MESSAGE, DETAIL and HINT options. Paired
  checks cover formatted messages, default SQLSTATE, NULL and duplicate
  options, wire diagnostics, and reading detail and hint after a catch.
  RAISE USING ERRCODE accepts computed SQLSTATEs and supported condition
  names. Paired checks cover handler selection, stacked SQLSTATE,
  invalid codes, the zero code, and conflicting explicit codes.
  RAISE format argument counts are validated when the body is parsed,
  including unreachable branches. Paired tests cover escaped percent
  signs, too few or too many arguments, and CREATE FUNCTION validation.
  The formatter consumes the validated list without copying its spine.
  A paired sequence probe verifies argument evaluation order, escaped
  percent signs and the display of NULL.
  An injected rollback restoration failure preserves its original SQLSTATE
  and bypasses outer handlers after the transaction has aborted.
  Column defaults and CHECK constraints track stored routine references.
  The paired wire fixture verifies replacement, DROP RESTRICT, DROP CASCADE,
  rollback and crash restart on both engines. Logical bootstrap reports an unsupported schema
  while these expressions require routines the subscriber cannot restore.
  Logical routine replication and dependencies from other persistent
  expressions remain open.
  New views persist selected stored routine OIDs and keep their bindings after
  overload additions. Re-expansion uses updated bodies and omitted
  defaults from the same routine. DROP RESTRICT and CASCADE follow view
  edges, including descendant views and sequence cascades through
  routine defaults. Paired checks cover replacement, prepared statements,
  catalog SQL recreation, rollback and set-returning calls. Native
  recovery checks exercise the persisted bindings after restart.
  Catalog SQL keeps set-returning calls in FROM so recreating a view
  preserves FunctionScan materialization and the timing of row errors.
  As in C, recreating a definition can be ambiguous if a later overload
  has the same supplied argument types and the original omits defaults.
  Routine argument defaults bind stored calls by OID. DROP follows their
  transitive dependencies, and the merged catalog is checked before commit.
  Newly analyzed routine defaults, column defaults and CHECK expressions
  resolve omitted inputs from the current version of the bound callee.
  Older table expressions with already-expanded inputs retain those inputs.
  Paired coverage checks DROP RESTRICT, transitive CASCADE, rollback,
  replacement, and a named call reconstructed from catalog output with a
  shadowed builtin explicitly qualified. The
  Lisp fixture repeats those checks after crash recovery. Commit-image tests
  reject dangling bound defaults regardless of which competing edit commits
  first. A sequence referenced by a routine argument default remains
  protected by DROP RESTRICT, including through a column's omitted call.
  Routine DDL captures the sequence OID when analyzing the default and
  checks that identity at commit. Explicit text arguments remain late-bound.
  Local DROP SEQUENCE CASCADE stages sequence, routine and view removals,
  stored table expression changes and explicit publication edits in one
  catalog commit. The paired fixture checks private visibility, rollback,
  commit and surviving late-bound defaults. Native tests also check
  crash recovery and durable publication membership cleanup. A stale
  table-expression plan or a new dependent at commit causes a retryable
  serialization error. Logical capture of these cascades remains open.
  Stored SQL routines with inet and inet[] expose their canonical
  argument and result types. Paired checks cover omitted defaults,
  postfix default display, parameter inference, and binary results.
  A stored PL/pgSQL routine uses a local inet variable, reads a bound
  inet[] at a negative subscript, and returns a fallback for NULL or
  out-of-range elements. Paired checks cover repeated binary Bind.
- [x] Qualify record returns, RETURN QUERY, catalog helpers and bounded
  CALL against upstream PostgreSQL. From the repository root, run
  `python3 src/lisp/t/interop/upstream-routines.py --postgres-bin "$C_BIN" --output results.json`
  with the pinned PostgreSQL bin directory. The fixture checks the digest
  of 118 statements from create_function_sql.sql, create_procedure.sql,
  plpgsql.sql, plpgsql_record.sql and plpgsql_call.sql. It checks 21
  expected errors, primary messages, command tags, wire descriptors, rows
  and notice fields. User-defined result OIDs must match each server's
  own type lookup. Thirteen local controls and separate DROP checks
  exercise strict diagnostics, named result replacement, typed NULLs,
  catalog output, array bounds and dependencies. All passed against
  `4425a0fb36c`. This is a selection of upstream cases. It does not claim
  all PL/pgSQL statements, diagnostic items or transaction control.

  Named result signatures retain the row type OID across catalog reloads.
  Calls derive live fields after DROP COLUMN. OUT parameters remain
  separate. The combined unit run passed 2,237 Rove tests and 1,177 legacy
  checks in 163 cases. Strict compilation passed. The unit compiler used
  an 8 GiB dynamic-space limit after exhausting its default 1 GiB.

  The paired routine run used `routine-performance.py --rows 20000
  --samples 3 --measure-setup` with the pinned C server and a deferred-SIMD
  server image at 9,728 KiB GC threshold. Across 81 pairs, the 27 median
  CPU ratios were 1.65–2.50× C and ready-relative RSS growth was
  1.36–2.02×. Median ready RSS was 13.70–13.89 MiB C and 64.57–64.72 MiB
  Lisp. Whole peaks were 17.62–23.80 and 72.15–78.32 MiB respectively.
  Lisp allocated 0.28–112.26 MiB per workload, highest for UTF-8 CALL.
  See `/var/tmp/pg-p12-p14.XuwS0w/p12/` for the upstream report,
  measurements and summary.
   A paired probe isolated static PL/pgSQL `RETURN QUERY` with fixed
   `RETURNS TABLE` output. C appends successive results in execution
   order, preserves NULL fields, sets FOUND from the rows appended by
   each query, and accepts a bare RETURN. A caught subtransaction error
   preserves rows already appended to the result. Row width and exact
   types are checked at execution even for an empty result, with
   SQLSTATE 42804 and the mismatched column or count in DETAIL.
   In a scalar routine, C rejects RETURN QUERY at CREATE with 42804.
   The initial Lisp probe rejected the set-returning forms at CREATE
   with 0A000 and reported 42601 for the scalar case. The C executor
   transfers rows into a per-invocation tuplestore before returning to
   the caller. Probe logs are under
   `/var/tmp/pg-lisp-p12-return-query-c.MynYsw/` and
   `/var/tmp/pg-lisp-p12-return-query-lisp.K1nVNJ/`.
   Lisp now materializes static SELECT results for fixed-shape PL/pgSQL
   set routines in the spillable row store. The paired probe matches the
   five C cases, including exact diagnostic details. The continuous
   psycopg fixture checks repeated prepared binary binds, a parenthesized
   SELECT, a positional TABLE output variable, and 1,024 rows at 64 KiB
   work_mem. A Lisp immediate restart preserved the routine and its
   prepared binary result. Strict compilation, the targeted client
   scenario, and the paired extended-wire and 1,649 SQL comparisons
   passed. Logs are under `/var/tmp/pg-lisp-p12-return-query-final.XS50Y8/`.
   RETURN QUERY EXECUTE now shares ordinary EXECUTE's query-string
   conversion and USING parameter scope for a single SELECT. The paired
   scenario checks a typed NULL argument, a false FOUND on empty output,
   and catching the named 22004 null-query condition. The ordinary
   EXECUTE and exception fixtures, strict compilation, and the paired
   extended-wire and 1,649 SQL comparisons passed. Logs are under
   `/var/tmp/pg-lisp-p12-dynamic-return-query-final.ne2K11/`.
   The C probe showed that multiple SELECT statements in dynamic text
   append results in order, and a caught DML failure keeps rows already
   appended from RETURNING while rolling back the table changes. A
   DML command without RETURNING reports 42601 before writing. Logs are
   under `/var/tmp/pg-lisp-p12-return-query-command-oracle.lgcwFq/`.
   Static and dynamic RETURN QUERY now accept INSERT, UPDATE, and
   DELETE with RETURNING. Descriptor validation precedes mutation, and
   emitted rows go directly to the procedural result store. The paired
   fixture checks table rollback with retained rows, FOUND after a
   zero-row DELETE, rejection of DML without RETURNING, and descriptor
   validation before evaluating a failing INSERT input. Ordinary SQL
   portals retain their existing buffered RETURNING behavior.
   Strict compilation, the paired client scenario, ordinary EXECUTE
   regressions, 1,649 SQL comparisons, and the paired DML portal and
   recovery suite passed. Logs are under
   `/var/tmp/pg-lisp-p12-dml-return-query-polish.gnkfSa/`.
   RETURN QUERY EXECUTE now runs multiple SELECT and DML RETURNING
   commands in order with one evaluation of USING. Each command runs
   through the existing volatility-aware snapshot handling, so a
   volatile routine can read writes from earlier commands in the same
   string. FOUND reflects all appended rows, including when the last
   command is empty of rows. An empty command string reports 42601.
   The paired client scenario also catches an error from a later command,
   verifies earlier writes inside the block rolled back, and checks that
   rows already appended from those writes remain in the result.
   Strict compilation, the paired client scenario, ordinary EXECUTE
   regressions, 1,649 SQL comparisons, and the paired DML portal and
   recovery suite passed. Logs are under
   `/var/tmp/pg-lisp-p12-multi-return-query.0Ro6gL/`.
    A paired oracle checked additional static and dynamic RETURN QUERY
    inputs. VALUES matched. C also accepted TABLE, SHOW, EXPLAIN,
    output-bearing CALL, and MERGE RETURNING.
    For CALL, C reports a rowless procedure as 42601 and keeps a call
    inside RETURN QUERY atomic (2D000 for a procedure COMMIT).
    Bad argument evaluation takes precedence over a wrong result shape,
    and a stable function rejects CALL with 0A000. See
    `/var/tmp/pg-lisp-p12-return-query-utility-oracle.IZJ6K0/` and
    `/var/tmp/pg-lisp-p12-return-query-call-oracle.iftZlU/`.
    Static and dynamic RETURN QUERY now append output-bearing CALL
    results through the procedure executor. Rowless procedures are
    rejected before argument evaluation, and CALL stays atomic.
    Paired checks cover prepared binary rows, FOUND, dynamic USING
    followed by another query, and rollback of procedure writes.
    Thirty-four creation and execution outcomes matched byte for byte.
    Two missing-procedure cases matched SQLSTATE and primary message,
    with an extra DETAIL on C. See
    `/var/tmp/pg-lisp-p12-return-query-call-qualified.JB1Ch2/`.
    Twelve cold pairs checked 2,000 output-bearing calls per query
    with int4, int8, ASCII127 and UTF-8 data at 64 KiB work_mem.
    All binary results matched C. Median CPU ratios were 3.10×,
    2.65×, 4.00× and 4.66×. Lisp peak RSS was 78–80 MiB
    (4.64–4.76× C), with 9.0–10.8 MiB allocated during the query.
    See `/var/tmp/pg-lisp-p12-return-query-call-benchmark.TEHJc5/`.
    Static and dynamic RETURN QUERY SHOW now return single-setting text
    rows through the ordinary setting lookup. Paired checks cover
    prepared binary results, FOUND, a dynamic SHOW followed by a
    parameterized SELECT, and diagnostic precedence for unknown settings,
      result type mismatch, and non-volatile functions. See
    `/var/tmp/pg-lisp-p12-return-query-show-final.A7OLkp/`.
      The follow-up C probe confirmed three text columns named
      name, setting and description for top-level and procedural
      SHOW ALL. Static and dynamic RETURN QUERY return the same
      rows after PL/pgSQL initialization. A one-column result raises
      42804 with column-count detail, and a stable function raises
      0A000. Ordinary current_setting('all', true) still returns NULL.
      See `/var/tmp/pg-lisp-p12-return-query-show-all-c-oracle.IEbRnz/`.
      Lisp now exposes SHOW ALL for its supported settings through
      simple and prepared SHOW and static and dynamic RETURN QUERY.
      The paired fixture checked all rows on each engine, exact names
      and descriptions for 76 shared settings, and binary portal pulls
      across savepoint rollback and a change to work_mem. Lisp reports
      82 supported settings in the fixture, and C reports 427.
      Restricted settings follow the inherited pg_read_all_settings
      visibility rule. Rove covers that rule and uninstalled defaults.
      See `/var/tmp/pg-lisp-p12-show-all-final-coherent-and-savepoint.nfcfv7/`.
      The follow-up 22-workload routine matrix passed five fresh
      samples per engine with exact binary results. Median CPU was
      1.73–2.96× C and median peak RSS was 3.47–4.98× C.
      See `/var/tmp/pg-lisp-p12-routine-matrix-show-all-qualified.n1WdOU/`.
      Direct whole-row MERGE RETURNING emits named OLD, NEW and target
      records and an anonymous derived-source record. Paired text and
      binary checks matched C for values, NULL row images, type OIDs,
      relation origins, zero attribute numbers and pg_typeof on absent
      OLD and NEW images. See
      `/var/tmp/pg-lisp-p12-merge-whole-row.zKViLu/`.
      A follow-up matched C for named composites crossing a scalar
      subquery and a LATERAL derived projection. Atomic routine
      definitions round-tripped whole-row OLD after a column rename
      and addition. A legacy catalog upgraded successfully and kept
      relation, row-type and array-type OIDs through ALTER TABLE,
      VACUUM FULL, CREATE OR REPLACE VIEW and a crash restart. Stored
      named regtype constants now track relation dependencies. See
      `/var/tmp/pg-lisp-p12-merge-whole-row.HIoUSz/`,
      `/var/tmp/pg-lisp-p12-merge-whole-row-deparse.kF2R2H/`,
      `/var/tmp/pg-lisp-p12-composite-legacy-restart.SC8x6s/`, and
      `/var/tmp/pg-lisp-p12-composite-type-dependency.olZgTn/`.
      A C oracle exercised top-level MERGE and static and dynamic
      RETURN QUERY with UPDATE, INSERT, matched and target-only
      DELETE, and a skipped source row in one statement. It verified
      merge_action(), OLD and NEW aliases, null-extended source
      columns, FOUND, and final table contents. A repeated target
      mutation raised 21000 and rolled back the first change. An
      unreachable WHEN raised 42601, out-of-scope target/source
      references raised 42P01, and rowless RETURN QUERY raised 42601
      without applying the mutation. See
      `/var/tmp/pg-lisp-p12-merge-returning-c-oracle.RKec38/`.
      The independent upstream regression cases live in
      `src/test/regress/sql/merge.sql`. They also cover source-before-target
      expansion of unqualified RETURNING *, named whole-row outputs,
      merge_action() inside a scalar subquery, parameterized SQL routines,
      and procedural RETURNING INTO. The existing Lisp join-driven DML
      path removes duplicate updates and has inner-join presence semantics.
      MERGE needs both unmatched sides and must report repeated target
      mutations separately from repeated matches that take no action.
      The Lisp implementation now matches the C mixed-action fixture over
      simple and prepared binary queries and static and dynamic RETURN QUERY.
      Both direct and scalar-subquery merge_action() return the action for
      each row. Paired concurrency probes matched C for WHEN reselection,
      updates that move a target out of the ON match, concurrent deletion,
      and the repeatable-read serialization error. A refreshed target
      uses the heap claim's visibility horizon for its follow-on mutation,
      while the source and expressions retain the statement snapshot.
      See `/var/tmp/pg-lisp-p12-merge-action.VuTkb9/` and
      `/var/tmp/pg-lisp-p12-merge-concurrent.Q37ECU/`.
      The shared hash join handles complete equijoins and preserves target
      TIDs through spill. Warm 4,096-row integer cases improved from roughly
      5.8 seconds to 0.10–0.12 seconds, versus roughly 0.007 seconds in C.
      The three int4, int8 and ASCII varchar(127) workloads returned the
      expected row counts and final contents at both 4 MB and 64 kB work
      memory. These timings are wall clock and leave the tuning target open.
      See `/var/tmp/pg-lisp-p12-merge-equality-hash.wLjUwj/`.
    Static and dynamic RETURN QUERY EXPLAIN use the ordinary SELECT
    EXPLAIN renderer and its text or JSON result type. The prepared
    binary fixture checked multi-line text, dynamic USING, FOUND and
    JSON against each engine's ordinary plan. Paired diagnostics
    matched for missing relations, stable routines, descriptor
    mismatches and ANALYZE errors. The planners emitted different
    plans as they do for ordinary EXPLAIN. Four cold pairs returned
    2,000 plans per query. Static text used 3.90× C CPU and peaked at
    81 MiB. Dynamic JSON used 5.93× C CPU and peaked at 89 MiB.
    See `/var/tmp/pg-lisp-p12-return-query-explain-final.reqVsU/`
    and `/var/tmp/pg-lisp-p12-return-query-explain-benchmark.5rbE8E/`.
    EXPLAIN checks the caller's volatility after resolving the SELECT
    and before inlining SQL routines. C and Lisp now reject static
    and dynamic EXPLAIN inside a STABLE function before folding an
    unused `1/0` argument, while a missing relation still reports
    42P01. Within RETURN QUERY, TIMING without ANALYZE is validated
    after SELECT analysis and the volatility check. The paired
    static and dynamic cases match C for 22023 in a volatile routine,
    0A000 in a stable routine, and 42P01 for a missing relation.
    Procedural EXPLAIN also checks malformed options after SELECT
    analysis and volatility, with missing FORMAT arguments checked
    during result descriptor resolution. The paired fixture covers
    invalid TIMING with a later duplicate, invalid and omitted FORMAT,
    a missing relation, and a window key that would fail during folding.
    See `/var/tmp/pg-lisp-p12-explain-options-final.ZBRVxl/`.
    Ordinary EXPLAIN retains its parser-time validation. In read-only
    routines, SELECT analysis resolves bootstrap replacements.
    The volatility check rejects EXPLAIN before their bodies are
    planned. Constant window sort keys are also left unevaluated in
    this path after their names and types are checked. Paired client
    traces cover static and dynamic 0A000, volatile 22012, and an
    undefined window key reporting 42703 before the volatility check.
    See `/var/tmp/pg-lisp-p12-window-explain.F1zu3B/`.
    Paired client traces for the bootstrap replacement cover static
    and dynamic 0A000, volatile 22012, and nested 42P01. See
    `/var/tmp/pg-lisp-p12-bootstrap-explain.mq1mdu/`,
    `/var/tmp/pg-lisp-p12-return-query-explain-precedence.SYubIh/`,
    and `/var/tmp/pg-lisp-p12-return-query-explain-timing-final.gV9lRr/`.
    Twelve cold pairs returned 2,000 exact binary rows per query.
    Static TimeZone and work_mem used 3.85× and 3.40× C CPU.
    Dynamic TimeZone used 6.38× C CPU. The existing
    RETURN QUERY SELECT current_setting control used 17.05× C CPU.
    Lisp peaked at 71–73 MiB for SHOW and 87 MiB for the SELECT
    control. See `/var/tmp/pg-lisp-p12-return-query-show-benchmark.hZastS/`.
    At `a845f213803`, 21 fresh pairs each verified one warm-up and
    one timed query of 2,000 binary rows. RETURN QUERY CALL used
    3.23–5.49× C CPU across int4, int8, ASCII127 and UTF-8. Static
    and dynamic SHOW TimeZone used 5.06× and 5.28×. The static
    SELECT current_setting control used 12.83× C CPU and allocated
    14.47 MiB during the timed query. Peak RSS was 4.44–5.79× C.
    See `/var/tmp/pg-lisp-p12-current-return-query-matrix.HBzQ8B/`.
    Clearing only the analysis scope chain for queries without children
    saved 1.15–1.18 MiB across four source-free SELECT cases. All 44
    same-image pairs passed, including nested SELECT, CALL and SHOW.
    Source-free int4 and current_setting CPU rose 10.6% and 6.9%,
    while int8 and ASCII127 changed by less than 1.1%. The cleanup
    shortcut stayed experimental. A separate instrumented census on
    current_setting measured 10.0 ms in analysis, 6.7 ms in physical
    planning and 5.5 ms mapping rows per 2,000 results. The inclusive
    analysis cleanup took 1.3 ms and allocated 1.12 MiB. See
    `/var/tmp/pg-lisp-p12-leaf-analysis-cleanup-ab.PMvGIn/` and
    `/var/tmp/pg-lisp-p12-return-query-phase-census.5BtXrR/`.
    A source-free RETURN QUERY SELECT now uses the normal row projector
    directly when fresh analysis yields a projection of Result and all
    targets can be evaluated without a query plan. Result shape is checked
    before the row is evaluated. Native current_setting reads the live
    setting, and SELECTs with a WHERE clause or child query use the ordinary
    planner. Across 44 same-image pairs, the prototype saved 4.10–4.26 MiB
    of allocation and 22.7–35.3% CPU in the four eligible cases. Nested
    SELECT, CALL, and SHOW exercised the existing paths. See
    `/var/tmp/pg-lisp-p12-direct-source-free-return-query-ab.KnshgC/`.
    The reviewed implementation passed all 2,215 Rove tests and 33 fresh
    C/Lisp pairs with 2,000 exact binary rows each. Both engines read two
    transaction-local TimeZone values and reported 42804 before evaluating
    a missing setting with a mismatched result type. Source-free int4,
    int8, and ASCII127 used 7.98–9.97× C CPU and 5.38–5.42× C peak RSS.
    The setting case used 12.07× C CPU and 5.57× C peak RSS, with 10.36 MiB
    of Lisp allocation. See `/var/tmp/pg-lisp-p12-direct-review-final.pOyrrX/`.
    A loop-local projection prototype reused its types while reading live
    PL/pgSQL variables on every iteration. Across 56 pairs with identical
    loaded code on both arms, the eligible int4, int8, ASCII127, and UTF-8
    cases used 66.4–73.7% less CPU, 17.8–19.5 MiB less peak RSS, and
    7.4–8.3 MiB less allocation. Dynamic SELECT, nested SELECT, CALL, SHOW,
    current_setting, and the original bytea holdout had zero cache hits and
    CPU varied by at most 1.4%. See
    `/var/tmp/pg-lisp-p12-loop-projection-matched-ab.SYsRKb/`.
    The implementation also admits analyzed bytea literals and borrows
    projected payloads through the existing receiver contract. All 42
    fresh C/Lisp pairs returned 2,000 exact binary rows per query. In the
    five eligible cases CPU was 2.04–2.55× C, peak RSS was 4.34–4.38× C,
    and Lisp allocation was 1.00–1.53 MiB. Paired client checks matched
    across changing locals, NULL, lexical shadowing, and overflow. The
    Rove suite passed 2,216 tests. Dynamic SELECT, nested SELECT, and
    current_setting still used 3.35×, 14.37×, and 11.53× C CPU. See
    `/var/tmp/pg-lisp-p12-loop-projection-reviewed.5TcA9i/`.
    A fresh target-only analysis prototype took the regular catalog lock
    and resolved current_setting on every invocation. It did not retain
    a routine selection or a setting value. In 32 matched pairs with
    identical loaded code, the 2,000-row setting case used 35.0% less
    CPU, 13.82 MiB less peak RSS, and 5.96 MiB less allocation. The other
    seven cases had zero hits and changed by at most 4.5% CPU. See
    `/var/tmp/pg-lisp-p12-target-only-setting-ab.JyME3E/`.
    The next 48 matched pairs covered both overloads, a qualified call,
    and dynamic SQL. CPU fell 33.0–39.7% across four static cases and
    14.5% for dynamic SQL, with 5.95–10.39 MiB less allocation and
    8.03–13.91 MiB less peak RSS. The other seven cases varied by at most
    2.7% CPU. See `/var/tmp/pg-lisp-p12-target-only-overloads-ab.1MMpvw/`.
    The implementation passed 36 fresh C/Lisp pairs with 2,000 exact
    binary rows per query. Static setting cases used 6.51–8.40× C CPU and
    dynamic SELECT current_setting used 3.00×. All five setting cases used
    4.70–4.93× C peak RSS. Paired probes matched for transaction-local
    settings and a stored function shadow under an altered search path.
    Result-shape validation still precedes evaluation. See
    `/var/tmp/pg-lisp-p12-setting-targets-reviewed.sPOWdD/`.
    The loop-local cache reuses typed native setting targets while the
    effective routine catalogs and search path match. The same-image
    prototype cut static CPU 52–68% and allocation 69–75% across four
    overload and qualification cases. The integrated version matched all
    52 C/Lisp pairs, including int4, int8, ASCII127, UTF-8 and bytea
    projections and dynamic and nested SELECT controls. The four static
    setting medians were 2.76–3.66× C CPU and 4.39–4.42× peak RSS at
    about 73 MiB absolute. A paired loop switched between native and
    shadowed routines while reading transaction-local TimeZone values.
    See `/var/tmp/pg-lisp-p12-loop-setting-cache-locked-ab.hQTdC2/`
    and `/var/tmp/pg-lisp-p12-loop-setting-cache-final-c.uXi3un/`.
    All 2,219 Rove tests passed, including a cache test that exercises
    private staging, committed catalog publication, portal refresh, and
    native routine relocation. Separate CPU and allocation profiles
    checked 80,000 output rows per case and mode. Repeated SELECT
    preparation remains visible for the nested SELECT control. See
    `/var/tmp/pg-lisp-p12-loop-setting-cache-residual-profile.FQazmX/`.
    The loop projection now admits scalar SELECTs that return exactly one
    projected value and pass the existing literal, variable, and cast
    checks. An alternating same-image trial on nested int4, int8, UTF-8
    and bytea cut CPU 89–92% and allocation 95–97%. All 52 integrated
    C/Lisp pairs matched exact binary results. The six admitted cases,
    including ASCII127 and varchar(127), used 1.18–1.72× C CPU and
    4.36–4.42× peak RSS at 72–74 MiB absolute. Empty and aggregate
    subqueries still used ordinary planning and matched C results.
    See `/var/tmp/pg-lisp-p12-scalar-subquery-loop-ab.gOK4yP/` and
    `/var/tmp/pg-lisp-p12-scalar-subquery-loop-final-c.Mz7izc/`.
    The nested and flat bigint-to-smallint casts exposed a diagnostic
    difference when the value overflows and the declared row type is
    integer. C custom and auto plans reported `22003`; C generic plans
    and Lisp reported `42804`. With a matching smallint result type,
    both engines reported `22003`. The difference is present for flat
    projections as well as scalar subqueries. See
    `/var/tmp/pg-lisp-p12-cast-descriptor-custom-generic.3v1PZs/`.
    Startup and session descriptor lookup use name indexes built from
    the ordered descriptor lists. In 56 same-image pairs, static
    setting CPU fell 2.4–8.8%, and dynamic SHOW CPU fell 7.9%.
    Allocation was effectively unchanged. The production version
    matched all 56 C/Lisp pairs, passed all 2,220 Rove tests, and
    passed config output, numeric settings and settings rollback.
    The async settings fixture timed out at its reload control
    request in the baseline and both trial reruns. See
    `/var/tmp/pg-lisp-p12-setting-descriptor-index-ab.QC0qey/`,
    `/var/tmp/pg-lisp-p12-setting-descriptor-index-final-c.zZiNJX/`,
    and `/var/tmp/pg-lisp-p12-descriptor-async-pair.tGcNQ1/`.
    Both builds passed the async settings fixture with a longer
    reload-only polling deadline. The trial's cold reloads took
    30.6 and 32.9 seconds, beyond the default 15-second deadline.
    See `/var/tmp/pg-lisp-p12-descriptor-async-timeout-controlled.ko8FQQ/`.
    The fixture now gives the two cold reload checks a separate
    deadline. The unwrapped fixture passed on pinned SBCL. See
    `/var/tmp/pg-lisp-p12-async-settings-stock-timeout.8SfCR9/`.
    Scalar RETURN QUERY SHOW now delivers its setting value with the
    one-column text descriptor directly. In 60 same-image pairs,
    static SHOW CPU fell 5.2–9.1% and allocation fell 14.9–16.4%.
    Dynamic SHOW CPU fell 3.5–7.7% and allocation fell 8.6%.
    The result and datatype holdouts matched across 48 C/Lisp pairs.
    Both engines agreed on unknown-setting, volatility and descriptor
    diagnostics and on static and dynamic SHOW ALL. The five timed
    SHOW cases used 4.01–4.90× C CPU and 4.41–4.55× peak RSS. See
    `/var/tmp/pg-lisp-p12-return-query-show-scalar-ab.LuNlTI/`
    and `/var/tmp/pg-lisp-p12-return-query-show-scalar-checked-c.QLmfRA/`.
    The `d8034ef378f` 9.5 MiB deferred-SIMD image passed 21
    fresh pairs of exact utility results at 64 KiB work_mem.
    Output-bearing CALL used 3.02–5.59× C CPU across int4, int8,
    ASCII127 and UTF-8. Static and dynamic SHOW used 4.88× and
    3.85× C, and SELECT current_setting used 2.77× C. Peak RSS
    was 6.06–6.18× C in these source-free cases. These utility
    workloads have a lower C peak than the relation-backed
    routine matrix. See
    `/var/tmp/pg-lisp-p12-utility-routines-current.uPaPGP/summary.txt`.
    Separate 50,000-row CPU and allocation profiles passed exact
    results for all seven utility cases. Across the four CALL cases,
    repeated preparation accounted for 41–50% of CPU samples and
    69–78% of allocation samples. The static CALL cache admits
    direct routine-argument reads. These fixtures use loop-local
    reads, a widening cast or typed literals, so they prepare on
    each iteration. See
    `/var/tmp/pg-lisp-p12-utility-routine-profile.9V235d/`.
    The loop-local CALL cache retains normally resolved plans while
    the lexical frame, routine catalogs, search path and collation
    match. Direct local values are read on every invocation, and
    only checked widening integer casts and typed literals are
    admitted. Across 21 trios, int4, int8, ASCII127 and UTF-8 CALL
    used 0.95–1.71× C CPU and saved 6.34–6.70 MiB of allocation
    each. Peak RSS still used 4.13–4.16× C. The paired client
    also verified changing local values, NULL, a Unicode literal
    and INOUT in repeated prepared binary execution. See
    `/var/tmp/pg-lisp-p12-loop-call-ab.1HITeO/summary.txt` and
    `/var/tmp/pg-lisp-p12-loop-call-interop.xeVPQV/result.log`.
    The reviewed source repeated those 21 trios. CALL used
    0.94–1.73× C CPU and 4.17–4.20× peak RSS. The other
    utility cases returned exact results and allocated the same
    amount within 0.001 MiB. The paired procedure regression
    passed on both engines. See
    `/var/tmp/pg-lisp-p12-loop-call-final.ieFe2z/summary.txt`
    and `/var/tmp/pg-lisp-p12-loop-call-final-interop.GOeEPz/result.log`.
    The clean tmpfs workflow at `c5128416b60` passed 189 psql20
    cases and 182 psql16 cases with seven matching diagnostics per
    engine. All six repeat FREEZE runs inserted zero WAL bytes.
    See `/var/tmp/pg-lisp-p12-loop-call-local-workflow.Sw2J5q/`.
    Following C's SPI snapshot rules for standalone SHOW, static
    RETURN QUERY SHOW skips statement snapshot acquisition. A single
    SHOW in dynamic RETURN QUERY skips the inner acquisition after
    evaluating the SQL string and USING. Multiple commands retain
    their ordinary snapshot handling. Across 24 trios, static
    TimeZone and work_mem used 34% and 61% less CPU, and dynamic
    TimeZone used 24% less. All three allocated 0.50–0.59 MiB less
    per 2,000 rows. Static TimeZone still used 4.72× C CPU and all
    three exceeded peak RSS. Paired checks passed for changing
    settings and for diagnostic precedence. See
    `/var/tmp/pg-lisp-p12-show-snapshot.ls9eYS/summary.txt` and
    `/var/tmp/pg-lisp-p12-show-snapshot-interop.mPQ21M/result.log`.
    The clean tmpfs workflow at `2d055dee43d` passed both client
    matrices, restart and promotion checks, and all six repeat
    FREEZE runs wrote zero WAL. See
    `/var/tmp/pg-lisp-p12-show-local-workflow.XHnWht/`.
    The static SHOW executor can read its shared syntax without
    copying it. The first 24 trios matched exact results. Static
    TimeZone and work_mem each saved about 0.19 MiB per 2,000 rows.
    Their median CPU ratios against C were 2.44× and 2.23×, and
    their peak RSS ratios remained above 4×. The TimeZone trials
    avoided collections that cost 1.33–1.48 ms in the baseline.
    All 2,234 Rove tests passed. An instrumented REPL check reused
    one static SHOW form across a TimeZone change and matched all
    27 SHOW ALL rows. It observed zero syntax copies or mutations.
    Another 24 trios reproduced the allocation savings and put
    TimeZone at 2.35× C CPU. Work_mem used 2.31× C and was within
    3% of the Lisp baseline in the repeat. See
    `/var/tmp/pg-lisp-p12-show-borrowed-ast.nePqS2/summary.txt`
    and `/var/tmp/pg-lisp-p12-show-borrowed-repeat.JMytLZ/summary.txt`.
    The paired SHOW client fixture passed against the exact
    commit `b2b6e4b2d06`, including prepared binary results, live
    settings, SHOW ALL and error precedence. See
    `/var/tmp/pg-lisp-p12-show-committed-interop.SouNtZ/result.log`.
    The full clean tmpfs workflow at the same commit passed both
    client matrices, strict compile, portal and window checks,
    restart and promotion, and all six zero-WAL repeat FREEZE
    cases. See `/var/tmp/pg-lisp-p12-show-committed-workflow.nYEaYn/`.
    A REPL probe skipped startup-root capture for names outside the
    startup descriptor index. Nine built-in, custom and missing
    names matched with ambient and explicit roots. TimeZone CPU
    savings were about 0.04 ms per 2,000 lookups. The trial added
    work for installed startup settings and left allocation flat.
    The existing lookup stays in place.
    A follow-up tried reusing the input name when case folding would
    leave it unchanged. All 80 same-image pairs matched exact results.
    Several setting and SHOW cases allocated 2.3–7.5% less, while
    setting CPU medians changed by −2.8% to +3.4% and peak RSS moved
    by less than 0.3%. The normalization change stays experimental.
    See `/var/tmp/pg-lisp-p12-setting-normalization-ab.LnNk2w/`.
    The invocation's two-entry scanner cache now also holds raw
    templates for single SHOW and source-free SELECT statements with
    stable syntax. Each execution gets an owned syntax tree, and the
    two parser modes retain independent templates. USING values and
    catalog resolution remain live. In 80 same-image pairs, eight
    admitted dynamic workloads cut CPU 9.7–28.4% and allocation 1.5–9.9%.
    All 64 fresh C/Lisp pairs matched, including int4, int8, ASCII127,
    UTF-8 and bytea holdouts. Alternating types and both parser modes
    matched C, as did an anonymous block using repeated EXECUTE.
    All 2,221 Rove tests passed, including mutation and ownership checks.
    PL/pgSQL source compilation bypasses parsed templates so numbered
    placeholders use its own parser context, still reusing scanner output.
    Some dynamic cases still exceeded 3× C CPU and all exceeded the
    peak RSS target. See `/var/tmp/pg-lisp-p12-dynamic-raw-syntax-cache-ab.4dpWYD/`
    and `/var/tmp/pg-lisp-p12-dynamic-raw-syntax-owned-c.UeuClN/`.
    Allocation profiles at 20,000 result rows attributed 65.9% of
    RETURN QUERY SELECT current_setting samples to SELECT planning,
    and 33.1% of dynamic SHOW samples to parsing the command.
    SELECT preparation included 21 of 54 CPU samples and dynamic
    parsing included 7 of 21. PostgreSQL SPI saves the static plan
    but prepares dynamic strings on execution. Lisp currently binds
    procedural variables as typed constants during SELECT analysis.
    Reusing a static plan requires live bindings for those values and
    validation of the routine and relation dependencies. See
    `/var/tmp/pg-lisp-p12-return-query-profile.1HouVY/`.
    An invocation-local lexer trial reused tokens for the last
    identical dynamic SQL string up to 4,096 characters. The parser
    still built fresh syntax and USING values were evaluated on every
    execution. Two thousand direct reparses matched across comments,
    quoting, Unicode, casts, parameters and a CREATE VIEW. Eighteen
    paired workload runs matched exact binary rows. Median CPU fell
    3–7% across dynamic SHOW, int4, int8, ASCII127 and multi-statement
    SQL, with 0.6–2.1 MiB less allocation. Peak RSS fell up to 2.1 MiB.
    The static SHOW holdout allocated the same amount. See
    `/var/tmp/pg-lisp-p12-return-query-token-cache-ab.f810mV/`.
    Two recent entries share that scanner output across dynamic
    executions in one procedural invocation. The lexer cache owns
    its SQL text and still builds a fresh parser for every execution.
    In ten REPL trios, two entries saved 0.56 MiB of allocation on
    alternating SQL. Every distinct short query added 0.11 MiB over
    2,000 executions, and long queries bypassed the cache. All
    twenty-one cold trios matched C on exact binary results. Relative
    to the prior Lisp build, CPU fell 23% for repeated SHOW, 18% for
    alternating SHOW and 2–6% for repeated int4, int8 and ASCII127.
    Long queries used 5% more CPU with essentially flat allocation.
    Candidate RSS fell 3.9–12.8 MiB including the uncached controls.
    See `/var/tmp/pg-lisp-p12-return-query-varying-token-cache.b4qqYO/`
    and `/var/tmp/pg-lisp-p12-return-query-token-cache-cold.fM6VQi/`.
    The paired binary fixture reused identical SQL with different USING
    types and values through EXECUTE INTO and RETURN QUERY. Repeated
    dynamic calls also selected the current routine under an alternating
    search_path. A Rove check covered source mutation, eviction, the
    length limit and retry after a lexer error. See
    `/var/tmp/pg-lisp-p12-dynamic-token-cache-client.myCMgn/`.
    TABLE now uses the wildcard SELECT path, including in static and
    dynamic RETURN QUERY. Prepared binary checks covered qualified
    names, ONLY, explicit *, CTEs, set operations, scalar and derived
    subqueries, views, and matched SQLSTATEs for malformed statements.
    It shares the existing SELECT limits on inheritance, three-part
    relation names and locking clauses. See
    `/var/tmp/pg-lisp-p12-table-select-final.mfQTa0/`.
    Six cold pairs returned exact binary rows for ordered TABLE with
    20,000 int4, int8 and ASCII127 rows at 64 KiB work_mem. Median CPU
    was 27.24–37.52× C and peak RSS was 4.46–5.01×. See
    `/var/tmp/pg-lisp-p12-return-query-table-benchmark.Bfbogz/`.
    Removing ORDER BY preserved all 20,000 rows and reduced Lisp
    allocation to 35.9–74.5 MiB. Lisp still used 169–256 ms of CPU
    against 3.2–5.2 ms in C. The unordered control leaves result
    materialization and delivery as substantial costs. See
    `/var/tmp/pg-lisp-p12-return-query-table-unordered-control.4FGnl2/`.
    Allocation profiles of the unordered query attributed 46–63% of
    sampled allocation to routine spool writes and 35–42% to reading
    compact rows. Spool writes accounted for 20 of 42 int4 CPU
    samples, 22 of 41 int8 and 32 of 64 ASCII127. Keeping the fixed
    PL/pgSQL result descriptor once and spooling only value vectors
    matched all 12 same-image pairs at 64 KiB and 4 MiB. CPU fell
    88–92% across the three formats. Allocation fell 28 MiB for
    both integer widths and 56 MiB for ASCII127. Peak RSS fell
    17–18 MiB for integer cases and was essentially flat for
    ASCII127. See
    `/var/tmp/pg-lisp-p12-return-query-table-materialization-profile.4nRNRm/`
    and `/var/tmp/pg-lisp-p12-return-query-fixed-record-spool-ab.xmRB2p/`.
    Fixed-shape PL/pgSQL result spools now retain the validated
    descriptor once and reconstruct records on in-memory or spilled
    replay. Rove verified both storage paths and ownership across
    subsequent pulls. The paired client fixture checked binary output
    for 2,050 caller-shaped rows from both RETURN NEXT and RETURN QUERY,
    along with the declared TABLE result and earlier routine cases.
    All 2,193 Rove tests passed. See
    `/var/tmp/pg-lisp-p12-fixed-record-spool-client.n8r3SZ/`.
    All 20 cold trios matched exact binary results against C. The
    compiled change cut unordered CPU 87–90% at both work budgets
    and ordered CPU 79% at 64 KiB. Allocation fell about 28 MiB
    for either integer width and 55–56 MiB for ASCII127. Unordered
    peak RSS fell 5.2–8.2 MiB. The scalar result control varied by
    2% in CPU and 0.12 MiB in peak RSS with flat allocation.
    Composite cases still used 5.47–7.48× C CPU and 3.70–4.92× peak
    RSS. See `/var/tmp/pg-lisp-p12-fixed-record-spool-qualified-cold.BgFSKS/`.
    After descriptor deduplication, allocation profiles attributed 72%
    of int4 and 92% of ASCII127 samples inclusively to the generic
    FROM set-returning projection. A REPL trial reused the existing
    scalar FROM shortcut for fixed records when the projection
    selected every field in order. All 12 pairs returned the same
    binary rows and the candidate took the shortcut in every run.
    CPU fell 5–21%, allocation fell 2.1–2.2 MiB, and integer peak RSS
    fell about 2 MiB. ASCII127 peaks varied by at most 0.2 MiB.
    See `/var/tmp/pg-lisp-p12-return-query-table-fixed-record-profile.6tUuPz/`
    and `/var/tmp/pg-lisp-p12-return-query-record-projection-retry.1G5pbn/`.
    The compiled FROM shortcut admits only a full, in-order projection
    of a fixed materialized record. The paired client fixture covers
    declared and caller-supplied records, result spill, reordered
    outer output and ordinality. All 2,194 Rove tests and 20 cold
    trios against C passed. Unordered CPU fell 7–23% and peak RSS
    fell 1.3–2.6 MiB. Ordered int4 had one slower cold sample, but
    five additional balanced same-image pairs at 64 KiB gave median
    ordered CPU changes of −9%, −7% and −1% for int4, int8 and
    ASCII127. Unordered composite CPU still used 4.45–5.42× C.
    See `/var/tmp/pg-lisp-p12-direct-record-from-client.6Nvsss/`,
    `/var/tmp/pg-lisp-p12-direct-record-from-cold.ZSXkwf/` and
    `/var/tmp/pg-lisp-p12-return-query-record-projection-ordered-check.VHyJyA/`.
    A follow-up REPL trial handed owned value vectors directly from
    PL/pgSQL to the fixed-descriptor spool. It matched all 12 paired
    binary outcomes and saved 0.58–0.63 MiB of allocation. Median CPU
    varied from 3% lower to 23% higher, so the trial stayed
    experimental. Longer profiles of the shipped path sampled heap
    deformation, spool encoding, decoding and accounting, and binary
    row delivery. Compact spool writes accounted for 9 of 37 int4
    CPU stacks, 5 of 37 int8 and 6 of 63 ASCII127. Reads accounted
    for 4, 5 and 9 stacks respectively. See
    `/var/tmp/pg-lisp-p12-return-query-direct-spool-values.FzTxCs/`
    and `/var/tmp/pg-lisp-p12-return-query-table-direct-from-profile.1dcH9I/`.
    A REPL quota-counter comparison verified per-file and total byte
    counts in five runs of 2,097,152 writes per pattern. Mutable
    counters and a last-path cache saved roughly 1–2 ns per update
    over the current hash update for burst and alternating patterns.
    That saves tens of microseconds at 20,000 rows, so quota
    accounting kept its current representation. The same allocation
    profiles attribute 28.1% of ASCII127 samples and 12.5–12.6% of
    integer samples to copying fixed return rows. That copy protects
    rows retained in memory. Once the compact spool has opened its
    output file, it encodes each new row synchronously and need only
    borrow its payload during that call.
    Fixed PL/pgSQL result rows now use that borrowing contract.
    A mutable producer fixture verifies memory retention, immediate
    spill, and a spill after one retained row. The paired client
    matrix and all 2,195 Rove tests passed. In 96 alternating
    same-image pairs at 20,000 rows, 64 KiB spill cases used 7.9–9.5%
    less CPU across int4, int8, ASCII127 and bytea127. At 4 MiB,
    paired medians ranged from 4.9% lower to 0.1% higher. Allocations
    fell by 0.59–3.94 MiB per run. Separate pinned cold images used
    less peak RSS in all eight cases, but CPU medians were mixed.
    The pinned cold trial still used 3.71–5.62× C CPU and
    3.70–4.58× C peak RSS. See
    `/var/tmp/pg-lisp-p12-borrowed-row-pinned.LlMutl/` and
    `/var/tmp/pg-lisp-p12-borrowed-row-warm.QPHA1Q/`.
    Materialized FROM scans consume the fixed PL/pgSQL row vectors
    directly. The iterator reports that result shape to the scan so
    callers that use SQL record datums still receive their descriptors.
    At 20,000 rows, 96 paired pulls with one image saved 0.59–0.62 MiB
    of allocation per query. Paired median CPU fell 0.5–3.4% across
    int4, int8, ASCII127 and bytea127 at 64 KiB and 4 MiB.
    The 24 pinned cold trios reduced median CPU 1.5–21.0% versus the
    prior Lisp image. Cold peak RSS ranged from 4.75 MiB lower to
    1.68 MiB higher. The wide cases already started the measured
    SELECT about 1.5–1.6 MiB higher. The cold trial used 4.10–5.89× C
    CPU and 3.71–4.41× C peak RSS. The 2,196 Rove tests and paired
    client matrix passed. See
    `/var/tmp/pg-lisp-p12-fixed-vector-replay-warm.NkVjG5/`,
    `/var/tmp/pg-lisp-p12-fixed-vector-replay-cold.sRoTS2/`, and
    `/var/tmp/pg-lisp-p12-fixed-vector-replay-client.tAm1oz/`.
    RETURN QUERY SELECT now borrows the scan vector for an exact
    identity projection, reusing the scan buffer where supported.
    The receiver finishes copying or encoding the row before the next
    pull. Paired binary tests cover a filtered scan, NULL, FOUND on
    an empty result, and a 72,000-byte text value. In 96 alternating
    same-image pairs at 20,000 rows, CPU fell 9.4–15.5% and allocation
    fell 0.90–1.53 MiB for int4, int8, ASCII127 and bytea127 at
    64 KiB and 4 MiB. The 24 pinned cold trios reduced CPU 4.2–30.5%
    and peak RSS 0.68–7.81 MiB relative to the prior Lisp image.
    The candidate still used 3.27–5.65× C CPU and 3.69–4.24× C
    peak RSS. See
    `/var/tmp/pg-lisp-p12-return-query-borrow-scan-warm.ndYVVr/` and
    `/var/tmp/pg-lisp-p12-return-query-borrow-scan-cold.KMbey8/`.
    Sealed sequential compact spools now read into the existing
    replay buffer a block at a time. The reader accounts bytes as
    complete frames are delivered and returns to stream replay at
    the first textual fallback. A fixture crosses a block boundary
    before the fallback and checks exact rows and byte totals.
    In 24 pinned cold trios, all six spilling cases at 20,000 rows
    used 1.0–9.6% less CPU for int4, int8, ASCII127 and bytea127.
    Allocations were flat and peak RSS changed by at most 0.21 MiB.
    The nonspilling 4 MiB integer controls used 3.1% and 12.4%
    more CPU in cold images. The same-image control medians differed
    by −1.4% and +1.8%, with neither control entering block replay.
    In the cold trial, CPU was 2.76–4.64× C and peak RSS was
    3.68–4.26× C. See
    `/var/tmp/pg-lisp-p12-compact-block-replay-warm.fn8Spa/` and
    `/var/tmp/pg-lisp-p12-compact-block-replay-cold.x9obUz/`.
    Buffering writes to sealed routine spools preserved exact binary
    results and per-row quota checks. Cold CPU nevertheless rose
    10.6–16.9% in the 64 KiB int4, ASCII127 and bytea127 cases and
    fell 11.1% for int8. Allocation was flat. The write trial was
    removed. See `/var/tmp/pg-lisp-p12-compact-spool-write-cold.ujjmGD/`
    and `/var/tmp/pg-lisp-p12-compact-spool-write-warm.Unn3i5/`.
    Replay now reports data corruption if the spool reaches EOF
    before its recorded row count. The truncation fixture cuts a
    sealed compact spool between frames and checks both block
    replay and the bookmarked stream reader.
    A fresh unbounded wire execution can borrow validated UTF-8
    fields from a spilled fixed PL/pgSQL result when the outer
    projection passes the whole record through directly. The
    DataRow writer consumes each borrowed field before the next
    pull. Paired text and binary checks cover ASCII, multibyte
    labels, an oversized fallback and an outer predicate that uses
    the text value. In 42 pinned cold trios, 127-character Unicode
    payloads used 18.5–27.6% less CPU and 8.83–10.29 MiB less
    allocation per 20,000 rows. ASCII127 saved 1.52–1.55 MiB
    with cold CPU within 1.3% of baseline. Unicode cases used
    3.32–4.45× C CPU and 3.03–3.74× C peak RSS. See
    `/var/tmp/pg-lisp-p12-routine-wire-spill-warm.Wgqnov/` and
    `/var/tmp/pg-lisp-p12-routine-wire-spill-cold.qyBrcl/`.
    Terminal fixed PL/pgSQL result producers now preserve inline
    UTF-8 through eligible heap projections and compact spill. The
    planner excludes columns used as SQL values, and the general
    spill format still writes text. The masked octet charge matches
    the previous ASCII string charge. In 42 pinned cold trios the
    producer trial reduced CPU by 22.1–30.7% across six Unicode
    cases and allocation by up to 5.39 MiB per 20,000 rows. Unicode
    cases used 2.60–3.18× C CPU and 3.02–3.74× C peak RSS. The same-image
    ASCII127 paired medians improved by 1.7% and 2.9% across the two
    memory budgets. The integer and bytea paired medians varied by
    −0.5% to +1.8%. See
    `/var/tmp/pg-lisp-p12-routine-source-wire-warm.9C813c/` and
    `/var/tmp/pg-lisp-p12-routine-source-wire-cold.DIXXfB/`.
   A separate C probe found that RETURN NEXT assignment-coerces scalar
   values and keeps FOUND unchanged. TABLE routines use bare RETURN NEXT
   to copy the current output variables. C rejects an expression for a
   routine with OUT parameters and requires an expression for a scalar
   set. Oracle logs are under `/var/tmp/pg-lisp-p12-return-next-oracle.5wdEW7/`.
   Lisp implements RETURN NEXT for scalar sets and fixed TABLE output.
   Scalar values use procedural assignment coercion. Bare RETURN NEXT
   copies TABLE output variables from the invocation, even if a nested
   block shadows their names. The client scenario checks NULLs, FOUND,
   one-column and composite output, rows retained across a caught
   exception, and C's compile-time diagnostics. Input names and output
   ordinals share the same duplicate-alias check.
   Strict compilation, the paired client scenario, 1,649 SQL
   comparisons, and the DML portal and recovery suite passed.
   Logs are under `/var/tmp/pg-lisp-p12-return-next-final.WKbNtg/`.
   The C probe verified that a single PL/pgSQL function returning SETOF
   record can accept
   different column definition lists per call. A mismatched type reports
   42804, a missing FROM definition list reports 42601, and a
   target-list call using RETURN QUERY reports 0A000 because it needs
   materialize mode. Logs are under
   `/var/tmp/pg-lisp-p12-record-shape-oracle.5LS6SO/`.
   Lisp now carries typed FROM column definitions per call into
   PL/pgSQL SETOF record execution. The paired client fixture verifies
   two shapes for one stored function, prepared binary descriptions,
   missing and redundant definition errors, RETURN NEXT with composite
   NULLs and typmod mismatches, and recreation of a view with typed
   function columns. Strict compilation, 1,649 paired SQL comparisons,
   and the paired DML portal and recovery suite passed. Logs are under
   `/var/tmp/pg-lisp-p12-record-shape-final.6xTIjh/`.
   LANGUAGE SQL SETOF record now supports caller-defined shapes for
   final SELECT and DML RETURNING. Separate output columns use
   assignment coercion, including destination typmods. A single
   composite expression follows C's binary descriptor matching.
   Target-list calls can infer the record fields from the SQL result.
   The paired fixture checks prepared binary metadata, varchar
   overflow, width and type mismatch diagnostics, and one-column DML
   output. Whole-row expressions now carry source typmods, so a
   PL/pgSQL RETURN NEXT of a table row matches a constrained caller
   column. Strict compilation, fixed SQL set regressions, 1,649 paired
   SQL comparisons, and the DML portal and recovery suite passed.
   Logs are under `/var/tmp/pg-lisp-p12-sql-record-shape.u2LkBW/` and
   `/var/tmp/pg-lisp-p12-sql-set-regression.nxD3uC/`.
   Scalar SQL and PL/pgSQL record functions now also accept typed FROM
   column definitions. SQL SELECT consumes the first result, SQL DML
   completes all mutations, and PL/pgSQL checks the returned descriptor
   against the caller's shape. The paired fixture checks NULL rows,
   assignment and binary coercions, descriptor errors, and recreation
   from the rendered view. Packed SQL results consult the built-in
   binary cast catalog, including regclass to oid. Scalar and set record
   views survived an immediate restart and recreated with typed columns.
   Strict compilation, fixed scalar and set SQL routines, ordinary
   EXECUTE regressions, 1,649 paired SQL comparisons, and the DML portal
   and recovery suite passed. Logs are under
   `/var/tmp/pg-lisp-p12-scalar-record-shape.EUKMSP/`.
     Input-only SQL and PL/pgSQL procedures support CREATE, replacement,
     DROP, and CALL within the invoking transaction. The paired client
     fixture covers the rowless CALL command tag, prepared binary and
     inferred parameters, named and defaulted arguments, rollback, and
     prepared calls after a replacement. Catalog checks cover prokind,
     the void type, and the argument, result, and definition deparsers.
     Functions and procedures share signature identity and reject calls
     or replacement through the wrong routine kind.
     The fixture checks that a native function can win overload lookup
     ahead of a same-signature public procedure and that unqualified
     DROP PROCEDURE preserves a same-name function. A committed SQL
     procedure retained its default and executed after an immediate restart.
     Adding an overload preserves the existing prepared CALL selection.
     A fresh CALL selects the new overload when its input is a better
     match. Routine body execution keeps its bindings separate from the
     prepared CALL's argument selections.
     The paired routine, defaults, and DML portal checks passed. Logs are
     under `/var/tmp/pg-lisp-p12-prepared-call.tL7xis/`.
     The typed-record changes also preserve scalar FROM casts and their
     WITH ORDINALITY view definitions. The paired fixture creates, deparses,
     and executes the rendered view containing `int4('7')`.
     Strict compilation and the source-loaded client matrix passed with
     psql 20 and 16 on both engines. There were 186 successes per engine
     with psql 20, and 179 successes plus seven expected diagnostics per
     engine with psql 16. The authentication-timeout case was deferred.
     Reports are under `/var/tmp/pg-lisp-p13-ordinality-matrix.q6jmU3/`.
     String-body SQL routines and PL/pgSQL blocks can invoke input-only
     procedures in the caller's transaction, including through PL/pgSQL
     EXECUTE with USING. The paired fixture checks argument scoping,
     rollback inside a caught exception, one outer command completion,
     and C's rejection of CALL in a non-volatile function. Strict
     compilation and the procedure, ordinality, and existing procedural
     regressions passed. Logs are under
     `/var/tmp/pg-lisp-p12-nested-call-checked.znqIU0/`.
     The paired fixture confirms PostgreSQL rejects nested CALL in an
     unquoted SQL body with 0A000. pg-lisp reports the same diagnostic.
     The procedure and ordinality regressions passed again. Logs are
     under `/var/tmp/pg-lisp-p12-atomic-reference.Q4JGHl/`.
     Procedure-specific ALTER and COMMENT use the existing routine catalog
     transaction. The paired fixture renames a procedure, verifies its
     OID and comment, and invokes it by the new name. Cold compilation,
     the paired procedure fixture, and existing routine regressions passed.
     Logs are under `/var/tmp/pg-lisp-p12-procedure-ddl.EGDJeB/`.
     Native CONCAT now shares variadic argument analysis with the JSON
     constructors and text output with CONCAT_WS. It is registered at
     PostgreSQL's native OID, so CALL resolves the function and reports
     the wrong-routine-kind diagnostic. The paired fixture checks mixed
     value types, NULLs, a packed variadic array, binary result delivery,
     and catalog lookup. Cold compilation and the procedure and routine
     regressions passed. Logs are under
     `/var/tmp/pg-lisp-p12-native-concat.VSTq6m/`.
     CALL accepts the explicit VARIADIC marker and resolves native
     functions at their declared packed arity. The paired fixture
     checks a regular procedure argument with the marker, the wrong-kind
     error for one packed native argument, and 42883 for an additional
     operand before the marker. It also checks the native CONCAT catalog
     description. Strict compilation and paired procedure and routine
     regressions passed in `/var/tmp/pg-lisp-p12-variadic-final.nVjlER/`.
     The preceding paired client matrices passed 186 scenarios per engine
     with psql 20 and 179 plus seven expected errors with psql 16,
     with the authentication-timeout case deferred. Reports are under
     `/var/tmp/pg-lisp-p13-variadic-matrix.1L8Y7n/`.
     CALL analysis uses a separate expression context. The paired
     regression checks C's diagnostics for prohibited subqueries,
     aggregates, window functions, and set-returning arguments, along
     with the explicit-cast hint for an ambiguous overload. Strict
     compilation and the procedure and routine regressions passed.
     Logs are under `/var/tmp/pg-lisp-p12-call-diagnostics-final.eBhwab/`.
     A C oracle for output parameters established that procedure identity
     uses only IN and INOUT inputs, while CALL matches declarations in
     their full order, including OUT. OUT operands participate in type
     resolution but are not evaluated. An interleaved IN/OUT/INOUT/OUT
     procedure returned exactly one row with the output fields in
     declaration order through positional, named, and binary prepared
     calls. Even a single OUT field uses the record catalog result type.
     Unnamed output fields are labeled column1, column2, and so on.
     A defaulted INOUT argument may be omitted. An OUT argument after a
     defaulted input is rejected with 42P13. A DROP PROCEDURE signature
     without mode markers can be ambiguous between input-only and
     all-argument matches. An explicitly marked signature selects the
     input identity. These cases are pending Lisp implementation.
     The catalog descriptor now stores optional declaration-order
     parameter modes. The codec preserves interleaved declarations
     without changing the input signature or legacy entries. pg_proc
     projection and argument deparsing use the same declaration
     layout. Two focused Rove catalog checks, cold compilation, and
     the paired input-only routine fixture passed. SQL admission and
     execution for procedures with outputs remain open. Logs are
     under `/var/tmp/pg-lisp-p12-output-catalog.wYs2vn/`.
     CALL analysis can now bind a catalog procedure with output
     parameters. It uses declaration order for overload selection,
     then restores the input-only catalog identity and removes OUT
     operands from execution. Focused Rove checks cover positional and
     named interleaving, type inference for an OUT placeholder, and
     ignored division-by-zero operands. Strict compilation and paired
     input-only regressions passed. SQL creation of output procedures
     and result-row delivery remain open. Logs are under
     `/var/tmp/pg-lisp-p12-output-binding.Q7pXpn/`.
     SQL-language procedures with OUT and INOUT now work through CREATE
     PROCEDURE and simple or extended CALL. The paired fixture checks
     field names and types, text and binary formats, defaulted INOUT
     parameters, the catalog default ordinal, and ignored OUT expressions.
     The first row is returned from multi-row SQL bodies. An atomic output
     procedure survived immediate restart and returned its row in binary.
     Raw Execute with limit one suspended after the row, then resumed
     with CALL completion and no repeated invocation. Strict compilation
     and existing routine regressions passed. Logs are under
     `/var/tmp/pg-lisp-p12-sql-output-wire-final.EBJqzq/`.
     Unmarked DROP, ALTER and COMMENT procedure signatures now match
     either the input types or the full declaration. Paired checks
     cover the ambiguity between both identities and between two
     full declarations, including DROP IF EXISTS. Explicit mode markers
     use input identity. DROP ROUTINE also handles a table-returning
     function identified by its full declaration. Evidence is under
     `/var/tmp/pg-lisp-p12-output-full-signature.yffG3V/`.
     A bound CALL portal retains its procedure OID and analyzed arguments.
     The paired wire test covers a rename followed by name reuse,
     replacement with a new body and default, and drop followed by
     recreation. The original portal retains the admitted default and
     executes the current body for its OID. Rebinding sees the new default.
     A dropped operand routine reports its missing OID. After rolling
     back to a savepoint, the failed portal stays unusable and a fresh
     Bind succeeds. A completed rowless portal also reports the named
     55000 diagnostic on repeated Execute. Focused logs are under
     `/var/tmp/pg-lisp-p12-bound-call-final.h5TPob/`. The full paired
     SELECT, DML and CALL portal fixture passed with logs under
     `/var/tmp/pg-lisp-p12-bound-call-full-wire.KBZ1ZN/`.
     Standalone CALL and DO now support procedural COMMIT and ROLLBACK,
     including AND CHAIN and direct nesting through CALL or DO. Each
     boundary retires the previous snapshot and starts a fresh segment
     without discarding the active procedural frame or wire portal.
     The paired fixture checks recovered output values, a suspended
     output row, prior commit durability after a later error, and
     transaction-control rejection in explicit transactions, multi-command
     messages, a later extended Execute, dynamic EXECUTE, and an active
     exception subtransaction. Both transaction terminators preserve
     READ ONLY with CHAIN, and CHAIN retains an isolation level set at
     the start of a new segment. A handler can commit after its protected
     subtransaction rolls back. SQL set-returning functions keep nested
     CALL atomic. The full portal fixture, strict compilation, and an
     immediate-restart check of the committed rows passed. Logs are
     under `/var/tmp/pg-lisp-p12-transaction-final.Wy7bLe/`.
     The SQL body numbers only IN and INOUT operands, while PL/pgSQL
     numbers all formal positions and initializes INOUT slots from
     the caller. PL/pgSQL returns the output slots on bare RETURN or
     fallthrough. Paired C and Lisp wire tests covered both paths,
     interleaved positional aliases, defaulted INOUT, unassigned OUT,
     and text and binary rows. Strict compilation also passed. Logs are
     under `/var/tmp/pg-lisp-p12-pl-output-wire.ZSUMKx/`.
     Nested static CALL now assigns OUT and INOUT values to writable
     local cells in formal order. Paired coverage checks reordered named
     operands, positional aliases, no-op casts including functional
     coercion, and diagnostics for
     coercions and constant targets. Dynamic EXECUTE accepts CALL with
     output, with or without INTO. The strict compile, paired wire
     cases, and ordinary EXECUTE and exception regressions passed on
     the bounded RAM test workspace. A PL/pgSQL output procedure also
     returned its binary result after immediate shutdown and restart.
     Logs are under `/var/tmp/pg-lisp-p12-pl-output-recovery.xKs83i/`.
     A SQL procedure uses the first row of a multi-row
     final SELECT and errors if the final SELECT returns no row.
     The input-only BEGIN ATOMIC lifecycle passed a paired test for
     column rename, reconstruction from pg_get_functiondef, prepared
     CALL, and DROP TABLE dependency protection. A committed atomic
     procedure also survived an immediate restart and wrote to the
     bound column after it was renamed. Strict compilation and
     existing routine regressions passed. Logs are under
     `/var/tmp/pg-lisp-p12-atomic-column-lifecycle.s9Ukms/`.

- [x] Tune routine execution against the P12 CPU and RSS growth targets.
   A paired RSS assessment subtracts each process's own ready RSS
   immediately before workload setup from its peak through the last
   measured phase. Median ready RSS was 12.29 MiB for C and
   63.90 MiB for Lisp in the P12 matrix. Whole peak was 3.21–4.03×
   C. Growth above ready was 1.01–1.34× C for all 27 groups. The
   same calculation gave 0.43–1.12× on disk and 0.43–1.13× on
   tmpfs for P13, and 0.42–2.12× for the P14 vacuum matrix. Each
   matrix met 3× on growth. Report ready RSS and whole peak along
   with growth so the runtime footprint and workload efficiency
   remain visible. These figures describe the measured matrices;
   the utility-only cases lack a pre-setup baseline in these logs.
   Replay and per-case ratios are under
   `/var/tmp/pg-lisp-rss-baseline-assessment.fNnCpS/`.
   At `1a5cbebd3c3`, 24 fresh utility pairs used `SELECT 1` on both
   engines before recording ready RSS and creating the routines.
   All eight groups matched exact binary results and met 3× RSS
   growth. The four CALL groups used 2.12–2.17× growth, static SHOW
   used 1.54–1.56×, and dynamic SHOW and SELECT current_setting used
   2.23× and 2.27×. Those last two also exceeded the CPU target at
   3.31× and 3.83×. See
   `/var/tmp/pg-lisp-p12-utility-ready-rss.xA5e4d/summary.txt`.
   A 50,000-row CPU profile at `deb42967470` placed 18 of 25
   dynamic SHOW samples and 20 of 24 SELECT current_setting
   samples under `call-with-fresh-routine-snapshot`. These are
   inclusive counts. They include query execution and do not
   measure snapshot acquisition in isolation. See
   `/var/tmp/pg-lisp-p12-utility-cpu-residual.pFLRAX/`.
   A warm, literal `RETURN QUERY EXECUTE` of a single SHOW without
   USING reads the same cached syntax without taking the outer
   statement snapshot. The cold execution and other dynamic SQL
   retain their existing handling. In the reviewed 24 trios, literal
   dynamic SHOW used 1.28× C CPU and 1.51× C RSS growth. The paired
   fixture verified live settings, FOUND, USING side effects, reads
   after writes, SHOW ALL and error precedence. All 2,234 Rove
   tests passed. SELECT current_setting still used 3.82× C CPU.
   See `/var/tmp/pg-lisp-p12-literal-show-final-ab.O54ZHI/summary.txt`.
   The full clean tmpfs workflow passed on `41fe1c23a7f`, including
   both client matrices, strict compile, portal and window checks,
   restart and promotion, and six zero-WAL repeat FREEZE passes.
   See `/var/tmp/pg-lisp-p12-literal-show-local-workflow.AiGtIF/`.
   Snapshot release now broadcasts on the drain wait queue only when
   the active set becomes empty. The waiters use that predicate and
   recheck it under the count lock. Threaded probes verified failed
   final release, token reuse and preservation of a new WAL pin.
   All 2,234 Rove tests passed. In 24 trios with the same SHOW code
   on both sides, paired median CPU fell 2–14% across the eight
   groups. SELECT current_setting reached 3.45× C CPU and 2.19×
   RSS growth. See
   `/var/tmp/pg-lisp-p12-snapshot-drain-ready-ab.VPQBlq/summary.txt`.
   The exact revision `5680575c9c8` also passed the full local
   tmpfs workflow, including both client matrices, strict compile,
   portal and window checks, scheduler and recovery gates, and
   six zero-WAL repeat FREEZE passes. See
   `/var/tmp/pg-lisp-p12-snapshot-drain-local-workflow.326feq/`.
   A disposable direct evaluator preserved the SELECT snapshot and
   called the native setting resolver on the checked literal operands.
   Eighteen trios matched exact results across four setting arguments
   and two controls. Paired CPU savings ranged from 2.3% to 12.8%
   for the setting cases. Both Lisp arms peaked near 101 MiB, unlike
   the clean qualification runs, so these results do not qualify
   memory growth or the CPU target. The evaluator stays unchanged.
   See `/var/tmp/pg-lisp-p12-current-setting-direct-ab.zEn6z4/summary.txt`.
   A wraparound-gate trial avoided the mutex for an enrolled backend
   while keeping the failure check and resource-free gate. Six
   physical recovery tests and an injected-failure probe passed.
   The live census counted all 4,000 nested calls in both SELECT
   current_setting and int4 CALL with an enrolled virtual reader.
   The fast path therefore ran on the workload, but the paired
   median SELECT current_setting CPU rose from 3.18× to 3.58× C.
   This trial was reverted. See
   `/var/tmp/pg-lisp-p12-wrap-admission-ready-ab.Wr76xC/report.jsonl`
   and `/var/tmp/pg-lisp-p12-wrap-admission-census.TA0J7b/report.jsonl`.
   The admitted source-free RETURN QUERY path now reads checked
   native current_setting literals through the setting resolver
   inside the existing SELECT snapshot. The resolver still reads
   live values on each call. All 2,234 Rove tests passed. Across
   33 exact-output trios, work_mem and missing-ok CPU improved
   to 2.38× and 2.68× C, and RSS growth to 1.87× and 1.94× C.
   The two TimeZone variants still used 3.67–3.75× C CPU and
   2.43× C RSS growth. Four typed CALL and three SHOW controls
   remained within both targets. See
   `/var/tmp/pg-lisp-p12-bound-setting-ready-ab.gTCH5E/summary.txt`.
   A follow-up profile of 200,000 exact TimeZone result rows
   attributed 934 of 3,435 allocation samples to splitting setting
   names for custom-setting validation. The validator now rejects
   names without a dot before scanning component characters, and
   checks dotted names without allocating substrings. The predicate
   matched the previous version on 597,871 generated names and on
   displaced strings and strings with fill pointers. All 2,234 Rove
   tests passed in a fresh worker. All 14 groups in 42 exact-output
   trios met both 3× targets. TimeZone CPU was 2.17–2.18× C,
   client_encoding was 2.14× and the dotted setting was 2.12×.
   The six SELECT setting cases used 1.85–1.99× C RSS growth.
   See `/var/tmp/pg-lisp-p12-bound-execution-profile.9rHI8u/` and
   `/var/tmp/pg-lisp-p12-dotted-scan-ready-ab.Ln7kZ1/summary.txt`.
   The same source passed 81 fresh tmpfs pairs across 27 routine
   groups with exact output checks and a 2,000-row fixture.
   Median CPU was 1.22–2.27× C and median RSS growth was
   1.30–1.93× C. One individual int4 CALL run used 3.07× C
   CPU. Median ready RSS was about 13.8 MiB for C and 61.8 MiB
   for Lisp. Median total peaks were 16.20–18.08 MiB for C
   and 66.46–69.50 MiB for Lisp. See
   `/var/tmp/pg-lisp-p12-dotted-routine-matrix.OSmJBt/summary.txt`.
   The legacy index-lock-order fixture now accepts the executor's
   projection and row-borrow keywords. Its lock-order assertions
   passed, and the legacy harness completed 163 cases and 1,177
   checks without failures.
   The exact runtime revision `2dea1287294` passed the full local
   tmpfs workflow. It includes both client matrices, strict compile,
   portal and window checks, scheduler and recovery gates, and
   six zero-WAL repeat FREEZE phases. See
   `/var/tmp/pg-lisp-p12-dotted-local-workflow.GwaeaX/`.
   At `b7d6014241b`, a clean detached tmpfs checkout passed 81
   fresh pairs across 27 cases, including five RETURN QUERY/CALL
   workloads. Median CPU was 1.73–2.75× C. Peak RSS was
   76–96 MiB, or 3.46–5.43× C. Twenty-four groups had already
   exceeded their 3× peak RSS budgets at readiness, and all 27
   had exceeded them after setup. See
   `/var/tmp/pg-lisp-p12-p13-exact-baseline.jSBcuS/summary.txt`.

   At `a7f9aad6a81`, 81 fresh pairs per image across the same
   27 cases passed with a fixed 12 MiB GC interval. The image
   built with deferred SIMD reduced peak RSS by 3.69–7.38 MiB
   across the matrix. Its peak was 72.81–79.40 MiB, or
   3.22–4.12× C. Twenty-four groups exceeded the RSS target
   at readiness and all 27 exceeded it after setup. Seventeen
   groups met the CPU target in each image. At 12 MiB, the
   scalar SQL int4 and int8 samples spent about 1.6 ms in GC
   with either image. The earlier baseline's timed samples
   for those cases did no GC. See
   `/var/tmp/pg-lisp-p12-simd-routines.IEBVdU/summary.txt`.

   A follow-up used deferred SIMD images with fixed 16, 24 and
   32 MiB intervals. All nine routine groups met the CPU target
   at 16 MiB, five did at 24 MiB, and eight did at 32 MiB.
   The four narrow integer groups did no timed GC at 16 MiB
   and spent about 1.9–2.1 ms in GC at 24 MiB. Every routine
   group exceeded its RSS budget at all three intervals. See
   `/var/tmp/pg-lisp-simd-gc-holdouts.uzaYP7/summary.txt`.

   At `bc76d2cc4d0`, 81 fresh pairs per interval checked all 27
   routine groups using deferred SIMD. At 16 MiB, median CPU was
   1.53–2.66× C and peak RSS was 3.31–4.37× C. At 32 MiB,
   CPU was 1.70–2.73× C and peak was 3.36–5.26× C. Both
   intervals met the CPU target in every group. At each interval,
   24 groups were over the RSS budget at readiness and all 27
   were over after setup. See
   `/var/tmp/pg-lisp-p12-routine-current.ucJ6bt/summary.txt`.

   For the 14 MiB deferred-SIMD recheck, the 3× C peak budgets were
   53.11–71.61 MiB across all 27 routine groups. Median Lisp ready
   RSS was 64.19–64.25 MiB, and total peak was 72.30–81.63 MiB.
   Twenty-four groups exceeded the budget at readiness. Every
   group would require peak RSS below the 80 MiB lower end of
   the practical residency range. The CPU target passed in all
   27 groups. The RSS target remains unmet, and these data bound
   the benefit available from changes to the timed routine itself.
   See `/var/tmp/pg-lisp-common-gc14.HZaE4D/routine-rss-budgets.txt`.

   At `7aa4b2d1f92`, the 9.5 MiB deferred-SIMD image passed exact
   results and the CPU target in all 81 tmpfs pairs across 27
   groups. Median CPU was 1.71–2.49× C and median peak RSS was
   3.21–4.03× C, or 70.80–76.54 MiB. The 3× C budgets were
   52.84–71.57 MiB. Twenty-four groups exceeded their budgets
   at readiness, and all 27 exceeded them by the end of setup.
   The lower collection interval did not change which groups
   meet the overall RSS target. See
   `/var/tmp/pg-lisp-p12-routine-gc9p5.SwIhnL/summary.txt`.

   At `f563f1700ba`, all 66 fresh tmpfs pairs across 22 routine
   cases passed the exact binary checks. Median routine CPU was
   1.73–2.83× C. Peak RSS was 76.6–96.7 MiB, or 3.48–4.95× C.
   The expression-heavy procedural loop still added the most RSS
   during the routine itself, at 20.91 MiB. The caught-exception
   workload had the highest CPU ratio at 2.83×. See
   `/var/tmp/pg-lisp-p12-posting-cell-routine-matrix.3UPVqF/`.

   Forty same-image pairs checked temporary PL/pgSQL exception
   checkpoints against the ordinary heap allocation path. All eight
   workloads passed exact binary results. In the first trial, compiler
   inspection and a direct allocation probe showed that SBCL moved
   only the savepoint list cell to the stack. Routine allocation fell
   0.31–0.32 MiB for one checkpoint per invocation and 0.59 MiB for
   nested checkpoints. Median exception peak RSS changed by −0.31 to
   +0.02 MiB. The captured structure still used the heap constructor.
   See `/var/tmp/pg-lisp-p12-stack-subtransaction-ab.q5XENt/`.

   Allocating the empty checkpoint before capturing backend state
   also put the checkpoint itself on the stack, while captured values
   retained their ordinary lifetimes for rollback. Forty further
   same-image pairs passed exact binary results. Routine allocation
   fell 2.41 MiB for int4, 2.46 MiB for int8 and 4.87 MiB for nested
   exception blocks. Median peak RSS fell 2.42, 1.57 and 0.07 MiB,
   respectively. Paired CPU changed by −1.39%, −0.09% and +1.23%.
   Five non-exception holdouts were within 0.06 MiB of baseline peak
   RSS. The exception peak RSS still exceeded 3× C.
   See `/var/tmp/pg-lisp-p12-filled-stack-subtransaction-ab.QG78bY/`.

   The production path passed 2,222 Rove checks and 66 fresh C/Lisp
   routine pairs. Median CPU was 1.27–2.90× C and median peak RSS
   was 76.59–96.84 MiB, or 3.46–4.93× C. The termination regression
   checks that two linked anonymous checkpoints unwind on external
   FATAL delivery and restore the original named savepoint by
   identity. The paired live test also verified GUC rollback,
   discarded writes, a surviving handler write, rollback to the named
   savepoint, and continued binary fetch from an existing portal.
   See `/var/tmp/pg-lisp-p12-stack-savepoint-production-ab.DKkUp7/`.

   At `b5ae93f7c6f`, 66 fresh tmpfs trios passed exact binary checks
   with C and the same Lisp image at 32 and 8 MiB GC intervals.
   The 8 MiB interval lowered routine peak RSS by 7.39–15.15 MiB
   for the three WHILE loops, by 10.32 MiB for caught exceptions,
   and by 9.48–9.63 MiB for SQL text and ASCII127. Peak RSS still
   ranged from 3.50–4.38× C. The strict set routine rose from 2.36×
   to 3.12× C CPU and used 3.66 MiB more peak RSS. Scalar integer
   and bytea127 controls also had higher peak RSS. The server
   default stays at 32 MiB. See
   `/var/tmp/pg-lisp-p12-current-gc-profile.4I8JtB/`.

   At `7bcdca655ed`, 66 fresh tmpfs pairs across all 22 routine cases
   passed exact binary checks. Median routine CPU was 1.75–2.80× C.
   Peak RSS was 76.2–97.9 MiB, or 3.46–4.98× C. The 3× RSS
   budgets were 53.6–71.6 MiB. Nineteen were below the Lisp server's
   initial peak before setup, and all 22 were below the Lisp setup peak.
   See `/var/tmp/pg-lisp-p12-p13-current-performance.D20s39/routine.jsonl`.

  At `ade56644dee`, all 22 tmpfs workloads passed exact binary
  checks in five paired samples per workload. Median routine CPU
  was 1.69–2.76× C and met the target throughout. Median peak
  RSS was 76.2–95.8 MiB, or 3.47–4.88× C. The expression-heavy
  PL/pgSQL loop had the highest peak RSS. See
  `/var/tmp/pg-lisp-p12-routine-matrix-wal-key-commit.1jN8Fn/`.
  The three loop workloads and caught-exception workload allowed
  58.5–58.9 MiB at 3× C. Lisp was already at 66.7–66.8 MiB
  before setup and about 74.8–74.9 MiB after setup. The routine
  added 11.9 MiB in each narrow integer loop, 20.5 MiB in the
  expression-heavy loop, and 15.5 MiB in the exception case.
  The ASCII127 and bytea127 set cases allowed 70.3–71.4 MiB at
  3× C and reached 81.5–81.6 MiB during setup alone. This is the
  same process peak measured by the existing benchmark.
  Fresh allocation profiles attributed 26.4–27.6% of narrow-loop
  samples to the bound evaluator constructor. The subtransaction
  wrapper accounted for 62.8% of caught-exception samples.
  These inclusive samples overlap callers. See
  `/var/tmp/pg-lisp-p12-routine-residual-profile.1pXx28/`.
  The phase census completed 12 exact-result checks. At the end
  of setup and after the first routine, resident, spilled, and
  pending WAL page counts were zero. There were 89 clean pages
  in each narrow workload and 409 in each wide workload. The
  diagnostic full GC after verification lowered current RSS to
  65.6–65.9 MiB for narrow inputs and 70.2–70.5 MiB for wide
  inputs, with the same clean-page counts. These snapshots
  identify reclaimable heap residency and miss transient WAL
  ownership within setup. See
  `/var/tmp/pg-lisp-p12-routine-owner-census-fixed.7IHNVV/`.
  The WAL seal probe completed 16 exact-result checks with physical
  int4, int8, ASCII127, and bytea127 inputs at 20,000 and 50,000 rows.
  At 20,000 rows each integer input held 89 dirty pages and
  0.70 MiB of in-memory spool payload. Each wide input held 409
  dirty pages and 3.20 MiB of in-memory spool payload. At 50,000
  rows the integers held 222 dirty pages and 1.74 MiB of in-memory
  spool payload. The wide inputs held 508 resident and 513 spilled
  dirty pages, with 8.00 MiB in a file-backed publication spool.
  There were no existing clean pages at those seal points.
  The overlapping in-memory spool accounts for a bounded part
  of setup residency. See
  `/var/tmp/pg-lisp-p12-wal-seal-owner-census.T78XJS/`.
  Compact bindings reused the typed template and paired it
  with the live lexical variable. In a balanced 35-trio run,
  this saved 1.22 MiB in each narrow integer loop and 10.40 MiB
  in the expression-heavy loop. Paired peak RSS fell about
  0.2 MiB in those cases. The expression-heavy loop used 4.2%
  more CPU. Reusing the scalar evaluator instead of the vector
  kept the allocation savings and showed a similar CPU increase.
  A scalar closure retained allocation within 0.03 MiB of
  baseline across the seven holdouts. Its median paired CPU
  changes on int4, int8 and the expression-heavy loop were
  −3.6%, −0.2% and −1.1%, with at most 0.33 MiB less peak RSS.
  The trials passed exact-result checks and the compact scalar
  image passed all 2,207 Rove tests and 189 client scenarios on
  each engine. None of the variants improved peak RSS materially
  across the holdouts, so the existing evaluator was retained.
  See `/var/tmp/pg-lisp-p12-compact-bound-expressions-balanced.PoNbFE/`,
  `/var/tmp/pg-lisp-p12-scalar-bound-expressions.DzhRrT/`, and
  `/var/tmp/pg-lisp-p12-scalar-closure-comparison.tELTKa/`.
  At `f9510c1a39f`, the RAM-disk 22-case routine matrix passed five
  samples per engine per case with exact binary rows. All 22 cases met
  the CPU target at 1.75–2.87× C. The previous cold CPU outliers, the
  bytea127 set routine and SQL text scalar routine, measured 1.93× and
  2.66× C respectively. Median peak RSS was 76.1–98.3 MiB and
  3.48–5.01× C. Median peak RSS was already 74.8–74.9 MiB after
  populating narrow inputs. The expression-heavy PL/pgSQL loop reached
  98.3 MiB and allocated 45.4 MiB during the query. The caught-exception
  case reached 94.6 MiB and allocated 16.0 MiB during the query.
  The run partially overlapped profiling on the sibling
  hardware thread and should be repeated in isolation for close CPU
  comparisons. See
  `/var/tmp/pg-lisp-p12-routine-matrix-after-wal-admission.zMvGkD/`.
  The isolated rerun confirmed all 22 CPU results at 1.72–2.84× C.
  Peak RSS was 76.6–98.6 MiB and 3.49–5.02× C. The bytea127 set
  routine measured 1.80× C CPU and the SQL text scalar 2.65× C.
  See `/var/tmp/pg-lisp-p12-routine-matrix-isolated-after-wal-admission.KAEheK/`.
  Warm PL/pgSQL allocation profiles placed 35.6–35.9% of allocation
  samples in the bound integer evaluator constructor for the int4 and
  int8 WHILE loops, and 64.3% for the expression-heavy WHILE loop.
  The exception case spent 68.7% of allocation samples inside the
  subtransaction wrapper, a separate source of allocations. See
  `/var/tmp/pg-lisp-p12-matrix-plpgsql-rss-profile.KcZ4DV/`.
  The single-variable bound integer evaluator uses a call-local
  argument vector, following the transient evaluator's dynamic-extent
  convention. In 21 fresh trios with exact binary rows, allocation
  fell 1.84 MiB in each narrow integer loop and 15.55 MiB in the
  expression-heavy loop. First-query peak RSS fell 0.73–0.95 MiB.
  First-query paired CPU changed by +0.2% for int4, −0.9% for int8
  and −7.8% for the expression-heavy loop. Repeat CPU changed by
  +4.0%, −1.6% and −12.0%, respectively. The dynamic FOR, caught
  exception, ASCII127 and bigint SQL holdouts showed no material
  allocation change. All 2,201 Rove tests passed. See
  `/var/tmp/pg-lisp-p12-plpgsql-lexical-stack-arguments.HgS1E7/`.
  The required paired client matrix then passed 189 scenarios on each
  engine. See `/var/tmp/pg-lisp-p12-plpgsql-lexical-stack-interop.N6vJtn/`.
  Savepoint capture now reuses the immutable empty foreign-key state
  and captures the two relation ownership lists without temporary
  lists. In 15 fresh trios of ordinary int4, nested int4 and bigint
  exception blocks with exact binary rows, first-query allocation fell
  1.85–3.71 MiB and paired peak RSS fell 0.66–2.33 MiB. Paired first
  CPU medians fell 0.3–2.2%. Repeat CPU improved 7.2% for nested and
  3.6% for bigint and regressed 2.3% for ordinary int4. First CPU for
  bigint with more frequent catches was still 3.18× C. Six other
  integer, ASCII127 and bytea127 controls showed unchanged allocation.
  The paired rollback probe and Rove cover first-grant cleanup,
  deferred checks, timing overrides, and surviving handler writes.
  See `/var/tmp/pg-lisp-p12-savepoint-empty-holdouts.fP9DJo/`,
  `/var/tmp/pg-lisp-p12-savepoint-empty-checkpoints.6whNKX/` and
  `/var/tmp/pg-lisp-p12-savepoint-empty-fk-parity.wEQiSt/`.
  The resulting image passed the required paired client matrix with
  189 successful scenarios per engine. See
  `/var/tmp/pg-lisp-p12-savepoint-empty-interop.rQJSCT/`.
  At `f9510c1a39f`, cold allocation profiles for bytea127, ASCII127,
  SQL text and bigint set inputs found three read calls per first query
  and two per repeat. In the warmed CPU profiles the ungrouped SUM
  input reader itself accounted for 4.9% of bytea samples and 6.7% of
  bigint samples. The per-row scan iterator added another 8.5% and 5.6%,
  respectively. Those costs also appeared for ASCII127 and SQL text,
  with proportionally more time in value decoding and evaluation.
  These measurements support trying a shared page-at-a-time SUM path
  that preserves row order and checked transitions. Logs are under
  `/var/tmp/pg-lisp-p12-matrix-after-wal-admission-profile.xDXDwm/`
  and `/var/tmp/pg-lisp-p12-matrix-after-wal-admission-isolated-warm.jdKmDN/`.
  At `e1709fe51d9`, a pinned 64 KiB phase probe used fresh servers
  for seven 20,000-row inputs and two load methods. Lisp started at
  65.6–66.3 MiB on connect. INSERT SELECT raised the peak
  10.2–37.8 MiB from the empty table, and the final routine query
  raised it another 2.8–8.8 MiB after function creation. The
  INSERT SELECT runs peaked at 82.5–110.1 MiB in Lisp and
  19.2–32.9 MiB in C. For the same data, COPY raised the Lisp
  peak at the population boundary by 9.1–21.4 MiB compared with
  INSERT SELECT. Exact results matched in all 28 executions.
  See `/var/tmp/pg-lisp-p12-routine-spool-rss-phases.NR0KLQ/`.
  A separate Linux smaps probe found 51.2 MiB resident in the saved
  image at connection and 55.2–57.7 MiB after the SELECT. Across int4,
  ASCII127 and three-byte Unicode, anonymous mappings grew by
  9.3–27.5 MiB during setup and reached 24.4–41.4 MiB after the
  SELECT. The saved image explains most of the idle floor, and
  anonymous mappings explain most of the population growth.
  See `/var/tmp/pg-lisp-p12-routine-spool-rss-maps.Mn15ew/`.
  An isolated INSERT SELECT profile kept row verification outside
  the sampled interval. Heap batch insertion appeared in
  32.8–73.7% of allocation samples across five inputs. Generated
  unindexed batches now reuse one private page for compaction and
  skip constructing tuple IDs that have no consumer. In 60 warm
  trios, scratch alone saved 0.65–2.40 MiB per 20,000 rows. The
  combined trial saved 1.25–3.01 MiB and paired CPU medians ranged
  from 9.7% lower to 2.1% higher. In 21 cold trios the combined
  trial saved 1.27–2.95 MiB in every case and used 2.62–3.84× C
  CPU and 3.46–4.53× C peak RSS. Peak RSS fell by about 10 MiB
  on ASCII127 and bytea127, and rose by 0.62–2.90 MiB on the
  two- and three-byte Unicode cases. All row checks matched.
  See `/var/tmp/pg-lisp-p12-routine-population-isolated.0AaqVO/`,
  `/var/tmp/pg-lisp-p12-population-compaction-scratch-warm.u4vIdE/`
  and `/var/tmp/pg-lisp-p12-population-compaction-scratch-cold.7OqFhH/`.
  The final workspace allocates on first compaction, so short
  batches leave it empty. Its fresh cold run saved 1.26–2.95 MiB
  in every case. CPU fell 1.7–16.2% in six cases and rose 8.6%
  for two-byte Unicode. Peak RSS fell up to 11.42 MiB and rose
  by 0.96–3.05 MiB for two- and three-byte Unicode. See
  `/var/tmp/pg-lisp-p12-population-lazy-compaction-cold.jAIQEt/`.
  Paired generated refill, savepoint rollback and literal foreign-key
  checks passed, including a Lisp immediate restart. The lazy
  workspace also passed direct tests with fragmented pages,
  unchanged line pointers and an oversized-row error after a
  published prefix.
  ProjectSet reuses the temporary result slots and visited bits for
  expansion attempts. Emitted rows still own their slots. In 21
  fresh cold trios the change saved 1.20–1.23 MiB and lowered peak
  RSS by 0.35–1.99 MiB across all seven 20,000-row inputs. CPU
  medians varied from 14.6% lower to 5.0% higher. Across 84 warm
  pairs, allocation fell 1.18–1.23 MiB and paired CPU medians
  varied from 8.4% lower to 1.3% higher. Paired SQL checks
  matched C for NULL padding, empty sets, multiple input rows,
  sorting, volatile target order, and bounded portal pulls. See
  `/var/tmp/pg-lisp-p12-population-projectset-scratch-cold.b2ocsY/`,
  `/var/tmp/pg-lisp-p12-population-projectset-scratch-warm.0pLPk5/`
  and `/var/tmp/pg-lisp-p12-projectset-scratch-parity.zRGFQc/`.
  A packed-page trial checked line pointers before compacting after
  an insert failed to fit. Its focused test verified that sparse
  pages still compact and reuse the freed slot. The trial matched
  all population results, but allocation changed by at most
  0.03 MiB and two-byte Unicode used 4.4% more CPU in cold runs
  and 5.3% more in warm paired medians. The trial was removed.
  See `/var/tmp/pg-lisp-p12-population-packed-page-cold.eVNz26/`
  and `/var/tmp/pg-lisp-p12-population-packed-page-warm.b49wOo/`.
  The full P12 harness at `3cb26ef6e70` passed 110 fresh paired
  routine executions across 22 cases, with separate setup measurements.
  Twenty routine CPU medians met the 3× target at 1.74–2.88× C.
  The exceptions were SQL text at 3.44× and the bytea127 SQL set at
  4.78×. Median Lisp peak RSS was 77.0–98.8 MiB and 3.81–5.04× C,
  so none of the cases met the peak RSS target. Narrow input setup
  peaked around 75 MiB. The SQL text routine peaked at 97.7 MiB
  after 81.5 MiB setup, and the many-expression loop peaked at
  98.8 MiB after 75.0 MiB setup and allocated 46.04 MiB in the
  routine itself. See `/var/tmp/pg-lisp-p12-routine-matrix-current.jMZTR0/`.
  The SQL-text profile attributed 48.5% of allocation samples to
  concatenation and 48.6% to heap deformation. Exact native length
  calls can now measure a portal-bound immutable unary text
  concatenation through the same bounded size calculation used
  for direct concatenation, without building the result string.
  Cold SQL-text CPU fell 18.0% to 2.81× C, after saving 3.06 MiB
  of allocation and 3.55 MiB of peak RSS per 20,000 rows. In
  84 warm pairs, ASCII character length and Unicode character and
  octet length used 15.8–18.7% less paired CPU, saving 3.07 MiB
  for ASCII and 10.06 MiB for Unicode. Cold control CPU was noisy.
  The paired SQL check covered NULL, Unicode, argument side effects,
  C collation, exact native binding and prepared execution after
  routine replacement. See `/var/tmp/pg-lisp-p12-matrix-outliers-profile.xn7BHn/`,
  `/var/tmp/pg-lisp-p12-portal-concat-length-cold.Jn7XUd/`,
  `/var/tmp/pg-lisp-p12-portal-concat-length-warm.NOEeOI/` and
  `/var/tmp/pg-lisp-p12-portal-concat-length-final-parity.HtVo3H/`.
  Reusing sequential page readers across pages saved 0.18 MiB
  for the bytea SQL set, with CPU down 0.6% and peak RSS up
  0.24 MiB. The set still used 4.58× C CPU. Text and integer
  controls moved in both directions. All 2,200 Rove tests
  passed, and a suspended multi-page cursor matched C across
  concurrent UPDATE, DELETE and INSERT, including NULL, wide
  values and early close. The trial was removed. See
  `/var/tmp/pg-lisp-p12-reusable-page-reader-cold.3kZ9Mi/`
  and `/var/tmp/pg-lisp-p12-reusable-page-reader-parity.txSNCC/`.
  Five first-scan allocation profiles per case found the bytea
  SQL set allocating 3.62 MiB with 412 read syscalls, versus
  0.28 MiB and two reads on the follow-up scan. In the first
  representative stack report, 137 of 147 samples included
  page allocation under the clean-read path. ASCII and SQL
  text also allocated about 3.3 MiB more on the first scan.
  The int8 SQL set difference was 0.81 MiB. See
  `/var/tmp/pg-lisp-p12-matrix-cold-scan-profile.cXd5Yc/`.
  A private read page for eligible ungrouped SUM scans reduced
  first-scan bytea CPU by 47.2% to 2.50× C, allocation by
  3.20 MiB and peak RSS by 7.76 MiB. It also improved the
  ASCII octet-length first scan. Both cases reread 411 pages
  per subsequent scan instead of two. Bytea repeat and steady
  CPU rose about 36%, and ASCII and integer repeats also
  regressed. All seven workloads matched their expected
  results. The trial was removed. See
  `/var/tmp/pg-lisp-p12-aggregate-private-page-io.c77Q2d/`.
  Durable transaction apply can reuse an unborrowed resident
  WAL page buffer for the exact persisted image in the clean
  cache. It admits only complete main-fork spans with a recognized
  page layout and only when the publication fits without eviction.
  In 21 fresh trios, all
  first scans on the five 20,000-row inputs used three read
  syscalls, down from 92 or 412. Bytea127 first-scan CPU fell
  57.4% to 1.87× C and allocation fell 3.27 MiB. Its repeat reads
  stayed at two, with repeat CPU up 9.5%. Setup plus both scans
  used 35.70 ms instead of 40.15 ms and peaked at 82.59 MiB
  instead of 89.24 MiB. ASCII and SQL-text first scans saved
  3.24–3.28 MiB but peaked around 1.7 MiB higher. The 50,000-row
  holdouts retained their prior read counts. Both engines matched
  exact results. A paired snapshot test checked updates under
  a suspended cursor and verified Lisp rows after immediate
  restart. See
  `/var/tmp/pg-lisp-p12-write-admitted-clean-page-interned-cold.nF8GMU/`
  and `/var/tmp/pg-lisp-p12-write-admitted-clean-page-interned-parity.zSj10P/`.
  The current guarded CRC build passed strict compilation and a
  fresh SQL set-routine comparison at 20,000 and 50,000 rows, with
  five samples per engine and case. Seven of eight CPU medians
  were 2.26–2.87× C. The 20,000-row bytea case was 3.14× and the
  50,000-row bytea case was 2.87×. Peak RSS was 3.56–5.45× C.
  Lisp reached 98–107 MiB during setup and 99–110 MiB during the
  timed routines. All result checks passed. Logs are under
  `/var/tmp/pg-lisp-p12-current-routine-holdouts.vZ6EX2/`.
  Seven fresh samples per engine of the equivalent derived queries
  at 20,000 rows measured 2.31× C CPU for int4, 2.33× for int8,
  2.34× for ASCII127, and 2.98× for bytea127. The separate routine
  comparison measured 3.14× for bytea127. Both bytea cases reached
  about 101 MiB peak in Lisp and 4.22× C peak RSS. All result checks
  passed. Logs are under
  `/var/tmp/pg-lisp-p12-direct-derived-current.oVPI6N/`.
  A same-image sequential read-ahead trial preserved normal cache
  admission and reused the maintenance read window. At 20,000
  rows, the cold bytea case took 5.26 ms before and 5.30 ms with
  read-ahead. Its warm case changed from 3.27 to 3.21 ms.
  At 50,000 rows, cold bytea fell 2.7%, but warm int4 and int8 CPU
  rose 5.7% and 4.5%. All 64 cold and warm results matched.
  The read-ahead trial stayed out of production. Logs are under
  `/var/tmp/pg-lisp-p12-select-read-window-ab.tlbtWw/`.
  The existing positional-I/O mode was also tried after population.
  At 20,000 rows, cold bytea CPU fell 3.6% and warm bytea rose
  4.8%. Cold int4 and int8 rose 3.8% and 5.9%, respectively.
  Read syscall counts matched across modes. In both modes the
  409-page bytea heap still made 410 read calls on the warm scan.
  All 64 result checks passed. The positional default was unchanged.
  Logs are under `/var/tmp/pg-lisp-p12-select-positional-ab.uvdTG6/`.
  Sharing one committed full-XID entry across a scan reduced warm
  409-page bytea reads from 410 to 2 on single-transaction input.
  With 40 insertion transactions and 10 UPDATE transactions, the
  same one-entry cache still made about 10,000 reads as visible
  insert and delete status checks alternated. The existing terminal
  CLOG cache remembers both statuses. In the first scan-local
  trial with that cache, mixed-input warm reads fell to 51 in all
  four cases. Results matched in both trials. Logs are under
  `/var/tmp/pg-lisp-p12-select-scan-xid-ab.nKh06i/`,
  `/var/tmp/pg-lisp-p12-select-mixed-xid-ab.iyAeah/`, and
  `/var/tmp/pg-lisp-p12-select-terminal-xid-ab.dL4Aul/`.
  Sequential scans now share one terminal-status cache for the
  lifetime of a multi-page iterator. Page-local visibility and the
  scan's captured snapshot still determine each row's visibility.
  A pinned ASCII127 recheck at 20,000 and 50,000 rows lowered
  single-transaction cold and warm CPU by 2.4–3.8%. Mixed-input
  CPU fell 36–37% in both phases. Six focused Rove checks covered
  terminal statuses, epoch separation and reuse across a suspended
  scan with a different surrounding snapshot. Strict compilation
  and the full paired binary suite passed. In the fresh five-sample
  paired routine matrix, all eight CPU medians were 2.14–2.79× C.
  The 20,000-row bytea case moved from 3.14× to 2.79× C.
  Peak RSS across all eight cases was 3.55–5.47× C. Logs are under
  `/var/tmp/pg-lisp-p12-terminal-xid-ascii-recheck.Oc95S2/` and
  `/var/tmp/pg-lisp-p12-terminal-scan-verified.IF1q8c/`.
  INSERT SELECT now prepares the target visibility fork's native path
  once on Linux. Each uncached fork lookup still checks for its
  existence, and staged WAL and shared buffers are still read first.
  In a pinned same-image comparison with fresh targets, caching the
  path reduced population CPU by 13–34% across int4, int8, ASCII127,
  bytea127, and inet with and without a primary key. The 50,000-row
  unindexed fixtures allocated about 51 MiB less, and the 30,000-row
  indexed fixtures about 31 MiB less. Peak RSS increased by 1.0–5.7 MiB.
  Logs are under `/var/tmp/pg-lisp-p12-insert-vm-native-access-ab.THfOa6/`.
  Strict compilation, four focused Rove checks, and paired scalar
  binary Bind and DataRow checks passed. In the five-sample paired
  routine matrix, setup allocation fell by 20.4–20.5 MiB at 20,000
  rows and 51.0–51.1 MiB at 50,000 rows compared with the preceding
  build. Routine peak RSS was 3.92–5.29× C. Seven routine CPU
  medians were 1.99–2.75× C, and the 20,000-row bytea case was
  4.01×. That case spent 1.12–1.29 ms in GC on all five Lisp samples,
  versus zero measured routine-phase GC in the preceding run. Logs
  are under `/var/tmp/pg-lisp-p12-insert-vm-verified.i4obcu/`.
  The existing-fork holdout inserted 20,000 rows into 5,000-row
  int8 and ASCII127 targets after VACUUM FREEZE and CHECKPOINT.
  Across 16 pinned samples with and without a primary key, all
  checks passed. CPU ranged from 2.5% lower to 0.3% higher with
  the probe, allocation was within 0.01 MiB, and peak RSS was
  about 1 MiB lower in all four two-sample medians. The pinned
  C/Lisp routine recheck put seven CPU medians at 2.12–2.61× C
  and 20,000-row bytea at 3.87× C. Logs are under
  `/var/tmp/pg-lisp-p12-insert-vm-existing-holdout.UPBVrR/`.
  In a 24-sample pinned same-image comparison for 20,000-row bytea,
  the probe reduced median setup CPU from 206.4 to 150.6 ms and setup
  allocation from 65.44 to 45.00 MiB. Without a forced collection,
  routine CPU rose from 4.36 to 5.78 ms, with 1.22 ms median GC CPU
  charged to the routine. With a full GC before the routine in both
  modes, routine CPU was 5.14 and 5.18 ms, with zero measured GC in
  the routine. All result checks passed. Logs are under
  `/var/tmp/pg-lisp-p12-insert-vm-bytea-gc.pcfCLv/`.
  The final source also passed strict compilation and four vacuum
  checks covering ordinary VACUUM, clean-page retry, multi-batch
  recovery, and segmented-index replay. Logs are under
  `/var/tmp/pg-lisp-p14-insert-vm-qualification.Z0XdZR/`.
  A fresh pinned profile repeated the four 20,000-row set routines.
  The SUM input reader appeared in 36 of 49 int4, 39 of 61 int8,
  and 55 of 61 bytea CPU stacks. Bytea varlena size decoding appeared
  in 10 of 61 stacks. For the ASCII concatenation workload, heap
  deformation appeared in 85 of 224 stacks and expression evaluation
  in 77. All profiled queries checked their results. Logs are under
  `/var/tmp/pg-lisp-p12-current-set-profile.bfKFel/`.
  A disposable SUM trial skipped row-context bindings for prepared
  native length and checked integer evaluators without TOAST or origin
  needs. In 48 alternating samples with a collection before timing,
  routine CPU ranged from 3.0% lower to 1.2% higher and allocation
  was flat. The 20,000-row bytea case rose 1.2%. The trial stayed out
  of production. Logs are under `/var/tmp/pg-lisp-p12-sum-context-ab.VEwMgz/`.
  An unordered SUM directly over a stored sequential scan now relies on
  the scan's slot and page polling after the first pull. The first pull
  still checks before scan initialization. In 48 alternating samples
  with a collection before timing, 20,000-row CPU fell 3.1–4.7% across
  int4, int8, ASCII127 and bytea127. At 50,000 rows, CPU fell 2.3% on
  int4 and 3.2% on bytea, with int8 and ASCII127 within 0.3%.
  Allocation was flat and peak RSS moved by at most 0.12 MiB. All
  results matched. Logs are under `/var/tmp/pg-lisp-p12-sum-scan-poll-ab.RIRo0W/`.
  Strict compilation, five focused Rove tests and paired binary Bind
  and DataRow checks passed. A prepared 300,000-row SUM issued SQLSTATE
  57014 at its statement deadline, and a subsequent Bind returned the
  exact sum. A fresh five-sample paired C matrix put seven routine CPU
  medians at 2.11–2.69× C and the 20,000-row bytea case at 3.86×.
  Peak RSS across the eight cases was 3.95–5.37× C. Logs are under
  `/var/tmp/pg-lisp-p12-sum-scan-poll-verified.zM8ghp/`.
   The fixed-prefix inline octet reader now asks SBCL to inline the
   existing checked varlena size and range helpers at that call site.
   The first same-image trial reduced bytea127 routine CPU by 7.2%
   at 20,000 rows and 12.3% at 50,000 rows. A follow-up made both
   arms compile the trial code before setup, then restored the
   original reader for the baseline. Across 48 result-checked samples
   at 40,000 rows, direct octet counts on bytea and varchar(127) at
   widths 15, 125 and 127 used 9.8–14.4% less median CPU with flat
   allocation. Peak RSS moved by −4.38 to +1.40 MiB. Both short and
   four-byte inline headers were exercised. Logs are under
   `/var/tmp/pg-lisp-p12-inline-octet-ab.rBwM29/` and
   `/var/tmp/pg-lisp-p12-inline-octet-widths.kDbdAB/`.
   In five fresh paired samples per case, seven routine CPU medians
   were 2.12–2.64× C. The 20,000-row bytea case was 3.73× C and
   spent 1.21 ms median CPU in collection. Peak RSS was 3.94–5.36× C.
   The Lisp 50,000-row bytea case used 2.39× C CPU and allocated
   0.66 MiB. Strict compilation, nine focused Rove checks and the
   paired binary wire suite passed. Logs are under
   `/var/tmp/pg-lisp-p12-inline-octet-verified.izJ7vd/`.
   A pinned profile of eight checked 20,000-row populations per format
   included real int4 and int8 columns, ASCII127, and bytea127.
   INSERT-TUPLE-WITH-UNIQUE appeared in 83.0–93.2% of allocation
   samples. VISIBILITYMAP-CLEAR appeared in 54.5–79.1%, with READ-PAGE
   under the clean-page read path. The sampled stacks leave the
   exact fork and short-read frequency to be measured. Logs are under
   `/var/tmp/pg-lisp-p12-setup-alloc-profile.hdOjJi/`.
   Counting reads in the same eight-load sequence found 160,000 clean
   visibility-map lookups and 60,000 short physical visibility reads
   with no supplied buffer for each format. A single fresh load in
   each format issued no physical visibility reads. After VACUUM
   FREEZE and CHECKPOINT, the positive control read a full 8,192-byte
   map page for each format. Logs are under
   `/var/tmp/pg-lisp-p12-vm-reads-confirm.TBiHI8/`.
   A clean read with no caller scratch or reusable victim now uses one
   private storage-manager buffer across short reads. A validated full
   page transfers it to the cache or caller. Across 96 pairs of populations,
   the affected loads saved 156.35–156.45 MiB of allocation each and
   used 7.5–20.9% less median CPU across the four formats. Peak RSS
   fell 0.18–8.89 MiB. The first five loads per campaign showed
   allocation changes within 0.04 MiB and CPU changes within 6.6%.
   Logs are under `/var/tmp/pg-lisp-p12-clean-short-read-narrow-ab.iVzlxM/`.
   Strict compilation, five focused Rove checks, the paired binary wire
   suite, and four live VACUUM and recovery checks passed. Logs are
   under `/var/tmp/pg-lisp-p12-clean-short-read-qualified.BtfvN1/`.
   A separate profile started a new server for each first 20,000-row
   population. Tuple layout during TOAST planning appeared in 203 of
   1,618 bytea allocation samples and 154 of roughly 990 samples for
   each integer format. Tuple formation appeared separately in 205
   bytea and 415 of 1,568 ASCII127 samples. The profile includes SQL
   result checks. Logs are under
   `/var/tmp/pg-lisp-p12-first-setup-profile.4NC3HP/`.
   A disposable trial transferred the TOAST planning vector and
   allocated compression bookkeeping only on the first attempt.
   Across 32 checked fresh populations the trial saved 1.17–1.22 MiB
   during setup, with median setup CPU changing by −1.7% to +2.6%.
   ASCII127 peak RSS rose 3.26 MiB. The bytea routine median rose 1.6%
   and neither arm collected during that query. The trial stayed out
   of production. Logs are under `/var/tmp/pg-lisp-p12-toast-copies-ab.uXcg5a/`.
   The current source was remeasured against C after short-read buffer
   reuse. Seven of eight median routine CPU ratios were 2.26–2.60× C.
   The 20,000-row bytea case remained at 3.65× C and the 50,000-row case
   used 2.39× C. Peak RSS was 3.97–5.39× C. Logs are under
   `/var/tmp/pg-lisp-p12-fresh-post-spare.XYr0Bn/`.
   A disposable scan-admission trial started using a private scratch
   page at three quarters of clean-cache capacity. At 20,000 rows,
   cold bytea CPU fell from 5.17 to 3.64 ms and cold ASCII CPU fell
   from 10.02 to 9.32 ms, both saving about 3.2 MiB of allocation.
   The next execution read 411 times instead of two. Warm CPU rose
   32.8% for bytea and 8.5% for ASCII. The 50,000-row wide cases
   already used scratch in both arms. The admission policy stayed
   experimental. Logs are under
   `/var/tmp/pg-lisp-p12-sum-scratch-admission-ab.5Rfn8x/`.
   A REPL trial limits new clean-page admissions per scan and uses one
   scratch page for the remaining misses. Existing cache hits leave the
   allowance intact. Across three passes over four pages, the first
   admitted two and used scratch for two, the next admitted the remaining
   two, and the third used only cached pages. Every returned byte marker
   matched. A paired run will measure the cold scan and both repeats on
   narrow and wide routine inputs.
   The live trial passed 64 runs with three checked executions each.
   At 20,000 rows, both wide cases saved 1.19 MiB on the cold scan
   and allocated it during the next pass. First-repeat reads grew
   from 2 to 155, with CPU up 4.7% for ASCII127 and 17.1% for bytea.
   The third pass was fully warm. Combined three-query median CPU
   rose 1.6% and 3.0%, respectively, and neither arm collected during
   the cold wide scan in this setup. The policy stayed experimental.
   Logs are under `/var/tmp/pg-lisp-p12-bounded-cache-admission-ab.j2UCMf/`.
   A separate tmpfs trial batched cold reads while still admitting
   the pages into the clean cache. Across 64 runs, the 20,000-row
   integer cases went from 92 to 15 read calls, and ASCII and bytea
   from 412 to 55. The next execution still used two read calls.
   The four cold CPU medians changed by −2.5% to +0.9%, with
   0.02–0.09 MiB more allocation. Neither arm collected during the
   measured 20,000-row query, so this trial does not measure the
   collection cost seen in the fresh C comparison. Logs are under
   `/var/tmp/pg-lisp-p12-cache-window-ab.oIXG4R/`.
   A regular-filesystem trial extended read-ahead to scans that already
   used scratch. Across 48 runs, the 50,000-row wide cases went from
   1,024 to 132 cold read calls and from 1,023 to 131 on the next call.
   The cold bytea CPU medians fell 4.4% at 20,000 rows and 5.3% at
   50,000. The 50,000-row bytea peak rose 8.02 MiB, and the other
   cold workloads changed by −0.6% to +1.5%. The read-ahead trials
   stayed out of production. Logs are under
   `/var/tmp/pg-lisp-p12-cache-and-scratch-window-disk.02tee2i8/`.
   Rechecking TOAST layout reuse after concatenation stopped allocating
   an intermediate value still found a collection boundary problem.
   In 64 runs, layout reuse saved 1.23–9.92 MiB during setup across all
   eight cases. The first 50,000-row ASCII query stayed within 1.2%,
   but the next execution spent 4.08 ms in collection and used 27.1%
   more CPU. The 50,000-row bytea peak rose 4.09 MiB and the cold
   20,000-row bytea query did not gain. The trial remained
   experimental. Both 50,000-row wide loads still used 25,147 read
   calls during setup, compared with five for the integer loads.
   Logs are under `/var/tmp/pg-lisp-p12-toast-layout-after-concat.aBpEM8/`.
   A setup-read attribution probe found no physical relation reads.
   At 50,000 rows, ASCII127 and bytea127 each read WAL spill slots
   25,132 times across 514 keys, with up to 49 reads of one key.
   Neither integer control nor any 20,000-row case read a spill slot
   during setup. All result checks passed. Logs are under
   `/var/tmp/pg-lisp-p12-wide-load-read-attribution.YA9rI6/`.
   INSERT SELECT now retains one spilled heap-page vector for its target.
   The next owned read copies it only when the visible WAL reference
   still matches. Primary WAL encoding reads and validates the spill slot.
   Across 64 tmpfs runs, 50,000-row ASCII127 and bytea127 setup each
   went from 25,147 read calls to 528 and allocated about 2.25 MiB less.
   Median setup CPU fell 11.0% and 6.7%, respectively, and median peak RSS
   fell 2.91 and 2.11 MiB. The integer controls and all 20,000-row runs
   retained their read counts. CPU varied by up to 17% during control
   setup, so the read and allocation counts are the stronger comparison.
   Logs are under `/var/tmp/pg-lisp-p12-wide-load-spill-final-ab.t7B4ow/`.
   Strict compilation and five focused WAL tests passed. A live test
   with resident WAL disabled checked exact rows after commit, explicit
   rollback, a duplicate-key statement failure and immediate restart.
   Paired binary Bind and DataRow checks and external TOAST lengths
   also matched C PostgreSQL.
   The paired C run kept seven of eight routine cases within the 3×
   CPU target. The 20,000-row bytea case measured 3.64× C CPU.
   Peak RSS ranged from 4.05× to 5.37× C. Logs are under
   `/var/tmp/pg-lisp-p12-insert-spill-qualified.LlsbKq/`.
   In that comparison, 1.17 ms of the 5.34 ms median for cold
   20,000-row bytea was collection CPU. Subtracting per-sample
   collection put the remaining median at 2.84× C.
   Across 64 checked fresh-server runs on the checkpointed source,
   an explicit generation-zero collection before timing moved the cold
   20,000-row bytea median from 5.31 to 3.80 ms and ASCII127 from
   10.04 to 8.35 ms. Both had zero collection CPU during the timed
   query after the intervention. Read and allocation counts were
   effectively flat. At 50,000 rows, ASCII127's second query lost its
   3.86 ms median collection while its first query rose 10.9%. Several
   cases already had no timed collections. Collection before timing
   shifts work outside the sample and remains diagnostic only.
   Logs are under `/var/tmp/pg-lisp-p12-routine-phase-gc.781FFo/`.
   A disposable INSERT SELECT trial reused the first TOAST layout's
   offset and payload vectors per statement and deferred allocating
   compression-attempt flags. The REPL matched the current planner's
   physical values and externalization decisions in 160 cases across
   storage policies, input widths and externalization settings.
   In 64 fresh-server runs, setup allocation fell 1.83–1.86 MiB at
   20,000 rows and 4.49–4.61 MiB at 50,000 rows. The cold 50,000-row
   integer routines avoided collections seen in the baseline, and
   the 20,000-row bytea routine changed by 0.3%. Peak RSS rose
   12.27 MiB for 50,000-row ASCII127 and 2.47 MiB for 20,000-row
   bytea127. The workspace stayed experimental. Logs are under
   `/var/tmp/pg-lisp-p12-toast-workspace-ab.EMkfva/`.
   A separate trial omitted the input copy when no reusable descriptors
   needed replacing and deferred compression-attempt flags. It saved
   1.20–1.26 MiB at 20,000 rows and 3.02–3.09 MiB at 50,000 rows,
   with setup CPU within 1.6%. At 50,000 rows, the cold int4 and int8
   routines both picked up about 1.8 ms of collection and used
   33–36% more CPU, while ASCII127 lost a 4.04 ms collection.
   The trial stayed out of production. Logs are under
   `/var/tmp/pg-lisp-p12-toast-lazy-planning-ab.n20CyD/`.
   C's heap insert checks the formed tuple's length and external
   attributes before invoking the toaster. A disposable Lisp trial
   used a conservative width bound before forming the tuple. The
   REPL matched 360 existing planner results, including NULL, short
   header boundaries, multibyte text, compression and externalization.
   All 208 tuples accepted by the bound fit the real layout target.
   Across 64 checked SQL runs, setup CPU fell 0.9–6.0% and allocation
   fell 1.83–11.45 MiB. Peak RSS fell up to 5.43 MiB for ASCII127
   but rose 2.21–2.53 MiB for bytea127. A 1.34 ms collection moved
   into the first 20,000-row ASCII127 query, raising its CPU 20.5%.
   The trial stayed experimental. Logs are under
   `/var/tmp/pg-lisp-p12-toast-inline-bound-ab.aAuxSa/`.
   A second disposable trial carried the final TOAST layout through
   tuple formation when the plan selected no new external values.
   The REPL checked 64 bytea and varchar combinations spanning NULL
   prefixes, header boundaries, compression and the oversized fallback.
   Where a preformed tuple was available, its bytes matched ordinary
   formation. In 64 checked fresh SQL samples, median setup CPU fell
   1.3–4.5% and allocation fell 1.23–9.94 MiB across all eight cases.
   The 50,000-row ASCII127 routine rose from 21.65 to 26.43 ms, with
   4.23 ms median collection CPU during the trial query and zero in
   the baseline. The 50,000-row bytea peak rose 4.03 MiB. The trial
   remains disposable. Logs are under
   `/var/tmp/pg-lisp-p12-toast-reuse-layout-ab.P10NVz/`.
   With a full collection before each timed phase, another 32 samples
   at 50,000 rows lowered setup CPU 1.1–6.2% and setup allocation
   3.02–9.89 MiB. Routine CPU changed −1.1% to +2.3% with flat
   allocation, including +0.5% for ASCII127. Bytea peak RSS still rose
   4.01 MiB. Logs are under
   `/var/tmp/pg-lisp-p12-toast-reuse-layout-gc-ab.XimPkn/`.
   Exact native length calls now count bounded text and bytea
   concatenation without constructing the joined value. The evaluator
   preserves operand evaluation order and SQL NULL propagation, and
   bytea reuses its checked allocation-size calculation. In 64 fresh
   SQL routine samples, ASCII127 concatenation used 16.6–18.7% less
   CPU and allocated 3.05–7.63 MiB less at 20,000 and 50,000 rows.
   The plain integer and bytea readers served as controls. Logs are
   under `/var/tmp/pg-lisp-p12-native-concat-length-ab.UVCU60/`.
   A same-server alternation held the prepared statement and data fixed.
   Across 120 timed samples of three checked 40,000-row calls each,
   CPU fell 16.9% for ASCII text, 11.4% for Unicode character counts,
   3.7% for Unicode octet counts, and 19.5–31.9% for short and wide
   bytea. Allocation fell 5.50–51.25 MiB per three-call sample.
   The process high-water mark was shared between the arms. Logs are
   under `/var/tmp/pg-lisp-p12-native-concat-length-alternating.UoaCKJ/`.
   Strict compilation, six focused Rove checks, the paired binary wire
   suite, and paired length checks on external text and bytea values
   passed. The 50,000-row ASCII127 routine reached 1.84× C CPU and
   allocated 9.06 MiB. Seven of eight cases were at 1.84–2.50× C CPU.
   The plain 20,000-row bytea case remained at 3.36× C CPU. Peak RSS
   was 3.93–5.38× C. Logs are under
   `/var/tmp/pg-lisp-p12-native-concat-length-qualified.3q1jT4/`.
   Text octet length now uses the existing UTF-8 span counter. It
   counts long strings in 4,096-character spans and still uses the
   original encoder to report invalid input. Across 120 alternating
   same-server samples of three checked 40,000-row calls each, CPU
   fell 9.8–18.0% for the ASCII and Unicode text cases. Allocation
   fell 7.31–45.71 MiB per three-call sample. The two bytea controls
   changed 0.6% in CPU with flat allocation. Peak RSS shared a
   process high-water mark across arms. Logs are under
   `/var/tmp/pg-lisp-p12-octet-utf8-size-ab.qYO48c/`.
   Strict compilation, four focused Rove tests, the paired binary wire
   suite, and paired external TOAST lengths passed. Logs are under
   `/var/tmp/pg-lisp-p12-octet-utf8-size-qualified.vKKsU4/`.
  The routine registry refresh ran eight 20,000-row workloads with
  three fresh samples per engine. Seven medians used 2.26–2.89× C
  routine CPU. The bytea set used 3.04×. Peak RSS was 4.17–5.37× C.
  The Lisp server reached 96.31–98.80 MiB during setup and
  96.88–99.39 MiB during routine execution. Median Lisp routine
  allocation ranged from 1.55 MiB for scalar integers to 19.85 MiB
  for exception handling. All cases checked their result rows. Logs
  are under `/var/tmp/pg-lisp-p12-registry-refresh-perf.vkLbw8/`.
  A same-image comparison at 50,000 rows measured four SQL set
  routines and their equivalent direct queries, with three fresh
  samples per engine and result checks for each sample. Lisp/C median
  CPU ratios for routine versus direct were 2.47/2.44 for int4,
  2.68/2.65 for int8, 2.65/2.63 for ASCII127, and 3.37/3.29 for
  bytea127. The Lisp bytea cases allocated 8.67 MiB each. Removing
  the routine call preserved nearly all of the bytea CPU gap. Logs
  are under `/var/tmp/pg-lisp-p12-set-routing-perf.K4Jext/`.
  A wire probe confirmed that the flat, derived, and inlined routine
  forms all use GroupAggregate over a sequential scan and select the
  bytea column for metadata-only octet reads. All three returned the
  correct sum with a two-byte value and a NULL. The selection trace
  does not measure per-tuple fallback. Logs are under
  `/var/tmp/pg-lisp-p12-set-length-slice-wire.70xfX4/`.
  A named prepared-query trace then used a 127-byte value and a NULL
  in each form. All three constructed the fixed-prefix octet reader.
  Generic tuple deformation saw only the NULL row, and all three
  returned 127. Logs are under
  `/var/tmp/pg-lisp-p12-set-length-page-reader.lzUaxm/`.
  CPU profiles over repeated 50,000-row prepared calls put 29 of 116
  bytea samples in read and syscall frames. The ASCII set also spent
  50 of 286 samples in those frames, with expression evaluation and
  tuple deformation appearing separately. The narrow integer controls
  spent most inclusive samples in the scan and SUM readers. Logs are
  under `/var/tmp/pg-lisp-p12-set-length-profile-loaded.jwpGFG/`.
  A same-image diagnostic alternated 512 and 2,048 clean-cache pages
  after CHECKPOINT, with one warm scan before each measurement. At
  50,000 rows, three samples per capacity put bytea median CPU at
  12.39/7.43 ms and allocation at 8.62/0.54 MiB. ASCII127 moved from
  30.76 to 25.07 ms and from 24.65 to 16.57 MiB. Both integer controls
  changed at most 2.3% in CPU and retained their prior allocation.
  The process high-water mark was cumulative across workloads, so this
  probe does not qualify peak RSS or change the cache default. Logs
  are under `/var/tmp/pg-lisp-p12-set-length-cache-capacity.ykQRnB/`.
  A same-image scan trial kept the 512-page cache and reused a private
  page on clean misses for relations larger than the cache. Four
  alternating samples per mode at 50,000 rows lowered ASCII127 CPU
  from 29.18 to 24.89 ms and allocation from 24.64 to 16.61 MiB.
  Bytea CPU fell from 12.84 to 8.12 ms and allocation from 8.58 to
  0.58 MiB. Both narrow controls fit in cache and CPU stayed within
  0.3%. Logs are under `/var/tmp/pg-lisp-p12-scan-page-reuse-ab.m2yOLA/`.
  The 250,000-row holdouts used real integer and bigint heap columns
  with 1,107 pages each. Four alternating samples per mode reduced
  integer CPU from 29.24 to 24.09 ms and bigint CPU from 36.65 to
  28.60 ms. Both allocated 8.25 MiB with reuse, down from 16.97 MiB.
  All samples checked the SQL result. Logs are under
  `/var/tmp/pg-lisp-p12-scan-page-reuse-narrow.lwLnyZ/`.
  The scan now selects page predicates in a separate helper. Strict
  compilation, the full paired wire suite, and focused Rove checks
  for Top-N row ownership, inline key cutoffs, and aggregate TOAST
  demand passed. Wire logs are under
  `/var/tmp/pg-lisp-p12-scan-page-predicate-polish.k6vvpo/`.
  The post-change C comparison used three fresh samples per engine.
  All eight 20,000-row workloads met the median CPU ceiling at
  2.16–2.99× C. The four 50,000-row set workloads also met it at
  2.31–2.91× C, with the bytea set allocating 0.66 MiB. Peak RSS
  was 4.20–5.48× C at 20,000 rows and 3.57–4.80× C at 50,000.
  Setup accounted for most of the Lisp high-water mark in every
  case. Logs are under `/var/tmp/pg-lisp-p12-scan-page-c-matrix.3IM4T9/`.
  The nested-window follow-up ran six routine cases at 20,000 rows
  with two fresh samples per engine. All six met 3× C CPU. Median
  ratios were 2.33× for int4, 2.40× for int8, 2.27× for the ASCII
  set, 2.86× for the bytea set, 2.77× for dynamic FOR, and 2.57× for
  exception handling. Peak RSS was 4.14–5.42× C. Lisp reached a
  median 96.8–99.5 MiB during population and added 0.06–0.44 MiB
  during routine execution. Logs are under
  `/var/tmp/pg-lisp-p12-nested-window-routine-matrix.K5h7Ih/`.
  Following the main transaction-boundary implementation, a saved-image
  run completed 32 measurements at 20,000 rows. Seven cases used
  2.31–2.99× C CPU and dynamic FOR used 3.16×. Peak RSS was
  4.31–5.43× C. Median Lisp allocation ranged from 1.53 MiB for scalar
  integers to 19.83 MiB for exceptions. Evidence is under
  `/var/tmp/pg-lisp-p12-txn-p13-matrix.26ZfAG/`.
  After nested CALL output assignment, a saved-image RAM-disk run
  completed 32 measurements at 20,000 rows. Median Lisp/C CPU was
  2.29–2.92× for seven cases and 3.03× for dynamic FOR. Peak RSS was
  4.32–5.43× C. Median Lisp allocation ranged from 1.50 MiB for scalar
  int4 to 19.86 MiB for the exception case. Evidence is under
  `/var/tmp/pg-lisp-p12-output-holdouts.5CCLHD/`.
  A saved-image recheck after the input-only CALL work completed 20
  measurements at 20,000 rows. Median Lisp/C CPU was 2.33× for int4,
  2.47× for int8, 2.27× for the ASCII set, 3.21× for the bytea set,
  and 3.04× for dynamic FOR. Peak RSS was 4.30–5.37× C. Median Lisp
  allocation ranged from 1.53 MiB for scalar SQL to 13.11 MiB for
  dynamic FOR. Evidence is under
  `/var/tmp/pg-lisp-p12-routine-holdouts.qCjEgB/`.
  A fresh disk-backed run at 20,000 rows completed 32 measurements with
  two samples per engine. All eight cases met the CPU target. Median
  Lisp/C CPU was 2.20× and 2.58× for scalar int4 and int8, 2.50× and
  2.83× for ASCII and bytea SQL sets, 2.22× and 2.35× for PL/pgSQL WHILE,
  2.82× for dynamic FOR, and 2.62× for exceptions. Peak RSS was
  4.44–5.61× C. The Lisp process reached 100.66–105.62 MiB before the
  routine phase, which added at most 0.60 MiB to the high-water mark.
  At 20,000 rows, 18 alternating same-image pairs applied 16 MiB or
  32 MiB GC intervals before population. The 16 MiB setting reduced peak
  RSS by 11.48–15.69 MiB across both integer widths, SQL text/bytea sets
  and PL/pgSQL WHILE. Median paired CPU rose 4.6–4.9% in WHILE and 14.3%
  in the ASCII SQL set, stayed within 0.2% on scalar integers, and fell
  3.7% in the bytea SQL set. This comparison did not change the default
  interval or qualify the RSS target.
  Linux mapping snapshots on four 20,000-row cases put median ready RSS
  at 67.5 MiB, including 52.3 MiB mapped from the server core. The timed
  routine began after population, at median peak RSS of 87.0, 93.2,
  and 101.0 MiB for 16, 24, and 32 MiB GC intervals, respectively.
  Core-backed RSS stayed near 59.6 MiB after population at all three
  settings. Anonymous RSS accounted for essentially all of the difference,
  and the routine increased the median high-water mark by at most 0.6 MiB.
  A fresh 96-measurement comparison covered all eight 20,000-row
  routine workloads on C and one ordinary saved image. With the
  default 32 MiB interval, Lisp used 2.15–3.07× C routine CPU and
  4.25–5.38× peak RSS. A steady 16 MiB interval shaved 12.4–15.7 MiB
  off median peak RSS, with 1.0–42.6% more timed CPU. An 8 MiB
  interval during setup followed by 16 MiB for execution shaved
  17.6–22.0 MiB off peak RSS. Setup CPU rose 1.8–9.4% and timed
  CPU rose 1.7–18.5%. Peak RSS was still 3.41–4.37× C. The ready
  Lisp server already used about 66 MiB before setup. These probes
  did not change server defaults. Evidence is under
  `/var/tmp/pg-lisp-p12-gc-phases.orzvGv/`.
  An ordinary saved-image A/B isolated preloaded Swank using the
  same direct server entry point and FASLs. Across 15 pairs of
  scalar integers, SQL ASCII and bytea sets, and dynamic FOR,
  omitting Swank reduced the core by 2.38 MiB, ready RSS by
  0.48–0.57 MiB, and peak RSS by 0.59–0.71 MiB. Median routine
  CPU changed by −0.7% to +2.6%, with identical query results.
  Evidence is under `/var/tmp/pg-lisp-p12-swank-resident.W1ulTq/`.
  A saved-image trial compiled the deferred-SIMD server at debug
  level zero. The core shrank by 5.84 MiB. Across six fresh pairs,
  ready peak RSS fell by a median 492 KiB, almost entirely in the
  core mapping. The basic scalar, UTF-8 and regex results matched.
  The saved-image compiler policy stayed unchanged. See
  `/var/tmp/pg-lisp-saved-image-debug-residency.0vxAr3/summary.txt`.
  A population profile isolated INSERT SELECT on 20,000 int4,
  int8, ASCII127, bytea127 and INET rows. It allocated 243–269 MiB
  and raised peak RSS by 29.5–35.5 MiB. WAL-buffer page copies and
  relation admission recounts dominated the integer allocation
  samples. Both paths also appeared on the wider holdouts.
  When the transaction already owns every requested lock mode,
  relation admission now skips the redundant reservation and
  quota recount. New modes and mixed requests still enter the
  existing atomic admission path. Across 30 alternating same-image
  pairs, population CPU fell 5.0–8.0% and allocation fell 7.1–11.4%.
  Peak RSS fell 0.9–3.6 MiB on the byte and network cases and
  rose by less than 0.2 MiB on each integer case. All pairs
  checked the inserted rows. Eight relation admission Rove tests
  and the concurrent index DDL, crash, and cancellation suites
  passed. Profile and comparison logs are
  under `/var/tmp/pg-lisp-p12-population-profile.HCmjSw/`.
  INSERT now uses a two-page retirement pool. A shared dirty page
  still yields a private writable copy, but the copy can be made
  into a retired buffer. WAL keeps live and borrowed pages out of
  that pool. Across 30 alternating same-image INSERT SELECT pairs
  on the five population workloads, allocation fell 62.5–69.4%
  and CPU fell 7.6–13.3%. Median peak RSS fell up to 2.45 MiB
  and rose 0.16 MiB on ASCII127. Inserted row checks and concurrent
  index SQL, crash, and cancellation suites passed. Five Rove
  checks covered borrowed-page isolation, buffer reuse and spill.
  Logs are under `/var/tmp/pg-lisp-p12-insert-page-reuse.YpvCQE/`.
  The updated ordinary saved image completed 120 measurements
  across the eight P12 workloads. Default-interval setup CPU
  was 16.4–20.4% lower than in the preceding campaign. Default
  routine CPU was 2.21–3.03× C and peak RSS was 4.26–5.37× C.
  Starting with an 8 MiB interval and raising it to 32 MiB at
  the routine boundary lowered peak RSS by 16.4–21.4 MiB,
  yielding 3.37–4.39× C. The bytea set still took 4.50× C CPU
  in that configuration. These results leave the combined
  CPU and RSS goal open. A paired INSERT SELECT savepoint probe
  verified rollback, CHECK failure, and retry with forced
  dirty-page spill on Lisp. The committed rows survived an
  immediate restart. Logs and scripts are under
  `/var/tmp/pg-lisp-p12-gc-after-reuse.bktVo9/`.
  A saved-image run on bounded tmpfs covered all 22 routine cases at
  20,000 rows, with five fresh samples per engine. Strict compilation
  and all result checks passed, including prepared binary results and
  64 KiB set verification. Twenty cases met the 3× C CPU target
  (1.96–2.88×). The 127-byte bytea set used 3.66× C CPU and the
  PL/pgSQL branch used 3.20×. Peak RSS was 96.1–99.4 MiB, or
  4.15–5.36× C. The many-expression WHILE control allocated 55.84 MiB
  per execution while meeting the CPU target. The runner archived the
  reports and removed the RAM workspace. Logs are under
  `/var/tmp/pg-lisp-p12-broad-routine-qualified.JLk6Et/`.
  Phase measurements for six cases showed median ready RSS near
  67.4 MiB. Population and routine creation took the median peak to
  95.9–97.3 MiB before the measured statement. The statement added
  0.3–2.6 MiB to the median peak. Even the ready server exceeded the
  3× peak budget for the scalar integer and PL/pgSQL branch cases.
  Separate warm profiles verified 80 results each for the branch,
  both WHILE widths, and the ASCII and bytea SQL sets. GETF accounted
  for 5.3–8.5% of CPU samples across the three PL/pgSQL cases.
  MAKE-PLPGSQL-VARIABLE was on the stack for 35.8% of branch allocation
  samples. The initial bytea CPU profile collected only 20 samples. Logs are under
  `/var/tmp/pg-lisp-p12-branch-and-bytea-profile.5Z7rAj/`.
  At 200,000 rows, 120 verified warm executions per case yielded
  2,401 branch CPU samples, with 11.7% in GETF and 5.4% directly in
  MAKE-PLPGSQL-VARIABLE. The 421 bytea CPU samples attributed 17.8%
  to read and included the inline column reader in 19.5% of stacks.
  The 1,133 ASCII control samples included heap tuple deformation in
  41.4% of stacks. Separately, subtracting measured GC CPU from the
  original 20,000-row samples gives a diagnostic bytea ratio of 2.85×
  and leaves the branch at 3.20×. The acceptance ratios still include
  GC. The larger profiles are under
  `/var/tmp/pg-lisp-p12-branch-and-bytea-deep-profile.yCTBKY/`.
  A bounded PL/pgSQL cell workspace trial reused cells only within a
  SELECT slice. In 56 alternating pairs across separately built images,
  allocation fell 15.2–35.5% for all five procedural cases. Median
  paired CPU changed by −2.0% to +1.8%. Peak RSS fell 1.3–3.4%,
  including 1.3–2.0% in the unchanged SQL controls, so only part of
  the RSS difference can be attributed to cell reuse. REPL checks
  covered scope shadowing, initializer failure, overflow and reentrant
  set-result delivery. A first runtime-redefinition comparison changed
  ready RSS and GC timing and was superseded by the two-image run.
  Logs are under `/var/tmp/pg-lisp-p12-plpgsql-variable-pool-built-ab.QiBM7L/`.
  Inlining cell checkout and declaring the bounded cursor a fixnum
  brought procedural CPU down 1.2–8.0% across the same five cases.
  The allocation reductions held. Current peak RSS fell 0.4–2.1%,
  including 0.5–0.7% in the SQL controls, and SQL control CPU changed
  by −2.0% to +3.3%. A paired prepared binary fixture matched C for
  recursive scalar calls, a nested INOUT write-back, and an initializer
  failure caught by an outer block. Logs are under
  `/var/tmp/pg-lisp-p12-plpgsql-variable-pool-inline-ab.Yp3XJq/`.
  Strict compilation, four focused Rove tests and 90 paired runs at
  20,000 and 50,000 rows passed. Across the procedural cases, median
  Lisp/C CPU was 2.30–3.09× at 20,000 rows and 2.42–3.77× at 50,000.
  The branch was above the 3× target at both sizes. All nine cases
  exceeded the peak RSS target at both sizes (4.03–5.39× C). The
  20,000-row wide set CPU samples varied substantially on both
  engines. The 50,000-row ASCII and bytea sets used 2.23× and 2.34×
  C CPU. Logs are under
  `/var/tmp/pg-lisp-p12-plpgsql-variable-pool-qualified.9X0hv2/`.
  The owned client suite passed all 189 executed scenarios on each
  engine. This run used the existing startup-timeout deferral. The
  focused declaration-scope Rove test also passed after applying the
  formatter's indentation changes to the touched forms. Client logs
  are under `/var/tmp/pg-lisp-p12-pool-client-parity.NdZIe8/`.
  The post-pool warm profiles verified 120 executions each for the
  branch and both WHILE widths at 200,000 rows. The synchronized
  integer expression template lookup was on 12.8% of branch CPU
  stacks, 10.4% of int4 WHILE stacks and 9.9% of int8 WHILE stacks.
  Logs are under `/var/tmp/pg-lisp-p12-post-pool-routine-profile.7EZO1L/`.
  A slice-local memo for the current shared template tables reduced
  median paired CPU by 10.4–15.1% across the branch, both WHILE widths,
  dynamic FOR and handled exceptions. Forty alternating pairs at
  20,000 rows also covered both integer SQL controls and the 127-byte
  ASCII set. Control CPU changed by −1.3% to +0.1%. Allocation and peak
  RSS changed by less than 0.1% across the eight cases.
  Logs are under `/var/tmp/pg-lisp-p12-plpgsql-variable-template-memo-ab.8zm16x/`.
  Strict compilation, four focused Rove tests and 90 fresh pairs
  passed. The five PL/pgSQL median CPU ratios were 2.04–2.78× C at
  20,000 rows and 2.14–2.99× at 50,000. The branch measured 2.73×
  and 2.99× respectively. Across the 18 combinations, only the cold
  20,000-row bytea set exceeded 3× CPU, at 3.71×. Peak RSS remained
  3.95–5.39× C. Reports are under
  `/var/tmp/pg-lisp-p12-plpgsql-template-memo-qualified.rXyBu6/`.
  The current-worktree recheck passed 90 fresh pairs across nine
  routine workloads and both row counts. Seventeen of eighteen CPU
  medians were within 3× C. The cold 20,000-row bytea case measured
  3.43×, with 5.32 ms median Lisp CPU and 1.16 ms median collection.
  Peak RSS ratios remained 3.98–5.43×. Logs are under
  `/var/tmp/pg-lisp-p12-current-milestone-recheck.GF88qe/`.
  An isolated INSERT SELECT trial reused the 64-row heap batch writer
  for inline integer, bigint, ASCII127 and bytea127 rows. At 20,000 and
  50,000 rows, row counts and sums matched, heap page publications fell
  by 28–50×, and setup CPU and allocation fell in all eight smoke cases.
  Setup peak RSS moved in both directions. The trial only admitted
  inline rows in controlled fixtures. The existing bytea TOAST relation
  stayed in place. Logs are under
  `/var/tmp/pg-lisp-p12-population-page-baseline.009uO3/` and
  `/var/tmp/pg-lisp-p12-population-page-trial.QsPgI6/`.
  In 24 fresh-server pairs of the four routine holdouts at both sizes,
  median paired setup CPU fell 70.2–80.9%, setup allocation fell
  45.5–72.1%, and setup peak RSS fell 2.4–10.4 MiB. Peak RSS through
  the third call fell 2.2–10.5 MiB. The first three calls combined used
  12.0% less CPU for 50,000-row ASCII127 and up to 8.0% more CPU for
  the narrow 20,000-row cases. The bytea cold CPU gap remains open.
  All routine result checks passed. Logs are under
  `/var/tmp/pg-lisp-p12-population-routine-ab.Sioycr/`.
  The plan trace confirmed that the narrow fixtures use ProjectSet over
  Result. The varchar and bytea fixtures wrap the same producer in a
  Subquery Scan and project one bound payload. All assignments were
  direct source columns with destination coercion. Logs are under
  `/var/tmp/pg-lisp-p12-population-plan-trace.eTgilm/`.
  The executor now batches eligible inline rows from independent generated
  sources through the same heap writer used by literal VALUES. The bound
  2,000-row smoke test counted 40 page publications for integer and bigint
  and 72 for ASCII127 and bytea127. Focused Rove checks passed. An owned
  server verified oversized bytea, savepoint rollback after an assignment
  error, the scalar transition after a simulated batch rejection, and
  indexed targets. Logs are under
  `/var/tmp/pg-lisp-p12-production-population-smoke.07VI7o/` and
  `/var/tmp/pg-lisp-p12-production-population-invariants.Jz5Hw6/`.
  The production A/B repeated all 24 fresh-server pairs with only the
  admission check disabled in the baseline. Median paired setup CPU fell
  70.1–81.0%, allocation fell 41.7–66.2%, and setup peak RSS fell
  0.5–16.6 MiB. The 20,000-row narrow trials moved a roughly 2 ms GC
  from setup to the third routine call. The same bytea trial moved its
  first-call collection into setup and reduced cold CPU by 10.9%. At
  50,000 rows, bytea cold CPU rose 3.0%. All routine results matched.
  Logs are under `/var/tmp/pg-lisp-p12-production-population-routine-ab.9fzpfk/`.
  The paired DML suite passed 119 SQL cases and 26 controlled concurrency
  cases, plus portal and restart checks. It now covers generated inserts,
  savepoint rollback after a complete batch and a late cast error, and
  visibility of the committed rows after restart. Logs are under
  `/var/tmp/pg-lisp-p12-production-dml-image-qualified.wAMbAi/`.
  The direct C comparison passed 40 pairs with five repetitions per
  case and size. All eight median routine CPU ratios met 3×, ranging
  from 1.88× to 2.86×. Cold bytea was 2.86× at 20,000 rows and 2.22×
  at 50,000 rows. Median routine peak RSS remained 3.69–4.73× C.
  Median setup CPU ranged from 2.94× to 3.50× C. Logs are under
  `/var/tmp/pg-lisp-p12-production-routine-c-qualified.QpqvSY/`.
  The admission check limits varlena targets to text, character strings
  and bytea so the inline probe does not encode large structured datums.
  It clears the layout scratch before oversized rows enter scalar TOAST.
  The regular-filesystem comparison passed all 86 pairs after that change.
  At 20,000 rows, 21 of 22 median routine CPU ratios met 3×. The branch
  case used 3.32× C CPU, and cold bytea used 2.71×. All four 50,000-row
  holdouts met 3×, including bytea at 2.21×. Median routine peak RSS
  remained 3.81–4.99× C. Logs are under
  `/var/tmp/pg-lisp-p12-production-routine-disk-qualified.A3qA24/`.
  The mixed-width DML regression crosses the inline threshold within one
  statement. Review verified one nine-row inline batch followed by 91
  scalar writes in source order. Forced batch rejection wrote all 100
  rows through the scalar path and evaluated each assignment once. The
  paired suite passed 121 SQL cases, 26 controlled concurrency cases,
  and portal and restart checks. Logs are under
  `/var/tmp/pg-lisp-p12-production-dml-mixed-toast-qualified.nsDc4S/`.
  The shared target guard now covers literal and generated inserts. Scalar
  fallback uses the regular tuple publisher without a publication lookup
  because relation admission has already excluded the XID from logical
  capture. Focused Rove checks verified the 64-row cap and ordered fallback.
  The polished implementation passed the same 121 SQL cases, 26 controlled
  concurrency cases, and portal and restart checks. Logs are under
  `/var/tmp/pg-lisp-p12-production-dml-polished-qualified.vY7YSV/`.
  A fresh profile verified 60 CPU and 15 allocation repetitions at
  100,000 rows for PL/pgSQL branching, integer WHILE and handled exceptions.
  GETF accounted for 15.3%, 8.0% and 13.5% of CPU samples, respectively.
  The branch samples spread that cost across expression evaluation, routine
  resolution and statement dispatch. Logs are under
  `/var/tmp/pg-lisp-p12-current-plpgsql-profile.YWeb5S/`.
  A decoded procedural-statement trial captured block and IF fields once
  while preserving scoped declarations, labels and interrupt polls. Direct
  checks matched 18 results and six error or cancellation outcomes. All
  48 fresh-server pairs at 20,000 and 50,000 rows matched routine results.
  Median paired CPU rose 2.2–6.7% across the int4 and int8 branches,
  integer WHILE, dynamic FOR and handled exceptions. SQL control CPU
  changed by −1.6% to +3.5%, and allocation changed by less than 1% in
  all cases. The decoded runner remains experimental. Logs are under
  `/var/tmp/pg-lisp-p12-decoded-plpgsql-ab.fKxNK2/`.
  The unordered SUM reader now binds a direct column operand and static
  call fields for ordinary unary stored functions. It resolves the admitted
  routine descriptor on every call and uses the existing evaluator.
  The prototype matched all 48 fresh-server pairs. Branch CPU fell
  11.1–15.9% across int4 and int8 at 20,000 and 50,000 rows. Procedural
  loop, dynamic FOR and exception CPU fell 3.6–7.7%, with routine
  allocation effectively flat. The SQL control changed by −3.9% to
  +1.0%. Logs are under `/var/tmp/pg-lisp-p12-bound-sum-stored-routine-ab.UhtrMo/`.
  The production disk comparison passed 106 pairs after this change.
  All 22 medians at 20,000 rows and eight medians at 50,000 rows met
  3× C routine CPU. The branch was 2.995× at 20,000 rows and 2.58× at
  50,000 rows. Median routine peak RSS was 3.88–5.16× C. The focused
  Rove check verifies descriptor resolution on every row, including a
  replacement descriptor, a widened signed value and NULL. Logs are
  under `/var/tmp/pg-lisp-p12-production-stored-sum-disk-qualified.LpHmK1/`.
  The measured C peaks imply 3× ceilings of 53.8–89.0 MiB.
  At the beginning of setup, Lisp was already at 68.3–74.2 MiB.
  That exceeded the corresponding ceiling in 27 of 30 cases.
  The timed routine peaks exceeded their ceilings by 26.1–42.2 MiB.
  Reaching those ceilings requires reducing the process baseline
  as well as setup and routine allocation.
  Mapping snapshots on the current build put ready RSS at
  64.1 MiB across int4, bytea127 and ASCII127. The core accounted
  for 50.6 MiB, of which about 1.3 MiB was anonymous copy-on-write.
  After loading and verifying 50,000 rows, core RSS was 58.1–58.2 MiB.
  Anonymous RSS across all mappings rose from 12.3 MiB at startup to
  38.0 MiB for int4, 49.0 MiB for bytea127 and 57.9 MiB for ASCII127.
  Logs are under `/var/tmp/pg-lisp-p12-p13-rss-mappings-checked.hdhYvJ/`.
  An image built with compiler debug level zero reduced the
  core file by 5.53 MiB. In the four checked 50,000-row cases,
  core-backed RSS after load and verification fell 0.9–1.1 MiB.
  Total RSS ranged from 4.9 MiB lower to 3.0 MiB higher, with
  most of that variation in anonymous memory. The compiler
  setting remains diagnostic. Logs are under
  `/var/tmp/pg-lisp-p12-server-core-debug-policy-probe.iMjHzB/`.
  The ordinary source launcher used a 51.2 MiB GC interval
  with the pinned runtime. The saved performance core used
  32 MiB. In three fresh paired 50,000-row loads, source-ready
  RSS was 126.9–188.0 MiB and source-checked RSS was
  156.1–193.3 MiB. The saved core measured 63.9 MiB ready and
  97.7–117.8 MiB after the same checks. The first source run
  used a precompiled pg but a cold Swank cache. Later source
  runs reused both. This measures the launcher separately from
  the saved-image operation benchmarks. Logs are under
  `/var/tmp/pg-lisp-p12-source-boot-vs-core-probe.K0UMsd/`.
  With both FASL caches warm, a full collection after readiness
  reduced current RSS from about 127 MiB to 91.4–91.5 MiB.
  The collection itself raised the high-water mark to about
  132 MiB. After the same three checked loads, peak RSS moved
  from 1.5 MiB lower to 4.9 MiB higher. Logs are under
  `/var/tmp/pg-lisp-p12-source-startup-full-gc-probe.heEjTi/`.
  A warm-loader comparison kept the runtime GC interval at
  51.2 MiB in every mode. A 16 MiB loader cap lowered readiness
  RSS by 13.2–13.7 MiB, and an 8 MiB cap lowered it by
  16.4–16.8 MiB. The 8 MiB cap raised peak RSS by 6.3–13.5 MiB
  by the end of the checked loads. The 16 MiB cap was also
  mixed at the end of the loads. The launcher remains on the
  32 MiB cap. Logs are under
  `/var/tmp/pg-lisp-p12-source-loader-gc-probe.omJrsL/`.
  Two saved images entering the same server function isolated the
  optional Swank package, with the listener disabled in both.
  The image without Swank was 1.72 MiB smaller and reduced
  pre-setup peak RSS by 0.77–0.79 MiB in four 50,000-row cases.
  Timed routine peak RSS fell 1.40–1.47 MiB for int4, int8 and
  ASCII127 and 5.50 MiB for bytea127. Routine CPU changed from
  3.15% lower to 1.31% higher. Both images passed all 24 row
  result checks. The production launcher continues to load Swank.
  Logs are under `/var/tmp/pg-lisp-p12-swank-image-rss-ab.Mlf7Gv/`.
  A regular-filesystem footprint snapshot counted the whole
  process tree and apportioned shared pages using Linux PSS.
  At readiness the Lisp process used 64.0 MiB PSS and C's
  nine processes used 29.4 MiB. After the checked 50,000-row
  int4, bytea127 and ASCII127 loads, Lisp/C cluster PSS was
  2.87×, 2.65× and 1.74× respectively. These are point-in-time
  samples. The operation benchmarks still track process
  high-water RSS. Logs are under
  `/var/tmp/pg-lisp-p12-p13-cluster-memory-snapshot.Yt4GNu/`.
  Heap tuple formation now takes the aligned header length from
  the layout that used it to start attribute placement. Like C
  heap_form_tuple, it uses that length for both data placement
  and the stored header. The REPL matched 288 byte-for-byte tuples
  with 1–128 columns and varied NULL placement. In 48 checked
  50,000-row SQL pairs, int4 and int8 refill CPU fell 1.2–3.7%,
  and ASCII127 fell 2.3–4.9%. Smallint, UUID and inet also used
  less refill CPU. Middle-delete bytea refill CPU rose 4.1%.
  Paired WAL matched and allocation was effectively flat.
  Logs are under `/var/tmp/pg-lisp-p12-p13-heap-header-once-ab.AGZUJt/`.
  The generated layout property passed all 160 cases and
  checked bitmap alignment, the returned size, the serialized
  header length, and round-trip decoding. It passed with five
  heap refill, tuple, varlena, compressed and numeric Rove
  checks on a fresh worker. Strict compilation also passed.
  The current production core passed 78 paired routine runs on
  the regular filesystem. All 22 medians at 20,000 rows and
  the four 50,000-row integer, ASCII127 and bytea127 controls
  met the CPU target at 1.859–2.952× C. Median peak RSS across
  those cases was 3.816–4.997× C. Logs are under
  `/var/tmp/pg-lisp-p12-heap-header-production-qualification.pk87DU/`.
  A REPL follow-up collected external and variable-width tuple
  flags during the attribute layout walk. All five layout
  values matched in 576 cases spanning 1–128 attributes, NULLs,
  fixed-width types, short and wide varlena headers, and
  external descriptors. In the isolated two-column tests,
  integer layouts used 15–19% less CPU and varchar was nearly
  flat. A 64-column nullable varchar layout was slower.
  Across 54 tmpfs SQL pairs covering nine row types and two
  deletion layouts, median refill CPU fell 0.4–7.8% in all
  18 groups, including the 16-column nullable holdout. Initial
  load CPU was mixed, with alternating ASCII127 up 7.2%.
  Paired WAL bytes matched. Median allocation changes stayed
  within 0.05 MiB and refill peak RSS within 1.74 MiB.
  Logs are under `/var/tmp/pg-lisp-p12-p13-heap-layout-flags-ab.0vfooi/`.
  Skipping type checks for subsequent NULLs once variable
  width was known matched the same 576 REPL cases and removed
  the isolated wide-nullable slowdown. In 54 further tmpfs pairs
  its initial-load median fell 0.04–4.56% in every group. Refill
  fell 0.99–5.27% in 17 groups and rose 0.42% for middle-delete
  ASCII127. WAL matched and median allocation stayed within
  0.05 MiB. Logs are under
  `/var/tmp/pg-lisp-p12-p13-heap-layout-lazy-null-flags-ab.5vENnZ/`.
  The first 54-pair run with the compiled source implementation
  matched SQL results and WAL. Median refill CPU fell in 16 of
  18 groups, with alternating int8 up 3.0% and middle-delete
  indexed int8 up 1.6%. Setup was noisier, including middle-delete
  int2 up 10.9%. Allocation stayed within 0.06 MiB, while
  refill peak RSS rose 4.0 MiB for alternating ASCII127 and
  2.6 MiB for alternating indexed int8.
  Logs are under `/var/tmp/pg-lisp-p12-p13-heap-layout-production-flags-ab.bg3nd9/`.
  The 126-pair confirmation used seven samples per group on
  another pinned CPU. Refill CPU fell 0.19–6.22% in 17 groups
  and rose 1.32% for middle-delete indexed int8. Initial-load
  CPU fell in 15 groups and rose at most 0.73%. All WAL volumes
  matched. The alternating ASCII127 and indexed int8 peak RSS
  increases did not recur. Middle-delete bytea rose 3.97 MiB
  at setup and 1.76 MiB at refill. Logs are under
  `/var/tmp/pg-lisp-p12-p13-heap-layout-production-flags-confirm.HraGXb/`.
  The cursor now checks the 1-based slot before offset arithmetic.
  The refill fixture verifies that slot zero signals without
  changing the page and that a positive cursor past the page
  returns NIL. Six focused Rove checks passed on the polished
  source. The direct header property also passed 160 trials
  with seed `1250866528902822351`.
  The resulting saved image passed strict compilation and 78 paired
  routine runs on the regular filesystem. All 26 workload medians met
  the CPU target at 1.768–2.957× C. Peak RSS was 3.811–5.032× C,
  above the target in every workload. Logs are under
  `/var/tmp/pg-lisp-p12-heap-flags-milestone-recheck.zO8W8U/`.
  The phase breakdown shows every workload above 3× its
  corresponding C peak before routine execution. In 21 of 26
  groups, the pre-setup pg-lisp peak alone already exceeded
  that budget. During execution, the 50,000-row SQL cases
  added 0.04–0.43 MiB, while procedural routines at 20,000
  rows added 9.08–18.28 MiB. The latter still have a
  measurable execution allocation target independently of
  the baseline and population costs.
  The current RAM-backed allocation profile verified eight
  routine workloads. In the many-expression loop, 62.9% of
  allocation samples came directly through statement execution
  and another 10.1% through the loop body. The int4 and int8
  loop profiles attributed 19.6–26.5% to preparing bound
  integer expression plans.
  Logs are under
  `/var/tmp/pg-lisp-p12-current-routine-allocation-profile.8TqD3r/`.
  The stack-table trial passed all 35 pairs. It saved
  0.61 MiB per routine for both integer WHILE widths
  and 2.75 MiB for the many-expression loop. CPU stayed
  within 1.5% and peak RSS was effectively flat, so it
  stayed experimental. A second trial targeted the bound
  integer expression plan by storing a single variable
  directly when a binding vector would have length one.
  Logs are under `/var/tmp/pg-lisp-p12-loop-stack-cache-ab.zlzOrg/`.
  The single-binding plan trial passed 35 pairs. It saved
  0.60–0.62 MiB in the two integer WHILE routines and
  5.23 MiB in the many-expression loop. CPU rose
  0.73–3.58% in those cases and peak RSS was effectively
  flat.
  Logs are under
  `/var/tmp/pg-lisp-p12-loop-single-binding-typed-ab.tXmfGB/`.
  The callable evaluator selects the binding shape once and
  retains invocation-local value storage. The same-image trial
  passed all 35 pairs. At 20,000 rows, CPU fell 2.61% for the
  int4 WHILE, 0.56% for int8, and 5.17% for the many-expression
  loop. Allocation fell 0.61 MiB for each single-expression
  loop and 5.20 MiB for the many-expression loop. Other
  procedural cases changed by −3.07% to +0.64% CPU and peak
  RSS stayed within 0.15 MiB. Logs are under
  `/var/tmp/pg-lisp-p12-loop-bound-closure-callers-ab.5SOxj9/`.
  The production evaluator passed strict compilation, twelve
  focused Rove tests, 1,659 C comparisons, binary Bind and
  DataRow checks, and 46 anonymous DO cases with four extended
  protocol cycles. It passed all 78 routine pairs. Twenty-five
  of 26 CPU medians met 3×, spanning 1.802–3.034× C. The branch
  workload was the CPU miss. Peak RSS was 3.808–4.993× C.
  The measured C peaks put the 3× ceiling below 80 MiB in
  24 groups. The other two ceilings were 87.2 MiB for ASCII127
  and 89.0 MiB for bytea127 at 50,000 rows. Lisp was at
  66.8 MiB before population and reached 110.5 and 113.1 MiB
  during population. Routine execution added 0.0 and 0.2 MiB
  to the corresponding pre-routine peaks.
  Logs are under
  `/var/tmp/pg-lisp-p12-bound-closure-direct-do.G6KxSw/` and
  `/var/tmp/pg-lisp-p12-bound-closure-direct-routine-c-matrix.gEoEV7/`.
  The checkpoint CPU profile verified 80 executions per
  case for four procedural workloads at 100,000 rows and
  two SQL sets at 50,000 rows. Template binding was on
  10.2% of branch CPU stacks, including 2.7% directly in
  the binder. It was on 4.6–5.8% of the two integer WHILE
  and handled-exception stacks. Logs are under
  `/var/tmp/pg-lisp-p12-transient-binding-deep-cpu.kSqmI4/`.
  A one-shot binder trial inlined writes to the existing
  scratch vector, retaining name and type checks. All
  36 direct CL comparisons and 35 live pairs matched.
  At 20,000 rows, branch and handled exception CPU fell
  1.4% and 1.8%, int4 WHILE fell 0.8%, and int8 WHILE
  rose 4.9%. Allocation stayed flat. Logs are under
  `/var/tmp/pg-lisp-p12-specialized-transient-binding-ab.sRw1Tw/`.
  The 50,000-row repeat passed 55 pairs. Branch CPU rose
  1.4%, handled exceptions fell 1.0%, and both integer
  WHILE widths changed by less than 0.3%. The widened
  SQL controls varied from −3.3% to +2.4%. The existing
  binder stays in place. Logs are under
  `/var/tmp/pg-lisp-p12-specialized-transient-binding-wide-ab.VZFbyh/`.
  A separate invocation-vector trial constructs singleton
  argument and type vectors directly. It preserves generic
  coercion for other shapes and retains the identity of
  inputs already represented as vectors. All 55 live
  pairs at 20,000 rows matched. Branch and exception CPU
  fell 6.4% and 3.5%, int4 and int8 WHILE fell 2.0% and
  0.6%, and int4 and int8 FOR changed by −5.3% and +0.1%.
  Allocation stayed flat. Logs are under
  `/var/tmp/pg-lisp-p12-unary-invocation-vector-ab.OF8hvd/`.
  The 55-pair repeat at 50,000 rows lowered branch CPU
  3.7% and exception CPU 3.0%. Int4 and int8 WHILE fell
  3.7% and 5.4%, and int4 and int8 FOR fell 2.6% and 5.5%.
  Int4, int8, ASCII127 and bytea127 SQL controls stayed
  within 0.5%, with allocation and peak RSS effectively
  flat. PL/pgSQL now uses direct singleton vectors.
  Logs are under
  `/var/tmp/pg-lisp-p12-unary-invocation-vector-wide-ab.rJznOH/`.
  The resulting image passed strict compilation, six
  focused Rove tests, 1,659 C comparisons, binary Bind
  and DataRow, and 46 anonymous DO cases with four
  extended protocol cycles. A separate live review
  checked mutable positional aliases, legacy catalog
  data, and IN, OUT and INOUT parameter ownership.
  Logs are under
  `/var/tmp/pg-lisp-p12-unary-invocation-vector-qualification.XU17Sv/`.
  The resulting image passed 150 fresh routine pairs
  against C. All 30 CPU medians met 3×, at 1.575–2.858× C.
  The branch used 2.831× at 20,000 rows and 2.339× at
  50,000 rows. Peak RSS remained 3.734–4.917× C, above
  3× in every group. Logs are under
  `/var/tmp/pg-lisp-p12-unary-invocation-vector-c-matrix.9aHkRc/`.
  The same reports place 28 of the 30 peak RSS budgets below
  80 MiB. The two 50,000-row wide set cases had budgets of
  87.8 and 89.1 MiB, and the Lisp server had already reached
  109.3 and 111.8 MiB before invoking either routine. The
  50,000-row routines added at most 3.6 MiB to the setup peak.
  The current saved image repeated 36 regular-filesystem pairs
  for integer, ASCII127 and bytea SQL sets and two PL/pgSQL
  routines at 20,000 and 50,000 rows. All twelve CPU medians
  met 3× at 1.89–2.84× C. Peak RSS was 3.81–4.68× C.
  At 50,000 rows, ASCII127 and bytea reached 110.36 and 112.98 MiB
  in setup against 87.27 and 88.97 MiB budgets. Their routines
  raised the median peak by just 0.07 and 0.19 MiB. Logs are under
  `/var/tmp/pg-lisp-p12-current-wide-peak.XMexlK/`.
  Twelve allocation-profile runs verified the 50,000-row inputs and
  routine results. INSERT SELECT batching appeared on 91–95% of the
  setup allocation samples. Forming tuples accounted for 27% of
  ASCII127 and 14% of bytea samples. Page compaction accounted for
  11–12% on both integer widths and both wide inputs. These are
  inclusive sample counts. Logs are under
  `/var/tmp/pg-lisp-p12-current-wide-setup-allocation-profile.5uV9Rw/`.
  A statement-owned compaction workspace matched all 24 REPL page
  comparisons across six widths and four deletion layouts. In 40
  paired tmpfs runs it cut setup allocation on both integer widths
  by 0.69–1.68 MiB and on both wide cases by 2.35–5.98 MiB. Setup
  CPU changed by −2.3% to +1.7%. At 50,000 rows, ASCII127 setup peak
  fell 4.24 MiB and bytea peak rose 2.02 MiB. All 80 result checks
  passed. A second 40-pair run on the regular filesystem reproduced
  the allocation reductions and the opposite 50,000-row peak RSS
  effects. ASCII127 setup peak fell 4.37 MiB and bytea rose 5.97 MiB.
  The 20,000-row bytea routine also reproduced a 14.5% CPU increase.
  The production insert path keeps its existing compaction behavior.
  Logs are under
  `/var/tmp/pg-lisp-p12-insert-compaction-workspace-ab.IuxS9V/`
  and `/var/tmp/pg-lisp-p12-insert-compaction-workspace-disk-ab.hXvgQw/`.
  A separate precheck skipped heap batch compaction when the total
  packed tuple sizes left too little room for the incoming item.
  It matched all 330 REPL fit decisions, including fragmented pages.
  Across 40 regular-filesystem pairs, setup allocation fell by
  0.69–5.99 MiB and setup CPU changed from 5.3% lower to 2.7% higher.
  The 50,000-row bytea setup peak still rose 2.07 MiB, and the
  20,000-row bytea routine used 15.6% more CPU. All 80 results matched.
  The precheck remains experimental. Logs are under
  `/var/tmp/pg-lisp-p12-insert-compaction-fit-ab.opH24C/`.
  Reusing exact-size tuple buffers after each successful INSERT
  SELECT batch matched C in all 40 baseline and 40 candidate runs
  on the regular filesystem. Setup allocated 0.91–2.30 MiB less
  for both integer widths and 3.34–8.37 MiB less for ASCII127 and
  bytea127. Median setup CPU changed from 8.3% lower to 0.2%
  higher. At 50,000 rows, ASCII127 setup peak fell 4.73 MiB and
  bytea127 rose 1.88 MiB. Seven routine CPU medians met 3× C.
  The 20,000-row bytea127 routine used 3.13× C, and none of the
  eight routine peak RSS medians met 3×. Logs are under
  `/var/tmp/pg-lisp-p12-tuple-slot-reuse.VQnAU7/`.
  An additional trial reused the evaluated row vectors and removed
  their per-row list cells. All 24 baseline and 24 candidate runs
  matched C, and setup allocation fell another 0.89–2.32 MiB.
  At 50,000 rows, ASCII127 setup peak rose 5.22 MiB and bytea127
  fell 2.98 MiB. The existing tuple reuse remains in place and the
  evaluated row vectors are still allocated per row. Logs are under
  `/var/tmp/pg-lisp-p12-value-slot-reuse.TshVV0/`.
  A REPL test reused a UTF-8 byte buffer and a bounded view while
  constructing the tuple payload. It matched the existing encoder
  for 4-, 16-, and 127-character ASCII and for 127-character inputs
  ending in a two- or three-byte character. Across seven alternating
  batches of 500,000 encodes per case, median CPU fell 25–60% and
  allocation fell from 15.3–76.3 MiB to zero. This measures encoding
  and copying in isolation.
  The inline INSERT SELECT trial matched C in all 30 baseline and
  30 candidate runs on the regular filesystem. At 50,000 rows,
  ASCII127 and mixed UTF-8 setup allocated 6.90 and 7.64 MiB less,
  respectively, with peak RSS changes of +0.71 and +0.05 MiB.
  The integer and bytea controls allocated essentially the same
  amounts. Int4 setup CPU rose 23.1% at 50,000 rows, prompting a
  separate pinned repeat with that control and both text cases.
  Logs are under `/var/tmp/pg-lisp-p12-utf8-scratch.RZf7xK/`.
  The 50,000-row repeat matched C in all 25 baseline and 25
  candidate runs. Int4 setup CPU was 2.8% lower and int8 was 2.5%
  higher. ASCII127 and mixed UTF-8 again allocated 6.90 and
  7.64 MiB less, with setup CPU changes of +1.1% and −2.3%.
  Their peak RSS changed by +0.67 and +0.04 MiB. All five
  routine CPU medians met 3× C, and none of their peak RSS medians
  met 3×. Logs are under
  `/var/tmp/pg-lisp-p12-utf8-scratch-repeat.2xqOte/`.
  A single fill-pointer buffer per column reproduced the allocation
  savings in another 50,000-row run, but setup peak RSS rose
  1.62–3.13 MiB across all five groups, including the integer and
  bytea controls. The implementation uses the separately backed
  view from the two earlier matrices. Logs are under
  `/var/tmp/pg-lisp-p12-utf8-single-buffer.AtAaAc/`.
  The current 50,000-row run completed three C/Lisp pairs per
  routine. All six timed CPU medians met the target at 1.85–2.74× C.
  Peak RSS was 3.66–4.66× C. Setup peak reached about 94 MiB for
  integers and 108 MiB for ASCII127 and bytea127. The corrected
  allocation profiles attributed 56% of sampled allocation to
  ProjectSet for narrow input and 32% for wide input. Physical
  projection accounted for another 20% on wide input. See
  `/var/tmp/pg-lisp-p12-current-setup-allocation.bvFZbS/c-paired.jsonl`
  and `/var/tmp/pg-lisp-p12-current-setup-allocation-checked.gWUyvB/`.
  A same-image origin-capture trial for the generated-input insert
  path passed all 60 result checks. Median setup allocation fell
  3.10–4.62 MiB and CPU fell 0.9–4.7%. Only the candidate was
  recompiled in the live server and its pre-setup peak was
  7.5–7.6 MiB higher, so this run cannot establish peak RSS effects.
  See `/var/tmp/pg-lisp-p12-inline-no-origins.wvmzJi/`.
  The two cold-built Lisp images and C completed 108 checked runs
  at 20,000 and 50,000 rows. Paired setup medians allocated
  1.21–4.62 MiB less, reduced setup peak RSS by 1.04–4.98 MiB,
  and changed CPU by −9.55% to +0.20%. Routine peak RSS fell
  0.60–4.86 MiB. All routine medians remained at 1.91–2.98× C CPU
  and 3.55–4.71× C peak RSS. The 50,000-row integer set medians
  used about 9% more routine CPU than baseline despite zero GC
  inside those timed calls. See
  `/var/tmp/pg-lisp-p12-no-origins-cold-paired.0lgVkg/`.
  The 2,176 unit checks and the paired DML, RETURNING, restart
  and TOAST runs passed. See
  `/var/tmp/pg-lisp-p12-no-origins-dml-qualification.2MxsiK/`.
  Seven additional pairs per case at 50,000 rows lowered total setup
  and first-call CPU by 1.2–2.9% across int4, int8, ASCII127 and
  bytea127. Initial routine peak RSS fell 0.9–3.5 MiB. The warm
  integer calls used 2.6–4.3% more CPU, while warm ASCII127 and
  bytea127 changed by −0.4% and +1.3%. See
  `/var/tmp/pg-lisp-p12-no-origins-repeated.GdOUEm/`.
  Separately reusing temporary ProjectSet values and visit flags
  preserved retained rows, padding, and the final empty attempt in
  REPL checks. All 30 end-to-end pairs passed. Setup allocated
  3.0–3.1 MiB less, but median setup-plus-routine CPU rose
  0.5–2.4% and wide-row peak RSS rose 1.1 MiB. The ProjectSet
  scratch trial stayed out of production. See
  `/var/tmp/pg-lisp-p12-project-set-scratch.foSTXz/`.
  Returning a fresh ProjectSet output vector directly for an empty
  input prefix removed one copy per result. The REPL and paired binary
  result checks covered row ownership, NULL padding and source metadata.
  Across 24 warm pairs and 24 cold trios with C, setup allocation fell
  0.56–1.56 MiB. Cold integer setup CPU fell 2.9–5.1%, but peak RSS at
  50,000 rows rose 5.0 MiB for ASCII127 and 4.9 MiB for bytea127.
  Both increases reproduced in all three pairs, with readiness peaks
  less than 0.2 MiB apart. The change was reverted. See
  `/var/tmp/pg-lisp-p12-project-set-empty-prefix-ab.u3KiuO/` and
  `/var/tmp/pg-lisp-p12-project-set-prefix-cold.0l1jed/`.
  A 36-run census of the restored code sampled Linux RSS during setup
  and counted collections through the existing SBCL hook. At 48,000
  rows, ASCII127 and bytea127 both peaked near 108 MiB, versus 104.4 MiB
  at 50,000 and 52,000 rows. The difference was in anonymous pages.
  The wide cases collected once at 48,000 and 50,000 rows and twice at
  52,000 rows. Int4 and int8 collected once at each size and peaked
  near 91–93 MiB. All 36 binary result checks passed. This establishes
  a nonmonotonic setup baseline without attributing the prior
  candidate's RSS increase to a specific cause. See
  `/var/tmp/pg-lisp-p12-setup-gc-peak-census.YT1Bgt/`.
  A 96-run sweep compared 128, 256, 512 and 1,024 resident dirty
  pages on fresh servers running the same saved image. At 1,024 pages,
  50,000-row wide setup saved roughly 2% CPU but added 7.3–7.4 MiB
  peak RSS. At 128 pages, 20,000-row wide setup saved 2.6 MiB peak
  RSS but used 2.2–4.0% more CPU. At 50,000 rows and the same limit,
  ASCII127 peak RSS fell 3.1 MiB and bytea127 rose 1.0 MiB.
  The 256-page results were also mixed. All binary result checks
  passed. The resident limit stays at 512 pages. See
  `/var/tmp/pg-lisp-p12-dirty-resident-sweep.pnWxhN/`.
  The fixed 64-, 128-, and 256-row inline insert batch trial passed
  all 54 result checks. At 50,000 rows, 256 reduced integer setup
  CPU by 6.4–10.2%. ASCII127 and bytea127 setup allocated 4.65 and
  4.70 MiB less, but their setup peak RSS rose 4.93 MiB. The
  production limit stayed at 64. See
  `/var/tmp/pg-lisp-p12-inline-batch-size.e4cjIR/`.
  Charging aligned tuple bytes and line pointers against a one-page
  budget made the 600-row REPL fixture emit batches of 227, 227
  and 146 narrow rows and 50 wide rows per batch. A 54-run comparison
  tested one page and one and a half pages against the 64-row cap.
  At one page, integer setup CPU fell 2.2–6.7%, but wide inputs
  allocated about 1.8 MiB more and bytea127 peak RSS rose 3.3 MiB.
  The larger byte budget raised both wide peaks by 3.4–4.0 MiB.
  All result checks passed. Neither byte budget was adopted. See
  `/var/tmp/pg-lisp-p12-inline-byte-bound.SKrzOd/`.
  Skipping construction of the returned TID list for generated inline
  INSERT SELECT preserved stored CTIDs and savepoint entries. The
  600-row REPL fixture produced three byte-identical heap pages.
  At 50,000 rows, setup allocated 1.49–1.53 MiB less across all
  six workloads. Cold images raised peak RSS by about 4 MiB on
  ASCII127 and bytea127. Eight further cold pairs per case reproduced
  increases of 5.12 and 5.14 MiB. The mapping snapshots after setup
  put about 4.1 MiB of the wide increase in anonymous pages and
  about 1 MiB in saved-core mappings. The prototype was dropped.
  See `/var/tmp/pg-lisp-p12-no-tids-cold-paired.iRrqur/`,
  `/var/tmp/pg-lisp-p12-no-tids-cold-recheck.4MroRZ/` and
  `/var/tmp/pg-lisp-p12-rss-mappings.UfagFz/`.
  Commit `7c111b796c0` keeps the savepoint journal and removes the
  separate list of per-page insert offsets outside savepoints.
  At 20,000 rows, 15 pairs saved 295,120–327,856 allocated bytes
  across int4, int8, ASCII127, mixed-width UTF-8 and bytea127.
  At 50,000 rows, 25 pairs comparing the exact commits saved
  786,096–821,328 bytes across the same groups. Population peak
  RSS changed by −244 to +764 KiB. All live savepoint rollbacks
  restored the original row set. See
  `/var/tmp/pg-lisp-p12-insert-offsets.vSr0QB/` and
  `/var/tmp/pg-lisp-p12-insert-offsets-rss.xDpNUG/summary.txt`.
  Commit `82e67061b25` skips the expanded environment for terminal
  fused ProjectSet consumers that request projected values. Thirty-five
  fresh pairs at 50,000 rows saved 2.37–2.46 MB of allocations and
  2.16–3.26 MiB of population peak RSS across native int4, int8,
  ASCII127, UTF-8 and bytea. Median setup CPU fell 0.2–5.6% in those
  groups. The cast-wrapped int8 and ASCII127 holdouts used the existing
  path, with median CPU changes of +0.06% and +1.55%. All row and
  savepoint checks and all 2,231 Rove tests passed. See
  `/var/tmp/pg-lisp-p12-projectset-final.chWsHa/summary.txt`.
  A statement-dispatch trial read the leading type tag
  directly when present and kept property lookup for
  other field orders. All 55 pairs matched at 50,000 rows.
  The many-expression loop used 3.1% less CPU, the branch
  used 1.2% less, and the two WHILE widths used 0.5–1.3%
  more. Untouched SQL controls changed by up to 3%. The
  existing dispatcher stays in place. Logs are under
  `/var/tmp/pg-lisp-p12-leading-statement-tag-ab.jUXqvR/`.
  The combined P12–P14 image passed all 78 routine pairs
  on the regular filesystem. All 26 CPU medians met 3×
  at 1.768–2.979× C. Peak RSS remained 3.826–5.024× C.
  Logs are under
  `/var/tmp/pg-lisp-p12-combined-routine-c-matrix.5HLtSs/`.
  A separate TOAST planning trial reused the layout's header
  length and matched 144 REPL cases across four storage modes,
  both external-storage settings, and NULL placement. In five
  isolated repeats it reduced median CPU for int4, int8 and
  ASCII127 by approximately 12%, 9% and 4%, respectively.
  Twelve SQL pairs with external text and bytea verified row
  counts, ID sums, payload lengths and matching WAL bytes.
  Refill CPU changes ranged from 1.75% lower to 0.72% higher,
  and initial load ranged from 0.73% lower to 0.75% higher.
  The isolated gains did not carry over to external SQL work.
  The TOAST planner retains its existing header calculation.
  Logs are under
  `/var/tmp/pg-lisp-p12-p13-toast-layout-header-external-literals-ab.d5maY9/`.
  A stack-cons trial for the unary argument list matched all 32 fresh-server
  pairs. It saved 5.7–5.8% of branch allocation and 1.9–2.0% of handled
  exception allocation. Paired branch CPU changed by −0.7% to +3.4%,
  and peak RSS rose 0.6–0.9 MiB in every procedural group. The compiler
  used stack space for the list and replaced the evaluator tail call with
  a regular call. The trial remains experimental. Logs are under
  `/var/tmp/pg-lisp-p12-stack-sum-stored-routine-ab.UV6dR4/`.
  The cold 20,000-row bytea run used 5.66 ms median CPU, including
  1.30 ms of collection, and allocated 3.56 MiB. Subtracting per-sample
  collection leaves 2.86× C diagnostically. At 50,000 rows, the scan
  already uses scratch for clean misses. The measured routine
  allocated 0.66 MiB and spent no median CPU in collection.
  The final owned client comparison passed all 189 executed cases
  per engine with the prior startup-timeout deferral. It archived
  reports and removed the RAM workspace. Logs are under
  `/var/tmp/pg-lisp-p12-template-client-parity.qZs7n8/`.
  A regular-filesystem comparison ran five fresh pairs for int4, int8,
  ASCII and bytea SQL sets at both 20,000 and 50,000 rows. The cold
  20,000-row bytea miss reproduced at 3.53× C CPU. It allocated
  3.56 MiB there and 0.66 MiB at 50,000 rows. The other seven CPU
  ratios were 1.81–2.27× C, and peak RSS was 3.95–5.39× C. The runner
  checked space on the regular-filesystem data device and used tmpfs
  for its saved image. Logs are under
  `/var/tmp/pg-lisp-p12-cold-cache-regular-disk.ANxUMU/`.
  A retirement probe counted resident recyclable WAL page vectors before
  the owner was drained, then checked the populated row count. The
  20,000-row int4 and int8 loads retired 89 eligible heap vectors each.
  The ASCII and bytea loads retired 409 each, enough to supply about
  3.2 MiB of clean-read buffers. None were borrowed. The 50,000-row
  narrow loads retired 222 each, while the two wide loads retired 508
  each and accounted for 513 spilled references each. The 50,000-row
  wide scans already bypass clean-cache admission on misses, so they
  are retention and CPU controls for any reuse experiment. This probe
  did not transfer pages or time the retirement hook. Logs are under
  `/var/tmp/pg-lisp-p12-recyclable-page-inventory.Wvyw6g/`.
  A disposable same-image overlay passed all results across 64 servers.
  At 20,000 rows, clean misses consumed all 89 retired vectors for
  each integer case and all 409 for each wide case. Cold allocation
  fell 0.70 MiB for each integer width and 3.22–3.25 MiB for the
  wide cases. Reads were unchanged, including two on each warm run.
  Neither arm collected during the 20,000-row wide routine phase after
  overlay compilation, so this run does not qualify the cold CPU miss.
  At 50,000 rows the scratch scans consumed none of the 508 retained
  vectors. The ASCII case moved a collection from the warm to the cold
  run. The trial is evidence for reuse on clean misses, with an
  outstanding retention problem for oversized publications. Logs are
  under `/var/tmp/pg-lisp-p12-retired-buffer-handoff-ab.ESSN8v/`.
  The capped handoff skipped publications larger than the available
  clean cache. Across 64 runs on separately built images, cold
  20,000-row wide results saved 3.14–3.17 MiB and cold narrow results
  saved 0.70–0.73 MiB. Cold bytea CPU improved 26.1%, but collection
  moved into the warm run. Its median cold-plus-warm CPU rose from
  7.88 to 8.76 ms, and peak RSS rose 2.82 MiB. Cold ASCII CPU rose
  4.6%. Physical read counts stayed the same throughout. The three
  existing clean-cache Rove tests passed. The storage changes were
  reverted. Logs are under
  `/var/tmp/pg-lisp-p12-retired-buffer-capped-ab.FnFGWQ/`.

  After native scalar ranking was unified, three paired measurements
  for each of eight cases at 20,000 rows gave 2.31–3.10× C CPU for the
  source-loaded server. It peaked at 143.7–151.1 MiB, or 6.19–8.03× C.
  The 96 MiB saved image used 68.8–78.1 MiB peak RSS, or 3.13–3.83× C,
  and 2.72–5.45× C CPU across the same workloads in a separate run.
  The compact image spent 2.1–3.8 ms of median GC CPU on each case
  at the launcher's default 7 MiB collection interval.
  An 80-measurement A/B alternated 7 and 16 MiB collection intervals
  on the same saved image. The larger interval cut median CPU
  4.7–29.5% across all eight workloads and raised peak RSS by
  5.4–9.7 MiB. Allocation changed -4.3% to +3.2%.
  SQL scalar and bytea CPU improved most. The paired CPU and RSS
  targets still require further tuning.
  The current routine/savepoint image passed 48 measurements at 20,000
  rows. Lisp/C median CPU was 3.98× for scalar SQL int4, 4.28× for scalar
  SQL int8, 2.66× and 2.72× for the PL/pgSQL int4 and int8 WHILE controls,
  3.74× for the dynamic FOR, and 2.77× for the exception workload.
  ASCII and bytea SQL set routines used 2.42× and 4.59× C CPU.
  Peak RSS was 4.26–5.47× across the eight cases. Lisp allocation ranged
  from 1.86 MiB for scalar SQL to 19.82 MiB for the exception workload.
  A 573-sample dynamic FOR CPU profile attributed 14.3% of samples
  inclusively to procedural template bindings. Unqualified names now
  scan the same lexical bindings directly. Across seven alternating
  pairs per case, dynamic FOR CPU fell 6.9%. The int4 and int8 WHILE,
  branch, and exception cases fell 2.9–4.0%. The scalar SQL controls
  also fell 3.6–3.8%, so only the dynamic case exceeds that control
  movement. Allocation changed by at most 0.5%, and peak RSS rose
  0.6–0.8%. The paired tests exercise shadowing and qualified and
  numbered bindings.
  A same-image trial shared a parameter slot among repeated references
  to the same lexical name within an integer expression. Seven paired
  samples per case put dynamic FOR CPU 1.2% higher and the PL/pgSQL
  controls 1.9–5.0% higher. Allocation was effectively flat. The trial
  was reverted.
  Simple integer expression templates and invocation-local plans now
  retain their resolved result type, as C does in `exec_save_simple_expr`.
  Seven alternating pairs per case measured CPU reductions of 7.3%
  and 6.6% for int4 and int8 WHILE, and 3.6% for dynamic FOR.
  Branch, exception, and unchanged scalar SQL cases moved 0.9–2.1%.
  Allocation moved within 0.5%, and peak RSS rose 0.5–1.7% across
  the two images. Boolean conditions and integer results retain their
  types for both NULL values and later evaluations of the same plan.
  Added a PL/pgSQL FOR holdout whose bound varies with each input row
  and whose result depends on the final loop variable. At 20,000 rows,
  three paired samples per engine measured 3.62× C CPU and 5.15× peak
  RSS for the dynamic case. The int4 and int8 constant-bound FOR and
  WHILE cases used 2.65–2.80× C CPU. ASCII and bytea SQL set routines
  measured 2.47× and 4.45× C CPU. Peak RSS across all seven cases
  measured 4.34–5.18× C.
  A same-image trial omitted the assignment cast for already typed
  int4 loop bounds. All 42 runs returned the expected sums, but the
  three FOR cases saved only 1.0–2.1% median CPU, within the movement
  of the four unchanged workload controls. The trial was reverted.
    A current-image recheck required both the int4 type and a fitting
    value before bypassing coercion. Seven pairs per case at 20,000
    rows put dynamic FOR and constant int4 FOR within 0.3% CPU and
    constant int8 FOR 1.5% lower. All controls stayed within 0.7% CPU.
    Allocation and peak RSS moved by less than 0.4% in all six cases.
    Three focused Rove checks and all result comparisons passed.
    The implementation still uses the shared cast. Logs are under
    `/var/tmp/pg-lisp-p12-for-bound-cast.0S0xVN/`.

  A profile attributed 15.5% of dynamic FOR CPU samples and 14.9%
  of allocation samples to rebinding cached expression parameters,
  inclusively. Short-lived integer expressions now use a stack buffer
  for up to 32 slots. Larger expressions and plans that retain
  bindings still use heap vectors. Across 48 alternating same-image
  runs, Lisp allocation fell 3.1%, 3.7% and 8.9% in constant int4,
  constant int8 and dynamic FOR, 3.5% and 3.0% in the WHILE controls,
  and 12.7% in the branch case. PL/pgSQL CPU changed by −1.7% to +1.8%
  and peak RSS by at most 0.12%. The ASCII and bytea SQL set controls
  had allocation changes within 0.2%. Five focused Rove checks covered
  rebinding, NULLs, aliases, expression errors, both buffer sizes, and
  generated integer FOR cases.

  Direct assignments inside a loop now retain the source variable
  binding alongside the destination. Each iteration reads its current
  value and type, then uses the existing assignment and cast path.
  The cache belongs to the current loop invocation. A Rove test
  verifies shadowing, changing values, NULL, and integer-to-text
  assignment through the cached binding.
  Seven alternating same-server pairs of three 20,000-row executions
  measured 7.1%, 7.0%, and 10.2% lower CPU for dynamic FOR, int4 FOR,
  and int8 FOR. Allocation fell 13.8–13.9%. Other procedural controls
  moved within 3.8% CPU, and peak RSS moved within 0.1% in that
  comparison. Separate fresh-server runs measured 3.24×, 2.43×,
  and 2.41× C CPU for the three FOR cases and approximately 6.1× C
  peak RSS. An earlier trial also bypassed general bare-variable
  expression analysis. That shortcut was reverted after the branch
  workload regressed. Strict compilation, four focused Rove tests,
  the paired wire suite, and the transactional catalog and routine
  recovery suite passed.
    A stored integer FOR with a sole direct variable assignment now
    binds its source and target once, then calls the shared assignment
    path on each iteration. A new Rove check covers reversed and empty
    loops, the mutable positional argument alias, and FOUND. Across
    42 same-image pairs at 20,000 rows, CPU fell 2.5% for dynamic FOR
    and 6.8–7.6% for the constant-bound routines. FOR allocation fell
    2.2–2.3%. Other CPU medians stayed within 1.9%. In a separate
    30-measurement comparison, dynamic FOR used 2.96× C CPU and both
    constant-bound cases used 2.10–2.12×. FOR peak RSS was 5.01–5.07× C.
    Four focused Rove tests and the paired wire and full 1,649 SQL
    comparisons passed. Logs are under
    `/var/tmp/pg-lisp-p12-direct-for-body.XtcwmS/` and
    `/var/tmp/pg-lisp-p12-direct-for-qualification.8iiPB1/`.

  The named-FILTER image passed 126 routine measurements at 20,000
  rows and 24 matched direct SELECT controls. Median routine CPU was
  2.38–4.51× C and peak RSS was 4.36–5.58× C. Nine of 21 routine cases
  met the 3× CPU target. The int4 and int8 WHILE cases reached 2.88×
  and 2.98× C CPU, while integer FOR reached 3.48× and 4.04×.
  Each zero-argument SQL set routine used within 2% of its direct
  Lisp control's CPU. The 127-byte bytea set workload still had the
  highest relative CPU at 4.51× C. Its direct control
  measured 4.61×.
  At 6,000 rows, 54 paired plan measurements verified the same results
  for int4, int8 and ASCII varchar(127) joins and ordered index probes.
  C inlined an identity SQL wrapper on the join key and used a hash join.
  Pg-lisp retained the routine call and used nested loops, consuming
  13.5–18.0 seconds of CPU versus 0.87–1.56 ms on C. For ordered LIMIT
  on the nonnullable base column, both engines used the plain partial
  index and Lisp CPU was 4.83–5.72× C. Ordering by the routine expression
  kept that index in C after inlining, while pg-lisp used a sequential
  scan and top-N sort at 162–195× C CPU. The current hash and ordered
  index paths originally recognized only bare column references as keys.
  The portal's existing inlining proof now exposes a column through an
  immutable single-argument identity body. The planner checks the
  argument and result types and collations and keeps the bound call in
  the analyzed query. A fresh 54-measurement comparison selected hash
  joins for all three workloads at 2.95×, 2.71× and 3.94× C CPU.
  Median Lisp join CPU fell to 2.53, 2.65 and 6.00 ms respectively.
  Ordered LIMIT through the identity call used the base-column partial
  index at 4.03×, 4.08× and 2.83× C CPU. The paired wire suite also
  verifies that replacing the identity function changes both join and
  ordered results on the next statement.
  At 6,000 rows, separate SBCL CPU and allocation profiles compared
  int4, int8, ASCII varchar(127), and mixed UTF-8 varchar(127) with
  the same identity join and default work_mem. The mixed UTF-8 case
  spilled. Of 551 CPU samples, 23% included READ-CHAR and 8% included
  the spill character encoder. Of 5,013 allocation samples, 37%
  included heap tuple deformation and 28% included loading a spilled
  hash batch. In the in-memory ASCII case, heap tuple deformation
  accounted for 53% of 955 allocation samples. The numeric cases
  each spent about one fifth of their allocation samples retaining
  hash rows. C writes binary MinimalTuples to batch files. Pg-lisp
  already uses binary records for narrow integer keys, while general
  hash rows use the Lisp reader. The compact sort codec supports text
  rows, but its 4 KiB scratch buffer and bivalent streams would need
  different accounting from the hash path's 512-byte stream buffers.
  Hash batches now use that codec with one 1 KiB stack buffer per
  active read or write and retain their 512-byte I/O buffers. Narrow
  integer records keep their existing encoding. Larger or unsupported
  frames still use the general hash spill format. In 45 paired
  measurements of 6,000-row identity joins at 128 KiB work_mem, all
  five workloads spilled. Median CPU fell from 246 to 38 ms for ASCII
  varchar(127), 279 to 87 ms for mixed UTF-8, and 320 to 121 ms for
  predominantly four-byte UTF-8. Allocations fell from 49.1 to 11.4,
  30.0 to 25.7, and 37.0 to 32.5 MiB per join. Int4 and int8 CPU and
  allocations were within 4% of baseline. Median peak RSS increased
  by 0.4–3.0 MiB across the five workloads. The three text cases still
  took 16–20× C CPU and 3.7–4.6× C peak RSS at this work_mem.
  The post-costing saved image passed 72 measurements at 20,000
  rows, with three samples per engine across eight routine cases
  and four direct SELECT controls. Routine CPU ranged from 2.74× to
  5.08× C. The ordinary int4 set, ASCII varchar(127) set and handled
  exception met 3× CPU. Lisp median peak RSS was 98.9–103.3 MiB
  versus 17.9–23.9 MiB for C, and Lisp allocated 1.58–23.46 MiB.
  Bytea127 remained the slowest relative case. Its routine and direct
  control used 8.65 and 8.63 ms of Lisp CPU, with 4.83 MiB allocated
  in both. The corresponding C runs took 1.70 and 1.76 ms. The bytea
  CPU gap persists through the direct scan and aggregation path.
  Bare int4 literals in PL/pgSQL value expressions bypass the integer
  plan and lexical binding setup. Across 72 paired measurements at
  20,000 rows, median FOR CPU fell from 33.43 to 28.70 ms for
  integer and 43.30 to 37.35 ms for bigint. Each allocated 4.58 MiB
  less per query. Integer and bigint WHILE CPU fell 3.6% and 5.3%,
  and each allocated 1.54 MiB less. Branch and exception holdout
  CPU rose 3.5% and 0.6%, respectively, with allocations unchanged
  within 0.02 MiB. Peak RSS stayed within 0.5 MiB of baseline.
  The integer FOR case reached 2.94× C CPU; the bigint case
  reached 3.55×, and both remained at about 5.2× C peak RSS.
  An additional 24 paired measurements covered ASCII text and
  127-byte bytea SQL holdouts. Median Lisp CPU rose 5.5% for text
  and fell 0.3% for bytea. Allocations changed by at most 0.01 MiB
  and peak RSS by at most 0.22 MiB. The paired integer FOR fixture
  passed extrema, NULL and overflow errors, bound evaluation order,
  loop control, and cancellation.
  PL/pgSQL assignments now store integer values directly when they
  fit the destination width, including integer to bigint assignments.
  Values outside the destination range still use the cast path and
  retain its diagnostics. In 48 fresh paired measurements at 20,000
  rows, bigint FOR median CPU fell from 37.35 to 29.48 ms and
  allocations from 23.79 to 18.31 MiB. Integer FOR ran at 2.88× C CPU
  and bigint FOR at 2.83×. Integer and bigint WHILE also met the
  3× CPU target. Branch and exception CPU changed by −3.1% and +1.8%.
  SQL text and 127-byte bytea CPU changed by −6.2% and +2.1%.
  PL/pgSQL peak RSS remained about 100 MiB, or 5.1–5.2× C. The paired
  integer FOR, scalar PL/pgSQL, and exception fixtures passed.
  At 100,000 rows, 23% of 15,373 PL/pgSQL branch allocation
  samples included construction of a bound integer expression plan
  and 11% included the template binding vector. One-shot evaluations
  now read the current values into a single vector from the existing
  template. Repeated loop expressions still reuse their bound plan.
  In 80 alternating saved-image measurements at 20,000 rows, median
  branch CPU and allocation fell 4.7% and 24.0%. The handled
  exception fell 3.9% and 13.2%. Integer and bigint FOR and WHILE
  CPU changed by −0.7% to −1.8%, with roughly 8% less allocation in
  each case. ASCII and bytea SQL holdout CPU changed by less than
  1%. Peak RSS rose by 0.9–1.1 MiB across the eight workloads.
  The separate paired run still measured the branch at 3.74× C CPU.
  SELECT slices now reuse the last validated PL/pgSQL body without
  reacquiring the shared parse-cache lock. The slice keys on the
  routine descriptor, the shared cache table, and observation mode.
  In 80 alternating measurements, median branch CPU fell from 19.40
  to 17.66 ms. The exception and four loop holdouts improved by
  2.8–4.7%, with allocation changes below 0.2%. A fresh 48-measurement
  C comparison put the branch at 3.39× CPU and the exception and
  loops at 2.55–2.72×. Bytea set CPU remained at 4.39× C. Peak RSS
  across the eight workloads was 4.37–5.19× C. The paired binary
  suite passed, including live routine replacement in suspended
  portals. A focused statistics fixture records all three nested
  statements across repeated cached calls in one SELECT slice. The
  full statement-statistics suite passed after aligning two activity
  assertions with C. Application names are visible across roles,
  and PID −1 requests all backends.
  A separate RSS breakdown sampled three fresh processes per engine
  for the branch, ASCII set, and bytea set workloads at 20,000 rows.
  Lisp idle RSS was 68.7–68.8 MiB, of which about 55.5 MiB was
  file-backed. Loading the fixtures brought RSS to 97.0–104.9 MiB,
  including 35.6–43.4 MiB anonymous. The measured query added
  0.2–3.5 MiB. A full collection after the query brought resident
  memory to 68.4–71.7 MiB, with about 62 MiB file-backed. The C
  backend peaks were 19.4–23.7 MiB. The absolute peak gate remains
  open. These cases point to startup and fixture allocations as
  larger RSS contributors than routine execution itself.
  The inline octet-count planner now recognizes the byte-preserving
  cast from a varchar column to text for the exact native builtin.
  A character count, substring, or full-value consumer on the same
  slot still requires a decoded value. Short inline lengths reuse
  immutable size results. In 70 alternating measurements at 20,000
  rows, ASCII, mixed UTF-8, and three-byte UTF-8 varchar octet-count
  CPU fell 34%, 65%, and 71%, with allocation down 56%, 69%, and
  64%. Bytea127 allocated 7% less and took 1.4% more CPU.
  Character-count ASCII and the int8 set CPU were within 1% of
  baseline, and int4 set CPU fell 7.9%. Peak RSS changed by −2.7
  to +1.5 MiB across the seven workloads.
  The three varchar octet-count workloads measured 3.82–4.34× C
  CPU and 3.98–4.58× C peak RSS in 18 fresh paired measurements.
  The paired binary suite covers varchar defaults and mixed character
  and octet counts. Focused Rove checks cover native binding, legacy
  fallback, marker consumption, and the 255/256-byte cache boundary.
  Exactly bound native length calls now evaluate the unary argument
  directly after checking for an external TOAST slice. Five alternating
  saved-image samples per build reduced median bytea127 set CPU from
  8.91 to 7.13 ms and ASCII varchar(127) set CPU from 13.34 to
  11.81 ms. Each saved about 0.31–0.32 MiB of allocation. Scalar
  int4 and int8 holdout medians rose 4.2% and 4.4%, respectively.
  STRICT set and PL/pgSQL branch CPU changed by under 1%. Peak RSS
  changed by under 0.5 MiB across all six cases. The paired fixture
  checks exact overloads under a stored shadow, NULLs, bit lengths,
  and multibyte character and octet counts.

  Run `python3 src/lisp/t/routine-performance.py --postgres-bin <bin>`
  with psycopg 3. The initial 20,000-row run used three fresh-process
  samples per engine with alternating order and no CPU affinity. The
  scalar and set SQL cases are eligible for C PostgreSQL's normal
  inlining. The holdouts cover text,
  a set result, PL/pgSQL branching and a handled exception every 32 rows.
  The table gives medians. CPU and peak RSS measure the whole Lisp server
  and the C query backend. Peak RSS includes setup. C allocation is
  unavailable. Use `--skip-allocation` for separate CPU and RSS runs.
  The shared C benchmark fixture explicitly initializes UTF-8 with
  C collation. Under `LC_ALL=C`, the previously implicit encoding
  selected SQL_ASCII and caused psycopg to return bytes for the binary
  text verification. With the explicit encoding, the current saved
  image passed all 72 samples. Median CPU was 2.56×–6.99× C and peak
  RSS was 4.26×–5.46×. The int4 WHILE and long procedural loop met
  the CPU target. The inlinable SQL set case had the largest CPU gap
  at 6.99×, compared with 3.24× for the strict function-scan holdout.
  The paired direct and nested varchar view smoke also passed.
  At 200,000 rows, 1 ms CPU profiles collected 42 samples for a direct
  aggregate and 96 and 98 for the equivalent ordinary and strict set
  routines. Both routine profiles include row projection and spool
  write/read frames. In a separate 45-measurement work_mem sweep, the
  direct query took 29–31 ms CPU. The ordinary and strict set routines
  took 77 and 77 ms at 4 MiB, 82 and 80 ms at 64 KiB, and 61 and 60 ms
  at 64 MiB. Both still cost about twice the direct query with a large
  memory budget. A C plan check confirms the ordinary set case becomes
  a relation scan while the strict holdout retains a function scan.
  Single-target projection now evaluates that expression directly and
  allocates the same fresh result vector as general projection. In a
  36-measurement same-image trial, median CPU fell 15.0% and 12.3% on
  the ordinary and strict sets, and 9.7% and 8.3% on scalar int4 and
  int8. The PL/pgSQL branch holdout improved 3.5%, and text was flat
  (+0.4%). The trial compiled the replacement in each candidate
  process, so its higher peak RSS is not a clean deployment comparison.
  The paired binary wire, RETURNING portal, and 1,631-case
  defaults, checks and aggregates fixtures passed with direct projection.
  A fresh saved image passed 72 paired routine samples at 20,000 rows.
  Against the earlier image, median Lisp CPU fell 6.0% and 3.0% on the
  ordinary and strict sets, and 8.0% on scalar int4. Scalar int8 and text
  moved by less than 2%. Median peak RSS changed by at most 1.6%.
  The ordinary set still took 6.11× C CPU and the strict set 3.17×.
  The 7.6% increase in C CPU for the ordinary set between runs also
  contributed to its improved ratio. Peak RSS was 4.28×–5.52× C across
  the twelve workloads.
  The routine benchmark now includes widening and narrowing integer
  casts in both directions. Across 72 paired measurements at 20,000
  rows, compiling the cast bodies cut median Lisp CPU from 138.4 to
  5.85 ms for int4 input and from 141.8 to 6.63 ms for int8 input.
  Allocation fell from about 146 MiB to 1.82 MiB in both. The new
  CPU ratios are 4.7× and 4.9× C, with peak RSS around 5.3× C.
  Plain int8 varied in the first comparison but moved only +0.7% CPU
  in the repeat. Plain int4 moved +0.9% and text +6.6% in the first
  comparison.
  At 20,000 rows, the unary-negation benchmarks passed 48 paired
  samples with integer casts and ASCII text as holdouts. Median Lisp
  CPU fell from 135.4 to 4.20 ms for int4 and 138.4 to 5.35 ms for int8.
  Both allocated about 1.82 MiB, down from 139.85 MiB. CPU was 3.5×
  and 4.0× C after the change. The catalog fixture also checks the
  minimum bigint overflow and ordinary and NULL bigint results.
  The resumable plan wrapper now forwards each pull after the caller
  has polled for interrupts, dropping a duplicate poll. In 36 paired
  samples, ordinary set CPU was flat (+0.2%) and strict set CPU fell
  4.2%. Holdout CPU varied from −5.8% to +4.4%, with C CPU varying
  from −4.1% to +5.7%. Peak RSS changed by at most 1.2% on Lisp.
  The paired RETURNING and SELECT portal fixture passed on the ordinary
  launcher. Both saved images selected a sequential scan in the
  duplicate-key portal case, where the fixture expects an index scan.
  The narrow heap made that choice sensitive to ANALYZE. A reduced probe
  estimated three rows on the ordinary launcher and ten on the saved
  image when the lookup key appeared in its most-common-values sample.
  Adding payload to the fixture increases the heap scan cost while
  retaining the same duplicate keys and expected portal results.
  The paired portal fixture now passes on both launchers.
  A fresh run after the review refactors passed all 72 samples. Median
  CPU ranged from 2.55× to 4.97× C and peak RSS from 5.95× to 7.54×.
  Four workloads met 3× CPU: strict SQL set, int4 WHILE, the long
  procedural loop, and handled exceptions. Lisp allocated 1.82–59.53 MiB.
  The run after portal routine invalidation passed all 72 samples.
  Median CPU was 2.57×–5.11× C, peak RSS was 5.94×–7.52×, and
  allocation was 1.82–59.51 MiB. Relative to the prior Lisp run, CPU
  changed by −5.2% to +4.3% on eleven workloads and rose 18.2% on
  bigint WHILE. These measurements include separate process launches.
  Checking the last invoked descriptor before the weak-table lookup
  passed another 72 samples and the full paired wire suite. Bigint WHILE
  used 17.1% less CPU than the preceding run. The other workloads changed
  by −5.4% to +2.1%, with essentially flat allocation and peak RSS.
  Median CPU remained at 2.55×–5.30× C and peak RSS at 5.93×–7.50× C.
  The current saved server image passed 54 measurements at 20,000 rows,
  with three fresh processes per case and engine. Median Lisp CPU was
  2.65×–5.14× C. The ordinary int4 set, ASCII text set, scalar int4,
  and handled exception met the 3× CPU target. The bytea set was the
  slowest relative to C despite allocating less than half as much as the
  ASCII text set. Peak RSS was 97.1–101.4 MiB on Lisp, or 4.26×–5.42× C.
  Allocation ranged from 1.58 to 23.50 MiB.
  The equivalent derived-SELECT holdout passed 24 more measurements.
  Median Lisp CPU for bytea was 12.24 ms for the direct SELECT and
  8.19 ms through the routine. The direct int4 and int8 queries were
  also slower than the corresponding routine calls. The bytea gap
  therefore persists without routine invocation in this query shape.
  At 200,000 rows, 1 ms CPU sampling across five warm executions
  attributed 26 of 110 samples in the bytea routine and 47 of 135
  in its direct SELECT to heap tuple deformation. The ASCII set
  holdout also spent 46 of 180 samples there. The int8 set's
  leading Lisp self-cost was expression evaluation (8 of 50).
  C's bytea length reads the raw datum size without detoasting.
  Lisp already has a size-only scan path when the planner proves
  the column is used only for octet counts, but the paired bytea
  plans still show payload materialization across the query boundary.
  The existing eager SUM pull-up now accepts ordinary single-column
  heap subqueries with direct columns or simple scalar projections.
  It checks the derived column's origin and preserves its collation.
  Across 24 paired direct-SELECT measurements, median Lisp CPU fell
  from 6.34 to 3.83 ms for int4, 7.19 to 4.28 ms for int8, and
  12.24 to 8.15 ms for bytea. ASCII text CPU was essentially flat
  (13.25 to 13.01 ms), with allocation down from 11.26 to 10.34 MiB.
  Bytea allocation fell from 8.20 to 4.83 MiB. Paired checks cover
  NULL input, filtering, and an ordered LIMIT that retains its subquery.
  The full paired wire and aggregate harness passed, including
  concurrency, spill and restart checks. Its aggregate comparison pass
  also passed with all seven new derived-SUM setup and query cases
  (1,638 comparisons).

  | Case | Lisp/C CPU | Lisp allocation MiB | Peak RSS MiB, Lisp / C |
  | --- | ---: | ---: | ---: |
  | SQL int4 | 134.0× | 165.6 | 176 / 18 |
  | SQL int8 | 136.9× | 165.6 | 176 / 18 |
  | SQL varchar(127) input | 43.6× | 191.2 | 181 / 24 |
  | SQL set result | 27.9× | 34.0 | 176 / 18 |
  | PL/pgSQL branch | 43.4× | 113.7 | 176 / 20 |
  | PL/pgSQL exception | 31.4× | 174.8 | 176 / 20 |

  Sampling the scalar int8 and PL/pgSQL branch cases found parser and
  analyzer work during each row's call. SQL bodies are reparsed and
  planned on entry, and PL/pgSQL blocks are recompiled on entry.
  The raw-body cache now keys on the visible routine descriptor and
  statement-observation mode. Each use detaches the raw tree, including
  nested relation syntax. Types, names and parameters still resolve in
  the calling session. The repeat benchmark reduced median Lisp CPU by
  18.7%, 20.1%, and 16.9% for scalar SQL int4, int8, and text, and by
  57.2% and 63.3% for PL/pgSQL branch and exception. Allocation fell
  5.8–6.6% for scalar SQL and 44.7–47.5% for PL/pgSQL. SQL set-result
  performance and peak RSS were essentially flat. The 3× targets remain open.
  PL/pgSQL structural validation now runs on a cache miss, before the
  parsed body is published. With `check_function_bodies` off, the first
  invocation still validates the body. Anonymous DO blocks validate
  before execution. The repeated branch and exception benchmarks used
  2.4% and 4.5% less CPU and about 1.6% less allocation, with flat RSS.
  Stable and immutable scalar SQL bodies with one source-free SELECT
  can reuse a typed expression for integer arithmetic and text
  concatenation. The result still uses current arguments and the normal
  assignment cast. Other statements and statistics-enabled calls use the
  general path. In the six-case repeat, median Lisp CPU fell 90.3%,
  89.5%, and 86.7% for scalar int4, int8, and text. Their Lisp/C CPU
  ratios were 11.1×, 11.3×, and 4.9×. Set-result CPU was essentially
  flat. Peak RSS was essentially flat across the workloads.
  Typed integer arithmetic now reaches the existing arithmetic and
  range checks without dispatching through unrelated operators and
  casts. The next six-case repeat reduced median Lisp CPU by 28.3%
  and 24.3% for scalar int4 and int8, 15.3% for the SQL set case, and
  13.6% and 11.1% for PL/pgSQL branch and exception. The text case,
  allocation, and peak RSS were essentially flat. Scalar int4 and
  int8 still used 7.9× and 8.7× C CPU.
  Cached scalar evaluators now read arguments from the call's existing
  list, using preselected slots and ordinary checked SQL operations.
  Median CPU fell 13.4%, 11.7%, and 5.2% for int4, int8, and text.
  Allocation fell 18.6% for both integer widths and 2.0% for text.
  The set and PL/pgSQL holdouts varied by at most 1.6% in CPU, and
  peak RSS was flat. Scalar CPU was 7.2×, 7.8×, and 4.5× C.
  Evaluator eligibility is cached per routine descriptor when
  statistics collection is off. Scalar CPU varied by −2.4% to −1.0%
  in the next repeat. A paired prepared-call regression checks private
  replacement, rollback, committed replacement, and replacement with
  a volatile body while the reader keeps the same prepared statement.
  Evaluators accept vector arguments and report SQLSTATE 42P02 for a
  missing argument, matching the general executor.
  Admitted SQL set routines now reuse the fact that their plans have no
  index leases when applicable. Terminal sorts retain only the result
  projection, with a wire check that orders by unprojected expressions.
  Median set-case CPU and allocation fell by 4.2% and 4.4% respectively.
  Holdout CPU varied by at most 2.4%, and peak RSS was flat. The set
  case still used 24.6× C CPU.
  Cached scalar evaluators reuse the owned result of concatenation and
  continue to copy text arguments and cached literals. In three paired
  20,000-row samples per engine, varchar allocation fell from 28.6 to
  18.6 MiB and median Lisp CPU fell 4.7% across builds. Integer allocation
  was essentially unchanged. The set and PL/pgSQL holdouts used 2.6–3.6%
  more median CPU across builds. Lisp/C CPU ranged from 4.2× to 16.5×,
  with Lisp peak RSS of 176–181 MiB. The Rove regression checks that
  modifying returned text leaves the input and cached literal intact.
  A live CPU profile attributed 17.5% of PL/pgSQL branch samples and
  32.1% of exception samples to detaching cached syntax. A direct copy
  path for strings and immutable scalar syntax reduced median Lisp CPU
  by 5.4% and 6.6% in those two workloads across builds. The SQL
  holdouts varied from flat to 3.3% higher, with essentially unchanged
  allocation across all six cases. Four focused Rove cache and ownership
  regressions passed.
  Source-free routine expressions now resolve a known argument or variable
  directly. In three paired 20,000-row samples per engine, median Lisp CPU
  fell 21.7% for PL/pgSQL branches and 16.9% for handled exceptions.
  Allocation fell 13.8% and 9.5%. Median CPU varied by up to 2.9% on
  the SQL holdouts, and peak RSS varied by up to 2.5% across builds.
  PL/pgSQL now uses unique objects for RETURN and EXIT targets without
  allocating named symbols. The next paired run measured 3.8% and 5.2%
  less median Lisp CPU and 2.9% and 1.9% less allocation for branches
  and handled exceptions. SQL holdout CPU changed by at most 1.2%,
  and peak RSS by at most 2.5%, across builds. The nested control
  fixture checks two loop exits and a return from a called routine.
  A list-copy experiment skipped the recursive copy of the NIL terminator.
  The four focused cache tests and a dotted-list mutation probe passed, but
  median CPU moved −2.7% for branching routines and +7.5% for handled
  exceptions, with flat allocation. The experiment was reverted.
  Query owners with the current saved context layout now restore and save
  their special bindings directly. Held cursors with an older layout use
  the existing dynamic binder. After simplifying the generated cleanup
  code, set-case CPU fell 33.0% and allocation fell 62.9% in the paired
  repeat. Holdout CPU varied by at most 3.2%, and peak RSS was flat.
  The set case used 15.1× C CPU. The P13 cursor and ordered aggregate
  suite also repeated within 3.0% of its prior CPU medians, with no
  allocation or peak RSS increase.

  A post-P14 qualification repeat used three fresh 20,000-row samples per
  case and engine. All six cases still exceed both 3× targets.

  | Case | Lisp/C CPU | Lisp allocation MiB | Peak RSS MiB, Lisp / C |
  | --- | ---: | ---: | ---: |
  | SQL int4 | 6.9× | 2.8 | 176 / 18 |
  | SQL int8 | 7.4× | 2.8 | 176 / 18 |
  | SQL varchar(127) input | 4.4× | 18.6 | 177 / 24 |
  | SQL set result | 16.0× | 12.1 | 176 / 18 |
  | PL/pgSQL branch | 11.9× | 51.8 | 176 / 20 |
  | PL/pgSQL exception | 7.7× | 80.2 | 176 / 20 |

  Stored PL/pgSQL calls now share the validated control-flow tree and copy
  each reached expression or SQL statement before handing it to analysis
  or execution. The transactional catalog suite passed, and five focused
  Rove checks cover descriptor changes, syntax ownership, and mutation of
  raised diagnostic strings. Two paired runs with three 20,000-row samples
  each reduced median Lisp allocation by about 23% for branching and 37%
  for handled exceptions. Median Lisp CPU fell 2.7–8.4% and 11.4–15.0%,
  respectively. In the repeat, SQL holdout CPU changed by −0.1% to +4.3%
  with allocation and peak RSS essentially flat. A final repeat of the
  two PL/pgSQL cases after review measured 11.4× C CPU for branching and
  6.4× for handled exceptions, with roughly 176 MiB peak RSS in both.
  Both targets remain open.

  The persistent argument-default changes also ran against all six routine
  cases with three samples per engine. Median Lisp CPU changed by −3.6%
  to +1.4% across builds, with allocation and peak RSS essentially flat.
  Lisp CPU ranged from 4.4× to 16.9× C.
  After retaining prepared routine bindings, the same six cases measured
  4.4×–16.4× C CPU and 7.5×–9.7× C peak RSS. Lisp allocation was
  essentially flat.
  A repeat with transactional sequence cascades measured 4.5×–14.6× C
  CPU and 7.7×–10.0× C peak RSS. Allocation was essentially flat.
  The six-case repeat with bound view routines measured 4.4×–17.3× C
  CPU and 7.7×–10.0× C peak RSS. Allocation was essentially flat.
  SQL routines in FROM now fill the result spool in one body scan. The
  caller owns the spool even when the routine body closes before replay.
  In the six-case repeat the set workload used 48.9% less median Lisp CPU
  and 45.6% less allocation, with flat peak RSS. It measured 8.8× C CPU.
  Scalar and procedural holdout CPU varied by at most 1.2% in the repeat.
  Controlled 12,000-row runs compared one scan with reentering the owner
  on every row in the same process. CPU fell 41.2%, 38.1% and 32.9% for
  int4, int8 and varchar(127), and 3.9% for a spilled two-column result.
  Paired checks cover spill and quota, and native checks cover cancellation
  and indexed failure before a row is returned.
  PL/pgSQL loops reuse analyzed integer expressions within the active lexical
  scope and read variable values on every evaluation. The ordinary expression
  path still handles calls, SQL parameters, and casts. In a controlled REPL
  run of 30,000 iterations, median CPU fell 65%, 75%, and 74% for smallint,
  integer, and bigint. Allocations fell from about 23–24 MB to under 1 MB.
  Three paired 6,000-row samples of integer and bigint routine calls with
  eight loop iterations measured 8.1× C CPU and 9.6× C peak RSS for both
  types. The branching and varchar(127) holdouts measured 8.4× and 3.9×
  C CPU, respectively. The CPU and RSS targets remain open.
  Three paired 6,000-row samples of integer FOR routines measured 6.0×
  and 6.9× C CPU for integer and bigint result workloads, at about 9.6×
  peak RSS. Lisp allocated 15.1 and 16.8 MiB. The two WHILE loop
  holdouts measured 8.1× C CPU and the varchar(127) routine measured
  4.2×. These are separate workloads.
  The five-case repeat after adding label dispatch changed median Lisp CPU
  by −6.3% to +1.6% across builds, with allocation within 0.5%. All cases
  remain above the 3× CPU and peak RSS targets.
    After adding quoted argument aliases, three paired 20,000-row samples
    across ten cases measured 4.4×–11.5× C CPU and 7.6×–10.0× C peak RSS.
    The integer and bigint WHILE cases both used 9.5× C CPU and allocated
    65.6 and 66.2 MiB. The corresponding FOR cases used 7.5× and 8.0× C
    CPU and allocated 52.8 and 58.3 MiB.
    Reusing canonical argument names through C's default argument limit
    saved 0.55–0.69 MiB across the six PL/pgSQL workloads in a second
    three-sample run. Median PL/pgSQL CPU changed by 0.0% to 3.8% lower.
    SQL holdout CPU varied from 1.5% lower to 2.7% higher, with flat
    peak RSS across all ten cases. The paired medians still ranged from
    4.4× to 11.5× C CPU and 7.7× to 10.0× C peak RSS.
    A fresh baseline with SBCL 2.6.11.47-a591e0ae1 used three paired
    20,000-row samples per case. Median CPU ranged from 4.5× to 11.1× C,
    and peak RSS was 181–182 MiB for Lisp and 18–24 MiB for C.
    The integer and bigint WHILE cases used 9.3× and 9.1× C CPU,
    allocating 64.9 and 65.6 MiB. The FOR cases used 7.1× and 7.9× C
    CPU, allocating 52.2 and 57.6 MiB. The branch case had the highest
    CPU ratio at 11.1× and allocated 41.5 MiB.
    CPU profiling found integer expression analysis in 48% of branch
    samples and 33% of bigint WHILE samples. Stored PL/pgSQL now caches
    typed integer expressions by syntax identity and rebinds each
    invocation's variables. The cached expressions carry no live values.
    The rebinding preserves source identifiers, including quoted positional
    aliases when a local shadows the argument's declared name.
    Three paired samples per case reduced median Lisp CPU by 56% for
    branching, 32–34% for WHILE, 23–28% for FOR and 47% for handled
    exceptions. Allocation fell 41–67% across those cases. SQL holdout
    CPU varied by at most 2.4% and peak RSS was effectively flat.
    The procedural cases measured 3.4–6.3× C CPU, so both targets remain open.
    The cached integer expressions now reuse scalar SQL's direct evaluator.
    The final three-sample repeat, with a compact invocation plan, reduced
    median Lisp CPU by 35% and 30% for the integer and bigint WHILE cases,
    9% for branching, and 4–5% for FOR and handled exceptions. The SQL
    holdouts used 0.9–3.8% more CPU in that repeat, and allocation and
    peak RSS were essentially flat. An earlier SQL set outlier did not
    repeat. Procedural cases measured 3.2–5.7× C CPU and about 181 MiB
    peak RSS. Focused tests verify NULL, eager errors and overflow.
    Hoisting set-projection target lookups was reverted after five
    alternating same-process samples. The int4 routine gained 3.7% CPU,
    int8 used 6.6% more, and the wide text routines were flat.
    FROM routines now use compact spool records with the existing general
    format for large values. At 64 KiB work_mem, five alternating samples
    measured 19–20% lower CPU and 12% lower allocation for spilled int4
    and int8, and 72% lower CPU and 66% lower allocation for spilled
    varchar(127) input returned as text. At 4 MiB, integer cases stayed
    within 2.2% CPU and the mixed generate_series holdout within 0.7%.
    Both record formats coexist in one spill file and retain row order.
    Three fresh-process samples measured the ordinary set benchmark at
    8.6× C CPU. The same zero-argument routine declared STRICT blocked
    C's SQL-function inlining and measured 4.2× C CPU. The ordinary
    benchmark and the 3× targets remain open.
    Scalar stored FROM routines now replay directly through their existing
    materialized iterator. The first pull still finishes the routine body.
    Provenance capture, instrumented plans and composite projections keep
    the general ProjectSet path. In five alternating samples, SQL integer
    sets used 14–18% less CPU and 24–25% less allocation, including spills.
    Wide text sets used 10–11% less CPU and about 15% less allocation.
    The mixed generate_series holdout stayed within 1.1% CPU and peak RSS
    was effectively flat. Three fresh-process samples measured 5.5× C CPU
    for the standard set benchmark and 2.7× for its STRICT variant, with
    about 181 MiB Lisp peak RSS. Paired tests cover a later-row error before
    the first FROM row and a target-list call that still returns its first
    row. The live fixture also checks that LIMIT 0 skips volatile effects.
    In-memory FROM materialization now transfers its detached rows directly
    to the sole reader, avoiding a replay index and a second value copy.
    Five alternating same-process samples reduced median CPU by 4.2% for
    int4, 3.4% for int8, and 9.1% for in-memory varchar(127) returned as text.
    Allocation fell 2.3–2.5% for integers and 23.6% for text. Spilled
    cases varied by at most 2.9% in CPU with effectively flat allocation.
    Peak RSS was effectively flat. Three fresh-process samples put the
    ordinary set workload at 5.0× C CPU and the STRICT workload at 2.6×,
    both at about 181 MiB peak RSS. The scalar and PL/pgSQL holdouts used
    2–7% more CPU across builds, with effectively flat allocation.

    The current qualification used three fresh-process, 20,000-row samples
    per engine and case. The harness includes a STRICT set function called
    with a non-NULL integer argument. C PostgreSQL can inline the ordinary
    set function in FROM but excludes the STRICT function there. The STRICT
    case meets the 3× CPU target. The remaining cases exceed it, and all
    cases exceed the peak RSS target. The table reports medians.

    | Case | Lisp/C CPU | Lisp allocation MiB | Peak RSS MiB, Lisp / C |
    | --- | ---: | ---: | ---: |
    | SQL int4 | 6.99× | 2.7 | 181.3 / 18.2 |
    | SQL int8 | 7.32× | 2.7 | 181.3 / 18.4 |
    | SQL varchar(127) input | 4.48× | 18.5 | 181.9 / 23.6 |
    | SQL set result | 5.06× | 4.3 | 181.3 / 18.3 |
    | SQL STRICT set result | 2.59× | 4.3 | 181.3 / 18.7 |
    | PL/pgSQL branch | 4.53× | 13.7 | 181.3 / 19.7 |
    | PL/pgSQL WHILE int4 | 4.01× | 25.9 | 181.3 / 19.7 |
    | PL/pgSQL WHILE int8 | 4.18× | 26.5 | 177.0 / 19.7 |
    | PL/pgSQL FOR int4 | 4.88× | 28.6 | 181.3 / 19.8 |
    | PL/pgSQL FOR int8 | 5.91× | 34.1 | 181.2 / 19.8 |
    | PL/pgSQL exception | 3.18× | 23.4 | 181.2 / 19.9 |

    The set-result benchmark verifies the C plans after measurement. The
    ordinary function becomes a sequential scan of the input table, while
    the STRICT function retains its Function Scan. The harness also checks
    that the STRICT function returns no rows for a typed NULL on both
    engines. A three-sample repeat measured 6.77× C CPU for the ordinary
    case and 2.74× for the STRICT case, with about 4.3 MiB allocated in each.

    PL/pgSQL now uses an association list for the per-loop expression plan
    cache. It retains expression identity and caches failed preparations for
    the current lexical scope. In three fresh-process samples per case,
    median Lisp CPU fell 4.6%, 4.3%, 3.4%, and 2.5% for WHILE int4, WHILE
    int8, FOR int4, and FOR int8. Allocation fell 15–18% across those cases.
    Branch and exception holdouts changed by less than 1% in CPU, and
    peak RSS was effectively flat across the sweep.

    A longer-body holdout runs 16 distinct assignment expressions per
    loop iteration. At 5,000 calls, promoting the association list to a
    hash table after eight entries changed median Lisp CPU from 86.18 to
    85.71 ms and allocation from 15.82 to 19.97 MiB. Peak RSS stayed
    near 177 MiB. The four short-loop cases retained their allocation
    savings, with mixed CPU results. The hash-table promotion was reverted
    and the longer-body workload remains in the benchmark.

     A fresh paired run after the aggregate and variadic resolver changes
     completed three 20,000-row samples per engine across all twelve cases.
     Median Lisp/C CPU ranged from 3.23× for the STRICT set result to 9.17×
     for SQL int8. SQL varchar(127) measured 4.51× and the longer procedural
     holdout measured 5.34×. Median Lisp peak RSS was 177.2–177.9 MiB,
     compared with 18.1–23.7 MiB on C. Lisp allocation ranged from
     2.7 to 62.6 MiB. All cases exceeded both 3× targets in this run.
     Allocation profiles identified aggregate input row construction across
     both integer workloads. Ungrouped transitions now reuse their input
     container. Three fresh paired samples saved about 0.9 MiB per
     20,000 rows for SQL int4, int8 and varchar, the STRICT set case, and
     the PL/pgSQL branch holdout. Median peak RSS matched the preceding
     run to 0.1 MiB. The sequential runs showed mixed CPU changes.
     The aggregate Rove suite passed all 108 tests, including the
     ungrouped query that mixes immediate and ordered transitions.
     The measured C backends imply a 3× peak RSS budget of roughly
     54–71 MiB for these cases, below the project's practical 80–100 MiB
     Lisp process floor. The requested ratio remains unmet. The current
     Lisp build also has headroom above that floor.
     The core six-case sweep after the packed-variadic resolution changes
     passed three paired 20,000-row samples per case. In the order of
     SQL int4, int8, varchar(127), set result, PL/pgSQL branch and handled
     exception, median Lisp/C CPU was 7.34×, 7.20×, 4.03×, 5.49×,
     4.05× and 3.22×. Lisp allocation was 1.82, 1.82, 17.64, 3.37,
     12.82 and 24.73 MiB. Peak RSS was 181.0–182.0 MiB on Lisp and
     18.3–23.9 MiB on C. Both 3× targets remain open for these cases.

       A repeat with the workflow's SBCL 2.6.10.334-ab0880140 and a clean
       C PostgreSQL 20devel build used three fresh 20,000-row samples per
       engine across all twelve cases. Median Lisp/C CPU ranged from
       2.65× for the STRICT set result to 7.66× for SQL int8. The ordinary
       set result used 5.45× CPU, SQL varchar(127) used 4.42×, and the
       longer PL/pgSQL loop used 5.63×. Lisp allocation ranged from
       1.82 to 61.63 MiB. Median peak RSS was 145.7–146.3 MiB on Lisp
       and 18.7–24.2 MiB on C. Only the STRICT set case met the 3× CPU
       target, and all cases exceeded the 3× peak RSS target.

       The post-split run used the same twelve workloads and three fresh
       paired 20,000-row samples per case. All result checks passed.
       Median Lisp/C CPU ranged from 3.23× for the STRICT set result to
       9.05× for SQL int4. The ordinary set result used 6.46×, SQL
       varchar(127) used 4.21×, and the longer procedural loop used 5.19×.
       Allocation ranged from 1.79 to 61.63 MiB. Peak RSS was
       146.7–147.2 MiB on Lisp and 18.7–24.2 MiB on C. Both 3× targets
       remain open for all cases in this run.
       CPU sampling across twenty prepared executions each of SQL int4,
       int8 and varchar(127) found call metadata lookup on all three.
       The int4 sample also showed evaluator-cache mutex and hash lookup.
       The scalar profiles collected 41–103 samples each, so they locate
       candidate costs without quantifying a prospective speedup.
       The longer PL/pgSQL loop collected 1,886 samples. Association
       lookup, FIND, string comparison and GETF together accounted for
       about 31% of sampled leaf frames.
       An adaptive loop-cache trial switched from an association list to
       an EQ hash table after eight entries per lexical scope. The loop
       binding Rove test and all twelve paired workloads passed. The
       long loop used 2.7% less median CPU but allocated 27.2% more.
       Short loops did not exercise the hash path. The trial was reverted.
       A same-image diagnostic replaced the scalar evaluator's external
       mutex with SBCL's synchronized weak hash table. Three alternating
       samples per variant measured CPU changes of −16.1%, −4.3%, and
       −0.1% for SQL int4, int8 and varchar(127). The STRICT set, branch
       and exception holdouts moved +6.3%, +13.0%, and −1.6%. Integer
       allocation was flat except for a 4.3% increase on int4. Peak RSS
       changed by at most 0.3%. The diagnostic did not establish a
       consistent improvement, so the existing locking remains in use.
       A one-entry cache scoped to each SELECT execution slice now
       bypasses that shared lock when the visible routine descriptor
       and the evaluator table still match. Three fresh paired samples
       across all twelve cases passed. Median Lisp CPU fell 19.9%, 13.6%,
       and 13.2% for SQL int4, int8 and varchar(127), respectively.
       Allocation and peak RSS were essentially flat. Holdout CPU varied
       in both directions. The focused cache regression checks table
       replacement, and the paired prepared-call test checks transactional
       routine replacement and volatility changes.
       A live bounded portal test verifies one shared-cache lookup on
       each of three Execute slices, along with all five returned rows.
       Scalar call dispatch now passes the signature it already read to
       the live descriptor lookup. The full transactional catalog fixture
       and all twelve paired performance cases passed. Median scalar CPU
       changed +6.4%, −2.2% and −3.1%, with essentially flat allocation
       and peak RSS. The dispatch simplification did not establish a
       general CPU improvement.

       The set-result benchmark also checks all rows through a prepared
       binary query at 64 KiB work_mem after measurement. Three paired
       20,000-row samples passed for both ordinary and STRICT functions.
       The timed workload measured 4.74× and 2.64× C CPU respectively,
       with 3.37 and 3.39 MiB of Lisp allocation and peak RSS of
       145.6/18.9 and 145.7/19.3 MiB on Lisp/C.

       The scalar cases now also verify each ordered prepared binary result
       after measurement, including the full varchar payload and outputs
       from the PL/pgSQL control-flow and exception paths. All twelve cases
       passed three paired 20,000-row samples. Timed SQL is unchanged.
       A repeat after the sequence-signature changes passed the same twelve
       workload checks. Median Lisp/C CPU ranged from 2.68× (STRICT set) to
       9.00× (int4). Peak RSS was 146.4–147.6 MiB versus 18.7–24.3 MiB on C.
       Allocation ranged from 1.79 to 61.64 MiB. Only STRICT set met 3× CPU.
       Median Lisp/C CPU ranged from 2.66× for the STRICT set case to
       7.17× for SQL int8. Median peak RSS was 145.5–146.1 MiB on Lisp and
       18.8–24.3 MiB on C. Only the STRICT set case met the 3× CPU target.
         A current run of the same twelve workloads passed all binary result
         checks. Median Lisp/C CPU ranged from 2.69× for STRICT set to
         5.83× for the long procedural loop. The handled exception was
         next closest to the target at 3.33×. Lisp allocated 1.82–61.61 MiB.
         Peak RSS was 146.3–147.4 MiB on Lisp and 18.8–24.3 MiB on C.
         Stored loop bodies now bind direct integer assignments when
         first reached, then address their invocation-local plans by
         statement position. Paired checks cover nested shadowing and
         independent calls. All twelve workload checks passed. Median
         Lisp CPU fell 18.8% and 13.0% on integer and bigint WHILE,
         25.3% and 3.7% on FOR, and 43.7% on the long loop (3.01× C).
         Loop allocation changed between −3.4% and +1.5%, and peak RSS
         was effectively flat. SQL holdout CPU varied from −1.8% to
         +23.0%. The changed statement path operates in stored loops.
         The loop assignment checkpoint found no actionable issue.
         Holding the WHILE condition plan directly passed all twelve
         workloads but changed median CPU by +4.5%, +0.6% and −0.4%
         on integer, bigint and long WHILE. Allocation fell 1.1–3.0%
         and RSS was flat. The condition trial was reverted.
         Pairing the target and plan in adjacent vector slots cut
         allocation by 1.1–4.1% across the five loop cases. CPU changed
         by +1.5%, +7.9%, −2.2%, +1.9% and −7.5% for integer WHILE,
         bigint WHILE, the long WHILE, integer FOR and bigint FOR.
         All twelve workloads and the scalar and exception fixtures
         passed. The layout trial was reverted after mixed CPU results.
         Assignments now store already in-range integers of the same
         SQL type directly and share the existing write to positional
         argument aliases. Other values retain ordinary copy and
         coercion. Median CPU fell 0.7–14.7% in all five loop cases,
         with flat allocation and RSS. The long WHILE measured 2.54×
         C CPU. All twelve workload checks passed, and the paired
         shadowing test includes a NULL input.
         The assignment checkpoint found no issue. Two Rove checks
         passed, including signed width limits, NULL, narrowing, and
         preservation of the positional alias on a range error.
         The full transactional catalog fixture passed on the same
         checkout, including the loop shadowing and overflow checks.
          A rerun after the client catalog changes passed all 72 samples.
          Lisp/C median CPU ranged from 2.38× for the long WHILE to
          5.85× for SQL int8. The STRICT set case also met 3× CPU at
          2.78×. Peak RSS was 6.06×–7.85× C, and Lisp allocated
          1.82–59.52 MiB per workload.
          A trial selected addition, subtraction and multiplication
          when building the routine evaluator. All 72 samples passed.
          Lisp CPU changed by −7.1% for SQL int4, +1.4% for SQL int8,
          +26.7% and +1.2% for the narrow WHILE cases, −9.5% for long
          WHILE, and +7.5% and −3.2% for the FOR cases. Allocation and
          peak RSS were essentially flat. The trial was reverted after
          the CPU improvement failed to generalize.
          The rerun after filling the native scalar catalog inventory
          passed all 72 samples. Median CPU ranged from 2.70× for the
          STRICT set case to 5.72× for SQL int8. The long WHILE was the
          other case below 3× at 2.79×. Peak RSS was 6.11×–7.89× C,
          and Lisp allocated 1.80–59.51 MiB per workload.
          On the Common Lisp regex base, a trial removed the final
          assignment cast for same-width integer operator results that
          the operator had already range-checked. All 144 samples from
          the trial and fresh control passed. Median Lisp CPU rose 4.2%
          for SQL int4 and fell 0.4% for SQL int8. The untouched text
          holdout moved by 18.1%, so the trial did not show a reliable
          cross-width gain. Peak RSS stayed within 0.17 MiB and
          allocation within 0.04 MiB. The trial was reverted. In the
          control, median Lisp/C CPU was 2.73×–5.74× and peak RSS was
          5.94×–7.51×.
          A fresh 72-sample run after the catalog and WAL changes
          passed with both WAL experiments disabled. Median Lisp/C
          CPU ranged from 2.45× to 5.85× and peak RSS from 5.94× to
          7.50×. The STRICT set case and long WHILE remained below
          3× CPU. Scalar SQL int4, int8 and text were within 2.2% of
          the prior Lisp medians. The non-STRICT set and int8 FOR
          cases were 15.4% and 13.6% faster in this run.
          Separate profiles repeated the verified scalar aggregate
          eight times per case over 100,000 rows. Visible stored-routine
          lookup was on 11 of 67 int4 stacks. Scalar evaluation
          and casting were on 18 and 11 of 81 int8 stacks. Aggregate
          input was on 35 of 67 int4, 46 of 81 int8, and 112 of 210
          text stacks. These are inclusive, overlapping sample counts.
          A slice-local committed lookup cache passed all 72 samples
          and reduced CPU by 25.9% for SQL int4, 22.5% for int8, and
          8.2% for text. Set holdouts rose about 5% and the exception
          case rose 14.1%. Review found that the shared durability
          generation can regress when startup and sequence saves
          increment it under different locks. A locked cache fill
          alone cannot prevent an old generation key from recurring.
          The trial was reverted. A future lookup cache needs the
          published routine-map identity or a separately serialized
          routine publication token.
          Startup now rechecks and creates a missing database under
          the catalog writer lock order. Existing databases retain
          the fast catalog-only lookup. Four concurrent connections
          requesting two new databases alongside 24 sequence saves
          advanced the durability generation by exactly 26. Both
          databases and the sequence state survived immediate restart.
          Startup also removes a provisional database if its catalog
          save fails before the durable terminal, allowing a later
          connection to retry. Two Rove tests cover lock ownership,
          preterminal cleanup and retention after durable publication.
          A replacement routine lookup cache keys on the published
          routine map and catalog root. Misses resolve under the writer
          lock and private catalog overlays bypass the cache. The first
          72-sample trial reduced scalar SQL CPU by 27.9%, 18.4%, and
          9.2%, with mixed holdouts, including +42.2% for bigint FOR.
          The secondary cache is now capped at eight entries because
          nested routines may reanalyze a new call per row. The capped
          version and a fresh same-checkout control passed 144 samples.
          Scalar CPU fell 27.4%, 22.4% and 5.9%. PL/pgSQL branch, narrow
          WHILE, FOR and exception cases improved 1.1%–9.4%. Set and
          long WHILE cases moved by at most 1.4%. Separate queries
          alternating two stored routines improved about 27% at both
          integer widths. The paired invalidation and transactional
          recovery fixtures passed with the cache enabled. It now
          runs by default for extended SELECT slices.
           A fresh 72-sample baseline measured 2.63×–5.08× C CPU
           and 5.93×–7.50× peak RSS across the 12 cases. An integer
           accumulation trial moved the integer branch ahead of special
           numeric values and skipped wrapping for in-range sums. All
           72 trial samples passed. Scalar CPU fell 0.4%–1.5%, while the
           set and loop holdouts moved in both directions. Allocations
           remained within 0.04 MiB in every case. The trial was reverted.
           A separate trial bound the iterator context once when draining
           a set-returning FROM routine. It kept the resumable wrapper
           for target-list calls. All 42 samples passed. Median Lisp CPU
           fell 0.9% for non-STRICT sets and 2.5% for STRICT sets.
           Scalar and PL/pgSQL holdouts moved in both directions, and
           allocation and RSS were essentially flat. The trial was reverted.
           An opt-in fused unordered single-SUM iterator pulls the child
           directly and uses the existing expression and transition code.
           It avoids a mapping iterator and repeated descriptor walks.
           In 108 measurements across 12 routine cases, median Lisp CPU
           fell 21.2% and 21.3% on scalar int4 and int8, 8.6% on text,
           and 10.6–13.7% on the two set cases. Six PL/pgSQL cases
           improved 0.9–6.6%; bigint WHILE rose 9.1%. Allocation moved
           at most 0.09 MiB and RSS at most 0.41 MiB. CPU was 2.26–4.34×
           C. One control server exited before measurement. Retrying
           the outstanding measurements completed the comparison.
           The paired scalar Bind and DataRow fixture passed with the
           experiment enabled. A 60-measurement repeat reduced scalar
           int4 and int8 CPU by 23.2% and 22.6%, and int4 and int8 WHILE
           CPU by 8.7% and 4.1%. Allocation and peak RSS moved by at
           most 0.02 MiB. The fused iterator is now the default for one
           ungrouped, unordered, non-interval SUM. It shares the mapping
           iterator's row-context bindings through a macro so both paths
           reset TOAST demand and restore row metadata in the same scope.
           Three focused Rove tests and the paired Bind and DataRow fixture
           passed with the default enabled.
           The broader defaults, CHECK and aggregate fixture passed
           1,631 paired comparisons, aggregate spill and quota cleanup,
           concurrent constraint checks, and a fresh-image restart.
           A fresh run measured the default path across all 12 routine cases
           with three samples per engine. The first Lisp startup compiled
           stale FASLs, so all int4 samples were rerun with the cache warm.
           Median CPU was 2.30–4.41× C. The STRICT set case and all three
           WHILE cases met 3× CPU. Peak RSS was 6.13–7.77× C and Lisp
           allocation ranged from 1.84 to 59.53 MiB.
           A warm-process RSS probe measured 124.7 MiB at readiness,
           before populating the routine fixture. A full GC reduced
           current RSS to 87.7 MiB. After the 20,000-row int4 workload,
           current RSS was 141.1 MiB and fell to 89.1 MiB after another
           full GC. File-backed RSS stayed near 29 MiB. The probe locates
           a large reclaimable component before query execution. A late
           collection cannot undo the earlier historical high-water mark.
           A full GC between loading pg and Swank lowered readiness peak
           RSS from about 124.5 to 121.6–121.9 MiB in 30 alternating
           samples. Readiness took 0.11–0.12 s longer. Four workloads'
           peaks moved by at most 0.32 MiB and the varchar case rose
           2.45 MiB. The load-boundary collection trial was reverted.
           A separate saved-core experiment used the installed SBCL and
           loaded both pg and Swank at the ordinary compiler settings.
           It used a 64 MiB collection interval and default dynamic space.
           The ordinary launcher preserves SBCL's smaller default interval
           when present, so this comparison also includes a GC setting
           difference. Across 30 alternating warm launches for int4,
           int8, varchar, set return and handled exceptions, median
           readiness fell from about 1.14 s and 124.5–124.7 MiB to
           0.13 s and 61.2–61.3 MiB. Workload peak RSS fell from
           141.0–144.5 to 127.5–130.3 MiB, and allocation stayed within
           0.07 MiB. The saved core was about 85 MiB on disk. This trial
           used a disposable wrapper. Normal launcher and per-launch
           configuration parity remain unverified.
           The positional I/O, WAL LZ4 and WAL batching switches are now
           read at server entry. The ordinary launcher and a fresh saved
           core both honored three flag combinations across restarts of
           the same data directory. This removes the dependency on the
           environment used to build the image for those switches.
           A 45-measurement comparison on that saved core used 64, 48
           and 32 MiB collection intervals. The 48 MiB setting reduced
           peak RSS across the five workloads to 110–114 MiB. At 32 MiB
           it reached 94–99 MiB. The 32 MiB median CPU changes relative
           to 64 MiB were +8.7%, +18.9%, −8.0%, +13.3%, and +7.0% in
           case order, with essentially flat allocation. Readiness
           stayed near 0.13 s and 61.4 MiB. The existing Swank startup
           fixture passed with the 32 MiB wrapper. The same wrapper
           passed paired wire checks, 1,631 SQL comparisons, spill
           and quota cleanup, concurrency, and fresh-image restart.
           The full saved-core run at 32 MiB passed 72 measurements
           across all 12 routine workloads. Median Lisp peak RSS was
           94.0–98.8 MiB, or 4.18–5.24× C. Median CPU was 2.17–5.08× C.
           The STRICT set, int4 WHILE, and long WHILE cases met 3× CPU.
           The ordinary launcher measured 2.30–4.41× CPU in a separate
           run, so those medians do not isolate the effect of packaging.
           The normal launcher now accepts an explicit `PG_LISP_CORE`
           built with `build-performance-core.py --server-image`. It
           uses the same boot entry point and skips systems present in
           the image. Version checks passed in both launch modes. Swank
           startup, the 32 MiB interval, launch-time flags, and a
           restart of the same data directory passed through the normal
           launcher. The paired SQL, wire, quota and restart suite
           passed with this image as well.
           A control code reload completed on both launch modes with the
           same live SQL connection and committed row still readable.
           Full code reload took about 21 s using the ordinary launcher
           and 23 s using the image.
           A 30-measurement comparison through the normal launcher
           put image readiness at about 0.13 s and 64 MiB versus
           1.02 s and 125 MiB. The image's workload peaks were
           95.0–99.6 MiB versus 141.2–144.6 MiB. Median CPU rose
           0.9–10.3% on four workloads and 45.9% on the non-STRICT
           set return. That result combines the image and the 32 MiB
           interval. The image remains an explicit launch option.
           A 60-measurement repeat confirmed that both set cases cost
           about 46% more CPU with the 32 MiB interval. At 48 MiB they
           cost about 14–15% more than the ordinary launcher while
           peaking near 111 MiB instead of 141 MiB. Both scalar integer
           cases were slower at 48 MiB than at 32 MiB. This leaves an
           explicit workload-dependent CPU and RSS tradeoff.
           A separate instrumented repeat found 1.4–1.6 ms of SBCL
           GC time around each 32 MiB set operation and zero in
           the ordinary and 48 MiB runs. The counter samples bracketed
           the operation with control requests, so they attribute
           part of the CPU gap to collection without claiming exact
           per-query GC time.
           A 54-measurement comparison at 32, 36 and 40 MiB tested
           both sets, both scalar integer widths, varchar and handled
           exceptions on the same image. At 36 MiB, median set CPU fell
           21.5% and 23.5% from 32 MiB. The four holdouts moved
           −0.8%, −1.6%, +1.2% and −4.3%. Workload peak RSS rose
           2.8–4.3 MiB to 99.9–103.8 MiB. At 40 MiB, varchar CPU
           was 15.1% higher than at 32 MiB and its peak reached
           108.6 MiB. The saved-image default remains 32 MiB after the
           cursor and vacuum holdouts.
           A fresh 32 MiB saved image passed 54 measurements at 20,000
           rows after the row-count changes. Median Lisp/C CPU was 3.35×
           and 4.27× for scalar int4 and int8, 4.71× and 4.63× for the
           width casts, 3.33× for 127-byte text, 6.05× and 3.22× for
           non-STRICT and STRICT sets, and 2.91× and 3.22× for int4 and
           int8 WHILE. Median Lisp peak RSS was 96.5–100.9 MiB. The
           non-STRICT set remains the largest CPU gap in this sample.
           The routine harness now has bigint and 127-byte ASCII set
           holdouts. Twelve paired measurements passed, including
           complete result checks at 64 KiB work_mem. Their median CPU
           was 6.36× and 6.25× C. Lisp allocated 3.34 and 32.11 MiB,
           and peaked at 98.4 and 104.6 MiB respectively.
           A saved-image A/B tried handling immutable scalars and
           strings first in the shared SQL value copier. Two runs in
           opposite image order passed 120 measurements. Int4 and
           bigint set CPU changed by +1.3% and −15.3% in the first
           run and −6.2% and −6.7% in the repeat. Scalar int8 changed
           direction, and the ASCII set was within 1.7% in both runs.
           Allocation and peak RSS were effectively flat. The trial
           was reverted because the gains did not repeat across widths
           and value shapes.
           The copier now bulk copies packed bit and octet vectors
           while still recursively detaching compound vectors. A
           127-byte bytea set holdout verifies every returned value,
           including spilled result sorting at 64 KiB work_mem.
           The final saved-image A/B passed 48 measurements at 20,000
           rows. Median bytea CPU fell from 43.87 to 20.51 ms (53.3%),
           still 13.2× C. Int4, bigint and ASCII set CPU changed by
           −0.9%, +2.6%, and −1.0%. Bytea allocation stayed near
           14.61 MiB and Lisp peak RSS fell from 107.2 to 106.3 MiB.
           The paired binary wire suite passed. Rove verified that
           copies detach displaced octet storage and mutable bit vectors
           while preserving the logical length and element type.
           A paired FROM-routine probe isolated a semantic gap as well
           as the materialization cost. The body divides by a column
           whose first row is 1 and whose second row is 0. With LIMIT
           1, C returned 10 for the non-STRICT STABLE definition and
           raised 22012 for STRICT and VOLATILE definitions. Pg-lisp
           raised 22012 in all three cases. C's inline_function_in_from
           keeps a function dependency while replacing the eligible
           call with its SELECT plan. The executable child needs the
           caller's relation admission and snapshot, while the
           analyzed function source still describes the SQL result.
           The paired wire fixture now guards the STRICT and VOLATILE
           paths. LIMIT 1 still reports 22012, LIMIT 0 leaves both
           inputs unopened, and a NULL argument bypasses a STRICT
           body. Executable plans now expand a parameterless,
           non-STRICT STABLE or IMMUTABLE SQL routine into a derived
           SELECT for the supported one-relation, scalar-result shape.
           The paired fixture checks lazy LIMIT 1, a binary scalar
           result, and a caller CTE that cannot shadow the routine's
           table. The original source still describes the function
           result. For a single-source caller, executable planning
           prunes the unused body result for plain row-count aggregates
           and projections that do not reference the source. Paired
           checks cover count(*), SELECT 1 and EXPLAIN ANALYZE. Both
           engines still raise 22012 when the caller uses the value in
           count(value) or in WHERE. Eligible nonvolatile arguments
           substitute into the body after formal type analysis.
           Paired checks cover a defaulted argument, reversed named
           arguments from protocol slots on repeated Binds, and a
           volatile argument that evaluates once on the materialized
           path. Lateral arguments for simple bodies keep their
           existing outer-reference depth. Paired checks cover a
           direct lateral join, a scalar subquery that supplies a
           different argument for each outer row, and a left lateral
           join with an outer argument in the body predicate.
           Simple ordered bodies can also carry their own LIMIT and
           OFFSET. Paired checks cover bound and lateral counts,
           confirm the body relation appears in EXPLAIN, and retain
           an output expression when the body's ORDER BY needs it.
           A PL/pgSQL DO block with a same-named local verifies that
           body analysis still resolves the SQL routine's formal.
           Joined heap sources can also expand into the caller's
           plan. Paired checks verify both heap relations appear in
           EXPLAIN and validate a formal used in the join condition,
           including left lateral null extension when no row matches.
           GROUP BY and DISTINCT bodies also expand. Checks verify
           parameters in aggregate inputs and grouping keys, lateral
           group counts, and DISTINCT cardinality when the caller
           uses only count(*).
           HAVING bodies also expand. Substitution rewrites the
           executable WHERE and HAVING forms while the existing
           gate skeletons keep parameters opaque. Paired checks
           verify both pushed predicates and post-group thresholds
           across reversed Bind slots and lateral calls.
           More complex body shapes remain open.
           A paired binary portal retains the original expanded body
           through peer replacement before first Execute and between
           suspended pulls. Binding the same statement after commit
           uses the new body. A stored view still deparses its function
           call, and DROP FUNCTION is rejected while that view exists.
           Source analysis captures the exact routine descriptor.
           Inlining rechecks that descriptor under the catalog lock,
           including replacements that reuse the same OID.
           A control-REPL probe replaced a routine after source
           analysis and before planning. The old descriptor declined
           expansion, fresh analysis admitted the replacement, and a
           new SQL query returned the replacement body result.
           A saved-image A/B passed 60 measurements with 20,000 rows.
           Int4, bigint, ASCII and bytea set CPU fell 40.4%, 42.4%,
           49.9% and 36.8%, with allocation falling from 3.34, 3.34,
           32.11 and 14.61 MiB to 2.43, 2.42, 18.26 and 8.19 MiB.
           Peak Lisp RSS was 96.1 to 103.8 MiB. The STRICT holdout
           moved +2.4% in CPU with flat allocation. Eligible cases
           still measured 3.10× to 8.85× C CPU.
           With argument substitution, a 48-measurement saved-image
           A/B cut parameterized int4 and bigint set CPU by 42.8% and
           31.2%. Allocation fell from 3.36 MiB to about 2.43 MiB for
           both. The ASCII and STRICT holdouts moved +2.9% and −0.5%
           in CPU, with little allocation change. Parameterized CPU
           was still 3.90× and 5.06× C.
           The harness can measure the equivalent derived SELECT with
           --direct-set. On one saved image, 48 measurements at 20,000
           rows showed that the inlined routine and derived SELECT
           medians differed by at most 3.4% in CPU, 0.02 MiB in
           allocation, and 0.1 MiB in peak RSS across int4, bigint,
           ASCII and bytea. The remaining gap includes execution of
           the derived scan and projection shared by both forms.
           Text concatenation now compacts ASCII literals during
           analysis and preserves packed output for two base strings.
           The interpreter and compiled scalar routine use the same
           helper. In the final 60-measurement saved-image A/B,
           127-byte ASCII scalar and set allocation fell from 17.67
           and 18.25 MiB to 10.63 and 11.23 MiB. CPU fell 2.3% and
           1.0%. The bytea and integer holdouts allocated essentially
           the same amount. Peak RSS changed by at most 1.8 MiB across
           the five workloads. The paired wire suite passed.
           A simple one-heap routine body now supplies an eager
           ungrouped SUM directly, preserving the original analyzed
           source and wire metadata. The paired fixture checks that
           the physical plan reads the body heap, applies its filter
           before projection, skips LIMIT 0, and preserves SQLSTATE
           22012 when the SUM reaches the offending row.
           A saved-image A/B passed 60 measurements. Int4, bigint,
           ASCII and bytea set CPU fell 25.7%, 26.8%, 3.5% and 29.8%,
           with 0.89–0.93 MiB less allocation. The four CPU ratios
           against C were 2.47×, 2.95×, 2.87× and 5.37× in that run.
           The STRICT holdout was within 0.4% in CPU, with flat
           allocation. Peak RSS for eligible cases was 95.8–100.5 MiB.
           Sorted aggregates now use the existing scan row TOAST
           context for direct length and slice inputs. A full-value use
           in an aggregate input, group or sort key, or filter keeps
           that slot's ordinary demand. The paired wire fixture covers
           inline, external, and NULL bytea, with a mixed full-value
           consumer and an unrelated filter. Reading inline octet
           counts now uses the validated heap header for slots used
           only by direct native octet counts. The scan passes the
           size to the builtin without keeping the page. A substring
           or character count on the same slot retains full decoding.
           Paired checks cover empty, compressed and external bytea,
           multibyte text, and a text default missing from older tuples.
           In the five-sample saved-image comparison against the
           earlier SUM pull-up image, bytea127 CPU fell 13.4% and
           allocation fell from 7.28 to 4.83 MiB over 20,000 rows.
           CPU was still 5.14× C, with 101.5 MiB peak RSS. The int4
           holdout median rose 13.6%. The bigint, ASCII and STRICT
           holdout medians moved by at most 4.0% and their allocation
           changed by less than 0.03 MiB. The measurement preceded
           restoring the no-slice guard around per-row context setup.
           With the guard restored, five alternating control/trial
           rounds measured bytea127 at 8.56 vs. 8.95 ms and 4.83 vs.
           7.29 MiB allocated. The int4 median fell 3.6%. Bigint,
           ASCII and STRICT medians rose 5.1%, 4.2% and 2.3%.
           Bytea127 still used 5.25× C CPU and 100.7 MiB peak RSS.
           A fresh post-network saved image passed 66 measurements at
           20,000 rows. Median routine CPU was 2.94× C for int4 set,
           4.10× for parameterized bigint set, 2.95× for ASCII set,
           5.80× for bytea set, 3.21× for STRICT set, 3.97× for the
           procedural branch, and 3.22× for the handled exception.
           Lisp peak RSS was 97–102 MiB on those cases versus 18–24
           MiB for C. The direct controls measured 3.87×, 4.64×, 3.04×,
           and 9.69× CPU for int4, bigint, ASCII, and bytea respectively.
           The native `int2_sum` and `int4_sum` procedures share the
           checked bigint accumulator used by SQL SUM for those inputs.
           The pinned C server reports 22003 at either signed boundary.
           The full paired wire suite verifies both errors, NULL state
           and input behavior, ordinary negative totals and procedure OIDs.
           A 24-measurement source-launcher run passed the int4, bigint,
           ASCII, bytea, STRICT set and PL/pgSQL branch workloads. Median
           CPU was 2.17×–6.81× C, with peak RSS at 6.11×–7.88×.
             The current saved image passed 126 measurements across
             all 21 cases, with three 20,000-row samples per engine.
             Five met 3× CPU: ordinary and parameterized int4 sets,
             ASCII varchar set, int4 WHILE, and long WHILE. Median CPU
             ranged from 2.59× to 6.02×; bytea127 was highest.
             Lisp allocation ranged from 1.57 to 59.50 MiB, and
             median peak RSS was 96.3–100.6 MiB (4.23×–5.40× C).
             A separate bytea run repeated a verified prepared SUM
             20 times over 100,000 rows. Heap tuple deformation was
             on 53 of 237 CPU samples, with 22 self samples. This
             points to the scan's tuple decoding and expression work
             as remaining costs after routine inlining.
             Tuple deformation now handles ordinary inline bytea and
             proven octet-only reads through the same validated inline
             range as text and numeric. The paired binary suite passed.
             In 60 alternating saved-image measurements, bytea set CPU
             fell 2.7% (8.61 to 8.37 ms) with flat allocation. Across
             the ASCII, integer and STRICT holdouts CPU varied between
             −8.9% and +1.0%. A separate 20-measurement bytea run
             repeated the length gain and lowered full-value CPU 5.0%
             (13.02 to 12.37 ms). Peak RSS rose by 0.6–0.8 MiB.

             The saved image with routine-default catalog support passed
             66 measurements at 20,000 rows, three per engine and case.

             | Case | Lisp/C CPU | Lisp/C peak RSS | Lisp allocation (MiB) |
             | --- | ---: | ---: | ---: |
             | SQL int4 scalar | 3.49× | 5.42× | 1.85 |
             | SQL int8 scalar | 3.76× | 5.41× | 1.86 |
             | SQL varchar(127) scalar | 3.35× | 4.32× | 10.65 |
             | SQL int4 set | 2.85× | 5.43× | 1.58 |
             | Parameterized bigint set | 4.07× | 5.38× | 1.58 |
             | SQL varchar(127) set | 2.98× | 4.32× | 10.36 |
             | SQL bytea127 set | 5.27× | 4.25× | 4.83 |
             | PL/pgSQL branch | 3.98× | 5.07× | 12.84 |
             | PL/pgSQL int4 WHILE | 2.92× | 5.06× | 20.77 |
             | PL/pgSQL int8 WHILE | 3.29× | 5.03× | 21.40 |
             | PL/pgSQL handled exception | 2.47× | 5.01× | 23.43 |

             CPU sampling repeated each prepared query 24 times over
             60,000 rows. Heap deformation appeared in 37/174 bytea
             set samples and 71/288 ASCII set samples. Expression
             evaluation appeared in 16/174, 73/288 and 16/90 samples
             in bytea, ASCII and parameterized bigint respectively.
             Exact builtin signature lookup alone accounted for six
             self samples on bytea. The procedural branch sampled
             metadata lookup and locking, while the bigint WHILE
             profile attributed 156/776 samples to integer expression
             evaluation and 32 self samples to interrupt checks.

             Integer-to-integer casts now dispatch directly on the
             destination width. Widening uses the existing integer
             representation, and narrowing and same-width arithmetic
             still check bounds. The C reference uses dedicated
             functions such as `int48` and `int84` for these operations.
             All 66 paired measurements and 48 alternating
             control/trial measurements at 20,000 rows passed.
             Alternating CPU medians fell 22.6% for SQL bigint scalar,
             17.5% and 23.5% for the int4 and bigint cast round trips,
             15.5% for parameterized bigint set and 7.5% for bigint
             WHILE. SQL int4 scalar was flat, int4 WHILE rose 2.8%,
             and the ASCII scalar holdout fell 4.6%. Allocation shifted
             at most 0.6% and peak RSS at most 1.4%. In the paired
             sweep the parameterized bigint set still used 3.51× C CPU.

             A direct loop through the exact native signature candidates
             cut REPL lookup CPU from 93–100 to 61–62 ms over 1.75 million
             lookups. A 60,000-row routine comparison exposed background
             maintenance in the process-wide measurement: bytea allocated
             14–35 MiB with ordinary autovacuum enabled, and 14.02–14.06
             MiB with it disabled in both images. The routine and client
             harnesses now disable ordinary autovacuum on their workload
             tables. With that isolation, 42 alternating runs passed.
             Bytea CPU changed −1.4%, ASCII set +1.2%, parameterized
             bigint set −2.7%, text scalar +14.2%, int4 scalar −3.3%,
             procedural branch +4.9%, and handled exception +7.5%.

             After the pg-are rebase and stored routine COMMENT changes,
             a fresh saved image passed 60 paired measurements over ten
             cases at 20,000 rows. Median CPU ranged from 2.83× C for
             handled exceptions to 5.03× for bytea127. The int4, bigint,
             and ASCII set cases took 3.03×, 3.28×, and 3.01× C CPU.
             Peak RSS ranged from 4.21× to 5.41× C. Lisp allocation
             ranged from 1.58 to 23.50 MiB.
             On the same image, 1 ms CPU sampling across 24 prepared
             executions at 60,000 rows found tuple deformation in
             63 of 263 ASCII set samples and 26 of 156 bytea set
             samples. The int4 and bigint set profiles both sampled
             heap page reads and expression evaluation. Bytea also
             had 20 self samples in read, so its CPU gap includes
             costs outside tuple decoding.
             Moving the null-bitmap decision outside the attribute loop
             and using fixnum bitmap indexing passed 50 alternating
             saved-image measurements. Median CPU fell 3.7% for bytea,
             2.8% for bigint, and 1.5% for STRICT, while ASCII rose 0.5%
             and int4 rose 2.8%. Allocation was flat and peak RSS rose
             2.4–2.7%. The experiment did not justify keeping the change.
             Allocation changed by at most 0.7%. The lookup trial was
             reverted after the isolated comparison.
             The isolated harness also passed 28 measurements against
             C on the restored image, with two samples per engine and
             case at 60,000 rows. Bytea set used 6.95× C CPU and
             allocated 14.02 MiB. The parameterized bigint set and
             handled exception measured 2.90× and 2.99× C CPU.

             A fresh normal-launcher sweep passed 132 measurements
             across all 22 cases at 20,000 rows. Median Lisp/C CPU
             ranged from 1.96× to 4.64×, with bytea127 set execution
             highest. Int4 and bigint scalar used 3.38× and 3.70×,
             ASCII and bytea sets used 3.38× and 4.64×, and integer
             FOR cases used 1.96× to 2.80×. Peak RSS ranged from
             6.15× to 8.00× C and allocations from 1.51 to 55.85 MiB.
             The harness now records GC CPU in its existing allocation
             snapshot. In 24 paired measurements at 60,000 rows, GC
             took about 7% of process CPU in the ASCII set case,
             about 2% in the dynamic FOR and exception cases, and
             registered zero in the bytea set and scalar integer
             cases. The no-allocation control passed and reported
             null for both allocation and GC.
             A fresh preloaded server image with its default 32 MiB
             collection interval passed the same 132 measurements.
             Compared with the separate normal-launcher sweep, median
             peak RSS fell 26–31% to 101–108 MiB, or 4.44–5.62×
             the C backend. CPU ranged from 1.98× to 6.08× C. The
             ASCII set took 2.42× C CPU. Bytea set took 6.08× C
             CPU, with median GC CPU of 2.31 ms out of 9.84 ms.
             The separate sweeps compare launch configurations and
             do not isolate the effect of the collection interval.
             On that same preloaded image, 36 alternating measurements
             changed the live interval to 32 or 36 MiB before workload
             setup. Bytea set CPU fell 34.3% and its median measured GC
             CPU fell from 2.35 ms to zero. The ASCII set was 1.5%
             slower and both scalar integer and procedural holdouts
             were 10–35% slower. Peak RSS increased by 2.5–4.3 MiB
             and allocations changed by at most 1.6%. The default
             remains 32 MiB for the broader workload.
             Heap deformation now reports whether a decoded row may
             contain an external descriptor. Sequential scans can skip
             the TOAST-context and materialization passes for a complete
             inline row when no column was dropped and no origin is
             requested. Older short tuples still take the general path.
             This leaves inline values ready to use after deformation,
             as with C's sequential-scan tuple slot.
             In 60 alternating saved-image measurements at 60,000
             rows, bytea set CPU fell 9.6% and scalar text fell 5.7%.
             Int4 and bigint sets, the ASCII set and dynamic FOR
             changed by 0.3–2.5%. Allocation changed by at most 0.8%
             and peak RSS by at most 1.2%. A separate 36-run paired
             C comparison put the bytea set at 5.28× CPU and 3.72×
             peak RSS. The six cases spanned 2.76–5.28× CPU and
             3.71–4.81× peak RSS.
             Strict compilation and five focused Rove tests passed.
             A paired extended-protocol check matched inline, external
             and NULL values, TOAST slices, missing defaults, dropped
             columns and INSERT SELECT against C. The live TOAST DML
             fixture distinguishes rollback in the same query message
             from rollback after a separately committed SET. It also
             checks the whole-value fetch count after each aggregate
             and confirms that the length expression adds no fetches.
             The full live TOAST DML fixture passed, including restart.
             Extended SELECT portal preparation now captures the
             existing compiled evaluator for eligible unary integer
             routines. Execution evaluates the actual argument once,
             preserves strict NULL and depth checks, and can call the
             evaluator with a stack-allocated argument list. Calls
             with statement statistics enabled use the existing path.
             Index matching ignores the evaluator as portal metadata.
             A live probe counted 1,000 calls through the new path
             for a 1,000-row prepared aggregate. Across 80 alternating
             saved-image measurements at 40,000 rows, CPU fell 11–15%
             and allocation fell 17–19% for the six integer widths,
             casts and negation cases. The ASCII scalar and dynamic
             FOR holdouts increased CPU by 1.2% and 0.8%. Peak RSS
             increased by 1.0–1.2% for integer cases and 3.1% for ASCII.
             In 48 paired C measurements at 40,000 rows, the scalar
             int4 and int8 cases took 3.00× and 3.46× C CPU. The
             casts and negation cases took 3.07–3.55×, with peak RSS
             of 5.09–5.18× across all six integer workloads.
             Strict compilation, three focused Rove tests, the paired
             binary and SQL wire suite, and transactional catalog
             recovery passed. The catalog fixture counts one shared
             evaluator lookup through three Execute slices and a
             second lookup for a fresh portal; the paired wire fixture
             checks NULL, overflow, the signed minimum, and evaluation
             of a sequence argument once.
             A follow-up compiles the already admitted expression
             with a scalar argument layout at portal preparation.
             The shared integer operators and assignment casts remain
             in use, and the per-row call no longer builds an argument
             list. In 80 alternating 40,000-row measurements, CPU fell
             another 0.6–5.3% across the six integer cases. Integer
             allocation and peak RSS changed by at most 1%. ASCII
             scalar CPU rose 5.3% and dynamic FOR fell 0.3%.
             In 42 shorter measurements of 80 prepared executions
             over 128 rows each, int4 and int8 CPU changed
             by −0.2% and +0.6% and the ASCII holdout by +1.7%.
             The first paired C pass had two slow int4 samples
             without measured GC. A repeat with seven samples per
             engine and case put int4, int8 and dynamic FOR at 3.14×,
             3.34× and 3.02× C CPU and 4.85–5.13× C peak RSS.
             Strict compilation, four focused Rove tests, the full
             extended-wire and catalog recovery suites, and focused
             portal slicing and replacement checks passed.
               A refreshed 32-run baseline at 40,000 rows put the
               six scalar integer cases at 3.13–3.70× C CPU and
               102.1–102.4 MiB peak RSS (5.10–5.15× C). The text
               and dynamic FOR holdouts used 3.54× and 3.21× C
               CPU and allocated 20.42 and 27.87 MiB, respectively.
               Compiled arithmetic callbacks now select a constant
               integer width when they are prepared. The callbacks
               and integer casts use the same bounds checks and
               overflow diagnostics. Across 40 alternating pairs,
               median within-pair CPU changed −6.4%, −4.0%, −1.4%,
               −1.3%, −2.0%, and +1.3% for int4, int8, the two
               cast cases, and the two negation cases. Text and
               dynamic FOR moved +2.2% and +0.2%. Allocation moved
               at most 1.3%. Peak RSS comparisons include startup
               recompilation in the control and should not be read
               as memory savings from the callback.
               Strict compilation, four focused Rove tests and the
               full transactional catalog fixture passed. The final
               48-run C comparison put all six integer cases at
               3.05–3.49× CPU and 5.09–5.16× peak RSS, with about
               102 MiB absolute peak RSS. The text and dynamic FOR
               holdouts used 3.53× and 2.98× C CPU.
               At 100,000 rows, CPU profiles of the prepared integer
               workloads attributed 27.9–39.1% of the samples
               inclusively to expression evaluation. Prepared unary
               calls now dispatch to their bound evaluator before
               checking the native length names. Index inlining,
               deferred defaults, TOAST overrides and statement
               statistics still take their existing paths.
               Across 50 alternating pairs with both dispatch
               variants recompiled in the same saved image, median
               CPU fell 9.4%, 7.2%, 2.7%, 7.5%, 7.9%, and 7.6%
               on the six integer cases. Text and dynamic FOR moved
               +2.1% and −0.2%. Native length over ASCII and bytea
               set rows moved +2.4% and +0.3%. Allocation and
               peak RSS changed by at most 0.2%.
               The subsequent 48-run C comparison put all six
               integer cases at 2.70–3.27× CPU. The int4 addition
               and negation crossed below 3×, while int8 addition
               was 3.07×. Peak RSS stayed at 98.4–98.6 MiB
               (4.93–4.97× C). Text and dynamic FOR used 3.34×
               and 3.38× C CPU in this run.
               Strict compilation, three focused Rove tests and
               the paired binary, defaults and aggregate suite passed.

               Ungrouped SUM now binds the input column of a
               prepared unary integer routine once per iterator.
               The bound reader also handles signed int2/int4
               widening to int8, which preserves the Lisp value.
               Origin capture and statement statistics continue
               through the regular expression evaluator.
               In 50 alternating pairs over the same saved image,
               median paired CPU fell 10.7–26.3% across int4 and
               int8 addition, casts and negation. The four holdouts
               (text, dynamic FOR, ASCII and bytea set rows) moved
               −3.4% to +1.0%. Integer allocation moved −0.1% to
               +2.4%, with peak RSS down about 1.1%.
               In 48 subsequent runs against C, the six integer
               cases used 2.24–2.59× C CPU and 5.09–5.14× C peak
               RSS (101.8–101.9 MiB absolute). Text used 3.58× C
               CPU and dynamic FOR used 3.01×. The integer cases
               meet the 3× CPU gate in this run. The RSS and
               broader CPU gates remain open.
               Strict compilation, three focused Rove tests
               (including widened input with origin capture on
               and off), and the paired binary, defaults and
               aggregate suite passed.

               Stored integer FOR loops place the assignment cache
               on the stack for bodies up to 32 statements. Larger
               bodies use heap storage. Cache entries remain scoped to
               one loop entry so each invocation resolves its own
               bindings. SBCL disassembly confirmed the two allocation
               paths. Across 30 alternating same-image pairs, the
               int4, int8 and dynamic FOR cases allocated 4.3–4.4%
               fewer bytes, with CPU within 0.7% and peak RSS within
               0.2%. The exception, scalar int8 and text holdouts had
               no shared CPU or RSS regression. Focused Rove checks
               covered repeated invocations with 1, 32 and 33 loop
               statements, including an empty iteration range.
               Strict compilation and the full transactional
               catalog fixture passed. The 36-run C comparison
               put the fixed-bound int4 and int8 FOR cases at 2.20×
               and 2.21× C CPU, and dynamic FOR at 3.04×. Peak RSS
               for the three cases was 4.82–4.86× C (103.6–103.7
               MiB absolute).

               Prepared unary SQL calls now use the bound scalar
               evaluator for admitted text and varchar bodies under
               default collation. The portal and regular evaluators
               share the collation check and return-value conversion.
               In 35 same-image pairs at 40,000 rows, text concat
               and varchar identity used 10.4% and 15.2% less CPU
               and allocated 2.9% and 2.3% fewer bytes. Their peak
               RSS rose 0.9% and 1.3%. Explicit C collation stayed
               within 0.1% CPU and used the regular evaluation path.
               Integer, dynamic FOR, ASCII and bytea set controls
               moved −2.1% to +1.4% in CPU. Focused Rove checks
               covered result ownership, NULL, nondefault collation
               and statement statistics.
               In 42 subsequent measurements against C, the
               default-collation cases used 3.20× and 3.69× CPU,
               with 4.35× and 4.24× peak RSS. The same text
               concatenation under explicit C collation still used
               36.57× C CPU through the regular evaluator.
               Strict compilation and the full transactional
               catalog fixture passed.

               Portal routine bodies now use the call's input
               collation during analysis, as in C's SQL inliner.
               The unary evaluator reuses that typed expression.
               Scalar bodies using collation inspection or text
               comparison still use regular evaluation.
               In five alternating same-image pairs per case,
               explicit C text concatenation and POSIX varchar
               identity used 91.2% and 88.7% less CPU, and
               allocated 93.5% and 90.4% fewer bytes. Their peak
               RSS rose 5.8% and 2.5%. Six holdouts moved −3.0%
               to +2.3% in CPU, including a rerun of the int8
               control with its evaluator enabled in both modes.
               The C comparison put the
               two cases at 2.99× and 3.61× CPU and 4.50× and
               4.34× peak RSS. Default-collation text and varchar
               used 3.22× and 3.76× C CPU. The Rove test checks
               input collation in the prepared body, callback
               attachment, result ownership, strict NULL handling,
               and statement-statistics admission.
               Strict compilation, the full transactional catalog
               fixture and the paired collation fixture passed,
               including binary Unicode results and result collation
               under default, C and POSIX inputs.

               Text and varchar casts now recognize Lisp strings
               directly. Varchar still uses the shared typmod helper,
               and other representations use the existing conversion
               path. Across 35 alternating same-image pairs, CPU
               fell 12.2% for default text concatenation, 11.7% for
               explicit C text concatenation, 22.9% for varchar
               identity, and 7.9% for 127-byte ASCII set output.
               Int8, dynamic FOR and 127-byte bytea holdouts moved
               −0.2% to +1.1% CPU. Allocation changed by at most
               1.1%. Default text peak RSS rose 3.6%. The other
               cases moved at most 0.2% in peak RSS.
               In 48 subsequent measurements against C, default
               text, explicit C text and ASCII set output met the
               CPU target at 2.72×, 2.69× and 2.75×, respectively.
               Varchar identity under default and POSIX collation
               used 3.15× and 3.13× C CPU. Peak RSS across these
               five cases remained at 4.30–4.50× C. The paired
               binary cast fixture matched Unicode character
               truncation, unconstrained text, NULL and formatting
               of non-string inputs. Strict compilation and the
               full paired binary, defaults and aggregate suite
               passed.

               Ungrouped SUM binds native bytea and text length
               readers for direct columns before consuming rows.
               Scalar and aggregate evaluation share exact overload
               and operand selection. TOAST slices, origin capture
               and statement statistics retain their existing paths.
               At 12,000 rows, before this change the bytea routine
               and equivalent direct SELECT both took about 4.2 ms
               Lisp CPU. With the reader, separate C-referenced runs
               used 3.53× and 3.56× C CPU and about 6.9× peak RSS
               from a source-loaded server. In seven alternating
               pairs per case on the same image, CPU fell 12.5%
               for bytea length, 11.3% for ASCII octet length and
               3.1% for ASCII character length. Concatenation and
               int8 controls moved +2.2% and +0.9%, respectively.
               Allocations and peak RSS moved less than 0.1%.

               A direct sequential scan now reuses its row vector
               for a single unordered SUM over a column or native
               length of a column. The transition consumes the row
               and its TOAST context before advancing the scan.
               In seven alternating pairs per case at 12,000 rows,
               median paired allocation fell 88.0% for the
               single-column int4 table, 13.6% for int8 and ASCII
               character length, and 23.0% for bytea length and
               ASCII octet length. CPU changed by −3.0% to +1.5%
               across the five cases and the concatenation holdout.
               Peak RSS moved by at most 0.2%.
               Three paired routine runs per case used 2.22× C CPU
               for ASCII, 2.69× for int8 and 3.62× for bytea. Peak
               RSS from the source-loaded image remained 6.93–8.23×
               C. Strict compilation and the full paired binary
               suite passed.
               The general heap decoder for this SUM scan now stops at the
               required column and skips materializing unused varlena
               fields before it. This follows the C slot decoder's
               requested attribute boundary and keeps NULL, missing
               values and external TOAST handling on the existing path.
               Seven alternating pairs at 12,000 mixed-width rows
               reduced CPU by 12.5% for bytea length, 18.4% for text
               character length, 24.8% for text octet length and
               45.2% for int8. Allocations fell 48.7–94.4% across
               those cases. The single-column int4 and concatenation
               controls moved −0.8% and −3.3% in CPU, respectively.
               Peak RSS stayed flat. The paired routine comparison
               put ASCII at 2.21× C CPU, int8 at 2.91× and bytea
               at 3.34×, with peak RSS at 6.94–8.11× C.
               For standard inline tuples with a fixed-width prefix,
               the scan reads the requested bytea or text octet count
               directly from the varlena header. NULL, older layouts,
               and external TOAST values use the general decoder.
               Seven alternating pairs at 12,000 rows lowered CPU
               by 29.8% for bytea length and 34.3% for ASCII octet
               length. The two cases changed by at most 2.0% in
               allocation and showed no peak RSS change.
               Five paired routine runs per case used 2.63× C CPU
               for bytea, 2.21× for ASCII and 2.97× for int8. Peak
               RSS from the source-loaded image remained 6.91–8.23×
               C. Strict compilation and the full paired binary
               suite passed.

                A current saved-image run verified all 22 routine
                workloads at 20,000 rows with two samples per engine.
                Four exceeded the CPU target. The int8 SQL sets used
                3.23× C for the zero-argument routine and 3.60× for the
                parameterized routine. Bytea used 3.21× and dynamic FOR
                used 3.08×. The other cases used 1.97–2.94× C CPU.
                Cumulative peak RSS was 4.28–5.38× C. The median Lisp
                high-water mark was 96.51–101.88 MiB before the timed
                routine, which added 0.25–1.65 MiB. Logs are under
                `/var/tmp/pg-lisp-p12-current-routines.bva76M/`.
                The routine harness now supports `--measure-setup`.
                In a follow-up at 20,000 rows, 64 setup and routine
                measurements and 32 setup and derived-SELECT measurements
                verified their results. Population raised the median Lisp
                high-water mark by 30.8–36.0 MiB. The timed routine and
                derived SELECT added at most 1.3 MiB. For zero-argument
                SQL sets, Lisp CPU for the routine and direct controls
                was 3.46 and 3.47 ms on int4, 4.19 and 4.14 ms on int8,
                10.43 and 11.03 ms on ASCII127, and 4.90 and 4.55 ms on
                bytea. The direct int8 and bytea queries still exceeded
                3× C CPU. Logs are under
                `/var/tmp/pg-lisp-p12-routine-setup-phases.axf8iM/`.
                An x86-64 trial read both raw XIDs and the visibility mask
                in one pinned access. Across 42 same-image pairs at
                20,000 rows, median paired CPU changed by −1.8% to
                +0.5%, allocation by less than 0.5%, and peak RSS by less
                than 0.6%. Three focused Rove checks and every result
                comparison passed. The trial stayed out of production.
                Logs are under `/var/tmp/pg-lisp-p12-visibility-fields.33Swj8/`.
                CPU profiles each verified 24 warm direct SUM executions
                over 100,000 rows. EVAL-EXPR appeared in 21 of 81 int4
                and 23 of 99 int8 samples. The visible page reader
                appeared in 50 of 126 bytea samples, including 20 with
                the inline octet reader. These are inclusive counts
                from short profiles. Logs are under
                `/var/tmp/pg-lisp-p12-sum-scan-profile.4MjiP6/`.
                Unordered SUM now binds the shared checked scalar evaluator
                once for admitted integer expressions. It reads row slots
                and the current Bind separately and retains the existing
                origin, TOAST, and statement-statistics paths. Across seven
                alternating pairs per case at 20,000 rows, CPU fell 19.2%
                for int4, 21.9% for int8, and 28.8% for parameterized int8.
                Allocation rose 2.8–2.9% in the unparameterized sets and
                0.4% in parameterized int8. Peak RSS moved by at most 0.4%
                in those cases. ASCII127, bytea, and dynamic FOR CPU moved
                by at most 1.3%. A fresh C comparison put all four integer
                set cases at 2.18–2.43× CPU. Bytea and dynamic FOR still
                used 3.14× and 3.17×. Peak RSS remained above target.
                The REPL compared 960 arithmetic outcomes, including SQL
                errors and NULLs. Three focused Rove checks and the paired
                wire suite passed, including repeated Binds and overflow.
                The full 1,649 SQL comparisons passed. Logs are under
                `/var/tmp/pg-lisp-p12-sum-integer-evaluator.41MZo7/` and
                `/var/tmp/pg-lisp-p12-sum-eval-qualification.KLEgUy/`.
                An inline-length trial shared the checked plain varlena
                decoder and passed the already-read header through.
                Four focused Rove checks and all 42 same-image pairs
                passed at 20,000 rows. Bytea CPU fell 0.4%, while int8
                and parameterized int8 rose 3.3% and 4.1%. The trial
                stayed out of production. Logs are under
                `/var/tmp/pg-lisp-p12-varlena-range.2UOZqi/`.
                A separate trial unwrapped the scan's inline octet count
                in the SUM input reader. All 42 same-image pairs at
                20,000 rows verified their results. Bytea used 1.8%
                more CPU and the controls ranged from −3.6% to +3.8%.
                The trial stayed out of production. Logs are under
                `/var/tmp/pg-lisp-p12-sum-inline-length.MoLZWn/`.

   A fresh 2,000-call binary comparison at `fd6039414eb` covered
   `RETURN QUERY CALL` with integer, bigint, ASCII varchar and UTF-8 text
   procedure outputs. All 12 paired results matched. Median CPU was
   3.28×, 3.36×, 3.96× and 3.91× C respectively. Separate instrumentation
   measured 8.7–12.2 ms and 5.2–6.7 MiB allocated in CALL preparation.
   Argument analysis and overload resolution accounted for nearly all
   of that phase. Logs and replay are under
   `/var/tmp/pg-lisp-p12-return-query-call-phase-ab.2qfyYX/`.
   A trial filtered OUT arguments directly by mode when CALL did not
   need writable output variables. All 12 paired binary results matched.
   Compared with the baseline, the four cases allocated 0.28–0.31 MiB
   less and peaked 0.84–1.21 MiB lower. CPU ranged from 3.9% lower to
   6.1% higher across the separate image runs. The trial stayed out of
   production. The patch and replay are under
   `/var/tmp/pg-lisp-p12-return-query-call-phase-ab.r5oMqo/`.
   Eligible static CALLs now reuse analyzed arguments within a SELECT
   slice. Each invocation reads its current parameter slots. A change to
   the visible routine catalogs, search path, collation, or parameter
   layout triggers fresh analysis. Private catalog edits and pending
   portal refreshes take the ordinary path. The admission check
   requires a complete positional call with direct inputs and bare
   NULLs in OUT slots. The Rove fixture checks a real cache hit, value
   rebinding, omitted defaults, search path changes, and private
   catalog edits.
   All 12 paired binary results matched. Each profiled 2,000-call run
   analyzed CALL once. Median CPU fell 33.5–46.5% and allocation fell
   6.30–6.34 MiB per workload across integer, bigint, ASCII varchar
   and UTF-8 text. Median CPU was 1.92–2.53× C. Peak RSS fell
   8.1–10.8% to 75.8–81.5 MiB, or 4.32–4.58× C.
   The paired client harness passed 189 scenarios on each engine,
   including static and dynamic CALL result and error handling.
   Logs and replay are under
   `/var/tmp/pg-lisp-p12-return-query-call-phase-ab.jU4094/`.

   The routine performance harness now includes four static CALL
   cases and one dynamic CALL holdout. Each case checks every
   binary result, including NULL inputs. At 20,000 rows, all 81
   C/Lisp pairs across the 27-case matrix passed. Static CALL
   CPU was 1.92–2.50× C. The dynamic integer holdout used 3.87× C.
   The five CALL cases peaked at 96.35–96.68 MiB, or 5.36–5.47× C.
   Logs are under `/var/tmp/pg-lisp-p12-routine-call-matrix.QHmXC2/`.

   Profiling 2,000 dynamic CALLs found 9.2–9.4 ms in parsing
   and 9.6–13.1 ms in CALL preparation across integer, bigint,
   ASCII varchar and UTF-8 text. The first figure includes
   tokenization. A bounded SELECT-slice cache of raw EXECUTE
   syntax cut parsing to 1.7–4.5 ms. Every invocation still
   evaluates USING and resolves the CALL under its statement
   snapshot. In 12 same-image trios with C, all binary results
   matched. Lisp CPU fell 12.5–27.1%, allocation fell 2.30–2.34
   MiB, and peak RSS fell 1.87–3.60 MiB. CPU still measured
   3.07–3.78× C. Logs and replay are under
   `/var/tmp/pg-lisp-p12-dynamic-call-phase.A81coj/` and
   `/var/tmp/pg-lisp-p12-dynamic-call-raw-cache-ab.FPOFUn/`.
   The production path passed all 81 pairs in the 20,000-row
   matrix. The dynamic integer holdout used 3.19× C CPU and
   peaked at 96.90 MiB (5.47× C). Static CALL used 2.01–2.56×
   C CPU. The focused cache test covers detached routine names
   and arguments, mode-specific templates, and two-entry eviction.
   All 2,225 Rove checks and 189 client scenarios per engine passed,
   including a search path change between dynamic CALLs.
   Logs are under
   `/var/tmp/pg-lisp-p12-dynamic-call-raw-production.Zyo1yW/`.

   For eligible single CALLs, the SELECT-slice EXECUTE cache now
   retains analysis as well as raw syntax. Each invocation still
   evaluates the current USING values under its statement snapshot.
   The plan requires unchanged typed parameter reads and a full
   positional argument list with bare NULLs in OUT slots. Catalog,
   search path, collation, or parameter type changes cause fresh
   analysis. Coercion, default expansion and private catalog
   edits use ordinary analysis.
   All 12 same-image trios matched binary results. In each
   profiled 2,000-call workload, CALL analysis ran once. CPU fell
   26.2–40.6% and allocation fell 5.69–5.77 MiB across integer,
   bigint, ASCII varchar and UTF-8 text. At 20,000 rows, the final
   dynamic integer workload used 1.99× C CPU and allocated
   57.03 MiB less than the prior build. Peak RSS was 96.22 MiB
   (5.39× C). See
   `/var/tmp/pg-lisp-p12-dynamic-typed-call-ab.MPNbjg/` and
   `/var/tmp/pg-lisp-p12-dynamic-typed-call-final.K3u0Jy/`.

   A phase census at `22570e463fa` passed 18 C/Lisp trios at
   20,000 rows across the five CALL cases and the exception
   workload. Median CALL peaks were 95.9–96.3 MiB at the default
   32 MiB collection interval. A diagnostic full collection
   after result verification left 63.3–63.4 MiB current RSS
   and released 32.5–32.9 MiB of anonymous residency. A steady
   16 MiB interval lowered CALL peaks to 80.9–81.2 MiB.
   The UTF-8 CALL used 16% more CPU with that interval while
   the other workloads improved. Every CALL remained above the
   3× peak RSS target, with C peaking below 19 MiB. The server
   collection interval stays at its current setting. Logs
   are under `/var/tmp/pg-lisp-p12-call-rss-census.8n1JZz/`.

   A lazy singleton result trial retained the first fitting row
   directly and opened the usual compact spool only for an
   oversized first row or a second row. All 21 same-image pairs
   matched exact results. The five CALL workloads saved
   3.60–3.67 MiB allocation and used 3.0–8.0% less CPU.
   Integer and ASCII127 SQL set holdouts had flat allocation.
   Median paired peak RSS shifted by at most 0.13 MiB.
   Logs and replay are under
   `/var/tmp/pg-lisp-p12-lazy-routine-spool-ab.pct20c/`.
   The production path passed the 81-pair routine matrix,
   2,227 Rove checks and 189 client scenarios per engine.
   The final 21 paired CALL and SQL set runs all met the CPU
   target at 1.82–2.83× C. The focused spill checks cover the
   exact memory boundary, borrowed-row copying, NIL results,
   and a producer error after a row. Logs are under
   `/var/tmp/pg-lisp-p12-lazy-routine-spool-production.9BvzBj/`
   and `/var/tmp/pg-lisp-p12-singleton-result-final.N2XLEg/`.
