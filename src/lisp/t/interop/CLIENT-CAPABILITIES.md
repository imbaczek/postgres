# P13 client capability baseline

The local suspended-portal reload qualification included the startup
timeout check. Each engine passed 190 scenarios with psql 20devel and
183 with psql 16.16, with seven matching diagnostics on 16.16.
The Python clients were psycopg2 2.9.11 and psycopg 3.2.9.

An earlier RAM-disk run required C and Lisp parity with
`PG_LISP_REGEX_LIBRARY` unset. Each engine passed 185 scenarios with psql
20devel. With psql 16.15 each passed 178 scenarios and matched seven expected
diagnostics. After an immediate restart, psycopg2 2.9.11 and psycopg 3.2.9
both retrieved the exact definition of a recovered recursive view, recreated
it, and queried both views with a bound parameter.

Reports are archived under
`/var/tmp/pg-lisp-p13-current-client-matrix.RgBffz/ramdisk-logs.sROmKP/run.CwaZN3/`.
The workflow passed local actionlint validation.

The RAM-disk rerun after the FETCH replay and DataRow scratch changes
passed all 181 scenarios per engine with both psql 16.15 and 20devel.
Each run used 108 psql, 68 psycopg 3.2.9, and five psycopg2 2.9.11
scenarios. Strict compilation and the paired extended-wire suite also
passed, including a fresh-image defaults and CHECK restart check.

The original capture used psql 20devel, psycopg2 2.9.11, and psycopg 3.2.9 with its
binary distribution, on CPython 3.12. Both servers used disposable instances
with loopback trust authentication. C PostgreSQL and pg-lisp each passed
all 103 scenarios in owned-server mode with the native regex adapter.
The run with parity required passed 45 psql, 5 psycopg2 and
53 psycopg 3 scenarios on each engine. The `application_name` scenario checks
configuration reload in an existing connection, startup client overrides,
`pg_settings` source, `pg_stat_activity`, and ParameterStatus after SET, RESET,
SET LOCAL followed by COMMIT, and SET followed by ROLLBACK.
The simple-query boundary scenario checks COMMIT and BEGIN in a single message,
savepoint handling, rollback across EXPLAIN, and rejection of VACUUM inside an
implicit transaction block.
The startup scenario checks reloaded `authentication_timeout`, stalled and
truncated startup packets, invalid lengths, and an established connection
that remains usable after those failures.

The paired runs at `619f32d5155` passed 124 scenarios per engine with both
psql 16.15 and 20devel, including 65 psql, five psycopg2, and 54 psycopg 3 scenarios.
The verbose `\\do+ ^@ text text` listing matched C PostgreSQL byte for byte
with both clients.
Both full matrices passed again on the current working tree after the
routine-lifetime changes. The catalog invalidation scenario covers
cursor replacement, integer casts and unary operators, discarded
volatile arguments, constant folding errors, and named and defaulted
parameters in prepared calls.
Both psql versions passed 124 scenarios per engine after the row-count
and FETCH WITH TIES changes. The psycopg 3 contextual-types trace from
the psql 16 run shows one Parse with two zero OIDs and three Binds to
that statement. It verifies binary results for two tie boundaries and
an unbounded NULL count after OFFSET.
Pg-lisp used its bundled Common Lisp regular expression engine. The
owned-server matrix runs the regex SQL fixture under C collation and
compares its output and diagnostics against C PostgreSQL byte for byte.
After adding `\sf`, both psql matrices passed 146 scenarios per engine.
The `\sf` output matched byte for byte for a transaction-local SQL
function with a default argument. The paired raw wire fixture recreates
stored SQL and PL/pgSQL functions from their returned definitions.

Both psql matrices passed 147 scenarios per engine after adding
`\dO+ pg_catalog.ucs_basic`. The psql 20devel rendered row matches C
PostgreSQL. With psql 16.15, both servers report SQLSTATE 42703 for
the removed `colliculocale` column.
The driver checks OID 962, UTF-8 encoding, the builtin provider, and
the distinction between the builtin locale and the libc locale fields.
It also verifies code-point ordering and ASCII case mapping with
non-ASCII inputs.

