# Native RANGE partitioning

[P17](#p17-range-partitioning) covers table structure, routing, queries and recovery.
[P18](#p18-partition-maintenance) uses those operations for maintenance policies.
The catalog format changes in place. Start with a new cluster.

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

### Next steps

3. Route writes after coercion, track leaf and tuple identity, and make row
   moves atomic under concurrent updates.
4. Validate ATTACH, support blocking DETACH, and maintain index links through
   DDL, TRUNCATE, rollback and cancellation.
5. Exercise crash cuts and physical replay through promotion. Reject logical
   configurations that cannot describe the hierarchy.
6. Qualify reads, writes, plan lifetimes, maintenance and catalog visibility.

## P18 Partition maintenance

Implement UTC calendar and integer boundary planning, then durable policies,
manual batches, explicit retention, managed scheduling and restart reconciliation.
