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
export reject these hierarchies. Parent queries and routing follow in the
next two steps.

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

### Next steps

2. Expand parent scans into leaf scans, prune constant and bound parameters,
   and show selected and removed leaves in EXPLAIN.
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