Both psql matrices passed 149 scenarios per engine after adding
`pg_cast`. The two JSON cast rows render byte for byte with `\dC json`.
The driver checks binary-compatible, function-backed, and I/O cast
metadata alongside runtime casts. The driver also compares bootstrap
procedure and collation comments from `pg_description`. The verbose
`\dC+ json` listing uses `pg_cast.tableoid` and matches C with both
psql versions.

Both matrices passed 151 scenarios per engine after adding five
boolean-related cast rows. Verbose inspection of the integer-to-boolean
procedure matches C with both psql versions, and the driver checks
binary results and JSONB conversion errors.

Both matrices passed 153 scenarios per engine after adding the
JSONB numeric and numeric-width casts. The new `\dC+ jsonb` output
matches C, and the driver compares binary results and qualified
ambiguity diagnostics for untyped parameters.

Both matrices passed 155 scenarios per engine after adding temporal
casts. They match verbose inspection of the timestamp-with-time-zone
to time-with-time-zone procedure. The driver also verifies assignment
coercions, daylight-saving offsets, infinities and prepared execution
across a change in TimeZone.

Both matrices passed 156 scenarios per engine after enabling
transaction-local TimeZone. The driver checks `SET LOCAL TIME ZONE`,
`set_config`, TimeZone ParameterStatus messages, savepoint rollback,
and restoration at commit or abort.

The savepoint scenario also covers `application_name`, `work_mem`,
`temp_file_limit`, and `synchronous_commit`. It checks prepared
`set_config` and `RESET`, repeated rollback to the same savepoint, and
restoration at commit after release. A separate connection reads
`pg_stat_activity` so each assertion observes a fresh statistics snapshot.
The psql 16.15 and 20devel matrices each passed 157 scenarios per engine.

The matrix compares verbose function listings for the seven routines
underlying bit-string AND, OR, XOR, complement, shifts, and
concatenation. Both psql versions match C PostgreSQL's rendered rows,
including the internal routine names and operator descriptions.
Both full matrices passed 162 scenarios per engine with this check.

Both matrices passed 158 scenarios per engine after adding prepared
binary checks for SQL routine integer results. The checks cover int2,
int4, and int8 boundary values, SQL NULL, and SQLSTATE 22003 in both
overflow directions.

`regcollation` and `regcollation[]` use the registered OID codecs.
The paired binary suite verifies type OIDs, mixed formats, array NULLs,
quoted and database-qualified names, and lookup diagnostics. Both psql
versions show the same verbose `to_regcollation(text)` listing as C.
The verbose cast listing also matches all seven C rows, including the
integer conversion functions and their coercion context.
Tables can store scalar and array values, and scalar indexes use
`oid_ops`. Both versions match verbose table inspection, including
typed defaults. The paired crash-reconnect scenario checks that the
defaults survive an immediate restart.

The table inspection scenarios check that psql displays an explicitly
collated column. The crash-reconnect scenario also verifies that text
and text-array defaults retain their values and declared collations
through both drivers.
The same scenarios inspect typed name and name-array defaults with
psql and verify that both drivers recover the stored values and a NULL
array element after immediate restart. Psycopg 3 reads them through a
fresh prepared binary query.

The routine DDL pipeline also executes prepared COMMENT statements. It
checks that successful replacement preserves the description and that a
failed pipeline rolls back a later comment and drop. After immediate
restart, both Python clients see the committed description and can call
the recovered routine. The uncommitted description is discarded.
The same lifecycle checks cover ALTER FUNCTION and ALTER ROUTINE.
Prepared calls observe STRICT after a committed pipeline and retain it
when a later change is rolled back at Sync. Both Python clients see the
committed volatility and strictness after an immediate restart.

The same runner accepts psql 16.15 through `--psql`. Its version-specific
assertions verified 39 successful commands and six expected SQLSTATE 42703
responses on each PostgreSQL 20devel server. The older client requests
`daticulocale` for database listings and `colliculocale` for collation listings.
The report records these cases as `expected-error` with the missing column
and nonzero exit code. The run summary counts them separately from commands
that succeeded. A command that succeeds on only one engine while the peer
returns the expected missing-column diagnostic is recorded as a mismatch
and fails the parity-required run. The current matrix has seven such
diagnostic checks, including the later `ucs_basic` listing.
The same client successfully runs `\l+` against C PostgreSQL 16.15.
The client compatibility workflow runs both clients and retains their reports
and traces in separate directories. The psql 16 workflow command also passed
locally with the Ubuntu package binary. After adding catalog invalidation,
that run passed all 104 scenarios on each engine.
Rendered output matched byte for byte in 38 psql 20devel scenarios and
35 psql 16.15 scenarios.

