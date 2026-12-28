# Native GIN and BRIN indexes

Both methods use ordinary index creation, catalog and logical-schema
replay, relation lifetime registration and the native page WAL. A partitioned
index has storage on the leaves. An access path can return a superset of
the result. The executor checks visibility and the original predicate on
each heap tuple. Neither method supplies ORDER BY, uniqueness or index-only
retrieval. The physical formats are specific to pg-lisp.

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
workspace. The unit suite uses its own build
cache. Keep a warm development image for focused checks between full runs.
See [workload measurements](BENCHMARKING.md#native-jsonb-gin).
