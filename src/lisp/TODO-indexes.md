# Native GIN and BRIN indexes

Both methods use ordinary index creation, catalog and logical-schema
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
  stable entry root. Each token has a sorted list of up to 32 six-byte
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