The ordered-view scenario compares `\d+` output byte for byte on both
clients. Its output alias shadows a source column used for sorting, and
the view definition must retain the qualified sort key.
The view fixture also verifies that `pg_views.definition` matches ordinary
`pg_get_viewdef`, including punctuation and type casts.
The expression-index scenario compares `\d+` after renaming a source
column. It checks the generated index column names, `cstring` storage
type and updated expressions.

The runner retains psql rendering in `.out` files and the echoed internal
queries and diagnostics in `.log` files. If psql times out, the runner records
the failed scenario and keeps any diagnostics captured before the timeout.
The three older-client collation commands verify the expected SQLSTATE and
missing column through their existing diagnostic checks. With
`--require-parity`, a rendering mismatch fails the run.

The psycopg 3 scenarios check prepared binary `SET`, `RESET`, and
parameterized `INSERT` without `RETURNING`, as well as repeated prepared
`MOVE` through cursor exhaustion. The paired binary protocol fixture verifies
that changing `DateStyle` alone preserves a prepared date literal, while DDL
on its source table refreshes it. It also checks `regclass` reanalysis after
table replacement and after a change to `search_path`.

A two-connection probe exposed a remaining catalog visibility difference.
One connection prepares a literal `regclass` cast inside a transaction,
then the peer drops and recreates the named table. Before commit, C
PostgreSQL initially returns the original OID on both a prepared execution
and a fresh Parse. Pg-lisp returns the replacement OID in both cases. In a
follow-up probe, reading an unrelated table made C PostgreSQL resolve the
replacement before commit under both READ COMMITTED and REPEATABLE READ.
The C input function resolves the name with `NoLock`, and the relation
locking path accepts pending cache invalidations. Coverage for this
difference needs to include when a backend processes those invalidations.
The same probe warmed a successful lookup and an absent name through
`to_regclass` before the peer's DDL. C PostgreSQL retained both cached
answers, while the first lookup of a third, uncached name found the
replacement immediately. Reading the unrelated table refreshed the cached
positive and negative results.
The standalone `catalog-invalidation.py` fixture exercises these cases
against a disposable server. The owned client matrix records its result
as `catalog_invalidation` and retains tracebacks in the JSON report.
It passes on both engines, including when
the SELECT that opens the unrelated table also resolves the literal in
its target list. Pg-lisp uses a bounded cache for no-lock public name
lookups in explicit transactions and discards cached answers at relation
access and transaction boundaries. Prepared named and numeric `regclass`
literals track table and index definitions. The paired table fixture confirms
that unrelated DDL keeps an existing date coercion and that accepting an
ALTER on the resolved relation refreshes it even when its OID is unchanged.
The paired sequence fixture also verifies that a numeric literal retains
its value after sequence removal while an accepted DROP refreshes the
date coercion in the same prepared statement.
A prepared literal bound to the built-in `pg_class` also retains its
original OID when a peer creates a same-named table in a higher-priority
schema. A fresh Parse finds the new table on both engines. Prepared named
and numeric literals validate the selected OID's observed definition
without looking up the original spelling again. The full paired binary
protocol fixture passed with this change. The session still clears the
bounded lookup cache as a unit at relation access and transaction end.
A C reference probe distinguished a quoted numeric input from a bare
integer cast. With a bare integer containing the table's OID cast to
`regclass`, the prepared date literal retained its original coercion
after a peer ALTER and the reader's commit.

