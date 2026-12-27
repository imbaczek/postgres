# Native RANGE partitioning

[P17](#p17-range-partitioning) covers table structure, routing, queries and recovery.
[P18](#p18-partition-maintenance) uses those operations for maintenance policies.
The native catalog format changed. Initialize a fresh cluster, take a new
base backup and seed standbys from that backup using the same build.
Earlier catalogs, backups and WAL are unsupported.

## P17 RANGE partitioning

### 1. Catalog, bounds and direct leaf writes

```sql
CREATE TABLE events (
    tenant_id bigint,
    occurred_at timestamptz NOT NULL,
    payload jsonb,
    PRIMARY KEY (tenant_id, occurred_at)
) PARTITION BY RANGE (occurred_at);

CREATE TABLE events_2026_11 PARTITION OF events
    FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-12-01 00:00:00+00');
```

The single key is a `bigint`, `timestamp` or `timestamptz` column. A lower
endpoint belongs to its partition and the upper endpoint does not. Gaps are
allowed. SQL NULL matches no range. `MINVALUE` and `MAXVALUE` lie outside
the data domain, including timestamp infinities and both bigint extremes.
Creation converts literal bounds once using the session's time zone, any
explicit literal cast, and the column's precision. General expressions,
multiple keys, DEFAULT, LIST, HASH and subpartitioning are outside this release.

The parent and its index definitions own catalog identities without physical
files. The parent OID is reserved for relation locking. Only leaves own heaps,
TOAST relations and B-trees. Every parent unique or primary key includes the
partition key. A leaf inherits columns, defaults and checks and has its own
constraint OIDs. A direct leaf write outside the interval raises `23514`.
An ON CONFLICT update that would move the row raises `0A000`.

The creator takes the parent relation gate before taking the write and catalog
locks. After a wait it looks up the same OID again, so a preceding commit can
change the applicable bounds. The transaction stages both ends of each link
and a replacement descriptor. A retained descriptor never changes in place.
The prepared database image and the catalog reader verify table and index
links in both directions. The normal catalog WAL record publishes them
together. Rolling back a savepoint first undoes rows, then removes private
forks created after that savepoint. Other transactions continue to see the
published descriptor until commit.

At this stage, `pg_class` identifies parents and leaves and `pg_inherits`
reports both table and index links. SQL display of `relpartbound` follows
in the catalog inspection work. Logical publication and replayable schema
export reject these hierarchies. The planner and executor below use the
same catalog descriptors.

The C references are `DefineRelation`, `transformPartitionBoundValue`,
`check_new_partition_bound`, `partition_range_datum_bsearch`,
`ExecFindPartition` and `ExecCrossPartitionUpdate`. The comparisons in
`t/partitioning.py` include cases from `create_table.sql`, `indexing.sql`
and `insert.sql`, plus concurrent creates, cancellation, rollback, cold
restart, and checks for unwanted files. Run the paired fixtures using an
installed C build from the same source revision.

```sh
python3 t/partitioning.py --postgres-bin "$PG_C_BINDIR"
taskset -c 6 python3 t/partition-performance.py --postgres-bin "$PG_C_BINDIR"
```

### Catalog and routing verification

On three fresh pairs per case, `t/partition-performance.py` creates a parent
with a primary key and a text payload, then indexed leaves in descending
order in one transaction. Each engine runs on one CPU. CPU time is the
foreground C backend or server threads for Lisp. Linux VmHWM is reset on
the owned process at readiness to omit startup. Medians in MiB for each
column can differ slightly from subtraction of the other medians.

| Key | Leaves | C CPU ms | Lisp CPU ms | C ready / peak / growth | Lisp ready / peak / growth | Lisp allocated MiB |
| --- | ---: | ---: | ---: | --- | --- | ---: |
| bigint | 8 | 7.37 | 4.49 | 14.72 / 19.47 / 4.72 | 151.89 / 152.22 / 0.33 | 2.00 |
| timestamp | 8 | 6.80 | 4.80 | 14.86 / 19.43 / 4.57 | 151.93 / 152.26 / 0.33 | 1.99 |
| timestamptz | 8 | 6.98 | 4.78 | 14.96 / 19.50 / 4.54 | 151.92 / 152.25 / 0.33 | 1.99 |
| bigint | 64 | 41.47 | 32.33 | 14.92 / 22.54 / 7.62 | 151.89 / 152.27 / 0.38 | 15.16 |
| timestamp | 64 | 40.99 | 29.33 | 14.91 / 22.57 / 7.66 | 151.89 / 152.29 / 0.38 | 15.18 |
| timestamptz | 64 | 41.30 | 32.41 | 14.94 / 22.68 / 7.72 | 151.91 / 152.29 / 0.39 | 15.18 |

Wall time was 2.60–4.62× C. The CPU and RSS growth results describe this
bounded transaction. They exclude startup and do not establish the cost
of long-running catalog churn. No sample recorded GC CPU.

The separate `t/partition-routing.lisp` lookup probe includes gaps and
values near the minimum bigint. With 8, 128 and 2,048 ranges, eight paired
measurements in reversed build order reduced median lookup CPU from 20.33,
51.86 and 93.45 ns to 6.16, 10.17 and 59.55 ns for small bigints. Both
timestamp types and the minimum-bigint holdout improved at all sizes.
Each measurement checked 1,048,576 probes and reported zero allocated bytes
inside the lookup loop. This measures the shared comparison and binary
search. End-to-end routing also pays for coercion, registration and writes.

The local qualification archive `pg-lisp-p17-catalog.32TwHEkG` contains
the raw measurements, test logs, timings, checksums and runtime identity.
Process restart and crash tests used a private noswap tmpfs.

### 2. Parent scans and pruning

A parent scan keeps one logical source for column binding, joins, view
expansion and output metadata. The executor opens a separate sequential
scan for each selected leaf in bound order. `ONLY events` sees an empty
relation. `EXPLAIN` lists the scans below Append and reports
`Subplans Removed` in text and JSON. An explicit ONLY has no pruning count.

```sql
EXPLAIN (COSTS OFF) SELECT payload FROM events
    WHERE occurred_at >= '2026-11-03 00:00:00+00'
      AND occurred_at < '2026-11-04 00:00:00+00';
SET enable_partition_pruning = off;
-- Use the same query to compare the rows and all leaf scans.
RESET enable_partition_pruning;
```

On a single source, ordered comparisons against a resolved constant or
a bound parameter use the same search as routing. Each Bind computes a
fresh selection. AND intersects eligible sets and OR takes their union.
An unsupported arm keeps all children, as do joins whose null-extended
rows might change the result. The ordinary filter checks every candidate
row. The test corpus includes gaps, infinities, outer joins, NULLs, a
reused Parse, views, nested SQL functions and toasted fields.

[Partition reader admission](LOCKING.md#partition-reader-admission)
covers the parent even when no leaf qualifies. A concurrent change can
force replanning before the first grant. A suspended portal retains its
leaf set and snapshot. The C references include `expand_inherited_rtentry`,
`match_clause_to_partition_key`, `inline_function`, `DoCopyTo` and
the cases in `partition_prune.sql`.

```sh
taskset -c 6 python3 t/partition-performance.py --postgres-bin "$PG_C_BINDIR" \
    --rows 65536 --counts 8 64 256 --queries 24 --samples 3
```

### Scan verification

Each of three fresh pairs per case loaded 65,536 rows on one CPU in
descending leaf order. The query counted a fixed 128-row window with
pruning on and off, then counted all rows without a filter. The time
zone case used a 127-byte payload, the others eight bytes. Each phase
ran 24 timed queries. RSS growth is cumulative since ready, including
fixture loading and earlier phases. Columns report independent medians.

Across 27 cases at 8, 64 and 256 leaves, query CPU was 0.74–2.24× C,
wall time 0.75–1.69× and RSS growth 0.55–1.76×. Timed GC cost reached
10.76 ms in one phase. These are the results at 256 leaves, with CPU
in milliseconds per query and RSS in MiB.

| Key | Leaves | Scan | C CPU | Lisp CPU | CPU ratio | Wall ratio | C ready / peak / growth | Lisp ready / peak / growth | Lisp KiB/query |
| --- | ---: | --- | ---: | ---: | ---: | ---: | --- | --- | ---: |
| bigint | 256 | pruned | 0.083 | 0.161 | 1.93 | 1.32 | 14.97 / 36.65 / 21.71 | 152.11 / 168.35 / 16.28 | 22.6 |
| bigint | 256 | unpruned | 4.264 | 3.427 | 0.80 | 0.81 | 14.97 / 43.96 / 28.98 | 152.11 / 168.38 / 16.31 | 568.5 |
| bigint | 256 | all | 3.356 | 2.711 | 0.81 | 0.81 | 14.97 / 43.96 / 28.98 | 152.11 / 181.95 / 29.80 | 1190.1 |
| timestamp | 256 | pruned | 0.080 | 0.179 | 2.23 | 1.36 | 14.97 / 36.71 / 21.74 | 152.04 / 167.88 / 15.79 | 21.3 |
| timestamp | 256 | unpruned | 4.259 | 3.169 | 0.74 | 0.75 | 14.97 / 44.15 / 29.24 | 152.04 / 168.30 / 16.21 | 569.8 |
| timestamp | 256 | all | 3.575 | 2.645 | 0.74 | 0.75 | 14.97 / 44.15 / 29.24 | 152.04 / 180.93 / 28.89 | 1189.2 |
| timestamptz | 256 | pruned | 0.083 | 0.185 | 2.24 | 1.51 | 14.99 / 44.70 / 29.79 | 152.05 / 170.94 / 18.86 | 23.9 |
| timestamptz | 256 | unpruned | 5.239 | 4.140 | 0.79 | 0.80 | 14.99 / 52.28 / 37.37 | 152.05 / 187.45 / 35.37 | 570.0 |
| timestamptz | 256 | all | 4.065 | 3.665 | 0.90 | 0.90 | 14.99 / 52.28 / 37.37 | 152.05 / 208.04 / 55.98 | 1186.9 |

A separate JSON EXPLAIN ANALYZE counted leaf scans and their own page
accesses. Pruning opened one leaf at 256 partitions, touching two pages
for the short payloads and six for the longer one. Disabling pruning
opened 256 leaves and touched 512 or 1,536 pages on both engines. For
timestamp the pruned plan took 0.091 ms to plan and 0.086 ms to execute
in Lisp, versus 0.043 and 0.021 ms in C. The instrumented path visits
individual rows for its counters and bypasses the fast COUNT path.
Instrumented execution took 2.18–8.54× C across this matrix.

The local archive `pg-lisp-p17-scans.c72kEfby` includes the full matrix,
the separate planning and execution samples, paired results, timings,
revision and runtime identity. Tests and measurements ran on noswap tmpfs.

### 3. Parent writes and row movement

```sql
CREATE TABLE events_2026_12 PARTITION OF events
    FOR VALUES FROM ('2026-12-01 00:00:00+00') TO ('2027-01-01 00:00:00+00');
INSERT INTO events VALUES (1, '2026-11-30 23:00:00+00', '{}');
UPDATE events SET occurred_at = '2026-12-01 00:00:00+00'
    WHERE tenant_id = 1
    RETURNING old.tableoid::regclass, new.tableoid::regclass;
```

INSERT, INSERT SELECT and COPY FROM use the parent's defaults and coerce
the row before routing. Missing ranges, including NULL, raise `23514`.
An explicit ON CONFLICT target resolves to the corresponding child index.
DO NOTHING without a target checks local unique indexes too. The executor
checks the destination's constraints, writes its heap and TOAST values and
updates its indexes. Consecutive simple rows for the same leaf can share
one insertion batch. Rows with observable expressions use the scalar path.

UPDATE and DELETE scan each selected source heap once. A joined write
reuses its source across the leaves. Both `ONLY` forms affect zero rows on
the parent. A move claims the old tuple before checking the destination.
It deletes the old version and inserts the new version in the same
transaction. The new leaf can reuse the same block and offset. The
executor keeps tuple identities, TOAST pointers and uniqueness checks
local to their heap. RETURNING emits one row and the UPDATE tag counts
the move once. `tableoid` identifies the physical leaf on either side.

A waiter that finds a committed move gets `40001`. A waiter that finds a
normal same-leaf update at READ COMMITTED checks the replacement against
the filter and recomputes its assignments. It can skip the row or route
to a different destination. A rolled-back move leaves its original row
usable. See [partition writer admission](LOCKING.md#partition-writer-admission).

The C references include `ExecCrossPartitionUpdate`, `ExecFindPartition`,
`ExecInitPartitionInfo`, `CopyFrom`, `heap_delete` and
`heapam_tuple_lock`. The paired cases in `t/partition-dml.py` cover
`insert.sql`, `update.sql`, `returning.sql`, `copy.sql`,
`partition-key-update-1.spec`, `partition-key-update-2.spec` and
`insert-conflict-do-update-4.spec`. They compare row values, tags,
SQLSTATEs and outcomes after the expected lock wait becomes visible.
They also probe all 8,192 destination index entries after a shuffled
move and check suspended portals, nested writers and stable SQL wrappers.

```sh
python3 t/partition-dml.py --postgres-bin "$PG_C_BINDIR"
for layout in heap indexed
do
    taskset -c 6 python3 t/partition-performance.py --postgres-bin "$PG_C_BINDIR" \
        --writes "$layout" --rows 65536 --counts 8 64 256 --samples 3
done
```

### Write verification

Three fresh pairs per case loaded 65,536 rows on one CPU. Each pair
timed a routed INSERT SELECT, a payload update, a key update reversing
the row distribution across leaves, and an unqualified DELETE. Each
phase checked the result before continuing. The bigint case used an int4
payload, timestamp used int8 and timestamptz used a 127-byte ASCII varchar.
The indexed runs added a primary key. RSS growth includes setup and all
preceding phases since each server reported ready. Columns show independent
medians.

At 8, 64 and 256 leaves the 36 heap cases took 1.06–3.00× C CPU and
0.44–2.47× C RSS growth. The 36 indexed cases took 1.32–3.46× C CPU and
0.82–2.33× C RSS growth. Two exceeded the CPU target. The wide indexed
moves at 64 and 256 leaves took 3.13× and 3.46× C CPU and 3.11× and
3.09× C wall time. The table shows row moves in milliseconds of CPU
and MiB of RSS and allocation.

| Layout | Key | Leaves | C CPU | Lisp CPU | CPU ratio | C ready / peak / growth | Lisp ready / peak / growth | Lisp allocation |
| --- | --- | ---: | ---: | ---: | ---: | --- | --- | ---: |
| heap | bigint | 256 | 51.54 | 81.34 | 1.58 | 14.92 / 54.75 / 39.82 | 152.06 / 198.20 / 46.13 | 34.86 |
| heap | timestamp | 256 | 51.44 | 81.91 | 1.59 | 14.89 / 55.07 / 40.17 | 152.00 / 199.84 / 47.83 | 30.80 |
| heap | timestamptz | 8 | 59.02 | 163.88 | 2.78 | 14.96 / 68.93 / 54.09 | 152.05 / 246.89 / 94.80 | 41.23 |
| heap | timestamptz | 64 | 65.09 | 169.79 | 2.61 | 14.93 / 73.84 / 58.85 | 152.13 / 244.52 / 92.38 | 44.07 |
| heap | timestamptz | 256 | 66.35 | 189.47 | 2.86 | 14.92 / 91.00 / 76.16 | 152.13 / 237.62 / 85.49 | 48.27 |
| indexed | bigint | 256 | 91.54 | 242.72 | 2.65 | 14.86 / 68.35 / 53.49 | 152.07 / 232.83 / 80.64 | 98.65 |
| indexed | timestamp | 256 | 89.46 | 246.07 | 2.75 | 14.96 / 68.65 / 53.73 | 152.06 / 231.47 / 79.41 | 95.67 |
| indexed | timestamptz | 8 | 108.80 | 322.66 | 2.97 | 14.95 / 76.12 / 61.17 | 152.11 / 249.56 / 97.68 | 113.84 |
| indexed | timestamptz | 64 | 102.59 | 321.19 | 3.13 | 14.88 / 82.14 / 67.20 | 152.07 / 247.89 / 95.84 | 111.38 |
| indexed | timestamptz | 256 | 104.64 | 361.59 | 3.46 | 14.97 / 103.21 / 88.27 | 152.07 / 261.71 / 109.58 | 127.32 |

Batching preserves input order on failures. A grouped index probe can
reuse insertion slots while the leaf stays intact. If a split is needed,
the first remaining key descends from the current root and the following
keys get fresh leaf hints. In a two-sample trial this brought the 256-leaf
wide move from 159.90 to 127.32 MiB allocated. A separate heap change
reused visibility decisions and scan buffers, cutting the eight-leaf
wide DELETE from 28.20 to 9.26 MiB.

The local archive `pg-lisp-p17-dml.sEmziolf` contains both matrices,
individual samples, profiles, paired outcomes, timings, checksums and
runtime identity. Tests and measurements ran on noswap tmpfs.

#### Write matrix after P18 qualification

The repeat at `d72a625f69b` met the 3× C target in **71 of 72 CPU cases
and all 72 RSS growth cases**. The only CPU miss was the indexed move
across 256 leaves with a timestamptz key and 127-byte ASCII payload.
It took **3.24× C CPU** and 1.16× C RSS growth. The same move at 64 leaves
took 2.73× C CPU. Across the matrix, heap CPU ranged from 1.39× to 2.88× C,
indexed CPU from 1.32× to 3.24× C and RSS growth from 0.55× to 2.33× C.

The workload and sample count match the earlier matrix. CPU ratios are
medians of paired ratios. Durations in milliseconds and memory in MiB
are independent medians. RSS growth uses each process's own ready value.

| Layout | Key | Leaves | C CPU | Lisp CPU | CPU ratio | C ready / peak / growth | Lisp ready / peak / growth | Lisp allocation |
| --- | --- | ---: | ---: | ---: | ---: | --- | --- | ---: |
| heap | timestamptz | 256 | 61.03 | 153.36 | 2.48 | 13.94 / 90.40 / 76.22 | 153.21 / 240.92 / 87.70 | 49.35 |
| indexed | bigint | 256 | 89.10 | 218.60 | 2.49 | 13.99 / 67.54 / 53.52 | 153.27 / 230.12 / 76.65 | 87.78 |
| indexed | timestamp | 256 | 89.93 | 226.15 | 2.55 | 14.12 / 67.98 / 53.85 | 153.23 / 228.64 / 75.41 | 84.76 |
| indexed | timestamptz | 8 | 101.73 | 280.13 | 2.75 | 13.94 / 75.41 / 61.61 | 153.28 / 244.16 / 90.93 | 95.10 |
| indexed | timestamptz | 64 | 102.19 | 278.80 | 2.73 | 14.00 / 81.39 / 67.57 | 153.21 / 248.04 / 94.81 | 93.21 |
| indexed | timestamptz | 256 | 100.67 | 325.80 | 3.24 | 14.05 / 102.76 / 88.76 | 153.31 / 256.10 / 102.82 | 108.35 |

UPDATE reuses B-tree probe buffers within a statement. Large WAL page
maps track the highest visible block per relation and fork. Spilled pages
use positional I/O. The paired DML tests also roll back a shuffled move,
then repeat it with dirty pages forced to spill and verify the index.

#### Indexed row movement across 256 leaves

At `17f380be4b3`, all nine repeats of the indexed timestamptz move
finished below 3× C CPU. The median fell from **3.12× to 2.65× C**
in alternating runs against `e67a641e78d`. Both builds ran on the same core and
RAM disk, with identical SBCL and PostgreSQL C `0e073152f5f`. Each run
inserted 65,536 rows, updated the 127-byte payload, then moved the rows
to distinct odd keys in reverse order with `UPDATE events SET k=j`.
The table reports only the move, using the median conventions above.

| Build | C CPU ms | Lisp CPU ms | CPU ratio | Lisp GC ms | Lisp allocation MiB | C ready / peak / growth MiB | Lisp ready / peak / growth MiB |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- |
| Before | 100.70 | 313.90 | 3.12 | 19.76 | 108.33 | 13.99 / 102.77 / 88.77 | 152.18 / 256.66 / 104.48 |
| After | 101.56 | 268.94 | 2.65 | 17.82 | 94.68 | 13.98 / 102.58 / 88.52 | 152.11 / 257.13 / 105.01 |

The move used to fall back to individual B-tree inserts after a second
split. The writer now reroutes the unwritten suffix from the current root
with a budget of one additional batch of downlinks. A strict key order
proves batch distinctness. On the same leaf, each probe can check up to
three adjacent entries before falling back to binary search. Mixed batches
still use the duplicate hash table. A physical match still requires a
visibility check. The metapage has its own spill buffer, reused only while
the visible WAL reference and page identity match.

A separate instrumented move staged 512 splits on each build. Scalar
insertions fell from 6,656 to 768, binary lower-bound searches from
122,112 to 58,624, and spill-buffer fills from 15,714 to 10,260.

The five-sample sweep of `17f380be4b3` met the 3× C target in
**72 of 72 CPU cases and 72 of 72 RSS growth cases**. The indexed
move above measured 2.74× C in that sweep. CPU medians ranged from
1.34× to 2.99× C. RSS growth ranged from 0.612× to 2.475× C. The 2×
stretch goal held for 35 CPU cases and 64 RSS growth cases.

All nine combinations of key type and leaf count used 12.6% to 19.3%
less CPU for indexed moves. Allocation fell by 3.4 to 13.7 MiB.
The 256-leaf bigint move saved 38.8 ms. Its subsequent DELETE took
4.2 ms longer, including 3.7 ms of GC, and stayed at 1.93× C.

The eight-leaf heap DELETE with the wide payload was closest to the
limit. Its median was 2.987× C, with individual runs above 3×. A separate
seven-pair repeat measured 2.91× before and 2.93× after.

Additional runs used ascending blocks, shuffled keys within each block
and four times as many rows. All ten move medians stayed below 3× C.
Ascending runs used 13.7% to 18.8% less CPU. Shuffled moves ranged
from 3.4% faster to 1.6% slower. At 262,144 rows the bigint and
timestamptz moves used 18.7% and 14.3% less CPU respectively.

Two DELETE holdouts exceeded 3× C. In seven pairs, the DELETE after
the 256-leaf wide shuffled move rose from 2.65× to 3.44× C, including
13.05 ms more GC. CPU for all four statements together was
804.76 ms before and 801.43 ms after. At 262,144 rows the wide DELETE
took 3.92× C before and 3.93× after. These holdouts are outside the
72-case matrix.

The strict build, 2,788 Rove tests, 1,180 legacy checks, all 15
partition suites and WAL crash recovery passed. The index build race
also passed on both versions after `eef055b3b02` updated its test hook
to forward the pre-grant callback. The local archive
`pg-lisp-indexed-move.mvLN1TYB` contains the matrix, individual samples,
profiles, commands and timings. All crash tests here used noswap tmpfs.

### 4. Attachment, detachment and indexes

```sql
CREATE TABLE jan (occurred_at timestamptz NOT NULL, payload jsonb, tenant_id bigint NOT NULL);
CREATE UNIQUE INDEX jan_key ON jan (tenant_id, occurred_at);
ALTER TABLE jan ADD CONSTRAINT jan_pkey PRIMARY KEY USING INDEX jan_key;
ALTER TABLE events ATTACH PARTITION jan
    FOR VALUES FROM ('2027-01-01 00:00:00+00') TO ('2027-02-01 00:00:00+00');
ALTER TABLE events DETACH PARTITION jan;
```

ATTACH checks live columns by name, type, modifier and collation. The
child must supply required NOT NULL constraints and matching named
CHECK constraints. Its defaults and storage settings remain local.
An attached heap can have a different column order or dropped columns.
The descriptor records the mapping so scans, writes, RETURNING, conflict
updates and index matching all address the same logical attributes.
Redeclaring a column in a different position requires no heap rewrite.

Validation checks every visible row against the half-open interval.
NULL and out-of-range keys fail with `23514`. The catalog links each
parent index to an equivalent usable child index, building one if
needed. The entire change rolls back together on error or cancellation.
A table with foreign key dependencies or explicit publication membership
cannot be attached.

Blocking DETACH preserves the table, row type, data, indexes and
constraints. The table can then accept rows outside the old interval.
Dropping a leaf removes its range. Dropping the parent removes all its
current leaves. TRUNCATE expands and deduplicates targets before
replacing their physical files. `TRUNCATE ONLY` on a parent raises
`42809`. TRUNCATE supports transaction rollback. Its existing restriction
on use inside a savepoint still applies.

A parent index on plain columns covers all its leaves. Dropping the
parent index drops its linked indexes, subject to constraint dependencies.
Drop inherited primary and unique constraints through their parent.
Table and index renames preserve links and OIDs. Concurrent detach,
partial or expression indexes on the parent and arbitrary changes to
inherited columns are outside this release.

The [admission rules](LOCKING.md#partition-ddl-admission) separate
ATTACH from blocking DETACH. C references include `ATExecAttachPartition`,
`MergeConstraintsIntoExisting`, `AttachPartitionEnsureIndexes`,
`ATExecDetachPartition`, `DefineIndex` and `ExecuteTruncate`.
The lifecycle suite compares 340 statements and 132 schedules with C,
including lock waits, retained portals, cancellation, rollback, cold
restart and index reuse. In two extra races the C reference raises
`XX000` on index rename during ATTACH and index drop during DETACH.
The native checks require success and verify the resulting ownership.

```sh
python3 t/partition-lifecycle.py --postgres-bin "$PG_C_BINDIR"
python3 t/partition-performance.py --postgres-bin "$PG_C_BINDIR" \
    --lifecycle --rows 65536 --counts 8 64 256 --samples 3
```

#### Lifecycle measurements

Three fresh pairs per case used one CPU and 65,536 rows across 8, 64
and 256 leaves. Half the heaps reversed the column order. Each phase
ran in one transaction. Build attaches populated heaps to a parent
with a primary key. Reuse reattaches the same heaps after DETACH and
checks index OIDs and files. Index builds a second index on payload
and key. The last two phases truncate and drop the hierarchy.

All 54 cases met the 3× target. Median CPU took 0.28–2.14× C and
wall time took 0.42–2.03×. RSS growth reached 0.73–2.86× C. CPU met
2× in 52 cases and RSS growth in 51. The table shows independent
medians in milliseconds and MiB. Peak RSS includes setup and all
preceding phases since ready. The long payload is a 127-byte ASCII
varchar, paired with a time zone key.

| Key | Leaves | Phase | C CPU | Lisp CPU | CPU ratio | Wall ratio | C ready / peak / growth | Lisp ready / peak / growth | Lisp allocation |
| --- | ---: | --- | ---: | ---: | ---: | ---: | --- | --- | ---: |
| bigint | 256 | build | 220.52 | 109.09 | 0.49 | 0.67 | 14.91 / 40.61 / 25.62 | 152.20 / 186.23 / 33.98 | 49.81 |
| bigint | 256 | index | 39.36 | 58.47 | 1.49 | 1.42 | 14.91 / 48.74 / 33.86 | 152.20 / 196.01 / 43.83 | 35.84 |
| bigint | 256 | reuse | 161.59 | 51.16 | 0.32 | 0.42 | 14.91 / 47.23 / 32.23 | 152.20 / 195.46 / 43.24 | 17.74 |
| timestamp | 256 | build | 220.55 | 109.93 | 0.50 | 0.71 | 14.88 / 40.88 / 26.00 | 152.25 / 184.46 / 32.21 | 49.87 |
| timestamp | 256 | index | 39.63 | 65.40 | 1.65 | 1.57 | 14.88 / 48.84 / 33.95 | 152.25 / 195.19 / 42.93 | 41.78 |
| timestamp | 256 | reuse | 164.25 | 53.02 | 0.32 | 0.44 | 14.88 / 47.43 / 32.60 | 152.25 / 194.43 / 42.18 | 17.86 |
| timestamptz | 256 | build | 223.27 | 136.51 | 0.61 | 0.78 | 14.96 / 48.86 / 33.96 | 152.25 / 217.00 / 64.76 | 58.32 |
| timestamptz | 256 | index | 67.48 | 94.27 | 1.40 | 1.35 | 14.96 / 56.38 / 41.36 | 152.25 / 219.58 / 67.35 | 55.80 |
| timestamptz | 8 | index | 29.12 | 62.41 | 2.14 | 2.03 | 15.01 / 37.21 / 22.11 | 152.25 / 215.43 / 63.18 | 26.37 |
| timestamptz | 256 | reuse | 168.28 | 51.74 | 0.31 | 0.46 | 14.96 / 54.98 / 40.05 | 152.25 / 217.35 / 65.10 | 17.82 |

Checking the mapped key directly in an inline heap tuple reduced
eight-leaf reattachment allocation from 8.35–17.36 MiB in the initial
single run to 0.37–0.40 MiB. Reading uncompressed inline strings into
the index writer reduced the long-payload index build from 69.28 to
26.37 MiB at eight leaves. Unusual tuple layouts use the general
decoder.

A separate reader held up DETACH for at least 50 ms after observation
of the lock wait. Across 27 trials per engine, the time from the
reader's COMMIT request to the DETACH reply was 0.56–0.93 ms in Lisp
with a median of 0.68 ms. C took 0.69–1.29 ms with a median of 0.92 ms.
The local archive `pg-lisp-p17-lifecycle.IHyDVx8t` contains raw samples,
profiles, timings, startup identities, paired results and checksums.
All tests and benchmarks ran on noswap tmpfs.

### 5. Recovery and replication boundary

Native catalog history accepts storage-free partitioned tables and index parents
while checking that serialized leaf heap, index and TOAST relfilenodes remain
live in the catalog and that table and index links agree in both directions.
The decoder validates the complete page-image record before
using contributor XIDs. Physical receive and replay reuse bounded input buffers;
catalog publication still follows the terminal WAL record. Bootstrap and terminal
checks require every live main fork, but do not invent a file for a parent.

`t/partition-recovery.py` pairs the native primary with C at three cuts: before
terminal WAL, after its flush but before fork creation, and after provisional
files and pages are applied but before catalog publication. It checks rollback
or commit through two restarts,
including a dropped heap, local index and TOAST fork. A native standby receives
all but the terminal record, restarts, defers replay behind a retained reader,
then applies the terminal record. The test crashes after redo before progress,
restarts after a checkpoint, promotes, writes through the parent and clones the
promoted server. It compares rows, links, relation identities and file ownership.
The C reference is the transaction WAL and pending-delete path in
`src/backend/access/transam/xact.c` and `src/backend/catalog/storage.c`.

Logical slots, schema export, source copy and apply admission reject a
database with a RANGE hierarchy. An explicit publication can still name an
unrelated ordinary table, but cannot create a usable slot while the hierarchy
exists. The first slot activation and partition DDL
publication both check the same database under write exclusion, so neither
can pass between the other's check and publication. A worker checks source and
target eligibility before creating progress state. Native copy retry can replace
only an inactive, unconfirmed `pg_lisp_transactional` slot in the same database
with no active snapshot importer. The worker treats its configured slot name as
dedicated; another such unconfirmed slot with the same name is indistinguishable
and may be replaced. Active, confirmed and different-plugin or physical slots
survive retry. Standard C publications
are checked for unsupported relations before target intent or source slot creation.
An ordinary C publication can change after that check; the standard worker
stops on an unconfigured Relation message instead of silently skipping its rows.
The paired test also exercises a successful C source binary copy and stream,
followed by adding a partitioned C table to the publication and rejecting its
leaf row.
The source and target remain separate servers; a later source schema change is
rejected at slot activation or copy if it races the worker's preflight.

```sh
python3 t/partition-recovery.py --postgres-bin "$PG_C_BINDIR"
taskset -c 6 python3 t/partition-replay-performance.py --postgres-bin "$PG_C_BINDIR"
```

The replay matrix holds 65,536 rows fixed across 8, 64 and 256 leaves. The
three fresh pairs per case reverse engine order. Bigint, timestamp and
timestamptz use the same receive-before-replay boundary; the last type
also carries a 127-byte ASCII payload. CPU is C's startup process or the
native server's replay interval. RSS growth is measured from each ready
standby after its high-water mark is reset, so the Lisp image floor is
excluded. The byte counts label C's WAL LSN span separately from the native
transport file with frame headers.

| Key | Leaves | C / Lisp CPU ms | CPU ratio | C / Lisp RSS growth MiB | RSS ratio | Lisp allocation MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| bigint | 8 | 19.41 / 28.03 | 1.44 | 10.53 / 30.31 | 2.88 | 28.78 |
| bigint | 64 | 23.83 / 46.56 | 1.95 | 15.27 / 36.14 | 2.37 | 38.38 |
| bigint | 256 | 35.26 / 95.75 | 2.72 | 23.42 / 43.50 | 1.86 | 60.51 |
| timestamp | 8 | 19.81 / 28.78 | 1.45 | 10.46 / 30.32 | 2.90 | 28.88 |
| timestamp | 64 | 23.86 / 46.80 | 1.96 | 15.20 / 36.16 | 2.38 | 38.27 |
| timestamp | 256 | 34.92 / 96.30 | 2.76 | 23.42 / 43.46 | 1.86 | 60.75 |
| timestamptz | 8 | 27.72 / 66.80 | 2.41 | 18.20 / 42.00 | 2.31 | 67.66 |
| timestamptz | 64 | 31.20 / 80.09 | 2.57 | 23.12 / 43.23 | 1.87 | 76.56 |
| timestamptz | 256 | 45.84 / 129.54 | 2.83 | 31.53 / 46.16 | 1.46 | 101.13 |

All nine CPU and RSS growth medians meet the 3× target. Wall time was
1.44–6.82× C; repeated relation-file opens remain visible at large leaf
counts. The shared input window, validation-only history scan and direct
live-fork inventory cut replay allocations without specializing to one key
type. The three key types and three leaf counts were held out together during
the tuning pass.

### 6. Catalog inspection, maintenance and plan lifetimes

`pg_partitioned_table` reports a parent's RANGE key and operator metadata.
`pg_class` distinguishes storage-free parents from leaves and exposes each
leaf's captured bound through `pg_get_expr(relpartbound, oid)` or with relation
OID zero. Partitioned indexes retain their own child-history hint. The
`pg_partition_tree`, `pg_partition_ancestors`, `pg_partition_root` and
`pg_get_partkeydef` functions inspect the same committed links used for
routing. A detached table no longer has a partition bound or parent link.

`ANALYZE parent` gathers inherited statistics from a shared sample of its
current leaves, then analyzes each leaf. `ANALYZE ONLY parent` updates only
the inherited parent statistics. Each sampled tuple retains its origin, so
an attached leaf with a different physical column order is decoded through
its own descriptor. The sample is uniform over visible rows. C PostgreSQL
allocates its inherited sample by leaf block counts, so the exact estimates
can differ when row density varies among leaves. Both paths calculate scalar
histograms and correlation; JSON columns retain only null fraction.
`VACUUM parent` expands to the current leaves. `VACUUM ONLY parent` warns
that the storage-free parent has no heap to vacuum. `VACUUM (ANALYZE) ONLY`
still updates its inherited statistics. Parent ANALYZE counters appear in
`pg_stat_all_tables` and survive restart; the background heap worker does
not schedule a parent as a physical heap.

One manual non-FULL maintenance statement batches its leaf and parent catalog
field changes into one durable image. A queued target retains its descriptor,
heap and TOAST storage generation, old fields, and any sampled leaf identities.
Publication drops a stale target, including an inherited sample made before
leaf TRUNCATE. Completed ANALYZE reports retain DML committed after their
completion watermark while catalog publication is deferred. A failure before
catalog WAL publication leaves the old estimates; replay after its flush
restores the new estimates. FULL VACUUM and automatic
maintenance keep their existing publication paths.

Retained Bind and suspended portals keep the admitted child set and snapshot
until completion. A later Bind resolves the parent descriptor and pruning
selection again, so ATTACH or DETACH changes its leaf set. Partition parents
do not enter the cached single-heap scan or index-plan path. This limits
invalidation to descriptors actually used by partition scans; unrelated
catalog changes do not replace a retained portal's child set. The paired
Bind, portal, ATTACH and DETACH schedules are in `t/partition-lifecycle.py`.

| Area | First-release behavior |
| --- | --- |
| Defaults | Parent defaults apply to parent-directed writes; an attached child's local defaults remain local. No DEFAULT partition. |
| Row moves | Parent UPDATE can move a row between leaves in one transaction. A direct leaf update cannot leave its interval. |
| ON CONFLICT | DO NOTHING and matching child indexes work; DO UPDATE cannot move a row to another leaf. Parent unique keys include the partition key. |
| Child DDL | Blocking ATTACH and DETACH, compatible local indexes, leaf rename and DROP work. Arbitrary inherited-column changes and concurrent DETACH are unsupported. |
| Replication | Native physical replay includes hierarchy catalog and leaf files. Logical publication, schema export, initial copy and apply reject RANGE hierarchies. |
| Shapes | One-level RANGE with one bigint, timestamp or timestamptz key. Multi-key, multilevel, DEFAULT, LIST and HASH are unsupported. |

`t/partition-catalog.py` compares inspection, metadata, counters, `ONLY`
warnings and restart with the pinned C server. The Rove catalog tests cover
reordered sampled columns, histogram/correlation and wide external JSON null
checks. `t/partition-maintenance-races.py` covers membership changes, a
post-sample TRUNCATE, a later DML commit, and heap/TOAST freeze horizons. The
recovery fixture exercises ANALYZE and VACUUM crash cuts before the manual
batch save and after its WAL flush, with two restarts per cut and a toasted
payload checked after recovery.
`t/partition-performance.py --maintenance` holds 65,536 rows fixed across
8, 64 and 256 leaves for bigint, timestamp and timestamptz; the last case
uses a 127-byte ASCII payload. It measures VACUUM, ANALYZE, VACUUM ANALYZE
and ANALYZE ONLY on one CPU against C, reporting ready RSS, peak RSS,
allocation and CPU from the ready state.
In three fresh paired samples (108 phases), median CPU was 1.29× C and the
worst phase was 2.72× C; median peak RSS growth from ready was 0.97× C and
the worst was 1.46× C. All bigint, timestamp and 127-byte timestamptz
payload holdouts stayed below the 3× CPU and RSS growth limits.

## P18 Partition maintenance

### 1. Pure planner and SQL preview

The first slice provides `plan_partition_maintenance(parent, origin, stride,
horizon, as_of)` for bigint, timestamp and timestamptz RANGE keys. Its typed
rows include exact half-open bounds, a stable proposed name, an action
(`create`, `present`, `overlap` or `name_conflict`) and the related relation OID.
The current cell and up to 128 future cells are returned. The caller supplies
`as_of`, so repeated previews are deterministic and clock changes are explicit.

Integer cells use floor division, including negative values. UTC month cells
are calculated from the original anchor for each index, preserving month-end
clamping without repeated-addition drift. Fixed UTC intervals use elapsed
microseconds. The initial contract excludes mixed month/fixed intervals and
named time zones. It rejects boundaries outside the key domain or its declared
timestamp precision. A captured immutable descriptor and keyed namespace
occupancy determine actions; exact bounds count as present regardless of the
leaf name. Preview never performs DDL. Execution must capture a fresh
descriptor and replan after relation admission.

The paired SQL fixture checks the resulting timestamp and timestamptz bounds
against the pinned C server across leap years, month lengths, negative offsets,
days and 36-hour strides. A DST-crossing test verifies that UTC day cells are
independent of the session time zone. The three overloads have reserved native
procedure OIDs 15999–16001 and appear in `pg_proc`; the full C-referenced
native routine inventory checks the additional Lisp-only entries. Rove and
cl-spec check overlap/name precedence, precision rejection and 512 generated
signed integer grids. All fixtures run on a private ramdisk.

The P18.1 preview holdout measured 32 calls returning 129 rows for each of
bigint, timestamp and timestamptz on 8, 64 and 256 leaves. The nine cases
used a pinned CPU: median server CPU was 690 µs per call, worst 923 µs;
median allocation was 282 KiB per call and worst ready-state peak RSS growth
was 0.24 MiB across 32 calls. Lisp ready RSS ranged from 153.3 to 279.9 MiB
as the same image accumulated the nine hierarchies; absolute peak RSS ranged
from 153.6 to 280.0 MiB. PostgreSQL core has no equivalent policy preview,
so these are absolute measurements. The paired P17 maintenance holdout on the
same code revision and ramdisk measured 36 phases at 65,536 rows across all
nine type/count combinations: median CPU 1.30× C, worst 2.69×; median
ready-state peak RSS growth 0.96× C, worst 1.44×. C ready RSS was
13.9–14.3 MiB and absolute peak was 24.8–55.2 MiB; Lisp ready RSS was
153.0–153.3 MiB and absolute peak was 162.0–212.2 MiB. Maximum growth
was 41.3 MiB for C and 58.9 MiB for Lisp. No phase exceeded 3×.

### 2. Durable policy and bounded manual runner

`configure_partition_maintenance(parent, origin, stride, horizon)` stores a
versioned policy on the RANGE parent for bigint, timestamp or timestamptz. It
returns the new revision. The policy survives rename and WAL recovery.
Dropping the parent removes it. `run_partition_maintenance(parent, as_of, max_actions)`
stages 1–129 missing leaves in the caller's transaction and returns the create
count. It never commits for the caller. A second call skips exact intervals.
Overlapping ranges and occupied proposed names report conflicts. The limit
stops traversal before any later interval is inspected.

The runner and P17 DDL use a transaction-owned parent relation gate. After
waiting, the runner resolves the parent by OID, captures a fresh descriptor,
and checks its generation and policy revision before each create. The existing
P17 stager creates child heaps, TOAST, inherited constraints and indexes from
typed planner bounds. Catalog validation rejects a persisted policy bound to
the wrong parent or carrying an invalid key or stride. Policy revisions also
advance the class definition revision used by catalog conflict checks.
The on-disk policy format has its own version, currently 1. Startup rejects
a missing or unfamiliar version before dispatch. It recomputes all requested
bounds at the origin using the key's declared precision. A horizon that
overflows or a boundary that requires rounding fails catalog validation.
The SQL policy revision is a separate positive bigint and can change without
altering the format version.

`t/partition-maintenance-run.py` checks transaction and savepoint rollback,
reconfiguration, rename, drop/recreate, bounded conflicts, read-only rejection,
server-observed relation waits, and recovery after committed and uncommitted
SIGKILL cuts. The catalog inventory covers native OIDs 16002–16007. Rove and
cl-spec exercise catalog policy validation and 512 generated codec/grid cases.
UTC month boundaries are independent of the session time zone; named-zone
calendar policies remain outside this initial contract.

The RAM-disk paired creation holdout stages 8, 64 and 128 leaves for each key
type, comparing one Lisp runner call with C's same-transaction CREATE PARTITION
batch. In the final nine-case pass, median server CPU was 0.58× C and worst
2.21× C; worst ready-state peak RSS growth was 2.07× C. Lisp allocation ranged
from 0.45 to 14.99 MiB. All cases stayed below the 3× CPU and RSS growth
limits. C ready RSS was 15.3–23.8 MiB and its absolute peak was at most
25.0 MiB; Lisp ready RSS was 153.4–155.8 MiB and its absolute peak was at
most 158.3 MiB. The benchmark keeps bigint, timestamp and timestamptz with
both small and larger batches as holdouts.

### 3. Bound-based retention

`configure_partition_retention(parent, keep_previous, action)` returns a new
policy revision. `keep_previous` counts grid cells before the active cell,
including gaps. `detach` keeps each selected child and its data as an
ordinary table; `drop` uses transactional RESTRICT dependency checks.
`none` clears retention. The existing grid configuration preserves this pair
when revised.

`run_partition_retention(parent, as_of, max_actions)` stages at most 129
oldest eligible leaves in the caller's transaction and returns their exact
child OIDs, deparsed half-open bounds and actions. A leaf qualifies when its
upper bound is at or before the anchored cutoff. The active cell,
precreated future cells and MAXVALUE upper bounds remain protected. A cutoff
before the finite key domain yields no work. Timestamp infinity clocks fail
with `22023`.

The runner captures bounded child identities under one catalog read lock,
acquires their heap, index and TOAST gates with the parent gate as one grant,
and then checks policy revision and descriptor generation. If a concurrent
runner removed a captured child during the wait, it releases that attempt's
gates and replans the remaining children. It uses P17
blocking DETACH or one grouped DROP, so active direct reads and writes finish
before the change. The reported rows are returned only after the full
batch stages. SQL tests cover gaps, cutoff equality, MINVALUE, MAXVALUE,
timestamp month edges, read and write waits, a queued VACUUM FULL rewrite,
dependency rejection, rollback and SIGKILL replay of committed and
uncommitted batches. Rove and cl-spec check the
bounded prefix and minimum-domain cases. The native procedure inventory
covers OIDs 16008–16011. Tests and measurements run on a private ramdisk.

Three paired C/Lisp runs of the 8/64/128-leaf bigint, timestamp and
timestamptz DETACH/DROP matrix measured 0.15–4.55× C CPU and at most
10.13 MB Lisp allocation per batch. With one indexed 127-byte ASCII value
per leaf, the 8/64-leaf holdout measured 0.17–3.02× C CPU and at most
5.67 MB allocation. Most batches met the 3× CPU target; the crowded
catalog's timestamp and timestamptz eight-leaf DROP batches took about
3.4× and 4.6× C. The indexed timestamptz eight-leaf case was near 3×.
Ready-state peak RSS growth was usually below C's, but a few small batches
exceeded 3× when C grew by only 40–84 KiB and Lisp by 236–512 KiB. A
per-case ready/peak RSS record was taken immediately around each batch:
across the unindexed matrix C ready/peak ranged 16.57–29.47 /
16.64–29.55 MiB, with 0–1.16 MiB growth; Lisp ranged
153.22–280.07 / 153.45–280.56 MiB, with 0–0.71 MiB growth.
Across the indexed holdout C ready/peak ranged 18.11–39.00 /
18.15–39.11 MiB, with 0–1.08 MiB growth; Lisp ranged
153.18–205.67 / 153.41–205.68 MiB, with 0–1.10 MiB growth.
These intervals describe different cases rather than a single process.
A separate crowded-catalog probe placed most of the small DROP cost in
full-catalog validation and serialization at commit, not action staging.
Incremental catalog WAL is separate work requiring versioned replay and
checkpoint design; this milestone retains full-image publication.
The final post-review revision repeated both matrices: unindexed CPU ranged
0.15–4.72× C with the same two crowded eight-leaf DROP outliers; indexed
CPU ranged 0.20–2.63× C.

### 4. Automatic temporal maintenance

Use `configure_partition_automation(parent, enabled)` to opt a configured
bigint, timestamp or timestamptz RANGE parent into automatic work. The flag
is durable and changes the policy revision. Grid and retention changes
preserve it. Automatic bigint keys count whole Unix seconds since
1970-01-01 00:00:00 UTC. Fixed time and bigint strides must be at least one
minute in their respective units, so a short grid cannot demand unbounded
leaf creation from the one-action scheduler.

One P14 source scans writable catalog state for the oldest eligible parent.
Each turn creates one missing grid cell or performs one retention action in
a dedicated backend transaction. Creation and retention alternate when both
are due. The parent relation gate serializes manual and automatic work.
The automatic job rechecks the parent OID, policy revision, descriptor
generation and clock cell before planning and under the DDL gates. It checks
the clock cell and writable incarnation again before committing. A clock
rewind during a reader wait can make an expired leaf current again. The job
discards its stale work and the next pass replans. A manual call keeps its
explicit `as_of` throughout the batch.

Each turn has a five-second statement deadline. Failures unwind the
transaction and release gates before reporting the error. A retryable error
backs off for 2, 4, 8, 16, 32 and then 60 seconds per parent. A policy or
descriptor change resets that retry basis. Eligible parents rank by last
attempt. An idle plan waits for a structural change, a clock-cell transition
or a 60-second recheck. Fast clock cells cannot erase an error backoff.
Name and bound conflicts pause the affected parent. Removing a conflicting
name or changing the policy or descriptor releases the pause. Promotion
clears the former source's queue and replans from the committed catalog.
Automatic creation stores a P15 ANALYZE request on each
new leaf in the same catalog commit. P15 discovers it after a cold start and
clears it with the statistics publication. Detach clears a pending request.

The RAM-disk integration schedule covers zero extension-worker capacity,
transactional opt-in rollback, creation and retention, committed-leaf
ANALYZE for temporal and bigint keys, a long reader lock with bounded retry,
concurrent disable at the action boundary, two-parent fairness, standby
suppression and promotion.
Rove covers the policy codec and catalog validation. The native routine
inventory includes OID 16012.

While idle, the scheduler waits one second between checks. After a
committed RANGE action or its requested ANALYZE, it checks the shared
queue again after 5 ms. Each check preserves mandatory freeze
priority, source rotation and individual retry deadlines. The backend
releases transaction resources between turns.

### 5. Status and restart reconciliation

`partition_maintenance_status(parent)` (native OID 16013) returns the
committed policy revision, descriptor generation, key and stride, horizon,
retention rule, exact next action and bounds, last success/error, retry count,
next retry time, completed action count, pending P15 requests and queue state.
The next action follows the scheduler's create/retention alternation.
`last_completed_phase` records the most recent committed phase. During
backoff, `failed_action`, `failed_lower` and `failed_upper` identify the
failed interval independently of the next phase. Invalid plans remain
readable with `next_action = 'plan'`, NULL bounds, the SQL error in
`last_error` and `queue_status = 'invalid'`. A conflict reports its actual
action and bounds, then remains paused until its basis changes. The scheduler
carries the last attempted phase separately from the last completed action,
so a retryable failure cannot starve the other due phase. A paused invalid
plan is reconsidered when the clock crosses into a new policy grid cell.
Scheduler counters and timestamps describe the current writable source
incarnation. The policy, hierarchy and P15 requests are durable. A cold
start reconstructs eligibility from the catalog without replaying a
volatile queue.
`queue_status = 'analyze_blocked'` identifies a durable P15 request held by
global or leaf autovacuum settings.

The RAM-disk restart test pauses after the DDL commit and before job
acknowledgment, kills the server, and verifies one attached leaf and one
P15 ANALYZE after restart. A second crash schedule interrupts retention
after one detach; restart removes the other expired leaf and preserves the
current leaf and all row witnesses. The status tests cover a name collision,
pause release when its occupant drops, invalid bigint planning, temporal
`MINVALUE` retention and both runnable and blocked pending P15 requests at
the commit boundary. Rove checks phase alternation after a failed attempt and
invalid-plan recovery at a new clock cell.
Run `t/partition-automation-restart.py` with `TMPDIR` on a RAM disk.

The original post-reconciliation performance pass reported 9.5–22.8× C CPU
plain and 8.9–23.3× C indexed. It repeatedly evaluated control expressions
while waiting for work, which inflated allocations. The paired qualification
below replaces that measurement with one compiled wait per case.

### 6. Scheduler and publication qualification

The event test advances a controlled UTC clock over seven positions on
each of two grids, including a rewind and a forward jump. It checks the
January 31 month anchor through February 29 and a leap-day daily grid.
For 56 inserts around the boundaries, it compares parent rows, individual
leaf rows and detached tables with explicit DDL on C. A second schedule
holds a reader while a DROP waits, moves the clock back across the cutoff,
then verifies the newly current row survived.

The ownership test redelivers the same closure, races a manual batch against
the scheduler in both orders and changes the parent name, OID and policy at
the selection barrier. It checks the dropped parent's retired entry as well
as the replacement. SIGHUP drains active work, and a fast shutdown leaves
an interrupted action for the next writable server. The restart tests
also kill a server before the DDL terminal and inspect the recovered
bounds and row witnesses before the first retry. These SIGKILL checks
cover process crashes on a private RAM disk. They do not model power loss
or a storage controller that loses acknowledged writes.

The native engine still publishes a complete catalog image. It uses one
detached table map for conflict checks and commit preparation. Loading a
catalog checks both ends of each partition link before sharing the immutable
bound. A weak cache keeps UTF-8 bytes and a detached snapshot for each
relation whose encoding fits in 64 KiB. Each reuse compares all encoded
fields, including column definitions, bound links and mutable strings.
Aborted changes cannot authorize a stale image. Uncacheable objects and
larger encodings use the catalog printer.

Transactional DDL writes the catalog directly into a payload after its
file-delete prefix. The encoder checks the exact end offset. Even a small
transactional catalog goes to WAL as one or more chunks followed by the
transaction commit record. A displaced view lets synchronous publication
write just the catalog bytes to disk.

A standalone save, including ANALYZE, uses one WAL record if the header,
prefix and catalog fit in a 16 MiB segment. The writer computes the checksum
over the prefix and image slices without joining them. Larger standalone
saves use chunks and a catalog commit record. The WAL tests check both
sides of that size boundary with pending file deletes and exercise restart
after a multi-segment publication.

The relation codecs omit default fields such as empty statistics and the
usual valid-index flag. The encoder, decoder and snapshot comparison share
the same defaults. Setting an index invalid stores an explicit NIL, and
restoring validity removes the field again. This changes the native catalog
encoding even for ordinary tables.

A writer can reuse one octet buffer up to 1 MiB from assembly through
local application of the durable image. Each save has an exact-length view.
WAL sees only that span for the checksum, record length and file write.
A nested save, an oversized image or a save outside the writer lock uses
independent storage. Backup and promotion keep their own images.

#### Automatic maintenance measurements

`t/partition-automation-performance.py` compares the P18.5 build
(`2aa7c47d860`) and the qualified engine (`b45eb410149`) against C
PostgreSQL 20devel (`0e073152f5f`) on one CPU and private noswap tmpfs.
Each of three fresh pairs per layout runs the bigint, timestamp and
timestamptz cases in that order, with 8 then 128 initial leaves per key.
The catalog accumulates across these six cases. Indexed leaves each start
with one indexed 127-byte ASCII value. C runs two CREATEs and two ANALYZEs
directly. Lisp resumes a selected automatic job and waits for both new
leaves and their P15 ANALYZEs. C has no equivalent scheduler.

Across the 12 cases, the median paired CPU ratio fell from 12.87× to
2.90× C. Six case medians still exceeded 3×, with a maximum of 3.60×.
Median Lisp allocation per case fell from 15.04 to 0.83 MiB. The median
elapsed time including scheduler waits fell from 3.11 s to 126 ms.
The 18 separate 1.1-second idle samples used a median 2.13 ms of CPU,
128 KiB of allocation and zero additional peak RSS.

The table shows the last case in each sequence. CPU and allocations cover
the two creates and two analyses. Memory includes setup and all SQL result
checks through the final case. Each engine starts at its own ready RSS.
The harness preserves the high-water mark across resets and samples both
engines after verification, before the final Lisp-only idle window. The
earlier 1.64 MiB plain reading ended before the final checks. The matching
post-verification measurement is 3.98 MiB. The short action windows alone
had at most 16 KiB of median Lisp growth and give unstable RSS ratios.

| Build | Layout | C / Lisp CPU ms | CPU ratio | C ready / peak / growth MiB | Lisp ready / peak / growth MiB | Lisp allocation MiB |
| --- | --- | ---: | ---: | --- | --- | ---: |
| P18.5 | plain | 1.27 / 25.18 | 19.23 | 14.40 / 24.41 / 10.01 | 153.80 / 204.59 / 50.79 | 24.10 |
| qualified | plain | 1.27 / 4.66 | 3.52 | 14.34 / 24.42 / 10.08 | 154.12 / 158.09 / 3.98 | 0.99 |
| P18.5 | indexed | 1.53 / 34.76 | 22.42 | 14.15 / 39.51 / 25.37 | 153.36 / 257.69 / 104.23 | 32.34 |
| qualified | indexed | 1.59 / 5.71 | 3.60 | 14.18 / 39.76 / 25.43 | 154.12 / 189.90 / 35.71 | 1.25 |

#### Queue under load

`t/partition-automation-queue.py` uses one maintenance backend,
`max_worker_processes = 0`, hourly Unix-second keys, one future interval
and DETACH with zero past intervals retained. Each parent starts with two
leaves. A deliberate name conflict blocks one parent until the test removes
the conflict. Every run committed at most one action per turn. The
24-parent run completed 48 actions and one failed attempt. The 64-parent
holdout completed 128 actions and one failed attempt.

| Build | Parents | Elapsed s | First turn p95 / max s | Longest DDL gate ms | Foreground p95 / p99 ms | Catalog before / after bytes |
| --- | ---: | ---: | --- | ---: | --- | --- |
| Before scheduler changes (`99ae7c5bb54`) | 24 | 73.00 | 43.89 / 45.89 | 20.12 | 1.37 / 1.61 | 59,786 / 77,573 |
| Qualified | 24 | 2.36 | 2.10 / 2.11 | 32.72 | 0.79 / 1.11 | 41,754 / 54,029 |
| Qualified | 64 | 3.11 | 2.42 / 2.45 | 6.69 | 0.78 / 0.92 | 110,754 / 143,870 |

The qualified 24-parent row shows medians of three runs. Its longest
individual gate hold reached 38.98 ms, above the single baseline run.
The holdout is one run. The local archive
`pg-lisp-p18-qualification.efd75c21f93` includes the write and scheduler
samples, exact commands, runtime identities, failure logs and reruns.
