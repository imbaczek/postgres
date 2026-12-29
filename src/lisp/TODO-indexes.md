# Native index access paths

GIN and BRIN use ordinary index creation, catalog and logical-schema
replay, relation lifetime registration and the native page WAL. A partitioned
index has storage on the leaves. An access path can return a superset of
the result. The executor checks visibility and the original predicate on
each heap tuple. Neither method supplies ORDER BY, uniqueness or index-only
retrieval. The new catalog and physical formats are specific to pg-lisp.
Start with a fresh data directory. There is no upgrade path for old catalogs.

## P19 JSONB GIN

```sql
CREATE TABLE events (id bigint, payload jsonb);
CREATE INDEX events_payload_gin ON events USING gin (payload jsonb_ops);
SELECT id FROM events WHERE payload @> '{"kind":"purchase"}';
SELECT id FROM events WHERE payload ? 'customer_id';
SELECT id FROM events WHERE payload ?| ARRAY['sale','return'];
SELECT id FROM events WHERE payload ?& ARRAY['kind','currency'];
```

The operator class is optional. Only one plain `jsonb` column is supported.
The planner considers these four operators with a column on the left and
a constant search value. This includes arrays of constant keys. Empty token
sets, including empty containment probes and all-NULL key arrays, take the
ordinary filter path. The same applies to parameter expressions without
a constant probe and to searches that would exceed the cursor memory
budget. Repeated sampled tokens inform the cost estimate after ANALYZE.
A common key may be cheaper to check with a sequential scan.

Expression and partial indexes, concurrent builds, JSONPath operators,
`jsonb_path_ops`, array and text-search classes and the pending-list option
`fastupdate` are outside this subset. There is no deferred insertion work.

### Storage, visibility and maintenance

- The metapage identifies the format and operator class. Block 1 is the
  stable entry root. Each token has a sorted list of up to 254 six-byte
  TIDs, or a root for its own posting tree. A split keeps the root block
  stable. A posting leaf retains its right link even if it becomes empty.
  The trees occupy one checksummed main fork. DROP, TRUNCATE, rewrites,
  backup and replay use the ordinary relfilenode inventory.
- Key, string, number, boolean and JSON null have separate categories.
  Strings in arrays and scalar roots use the key category. Numbers ignore
  insignificant scale. Text over 125 UTF-8 bytes uses a tagged 32-bit hash.
  SQL NULL adds no posting. Even a full token match can describe a nested
  value instead of a top-level key. The recheck resolves both ambiguities.
- A build uses the index-build removal horizon. A bounded accumulator
  coalesces postings, including duplicates split across flushes. Ordinary
  writers stage page changes and downlinks under the index writer lease.
  A writer targets 64 private pages per batch. A split must finish, including
  its downlinks and any new entry-tree path, before publication. A long run
  for one token can resume at the next leaf under the same lease.
  VACUUM removes obsolete postings before a dead line pointer becomes
  reusable. A mutation generation detects interference during cleanup.
- AND seeks lagging cursors to the greatest candidate. OR advances past
  each distinct TID. A suspended portal retains its snapshot and a bounded
  buffer of logical positions. On lease replacement it resumes strictly
  after the last buffered TID. Future bitmap execution can consume this
  ordered stream and must preserve the heap recheck.
- Inline JSONB rechecks validate the whole container, including unmatched
  branches. The general tree evaluator covers other patterns, compressed
  or external values and tuple layouts the direct reader cannot use.

### Qualification

The paired SQL suite compares C, an indexed native table and a native heap
copy. It covers the indexed predicates from `jsonb.sql`, repeated entries,
promotion and split stress from `gin.sql`, scale, scalar roots, TOAST,
empty containers and NULLs. A real long-key collision produces two
visible candidates and one result. A reordered attached partition exercises
leaf-local attribute numbering. A one-row portal retains 600 original
rows across UPDATE, DELETE, posting splits and VACUUM while DROP waits.

On the P19 qualification tree (`5ed8204c0b9`), all 68 paired statements,
2,806 Rove tests and 1,180 checks in 163 legacy cases passed. Eleven
process-crash cuts each passed two restarts. These include promotion,
both kinds of split, build/commit publication and three cleanup boundaries.
Checks reopen the affected posting list and tree and exercise heap slot
reuse. A physical clone passed interrupted redo, restartpoint and restart.
A logical subscriber preserved method and opclass during initial copy,
streamed DROP/CREATE, insert and restart. These RAM disk runs check
process crashes and write order. They do not measure power loss on a disk.