| Client | Scenario | pg-lisp result | Notes |
| --- | --- | --- | --- |
| psql | `SELECT 7` | Pass | |
| psql | `\du+` | Pass | Lists the bootstrap user and a replication role created in the current transaction. Output matches C byte for byte. |
| psql | `\duS+` | Pass | Lists all 16 predefined roles. Output matches C byte for byte. |
| psql | `\dL`, `\dLS`, `\dL+`, and `\dLS+` | Pass | Lists PL/pgSQL and, with the system flag, the three bootstrap languages. Verbose output includes the handler signatures and implicit privileges. Both psql versions match C byte for byte. |
| psycopg 3 | Language catalog metadata | Pass | Prepared binary results verify all six regprocedure signatures, trust flags, descriptions, and NULL ACLs with type OID 1034. A non-NULL ACL array reports the same missing element sender as C. |
| psycopg 3 | Catalog ACL metadata | Pass | Prepared results verify OID 1034 for database, tablespace, type, schema, and routine ACLs. Existing schema and function grants render as text, and non-NULL arrays return C's binary-output error. |
| psql | `\dO+ pg_catalog."POSIX"` | Pass | Shows the libc provider, locale, deterministic flag, and bootstrap description. Output matches C byte for byte. |
| psql | `\df public.p13_client_routine` | Pass | Displays the routine type, named argument, and stored default inside the creating transaction. |
| psql | `\df public.p13_client_routine integer` | Pass | Selects the integer overload and excludes the bigint overload through `pg_type_is_visible` and `proargtypes`. |
| psql | `\df+ public.p13_client_routine` | Pass | Displays volatility, parallel safety, owner, security and language with implicit privileges. |
| psql | `\df+ pg_catalog.sqrt float8` | Pass | Selects the double-precision overload and displays `dsqrt` and its bootstrap description. |
| psql | `\df+ pg_catalog.pg_get_viewdef` | Pass | Lists all five overloads with their signatures, parallel restriction, internal names, and descriptions. Output matches C byte for byte with psql 16 and 20. |
| psql | `\df+ pg_catalog.random` | Pass | Lists all seven overloads, including date and timestamp bounds. Output matches C byte for byte with psql 16 and 20. |
| psql | `\df+ pg_catalog.(initcap\|lower\|upper) text` | Pass | Lists the three text signatures, their descriptions, and immutable, parallel-safe properties. Output matches C byte for byte with psql 16 and 20. |
| psql | `\d p13_client_fixture` | Pass | Displays column types, a stored default, and the primary-key index. |
| psql | `\d+ p13_client_fixture` | Pass | Displays column storage, the named NOT NULL constraint, heap access method, and heap and TOAST options. The rendered table matches C byte for byte with psql 16 and 20. |
| psql | `\d+ p13_bits` | Pass | Displays scalar and array bit varying column lengths and extended storage. |
| psql | `\dt+ public.p13_list_table` | Pass | Displays owner, persistence, access method, and relation size. |
| psql | `\di+ public.p13_list_table_pkey` | Pass | Displays the B-tree index, its parent table, and its size. |
| psql | `\d+ public.p13_partial_index` | Pass | Shows the key column, parent table, null treatment, and partial predicate. The rendered index matches C byte for byte with psql 16 and 20. |
| psql | `\dT+ pg_catalog.int4` | Pass | Shows the SQL and internal names, length, bootstrap owner, and description. |
| psql | `\dT+ pg_catalog.varbit` | Pass | Shows bit varying, its internal name, variable length, owner, and bootstrap description. |
| psql | `\dAc btree bit` and `\dAc+ btree varbit` | Pass | Shows the default bit-string operator classes and the verbose family and owner fields. |
| psql | `\dAf+ btree bit` | Pass | Shows the bit operator family, its applicable type, and owner. |
| psql | `\dAp btree bit_ops` | Pass | Shows the bit comparison and equal-image routines with their support numbers. |
| psql | `\dAp+ btree varbit_ops` | Pass | Shows the variable-bit comparison and equal-image routines with full signatures. |
| psql | `\dAo+ btree bit_ops` | Pass | Shows all five bit B-tree strategies, their exact operator signatures, and leakproof flags. |
| psql | `\dAo+` and `\dAp+` for `integer_ops`, `bool_ops`, `bytea_ops`, `oid_ops`, `uuid_ops`, `float_ops`, `numeric_ops`, `time_ops`, `timetz_ops`, `interval_ops`, `jsonb_ops`, `array_ops`, `datetime_ops`, and `network_ops` | Pass | Verbose operator and support-function listings match C PostgreSQL byte for byte with psql 16 and 20devel. |
| psql | `\d+` for an `inet` and `inet[]` table and its composite unique index | Pass | Both psql versions match C PostgreSQL byte for byte, including default expressions and storage attributes. |
| psql | `\do+` for `inet` and `bigint` binary operators | Pass | psql 16 and 20devel match C PostgreSQL byte for byte across all 14 `inet,inet` signatures and the three mixed-type address offsets. |
| psql | `\dT+ pg_catalog.integer[]` and wildcard type listing | Pass | An explicit array pattern shows the array. The wildcard listing suppresses generated arrays and retains `int2vector`. |
| psql | `\ds+ public.p13_list_sequence` | Pass | Lists a live sequence and its owner. Catalog-backed pg-lisp sequences report zero relation bytes. |
| psql | `\d public.p13_list_sequence` | Pass | Shows the stored type, bounds, increment, start, cycle, and cache of a standalone sequence. |
| psql | `\dv+ public.p13_list_view` | Pass | Lists the live view, its owner and persistence, and its zero relation bytes. |
| psql | `\d+ public.p13_list_view` | Pass | Displays typed constants, quoted aliases, DISTINCT, WHERE, ORDER BY, OFFSET, and LIMIT. Output matches C byte for byte with psql 16 and 20. |
| psycopg 3 | `pg_sequence` | Pass | Checks stored parameters for a descending sequence before and after advancing it. |
| psycopg 3 | Relation-size functions | Pass | Measures committed heap, TOAST and ordinary indexes, checks the total and individual forks, and verifies unknown OIDs and invalid fork names. |
| psycopg 3 | Relation filenodes | Pass | Checks forward and reverse mappings and relative paths, including after a heap rewrite. |
| psql | `\l` | Pass | Shows live database names and the fixed UTF-8, bootstrap owner, and built-in locale metadata. |
| psql | `\l+` and `\l+ postgres` | Pass | Checks the rendered size, default tablespace, and bootstrap description. |
| psycopg2 | Parameterized INSERT with RETURNING | Pass | |
| psycopg2 | Duplicate key and recovery to savepoint | Pass | |
| psycopg2 | Named server cursor over inline VALUES | Pass | |
| psycopg2 | Named server cursor over a table with a bound parameter | Pass | |
| psycopg2 | Reconnect after immediate restart | Pass | |
| psycopg 3 | Parameterized INSERT with RETURNING | Pass | |
| psycopg 3 | Duplicate key and recovery to savepoint | Pass | |
| psycopg 3 | Named server cursor over inline VALUES | Pass | |
| psycopg 3 | Named server cursor over a table with a bound parameter | Pass | |
| psycopg 3 | Repeated named preparation and binary results | Pass | |
| psycopg 3 | Contextual typing of unspecified parameters in `COALESCE` and `CASE` | Pass | Reuses one prepared statement for NULL and text bindings and checks binary bigint results. |
| psycopg 3 | Minimum and maximum signed binary integers at each width | Pass | |
| psycopg 3 | Binary activity client endpoint | Pass | Prepared output decodes the client socket's IPv4 address and TCP port, with type OIDs 869 and 23. |
| psycopg 3 | Named cursor with binary FETCH and per-command text overrides | Pass | |
| psycopg 3 | SQL cursor position across savepoint rollback and explicit SCROLL | Pass | |
| psycopg 3 | Default cursor scrolling across scan, sort, and forward-only plans | Pass | |
| psycopg 3 | WITH HOLD across commit, rollback, and materialization failure | Pass | |
| psycopg 3 | Regex operators, bound parameters and error recovery | Pass | Uses the bundled Common Lisp regex engine. |
| psycopg 3 | Relation visibility, search-path shadowing and unknown OIDs | Pass | |
| psycopg 3 | Transaction-local search path and prepared routine resolution | Pass | Prepared SET and SHOW, `set_config`, savepoint rollback, SET LOCAL to DEFAULT, and transaction rollback. |
| psycopg 3 | Regtype names, array types, OIDs and wire metadata | Pass | |
| psycopg 3 | Access methods and live table, index and view metadata | Pass | |
| psycopg 3 | Type display names and typmods from live column metadata | Pass | |
| psycopg 3 | Create, change, and remove column defaults and read column collation | Pass | |
| psycopg 3 | Read view column collations and reject a replacement that changes one | Pass | Verifies nested view output and `pg_attribute.attcollation` after transaction rollback. |
| psycopg 3 | Call SQL and PL/pgSQL routines with prepared collatable parameters | Pass | Alternates C and default calls, including a NULL Bind, checks a declared local collation, and reads a set-returning function through `FROM`. |
| psycopg 3 | Mixed comma and explicit joins, including outer-join subtrees, USING, ON visibility, and LATERAL scope | Pass | |
| psycopg 3 | B-tree index definition, key display, and index metadata | Pass | |
| psycopg 3 | Foreign-key and primary-key definitions and index linkage | Pass | |
| psycopg 3 | Regclass relation names, search path, binary OID-family round trips, and partition ancestor lookup | Pass | Qualified INSERT, prepared UPDATE, and DELETE target a table outside the search path. The scenario also checks OID-family assignment and SQL `DEALLOCATE` during prepared-statement cleanup. |
| psycopg 3 | Empty policy catalog and correlated OID-array membership | Pass | |
| psycopg 3 | Empty extended-statistics catalog and regnamespace casts | Pass | |
| psycopg 3 | Publication membership and executable row-filter display | Pass | |
| psycopg 3 | Integer series including descending, NULL, and endpoint behavior | Pass | |
| psycopg 3 | Text and bytea string aggregation, aggregate-local ordering and DISTINCT, window frames, grouping at low work_mem, and overload errors | Pass | |
| psycopg 3 | `temp_file_limit` | Pass | Checks scope, startup reset, catalog provenance and sort recovery after quota exhaustion. |
| psycopg 3 | Repeated prepared binary integer and text array round trips | Pass | |
| psycopg 3 | Array concatenation and single-array `unnest` | Pass | Covers NULLs, dimensions, lower bounds, catalog-vector element OIDs, prepared array parameters, and column defaults. |
| psycopg 3 | Array inspection in a stored view | Pass | Checks prepared binary results, re-executes the definition returned by each OID overload of `pg_get_viewdef`, and verifies catalog metadata for all five overloads. |
| psycopg 3 | `pg_get_viewdef` formatting and wrap width | Pass | Checks ordinary and pretty cast spelling, disabled wrapping, and exact fit and overflow with ASCII and UTF-8 targets. |
| psycopg 3 | Pipeline abort, skipped work, and recovery after Sync | Pass | |
| psycopg 3 | Reconnect after immediate restart and prepare again | Pass | |
| psycopg 3 | Transactional migration with bigint and bit varying defaults, NOT NULL, and index creation | Pass | Checks rollback, committed writes and constraints, and prepared binary output after commit. The bit varying case checks missing values, changed defaults, a rolled-back default drop, and byte-exact results. |

