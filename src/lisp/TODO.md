# Development TODO

See [completed work](COMPLETED.md) for shipped milestones and verification records, and [benchmarking](BENCHMARKING.md) for workload commands, runtime profiles and measurements.

## Native macOS and Windows portability

[Platform interfaces](TODO-portability.md#platform-interfaces) · [Milestones](TODO-portability.md#milestones)

## Development and format notes

[Architecture decisions](TODO-development.md#architecture-decisions) · [Producer inventory](TODO-development.md#milestone-0-producer-inventory)

## Shared page cache for pg-lisp workers

[Page ownership and caching](TODO-performance.md) · [Verification](TODO-performance.md#verification)

## Performance and coverage follow-ups

[P01–P11 follow-ups](TODO-performance.md#performance-and-coverage-follow-ups) · [Investigation priorities](TODO-performance.md#prioritized-performance-investigation) · [Acceptance criteria and workloads](TODO-performance.md#common-performance-acceptance-and-regression-coverage)

## P12 — SQL functions and PL/pgSQL routines

[Routine support and qualification](TODO-routines.md)

## P13 — Client protocol and tooling compatibility

[Client compatibility and test matrices](TODO-client.md)

## P14 — Autovacuum

[Autovacuum workloads and results](TODO-autovacuum.md)

## P15 — Automatic ANALYZE

[Automatic statistics refresh and qualification](TODO-analyze.md)

## P16 — Concurrent relation and page access

[Milestones and qualification](TODO-concurrency.md) · [Final lifecycle checks](TODO-concurrency.md#6-retirement-and-lifecycle) · [Ownership audit](LOCKING.md#current-order-and-retirement-after-stage-6)

[Statement cancellation](TODO-concurrency.md#cancelling-blocked-statements-after-stage-6) · [B-tree progress under sustained writes](TODO-concurrency.md#b-tree-progress-under-sustained-writes)

## P17 and P18 — Partitioning

[RANGE tables](TODO-partitioning.md#p17-range-partitioning) · [Partition maintenance](TODO-partitioning.md#p18-partition-maintenance)

## P19 and P24 — Native candidate indexes

[JSONB GIN](TODO-indexes.md#p19-jsonb-gin) · [BRIN min/max](TODO-indexes.md#p24-brin-minmax) · [GIN measurements](BENCHMARKING.md#native-jsonb-gin) · [BRIN measurements](BENCHMARKING.md#native-brin-minmax)

## P25 — Trigram search

[Similarity, LIKE and ILIKE](TODO-indexes.md#p25-trigram-search) · [Measurements](BENCHMARKING.md#native-trigram-search)

## P26 — Bitmap scans

[Boolean combinations and candidate limits](TODO-indexes.md#p26-bitmap-scans) · [Measurements](BENCHMARKING.md#native-bitmap-scans)

## P27 — Index-only scans

[Covering indexes and heap fallback](TODO-indexes.md#p27-index-only-scans) · [Visibility rules](LOCKING.md#index-only-visibility) · [Measurements](BENCHMARKING.md#native-index-only-scans)

## P29 — Observability experiments

[Demos and findings](OBSERVABILITY.md) · [Research directions](OBSERVABILITY.md#where-to-go-next)

## P30 — Scoped agent views

[Role demos and boundaries](AGENT-VIEWS.md) · [Research directions](AGENT-VIEWS.md#where-to-go-next)

## P31 — Storage backends

[Architecture review](STORAGE-BACKENDS.md) · [Experiments and exit criteria](STORAGE-BACKENDS.md#experiments-and-exit-criteria)

## P32 — Promotion and commit WAL

[Promotion validation](STORAGE-BACKENDS.md#p32--promotion-validation) · [Indexed writes and remaining costs](BENCHMARKING-writes.md#p32-indexed-insert-publication)

## P33 — Backend modules and execution

[Module guide](MODULES.md) · [Paired measurements and remaining costs](BENCHMARKING-refactor.md)

## PostgreSQL compatibility

[Ranked gaps](TODO-compatibility.md) · [Feature matrix and evidence](COMPATIBILITY.md)

## Open development tasks

[Remaining implementation work and audits](TODO-open.md)