The serialized qualification took 269.9 s. Strict compilation took 33.8 s,
paired SQL 8.8 s, crash cuts 29.8 s, replication 12.5 s, the two performance
runs 64.7 s and the full unit suite 120.2 s. The batches totaled 269.8 s
with no overlap and a sampled peak of four Lisp processes in the test
workspace. The unit suite uses its own build cache. Keep a warm
development image for focused checks between full runs.
See [workload measurements](BENCHMARKING.md#native-jsonb-gin).

## P25 Trigram search

```sql
CREATE TABLE products (id bigint, name text);
INSERT INTO products VALUES (1,'Postgres'), (2,'Pocket radio'), (3,NULL);
CREATE INDEX products_name_trgm ON products USING gin (name gin_trgm_ops);
ANALYZE products;
SELECT id FROM products WHERE name ILIKE '%postgre%';
BEGIN;
SET LOCAL pg_trgm.similarity_threshold = 0.5;
SELECT id, similarity(name,'postgress') AS score FROM products
WHERE name % 'postgress' ORDER BY score DESC, id;
COMMIT;
```

This small example illustrates the result. A larger table with selective
probes makes an index worthwhile. Check the chosen path and the number of
rows removed by recheck with EXPLAIN ANALYZE. For cost and storage examples
see the [measurements](BENCHMARKING.md#native-trigram-search).

### Installation and scope

The native image includes these objects in `pg_catalog` on every start.
There is no shared library, extension membership or installation step.
Use `CREATE EXTENSION pg_trgm` only on the C reference server.

| Object | Native identity | Contract |
| --- | --- | --- |
| `similarity(text,text)` | 16014 | Strict, immutable, returns real |
| `similarity_op(text,text)` | 16015 | Strict, stable, returns boolean |
| `%(text,text)` | 16016 | Calls similarity_op, commutative |
| `gin_trgm_ops` | class 16017, family 16018 | One plain text or varchar column, int4 storage |
| `pg_trgm.similarity_threshold` | session setting | Real from 0 to 1 inclusive, default displayed as 0.3 |

The class is explicit. Index definitions, partition attachment, rebuilds
and logical cloning retain it. Strategies 1, 3 and 4 cover `%`, LIKE and
ILIKE. The planner needs a constant probe and a compatible column. A
byte-preserving varchar coercion can still use the index. The index has
no similarity order. ORDER BY uses the ordinary sorter, including its
spill and cancellation handling. There is no GiST, KNN, regular expression
acceleration, word similarity, partial or expression index support here.

The qualified database is UTF8 with C character classification. The native
default, C and POSIX use that classification. Reject incompatible collation
identities at index creation (`0A000`). ASCII letters fold to lowercase,
digits stay unchanged, and punctuation, whitespace and multibyte characters
separate words. Each word has two leading spaces and one trailing space.
Deduplicate triples before scoring. The multibyte compact code itself was
checked against C with C.UTF-8 character classification. That separate
codec check does not enable C.UTF-8 word classification in the native server.

### Predicate and posting rules

- Similarity divides the size of the intersection by the size of the union
  using float4 arithmetic. An empty set on either side scores zero. NULL
  propagates. The operator compares that score with the live real setting
  using `>=`. At one, equal nonempty sets pass. At zero, all non-NULL pairs
  pass, even two empty strings. Numeric `%` remains remainder.
- LIKE and ILIKE require only triples common to every possible match.
  Escapes are literal after ESCAPE normalization. Wildcards break known
  spans. An empty requirement, as for `'%ab%'`, gives a heap scan. The
  case-insensitive posting keys can admit extra rows for case-sensitive LIKE.
- For similarity, divide the number of matched query tokens by the query
  set size for an upper bound. Find the first passing count using the same
  float4 rounding as the score. The merge can skip to the corresponding
  ordered cursor position. Recheck every visible candidate against the
  full predicate and emit a given TID at most once.
- A prepared statement stores no fixed threshold. Recompute the posting
  cutoff on open. A zero threshold, empty probe, excessive cursor memory
  or a command that can change the threshold takes the heap path. A
  suspendable portal also uses the heap for similarity because a later
  FETCH can see a lower setting. LIKE cursors can suspend and resume on
  their posting lists. SET LOCAL, rollback to a savepoint, RESET and
  set_config follow ordinary GUC lifetime.
- The C peer's forced GIN plan for `k % 'abc'` on `'abc'`, `'zero'`, `''`,
  `'###'` and NULL returns one row at zero. C sequential evaluation and
  both native paths return four. A posting intersection can never produce
  a row that has no posting. The scalar result defines correctness here.

### Qualification

The paired suite covers 1,057 input strings and 4,228 float4 results,
including long words, punctuation, non-ASCII input and repeated triples.
It checks 197 SQL statements, including prepared execution, threshold
boundaries, escapes, scalar errors, cancellation during a real sort spill,
reordered partitions and restart. A suspended LIKE reader sees its original
600 rows through updates, deletion, posting splits and VACUUM while DROP
waits. Generated properties exercise set scores, wildcard witnesses,
posting cutoffs, packed tuple replacement and direct infix comparisons.

The same eleven GIN process-crash cuts passed twice through restart for
each of the two classes, including build publication, promotion, both
split types and cleanup before TID reuse. Both classes passed interrupted
physical redo and restart, initial logical clone and streamed DROP/CREATE
followed by writes and restart. A separate dense-token test stops at the
first published batch and verifies that the largest old inline TID is
still searchable before continuing the run. These RAM disk runs check
process recovery and WAL ordering.

The qualification tree `128535edb0d` passed strict compilation, 2,848
Rove tests, 1,180 checks in 163 legacy cases and the existing 254 paired
JSONB/BRIN statements. Nine batches including the benchmarks took 239.9 s
elapsed and 353.6 s summed. The 113.9 s unit run overlapped compilation
and the native tests. Its production load, test load and execution took
33.5, 48.0 and 31.2 s. The two classes' crash and replication checks took
86.6 s. Reuse an identical compiled image for repeated restarts before
adding more concurrency to these tests.

## P26 Bitmap scans

```sql
CREATE INDEX events_tenant ON events (tenant_id);
CREATE INDEX events_status ON events (status);
ANALYZE events;
EXPLAIN (ANALYZE, FORMAT JSON)
SELECT id FROM events WHERE tenant_id = 42 OR status = 'active';
SELECT id FROM events WHERE tenant_id = 42 AND status = 'active';
```

With selective keys, look for a Bitmap Heap Scan above BitmapOr or
BitmapAnd and the contributing Bitmap Index Scan nodes. The planner
compares sequential and single-index alternatives. It charges the entire
index traversal and set construction before the first row. Small LIMITs
can favor an early result from another path. A bitmap visits heap blocks
in ascending order and provides no SQL ordering.

The planner considers at most eight probes and visits at most 24 Boolean
expression nodes. It can use either necessary restriction of an AND.
Every OR arm must have a complete candidate source. For example, an
indexed `a = 1 OR b = 2` can combine two B-trees. Adding `OR c = 3`
without an index on c rules out that union. A separate indexed conjunct
can still narrow the scan. Use single-key plain indexes. Supported inputs
include B-tree equality and ranges, JSONB and trigram GIN searches and
BRIN min/max ranges. TimeZone-dependent comparisons stay out of completed
bitmaps because the setting can change between fetches.

### Candidate sets and memory

[exec_tidbitmap.lisp](backend/executor/exec_tidbitmap.lisp) owns the
following operations. All inputs to one combination must share one
`tbm-owner`. Each partition gets a separate owner.

* `tbm-create` reserves aligned arrays for a fixed heap extent. A bit per
  block records membership. A block can have an exact set of one-based
  offsets and a recheck flag. Where a bitset for every block would be
  too large, a one- or two-byte slot per block can retain a single
  offset. One-byte slots cover offsets 1 through 127. Larger offsets
  and a second distinct offset use a bitset if possible.
* `tbm-add-tid` merges duplicate offsets. With a tight budget, exact
  bitsets use direct mapping. A displaced block retains its membership
  bit and becomes lossy. A native line pointer above PostgreSQL's
  291-tuple limit also makes its page lossy. `tbm-add-page` admits a
  whole page.
* `tbm-combine` updates its left input. OR keeps any uncertainty. AND
  can retain the known offsets against a lossy input and marks them
  for recheck. An exact empty intersection drops the block.
* `tbm-next-page` returns the next block, an exact slot or NIL, and the
  recheck flag. `tbm-next-offset` walks an exact slot. Both starts are
  inclusive. `tbm-close` drops references to all storage and the owner.

[exec_bitmap_scan.lisp](backend/executor/exec_bitmap_scan.lisp) collects
B-tree pairs under the ordinary cursor lease, GIN TIDs with recheck,
and half-open BRIN intervals as whole pages. It completes the build
before delivering any tuples. The budget for one build is `work_mem`.
Reserve the largest GIN posting workspace first. Only one collector
runs at a time. Divide the balance among materialized inputs. A right
index arm of OR writes directly into the left set. If even the page
directory does not fit, a nonempty set can become ALL_PAGES. A GIN
scan that cannot fit skips opening postings and admits the entire
heap. No bitmap spills. This policy bounds candidate storage differently
from PostgreSQL's chunk allocator. Fixed scan objects, traversal stacks,
executor rows and the buffer cache have separate lifetimes.

A sparse map can have exact capacity for every block without
allocating every bitset at startup. The executor estimates the largest
input before intersection. It takes the larger estimate for AND and
adds the estimates for OR. When a compact directory and
initial bitsets together cost less than the full array, a map can
start with twice that estimate, rounded to at least one page. An
underestimate can force growth. It cannot change the candidate set.

The directory maps each heap block to a one-based slot number. Zero
means unassigned. A block keeps its number after removal. Reusing the
number clears the offsets before any TID is added. If the estimate is
too small, the array grows once to the full heap extent. Look up the
array after claiming a slot because growth can replace the vector.
Both arrays and the directory must fit together in the map's original
share. Use the direct mapping when that reserve would cost an exact
slot. The memory counter includes the entire reservation.

The [admission rules](LOCKING.md#bitmap-scans) protect the snapshot
through suspension. Every candidate goes through heap visibility and
the complete SQL filter, including exact TIDs and integer COUNT
reductions. There is no bitmap visibility-map shortcut or parallel scan.

### Instrumentation

`EXPLAIN ANALYZE` reports exact and lossy heap blocks actually read.
`Native Rechecked Rows` counts visible candidates passed up for the full
filter, including rejected rows. `Native Bitmap Bytes` is the maximum
charge for a build across loops, including array headers, padding and
the GIN workspace reservation. It can exceed live bytes if an input
finishes early. `Native All Pages` records a full-heap fallback. Each
index member reports its access method and input TIDs or BRIN blocks
processed, before deduplication. Use the heap node's startup time to
measure construction plus the search for the first visible candidate.
See [measurements](BENCHMARKING.md#native-bitmap-scans).

### Differential and concurrency checks

[t/bitmap.py](t/bitmap.py) uses the 53 and 59 periods and wide row from
PostgreSQL's bitmapops regression. It checks row multiplicities against
the C server and an unindexed copy. It also exercises NULLs, repeated
arms, unsupported disjunctions, range bounds, residual expressions,
reordered partition leaves, prepared plan invalidation and live GUC
changes. A forced 2,816-byte allowance forces mixed pages for both
union and intersection. Zero bytes forces ALL_PAGES. A 14-key
GIN arm fits beside its map at 120,000 bytes. It opens no postings at
64 KiB, even after Bind accepted the search at 4 MiB.

A suspended portal runs the DELETE and VACUUM schedules from
`index-only-bitmapscan.spec` and verifies 148 reused index TIDs on
refill. DROP, TRUNCATE and rewrite wait for admission. Cancellation
during collection and after acquiring a heap page checks the actual
lease owners, source cursors, page handle and candidate arrays. A
SIGKILL with a live scan followed by two restarts verifies committed
rows. This is process-crash evidence on a RAM disk.

Rove exercises both execution routes, exact singleton promotion,
boundary offsets, owner mismatches and actual SBCL allocation sizes.
The algebra check enumerates 204,800 combinations of two six-bit sets,
budgets and operators. The generated property also passed 1,024 trials
per seed with 2601, 4247400950616208830 and 3060452104231564083.
Input coverage and rejection counts were unmeasured.

Tree `122f475bb17` passed strict compilation, 2,858 Rove tests, 1,180
checks in 163 legacy cases and 98 bitmap, 197 trigram and 254 GIN/BRIN
paired SQL statements. The five correctness jobs took 283.2 s elapsed
and 491.4 s summed. The unit job overlapped the sequential strict build
and SQL suites. Production load, test load and execution took 69.4,
175.4 and 35.7 s. A separate disjoint-singleton assertion passed in
the focused suite. Test compilation dominated this run. Reuse its
qualified cache on unchanged trees before adding more processes.

The [sparse bitmap follow-up](BENCHMARKING.md#sparse-exact-bitmaps)
put a direct OR on both sides of an AND. Both maps grew through real
B-tree scans. The resulting exact TIDs matched a heap scan. Union with
a disjoint intersection preserved all 931 matches in both operand
orders. The tests also check array sizes while both vectors exist, a
budget one byte below the reserve and reinsertion with a new offset.
An extra 655,360 combinations checked all eight-bit input sets and
both operators across five layouts. A separate storage check covered
784 maps, 228 growths and 966,372 retained page entries. The extended
cl-spec property passed another 1,024 trials per seed with 2601,
4247400950616208830, 3060452104231564083 and 26065. Input coverage
and rejection counts were unmeasured.

Tree `9d5698a51c6` passed two strict builds, 2,893 Rove tests
and 1,180 checks in 163 legacy cases. All 1,142 paired SQL statements
matched C across bitmap, covering, trigram, GIN and BRIN, and composite
range tests. The recovery runs passed all 14 covering and 36 GIN and
BRIN process-crash schedules, physical replay and logical replication.
The eleven build and correctness batches took 122.8 s elapsed and
276.5 s summed with up to four concurrent Lisp processes. Production
load, test load and execution took 36.2, 50.1 and 34.6 s.

## P27 Index-only scans

```sql
CREATE TABLE events (tenant_id int, id bigint, status text, pad text);
INSERT INTO events
  SELECT i % 173, i, 'open', 'A sample payload that stays in the heap'
  FROM generate_series(1, 20000) AS s(i);
CREATE INDEX events_tenant_cover ON events (tenant_id) INCLUDE (id, status);
VACUUM ANALYZE events;
EXPLAIN (ANALYZE, FORMAT JSON)
  SELECT id, status FROM events WHERE tenant_id = 42;
UPDATE events SET status = 'closed' WHERE id = 42;
EXPLAIN (ANALYZE, FORMAT JSON)
  SELECT id, status FROM events WHERE tenant_id = 42;
```

Look for `Index Only Scan` and zero `Heap Fetches` after VACUUM. Both
queries returned the same 116 rows as C, with the change to row 42 in
the second result. The update clears visibility bits. The second scan
made two heap fetches, one for each version, and returned the other 115
rows directly from the index. A later VACUUM can certify the pages again.
Use `SET LOCAL enable_indexonlyscan = off` inside a transaction to compare
ordinary plans. See the [measurements](BENCHMARKING.md#native-index-only-scans)
for coverage sweeps, read cost and the cost of storing extra values.

### Keys and return values

Ordinary and concurrent B-tree indexes, table-level PRIMARY KEY and UNIQUE
constraints, and ALTER TABLE USING INDEX preserve INCLUDE. Included entries
must be plain columns. They count toward the 32-attribute limit. A repeated
attribute occupies a separate index position. The catalog records key and
included positions in order in `pg_index.indkey` and exposes each through
`pg_attribute`. `indnatts` counts both groups and `indnkeyatts` counts only
the first. Internally `pg-index-columns` remains the key list.
`pg-index-include-columns` supplies the extra attributes for storage,
dependencies, deparsing and logical schema replication.

Only keys determine comparisons, scan bounds, order, conflicts and
replica identity. A change to an included value still creates a new leaf
entry for the new heap TID. A statement that waits across concurrent index
creation must supply values for any live definition that can become ready.
Catalog restore checks the stored format. Start with a new data directory.

| Format | Leaf contents | Return rule |
| --- | --- | --- |
| `:key-v1` | Lossless comparison bytes and a single TID or posting | Decode tagged fixed components, UUID or escaped text, name and bytea. |
| `:tuple-v1` | Comparison key, one TID and a typed image | Read INCLUDE values and any representation missing from the key. |
| No return format | Ordinary index representation | Visit the heap. |

[btreturn.lisp](backend/access/btree/btreturn.lisp) decodes a live
cursor into heap column order. Returned values can outlive the private leaf page.
The scratch row itself is reusable only by synchronous consumers. The
decoder never assigns an invented heap TOAST origin. It checks lengths,
the format tag, column count and supported key tags. Fixed fields and one
trailing inline text, varchar, bytea or numeric datum can use precomputed
offsets. NULLs and compressed values use ordinary heap deformation.

The image supports fixed-width attributes plus text, varchar, bytea and
numeric. A numeric key stores ordered digits and its own display scale.
Equal keys can return `2.0` and `2.000` separately. Included numerics keep
their full typed representation. Other normalized keys retain the value
needed for output, including the sign of floating-point zero.
The codec uses the heap attribute layout with the first 16 bytes omitted.
The tag occupies the two bytes immediately before the attribute count.
Offsets still refer to the original alignment origin. There is no heap
transaction header to read.

The leaf length word reserves bits 15, 14 and 13 for a segmented key,
posting or typed image respectively. A posting cannot carry a per-TID
image. Internal downlinks carry only the comparison key. Splits, bulk
builds, bounded sort runs, compaction and VACUUM preserve the image with
its TID. External values are materialized and eligible datums can use
inline compression. The leaf never stores an external heap pointer.
The native key, TID and image must fit a 2,704-byte item on an 8 KiB page.
Oversized entries fail with SQLSTATE 54000 on build or write. Wide numeric
keys also check the PostgreSQL size of the original attributes. Unsupported
covering types fail with 0A000.

A detached nonunique build can merge checksummed sort runs when all
comparison keys have the same encoded width of at most 24 bytes and
no compressed segments. Return images can vary in length. The build
reserves 64 KiB for output and metadata, allows 128 KiB per input and
merges at most 32 runs. A finite temporary file quota disables this
choice to preserve space for WAL scratch files.
If the limits are exceeded, the build switches to ordinary insertion
before publishing any pages. A merge error aborts the build.

### Eligibility and instrumentation

The planner requires a usable plain B-tree on the primary and a positive
all-visible estimate. It checks every input including residual filters,
sort keys and aggregate arguments. A single-table query can use equality,
range, ordered and full-index paths. Expression and partial indexes can
store included values but cannot supply this scan. Joins, partition
append, windows, sublinks, set-returning functions, DISTINCT ON,
system columns and unknown requirements retain heap access. GIN, BRIN,
bitmap scans and standby execution always visit the heap.

The last VACUUM or ANALYZE estimate divided by the current heap size
discounts expected heap accesses. The cost still includes leaf pages
and tuple work. The executor checks the current visibility map under
the [snapshot and lease rules](LOCKING.md#index-only-visibility). Both
push and pull execution require a live descent. On a miss, the heap
must prove that the tuple is visible. The same leased leaf can still
supply the value, as in PostgreSQL's `tableam_index_fill_ios_slot`.
A parked cursor loses this privilege for any detached TIDs. A terminal
projection of included columns can skip key decoding only after admission
has proved that the scan enforces every filter. A scalar aggregate can
use the same proof to omit unused values.

EXPLAIN ANALYZE JSON reports the following work per scan. Plain
EXPLAIN omits these runtime counts.

| Field | Count |
| --- | --- |
| Heap Fetches | Candidate TIDs that require heap visibility checks, including invisible versions. |
| Native Heap Page Reads | Heap page acquisitions. Multiple TIDs can share one acquisition. |
| Native VM Page Reads | Visibility page acquisitions, including an unsuccessful lookup. |
| Native Index Returns | Candidates returned with no heap fetch after a successful VM test. |

Page acquisitions include cache hits. A residual predicate can remove
a row after these counts advance. The benchmark separately counts
distinct heap blocks and every actual leaf decode on the plain SELECT.

### Verification

* [The paired corpus](t/index_only.py) adapts PostgreSQL's
  [INCLUDE](../test/regress/sql/index_including.sql) and
  [index](../test/regress/sql/create_index.sql) cases. It compares
  NULLs, repeated attributes, numeric scale, negative zero, escaped
  bytea, compression, size failures, unique conflicts, rollback, splits,
  partition rewrites and concurrent builds. COPY checks cover split
  protocol frames, the 1,000-row and 65,535-byte flush boundaries,
  failure order and cleanup.
* The same named statement runs with its original index, after DROP,
  with an incomplete replacement and with reordered covering columns.
  Only the two complete definitions avoid all heap visits. The
  [concurrent DDL schedule](t/concurrent-index-ddl.py) makes an UPDATE
  wait across readiness of a new index on an external value.
* [Ordered range tests](t/btree-range.py) check forward and backward
  scans on the same data with index-only scans enabled and disabled.
  Both bounds and NULL placement survive restart. The independent heap
  control needs a non-indexed column because even an unbounded scan can
  use a covering index. The [DROP schedule](t/unique-index-concurrency.sh)
  closes the EXPLAIN connection, then observes the dropper waiting on
  the actual SELECT transaction for each scan type.
* A suspended portal fetches one row across concurrent writes and
  VACUUM. The test observes physical slot reuse in the native heap and
  compares the complete result with C. A second schedule keeps an old
  snapshot. [Lease tests](t/index_only_recovery.py) hold a VM page
  through a concurrent DELETE, queue a B-tree writer and cancel a
  reader blocking VACUUM. They check release of the pin, snapshot and
  lease. The spill test compares 4,513 values after restart.
* [A spilled cursor](t/index-scan-parking.sh) and a
  [pair of nested scans](t/executor-parking.sh) resume after replay,
  promotion and further page splits. Only the intentional pause can
  capture resources. The standby may also park a reader during output
  or while sending the observer's replay position. Keep autovacuum off
  on the large fixture tables so this schedule contains only row changes.
  A catalog update from maintenance must wait for parked snapshots.
* Fourteen process-crash cuts cover the private build, page and catalog
  publication, VM clear, leaf mutation, commit flush, VACUUM cleanup,
  VM set, rewrite and checkpoint. Each cut checks two restarts, including
  the expected VM state where the index survives. These are RAM-disk
  process failures. They do not simulate loss of power to storage.
* Physical backup and interrupted redo test both directions of the VM
  transition. Standbys use the heap until promotion. Logical copy
  checks key-only identity with different included values, NULL,
  unchanged external data, UPDATE, DELETE and streamed DROP and CREATE
  followed by restart.

The final build passed 2,891 Rove tests and 1,180 checks in 163 legacy
cases. The paired SQL runs matched PostgreSQL on 449 covering statements,
144 B-tree range queries, 98 bitmap statements, 197 trigram statements
and 254 GIN and BRIN statements. The portal test observed 147 reused
heap slots. All 14 covering crash cases and 36 GIN and BRIN schedules
passed two restarts. The separate concurrent index suites passed SQL,
crash, physical and logical replication checks.

Six cl-spec properties passed 4,384 trials with seed 27559. They cover
owned return values, compression size, numeric prefix and full-key order,
required scan inputs and COPY framing. The runner did not measure
input coverage or rejection counts. A separate exhaustive check covered
1,728 combinations of projection, filter, order and available columns.

One protocol difference remains outside normal COPY input. On a short
malformed line immediately followed by CopyFail, PostgreSQL's SIMD reader
can request another frame early and report cancellation (57014) first.
The native parser follows scalar error order. It reports an already
known format or conversion error (22P04 or 22P02) without waiting for
vector padding. Incomplete input still waits for the next frame.

## P24 BRIN min/max

```sql
CREATE TABLE arrivals (id bigint, created_at timestamp);
INSERT INTO arrivals
SELECT i, timestamp '2026-09-17' + i * interval '1 minute'
FROM generate_series(0,99999) AS s(i);
CREATE INDEX arrivals_by_time ON arrivals
  USING brin (created_at) WITH (pages_per_range = 64);
ANALYZE arrivals;
SELECT count(*) FROM arrivals
WHERE created_at >= '2026-11-25'::timestamp;
SELECT brin_summarize_new_values('arrivals_by_time');
SELECT brin_desummarize_range('arrivals_by_time', 64);
SELECT brin_summarize_range('arrivals_by_time', 64);
```

An ordinary BRIN index takes one plain column of type `int2`, `int4`,
`int8`, `date`, `timestamp` or `timestamptz`. Each defaults to its
`<type>_minmax_ops` class, which can also be named explicitly. A range
groups 128 heap pages by default. `pages_per_range` accepts 1 through
131072. Smaller ranges permit finer pruning and can enlarge the map.
BRIN has no ordering, uniqueness, concurrent builds, partial or expression
indexes, bloom, minmax-multi or `autosummarize` in this release.

The planner uses comparisons with constants (`<`, `<=`, `=`, `>=`, `>`)
and `IS NULL` or `IS NOT NULL` tests. It can combine multiple bounds
and reverse comparisons. Signed integers can use different widths.
Temporal pruning requires matching types, avoiding implicit time zone
conversions in the index. ANALYZE provides correlation. The cost estimate
uses its absolute value and rounds the selectivity up to whole ranges.
A random heap may need every block, even for an equality test.

### Block ranges and maintenance

The metapage and map pages share one checksummed main fork. The page
header identifies the native format, opclass, width and block. Each
map page holds 339 fixed 24-byte slots, so a range number locates both
the slot and its summary directly. Flags distinguish empty, all-NULL
and mixed ranges. Signed extrema preserve infinities. A missing slot,
an unallocated map page or a BUILDING slot cannot rule out a match.

The index supplies half-open intervals of heap blocks. Both execution
paths apply snapshot visibility and the original predicate, including
for scalar reductions. The cursor buffers at most 256 intervals and
retains a single map page per lease. A resumed cursor starts at the
exclusive end of the last buffered interval. A new lease rereads the
map. Read-ahead stops at the interval boundary. A bitmap executor can
consume these page candidates without inventing heap tuple identifiers.

INSERT and UPDATE widen existing summaries and BUILDING slots under the
index writer lease before the new heap versions become visible. The same
transaction commits the heap and index changes, which can use separate
page batches. An aborted extreme can widen the next scan. Deleting a
value never narrows the bounds.

Summarization installs BUILDING slots under the writer lease, rechecks
the heap extent, scans versions retained at the removal horizon and
merges any intervening writer changes under the lease. A cancellation
can leave BUILDING slots for a later retry. The range remains scannable
throughout.

The SQL maintenance functions take an index name as `regclass`. Use a
physical leaf index for partitioned tables. The second argument is a
**heap block number**, starting at zero. Desummarization invalidates
the containing range and returns `void`. Both summarize functions return
the number of newly covered ranges. `brin_summarize_range` also accepts
4294967295 to mean all ranges. Desummarization rejects that reserved
block number. Explicit summarization includes a partial tail.
VACUUM and autovacuum fill only complete missing ranges,
even if there are no dead tuples. On an existing physical index these
operations are maintenance effects and can survive transaction rollback.
TRUNCATE and rewrites replace the map along with its heap generation.

### Qualification and handoff

The combined run on `314703c53c3` passed strict compilation, 2,820 Rove
tests, 1,180 checks in 163 legacy cases and 254 paired SQL statements.
The min/max property checks 1,024 generated cases for false exclusions.
The catalog comparison covers 90 operator entries and 24 support entries.
The suite covers all six types, range boundaries, NULLs, reordered
partitions, row movement, temporal infinities and old snapshots.
With B-tree, GIN and BRIN on the same table, VACUUM removed exactly
150 obsolete postings before key reuse.

A suspended BRIN portal fetched 600 rows one at a time across map pages
while VACUUM ran and DROP waited. Another test paused publication after
scanning the heap, then raced INSERT, UPDATE, NULLs, cancellation and
VACUUM. Thirteen BRIN crash cuts cover build publication, widening,
map replacement, placeholders, summary publication and WAL flush. A
fourteenth case commits a writer into a BUILDING range before crashing.
These and all eleven GIN cuts passed two restarts each on a RAM disk.
Both methods passed physical backup with interrupted replay and logical
replication with initial copy and streamed DDL. Separate shutdown tests
stopped autovacuum waiting for a writer lease on each of the three
methods and verified the restarted database.

The five main batches took 143.0 s elapsed and 256.6 s summed, with
seven Lisp processes observed at peak including overlapping checks.
Strict compilation took 33.0 s, the unit suite 109.8 s, paired SQL
23.7 s, recovery 65.4 s and replication 24.8 s. The formatter and
syntax checks (41.9 s), example SQL and an independent 434-query
comparison (13.2 s combined) overlapped that run. The 13 workloads
ran separately in 437.3 s on one CPU.
See [measurements](BENCHMARKING.md#native-brin-minmax)
and [test scheduling](BENCHMARKING.md#gin-and-brin-verification-time).