The paired restart probe checks that the primary-key OID and its backing index
OID survive immediate restart. The database listing supports implicit privileges,
with a NULL `aclitem[]` projection for `datacl` while editable database ACLs remain open.
The paired `binary_values.py` suite checks `COLLATION FOR` parameter
and row descriptions, including omitted and zero OIDs, text and binary
Bind formats, NULL input, and rejection of an unresolved parameter.
It compares binary results across derived expressions and checks SQLSTATE
`42P21` during Parse for conflicting explicit collations.
It also verifies binary real and
double precision, including exact NaN payloads and signed zero. It also
compares binary date, time, timetz, timestamp, timestamptz, and interval
payloads and receive errors with C PostgreSQL.
The same suite checks MSB-first bit packing and padding, and full-width
unsigned values for xid, oid8, and pg_lsn.
It also checks binary name identifiers at the UTF-8 byte limit and internal
`"char"` values across the unsigned byte range. Array probes cover dimensions,
non-default lower bounds, NULL elements, empty arrays, and validation errors.

| Area | Open workflows outside the passing scenarios |
| --- | --- |
| SQL | Schema-level publication DDL |
| Catalog | Per-database ACL metadata |
| Codec | Binary coverage for admitted types beyond the currently implemented wire codecs |

## Reproduce

Build the native adapter from configured PostgreSQL headers. Pg-lisp looks
for `port/libpg-lisp-regex.so` relative to the `pg` ASDF system. Use
`libpg-lisp-regex.dylib` on macOS. Set `PG_LISP_REGEX_LIBRARY` to an
absolute path to override discovery.

```sh
src/lisp/t/build-regex-support.sh src/lisp/port/libpg-lisp-regex.so /path/to/c-build/src/include
```

Install `psycopg2-binary==2.9.11` and `psycopg[binary]==3.2.9` in a CPython 3.12
environment. Start disposable pg-lisp and C servers with different ports and run
the fixture against the same psql binary for both.

Rebuild the adapter to enable `~*` and `!~*` if it predates the
`pg_lisp_regex_match_icase` export. The earlier adapter still supports
case-sensitive operators and regex substring extraction.

```sh
python src/lisp/t/interop/client-capabilities.py \
  --psql /path/to/psql --lisp-port 55432 --c-port 55433 \
  --output /tmp/p13-client-evidence
```

To include crash recovery, let the fixture own both servers. It stops them
immediately while each driver has an uncommitted write, then starts each server
on the same port. Both drivers must fail on their previous connection and read
exactly the committed rows after reconnecting.

```sh
python src/lisp/t/interop/client-capabilities.py \
  --require-parity --psql /path/to/psql --owned-c-bin /path/to/postgres/bin \
  --output /tmp/p13-client-restart-evidence
```

The output contains `report.json` and per-server logs. The psql logs include
the generated SQL from `-E`, the psycopg2 logs contain the executed SQL exposed
by the cursor, and the psycopg 3 logs contain libpq frontend/backend traces.
Both continuous client matrices include `startup_packet_timeout`. Local
owned-server runs with `--defer-startup-timeout` list that scenario under
`deferred_scenarios` and provide only partial coverage.
The role membership run passed 181 scenarios per engine with each of
psql 16.15 and 20devel. Each run covered 108 psql, 68 psycopg 3.2.9,
and five psycopg2 2.9.11 scenarios. Both psql versions rendered
`\drgS pg_monitor` byte for byte with C, and the psycopg 3 pipeline
confirmed that savepoint rollback restores a staged role grant.
The owned-server run also retains the pg-lisp server log. The GitHub Actions
workflow `pg-lisp client compatibility` runs the owned-server matrix on source
pushes and publishes these files as the `pg-lisp-client-evidence` artifact.
The scenarios use fixed fixture data and clean up their database objects.
The psycopg 3 pipeline scenarios cover savepoint recovery and routine
creation, replacement, prepared binary calls, and rollback of an earlier
drop after a pinned-object error.
The same matrix queues table, index, and view DDL with parameterized DML.
It checks the migrated table through a binary SELECT and verifies that a
duplicate-table error rolls back queued view and index drops.
`--require-parity` makes the command fail on a pg-lisp scenario failure after
saving the report and traces.

The saved image after the P14 short-tuple compaction change passed
162 scenarios per engine with both psql 16.15 and 20devel. Each run
included 95 psql, 62 psycopg 3.2.9, and five psycopg2 2.9.11
scenarios. Both regex fixtures passed without the C adapter installed.

The paired raw-wire suite covers parameterized EXPLAIN over SELECT.
Both engines infer int4 for a parameter compared with an integer
column, describe one `QUERY PLAN` column (text or JSON), accept binary
Bind and result formats, suspend after a bounded Execute, and finish
with the EXPLAIN tag. In both query protocols, TEXT emits one row
per line and JSON emits one row per plan document. The test rebinds
EXPLAIN ANALYZE with a different value and verifies the actual row
count. A suspended portal survives
an unrelated savepoint failure, and a portal whose EXPLAIN ANALYZE
failed remains failed after rollback to the savepoint.

The continuous psycopg 3.2.9 scenario decodes prepared binary JSON
and checks actual row counts for matching, absent and NULL values.
Both traces contain one Parse with a zero parameter OID and four
Binds to the same statement. The full psql 20devel and 16.15
matrices each passed 163 scenarios per engine. The psql 16.15 run
also used the shared TEXT row emitter for simple and extended
protocol. The paired binary suite and B-tree range fixture passed
on that image.

The owned-server matrix also runs the multi-column SET subquery fixture.
It checks the result rows for both correlated and uncorrelated sources,
NULLs for an empty source, recovery from SQLSTATE 21000, and the use of
excluded values in ON CONFLICT. The report retains stdout and stderr
from each engine alongside the comparison result.
The psql 16.15 and 20devel runs each passed 164 scenarios per engine.

The saved image after the stored ON CONFLICT round-trip fix was measured
with 20,000 rows, 64 KiB work_mem, and three samples per engine per case.
Ratios use the median on each engine. Allocation is the Lisp server's
median measured allocation for the client workload.

| Workload | CPU vs C | Peak RSS vs C | Lisp allocation (MiB) |
|---|---:|---:|---:|
| int4 cursor | 3.98× | 4.92× | 8.17 |
| int8 cursor | 4.27× | 4.95× | 8.34 |
| ASCII varchar(127) cursor | 4.84× | 4.46× | 20.68 |
| Three-byte UTF-8 varchar(127) cursor | 9.16× | 4.08× | 49.29 |
| Ordered bytea | 8.09× | 4.83× | 10.31 |
| Interleaved ordered bytea | 5.03× | 4.83× | 13.99 |

After the UTF-8 sizing change, a fresh comparison used 20,000 rows and
three samples per engine at each memory setting. The two integer cursors
met the CPU target at 4 MiB. Peak RSS exceeded 3× in every case.

| Workload | CPU vs C, 64 KiB / 4 MiB | Peak RSS vs C, 64 KiB / 4 MiB | Lisp allocation MiB, 64 KiB / 4 MiB |
|---|---:|---:|---:|
| int4 cursor | 4.17× / 2.61× | 4.94× / 4.87× | 8.17 / 5.64 |
| int8 cursor | 4.14× / 2.48× | 4.89× / 4.81× | 8.34 / 5.80 |
| ASCII varchar(127) cursor | 4.55× / 4.60× | 4.42× / 4.37× | 20.67 / 15.97 |
| Mostly ASCII varchar(127) cursor | 7.06× / 6.09× | 4.44× / 4.38× | 43.91 / 30.63 |
| Dense three-byte varchar(127) cursor | 8.34× / 8.56× | 4.06× / 4.04× | 49.29 / 36.03 |
| Dense four-byte varchar(127) cursor | 7.97× / 8.00× | 3.89× / 3.97× | 52.44 / 39.14 |
| Mixed distinct varchar(127) cursor | 9.27× / 7.10× | 4.34× / 4.32× | 50.10 / 29.08 |
| Interleaved ordered bytea | 5.06× / 3.98× | 4.80× / 4.51× | 13.99 / 9.87 |

The mixed cursor checks every row against a distinct value and alternates
ASCII and two-, three-, and four-byte characters. In a separate same-image
comparison that analyzed the table before the fetch, the sizing change
cut mixed cursor CPU 6.0% at 64 KiB and 4.6% at 4 MiB. Allocation was flat.

The owned-server matrix checks the verbose table description for stored
`xid` and `xid[]` columns, including typed defaults. The fixture
matched byte for byte with psql 16.15 and 20devel. Both pinned drivers
also verified that committed XID defaults retain unsigned values, NULL
array elements and negative bounds after an immediate restart on both
engines.
The full psql 16.15 and 20devel matrices each passed 165 scenarios per engine.

The verbose B-tree family listings now cover `pg_lsn_ops`, `xid8_ops`,
and `oid8_ops`. Both psql versions match C PostgreSQL byte for byte
for 15 search operators and eight support functions.
The full matrices each passed 167 scenarios per engine.

The psql matrix also compares the verbose listings for the `pg_lsn`
conversion and arithmetic functions and the stored SQL body of
`pg_catalog.numeric_pl_pg_lsn(numeric,pg_lsn)`. This checks the
displayed native signatures and the catalog-rendered wrapper definition.
Both listings matched C PostgreSQL byte for byte with psql 16.15 and
20devel. Each client run passed all 169 scenarios on each engine
(101 psql, 63 psycopg 3.2.9, and five psycopg2 2.9.11). With the
native Lisp ARE implementation, the regex fixture matched all 206
output lines and 19 diagnostic lines on both runs.

The verbose access-method listing `\dA+ (btree|heap)` matches C
PostgreSQL byte for byte with psql 16.15 and 20devel. A prepared
binary psycopg query verifies the handler OIDs, names, return types,
internal argument signatures, strictness, volatility, and descriptions.
It also verifies the method comments directly in `pg_description`.
Both full matrices passed 171 scenarios per engine.

The prepared `regexp_like` scenario rebinds both overloads with
inferred text parameters and binary Boolean output. It checks match
flags, strict NULLs, error diagnostics, and routine metadata. The
verbose function listing matched C with both psql versions, and both
full matrices passed 173 scenarios per engine. The final collation
checks passed in a focused paired run.
