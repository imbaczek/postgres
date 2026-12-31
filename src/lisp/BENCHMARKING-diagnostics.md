# Query diagnostics, range scans, expression indexes and hash joins

[Benchmarking guide](BENCHMARKING.md) · [Performance TODO](TODO-performance.md)

## Foreground queries during automatic VACUUM

The [overlap diagnostic](t/autovacuum-performance.py) uses the same
million-row bounded scan at 5000 bp and LIMIT 10000. It also checks indexed
point lookups on 200,000-row tables. Both engines finish loading with the
worker disabled on this table. One extra committed insert outside the query
predicate crosses the exact insert threshold. Automatic ANALYZE stays below
its threshold. The driver checks the plan and verifies every response
against the full expected result, comparing wire frames on repeated scans.

C reports the first job through `pg_stat_progress_vacuum`, `last_autovacuum`
and `total_autovacuum_time` with millisecond duration precision. The Lisp
probe timestamps the worker on the disposable server and accepts completed
jobs on the target table. The before window ends just before the trigger
insert. The after window starts at worker completion. Each lasts 300 ms.
Latency and throughput use queries starting in each window. Raw results
also include requests crossing either edge and the longest overlapping
request. Very short jobs give few samples, so p95 and p99 can both be the
slowest request. Values below are medians across fresh server pairs.

```sh
taskset -c 2,3,4,5 python3 t/autovacuum-performance.py --postgres-bin "$PG_C_BINDIR" --samples 3
taskset -c 2,3,4,5 python3 t/autovacuum-performance.py --postgres-bin "$PG_C_BINDIR" \
  --case int4 --case ascii127 --case int2 --seconds 12 --samples 1
```

The scheduler spent about 4 ms flushing the visibility map and another
6–7 ms flushing and installing the catalog. A reader starting a snapshot
during publication can wait for both. The [lazy scan](backend/access/vacuum/vacuumlazy.lisp)
can now include the last map pages in the [catalog WAL batch](backend/storage/wal-catalog-publication.lisp)
when an ordinary automatic heap pass has changed its estimate. An advancing
freeze horizon, heap edits, dead index entries or unrelated pending pages
keep their existing publication boundaries. C also [updates relation statistics at scan completion](../backend/access/heap/vacuumlazy.c#L963).
The single catalog flush here follows pg-lisp's own WAL and catalog format.

Alternating the parent `ee53c85834b` and the change on an otherwise idle
machine gave the following p95/p99 in ms and queries/s. C is the reference
paired with the change. The last column sums query starts across three
range pairs or 21 point pairs. The point cases cover int4, int8, UUID,
127-byte ASCII varchar, int2, date and float8.

| Query | Server | Before | During | After | Queries during |
|---|---|---:|---:|---:|---:|
| Range | C | 1.264/1.376 at 867 | 1.202/1.306 at 908 | 1.195/1.310 at 903 | 297 |
| Range | Parent | 1.931/1.991 at 557 | 12.576/12.576 at 267 | 1.949/2.032 at 550 | 19 |
| Range | Lisp | 1.933/2.055 at 553 | 9.488/9.488 at 287 | 1.958/2.138 at 550 | 17 |
| Point | C | 0.215/0.258 at 5877 | 0.248/0.286 at 5435 | 0.220/0.259 at 5870 | 4057 |
| Point | Parent | 0.286/0.325 at 4313 | 11.427/11.669 at 879 | 0.289/0.333 at 4277 | 334 |
| Point | Lisp | 0.281/0.325 at 4523 | 7.530/7.585 at 1173 | 0.287/0.333 at 4413 | 352 |

The median vacuum duration fell from 25.78 to 19.26 ms for the range and
from 15.25 to 11.08 ms for the points. Every point type improved its median
overlap p99. Synchronous catalog publication still stalls snapshot acquisition.
The range tail is sensitive to competing I/O. With recovery tests running
on the same device, the range p99 rose from 13.16 to 21.92 ms, while the
point p99 fell from 15.64 to 9.22 ms. One date pair reached 3.24× foreground
CPU in that run.

Each CPU figure covers the continuous reader and the scheduling wait.
Linux schedstat gives per-thread CPU for the foreground backend and the
Lisp scheduler, including its other work. C worker CPU includes startup
and any earlier work in that process. The last live sample misses its exit
tail. The cluster estimate sums persistent threads, including the observer,
and adds that C worker once. Other short-lived processes can escape this
estimate. The Lisp allocator and GC totals cover the whole process.
RSS growth includes setup and execution. For C, sum the two persistent
backend peaks and report transient worker peak separately. Shared pages
can count twice.

| Query | Server | Foreground µs/query | Worker ms | Cluster µs/query | Ready/peak/growth MiB | Worker peak MiB |
|---|---|---:|---:|---:|---:|---:|
| Range | C | 938 | 24.42 | 977 | 28.30/97.86/69.56 | 49.38 |
| Range | Lisp | 1601 | 11.76 | 1626 | 151.41/241.95/90.59 | included |
| Point | C | 39.97 | 6.12 | 44.72 | 28.48/54.80/26.43 | 22.80 |
| Point | Lisp | 97.35 | 3.58 | 99.05 | 151.40/178.13/26.87 | included |

All 24 isolated pairs stayed within 2.93× foreground CPU, 2.65× cluster
CPU and 1.45× RSS growth. The Lisp process allocated 40,398 and 15,332
bytes per query with 3.15 and 8.18 ms of GC CPU per run, respectively.

The write phase offers 100 inserts and 100 indexed updates every 100 ms
with an indexed reader active. The script checks update counts, automatic
job completion, final row count and ID sum, and drains both counters.
C uses a one-second launcher interval. Lisp retains its five-second
per-relation retry interval. Adding `--pace-pages 100` models a 2 ms sleep
at safe scan boundaries on the disposable Lisp server, inspired by
[C's delay points](../backend/commands/vacuum.c#L2496). This does not model
all C page costs. The production worker has no new delay. Mandatory vacuum
and its existing [freeze deadline tests](t/autovacuum-freeze.py) retain their
own admission and durability rules.

Each run sustained 12,000 inserts and 12,000 updates over 12 seconds.
Lisp completed two vacuums during load, reached 5,100 dead tuples and
drained in 2.67–2.77 seconds. C completed eleven, peaked at 1,100 dead
tuples or fewer and drained within 0.51 seconds. Pacing brought point p99
from 1.582 to 1.400 ms on varchar and from 0.407 to 0.421 ms on int2.
It lengthened the varchar job from 18.25 to 102.67 ms and the drain to
2.97 seconds. A separate probe crossed a disabled table's mandatory
freeze threshold under write load. Both policies froze its page and
advanced its horizon within half a second. See the traces and replay
checks in `../pg-ha-artifacts/pg-lisp-vacuum-overlap.44YJ55Zx/`.


## P03 autovacuum overlap on the broad bounded range

The strongest explanation for the [8.901× sample](#p03-bounded-range-tail-checks)
is an insert-triggered autovacuum during the 5000 bp LIMIT 10000 query.
The [sampler](t/foreign-key-performance.py#L113) counts all Lisp server
threads and the C session backend. The original observation recorded
8.722 ms versus 0.980 ms C, 386,272 allocated bytes and zero GC. It
did not retain thread IDs. A second spike on that query in `after.jsonl`
split 8.085 ms into 1.767 ms backend, 6.300 ms on a separate thread
and 0.019 ms postmaster. The OS reported the other thread as `sbcl`.

On the same engine, match live SBCL thread names to OS thread IDs and
measure worker CPU with the thread clock. Like [C PostgreSQL](../backend/postmaster/autovacuum.c#L3273),
[pg-lisp](backend/postmaster/autovacuum.lisp#L78) can vacuum on insert count
alone. The first pass ran during the million-row load. Between 244,000
and 739,000 inserts remained after that pass, with zero dead tuples.
The [scheduler](backend/postmaster/maintenance-scheduler.lisp#L145) revisited the table
5.000–5.012 seconds later, during the bounded queries when timings aligned.

For diagnosis only, vary the delay before loading and start the final
probe just before the expected maintenance poll. Keep the SQL, ordered
result checks and autovacuum settings unchanged. Each row summarizes
three fresh server pairs. CPU ratios include the entire Lisp process.

| Timing | SQL backend ms | Scheduler ms | GC ms | CPU / C |
|---|---:|---:|---:|---:|
| Overlap without GC | 1.715–1.863 | 3.922–5.905 | 0 | 4.99–6.95× |
| Immediate repeat | 1.693–1.749 | 0 | 0 | 1.47–1.69× |
| Overlap with GC | 1.699–1.796 | 8.139–10.592 | 2.255–2.517 | 9.41–11.01× |
| Immediate repeat | 1.587–1.676 | 0 | 0 | 1.53–1.62× |

All six overlapping probes enclosed a complete autovacuum job on
`range_workload`. Without GC, heap work consumed 3.757–5.737 ms and
the process allocated 280,256–280,528 bytes during the job. Compared
with the earlier 1000 bp LIMIT 10000 probe, the original sample allocated
280,240 extra bytes and the second spike allocated 280,432 extra bytes.
This reproduces the mechanism but cannot prove which thread ran in the
original interval. Keep the miss in the score. For future diagnosis,
retain per-thread CPU deltas and the maintenance thread ID alongside
the process total. The unaligned instrumented matrix passed 134/135
CPU pairs, missing once on 10 bp LIMIT 100. In
`../pg-ha-artifacts/pg-range-worker.BHzgng`, run `python3 original.py`, `python3 verify.py`,
`python3 aligned.py last` and `python3 aligned.py align`.

## P03 bounded range tail checks

The [window qualification](BENCHMARKING.md#suite-v1-after-window-peer-and-projection-changes)
at `92a95349b14` had three individual P03 misses. All three phases
passed every sample in six subsequent full [million-row matrices](t/range-reference.py)
on the same engine and harness. Each matrix used three fresh server pairs,
checked the ordered rows, and retained all 45 phases. Plan shapes matched
the qualification after removing costs and row estimates.

| Bounded range | Original worst CPU | Follow-up median CPU | Follow-up worst CPU | CPU ≤3× |
|---|---:|---:|---:|---:|
| 1 bp, LIMIT 10 | 3.858× | 1.562× | 1.982× | 18/18 |
| 100 bp, LIMIT 10000 | 5.498× | 1.696× | 1.929× | 18/18 |
| 1000 bp, LIMIT 10000 | 3.256× | 1.667× | 2.027× | 18/18 |

With P03 pinned to CPU 9 the standalone matrix passed 135/135 CPU
pairs. The previous qualification ran the index reference on CPU 8,
which shares a core with CPU 9 in the guest topology. Running that job
on CPUs 8, 12, 12 and 8 in turn yielded 270/270 P03 CPU passes at each
placement. Sharing a core alone did not reproduce the original misses.

The sixth matrix ran alongside all three other reference groups on
distinct cores. It passed 134/135 CPU pairs. The 5000 bp LIMIT 10000
case missed once at 8.901× with zero measured GC. Across the six
matrices CPU passed 809/810 pairs and RSS growth passed 810/810.
Independent maxima in MiB were 156.45 ready, 269.23 peak and 112.89
growth for Lisp and 14.16 ready, 109.13 peak and 95.03 growth for C.

The four-group confirmation passed 121/121 CPU medians, 361/363 CPU
pairs and 363/363 RSS growth pairs. The other CPU miss was P01 serial
mixed at 4.373×. C failed to start partway through the index group.
The archive retains its partial log and the full replacement index run.
These results leave the frozen Suite v1 score unchanged.

For a separate diagnostic, keep each of three fresh server pairs after
the normal range matrix. Repeat the 15 bounded queries ten times with
the same EXPLAIN, warmup and row checks. Retain the thread contributions
from the existing CPU snapshots. The middle run overlapped other reference
jobs for part of its duration.

| Diagnostic | Three target phases ≤3× CPU | All bounded pairs ≤3× CPU |
|---|---:|---:|
| Standalone before | 90/90 | 449/450 |
| Overlapping | 85/90 | 425/450 |
| Standalone after | 90/90 | 446/450 |

No miss recorded GC. The backend thread alone exceeded the limit in
22 of the 25 misses in the overlapping run. The same run showed slow
periods spanning multiple query shapes. The measurements do not identify
an executor bottleneck or establish the cause of the original spikes.
For a standalone check, keep other reference jobs off the host until
the range run finishes. Keep any concurrent observations in the report.

In `../pg-ha-artifacts/pg-range-tails.EjyMoa`, run `python3 verify.py`,
`python3 aggregate.py` and `python3 diagnostic.py threads loaded after`.
The original records are in `prior.jsonl`. The placement sequence and
four-group commands are in `crossover.sh` and `confirm.sh`.

## P02 shared sort key extraction

PostgreSQL [extracts the leading key from the input slot](../backend/utils/sort/tuplesortvariants.c#L748)
before advancing. On `c90ca2aff48`, sampling the rows-only sort put
19 of 272 samples in or below SBCL's generic vector mapping routine.
Full sorts now size the key vector once per plan invocation and use
the [bounded sort loop](backend/executor/exec_order.lisp) to fill each
row's vector. Output keys read the projection. Bare columns read the
source directly when present. Computed expressions and missing sources
still use the evaluator. Bounded sorts keep their reusable candidate.

A prototype with a separate expression vector won 38/40 same-server
comparisons. The shared loop avoids keeping a second representation of
the order list. Compare separate warm builds on CPU 9 with five ABBA
blocks per mode, 48 executions of the 2,048-row sort per observation.
Changes are medians of paired differences. The last column uses separate
fresh C comparisons with 12 executions per observation.

| Mode | CPU wins | CPU | Wall | Median CPU/C before → after |
|---|---:|---:|---:|---:|
| Plain | 7/10 | −4.60% | +0.52% | 1.737× → 1.681× |
| Rows | 7/10 | −11.97% | −9.15% | 2.152× → 1.950× |
| Counters | 10/10 | −9.95% | −7.89% | 2.103× → 2.031× |
| Timing | 8/10 | −6.00% | −4.37% | 2.375× → 2.149× |

Across 40 comparisons CPU fell 7.00%, wall 4.61% and allocation was
flat. Fresh runs passed 12/12 CPU pairs at 3× and 4 → 7 at 2×.
All RSS growth pairs met 2×. Candidate and C maximum absolute peaks
were 160,488 and 18,416 KiB, with growth of 428 and 3,904 KiB.
All 16 wire results matched C. The 48 EXPLAIN pairs checked row counts,
timing and child instrumentation. External merge under 64 KiB returned
the same 4,096 rows on both engines.

The full P03 range matrix checked ordered rows and plan shape. CPU
pairs at 3× rose from 133 to 135/135 and at 2× from 124 to 127.
All 45 medians met 2× after the change, up from 42. Every RSS growth
pair met 2×. Maximum absolute peaks were 275,484 and 99,884 KiB for
Lisp and C, with growth of 115,344 and 85,492 KiB. Among the 90
sorted pairs, Lisp CPU rose 2.27% and C rose 1.05% between runs.
Alternating the same two builds on CPU 16 for two ABBA blocks per
case reversed the sign. Sorted ranges won 84/120 (−1.80% CPU)
and the ordered index control won 34/60 (−1.53%). The small shifts
give no clear evidence of a change in LIMIT cost.

The independent serial `workload-reference.py` run passed 90/90 CPU
pairs at 3× and 66/90 at 2×. P02 sort medians were 1.730/1.946/
2.112/2.144× in table order. RSS growth passed 90/90 at 2×. Maximum
absolute peaks were 165,396 and 29,792 KiB with growth of 5,360 and
15,352 KiB for Lisp and C. Run `bash check.sh` in the local archive
`../pg-ha-artifacts/pg-sort-p02.ST1Bsg` to reproduce the reports.
These diagnostics leave the frozen Suite v1 score unchanged.

## P02 terminal sort projections

PostgreSQL's [tuplesort_puttupleslot](../backend/utils/sort/tuplesortvariants.c#L748)
copies a minimal tuple and extracts its leading key before the scan advances.
For a terminal sequential scan with bare projected columns and column or
output keys, pg-lisp keeps a fresh output vector and evaluated keys. It binds
column positions once and reuses the scan vector and the pair linking it to
the projection. Hidden keys still read the source row. Keep separate scan
and projection instrumentation. Deferred expressions, window junk, origin
capture, DISTINCT and consumers of sort items retain their existing paths.

Against `9bf3d0b7876`, run five ABBA cycles on CPU 9 with two warm builds.
Each observation sorts 2,048 rows 48 times by descending hidden group and
ascending ID. Changes are medians of paired differences relative to baseline.

| Mode | CPU wins | CPU | Allocated | Elapsed |
| --- | ---: | ---: | ---: | ---: |
| Plain | 7/10 | −7.98% | −19.18% | −1.49% |
| Rows | 7/10 | −7.63% | −19.15% | −6.36% |
| Counters | 9/10 | −7.80% | −18.82% | −3.15% |
| Timing | 9/10 | −7.26% | −18.83% | −5.85% |

The same-server prototype won 39/40. Separate fresh runs with 12 executions
per sample improved from 3 to 9 of 12 pairs within 2× C. All met 3× CPU
and 2× RSS growth. Median CPU ratios in table order moved from
1.761/2.306/2.405/2.649× to 1.843/1.875/1.967/1.828×. Both servers varied.
Lisp CPU medians moved from 17.19/12.30/12.92/16.11 ms to
17.02/14.29/14.56/16.93 ms, so use alternating measurements for attribution.
Candidate maximum growth was 424/3,912 KiB and absolute peaks were
160,588/18,364 KiB (Lisp/C).

The independent serial `workload-reference.py` run on CPU 11 passed 30/30
CPU medians and 89/90 pairs at 3×. Indexed INSERT peaked at 3.025× with a
2.339× median. P02 sort medians were 1.507/2.282/2.064/2.448×. All 90 RSS
pairs met 2× with maximum growth of 5,200/15,360 KiB and absolute peaks of
165,180/29,756 KiB (Lisp/C). The 16 wire results matched C and 48 EXPLAIN
pairs passed instrumentation checks. With 64 KiB of work memory both engines
reported external merge and returned the same 4,096 rows with duplicate
outputs and a hidden leading key. The scripts and measurements are in
`../pg-ha-artifacts/pg-sort-projection.essMip`. Suite v1 is unchanged.

## P02 shared visibility readers

Move the [ANALYZE loop](BENCHMARKING-storage.md#analyze-visibility-loop)
inline declarations to [heap-page-item-visibility](backend/access/heap/heap_visibility.lisp).
Scalar reductions, fixed-key batches and cursors can now inline the same
checked XID and infomask loads. Like PostgreSQL's [page_collect_tuples](../backend/access/heap/heapam.c#L595),
this gives the compiler visibility into the tuple loop. Keep the existing
snapshot checks, status caches, bounds checks and portable fallbacks.
The offset is the 15-bit field from [the line pointer](backend/storage/bufpage.lisp#L213).
Its type alone cannot prove that a page contains the requested bytes.
The all-visible DELETE shortcut uses a separate reader and is unchanged.

Against `7cf8aaac233`, alternate the order of two warm Lisp servers
around a C measurement. Each batch runs 16 queries over 8,192 rows.
Run mixed, isolated, types and scales on CPU 9 and float, sums, prefix
and wide on CPU 12. Count each query within its own fixture, even when
two fixtures use the same label. Isolated numeric and varying scales
repeat the same three queries with 16 and eight samples respectively.
The first five groups below retain
the [integer transition comparison](#p02-direct-integer-transitions)
control set. The supplemental runs leave Suite v1 unchanged.

| Group | CPU wins | Median paired CPU | CPU ≤3× before → after | CPU ≤2× before → after |
|---|---:|---:|---:|---:|
| Mixed extrema | 28/32 | −9.55% | 31 → 31 | 6 → 8 |
| Isolated numeric | 34/48 | −1.24% | 48 → 48 | 13 → 14 |
| Timed integer | 25/36 | −2.29% | 36 → 36 | 2 → 5 |
| Varying scales | 19/24 | −2.83% | 23 → 24 | 7 → 7 |
| Float extrema and sums | 47/48 | −9.49% | 47 → 47 | 22 → 41 |
| Nullable float sums | 44/48 | −7.41% | 48 → 48 | 3 → 18 |
| Integer prefix | 44/48 | −5.51% | 48 → 48 | 16 → 24 |
| Wide columns | 48/48 | −7.47% | 48 → 48 | 15 → 41 |
| Total | 289/332 | −5.75% | 329 → 330 | 84 → 158 |

All 28 group-specific CPU medians met 3× on both builds, with six → eleven at 2×.
The two remaining misses recorded about 4 ms of GC each. Median paired
allocation changed by less than 0.01%. All 332 RSS growth pairs met 2×
on both builds. Maximum peak / growth in KiB was 163,756 / 4,144 →
164,416 / 4,460 for Lisp and 19,160 / 4,828 for C.

All six timed plans matched the parent after excluding times. The
initial build without the offset declaration won 293/332 but failed
test compilation when SBCL inferred an invalid index in the fallback
load. Timed bigint extrema rose 9.68% there and fell 4.40% in a
reverse-order check. On the corrected build this case changed −0.06%.
Strict compilation, 2,631 unit tests, 1,178 legacy checks, portal
snapshots, 135 seeded ANALYZE comparisons, crash replay of numeric and
JSONB values, JSONB index checks and shutdown passed.

Fresh P01–P03, P04 and P05.join controls passed 90/90, 113/114
and 45/45 CPU pairs at 3×. At 2× they passed 55, 105 and 37 pairs
respectively. All 83 CPU medians met 3×. The 1% partial expression
lookup reached 3.267× once without measured GC, with a 1.550× median.
All 249 RSS growth pairs met 2×. Maximum peak / growth in KiB was
172,508 / 12,600 for Lisp and 31,588 / 17,092 for C.

Archive `../pg-ha-artifacts/pg-visibility-readers.u0WrCb` keeps the
initial measurements at the top level. For the corrected build run
`bash report.sh`, `python3 check.py` and `python3 controlstats.py controls.jsonl`
in its `checked` directory. The report counts each group separately.

## P04 concurrent fixed-width index builds

The initial MVCC scan can pass a single fixed-width key and its heap
location to the batch inserter. The scalar reader handles canonical
rows directly and deforms irregular rows through the requested slot.
It preserves false and SQL NULL as separate values. The inserter
can rely on the scan's snapshot check for the incoming key. It still
checks conflicting entries when keys arrive out of order. Partial,
expression and multicolumn indexes retain the tuple path. As in
[heapam_index_build_range_scan](../backend/access/heap/heapam_handler.c#L1135)
and [validate_index](../backend/catalog/index.c#L3473), the initial scan
and validation of concurrent changes remain separate.

On CPU 9, alternate the original functions from `764d9c4de68` and the
compiled candidate in four ABBA blocks per case on one server per
fixture group. Each build starts with a 4,000-row heap. The partial
control indexes 400 rows. Each case checks a lookup before dropping
the index. The first two cases use the P04 integer and
varchar(100) layout. The remaining cases use bigint, a payload and
a trailing integer. Changes are medians of paired ratios.

| Key and layout | CPU wins | CPU change | Allocation change |
|---|---:|---:|---:|
| Integer unique | 8/8 | −19.71% | −30.19% |
| Integer four groups | 8/8 | −18.15% | −30.88% |
| Bigint unique | 8/8 | −20.01% | −25.63% |
| Bigint four groups | 6/8 | −20.00% | −30.17% |
| Bigint with integer payload | 8/8 | −19.83% | −25.98% |
| Bigint with 500-byte payload | 8/8 | −19.24% | −25.82% |
| Trailing integer after text | 7/8 | −8.34% | −25.98% |
| Partial expression control | 5/8 | −4.38% | −0.34% |

Across the seven affected cases, CPU fell 17.79% with 53/56 wins,
allocation fell 26.92% with 56/56 wins and elapsed time fell 15.62%.

The supplemental P04 run on CPU 8 moved the two concurrent creation
medians from 2.431× to 1.973× C and 2.107× to 1.609× C. All six
creation pairs passed 3×. Across P04 all 38 CPU medians passed 3×,
while pairs fell from 112 to 111 of 114 at 3× and from 98 to 85 at 2×.
The three misses were outside concurrent creation. At 10% selectivity
one lookup took 2.626 ms against 0.773 ms in C. At 90% the third build
and lookup took 6.001 and 4.997 ms in Lisp. None recorded GC. Across
96 expression samples matched by phase and sample number, median CPU
fell 3.2% in Lisp and 5.8% in C between runs. These are separate runs,
so use the alternating comparisons above to estimate the change.
All 114 RSS growth pairs passed 2×. Maximum absolute RSS was 172,744
KiB in Lisp and 31,524 KiB in C. Maximum growth above ready was 12,988
and 17,216 KiB respectively.

Strict compilation, 2,632 unit tests, 1,178 legacy checks, portal
snapshots, expression DDL, concurrent writes, cancellation, crash
recovery and physical and logical replay passed. Twelve comparisons
with C covered out-of-order duplicate and distinct keys and both NULL
uniqueness rules at three integer widths. Archive
`../pg-ha-artifacts/pg-concurrent-keys.AoA5DR` contains the harnesses,
raw measurements and checks. Suite v1 is unchanged.

## P04 partial index builds on variable rows

PostgreSQL checks the predicate before forming index values in
[heapam_handler.c](../backend/access/heap/heapam_handler.c).
pg-lisp already deferred external fetches, but still decoded all 1,000
heap tuples for ten qualifying rows in each external build. The initial
scan can now test a fixed integer prefix using the scan executor's
adaptive page predicate. The ordinary path rules out aborted layouts
first. Concurrent creation checks snapshot visibility first and keeps
its validation scan unchanged. Survivors and uncertain layouts still
go through the full predicate and key checks.

On CPU 9, alternating the two scan functions on one server gave these
paired median changes over 12 builds per arm after one warm pair.
Both arms used the same heap decoder. Each build checked a present
and an absent key. Allocation fell in all 24 comparisons.

| External build | CPU wins | CPU change | Allocation change | Fresh median vs C, previous → current |
|---|---:|---:|---:|---:|
| Ordinary | 12/12 | −30.39% | −34.32% | 2.888× → 1.869× |
| Concurrent | 10/12 | −25.27% | −28.81% | 2.294× → 1.681× |

Eleven pairs per mode recorded zero GC in both arms. Their CPU changes
were −28.59% and −24.00% respectively. The table includes every pair.

On CPU 8, the separate 38-phase index comparison held all 38 medians
within 3× and moved from 112 to 114 of 114 pairs. At 2×, CPU medians
rose from 31 to 34 and pairs from 88 to 94. External builds accounted
for five additional 2× pairs. The 10% partial lookup also moved from
2.691× to 1.883× without a lookup change. All 114 RSS growth pairs
met 2×. Absolute peak Lisp / C RSS was 172,708 / 31,412 KiB and
maximum growth above ready was 12,640 / 17,088 KiB.

Archive `../pg-ha-artifacts/pg-build-filter.a1fDRg` contains the paired
and fresh records, scripts and comparison against `pg-state-suite.OOPmOt`.
Six unique build checks across int2, int4 and int8 matched C for
excluded duplicates, NULLs and conflicts. The expression differential,
concurrent DDL, crash and cancellation, physical replay and logical
replication passed. Strict compilation, 2,628 unit test heads and
1,178 legacy checks passed. These supplemental results leave the
frozen Suite v1 score unchanged.

## P08 tracked prepared reads

With statement statistics installed, Bind used to analyze, fingerprint
and plan every lookup. Keep the analyzed query ID with the validated
parameter scan and start an independent observation per portal. Like
[CheckCachedPlan](../../src/backend/utils/cache/plancache.c), the lookup
checks dependencies on both sides of reader registration. Planning
timing still forces fresh planning. A warm Bind publishes its ID after
successful installation, so activity can show a null ID during an
admission wait. A cold Bind publishes it before admission.

Against `5614ec7d6a3`, two warmed servers on CPU 5 alternated in ABBA
order. Each batch did 768 hits or misses against 50,000 int4 or
varchar(127) keys. Six pairs per case included GC. CPU times are
medians in ms and percentages are medians of paired changes.

| Tracking enabled | CPU before → after | CPU | Elapsed | Allocation | CPU wins |
|---|---:|---:|---:|---:|---:|
| Serial | 135.15 → 69.01 | −49.52% | −25.02% | −79.77% | 24/24 |
| Pipeline 32 | 47.48 → 15.50 | −66.79% | −55.78% | −80.15% | 24/24 |

Allocation fell from 11,109 to 2,238 bytes per read and total GC CPU
from 33.61 to 10.63 ms. Query IDs, text, plan counts, calls and rows matched.
Fresh comparisons ran the ten prepared and pipelined P08 jobs on CPUs
6, 8, 10, 12 and 14. Only Lisp tracking varied. C used the standard
fixture. Each key type, depth and hit/miss combination had three
3,000-read samples. These supplemental results leave Suite v1 unchanged.

| Tracking and build | CPU medians ≤3× | CPU pairs ≤3× | CPU pairs ≤2× | Growth pairs ≤2× | Max growth KiB Lisp / C | Absolute peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|---:|
| On before | 1/20 | 3/60 | 0/60 | 60/60 | 36,312 / 34,280 | 196,352 / 48,936 |
| On after | 18/20 | 53/60 | 26/60 | 60/60 | 36,936 / 34,288 | 217,328 / 48,944 |
| Off before | 19/20 | 56/60 | 27/60 | 60/60 | 35,384 / 34,164 | 195,416 / 48,740 |
| Off after | 18/20 | 55/60 | 25/60 | 54/60 | 161,864 / 34,288 | 344,976 / 48,948 |

Tracked CPU fell in 60/60 fresh pairs, median −54.58%. Pipeline misses
on int4 and UUID remained at 3.41× and 3.23× C. Untracked CPU rose
4.37% with 27/60 wins. All six growth misses came from a single UUID
serial server. Separate ABBA checks of UUID serial, UUID pipeline and
text pipeline passed 36/36 growth pairs at 2× on both builds. UUID
serial growth peaked at 16,232 / 16,040 KiB before / after. CPU pairs
at 3× moved from 32 to 31 of 36, with UUID pipeline down three and
text pipeline up two. The initial growth spike remains unexplained.

Untracked warm CPU rose 3.86% on CPU 3 and 13.86% with startup order
reversed on CPU 10. Median paired allocation was flat. To separate
process variation, CPU 10 ran two copies of each build in forward and
reverse order within each round. The two baseline copies differed by
4.00% and the candidate copies by 5.94%. Summing CPU by build within
each round gave 12/24 wins and +0.24% median change, −1.93% serial
and +3.18% pipelined. Keep untracked UUID and pipeline CPU under review.

Strict compilation, 2,585 Rove heads, 1,178 legacy checks, portal
snapshots, tracked invalidation and statement statistics passed.
The [wire regression](t/statement-statistics.py) checks simultaneous
portals, suspension, resource attribution, activity IDs, planning
timing and tracking suppression. The archive is
`../pg-ha-artifacts/pg-tracked-bind.zL0Sxo`.

## P01 tracked point reads

Two qualifications measured 15,128 allocated bytes per simple point
read with statement statistics enabled and 3,716 with them disabled.
Enabling statistics skipped the validated literal scan cache. The
backend now fingerprints the analyzed query before parameterization
and keeps its ID with the plan. Each execution starts a new observation
with the current message's text, like the executor hook in
[pg_stat_statements](../../contrib/pg_stat_statements/pg_stat_statements.c).
The cache checks the full syntax, literal type, source, catalog
generation and reader registration. Requests for planning statistics
still analyze and plan each query. Extended protocol Bind is unchanged.

Against `59622c544e3`, two warmed servers on CPU 10 alternated in
ABBA order for eight pairs per case. Each batch used 2,048 table rows
and either 768 lookups or 192 transactions with one lookup and one
UPDATE each. Four-client cases used persistent connections. The
query IDs, normalized text, plan counts, calls and rows matched across arms.
CPU times are medians in ms including GC. Percentages are medians of
paired changes.

| Tracking enabled | CPU before → after | CPU | Elapsed | Allocation | CPU wins |
|---|---:|---:|---:|---:|---:|
| Serial reads | 105.60 → 69.60 | −33.11% | −21.74% | −60.89% | 8/8 |
| Four-client reads | 83.49 → 44.40 | −47.56% | −34.83% | −60.87% | 8/8 |
| Serial mixed | 100.18 → 90.29 | −8.73% | −2.38% | −26.37% | 7/8 |
| Four-client mixed | 77.88 → 63.98 | −19.13% | −15.86% | −27.66% | 7/8 |

Allocation fell in 32/32 pairs. Median serial read allocation fell
from 14,580 to 5,710 bytes per query. Total GC CPU fell from 31.89
to 10.69 ms. With tracking disabled on CPU 8, median paired CPU
changes in the same order were +1.03%, −13.49%, −5.88% and +4.02%.
Allocation changes stayed within 1%. Four-client mixed won only
3/8 untracked pairs. Its fresh median ratio fell from 2.109× to
1.814× C, while median CPU rose from 68.13 to 68.81 ms on Lisp
and from 34.80 to 36.13 ms on C. Keep this control in future runs.

Fresh [workload comparisons](t/workload-reference.py) used CPUs 6
and 12, three pairs per case and revision. Only Lisp enabled
statement statistics in the tracked comparisons. C used its usual
configuration. Each pair checked results including final mixed rows.

| Workload | Tracked CPU × C before → after | Untracked CPU × C before → after |
|---|---:|---:|
| Serial reads | 2.284 → 1.758 | 1.261 → 1.165 |
| Four-client reads | 2.306 → 1.157 | 1.004 → 0.985 |
| Serial mixed | 2.869 → 2.317 | 2.166 → 2.261 |
| Four-client mixed | 2.641 → 2.181 | 2.109 → 1.814 |

Tracked CPU passed 12/12 at 3× and 6/12 at 2×, previously 11 and
zero. Untracked CPU passed 12/12 and 10/12, previously 12 and eight.
All 24 RSS growth pairs met 2× in each revision. Tracked candidate
maximum peak / growth in KiB was 160,744 / 508 on Lisp and 70,136 /
18,712 on C, summing four C backends in concurrent cases.

Independent P08 simple hit and miss batches used the five existing
key types, 50,000 rows and three samples of 3,000 reads on CPUs 4,
7 and 10. Tracked Lisp CPU fell in 30/30 comparisons, median −35.75%.
CPU pairs at 2× rose from 0 to 30, with medians of 1.457–1.759×.
Untracked CPU stayed at 30/30 and RSS growth passed 2× throughout.
Tracked maximum peak / growth was 196,252 / 36,552 KiB on Lisp
and 48,908 / 34,260 on C. Suite v1 scoring is unchanged.

Archive `../pg-ha-artifacts/pg-tracked.CWclFI` contains raw records,
checks and scripts. Strict compilation, 2,585 Rove tests, 1,178
legacy checks, portal lifecycle and statement statistics passed.

## P03 indexed scalar top-N input

The supplemental equality index forces a scan on tenant alone. At 50%
selectivity it visits 500,000 candidates for ten results. PostgreSQL uses
a [bitmap heap scan](../backend/executor/nodeBitmapHeapscan.c) here.
On CPU 9 the Lisp index scan took about 105 ms against 66 ms for a
sequential scan. Reversing the sort order saved about 20 ms on each.
Sampling attributed 45% of index CPU to the scan iterator including
15% in fixed-row decoding. Sorting alone did not explain the gap.

The [index iterator](backend/executor/exec_index_iterator.lisp) can now feed
one integer column directly to a bounded sort after checking visibility.
It removes exact index equalities with the ordinary filter's proof.
If the remaining comparisons all use the projected column, one read
supplies both bounds and the output. Noncanonical tuples still use
row deformation. Unsupported predicates retain the ordinary iterator.

The first version rechecked tenant and cost 17.8% CPU on selective
probes. The final build alternated ordinary and fused input on one
server, with a warmup pair and three ABBA blocks per case. Every result
was checked. Across six cases CPU improved in 22/36 pairs with a
median change of −12.6% and allocation changed −0.25%. Both broad
cases improved in all 12 pairs. At 1, 10 and 100 basis points the
median CPU change was +1.86% across 18 pairs, versus −0.70% before
the final reader refactor. The 16,000-row smallint, bigint, nullable
and wide varchar controls used BAAB blocks of 20 queries. CPU improved
in 36/48 pairs with median changes of −28.8% CPU and −73.3% allocation.

Three fresh server pairs ran the full [range matrix](t/range-reference.py).
Compared with the [last qualification](BENCHMARKING.md#suite-v1-after-aggregate-and-indexed-insert-changes),
all 135 plans per engine matched after stripping estimates.

| CPU | Medians ≤3× | Complete phases ≤3× | Pairs ≤3× | Medians ≤2× | Complete phases ≤2× | Pairs ≤2× |
|---|---:|---:|---:|---:|---:|---:|
| Previous | 44/45 | 44/45 | 133/135 | 38/45 | 25/45 | 107/135 |
| Current | 45/45 | 43/45 | 133/135 | 44/45 | 35/45 | 124/135 |

All 45 equality pairs met 2×. At 5,000 basis points the medians for
LIMIT 10, 100 and 10000 moved from 3.189×, 2.139× and 1.563× to
1.630×, 1.269× and 1.102×. For LIMIT 10, median Lisp CPU dropped
from 125.5 to 72.2 ms and C rose from 41.4 to 45.5 ms.
The two 3× misses came from ordered composite scans without a sort.
At 1 and 5,000 basis points with LIMIT 10 the medians were 1.243×
and 1.717×, with worst pairs of 41.071× and 5.617×. Neither recorded
GC CPU. All 135 RSS growth pairs met 2×. Maximum peak / growth in
KiB was 267,040 / 107,288 for Lisp and 99,520 / 85,008 for C.

Archive `../pg-ha-artifacts/pg-equality.Q2uh9m` includes the profiles,
paired trials, reference records and recovery checks. Suite v1 is unchanged.

## P02 direct integer transitions

Bind integer SUM, MIN, MAX and counts to fixed field offsets. The
executor checks the layout once and shares it with the generic reader
if any transition declines. Canonical counts skip value loads. Short
and NULL-bearing tuples use the existing prefix decoder. SUM follows
PostgreSQL's `int2_sum` and `int4_sum` checked bigint transition.
Bigint SUM retains the numeric accumulator.

Archive `pg-int-reduce.OS7TBd` compares separate parent and revised
servers against C. Each row has 16 matched batches of 16 queries over
8,192 rows. The prefix queries have staggered NULLs and trailing text.
The wide holdout uses bigint near both limits, int4, int2 and float8.
CPU/C medians and paired deltas are independent.

| Query | Median CPU/C before → after | Paired CPU | Allocation | Within 3× |
|---|---|---|---|---|
| Prefix sums and COUNT(*) | 2.49 → 2.20 | −11.00% | −0.05% | 11 → 16 |
| Prefix extrema and counts | 2.30 → 1.84 | −17.54% | +0.01% | 13 → 16 |
| Prefix column counts | 2.49 → 1.71 | −32.77% | 0.00% | 15 → 16 |
| Wide mixed sums and count | 3.18 → 2.27 | −22.41% | −86.71% | 7 → 14 |
| Wide extrema and count | 2.77 → 1.99 | −28.30% | −70.20% | 11 → 16 |
| Wide counts | 2.62 → 1.93 | −22.15% | −81.15% | 13 → 15 |

The intermediate build boxed the same bigint for both MIN and MAX,
raising allocation 70.66%. Direct signed loads and a signed 64-bit
accumulator reduced the final wide extrema batch from 2,620,608 to
780,928 bytes. Across all six queries 87/96 CPU pairs improved, with
median savings of 23.53% CPU and 17.41% elapsed. Passes rose from
70 to 93 at 3× CPU and from 11 to 51 at 2×. Both builds passed 96/96
at 2× RSS growth. Maximum growth was 2,480/3,088/4,160 KiB and
absolute peaks were 163,276/163,488/18,564 KiB (parent/revised/C).

The five existing control groups moved from 174 to 172/188 at 3×
CPU and 29 to 35 at 2×. Both passed 188/188 at 2× RSS growth.
The six timed integer plans matched. Timed integer CPU fell 2.48%
in separate servers and rose 0.93% switching reducers in one server.
The same in-process check measured −1.47% for floating queries and
−2.46% for varying-scale numeric queries. The previous 64 floating
SUM pairs moved from 63 to 62 at 3× and 35 to 40 at 2× CPU.

Fresh P01–P05 controls passed 83/83 CPU medians and 242/249 pairs
at 3×, with 132 pairs at 2×. P01 missed once each on aggregate and
indexed insert. P04 missed once at each sequential expression lookup
selectivity. P05 missed once each on text and parameterized index joins.
All 249 RSS growth pairs passed 2×. Maximum growth was 11,872/17,088
KiB and absolute peaks were 172,072/31,516 KiB (Lisp/C). These are
supplemental diagnostics. The frozen Suite v1 scoreboard is unchanged.

## P02 typed floating sums

PostgreSQL uses `float4pl` and `float8pl` for SUM. Read canonical
fixed-width fields into accumulators at the input precision and mask
traps once per page. The first non-NULL input initializes each total,
including negative zero. Later additions check overflow in physical
row and descriptor order. NULL-bearing and short tuples share the
prefix decoder. Filters, instrumentation and other transitions keep
the general executor.

Archive `pg-float-reduce.JblMtR` compares separate parent and revised
servers against C. Each row has 16 matched batches of 16 queries on
8,192 rows. The last three use staggered NULLs and trailing text.
Paired changes and CPU/C medians are computed independently.

| Query | Median CPU/C before → after | Paired CPU | Allocation | Within 3× |
|---|---|---|---|---|
| Float4 and float8 sums, COUNT(*) | 3.62 → 1.71 | −52.03% | −89.79% | 3 → 16 |
| Float4 sum | 2.80 → 2.05 | −26.12% | −0.12% | 13 → 16 |
| Float8 sum | 2.99 → 2.19 | −25.33% | −85.00% | 8 → 16 |
| Reordered sums and two column counts | 3.59 → 2.11 | −39.80% | −81.22% | 0 → 16 |

All 64 batches used less CPU and 63 took less elapsed time. CPU passes
rose from 24 to 64 at 3× and from 3 to 24 at 2×. Both builds passed
64/64 at 2× RSS growth. Maximum growth was 3,192/3,556/4,120 KiB
(parent/revised/C), with absolute peaks of 164,392/163,928/18,648 KiB.
The original dual SUM batch dropped from 4,454,056 to 454,576 bytes
allocated. C comparisons covered NULLs, infinities, NaNs, three
overflow cases and timed scan counters.

The five existing groups, including the first SUM row, moved from
150 to 169/188 at 3× CPU and 16 to 36 at 2×. Both passed 188/188
at 2× RSS growth. Float8 extrema on mixed rows slowed 6.79% to
2.74×, while the separate float8 extrema control improved 3.87%
to 2.51×. Neither runs the new transitions. All six timed integer
plans matched. The integer prefix holdout passed 34/48 CPU pairs
at 3× and all 48 at 2× RSS growth.

Fresh P01–P05 controls passed 80/83 CPU medians and 242/249 pairs
at 3× (131 pairs at 2×). A startup failure after ten complete pairs
left those observations intact. The remaining cases resumed with the
first missing pair. P01–P04 passed 204/204 at 3×. P05 missed seven
pairs and three medians. Projection, parameterized index and right
join measured 3.30×, 4.33× and 3.59×. Separate paired checks passed
35/36 for both builds, with revised medians of 2.15×, 2.18× and 2.12×.
All 249 RSS growth pairs passed 2×. Maximum growth was 12,032/17,068
KiB and absolute peaks were 172,112/31,588 KiB (Lisp/C). These
diagnostics leave the frozen Suite v1 scoreboard unchanged.

## P02 multiple aggregate input columns

Following PostgreSQL's `ExecBuildAggTrans`, bind direct arguments before
scanning. The unfiltered scalar reducer now reuses a fixed-width prefix
through the last requested column. Each transition reads its own slot,
including repeated and reordered inputs. COUNT(*) advances on every row.
NULL-bearing and physically shorter tuples use the general decoder through
the same boundary. Variable-width prefixes retain the ordinary executor.

Archive `pg-multi-agg.ZAuZQy` compares separate parent and revised servers
around C. Each row below has 16 matched batches of 16 queries on 8,192
rows. The integer holdout combines int2, int4 and int8 with staggered
NULLs and trailing text. CPU/C medians and paired deltas are independent.

| Query | Median CPU/C before → after | Paired CPU | Allocation | Within 3× |
|---|---|---|---|---|
| Float4 and float8 sums, COUNT(*) | 5.44 → 4.20 | −25.03% | −48.70% | 0 → 0 |
| Int2 and int4 sums, COUNT(*) | 7.60 → 3.57 | −54.05% | −96.50% | 0 → 5 |
| Reordered extrema and counts | 6.81 → 2.62 | −57.65% | −95.58% | 0 → 10 |
| Three column counts | 7.42 → 2.76 | −63.07% | −96.25% | 0 → 10 |

Floating sums improved CPU in 15/16 batches and elapsed time by 20.67%
at the median. The profile now places 56.8% of allocation samples in
float8 reads and 36.3% in addition. The integer holdout improved all 48
batches, cutting median elapsed time by 51.62%. Passes rose from zero
to 25 at 3× and one at 2×. All 48 RSS growth pairs passed 2× for
both builds. Maximum growth was 4,520/1,148/4,100 KiB (parent/revised/C)
and absolute peaks were 165,624/161,448/18,568 KiB.

The five existing paired groups moved from 149 to 151/188 at 3× CPU
and 29 to 26 at 2×. Both builds passed 188/188 at 2× RSS growth.
The 48 varying-scale controls slowed 7.76% across separate processes,
while the 24-pair set changed −0.22%. Alternating the reducer functions
within one server gave −0.82% overall and 48/48 at 3× in both arms.
SUM still took 6.83% more CPU with 18.48 ms of GC versus zero, while
AVG took 4.38% less. Timed integer controls kept all six warm plans.
Empty scans, NULLs, repeated inputs, scan counters and three overflow
queries agreed with C.

Independent P01–P05 controls passed 82/83 CPU medians and 237/249
pairs at 3× (118 at 2×). The int4 projection join missed all three pairs
with a median of 3.47×. Its separate paired check passed 12/12 for both
builds, moving from 2.38× to 2.27×. All 249 RSS growth pairs passed
2×. Peak growth was 11,940/17,152 KiB with absolute peaks of
172,196/31,536 KiB (Lisp/C). Suite v1 remains unchanged.

## P02 direct heap float loads

PostgreSQL's `DatumGetFloat8` reinterprets the stored bits. On x86-64
the heap readers use the existing bounded pinned load to fetch either
float width directly. Other architectures and displaced vectors retain
the word decoder. This avoids boxing the unsigned 64-bit intermediate.
The float8 mixed-row allocation profile went from 270/611 samples in
unsigned bignum allocation to zero of 373.

Local archive `pg-float-heap.AWiPxI` uses separate servers built from the
parent and revised sources because the readers are inlined. The harness verifies their
working directories and alternates both around one C sample. Each batch
runs 16 queries on 8,192 nullable rows and checks results against C.
Medians of CPU/C and paired percent changes are calculated separately.

| Query | Median CPU/C before → after | Paired CPU | Allocation | Within 3× |
|---|---|---|---|---|
| Mixed float8 MIN/MAX, COUNT(column) | 3.14 → 2.99 | −8.74% | −44.93% | 3 → 4/8 |
| Float4 MIN/MAX, COUNT(column) | 2.92 → 2.30 | −18.18% | −0.04% | 9 → 13/16 |
| Float8 MIN/MAX, COUNT(column) | 2.73 → 2.78 | −5.05% | −54.91% | 12 → 11/16 |
| Float4 and float8 SUM, COUNT(*) | 5.88 → 5.53 | −7.16% | −25.70% | 0 → 0/16 |

On the separate floating table CPU improved in 35/48 pairs, median
elapsed fell 9.13% and passes rose 21 → 24 at 3×, staying at two at 2×.
The two-column SUM still decodes full rows. Fixed row decoding accounted
for 85.6% of allocation samples. Mixed rows across all four types moved
26 → 25/32 at 3× and 7 → 10 at 2×. Fresh mixed servers passed 23/32
at 3× and two at 2×, with float8 at 2.98×. All 32 fresh RSS growth
pairs passed 2×. Maximum growth was 3,872/4,376 KiB and absolute peaks
were 164,256/18,768 KiB (Lisp/C).

Timed integer controls retained six plan shapes and moved 25 → 29/36
at 3×. Varying-scale controls moved 22 → 23/24 (−4.81% CPU) and
42 → 41/48 (+9.09% CPU). Neither exercises the changed floating loads.
Across these five paired groups, 3× CPU passes rose 136 → 142/188
and 2× fell 24 → 22. All 188 RSS growth pairs passed 2× in both arms.

Independent P01–P05 controls passed 82/83 CPU medians and 242/249
pairs at 3× (133 at 2×). The fresh int4 full join median was 3.007×. A separate
12-pair check passed 3× in both builds, moving from 2.195× to 2.269×
with +1.87% paired CPU. All 249 RSS growth pairs passed 2×. Maximum
growth was 11,832/17,256 KiB and absolute peaks were 171,852/31,524
KiB (Lisp/C). These supplemental results leave Suite v1 unchanged.

## P02 inline field traversal

The aggregate reader now gives SBCL the same simple octet page and
fixnum offset declarations as the scan predicate. Like PostgreSQL's
`att_addlength_pointer`, it advances by each field's stored length.
SBCL inlines the existing header and payload checks. The boundary test
excludes the last byte of a datum with a short or four-byte header
while leaving it on the page.

In local archive `pg-inline-scan.W3xFXZ`, the harness alternates the parent
and revised reader around one C sample on the same mixed rows as the decimal test.
All 24 non-integer batches improved in both CPU and elapsed time.
Each input has eight matched triples of 16 queries over 8,192 rows.
The bigint control uses its existing reader. Fresh results use separate
servers after warming the compilation cache.

| Input | Median CPU/C before → after | Paired CPU | Within 3× | Fresh CPU/C |
|---|---|---|---|---|
| bigint | 2.45 → 2.46 | +0.56% | 7 → 8 | 2.55 |
| numeric | 3.19 → 2.73 | −12.78% | 1 → 8 | 2.78 |
| varchar(127) | 3.26 → 2.52 | −20.95% | 1 → 8 | 2.23 |
| float8 | 4.03 → 3.06 | −23.36% | 0 → 2 | 2.93 |

Overall paired CPU fell 17.05%, elapsed fell 16.11% and median paired
allocation was flat. CPU passes rose from 9 to 26/32 at 3× with zero
at 2×. Fresh servers passed 26/32 at 3×, two at 2× and 32/32 at 2×
RSS growth. Maximum growth was 3,924/4,904 KiB (Lisp/C) and absolute
peaks were 164,152/19,364 KiB. Float8 still spent 44.2% of allocation
samples on unsigned bignums in the heap reader.

Varying-scale extrema, SUM and AVG improved in 23/24 shared-server
pairs. CPU passes rose 18 → 24 at 3× and 0 → 6 at 2×. With independent
Lisp servers, 44/48 improved, paired CPU fell 19.22% and elapsed fell
16.79%. CPU passes rose 34 → 46 at 3× and 0 → 6 at 2×. All 48 RSS
growth pairs passed 2× in each arm. Growth peaked at 3,232/3,624/3,796
KiB and absolute RSS at 163,560/163,908/18,196 KiB (parent/revised/C).
Timed integer controls retained six plan shapes and counters, stayed
at 35/36 CPU pairs within 3× and moved 9 → 10 at 2×.

Independent P01–P05 checks passed 83/83 CPU medians and 243/249
pairs at 3× (134 at 2×). A plain join, two expression index inserts
and three P05 joins missed once each. All 249 RSS growth pairs passed
2×. Maximum growth was 11,872/17,256 KiB and absolute peaks were
171,860/31,516 KiB (Lisp/C). Additional SQL checks matched C with
staggered NULLs, Unicode, both header widths and external text extrema
after three variable-width columns. Suite v1 remains unchanged.

## P02 packed numeric storage

Following [int64_to_numericvar and make_result_safe](../backend/utils/adt/numeric.c),
write base-10,000 digits from the coefficient, trim trailing zero groups
and preserve weight and display scale. This removes a decimal text
round trip and the temporary list of groups. Heap formation requests
the payload directly. JSONB and binary output retain the complete
datum. Packing and decoding share the existing decimal power table.

Compare against `43f12598669` using the [numeric aggregate fixtures](#p02-numeric-totals-and-scalar-extrema).
Time the setup separately, with 16 statements of 512 rows per table
in each of two opposite launch and measurement orders. Compare all
rows as multisets with C. The first attempt compared unordered rows
by position and stopped. Both Lisp builds returned the same rows in
a different order from C. The table uses two complete corrected runs.

| INSERT input | CPU wins | Paired CPU | Allocation | Median CPU / C before → after | CPU pairs ≤3× | CPU pairs ≤2× |
|---|---:|---:|---:|---:|---:|---:|
| Varying scales | 27/32 | −5.98% | −8.25% | 2.048 → 1.946 | 31 → 32 | 10 → 22 |
| Mixed columns | 24/32 | −3.62% | −4.52% | 1.472 → 1.437 | 32 → 30 | 28 → 29 |

CPU pairs at 3× fell from 63 to 62 of 64. Both candidate misses
occurred on the fifteenth mixed statement with 2.639 and 2.826 ms
of measured GC. Keep them in the totals. At 2×, CPU pairs rose from
38 to 51. Across all statements summed CPU fell from 131.59 to
128.21 ms and allocation from 50.21 to 47.29 MB. All growth pairs
met 2×. Maximum absolute RSS was 162,124 / 162,172 / 19,152 KiB
for parent / candidate / C, with growth of 2,088 / 2,556 / 4,848 KiB.

Separately, switch the codec functions on one server and time full
8,192-row loads in alternating order after one warm pair. Numeric CPU
fell 7.22% (7/8 wins) and mixed CPU fell 6.42% (5/8). Allocation fell
13.44% and 5.29% respectively, winning 16/16 comparisons. Peak RSS
reached 169,240 KiB with growth of 9,056 KiB on the shared server.

The original aggregate queries on these two fixtures held 154/160
CPU pairs within 3×. All 32 SUM and 32 AVG pairs passed on both
builds. Overall paired CPU changed −0.70%, with 37 → 36 pairs at
2×. All growth pairs met 2×. Maximum peak RSS was 163,496 / 163,708 /
19,200 KiB, growth 3,816 / 4,208 / 4,760 KiB. These controls exclude
the separate timed integer and prefix runs in the earlier report.

Text and binary output matched C for 253 values including specials,
maximum weight and maximum display scale. Numeric and JSONB values
survived an immediate stop and replay. JSONB B-tree checks and clean
shutdown passed. Archive `../pg-ha-artifacts/pg-numeric-pack.YiH02G`
contains the drivers, reports and original attempts. Suite v1 is unchanged.

## P02 numeric totals and scalar extrema

Following PostgreSQL's `do_numeric_accum`, SUM and AVG retain a private
coefficient and display scale across finite decimal additions. The first
addition involving a decimal creates the accumulator. Integer inputs
can still sum directly. Finalization checks result bounds and returns
an immutable value, so a later window row cannot change earlier results.
For MIN and MAX on one shared heap column, bind the comparator once
using the physical type. Mixed inputs retain general comparison.

Local archive `../pg-ha-artifacts/pg-numeric-accum.opwVgc` compares
separate builds against `f001ef93130` and C. The accumulator alone won
59/64 SUM and AVG CPU comparisons, but mixed extrema slowed 2.66% and
3× passes fell from 60 to 55/64. That version was discarded.

The combined change repeats the nullable varying-scale and mixed-column
queries over 8,192 rows, 16 executions per batch. Within each run the
Lisp servers alternate around a shared C sample. The second run reverses
launch and initial sample order. The table pools both orders. Changes
are medians of paired ratios, computed separately from CPU/C medians.

| Input and query | CPU wins | CPU change | Allocation change | Median CPU/C before → after | CPU pairs ≤3× |
|---|---|---|---|---|---|
| Varying scales, MIN/MAX and COUNT | 29/32 | −7.55% | +0.01% | 2.07 → 1.89 | 31 → 32 |
| Varying scales, SUM and COUNT(*) | 23/32 | −3.92% | −47.70% | 2.58 → 2.52 | 28 → 27 |
| Varying scales, AVG | 27/32 | −4.45% | −48.07% | 2.42 → 2.32 | 31 → 32 |
| Mixed bigint extrema | 11/16 | −1.48% | +0.86% | 1.80 → 1.75 | 15 → 16 |
| Mixed numeric extrema | 14/16 | −5.82% | +0.02% | 2.74 → 2.57 | 14 → 14 |
| Mixed varchar extrema | 12/16 | −5.15% | 0.00% | 2.32 → 2.18 | 15 → 14 |
| Mixed float8 extrema | 13/16 | −8.87% | 0.00% | 2.74 → 2.44 | 12 → 15 |

All five SUM misses occurred in the reverse run without measured GC.
In that run, batch CPU ranged from 20.68 to 41.23 ms on the parent, 19.17 to
38.46 ms on the candidate and 8.18 to 14.99 ms on C. Only one of
the five mixed misses included GC.

The six timed integer plans retained their node types, row counts and
loops. Timed passes rose from 35 to 36/36. The separate integer prefix
holdout fell from 48 to 47/48 with one counts miss. Across these 84
controls median paired CPU rose 0.29%. Across all 244 comparisons CPU
passes rose from 229 to 233 at 3× and 45 to 63 at 2×. Both builds
passed all 244 RSS growth pairs at 2×. Maximum growth was
3,924/3,888/5,088 KiB and absolute peaks were 164,020/163,860/19,400
KiB (parent/revised/C). All 40 special-value and window comparisons
and six nullable layout comparisons matched C. Suite v1 is unchanged.

## P02 decimal ordering

As in PostgreSQL's `cmp_var_common`, compare finite values without
division. pg-lisp keeps integer coefficients and decimal scales. Align
only the operand with fewer fractional digits. SUM and GCD/LCM use
the same alignment and preserve the larger display scale. The SQL
differential matched C on 169 ordered pairs including infinities and
NaN for comparison and GCD/LCM, plus 14 cases at scale 16,383.

Local archive `pg-decimal-order.wAYZ7W` repeats the 8,192-row mixed
experiment, alternating the three parent and revised functions together
around C. Numeric MIN/MAX with COUNT(column) improved in seven of eight
16-query batches. Median CPU/C moved from 3.56 to 3.01 and 3× passes
from zero to four. Paired CPU fell 16.39%, elapsed 15.22% and allocation
78.16% (median 20,755,552 → 4,537,280 bytes). Across all four types
13 → 15/32 passed 3× and one passed 2× in both arms. Bigint and varchar
each lost a pair and float8 still missed all eight. Timed integer controls
moved 35 → 33/36 at 3× and 5 → 6 at 2× with −0.53% paired CPU.
All six warm plans retained their counters.

A separate nullable numeric column mixes signs and scales 0–9.
Sharing a Lisp server gave 12/24 within 3× in both arms, zero → one
at 2×. Revised AVG took 15.89% more CPU with GC in four of eight
batches versus none for the parent. To separate GC schedules, we pinned two
independent Lisp servers with the same C reference and alternated arms
for 16 triples per query. AVG GC CPU was then 6.52/6.53 ms.

| Separate servers | Median CPU/C before → after | Paired CPU | Allocation | Within 3× |
|---|---|---|---|---|
| MIN, MAX, COUNT(column) | 2.91 → 2.34 | −20.58% | −70.70% | 9 → 16 |
| SUM, COUNT(*) | 2.97 → 2.93 | −1.65% | <0.01% | 9 → 13 |
| AVG | 2.99 → 2.96 | −3.17% | <0.01% | 10 → 10 |

Overall 28 → 39/48 passed 3× CPU, none passed 2× and all 48 passed
2× RSS growth in both arms. Peak growth was 4,280/3,300/3,796 KiB
(parent/revised/C) with absolute peaks of 164,568/163,600/18,200 KiB.

The first fresh processes recompiled code after formatting. The mixed table's Lisp server reached 340,368 KiB before
the first measured batch and held that peak throughout. All 32 RSS
growth pairs missed (23,108/4,496 KiB Lisp/C). CPU passed 14/32 at
3× and one at 2×. With the compilation cache populated, growth was
4,064/4,888 KiB and absolute peaks 164,428/19,156 KiB. RSS passed
32/32 at 2× but CPU passed only 7/32 at 3× and none at 2×. Numeric,
varchar and float8 medians were still 3.43×, 3.68× and 4.33×.

Independent P01–P05 controls passed 83/83 CPU medians and 244/249
pairs at 3× (136 at 2×). RSS growth passed 243/249 at 2× and 3×.
All six misses came from the first process in each of the three runs.
Maximum growth was 161,080/17,216 KiB with absolute peaks of
348,836/31,484 KiB (Lisp/C). With compiled files cached, all 12
separate pairs for those first cases passed 3× CPU and 2× RSS.
Growth peaked at 6,556/13,544 KiB and absolute RSS at 166,852/28,048
KiB. These checks leave the original scores and Suite v1 unchanged.

## P02 UUID extrema

### Fixed-width transitions

Local archive `../pg-ha-artifacts/pg-extrema-bind.agMe1J` repeats the
UUID and four projected-column measurements below against `8be9025b047`.
The shared-column reader used to materialize every UUID and box wide
bigints. On a fixed-width prefix the executor now compares UUID bytes
directly, copying a winner into private storage, and reuses the signed
64-bit transition for bigint. Noncanonical rows still undergo tuple
deformation. Variable-width prefixes keep their existing reader.

Each same-server pair alternated the original and new admission functions,
reversing order each batch. Both affected inputs won 8/8 CPU and allocation
comparisons each. The CPU/C columns use separate builds and fresh servers.

| Input | Paired median CPU change | Paired median allocation change | Median CPU/C before → after | CPU pairs ≤2× after |
|---|---|---|---|---|
| UUID | −19.91% | −93.24% | 2.46 → 1.84 | 6/8 |
| bigint | −25.21% | −81.60% | 2.36 → 1.88 | 8/8 |
| numeric | −1.96% | −0.37% | 2.82 → 2.69 | 0/8 |
| varchar(127) | +0.20% | +0.01% | 2.54 → 2.42 | 0/8 |
| float8 | +0.65% | +0.85% | 2.89 → 2.97 | 0/8 |

Fresh CPU pairs at 3× rose from 35/40 to 39/40. Float8 missed once.
All 40 RSS growth pairs passed 2× on both builds. On UUID, maximum
growth fell from 3,120/3,076 to 400/3,012 KiB and absolute peaks from
162,852/17,512 to 159,880/17,368 KiB (Lisp/C). On the four-column run,
maximum growth fell from 4,080/4,492 to 3,572/4,888 KiB and absolute
peaks from 164,064/18,940 to 163,120/19,132 KiB. All 42 mixed SQL
comparisons matched C, including transactional DELETE and rollback.
Suite v1 is unchanged.

### Initial catalog support

The UUID probe below previously failed with SQLSTATE 42883. Adding
PostgreSQL's aggregate signatures (6517 and 6518) lets MIN and MAX use
the existing unsigned UUID comparison. The probe now agrees with C,
as do grouped, DISTINCT, filtered, empty-input and running-window checks.
The moving-window check uses RANGE on consecutive integer keys. The
parser still rejects bounded ROWS offsets with SQLSTATE 0A000.

Local archive `../pg-ha-artifacts/pg-uuid-extrema.xQAADZ` measures the
first working version.
For rows 0 through 8191, set `n = i * 3137 % 8192`. Put the low byte of
n first and n in the final six bytes, zero-fill the rest, and use NULL
when `i % 31 = 1`. After warmup, alternate engine order for eight pairs
of 16 executions of `SELECT min(u),max(u),count(u) FROM vals`.

Median server CPU was 2.48× C with 5/8 pairs at 3× and none at 2×.
Two misses included GC. The third reached 3.28× without GC. Median
allocation was 6,519,896 bytes per batch. All eight RSS growth pairs
passed 2×. Maximum growth was 3,288/2,948 KiB and absolute peaks were
162,840/17,336 KiB (Lisp/C).

The unchanged four projected-column controls passed 30/32 CPU pairs at
3× and none at 2×. Numeric and float8 each missed once. All four medians
passed 3× and all 32 RSS growth pairs passed 2×. Maximum growth was
4,084/4,832 KiB and absolute peaks were 164,172/19,144 KiB (Lisp/C).
These diagnostics are separate from Suite v1.

## P02 projected aggregate columns

For unfiltered MIN, MAX, COUNT and other plain transitions sharing a
column, stop decoding unrelated fields. PostgreSQL's `slot_deform_heap_tuple`
bounds deformation by the requested attribute count. Here the reader
also skips constructing preceding values. It binds sizes and alignments
once and follows inline lengths up to the target. NULL-bearing rows,
shorter physical layouts and non-inline values retain ordinary deformation
and TOAST handling. Origin tracking still uses the general executor.

Local archive `pg-scalar-columns.P7orgG` repeats the 8,192-row mixed
experiment below. One backend alternated parent and revised admission
around the same C sample. All 24 non-integer batches improved CPU and
allocation. Each batch executes 16 queries. The bigint control keeps
its existing reader. The last column uses separate fresh servers.

| Input | Paired median CPU/C before → after | Paired CPU | Paired allocation | Fresh median CPU/C |
|---|---|---|---|---|
| bigint | 2.74 → 2.57 | −16.56% | +0.95% | 2.23 |
| numeric | 7.72 → 3.99 | −49.67% | −44.23% | 3.62 |
| varchar(127) | 9.09 → 3.47 | −60.70% | −78.49% | 3.04 |
| float8 | 10.65 → 4.53 | −60.31% | −78.44% | 3.61 |

Paired median elapsed fell 48.23% overall. Both arms passed 5/32 at
3× CPU, all bigint, and zero at 2×. Fresh servers passed 15/32 and
2/32 respectively. All 32 RSS growth pairs were within 0.89× C.
Maximum growth was 4,144/4,696 KiB and absolute peak 164,448/19,160 KiB
(Lisp/C). Numeric comparison now accounts for 78.8% of allocation
samples on numeric. Locating inline payloads took 18–23% of CPU samples
on varchar and float8.

Timed integer controls retained six plan shapes and counters. Across
36 pairs CPU changed −1.34%, allocation −0.13%, passes at 3× fell
33 → 32 and at 2× rose 2 → 6. Six additional queries agreed with C
on wide text, numeric, float8 and UUID counts. A separate UUID MIN/MAX
probe failed with SQLSTATE 42883 in pg-lisp. A further text query
returned both 22,001-character extrema intact across TOAST fetches.

Independent P01–P05 controls passed all 83 CPU medians at 3×.
P01–03 passed 89/90 pairs, P04 110/114 and P05 43/45, respectively
31, 81 and 21 at 2×. The seven misses were one update, three expression
index cases, an external index build and two int4 joins (projection and
full). All 249 RSS growth pairs passed 2×. Maximum growth was 11,936
and 17,128 KiB with absolute peaks of 172,056 and 31,656 KiB (Lisp/C).
These supplemental measurements leave Suite v1 unchanged.

## P02 integer comparisons in scalar aggregates

Like PostgreSQL's `btint8cmp` and `int8larger`, `compare-3way` can order
two integers directly. Mixed pairs still use the existing numeric rules.
Local archive `pg-integer-states.kY36RE` alternates the parent and revised
functions around a common C sample. Timed and plain aggregate batches ran 16 queries
over 8,192 nullable rows. These diagnostics leave Suite v1 unchanged.

Timed JSON EXPLAIN with buffers for MIN, MAX and COUNT(column) improved
18/18 times. Paired median CPU fell 26.93%, elapsed fell 23.32% and
allocation rose 0.24%. Median CPU/C moved from 2.88 to 2.08 for int2,
2.95 to 2.16 for int4 and 3.00 to 2.23 for int8. All six warm plans
including COUNT(*) and SUM controls retained their counters and scan
cardinality. Controls stayed at 18/18 within 3× (+0.33% paired CPU).
Across both groups 3× passes rose from 32 to 36/36 and 2× from one to two.

Plain MIN, MAX and COUNT(column) on a mixed table exposed a separate
cost. Each column has eight paired batches. Allocation is per revised
batch. Median paired changes and medians of ratios are computed separately.

| Column | CPU/C before → after | Paired CPU | Bytes | Within 3× before → after |
|---|---|---|---|---|
| bigint near both limits | 3.65 → 2.55 | −35.01% | 2,522,224 | 0 → 7 |
| numeric | 8.46 → 8.53 | +0.41% | 37,250,560 | 0 → 0 |
| varchar(127) | 8.83 → 9.54 | +1.87% | 21,028,888 | 0 → 0 |
| float8 | 11.74 → 11.90 | −2.45% | 20,996,072 | 0 → 0 |

Overall 0 → 7/32 passed 3× and neither arm passed 2×. Tuple deformation
accounted for 62–72% of allocation samples on the three non-integer
columns. Integer division in numeric comparison accounted for another 35% of
allocation samples on numeric.

Fresh servers passed 88/90 P01–03 CPU pairs, 112/114 P04 and 42/45
P05 at 3× (38, 76 and 25 at 2×). Only int4 residual missed its median
at 3.012×. Serial mixed, plain scan, partial expression lookup, ordinary
external build and int4 full each missed once. A separate paired check
of the two affected joins passed 23/24 at 3× in both arms, 5 → 6 at 2×.
Each miss coincided with GC. Paired CPU changed +1.08% overall.
All 249 fresh RSS growth pairs passed 2×. Maximum growth was 11,904 KiB
Lisp and 17,344 KiB C, with absolute peaks of 172,052 and 31,600 KiB.

## P02 timing inside scalar scans

At `b68571df6cf`, timed ungrouped integer aggregates used a general
iterator for each visible tuple. The [page reducer](backend/executor/exec_scan_reduce.lisp)
now follows [ExecProcNodeInstr](../backend/executor/instrument.c).
It stops the scan clock for each aggregate transition and restarts it
for the next pull. Startup includes the first pull, even on an empty
scan. Total time includes EOF. Instrumented filters retain the iterator
to count rows before rejection. Tests check NULLs, a nonlocal exit,
resource totals and the exact clock sequence.

The first version saved 17.80% timed CPU but allocated 11.16% more.
The page walker now follows the sequential scan threshold for clean
pages, retaining private storage for replacements and allocating dirty
spill scratch on demand for small scans. Checking timing mode inside
the loop slowed plain scans by 3.65% and 3.79% in two comparisons.
Choosing the loop per page removed the repeatable slowdown.

On CPU 6 each of 16 triples per mode alternated the original and revised
functions around a shared C sample. Each batch executed COUNT(*) and
SUM over 2,048 rows 96 times. All 64 CPU pairs passed 3× on both sides.
Allocation fell in every pair. Changes are paired medians including GC.

| Mode | CPU change | Allocation change | CPU / C before → after | Pairs ≤2× |
|---|---:|---:|---:|---:|
| Plain | −0.99% | −31.67% | 2.12 → 2.10 | 2 → 3 |
| Rows | −0.64% | −24.15% | 1.84 → 1.80 | 15 → 15 |
| Counters | −0.11% | −18.40% | 1.70 → 1.69 | 15 → 16 |
| Timing | −19.99% | −8.77% | 2.35 → 1.88 | 0 → 14 |

Timed scans also saved 14.51% elapsed time. GC CPU rose from 3.31 to
6.41 ms in that mode. Across 24 longer plain pairs on CPU 12 with 384
executions per batch, allocation fell 32.37% and CPU changed −0.83%.
GC CPU was zero versus 27.33 ms. Both passed 24/24 at 3×.

On CPU 8, six triples each over 8,192 nullable int2, int4 and int8
values compared COUNT(*) with SUM and MIN/MAX with COUNT(column).
All 36 timed batches used less CPU (median −22.44%) and 34 allocated
less (median −9.44%). CPU passes rose from 9 to 29/36. All 18 SUM
batches passed 3×. Extrema medians reached 2.84×, 2.99× and 3.04×,
respectively. Plans and native counters matched the parent. Query
results and scan row counts matched C.

The fresh CPU 11 comparison passed 90/90 CPU pairs at 3× and 36 at
2×. Timed scan median CPU fell from 2.74× to 1.99× across runs.
Median Lisp batch CPU fell from 5.00 to 4.09 ms while C rose from
1.90 to 2.17 ms. Counters-only scan CPU rose from 2.91 to 3.33 ms,
without a corresponding paired slowdown. All 90 RSS deltas met 2×.
Median ready, maximum peak and maximum growth in KiB were
160,184 / 162,992 / 2,796 for Lisp and 14,400 / 29,816 / 15,548 for C.
The 45 P05 join controls passed 3× CPU and 2× RSS growth.

Archive `pg-timed-reduce.rDGb9D` includes the intermediate comparisons
and the excluded fresh run that overlapped editing. These supplemental
checks leave Suite v1 unchanged.

## P02 JSON plan rendering

At `f9ffa48db50`, profiles showed temporary strings and float formatting
during EXPLAIN ANALYZE. Following the [C JSON writer](../backend/commands/explain_format.c),
[EXPLAIN](backend/executor/exec_explain_json.lisp) writes scan names and
dependent plan labels through the existing JSON string encoder directly
into the output. The cost formatter now handles two-place row counts and
three-place times. Values near rounding boundaries still use FORMAT.

For each of four workloads and four modes, alternate the original and
revised JSON renderers around one C sample in eight triples after warm-up.
Use CPU 6 for 768 indexed reads per batch and CPU 8 for 12 executions of
each other query. These paired medians include GC. The table covers
rows-only, resource counters and timing. Plain queries bypass the change.

| Workload | CPU wins | CPU change | Elapsed change | Allocation change |
|---|---:|---:|---:|---:|
| Indexed reads | 22/24 | −7.10% | −4.26% | −16.14% |
| Aggregate scan | 16/24 | −4.68% | −4.03% | −13.24% |
| Sort | 16/24 | −11.09% | −9.65% | −0.77% |
| Join | 13/24 | −0.50% | −1.29% | −11.76% |

Across 96 instrumented triples, 3× CPU passes held at 92 and 2× passes
rose from 29 to 36. GC CPU fell from 55.12 to 45.68 ms. Timed point reads
saved 9.43% CPU and 23.44% allocation. Plain controls passed 31 → 32/32
at 3×. Timed sorts rose 13.09% in the short comparison with 10.05 ms
of GC on the revised side alone. Over 16 pairs of 96 executions, GC CPU
was 65.87 versus 64.04 ms and median CPU changed −0.73%. Both passed
16/16 at 3×. No sustained sort speedup established.

On CPU 11 the fresh [single-session comparison](t/workload-reference.py)
passed 48/48 P02 CPU pairs at 3× and 8/48 at 2×. Timed point reads
reached 2.35× with 34,077 bytes per query, down from 44,446 in the
previous qualification. Timed scans reached 2.74×. Across all 30 cases,
89/90 CPU pairs and all medians passed 3×. One P01 serial mixed sample
reached 3.046×. All 90 RSS growth pairs passed 2×. Median ready,
maximum peak and maximum growth in KiB were 160,192 / 163,000 / 2,780
for Lisp and 14,396 / 29,808 / 15,548 for C.

In 21 JSON comparisons, plan structure matched the original after
excluding times and native counters. Root row counts matched C.
Archive `pg-observed-scan.4tW0Zm` contains profiles, raw batches and
plan comparisons. These supplemental checks leave Suite v1 unchanged.

## P08 portal binding reuse

At `4889f555ac9`, allocation profiles of both int4 and varchar pipeline
reads implicated query owner binding capture. Compare PostgreSQL's
[exec_bind_message](../backend/tcop/postgres.c) and
[PortalDrop](../backend/utils/mmgr/portalmem.c) for portal lifetime.
Each frontend loop now keeps at most one cleared vector after successful
retirement. Suspended owners and failed cleanup attempts keep their own
bindings. A callback closing its own owner bypasses reuse.

On CPU 8, alternate the old and revised capture and unregister functions
around the same C sample. Each triple checks 3,000 prepared reads at
depth 32 over 50,000 rows. Run six triples each for hits and misses on
int4, int8, UUID, text and varchar(127). Shared backends preclude a
per-version RSS comparison.

| Paired median change | CPU | Elapsed | Allocation | CPU wins |
|---|---:|---:|---:|---:|
| Hits | −4.01% | −2.17% | −13.44% | 23/30 |
| Misses | −5.76% | −2.87% | −13.75% | 26/30 |
| All | −4.99% | −2.74% | −13.53% | 49/60 |

Median allocation fell from 2,241 to 1,937 bytes/read and total GC CPU
from 32.48 to 12.77 ms. CPU passed 58 → 60/60 at 3× and stayed 1/60 at
2×. Text misses split 3/6 with +1.06% median CPU. A separate depth 1
and 32 comparison saved allocation in 120/120 pairs. Serial CPU changed
by −0.78%, too small to call.

A live reload shared the compiler cache during that second comparison
and interrupted the first standalone run. Exclude that entire standalone
attempt. With an isolated cache and unchanged compiled files, all 19
frozen P08 point jobs completed. CPU passed 111/114 pairs, 36/38 whole
phases and 37/38 medians at 3× (87, 26 and 29 at 2×). Pipeline hits
missed twice on UUID (3.10× median) and once on int4. All 114 RSS
deltas met 2×. Median ready, maximum peak and maximum growth in KiB
were 160,468 / 205,572 / 45,128 for Lisp and 14,644 / 50,464 / 35,952
for C. This subset leaves the full Suite v1 score unchanged.
On CPUs 6 and 11, P01 mixed transactions passed 17/18 CPU pairs
at 3× (one pipeline sample at 3.03×). All three recovery boundaries
passed in each mode on both cores. Serial and UPDATE controls passed
12/12 CPU pairs. All 30 RSS deltas met 2×.

Local archive `pg-bind-profile.kC44Fe` includes the excluded logs,
scripts, raw observations and summary checks.

## P01 repeated updates on fresh servers

At `b58874f1d33`, rerun the [repeated indexed updates](#p01-repeated-indexed-updates)
driver unchanged on CPU 8. Three fresh server pairs each ran batch,
pipeline and serial in that order. Each mode started with a new table
and visited the same 192 keys six times. Both engines used `items_id`
for the `id=0` SELECT probe. Every transaction response and all 2,048 rows
after each pass matched. This supplemental run leaves Suite v1 unchanged.

| Mode | First pass median CPU / C | Passes 2–6 median CPU / C | Repeat Lisp bytes allocated per transaction |
|---|---:|---:|---:|
| Batch | 2.484× | 2.783× | 14,928 |
| Pipeline | 2.546× | 2.497× | 15,645 |
| Serial | 2.232× | 2.195× | 15,604 |

All 54 CPU pairs met 3× (worst 2.902×). None met 2×. Batch had
7.58 ms of measured GC across repeats. All 54 peak growth pairs met
2× relative to each server's ready RSS. Maximum absolute peak and
maximum growth were 164,960 and 4,908 KiB for Lisp, 23,456 and
8,948 KiB for C. Local archive `../pg-ha-artifacts/pg-repeat-current.xjpLAA`
contains the driver, server measurements and report.

## P01 point reads after updates

At `e774965fd4b`, a second physical index entry made an immediate
unique-key read restart through a portal. Across the six passes of the
[repeated UPDATE comparison](#p01-repeated-indexed-updates), inclusive
SELECT CPU rose from 7.02 ms on the first pass to 11.18 ms on repeats.
Index insertion took 0.99 ms on repeats and WAL commit took 16.89 ms.
These medians include timer overhead and two instrumentation SELECTs.
Sharing the transaction status cache across SELECT and UPDATE saved
lookups but changed CPU by +0.28% in 90 repeat pairs. Discarded.

The [point probe](backend/executor/exec_cursor_probe.lisp) now checks the
heap visibility of each match under the same snapshot, as in
[IndexNext](../backend/executor/nodeIndexscan.c). Only a second physical
entry enters the version walk. The first visible row stays private until
EOF. A second visible row hands off to streaming before sending either
row. Long chains still require visiting every entry. [Portal tests](t/portal-snapshot.py)
cover multiple Bind snapshots across deletion and reinsertion, text and
binary results, and forced fallback with one RowDescription.

On CPU 8, alternate the parent and candidate around C with the same
six passes and six triples per mode. A separate trace counted immediate
completion on 573/2,877 admitted repeat probes before and 2,878/2,878
after. Each arm checked all responses and every final row.

| Passes 2–6 | Pairs | CPU before / after | Paired CPU | Allocation | CPU ≤3× |
|---|---:|---:|---:|---:|---:|
| Batch | 30 | 2.727× / 2.318× | −15.00% | −17.37% | 23 → 30 |
| Pipeline | 30 | 2.606× / 2.510× | −9.05% | −16.33% | 25 → 27 |
| Serial | 30 | 2.148× / 2.146× | −3.62% | −17.19% | 28 → 25 |

Across 90 repeat pairs, median CPU fell 8.73%, elapsed 5.73% and
allocation 17.16%. Including first passes, CPU passes rose from 92
to 97/108 at 3× and 15 to 20/108 at 2×. First passes alone cost
2.42% more CPU. A separate 36-pair first-pass check changed CPU
−0.17% with 35/36 passing at 3× and one at 2× on both versions.

All 19 P08 point jobs ran separately across four CPUs alongside other
checks. CPU passed 100/114 pairs and 33/38 medians at 3×, 69 pairs
and 23 medians at 2×. All 14 CPU misses at 3× were at pipeline depth
32. The five missed medians were int4 absent, text and varchar(127) present and
absent. Worst median was 4.07×. All RSS growth ratios met 2×.
Maximum peak / growth in KiB was 205652 / 45264 Lisp and 50660 / 36284 C.
On one server, 40 alternating prepared hit pairs across five types and
both depths changed CPU −2.06% with flat allocation. The pipeline
varchar subset cost 6.46% more CPU with two wins in four pairs.

On CPUs 6 and 11 the one-pass recovery driver passed 16/18 at 3× CPU
with one batch miss per core. All 12 serial and bulk UPDATE controls
met 3×. All 30 pairs met 2× RSS growth. Maximum peak / growth in KiB
was 160692 / 464 Lisp and 19696 / 5180 C. All 30 crash probes passed.
Local archive `pg-xid-visibility.QLNH5w` holds the raw observations,
including the discarded cache experiment and an earlier probe that
also changed singleton handling. Suite v1 is unchanged.

## P01 repeated indexed updates

The [mixed workload](t/mixed-reference.py) normally visits each of its
192 keys once. At `6d74fe7f1cd`, the next visit often found two physical
index entries and repeated the lookup in scalar execution. Like
[_bt_check_unique](../backend/access/nbtree/nbtinsert.c), the
[UPDATE probe](backend/executor/exec_subplan_dml.lisp) checks heap
versions under the writer locks. It can discard a predecessor only
when its deletion committed before the statement snapshot. Another
possible target or a 65th entry returns control to scalar execution.
Single matches still need no extra heap probe. In a separate trace
over passes two through six the inline path handled 325 of 2,880
updates before and all 2,880 after.

On CPU 8, run six consecutive passes on the same table, checking every
response and all 2,048 rows after each pass. Alternate parent and new
functions on one server with a fresh table per arm. In six pairs per
wire mode, repeat passes won 73/90 on CPU. Paired medians fell 9.90%
CPU, 6.00% elapsed and 14.01% allocation. A second comparison on the
same core inserted a matching C run between the two arms. Changes below
are paired medians with GC, using the same C observation for both ratios.

| Passes 2–6 | Pairs | CPU before / after | CPU change | Allocation change | CPU ≤3× |
|---|---:|---:|---:|---:|---:|
| Batch | 30 | 3.869× / 3.809× | −5.62% | −13.68% | 1 → 1 |
| Pipeline | 30 | 3.058× / 2.925× | −6.81% | −13.86% | 15 → 16 |
| Serial | 30 | 3.597× / 3.329× | −6.68% | −13.71% | 2 → 5 |

Across these 90 pairs CPU fell 6.40%, elapsed 3.09% and allocation
13.72%. First-pass CPU changed −0.12% with 6/18 passing both times.
None of the 108 pairs met 2× CPU. Separate fresh runs on CPU 6 passed
25 → 49/54 at 3× CPU, 0 → 5/54 at 2× and 54/54 at 2× RSS growth.
Both engines slowed during the second run. Median repeat CPU rose from
20.36 to 28.43 ms for C and 64.65 to 71.83 ms for Lisp. Use the paired
changes above for attribution. New maximum peak / growth in KiB was
164408 / 4116 Lisp and 23300 / 8872 C.

The unchanged one-pass recovery run on CPUs 6 and 11 passed 16/18 CPU
pairs at 3×. Batch measured 3.041× on CPU 6 and 2.719× on CPU 11.
Separate serial and bulk UPDATE controls passed 12/12. All 30 RSS
growth comparisons met 2×. All 30 crash probes and three additional
crashes after WAL sync before control replacement passed. The
[portal tests](t/portal-snapshot.py) cover old and active snapshots,
same-transaction changes, rollback, uniqueness and the probe bound.
Local archive `pg-mixed-hot.mYKEZP` contains raw samples, traces and
drivers. Suite v1 is unchanged.

## P04 integer expression scans

At `67a725ed4e9`, the 1% sequential lookup spent 48 of 840 profile
samples in SQL-CAST-VALUE alone. Integer ABS now checks the result
width directly, as in PostgreSQL's int.c and int8.c. Integer filters
use EQL for equality and its complement for inequality, including
bigints outside the fixnum range.

Local archive `pg-expr-scan.M3k6Mc` alternated the parent and new
functions on one server for ten pairs of 20 queries per shape over
10,000 rows. Median paired CPU fell 16.3% for ABS and 7.5% for plain
equality across int2, int4 and int8, and 5.9% for int8not. Across
all seven shapes, CPU fell 11.0% (62/70 wins), elapsed time fell 9.3%
and median allocation change rounded to zero. All seven CPU medians
passed 3×. Pairs passing 2× rose from 13 to 30. Pairs passing 3× fell
from 70 to 68. Both misses included GC (4.62 and 3.81 ms), retained
in the totals. GC CPU rose from 7.31 to 11.95 ms overall.

The alternating run shared one Lisp high-water mark across both arms
and all fixtures (298940 KiB absolute, 36020 KiB growth). C peaked at
28756 KiB absolute and 14432 KiB growth. Each arm passed 3× RSS growth
in only 30/70 pairs. This run cannot isolate memory effects by arm.

At `a87c91afc6b`, a follow-up started a fresh pair of servers for
each shape and sample, alternating engine order across three samples.
Each ran the same 10,000-row fixture, a checked sequential plan, one
warm batch and one timed batch of 20 checked queries. The ready RSS
baseline precedes table creation. Local archive `pg-expr-memory.mcjlJt`
includes the raw readings and a separate live reload probe.

| Metric | Lisp | C |
|---|---:|---:|
| Median ready RSS (KiB) | 160,320 | 14,464 |
| Maximum absolute peak (KiB) | 160,972 | 20,420 |
| Growth from ready (KiB, min–max) | 444–448 | 4,640–5,920 |

All 21 pairs passed 3× CPU (10 at 2×) and 2× RSS growth. Median CPU
and elapsed ratios were 2.019× and 1.642×. Lisp allocated a median
770,576 bytes per batch with zero measured GC CPU. Neither engine
raised its peak during any timed batch. The previous 298,940 KiB
peak already preceded all 140 timed Lisp batches. In a separate probe,
loading the parent definitions raised a warm server's peak by 480 KiB.
Swapping between definitions left that peak at 160,832 KiB.
The earlier peak's exact origin remains unknown.

In the separate 38-case P04 run, sequential lookup CPU medians at
1/10/90/100% moved from 2.80/2.82/2.33/2.29× in the previous
qualification to 2.22/2.42/1.84/1.91×. All 38 medians and 113/114
pairs passed 3×, with 73 pairs at 2×. One 1% partial INSERT took
3.52× (2.19× median, no measured GC). All nine P02 scan and P03
composite range control pairs passed 3×. All 123 RSS growth pairs
passed 2×. Maximum absolute peaks in KiB were 172084 Lisp and 31476 C
for P04, 163224 Lisp and 30000 C for controls. Suite v1 is unchanged.

## P03 vacuum cleanup reference

The [paired runner](t/vacuum-reference.py) reproduces the four
[read-ahead](#p03-transaction-status-read-ahead) workload groups
without editing the loader. These 396 supplemental pairs are separate
from Suite v1. Run from `src/lisp/t` in the RAM test workspace with
`PG_C_BINDIR` pointing to the C build and `OUT` to an output directory.

```bash
set -e
pids=()
for spec in bulk:9 holdout:16 single:6 adjacent:8; do
    group=${spec%:*}
    taskset -c "${spec#*:}" python3 -B vacuum-reference.py --group "$group" \
        --postgres-bin "$PG_C_BINDIR" >"$OUT/$group.jsonl" &
    pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid"; done
for group in bulk holdout single adjacent; do
    python3 -B vacuum-reference.py --group "$group" \
        --report "$OUT/$group.jsonl" >"$OUT/$group.json"
done
```

The bulk group uses three fresh server pairs. Other groups use one
pair each. Both engines reuse sessions within a block and alternate
measurement order. Keep the row count after every phase and the
second aggregate before ANALYZE. Those reads warm the next phase.
The runner checks the timed aggregate, row counts and final catalog
counts of frozen pages. Peak growth includes setup from each server's own
ready RSS. CPU includes GC. On `7d1cf206c5e`, all four groups ran
concurrently on the CPUs above.

| Group | CPU pairs ≤3× | CPU pairs ≤2× | RSS growth ≤2× | Cleanup CPU / C by case, median |
|---|---:|---:|---:|---|
| Bulk | 162/216 | 162/216 | 216/216 | int4 4.539, int8 5.293, heap varchar 7.908 |
| Holdout | 54/72 | 54/72 | 72/72 | shuffled int4 3.834, shuffled int8 4.229, indexed varchar 9.086 |
| Single-row int4 | 36/48 | 35/48 | 48/48 | 4.456 |
| Single-row holdouts | 40/60 | 35/60 | 60/60 | shuffled int8 4.030, heap varchar 6.883 |
| Total | 292/396 | 286/396 | 396/396 | |

At 3× CPU, 28/38 medians and 26/38 complete phases passed.
Deletion cleanup missed 95/96 pairs. The other nine misses were
initial vacuum of heap varchar (six) and shuffled int8 (two) after
single-row inserts, and one int4 repeat. Maximum absolute RSS was
310,100 / 144,772 KiB for Lisp / C, growth 149,880 / 130,336 KiB.
The earlier run before adding the final freeze check and validating
the timed aggregate passed 294/396 at 3× CPU and 396/396 at 2× growth.

On bulk cleanup, median process write counts were 73, 80 and 83
for Lisp in table order, with 13.64, 15.19 and 15.13 MiB of
`wchar`. All three C backend medians were zero. Linux process
counters include all Lisp threads and exclude separate PostgreSQL
background processes. They measure syscall traffic, not durable
device writes.

To separate checkpoint work, repeat the bulk cases six times each
on CPU 9 with a CHECKPOINT after DELETE, then measure VACUUM and
a second CHECKPOINT separately. This changes two things. The first
checkpoint makes C log fresh full-page images, and the cluster
counters now include the persistent background processes. Compare
the two measured phases within this experiment. They cannot directly
explain the original CPU ratios. The rows below give paired median
cluster CPU ratios and median cluster write traffic in MiB (Lisp / C).

| Case | Cleanup CPU / C | Cleanup + checkpoint CPU / C | Cleanup writes | Checkpoint writes |
|---|---:|---:|---:|---:|
| Indexed int4 | 2.698 | 2.017 | 13.644 / 3.062 | 0.001 / 7.493 |
| Indexed int8 | 3.608 | 2.610 | 15.186 / 2.648 | 0.001 / 7.817 |
| Heap varchar | 2.818 | 1.800 | 15.127 / 6.188 | 0.001 / 9.977 |

Cluster CPU passed 8/18 for cleanup alone and 18/18 for both
phases combined at 3×. Cluster sampling counts the leader, direct
children and threads present at both boundaries. Comparing only the
Lisp process with the C session backend gave 5/18 combined at 3×.
Absolute RSS peaks reached 343,340 / 144,572 KiB and maximum
growth 183,808 / 130,120 KiB for the Lisp process / C backend.
The checkpoint results do not replace the foreground comparisons.

A separate experiment copied packed frozen heap pages at once on the
second pass, validating each survivor and clearing dead slots. It won
22/32 indexed pairs with CPU down 3.18% and allocation flat. Shuffled
int4 saved 14% including GC but just 0.28% excluding GC. The unindexed
control rose 10.73%. Across all 40 pairs CPU fell 2.55%. Discarded.
Local archive `../pg-ha-artifacts/pg-snapshot-gate.GQUWB8` holds
both group runs, profiles, report checks and the discarded experiment.

### Separating DELETE from VACUUM

At `8d0624d37ba` the [four groups](#p03-vacuum-cleanup-reference)
passed 295/396 CPU pairs at 3× and all 396 growth pairs at 2×.
Deletion cleanup passed 2/96 CPU pairs, median 5.200× C. Peak RSS
maxima were 291,868 / 144,732 KiB for Lisp / C, with growth of
132,172 / 130,420 KiB.

For a separate diagnostic add `--deletion-cost` to both invocations
of `vacuum-reference.py` above. Use separate output paths. The same
setup, scans, counts and final freeze checks run, with only the DELETE
(`delete`) and following VACUUM (`deleted`) reported. Each operation has
96 paired observations. Run bulk and holdout together, then single
and adjacent as the first two finish. Keep CPUs 8 and 9 separate in time.

| Group and key | DELETE CPU / C | VACUUM CPU / C | DELETE WAL KiB Lisp / C | VACUUM WAL KiB Lisp / C |
|---|---:|---:|---:|---:|
| Bulk int4 | 5.522 | 5.057 | 3564 / 552 | 8769 / 129 |
| Bulk int8 | 5.847 | 5.096 | 3627 / 552 | 9460 / 129 |
| Bulk heap varchar | 9.158 | 7.014 | 8205 / 282 | 7360 / 72 |
| Shuffled int4 | 5.493 | 3.627 | 1429 / 221 | 3296 / 53 |
| Shuffled int8 | 5.715 | 4.124 | 1429 / 221 | 3581 / 53 |
| Indexed varchar | 7.393 | 8.800 | 3291 / 113 | 7665 / 60 |
| Single int4 | 5.472 | 3.875 | 193 / 28 | 420 / 7 |
| Single shuffled int8 | 4.815 | 3.711 | 193 / 28 | 456 / 7 |
| Single heap varchar | 6.333 | 5.070 | 835 / 28 | 737 / 8 |

CPU and process I/O cover the Lisp process and C session backend.
WAL measures cluster insert-position movement across the statement
and surrounding counter probes. It includes padding and concurrent
activity. Physical writes have separate counters. The table gives
medians. DELETE alone missed 96/96 CPU pairs at 3×, median 5.847×.
VACUUM missed 94/96, median 4.970×. All 192 RSS growth pairs met 2×.
Absolute peaks reached 295,156 / 144,940 KiB, growth 135,364 / 130,564.
See `../pg-ha-artifacts/pg-vacuum-delete.GRKUYh` for both runs.

### Filtering integer DML before allocating candidate rows

Like `ExecScanExtended` in `src/include/executor/execScan.h`, the scan
can evaluate its condition on a reusable slot. For a proven safe
integer predicate, read the fixed prefix after visibility checks, even
on all-fixed rows and DELETE scans that already limit decoding.
Preserve the single-column equality path. Only passing rows get
independent values for modification and potential recheck (compare
`EvalPlanQual` in `src/backend/executor/nodeModifyTable.c`).

Against `e6e8ffdaca0`, alternating implementations inside the same
servers won 35/36 DELETE comparisons. Median CPU fell 22.79%, but
subsequent VACUUM CPU rose 13.43% while VACUUM samples with measured GC rose from 6
to 18. Summing both statements within each pair gave 27/36
wins and 8.46% less CPU.

Separate builds alternated order around a common C server across
all four groups. The table shows medians of paired changes and
medians of ratios to C for the separate deletion diagnostic.

| Statement | CPU wins | CPU change | Wall change | Allocation change | Parent / C | New / C |
|---|---:|---:|---:|---:|---:|---:|
| DELETE | 78/96 | −17.27% | −15.88% | −25.78% | 6.125 | 4.776 |
| VACUUM | 45/96 | +1.14% | +0.61% | 0.00% | 5.316 | 5.268 |
| Combined | 74/96 | −7.23% | −6.67% | −10.32% | 5.767 | 5.013 |

Combined CPU fell 8.19% in bulk, 5.02% in holdout, 8.40% in single
and 3.57% in adjacent. Holdout wall time rose 4.58%. Total measured
GC CPU increased from 119 to 180 ms. Among the 35 pairs with no
measured GC on either build, combined CPU fell 6.54%. DELETE passed
3/96 CPU pairs at 3× and VACUUM passed 1/96. All 192 RSS growth pairs
met 2×. Absolute peaks for parent / new / C were 292,728 / 302,196 /
144,788 KiB and growth reached 132,572 / 142,584 / 130,348 KiB.

The unchanged cleanup comparison excludes DELETE timing. CPU pairs at
3× rose from 295 to 296 of 396, with 28/38 medians on both builds.
Median paired CPU rose 1.37%. Post-delete VACUUM alone went from 2 to
0 of 96 at 3×, median 4.998× to 4.982× C. The other 300 comparisons
went from 293 to 296 passes. All 396 RSS growth pairs met 2×, though
absolute peaks reached 292,448 / 320,208 / 144,768 KiB and maximum
growth reached 132,700 / 160,100 / 130,328 KiB.

The P01 UPDATE and DELETE controls each ran three times per build
with complete row comparisons. Median CPU ratios changed from 2.206×
to 2.230× and 2.285× to 2.056× respectively. One UPDATE exceeded 3×.
A separate sensitivity check changed just the predicate to
`id % 10 <> 0` to test the cost of reading matching prefixes twice.
All six new measurements met 3×, with medians of 2.507× and 2.148×.
The trailing text column makes UPDATE a control for the existing
prefix path. These small samples are outside Suite v1. Scripts, raw measurements
and reports are in `../pg-ha-artifacts/pg-delete-prefix.3ESaJ4`.

### CPU inside post-delete VACUUM

At `ac884ac0877`, run the existing deletion diagnostic on one Lisp
server per group, five repetitions per case. Inside
[`heap-vacuum-relation-locked`](backend/access/vacuum/vacuumlazy.lisp),
sample process CPU and WAL position on entry, before index cleanup,
before heap slot reuse, after each batch and on exit. Charge each
stage for its own publication. Scan includes remaining work outside
the other two stages. The table gives independent medians, including
GC. WAL positions include segment padding.

| Group and key | Scan CPU % | Index CPU % | Reuse CPU % | Index WAL KiB | Reuse WAL KiB |
|---|---:|---:|---:|---:|---:|
| Bulk int4 | 40.7 | 23.7 | 34.6 | 1770 | 3238 |
| Bulk int8 | 38.0 | 29.6 | 32.4 | 2477 | 3238 |
| Bulk heap varchar | 100 | 0 | 0 | 0 | 0 |
| Shuffled int4 | 40.8 | 30.0 | 29.6 | 709 | 1297 |
| Shuffled int8 | 38.7 | 34.6 | 26.3 | 994 | 1297 |
| Indexed varchar | 47.3 | 8.3 | 44.6 | 231 | 5463 |
| Single int4 | 49.0 | 26.7 | 22.8 | 89 | 169 |
| Adjacent shuffled int8 | 47.0 | 30.8 | 22.4 | 124 | 169 |
| Adjacent heap varchar | 100 | 0 | 0 | 0 | 0 |

Separate cycle counters subtracted nested calls. WAL and I/O took
45.1–64.4% of elapsed ticks across cases. In a further bulk and
holdout pass, WAL writes took 9.3–12.5%, sync 0.1–0.2%, relation
writes 4.2–7.6% and reads 3.5–9.5%. These overlap the stage CPU
breakdown above. Neither profile measures a performance change.

PostgreSQL [logs unused offsets during the second pass](../backend/access/heap/vacuumlazy.c#L2868).
Two repetitions per case compared each source page to the unstamped
reuse proposal. Across 3,390 proposals only 124,000 bytes changed,
all before the end of the line pointers. In a separate pass, applying
the [existing unused-slot actions](backend/storage/wal-page-image.lisp#L699)
without compaction reproduced all 3,390 proposals byte for byte.
Sort offsets first. The initial probe failed on single int4 because
inline offsets have unspecified order and replay requires increasing
slots. The normal path already limits direct action generation to bitmaps.

The probe compared proposal bytes only. It did not check visibility
return values or publication. A shortcut would still need to verify the
predecessor and visibility, preserve index durability before reuse,
and fall back after concurrent changes. Compare with the
[earlier compact replay losses](#compact-replay-during-indexed-cleanup)
before investing in a new publication path.

Local archive `../pg-ha-artifacts/pg-cleanup-profile.xf0STN` contains
the drivers and raw results. Invoke the following with `python3 -B`.
Use `stages.py phase*.jsonl` for CPU,
`report.py adjacent.jsonl bulk.jsonl holdout.jsonl single.jsonl` and
`breakdown.py io*.jsonl` for elapsed ticks, and `verify.py` and
`verifyproof.py` for page counts. Two incomplete bulk timing runs
skipped records with negative allocation deltas during parsing. The
final parser accepts signed deltas and verifies that exclusive ticks
sum to the total. The first bulk CPU run retained zero-count index
stages for the heap case. The corrected run excludes inactive stages.

### Packed heap proposals and DELETE scan costs

On `4553849adb8` a prototype verified tuple positions, frozen inserts,
absent deleters and dead offsets on the current page before copying
the tuple region as one span. It retained the existing WAL and
compare-and-publish path. In the bulk and holdout groups, alternate
parent, prototype, prototype, parent three times per case on one
server per group. Indexed cleanup won 19/30 pairs with median CPU
down 3.34%, 1.71% after subtracting GC CPU and allocation down 0.02%.
The unchanged heap-only case rose 6.12%. Discarded the prototype.
Rechecking the page still required walking the surviving tuples.

On the parent, measure DELETE separately for five repetitions per
case. Subtract nested page claims from the scan. As shares of elapsed
ticks in DELETE execution and WAL commit, the scan including predicate
and callback took 64.6–68.3% on the four integer cases and 38.1–40.5%
on the two varchar cases. Page claims took 13.9–19.2%. WAL commit
took 16.3–19.1% for integers and 38.5–42.7% for varchar.

### Sharing page visibility during writer scans

Like PostgreSQL's [page-at-a-time scan](../backend/access/heap/heapam.c#L595),
the [generic heap scan](backend/access/heap/heap_scan.lisp) can keep
visibility state for one page and snapshot. It now shares the existing
fixed-width reader's check. A writer can reuse visibility for another
transaction's insert with the same xmin, no deleter, no invalid xmin
flag and the same XID reference. Its own inserts still need individual
command ID checks. The scan reconstructs retained tuple XIDs using
the reference from the visibility decision even across filter calls.

An initial version alternated the scan on the same servers using the
bulk and holdout sequence above. DELETE won 29/36 pairs with median
CPU down 7.62%. The separate builds below also preserve the visibility
reference for retained tuples. Reverse order around the shared C server
after each sample, using the [four groups](#p03-vacuum-cleanup-reference).
Run the deletion diagnostic separately from the unchanged comparison.

| DELETE inputs | CPU wins | Paired CPU | Parent / C | New / C |
|---|---:|---:|---:|---:|
| Integer | 49/66 | −7.13% | 4.443 | 4.202 |
| Varchar | 17/30 | −0.71% | 9.103 | 7.786 |
| All | 66/96 | −5.03% | 4.699 | 4.520 |

DELETE wall time fell 5.16% and median allocation was flat. CPU passes
at 3× held at 6/96. On the 24 samples populated one row per transaction,
CPU fell only 0.44% and passes fell from six to five. Summing DELETE
and subsequent VACUUM within each pair gave 58/96 wins and 2.12% less
CPU. All 192 RSS growth pairs passed 2×. Absolute peaks for parent /
new / C were 309,872 / 293,340 / 144,960 KiB and maximum growth was
150,212 / 133,648 / 130,528 KiB.

The original cleanup comparison excludes DELETE timing. Both builds
passed 293/396 CPU pairs at 3×, 285 at 2× and 28/38 medians at 3×.
Complete phases rose from 26 to 27. Median paired CPU rose 1.53%.
Post-delete VACUUM still passed just 1/96 pairs per build. All 396
growth pairs passed 2×. Absolute peaks for parent / new / C were
320,556 / 319,664 / 144,536 KiB and growth reached 160,448 / 159,672 /
130,356 KiB.

P01 UPDATE and DELETE passed all six CPU pairs on the new build.
The [dense controls](#filtering-integer-dml-before-allocating-candidate-rows)
also passed six. Dense DELETE slowed 3.55% in the three paired samples
and 2.06% in twelve same-server pairs. The P01 scan, sort, aggregate,
COPY OUT and join controls passed all 15 CPU pairs on both builds at
3× and 12/15 at 2×. COPY OUT rose 8.87% across three pairs.
Switching only `heapam-scan-page` in a running server cannot isolate
the effect on these five controls. Instrumentation counted zero calls
to that function on each, versus 32 per dense DML operation. Separate
builds also recompile inlined visibility checks.

In 12 further fresh pairs each, dense DELETE and COPY OUT both won
7/12, with median paired CPU changes of −2.12% and −0.95%. All 24
CPU pairs met 3× on both builds. At 2× dense DELETE rose from three
passes to five while COPY OUT fell from three to one. The larger
sample did not reproduce a consistent slowdown. Keep both controls.

All measurements here are outside Suite v1. The separate builds
precede a local variable rename, formatting and removal of a redundant
local inline declaration. The helper is globally inline. The final
source passed the unit, DML, replay, crash recovery and shutdown tests.
The [packed proposal](#packed-heap-proposals-and-delete-scan-costs),
DELETE profiles, drivers, patches and raw comparisons are in
`../pg-ha-artifacts/pg-reap-fast.m7zbIc`.

### Passing qualified heap offsets to DELETE

[PostgreSQL's DELETE executor](../backend/executor/nodeModifyTable.c#L1531)
can identify a target by its physical location. For a single-table
DELETE eligible for batching, [the Lisp scan](backend/access/heap/heap_scan.lisp)
now passes a block and line-pointer number when the fixed prefix test
decides the entire predicate. It checks visibility before qualifying
each tuple. The retained snapshot prevents slot reuse. The writer
still validates every claim on the page before publishing any change
and reads external TOAST pointers from the claimed versions. On a
rejected batch the scalar path fetches the row and rechecks successors.
UPDATE, RETURNING and joined deletes retain their normal tuple inputs.

On `4c9a6d4752c`, alternate parent, experiment, experiment, parent
three times per bulk and holdout case on one Lisp server per group.
Giving each matching row an otherwise empty tuple object won 31/36
DELETE comparisons with median CPU down 11.84% and allocation down
17.06%. Passing offset numbers directly won 34/36 with CPU down
12.39% and allocation down 33.78%. Combining each DELETE with its
following VACUUM gave 28/36 wins and 8.14% less CPU. The final code
shares batch boundaries with the tuple path and restricts offset
delivery to scans with a complete predicate filter.

Run the [separate DELETE diagnostic](#separating-delete-from-vacuum)
on independent builds with the same C server in each block. Reverse
order after every sample. These are medians of paired changes and
medians of individual CPU ratios to C.

| DELETE inputs | CPU wins | CPU | Allocation | Parent / C | New / C |
|---|---:|---:|---:|---:|---:|
| Integer | 57/66 | −13.08% | −33.87% | 4.229 | 3.681 |
| Varchar | 25/30 | −11.17% | −7.86% | 7.582 | 7.153 |
| All | 82/96 | −12.57% | −26.95% | 4.472 | 3.887 |

DELETE wall time fell 11.92% and 3× CPU passes rose from 7 to 13.
All nine DELETE medians still missed 3×. The 24 separate-insert
cases won 20 pairs with 7.88% less CPU. Subsequent VACUUM lost two
3× passes (6 to 4) and its median ratio rose from 4.964 to 5.005.
Summing the two statements within each pair gave 71/96 wins, 7.33%
less CPU and 10.19% less allocation. All 192 RSS growth comparisons
passed 2×. Absolute peaks for parent / new / C were 296,052 /
279,252 / 144,952 KiB and growth reached 136,276 / 119,200 /
130,508 KiB.

The P01 UPDATE and DELETE controls and their dense variants each ran
three times. All 12 CPU comparisons met 3× on both builds. DELETE CPU
fell 12.01% at 25% selectivity and 18.34% at 90%. Dense UPDATE rose
3.48%. In 12 further same-server comparisons per dense case, UPDATE
won six with median CPU up 1.31%. DELETE won eleven with CPU down
24.10%. The five P01 read controls passed 15/15 CPU pairs at 3× on
both builds, with 2× passes up from eight to nine.

The unchanged cleanup comparison excludes DELETE timing. CPU passes
at 3× rose from 293 to 295 of 396, with 28/38 medians on both builds
and complete phases up from 27 to 28. Post-delete VACUUM passed only
1/96, median 4.872× C. All 396 growth comparisons met 2×. Absolute
peaks were 320,308 / 284,968 / 144,544 KiB and growth reached
160,020 / 124,956 / 130,188 KiB.

The [savepoint comparison](t/interop/joined_dml.py) spans three heap
pages. A separate instrumented run forced the second of eight batches
to reject all 64 candidates before publication. Scalar retry produced
the expected 103 survivors after 410 deletions. Rolling back to the
savepoint restored all 513 keys. The [concurrent UPDATE test](t/update-concurrency.sh)
also verified that DELETE leaves a changed row whose successor fails
the predicate.

These diagnostics are separate from Suite v1. The local archive
`../pg-ha-artifacts/pg-dml-qual.u8abGU` contains the patches, drivers,
raw measurements, forced rejection check and test logs.

### Reading integer predicates directly from heap pages

After proving that casts preserve the value and divisors are positive,
UPDATE and DELETE can compare a single integer or its signed remainder
directly on canonical heap tuples. PostgreSQL's `int2mod`, `int4mod`
and `int8mod` keep the dividend's sign, as does Lisp `rem`. NULLs,
missing attributes and compound conditions still use row evaluation.
The existing fixed-prefix layout check limits which tables qualify.

The four `--deletion-cost` groups compared `603b717c245` and the
new build against the same C server, reversing order after each sample.
CPU changes are medians of paired changes. Ratios are medians of
individual comparisons to C. Both integer and varchar tables filter
on the integer key.

| DELETE inputs | CPU wins | CPU change | Parent / C | New / C |
|---|---:|---:|---:|---:|
| Integer | 65/66 | −28.58% | 3.674 | 2.553 |
| Varchar | 27/30 | −13.34% | 6.960 | 5.969 |
| All | 92/96 | −24.01% | 3.948 | 3.129 |

DELETE wall time fell 22.03% and median allocation was unchanged.
CPU passes at 3× rose from 2 to 45 of 96. Bulk int4 and int8 reached
2.511× and 2.528× C. Their shuffled holdouts reached 2.512× and
2.318×. The other five medians still missed. Separate inserts in the
`single` and `adjacent` groups won 23/24 pairs but reached only 3.560× C.

Subsequent VACUUM won 48/96 pairs (−0.32% CPU, 5.023× C).
Adding both statements within each pair gave 85/96 wins, 10.99%
less CPU and 11.06% less wall time. Across the 54 pairs with no GC
in either build the combined CPU saving was 13.02%. All 192 RSS
growth pairs met 2×. Absolute peaks for parent / new / C were
283,096 / 278,656 / 145,012 KiB and maximum growth was
123,100 / 118,652 / 130,508 KiB.

The original cleanup run with untimed DELETE held at 293/396 CPU
pairs at 3× and 288/396 at 2×. Post-delete VACUUM gained one
3× pass (1/96, median 4.874× C). The other 300 comparisons lost
one on the shuffled int8 initial VACUUM. All 396 RSS growth pairs
met 2×. Absolute peaks for parent / new / C were 284,980 / 284,504 /
144,880 KiB and maximum growth was 125,304 / 124,892 / 130,432 KiB.

The P01 UPDATE and DELETE controls and their dense variants each ran
three times. All 12 comparisons met 3× CPU and 2× RSS growth, with
identical final rows on all three engines. DELETE CPU fell 16.59%
on P01 and 12.38% with 90% of rows matching. UPDATE rose 2.23%
and 0.41% respectively. All 15 P01 read controls met 3× CPU, with
2× passes down from 11 to 9. Aggregate and COPY OUT rose 8.23%
and 12.30% in this small sample.

Six further pairs per read in each server launch order put aggregate
at −0.61% CPU and COPY OUT at +2.33% across both orders. COPY OUT
lost 8/12 CPU comparisons, with flat median allocation and −0.33%
wall time. Neither read executes the changed predicate. Keep the CPU
difference visible as an unresolved control result. Both builds passed
24/24 at 3× CPU, 3/24 at 2× CPU and 24/24 at 2× RSS growth.

The signed comparison property checks all six operators in both
orders against ordinary evaluation. Separate tests cover widening
casts, integer extrema and SQL parity with C. Strict compilation,
2,614 unit tests, 1,178 legacy checks, DML and concurrency tests,
portal snapshots, VACUUM, physical replay, crash recovery and
shutdown passed. These diagnostics are separate from Suite v1.
Local archive `../pg-ha-artifacts/pg-int-qual.qXLo6r` includes the
drivers, patches, observations and test logs.

### Reusing visibility map pages during row changes

Like [heap_delete](../backend/access/heap/heapam.c), a page claim must
publish its header changes and visibility clear together. Successive
heap blocks often share the same 8 KiB map page. The first clear can
stage a private copy. Subsequent clears can update a single byte at
outer batch publication if the map is still resident, recyclable
and unborrowed, and the current write would preserve the entire WAL
contributor list. The [shared publication code](backend/access/heap/visibilitymap.lisp)
also serves lazy VACUUM. Nested batches stage replacements so reads
see the edit and abort can discard it.

Instrumenting the new build on the bulk and holdout groups found
one full map write per DELETE. The heap varchar case deferred 1,020
of 1,021 edits to publication, indexed varchar 408 of 409, both bulk
integers 442 of 443 and both shuffled integers 176 of 177.

Against `f5cc8d14a13`, run the [separate DELETE diagnostic](#separating-delete-from-vacuum)
on all four groups with C and both builds in each block. Reverse
order after each sample. Changes are medians of paired changes and
ratios are medians of individual comparisons to C.

| DELETE inputs | CPU wins | CPU | Allocation | Parent / C | New / C |
|---|---:|---:|---:|---:|---:|
| Integer | 45/66 | −6.61% | −78.13% | 2.818 | 2.563 |
| Varchar | 21/30 | −10.48% | −59.22% | 6.045 | 5.334 |
| All | 66/96 | −8.82% | −75.21% | 3.141 | 3.032 |

DELETE wall time fell 9.16%. CPU passes rose from 45 to 48 at 3×
and 4 to 9 at 2×. The following VACUUM fell from 7 to 4 at 3×.
Combined within each pair, the statements won 58/96 with 5.81% less
CPU, 6.22% less wall time and 19.75% less allocation. The 48 pairs
without measured GC saved 3.71% CPU. Combined CPU rose 2.03% and
3.09% in the two separate-insert groups. All 192 RSS growth pairs
met 2×. Absolute peaks for parent / new / C were 287,660 / 278,884 /
144,760 KiB and growth reached 127,348 / 119,208 / 130,384 KiB.

On one server per group, alternate parent and new code in ABBA
order six times per bulk and holdout case. DELETE won 67/72
(−7.50% CPU, −79.06% allocation). The following VACUUM rose 3.11%
and the combined CPU fell 2.78%. [Varying the deletion stride](#varying-the-size-of-maintenance-records)
gave 35/36 DELETE wins (−8.65% CPU, −78.11% allocation), with
VACUUM down 0.94% and combined CPU down 4.53%.

The original 396 comparisons leave DELETE untimed. CPU passes fell
from 295 to 292 at 3× and 290 to 282 at 2×. Complete 3× phases
fell from 27 to 25, with 28/38 medians passing on both builds.
Post-delete VACUUM gained one 3× pair, with median CPU down 1.66%.
Four control misses coincided with GC on the new build. These were
bulk heap varchar repeat samples 2, 8 and 14, and single int4 freeze
sample 6. Repeat heap varchar CPU rose 11.34%. On a shared server
it fell 8.89% over 12 pairs, with no measured GC in that phase.
Keep the separate-build misses in the record and monitor GC timing.
All 396 RSS growth pairs met 2×. Absolute peaks for parent / new / C
were 284,968 / 274,096 / 144,728 KiB and maximum growth was
124,888 / 114,048 / 130,424 KiB.

All 12 P01 DML and 15 read control pairs met 3× CPU and 2× RSS
growth. Dense DELETE rose 7.12% in three fresh comparisons and
7.56% on one server over 12 pairs. Two more servers alternated
modes in reverse order of each other (+3.26% and −1.46% over 24 pairs each),
with a pooled median of −0.54%. All final rows matched.

Strict compilation, 2,617 unit tests, 1,178 legacy checks, DML,
concurrency, portal snapshots, VACUUM, physical replay, crash recovery
and shutdown passed. The local archive `../pg-ha-artifacts/pg-claims.ruv47C`
includes the scripts, records, test logs and reports. Use `bytype.py`
for the separate diagnostic, `summary.py` for the original comparison
and `aggregate.py verify*.jsonl` or `aggregate.py vary*.jsonl` for
the paired implementation switches. Suite v1 is unchanged.

### DELETE execution and publication costs

At `db60909d6fd`, repeat the [separate DELETE diagnostic](#separating-delete-from-vacuum)
with all four groups and normal durability. Measure process CPU inside
`exec-delete-subqueries` (including scan and row claims) and [transaction
publication](backend/storage/wal-transaction-publication.lisp). Subtract
nested calls to avoid double counting. Publication includes commit,
page encoding, record append, flush and application. The counters can
include other threads. Five of 96 DELETE samples had measured GC.
Keep that cost and CPU outside the wrappers in the statement total.

Each cell is a median of paired measurements. CPU ratios use the
entire paired C DELETE as denominator. The fourth column is a share
of Lisp CPU. The fifth subtracts only page encoding, record append
and remaining page append CPU from each Lisp total, keeping flush,
application and other commit costs. This hypothetical subtraction
does not measure an alternative implementation. WAL compares observed
insert position deltas.

| DELETE case | CPU / C | Execution / C | Publication | CPU less encoding and append / C | WAL bytes / C |
|---|---:|---:|---:|---:|---:|
| Bulk int4 | 2.284 | 1.495 | 33.7% | 1.901 | 6.46 |
| Bulk int8 | 2.211 | 1.453 | 32.3% | 1.834 | 6.57 |
| Bulk heap varchar | 5.101 | 2.234 | 54.8% | 3.606 | 29.07 |
| Shuffled int4 | 2.228 | 1.417 | 32.3% | 1.839 | 6.47 |
| Shuffled int8 | 2.204 | 1.456 | 30.4% | 1.870 | 6.47 |
| Indexed varchar | 4.043 | 1.747 | 53.1% | 2.857 | 29.14 |
| Single int4 | 3.030 | 1.942 | 25.2% | 2.742 | 6.98 |
| Adjacent shuffled int8 | 2.980 | 1.843 | 24.5% | 2.660 | 6.98 |
| Adjacent heap varchar | 3.769 | 1.911 | 41.8% | 3.043 | 29.53 |

In this instrumented run, 57/96 DELETE and 1/96 following VACUUM
pairs met 3× CPU. All 192 RSS growth pairs met 2×. Absolute peaks
were 287,108 KiB for Lisp and 144,948 KiB for C, with growth of
127,424 and 130,572 KiB respectively. Use the uninstrumented runs
above for performance comparisons.

[C heap DELETE](../backend/access/heap/heapam.c#L3138) registers a
tuple deletion with its buffer. The Lisp transaction path stages
[page images](backend/storage/wal-page-append.lisp). On bulk heap varchar,
page application alone used 0.889× C CPU. Encoding and record append
used 0.527× and 0.667× respectively. A design that addresses only
WAL volume leaves substantial costs on both sides of the append.

Bulk heap varchar took a median 524 process read calls versus seven
on indexed varchar. A disposable build copied published or borrowed
clean pages for owned reads. Alternate parent, trial, trial, parent
six times per bulk and holdout case. Median read calls stayed the
same in every case. DELETE won 44/72 pairs (−1.99% CPU), combined
DELETE and VACUUM won 36/72 (+0.06%). Discarded the trial.

In a separate instrumented pass per case on the parent,
bulk heap varchar took 1,021 clean cache entries. Of the 509 calls to
`smgr-read-locked` during that DELETE, zero came through the owned
`smgr-read-wal-visible` path. Indexed varchar took 409 clean entries
with zero such reads. Process read counts include other file activity
and do not measure physical device reads.

Local archive `../pg-ha-artifacts/pg-delete-breakdown.6h6pIa` contains
the raw pairs, wrappers and trial. Run `python3 analyse.py bulk holdout single adjacent`
for exclusive CPU, `python3 io.py cpu*.jsonl verify*.jsonl` for reads
and `python3 aggregate.py verify*.jsonl` for the trial. The two
`observe*.txt` reports give other reads, owned reads and clean takes
in that order. Suite v1 is unchanged.

### Using all-visible pages during DELETE

[PostgreSQL's heap scan](../backend/access/heap/heapam.c#L742)
can skip tuple visibility checks on all-visible pages outside recovery.
The [Lisp DELETE scan](backend/access/heap/heap_scan.lisp) uses the separate
visibility map. It pins the heap version and reads its bit under one
WAL lock. Predicate evaluation and callbacks run after releasing the
lock. Restrict the shortcut to qualified TID scans under the active
writer's registered statement snapshot on the primary. Private relation
replacements, nested batches and unmapped pages use ordinary visibility.
Invalidated inserts remain excluded. The writer still checks every claim.

Compare `56f5f15615f` and the change to C across the four
[DELETE diagnostic](#separating-delete-from-vacuum) groups, reversing
the order of the three servers after each sample. CPU changes are
medians of paired changes. The last two columns give median ratios.

| DELETE inputs | CPU wins | CPU | Parent / C | New / C |
|---|---:|---:|---:|---:|
| Integer | 57/66 | −10.62% | 2.401 | 2.131 |
| Varchar | 16/30 | −1.14% | 5.669 | 5.554 |
| All | 73/96 | −9.43% | 2.636 | 2.254 |

DELETE wall time fell 8.50% and median allocation was flat.
CPU passes rose from 56 to 65 at 3× and from 6 to 16 at 2×.
Single-row insert groups benefited most. Int4 went from 3.045×
to 2.399× and shuffled int8 from 3.244× to 2.166×. All six
integer medians passed 3×. The three varchar medians still missed.
Bulk heap varchar was flat (−0.03%) and indexed varchar rose 7.44%
over six pairs. Adjacent heap varchar fell 14.24% to 3.555×.

The following VACUUM kept 2/96 CPU pairs at 3×. Within each pair,
combined DELETE and VACUUM CPU fell 4.92% (66/96 wins), with 3×
passes up from 12 to 26. All 192 RSS growth pairs met 2×. Absolute
peaks were 279,700 / 279,976 / 144,952 KiB for parent / new / C,
with maximum growth of 119,964 / 120,420 / 130,504 KiB.

On one server per bulk and holdout group, alternate parent, new,
new, parent six times per case. DELETE won 51/72 pairs (−5.27% CPU)
and combined CPU fell 3.62%. Bulk heap and indexed varchar DELETE
fell 1.60% and 2.03%. Treat both as inconclusive. With
[varying strides](#varying-the-size-of-maintenance-records), DELETE
won 29/36 pairs (−9.25% CPU) and combined CPU fell 5.52%.

All 12 P01 DML and 15 read controls met 3× CPU and 2× RSS growth.
Read CPU rose 3.49% and ordinary DELETE rose 8.44% over three pairs.
On one server across 12 pairs, ordinary DELETE rose 0.79% in CPU
and 13.33% in measured allocation. Separate-build allocation fell
0.01%. Track the control alongside indexed varchar.

The two-session check held a repeatable-read snapshot across a later
insert and VACUUM. DELETE visited 20 pages through the shortcut and
preserved the later insert. Own inserts, savepoint rollback and outer
rollback passed. The property test compares filter and stop order
including invalidated tuples. The page test publishes a replacement
while retaining the old handle and checks both versions.

Local archive `../pg-ha-artifacts/pg-visible-claims.9UpoHk` contains
the comparisons and test logs. Run `python3 bytype.py` for separate
builds, `python3 aggregate.py guarded*.jsonl` for the final switch
and `python3 aggregate.py vary*.jsonl` for varying strides.
`verify*.jsonl` covers the earlier prototype. Suite v1 is unchanged.

### Visibility map lookups during deletion cleanup

At `a4abee1f4aa`, repeat the bulk and holdout cases from the
[DELETE diagnostic](#separating-delete-from-vacuum) on CPUs 9 and 16.
Profile five post-delete VACUUMs per case. Count page acquisitions
across heap, index and visibility map reads, including cache hits.
Subtract nested counters when attributing allocation. The single-pass
compactor accepted all 13,320 attempts. Each of the 30 initial heap
scans called `vacuum-scan-page-proposal` only for its first page.
Indexed tables still built separate proposals after index cleanup.

The [scan](backend/access/vacuum/vacuumlazy.lisp) can already skip
uniform frozen ranges. A disposable prototype checked the first and
last partial bytes and intervening bytes for uniform status, including
zero. For clear ranges it still scanned every heap page, skipping
individual map lookups and redundant clears until the batch ended.
The [index cleanup boundary](../backend/access/heap/vacuumlazy.c#L2767)
and durability settings stayed in place. Two instrumented trials per
case confirmed zero individual status calls and the same compactor
acceptance. The counts below are medians per VACUUM.

| Case | Page acquisitions before → trial | CPU wins | Paired CPU | Paired CPU less GC |
|---|---:|---:|---:|---:|
| Bulk int4 | 2,050 → 1,163 | 7/12 | −10.96% | −6.80% |
| Bulk int8 | 2,159 → 1,272 | 6/12 | +0.38% | −3.66% |
| Heap varchar | 2,047 → 1,025 | 5/12 | +5.01% | +4.84% |
| Shuffled int4 | 841 → 486 | 7/12 | −4.80% | −3.14% |
| Shuffled int8 | 929 → 574 | 4/12 | +7.85% | +3.66% |
| Indexed varchar | 1,676 → 857 | 8/12 | −9.58% | −7.16% |

For timing, alternate parent, trial, trial, parent six times per case
on one server per group without the stage counters. VACUUM won 37/72
pairs, with median CPU down 1.92%, wall time down 1.82% and allocation
down 0.36%. The unchanged DELETE phase also moved down 1.62% in CPU.
Combined DELETE and VACUUM won 38/72 pairs. The shared
server peaks / growth above ready were 372,808 / 212,584 KiB for
bulk and 340,468 / 179,656 KiB for holdout. These comparisons have
no C denominator. Discarded the trial because the CPU improvement
did not hold across types or layouts.

Across the 30 parent profiles, `buf-write` and `wal-primary-append-pages`
together accounted for a median 90.80% of statement allocation. The
corresponding case medians ranged from 84.34% to 94.11%. This measures
allocated bytes, including instrumentation overhead. It does not show
how much CPU eliminating a copy would save.

Local archive `../pg-ha-artifacts/pg-cleanup-page.Rc8wTM` contains the
prototype and raw samples. Use `python3 summary.py` for count and
allocation checks and `python3 aggregate.py verify*.jsonl` for timing.
The Suite v1 score is unchanged.

### Cost of rebuilding pages after index cleanup

At `e8530ea5525`, run five repetitions per bulk and holdout case on
one Lisp server per group. Use the existing deletion diagnostic and
measure the following VACUUM. Subtract nested process CPU counters
inside locked heap vacuum. Each column gives the median percentage of
that locked interval, including GC and instrumentation. The first pass
measures the cost of building the slot reuse proposal separately from
publishing it. A second run splits out encoding, record append excluding
sealing, and page record reading and validation across the interval.
The latter includes collecting page locations when requested.

| Case | Reuse proposal | All page append work | Encoding (second run) | Record append (second run) | Validation (second run) |
|---|---:|---:|---:|---:|---:|
| Bulk int4 | 6.8 | 25.9 | 13.5 | 10.7 | 13.1 |
| Bulk int8 | 6.0 | 23.5 | 11.1 | 9.6 | 19.6 |
| Heap varchar | 0 | 30.2 | 13.5 | 12.6 | 4.4 |
| Shuffled int4 | 8.1 | 22.8 | 11.9 | 9.7 | 4.0 |
| Shuffled int8 | 7.1 | 23.0 | 12.0 | 10.2 | 4.0 |
| Indexed varchar | 3.7 | 38.1 | 22.8 | 12.6 | 4.3 |

Validation included GC in three of five bulk int4 and all five bulk
int8 runs. Avoid attributing that CPU to the validation algorithm.
Even eliminating the whole proposal would leave most cleanup work
intact. Preserve [index cleanup before slot reuse](../backend/access/heap/vacuumlazy.c#L2767).

A disposable single-worker prototype retained the previous scan's
retired page and record buffers across scans with the same watermark.
Alternate parent, prototype, prototype, parent six times per case with
fresh data. VACUUM won 42/72 pairs, with median paired CPU down 2.14%,
wall time down 2.73% and allocation down 27.41%. Indexed varchar CPU
fell 11.72%, but heap varchar rose 0.11% and recorded GC in six samples
versus one. Combined DELETE and VACUUM CPU fell only 1.56%. Discarded
the prototype. Shared server peak / growth above ready reached
371,668 / 210,996 KiB for bulk and 332,320 / 172,016 KiB for holdout.
These runs have no C denominator and leave Suite v1 unchanged.

Local archive `../pg-ha-artifacts/pg-reap-proof.9dqjmX` contains the
drivers, trial and raw samples. Run `python3 report.py meter*.jsonl`,
`python3 report.py deep*.jsonl` and `python3 aggregate.py verify*.jsonl`.

At `5f589c95fb8`, test the potential savings from carrying forward
the first pass's survivor classification. In disposable single-writer
servers, copy the compacted page, clear the listed dead slots and
assume all survivors are frozen. Before and after timing each case,
compare the entire proposal and all return values with the ordinary
path. All 3,390 comparisons matched. Concurrent changes could invalidate
that assumption, so the trial omits costs a production version would
incur to prove the predecessor is current and eligible.

Run all nine deletion cases with three ABBA blocks per case on one
server per group. Indexed VACUUM won 33/42 CPU comparisons (−6.39%,
−5.02% after subtracting measured GC CPU, −0.01% allocation). The two untouched heap
controls won 5/12 (+4.43% CPU). Across all 54 pairs, DELETE and
VACUUM together saved 2.60% median CPU with allocation up 0.10%.
Maximum shared peak / growth through cleanup was 339,900 / 179,404 KiB. Discarded
the shortcut. No C comparison or Suite v1 change. Run `python3 verify.py`
and `python3 aggregate.py *.jsonl` in `../pg-ha-artifacts/pg-reap-copy.e34UWv`.

### P03 dead tuple lookup during index cleanup

At `a51a5cfc82c`, compare block lookup in the existing dead tuple store
with a vector spanning the remaining heap batch, capped at 8,192
entries. PostgreSQL also groups [offsets by heap block](../backend/access/heap/vacuumlazy.c#L3544).
Keep the sparse representation for arbitrary lists and the same inline
offsets and bitmaps in both builds. Preserve index deletion before slot
reuse. The trial is archived in `../pg-ha-artifacts/pg-leaf-cleanup.Zsmu6h`.

Five instrumented cleanups per case measured exclusive process CPU in
[leaf survivor copying](backend/access/btree/btvacuum.lisp). The first
percentage is the median share of the entire parent VACUUM. The last
column uses separate builds without instrumentation and measures the
whole VACUUM, paired by sample on fresh data.

| Indexed case | Copy share | Copy µs before → trial | VACUUM CPU change |
|---|---:|---:|---:|
| Bulk int4 | 6.4% | 1,349 → 1,398 | −5.16% |
| Bulk int8 | 6.1% | 1,396 → 1,378 | −0.17% |
| Shuffled int4 | 10.1% | 884 → 588 | +0.78% |
| Shuffled int8 | 10.8% | 962 → 647 | +0.84% |

Alternating the store constructor on one trial server per group at six
deletion densities gave 43/72 VACUUM wins and −2.79% median CPU.
Shuffled int4 and int8 improved 6.18% and 4.24% there. Even the
unindexed varchar control moved +10.91%, with GC in four of twelve
samples versus three.
Combined DELETE and VACUUM CPU changed −1.26%.

Across all four groups of the separate-build deletion diagnostic,
the trial won 52/96 cleanup pairs (−0.73% CPU, −0.28% allocation).
Only 1/96 met 3× C on each build. All nine cleanup medians missed.
DELETE passed 65 → 64/96 CPU pairs at 3×. All 192 RSS growth pairs
met 2× on both builds. Peak / growth in KiB was 274,340 / 114,780 →
273,544 / 113,568 for Lisp and 144,784 / 130,408 for C.

Discarded the trial. Shuffled int8 needed 30.8% off its parent median
of 4.338×, well beyond even the entire measured copy share. Indexed
varchar needed 60.0% off 7.491× and made no plain survivor copies.
Run `python3 leaf.py`, `python3 aggregate.py vary*.jsonl` and
`python3 ceiling.py` in the archive. Suite v1 is unchanged.

### P03 foreground writes and checksum traffic

At `b12a90ee1e1`, trace the four existing `--deletion-cost` groups in
`../pg-ha-artifacts/pg-cleanup-samples.9o0h09`. Count bytes passed to
the wide CRC32C kernel by the query backend, including repeated passes
over the same bytes. Short slices using other kernels are excluded.
Each Lisp cell is the median of three instrumented observations with
row count and final freeze checks. For context, use the 96 original C
cleanup observations from `pg-leaf-cleanup.Zsmu6h` with matching workload
settings. Run `python3 summary.py` in the new archive. All sizes are
decimal MB. These are traffic measurements outside Suite v1.

| Group and table | DELETE CRC | VACUUM CRC | VACUUM WAL advance C / Lisp | VACUUM Lisp wchar |
|---|---:|---:|---:|---:|
| Bulk int4 | 18.172 | 40.843 | 0.132 / 9.531 | 14.305 |
| Bulk int8 | 18.172 | 44.627 | 0.132 / 9.154 | 15.922 |
| Bulk varchar heap | 71.233 | 40.065 | 0.074 / 7.471 | 15.861 |
| Shuffled int4 | 7.28 | 15.427 | 0.054 / 3.375 | 5.883 |
| Shuffled int8 | 7.28 | 16.637 | 0.054 / 3.667 | 6.896 |
| Indexed varchar | 16.78 | 29.912 | 0.062 / 8.81 | 9.858 |
| Single int4 | 0.975 | 2.082 | 0.007 / 0.43 | 0.743 |
| Adjacent shuffled int8 | 0.983 | 2.117 | 0.008 / 0.467 | 0.895 |
| Adjacent varchar heap | 4.258 | 4.043 | 0.008 / 0.754 | 1.608 |

The C session backend recorded zero `wchar` in all 96 cleanup observations.
[C lazy vacuum](../backend/access/heap/vacuumlazy.c) marks buffers dirty
and logs pruning. Other processes and later checkpoints can still write
those pages. Lisp counters cover the whole server. WAL position changes
include alignment and segment boundaries. Neither counter measures
physical disk traffic.

In a separate bulk varchar DELETE trace (`nestedbulk.jsonl`), dirty
scratch accounted for just 32 KiB. Crossing the 8 MiB transaction spool
limit cost three passes of 8,399,056 bytes each. The [spool](backend/replication/logical-spool.lisp)
checksums the retained prefix and overflow when spilling and verifies
both on seal and apply. These passes accounted for 35.4% of wide CRC
bytes alongside the page and WAL record checks. Both smaller varchar
DELETE cases still miss without crossing this limit.

Separate wall-clock sampling of the query backend at 250 µs over 12
repetitions per bulk and holdout case found 121/539 non-poll self samples
in wide CRC on bulk varchar DELETE. On the following VACUUM, `__write`
and `pread64` took 138/450 samples combined and wide CRC took
42/450. Both denominators include samples grouped under `elsewhere`
(46 and 89 respectively). Run `python3 report.py` for the breakdown. These samples include
waits and measurement overhead. They cannot establish CPU savings.
Prioritize reducing foreground page movement across the cleanup stages
while preserving durable dead pointers, index removal and slot reuse
in that order. Keep the integrity checks and measure checkpoint work
separately.

### P03 wide DELETE overflow and home reads

At `9c982fec010`, isolate the two costs above using the bulk and
holdout groups of [the DELETE comparison](#separating-delete-from-vacuum).
Use one server per group per experiment on CPUs 9 and 16. Repeat
parent, trial, trial, parent four times per layout. Repopulate each
time, verify counts after each phase and check final frozen coverage.
Pair adjacent samples and include GC. For combined CPU, sum DELETE
and its following VACUUM before computing each paired change.

* Allow 32 KiB of extra transaction spool space during DELETE only.
  Separate seal probes counted 8,399,056 bytes for bulk varchar.
  The extra space kept all 64 records resident instead of 63.
  The other five layouts stayed resident in both modes.
  Avoiding overflow reduced median process reads
  from 4.417 to 4.186 MB and writes from 16.903 to 16.788 MB.
  The median WAL advance was unchanged at 8.402 MB.
* In two separate traces per layout, bulk varchar read heap blocks
  512 through 1020 once each in order. None of the 509 home reads
  occurred inside row claim validation. The other five layouts
  recorded zero home reads. Following PostgreSQL's
  [batched heap scan](../backend/access/heap/heapam.c#L538), try
  the existing eight-page read window on cache misses during heap
  scan acquisition. Median bulk varchar DELETE read calls fell from
  524 to 80 with essentially unchanged read volume.

| Trial | Bulk varchar DELETE wins | CPU | Allocation | Combined CPU | Other DELETE wins | Other DELETE CPU | Shared peak / growth KiB |
|---|---:|---:|---:|---:|---:|---:|---:|
| Extra space | 6/8 | −7.13% | −4.91% | −1.12% | 16/40 | +0.68% | 328,720 / 168,864 |
| Read window | 5/8 | −2.17% | +0.74% | −8.79% | 19/40 | +0.97% | 331,816 / 171,120 |

Discard both. Extra space moves the overflow threshold and leaves
smaller layouts untouched. Most of the apparent combined gain in
the second comparison came from VACUUM (−9.96%), which already
has its own read window. Neither experiment demonstrates a broad
reduction in foreground CPU. Suite v1 is unchanged. Run
`python3 report.py`, `python3 areport.py` and `python3 validate.py`
in `../pg-ha-artifacts/pg-cleanup-overflow.odPURY` for the results.

### P03 clean page reuse after DELETE

At `9ac31eaf778`, count [home page reads](backend/storage/smgr.lisp)
by cleanup stage once for each deletion case. Bulk int4 and int8 each
made 444 reads during the heap pass, then 272 and 381 respectively in
index cleanup. Indexed varchar made 410 and 34. Each of these three
cases made one additional home read during slot reuse. The heap pass
includes visibility map reads. Bulk heap varchar made 509 home reads
during DELETE and 1,024 during VACUUM. These are page requests before
read-ahead, so several can share a system call.

The [DELETE batch](backend/executor/exec_subplan_dml.lisp) normally
transfers private pages without permitting recycling until it needs
a TOAST pool. Start with the two-slot pool so eligible dirty vectors
can enter the clean cache after the home write. Preserve the existing
512-page publication limit. On one server per group, alternate parent,
trial, trial, parent three times per case with fresh tables.

Median VACUUM process reads (`rchar`) fell from 3.66 to 0.30 MB
for indexed varchar and 1.46 to 0.008 MB for shuffled int4. Bulk
heap varchar stayed at 8.41 MB. DELETE CPU rose 4.71% and VACUUM CPU
rose 1.34%. Combined CPU won only 24/54 pairs (+2.51% median,
−0.81% after subtracting measured GC CPU). Allocation fell 1.27%. Maximum shared
peak and growth were 345,136 and 184,472 KiB. Discarded the trial.
Run `python3 reads.py` and `python3 aggregate.py ab-*.jsonl` in
`../pg-ha-artifacts/pg-cleanup-reads.Er6PWz`. Use the four group
JSONL files for stage counts. Earlier captures with a `.raw` suffix
omitted the first counter after the REPL prompt. No C or Suite v1 change.

### P03 wider checksum experiment

At `3380629df78`, test four independent 256-bit folds per 128 bytes
in the [wide CRC32C kernel](backend/storage/wal-crc32c.hot.lisp).
The trial matched the existing kernel on 48,393 seeded slices in
the REPL, covering every size from 256 through 16,384 bytes plus
64 KiB and 1 MiB. Keep all integrity checks and the 256-byte cutoff.

On one Lisp server per [deletion group](#p03-vacuum-cleanup-reference),
alternate parent, trial, trial, parent three times per case with
fresh data. Across nine cases DELETE won 34/54 CPU pairs (−3.29%)
and VACUUM won 32/54 (−3.20%). Combined CPU won 34/54 (−3.46%),
with allocation down 0.08%. Bulk int8 changed −0.27% and shuffled
int4 rose 5.36%, including three trial GC samples against zero.
Maximum shared peak and growth reached 345,196 and 184,176 KiB.
Discarded the trial. Run `python3 aggregate.py *.jsonl` in
`../pg-ha-artifacts/pg-wide-fold.KNWwvW`. No C or Suite v1 change.

### Separating publication CPU from vacuum page work

At `a62fc085b5d`, a prototype moved the post-compaction freeze
into the tuple-copy loop of the first heap pass. Alternate parent, prototype,
prototype, parent three times per case on one server per group for
bulk and holdout. The prototype won 21/36 cleanup pairs (−4.99%
median paired CPU, −3.39% subtracting GC, +0.08% allocation).
Bulk int8 and heap varchar rose 7.06% and 2.04%. Combined DELETE and
VACUUM CPU fell only 2.03%. Discarded the prototype.

On fresh parent and C servers, repeat all four `--deletion-cost`
groups with process CPU counters inside locked heap vacuum. Subtract
nested calls so [maintenance publication](backend/storage/wal-transaction-publication.lisp)
includes page append, flush and application even when invoked by
index cleanup or slot reuse. Heap covers locked work outside index
cleanup, slot reuse and publication. The counters cover a median 97.95% of statement
CPU. Keep the remaining CPU in the statement total. GC stays charged
to the stage where it ran.

The table gives medians across the 96 post-delete VACUUM pairs.
Every ratio uses the paired C statement's entire CPU as denominator.
The last column subtracts publication CPU from Lisp statement CPU
within each pair to show how much work remains elsewhere. All runs
retained normal durability. Independent medians need not add up.

| Case | CPU / C | Heap / C | Publication share | CPU outside publication / C |
|---|---:|---:|---:|---:|
| Bulk int4 | 4.756 | 1.234 | 45.6% | 2.558 |
| Bulk int8 | 5.139 | 1.188 | 51.3% | 2.551 |
| Bulk heap varchar | 6.838 | 3.010 | 53.6% | 3.174 |
| Shuffled int4 | 3.832 | 1.043 | 38.5% | 2.355 |
| Shuffled int8 | 4.273 | 1.002 | 41.3% | 2.579 |
| Indexed varchar | 13.470 | 2.608 | 67.3% | 4.280 |
| Single int4 | 4.321 | 1.278 | 36.5% | 2.749 |
| Single shuffled int8 | 4.328 | 1.178 | 37.0% | 2.784 |
| Single heap varchar | 6.702 | 2.767 | 40.1% | 3.734 |

Slot reuse alone accounted for 7.4–12.7% of indexed CPU across
case medians. Subtracting that cost left all nine medians above 3×.
Page append accounted for 64.7% of allocation but only 24.7% of
CPU across pairs. Subtracting append alone left eight medians above
3×. Even subtracting all publication left all three varchar medians
above 3×. Indexed varchar hit GC in all six samples and still used
9.681× C after subtracting measured GC from the full statement.

The instrumented parent passed 2/96 CPU pairs at 3× and all 96 RSS
growth pairs at 2×. Absolute peaks for Lisp / C were 282,792 /
145,012 KiB and maximum growth was 122,652 / 130,512 KiB. These
measurements guide investigation and leave Suite v1 unchanged.
Local archive `../pg-ha-artifacts/pg-freeze-pass.Zjh82z` contains
the discarded prototype, paired drivers, reports, and raw records.
Run `python3 floors.py` and `python3 costs.py` there to reproduce
the CPU breakdown.

### Pruning and slot reuse from the same DELETE image

At `d729d40e66b`, investigate whether both heap passes can use the
[existing vacuum actions](backend/storage/wal-page-image.lisp)
without recursive replay. As in [lazy_vacuum](../backend/access/heap/vacuumlazy.c),
the first pass leaves dead slots in indexed heaps. The second pass
can release them only after durable index cleanup. These disposable
single-writer experiments preserve that order. They do not establish
safe publication during concurrency, interruption, spill or recovery.

**Slot reuse alone.** Track the accepted dirty reference, the retained
first-pass event and span, and the dead offsets. On a match, apply slot
releases directly. The first prototype assumed that compacted pages
had frozen survivors. A general compaction does not prove that condition,
so exclude it from performance conclusions. The next prototype required
both visibility bits from the survivor classification. It staged
consecutive compact results in a private buffer and wrote the run
after flushing the terminal. It kept the ordinary source check before
publication and checked the stamped bytes again before writing.

On the bulk and holdout groups, CPU 9 and 16, alternate default,
trial, trial, default four times per layout. With every tenth row
deleted, the trial won 28/40 indexed pairs (median CPU −6.08%,
allocation +3.80%, process write volume −22.16%). Bulk int4 slowed
2.12%. The heap-only control won 4/8. Shared peak / growth reached
352,120 / 189,300 KiB. No C comparison in this run.

For each following comparison, use one C and one Lisp server per
group. Alternate default/C/trial and the reverse, repopulating each
table for each arm. Delete IDs divisible by 10, 7, 13, 9, 11 and 8
in successive comparisons. Check counts, surviving ID sums and final
frozen coverage. On the 30 indexed pairs, slot reuse alone won 20,
with median CPU down 6.67%, allocation up 3.87% and WAL down 38.65%.
Across all six layouts, CPU passes at 3× fell from 3 to 2/36.
Summed CPU rose from 399.90 to 429.26 ms, including 22.33 and
73.30 ms of GC. Both arms met 2× growth in 36/36. Shared Lisp peak / growth reached
344,596 / 181,832 KiB versus 144,992 / 130,532 for C.

**First pass.** Capture the preceding transaction's full-image WAL
addresses and page CRCs during DELETE. Collect freeze and removal
actions as the packer moves tuples. With direct home writes after
pruning, indexed VACUUM lost 21/30 CPU pairs (+8.99%). Heap-only
varchar won 6/6 (−28.17%). That comparison excluded the cost of
recording DELETE receipts. Timing both statements separately on
fresh servers gave +8.00% for their combined indexed CPU and
−4.06% for heap-only varchar. Peak / growth in KiB was 346,076 /
181,308 for Lisp and 144,612 / 130,084 for C in the first run,
then 346,940 / 183,012 and 144,716 / 130,452 respectively.

**Both passes.** Retain eligible stamped first-pass buffers in the
deferred storage owner. For slot reuse change the dead-slot actions
to unused-slot actions against the original DELETE image, keeping
the freeze actions. This avoids using another compact edit as the
base. In a separate validation at strides 10 and 7, reconstruct the
8,638 results from saved source pages, stamp each at its destination
LSN and check every byte against the private output. Comparing before
stamping initially failed because the two inputs carried different
LSNs and checksums. These were in-process comparisons only.

| Layout | VACUUM CPU/C default → trial | Paired DELETE CPU | Paired VACUUM CPU | Paired combined CPU |
|---|---:|---:|---:|---:|
| Bulk int4 | 4.161 → 4.217 | +1.84% | +0.64% | +0.69% |
| Bulk int8 | 4.702 → 4.854 | +4.12% | −2.00% | −0.30% |
| Heap varchar | 6.342 → 4.295 | +7.17% | −33.26% | −10.04% |
| Shuffled int4 | 3.837 → 3.198 | +6.04% | −18.84% | −14.18% |
| Shuffled int8 | 3.423 → 3.982 | +4.75% | +14.21% | +11.59% |
| Indexed varchar | 6.984 → 6.107 | +5.61% | −10.40% | −2.91% |

All changes are medians of paired ratios. Combined CPU won 19/36
(−1.05%) with allocation up 11.76% and WAL down 50.19%. Summed CPU
fell from 706.44 to 653.61 ms, including 91.67 and 39.85 ms of GC.
At 3× CPU, DELETE held 25/36 and VACUUM went from 2 to 3/36.
Both arms passed 72/72 at 3× RSS growth. At 2× the count fell
from 66 to 64/72. Absolute peak / growth reached 328,888 / 164,576
KiB for Lisp and 145,040 / 130,528 for C.

**Heap-only check.** Repeat the first-pass comparison for varchar
on CPU 9 with 50,000 bulk rows and CPU 8 with 5,000 single inserts,
three cycles of the six strides. The larger gain did not hold.
VACUUM won 22/36 (−5.03%), while DELETE won 5/36 (+9.30%).
Combined CPU rose 4.76% for bulk and 5.42% after single inserts.
After subtracting GC the changes were −1.65% and +3.52%.
Neither arm passed any of the 36 VACUUM CPU pairs at 3×. Both
passed 72/72 growth pairs at 2×. Peak / growth reached 343,472 /
179,480 KiB for Lisp and 154,980 / 140,512 for C.

Discard the prototypes. The direct buffer bypasses normal spool
accounting and relies on scan-local lifetime. Even with that
advantage, the cost of retaining DELETE receipts erased most CPU
savings. Keep the existing publication path. Suite v1 is unchanged.

Local archive `../pg-ha-artifacts/pg-cleanup-identity.sCWdcW`
contains the disposable variants and raw results. Run `python3 check.py`,
`python3 all.py span`, `python3 report.py span`, `python3 varying.py`,
`python3 firstreport.py`,
`python3 combined.py both`, `python3 combined.py fused` and
`python3 heapreport.py heap`. Exclude the setup failure (a probe
returned an extra value), the initial unstamped comparison and the
first slot-only draft from timing conclusions.

### LZ4 during post-delete VACUUM

At `3dccd0b31c2`, test whether the existing [maintenance compression
mode](backend/storage/wal-transaction-publication.lisp) can reduce
foreground costs. Unlike PostgreSQL's [pruning records](../backend/access/heap/pruneheap.c),
LZ4 still constructs full images before compression. In addition the
primary decodes the compressed bytes during local publication.
Compression also disables the resident preflight and record buffer
reuse available to eligible uncompressed batches. The comparison
includes those costs.

Use the bulk and holdout layouts of [vacuum-reference.py](t/vacuum-reference.py)
on CPUs 9 and 16. Use one Lisp and one C server per group, six fresh
tables per arm per layout. Alternate default/C/LZ4 and the reverse.
Change the Lisp mode to `:all` only during the measured VACUUM after
deleting every tenth row. Check counts after each phase, final ID sums
and all-frozen coverage. This diagnostic leaves Suite v1 unchanged.

| Layout | Median CPU/C default → LZ4 | Median paired WAL change | Decoder calls | CPU ratio after subtracting decoder time |
|---|---:|---:|---:|---:|
| Bulk int4 | 4.028 → 16.935 | −65.19% | 3,480 | 1.532 |
| Bulk int8 | 4.951 → 20.473 | −58.57% | 3,807 | 1.826 |
| Heap varchar | 6.599 → 11.192 | −90.86% | 3,072 | 1.243 |
| Shuffled int4 | 3.593 → 15.878 | −56.10% | 1,449 | 1.446 |
| Shuffled int8 | 3.773 → 17.832 | −56.69% | 1,713 | 1.664 |
| Indexed varchar | 7.283 → 15.682 | −92.44% | 2,562 | 1.832 |

Neither mode met 3× CPU in any of 36 pairs. Compression lost all
36 comparisons against default. Median paired WAL volume fell 63.44%
while CPU rose 287.63%, wall time 283.88% and allocation 110.60%.
GC accounted for 21.92 of 396.39 ms default and 40.98 of 1,399.90 ms
compressed. Both arms passed 36/36 at 3× RSS growth. Default passed
33/36 at 2× and LZ4 passed 30/36. Both arms share process high-water
marks. Maximum absolute peak / growth in KiB was 342,692 / 182,448
for Lisp and 144,980 / 130,464 for C.

The last two columns use a separate four-pair trace per layout.
Time [page restoration](backend/storage/wal-page-image.lisp) with the
process CPU clock. Subtract the accumulated interval from compressed
statement CPU and divide by default CPU within each pair. The table
gives medians. Even that estimate lost 24/24 comparisons. Timer overhead
and cache effects limit the estimate. Keep compression off by default.
A faster decoder alone offers little prospect of closing this gap.

Run `python3 summary.py` and `python3 costreport.py` in
`../pg-ha-artifacts/pg-cleanup-profile.rVkeov`. The exploratory
sampling pass produced only 173 samples and is excluded from timings.

### Smaller maintenance records during cleanup

At `5880da2881b`, test whether smaller records improve locality and
allow reuse across pressure flushes within one VACUUM. PostgreSQL
[logs prune actions](../backend/access/heap/pruneheap.c#L2619). This
experiment kept pg-lisp's page images, checksums and commit boundaries.
On disposable servers, reduce the maintenance limit from 512 to 64
images per record, splitting the maximum across the eight available
resident preflight slots. Keep transaction records unchanged.

On CPUs 9 and 16 run the bulk and holdout groups of
[vacuum-reference.py](t/vacuum-reference.py) in four ABBA blocks per
layout. Repopulate before every observation and switch only for the
post-delete VACUUM. Across 48 comparisons the trial won 28, with
median CPU down 3.66%, wall down 3.39% and allocation up 0.70%.
Heap varchar won 8/8 (−19.47% CPU, −31.13% allocation), but shuffled
int4 won 3/8 (+25.65% CPU, +8.46% after subtracting GC). Total
holdout CPU rose from 190.06 to 195.14 ms. Maximum shared peak
and growth were 332,780 and 172,104 KiB.

Restrict splitting to scans with a recycling pool and no deferred
heap owner. Use the same 50,000-row heap varchar layout in six BAAB
blocks, B first. For deletion, cycle through strides 10, 7, 13, 9,
11 and 8 twice. For the independent control, freeze directly after
loading. Verify counts and final all-frozen coverage in both.

| Phase | CPU wins | CPU | Wall | Allocation | Total GC CPU before → after |
|---|---:|---:|---:|---:|---:|
| Varying deletion | 6/12 | −0.17% | −0.98% | −23.21% | 7.01 → 6.94 ms |
| Forced freeze | 6/12 | +7.87% | +7.93% | −16.24% | 14.95 → 34.77 ms |

Maximum shared peak and growth were 322,868 and 162,676 KiB.
Separate probes counted 9–10 exact-size reuses in 18 requests per
deletion cleanup versus 0–1 in three requests. Freeze reused 4.74 MB
versus 3.16 MB. Combined CPU across the two timed groups rose from
265.24 to 277.99 ms. Discard both variants. These are Lisp comparisons
outside Suite v1. Run `python3 report.py`, `python3 guardreport.py`
and `python3 validate.py` in `../pg-ha-artifacts/pg-cleanup-chunks.qgUeki`.

### Repeated pruning of frozen pages

After an earlier cleanup, a frozen insert or a reusable slot sent
[the one-pass packer](backend/access/vacuum/vacuumlazy.lisp) back to
the general scan. Accept frozen survivors with no deleter and leave
unused slots clear at their original positions. Existing dead slots
still require the general path. Newly removed indexed tuples retain
dead pointers until index cleanup. The generated test compares the
entire result with general pruning and checks the source is unchanged.

This diagnostic is outside Suite v1. For each of the six bulk and
holdout layouts in [vacuum-reference.py](t/vacuum-reference.py), load
once and vacuum, then delete surviving IDs divisible by 10, 7, 13,
9, 11 and 8 in turn. Time only the VACUUM after each DELETE. Check
count and ID sum after every pass and all-frozen coverage after a
final VACUUM (FREEZE). Repeat from a fresh table for each sequence.

Against `e17e3da305d`, three ABBA blocks per layout on a shared server
won 139/180 later cleanups (median paired CPU −13.43%, wall −13.01%).
First cleanups won 16/36 (+2.44% CPU). Separate builds with C reversed
execution order between samples, four sequences per layout per engine.

| Cleanup | CPU wins | CPU change | Wall change | Median CPU/C before → after |
|---|---:|---:|---:|---:|
| First | 13/24 | −1.04% | −1.64% | 4.554× → 4.543× |
| Later | 107/120 | −13.46% | −13.08% | 5.011× → 4.104× |
| All | 120/144 | −11.66% | −11.11% | 4.939× → 4.165× |

Later CPU fell on all six layout medians. Indexed varchar had the
smallest gain (−4.50%) and flat total CPU (189.1 → 189.2 ms).
Across all passes CPU totaled 1,821.4 → 1,602.6 ms, including
109.9 → 106.4 ms GC. Allocation stayed near 1,240 MB. CPU passes
at 3× rose from 1 to 9/144, with 0/36 case-by-stride medians passing.
RSS growth passed 144/144 at 3× in both builds and 118 → 115 at 2×.
Maximum absolute peak and growth above ready in KiB were 253,944
and 94,160 before, 254,080 and 94,460 after, and 57,848 and 43,336
for C.

The unchanged four cleanup groups won 178/396 CPU comparisons
(+1.26% paired median CPU, +1.53% wall, flat allocation). Both builds
passed 295/396 CPU pairs and 28/38 medians at 3×. At 2× CPU pairs
rose from 289 to 291 and medians from 27 to 28. All 396 RSS growth
pairs passed 2× in both builds. Maximum peak and growth in KiB were
273,188 and 113,656 before, 272,672 and 113,020 after, and 144,660
and 130,256 for C. The 96 ordinary post-delete passes won 45 pairs
(+0.42% CPU, median CPU/C 4.313× → 4.454×). Neither build passed
any of those 96 at 3×. The speedup applies to repeated cleanup.

In `../pg-ha-artifacts/pg-prune-repeat.Nt9MMw`, run `python3 verify.py`
for sequence coverage and ratios, `python3 report.py bulk.jsonl holdout.jsonl`
for shared-server pairs, `python3 report.py repeatbulk.jsonl repeatholdout.jsonl`
for separate builds and `python3 pairs.py` for the unchanged controls.

### Packing visible survivors during the heap scan

After a page yields removable tuples or pending index offsets,
[lazy VACUUM](backend/access/vacuum/vacuumlazy.lisp) can try to
classify and pack the next page in one pass. Each normal tuple
must have an old committed delete, or an old committed insert with
no deleter. As in [heap_page_prune_and_freeze](../backend/access/heap/pruneheap.c),
the visibility horizon still governs removal. The private destination
starts clear, including alignment padding. The ordinary scan takes
over on the same source if any tuple fails those checks or there
is nothing to remove. Both proposals share the same publication
check, retry and visibility map rules. Indexed slots stay dead until
index cleanup is durable.

Trying every eligible page with clear VM bits increased initial VACUUM
CPU by 48.74% over 36 bulk and holdout pairs. Using the preceding
page as a hint avoids that work on a fresh table. In the final
same-server comparison, alternate parent and new code in ABBA order
six times per case. Initial VACUUM won 40/72 pairs (−0.68% CPU).
Post-delete cleanup won 50/72 (−6.95%, −6.91% excluding GC).
Separately, [vary the deletion stride](#varying-the-size-of-maintenance-records)
across six pairs per case. Check surviving key sums and varchar
payloads after the final freeze. Cleanup won 25/36 (−4.22%). Shuffled
int8 rose 5.35% including GC and fell 5.81% after subtracting GC.

The original four groups compared separate builds against the same
C server per block, reversing order after each sample. Parent was
`8d3c2048657`. Changes are paired medians and CPU ratios are medians
of individual ratios to C.

| Post-delete VACUUM | Wins | CPU change | Parent / C | New / C |
|---|---:|---:|---:|---:|
| Bulk int4 | 13/18 | −9.32% | 4.994 | 4.476 |
| Bulk int8 | 11/18 | −10.44% | 5.140 | 4.605 |
| Bulk heap varchar | 15/18 | −5.82% | 6.778 | 6.331 |
| Shuffled int4 | 5/6 | −6.42% | 4.161 | 3.972 |
| Shuffled int8 | 4/6 | −1.96% | 4.372 | 4.202 |
| Indexed varchar | 4/6 | −5.82% | 6.097 | 6.067 |
| Single int4 | 7/12 | −5.32% | 4.172 | 3.914 |
| Single shuffled int8 | 4/6 | −7.89% | 3.652 | 3.878 |
| Single heap varchar | 4/6 | −7.29% | 5.995 | 4.994 |
| All | 67/96 | −6.63% | 5.211 | 4.571 |

Cleanup wall time fell 6.94% with flat median allocation. The 75 pairs
without measured GC saved 7.63% CPU. Cleanup lost its two 3× passes.
Other phases gained three, with median CPU up 1.26%. Initial bulk
int8 rose 11.16% across builds (+75.19%, +11.16%, −5.08% by block)
and 3.50% on one server. Repeat VACUUM rose 5.06% across builds
and fell 1.84% on one server. All repeat pairs stayed within 3×.

Across all 396 comparisons, CPU passes rose from 293 to 294 at
3× and 284 to 285 at 2×. Complete phases at 3× rose from 25 to 28
of 38, with 28 medians passing on both builds. Summing timed phases
per sample gave 65/96 wins and 5.27% less CPU. All 396 RSS growth
pairs met 2×. Absolute peaks for parent / new / C were 284,764 /
284,432 / 144,672 KiB and growth reached 124,948 / 124,692 /
130,420 KiB.

These are supplemental measurements. The local archive
`../pg-ha-artifacts/pg-scan-pack.bF9H6A` contains raw records,
drivers, test logs and reports. Use `defaultreport.py` and `totals.py`
for independent builds and `summary.py verify*.jsonl` or
`summary.py vary*.jsonl` for the two same-server comparisons.

### Packing and publishing vacuum pages

On `6f79483dfe6`, a prototype froze eligible tuples while packing
the page, rotated the two scan buffers and transferred the accepted
proposal to the dirty page store. Each build ran the same four groups
above against its own paired parent and C servers. The first version
saved 6.54% median cleanup CPU (66/96 wins). A refactor lost the
destination byte array type and raised CPU 3.89% (29/96 wins).

Restoring specialized array access saved 3.33% median cleanup CPU
(64/96 wins, 3.13% excluding GC). Median CPU / C fell from 4.998
to 4.798. All 96 cleanups still missed 3×. The other 300 comparisons
rose 2.15% on median. Allocation was flat. Across all 396 comparisons
CPU passes held at 293 at 3× and rose from 287 to 288 at 2×.
All RSS growth pairs met 2×. Absolute peaks for parent / prototype / C
were 314,428 / 311,644 / 144,672 KiB and maximum growth was
154,208 / 152,148 / 130,436 KiB. Discarded the ownership change.
Local archive `../pg-ha-artifacts/pg-prune-into.lX8GU4` contains
the three patches, paired observations and compiler logs.

### P03 vacuum of single-row inserts

On `d8646b9cd17`, page scans accounted for 64% and 69% of elapsed
ticks inside the first locked vacuum of shuffled int8 and heap
varchar. These are medians of three instrumented runs per type.
Each of the 5,000 inserts had its own transaction. The usual reuse
of one committed inserter across adjacent tuples did little here.

[HeapTupleSatisfiesVacuumHorizon](../backend/access/heap/heapam_visibility.c)
checks the inserting transaction before reasoning about a deleter.
In [the Lisp page scan](backend/access/vacuum/vacuumlazy.lisp),
a normal committed insert with no deleter and
`freeze-cutoff ≤ xmin < oldest-xmin` contributes one live tuple
and clears the all-frozen bit. This one decision covers pruning,
accounting, normalization and visibility. Read a committed bit from
the current CLOG window when possible. Unfinished slots still use
the live lookup. A newer insert, a possible delete or a required
freeze takes the ordinary path.

The [four cleanup groups](#p03-vacuum-cleanup-reference) used
the same cores and workloads with a parent, candidate and C server
per block. Reverse measurement order after each sample. Run the
two groups on sibling CPUs 8 and 9 separately. The validator
rejected the second bulk block because the driver assumed a fixed
session order. Identify C by the missing Lisp server handle and
replace just that invalid block. Both reports cover all 396 pairs.

| First vacuum after single-row inserts | CPU wins | Paired CPU | Median CPU / C before → after | Same-server CPU |
|---|---:|---:|---:|---:|
| Indexed int4 | 10/12 | −24.31% | 1.588 → 1.163 | −32.87% |
| Shuffled indexed int8 | 5/6 | −27.17% | 3.179 → 2.318 | −26.36% |
| Heap varchar(127) | 5/6 | −19.99% | 5.017 → 4.508 | −29.69% |

Across those 24 pairs CPU fell 23.77% and elapsed 17.97%, with
flat median allocation. The separate same-server ABBA comparison
won 18/18. The subsequent 24 deletion cleanups saved 10.34% CPU.
Across all load sizes, deletion cleanup still missed 93/96 pairs
on both builds. Its median moved from 5.610× to 5.513×.

Overall CPU fell 3.25% (221/396 wins). Bulk alone changed +0.10%
and bulk plus holdout passed 218/288 CPU pairs at 3× versus 219
before. Bulk int8 deletion cleanup varied across two runs with
opposite batch orders. Alternating implementations on one server in
ABBA order showed a 33.87% slowdown, with GC on all six candidate
samples and zero parent samples. In BAAB order on a fresh server it
saved 15.11%, with GC on zero candidate samples and five parent
samples. Subtracting measured GC gave +18.56% and −2.39%.
Separate builds saved 5.41% (10/18 wins). Keep monitoring this
control without assuming GC explains all of the variation.

Overall CPU medians within 3× rose from 27 to 28 of 38. Complete
phases fell from 27 to 26. The sixth indexed int4 initial vacuum
spent 2.594 of 3.463 ms CPU in GC and reached 6.806×. It remains
in the score. CPU pairs at 3× went from 294 to 296,
with 284 at 2× on both. All 396 RSS growth pairs met 2×. Maximum
absolute RSS in KiB was 292,956 / 291,972 / 144,660 for parent /
candidate / C. Maximum growth was 132,860 / 132,060 / 130,160 KiB.

### Foreground cleanup costs after reader changes

Repeat the [four cleanup groups](#p03-vacuum-cleanup-reference) on
`ebd67dd5bad` with the same CPU assignments. These are supplemental
foreground measurements. No forced checkpoints or Suite v1 changes.

| Group | CPU pairs ≤3× | CPU pairs ≤2× | RSS growth ≤2× | Median deletion cleanup CPU / C in reference order |
|---|---:|---:|---:|---|
| Bulk | 162/216 | 161/216 | 216/216 | 5.317, 4.772, 7.014 |
| Holdout | 54/72 | 54/72 | 72/72 | 3.894, 4.268, 8.059 |
| Single-row int4 | 35/48 | 34/48 | 48/48 | 4.641 |
| Single-row holdouts | 39/60 | 36/60 | 60/60 | 4.411, 6.694 |
| Total | 290/396 | 285/396 | 396/396 | |

At 3× CPU, 28/38 medians and 26/38 complete phases passed. All 96
deletion cleanups missed. The ten other misses occurred on initial
vacuum after single-row inserts. Only heap varchar also missed on
median (6.269×). Maximum peak RSS was 295,404 / 144,916 KiB and
growth was 135,336 / 130,480 KiB for Lisp / C.

In separate Lisp processes on CPUs 12 and 14, instrument the bulk and
holdout cases for six repetitions each. The table gives median percentages
of timestamp counter ticks inside the locked heap vacuum. These include
wrapper overhead and scheduling delays. Commit includes page append,
flush and application. The last three columns are parts of commit.
Page application includes home writes and can transfer eligible images
to deferred storage. Elapsed ticks do not measure server CPU directly.

| Case | Maintenance commit | Append pages | Flush | Apply pages |
|---|---:|---:|---:|---:|
| int4 | 45.22 | 27.72 | 1.15 | 8.11 |
| int8 | 48.88 | 29.31 | 1.18 | 8.73 |
| Heap varchar | 55.34 | 32.46 | 1.22 | 12.91 |
| Shuffled int4 | 41.27 | 21.89 | 1.96 | 8.87 |
| Shuffled int8 | 42.23 | 22.45 | 1.68 | 9.20 |
| Indexed varchar | 60.44 | 39.97 | 1.70 | 8.87 |

A second instrumented pass measured allocation around the larger calls.
The page-image encoder accounted for 8.43 of 12.81 MB on int4, 9.15 of
13.63 MB on int8 and 7.47 of 11.46 MB on heap varchar (medians).
In each case, record sealing and page stamping each took less than 3%
of elapsed ticks at the median.
For indexed int4 and int8 the first pass marked dead slots and the
second made them reusable after index cleanup. Both passes published
443 heap pages each, following the phase order described in
[PostgreSQL's lazy vacuum](../backend/access/heap/vacuumlazy.c).

Test retaining the existing exact-size record pool between cleanups
in an isolated server per group. Only the cleanup statement uses the
experimental pool. Preserve the exclusion for records still held by
storage. Alternate off/on/on/off three times per case with a newly
populated table each time. The 4 MiB policy won 19/36 CPU pairs
(−1.00% CPU, −0.39% allocated bytes). It reused no bytes on the three
bulk workloads. With the transaction pool's 8 MiB retention policy,
25/36 CPU pairs improved (−5.00% CPU, −36.78% allocation).

That gain depended on identical record lengths across repetitions.
With the same 8 MiB policy, delete every 10th, 7th, 13th, 9th, 11th
and 8th row in successive pairs, holding density constant within a
pair. Both policies reused the same number of bytes in every pair.
Only 14/36 improved on CPU (+0.93% median CPU, +0.12% allocation).
Discarded both policies. Any replacement should separate buffer capacity
from the validated record length while charging retained capacity and
respecting storage ownership. Keep the varying-density check separate
from the 396 reference pairs.

Local archive `../pg-ha-artifacts/pg-cleanup-cost.V0tIyh` contains raw
records, validation reports, timing and allocation traces and the three
pool experiments.

### Varying the size of maintenance records

At `240401c8993`, test whether the same 4 MiB pool can serve different
deletion densities. The prototype retained retired records between
vacuum scans. For one resident maintenance record, it could borrow
a larger vector and append just the used prefix, as C tracks the length
of registered data separately in [XLogRecordAssemble](../backend/access/transam/xloginsert.c).
The spool validated the prefix and storage charged the entire vector.

An early build returned the used length in the wrong position and
failed portal snapshots. After correction, borrowing any larger vector
changed the deferred retention boundary in a unit test. Limiting all
loans to the same power-of-two size class passed that test but raised
bulk heap varchar cleanup CPU by 32.61%. GC occurred in 15/18 candidate
samples, with 47–59 ms of GC CPU in samples 5, 11 and 17. The last build
restricted the size class only when storage could retain deferred pages.
Bulk heap varchar cleanup then won 17/18 CPU pairs (−20.81% CPU,
−64.32% allocation) with no measured cleanup GC.

Run the [four groups](#p03-vacuum-cleanup-reference) with original,
C and candidate servers, reversing measurement order after each sample.
Run the two varying-density groups separately on CPUs 12 and 14,
six samples per case with the deletion strides above. Keep the
non-cleanup phases in both totals. CPU and allocation changes are
paired medians. CPU multiples are medians of individual ratios to C.

| Group | CPU wins | CPU change | Allocation change | Median CPU / C | CPU pairs ≤3× | CPU pairs ≤2× |
|---|---:|---:|---:|---:|---:|---:|
| Fixed cleanup | 62/96 | −8.12% | −25.02% | 5.245 → 4.851 | 3 → 3 | 2 → 0 |
| Other fixed phases | 159/300 | −1.77% | +0.01% | 0.778 → 0.761 | 290 → 288 | 281 → 281 |
| Fixed total | 221/396 | −3.41% | −0.06% | 1.018 → 1.037 | 293 → 291 | 283 → 281 |
| Varying cleanup | 19/36 | −1.45% | −23.70% | 5.406 → 5.092 | 1 → 1 | 0 → 0 |
| Other varying phases | 46/108 | +3.27% | +0.01% | 0.579 → 0.643 | 108 → 108 | 108 → 108 |
| Varying total | 65/144 | +1.95% | −0.06% | 0.842 → 0.950 | 109 → 109 | 108 → 108 |

Both builds passed 27/38 fixed CPU medians and 18/24 varying medians
at 3×. All growth pairs passed 2×. Peak RSS for original / candidate / C
in KiB was 295,360 / 296,200 / 144,664 at fixed density and
292,820 / 339,232 / 144,364 at varying density. Maximum growth was
135,612 / 136,172 / 130,228 and 132,804 / 179,236 / 130,196 respectively.
The varying-density candidate had already reached the peak before
the timed heap varchar cleanup at stride seven. That sample's current
RSS went from 152,020 to 156,404 KiB during cleanup.

In a separate instrumented comparison on one Lisp server per group,
alternate the combined retention and prefix policy off/on/on/off three
times per case with matching deletion strides in each pair. The setting
persists through freeze and the next setup. This allows carryover
between samples. Cleanup won 12/36 CPU pairs, with CPU up 8.53% and
allocation down 24.07%. Excluding measured GC still gave +3.51% CPU.
Discarded the prototype. The reduced allocation did not yield consistent
CPU improvement across layouts. Leave maintenance buffer sizing alone.

Strict compilation, 2,603 Rove tests and 1,178 legacy checks passed
on the final prototype. An immediate stop after using larger vectors
on heap varchar and indexed int4 recovered the expected counts, sums,
hits and misses. Physical replay, WAL crash recovery, shutdown, concurrent
index DDL and portal lifecycle including reload passed. The
additional autovacuum sweep stopped at the test workspace free-space
guard. The first six-way benchmark launch exhausted its temporary
workspace. Only completed runs with at most two benchmark groups
at once contribute above. Archive `../pg-ha-artifacts/pg-cleanup-span.YdgRRS`
holds all trials, including the incomplete launch in `partial/` and
the last build in `resident/`. Suite v1 is unchanged.

### First-pass compaction during indexed cleanup

At `3036b670584`, test whether [lazy vacuum](backend/access/vacuum/vacuumlazy.lisp)
can avoid moving survivors twice. Keep the durable LP_DEAD step and
remove index entries before reusing slots, as in
[PostgreSQL's second heap pass](../backend/access/heap/vacuumlazy.c).
For indexed pruning, defer compaction and the associated opportunistic
freeze to the reap pass. Leave unindexed cleanup unchanged.

Load both scan functions into one server per group on CPUs 12 and 14.
Alternate original, prototype, prototype, original three times per case.
Switch only for the timed deletion cleanup. Match strides 10, 7, 13,
9, 11 and 8 across each case's six pairs. Check count after every phase
and frozen page coverage after the final FREEZE.

Across five indexed cases the prototype won 6/30 CPU pairs. Median
paired CPU rose 9.74%, allocation 2.85% and process write traffic
26.88% (Linux `wchar`, including WAL and relation writes). The unchanged
heap varchar control won 2/6 with CPU up 2.64% and unchanged write
traffic. The shared servers peaked at 330,480 KiB for bulk and
247,524 KiB for holdouts. Maximum growth was 163,444 and 80,480 KiB.

A separate stride-10 probe counted heap images accepted by
[smgr-defer-resident-record](backend/storage/smgr.lisp). The original
deferred 443 pages per bulk integer case, 177 per shuffled integer
case and 409 for indexed varchar. The prototype deferred zero in every
case. The storage manager requires a recorded page gap to retain these
images. Bulk int4 wrote 3,965,712 additional bytes, compared with
3,629,056 bytes for 443 full heap pages. Keep first-pass compaction.
The discarded patch, drivers and observations are in
`../pg-ha-artifacts/pg-prune-compact.gibHs8`. Suite v1 is unchanged.

### First vacuum after single-row inserts

At `3c1c4d57d46`, instrument the first manual VACUUM in the single and
adjacent groups on CPUs 10 and 12. The 5,000 varchar rows occupied
103 pages, versus 23 for each integer case. Within VACUUM-TABLE,
heap page scans took a median 50.8% of elapsed ticks for varchar,
including 16.1% of VACUUM-TABLE ticks for publication. The shares were
38.2% and 7.8% for int4, 35.2% and 8.9% for shuffled int8.
Finish-batch took 23.0% on varchar. These shares include timing
overhead and exclude work outside VACUUM-TABLE.

Test checking for committed inserts directly on the borrowed page
before copying it. Keep the compare-and-publish check for visibility
map changes and fall back to the full scan on any uncertain tuple.
Run [all four groups](#p03-vacuum-cleanup-reference) in separate Lisp
servers on CPUs 6, 10, 14 and 12 for bulk, holdout, single and adjacent
respectively. Alternate default, prototype, prototype, default three
times per case. Check counts after each phase and final frozen coverage.

| Load | First vacuum CPU wins | Paired median CPU | Elapsed | Allocation | Peak / growth KiB |
|---|---:|---:|---:|---:|---:|
| Single-row and adjacent | 11/18 | −2.90% | +0.77% | −0.01% | 180,100 / 15,848 |
| Bulk and holdout | 28/36 | −7.07% | −5.25% | 0.00% | 342,152 / 177,868 |

The single-row varchar target won 3/6 with CPU down 1.29%. Bulk heap
varchar deletion cleanup lost 4/6 with CPU up 8.48%. Discard the extra
scan. These same-server measurements leave the paired C and Suite v1
results unchanged. The patch, profiles and records are in
`../pg-ha-artifacts/pg-first-vacuum.W2Cs0N`.

### Compact replay during indexed cleanup

At `f8c8955b4f9`, compare the default with two ways to publish the
[second heap pass](backend/access/vacuum/vacuumlazy.lisp). Both preserve
the [PostgreSQL ordering](../backend/access/heap/vacuumlazy.c) of dead
slots, index deletion and slot reuse. The existing compact mode defers
compaction. The second experiment keeps first-pass compaction and
freezing by binding `*vacuum-redo-actions*` to NIL inside the workspace.
The [generic encoder](backend/storage/wal-page-image.lisp) then derives
and checks the edit from the two images.

Run the [bulk and holdout groups](#p03-vacuum-cleanup-reference) on
CPUs 6 and 10. For each experiment use one Lisp server per group,
alternating default, experiment, experiment, default three times per
case across the whole workload. Repopulate before every sample, delete
every tenth row, check counts after each phase and verify final frozen
coverage. Report paired medians for deletion cleanup only, including GC.
Write traffic uses process `wchar`, which includes WAL and relation writes.

| Indexed cases | CPU wins | CPU | Elapsed | Allocation | Write traffic | Shared server peak / growth KiB |
|---|---:|---:|---:|---:|---:|---:|
| Compact mode | 5/30 | +20.50% | +17.86% | −4.72% | +8.27% | 329,388 / 169,376 |
| Keep first compaction | 3/30 | +29.24% | +28.48% | −3.26% | +8.29% | 331,040 / 170,724 |

Separate instrumented runs counted two compact records per bulk integer
cleanup, one per shuffled integer and two per indexed varchar in both
experiments. For bulk integers, preparing the reap proposal rose from
6% to 30–31% of elapsed ticks inside locked vacuum with compact mode.
Keeping first compaction brought that share to about 5%. Both bulk
integers still lost all six CPU comparisons each. The unindexed varchar control emitted zero compact records.
It won 5/6 and 6/6 CPU pairs respectively with write traffic up 5.9%
in both runs. Its gains cannot be credited to compact replay.

Keep the default. These same-server comparisons leave the paired C
reference and Suite v1 unchanged. Drivers, measurements and profiles
are in `../pg-ha-artifacts/pg-vacuum-anchors.7kIYsc`. The first bulk
profile failed its accounting check when the parser skipped negative
allocation deltas. The repeat disabled wrapper allocation sampling. Allocation in
the table comes from the separate uninstrumented comparisons.

## P03 publication after pruning

Trace three fresh cleanups for each of the nine existing deletion
layouts at `16840202b57`. As in PostgreSQL's
[lazy VACUUM](../backend/access/heap/vacuumlazy.c), index entries
must disappear before the heap can reuse their slots. pg-lisp first
logs pruned pages with dead pointers. When the storage owner accepts
a [validated resident record](backend/storage/smgr.lisp#L558), reads
can use those immutable bytes until replacement or writeback.

All 5,085 initial heap images in the 21 indexed cleanups took that
path. There were zero immediate scalar or batched relation writes
for those images. The second heap pass still encoded another set of
pages. Deferring the first home write again cannot help these cases.
The two unindexed layouts reclaim slots during the first pass.

| Indexed layout | Deferred pages | First heap MB | Index MB | Reuse MB | Reuse publication CPU share |
|---|---:|---:|---:|---:|---:|
| Bulk int4 | 443 | 3.30 | 1.81 | 3.32 | 31.53% |
| Bulk int8 | 443 | 3.30 | 2.54 | 3.32 | 27.76% |
| Shuffled int4 | 177 | 1.32 | 0.73 | 1.33 | 16.80% |
| Shuffled int8 | 177 | 1.32 | 1.02 | 1.33 | 16.03% |
| Indexed varchar | 409 | 2.98 | 0.24 | 2.99 | 32.64% |
| Single int4 | 23 | 0.17 | 0.09 | 0.17 | 11.86% |
| Single shuffled int8 | 23 | 0.17 | 0.13 | 0.17 | 9.88% |

Cells are medians. MB counts the encoded primary page records,
including their spool prefixes and associated map pages. CPU share
divides process CPU in maintenance commits during reuse, including
the final terminal, by statement CPU. The counters include GC and
instrumentation. Heap-only varchar encoded 7.47 MB in bulk and
0.75 MB after single inserts. Maximum absolute RSS was 253,520 KiB
and maximum growth was 93,528 KiB. Run `python3 report.py` in
`../pg-ha-artifacts/pg-cleanup-copies.RgzSqG` to reproduce the trace.

### How much can the second heap pass save?

At `d81d02fae46`, pair all four supplemental P03 deletion groups with
C on CPUs 9, 16, 5 and 12 (bulk, holdout, single and adjacent). Keep
the original 96 pairs, alternating order, row counts and final freeze
checks. Time post-delete VACUUM separately from DELETE. PostgreSQL logs
[pruning](../backend/access/heap/pruneheap.c#L2619) and
[slot release](../backend/access/heap/vacuumlazy.c#L2868) separately.
In Lisp, time the second heap pass including its nested maintenance
commits and the final commit after it returns. Attribute that terminal
to reuse once. First-pass publication includes maintenance commits
outside index cleanup and reuse. Publication covers the full
`wal-commit-maintenance` call, including checks before append.

Layout ratios are medians. Measurements include GC and instrumentation.
The last three columns subtract intervals from each Lisp sample before
dividing by its paired C statement CPU. The first subtraction removes
just reuse publication. The next removes the whole second pass. The last
also removes first-pass publication, keeping index cleanup and all
other work. These are optimistic estimates of remaining work at fixed
cost elsewhere. No run skipped a durability or visibility step.

| Layout | Pairs | Measured | Less reuse publication | Less second pass | Less second pass and first publication |
|---|---:|---:|---:|---:|---:|
| Bulk int4 | 18 | 4.591× | 3.195× | 2.608× | 1.975× |
| Bulk int8 | 18 | 4.358× | 3.373× | 2.832× | 2.194× |
| Bulk heap varchar | 18 | 6.383× | 6.383× | 6.383× | 2.606× |
| Shuffled int4 | 6 | 3.814× | 3.195× | 2.699× | 1.976× |
| Shuffled int8 | 6 | 3.808× | 3.208× | 2.749× | 2.238× |
| Indexed varchar | 6 | 7.960× | 5.288× | 4.447× | 2.380× |
| Single int4 | 12 | 3.849× | 3.327× | 2.998× | 2.440× |
| Single shuffled int8 | 6 | 4.005× | 3.444× | 3.097× | 2.588× |
| Single heap varchar | 6 | 5.746× | 5.746× | 5.746× | 3.160× |
| Pairs ≤3× | 96 | 1 | 5 | 48 | 87 |

Even eliminating the whole second pass and the first pass's append
and apply calls leaves all three varchar medians above 3× (3.366×,
3.340× and 3.707× in table order). Bulk heap varchar alone spent
1.983× C on append and 0.972× on application. Its median WAL insert
volume was 7,536,979 bytes versus 74,136 for C. Target the work of
preparing and publishing the first heap image together. A change
confined to reuse publication cannot close any median in this profile.

Median wall time was 4.150× C and median Lisp allocation was 11.548 MB.
All 96 RSS growth pairs met 2×. Maximum absolute peak and growth in
KiB were 274,760 and 114,636 for Lisp, 144,572 and 130,244 for C.
Run `python3 report.py verify` in
`../pg-ha-artifacts/pg-cleanup-bound.SnIlR8`. Suite v1 is unchanged.

### Reusing maintenance record capacity across VACUUMs

At `9e7bba6fede`, test the [variable-length buffer proposal](#foreground-cleanup-costs-after-reader-changes)
on the existing four cleanup groups. Keep up to eight retired vectors
and 8 MiB total under the primary WAL lock. For a single resident
record, round capacity up to 128 KiB units within the spool budget.
Give the spool a view of exactly the encoded length. Validate, append
and recheck the CRC against that length. Charge the backing capacity
to storage when it retains a pruned image and exclude it from recycling.
Keep small pressure batches on their scan-local pool. WAL bytes and
the [order of heap and index cleanup](../backend/access/heap/vacuumlazy.c#L2657)
retain their original formats and semantics.

On one server per group, switch seven functions in old/new/new/old
order three times per case for post-delete VACUUM. Use the same bulk
and holdout layouts at stride 10 and at strides 10, 7, 13, 9, 11 and 8
in successive pairs. Verify counts after every phase and final frozen
coverage. Varying density previously defeated exact-size reuse.

| Comparison | CPU wins | Paired CPU | Wall | Allocation |
|---|---:|---:|---:|---:|
| Same server, fixed | 28/36 | −8.16% | −8.12% | −35.53% |
| Same server, varying | 24/36 | −8.47% | −8.54% | −35.87% |
| Separate builds, varying | 21/36 | −4.69% | −4.90% | −35.80% |
| Separate builds with C, cleanup | 50/96 | −0.61% | −1.42% | −37.63% |
| Same run, other phases | 120/300 | +3.38% | +3.46% | 0.00% |

Same-server varying bulk int4 rose 24.68% while the separate builds
fell 7.34%. Both shuffled integers rose over 4% in the latter.
In the full comparison, alternate parent/C/candidate and the reverse
on cores 9, 16, 6 and 8 for bulk, holdout, single and adjacent. CPU
medians held at 28/38 within 3× and 27/38 within 2×. Pairs went from
299 to 298/396 at 3× and 291 to 284 at 2×. Cleanup held at 5/96
within 3×. Two new initial heap varchar misses recorded 3.89 and
5.49 ms GC. Summed cleanup CPU rose from 1,090.13 to 1,137.54 ms.
Total timed CPU rose from 1,288.91 to 1,354.41 ms and GC from
43.61 to 86.52 ms. All 396 growth pairs met 2× for both builds.
Maximum peak / growth in KiB was 273,724 / 114,124 for the parent,
299,808 / 140,284 for the candidate and 144,740 / 130,480 for C.

Earlier builds also lost pairs. Independent C runs went from 296 to
294/396 at 3×. Before the small-batch guard, the alternating comparison
went from 300 to 296. Growth passed 388/396 at 2× and 392/396 at 3×.
All eight misses came from two consecutive samples on one server with
289,760 KiB ready and a 334,908 KiB peak before the first timed VACUUM.

Check whether GC merely moved into other statements. In both startup
orders on fresh servers repeat six complete lifecycles per bulk and
holdout case, alternating engines. Include population, DELETE, checks
and DROP. Post-delete allocation fell 34.92%, but CPU won only 36/72
(−0.36%). The complete lifecycle won 31/72 (+0.78% CPU, +0.30% wall,
−4.78% allocation). GC totaled 401.75 → 418.29 ms. Discard the patch.
Pooling removes allocation without removing image preparation or the
copy into the record. Suite v1 is unchanged.

The trial passed strict compilation, 2,635 unit and 1,178 legacy tests,
the unchanged pressure check and physical replay of 20,000 indexed
varchar rows through two deletion densities and a standby restart.
The build before the small-batch guard also passed concurrent update,
physical replay, crash recovery and shutdown. Local archive
`../pg-ha-artifacts/pg-cleanup-capacity.A3UYCb` contains the final
`proto.patch`, earlier patches and raw samples. Use `abreport.py`,
`varreport.py`, `lifereport.py`, and in `matched/` use `summary.py`
and `costs.py`. Top-level `compare.py` and `summary.py` cover earlier builds.

### Compact replay from retained pruned images

At `d04ff48c5c3`, test whether keeping first-pass image deferral
changes the [compact replay result](#compact-replay-during-indexed-cleanup).
In a disposable server, record the WAL addresses of pruned images
accepted by storage. After index cleanup, restore the retained span
and compare every byte with the current source. Require frozen
survivors without deleters and only requested dead slots. Emit
ordered slot releases using the existing vacuum action format.
Keep the source recheck under the write lock and the dirty reference
and address checks at publication. The primary still
[stages full local images](backend/storage/wal-transaction-publication.lisp#L289).

Use the bulk and holdout groups on CPUs 9 and 16, one server each.
Alternate parent, trial, trial, parent four times per layout. Check
row counts after each phase and final frozen coverage. Compare
post-delete VACUUM in adjacent pairs, including GC. Write volume is
process `wchar`, which includes WAL and relation writes.

| Layout | Compact pages per trial | CPU wins | Median CPU | Allocation | Write volume |
|---|---:|---:|---:|---:|---:|
| Bulk int4 | 443 | 4/8 | +7.45% | +4.78% | −22.78% |
| Bulk int8 | 443 | 2/8 | +5.66% | +4.13% | −20.47% |
| Shuffled int4 | 177 | 6/8 | −4.46% | +5.12% | −22.16% |
| Shuffled int8 | 177 | 5/8 | −1.41% | +4.04% | −18.90% |
| Indexed varchar | 409 | 6/8 | −3.65% | +5.16% | −29.98% |
| Heap varchar | 0 | 4/8 | −1.49% | +0.30% | 0.00% |

Across 40 indexed pairs, the trial logged compact actions for 13,192
pages and won 23 CPU comparisons. Median CPU fell 1.11% and allocation
rose 4.61%. Both bulk integer cases slowed even after subtracting
measured GC. Shared peak / growth reached 343,556 / 180,880 KiB.
Discard the prototype before recovery qualification. The comparison
measures primary execution only. Suite v1 is unchanged. Run
`python3 report.py verify` in `../pg-ha-artifacts/pg-pruned-replay.AIVBx6`.

### P03 CPU above target and page changes after pruning

At `898d75a69c5`, run the [four cleanup groups](#p03-vacuum-cleanup-reference)
and the [separate DELETE diagnostic](#separating-delete-from-vacuum) on their
original CPUs. Each group runs cleanup first, then starts fresh server pairs
for the DELETE diagnostic. Both retain the row counts and final freeze check.
For prioritization, sum `max(0, Lisp CPU − 3 × C CPU)` over pairs. Faster
samples cannot offset misses. The sum depends on the repetitions and sizes
in these supplemental workloads. Suite v1 is unchanged.

| Selection | CPU medians ≤3× | CPU pairs ≤3× | CPU pairs ≤2× | Excess ms | Maximum peak / growth KiB, Lisp | C |
|---|---:|---:|---:|---:|---:|---:|
| Cleanup, all phases | 28/38 | 295/396 | 288/396 | 393.58 | 274,304 / 114,640 | 144,928 / 130,488 |
| Of which post-delete VACUUM | 0/9 | 3/96 | 0/96 | 392.44 | 274,304 / 114,640 | 144,928 / 130,488 |
| Separate DELETE | 6/9 | 62/96 | 15/96 | 138.67 | 279,788 / 119,828 | 144,800 / 130,520 |
| VACUUM following timed DELETE | 0/9 | 0/96 | 0/96 | 391.61 | 279,788 / 119,828 | 144,800 / 130,520 |

All 396 cleanup and 192 diagnostic RSS growth pairs met 2×.
Subtracting measured Lisp GC CPU would leave 355.93 ms above target
for cleanup after deletion and raise passes from three to four. The
other missed median was the first VACUUM after single-row varchar
loads at 4.040×. In the separate DELETE phase, varchar accounted for
136.94 of 138.67 excess ms. The three varchar medians were 5.410×
for bulk heap, 4.391× for indexed and 3.940× after single-row inserts.

In 96 timed VACUUMs following timed DELETE, WAL insert positions advanced
590.58 MB for Lisp and 7.28 MB for C. Process write counters recorded
989.33 MB for Lisp and zero for the C session backend. The counters omit
C background writes and later checkpoints and do not measure disk traffic.

In separate Lisp processes, trace three post-delete VACUUMs per layout.
The [first pass](backend/access/vacuum/vacuumlazy.lisp#L343) accepted
all 8,430 attempts to pack visible survivors. On the indexed second pass,
independently copy each source and mark just the requested dead offsets
unused. Compare against the normal proposal byte for byte after the final
freeze decision and before stamping. All 5,085 matched. The survivor
tuples totaled 32,076,000 bytes, occupying 33,696,000 bytes with alignment
padding. Only 186,000 bytes changed across 93,000 line pointers.

PostgreSQL's [lazy_vacuum_heap_page](../backend/access/heap/vacuumlazy.c#L2776)
checks visibility before releasing slots. pg-lisp also requires
[durable index cleanup](backend/access/vacuum/vacuumlazy.lisp#L663).
The comparison only covers the sampled pages. Concurrent updates and
unfrozen survivors can invalidate the shortcut. A future design would
need evidence tied to the exact pruned image and reuse of its local data
during publication. [Rechecking every survivor](#p03-vacuum-cleanup-reference)
and [changing replay alone](#compact-replay-from-retained-pruned-images)
already gave little CPU benefit. Heap-only varchar has no second pass.

Run `python3 report.py` and `python3 movement.py` in
`../pg-ha-artifacts/pg-cleanup-current.AWPhVb` to reproduce the summaries.

### Retaining packed pages for slot reuse

At `e5f485eff17`, save the first pass's packed, frozen page and dead
offsets in a 512-page workspace. After durable index cleanup, require
matching offsets and compare every byte except the stamped LSN and
checksum. On a match, copy the source and release the dead slots,
skipping the survivor walk. Keep the usual publication check.

Alternate baseline, prototype, prototype, baseline four times per
layout on one Lisp server per group (bulk CPU 9, holdout CPU 16).
Both arms share the preallocated 4 MiB workspace. Enable the prototype
only during post-delete VACUUM. All 96 samples passed row counts and
final freeze checks. The shortcut ran on 13,152 indexed page proposals.

Discarded. Indexed CPU improved in 18/40 pairs, with median CPU up
0.21% including GC and 0.33% excluding GC. Indexed varchar won 2/8
and heap varchar, the control, won 3/8. Shared peak / growth reached
341,876 / 181,720 KiB for bulk and 324,484 / 163,948 KiB for holdout.
Avoid a separate copy for proving visibility. A redesign would need
to reuse the image already held for publication. Run `python3 report.py`
in `../pg-ha-artifacts/pg-prune-proof.SF8xDX` for the paired results.

### Clean page verification during DELETE

At `d8df37d05f6`, trace the four existing [DELETE groups](t/vacuum-reference.py).
Like [heap_delete](../backend/access/heap/heapam.c#L2776), the writer
must recheck the tuple it claims. Measure the separate cost of checking
the page layout and checksum when the writer takes a clean buffer.
Across five runs of each of nine layouts, all 14,095 calls to
[validate-heap-page-claims](backend/access/heap/heap_update.lisp#L140)
verified the exact stamped vector detached from the clean cache for
that relation and block. This establishes buffer identity during the
claim only. It does not establish that the earlier scan saw that version.

Time 64 extra calls to [buf-verify-page](backend/storage/bufmgr.lisp#L8)
on each such vector before the normal check. Divide process CPU by 64
and take the median per DELETE. For scale, compare with separate
uninstrumented median CPU from `898d75a69c5` in the preceding diagnostic.

| Varchar layout | Pages per DELETE | Repeated check µs per DELETE | Prior Lisp µs | Prior C µs |
|---|---:|---:|---:|---:|
| Bulk heap | 1,021 | 236.6 | 14,404 | 2,587 |
| Indexed | 409 | 91.9 | 5,391 | 1,167 |
| Single-row heap | 103 | 22.9 | 1,265 | 334 |

Repeated checks on warm data cost 1.64–1.81% of prior Lisp CPU for
varchar and 0.68–1.27% for integers. The first check may have different
cache behavior. This is a cost estimate, with no measured speedup.
Keep all checks. In a separate three-run trace, the wide CRC kernel
processed 14,247 bytes per deleted row on bulk varchar versus 1,817
on both bulk integers. Of the 71.23 MB on bulk varchar, 58.70 MB came
from WAL append, seal and apply combined.

Run `python3 verify.py`, `python3 claims-report.py` and `python3 report.py` in
`../pg-ha-artifacts/pg-wide-delete.KLCW2B`. Both traces checked row
counts and final freeze coverage. Exclude the exploratory profiles in
`mixed/` and `isolated/` due to setup samples and low sample counts
respectively. Suite v1 is unchanged.

### VACUUM page validation after DELETE

At `9196fa58d8f`, trace three post-delete VACUUMs per layout in the
[four cleanup groups](#p03-vacuum-cleanup-reference). Repopulate before
each sequence, check counts after each phase and verify final frozen
coverage. Count acquisitions using the heap source and comparison handles
and check the result of [buf-clean-source-current-p](backend/storage/bufmgr.lisp#L258).
The maintenance and publication locks allow validation of a scratch
read using storage identity, page generation and WAL visibility.

| Group | Home page requests | Deferred images | Successful checks | Comparison reads |
|---|---:|---:|---:|---:|
| Bulk | 5,721 | 2,658 | 8,379 | 0 |
| Holdout | 2,289 | 2,289 | 4,578 | 0 |
| Single | 69 | 69 | 138 | 0 |
| Adjacent | 378 | 69 | 447 | 0 |

All 13,542 acquisitions used scratch. Home page requests can share
a read-ahead system call. The 5,085 deferred images came from the
[durable pruning stage](#p03-publication-after-pruning). No extra
heap read occurred to validate a proposal in these runs. Keep the
comparison fallback for racing writers. Peak Lisp RSS was 253,772 KiB
and maximum growth was 93,704 KiB. Run `python3 report.py` in
`../pg-ha-artifacts/pg-cleanup-validation.6U1v2O` to check the counters.
This instrumented diagnostic leaves the paired CPU results unchanged.

### Retired pages across VACUUM statements

At `7e35e2c5cb0`, profile the deletion cleanup phase of the existing
bulk and holdout groups. In four runs per layout, SB-SPROF reported
`SB-KERNEL:VECTOR-SUBSEQ` on 2,001 of 3,202 allocation samples for
indexed tables and 508 of 654 for heap varchar. These are sample
counts, not byte shares. Separate CPU profiles over twelve runs per
layout were sparse. Of 146 indexed CPU samples, 27 were unattributed.
Of the remaining 119, six landed directly in `vacuum-build-reaped-page`
and six more in its callees. Rebuilding survivors alone looks unlikely
to close the gap.

Test keeping one bounded pool of retired page vectors between scans
so the first heap pass can draw on the previous scan's buffers.
Use one unprofiled server per group and four repetitions of parent,
trial, trial, parent per layout. Repopulate for each statement sequence,
check row counts after each phase and require full frozen coverage at
the end. Pair neighboring runs and include GC in statement CPU.

| Cleanup layout | CPU wins | Median CPU change | Median allocation change |
|---|---:|---:|---:|
| Bulk int4 | 5/8 | −10.19% | −23.75% |
| Bulk int8 | 4/8 | +0.06% | −22.85% |
| Heap varchar | 3/8 | +7.63% | −27.17% |
| Shuffled int4 | 4/8 | +0.88% | −26.71% |
| Shuffled int8 | 4/8 | −14.48% | −28.20% |
| Indexed varchar | 7/8 | −11.23% | −28.23% |

Discard the prototype. Across 48 pairs median allocation fell 26.80%
but median CPU fell only 1.85%. GC accounted for 56.48 ms of the
72.07 ms aggregate CPU saving. The shared servers peaked at 351,048
KiB absolute and 190,384 KiB above ready. Both modes shared the same
process, so these peaks cannot isolate retention. Scripts, profiles,
trial source and paired results are in
`../pg-ha-artifacts/pg-cleanup-cpu.XoYG21`. Suite v1 is unchanged.

## P03 packed transaction status hits

Like [TransactionIdGetStatus](../backend/access/transam/clog.c#L738),
read the two status bits directly for the requested transaction.
After the two hot entries, [clog-get-for-visibility](backend/access/transam/clog.lisp)
can return a terminal window hit without rewriting both entries and a
hash bucket. Use the same lookup for the first VACUUM and cleanup.
Window bounds include the epoch. An in-progress bit still needs a
live check for pending commits. The existing limitation remains for
external truncation of a file whose terminal bits are already cached.

On the three 5,000-transaction layouts, the first VACUUM found 4,996
window hits and four misses per table. Cleanup found 4,495 window hits
per table. On 100,000 rows loaded in batches, the initial integer
VACUUM used only 635 window hits. Repeat VACUUM and forced freeze
recorded no lookups inside locked heap vacuum in any of the nine cases.

The [four cleanup groups](#p03-vacuum-cleanup-reference) alternated
the parent `16840202b57`, C and candidate in forward and reverse order
on each fixture. CPU changes are medians of paired ratios including GC.
Keep all 396 observations outside the frozen Suite v1 score.

| Group | CPU wins | CPU change | CPU ≤3× | CPU ≤2× |
|---|---:|---:|---:|---:|
| Single int4 | 24/48 | −2.14% | 37 → 37 | 35 → 36 |
| Single shuffled int8 and varchar | 41/60 | −5.83% | 42 → 43 | 36 → 36 |
| Bulk | 100/216 | +1.35% | 162 → 162 | 161 → 162 |
| Shuffled and indexed varchar | 29/72 | +2.82% | 55 → 55 | 54 → 53 |
| All | 194/396 | +0.42% | 296 → 297 | 286 → 287 |

Across single-insert layouts, CPU fell 5.23%. Scans and ANALYZE
won 22/24 pairs with CPU down 7.77% and elapsed time down 8.00%.
All 24 passed 2×. The complete comparison kept 28/38 CPU medians at
3× and gained one complete phase to 28. Median paired allocation
was flat. All 396 RSS growth pairs passed 2× on both builds.
Maximum absolute RSS for parent / candidate / C was 273,388 /
273,740 / 144,608 KiB. Maximum growth was 113,892 / 114,276 /
130,284 KiB.

Post-delete VACUUM still passed just 2/96 CPU pairs at 3× per build,
with the median ratio moving from 4.537× to 4.591×. Bulk and
holdout CPU rose 2.08% overall. To check for a regression, alternate
the three lookup functions on the candidate server with the same
bit-shift helper in both arms. Use three ABBA blocks per case,
then three BAAB blocks on fresh servers. Initial VACUUM rose
5.65% and 0.27% respectively. Across both orders cleanup fell
3.82% and initial VACUUM rose 3.83%. Across all 288 comparisons
CPU rose 0.65% with 139 wins. Summed CPU rose from 993.44 to
1,033.77 ms including 46.05 and 86.60 ms of GC. Subtracting GC
for diagnosis gave 947.39 and 947.17 ms. On this basis initial
VACUUM still rose from 99.49 to 100.28 ms with 26/72 wins, and
repeat VACUUM from 8.30 to 8.70 ms with 31/72 wins. Watch initial
VACUUM and GC separately.

The separate P01–P03 reference passed 90/90 CPU pairs at 3× and
59 at 2×. RSS growth passed 88/90 at both limits. Two scans
(`P01.memory` sample 1 and `P02.counters` sample 2) inherited
unchanged pre-scan peaks of 337,048 and 340,632 KiB. Compilation
was active in the shared cache during this run. Maximum absolute
RSS was 340,632 / 29,704 KiB and growth 83,128 / 15,448 KiB for
Lisp / C. Repeat only those two cases with an isolated warm cache.
All six pairs passed CPU at 3× and growth at 2×, with maximum peaks
160,252 / 17,636 KiB and growth 400 / 3,248 KiB. Keep the two
original misses. Use separate compilation caches for reload tests.

Strict compilation, 2,633 unit tests, 1,178 legacy checks, portal
and snapshot tests, async commit and pending status failure cases,
concurrent VACUUM, autovacuum freeze, physical replay, crash recovery
and shutdown passed. Suite v1 was unchanged.

Archive `../pg-ha-artifacts/pg-cleanup-copies.RgzSqG` includes
the earlier VACUUM-only trial (`verify`), shared lookup prototype
(`window`), compiled comparison (`python3 audit.py`) and controls
(`python3 byphase.py isolate*.jsonl reverse*.jsonl`).

## P03 transaction status read-ahead

PostgreSQL's [TransactionIdGetStatus](../backend/access/transam/clog.c)
uses SLRU pages. The [pg-lisp visibility cache](backend/access/transam/clog.lisp)
reads 512 packed bytes after nearby misses and reuses only committed
and aborted bits for that scan. A pending commit requires a raw zero,
which always goes through the live lookup. Full XID bounds and stream
identity guard the window. A short refill below the known extent signals
corruption. As with individual cached statuses, external truncation after
a successful read can go undetected until a live read or extent check.

Against `b11dfcbc816`, repeat the [four vacuum phases](#p03-freezing-during-compaction)
on the same cores. Add six alternating rounds on CPU 8 for each of
shuffled indexed int8 and heap varchar(127), 5,000 single-row transactions
each. These start with count and sum, then ANALYZE, initial vacuum,
10% deletion cleanup and forced freeze. Each row below reports paired
median changes including GC and median server CPU ratios to C.

| Single-row loads | CPU wins | CPU | Elapsed | Allocation | CPU / C |
|---|---:|---:|---:|---:|---:|
| Indexed int4 initial vacuum | 12/12 | −68.03% | −59.21% | +0.27% | 4.811 → 1.514 |
| Indexed int4 cleanup | 11/12 | −43.73% | −41.28% | +0.05% | 8.797 → 4.766 |
| Holdout aggregate | 12/12 | −66.86% | −60.02% | +0.01% | 4.121 → 1.404 |
| Holdout ANALYZE | 12/12 | −61.04% | −56.48% | +0.28% | 2.523 → 0.936 |
| Holdout initial vacuum | 12/12 | −66.59% | −58.80% | −1.07% | 10.691 → 3.649 |
| Holdout cleanup | 12/12 | −37.06% | −34.93% | +0.07% | 8.083 → 6.014 |

Separate instrumentation on indexed int4 and heap varchar counted
5,000 → 4 CLOG transfers per aggregate, ANALYZE and initial vacuum.
The aggregate passed 12/12 at 3× from 2/12. Across all phases, CPU
pairs ≤3× went from 24 to 35 of 48 for int4 single-row loads and
23 to 41 of 60 for the two added holdouts.

Bulk controls moved from 162 to 161 of 216 (one repeat int4 miss)
and stayed at 55 of 72 on shuffled and indexed varchar holdouts.
Main cleanup changed +0.12% at 5.811× C, missing all 54 pairs.
Maintenance commits accounted for 39–57% of instrumented main cleanup.
Reusing scan scratch across passes won only 22/40 CPU pairs and was dropped.

These supplemental measurements leave Suite v1 unchanged. Across all
396 pairs, CPU passes rose from 264 to 292 at 3× and 250 to 284 at 2×.
All RSS growth pairs met 2×. Absolute peaks for baseline / candidate / C
were 313,264 / 314,180 / 144,564 KiB, with maximum growth of
153,520 / 154,276 / 130,176 KiB. Scripts, counters, raw measurements
and checks are in `../pg-ha-artifacts/pg-reap-bulk.hw7yD2`.

## P03 freezing during compaction

Like [heap_page_prune_and_freeze](../../src/backend/access/heap/pruneheap.c),
freeze the survivors on a page already being compacted when all are
visible to every snapshot. The existing tuple checks prove that each
normal inserter committed before OldestXmin and any remaining deleter
aborted. Keep both visibility bits clear while indexed dead slots remain.
Compact redo keeps its previous cutoff rules. The relation horizon
still advances only to the requested cutoff.

Against `20d0afcc03b`, the [main vacuum workloads](#p03-insert-triggered-vacuum)
ran on CPU 9 in three fresh server sets with six alternating rounds per type.
Forced freeze followed cleanup of a 10% deletion. These results measure
the cost across those two commands, including GC. The main workload
used indexed int4 and int8 and a varchar(127) heap. Holdouts ran six
rounds each with shuffled int4 and int8 indexes and indexed varchar on
CPU 16. Single-row inserts ran twelve rounds with indexed int4 on CPU 6.

| Cleanup plus freeze | CPU wins | Paired CPU | Elapsed | Allocation | CPU pairs ≤3× across all four phases |
|---|---:|---:|---:|---:|---:|
| Main | 52/54 | −32.28% | −31.78% | −35.14% | 120 → 160 of 216 |
| Holdouts | 15/18 | −25.13% | −22.57% | −35.30% | 43 → 55 of 72 |
| Single-row inserts | 12/12 | −49.15% | −43.08% | −25.87% | 13 → 24 of 48 |

Main forced freeze fell from 3.989× to 0.145× C and won 54/54 pairs.
Cleanup alone changed −0.43% and still missed 54/54 at 3×. Its int8
CPU rose 7.15% with GC CPU up from 7 to 41 ms. Six GC-free pairs fell
12.22%. Holdout cleanup rose 1.87% and single-row cleanup fell 29.37%.
Repeat vacuum lost two main pairs and one single-row pair at 3×.
All observations count. All 336 RSS growth pairs met 2×. Absolute
peaks were 313,612 / 313,672 / 144,584 KiB for baseline / candidate / C,
with maximum growth of 153,744 / 154,300 / 130,120 KiB.

Local archive `../pg-ha-artifacts/pg-prunefreeze.eOL94k` includes scripts,
raw observations and checks. The first prototype waited for indexed
slot removal and raised main cleanup CPU by 6.11%. Freezing during
pruning lets the final heap pass recognize frozen rows immediately.

## P03 skipping visible pages

PostgreSQL's `vacuumlazy.c` distinguishes normal scans from aggressive
scans that must inspect every unfrozen page. pg-lisp publishes the
requested cutoff directly. [Lazy vacuum](backend/access/vacuum/vacuumlazy.lisp)
can therefore skip an all-visible page when the existing relation
horizon covers that cutoff and the caller needs no live count.
Advancing the horizon still scans unfrozen pages. Uniform batches
report their actual visibility bits to the recovery survey. Mixed
batches check pages individually, keeping frozen counts separate.

The per-page prototype won 54/54 repeat comparisons but still cost
3.43× C for varchar. Deletion CPU rose 7.45%. The second run started
at 261,000 KiB for the candidate. Across both runs 8/216 growth pairs missed 3×.
Its range run passed 127/135 CPU pairs at 3×. See
`../pg-ha-artifacts/pg-vmskip.pcvfds` for both runs.

The batch version used separate recovery and benchmark builds. Against
`fbf09adcec8`, repeat CPU fell 88.51% and wall time fell 71.84%.
Each of three fresh server sets ran six alternating rounds of the
[four vacuum phases](#p03-insert-triggered-vacuum). All row counts
matched. The table shows median paired changes and CPU ratios.

| Phase | CPU wins | CPU change | Allocation change | CPU / C before → after | CPU ≤3× before → after |
|---|---:|---:|---:|---:|---:|
| Loaded | 20/54 | +2.68% | +0.01% | 0.521 → 0.554 | 54 → 54 |
| Repeat int4 | 18/18 | −87.46% | −14.98% | 7.678 → 1.063 | 0 → 18 |
| Repeat int8 | 18/18 | −86.93% | −14.97% | 8.255 → 0.981 | 0 → 17 |
| Repeat varchar | 18/18 | −92.84% | −38.61% | 14.411 → 1.060 | 0 → 18 |
| Delete 10% first | 27/54 | −0.98% | 0.00% | 5.648 → 5.371 | 0 → 0 |
| Forced freeze | 22/54 | +3.55% | 0.00% | 3.612 → 3.972 | 20 → 16 |

Across 216 comparisons, CPU passes rose from 74 to 123 at 3× and
56 to 108 at 2×. Total CPU fell from 1,691 to 1,644 ms including
98 → 112 ms of GC. All growth pairs passed 2×. Maximum absolute
peak / growth in KiB was 317,912 / 158,084 before, 313,680 / 154,344
after and 144,384 / 130,124 for C.

An earlier long run lost its connection during a delete as concurrent
compilation exhausted the temporary workspace. Its separate partial
records include 47/47 repeat wins (−88.68% CPU), −2.14% deletion
CPU and +3.05% forced freeze CPU. The completed comparison above
uses only the three intact blocks.

To check the freeze slowdown, run forced freeze directly after loading
with the opposite starting order. CPU fell 1.75% (30/54 wins) with
35 → 33 passes at 3× and 25 → 27 at 2×. This leaves the post-delete
slowdown open. All 54 growth pairs passed 2×. Peak / growth in KiB was
272,764 / 113,060 before, 272,428 / 112,456 after and 144,184 / 129,728
for C. The initial report expected four phases. The corrected report
checks 54 records per block for the single phase using the original logs.

Strict compilation, 2,588 Rove tests, 1,178 legacy checks, portal
snapshots, autovacuum recovery, restart, promotion, mandatory freeze,
shutdown and concurrent writer tests passed. The separate 2,000-row
deletion smoke test passed 1/5 CPU pairs at 3× and 5/5 growth pairs
at 2×. External text remained slowest at 9.03× CPU.

The million-row range matrix passed 45/45 CPU medians and 134/135
pairs at 3×, 43/45 and 123/135 at 2×. Bounded LIMIT 100 at 10 basis
points reached 6.35× once. All growth pairs passed 2×. Peak / growth
was 267,292 / 107,404 KiB for Lisp and 99,876 / 85,544 for C.
The archive is `../pg-ha-artifacts/pg-vmbatch.kUgpmh`. These are
supplemental diagnostics. Suite v1 is unchanged.

## P03 insert-triggered vacuum

On `0ed1c7b8c02`, tracing Linux task CPU during repeated broad bounded
LIMIT 10,000 probes reproduced a 26.012 ms sample with zero measured
GC. The scheduler used 23.994 ms and the backend 1.981 ms. A separate
job trace showed insert-triggered vacuum scanning 4,425 pages with no
reclamation after the million-row load. Earlier untraced spikes remain
unattributed. All threads still count towards CPU.

Like the committed inserter check in C's `HeapTupleSatisfiesVacuumHorizon`,
[lazy vacuum](backend/access/vacuum/vacuumlazy.lisp) can avoid repeating
transaction status lookups. A surviving tuple with zero XMAX that proves
all-visible but remains unfrozen establishes a committed full XMIN below
the horizon that this freeze cutoff leaves alone. Later siblings with
that XMIN and zero XMAX contribute the same visibility and live count.
The proof expires on page retry. Scheduling and publication are unchanged.

Four alternating pairs of scheduler traces included the query gaps.
The two pairs where both Lisp builds finished two scans used 71.25 → 23.28
and 69.98 → 25.26 ms of scheduler CPU. The other pairs had one scan
each (24.12 → 5.85 ms) or one versus two (26.81 → 20.92 ms).
Scan sizes varied with admission timing.

For isolation, use [the vacuum fixture](t/vacuum-performance.py) with
table autovacuum disabled. Load 100k indexed int4 or int8 rows or 50k
varchar(127) heap rows in batches of 500. Check counts after each timed
operation. Alternate builds around C on one core for six rounds, then
twelve more with reversed starting order to check forced freeze.
The table gives paired medians across both runs.

| VACUUM phase | CPU wins | CPU change | Wall change | CPU / C before → after | CPU ≤3× before → after |
|---|---:|---:|---:|---:|---:|
| Loaded | 54/54 | −63.67% | −58.63% | 1.478 → 0.536 | 54 → 54 |
| Repeat | 54/54 | −70.17% | −65.32% | 30.763 → 10.666 | 0 → 0 |
| Delete 10% first | 40/54 | −6.16% | −6.31% | 5.939 → 5.549 | 0 → 0 |
| Forced freeze | 29/54 | −1.19% | −1.65% | 3.698 → 3.572 | 17 → 15 |

Freeze was mixed, including +4.38% CPU for int4. The combined 3×
count fell from 71 to 69 of 216 while 2× rose from 52 to 54.
Neither fresh nor repeat scans recorded GC. Total GC CPU changed from
68.89 to 66.90 ms and median allocation change was zero in each phase.
All 216 growth pairs met 2× for both builds. Absolute peak / growth
in KiB for original, candidate and C was 313,060 / 153,180,
311,416 / 151,980 and 144,176 / 129,860 in the first run. The second
recorded 333,240 / 173,832, 388,440 / 76,208 and 155,176 / 140,648.
The candidate started at 312,232 KiB in that run, so infer no memory
improvement from its smaller delta.

The fresh [range matrix](t/range-reference.py) passed 45/45 CPU
medians at 2×, 126/135 pairs at 2× and 134/135 at 3×. Equality at
10 basis points and LIMIT 10,000 had one 3.14× sample. All growth
pairs met 2×. Peak / growth was 265,880 / 106,472 KiB for Lisp and
99,616 / 85,152 for C.

Strict compilation, 2,587 Rove tests, 1,178 legacy checks, portal
snapshots, autovacuum recovery, promotion, mandatory freeze, shutdown
and same-page writer tests passed. A separate 2,000-row deletion
smoke test passed all five growth pairs at 2× but missed 3× CPU
on all five (3.25–10.07×, slowest on external text). It has one
sample per case and no previous-build comparison.
Scripts, traces and results are archived in
`../pg-ha-artifacts/pg-workers.4VHxLi`. Suite v1 is unchanged.

## P03 changing ordered bounds

The [simple scan cache](backend/tcop/extended-query.lisp) can now
recognize a changing integer endpoint after an ordered LIMIT scan.
It analyzes the changed query and tries a parameterized plan. The
same plain index must supply the order and use the parameter as a
runtime range key. Otherwise the server plans the original literal
again, which can cost an extra planning pass. Subsequent hits check
the entire syntax except for that endpoint, its integer width, the
source, catalog generation and storage. Each execution binds the new
value and takes a fresh snapshot. Arithmetic residuals can throw on
rows skipped by LIMIT, so they retain exact matching.

Compare PostgreSQL's [custom plan decision](../backend/utils/cache/plancache.c)
and [runtime index key evaluation](../backend/executor/nodeIndexscan.c).
This simple-protocol optimization uses the chosen access path as its
guard. It does not implement PostgreSQL's prepared-plan cost history.

Repeat the [short probe comparison](#p03-exact-ordered-scan-templates)
against `97c79e081f8` on CPU 11 using separate warmed processes.
Alternate the two Lisp builds with C between them. The diagnostic
favors index scans on both engines. Check plans at both ends of each
sequence and every result. Each mode covers five selectivities at
LIMIT 10 and 100 with six pairs of 120 queries after 40 warmups.
Percentages are medians of paired changes including GC.

| Bounds | CPU wins | CPU | Elapsed | Allocation | CPU pairs ≤2× C |
|---|---:|---:|---:|---:|---:|
| Fixed | 38/60 | −2.63% | −2.06% | 0.00% | 60 → 60 |
| Changing | 60/60 | −31.96% | −9.95% | −53.59% | 40 → 60 |
| Twice per bound | 58/60 | −22.93% | −6.47% | −34.35% | 56 → 60 |

Changing bounds fell from 19,090 to 8,732 allocated bytes per query.
Across the three modes GC CPU fell from 16.34 to 8.26 ms. Treat the
fixed control as neutral since it slowed 3–4% in earlier prototypes.
Both builds passed all 180 CPU pairs at 3× and all growth pairs at 2×.
Absolute peak / maximum growth in KiB was 256,688 / 97,264 before,
253,992 / 94,180 after and 80,592 / 66,124 for C.

The separate [million-row matrix](t/range-reference.py) passed 45/45
CPU medians and 134/135 pairs at 3×, 44/45 medians and 122/135 pairs
at 2×. All growth pairs passed 2×. Peak / growth was 265,988 / 106,096
KiB for Lisp and 100,012 / 85,824 for C. The broadest bounded LIMIT
10,000 had a 1.915× median and a 28.78× sample with zero measured GC.
The same phase spiked once before the arithmetic guard. Its cause is
unresolved. That earlier build also passed 30/30 single-session CPU
medians and 88/90 pairs at 3×, with 90/90 growth pairs at 2×.

Strict compilation, 2,586 Rove tests, 1,178 legacy checks,
[wire coverage](t/portal-snapshot.py), 144 composite
range comparisons, 28 ordering and LIMIT cases, and 348 changing-bound
checks across smallint, integer and bigint passed. The archive
`../pg-ha-artifacts/pg-wire.gfOJ6h` includes the initial P08 profile,
two intermediate builds and the final runs. Suite v1 is unchanged.

## P03 exact ordered scan templates

At `bda59557416`, a repeated ordered probe at 100 basis points and LIMIT
10 still went through SELECT analysis. It accounted for 35/204 CPU
samples and 223/619 allocation samples. Changing the lower bound also
required planning, which accounted for 59/274 CPU samples.

The [simple scan cache](backend/tcop/extended-query.lisp) now uses its
exact syntax match for ordered integer scans. The row-count analyzer
keeps only literal counts as integers. A hit checks the entire parsed
statement, reopens the relation and validates the catalog and storage
around reader registration. Each execution uses its own snapshot.
An exact hit must also record the repetition. Otherwise the next
distinct probe skips initial admission and only every other pair of
identical queries benefits. The [portal test](t/portal-snapshot.py)
reproduced three hits instead of five before that fix.

Use the [isolated short probes](#p03-isolated-short-probes) on CPU 11.
Alternate the parent functions and candidate on separate connections
to one server with C between them. Each of five selectivities at LIMIT
10 and 100 gets six pairs of 120 queries after 40 warmups. The changing
case cycles 40 lower bounds. A separate control repeats each bound twice.
Check the ordered index paths at both ends and every returned row.
Changes are median paired differences including GC.

| Bounds | CPU wins | CPU | Elapsed | Allocation | CPU ≤3× | CPU ≤2× |
|---|---:|---:|---:|---:|---:|---:|
| Fixed | 59/60 | −20.34% | −13.08% | −38.74% | 60 → 60 | 60 → 60 |
| Changing | 31/60 | −0.24% | −7.50% | −1.42% | 59 → 60 | 30 → 30 |
| Twice per bound | 52/60 | −8.14% | −10.47% | −16.72% | 60 → 59 | 46 → 56 |

Fixed probes fell from 13,634 to 8,459 median allocated bytes per
query. The original two modes passed 120/120 CPU pairs at 3× and
90/120 at 2×. All ten additional medians passed 3×. One twice-per-bound
batch at one basis point and LIMIT 10 took 57.86 ms against 7.59 ms
for C, or 7.62×. The other five Lisp batches took 12.87–15.86 ms.
The slow batch recorded zero GC CPU and unchanged RSS. Its cause is open.

The separate fresh million-row matrix passed all 45 CPU medians,
132/135 pairs at 3× and 102/135 at 2×. All 135 RSS growth pairs met
2×. Maximum absolute peak / growth in KiB was 267,564 / 107,344 for
Lisp and 99,812 / 85,352 for C. Broad equality LIMIT 10 and two
bounded cases missed once each. The matrix times one query after
warmup, so it remains sensitive to admission and sampling overhead.

The 30 independent single-session cases passed 90/90 CPU pairs at 3×,
28/90 at 2× and 90/90 RSS growth pairs at 2×. Maximum absolute peak /
growth in KiB was 163,172 / 2,788 for Lisp and 29,756 / 15,420 for C.

Archive `pg-range-startup.xJatOl` includes the parent profiles, plans,
alternating comparisons, intermediate versions and 28 additional
int2/int8 SQL comparisons. Suite v1 is unchanged.

## P01 interleaved Repeatable Read

The [four-session map reuse control](#p01-recycling-superseded-pages)
now runs against C. On each CPU run these commands with an isolated
warm cache in the RAM test workspace under `src/lisp/t`. Repeat with
`--async-commit` on both commands and a separate output file.

```sh
taskset -c 6 python3 mixed-reference.py --repeatable-read --postgres-bin "$PG_C_BINDIR" >rr.jsonl
python3 mixed-reference.py --repeatable-read --report rr.jsonl
```

In each of 48 groups all four sessions read their distinct keys
before any updates. Each then updates and commits in turn. Unlike
the [single-session case](#p01-asynchronous-flushes-at-snapshot-boundaries),
the other sessions reuse their existing snapshots during UPDATE.
The Lisp timing includes one final control round trip to count and
settle pending publications, even if the writer already emptied the
queue. Verify all 2,048 rows after timing. This diagnostic has no
crash probes and leaves Suite v1 unchanged.

At `5811547446c`, run three fresh pairs per mode and CPU, default
first on CPU 6 and async first on CPU 11. Compare all Lisp server
threads with the sum of four C session backends. Times exclude C
background work. The extra Lisp control call is included under both
policies. These foreground measurements include a Lisp drain and
do not establish equal durability at the last reply. Allocation is the median
per 192 transactions.

| CPU | Commit | CPU median / worst | ≤2× | Lisp bytes | Owners before final drain |
|---|---|---:|---:|---:|---|
| 6 | Default | 1.740× / 1.942× | 3/3 | 3,762,208 | 0, 0, 0 |
| 6 | Async | 2.260× / 2.430× | 1/3 | 4,430,528 | 4, 4, 4 |
| 11 | Default | 1.933× / 2.037× | 2/3 | 3,762,144 | 0, 0, 0 |
| 11 | Async | 1.691× / 2.083× | 2/3 | 4,438,400 | 0, 4, 4 |

All 12 pairs passed 3× CPU, eight passed 2× and no Lisp sample
reported GC. Maximum Lisp peak / growth above ready was 161,172 /
548 KiB. C sums reached 70,780 / 19,184 KiB. Shared pages and peaks
at different times prevent scoring the sum as one process peak.

In a separate profile of Lisp SQL backend threads, hash table growth accounted for
162 of 1,930 async allocation samples across twelve batches. Test retaining up
to 16 pairs of small retired page and contributor maps on one server
on CPU 14. Alternate arms, including the final drain. Percentages are
median paired changes. Async CPU won
9/16 pairs (−2.33% median) and allocation fell in 8/16 (−1.50%).
Default CPU won 2/8 (+2.38%). Discard the prototype.

Local archive `../pg-ha-artifacts/pg-mixed-owners.esPSjv` includes the
four final reports (`python3 summary.py`), earlier driver runs, allocation
profiles (`python3 sample-report.py`), trial (`python3 abreport.py ab`)
and report validation (`check.log`).

## P01 commit policy on the same connections

At `fdaff816069`, run [mixed-reference.py](t/mixed-reference.py)
with synchronous setup and 192 transactions per observation. Compare
all Lisp server threads with the C session backend. First use three
fresh pairs per mode and policy on each of CPUs 6 and 11, reversing
policy order between CPUs. Both policies passed 16/18 CPU pairs at
3×. Default passed one at 2× and async two. All 36 RSS growth pairs
met 2×. Maximum absolute peak and growth in KiB were 160,728 and
472 for Lisp, 19,692 and 5,176 for C. No timed sample recorded GC.

| Wire mode | Default median CPU/C | Async median CPU/C | Default → async Lisp CPU ms | Default → async Lisp allocation MB |
|---|---:|---:|---:|---:|
| Serial | 2.281× | 2.305× | 71.63 → 75.96 | 3.17 → 3.42 |
| Pipeline | 2.522× | 2.938× | 54.78 → 69.44 | 3.17 → 3.42 |
| Batch | 2.592× | 2.879× | 44.80 → 52.48 | 3.01 → 3.30 |

Fresh and same-session wire timings end at the last reply. The
subsequent table check can settle pending Lisp WAL outside that interval.
All 30 default crash probes verified the recovered table, indexed
plan and row. Shutdown passed. Async checked final rows only.
Four interleaved Repeatable Read sessions on CPU 14 passed all six
CPU and growth pairs at 2×, including the final Lisp queue drain.
Bulk UPDATE and serial controls passed 6/6 at 3× CPU and 2× growth.

Then keep one pair of sessions per mode and CPU, recreating the table
before every measurement. Alternate engine order and pair adjacent
policy observations in three on/off/off/on blocks on CPU 9 and three
off/on/on/off blocks on CPU 16. Changes below are paired medians.

| Mode | Async CPU change Lisp / C | Async wall change Lisp / C | Async Lisp allocation change | Default → async CPU pairs ≤3× |
|---|---:|---:|---:|---:|
| Serial | +8.51% / +0.18% | +9.14% / +1.52% | +8.15% | 12 → 12/12 |
| Pipeline | +6.59% / −4.13% | +4.86% / +1.62% | +10.22% | 12 → 10/12 |
| Batch | +7.93% / −6.40% | +2.26% / −2.95% | +10.26% | 11 → 7/12 |

Async batch used more Lisp CPU in 12/12 pairs. Its five misses totaled
18.38 ms above 3×. C can hand off [async WAL flushes](../backend/access/transam/xact.c#L1575)
to a background process outside its measured backend. Lisp still
[settles pending writes](#p01-asynchronous-flushes-at-snapshot-boundaries)
on the next snapshot. Growth from each session's initial ready reading
passed 72/72 at 2×. Maximum absolute peak and growth in KiB were
165,228 and 5,500 Lisp, 28,520 and 14,020 C.

In six separate instrumented batch blocks on CPU 9, median process
CPU rose from 46.65 to 50.63 ms. Async spent 2.22 ms checking writer
availability, 0.65 ms projecting pressure and 0.27 ms rechecking it.
Timers include instrumentation. Median WAL flush calls were 191 async.
Reusing just the PID pathname while retaining both live filesystem
checks saved 2.09% CPU in 22/30 async wins at 192 transactions and
1.34% in 16/24 wins at 768. These alternating runs included a final
drain. Discard the extra state. Keep the ownership checks intact.

Local archive `../pg-ha-artifacts/pg-mixed-commit.q23FEv` contains
the drivers and observations. Run `python3 report.py`, `python3 gap.py`,
`python3 stage-report.py`, `python3 pid-summary.py` and
`python3 long-summary.py`. Suite v1 is unchanged.

## P01 asynchronous flushes at snapshot boundaries

At `3cfc217038a`, run [mixed-reference.py](t/mixed-reference.py) on
CPUs 6 and 11 in opposite policy orders. Each cell gives the median
server CPU ratio for three fresh C/Lisp pairs of 192 transactions.

| Wire mode | Default 6 | Default 11 | Async 6 | Async 11 |
|---|---:|---:|---:|---:|
| Serial | 2.077× | 2.202× | 2.184× | 2.526× |
| Pipeline | 2.458× | 2.397× | 2.645× | 2.672× |
| Batch | 2.494× | 2.170× | 3.128× | 2.608× |

Default passed 18/18 CPU pairs at 3×. All 18 Lisp samples passed
restart checks (30 restarts in total).
Async checked final rows and passed 16/18. Four of 36 pairs met 2× CPU
and all 36 met 2× RSS growth. Maximum peak / growth in KiB was
160,652 / 472 Lisp and 19,704 / 5,180 C. No timed batch recorded GC.
Median Lisp batch allocation was 3.01 MB default and 3.30 MB async.
On CPU 6 the two async misses took 49.48 and 48.80 ms versus 15.74
and 15.60 ms for C. On CPU 11 even the fastest Lisp sample took
50.34 ms, but C took at least 18.46 ms. Bulk UPDATE and serial
controls on CPU 14 passed 6/6 at 3× CPU and 2× growth.

Trace separate fresh pairs on CPU 6 using the
[relation write method](#p01-relation-writes-per-commit). Count WAL
syncs from first request to final reply, excluding final row checks.
The C column covers only the session backend. Lisp includes all server
threads. Tracing affects background scheduling.

| Wire mode | Default C / Lisp | Async C / Lisp |
|---|---:|---:|
| Serial | 192 / 196 | 0 / 195 |
| Pipeline | 192 / 197 | 0 / 194 |
| Batch | 192 / 192 | 0 / 191 |

The async C batch backend issued zero WAL writes, versus 192 by
default. [RecordTransactionCommit](../backend/access/transam/xact.c)
reports the async LSN to the writer and associates it with CLOG.
Background work is outside this count. Lisp still wrote 4,771,544
WAL bytes versus 4,771,584 by default. Calls on the PID file descriptor
rose from 4 to 196 fstats, consistent with the additional
[writer authority check](#p01-writer-authority-and-pid-ownership).

Confirm without strace by counting `wal-flush-core` on CPU 9 for two
on/off/off/on blocks per mode. All four async batches reached 191
flushes by the last reply and 192 after checking the table. The next
[fresh snapshot](backend/access/transam/xact-snapshot-export.lisp)
[flushes and drains](backend/storage/wal-page-publication.lisp)
pending publications. Async moves almost every flush to the next
transaction. A useful redesign must let successive snapshots see
committed rows while retaining WAL-before-data ordering and bounding
page copies. Earlier queue threshold trials increased allocation.

Local archive `../pg-ha-artifacts/pg-mixed-samples.o1OwoP` contains
the fresh reports (`python3 base-report.py`), traces (`python3 diff.py`),
counter results (`count.log`) and separate backend CPU samples.
Suite v1 is unchanged.

## P01 allocation during WAL admission

The [temporary quota](backend/storage/temp-owner.lisp) used to create
two tables even when a transaction's entire WAL spool stayed in memory.
Allocate them before opening the first file. Fileless pressure accounting
and stream lookup can inspect the empty state directly. Keep separate
identity and pathname comparisons and the existing owner and cleanup
rules. The [WAL record planner](backend/storage/wal-core.lisp) checks
integer lengths against the same inclusive segment bounds without
constructing a type descriptor for each check.

Local archive `../pg-ha-artifacts/pg-mixed-lifetime.DN5NDa` compares
`39e2a5b5601` with these changes. On CPU 9, sample allocations on the
backend thread for four sets of 768 transactions per policy, excluding
setup. SB-SPROF samples allocation regions. These counts do not measure
object counts or precise byte totals.

| Policy | Total samples | Hash table allocator | WAL record position check |
|---|---:|---:|---:|
| Default | 1,494 → 1,434 | 68 → 4 | 35 → 0 |
| Async | 1,743 → 1,734 | 55 → 10 | 35 → 0 |

Alternate eager private quota construction and the old record check
against the new functions in both orders. These runs precede the
read-only stream lookup change. Include the final drain and verify
all 2,048 rows. Each length covers eight pairs per wire mode and policy.

| Transactions | Core | CPU wins | Median CPU | Allocation wins | Median allocation |
|---|---:|---:|---:|---:|---:|
| 192 | 9 | 26/48 | −1.59% | 35/48 | −3.47% |
| 768 | 8 | 26/48 | −2.45% | 37/48 | −3.91% |

Fresh C comparisons ran three pairs per mode and policy on each of
CPUs 6 and 11. All 12 Lisp allocation medians fell (2.85–4.64%).
No measured transaction batch incurred GC. CPU medians within 3×
rose from 10 to 12/12. Default CPU pairs rose from 15 to 17/18,
async from 14 to 15/18. All 36 RSS growth pairs met 2× on both builds.
Maximum peak / growth in KiB was 160,672 / 472 → 160,576 / 472 for
Lisp and 19,692 / 5,180 for C on both builds. These ratios moved with
server load. Absolute median Lisp CPU rose in nine cells, including
39.24% on async serial on CPU 11 where C also rose 35.44%.

Compilation on other cores overlapped the initial paired runs.
Async serial CPU rose 7.87% at 192 and 5.75% at 768 transactions.
With compilation finished, repeat serial on the final build on CPU 8
for 12 alternating pairs per policy at 768 transactions. Default and
async CPU changed −0.45% and +0.16%. Allocation fell 4.32% and 4.10%
with 22 wins in 24 pairs. Treat this as an allocation improvement.

The separate serial and bulk UPDATE controls on CPU 9 passed 6/6 at
3× CPU and 2× growth. Maximum peak / growth in KiB was 160,432 / 412
for Lisp and 19,600 / 5,152 for C. Each build passed 30 default
recovery checks including standalone COMMIT. The final build also
recovered all three complete tails after WAL sync before control
replacement. Run `summary.py`, `fresh.py`, `absolute.py` and
`serial-summary.py` with Python 3 in the archive. Run `python3 ../hot.py`
from each trace directory for allocation samples. Suite v1 is unchanged.

## P01 short transaction setup

Archive `pg-mixed-settlement.mI4n6K` compares `e502ceceff4` with
session reuse of a visibility map pathname on Linux and deferred CTE
producer tracking. Each fork absence check still consults the filesystem.
Each build had 48 separately instrumented runs of 192 transactions.
The parent called `relation-file-path` 192 times in 35 runs and 196 times
in 13. The candidate made zero calls in 35 runs and four in 13.

On one candidate server, alternate the original and new constructor and
CTE scope together in both orders. Run eight pairs per combination of
serial, pipeline and batch with synchronous commit on and off. Check
all 2,048 final rows. Include GC in the paired percentage changes.

| Transactions | Core | CPU wins | Median CPU | Median wall | Median allocation |
|---|---:|---:|---:|---:|---:|
| 192 | 9 | 39/48 | −3.40% | −1.10% | −5.28% |
| 768 (four repetitions) | 8 | 42/48 | −3.70% | −1.70% | −6.16% |

All 12 combinations by length, mode and commit policy improved median
CPU. Separate builds against C gave mixed results. Run three fresh
`mixed-reference.py` pairs per mode and policy on each of cores 6 and
11, reversing policy order. Measure the whole Lisp server and C session
backend. The default runs include 18 recovery probes per revision.

| Commit policy | CPU medians ≤3× | CPU pairs ≤3× | CPU pairs ≤2× | RSS growth pairs ≤2× |
|---|---:|---:|---:|---:|
| Default | 6→6/6 | 16→17/18 | 3→5/18 | 18→18/18 |
| Async | 4→4/6 | 12→12/18 | 0→1/18 | 18→18/18 |

Fresh async Lisp CPU medians rose in all six cells. C timings also
shifted and other cores ran tests during candidate measurements.
The async median misses were batch on core 6 (3.268×) and pipeline on
core 11 (3.085×). Batch on core 11 passed at 2.916× with one 3.782×
pair. Default serial on core 11 reached 4.446× once, with a 2.151×
median. No fresh run recorded GC. Maximum absolute peak and growth
above ready in KiB were 160720/472 → 160708/472 for Lisp and
19692/5180 → 19692/5176 for C. These diagnostics leave Suite v1 unchanged.

## P01 WAL publication costs by durability mode

At `d020016cdd8` three separate timer sets each measured ten batches
of 192 transactions per mode on CPU 9 with a final drain. The timers
measure process CPU and include work on other threads. Median times
in ms overlap.

| synchronous_commit | Batch | Admission | Flush | Page drain | Atomic replacement in separate run |
|---|---:|---:|---:|---:|---:|
| on | 47.45 | 6.40 | 4.89 | 3.29 | 4.15 |
| off | 47.59 | 6.24 | 6.04 | 4.92 | 4.93 |

Both modes still replaced control 192 times at the median. Packing
the image cost only 0.34 and 0.41 ms. Each admission run appended
960 records at the median, taking 1.34 and 1.28 ms inside the append
function. This excludes upstream encoding work.

The control REPL exhausted its stack printing a drained owner through
its CLOG backlink. The [owner printer](backend/storage/wal-page-publication.lisp)
now reports state, XID and terminal end. All three asynchronous wire
modes returned a released owner and passed the full table check.
All three sync-before-control crash probes passed on tmpfs.
Local archive `pg-wal-cost.a5qvVO` contains the profiles and reproduction.
These diagnostics leave Suite v1 unchanged.

## P01 writer authority and PID ownership

At `f80d547d2e9`, a disposable server repeated the bounded snapshot
experiment with the live writer authority check and CLOG state inspection
under its lock. Across 24 pairs per threshold, deferring settlement at
2, 4 and 8 owners changed CPU +1.47%, −0.21% and −1.27%. Allocation rose
24.33%, 28.88% and 35.30%. Discarded the experiment. Keep fresh snapshot
settlement and durable control replacement unchanged.

The [writer authority check](backend/postmaster/walwriter.lisp) also
runs at asynchronous commit. The [PID check](backend/postmaster/pidfile.lisp)
now looks up the directory entry once with lstat and verifies both inode
and device against the open descriptor, retaining the original inode check.
It rejects a symlink back to the original. Compare PostgreSQL's
[lock file recheck](../backend/utils/init/miscinit.c). No ownership result
is cached across calls.

On CPU 9 alternate just the PID predicate on one server, checking all
2,048 rows and including the final drain. Across 30 asynchronous pairs
of 192 transactions, CPU fell in 29 (−4.24% paired median), elapsed in
29 (−2.13%) and allocation in 25 (−9.12%). Synchronous controls changed
−1.89% CPU and −0.20% allocation across 12 pairs. On CPU 8 interleaving
four Repeatable Read sessions, allocation fell in 7/8 pairs (−15.86%)
and CPU in 5/8 (−1.79%). Other jobs overlapped on separate CPUs.

With 768 transactions per arm, asynchronous CPU fell in 19/24 pairs
(−3.25%), allocation in 24/24 (−7.45%) and GC CPU totaled 36.50 versus
29.37 ms. Synchronous CPU rose 1.49% (8/24 wins) with allocation +0.08%.
In two separate instrumented passes over all three wire modes, each
192-transaction asynchronous run called the PID check 192 times in
backends. Synchronous runs made zero backend calls. Background threads
made 0–2 calls per run. Both policies saved control fields 192–196 times.
The synchronous variation cannot be attributed to a per-commit PID check.

Fresh asynchronous serial, pipeline and batch CPU measured 2.752×,
3.147× and 3.063× C, passing 3/3, 1/3 and 1/3 pairs at 3×. Default
durability passed 12/18 mixed pairs, down from 14/18 in the previous
run. CPU 6 serial and batch medians missed at 3.012× and 3.114×.
All 12 bulk UPDATE and serial controls passed. One control and no
mixed pairs met 2× CPU. All 39 RSS growth pairs passed 2×. Maximum
absolute peak / growth in KiB was 160,872 / 472 Lisp and 19,692 / 5,180 C.
All 30 recovery checks and three crashes between WAL sync and control
replacement passed. Archive `pg-cohort.6KplXW` retains the raw results.
Suite v1 is unchanged.

## P01 recycling superseded pages

At `420cdd1c7ce`, a queued transaction could transfer a page to the
clean cache just before its successor overwrote it. After writing the
home page, check the immediate successor's map for the same relation,
fork and block. A match leaves the page eligible for borrow-checked
recycling at retirement. This costs one lookup per resident candidate with
a successor. Disjoint pages remain cacheable. Owned reads of shared
pages use local scratch first and may draw from the primary retired
pool under the WAL lock when publications are pending. The initial
primary-first prototype failed the maintenance scratch identity test.

On CPU 14 four sessions began Repeatable Read transactions, each
selecting its own key before any session updated and committed. Repeat
for 48 groups using the existing P01 keys. Commands were interleaved,
with normal snapshots and an active writer. Alternate parent and revised
functions on one server and check all 2,048 final rows. Timings include
a final drain. Twelve of 16 arms still had four queued owners there.

All eight pairs allocated less, from 8.68 to 5.22 MB per 192 transactions
(−39.62% paired median). CPU fell in five pairs (−5.57% paired median)
and GC CPU totaled 2.23 versus 1.67 ms. Treat this as an allocation
improvement. Other jobs overlapped on separate CPUs.

On CPU 9 with the disposable eight-owner snapshot experiment installed
on both arms, allocation fell in all 24 serial, pipeline and batch pairs
(−42.17%). CPU fell in 16 pairs (−1.02%). With normal single-session
snapshots allocation changed +0.07% synchronous and −0.21% asynchronous.
CPU fell in 7/12 pairs each. Synchronous serial and asynchronous pipeline
showed +8.60% and +10.68% CPU in four pairs each. In longer controls
with 768 transactions per arm, these changed to −0.16% and +1.07%
over eight pairs each. Across all three modes CPU changed +0.11% in 24
synchronous pairs and +1.01% in 24 asynchronous pairs. Elapsed time rose
1.35% and 0.79%, allocation rose 0.52% and 0.02%. These runs show no
single-session speedup. Production snapshot settlement is unchanged.

On fresh servers with default durability, 14/18 mixed pairs and 12/12
bulk UPDATE and serial controls met 3× CPU. Four controls met 2×.
CPU 6 passed all nine mixed pairs. CPU 11 pipeline and batch took
3.171× and 3.074× median C CPU. With synchronous_commit off on CPU 8,
serial, pipeline and batch measured 2.730×, 3.053× and 3.253×, passing
3/3, 1/3 and 0/3 at 3× and none at 2×. All 39 RSS growth pairs passed
2×. Maximum absolute peak / growth in KiB was 160,912 / 468 Lisp and
19,700 / 5,180 C. All 30 recovery probes and the three crashes between
WAL sync and control replacement passed.

Two preliminary portal startups timed out compiling before measurement.
The qualifying jobs used private copies of the warmed cache with stable
FASL timestamps. Local archive `pg-superseded.71CKDE/final` preserves
the results. Suite v1 is unchanged.

## P01 bounded asynchronous snapshot experiment

At `58c221ec557`, a disposable server deferred snapshot-triggered
settlement below 2, 4 or 8 eligible asynchronous owners. Writer and
pressure drains remained active.
The control restored the original settlement functions. Each series
used eight balanced four-way blocks per wire mode on CPU 9 with the
same 192 transactions and all 2,048 rows checked. Every timing includes
a final control round trip to drain and verify an empty FIFO. Compare
only within each series. Percentages are paired medians against that
series' control. Suite v1 and production behavior are unchanged.

| Settlement threshold | Paired CPU | CPU wins | Paired allocation | CPU with both reuse changes | Wins | Allocation with both |
|---:|---:|---:|---:|---:|---:|---:|
| 2 | −4.39% | 20/24 | +43.21% | −6.17% | 22/24 | +6.56% |
| 4 | −5.80% | 22/24 | +67.17% | −7.58% | 24/24 | +8.79% |
| 8 | −7.88% | 22/24 | +78.96% | −8.84% | 23/24 | +11.58% |

Two untimed batches at eight owners each visited 24,098 FIFO entries
during validation, up from 960. The exact-size WAL event pool missed
223,036 bytes on the first batch and zero on the second. In a separate
allocation profile, VECTOR-SUBSEQ appeared in 104/337 samples at eight
owners, including 103 from BUF-READ or WAL-BUFFER-READ. The control
had 6/143. A wider event pool would leave those page copies in place.

The combined experiment kept all home writes, skipped clean cache
admission for non-tail owners and let shared-page copies draw from
the primary retired-page pool before local scratch. At eight owners,
batch, pipeline and serial CPU fell 6.06%, 8.84% and 9.38%. Total GC
CPU across those 24 pairs changed from 11.23 to 11.82 ms. In separate
eight-owner comparisons, allocation rose 79.26% with primary pool reads
alone and 88.89% with only non-tail cache admission suppressed. Among
these variants, only combining the two changes reduced the allocation penalty.

Local archive `pg-depth.nAimqh` contains four separate series. The
prototypes lack a writer authority check and a gate specific to ordinary
Read Committed snapshots. Skipping all non-tail admissions can also leave
useful pages uncached on disjoint writes. Keep settlement unchanged while testing
reuse restricted to superseded page versions. PostgreSQL separates
[snapshot capture](../backend/storage/ipc/procarray.c) from
[asynchronous commit notification](../backend/access/transam/xact.c).

## P01 queued commit validation

At `f5e6e4facf6`, a disposable server deferred fresh snapshot settlement
for accepted asynchronous transactions. Across 30 alternating pairs
CPU fell 3.14%, but allocation rose 168.86% and total GC CPU went from
11.4 to 31.5 ms. Synchronous controls measured +0.24% CPU in 12 pairs.
Discarded the experiment. Snapshot and durability rules remain unchanged.

Separate instrumented batch runs saw 53,898 queued owner visits versus
956. Inherited page contributors produced 81 WAL page-record sizes
instead of one. Requests missing the exact-size event pool totaled 3.28 and
3.67 MB versus zero. Preserve contributor identity and bound retained
memory when evaluating reuse across record sizes.

The [CLOG validator](backend/access/transam/clog.lisp) used to search
the FIFO for every pending map entry. Under WAL then CLOG locks, each
installed completion already matches its XID slot and points back to
its unique queued owner. Comparing the verified count to the map size
detects orphans in linear time. Materialized owners contribute zero.

Ten alternating pairs per depth, 50,000 validations per arm, measured
zero allocation. CPU fell in 29/30 pairs at depths 4–16. CPU 10 shared
a physical core with part of the CPU 11 job.

| Queued owners | Parent ns/check | Revised ns/check | Paired median CPU change |
|---:|---:|---:|---:|
| 0 | 35.19 | 35.89 | +1.45% |
| 1 | 64.98 | 61.58 | −3.76% |
| 4 | 171.35 | 153.54 | −9.59% |
| 8 | 339.67 | 287.78 | −15.27% |
| 16 | 717.82 | 688.59 | −12.44% |

Across 192-transaction serial, pipeline and batch runs, paired median
CPU changed −1.02% asynchronous (30 pairs) and +3.58% synchronous
(12 pairs). Serial alone measured +5.20% and +5.57%. The slowdown
did not repeat over 768 serial transactions per arm on CPU 8. CPU
changed −2.02% and −1.62% (8 and 7 wins in ten pairs each), allocation
+0.33% and −0.04%. No consistent end-to-end speedup established.

Default durability on CPUs 6 and 11 passed 16/18 mixed CPU pairs
and 11/12 controls at 3×, one control at 2×. CPU 11 pipeline median
was 3.05× C. With synchronous_commit off, serial, pipeline and batch
medians were 2.545×, 2.858× and 3.300× C, passing 2/3, 2/3 and 0/3
pairs at 3× and none at 2×. All 39 RSS growth pairs passed 2×.
Absolute peak / growth maxima in KiB were 160,928 / 468 Lisp and
19,688 / 5,176 C. All 30 recovery checks and three crashes between
WAL sync and control replacement passed. Local archive
`pg-snapshot-prefix.59U5Iz` contains both experiments. Suite v1 is unchanged.

## P01 queued WAL admission

At `e0d5a5be263`, admission built a resource list for every queued
publication and checked the same projection twice when predecessors
could stay queued. [Pressure accounting](backend/storage/wal-pressure.lisp)
now adds each ticket into one private list and repeats the projection
only after draining predecessors. The ordered comparison validates all
charges even after exceeding a limit. Equal tickets still require the
live cleanup check before asynchronous acceptance.

On CPU 9 alternate parent and revised functions under the WAL lock
between fresh tables on one server. Each run checks 192 transactions
and all 2,048 final rows. Changes are paired medians including GC.
On CPU 8, measure the C session backend and all Lisp server threads
in three fresh pairs per mode.

| synchronous_commit off | A/B pairs | Allocation | CPU | Elapsed | Fresh Lisp/C CPU median | Pairs ≤3× |
|---|---:|---:|---:|---:|---:|---:|
| Serial | 10 | −9.60% | +1.99% | +0.65% | 2.433× | 3/3 |
| Pipeline | 10 | −9.17% | −2.47% | −0.55% | 2.759× | 2/3 |
| Batch | 10 | −10.27% | −1.79% | +2.44% | 3.202× | 1/3 |

Allocation fell in 24/30 asynchronous pairs, by 9.72% overall. CPU
fell in 17/30 (−0.96% median) and elapsed rose 0.38%. Synchronous
controls won 3/12 CPU pairs (+0.78% median) with allocation −0.09%.
The shared-server runs overlapped warmups on other cores. Treat this
as an allocation improvement only. All nine fresh asynchronous RSS
growth pairs passed 2×, with peak / growth maxima in KiB of
160,860 / 472 Lisp and 19,508 / 4,848 C. No fresh pair met 2× CPU.

In a separate untimed asynchronous batch with the WAL writer paused,
all 192 preflights saw zero predecessors. The first drain with pending
work came from [fresh snapshot capture](backend/access/transam/xact-snapshot-export.lisp)
under the wraparound gate. This batch exercises single-ticket preflight.
It cannot establish how admission scales with queue depth.

With default durability on CPUs 6 and 11, all six transaction medians
and 17/18 pairs passed 3× CPU, one at 2×. One pipeline pair took 3.07×.
All 12 separate serial and bulk UPDATE controls passed 3×, two at 2×.
All 30 RSS growth pairs passed 2×. Maximum absolute peak / growth in
KiB was 160,932 / 472 Lisp and 19,696 / 5,176 C. No fresh run recorded
GC CPU. All 30 recovery checks and three crashes between WAL sync and
control replacement passed.

Local archive `pg-pressure.uEbbhV` retains the raw samples. An optional
writer barrier script shadowed Python's queue module at control startup.
The controls ran separately after renaming it, using the same verified
private caches. The failed imports' barrier samples are excluded from
all comparisons above. Suite v1 is unchanged.

## P01 serial CPU by statement

At `77cb2f19402`, measure the existing 192-transaction serial workload
on six fresh server pairs per core, alternating engine order. The client
reads the C session backend or whole Lisp server CPU clock before each send
and after ReadyForQuery. Each pair checks all responses and the final
2,048 rows. Across 24 servers the largest absolute difference between
the sum of 768 intervals and the harness CPU was 0.039 ms rounded up.
This attribution includes protocol handling and concurrent server work.
Pipeline and batch responses cannot isolate individual statements this way.

| Statement | CPU 6 Lisp / C ms | CPU 11 Lisp / C ms | Median ratios on 6 / 11 | Pairs ≤3× |
|---|---:|---:|---:|---:|
| BEGIN | 6.38 / 2.82 | 6.16 / 2.72 | 2.16 / 2.31 | 12/12 |
| SELECT | 12.23 / 10.17 | 12.20 / 10.02 | 1.19 / 1.23 | 12/12 |
| UPDATE | 22.87 / 10.92 | 22.69 / 10.53 | 2.11 / 2.13 | 12/12 |
| COMMIT | 26.61 / 4.66 | 26.65 / 4.43 | 5.75 / 5.93 | 0/12 |
| Full workload | 67.93 / 28.57 | 68.14 / 27.70 | 2.38 / 2.43 | 12/12 |

Each column uses independent medians. COMMIT accounted for 22.11 and
22.10 ms of the paired CPU gaps of 39.67 and 39.37 ms. One full pair
met 2× CPU. Median elapsed ratios were 1.37× and 1.34×. Both cores
allocated a median 3,463,616 Lisp bytes per run without measured GC.
All 12 RSS growth pairs met 2×. Maximum absolute peak / growth in KiB
was 161,188 / 468 for Lisp and 19,672 / 5,152 for C.

Separate CPU 6 timers covered seven runs per mode. Times below are
inclusive medians in ms with instrumentation. Each run included 192
WAL commits and admissions. Server-wide timers counted 192–196 flushes
and 192–195 page publication drains, including any background calls.
The timings overlap.

| Mode | Total | COMMIT | WAL | Admission | Flush | Page publication |
|---|---:|---:|---:|---:|---:|---:|
| Serial | 69.28 | 20.65 | 17.96 | 7.45 | 5.59 | 3.46 |
| Pipeline | 55.99 | 18.72 | 16.25 | 6.59 | 5.17 | 3.21 |
| Batch | 46.06 | 17.87 | 15.40 | 6.41 | 4.73 | 3.06 |

In another seven batches, preparing 192 visibility paths took 1.50 ms
and checking for absent forks 384 times took 1.51 ms. Bulk UPDATE and
DELETE each prepared one path, with 56 and 32 absence checks respectively.
Keep the live checks. A path cache alone has little room to help bulk DML.
Prioritize admission across all modes, retaining the WAL flush before
commit status publication as in PostgreSQL's
[RecordTransactionCommit](../backend/access/transam/xact.c) and the
[control boundary probes](#p01-batch-cpu-and-the-durable-control-boundary).
Local archive `pg-mixed-profile.ZuZbdt` contains the intervals, timers
and drivers. These are supplemental measurements. Suite v1 is unchanged.

## P01 resource counts at commit

On `98b80c5a372`, instrument the [mixed batch](t/mixed-reference.py)
on CPU 8. Load each table synchronously. Alternate on/off/off/on four
times on one Lisp server, checking all 2,048 rows after each batch.
The process CPU timers include children and probe overhead. Some calls include
background activity. Medians in milliseconds per 192 transactions follow.

| Stage | Synchronous | Asynchronous |
|---|---:|---:|
| Server CPU | 50.44 | 53.93 |
| Unique UPDATE | 9.46 | 8.78 |
| Heap replacement | 4.47 | 3.77 |
| B-tree insertion | 1.66 | 1.65 |
| COMMIT | 18.29 | 10.72 |
| Snapshot capture including settlement | 0.68 | 12.99 |
| Save control fields | 4.57 | 5.77 |

Direct B-tree insertion took only 1.65 ms in the asynchronous batch.
This excludes the cost of writing the changed index page at commit.
[Heap-only updates](../backend/access/heap/heapam.c) would also affect
page placement, WAL and pruning. Preserve [snapshot settlement](backend/access/transam/xact-snapshot-export.lisp)
and control replacement.

[Asynchronous admission](backend/storage/wal-pressure.lisp) checks
projected and actual resource use. Test accumulating charges in a
temporary list local to each check and creating a path set only when
the cleanup domain contains paths. Keep quota bytes and pending entries
charged through cleanup. Compare on CPU 8 with eight alternating pairs
per wire mode, including GC. The 768-transaction runs repeat the same
192 keys four times, include an explicit final drain and verify the
four increments. The 192-transaction runs use the standard mixed driver.

| Async comparison | CPU wins | CPU | Elapsed | Allocation wins | Allocation |
|---|---:|---:|---:|---:|---:|
| Prototype, one server, 768 | 16/24 | −0.73% | −0.38% | 24/24 | −8.10% |
| First build, two servers, 192 | 17/24 | −1.43% | −7.06% | 22/24 | −8.39% |
| Consolidated, two servers, 192 | 7/24 | +3.22% | +13.09% | 22/24 | −7.90% |
| Consolidated, one server, 192 | 8/24 | +2.60% | +1.51% | 20/24 | −8.13% |
| Consolidated, one server, 768 | 12/24 | −0.01% | −0.39% | 24/24 | −7.69% |

Only the prototype synchronous control used CPU 11. The first build
ran alongside functional tests sharing its candidate cache. The final
two-server comparison slowed under both policies, including +2.49% CPU
and +12.33% elapsed for synchronous transactions. These usually skip
pressure accounting when there is no predecessor. On one server,
switch the four functions together under the WAL lock. The short
asynchronous comparison charged all 23.53 ms of GC to the candidate.
Subtracting GC gives +0.51% median CPU. In the longer run the two
arms spent 23.78 and 26.94 ms in GC. Synchronous CPU moved −0.40%
and allocation −0.15%. Keep the allocation saving. No consistent CPU
gain was observed. The isolated swap compilation warned about the
parent function's old arity before loading its replacement. The full
system compiled cleanly with warnings treated as errors.

Repeat the [39 comparisons](#p01-mixed-commit-policies) on the same
CPUs. Default mixed passed 18/18 CPU pairs and all 30 recovery probes.
The controls passed 11/12, missing one serial pair at 3.236×. Default
timings overlapped other checks on separate cores. Asynchronous serial,
pipeline and batch took 2.427×, 3.010× and 3.277× median CPU. They
passed 3/3, 1/3 and 1/3 pairs at 3×. Median allocations were 3,796,880,
3,796,784 and 3,643,392 bytes. Overall CPU passed 34/39 at 3×, down
from 35/39, and stayed at 6/39 at 2×. All growth pairs passed 2×.
Peak / growth reached 160,600 / 476 KiB for Lisp and 19,704 / 5,196
KiB for C. No GC CPU was recorded in these fresh comparisons.

The writer-policy test hit its 30-second barrier during a 30.89-second
reload on the first build. On the final build in isolation it passed
with unchanged deadlines. Portal snapshots, pending CLOG failures,
idle writer recovery, asynchronous commit and settings, physical replay
and shutdown passed. Suite v1 is unchanged.
Archive `../pg-ha-artifacts/pg-update-index-cost.v3ejaY` holds the
profiles, raw comparisons and checks.

## P01 mixed commit policies

Use [mixed-reference.py](t/mixed-reference.py) for separate default and
asynchronous runs. With `--async-commit` each fresh C and Lisp session
verifies `synchronous_commit=on` for fixture loading, then sets and
verifies `off` before timing. This keeps deferred fixture commits
out of the measured snapshots. Check all 2,048 final rows after 192 transactions. An asynchronous acknowledgement
does not guarantee survival of a crash. Only default runs perform the
standalone and measured wire recovery probes. Reports reject mixed
configurations and asynchronous records with recovery claims.

Run from `src/lisp/t` with warm caches and the reference binaries configured.

```sh
taskset -c 8 python3 mixed-reference.py --async-commit --postgres-bin "$PG_C_BINDIR" >async.jsonl
python3 mixed-reference.py --async-commit --report async.jsonl
```

At server revision `c7c86cfe449`, compare three fresh pairs per cell.
Each entry shows median server CPU / C and pairs within 3×. The
asynchronous column uses the integrated driver. Default samples used
the preceding driver and produced identical reports under both versions.

| Mode | Default CPU 6 | Default CPU 11 | Async CPU 8 | Async median allocated bytes |
|---|---:|---:|---:|---:|
| Serial | 1.799× (3/3) | 1.991× (3/3) | 2.487× (3/3) | 4,138,912 |
| Pipeline | 2.448× (3/3) | 2.320× (3/3) | 2.867× (3/3) | 4,124,512 |
| Batch | 2.654× (3/3) | 2.911× (2/3) | 3.280× (0/3) | 3,956,192 |

All 30 default recovery probes passed, including index plans, lookup
results and clean shutdown. The separate bulk UPDATE and serial controls
passed 12/12 at 3×. Across the 39 comparisons, 35 passed 3× CPU, six
passed 2× CPU and all passed 2× RSS growth. No GC CPU was recorded.
Peak / growth maxima were 160,564 / 472 KiB for Lisp and 19,664 /
5,184 KiB for C.

Two additional runs enabled asynchronous commit during setup as well.
The external driver passed 9/9 at 3× on CPU 8. Batch median CPU
was 52.26 / 19.28 ms for
Lisp / C versus 49.57 / 15.07 ms with the initial prototype (7/9). The
median paired ratio moved from 2.778× to 3.290× even as both engines
used less CPU. Both runs wrote 4,771,584 / 35,616 WAL bytes
per batch-mode sample of 192 transactions.
With synchronous setup the batch wrote 4,771,584 / 44,632 WAL bytes
and used 52.49 / 14.86 ms. Keep these runs separate. Compare absolute
costs before attributing a change to either engine. Suite v1 is unchanged.

A separate CPU 6 check with the final driver passed all 15 default
recovery probes and all nine CPU and RSS growth pairs at 3× and 2×
respectively. Raw comparisons, CPU profiles and report checks are in
`../pg-ha-artifacts/pg-mixed-cpu.vFJ8Co`.

## P01 snapshot settlement after reader changes

At `a372d50fad5` repeat the [mixed transactions](t/mixed-reference.py)
on CPUs 6 and 11 with isolated warm caches. Use fresh C and Lisp servers
for each pair. Separately set `synchronous_commit=off` on both engines on
CPU 8. Each cell covers three pairs of 192 transactions. Ratios are
medians of server CPU ratios. Bytes are median Lisp allocation per batch.

| Mode | CPU 6 | CPU 11 | Default bytes | Async CPU 8 | Async pairs ≤3× | Async bytes |
|---|---:|---:|---:|---:|---:|---:|
| Serial | 2.148× | 2.085× | 3,509,904 | 2.411× | 3/3 | 4,174,528 |
| Pipeline | 2.668× | 2.550× | 3,510,448 | 3.107× | 0/3 | 4,174,720 |
| Batch | 2.791× | 2.405× | 3,368,272 | 3.042× | 1/3 | 4,021,664 |

Default durability passed 18/18 CPU pairs at 3×. The separate bulk
UPDATE and serial controls passed 11/12, missing serial sample 1 on
CPU 6 at 3.261×. In total 33/39 CPU pairs passed 3× and 6/39 passed
2×. All 39 growth pairs passed 2× and no sample recorded GC CPU.
Maximum peak / growth in KiB was 160,544 / 472 Lisp and 19,616 / 5,180 C.
All 30 default-durability crash probes passed, including 12 standalone
COMMIT probes. Restarts checked the complete table, index plan, lookup
and shutdown. The asynchronous timings check final rows without crashes.

On CPU 6 alternate default and asynchronous commit on one instrumented
Lisp server in four on/off/off/on blocks. Check all 2,048 rows after
each batch. Median server CPU rose from 49.35 to 53.56 ms. The timers
below measure overlapping process CPU in milliseconds and include probe
overhead. Counts include background activity.

| Stage | Default | Async |
|---|---:|---:|
| COMMIT | 19.28 | 11.45 |
| Fresh snapshot including settlement | 1.44 | 13.94 |
| Settle pending publications | 0.61 | 13.08 |
| Build snapshot under XID lock | 0.29 | 0.29 |
| Save durable position | 4.57 | 5.60 |

Each batch captured 384 statement snapshots. Both modes saved control
fields 192–197 times per batch. With asynchronous commit the next
[snapshot](backend/access/transam/xact-snapshot-export.lisp) can flush
and drain pending writes. [GetSnapshotData](../backend/storage/ipc/procarray.c)
in C reads the process array separately from flushing. The observed cost
shift leaves little opportunity in snapshot construction itself. Preserve
settlement until pending writes can remain visible and recoverable under
the [queue and failure rules](backend/storage/wal-page-publication.lisp).

Archive `../pg-ha-artifacts/pg-mixed-current.v3FuHl` holds the raw pairs,
recovery records and traces. These diagnostics leave Suite v1 unchanged.

## P01 batch CPU and the durable control boundary

At `18bce6844f7` repeat the [two-core recovery comparison](#p01-mixed-transaction-recovery-after-update-changes)
with independent warm caches. The compiled file timestamps stayed
unchanged during measurement. Each row covers three fresh pairs of
192 transactions. CPU and elapsed times are medians in milliseconds.

| CPU | Mode | CPU Lisp / C | Elapsed Lisp / C | CPU ratio median / worst | Pairs ≤3× | Lisp allocated bytes |
|---|---|---:|---:|---:|---:|---:|
| 6 | Serial | 73.44 / 33.47 | 186.72 / 150.23 | 2.160× / 2.240× | 3/3 | 3,468,256 |
| 6 | Pipeline | 61.45 / 24.33 | 118.94 / 80.75 | 2.548× / 2.630× | 3/3 | 3,468,144 |
| 6 | Batch | 47.97 / 16.98 | 86.76 / 50.66 | 2.825× / 3.120× | 2/3 | 3,330,960 |
| 11 | Serial | 80.58 / 34.62 | 200.45 / 156.13 | 2.337× / 2.471× | 3/3 | 3,480,624 |
| 11 | Pipeline | 58.40 / 24.78 | 123.81 / 84.85 | 2.387× / 2.434× | 3/3 | 3,468,144 |
| 11 | Batch | 46.73 / 18.17 | 87.56 / 58.76 | 2.572× / 2.857× | 3/3 | 3,330,960 |

CPU passed 17/18 at 3×. The separate serial and bulk UPDATE controls
passed 12/12. No CPU pair passed 2× and no measured Lisp batch incurred
GC. All 30 RSS growth pairs passed 2×. Maximum absolute peak / growth
in KiB was 160,932 / 468 for Lisp and 19,696 / 5,176 for C. The one
miss exceeded 3× by 1.869 ms. Batch CPU rose on both engines since
the previous comparison. C rose more, explaining the better ratios.

Seven separate instrumented batches on CPU 6 measured 47.95 ms median
server CPU. WAL commit used 16.64 ms, including 7.01 ms in admission,
5.04 ms in flush and 3.10 ms draining page publication. Appending page
images used 1.30 ms within admission. Saving the durable position used
4.45 ms within flush. Timers include instrumentation and overlap.

All 30 crash probes passed, including 12 standalone COMMIT probes.
Three additional crashes tested [WAL sync before control replacement](backend/storage/wal-output.lisp),
one per message mode. No final reply arrived before SIGKILL. The
CRC-checked durable position remained at 5,419,749 while the segment
ended at 5,444,601. After restart the durable position covered that
tail, the full table and indexed read included the extra update exactly
once, and shutdown was clean. Preserve this distinction between a
complete tail and an unterminated page batch when changing publication.

Archive `pg-wal-admission.EhONs9` includes the paired runs, stage timings,
wire traces and separate control checks. Suite v1 is unchanged.

## P01 relation writes per commit

At `4764df1e887`, trace one fresh C/Lisp pair per wire mode on CPU 11
with `strace -f -y -ttt -qq -s 0`. Use the [mixed workload](t/mixed-reference.py)
setup, 192 transactions, response checks and final table check. Count
calls started between the first request and last reply in the C session
backend and all Lisp server threads. Both engines reported synchronous
commit and full-page writes on with replica WAL. C reported fsync on
and fdatasync. Lisp lacks those two SHOW settings. The trace confirms
the sync calls. All runs used RAM storage.

| Mode | Calls C / Lisp | WAL syncs C / Lisp | WAL bytes written C / Lisp | Relation pages written C / Lisp |
|---|---:|---:|---:|---:|
| Serial | 4,270 / 9,317 | 192 / 196 | 1,613,824 / 4,991,997 | 1 / 607 |
| Pipeline | 3,118 / 7,989 | 192 / 192 | 1,613,824 / 4,771,584 | 1 / 576 |
| Batch | 1,966 / 6,753 | 192 / 192 | 1,613,824 / 4,771,584 | 1 / 576 |

Bytes count successful writes including repeated blocks. C advances
its WAL position by much less than it writes. The C backend can leave
dirty pages in shared buffers for [later writeback](../backend/storage/buffer/bufmgr.c).
These counts exclude C background processes and subsequent checkpoints.
The Lisp serial trace includes extra catalog and visibility map activity.

Lisp wrote three 8 KiB relation pages in batch and pipeline after every
WAL sync, touching only 19 distinct file and offset pairs. Each also
replaced the control file and synced its directory 192 times. Counting
each location once per eight consecutive commits gives 124 page writes
across 24 groups, with at most seven distinct pages per group. This
models only relation writes and assumes no intervening forced writeback.

Seven separate instrumented batches without strace on CPU 6 measured
46.85 ms median server CPU. Median inclusive times were 16.19 ms for
WAL commit, 3.87 ms for draining the
[publication queue](backend/storage/wal-page-publication.lisp),
3.07 ms for applying the spool and 1.12 ms for writing relation spans.
The timers overlap and include other server activity. Six batches
wrote 576 spans and one wrote 586. Even eliminating the
span cost would leave most of the largest
[batch shortfall](#p01-mixed-transaction-recovery-after-update-changes).
The trace gives little reason to introduce deferred transaction writes
for P01 alone. Keep the existing durability and visibility boundaries.

Local archive `pg-mixed-cpu.ANqnIl` contains `fresh.py`, `fresh-windows`,
`fresh.gz`, `audit.py` and the separate `home.samples` profile.
Run `python3 audit.py` in the archive to reproduce the counts.
These diagnostics leave Suite v1 unchanged.

## P01 mixed transaction recovery after UPDATE changes

At `dd1eda0debf`, run [mixed-reference.py](t/mixed-reference.py) on
CPUs 6 and 11 in separate checkouts with independent warmed caches.
All 546 compiled-file timestamps on each core were unchanged across
the timed runs. Use three fresh pairs per mode and core, each measuring
192 transactions on one connection. CPU compares all Lisp server
threads with the C session backend. Times are medians in milliseconds.

| CPU | Mode | CPU Lisp / C | Elapsed Lisp / C | CPU ratio median / worst | Pairs ≤3× | Lisp allocated MB |
|---|---|---:|---:|---:|---:|---:|
| 6 | Serial | 66.41 / 29.64 | 185.94 / 139.34 | 2.229 / 2.721 | 3/3 | 3.47 |
| 6 | Pipeline | 56.46 / 20.53 | 116.06 / 73.82 | 2.676 / 2.808 | 3/3 | 3.47 |
| 6 | Batch | 46.23 / 15.21 | 82.95 / 48.99 | 3.039 / 3.499 | 1/3 | 3.32 |
| 11 | Serial | 67.24 / 28.08 | 193.26 / 136.49 | 2.395 / 2.650 | 3/3 | 3.47 |
| 11 | Pipeline | 57.28 / 20.17 | 119.75 / 83.09 | 2.859 / 2.895 | 3/3 | 3.47 |
| 11 | Batch | 46.61 / 15.39 | 83.29 / 46.64 | 2.957 / 3.191 | 2/3 | 3.32 |

CPU passed 15/18 at 3× and 0/18 at 2×. The three batch misses exceeded
the limit by 0.59, 2.80 and 6.79 ms. Every pair recorded 4,771,584 WAL
bytes for Lisp and 44,704 for C. All 18 recovery checks passed. After
each timed mode on each core, the first two samples interrupted a
separate COMMIT after page images and after WAL flush respectively.
The third sample crashed after acknowledgment of another transaction
in the measured mode. The harness checked the full table, index plan,
visible version and clean shutdown after restart.

The separate [workload-reference.py](t/workload-reference.py) serial
and bulk UPDATE controls passed 12/12 CPU pairs at 3× and 2/12 at 2×.
All 30 RSS growth pairs passed 2× with zero measured GC CPU. Peak and
maximum growth in KiB were 160,248 / 468 Lisp and 19,700 / 5,180 C for
the message modes, 160,100 / 668 Lisp and 19,548 / 5,088 C for controls.

Four separate CPU 6 profiles each ran seven single-message batches.
Inclusive median times overlap. Of 45.76 ms in the statement profile,
COMMIT took 16.83 ms, UPDATE 13.40 ms and parsing 0.66 ms. The
[publication path](backend/storage/wal-transaction-publication.lisp)
spent 7.39 ms in admission, 4.95 ms flushing and 3.02 ms draining the
page owner in the publication profile. The write profile measured
0.64 ms encoding page images, 0.43 ms syncing WAL output and 4.33 ms
saving the durable position. The file profile attributed 4.29 ms
to atomic replacement across 192 calls.

These costs favor investigating commit publication as a whole. Even
the entire median cost of saving the durable position is smaller than
the largest observed shortfall. Preserve the flush-before-commit-status
ordering in [RecordTransactionCommit](../backend/access/transam/xact.c)
and verify the [Lisp durable position](backend/storage/wal-control.lisp)
on restart. The supplemental archive `pg-mixed-refresh.z0fNhi` contains
the scripts, probes, raw observations and audits. Suite v1 is unchanged.

## P01–P03 after scan and write changes

At `811b29ab697`, run [workload-reference.py](t/workload-reference.py)
on CPU 11 and its separate `--concurrent` comparison on CPU 14. Use
three fresh C/Lisp pairs per case after the portal snapshot smoke test.
The single-session cases and parameters match `07062e83a0b`. All 12
recorded P03 plans matched the corresponding engine and sample.
These diagnostics are outside Suite v1.

| Single session | CPU medians ≤3× | CPU pairs ≤3× before → now | CPU pairs ≤2× before → now | RSS growth pairs ≤2× now |
|---|---:|---:|---:|---:|
| P01 | 12/12 | 34 → 36 | 19 → 17 | 36/36 |
| P02 | 16/16 | 47 → 46 | 7 → 7 | 48/48 |
| P03 | 2/2 | 6 → 6 | 6 → 6 | 6/6 |
| Total | 30/30 | 87 → 88 | 32 → 30 | 90/90 |

At 3× CPU, 28 cases passed every pair. At 2×, ten medians and nine
complete cases passed. The plain scan missed once at 3.018× (3.248 ms
vs 1.076 ms) and the timed scan once at 3.097× (5.374 vs 1.735 ms).
Neither recorded GC. Both combined the highest Lisp and lowest C CPU
of their three pairs. Their medians were 2.52× and 2.65×. COPY OUT
and serial mixed passed at 2.12× and 2.76× median. Maximum peaks
were 163,164 KiB Lisp and 29,756 KiB C. Maximum growth above ready
was 3,352 and 15,304 KiB respectively.

Across runs, median batch allocation fell 78% for COPY OUT, 13% for
UPDATE, 13% for the rows-only scan and 7% for the counters scan.
Instrumented point reads still allocated 22.87, 28.95 and 34.15 MB
per batch in rows, counters and timing modes against 2.38 MB plain.
These use JSON with COSTS OFF. In separate SB-SPROF runs, JSON output
accounted for 11–15% of CPU samples, row execution 14–19%, and planning
after preparation 11–15% (533–587 samples per mode, inclusive stacks).
[ExplainNode](../backend/commands/explain.c) also emits actual rows
and optional times separately from estimated costs. The profile gives
little evidence for focusing on cost formatting here.

With four clients on one core, indexed reads, aggregate scans and
mixed transactions took 1.10×, 1.39× and 1.90× C median CPU.
All nine pairs passed 2× comparing all Lisp threads to the four
C session backends. Lisp peaked at 160,644 KiB with at most 440 KiB
growth. The largest sum of C backend peaks was 70,984 KiB. Shared
pages and different peak times preclude scoring concurrent RSS.
Archive `pg-workload-refresh.M3i4G8` includes the scripts, raw samples,
profiles and cross-revision checks.

## P01 sparse updates across heap pages

The [UPDATE scanner](backend/executor/exec_subplan_dml.lisp) used to flush
after every source page. A sparse UPDATE now batches up to 64 rows from
at most eight increasing source pages, stopping at a page boundary once
half full. Dense scans can still flush within a page. DELETE remains
page-local. As in [heap_update](../backend/access/heap/heapam.c), a
successor TID belongs to exactly one old tuple. Under the writer lock,
[heap publication](backend/access/heap/heap_update.lisp) validates all source
pages before inserting anything. A conflict at this point replays the
group in scan order. Insertion can compact a source page, so reload any
source that received successors before linking the old versions.

On CPU 8 alternate five functions from `43baec7c47a` with the candidate
in one server, with C between arms. Keep eight pairs after warmup per
width on the existing 2,048-row varchar(127) workload. Move 512 keys
by 4,096 or increment a non-key column. The dense int4 control updates
all rows. Compare all results. Median paired changes include GC.

| Case | CPU wins | CPU | Elapsed | Allocation | CPU pairs ≤3× C before → after |
|---|---:|---:|---:|---:|---:|
| Move int2, int4, int8 keys | 21/24 | −11.71% | −8.80% | −0.73% | 16 → 21 |
| Retain keys | 20/24 | −7.28% | −7.79% | −0.90% | 20 → 22 |
| Dense | 4/8 | −3.35% | −1.81% | −0.44% | 5 → 5 |

Tracing recorded 15 groups for the 512 int4 moves and 44 single-page
groups for dense updates. Separate savepoint checks covered successor
insertion back onto source pages. The concurrency test forces a wait on
the second of four sparse matches and verifies each increment exactly once.
Across CPUs 6, 8 and 12 the original UPDATE used 5.30% less median paired
CPU. Four-client mixed rose 4.18% on CPU 6 alone. Across all three cores
it split 12/24 CPU wins with −0.31% CPU and +0.75% allocation.

On fresh servers key moves took 2.009×, 2.061× and 2.214× median C CPU
for int2, int4 and int8. All nine pairs passed 3×. The bulk UPDATE and
serial controls passed 12/12 and the serial, pipeline and batch recovery
workloads passed 9/9. Across these 30 pairs three met 2× CPU and all
met 2× RSS growth. Maximum absolute peak and growth in KiB were
160916 and 468 for Lisp, 19656 and 5172 for C. These supplemental runs
leave Suite v1 unchanged. Scripts, trial, final logs and raw measurements
are in `../pg-ha-artifacts/pg-keymove.6CZzGe`.

## P02 counting scan rows during scalar reduction

The [scalar reducer](backend/executor/exec_scan_reduce.lisp) can now account
for an unfiltered sequential scan in EXPLAIN ANALYZE with TIMING OFF.
Like [nodeAgg.c](../backend/executor/nodeAgg.c), it applies transitions
to visible inputs in order. It counts the scan loop on the first pull,
charges buffer events to both scan and ancestors during the page walk,
then adds the visible count to Actual Rows, including SQL NULLs.
Timed scans retain per-pull clocks. A separate filter needs the count
before rejection and keeps the ordinary iterator.

On CPU 6 alternate the parent functions from `0a608d33617` and the
candidate in one server. Warm each arm and measure 12 queries over
2,048 rows per batch. The query counts all rows and sums the ID.
Percentages are medians of 12 paired changes per mode.

| Mode | CPU wins | CPU | Elapsed | Allocation | Fresh CPU median / worst vs C |
|---|---:|---:|---:|---:|---:|
| Rows | 12/12 | −25.40% | −16.54% | −12.51% | 1.937× / 2.136× |
| Counters | 12/12 | −21.76% | −11.66% | −6.86% | 1.694× / 2.073× |
| Timing | 5/12 | +0.58% | −3.13% | +0.06% | 2.825× / 2.998× |
| Plain | 7/12 | −5.93% | +1.85% | +0.03% | 2.146× / 2.395× |

Only the plain control recorded GC CPU. Changes on both controls
varied in sign across pairs. On CPU 8, repeat the two affected modes
with nullable int2, int4 and int8 behind an integer prefix, varchar(127)
payloads, and COUNT(*), SUM, COUNT(column), MAX and MIN. CPU fell in
71/72 pairs (14.34–18.47% per case) and allocation in 72/72.

On CPU 11 all 18 fresh CPU pairs across these four original P02 modes
and the two P01 scan and aggregate controls met 3×. Six met 2×. All
18 RSS growth pairs met 2×. Maximum absolute peak and growth above
ready were 160,812 and 400 KiB for Lisp and 18,404 and 3,892 KiB for C.

Thirty-six paired plans checked empty tables, nullable rows, deletes
and rollback. After checkpoint, the scan and root reported the same
44 or 45 clean hits or relation reads. Strict compilation, 2,538 Rove
groups and 1,178 legacy checks passed. Scripts and raw evidence are in
`../pg-ha-artifacts/pg-bind-profile.2rtSR1`. Suite v1 is unchanged.

## P01 reusing UPDATE successor storage

Like [heap_modify_tuple](../backend/access/common/heaptuple.c),
[UPDATE](backend/executor/exec_subplan_dml.lisp) evaluates assignments
against the original row and forms a separate successor. For inline
page batches, the INSERT heap writer now shares layout and text
scratch across pages. Each of up to 64 slots owns its successor values
and tuple bytes until index preparation and heap publication finish.
This path needs no arrays for compressed or external origins. A rejected
batch replays the original candidates. A single-key probe keeps its
ordinary private row.

Repeat the [key move comparison](#p01-filtering-update-before-decoding-payloads)
on CPU 8 against `7b2774b2109`. Alternate the three affected functions
in the same server with C between arms. Omit one warmup, retain GC,
and verify all 2,048 rows. Changes are medians of paired percentages.

| varchar(127) workload | CPU | Allocation | Median CPU vs C before → after | CPU pairs ≤3× |
|---|---:|---:|---:|---:|
| Move int2 | −5.85% | −26.88% | 2.916× → 2.841× | 5 → 7 of 8 |
| Move int4 | −1.05% | −26.72% | 2.821× → 2.767× | 5 → 6 of 8 |
| Move int8 | −0.43% | −26.14% | 2.757× → 2.801× | 6 → 8 of 8 |
| Retain int2 | +1.40% | −16.35% | 2.548× → 2.583× | 8 → 6 of 8 |
| Retain int4 | −0.11% | −16.47% | 2.726× → 2.715× | 6 → 6 of 8 |
| Retain int8 | −0.49% | −16.78% | 2.242× → 2.224× | 8 → 7 of 8 |

Allocation fell in 46/48 pairs. CPU passed 40/48 at 3× against
38/48 previously. Four retained-key candidate samples recorded GC
CPU, including sample 2 for each width. None did on the parent.
Updating all rows increased CPU 10.30% in eight pairs and 1.61%
in 16 more with the starting order reversed on CPU 14. Across those
24 dense pairs allocation fell 18.41%, CPU rose 1.75% and 3× passes
fell from 18 to 17. The consistent benefit is lower allocation.

Across CPUs 6, 8 and 12, the original bulk UPDATE allocated less in
24/24 pairs with median changes of −12.80% allocation and −3.71% CPU.
Four-client mixed CPU went up 6.63% on CPU 6 and down 1.96% and
3.28% on the other two, for +0.35% across 24 pairs. Tracing found 192
single-key calls and no workspace creation in that workload.

Use fresh servers for RSS. Key moves reached 2.124×, 2.505× and
2.249× C median CPU with one int4 miss at 3.890×. Bulk UPDATE and
serial controls passed 12/12. Mixed serial, pipeline and batch passed
8/9 with one pipeline miss at 3.038×. Overall 28/30 CPU pairs met 3×
and 30/30 RSS growth pairs met 2×. Absolute peaks and maximum growth
were 160,852 and 468 KiB on Lisp and 19,676 and 5,176 KiB on C.

Strict compilation, 2,538 Rove groups, 1,178 legacy checks, portal
snapshots, concurrent UPDATE, command completion and mixed recovery
passed. The C differential also checked NULL and long text rows,
rollback, duplicate rejection and a forced restart. Evidence is in
`../pg-ha-artifacts/pg-update-encode.5Ym4sa`. Suite v1 is unchanged.

## P01 COPY frame batching and borrowed text

The allocation profile on `6c25d745937` attributed 377 of 415 samples
to the canonical heap decoder. When a direct sequential scan projects
all columns in order, [COPY](backend/executor/exec_copy.lisp) can reuse
the row and one private copy of a validated inline UTF-8 field. It
finishes escaping and copying those bytes before the next pull. The
page stays with the scan. Other consumers retain ordinary SQL values.

Like [CopySendEndOfRow](../backend/commands/copyto.c), the sender
preserves one CopyData message per row. COPY and extended SELECT now
share the ordering and error cleanup for complete frame batches. COPY
uses a 4 KiB batch and sends larger rows separately. Notices and errors
follow all preceding complete rows.

Eight blocks on CPU 9 alternated parent and candidate order with C
in between. Each engine ran three 2,048-row queries per block. Every
frame matched C. The first row below uses the existing P01 fixture. The
others check different field widths, encodings and a retained sort.
Changes are medians of paired differences in percent.

| Input | CPU wins | CPU | Allocation | Elapsed | Median CPU vs C before → after | Pairs ≤3× before → after |
|---|---:|---:|---:|---:|---:|---:|
| Integer and text | 8/8 | −12.50% | −80.60% | −1.98% | 2.589× → 2.326× | 8 → 8 |
| Smallint, bigint and varchar(127) | 7/8 | −11.84% | −85.25% | −1.83% | 2.524× → 2.281× | 6 → 7 |
| Unicode between integer columns | 8/8 | −28.96% | −90.31% | −6.75% | 3.459× → 2.438× | 0 → 8 |
| Escaped text | 8/8 | −14.93% | −77.07% | −7.39% | 3.351× → 2.922× | 1 → 6 |
| Sorted control | 4/8 | +0.38% | +0.08% | +0.09% | 2.926× → 2.879× | 5 → 5 |

All 32 direct comparisons allocated less. Varchar timing varied
enough that its unpaired median CPU increased from 5.83 to 6.01 ms.
Peak / growth in KiB was 163,180 / 3,724 on the parent, 161,440 /
2,052 on the candidate and 23,708 / 9,324 on C across these sessions.
The parent used 3.79 ms of GC CPU in one Unicode block. The candidate
recorded no GC CPU in any block.

On three fresh pairs from the single-session workload, COPY reached
2.121× median C CPU and 2.293× worst. Lisp and C used 3.09 and
1.36 ms median CPU and 19.61 and 17.82 ms elapsed respectively.
Lisp allocated 262,192 bytes per three queries with no measured GC.

Across all 30 fresh single-session cases, 30 medians and 89/90 CPU
pairs met 3×. Ten medians and 29/90 pairs met 2×. The rows-only P02
scan reached 3.041× once with a 2.657× median. All 90 RSS growth
pairs met 2×. Maximum absolute peak and maximum growth above ready
were 163,232 and 3,720 KiB on Lisp and 30,004 and 15,548 KiB on C.

All six wire comparisons matched C, including an error after a valid
row. A cancellation delivered 1,103 complete rows before SQLSTATE
57014 and the next query succeeded. Strict compilation, 2,537 Rove
groups, 1,178 legacy checks, four COPY interop tests, portal lifecycle,
snapshot and command completion passed. Scripts and raw evidence are
in `../pg-ha-artifacts/pg-copy-frames.qx6PIi`. Suite v1 is unchanged.

## P01 reusing retired WAL publication maps

On `47c274e1d4c`, 192 batch transactions spent 17.55 ms of 47.09 ms
instrumented median CPU in COMMIT, including 6.59 ms admitting WAL.
Parsing took 0.67 ms. The primary now keeps one pair of empty tables
of capacity at most 16 each after the last reference, spool and queue
entry retire. A single contributing XID needs no deduplication table.
The [logical decoding](../backend/replication/logical/snapbuild.c)
restart position still uses the first batch for each active contributor.
Commit flush and control-file replacement are unchanged. Restart the
Lisp image for the scratch structure change.

In a separate trace of the same 192 transactions, page map creations
fell from 384 in both parent batches to 0 and 8. Alternating primary
functions in one process gave these paired median changes after warmup.

| Mode | CPU | Allocated | Lower allocation |
|---|---:|---:|---:|
| Serial | +0.66% | −6.55% | 6/8 |
| Pipeline | +0.96% | −6.84% | 6/8 |
| Batch | −3.67% | −6.87% | 8/8 |

WAL volume varied between runs. Only allocation improved consistently.
On CPU 6 the fresh comparisons with C passed 7/9 CPU and 7/9 RSS growth
pairs at 3×. Serial, pipeline and batch CPU medians were 2.21×, 2.79×
and 3.09×. Both RSS misses had reached their peak before timing, during
a run sharing a compiler cache with concurrent checks. Absolute peak
and maximum growth were 338,160 / 77,868 KiB for Lisp and 19,628 / 5,176
KiB for C. All nine recovery probes passed.

With a private warmed cache and identical compiled-file timestamps
before and after, the same nine probes passed recovery, 8/9 passed
3× CPU and 9/9 passed 2× growth. Serial, pipeline and batch CPU medians
were 2.58×, 2.64× and 2.80×. Batch peaked at 3.002×. Peak / growth
was 160,812 / 472 KiB for Lisp and 19,588 / 5,140 KiB for C.

Bulk UPDATE and mixed serial controls on CPUs 6 and 11 passed 12/12
at 3× CPU and 2× growth. Maximum peak / growth in KiB was 161,080 / 672
for Lisp and 19,412 / 5,152 for C. Strict compilation, 2,536 Rove test
groups, 1,177 legacy checks, portal snapshots, concurrent UPDATE, commit
boundaries, async commit and settings, WAL crash recovery and physical
replay passed. Logical backpressure exceeded the subscriber RSS limit
on both revisions. With the server's GC interval, both reached a stale
expectation of `reserved` for an over-cap slot reporting `unreserved`.
Evidence lives in `../pg-ha-artifacts/pg-mixed-trace.DIYBV8`.

## P01 filtering UPDATE before decoding payloads

On `8e4f76846ca`, moving 512 keys into an empty range took 2.91 ms
median CPU across seven instrumented int4 runs. No postings were
rebuilt. The candidate scan, including preparation of successor rows,
took 2.16 ms, of which publication accounted for 1.07 ms.

PostgreSQL's [slot_deform_heap_tuple](../backend/executor/execTuples.c)
decodes through the requested attribute. [Batch UPDATE](backend/executor/exec_joined_dml.lisp)
now evaluates proven integer conditions on a fixed prefix after the
visibility check, before decoding a trailing variable-width field.
The SELECT scan reader fills a private vector. For NULLs and missing
columns, ordinary deformation fills the prefix. Matching rows still
get independent, complete tuples. Full tuple decodes fell from 2,048
to 512 in the instrumented key move.

Repeat the [wide UPDATE comparison](#p01-wide-update-leaf-packing-and-unique-probes)
with one warmup and eight alternating pairs per width, retaining GC.
Check all rows. Changes are medians of paired ratios.

| Key | CPU wins | CPU | Allocation | Median CPU vs C, before → after | 3× pairs |
|---|---:|---:|---:|---:|---:|
| Move int2 | 5/8 | −2.33% | −22.60% | 3.031× → 2.999× | 3 → 4 |
| Move int4 | 4/8 | +0.73% | −21.22% | 2.848× → 2.970× | 6 → 4 |
| Move int8 | 7/8 | −16.83% | −18.17% | 3.316× → 2.897× | 0 → 6 |
| Retain int2 | 4/8 | −0.25% | −12.19% | 2.703× → 2.712× | 7 → 6 |
| Retain int4 | 5/8 | −2.98% | −11.65% | 2.886× → 2.776× | 6 → 5 |
| Retain int8 | 7/8 | −10.12% | −13.04% | 2.650× → 2.328× | 7 → 8 |

Across widths, 3× CPU passes rose from 29 to 33 of 48. Key moves
remain close to the limit. The earlier inline reader trial had
16/24 key moves and 24/24 unchanged keys under 3×. The shared reader
saves allocation on 47/48 pairs. With all rows qualifying on int4,
CPU changed by −1.18% and allocation by +0.75%.

The original bulk control saved 6.35% CPU and 11.88% allocation.
Four-session mixed CPU varied from −1.88% in the initial comparison
to +7.71% in the final one. A call trace showed all 192 mixed updates
took the unique point path and none called the changed scan.

The fresh serial and bulk controls on CPUs 6 and 11 passed 12/12.
On CPU 6 the message modes passed 7/9, with batch at 3.18× median
after 2.52× in the first trial. All nine recovery checks and all
21 RSS growth pairs at 2× passed. Maximum peak / growth in KiB was
160,948 / 672 for Lisp and 19,688 / 5,176 for C.

Strict compilation, 2,535 Rove tests, 1,177 legacy checks, portal
snapshots, concurrent updates and command completion passed. A separate
C comparison checked NULLs and long text under compound predicates,
rollback, duplicate rejection and a forced restart. Evidence is in
`../pg-ha-artifacts/pg-update-move.U7QACl`. Suite v1 is unchanged.

## P01 wide UPDATE leaf packing and unique probes

On `3288e99200b`, updating 512 of 2,048 rows with int4 keys and
varchar(127) payloads took 4.67 ms median CPU on CPU 6. Twenty packed
leaf rebuilds consumed 1.07 ms. Empty-range checks across 44 batches
consumed another 0.24 ms before the individual uniqueness probes.

Like PostgreSQL's [_bt_dedup_pass](../backend/access/nbtree/nbtdedup.c),
[leaf rebuilds](backend/access/btree/btvacuum.lisp) group equal keys into
postings on a fresh page. The writer now uses the page compactor's
item copier, reserving room for both the aligned tuple and its line
pointer. It sets the two header boundaries once after packing the page.
[UPDATE](backend/executor/exec_insert.lisp) probes unique keys directly
because the old versions commonly occupy the range. Each probe ignores
only its own old TID and can return a destination leaf even for absent
keys. INSERT retains its empty-range shortcut.

Compare eight alternating pairs after one warmup, with fresh tables,
all rows checked and GC included. CPU 8 runs the same varchar(127)
holdouts with C between arms. CPU 6 runs the original bulk UPDATE and
four-session mixed controls. Percent changes are medians of paired
ratios. Suite v1 is unchanged.

| Case | CPU wins | CPU | Elapsed | Allocation | Median CPU vs C, before → after |
|---|---:|---:|---:|---:|---:|
| int2 | 7/8 | −9.35% | −10.00% | −13.77% | 3.24× → 2.76× |
| int4 | 8/8 | −10.32% | −12.24% | −13.83% | 3.18× → 2.64× |
| int8 | 7/8 | −11.98% | −11.11% | −15.73% | 2.91× → 2.62× |
| Bulk UPDATE | 6/8 | −5.79% | −7.22% | −10.41% | |
| Concurrent mixed | 6/8 | −8.73% | −5.06% | +2.10% | |

Wide CPU passes at 3× rose from 13 to 20 of 24. Excluding pairs with
GC, 18/20 were faster. The concurrent mixed effect varied across runs,
with CPU flat in the initial trial.

To check the cost of bypassing the shortcut, move the same 512 keys
to an empty range with `SET id=id+4096`. CPU fell 5–10% across widths
and 18/24 pairs improved, but allocation rose 3–4%. Median ratios
remain high at 3.20×, 3.29× and 3.11× respectively. Keep these
separate from updates to the payload.

Fresh bulk and serial controls passed 12/12 on CPUs 6 and 11. The
three message modes passed 8/9 on CPU 6 with one pipeline sample at
3.15× and a 2.70× median. All nine recovery checks passed. All 21
RSS growth pairs passed 2×. Maximum peak / growth in KiB was
160,984 / 668 for Lisp and 19,672 / 5,180 for C.
Strict compilation, 2,534 Rove tests, 1,177 legacy checks, portal
snapshots, concurrent updates and command completion passed. See
`../pg-ha-artifacts/pg-update-wide.ZYiYhh`.

## P04 private expression builds and VALUES allocation

The five repeated lookup misses on `419d4034437` all charged GC to
lookup after loading 10,000 rows and building a dense expression index.
Following PostgreSQL's [_bt_leafbuild](../backend/access/nbtree/nbtsort.c),
[private builds](backend/executor/exec_index_build_sort.lisp) can now sort
and pack detached nonunique indexes with native unary integer keys and
exact integer filters. They can repeat these operations in heap order if
the sort cannot fit or spill. SQL routines, residual predicates and
unique expression builds retain the original evaluation and error order.

On CPU 8, alternate the old and new builder on fresh tables in one server.
After one warmup pair per indexed case, 43 of 48 builds used less CPU.
Median paired savings were 37% CPU, 34% elapsed and 54% allocation.
The 1% partial index was the exception at +1.6% CPU and +9.8% allocation.
The first full comparison moved all 15 dense collections to INSERT.

In a separate plain INSERT allocation profile, constant analysis accounted
for 31% of samples. [VALUES analysis](backend/executor/exec_subplan_dml.lisp)
now shares read-only type metadata across bare integer literals. Each
occurrence keeps a private node and the source type inferred before
assignment, as in [make_const](../backend/parser/parse_node.c).
On CPU 9, four ABBA blocks per workload compared two 500-row statements
per arm. All 80 pairs allocated less across plain, full and partial
indexes, int2, int8, numeric, boolean, text and mixed inputs. Median
savings ranged from 5% to 15%. CPU ranged from −7.3% to +3.0%.

Run [index-reference.py](t/index-reference.py) on CPU 11 with fresh
paired servers and three samples for each case. The dense columns total
build, lookup and INSERT per sample before taking the median across the
15 full or 100% partial observations. They exclude setup.

| Revision | CPU medians ≤3× | CPU pairs ≤3× | CPU pairs ≤2× | Dense CPU | Dense allocation | Dense GC phase |
|---|---:|---:|---:|---:|---:|---|
| Parent | 33/38 | 99/114 | 47/114 | 12.15 ms | 5.21 MB | 15 lookups |
| Builder alone | 32/38 | 97/114 | 53/114 | 11.05 ms | 3.56 MB | 15 inserts |
| Both | 38/38 | 113/114 | 68/114 | 8.17 ms | 3.37 MB | None |

All 36 lookups passed. One 90% partial INSERT took 3.20× with no
measured GC and a 1.74× median. All three comparisons passed 114/114
RSS growth pairs at 2×. Final peak RSS was 172,300 KiB for Lisp and
31,536 KiB for C, with maximum growth of 11,984 and 17,148 KiB.

Strict compilation, 2,533 Rove tests, 1,177 legacy checks, portal
snapshots, index scans, unique concurrency and build contention passed.
Compared with C across three integer widths, including overflow and
duplicate errors. Resident, spilled and fallback builds returned the
same ordered results after a forced restart and shut down cleanly.
Evidence is in `../pg-ha-artifacts/pg-expr-build.tMXBNB`. These
supplemental comparisons leave Suite v1 unchanged.

## P01 retaining leaf hints across posting rebuilds

On `5a0fae9bc13` seven instrumented bulk UPDATE batches on CPU 6
spent 0.35 ms preparing successor rows and 2.86 ms publishing heap and
index entries out of 4.73 ms total. A second trace put 1.86 ms in index
insertion. [B-tree insertion](backend/access/btree/btinsert.lisp) can make
space by combining equal keys into postings, like PostgreSQL's
[_bt_dedup_pass](../backend/access/nbtree/nbtdedup.c). When the leaf
stays at the same block, subsequent keys can still use the leaves
identified during uniqueness checks under the writer lock. The recursive
writer now confirms that no leaf split occurred. A split can invalidate
hints even if the parent absorbs it without splitting.

The same 512 updates still required 20 packed rebuilds. Individual
insertions fell from 158 to 27 and leaf layout checks from 220 to 99.
On CPU 6, alternate parent and candidate functions in one process with
fresh 2,048-row tables. Discard one warmup pair and include GC in the
next eight. Compare every final row. CPU and elapsed changes are medians
of paired ratios. The four-session mixed control uses individual probes.

| Workload | Faster CPU pairs | CPU | Elapsed | Allocation |
|---|---:|---:|---:|---:|
| Bulk UPDATE | 7/8 | −7.60% | −7.07% | +0.33% |
| Concurrent mixed | 3/8 | +1.42% | +0.15% | +0.27% |

As a sensitivity check, six of the seven UPDATE pairs without GC
used less CPU, with a 5.08% median saving. Three of six concurrent
mixed pairs without GC improved, with a 0.72% median increase.

With the same UPDATE and 127 ASCII bytes in varchar(127), alternate
around C on CPU 8 and validate every row against the fixture. The three
key widths won 20/24 CPU pairs. Against C, 3× passes rose from 5 to 11/24.
The int2, int4 and int8 median ratios moved from 3.28, 3.44 and 2.88
to 3.13, 3.22 and 2.79. Keep the first two as sustained misses.

Use fresh servers for RSS. On CPUs 6 and 11, all twelve original bulk
and serial pairs passed 3× CPU and 2× RSS growth. Bulk CPU medians
were 2.51× and 2.66×. All nine message-mode pairs on CPU 6 passed
both limits and recovery. Maximum peak / growth across these fresh runs
was 160760 / 468 KiB Lisp and 19556 / 5180 KiB C.

The [P04 diagnostic](t/index-reference.py) on CPU 11 passed 33/38
CPU medians on both revisions. Parent → candidate CPU pairs passed
97 → 99/114 at 3× and 40 → 47/114 at 2×. All 114 RSS pairs met 2×
on each revision. Maximum peak / growth in KiB was 191024 / 12772 →
172648 / 12360 for Lisp and 31616 / 17220 → 31528 / 17192 for C.
Every full and 100% partial expression index lookup batch
incurred GC on both revisions. Across those 15 batches per revision
the median batch CPU was 5.08 → 4.93 ms, including 2.45 → 2.26 ms
of GC. Each batch executes 20 queries after 20 warmups.

The portal test also exposed an unrelated catalog invalidation.
Autovacuum on `literal_probe` advanced the catalog generation from
21 to 22 between checks. Disable it on that fixture only and retain
the explicit ANALYZE and DROP INDEX checks. Ordinary and delayed
runs passed. Suite v1 is unchanged. The archive is
`../pg-ha-artifacts/pg-update-rows.fErJlR`.

## P01 mixed transactions on CPUs 6 and 11

At `a50ff0abd94`, run the [mixed diagnostic](t/mixed-reference.py) once
per placement, then the original `mixed_serial` and bulk `update`
entries through [workload-reference.py](t/workload-reference.py).
Each cell gives the median / worst server CPU ratio against C over
three fresh pairs. Each placement pins both engines and the client
to one core. Suite v1 is unchanged.

| Workload | CPU 6 | CPU 11 | Median Lisp allocation per batch on CPU 11 |
|---|---:|---:|---:|
| Manifest serial | 2.413 / 2.722 | 2.104 / 2.655 | 3,734,016 B |
| Bulk UPDATE | 2.882 / 2.893 | 2.785 / 2.799 | 2,658,800 B |
| Serial messages | 2.325 / 2.763 | 2.533 / 2.570 | 3,737,968 B |
| Pipeline | 2.692 / 2.872 | 2.727 / 2.925 | 3,737,888 B |
| Single message | 2.851 / 2.979 | 2.881 / 3.054 | 3,604,560 B |

Together, the two manifest controls passed 6/6 at 3× CPU on each core. The message
diagnostic passed 9/9 on CPU 6 and 8/9 on CPU 11. No CPU pair met 2×.
All RSS growth pairs met 2×. Maximum peak / growth in KiB was
161080 / 672 for Lisp and 19688 / 5176 for C. No Lisp GC CPU was
recorded. All 18 [recovery checks](#p01-mixed-transaction-recovery)
passed, including post-restart index lookup and clean shutdown.

In separate traces for all three message modes, SELECT used
`items_id` on both engines. C showed an index scan under UPDATE.
Lisp EXPLAIN supports SELECT only, so the trace checked that
[try-inline-unique-update](backend/executor/exec_subplan_dml.lisp)
returned one row on all 576 calls. Each 192-transaction batch logged
4,739,328 bytes of page records, 12,288 of batch markers, 12,288 of
running transaction snapshots and 7,680 of commits. This accounts for
the entire 4,771,584-byte insertion delta. C advanced 44,704 bytes.

Seven instrumented single-message batches on CPU 6 put COMMIT at
20.52 ms of 49.58 ms median CPU. Admission took 8.76 ms, including
1.98 ms appending pages and 1.61 ms appending running transactions.
Flush took 5.03 ms including 4.47 ms publishing control state.
Applying pages took 2.83 ms. These inclusive timers overlap.
Page images dominate WAL volume, but [compression alone](#wal-volume-and-transaction-compression)
has already cost CPU. Keep the durable position and recovery checks
when evaluating changes to publication. Raw samples, elapsed times,
plans and scripts are in `../pg-ha-artifacts/pg-wal-pages.8gsxja`.

## Four-session workloads across cores

On `d31c2ee14d7`, the [four-session diagnostic](#p01-four-session-diagnostics)
passed 9/9 CPU pairs at 3× on CPU 6 and 9/9 on CPUs 6, 8, 10 and 12
(four physical cores). At 2× the counts were 7/9 and 6/9. Each placement
used the same three manifest workloads, three fresh server pairs each
and four clients. The second placement shared an affinity mask across
servers and clients. The archived driver calls the same
`workload-reference.py` pairing function directly because the CLI requires
one CPU. Both placements used its concurrent report. Suite v1 is unchanged.

| Workload | Median CPU / C, one → four cores | Worst CPU / C, four cores | Four-core median wall ms, Lisp / C | Median Lisp bytes, one → four cores |
|---|---:|---:|---:|---:|
| Mixed transactions | 2.004× → 2.258× | 2.312× | 106.60 / 112.11 | 3,925,904 → 3,987,632 |
| Indexed reads | 0.921× → 1.201× | 1.279× | 43.73 / 53.26 | 761,168 → 760,640 |
| Aggregate scans | 1.447× → 1.569× | 1.873× | 4.43 / 4.74 | 395,248 → 395,248 |

No sample recorded Lisp GC CPU. Maximum Lisp peak / growth above ready
was 160,656 / 440 KiB on one core and 160,488 / 488 KiB on four.
Individual C backends reached 19,356 / 4,916 and 19,548 / 5,120 KiB,
respectively. Shared pages and different peak times preclude scoring
the sum of backend high-water marks as a single process peak.

The motivation was a separate P08 profile using prepared text and int8
hits and misses at depth 32. SB-SPROF sampled 48 batches of 3,000 reads
per case on CPU 6. Bind accounted for 23.7–28.8% of inclusive samples.
Across the full request, mutex acquisition and release accounted for
5.9–9.1% of direct samples. This measures lock operations, including
uncontended ones. The four-session workloads also change client scheduling
and use different queries, so they cannot attribute a slowdown to a lock.
Keep the existing synchronization. Scripts, profiles and paired records
are in `../pg-ha-artifacts/pg-bind-profile.mSLiv9`.

## Reusing indexed integer range plans

The earlier 57–59 ms narrow-range outliers remain unexplained. In three
fresh server pairs, all 27 Lisp blocks of 200 counts took 26–35 ms of
server CPU. Narrow-count profiles attributed about half the allocation
samples to analysis and planning combined. Both repeated the same work
even when the entire query was unchanged.

The simple-query path now saves one additional plan per connection.
For eligible integer ranges with plain column targets or native
`COUNT(*)`, the full parsed statement must match, including bounds and
residual predicates. As in C's `RevalidateCachedQuery` and `CheckCachedPlan`
in `utils/cache/plancache.c`, reuse depends on valid bindings and a current
plan. The Lisp path checks search path, table and column identity, catalog
generation and storage before opening readers under the statement snapshot.

Against `e9e9582919f`, eight alternating pairs per case on one core gave
these median changes. Each block contained 200 statements except the
30-query numeric join. The last three controls also ran in a separate
process pair alongside the interleaved check.

| Workload | CPU wins | Server CPU | Allocated bytes |
|---|---:|---:|---:|
| Narrow count | 8/8 | −28.85% | −52.10% |
| Count with residual | 8/8 | −27.17% | −50.19% |
| Numeric join | 3/8 | +0.38% | −1.31% |
| Changing point keys | 3/8 | +4.39% | +0.29% |
| Fixed range projection | 8/8 | −36.17% | −55.90% |
| Changing bounds | 3/8 | +2.03% | +1.30% |

With one shared slot, alternating point keys and changing ranges lost
8/8 pairs (+22% CPU, +45.9% allocation). Separate slots for top-level
equalities and other scans brought this to 4/8 wins (−1.35% CPU, +1.22%
allocation). In that process pair, point and varying-range CPU changed
by −9.79% and −5.42%, respectively. Neither control showed a consistent
CPU change. Changing bounds still cost 1–2% more allocation. Fixed range
projection again won 8/8 (−40.90% CPU).

The supplemental P06 comparison against C used three fresh pairs per
phase. Narrow and residual count CPU medians fell from 2.425× and 2.547×
to 1.536× and 1.734×. CPU passed 24/24 at 3× on both builds and rose
from 17/24 to 24/24 at 2×. The seventh new 2× pass was range EXPLAIN,
outside the reuse path. Join EXPLAIN and numeric join CPU medians rose
from 1.63× and 1.62× to 1.81× and 1.77×. The direct numeric join
comparison above was flat.

RSS growth passed 24/24 at 2× on both builds. Maximum absolute peak
and maximum growth above ready in KiB were 165,896 and 6,528 for Lisp,
28,548 and 13,832 for C. The parent comparison recorded 166,116 and
6,344 for Lisp, 28,544 and 13,896 for C. Raw results and scripts are in
`../pg-ha-artifacts/pg-range-profile.aevISv`. Suite v1 is unchanged.

## Paired single-session workload diagnostics

[workload-reference.py](t/workload-reference.py) reads the workload-memory
commands from the frozen manifest. By default it measures each distinct single-session
case with tracking off once per sample. This includes mixed_serial and
excludes mixed, concurrent clients and tracking-on runs. A single C backend
PID cannot account for worker connections. The 30 diagnostics are separate
from the [Suite v1 score](BENCHMARKING.md#fixed-p01p11-qualification).

```sh
taskset -c 9 python3 -B src/lisp/t/workload-reference.py \
  --postgres-bin "$PG_C_BINDIR" > samples.jsonl
python3 -B src/lisp/t/workload-reference.py --report samples.jsonl > report.json
```

Each of three samples uses fresh servers. C runs first in samples 1 and 3.
CPU covers the C session backend and the Lisp process. Wall time includes
the client. Read ready RSS before preparing the tables and measure peak
growth through the end of the batch. This includes setup and warmup.
The report also shows the largest increase in the process high-water
mark during a timed batch. Indexed composite queries never raised the
setup peak on either engine. Sequential composite queries raised it by
at most 152 KiB on Lisp and zero on C. This second measure cannot detect
memory reused below a prior peak. CPU excludes setup and warmup.
Allocation and GC counters surround the batch. The control socket can
affect peak RSS. Unlike the Lisp-only memory diagnostic, this comparison
does not force GC. EXPLAIN checks the root row count, timing and the
engine's own buffer counters. The report checks composite scan paths
and the presence of both range predicates in C's index condition.
COPY checks the row count in the timed batch, then
repeats the export outside timing. Compare the multiset of row bytes
and check one CopyData frame per row as in
[CopySendEndOfRow](../backend/commands/copyto.c).

The [baseline table](workload-reference.csv) covers `4b2f2904b2b` on CPU 9.
Local archive `../pg-ha-artifacts/pg-workload-reference.EaTx8k` contains
the raw records and report. The initial run stopped at the C composite
plan assertion after all 84 P01 and P02 pairs. C chose a backward
index-only scan. After adding a separate C assertion, the remaining six
P03 pairs ran with the original Lisp plan checks. Both engines used
sequential scans for the unindexed range.

| Limit | CPU medians | All CPU pairs in case | CPU pairs | All RSS growth pairs in case | RSS growth pairs |
| --- | ---: | ---: | ---: | ---: | ---: |
| 3× | 15/30 | 14/30 | 46/90 | 29/30 | 89/90 |
| 2× | 1/30 | 1/30 | 3/90 | 29/30 | 87/90 |

Absolute peaks were 170,980 KiB Lisp during TOAST and 29,820 KiB C during
indexed composite scans. TOAST had the only growth miss at 3.040×.
The largest CPU gaps were sequential composite scans (17.36×), COPY OUT
(12.61×) and serial mixed transactions (7.46×). The sequential batch
allocated 272.82 MB in 100 queries. Median GC CPU was 13.24 ms
and median total CPU was 649.49 ms. P02 scan CPU rose from 2.59× in
plain execution to 5.19–6.07× under EXPLAIN ANALYZE.

## P01–P03 single-session refresh

The [same 30 cases](workload-reference-current.csv) at `4e784cd3712`
on CPU 9 passed 85/90 CPU pairs at 3×, up from 46/90. All 90 RSS
growth pairs passed 2×. Absolute peaks reached 189,892 KiB on Lisp
and 29,768 KiB on C. The largest Lisp peak came from the first scan
with a ready RSS of 189,492 KiB. No pair exceeded 0.46× C RSS growth.

| Limit | CPU medians | All CPU pairs in case | CPU pairs |
|---|---:|---:|---:|
| 3× | 28/30 | 27/30 | 85/90 |
| 2× | 4/30 | 4/30 | 15/90 |

Serial mixed transactions (3.072× median) and indexed composite range
(3.008×) each missed two pairs. The rows-only join missed one at
3.485× with a 2.457× median. All 12 P02 scan pairs passed, with a
maximum of 2.999×. The indexed range retained a backward index-only
scan on C and an index scan on Lisp.

## P01–P03 after bounded sort changes

The same 30 supplemental cases at `627f555a6b3` on CPU 11 used a
populated compilation cache. The standard report validated all 90
pairs. The local archive `../pg-ha-artifacts/pg-serial.GobqbH` contains
the raw samples, plans, counters, scripts and SHA-256 manifest for this
run and the separate transaction breakdown below.

| Limit | CPU medians | All CPU pairs in case | CPU pairs | RSS growth pairs |
|---|---:|---:|---:|---:|
| 3× | 30/30 | 28/30 | 88/90 | 90/90 |
| 2× | 6/30 | 6/30 | 23/90 | 90/90 |

Serial mixed (2.989× median, 3.437× worst) and the P02 counters scan
(2.732× median, 3.122× worst) each missed once. Bulk UPDATE met 3× in all
three pairs at 2.696× median. Indexed composite range reached 1.925× median
using the same index on both engines, with a backward index-only scan
on C. Sequential range reached 1.696× with a Lisp top-N sort. Absolute
peaks were 166,108 KiB for Lisp and 29,896 KiB for C. The largest
paired RSS growth ratio was 0.378×. Suite v1 was unchanged.

## P01 and P08 literal key analysis

The [simple scan cache](backend/tcop/extended-query.lisp) can also
reuse analysis for a direct equality on a sole plain unique index.
The [analyzer](backend/parser/analyze-query-expressions.lisp) and cache
share the integer width rule. Quoted keys go through SQL input again
with the comparison type and no column length limit. A longer varchar
probe must miss rather than truncate to an existing key. [Wire tests](t/portal-snapshot.py)
check reuse, overflow, invalid UUIDs, multibyte text, NULL and width
changes. Restart the Lisp image for the renamed cache slot.

On CPU 9 two ABBA blocks switched between the scan selector from
`e182f2f9758` and the new selector on one server. Each arm changed
the projection to evict the previous plan and warmed the measured
query before 1,000 checked lookups in a 50,000-row table. Median
paired changes over four pairs per cell follow. CPU fell in 47/48
pairs and allocation fell in all 48.

| Key | Hit CPU | Miss CPU | Hit allocation | Miss allocation |
|---|---:|---:|---:|---:|
| int4 | −19.63% | −20.55% | −44.03% | −44.44% |
| int8 | −21.69% | −23.96% | −43.39% | −43.80% |
| UUID | −18.86% | −21.40% | −43.01% | −43.25% |
| text | −18.18% | −20.44% | −40.61% | −41.37% |
| varchar(127) | −20.71% | −21.93% | −42.34% | −42.83% |
| Multibyte varchar(127) | −16.27% | −18.66% | −37.33% | −37.60% |

Separate P01 batches on fresh tables reduced point-read CPU by 12.81%
and allocation by 40.32%. Mixed serial changed −3.16% and −7.63%,
with three CPU wins in four pairs. The scan control changed −0.69%
and −0.03%. Treat the mixed CPU difference as inconclusive.

The five P08 simple jobs used the v1 commands with 3,000 reads and
three samples per outcome. All ten literal plans used the primary
index. All 30 pairs met 3× CPU, 28 met 2× and all 30 met 2× RSS
growth. Absolute peaks reached 48,880 KiB on C and 328,472 KiB on
Lisp, the latter with 316,680 KiB ready RSS. The comparisons spanned
the extraction of the shared integer width helper. This targeted run
does not update the frozen score.

On the final code the three P01 point-read and three scan pairs all
met 2× CPU with medians of 1.606× and 1.707×. Serial mixed passed
one of three pairs at 3× (3.001× median, 3.282× worst). All nine RSS
growth pairs passed 2×. Absolute peaks reached 19,540 KiB on C and
160,748 KiB on Lisp. The local archive is
`../pg-ha-artifacts/pg-key-analysis.glZdah`.

## P01 mixed transaction message boundaries

[Mixed transactions](t/mixed-reference.py) reuse the P01 mixed_serial
settings and table. Each sample starts fresh C and Lisp servers per mode.
One connection runs 192 transactions over 2,048 rows in the same four
passes over interleaved keys as mixed_serial. The workers field counts
these passes. Serial waits for each command.
Pipeline sends four simple query messages before reading any reply.
Batch sends one message with four statements. Each transaction finishes
before the next starts. Timing includes checking the returned key, command
tags and transaction status. An ordered check of all rows follows timing.
The current report requires `wal_insert_bytes` for both engines. It
reports the median change in the cluster WAL insert position per mode.
Both probes run outside timing. The delta includes record overhead,
page images and any concurrent WAL activity.
After timing, each pair must also pass the
[mixed transaction recovery checks](#p01-mixed-transaction-recovery).
These are supplemental diagnostics outside Suite v1.

```sh
taskset -c 6 python3 -B src/lisp/t/mixed-reference.py \
    --postgres-bin "$PG_C_BINDIR" >mixed.jsonl
python3 -B src/lisp/t/mixed-reference.py --report mixed.jsonl
```

At `ef598f1eba1` the median paired CPU ratios rose as both engines
finished faster. CPU and elapsed times are separate medians in ms for
Lisp / C. CPU covers all Lisp server threads and the C session backend.

| Mode | CPU | Elapsed | CPU median / worst | ≤3× CPU | Lisp allocated bytes | Worst RSS growth | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|---:|---:|
| Serial | 79.53 / 28.39 | 184.36 / 132.16 | 2.801× / 2.914× | 3/3 | 5,734,928 | 0.082× | 160,748 / 19,608 |
| Pipeline | 71.57 / 23.19 | 140.38 / 84.14 | 3.054× / 3.087× | 1/3 | 5,710,432 | 0.081× | 160,980 / 19,520 |
| Batch | 61.32 / 15.79 | 104.05 / 48.44 | 3.983× / 4.282× | 0/3 | 5,690,800 | 0.095× | 161,104 / 19,400 |

All nine pairs passed 2× RSS growth above ready including setup.
None met 2× CPU. Measured Lisp GC CPU was zero throughout.
Batch needs about 14 ms less CPU per sample to meet 3×
at the median C time.
In a separate trace of the batch workload, Lisp issued 1,344 TCP writes,
960 pg_xact reads, 192 WAL fsyncs and 192 control-file renames.
[C flushes at ReadyForQuery](../backend/tcop/dest.c). Lisp preserved
[earlier command delivery](BENCHMARKING-writes.md#p01-simple-query-response-buffering)
for multi-statement messages. Syscall counts alone do not establish how
much CPU batching could save. The [commit stage profile](#p01-commit-stages-and-p01p03-verification)
also puts the whole control-file update below the required saving.
Local raw measurements and trace are in
`../pg-ha-artifacts/pg-transaction-frames.4NpOHP`.

### P01 buffering batched replies

The [simple query handler](backend/tcop/postgres.lisp) now uses its
existing socket buffer for small multi-statement results through
ReadyForQuery. A later blocking statement can delay earlier replies.
COPY input requests, notices and errors still flush. Reload drain
prefixes still deliver their results before waiting for readmission.
The [wire regression](t/command-complete.py) pauses a batch during
commit, checks the complete reply sequence after release and exercises
a COPY handshake after BEGIN.

On CPU 6, eight pairs per case alternated the original executor at
`bc35da8e84e` with a control REPL variant retaining the handler's buffer
binding. Each arm ran on a fresh table on the same server after one
warmup pair. The read control used 192 messages of four indexed reads.
Values are median paired changes.

| Case | CPU | Lower CPU | Elapsed | Allocation |
|---|---:|---:|---:|---:|
| Serial | −0.38% | 4/8 | −1.09% | −0.18% |
| Pipeline | −0.42% | 4/8 | +0.40% | +0.14% |
| Batch | −4.43% | 8/8 | −6.97% | +0.99% |
| Reads | −6.36% | 7/8 | −6.92% | +0.28% |

The compiled change removes the redundant binding. In a separate trace
the session thread made 192 TCP writes, down from 1,344. Its 192 WAL
fsyncs, 192 control-file replacements and 960 pg_xact reads were unchanged.
Another thread performed four WAL fsyncs and control-file replacements.
The [WAL scanner](backend/storage/wal-scan.lisp) uses the persisted
durable boundary to reject damage before it can truncate a tail.

Fresh C comparisons used the same command above. Times are medians
in ms for Lisp / C. The paired experiment above better isolates the
effect of buffering than comparing separate C runs.

| Mode | CPU | Elapsed | CPU median / worst | ≤3× CPU | Lisp allocated bytes | Worst RSS growth | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|---:|---:|
| Serial | 77.61 / 27.50 | 187.09 / 137.60 | 2.786× / 2.877× | 3/3 | 5,737,344 | 0.085× | 160,956 / 19,536 |
| Pipeline | 66.64 / 21.82 | 126.72 / 80.16 | 3.135× / 3.150× | 1/3 | 5,737,312 | 0.083× | 160,384 / 19,344 |
| Batch | 56.14 / 15.93 | 94.20 / 49.12 | 3.463× / 3.570× | 0/3 | 5,690,784 | 0.095× | 160,788 / 19,344 |

Again, 9/9 passed 2× RSS growth, 0/9 passed 2× CPU and GC CPU was zero.
See `../pg-ha-artifacts/pg-mixed-ab.bEh5QD` for the raw measurements,
trace and test logs. Suite v1 remains unchanged.

### P01 reuse of simple mutation analysis

At `9bb53d75a45`, seven instrumented runs of the single-message mixed
workload took 57.76 ms median CPU per 192 transactions. UPDATE accounted
for 19.79 ms and COMMIT for 17.62 ms. UPDATE preparation alone used
2.77 ms and allocated 687,328 bytes. Timers include their children and
instrumentation. The control file update took 4.63 ms.

The [literal matcher](backend/tcop/extended-query.lisp) can now reuse
the analysis of a simple UPDATE or DELETE with one integer equality.
Each connection retains at most one such template. Only the key can
change. UPDATE assignments must be fixed integer expressions. As in
[C plan revalidation](../backend/utils/cache/plancache.c), check the
search path and current dependencies. The executor reopens the table,
rechecks its columns and catalog generation, and builds a fresh predicate.
Each statement still acquires its own relation access and chooses its own
index. The [wire tests](t/portal-snapshot.py) count actual analyses
across literal changes, rollback, changed assignments and key widths.

On CPU 6 the same server alternated the previous DML preparation
function and the guarded path. Each pair used two fresh tables and
checked every reply and both final tables. After one warmup pair per
mode, the median paired changes were as follows.

| Mode | CPU | Lower CPU | Allocation | Elapsed |
|---|---:|---:|---:|---:|
| Serial | −2.62% | 7/8 | −9.73% | −0.37% |
| Pipeline | −2.91% | 8/8 | −9.67% | −0.36% |
| Batch | −5.60% | 7/8 | −10.29% | −4.29% |

After adding an explicit original-value check, fresh C comparisons
gave the following medians in ms for Lisp / C.

| Mode | CPU | Elapsed | CPU median / worst | ≤3× CPU | Lisp allocated bytes | Worst RSS growth | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|---:|---:|
| Serial | 78.13 / 29.08 | 197.39 / 134.20 | 2.610× / 2.979× | 3/3 | 5,143,616 | 0.084× | 160,756 / 19,524 |
| Pipeline | 66.71 / 21.28 | 130.44 / 78.94 | 3.052× / 3.416× | 1/3 | 5,143,520 | 0.094× | 161,128 / 19,532 |
| Batch | 55.70 / 14.76 | 95.07 / 45.15 | 3.773× / 4.166× | 0/3 | 5,133,040 | 0.082× | 160,696 / 19,540 |

Batch CPU rose from 3.463× to 3.773× across separate C comparisons.
C time fell from 15.93 to 14.76 ms while Lisp time fell from 56.14
to 55.70 ms. The 3× CPU count stayed at 4/9, with 0/9 at 2×.
All nine RSS growth pairs met 2× and GC CPU was zero.

The separate P01–P03 controls on CPU 9 passed 30/30 CPU medians
and 85/90 pairs at 3×, down from [87/90](#p01-commit-stages-and-p01p03-verification).
At 2× they passed 10 medians and 27 pairs, up from eight and 25.
Bulk UPDATE and DELETE passed all three pairs each at 3×, with medians
of 2.758× and 2.251×. Serial mixed reached 2.765× median and missed once
at 3.210×. In that pair Lisp used 77.86 ms, its lowest sample, and C
used 24.25 ms. Four P02 samples also missed, one each for plain sort,
plain join, counters sort and rows-only point reads. The last reached
6.285× with 426 ms Lisp CPU including only 4.2 ms of GC. All 90 RSS
growth pairs passed 2×. Absolute peaks reached 165,992 KiB Lisp and
29,824 KiB C.

Four-client CPU passed 9/9 at 3× and 6/9 at 2×. Mixed transactions
reached 2.170× median with 5,168,320 bytes allocated. Absolute peaks
reached 161,480 KiB Lisp and 19,544 KiB for an individual C backend.
Summed C peaks remain unscored.
The DML and joined DML suites passed 215 C comparisons and 40 controlled
concurrency cases, including separate checks for rollback and recovery.
The portal, command completion, statement statistics, TOAST DML and
concurrent VACUUM checks also passed.
The local archive is `../pg-ha-artifacts/pg-mixed-stage.Wz2vRF`.
These supplemental measurements leave Suite v1 unchanged.

### P01 and P03 simple query syntax reuse

Seven instrumented batches at `ee09be85d85` put WAL replacement map
construction at just 0.19 ms in 55.27 ms of CPU per 192 transactions.
A parser experiment reduced cursor lookups but saved less than 1% in
the batch control and had no pipeline benefit. Neither change shipped.

The [simple query parser](backend/parser/gram.lisp) can reuse raw syntax
on one connection for messages up to 256 characters. Sixteen entries
are indexed by length. The grammar records the source offsets of integer
expressions. Only those that survive parsing can change. For example,
[unary minus](../backend/parser/gram.y) folds before type selection,
so changing the magnitude of a folded literal requires a fresh parse.
Each hit requires identical text outside the recorded decimal spans and
the same number of ASCII digits inside each span. The parser copies
the cons tree, shares read-only identifier and operator strings and
rebuilds activity text from the current source. Tracked statements
and reload preparation still use the full parser. A separate differential
check mutated single characters in ten messages. All 9,752 parses agreed
with fresh parsing, including 536 template hits and 7,557 errors checked
for matching SQLSTATE and position.

On CPU 6 each case alternated normal parsing and template reuse on
the same server with fresh tables. One warmup pair preceded eight
measured pairs. Point reads used 768 changing keys per batch. The
composite case repeated the ordered range 192 times. Mixed cases used
the [message diagnostic](#p01-mixed-transaction-message-boundaries).
Changes are median paired differences.

| Case | CPU | Lower CPU | Allocation | Elapsed |
|---|---:|---:|---:|---:|
| Point reads | −15.55% | 8/8 | −20.50% | −6.65% |
| Composite range | −15.56% | 8/8 | −16.70% | −7.61% |
| Serial | −7.27% | 7/8 | −11.15% | −5.20% |
| Pipeline | −6.60% | 8/8 | −4.31% | −4.89% |
| Batch | −7.14% | 8/8 | −14.43% | −5.12% |

Fresh C comparisons gave the following medians in ms for Lisp / C.

| Mode | CPU | Elapsed | CPU median / worst | ≤3× CPU | Lisp allocated bytes | Worst RSS growth | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|---:|---:|
| Serial | 69.38 / 26.84 | 175.65 / 138.70 | 2.528× / 2.903× | 3/3 | 4,602,144 | 0.082× | 160,632 / 19,532 |
| Pipeline | 60.59 / 21.71 | 121.12 / 79.12 | 2.869× / 2.935× | 3/3 | 4,586,960 | 0.093× | 160,660 / 19,660 |
| Batch | 53.25 / 18.51 | 90.66 / 56.16 | 3.576× / 5.182× | 1/3 | 4,478,496 | 0.084× | 161,176 / 19,664 |

The 3× CPU count rose from 4/9 to 7/9. No CPU pair passed 2×.
All nine RSS growth pairs passed 2× and GC CPU was zero, including
the 95.91 ms Lisp sample in the second batch pair.

Five uninstrumented workload controls on CPU 6 passed 15/15 CPU pairs
at 3× and 11/15 at 2×. P01 point reads and serial mixed reached 1.684×
and 2.500× median. P02 plain point reads reached 1.465×. P03 indexed
and sequential composite ranges reached 1.755× and 1.655×. All 15
RSS growth pairs passed 2× with absolute peaks of 166,084 KiB Lisp and
30,064 KiB C. All five frozen P08 simple query jobs use quoted keys
outside the syntax cache. All 30 pairs passed 2× CPU and RSS growth.
Absolute peaks reached 197,320 KiB Lisp and 48,612 KiB C.
The local archive is `../pg-ha-artifacts/pg-wal-retire.NuQcy7`.
Suite v1 remains unchanged.

### P01 and P08 immediate literal reads

The [simple query executor](backend/tcop/extended-query.lisp) can finish
a cached single-column lookup under the statement's active snapshot.
It still matches the complete literal template, registers the readers,
checks the plan and storage identities and takes an index read lease.
Like [C simple queries](../backend/tcop/postgres.c), the lookup runs to
completion before the next statement. No portal needs to retain state
after a singleton hit or miss.

Several physical TIDs can share a unique key across snapshots. When
the direct reader finds them, a transient portal takes over with the
same plan, registered readers, bound key and snapshot. The
[wire test](t/portal-snapshot.py) checks that the direct probe declined,
the old and new snapshots saw their respective values and each lookup
sent exactly one description and completion. Suspended portals still
own their execution state.

On CPU 6, paired runs alternated six SELECT functions from
`25bc1daeb30` loaded through the control REPL with the compiled changes.
The first measurements and C comparisons preceded the final callback
lifetime declarations. The last paired run below includes them.
Each arm had a warmup. The P08 runs used the five simple query workloads
with 50,000 rows, 3,000 reads per sample and three measured pairs per
outcome. The table shows median paired changes for hits / misses.

| Key | CPU | Allocation | Lower CPU |
|---|---:|---:|---:|
| int4 | −11.97% / −17.02% | −25.70% / −25.97% | 6/6 |
| int8 | −12.81% / −12.58% | −24.98% / −25.58% | 6/6 |
| UUID | −13.93% / −9.10% | −24.67% / −25.07% | 4/6 |
| text | −12.99% / −11.30% | −22.38% / −22.85% | 6/6 |
| varchar(127) | −11.66% / −10.61% | −23.73% / −24.15% | 6/6 |

Across 30 pairs, median CPU fell 12.20%, elapsed time 5.01% and
allocation 24.88%. GC CPU totaled 25.00 ms before and 22.44 ms after.
Both arms shared a Lisp process with a peak of 253,196 KiB.

An earlier paired run before the final scope and assertion changes used
fresh 2,048-row tables, 768 point reads, 192 ordered range queries or
192 mixed transactions per sample. Deferring spill setup alone in a
separate prototype saved only 2.78% of point-read allocation.

| Workload | Lower CPU | CPU | Elapsed | Allocation |
|---|---:|---:|---:|---:|
| Point reads | 8/8 | −18.54% | −6.53% | −29.42% |
| Composite range | 7/8 | −1.63% | −1.59% | +0.27% |
| Serial | 4/8 | +1.39% | +1.48% | −6.25% |
| Pipeline | 5/8 | −0.24% | +1.25% | −6.76% |
| Batch | 5/8 | −6.12% | −5.99% | −5.62% |

Mixed transaction CPU was inconsistent. One serial sample used 142.69 ms
on the new path and one batch sample used 104.63 ms on the old path,
both with zero GC CPU. GC CPU over all 40 pairs totaled 14.64 ms before
and 5.50 ms after. The shared peak reached 173,304 KiB.

Fresh comparisons with C used CPU 6. The five frozen simple P08 jobs
passed 30/30 CPU and RSS growth pairs at 3×. At 2×, CPU passed 29/30
and RSS growth passed 24/30. The CPU medians ranged from 1.229× to
1.684×. One text hit reached 2.010×. Five P01–P03 controls passed
15/15 CPU pairs and 12/15 RSS growth pairs at 3×. Mixed transactions
passed 8/9 CPU and 7/9 RSS growth pairs at 3×.

These runs overlapped reload tests on another core that rebuilt the
shared compilation cache. Absolute peaks in KiB for Lisp / C reached
349,928 / 48,736 on P08, 351,176 / 30,004 on P01–P03 and
339,420 / 19,560 on mixed transactions. The pipeline and serial
second samples reached 22.613× and 3.713× RSS growth. All five RSS
growth misses at 3× had already reached their peaks before timing. Isolate reload
tests from benchmark caches. Keep the affected results above.

After reload tests finished, separate warm checks of varchar(127)
simple reads, P01 point reads and P03 sequential composite ranges
passed all 12 CPU and RSS pairs at 2×. The varchar peak fell to
197,692 KiB. Warm mixed results follow, with median times in ms for
Lisp / C.

| Mode | CPU | Elapsed | CPU median / worst | ≤3× CPU | Lisp allocated bytes | Worst RSS growth | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|---:|---:|
| Serial | 72.22 / 31.51 | 178.31 / 140.02 | 2.334× / 2.752× | 3/3 | 4,323,104 | 0.083× | 161,088 / 19,484 |
| Pipeline | 59.32 / 20.13 | 122.60 / 69.72 | 2.959× / 3.142× | 2/3 | 4,347,328 | 0.095× | 160,480 / 19,612 |
| Batch | 48.74 / 16.41 | 83.56 / 49.37 | 2.971× / 3.468× | 2/3 | 4,208,448 | 0.084× | 161,076 / 19,692 |

All nine warm mixed pairs met 2× RSS growth and none met 2× CPU.
Both mixed runs recorded zero GC CPU and 4,771,584 / 44,704 WAL bytes
per sample. Pipeline and batch still have little CPU headroom.

The other 14 frozen P08 point jobs exercise the prepared protocol.
They passed 77/84 CPU pairs at 3×, 12/84 at 2× and 84/84 RSS pairs
at 2×. Absolute peaks reached 205,884 / 51,072 KiB. Three CPU medians
exceeded 3×. Int4 serial misses reached 3.0003× and UUID pipeline hits
and misses reached 3.348× and 3.054×. Int4 serial hits had two unusually
slow C samples at 243.59 and 225.18 ms versus 61.16 ms on the third.
Across the full set of point jobs, 107/114 CPU and 114/114 RSS growth
pairs met 3×. At 2×, CPU passed 41/114 and RSS growth passed 108/114.

The first paired prepared checks found a 1.35% allocation increase
at both depths. Portal installation and the index lease callback now
declare dynamic extent. Neither callback survives its caller. The
final comparison uses the same keys, warmup and three measured pairs
per outcome. The 30 serial pairs had median CPU +0.64% and allocation
−4.87%. The 30 depth-32 pairs had CPU −1.37% and allocation −4.60%.
The shared peak was 255,816 KiB. These controls show a consistent
allocation saving and mixed CPU results.

With the final callback declarations, all 30 simple P08 pairs used
less CPU. Median paired changes were −12.56% CPU, −5.79% elapsed and
−26.03% allocation. GC CPU totaled 24.37 ms before and 22.80 ms after.
The shared peak was 258,032 KiB. The same final comparison for P01
and the composite range control gave the following paired changes.

| Workload | Lower CPU | CPU | Elapsed | Allocation |
|---|---:|---:|---:|---:|
| Point reads | 8/8 | −13.62% | −4.38% | −31.95% |
| Composite range | 5/8 | −2.75% | −2.60% | −1.14% |
| Serial | 4/8 | −0.36% | +1.30% | −8.30% |
| Pipeline | 8/8 | −4.67% | −3.13% | −4.90% |
| Batch | 6/8 | −3.46% | −2.02% | −6.19% |

Across these 40 pairs, GC CPU totaled 12.50 ms before and 5.39 ms
after. The shared peak was 172,816 KiB. Serial mixed CPU remains
inconclusive. Strict compilation, 2,496 Rove tests and 1,177 legacy
tests passed. The wire and portal checks covered snapshot fallback,
command completion, statement statistics and portal lifetime. DML,
index lock contention, physical replay and shutdown also passed.

The local archive is `../pg-ha-artifacts/pg-simple-terminal.7gP9td`.
These targeted runs leave the Suite v1 qualification score unchanged.

### P08 prepared read attribution

At `aa30e8b278a`, five batches of 3,000 depth-32 hits per key on CPU 6
showed the following median timestamp-counter ticks per lookup.
The instrumented scopes overlap and include wrapper overhead.

| Scope | UUID | int4 |
|---|---:|---:|
| All three extended frames | 53,780 | 48,285 |
| Bind | 15,433 | 12,986 |
| Create query owner | 907 | 874 |
| Execute | 20,785 | 18,393 |
| Terminal index probe including output and leases | 18,930 | 16,247 |
| Raw CLOG read | 1,796 | 2,022 |
| Close query owner | 1,055 | 977 |

Each hit read one raw CLOG byte. Inspired by C's
[TransactionLogFetch](../backend/access/transam/transam.c), a disposable
single-client REPL experiment extended the terminal visibility cache
across frames on an unchanged table. The five prepared key types
used three pairs per hit and miss at each depth. CPU fell in 16/30
serial and 19/30 pipeline pairs. Median CPU changes were −0.22% and
−2.31%, elapsed +0.09% and −0.45%. Median allocation changed by
0.03% or less at each depth.
The shared process peaked at 250,260 KiB. Discarded the experiment.
Neither longer cache lifetime nor pooling query owners looks promising
for a large CPU gain. Profiles and samples are in
`../pg-ha-artifacts/pg-bind-profile.2GABZa`.

### P01 heap placement during mixed updates

At `33eb6f05728` the [message diagnostic](t/mixed-reference.py) changes
`grp` while the only index covers `id`. Each mode used a fresh table
on each engine. Serial, pipeline and batch gave identical counts per
192 transactions. All six final table checks passed.

| Per mode | Updates | Changed heap block | Heap-only updates |
|---|---:|---:|---:|
| C | 192 | 12 | 180 |
| Lisp | 192 | 192 | 0 |

After each C run, `pg_stat_force_next_flush()` made the update, new-page
and HOT counters available in `pg_stat_user_tables`. On Lisp, a control
REPL probe after setup recorded every successor link. Old versions
occupied blocks 0–11 and replacements landed on blocks 31–34. All 192
new TIDs matched B-tree insertions in order. Each commit supplied three
page keys to WAL, 576 per mode. These counts establish the extra work.
They do not measure how much CPU a different storage design would save.
Local scripts and logs are in `../pg-ha-artifacts/pg-dec20-combined.0Kiw3r`
as `hot.sh`, `hot.log`, `trace.sh` and `trace.log`.

The [C index fetch](../backend/access/heap/heapam_indexscan.c) considers
[pruning](../backend/access/heap/pruneheap.c) when it pins a new block.
[heap_update](../backend/access/heap/heapam.c) can use HOT when the new
version fits on the original page and no attribute used by a HOT-blocking
index has changed. An unchanged index key alone
cannot justify skipping index maintenance. The indexed root must still
reach the version visible to each snapshot.

Lisp [heapam-insert](backend/access/heap/heap_insert.lisp) takes a page from
the free space map or extends the heap. It leaves reclamation to VACUUM.
[Replacement](backend/executor/exec_subplan_dml.lisp) goes through
[unique insertion](backend/executor/exec_insert.lisp) before linking the
old TID. Page reuse would need to respect the [removal horizon](backend/commands/vacuum.lisp),
including standby feedback, and preserve index reachability through
rollback, pruning and WAL replay.

### P01 same-page replacement trial

At `e71bf05ea82` a control REPL trial reused the bytes of a same-sized
tuple after its deleting transaction committed and aged past the
VACUUM horizon. It preserved the dead slot for index cleanup, assigned
a fresh slot, inserted the successor into the index and cleared
[row-only WAL certification](PHYSICAL-HA.md) for destructive writes.
This tests placement alone. A heap-only update would also avoid the
B-tree insertion.

On CPU 6 each mode had one warmup pair and eight measured pairs in
alternating order on the same Lisp server. Each arm used a fresh table.
The trial reused space for 180 of 192 updates in 22 measured batches
and for 169 and 176 in the other two. Percentages are median paired
changes.

| Mode | CPU | Lower CPU | Elapsed | Allocation |
|---|---:|---:|---:|---:|
| Serial | −0.41% | 4/8 | +1.04% | +1.03% |
| Pipeline | −0.99% | 5/8 | −0.61% | +1.72% |
| Batch | −1.64% | 5/8 | −1.45% | +1.95% |

Across the 24 measured pairs, GC used 8.95 ms on the original path
and 9.93 ms in the trial. The two arms shared a process and its RSS
high-water mark, which reached 171,188 KiB.

All final table checks passed. In each trial warmup, all 2,048 key
lookups returned the expected values before and after VACUUM. A separate
repeatable-read snapshot retained the original rows and prevented reuse
throughout the batch. With 180 reuses, batch WAL fell from 4,771,584
to 3,292,704 bytes in a separate trace. The trial was discarded because
the CPU effect was inconsistent and allocation rose in all three modes.

Fresh C comparisons used the unchanged engine and the WAL probes.
Every sample measured 4,771,584 bytes on Lisp and 44,704 on C.
Times are medians in ms for Lisp / C.

| Mode | CPU | Elapsed | CPU median / worst | ≤3× CPU | Lisp allocated bytes | Worst RSS growth | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|---:|---:|
| Serial | 72.87 / 28.10 | 185.31 / 152.77 | 2.481× / 2.685× | 3/3 | 4,577,904 | 0.082× | 161,068 / 19,420 |
| Pipeline | 63.22 / 20.25 | 129.35 / 71.40 | 3.122× / 3.437× | 0/3 | 4,602,672 | 0.092× | 161,128 / 19,560 |
| Batch | 50.45 / 14.95 | 84.74 / 47.17 | 3.387× / 3.465× | 1/3 | 4,453,072 | 0.096× | 160,996 / 19,440 |

All nine RSS growth pairs met 2× and none met 2× CPU. Measured Lisp
GC CPU was zero. Pipeline fell from 3/3 to 0/3 at 3× across runs on
the same engine code. The local archive is
`../pg-ha-artifacts/pg-placement.W1CKoD`.

### P01 mixed transaction recovery

The [mixed diagnostic](t/mixed-reference.py) checks all 2,048 rows
on both engines before testing recovery on the disposable Lisp server.
Key zero starts each recovery check with group 1. Samples 1 and 2
first check UPDATE RETURNING and interrupt a standalone COMMIT.
After restart they repeat the crash at the same point using the
measured transaction's BEGIN, SELECT, UPDATE and COMMIT messages.
Sample 3 crashes only after the client receives all successful replies.
These probes are outside the timed interval.

| Sample | Stop the Lisp process | Group after standalone restart | Group after measured-mode restart |
|---|---|---:|---:|
| 1 | After page images, before appending COMMIT | 1 | 1 |
| 2 | After durable WAL flush, before applying the commit locally | 2 | 3 |
| 3 | After acknowledgment | — | 2 |

The report checks the order of Query sends (`Q`) and ReadyForQuery
receives (`Z`). Acknowledged transactions require `QZQZQZQZ` for serial,
`QQQQZZZZ` for pipeline and `QZ` for batch. At either pause the final
`Z` must be absent. The harness also checks for socket silence at the
barrier after consuming all preceding replies. In the small batch
the entire reply stays buffered through the pause.

Every crash requires SIGKILL, restart, full table comparison and an
index scan on `items_id` returning the expected version. Each sample
ends with a successful fast shutdown. Earlier archives without wire
traces only establish their original coverage.

On engine `d1c39a74b16`, all 18 measured-mode and 12 standalone
crash checks passed across CPUs 6 and 11. All 18 samples shut down
cleanly after replay. Each timed pair used 192 transactions. The
table gives paired median / worst server CPU ratios and pass counts.

| Mode | CPU 6 | CPU 11 | ≤3× CPU | Median Lisp allocation MB on each core |
|---|---:|---:|---:|---:|
| Serial | 2.341× / 2.669× | 2.563× / 2.687× | 6/6 | 3.47 |
| Pipeline | 2.774× / 2.831× | 2.782× / 3.181× | 5/6 | 3.47 |
| Batch | 2.566× / 3.580× | 3.333× / 3.734× | 3/6 | 3.31 |

CPU passed 14/18 at 3× and 0/18 at 2×. Batch median CPU on CPUs
6 and 11 was 46.49 and 45.85 ms for Lisp versus 17.93 and 14.11 ms
for C. The largest miss cost 8.96 ms above target. WAL volume stayed
at 4,771,584 Lisp bytes and 44,704 C bytes per pair. All 18 RSS
growth pairs passed 2×. Maximum growth was 468 / 5,176 KiB and
absolute peaks were 160,256 / 19,636 KiB for Lisp / C.

The separate serial and bulk UPDATE controls passed 12/12 at 3× CPU
and 2× RSS growth. Their absolute peaks were 160,356 / 19,604 KiB.
No sample recorded Lisp GC CPU. This harness change leaves the engine
and Suite v1 unchanged. The local archive is
`../pg-ha-artifacts/pg-mixed-wire.ZiJDaO`.

#### Original recovery coverage

On engine `2b63abd4395` all nine recovery checks passed. CPU and
elapsed times are medians in ms on CPU 6. Ratios use paired samples.

| Mode | CPU Lisp / C | Elapsed Lisp / C | CPU median / worst | ≤3× CPU | ≤2× CPU | Lisp bytes allocated | Worst RSS growth | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Serial | 72.65 / 30.73 | 186.72 / 147.67 | 2.230× / 2.758× | 3/3 | 1/3 | 4,315,008 | 0.082× | 160,752 / 19,436 |
| Pipeline | 63.29 / 20.70 | 125.55 / 72.53 | 2.893× / 3.137× | 2/3 | 0/3 | 4,315,440 | 0.082× | 160,668 / 19,548 |
| Batch | 49.91 / 16.61 | 88.90 / 50.69 | 3.163× / 3.298× | 1/3 | 0/3 | 4,188,816 | 0.084× | 161,168 / 19,628 |

All nine RSS growth pairs met 2× and no sample recorded Lisp GC CPU.
Median WAL insert deltas in each mode were 4,771,584 Lisp bytes and
44,704 C bytes. Before adding recovery checks the same engine reached
2.624×, 3.022× and 3.042× median CPU. The timing differences show
run variation. The executor and durability code are unchanged.

Seven separate instrumented batches put COMMIT at 20.54 ms of
51.68 ms server CPU. Within WAL commit, admission used 8.05 ms,
flush 5.31 ms and draining through the committed owner 3.38 ms.
Atomic replacement accounted for 4.10 ms of flush. These are inclusive
timers. A second profile measured 0.21 ms for encoding the running
transaction snapshots. As in [C](../backend/access/transam/xlog.c),
the WAL bytes must be durable before acknowledgment. Lisp recovery
also relies on the control file's durable position to distinguish
corruption from an incomplete tail. Retain that protection in any
publication redesign. See `../pg-ha-artifacts/pg-commit-path.sXVe0B`
for the paired data, profiles, syscall trace and test results.

### P01 single-probe updates

Seven instrumented batches on `1f3ee164ffb` put UPDATE at 18.22 ms
of 52.01 ms server CPU. The candidate stream alone used 12.87 ms.
Routing a singleton through the general batch machinery added about
37% allocation. Changing only the initial lookup saved little CPU.

The [executor](backend/executor/exec_subplan_dml.lisp) can reuse one
locked B-tree descent for lookup, uniqueness and successor insertion
when the sole index is a plain unique integer key that stays unchanged.
As in [C index maintenance](../backend/executor/execIndexing.c), an
unchanged key still needs a new index entry for a non-HOT update. The
old TID remains reachable by old snapshots. A second physical match,
even a dead one, sends the statement through ordinary version checks.
The existing heap batch operation claims the row and journals the
change for savepoint rollback. WAL and control file writes are unchanged.

On CPU 6, alternate the original and new candidate streams in one
server, recreating the table and verifying all 2,048 rows after each
192-transaction arm. Exclude one warmup pair per mode. Changes below
are medians of eight paired differences in percent, including GC.

| Mode | CPU before / after (ms) | CPU change | Lower CPU | Allocation change | Elapsed change |
|---|---:|---:|---:|---:|---:|
| Serial | 72.41 / 69.50 | −4.8% | 8/8 | −14.6% | −2.2% |
| Pipeline | 61.52 / 60.85 | −3.0% | 5/8 | −12.1% | +0.5% |
| Batch | 54.85 / 48.05 | −12.7% | 7/8 | −15.0% | −7.7% |

Pipeline elapsed time showed no clear improvement. Its three CPU
losses had zero measured GC CPU on both sides.

Fresh C comparisons on CPU 6 passed all nine recovery probes above.
All RSS growth pairs met 2× and no sample recorded Lisp GC CPU.
Median WAL deltas stayed at 4,771,584 / 44,704 bytes in every mode.

| Mode | CPU Lisp / C (ms) | Elapsed Lisp / C (ms) | CPU median / worst | ≤3× CPU | ≤2× CPU | Lisp bytes allocated | Worst RSS growth | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Serial | 77.49 / 36.81 | 207.64 / 164.85 | 2.226× / 2.257× | 3/3 | 1/3 | 3,719,136 | 0.096× | 160,304 / 19,692 |
| Pipeline | 59.00 / 23.04 | 122.93 / 80.63 | 2.493× / 2.867× | 3/3 | 0/3 | 3,743,408 | 0.079× | 160,596 / 19,692 |
| Batch | 47.43 / 15.39 | 89.79 / 49.66 | 3.012× / 3.363× | 0/3 | 0/3 | 3,615,792 | 0.084× | 160,644 / 19,440 |

Batch still missed 3× in every pair despite the largest paired CPU
reduction. The three modes together passed 6/9, the same count as
before. These diagnostics are separate from Suite v1.

The same eight-pair protocol on four-client mixed transactions
reduced allocation by 13.3%. CPU was lower in 4/8 pairs (median
−1.2%). Bulk UPDATE showed −2.2% CPU (5/8 lower) and +0.4%
allocation. Neither control establishes a CPU improvement.

On CPU 9 the manifest-derived P01–P03 controls passed all result
and plan checks. Single-client CPU passed 90/90 at 3× and 32/90 at
2×, with a 2.932× worst ratio. Four-client CPU passed 9/9 at 2×,
including all three mixed pairs. All 99 RSS growth pairs met 2×.
Absolute peaks in KiB were 166,360 / 29,744 single-client and
161,184 / 71,384 four-client (Lisp / C). Lisp GC consumed 20.51 ms
across the single-client samples and zero in the four-client runs.
See `../pg-ha-artifacts/pg-mixed-exec.AaSEhm` for the measurements,
profiles, scripts and verification logs.

## P01 mixed transactions after bottom-up builds

At `9e7930012ba` three fresh pairs per mode ran on CPU 11 with the
same 2,048 rows and 192 transactions. All nine CPU pairs met 3×
and all nine RSS growth pairs met 2×. Batch had previously missed
three pairs on CPU 6. This refresh measures the combined revision
on a different core and cannot attribute the change to index builds.

| Mode | CPU ms Lisp / C | Median / worst CPU ratio | CPU ≤2× | Allocation bytes | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|
| Serial | 67.64 / 26.97 | 2.549× / 2.556× | 1/3 | 3,719,264 | 160,576 / 19,436 |
| Pipeline | 55.52 / 20.70 | 2.579× / 2.738× | 1/3 | 3,719,344 | 161,208 / 19,360 |
| Batch | 45.49 / 16.09 | 2.832× / 2.888× | 0/3 | 3,592,432 | 160,636 / 19,364 |

No sample recorded GC CPU. The median WAL deltas stayed at 4,771,584
bytes Lisp and 44,704 bytes C in each mode. All nine recovery probes
passed across page append, durable flush and acknowledgment. In a
separate seven-batch profile on CPU 6, median server CPU was 49.04 ms.
COMMIT accounted for 17.96 ms, including 6.63 ms in admission and
4.42 ms in control publication. The local archive is
`../pg-ha-artifacts/pg-mixed-control.Wih8uz`.

## P01 serial transaction breakdown

At `627f555a6b3`, three fresh pairs on CPU 11 ran the standard 192
transactions on 2,048 rows. Whole-batch CPU ratios were 2.891×, 3.227×
and 2.952×. Lisp allocated 6.56–6.59 MB per batch with zero measured GC
CPU. The first Lisp server already had a 374,428 KiB peak before timing
against 230,240 KiB ready RSS. That 28.70× RSS growth miss counts even
though the peak did not move during the batch. The remaining two pairs
were below 0.09×. C peaked at 19,540 KiB.

After each batch, repeat the workload on the same connection and sample
server CPU around each command. Both engines produced identical final
tables. These extra reads of process counters change command spacing.
Use the 576 observations per command per engine for attribution only.

| Command | C median µs | Lisp median µs | Ratio of medians |
|---|---:|---:|---:|
| BEGIN | 16.41 | 36.86 | 2.25× |
| SELECT | 61.74 | 121.45 | 1.97× |
| UPDATE | 65.30 | 179.49 | 2.75× |
| COMMIT | 28.57 | 161.10 | 5.64× |

A separate CPU profile on CPU 9 over 32 batches put 187/760 samples
inside transaction commit, including 164 in backend WAL commit and 49 in
control publication. [C synchronous commit](../backend/access/transam/xact.c)
flushes the commit record before marking the transaction committed.
[Lisp](backend/storage/wal-output.lisp) also publishes the durable end
through [atomic control replacement](backend/storage/wal-control.lisp).
Control publication accounted for 6.4% of sampled CPU. Skipping it
would break the recovery contract. Evaluate the full
WAL admission and publication path together before changing that design.

### P01 transaction boundaries and batched lookups

At `49156527641`, inclusive timers on CPU 9 put 23.16 of 81.57 ms in
COMMIT for 192 serial transactions. Backend WAL commit took 20.38 ms,
including 5.16 ms saving the durable position and 3.55 ms applying pages.
These medians over three batches include instrumentation overhead.
Grouping the same 192 read/update pairs into transactions of 1, 4, 16
and 192 pairs gave median Lisp/C CPU ratios of 2.65×, 2.51×, 2.44×
and 2.20×. Each grouping ran on a fresh table in each of four server
pairs, rotating the order. Grouping changes both visibility and the
number of commands, so it cannot isolate WAL cost.

Keeping all 192 transaction boundaries and sending each transaction as
one Query message exposed a second cost. The parser prepends the text
for activity reporting to each statement in a batch. This extra field
prevented a simple scan from entering the plan cache. After the executor
publishes the text, the [scan selector](backend/tcop/extended-query.lisp)
can use the remaining query for plan matching. The original statement
stays intact. The [wire test](t/portal-snapshot.py) checks actual probe
keys, activity text, visibility of earlier writes, and rollback.

`../pg-ha-artifacts/pg-commit-cost.sXHcr4/ab.log` alternates the old and
new selectors on one Lisp server in ABBA and BAAB order. Each arm uses
a fresh 2,048-row table. Checks cover command tags, selected values
and the complete final mixed table. Changes are median paired ratios.

| Messages per batch | CPU | Allocated bytes | Wall | Faster CPU pairs |
|---|---:|---:|---:|---:|
| 192 mixed transactions, four messages each | −1.06% | −0.56% | −1.18% | 4/8 |
| 192 mixed transactions, one message each | −10.77% | −21.59% | −7.30% | 8/8 |
| 192 messages of four point reads each | −43.52% | −59.45% | −20.66% | 8/8 |

Separate C comparisons used four fresh server pairs per version.
Median CPU ratios for serial, pipelined and single-message transactions
were 3.00×, 3.30× and 4.67× before and 3.18×, 3.58× and 3.87× after.
The first two controls do not carry batch activity text. CPU passes at 3×
were 2/12 before and 0/12 after. The latter run overlapped test builds.
All 24 RSS growth pairs passed 2×, with absolute peaks of 160,900 KiB
Lisp and 22,896 KiB C. These diagnostics leave Suite v1 unchanged.

### WAL volume and transaction compression

On `2da27c69391`, the same 192 transactions advanced the WAL insertion
point by 44,760 bytes on C and 4,771,584 on Lisp. The tables matched.
The ratio of log lengths (107×) overstates the difference in writes.
Tracing the C session backend showed 192 WAL segment writes of 1,613,824 bytes
in total as it rewrote partially filled blocks. The Lisp backend wrote
4,771,584 WAL segment bytes in 384 calls, plus 576 full relation pages
(4,718,592 bytes). These counts measure writes to the OS on tmpfs.

[C WAL assembly](../backend/access/transam/xloginsert.c) normally compares
the page LSN with the redo point to decide whether to include a backup
image. [Lisp transactions](backend/storage/wal-transaction-publication.lisp)
logged full images of modified pages at each commit in this workload.
A separate capture showed just 19
distinct pages among the 576 images, 16 heap and three index. By contrast
the single bulk UPDATE touched 46 distinct pages once each.

An offline size experiment kept the first image of each page, then
encoded a reference LSN, a 128-bit bitmap and changed 64-byte chunks.
Every reconstructed page matched byte for byte. Referencing the first
image projected 2,011,272 bytes, the previous image 540,952 bytes and
the previous image with at most eight consecutive deltas 908,632 bytes.
Bulk UPDATE stayed at 378,212 bytes. These projections omit any extra
framing, base validation and retention costs. They do not establish that
the base survives recovery, checkpoint or WAL recycling.

The existing [LZ4 page codec](backend/storage/wal-page-image.lisp)
needs no base. A disposable Lisp process on CPU 11 enabled it only for
the experimental transaction arm. Two blocks (ABBA then BAAB) used
fresh 2,048-row tables, full GC before timing and a full ordered table
comparison after every batch. Each change below is the median of four
adjacent paired ratios. The control client ran outside CPU timing.

| Workload | Median CPU ms, default → LZ4 | CPU change | Allocation change | WAL change |
|---|---:|---:|---:|---:|
| Serial mixed | 85.70 → 112.16 | +29.8% | +261.6% | −72.0% |
| Bulk UPDATE | 5.20 → 6.24 | +18.8% | +17.5% | −78.8% |

CPU regressed in all eight pairs. Keep transaction compression off.
The [primary writer](backend/storage/wal-page-append.lisp) currently stages
the compressed record for local validation and application too. A
future compact WAL design should retain stamped full images for local
publication and account separately for replay and base retention.
The scripts, captures and results are in
`../pg-ha-artifacts/pg-commit-io.pfOUUO`. No Suite v1 scores changed.

### Retaining raw images for local DELETE publication

At `661e7222709`, test the idea above on all nine DELETE layouts.
Like [PostgreSQL WAL assembly](../backend/access/transam/xloginsert.c#L815),
compress the logged page images and keep the stamped pages available
locally. A disposable Lisp process used the existing LZ4 codec during
DELETE alone. The transaction spool retained the ordinary full images
for validation and home writes. In a separate check, decoding all 181
compressed records across the nine layouts matched the full images,
including page identity, bytes and contributor metadata. This checks
the codec only. No crash recovery claim follows from it.

Use one fresh server per layout, repopulate for each observation and
alternate ABBA then BAAB, with A the default. Check row counts after
each phase and final frozen coverage. Changes are medians of adjacent
paired changes including GC. The last column sums CPU for DELETE and
the following VACUUM before comparing. WAL measures insert position.

| Layouts | DELETE CPU wins | CPU | Allocation | WAL | Combined CPU |
|---|---:|---:|---:|---:|---:|
| Six integer | 2/24 | +26.10% | +22.08% | −59.02% | +8.77% |
| Three varchar | 7/12 | −3.17% | +17.93% | −90.54% | −1.91% |
| All | 9/36 | +20.91% | +22.08% | −61.34% | +2.71% |

Discarded. Even among varchar layouts, bulk heap CPU fell 11.54%
while the smaller single-row heap rose 13.43%. Shared Lisp peak /
growth reached 238,132 / 77,764 KiB. Run `python3 report.py` in
`../pg-ha-artifacts/pg-delete-local.HM5bz9`. Exclude `partial/`, where
all four concurrent group runs lost their connections. The completed
comparison used at most two concurrent servers. No C or Suite v1 change.

### P01 commit stages and P01–P03 verification

On `bceefd2c550` five instrumented batches of 192 serial transactions
on CPU 9 took 88.60 ms median server CPU. WAL commit used 20.56 ms,
including 9.30 ms for admission, 5.99 ms for flush and 3.64 ms for
page publication through the target. Appending page images took only
1.75 ms inside admission. Even eliminating this cost would save about
2% overall. The durable control update took 5.37 ms inside flush.
A second five-batch profile measured 23.88 ms in UPDATE, including
6.44 ms replacing tuples and 2.67 ms finding targets. These inclusive
timers include instrumentation. Both profiles also checked four-client
mixed transactions and the bulk UPDATE against repeat runs on fresh tables.

The separate uninstrumented comparison on CPU 9 checked final tables
against C. Median wall times below include the client. Median GC CPU
was zero in these four cases.

| Workload | Median CPU / C | Wall ms Lisp / C | Lisp allocation per batch |
|---|---:|---:|---:|
| Serial mixed | 2.765× | 211.45 / 145.84 | 5,773,680 B |
| Four-client mixed | 2.395× | 103.06 / 60.69 | 5,867,600 B |
| Bulk UPDATE | 2.765× | 4.84 / 1.99 | 2,696,800 B |
| COPY OUT | 2.639× | 19.71 / 17.59 | 1,178,976 B |

All 30 single-session CPU medians and 87/90 pairs met 3×. Eight
medians and 25 pairs met 2×. The rows-only scan, counters scan and
indexed composite range missed 3× once each. RSS growth passed 90/90
at 2×. Absolute peaks reached 166,128 KiB Lisp and 29,992 KiB C.
The [four-session comparison](#p01-four-session-diagnostics) passed
9/9 CPU pairs at 3× and 6/9 at 2×. Absolute peaks reached 161,304 KiB
Lisp and 19,364 KiB for one C backend. Summed C peaks reached 70,872
KiB and remain unscored.

The timed run used the original COPY completion check. Three additional
fresh server pairs on CPU 11 each verified 2,048 rows and 180,842
payload bytes against C and the fixture. The stricter plan checks
also accepted the archived 30-case and 45-case reports. See
`../pg-ha-artifacts/pg-commit-stages.f42Gr6`. Suite v1 is unchanged.

## P04 paired index diagnostics

The [index comparison](index-reference.csv) covers the expression,
external and concurrent index workloads at `4e784cd3712` on CPU 11.
These 38 phases and the 30 cases above remain outside Suite v1.
The local archive `../pg-ha-artifacts/pg-reference-refresh.ermstj`
holds both raw runs, plans, counters and independent ratio checks.

```sh
taskset -c 11 python3 -B src/lisp/t/index-reference.py \
  --postgres-bin "$PG_C_BINDIR" > index.jsonl
python3 -B src/lisp/t/index-reference.py --report index.jsonl > index.json
```

Each variant starts a fresh server pair per sample. C goes first in
samples 1 and 3. CPU covers the C session backend and all Lisp threads.
RSS growth includes setup and all preceding phases on that server.
The report also gives the increase over each phase's starting peak.
Lisp allocation and GC CPU cover only the timed operation. This runner
leaves automatic GC enabled and omits the Lisp TOAST fetch probe.

Expression cases use 10,000 rows, 20 warmup lookups, 20 measured
lookups and 1,000 inserts. Both engines used sequential scans without
an index. With an index, Lisp used 24 index scans. C used three index
scans at 1% partial coverage and 21 bitmap heap scans elsewhere.
External builds use 1,000 rows. Concurrent creation and drop use
4,000 rows with unique keys or four equal-key groups.

| Limit | CPU medians | All CPU pairs in phase | CPU pairs | RSS growth pairs |
|---|---:|---:|---:|---:|
| 3× | 7/38 | 3/38 | 21/114 | 114/114 |
| 2× | 2/38 | 2/38 | 7/114 | 114/114 |

Absolute peaks reached 170,992 KiB on Lisp and 31,524 KiB on C.
Concurrent creation took 25.45× C CPU for unique keys and 17.46×
for repeated keys, allocating 42.10 and 41.10 MB respectively.
Full expression builds took 18.96–21.06× across coverage levels.
Sequential expression lookups took 15.54–19.07× and allocated about
13.6 MB per 20 queries. Indexed inserts took 6.60–8.33×. Ordinary
external creation and both concurrent drops passed every 3× pair.

### P04 follow-up after posting and scan changes

The same 38 phases at `bcb99636131` ran on CPU 11 with a populated
compilation cache. The [report](t/index-reference.py) now checks the
scan and index names for every lookup sample. Both this run and the
archived comparison above passed with the same plan counts. The checks
preserved the current report byte for byte.

| Limit | CPU medians | All CPU pairs in phase | CPU pairs | RSS growth pairs |
|---|---:|---:|---:|---:|
| 3× | 37/38 | 34/38 | 109/114 | 114/114 |
| 2× | 5/38 | 4/38 | 21/114 | 114/114 |

The full expression index with a 10% bucket filter had the only CPU
median over 3×. Its 20 lookups took 3.429×, 3.216× and 2.498× C with
367,440 median Lisp bytes allocated and no measured GC CPU. The 1%,
90% and 100% filters on the same full index had medians of 2.277×,
2.775× and 2.265×. The other single misses were the 90% full lookup
and the 1% partial lookup and insert. Concurrent creation with four
equal key groups reached 1.952× median. All build, create and drop
pairs met 3×. Absolute peaks reached 171,908 KiB on Lisp and 31,540
KiB on C. The local archive `../pg-ha-artifacts/pg-index-check.3CZr9F`
includes all 228 records and the independent ratio check.

## P04 unary integer predicates

The [scan executor](backend/executor/exec_scan_scalar.lisp) can reject a
visible tuple before decoding the full row when the leftmost predicate
compares a unary integer call with a constant. It resolves a strict,
immutable native descriptor once and calls its evaluator on the column
value. This preserves range errors such as PostgreSQL's
[int4abs overflow](../backend/utils/adt/int.c). Surviving rows, NULLs
and unsupported layouts still run the original expression. Stored
routines and instrumented scans keep their existing paths.

On CPU 9, three blocks alternated disabled, enabled, enabled, disabled
in the same server. Each batch issued 20 lookups over 10,000 rows.
Percentages are medians of six individual paired changes. All 18 unary
pairs used less CPU and allocated less. Direct integer equality served
as a control.

| Leading expression | CPU ms disabled → enabled | CPU change | Allocation change |
|---|---:|---:|---:|
| int4 abs | 78.04 → 11.31 | −85.56% | −93.75% |
| int2abs | 72.27 → 12.43 | −82.93% | −93.80% |
| int8not | 69.98 → 9.83 | −85.89% | −93.55% |
| int4 column | 9.41 → 9.39 | −0.36% | −1.13% |

Fresh P04 sequential lookup pairs on CPU 11 passed 12/12 at 3× CPU.
Median ratios for 1%, 10%, 90% and 100% were 2.78×, 2.66×, 2.33×
and 2.32×. The following inserts still passed only 2/12 with medians
of 3.05–3.34×. RSS growth passed 24/24 at 2×. Absolute peaks reached
160,876 KiB on Lisp and 19,820 KiB on C.

The P02 rows-only scan and both P03 composite controls passed 7/9 CPU
pairs at 3× and all nine RSS growth pairs at 2×. The rows-only scan
and indexed composite each missed once, with medians of 2.79× each.
Control peaks reached 164,572 KiB on Lisp and 29,752 KiB on C.
All 117 SQL comparisons matched C across three widths, including
reversed operands, NULLs, overflow, short-circuiting and deleted rows.

## P04 batched index construction

The [build scan](backend/executor/exec_index_build_scan.lisp) now uses the
[B-tree batch writer](backend/access/btree/btbatch.lisp) for up to 256
physical keys at a time. Estimated entry bytes are limited to eight
pages or work_mem, whichever is smaller. Like PostgreSQL's
[bulk loader](../backend/access/nbtree/nbtsort.c), it can append
increasing keys to a leaf together. This path preserves heap order
and evaluates each expression once. Existing private builds keep
their sorted loader.

The table gate excludes competing writers during ordinary creation.
Concurrent creation finishes the initial scan before publishing
readiness. During that scan a strictly increasing prefix above the
old right edge proves uniqueness. At the first unsupported or
out-of-order key the writer flushes pending entries and resumes
visibility checks for the rest of the unique build. The separate
validation scan is unchanged.

On CPU 9 the same server alternated parent functions from `aa16da89bdb`,
new, new, parent for three blocks. Changes are medians of individual
paired percentages. The expression cases used 10,000 rows and concurrent
cases used 4,000. Each row below won all six CPU and allocation pairs.

| Build | CPU ms before → after | CPU change | Allocated MB before → after | Allocation change |
|---|---:|---:|---:|---:|
| Full expression | 36.04 → 8.28 | −76.91% | 7.06 → 5.29 | −24.99% |
| 10% partial expression | 8.21 → 5.41 | −34.13% | 2.46 → 2.28 | −7.57% |
| Concurrent unique | 29.23 → 5.87 | −80.19% | 42.36 → 3.69 | −91.29% |
| Concurrent four groups | 22.10 → 12.28 | −44.18% | 41.28 → 5.15 | −87.51% |

Descending unique keys initially cost 3.42% more CPU with three wins
in six pairs. A longer control measured +0.38% with eight wins in 16
pairs. Shuffled nonunique keys saved 29.97% CPU and 12.44% allocation
in the longer run, winning all 16 pairs on both metrics.

The complete P04 rerun at `5f7c2f9c6b0` on CPU 11 passed
35/114 CPU pairs and 7/38 whole phases at 3×, with 10/38 passing medians.
At 2× CPU, six pairs and two phases passed. All 114 RSS growth pairs
passed 2×. Absolute peaks reached 170,812 KiB on Lisp and 31,528 KiB
on C. The local archive is `../pg-ha-artifacts/pg-index-build.w0U5V6`.

Full expression builds still took 4.53–4.87× C CPU on median and
partial builds took 4.91–5.21×. Concurrent unique creation fell to
4.28× and four-group creation to 7.68×. Indexed inserts missed all
24 pairs at 6.37–8.20× on median. Sequential lookups passed 11/12
with one 3.057× observation and all four medians below 2.70×.

## P04 indexed writes

The [batch writer](backend/executor/exec_insert.lisp) now accepts
integer predicates that already qualify for DML batching and the
same strict, immutable native integer calls as the scan prefilter.
Following [ExecInsertIndexTuples](../backend/executor/execIndexing.c),
the predicate runs before the key expression. Excluded rows occupy
empty positions through uniqueness checking so UPDATE still compares
each key with the correct old TID. Each partial index then packs its
keys, leaf hints and new TIDs together in input order. An arithmetic
error during preparation returns the chunk to scalar execution so an
earlier uniqueness conflict can still take precedence.

On CPU 9 one server alternated parent, new, new, parent for three
blocks using `5f7c2f9c6b0` for the parent admission and writer functions.
Each arm seeded 500 rows in a fresh table before timing six inserts
of 500 rows each. Changes are medians of individual paired percentages.
All 42 expression pairs used less CPU and allocated less.

| Index | CPU ms before → after | CPU change | Allocation change |
|---|---:|---:|---:|
| Full int4 abs | 35.19 → 10.89 | −68.47% | −30.34% |
| Partial 1% | 24.45 → 10.42 | −59.75% | −30.67% |
| Partial 10% | 26.14 → 9.94 | −61.51% | −30.68% |
| Partial 90% | 32.69 → 11.87 | −63.35% | −29.84% |
| Partial 100% | 35.27 → 11.99 | −65.86% | −29.56% |
| Unique int2abs at 50% | 30.84 → 12.03 | −61.09% | −32.84% |
| Unique int8not | 33.74 → 11.82 | −65.32% | −34.01% |
| Plain unique control | 11.65 → 11.61 | +1.60% | +0.26% |

A longer plain unique control timed 12,000 rows per arm across 16
pairs. CPU changed −0.82% and allocation −0.03%, with nine wins each.

The 38-phase P04 comparison at `dff89be56a7` on CPU 11
passed 54/114 CPU pairs and 14/38 whole phases at 3×, with 18 passing
medians. At 2× six CPU pairs and two phases passed. All 114 RSS growth
pairs passed 2×. Absolute peaks reached 170,848 KiB on Lisp and 31,452
KiB on C. The local archive is `../pg-ha-artifacts/pg-index-inserts.F6BnWb`.

Indexed inserts moved from 0/24 to 20/24 at 3× CPU. Partial indexes
at 1% and 10% each missed twice with medians of 3.545× and 3.074×.
Unindexed inserts passed only 1/12 at 3.09–3.31× on median. All 12
sequential lookup pairs passed. A separate trace of the differential
test observed 1,200 literal rows, 100 generated rows and 600 updates
in successful batches. All three error cases declined publication.
Probes using both partial indexes matched C before and after restart.

## P04 concurrent index scans

The [concurrent builder](backend/executor/exec_index_build.lisp) stops
decoding after the last column used by the index key or its predicate.
Like PostgreSQL's [validation scan](../backend/access/heap/heapam_handler.c),
it checks for possible missing entries before evaluating expressions.
Lisp already uses visibility at the build snapshot to exclude versions
covered by the first scan. That test now reads the tuple header before
decoding attributes. The scan caches terminal transaction states and
still checks snapshot membership and command IDs for each version.

On CPU 9 four blocks alternated parent functions from `dff89be56a7`,
new, new, parent. Each arm created an index concurrently on 4,000 rows.
Percentages are medians of eight paired changes per case. All 48 pairs
allocated less and 43 used less CPU. The last-column case still has to
decode all attributes during the first scan.

| Input | CPU ms before → after | CPU change | Allocation change |
|---|---:|---:|---:|
| Unique bigint, 96-byte text | 6.29 → 3.71 | −39.06% | −38.84% |
| Four key groups, 96-byte text | 12.97 → 10.43 | −20.18% | −29.41% |
| Bigint with trailing integers | 5.46 → 3.49 | −36.21% | −18.38% |
| Bigint with 500-byte text | 7.24 → 4.02 | −44.94% | −65.52% |
| Partial expression at 10% | 8.94 → 6.12 | −34.33% | −41.16% |
| Last column, 100 key groups | 17.26 → 14.37 | −12.29% | −19.18% |

Fresh P04 concurrent and external checks on CPU 11 passed 15/18 CPU
pairs at 3× and 18/18 RSS growth pairs at 2×. Concurrent unique creation
took 2.50× C CPU on median and concurrent external creation took 2.39×.
The four-group build missed all three pairs at 6.02–6.32×. Absolute
peaks were 171,008 KiB on Lisp and 31,612 KiB on C. These six phases
are a targeted check within the 38-phase diagnostic.

Tracing the two integer-key fixtures showed 4,000 prefix decodes each,
down from 8,000 full decodes. The four-group build still called the
individual B-tree inserter 2,469 times against 36 for unique keys.
The local archive is `../pg-ha-artifacts/pg-index-postings.uVOcIW`.

## P04 duplicate posting builds

The [B-tree builder](backend/access/btree/btbuild.lisp) groups equal keys
into posting lists as in PostgreSQL's [sorted build](../backend/access/nbtree/nbtsort.c).
Lisp sorts only within a bounded nonunique batch when both samples
show repeats and the remaining memory budget permits it. Packing must
halve the item count. The writer checks both ends of each posting against
the same leaf gap and falls back to individual inserts on overlap or
insufficient room. Unique checks retain their original order.

On CPU 9 four blocks alternated the batch writer from `de1c2a86342`,
new, new, parent on 4,000 rows. All 40 dense duplicate pairs used less
CPU and allocated less. Times are medians per arm and percentages are
medians of paired changes. Builds were concurrent unless marked ordinary.

| Bigint keys | CPU ms before → after | CPU change | Allocation change |
|---|---:|---:|---:|
| One group | 9.71 → 4.79 | −50.47% | −18.53% |
| Four interleaved groups | 10.44 → 4.41 | −57.80% | −20.30% |
| Eight interleaved groups | 10.94 → 4.15 | −62.53% | −18.68% |
| Forty clusters of 100 | 9.82 → 4.07 | −58.82% | −19.99% |
| Four interleaved groups, ordinary | 10.21 → 4.28 | −57.83% | −17.34% |

A first draft sampled only the leading key. Three equal keys followed
by increasing keys in each batch raised CPU by 180% over 16 pairs.
The final version measured +4.09% on that control and +3.93% on
500-byte trailing text in the first eight pairs. A further 16 pairs
each measured +0.27% and −1.84% respectively. Shuffled and descending
keys measured +0.81% and +0.61% initially, then −0.89% and −1.01%.

The four-group integer fixture took 464 individual insertions, down
from 2,469. Unique keys stayed at 36. On CPU 11 the six concurrent
and external P04 phases passed 17/18 CPU pairs at 3× and 18/18 RSS
growth pairs at 2×. Four-group creation went from 6.22× median CPU
to 2.83×. The three pairs were 3.95×, 2.83× and 2.62×. The miss had
no recorded GC CPU. Absolute peaks across the six phases were 170,844
KiB on Lisp and 31,524 KiB on C. This targeted diagnostic leaves
Suite v1 unchanged. The local archive is
`../pg-ha-artifacts/pg-index-pack.CTL6ZS`.

## P04 fixed-width index builds

PostgreSQL's [heap build scan](../backend/access/heap/heapam_handler.c)
checks tuple retention and the partial predicate before forming index
values. The [Lisp builder](backend/executor/exec_index_build_scan.lisp) can now
read a plain field or apply a strict immutable native integer function
directly to a fixed-width field. A partial index can use this reader for
a single integer column comparison against a constant. The reader accepts
committed or own inserts with no xmax and no invalid xmin bit. Other
versions, NULL-bearing rows and unsupported layouts use the general path.
Unique expression builds keep their visibility checks.

In a 10,000-row trace, both full and 10% partial builds avoided 10,000
tuple deformations each. General expression calls fell from 20,000 and
32,000 respectively to zero. On CPU 9 four blocks alternated the parent
build function from `2e6d4137f4e`, new, new, parent. The table gives
median CPU per arm and median paired changes over eight pairs per case.

| Keys and predicate | CPU ms before → after | CPU change | Allocation change |
|---|---:|---:|---:|
| Full int4 ABS | 7.84 → 4.48 | −41.52% | −38.83% |
| Full int8 ABS | 8.44 → 5.08 | −39.93% | −31.75% |
| Int2 ABS, reversed comparison at 50% | 7.41 → 2.95 | −59.92% | −51.29% |
| Int4 ABS, 10% | 5.09 → 1.55 | −69.93% | −76.49% |
| Int4 ABS, 1% | 4.30 → 1.28 | −70.65% | −85.04% |
| Descending plain int4, 50% | 17.61 → 12.99 | −26.35% | −36.82% |
| Int4 ABS, one third NULL | 26.72 → 24.43 | −10.82% | −16.86% |

The compound predicate, trailing text and unique controls changed CPU
by +0.98%, +3.33% and −0.16%. Another 24 pairs each on trailing text
and unique builds measured −1.24% and −0.03%. The differential test
checks int4 overflow, savepoint rollback and index probes across restart.
An independent bigint partial ABS probe used sequential scans with
both a plain integer literal and an explicit bigint cast on both
versions. Its build improved but the planner issue remains open.

The 38-phase P04 comparison at `a4dba7bbe70` on CPU 11
passed 84/114 CPU pairs and 22/38 whole phases at 3×, with 29 passing
medians. At 2× 11 CPU pairs and three phases passed. All 114 RSS
growth pairs passed 2×. Absolute peaks reached 170,964 KiB on Lisp
and 31,588 KiB on C. The previous report predates both concurrent
build changes. This diagnostic is separate from frozen Suite v1.

Full and partial expression builds moved from 0/24 to 23/24 at 3× CPU.
All eight medians passed at 1.51–2.78×. One 90% partial build took
3.41×. Unindexed inserts passed 4/12 and sparse indexed inserts
at 1% and 10% missed all six. Full and partial indexed lookups passed
11/24. The local archive is `../pg-ha-artifacts/pg-index-exprs.7HmBhW`.

## P04 signed VALUES parsing

The [VALUES parser](backend/parser/gram.lisp) can read signed integer
and numeric literals directly when a comma or closing parenthesis
follows. As in [PostgreSQL doNegate](../backend/parser/gram.y), minus
folds before type selection. The general parser and the shortcut share
this rule. Casts, operators and subscripts keep their usual precedence.
Bare NULL, boolean and DEFAULT items also use the primary parser.

Tracing 500 rows of three integers with 499 negative keys showed 499
calls to the general expression parser and 998 to the unary parser
before this change and zero to both afterwards. Both runs still
analyzed and prepared all 500 rows. On CPU 9 four blocks alternated
the two parent parser functions from `a4dba7bbe70`, new, new, parent.
Each case started with 10,000 rows. Each trial appended two 500-row
statements. Times are medians per arm and percentages are medians
of eight paired changes per case.

| Middle column | CPU ms before → after | CPU change | Allocation change |
|---|---:|---:|---:|
| Unindexed int4 | 3.15 → 2.89 | −7.75% | −2.56% |
| Partial ABS at 1% | 3.45 → 3.20 | −5.93% | −1.98% |
| Partial ABS at 10% | 3.54 → 3.23 | −11.29% | −2.49% |
| Full ABS | 3.76 → 3.49 | −6.99% | −2.46% |
| Int2 | 3.36 → 2.99 | −10.04% | −2.31% |
| Int8 | 3.28 → 2.92 | −10.85% | −2.85% |
| Numeric | 3.84 → 3.48 | −6.75% | −1.88% |
| Boolean with NULLs | 3.32 → 2.89 | −14.93% | −2.89% |
| Positive control | 2.75 → 2.79 | +1.12% | +0.82% |
| Explicit cast control | 3.97 → 3.92 | −1.84% | −0.05% |

The 38-phase P04 comparison at `c7f586cedca` on CPU 11
passed 96/114 CPU pairs and 25/38 whole phases at 3×, with 34 passing
medians. At 2× 13 pairs and two phases passed. All 114 RSS growth
pairs passed 2×. Absolute peaks reached 171,092 KiB on Lisp and 31,612
KiB on C. The local archive is `../pg-ha-artifacts/pg-insert-path.AdxUyb`.

Unindexed inserts moved from 4/12 to 8/12 CPU pairs at 3×. Sparse
partial inserts moved from 0/6 to 3/6. Full and dense partial inserts
retained all 18 passes. The four remaining median misses were unindexed
and partial inserts at 1%, partial lookup at 1% and full lookup at 90%.
Changes in lookup and build counts cannot be attributed to VALUES
parsing. This diagnostic leaves the frozen Suite v1 score unchanged.

## P04 integer expression index plans

The [planner](backend/executor/exec_index_paths.lisp) can match expression
keys to equalities across signed integer widths. PostgreSQL's
[index clause matcher](../backend/optimizer/path/indxpath.c) tests operator
family membership and [integer_ops](../include/catalog/pg_amop.dat)
includes cross-width equalities. Lisp checks representability before
encoding the probe. A parameter's full range must fit the key. An
explicit integer cast must also accept the literal without overflow.
The partial predicate still requires independent proof.

On CPU 9 four blocks alternated the equality matcher from `c7f586cedca`,
new, new, parent. Each arm checked 100 ABS lookups over 4,000 rows.
The first three cases switched from sequential scans to index scans.
All 24 pairs used less CPU and allocated less. Times are medians per arm
and changes are medians of eight paired differences per case.

| Probe | CPU ms before → after | CPU change | Allocation change |
|---|---:|---:|---:|
| Bigint, integer literal | 80.75 → 15.58 | −80.21% | −82.72% |
| Smallint, reversed equality | 78.07 → 15.33 | −80.49% | −82.71% |
| Bigint, explicit bigint cast | 80.89 → 15.31 | −81.24% | −82.57% |
| Int4 partial control | 14.85 → 15.12 | +1.13% | −0.01% |
| Int4 full control | 15.01 → 15.11 | +1.67% | −0.78% |

A separate CPU 11 diagnostic used three fresh server pairs and 200
queries per measurement. Both engines used the partial index for all
three widths with a plain literal and a reversed bigint cast. Median
CPU still ranged from 3.35× to 3.73× C. Only 5/18 CPU pairs passed 3×.
All 18 RSS growth pairs passed 2×. Absolute peaks reached 161,232 KiB
on Lisp and 22,608 KiB on C. The local archive is
`../pg-ha-artifacts/pg-index-plan.CzVL3X`. These probes are separate
from both the 38-phase P04 diagnostic and frozen Suite v1.

## P04 expression plan reuse

The [simple-query cache](backend/tcop/extended-query.lisp) can reuse
a scan on a sole native unary integer expression index. The expression
equality has value-independent selectivity. An unchanged integer filter
must independently imply any partial predicate. Fresh analysis resolves
the key and projection, and each portal owns its new probe parameter
and snapshot. The usual reader registration and catalog generation
checks still apply, following [PostgreSQL plan revalidation](../backend/utils/cache/plancache.c).
The cache retains only a plan admitted with the selected index.

Tracing 20 distinct bigint lookups showed 20 analyses and one physical
plan instead of 20 plans. On CPU 9 four blocks alternated the parent
preparation functions from `7c3c2508dee`, new, new, parent. Each arm
checked 100 different keys on 4,000 rows. Times are medians per arm and
percentages are medians of eight paired changes. Expression probes used
less CPU in 47/48 pairs and allocated less in all 48.

| ABS probe | CPU ms before → after | CPU change | Allocation change |
|---|---:|---:|---:|
| Bigint, partial | 16.29 → 12.56 | −19.38% | −20.18% |
| Smallint, reversed equality | 16.08 → 14.25 | −14.66% | −20.59% |
| Int4, partial inequality | 16.42 → 14.06 | −14.00% | −19.78% |
| Bigint, cast | 17.17 → 14.27 | −14.84% | −21.80% |
| Int4, partial equality | 15.79 → 13.74 | −12.73% | −21.16% |
| Int4, full | 16.53 → 13.79 | −14.42% | −20.40% |

The sequential control changed −0.98% and the plain unique control
+5.00%. Another eight pairs measured −1.88% and +0.29% respectively.
With 500 queries per arm across 24 pairs, plain unique CPU changed
+1.12% with 11 wins and unchanged median paired allocation.

The separate six-case integer diagnostic on CPU 11 passed 18/18 CPU
pairs at 3×, up from 5/18. Median ratios ranged from 2.01× to 2.48×.
All 18 RSS growth pairs passed 2×. Absolute peaks reached 161,720 KiB
on Lisp and 22,856 KiB on C.

The 38-phase P04 comparison at `6a0e3003af7` passed
99/114 CPU pairs and 27/38 phases at 3×, with 34 passing medians.
At 2× 17 CPU pairs and four phases passed. Indexed expression lookups
passed 17/24 pairs, up from 15/24. Full lookup at 10% and partial lookup
at 90% still missed on median, as did unindexed insertion at 90% and
partial insertion at 1%. All 114 RSS growth pairs passed 2×.
Absolute peaks were 170,696 KiB on Lisp and 31,548 KiB on C.
Both diagnostics are separate from Suite v1. The local archive is
`../pg-ha-artifacts/pg-index-probes.aDYivV`.

## P04 expression lookup analysis

The [simple scan cache](backend/tcop/extended-query.lisp) can reuse
analysis for a previously admitted native integer expression index.
The complete parsed tree must match except for one int4 literal.
Check the explicit cast and key widths, effective search path, catalog
generation, planner, table and column identity. As with PostgreSQL's
[cached queries](../backend/utils/cache/plancache.c), reopen the source
and revalidate during reader registration. Each execution owns its
parameter and snapshot. [Wire tests](t/portal-snapshot.py) cover changed
filters and targets, overflow, index removal and a competing SQL
function that shadows the native call. Restart the Lisp image for the
new scan cache slot.

On CPU 9 one server alternated the preparation function from
`6618f715d9e` with the new function in four ABBA blocks. An initial run
showed that a cache entry created by the old arm could survive the
switch and prevent the new arm from exercising the template. The
comparison below changed the projection and warmed the measured query
before every arm. Each arm checked 100 different keys on 4,000 rows.
All 48 expression pairs used less CPU and allocated less. The table
shows median paired changes over eight pairs per query.

| Lookup | CPU | Allocation |
|---|---:|---:|
| Partial bigint | −24.09% | −36.10% |
| Reversed smallint | −24.21% | −35.08% |
| Partial int4 inequality | −21.71% | −36.92% |
| Explicit bigint cast | −23.84% | −35.20% |
| Partial int4 equality | −22.99% | −35.99% |
| Full int4 | −22.25% | −35.56% |
| Plain unique control | +0.53% | −0.07% |
| Sequential control | +0.16% | −0.11% |

Compared with [the run at `bcb99636131`](#p04-follow-up-after-posting-and-scan-changes),
the [38-phase comparison](t/index-reference.py) on CPU 11 improved
indexed expression lookups from 20/24 to 24/24 CPU pairs at 3× and
from 4/24 to 17/24 at 2×. The full index with a 10% bucket filter
fell from 3.216× to 1.748× median. All 72 plans passed validation.

| Limit | CPU medians | All CPU pairs in phase | CPU pairs | RSS growth pairs |
|---|---:|---:|---:|---:|
| 3× | 37/38 | 37/38 | 112/114 | 114/114 |
| 2× | 11/38 | 8/38 | 34/114 | 114/114 |

Both misses were unindexed inserts at 90% (3.154× median, 3.565×
worst). INSERT does not use this SELECT cache. Absolute peaks reached
31,576 KiB on C and 263,164 KiB on Lisp. The latter was the first
server after compilation with 262,636 KiB ready RSS. Test builds used
separate caches and CPUs. Measurements precede the defensive rejection
of shared literal nodes. Scripts and results are in
`../pg-ha-artifacts/pg-expr-analyze.bQmETu`.

## P04 scanning integer lists

On `a5bf23fe20e`, scanning 16,000 plain rows took 12.98 ms of
40.09 ms server CPU. Parsing INSERT took another 6.20 ms. Accumulating
digits inside the general numeric scanner and reducing operator copies
saved just 0.11–0.80% CPU on sparse writes. That experiment was dropped.

The [lexer](backend/parser/scan-core.lisp) now consumes runs of simple
integers and punctuation together. It emits individual tokens with
source offsets and separate signs, as in [scan.l](../backend/parser/scan.l).
The general scanner resumes at the original sign or digit for unknown
boundaries, nondecimal forms and overflow. A generated test compares
the entire token stream with the general path on adjustable strings.

`../pg-ha-artifacts/pg-values.PQkw3q/runab.log` repeats the ten
[literal batch cases](#p04-literal-heap-batches) on CPU 9 with the
parent and candidate scanners alternating in four ABBA blocks. Each
sample appends two 500-row statements. Server CPU fell in 74/80 pairs.
The table gives median paired changes.

| Middle column or index | CPU | Allocation | Wall |
|---|---:|---:|---:|
| Plain int4 | −19.79% | −3.01% | −15.21% |
| Partial ABS 1% | −20.86% | −2.59% | −17.08% |
| Partial ABS 10% | −22.77% | −1.93% | −18.50% |
| Full ABS | −21.26% | −2.24% | −18.21% |
| Int2 | −18.81% | −2.82% | −13.26% |
| Int8 | −24.18% | −3.39% | −18.58% |
| Numeric | −14.77% | +0.89% | −11.03% |
| Boolean with NULLs | −13.09% | +0.42% | −8.67% |
| ASCII varchar(127) | −12.62% | −0.20% | −8.96% |
| Multibyte varchar with NULLs | −8.32% | +0.28% | −6.35% |

On CPU 11 all 38 P04 CPU medians met 3×, up from 37 in the
[previous comparison](#p04-expression-lookup-analysis). The unindexed
90% case fell from 3.154× to 2.237×. INSERT passed 35/36 pairs at 3×
and 19/36 at 2×, previously 34 and 4. No timed INSERT recorded GC.
All 72 lookup plans checked out. Overall CPU passes fell from 112/114
to 110/114 at 3× and rose from 34 to 49 at 2×. One sparse INSERT and
three builds missed once each. The builds contain no integer lists.

RSS growth passed 111/114 at 2× and 3×. Absolute peaks reached
331,748 KiB Lisp and 31,476 KiB C. All three misses came from the
second partial 90% server, which had already reached that Lisp peak
before the timed build. The compiler cache was rebuilt during the run.
A separate warm check of this case passed 9/9 at 3× CPU and 2× RSS,
with peaks of 161,828 and 20,980 KiB. It leaves the original counts
intact. These diagnostics are outside Suite v1.

### Which P04 samples crossed 3×

Matching case, phase and sample across the two 114-pair reports gives
four losses and two gains. None of the six timed Lisp samples recorded
GC in either run. The reports used different servers and revisions.
The last column isolates the scanner on one server at `5d6af01192c`.

| Phase | Sample | Earlier CPU / C | Later CPU / C | Paired scanner CPU change |
|---|---:|---:|---:|---:|
| Full ABS 1% build | 1 | 2.614× | 3.270× | +0.30% |
| Partial ABS 1% insert | 2 | 2.956× | 3.156× | −21.53% |
| Partial ABS 100% build | 3 | 2.609× | 3.443× | +0.08% |
| Ordinary external build | 3 | 2.241× | 3.105× | +0.34% |
| Unindexed 90% insert | 1, 2 | 3.154×, 3.565× | 2.017×, 2.237× | −24.65% |

On CPU 9 eight adjacent pairs per case alternated the scanner from
`a5bf23fe20e` and the current scanner in ABBA and BAAB blocks. Each
arm prepared a fresh table. The new scanner used less CPU in 11/24
pairs across the three builds. Keep watching the partial 100% and external
builds, whose historical medians rose to 2.831× and 2.765×.
The partial 1% build control stayed within 0.25% on median CPU but
allocated 17.10% more with setup included in the scanner switch.

The same comparison showed +7.87% allocated bytes on P01 serial mixed
and +3.69% CPU on bulk UPDATE. With identical setup, a full GC before
timing and only the timed scanner switched, serial allocation was flat
and CPU changed −0.74%. Bulk UPDATE split 4/8 with +1.61% median CPU.
Both checks compared the complete ordered tables after every arm.
See `../pg-ha-artifacts/pg-scanner-controls.vTg5Br` for raw observations
and scripts. No qualification counts changed.

## P04 literal heap batches

Literal VALUES and INSERT SELECT now share the heap batch writer.
The heap copies each tuple before the next batch reuses its slot.
Foreign key checks retain private payloads and tuple IDs. Plain heap
inserts skip unused IDs. The wire test forces scalar fallback at
`id = 81` and checks all 160 values and the command count with and without
an index.

On CPU 9, four ABBA blocks per case switched between `6a0e3003af7`
and the new executor in one backend. Each sample appended two 500-row
statements after an initial 10,000 rows. The new path used less CPU
in 56/80 pairs and allocated less in 74/80. Changes below are medians
of paired differences relative to each old sample.

| Case | CPU | Allocated bytes |
|---|---:|---:|
| Plain int4 | −5.88% | −5.75% |
| Partial 1% | −2.06% | −2.25% |
| Partial 10% | −2.48% | −1.36% |
| Full expression index | −8.11% | −2.11% |
| int2 | −4.49% | −6.17% |
| int8 | −5.12% | −6.41% |
| numeric | −2.03% | −5.64% |
| boolean with NULLs | −4.32% | −5.07% |
| ASCII varchar(127) | +0.32% | −14.90% |
| Multibyte varchar with NULLs | −1.28% | −9.60% |

Another 16 pairs each for the two sparse cases, numeric, ASCII and mixed
text reduced median allocations in all five. ASCII CPU rose 4.84% there.
In isolation it fell 0.31% with 16/32 faster and 32/32 allocating less
(−14.59%). There is no clear ASCII CPU win. In a separate 20,000-row
trace, plain batch preparation and publication fell from 3,868,912 to
1,289,904 allocated bytes across 320 batches. Parsing and DML analysis
still consumed roughly 22.7 and 17.6 MB respectively.

The 38-phase P04 comparison at `ee331b3777b` on CPU 11
passed 100/114 CPU pairs, 26/38 phases and 36/38 medians at 3×.
At 2× the counts were 30/114, 4/38 and 10/38. Unindexed inserts passed
9/12 pairs at 3×, sparse inserts 6/6 and the other indexed inserts
16/18, previously 8/12, 3/6 and 18/18. The two median misses were
full index lookup at 1% (3.155×) and unindexed insertion at 90%
(3.488×). All 114 RSS growth pairs passed 2×. Absolute peaks were
171,424 KiB on Lisp and 31,420 KiB on C. Suite v1 is unchanged.
The local archive is `../pg-ha-artifacts/pg-insert-batch.d0PiDp`.

## P04 VALUES analysis

The analyzer now shares each destination column's type and typmod across
the statement and reuses the private input and target lists. It still
analyzes the whole row before assigning types to bare parameters. For
bigint and int destinations, C and both Lisp versions reject
`($1,$1::int)` with 42P08 and accept `($1::int,$1)` with an int parameter.
The first REPL probe expected the former to succeed. The archive retains
that failure and the corrected comparison against C PREPARE.

On CPU 9 the same ten cases as the literal heap batch test switched the
analyzer between `ee331b3777b` and this version in four ABBA blocks per
case. Allocations fell in 80/80 pairs, with a median reduction of 11.55%.
CPU fell in 49/80 pairs, by 4.01% on median. A further eight blocks each
on plain int4, both sparse indexes, the full index and nullable booleans
reduced allocation in 80/80 pairs (12.10% median). CPU split 40/80
(−0.01% median). Treat this as an allocation win. On 20,000 plain rows
the analyzer trace fell from 17,842,272 to 11,939,312 allocated bytes.

The [38-phase P04 comparison](index-reference-current.csv) on CPU 11
passed 100/114 CPU pairs, 25/38 phases and 37/38 medians at 3×. At 2×
the counts were 27/114, 4/38 and 6/38. All 12 insert medians and 32/36
insert pairs met 3×. Concurrent creation with four equal key groups
missed at 3.952× median. RSS growth passed 110/114 pairs, 34/38 phases
and 38/38 medians at both thresholds. Absolute peaks were 319,028 KiB
on Lisp and 31,528 KiB on C.

Two servers accounted for all four RSS misses during overlapping builds.
Sequential 10% sample 1 and four-group sample 2 already had high-water
marks of 315,160 and 319,028 KiB before the first timed operation.
The marks stayed fixed through both phases on each server. A separate
three-pair check of those two cases after compilation passed 12/12 RSS
pairs at 2× and 11/12 CPU pairs at 3×. Concurrent creation took 2.962×,
4.334× and 2.858× C CPU. Absolute peaks were 161,152 and 20,604 KiB.
The full comparison retains every original observation. Suite v1 is
unchanged. The local archive is `../pg-ha-artifacts/pg-insert-analysis.HGkOld`.

## P04 posting prefixes at leaf boundaries

The [B-tree builder](backend/access/btree/btbuild.lisp) groups equal keys
during nonunique builds, as in [C nbtree](../backend/access/nbtree/nbtsort.c).
In a profile of 360 concurrent create/drop cycles on four interleaved
keys, batch insertion accounted for 220 of 465 CPU samples. A posting
that exceeded the leaf's free space used to send every remaining TID
through scalar insertion. The builder now writes the longest prefix
that fits by bytes if both endpoints occupy the same gap. When fewer
than two TIDs fit, one scalar insert can split or compact the leaf.
The next attempt descends from the root again.

On CPU 9 four blocks alternated parent functions from `56142754c5e`,
new, new, parent on 4,000 bigint keys. Times are medians per arm.
Percentages are medians of eight paired changes. CPU fell in 33/40
dense pairs and allocation fell in 40/40.

| Concurrent build unless marked ordinary | CPU ms before → after | CPU change | Allocation change |
|---|---:|---:|---:|
| One group | 4.95 → 3.32 | −36.91% | −26.94% |
| Four interleaved groups | 4.67 → 3.60 | −22.75% | −16.55% |
| Eight interleaved groups | 4.57 → 3.61 | −14.77% | −10.14% |
| Forty clusters of 100 | 4.20 → 4.14 | −10.04% | −15.09% |
| Four interleaved groups, ordinary | 4.53 → 3.35 | −25.04% | −16.98% |

Retrying after every failure raised CPU by 8.15% and allocation by
10.28% on 1,996 short text keys mixed with four compressible 1,200-byte
keys. A segmented key prevents plain leaf validation. The final version
finishes the run individually on validation failure or overlap. The
next eight pairs on the same fixture measured +1.60% CPU and −0.02% allocation.

Shuffled, descending and unique controls bypass the posting path. Their
first eight pairs measured +11.71%, +6.12% and +7.39% CPU. Another 16
each measured +0.77%, −0.04% and +1.81% with allocation changes within
0.02%. The second control run shared CPU 9 with the last four seconds
of the first run, after the dense cases.

On the integer fixture scalar insertions fell from 464 to five. Unique
creation stayed at 36. On CPU 11 all six concurrent and external phase
medians passed 3× CPU, with 16/18 pairs at 3× and 7/18 at 2×. Four-group
creation measured 1.850×, 1.972× and 1.758×, with median server CPU
of 3.32 ms on Lisp and 1.80 ms on C. Concurrent external creation and
unique drop each missed one pair. All 18 RSS growth pairs passed 2×.
Absolute peaks were 171,080 KiB on Lisp and 31,460 KiB on C. This
diagnostic leaves Suite v1 and the full P04 comparison unchanged.
The local archive is `../pg-ha-artifacts/pg-concurrent-build.Evud8X`.

## P01 four-session diagnostics

Use the separate four-session mode for the three distinct concurrent
workloads with statement tracking off. The 30 single-session diagnostics
and Suite v1 keep their original denominators.

```sh
taskset -c 9 python3 -B src/lisp/t/workload-reference.py --concurrent \
  --postgres-bin "$PG_C_BINDIR" > concurrent.jsonl
python3 -B src/lisp/t/workload-reference.py --concurrent --report concurrent.jsonl
```

Each sample opens four sessions before recording ready RSS. The first
session prepares the data. A barrier starts the four clients together
and all sessions stay open through the final CPU snapshot. This excludes
connection setup and teardown. The original Lisp-only diagnostic still
opens and closes workers inside the measured interval. Both engines and
the clients share one CPU, so this measures interleaving on one core.
Each mixed sample checks the final ordered table against C.

The report sums CPU across four distinct C session backends and measures
the entire Lisp process. C background processes are outside that scope.
Summing C high-water marks can count shared pages multiple times and
combine peaks from different instants. Four-session reports therefore
omit RSS scores. The raw records retain each backend's ready RSS and peak.

On `1f4c4c85d47` with the diagnostic patch, all nine CPU pairs met 3×
and the six read pairs met 2×. Median GC CPU was zero for each case.

| Workload | Median CPU / C | Worst CPU / C | Median Lisp allocation |
|---|---:|---:|---:|
| 192 mixed transactions | 2.64× | 2.91× | 7,248,720 B |
| 192 indexed reads | 1.67× | 1.95× | 2,201,968 B |
| 12 aggregate scans | 1.55× | 1.60× | 407,504 B |

Lisp growth above ready reached 440 KiB. The largest growth for any
individual C session was 4,836 KiB.
Absolute peaks reached 159,732 KiB for Lisp, 70,616 KiB summed for C
and 19,172 KiB for one C backend. The serial mixed control missed all
three CPU pairs at 3.13–3.47× with a 3.45× median. Focus on the cost of
individual commits. The serial profile attributed 80 of 945 samples
to saving the durable WAL position.

Local archive `../pg-ha-artifacts/pg-commit-profile.siZpUD` contains
`iifinal.log`, `iisingle.log` and `iiprof.log`. Regenerate the report
from `iifinal.log` with the command above. Disregard the summed RSS
score in the original `iireport.json`.
The earlier `iiconcurrent.log` predates per-backend memory reporting.

The corrected report is `../pg-ha-artifacts/pg-commit-cost.5RoClI/concurrent.json`.
The same archive contains two serial controls. In `ijprofile.log`, rotating
the 7,680 updates through all 2,048 keys reduced the share of samples in
CLOG reads from 6.6% to 2.0%. Saving the durable position still accounted
for 60 of 796 samples (7.5%). These are inclusive sample counts.
In `ijasync.log`, ten alternating pairs on fresh tables compared the default
synchronous policy with `synchronous_commit=off` for 192 transactions each.
The asynchronous policy cost 9.83% more process CPU and allocated 20.94%
more bytes by median paired change. It shifts work to the writer, so this
comparison cannot isolate the cost of the durability barrier.

## P03 million-row range comparison

The [paired runner](t/range-reference.py) reuses the seed, SQL,
ordered result oracle and matrix from [P03.range](t/btree-range-memory.py).
These 45 diagnostics are separate from the frozen Suite v1 score.
Run on one CPU with the same environment as the workload reference.

```sh
taskset -c 9 python3 -B src/lisp/t/range-reference.py --postgres-bin "$PG_C_BINDIR" > range.jsonl
python3 -B src/lisp/t/range-reference.py --report range.jsonl > range.json
```

Three fresh server pairs alternate engine order. Each server loads
one million rows once and runs the same five selectivities and three
limits without an index, with a tenant index and with a tenant/id
index. Each query checks every descending ID during warmup and again
in the timed execution. The C backend runs without parallel query
workers. Both engines discourage sequential scans in the indexed cases.
C used a bitmap heap scan for equality and a backward index-only scan
with both ID bounds for the composite index. Lisp used an index scan
with a top-N sort for equality and an ordered index scan for the composite
index. The instrumented Lisp matrix checks candidate TIDs separately.

The [baseline](range-reference.csv) on `fdfba082b58` passed 6/135 CPU
pairs, 0/45 complete CPU phases and 2/45 CPU medians at 3×. All 135
RSS growth pairs passed 3×. At 2× no CPU pairs and 45/135 RSS pairs
passed. Absolute peaks were 382,492 KiB Lisp and 99,608 KiB C.
Growth includes setup, index builds and earlier queries on the same
server. The batch increase records only a new process high during the
timed query. It can be zero when memory use stays below an earlier peak.

| Path | Median of 15 CPU ratios | 0.01%, LIMIT 10 Lisp / C ms | 50%, LIMIT 10000 Lisp / C ms |
|---|---:|---:|---:|
| Sequential | 10.61× | 203.23 / 17.96 | 410.10 / 78.90 |
| Tenant equality | 8.12× | 187.60 / 23.03 | 398.48 / 82.03 |
| Composite bounds | 4.81× | 0.419 / 0.078 | 3.39 / 1.13 |

The narrow sequential and equality queries allocated 18.1 and 24.2 MB
respectively, with zero median GC CPU. Separate SB-SPROF runs attributed
59.0% and 65.3% of samples to EVAL-EXPR including callees. Both spent
18.6% in string comparisons. On the wide sequential range, expression
evaluation still accounted for 40.5% and spill encoding for 14.3%.

Local archive `../pg-ha-artifacts/pg-range-reference.HablCu` contains
the raw pairs, plans, allocation, GC and wall times, profiles and
the measured runner. The final runner buffers each sample until both
engines finish and validates the C index conditions. It checked the
original log and ran the full matrix on a 10,000-row smoke fixture.

## P03 bound integer conjunctions

Like [ExecInitQual](../backend/executor/execExpr.c), the scan prepares
tests before visiting rows. It binds the predicates left after index
admission in source order. The heap prefilter still rejects only
definite mismatches. The new WHERE test can stop at NULL because every
term must compare integer columns or literals. A call, cast, arithmetic
expression or OR anywhere in the conjunction keeps the original
evaluation path, including errors after a NULL comparison.

Local archive `../pg-ha-artifacts/pg-range-quals.2h946T` compares the
filter constructor from `5d85e82c688` with this version in one server
on CPU 6. The million-row cases in `jofab.log` use three ABBA blocks
after warmup. Each query checks all ordered IDs. Both affected paths
used less CPU in all 24 pairs. Median paired allocation changes stayed
within 0.11% for those paths.

| Path | Selectivity | LIMIT | Parent CPU ms | New CPU ms | Paired CPU change |
|---|---:|---:|---:|---:|---:|
| Sequential | 0.01% | 10 | 221.19 | 89.21 | −60.8% |
| Sequential | 50% | 10,000 | 459.95 | 264.04 | −44.0% |
| Tenant equality | 0.01% | 10 | 187.28 | 67.70 | −63.9% |
| Tenant equality | 50% | 10,000 | 416.11 | 243.83 | −40.5% |

The composite control bypasses the binder and split 4/6 at −1.7%.
The [fixed-prefix controls](#p03-fixed-prefix-integer-filters) in
`jofhold.log` use four alternating blocks each. Median paired CPU fell
7.7% for smallint, 8.5% for bigint, 33.7% with an always-true first
term and 40.3% with every fifth key NULL. Allocation changes stayed
within 0.5%. Checks against C covered 144 composite range queries
and 30 mixed-width queries with EXPLAIN row counts.

On CPU 9 the [same 45 cases](range-reference-current.csv) passed
29/135 CPU pairs, 5/45 complete phases and 10/45 medians at 3×.
Sequential scans passed 0/45 pairs, tenant equality 24/45 and bounded
scans 5/45. The median of the 15 CPU ratios per path was 4.49×, 2.98×
and 4.75× respectively. All 135 RSS growth pairs passed 3×. At 2× no
CPU pairs and 45/135 RSS pairs passed. Absolute peaks reached 383,380
KiB Lisp and 99,608 KiB C. The narrow sequential query still allocated
18.1 MB and took 81.43 ms with zero median GC CPU. It rejects only
the first comparison before decoding heap rows. Suite v1 is unchanged.

## P03 heap rejection

A sequential scan can now reject a tuple on later integer comparisons
before decoding the row. As in [ExecScanExtended](../include/executor/execScan.h),
the full qualification still runs on surviving tuples. Only pure integer
conjunctions qualify. The leading comparison retains its direct reader.
Adjacent later bounds on the same field share a read. If too many rows
pass the later tests, those tests pause independently. This matters when
a selective first comparison hides how little the other tests save.
NULL bitmaps, dropped columns and fields beyond a variable-width prefix
keep the ordinary row checks.

The local archive `../pg-ha-artifacts/pg-range-reject.wZZ5rQ` contains
the paired trials against `62d0e103249` on CPU 6. The first design added
16–19% CPU on the smallint and bigint controls. Preserving the direct
reader fixed that but still cost 6.7% on the broad sequential scan.
With independent pauses, `jpgab.log` records three ABBA blocks on one
million rows. The broad scan split 4/6 and the narrow scan won 6/6.
The indexed controls bypass page rejection and varied by +0.9 to +2.6%
on paired CPU. The tenant equality controls changed sign across trials.

| Sequential case | Parent CPU ms | New CPU ms | Paired CPU change | Paired allocation change |
|---|---:|---:|---:|---:|
| 0.01%, LIMIT 10 | 86.40 | 47.26 | −44.5% | −88.4% |
| 50%, LIMIT 10,000 | 262.18 | 261.42 | −0.9% | +0.05% |

Four ABBA blocks on the existing 16,384-row controls in `jpghold.log`
reduced paired CPU by 6.9% on smallint and 15.1% on bigint. Both saved
about 18% of allocation. With an always-true first term, CPU fell 75.8%
and allocation fell 95.1%. Nullable rows split 5/8 at −0.6% CPU and
−3.0% allocation.

In the [fresh C comparison](range-reference-prefix.csv), 65/135 CPU
pairs, 12/45 complete phases and 22/45 medians passed 3×. Sequential
scans passed 28/45 pairs, up from zero. The median of their phase
ratios fell from 4.49× to 2.75×. Tenant equality passed 29/45 at 2.87×
and bounded scans passed 8/45 at 4.60×. The latter two paths serve as
controls. All 135 RSS growth pairs passed 3×. At 2×, 45 RSS pairs and
zero CPU pairs passed. Absolute peak RSS was 386,460 KiB for Lisp and
100,244 KiB for C. These diagnostics leave Suite v1 unchanged.

## P03 planner relation sizes

The short bounded probe spent 39 of 323 SB-SPROF samples in visible
block counting. Walking dirty maps accounted for 32 of those samples.
Like [get_relation_info](../backend/optimizer/util/plancat.c), SELECT
costing now reads heap and index page counts once per plan. Each nested
plan starts fresh. This small association list has linear lookup cost
in the number of distinct files. Execution and storage validation still
read live extents.

Archive `../pg-ha-artifacts/pg-range-probes.Tbo8Y6` contains the profile
and paired runs on CPU 6. The control installs BUF-NBLOCKS directly in
place of the estimate helper. The bounded plan made four heap and three
index size requests in the control and one each with reuse. Both paths
returned the expected ordered IDs. Five ABBA blocks compared CPU per
batch. The update case repeated the same SQL inside a transaction after
`UPDATE range_workload SET tenant=tenant WHERE id%200=0`, which left
7,872 dirty pages at the start of the trial. It then rolled back.

| Setup | Basis points | LIMIT | Queries per batch | Control ms | Reuse ms | Paired CPU change | Wins |
|---|---:|---:|---:|---:|---:|---:|---:|
| After index build | 1 | 10 | 150 | 29.82 | 27.76 | −6.54% | 7/10 |
| After index build | 10 | 100 | 150 | 31.28 | 31.70 | +0.68% | 5/10 |
| After index build | 5,000 | 10,000 | 24 | 82.96 | 82.63 | −0.74% | 6/10 |
| After update | 1 | 10 | 60 | 13.64 | 11.68 | −11.81% | 8/10 |
| After update | 10 | 100 | 60 | 16.12 | 14.64 | −7.90% | 10/10 |

The existing 16,384-row controls with a composite index used four
ABBA blocks of 180 queries. Paired CPU changes ranged from −4.78%
for smallint to +1.38% for bigint. The dense and nullable controls
moved +1.33% and −1.14%. Across both tables, median paired allocation
changes stayed within 0.7%. The clearest benefit was after writes.

The [fresh C comparison](range-reference-sizes.csv) passed 69/135 CPU
pairs, 13/45 complete phases and 23/45 medians at 3×. Sequential,
equality and bounded scans passed 31, 26 and 12 of 45 CPU pairs
respectively. Their median phase ratios were 2.67×, 2.97× and 3.72×.
These single-query results include run variation in both engines.
All 135 RSS growth pairs passed 3×. At 2×, three CPU pairs and 75 RSS
growth pairs passed. Peak RSS reached 384,172 KiB Lisp and 99,248 KiB
C. This supplemental matrix leaves the frozen Suite v1 score unchanged.

## P03 scalar input for bounded sorts

The [sequential scan](backend/executor/exec_scan_iterator.lisp) can now feed
one projected integer directly from visible heap tuples to the
[bounded sorter](backend/executor/exec_sort.lisp). The sorter consumes
its input before returning the first row, so the scan can walk whole
pages. Like [PostgreSQL tuplesort](../backend/utils/sort/tuplesort.c),
the collector owns the retained values. It still handles ties, memory
accounting, spills and merging.

The reader requires every predicate term to have a fixed-prefix integer
test. It checks the leading comparison first, groups adjacent bounds and
reuses the decoded sort value when possible. NULL bitmaps and older tuple
layouts use ordinary deformation. Incomplete bindings, computed projections
and instrumented scans use the existing iterator. The wire test checks
projected NULLs, a missing column and column comparisons against C
with Lisp work memory set to 64 KiB and 4 MiB.

On CPU 11 each case alternated the direct source off and on for a warmup
pair and three ABBA blocks. Every ordered row matched. An initial version
that looped over all groups including the first slowed the two narrowest
cases by 4.57–5.61%. Binding the leading comparison separately improved
all 36 pairs. Values are median paired changes from the iterator path.

| Basis points | LIMIT | CPU | Allocation |
|---:|---:|---:|---:|
| 1 | 10 | −19.29% | −67.53% |
| 100 | 10000 | −20.74% | −32.17% |
| 1000 | 10 | −31.54% | −67.85% |
| 5000 | 10 | −46.90% | −68.43% |
| 5000 | 100 | −46.83% | −67.97% |
| 5000 | 10000 | −41.86% | −33.31% |

The existing smallint, bigint, dense and nullable controls used four
BAAB blocks of 30-query batches per case. CPU improved in 31/32 pairs
with median changes of −18.94% CPU and −78.55% allocation.

Three fresh server pairs ran all 15 sequential cases from
[range-reference.py](t/range-reference.py). All 45 CPU pairs passed
3× and 22 passed 2×. At 5,000 basis points the CPU medians were 1.806×,
1.280× and 1.034× for LIMIT 10, 100 and 10000 respectively.
All 45 RSS growth pairs passed 2×. Absolute peaks reached 190,952 KiB
Lisp and 60,812 KiB C. The local archive is
`../pg-ha-artifacts/pg-scalar-sort.4z6XF5`. Suite v1 is unchanged.

## P03 index residual prefilter

[PostgreSQL's IndexNext](../backend/executor/nodeIndexscan.c) fetches
visible tuples for the executor to qualify. The [Lisp index iterator](backend/executor/exec_index_iterator.lisp)
now applies the heap scanner's integer rejection test after visibility
and before decoding the row. It uses simple integer comparisons left
after removing exact index equalities. Survivors, NULL-bearing rows
and older tuple layouts still pass through the ordinary residual filter.
Instrumented execution retains full row accounting.

On CPU 11 each case ran a warmup pair and three ABBA blocks on one
server, switching the index prefilter off and on. Both arms used the
same planner, predicate binding and row reuse. Every result was checked.
The first version cost 2.68–5.72% CPU on four controls with no page-level
rejections. The iterator now stops prefiltering if none of its
first eight visible tuples avoided decoding. A match-heavy prefix can
therefore forgo later savings, with no change to row qualification.

| Basis points | LIMIT | Median paired CPU change | Faster pairs |
|---:|---:|---:|---:|
| 1 | 10 | −37.72% | 6/6 |
| 10 | 100 | −39.38% | 6/6 |
| 100 | 10000 | −36.42% | 6/6 |
| 1000 | 10 | −25.90% | 6/6 |
| 5000 | 10 | −0.27% | 3/6 |
| 5000 | 10000 | −0.98% | 4/6 |

Across 36 pairs, median CPU fell 33.39% and allocation changed +0.10%.
The independent 16,000-row smallint, bigint, nullable and wide varchar
controls ran three BAAB blocks of 20 queries each. Selective probes
improved CPU in 23/24 pairs, by 27–49% on case medians. Allocation
fell 45–87%. Full-range CPU medians changed −2.51% to +2.80%.

Three fresh server pairs ran all 15 equality-index cases from
[range-reference.py](t/range-reference.py) independently of the other
variants. CPU passed 44/45 comparisons and 15/15 medians at 3×,
36/45 and 13/15 at 2×. The only 3× miss was 3.045× for one basis
point and LIMIT 100, with a 1.735× median. All 45 RSS growth pairs
met 2×. Absolute peaks were 294,300 KiB Lisp and 82,340 KiB C.
The local archive is `../pg-ha-artifacts/pg-prefilter.iWXgBL`.
This supplemental run leaves Suite v1 unchanged.

## P03 reusable top-N projection slots

[PostgreSQL's bounded heap](../backend/utils/sort/tuplesort.c) discards
losing candidates. The [Lisp iterator](backend/executor/exec_scan_iterator.lisp)
now projects selected columns into a reusable vector. An accepted row
keeps that vector and returns the evicted one for the next projection.
Index scans and prefiltered heap scans can also lend the source vector
until the next pull. This requires a terminal projection of plain columns
with all keys available in the output. Hidden keys, deferred evaluation,
origin capture and instrumentation keep their existing paths. After
switching to external runs the sorter copies each borrowed projection.

On CPU 11, one server alternated the new path off and on for three
ABBA blocks per case after warmup. The million-row fixture checked every
returned ID. Values are median paired changes over six pairs per row.
The equality index supplies tenant matches and still requires a sort.

| Scan | Basis points | LIMIT | CPU | Allocation |
|---|---:|---:|---:|---:|
| Sequential | 5000 | 10 | −7.80% | −95.06% |
| Sequential | 5000 | 100 | −13.85% | −95.02% |
| Sequential | 5000 | 10000 | −3.32% | −90.14% |
| Sequential | 1 | 10 | +0.73% | −0.01% |
| Equality | 5000 | 10 | −14.11% | −83.03% |
| Equality | 5000 | 100 | −16.59% | −83.00% |
| Equality | 5000 | 10000 | −5.42% | −79.15% |
| Equality | 1 | 10 | −5.59% | −66.18% |

CPU improved in 39/48 pairs, by 7.48% on median. Four BAAB blocks
on each existing smallint, bigint, dense and nullable control gave
32 pairs of 30-query batches. Median CPU changed +0.34% and allocation
−3.96%. Control CPU medians ranged from −1.70% to +1.44%.

Three fresh C and Lisp server pairs ran all 30 sorted cases from
[range-reference.py](t/range-reference.py). The ordered composite
index bypasses sorting and was excluded from this supplemental check.
At 3× CPU, sequential passed 43/45 pairs and 14/15 medians, equality
33/45 and 10/15. At 2× CPU the combined count was 9/90 pairs.
All 90 RSS growth comparisons met 2×. Absolute peaks were 289,276 KiB
Lisp and 82,244 KiB C. At 5,000 basis points and LIMIT 10 the CPU
medians still missed at 3.49× sequential and 3.04× equality.
The local archive is `../pg-ha-artifacts/pg-topslots.L6oaLu`.
Suite v1 is unchanged.

## P03 terminal top-N projections

[PostgreSQL's bounded heap](../backend/utils/sort/tuplesort.c) discards
rows outside the bound. The Lisp collector also discards the source
environment and presence metadata for retained rows when the caller
needs just the terminal projection. It computes all sort keys first,
including columns absent from the output. Ties still use the input
sequence. Deferred projections and origin capture keep full rows.

For the 50% sequential range with LIMIT 10,000, the last measured
item charge fell from 575 to 313 bytes. The 4 MiB budget now holds
the bounded heap throughout. Previously the collector switched to
external runs and sorted the rest of the input. The regression test
also forces a spill and checks both disjoint runs and a merge with
duplicate hidden keys.

The local archive `../pg-ha-artifacts/pg-range-sort.Cfldl3` includes
method traces and three ABBA blocks on CPU 6 in `jrgab.log`. Both sides
used the same server and checked every ordered ID. The control disabled
projected storage for bounded sorts. At 50% selectivity, 35/36 pairs
used less CPU and all 36 allocated less.

| Path | LIMIT | Control CPU ms | New CPU ms | Paired CPU change | Paired allocation change |
|---|---:|---:|---:|---:|---:|
| Sequential | 10 | 190.51 | 165.91 | −14.75% | −27.53% |
| Sequential | 100 | 196.99 | 163.97 | −13.72% | −27.49% |
| Sequential | 10,000 | 283.12 | 174.73 | −36.43% | −48.40% |
| Tenant equality | 10 | 162.14 | 137.52 | −18.52% | −24.96% |
| Tenant equality | 100 | 171.74 | 149.48 | −12.39% | −24.87% |
| Tenant equality | 10,000 | 237.83 | 137.54 | −41.47% | −45.19% |

At 0.01% with LIMIT 10, paired CPU moved −0.03% for sequential
and +2.27% for tenant equality. Four ABBA blocks on the 16,384-row
controls moved −3.86% for smallint, +2.86% for bigint, −2.91% for
a dense leading predicate and +0.32% for nullable input. These
controls have few qualifying rows. Their allocation fell 0.22–1.72%.

The [fresh C comparison](range-reference-top-n.csv) passed 78/135 CPU
pairs, 16/45 complete phases and 26/45 medians at 3×. Sequential and
tenant equality scans passed 39 and 31 of 45 CPU pairs respectively.
At 50% with LIMIT 10,000 their median ratios were 1.91× and 1.88×.
The bounded index control skips sorting and passed 8/45 at a median
of 4.36× across its phases. All 135 RSS growth pairs passed 3×. At
2×, CPU passed 13 pairs and RSS growth passed 45. Absolute peak RSS
reached 394,964 KiB Lisp and 99,864 KiB C. Suite v1 is unchanged.

## P03 single-column LIMIT output

An ordinary LIMIT or OFFSET over a single-column scan projection can
use the terminal wire iterator. Like [ExecLimit](../backend/executor/nodeLimit.c),
it resolves the count on first pull and skips opening the child for a
zero count. Residual filters still see the full input row. WITH TIES
keeps the original source environment. The synchronous encoder borrows
one output vector per Execute. A receiver that can retain rows still
gets owned vectors. The suspended cursor regression checks an external
text value across a concurrent update, deletion, insertion and VACUUM.

Archive `../pg-ha-artifacts/pg-range-cpu.cMV97R` contains five ABBA
blocks in `jsgab.log` on CPU 8. The control restores direct-project
admission, so both sides use the same physical plan. Each query checks
all returned IDs. All 30 pairs allocated less. At LIMIT 10,000, the
median batch allocation fell from 21.03 MB to 1.86 MB.

| LIMIT | Queries per batch | Control CPU ms | New CPU ms | Paired CPU change | Paired allocation change |
|---|---:|---:|---:|---:|---:|
| 10 | 150 | 27.25 | 27.96 | +2.07% | −1.50% |
| 100 | 150 | 31.04 | 30.99 | +2.68% | −12.17% |
| 10,000 | 24 | 82.80 | 77.14 | −6.11% | −91.15% |

The long scans won 10/10 CPU pairs. Short probes won 4/10 at each
limit. The indexed 16,384-row controls moved −2.81% on smallint,
+4.75% on bigint, +0.40% on the dense predicate and −4.79% on nullable
input. These short probes show no consistent CPU gain.

The allocation and GC sampler contacts the control socket outside the
CPU interval. In ten interleaved ABBA blocks on CPU 6 (`jsprobe.log`),
omitting those calls reduced paired CPU by 15.26% and 16.64% for one
LIMIT 10 and LIMIT 100 query respectively. Over batches of 100 queries
the differences shrank to 2.71% and 1.16%. This sensitivity accounts
for part of the single-query gap. No adjustment was applied to the
reference results or Suite v1.

The [fresh C comparison](range-reference-limit.csv) passed 81/135 CPU
pairs, 20/45 complete phases and 29/45 medians at 3×. Sequential and
tenant equality controls passed 37 and 35 of 45 CPU pairs respectively.
The ordered composite path passed 9/45 at a median of 4.43× across
its phases. The 50% LIMIT 10,000 case reached 2.84× median. RSS growth
passed all 135 pairs at 3×. Six CPU and 30 RSS growth pairs passed 2×.
Peak RSS reached 409,548 KiB Lisp and 99,892 KiB C.

An independent C replay in `jsheap.log` ran EXPLAIN ANALYZE with
buffers after checking each result. All 15 bounded plans used a
backward index-only scan. The first 12 reported zero heap fetches.
At 50% the three limits reported 10, 88 and 88 heap fetches for
10, 100 and 10,000 output rows. Visibility coverage can change with
maintenance timing. These counters describe that replay only.

## P03 bounded leaf intervals

The B-tree cursor finds the first and last qualifying slots on each
sorted leaf. It checks the edges first and searches only the boundaries
that cut through the page. Compare C's [_bt_binsrch](../backend/access/nbtree/nbtsearch.c)
and [_bt_readpage](../backend/access/nbtree/nbtreadpage.c). On x86-64
the cursor can then batch ordinary TIDs within the checked interval.
The frame advances only as the reader consumes TIDs. A probe that
encounters a dead slot, segmented key or invalid extent leaves the
page to scalar traversal. Heap visibility checks are unchanged.

Archive `../pg-ha-artifacts/pg-range-visibility.bfLUBJ` contains
five ABBA blocks on CPU 6 in `jtkab.log`. The control restores the
prior search, frame construction and iterator selection in the same
server. Every query checks its ordered rows. Changes below are medians
of paired differences relative to the control.

| Selectivity | LIMIT | Queries per batch | CPU | Faster batches | Allocation |
|---|---:|---:|---:|---:|---:|
| 0.01% | 10 | 150 | +0.21% | 5/10 | +0.98% |
| 0.1% | 100 | 150 | +4.57% | 3/10 | +0.56% |
| 50% | 10,000 | 24 | −21.53% | 10/10 | +1.89% |

The broad scan also won all ten pairs before the final header guard
(`jthab.log`, −25.44%). LIMIT 100 changed direction from −5.34% in
that trial. The two short probes show no consistent gain. In four
blocks of 180-query batches per control on 16,384 rows (`jtkhold.log`),
paired CPU changed by −9.70% for smallint, −8.94% for bigint, −6.22%
for the dense predicate and +0.83% for nullable input. Allocation
increased 0.94–1.31% on those controls.

The [supplemental C comparison](range-reference-leaves.csv) passed
77/135 CPU pairs at 3×, down from 81. Sequential and equality controls
fell from 37 and 35 to 36 and 31 of 45 respectively. Bounded scans
rose from 9 to 10 of 45. Their median phase ratio fell from 4.43×
to 3.89× and the broad LIMIT 10,000 case fell from 2.84× to 2.29×.
Across the matrix 20/45 complete CPU phases and 27/45 CPU medians
passed. RSS growth passed 135/135 pairs. Five CPU and 75 RSS growth
pairs passed 2×. Absolute peaks were 390,504 KiB Lisp and 111,520 KiB C.
The retention decision rests on the paired broad-scan result. The
aggregate comparison shows no overall CPU gain.

In a separate replay before this change (`jtvm.log`), 2,004 of 4,425
Lisp heap pages were marked all-visible from seeding through all three
plans. An extra VACUUM marked all 4,425. Neither the C comparison nor
Suite v1 adds that maintenance step.

### Visibility of the pages actually read

Archive `../pg-ha-artifacts/pg-range-map.Bsispa` records a separate
million-row replay at `a55b3c58f30`. In `jumap.log` the probe counts
consumed TIDs by heap block and reads the visibility map after each
query. The table had 1,991 of 4,425 pages marked all-visible, yet
**none of the 31,650 candidates** across the 15 bounded queries hit
those pages. With that coverage, C's [visibility check](../backend/access/heap/heapam_indexscan.c)
would require a heap fetch for every candidate. Coverage depends on
maintenance timing. No VACUUM was added to the replay.

The original P03 diagnostic intercepted only the scalar cursor. After
leaf batching it reported zero candidates for a backward scan returning
5,000 rows (`jucounter.log`). Both the scalar cursor and the batched
puller now pass through the same diagnostic hook. The writer barrier
fires before the first pull. The counter sees only consumed TIDs, even
when LIMIT stops within a batch. All 45 range and three writer records
passed the frozen manifest checks. Each bounded case matched the
independent trace on both candidates and distinct heap blocks. These
diagnostic records do not change the paired Suite v1 scoreboard.

## P03 fixed column demand

The broad ordered scan in `pg-range-map.Bsispa/juprof.log` spent 69
of 484 CPU samples in fixed-row decoding, including its callees.
When the executor requests just one field, the scan now binds that
field's reader and tuple-relative offset once. Compare C's
[slot_deform_heap_tuple](../backend/executor/execTuples.c), which
limits deformation to the requested attributes. A fixed prefix lets
Lisp skip preceding fields and any unused variable-width tail. Heap
visibility checks still precede decoding. A residual filter still
receives all fields. NULL bitmaps and older tuple layouts fall back to
normal deformation.

Archive `../pg-ha-artifacts/pg-range-slot.OIysSp` contains five ABBA
blocks on CPU 6 in `jvab.log`. The control restores the parent index
iterator on the same server. Every query checks its ordered rows.
Percentages are medians of paired changes relative to the control.

| Selectivity | LIMIT | Queries per batch | CPU | Faster batches | Allocation |
|---|---:|---:|---:|---:|---:|
| 0.01% | 10 | 150 | +2.62% | 4/10 | −0.32% |
| 0.1% | 100 | 150 | −1.85% | 6/10 | −0.32% |
| 50% | 10,000 | 24 | −8.61% | 10/10 | −0.19% |

The existing 16,384-row controls use a 127-byte payload. Four blocks
of 180 queries per batch (`jvhold.log`) showed a 6.34% CPU increase
for the dense predicate. Six blocks in reverse order with 600 queries
per batch (`jvlong.log`) showed +2.31% there, +3.57% for smallint,
−2.86% for bigint and +0.68% for nullable input. Short-query CPU
remains mixed. Allocation fell 3.06–3.49% across both runs, in 79 of
80 paired batches. The broad scan provides the clear CPU win.

The mixed-type differential checks matched C for 36 ordered queries
and 44 after adding columns with a missing default and NULL. They
cover both scan directions with and without a residual predicate
on the text tail (`jvmix.log`, `jvevolve.log`).

The [supplemental comparison](range-reference-slot.csv) passed
78/135 CPU pairs at 3×, up from 77. Complete CPU phases fell from
20 to 17 of 45 and passing medians from 27 to 26. Sequential and
equality controls passed 33 and 29 of 45 CPU pairs. Bounded scans
rose from 10 to 16 of 45, with the 50% LIMIT 10,000 median at 2.05×.
The median across bounded phase ratios remained high at 3.92×.
RSS growth passed 135/135 pairs at 3×. Eight CPU and 60 RSS growth
pairs passed 2×. Absolute peaks were 384,516 KiB Lisp and 111,512 KiB C.

## P03 branch downlinks

The short ordered probe in `pg-range-map.Bsispa/jualloc1.log` attributed
2,493 of 5,554 allocation samples to decoding B-tree page entries,
including callees. The scan used to detach a vector of every internal
key and child before finding the qualifying range. It now checks the
line pointers and entry shapes, then searches plain separators using
the predecessor rule from C's [_bt_binsrch](../backend/access/nbtree/nbtsearch.c).
The search relies on sorted separators from slot two onward. It keeps
the preceding child for an inclusive lower bound because duplicates
can straddle a separator. Holes and segmented keys use the decoded
path. Each internal frame owns just the selected 32-bit block numbers.
The frame slot rename requires a fresh Lisp image.

Archive `../pg-ha-artifacts/pg-range-branch.wPW6yP` contains five
ABBA blocks on CPU 6 in `jwfab.log`. The control restores decoded
branch traversal, adapting the frame slot name to the running image.
Every query checks its ordered rows. Changes are medians of paired
differences relative to the control.

| Selectivity | LIMIT | Queries per batch | CPU | Faster batches | Allocation |
|---|---:|---:|---:|---:|---:|
| 0.01% | 10 | 150 | −5.31% | 8/10 | −41.89% |
| 0.1% | 100 | 150 | −5.28% | 7/10 | −41.97% |
| 50% | 10,000 | 24 | −1.07% | 6/10 | −39.01% |

Allocation fell in all 30 pairs and in all 32 control pairs on 16,384
rows (`jwrhold.log`, four blocks of 180-query batches). Control savings
ranged from 14.67% to 18.41%. Paired CPU changed by −1.48% for
smallint, −2.59% for bigint, −7.17% for the dense predicate and +3.19%
for nullable input. The earlier implementation before the frame rename
and shared downlink reader measured −10.32% for nullable input. The
allocation reduction is more consistent than the CPU change.

The [supplemental comparison](range-reference-branch.csv) passed
74/135 CPU pairs at 3×, down from 78. Complete CPU phases fell from
17 to 14 of 45 while passing medians rose from 26 to 27. Sequential,
equality and bounded scans passed 35, 28 and 11 of 45 pairs. The
median of bounded phase ratios rose from 3.92× to 4.29×. Across those
15 phases median Lisp CPU moved from 0.428 to 0.430 ms and median C
CPU from 0.110 to 0.092 ms. The two engine medians are independent
of the paired ratios. RSS growth passed 135/135 pairs at 3×. Six CPU
and 45 RSS growth pairs passed 2×. Absolute peaks were 382,448 KiB
Lisp and 99,664 KiB C. The retention decision rests on the paired
allocation reduction across all 62 batches.

Two attempts stopped when a test server exited during startup.
The fixtures removed the server logs before the cause could be
determined. The archive retains `jwfhold.log` and the incomplete
`jwfref.log` with its first 90 records. The complete retries
(`jwrhold.log` and `jwrref.log`) supply the results above. The
frozen P03 diagnostics passed all 45 range and three writer cases.
In a separate short-probe CPU profile (`jwfprof.log`), scan path
selection accounted for 80/500 samples and parsing for 50/500.

## P03 WAL page map cleanup

After building the million-row index on `(tenant,id)`, the shared dirty
page map had zero entries and capacity 6,963. SBCL still scanned the
vacant slots on each relation size lookup. PostgreSQL's
[`smgrnblocks`](../backend/storage/smgr/smgr.c) avoids relying on
cached sizes during normal operation because other processes can change
the file. Lisp still checks the file and dirty extensions under the WAL
lock. Cleanup now retires references during traversal and resets the
scan bound with `clrhash` when the last entry is gone. Capacity is
retained. Skipping empty maps on reads alone left the same cost after
adding one page.

The local archive `../pg-ha-artifacts/pg-wal-extent.QxrEyW` includes
the scripts and raw logs. In `jxgdirect.log`, two ABBA blocks per size
timed the extent lookup with a supplied disk size under the lock.
After draining 6,963 entries, median lookup time fell from 3,475 to
8 ns empty and from 3,504 to 10 ns with one page restored. Draining
took 341 vs 246 µs. The median allocation counter delta fell from
98,256 bytes to below counter resolution.

`jxbuild.log` alternated the clear routine from `25d31ea1156` and the
candidate in one server over three ABBA blocks. Each trial rebuilt
the index on the same million rows, checked for an ordered index scan
without a sort, warmed each query, checked every result and dropped
the index. Changes are medians of six paired differences relative to
the control. Build CPU changed by −1.25%, with four wins.

| Selectivity | LIMIT | Queries per batch | CPU change | Faster pairs | Allocation change |
|---|---:|---:|---:|---:|---:|
| 0.01% | 10 | 150 | −25.69% | 6/6 | −0.05% |
| 0.1% | 100 | 150 | −16.51% | 6/6 | −0.39% |
| 50% | 10,000 | 24 | −5.33% | 4/6 | +0.44% |

The 16,384-row controls in `jxghold.log` used four BAAB blocks with
180 queries per trial. CPU changed by −10.46% for smallint, +6.38% for
bigint, −7.74% for dense predicates and +4.26% for nullable input.
Allocation changed by at most 0.54% in either direction. These small
tables show no consistent benefit.

The [supplemental comparison](range-reference-drain.csv) passed
105/135 CPU pairs, 28/45 complete CPU phases and 35/45 CPU medians
at 3×. Sequential, equality and bounded scans passed 42, 39 and 24
of 45 pairs with median phase ratios of 2.20×, 2.74× and 3.52×.
Only 7/15 bounded medians passed. Across bounded phases, median Lisp
CPU fell from 0.430 to 0.392 ms while median C CPU rose from 0.092
to 0.140 ms. Even sequential scans gained seven passes. The paired
rebuilds give a better estimate of the cleanup effect. RSS growth
passed all 135 pairs at 3×. At 2×, 45 CPU and 61 RSS growth pairs
passed. Absolute peaks were 389,384 KiB Lisp and 100,216 KiB C.
These measurements preceded the final interrupt mask around the
empty map reset. With that protection in place, the 6,963-entry
probe (`jxhdirect.log`) measured 3,575 vs 9 ns empty and 3,516 vs
12 ns after reuse. Suite v1 is unchanged.

## P03 scan path inputs

PostgreSQL's [create_index_paths](../backend/optimizer/path/indxpath.c)
uses the relation's index list and matches restrictions before building
paths. The Lisp planner now resolves the transaction-visible indexes once
per single-table scan choice. It shares the WHERE terms and range
comparisons with ordering and retains the cost of the winning unordered
path for the sort comparison. It still costs the ordered path separately
because correlation and runtime loops affect heap access.

The local archive `../pg-ha-artifacts/pg-range-cost.9ehCBK` compares
`46f748ce58b` with this change. In the two short million-row probes,
SB-PROFILE counted four calls to `table-indexes` per query before and
one after, two range comparison passes before and one after, and four
filter cost calls before and three after (`jycounts.log`, `jyfcounts.log`).
All changes below are medians of paired relative differences.

| LIMIT | Ordinary batch size | Server CPU | Allocation | CPU with repeated planning | Allocation with repeated planning |
|---|---:|---:|---:|---:|---:|
| 10 | 500 | +0.07% | −2.66% | −10.96% | −18.63% |
| 100 | 500 | +0.25% | −2.92% | −9.43% | −18.60% |
| 10,000 | 24 | +1.35% | +0.41% | −7.60% | −18.52% |

Both experiments used five ABBA blocks after a warmup pair and checked
every result. Ordinary CPU changes in `jyfab.log` were small and mixed
across pairs. The separate diagnostic in `jyfrepeat.log` first compared
the selected paths and alternatives with `equalp` on each prepared query.
It then ran ten queries per batch with 100 path selections per query.
CPU fell in 26/30 such pairs. These amplified timings isolate the effect
of planning work and do not estimate normal query speedups.

The smallint, bigint, dense and nullable controls used four BAAB blocks
of 640 queries per trial on 16,384 rows. With the original catalog
(`jyfhold.log`), CPU changed by +0.62%, −2.33%, +1.24% and −1.14%.
With 256 additional tables each carrying a primary key and a unique
constraint (`jyfscale.log`), changes were −0.57%, −1.29%, −0.50% and
−0.01%. Allocation fell in all 64 control pairs and all 20 short
million-row pairs. The broad range split its allocation wins 5/10.
The retention decision rests on the reduced planning work and consistent
short-query allocation savings. After measurement the fallback lookup
for callers without an index list moved inside the local column check
to avoid catalog reads for other join inputs. Suite v1 is unchanged.

## P03 portal root planning

The short-query profile at `d85c76e2481`
(`../pg-ha-artifacts/pg-range-cost.9ehCBK/jygprof.log`) attributed 554/1,513 samples
to portal initialization including callees. Only one was in the
initializer itself. An indexed portal built the logical tree, the
winning physical tree, a second copy of that tree and a sequential
alternative. Like [PostgreSQL's planner](../backend/optimizer/plan/planner.c)
calling `create_plan` on the winning path, ordinary SELECT portals now
build only the physical root and skip per-node metadata. Admission can
still replace stale index paths and restore ordering. Planning children
for rebasing, set operations, inspection, instrumentation and EXPLAIN
still builds the full plans.

The local archive `../pg-ha-artifacts/pg-portal-root.v8CABV` contains
the scripts and raw logs. In `jzmatrix.log`, the same server alternated
the full planner and the portal change across all 15 bounded cases.
Each case used a warmup pair and three ABBA blocks, checking every
answer. Changes are medians of paired relative differences across
five selectivities per limit.

| LIMIT | Queries per batch | CPU change | Faster pairs | Allocation change | Lower allocation |
|---|---:|---:|---:|---:|---:|
| 10 | 160 | −4.42% | 21/30 | −5.39% | 30/30 |
| 100 | 160 | −2.86% | 21/30 | −5.53% | 30/30 |
| 10,000 | 12 | −0.38% | 16/30 | −0.83% | 19/30 |

Across 90 pairs, CPU fell 1.72% and allocation fell 5.38%. In the
initial three probes (`jzab.log`, five ABBA blocks), CPU changed by
−3.73%, −3.37% and −0.26% and allocation fell across all 30 pairs.
The 16,384-row controls (`jzhold.log`, four BAAB blocks of 640 queries
per trial) changed CPU by −3.93% for smallint, −2.77% for bigint,
+1.82% for dense predicates and −4.79% for nullable input. Allocation
fell 4.90–5.04% across those medians, with 31/32 pairs lower.

The [supplemental C comparison](range-reference-portal.csv) passed
88/135 CPU pairs at 3×, down from 105, with 20/45 complete phases
and 31/45 passing medians. Sequential, equality and bounded scans
passed 39, 35 and 14 of 45 pairs. Only 4/15 bounded medians passed.
Since the [previous comparison](range-reference-drain.csv), median
bounded Lisp CPU rose from 0.392 to 0.420 ms while C fell from 0.140
to 0.089 ms. The same-server comparison above isolates the portal
change. RSS growth passed 135/135 pairs at 3×. At 2×, 34 CPU and
90 RSS growth pairs passed. Absolute peaks were 389,040 KiB Lisp and
111,752 KiB C. Suite v1 is unchanged.

The initial HAVING/LATERAL and index regression fixtures failed their
server ownership checks. Both passed on separate ports. The first
nested Rove fixture passed NIL as its relation list and failed the
physical scan check. Passing the planned relations fixed the fixture.

## P03 range scan leaf storage

The allocation profile in `pg-range-branch.wPW6yP/jwfalloc1.log`
attributed 999/3,881 samples to `make-page` below the B-tree descent.
[PostgreSQL's B-tree scan](../backend/access/nbtree/nbtsearch.c)
keeps scan positions across pulls. Lisp retains a private leaf image
so eviction and buffer reuse cannot invalidate unread entries. A session
now keeps one spare 8 KiB image for streaming scans. The cursor takes
exclusive ownership and clears its stack before returning the image on
close or exhaustion. Detachment uses independent scratch and drops the
old image. A single-page tree still copies its root at open time.

The local archive `../pg-ha-artifacts/pg-leaf-scratch.HGVu8A` includes
the scripts and raw logs. `kafmatrix.log` alternated the start and
unregister functions from `ed1d01942dc` and the new versions in one
server for all 15 bounded cases. Each used a warmup pair and three
ABBA blocks, checking every result. Changes are medians of paired
relative differences across five selectivities.

| LIMIT | Queries per batch | CPU change | Faster pairs | Allocation change | Lower allocation |
|---|---:|---:|---:|---:|---:|
| 10 | 160 | −1.20% | 17/30 | −26.46% | 30/30 |
| 100 | 160 | −0.91% | 16/30 | −26.64% | 30/30 |
| 10,000 | 12 | +0.07% | 15/30 | −15.84% | 28/30 |

Across 90 pairs allocation fell 26.07% and CPU changed by −0.59%.
In the 16,384-row controls (`kafhold.log`, four BAAB blocks with 640
queries per trial), allocation fell 23.40–24.97% across the four
medians and was lower in all 32 pairs. CPU changed by +1.43% for
smallint, +1.01% for bigint, −0.43% for dense predicates and +2.41%
for nullable input. The first implementation before renaming the
session cell and combining cleanup branches had CPU changes of −2.43%,
−0.18%, −2.54% and −0.30% (`kahold.log`). The consistent result was
less allocation, with little evidence of a CPU change.

### Single queries and repeated execution

To check sensitivity to sampling, `kafbatch.sh` used the original
`range-reference.py` setup and checks on three fresh server pairs,
repeating only the bounded queries inside each measurement as in the
table above. An initial attempt skipping the preceding phases selected
a bitmap scan with a sort on C and failed the plan check. The complete
run (`kafbatch.log`) retained the sequential and equality phases.
This diagnostic used the initial implementation before the cleanup
refactor. It leaves the single-query results and Suite v1 unchanged.

| LIMIT | Median Lisp CPU/query | Median C CPU/query | Median paired CPU | Pairs within 3× |
|---|---:|---:|---:|---:|
| 10 | 174 µs | 64 µs | 2.71× | 13/15 |
| 100 | 194 µs | 78 µs | 2.51× | 14/15 |
| 10,000 | 2,230 µs | 1,073 µs | 2.08× | 13/15 |

All 15 bounded CPU medians and 10 complete phases passed 3× in batches.
RSS growth passed 45/45 pairs at 3×. Four CPU and 15 RSS growth pairs
passed 2×. Absolute peaks were 384,152 KiB Lisp and 111,520 KiB C.
The [previous single-query comparison](range-reference-portal.csv)
passed only four bounded CPU medians. Repetition changes both the
sampling frequency and execution conditions. The difference cannot
be attributed to leaf storage reuse.

## P03 short probe startup

At `4ae39a45594`, parsing, analysis and planning accounted for about
40% of CPU samples on two bounded scans. These are inclusive SB-SPROF
counts from simple queries on the existing million-row fixture. The
portal initialization column includes analysis and planning. Portal
execution includes producing the rows. The two profiles use different
selectivities and cannot isolate the effect of LIMIT.

| Basis points | LIMIT | Samples | Parse | Prepare SELECT | Plan prepared SELECT | Portal initialization | Portal execution |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 10 | 1,077 | 136 | 117 | 187 | 380 | 219 |
| 5,000 | 100 | 814 | 116 | 84 | 122 | 266 | 212 |

The local archive `../pg-ha-artifacts/pg-range-startup.7Ikajl` contains
the profiles (`kpprobe`), protocol comparison (`kpprep`) and
`summarize.sh`. On one Lisp server, compare simple queries, unnamed
Parse/Bind/Execute/Sync and named Bind/Execute/Sync after a single Parse
per literal query. Each of the five existing selectivities used four
batches of 100 executions per mode, alternating forward and reverse order.
The simple-query plan used the composite index without sorting. Every
mode checked every result against the workload's ordered rows.

| LIMIT | Simple CPU µs | Unnamed CPU µs | Named CPU µs | Named vs simple, paired | Faster pairs |
|---:|---:|---:|---:|---:|---:|
| 10 | 159.53 | 198.50 | 138.09 | −13.07% | 19/20 |
| 100 | 180.49 | 221.33 | 158.38 | −12.42% | 20/20 |

CPU columns are medians per query across 20 batches. Named execution
also reduced median allocation from about 22.6 to 17.3 kB at LIMIT 10.
Protocol differences include response metadata. These Lisp-only
measurements cannot establish a change against C or Suite v1.

The [scan reuse checks](backend/tcop/extended-query.lisp) exclude ORDER
BY and LIMIT. A named statement saves parsing while repeating analysis
and path selection. PostgreSQL's [plan cache](../backend/utils/cache/plancache.c)
can use generic plans for parameterless prepared queries, while one-shot
queries still plan individually. For simple queries, investigate sharing
relation and index analysis across probes while costing each set of
bounds and its LIMIT separately. Verify plan changes across selectivities,
ANALYZE and index replacement before extending reuse.

## P03 ordered literal plan reuse

The [simple-query scan cache](backend/tcop/extended-query.lisp) can keep
an ordered index plan across repeated integer predicates. Each execution
still parses, analyzes, takes a snapshot and registers readers. The
analyzed bounds, projection, order and LIMIT must match. Only a winning
ordinary index survives admission. Relation and index storage and catalog
generation are rechecked. A per-connection activity hash and repeat flag
skip cache maintenance for changing queries. Neither authorizes reuse.
This follows the dependency checks in [PostgreSQL's plan cache](../backend/utils/cache/plancache.c)
while extending reuse to simple queries.

The local archive `../pg-ha-artifacts/pg-range-admission.YTfB8n` includes
the initial attempts, raw timings and checks. The `kqltrace` run counted
one plan for ten identical probes. In `kqddl`, six groups of four probes
planned once per group across changes to LIMIT, order, bounds, ANALYZE
with changed SQL and replacement of the index. The wire regression
compares repeated results with C across writes and DDL.

In `kqlmatrix` the same server alternated the previous eligibility function
from `678a400d3e7` with the candidate. The original 15 bounded cases each
used a warmup pair and three ABBA blocks. Every row matched. Changes
are medians of paired differences across five selectivities.

| LIMIT | Queries per batch | CPU | Faster pairs | Allocation | Lower allocation |
|---|---:|---:|---:|---:|---:|
| 10 | 160 | −19.39% | 30/30 | −26.15% | 30/30 |
| 100 | 160 | −16.47% | 29/30 | −26.33% | 30/30 |
| 10,000 | 12 | −4.52% | 22/30 | −13.43% | 27/30 |

On the 16,384-row smallint, bigint, dense and nullable controls, all
32 repeated pairs improved CPU by 16–22% on case medians. Cycling 33
upper bounds instead exposed 3–7% overhead in the first implementation.
After removing a redundant index lookup and bypassing cache maintenance
for changing queries, the four medians ranged from −1.92% to +0.52%.
Both controls used four BAAB blocks of 640 queries per batch.

The separate [single-query run](t/range-reference.py) on three fresh
server pairs (`kqlref`) passed 78/135 CPU comparisons at 3× and 12/135
at 2×. Sequential, equality and bounded CPU counts at 3× were 37/45,
24/45 and 17/45. Bounded scans passed 5/15 CPU medians, up from 4/15
in the portal-root run, while the overall raw count fell from 88/135.
Only 5/30 short bounded observations passed. The paired batch gains
did not close the single-query gap. RSS growth passed 135/135 at 3×
and 90/135 at 2×. Absolute peaks were 393,296 KiB Lisp and 111,820 KiB C.
These diagnostics leave the frozen Suite v1 score unchanged.

## P03 short probe measurement sensitivity

On the million-row forced composite index, changing what happened
between identical queries changed the CPU charged to the Lisp backend.
Each cell is median backend µs/query across ten 40-query blocks
(five selectivities, forward and reverse mode order). Every result
was checked. Client and server shared CPU 11.

| Between queries | LIMIT 10 | LIMIT 100 |
|---|---:|---:|
| Nothing | 115 | 138 |
| Read process counters | 131 | 147 |
| Sleep 1 ms | 131 | 155 |
| Request allocation and GC counters via the control REPL | 305 | 319 |

A separate interleaved single-query run measured 277/294 µs with
capture and 283/295 µs without it. Idle median CPU was zero. The
uncaptured requests in that run were adjacent to captured requests.
These controls show sensitivity to intervening activity. They do
not isolate a parser cost or justify subtracting a fixed amount
from individual timings. Compare isolated blocks on both engines
before attributing the remaining gap. Suite v1 is unchanged.

In the same checkout, forcing revalidation to reject an ordered index
returned 4900 first instead of 5099 for an unbounded descending scan.
Restoring the sort above projection produced all 200 expected rows
both directly and in a subquery. LIMIT 7 also matched. This simulates
the fallback decision without racing concurrent DDL. The initial
composite fixture already had a sort and could not exercise the bug.
Scripts, logs and summary are in
`../pg-ha-artifacts/pg-order-fallback.uflMkI` relative to the repository.

## P03 isolated short probes

At `b70340da5fd`, three fresh server pairs ran the million-row
composite-index workload on CPU 11. Measurement order alternated.
Both engines discouraged sequential scans. C initially chose a bitmap
scan and sort for a narrow range, so this diagnostic also disabled
bitmap scans on C. EXPLAIN checked both endpoints of each series.
These results describe ordered access with a fixed plan shape.
They do not measure natural plan selection or change Suite v1.

Each of the five selectivities ran fixed, changing, changing and
fixed blocks. Each block warmed up with 40 queries and measured 160
with server CPU snapshots at the boundaries. Changing blocks cycled
40 lower bounds in steps of two, keeping the upper bound and every
returned row fixed. All rows were checked. Each pair compares the
two block means per engine for one sample and selectivity. Times are
median µs per query. Ratios are medians of paired ratios.

| LIMIT | Bounds | C | Lisp | CPU ratio | ≤3× | ≤2× |
|---|---|---:|---:|---:|---:|---:|
| 10 | Fixed | 63.89 | 120.73 | 1.81× | 14/15 | 13/15 |
| 10 | Changing | 67.54 | 148.06 | 2.28× | 14/15 | 4/15 |
| 100 | Fixed | 83.26 | 143.75 | 1.69× | 15/15 | 15/15 |
| 100 | Changing | 81.95 | 175.71 | 2.08× | 15/15 | 3/15 |

Both 3× CPU misses were at 5,000 basis points. One Lisp block in each pair
took 346 or 397 µs/query while its counterpart took 151 or 130.
No GC probes ran within these blocks, so their cause is unconfirmed.
RSS growth over each engine's ready resident size passed 60/60 at
3× with a maximum ratio of 2.41×. Absolute high-water marks including
setup were 320,724 KiB Lisp and 81,352 KiB C.

On another fresh pair, individual CPU snapshots bracketed each query.
For each selectivity and bounds mode, C ran two plain blocks. Lisp ran
plain, no-op control and allocation control blocks in forward and reverse
order. Each block contained 40 queries. The control client completed
before the first snapshot. The table gives the median of five selectivity
medians in µs. Each selectivity median covers 80 requests.

| LIMIT | Bounds | C plain | Lisp plain | Lisp after NIL | Lisp after allocation and GC read |
|---|---|---:|---:|---:|---:|
| 10 | Fixed | 73.7 | 137.7 | 283.7 | 282.6 |
| 10 | Changing | 68.3 | 167.7 | 338.4 | 337.1 |
| 100 | Fixed | 87.5 | 158.4 | 301.3 | 297.5 |
| 100 | Changing | 85.3 | 188.2 | 350.9 | 354.9 |

All 20 plain Lisp medians passed 3× C. Both control variants missed
all 20. The no-op request reproduced the slowdown without reading
allocation counters.

[OwnedLisp.control](t/command-complete.py) starts an SBCL client
for every request. A third experiment on a fresh pair held the bounds
fixed and compared that client with two controls. One launched SBCL
with an empty script on the same core without contacting the server.
The other sent the same allocation and GC form directly over a Unix
socket and verified the reply. Each mode ran eight queries per
selectivity in forward and reverse mode order after five warmups.
Values are median server µs over 80 individual queries per cell.

| LIMIT | C plain | C after empty script | Lisp plain | Lisp after empty script | Lisp direct socket | Lisp standard client |
|---|---:|---:|---:|---:|---:|---:|
| 10 | 84.6 | 185.4 | 139.1 | 288.7 | 145.9 | 291.4 |
| 100 | 93.3 | 193.0 | 145.2 | 307.0 | 161.9 | 303.1 |

Launching an unrelated process reproduced most of the penalty on Lisp
and roughly doubled C CPU too. The client itself was outside the measured
interval. This experiment does not identify which hardware or scheduler
state changed. For future supplemental comparisons, collect allocations
separately or use a direct socket. Retain the original single-query
figures and frozen runner. The archive
`../pg-ha-artifacts/pg-isolated.ZOYwQF` contains the three experiments,
the initial bitmap plan rejection, raw records and summary scripts.

## P03 range matrix with direct counters

The [supplemental runner](t/range-reference.py) reads allocation and
GC counters over the server's Unix socket. This avoids launching the
SBCL client immediately before a timed probe, the source of interference
in the [short-probe experiment](#p03-isolated-short-probes). Both
counter requests remain outside the CPU snapshots. The report checks
the transport in each record to prevent mixing measurement methods.
Use the archived runner revision to report older unmarked JSONL files.
Suite v1 and its runner are unchanged.

At `b934b52a9bc`, three fresh pairs on CPU 6 alternated engine order.
Each built the million-row table and ran the original three scan
variants, five selectivities and three limits. Each phase checked the
plan, warmed up once and verified every row in both executions.
Indexed variants discourage sequential access. CPU and RSS growth
counts below are individual pairs. Allocation is the median per Lisp
query across the variant. Absolute peaks include setup.

| Scan | CPU ≤3× | CPU ≤2× | Worst CPU | RSS ≤3× | RSS ≤2× | Worst RSS | Peak KiB Lisp / C | Allocated bytes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Sequential | 42/45 | 23/45 | 3.327× | 45/45 | 45/45 | 0.662× | 190,920 / 60,640 | 680,496 |
| Equality | 45/45 | 35/45 | 2.997× | 45/45 | 45/45 | 1.936× | 291,576 / 82,444 | 8,187,088 |
| Bounded | 42/45 | 35/45 | 3.169× | 45/45 | 0/45 | 2.657× | 382,876 / 99,664 | 131,152 |

All 45 paired CPU medians met 3×. Individual CPU passed 129/135 at
3× and 93/135 at 2×. The three sequential misses were in sample two.
The three bounded misses were short probes at one or ten basis points.
None of the six recorded GC CPU. Across all Lisp samples GC consumed
33.41 ms. No timed bounded query raised the existing high-water mark.
Measure setup, builds and warmups separately before attributing the
bounded RSS gap to scan execution. These figures establish a baseline
with direct counters. Earlier runs also used different engine revisions.
The records and scripts are in `../pg-ha-artifacts/pg-range-isolated.RwGydJ`.

## P03 and P04 grouped index builds

A stage profile on `8ecefc35e5d` measured Lisp high-water marks of
160,468 KiB ready, 190,496 after loading, 295,036 after building the
tenant index and 383,856 after building the composite index. The
composite build allocated 16.70 GB. The composite query stage, including
30 queries, 15 EXPLAINs and control work, allocated 2.88 MB.
C spent 166 ms building that index, Lisp 9,787 ms.
Build time is separate from the query scores.

Like [C nbtree](../backend/access/nbtree/nbtsort.c), the
[builder](backend/access/btree/btbuild.lisp) can order incoming keys
before filling leaves. Lisp uses the existing bounded batch of up to
256 rows. For unordered nonunique keys, a stable sort preserves heap
TID order on ties. The writer routes the batch one level at a time,
reusing branch reads and one spill buffer. It releases reads before
inserting. A full insertion descent discards the remaining leaf hints
because a split can move their targets. Dense posting builds retain
their packing path. Unique builds retain their original check order.

The first experiment sorted by destination after routing each key
independently. Repeated reads of spilled branches raised allocation
to 23.36 GB. A single scratch page reduced it to 1.76 GB, but the
writer still descended for every row. Routing sorted keys together
reduced branch reads as well.

Three fresh pairs on CPU 11 alternated the parent functions and
grouped builder. Both built the single-column index, verified the
15 indexed ranges, dropped it and repeated with the composite index.
The table gives medians per arm and medians of paired changes.

| Composite build | Parent | Grouped | Change |
|---|---:|---:|---:|
| Server CPU (s) | 10.289 | 6.653 | −37.46% |
| Allocation (GB) | 16.697 | 1.643 | −90.16% |
| GC CPU (ms) | 878.25 | 99.62 | −88.91% |
| Peak growth from ready (KiB) | 222,884 | 150,212 | −32.61% |
| Absolute peak (KiB) | 386,424 | 310,556 | −19.86% |

All three composite pairs improved on each metric. The single-column
control used the existing posting path. Its allocation was flat and
CPU changed by +2.46% with mixed signs. The first parent server
started at 196,744 KiB, the other five near 160,000 KiB.

The full P03 matrix passed 132/135 CPU pairs at 3× and 85/135 at
2×, versus 129 and 93 previously. All 45 CPU medians met 3×.
Sequential, equality and bounded CPU passes at 3× were 45, 44 and
43 of 45 respectively. RSS growth passed 135/135 at 2×, up from
90/135. Peak KiB were 346,536 Lisp and 111,444 C. Sample two started
at 275,924 KiB on Lisp, so its growth ratio had an unusually high
baseline. Samples one and three started near 160,000 KiB with worst
RSS ratios of 1.939× and 1.935× across all variants.

The P04 matrix passed 111/114 CPU pairs at 3× and 56/114 at 2×.
All RSS pairs passed 2× with absolute peaks of 172,276 / 31,412 KiB.
One server exited during startup. The run kept the first 18 complete
pairs, resumed at the next pair and passed the full report validation.
The only CPU median above 3× was the full expression build at 1%
selectivity (3.294×). Twelve alternating pairs on this increasing
input showed +5.25% CPU (`first/full.log` in the archive).
Checking every key for disorder duplicated
comparisons in the rightmost writer.

The final gate samples the first 16 adjacent comparisons. Missing
disorder later in a batch just keeps the original insertion order.
The P03 composite input descends at its third key in each batch,
so both gates choose the grouped writer. The matrix and paired build
results above precede this gate adjustment. On the final version,
12 expression build pairs measured +0.65% median CPU with mixed
signs. A separate C comparison of all four full expression cases
passed 36/36 at 3× CPU and 2× RSS growth. It does not replace
the 114-pair result.

The 13 existing 4,000-row controls each ran four ABBA blocks. Shuffled
and descending bigint builds saved 27.47% and 11.73% CPU at the cost
of 5.23% and 3.34% more allocation. Building on the 100 repeating
buckets saved 6.82% CPU and 1.20% allocation. A separate million-row
recovery check observed 3,907 grouped batches and reads from spilled
pages. All 15 bounded plans and results passed after immediate stop
and restart. The local archive is `../pg-ha-artifacts/pg-range-build.SWTatq`.

## P03 fixed-width composite builds

A profile at `5ce1ee2bda7` measured 6.26 s of CPU inside the million-row
composite build. Batch insertion consumed 5.67 s, including 5.22 s
in the writer after sorting and routing. Heap scanning and key
preparation outside those batches allocated about 450 MB.

The [index builder](backend/executor/exec_index_build_scan.lisp) can read
the required fields directly from a canonical fixed-width heap row.
It binds field readers and destination offsets in index order and
writes the existing B-tree component encoding into one retained vector.
Rows with NULLs, a nonzero xmax or a different layout still use the
heap decoder. Unsupported codecs and composite expressions defer at
setup. As in [C index builds](../backend/access/nbtree/nbtsort.c),
the heap scan still decides which versions to retain.

The [timestamp fixture](t/btree-range.py) and five variations each
used 16,000 rows on CPU 9. After one warmup pair, eight pairs alternated
the parent and current reader in one server. Each build was followed
by an ordered lookup, row verification and index drop. All 96 follow-up
lookups used an index scan. Changes are medians of paired percentages.

| Key or row layout | Build CPU ms before / after | CPU change | Allocation change | Lower CPU |
|---|---:|---:|---:|---:|
| Integer and timestamp | 22.95 / 16.14 | −32.13% | −44.31% | 8/8 |
| Smallint and bigint | 22.02 / 14.82 | −35.30% | −44.25% | 8/8 |
| Every seventh bigint NULL | 26.83 / 18.11 | −33.42% | −35.13% | 8/8 |
| Partial index on one tenant | 8.25 / 2.32 | −71.56% | −75.23% | 8/8 |
| Single bigint | 7.77 / 8.02 | +2.45% | +0.06% | 4/8 |
| Additional varchar(127) column | 23.92 / 25.04 | +2.66% | −0.05% | 4/8 |

An earlier version added a callback to the singleton path and measured
+9.56% CPU there. The final code keeps the direct singleton encoder.
Before this adjustment the full supplemental range matrix passed all
45 CPU medians, 131/135 CPU pairs at 3×, 92/135 at 2× and 135/135 RSS
growth pairs at 2×. Absolute peaks were 312,604 / 111,616 KiB.

On CPU 11 three fresh pairs compared the final code with the parent
reader. Each built the single-column and composite indexes in sequence
and verified all 15 plans and results per index. Composite CPU fell in
all three pairs (6.36 to 6.00 s per-arm medians, −7.72% paired).
Allocation fell 23.36% from 1.643 to 1.259 GB. GC CPU fell 22.79%
to 69.44 ms. Median growth from ready was 148,768 / 148,024 KiB and
median absolute peaks were 309,012 / 308,200 KiB, parent / current.
The single-column control measured +0.83% CPU and flat allocation.

After an immediate stop and restart, all 15 bounded plans and results
passed. A separate count showed 332,014 TIDs inserted in checked runs,
4,485 in rightmost runs and 663,501 individually. A full insertion
descent invalidates the batch's remaining hints. The CPU profile recorded 222 of 1,600
samples in read, 97 in seek and 90 in write. See
`../pg-ha-artifacts/pg-composite-reader.uOb7Lg` for the raw comparisons,
profiles, counters and tests.

## P03 refreshing sorted build routes

After a full descent the sorted build can recover the unwritten
suffix under the writer lock. The previous first and last leaf numbers
only indicate whether that suffix spanned several leaves. If so, the
writer reads the current root and routes the suffix again before
publishing any hints. The total number of keys rerouted per batch
cannot exceed the batch size. Ordinary insertion handles the rest,
including rightmost appends.

On the million-row composite build, 4,332 refreshes across 3,907
batches rerouted 696,169 keys. Checked runs wrote 927,799 TIDs,
rightmost runs wrote 1,288 and individually inserted TIDs fell from 663,501
to 70,913. The instrumented run checked every batch budget and all
15 bounded plans and results after immediate stop and restart.

Three alternating pairs on CPU 11 used fresh servers and the parent
writer from `7534e8addfc`. Each arm built both indexes and verified
15 plans and results per index. Composite CPU fell in all three pairs
(5.90 to 3.24 s per-arm medians, −45.06% paired). Allocation fell
17.96% from 1.259 to 1.033 GB and GC CPU fell 13.80% to 61 ms.
Median growth from ready was 146,208 / 146,716 KiB and absolute
peaks were 306,376 / 306,744 KiB, parent / current. Single-column
CPU measured +3.28% with flat allocation.

Refreshing single-leaf suffixes too had cost 13–14% on two small
builds. An experimental append shortcut still slowed all eight
timestamp pairs. Neither version shipped. The final code repeated
the six 16,000-row controls above. All 96 ordered lookups used the
index and returned the expected rows.

| Layout | Paired CPU change | Allocation change | Lower CPU | Refreshes in one instrumented build |
|---|---:|---:|---:|---:|
| Integer and timestamp | −14.54% | −0.18% | 7/8 | 14 |
| Smallint and bigint | +3.15% | −0.49% | 3/8 | 14 |
| Every seventh bigint NULL | −8.37% | +0.67% | 6/8 | 32 |
| Partial | −2.65% | −0.94% | 4/8 | 0 |
| Single bigint | +10.72% | −0.12% | 3/8 | 0 |
| Additional varchar(127) column | +5.59% | −0.21% | 2/8 | 14 |

Small-build CPU changes remain uncertain, including a possible
varchar slowdown. The largest increase was on a control with zero
refreshes. Among 13 independent 4,000-row controls, shuffled bigint
saved 14.40% CPU (7/8) and 2.60% allocation. Other CPU changes
ranged from −5.15% to +8.78%.

The supplemental [range matrix](t/range-reference.py) passed 45/45
CPU medians and 133/135 CPU pairs at 3×, 86/135 CPU pairs at 2×
and 135/135 RSS growth pairs at 2×. Absolute peaks were 312,984 /
99,944 KiB (Lisp / C). The two CPU misses were sequential
`bp10_limit10` (1.999× median, 3.019× worst) and bounded
`bp1_limit100` (1.758× median, 3.414× worst). These figures measure
queries separately from construction. Suite v1 is unchanged.
See `../pg-ha-artifacts/pg-build-routing.rkpOWo` for raw pairs,
controls, crash checks, physical replay and logical replication.

## P03 adaptive posting batches

The [C bulk writer](../backend/access/nbtree/nbtsort.c) consumes
sorted tuples and emits completed pages. On the million-row P03
fixture, the Lisp writer at `c2bab0f3d9b` packed repeated tenants
within each 256-row batch, then revisited the same leaves in the
next batch. Process I/O counters recorded 4.73 GB read and 1.67 GB
written for the tenant index. These are bytes transferred through
system calls, including scratch traffic on the RAM filesystem.

An unconditional 4,096-row batch cut the tenant build from 3.37 to
0.66 s of CPU but pushed the composite build from 3.07 to 7.28 s
as splits invalidated routes. The [inserter](backend/executor/exec_index_build.lisp)
now expands the next batch only if packing halved the item count.
The cap is 4,096 rows or one row per 256 bytes of work memory,
whichever is smaller. At 64 KiB the ordinary 256-row batch remains.
An unpacked batch restores the original capacity. Unique builds
never expand.

| Million-row tenant build | Parent | Adaptive |
|---|---:|---:|
| Batches | 3,907 | 246 |
| Dirty references created | 258,652 | 23,814 |
| Spill writes | 196,404 | 14,439 |
| Spill reads | 568,072 | 43,002 |
| Median CPU | 3.744 s | 0.725 s |
| Median allocation | 5.798 GB | 0.752 GB |
| Median GC CPU | 347 ms | 63 ms |
| Median growth from ready | 130,716 KiB | 112,900 KiB |
| Median absolute peak | 290,816 KiB | 273,076 KiB |

Separate instrumented builds counted calls. The composite build
had identical counts in both versions, including 279,835 spill
writes and 476,981 spill reads. Three fresh CPU 11 pairs alternated
the parent and adaptive writer. Tenant CPU fell in all three pairs
(−82.38% paired median), allocation fell 87.02% and growth fell
13.38%. Composite CPU measured +2.59% with flat allocation. Both
arms checked all 15 plans and results per index. Six 16,000-row
controls each ran eight pairs after warmup. All 96 lookups used
the index and matched expected results. Paired CPU changes ranged
from −0.08% to +4.17%.

The supplemental query matrix passed 135/135 CPU pairs at 3×,
89/135 at 2× and 135/135 RSS growth pairs at 2×. Absolute peaks
were 286,340 / 99,632 KiB for Lisp / C. These measurements preceded
the removal of an unused vector resize at end of input. Suite v1
remains unchanged.

On the final code three fresh pairs timed construction directly
against C on CPU 11 with parallel query and maintenance workers
disabled. Both engines built the tenant index first, checked 15
plans and results, dropped it and repeated for the composite index.
The second peak thus includes the first build. Times and absolute
peaks are per-engine medians. Ratios are medians of paired ratios.

| Index | CPU ms Lisp / C | CPU ratio | Growth ratio | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|
| Tenant | 726 / 223 | 3.113× | 1.317× | 272,652 / 99,980 |
| Tenant and ID | 3,402 / 294 | 11.557× | 1.114× | 284,744 / 126,460 |

All six builds missed 3× CPU and passed 2× growth. Among the 13
4,000-row controls, CPU changes ranged from −7.57% to +5.24%.
Four and eight repeated keys saved 14% and 24% allocation but
measured +2.83% and +3.11% CPU respectively. All 15 tenant queries
passed after immediate stop and restart. Concurrent build contention,
physical replay and logical replication passed. The archive is
`../pg-ha-artifacts/pg-build-traffic.r32EAK`.

## P03 bottom-up CREATE INDEX

The [C loader](../backend/access/nbtree/nbtsort.c) streams sorted
tuples to a bottom-up writer. A trace at `040548c755f` showed that
ordinary Lisp CREATE INDEX used a new unpublished file, so it
missed the existing bulk writer for replacement forks. Ordinary DDL
now identifies that detached target explicitly. The writer still
checks the empty root under the relation lock, builds pages through
WAL and installs the root before catalog publication.

Plain distinct keys can use the resident writer. Larger nonunique
builds with fixed encoded width up to 24 bytes can use a single
merge pass. The [builder](backend/executor/exec_index_build_sort.lisp)
sorts bounded runs, writes checksummed keys and TIDs through the
query temp owner and uses the [merge iterator](backend/executor/exec_sort.lisp)
to feed leaves in key and physical TID order. A finite temp quota
disables the external path. A repeated key within a run or excess
fan-in returns to ordinary insertion before loading any leaves.
Concurrent index builds retain their original publication protocol.

At 4 MiB work memory the million-row composite index merged 16 runs.
Dirty references fell from 303,362 to 3,821 for 3,819 distinct pages.
Dirty-page spill writes fell from 279,835 to 3,312 and reads from
476,981 to 3,312. These counters exclude the separate sort files.
An injected error after writing the leaves left the index unpublished
and removed all runs. Retrying under the same name, stopping immediately
and restarting preserved all 15 bounded plans and results.

The first implementation slowed the nullable control 59% by sorting
the entire input before discovering duplicates. Sampling the first
32 keys lets interleaved repetitions reach the posting writer early.
On the six 16,000-row controls all 96 ordered lookups used the index
and matched the expected rows. Changes are medians of eight paired
percentages per layout after one warmup pair.

| Layout | CPU change | Allocation change | Lower CPU |
|---|---:|---:|---:|
| Integer and timestamp | −55.27% | −65.10% | 8/8 |
| Smallint and bigint | −58.61% | −64.80% | 8/8 |
| Every seventh bigint NULL | +1.72% | +0.10% | 4/8 |
| Partial | −2.10% | +0.16% | 5/8 |
| Single bigint | −42.43% | −57.86% | 8/8 |
| Additional varchar(127) column | −21.55% | −31.20% | 7/8 |

Three fresh pairs on CPU 11 compared the parent and current writer.
The composite build saved 82.32% CPU (3.554 to 0.670 s per-arm
medians), 84.01% allocation (1,033 to 165 MB) and 79.06% GC CPU.
Growth from ready rose 4.68% (119,272 to 124,240 KiB). Absolute
peaks rose from 279,436 to 284,456 KiB. Tenant CPU changed −0.99%
with flat allocation.

Three fresh pairs on CPU 12 compared construction with C under the
same protocol as the preceding section. All composite CPU pairs
passed 3× (2.026×, 2.080×, 2.381×). All tenant CPU pairs missed.
All six RSS growth pairs passed 2×.

| Index | CPU ms Lisp / C | CPU ratio | Growth ratio | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|
| Tenant | 761 / 217 | 3.305× | 1.313× | 272,372 / 99,944 |
| Tenant and ID | 659 / 295 | 2.080× | 1.109× | 284,192 / 126,340 |

The supplemental query matrix passed all 45 CPU medians. CPU pairs
at 3× fell from 135 to 131 of 135, while 2× passes rose from 89 to
94. The four misses were bounded probes with medians of 1.35–1.98×
and worst observations of 3.23–3.97×. No GC CPU was recorded in
those probes. All 135 RSS growth pairs passed 2×. Absolute peaks
were 284,460 / 111,420 KiB for Lisp / C. Suite v1 is unchanged.

To check the four misses, three fresh parent/current pairs ran all
15 bounded probes 12 times each after warmup. CPU fell in 33/45
paired groups (−4.01% median), including 10/15 at LIMIT 10, 10/15
at LIMIT 100 and 13/15 at LIMIT 10,000. Median allocation changed
+0.03%. This comparison leaves the single-query scores above intact.
The local archive is `../pg-ha-artifacts/pg-build-merge.yfLL5u`.

## P03 bottom-up posting lists

Like [C's bulk deduplication](../backend/access/nbtree/nbtsort.c),
the [private builder](backend/executor/exec_index_build_sort.lisp) can
now emit one key with many physical TIDs. The heap scan visits
blocks and offsets in order. Both sorting paths preserve this order
for equal keys. Each run covers a disjoint stretch of the heap, so
the first TID orders a complete posting against postings from other
runs. The spill checksum covers the count, key and all TIDs. Unique
and replacement builds retain their distinct-key check.

On the million-row tenant index the 16-run merge created 814 dirty
references for 812 pages. Relative to `0312aca1984` dirty-page spill
reads fell from 43,002 to 305 and writes from 14,439 to 305.
The composite build retained 3,312 reads and writes. These counts
exclude the temporary sort files.

Three fresh parent/current pairs on CPU 11 checked 15 plans and
results per index after each build. Tenant CPU fell in all three
pairs (0.746 to 0.259 s per-arm medians, −63.29% paired median).
Allocation fell 81.33% from 752 to 140 MB. GC CPU fell 44.71% to
39.83 ms. Growth from ready fell from 107,340 to 102,148 KiB and
absolute peaks from 267,648 to 262,388 KiB. Composite CPU measured
−2.80% paired with +0.12% allocation.

Three separate fresh pairs against single-worker C on CPU 12 used
the same build order as above. All six CPU pairs passed 3×, the
three tenant pairs passed 2×, and all six growth pairs passed 2×.
The ratios below are paired medians. Absolute peaks and times are
per-engine medians.

| Index | CPU ms Lisp / C | CPU ratio | Growth ratio | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|
| Tenant | 280 / 230 | 1.178× | 1.173× | 260,680 / 99,968 |
| Tenant and ID | 693 / 312 | 2.163× | 1.008× | 273,296 / 126,528 |

The nullable 16,000-row control improved in 8/8 pairs (−41.99% CPU,
−61.75% allocation). The other five controls ranged from −4.70% to
+5.78% CPU. All 96 ordered lookups used the expected index and
returned the expected rows. Among 13 independent 4,000-row controls,
the ordinary four-key build saved 15.90% CPU and 29.37% allocation.
Concurrent unique and wide-row builds measured +33.38% and +12.69%
CPU. In separate reversed-order confirmations they measured −0.93%
and −2.42%, each faster in 10/16 pairs.

On the supplemental query matrix, CPU passes at 3× moved from
131 to 130 of 135 and passes at 2× rose from 94 to 104. Of 45
medians, 44 passed. Bounded `bp10_limit100` measured 3.089×.
All 135 RSS growth pairs passed 2×. Absolute peaks were 274,820 /
99,892 KiB for Lisp / C. Suite v1 is unchanged.

Three fresh parent/current pairs repeated each of the 30 indexed
probes 12 times after warmup. Paired median CPU changed −1.18%
for tenant probes and +1.20% for composite probes. Summed CPU
fell 1.02% and 1.96% respectively. The missed composite probe
measured +2.84% paired with unchanged median allocation.

An injected failure after the tenant leaves were written removed
the runs and left the index unpublished. Retrying under the same
name, stopping immediately and restarting preserved all 15 tenant
plans and results. Insert, update, delete and vacuum then left
500,002 expected matches for tenant zero. Physical replay and
logical replication passed. The local archive is
`../pg-ha-artifacts/pg-build-postings.bxsAhO`.

## P03 packed equality cursors

The tenant equality scan over a million rows formerly allocated a
list cell per matching heap TID. Half the table belongs to tenant
zero. Like [PostgreSQL's page reader](../backend/access/nbtree/nbtreadpage.c),
the [cursor](backend/access/btree/btequal.lisp) saves matching positions
before releasing the leaf. It keeps a single match as an integer and
copies duplicate runs as six-byte TIDs into reusable storage bounded
by one page. Detached scans copy only the unread suffix. A cold scan
with just two duplicates can pay more for the buffer than for two cells.

The supplemental P03 matrix used five selectivities, three limits
and three measurements per plan. Results and plans were checked.
RSS growth uses each server's own ready measurement. Absolute peaks
are Lisp and C in KiB.

| Revision | CPU medians ≤3× | CPU pairs ≤3× | CPU pairs ≤2× | RSS growth ≤2× | Absolute peaks |
|---|---:|---:|---:|---:|---:|
| c7bf957352e | 45/45 | 132/135 | 94/135 | 135/135 | 264824 / 111612 |
| Packed | 45/45 | 131/135 | 104/135 | 135/135 | 263184 / 99660 |

Equality passed 45/45 in both runs. Its median allocation fell from
8,187,792 to 196,352 bytes and total measured GC CPU from 32.963 ms
to zero. Bounded scans passed 42/45 both times. One sequential
sample exceeded 3× in the second run.

Switching cursor implementations in one server over three ABBA
blocks reduced allocation in all 90 equality pairs (median −97.6%)
and CPU in 71 (median −3.8%). Bounded control CPU moved −0.35%.
Independent smallint, bigint, nullable and wide-row controls used
less memory allocation in 48/48 pairs (median −30.85%) and less
CPU in 39/48 (median −2.66%).

P05 lateral and parameterized index controls passed 6/6 at 3× CPU
and 2× RSS growth (peaks 160644 / 19912 KiB). All 19 P08 point
jobs together passed 108/114 at 3× CPU, 71/114 at 2× CPU and
114/114 at 2× RSS growth (peaks 206708 / 50816 KiB). All six CPU
misses were UUID pipeline depth 32, with hit and miss medians of
4.26× and 3.60× C. Four same-server ABBA blocks showed no cursor
regression (old to new median hit CPU 40.28 to 40.14 ms, miss
34.15 to 33.19 ms). The cause remains unresolved. These diagnostics
leave the frozen Suite v1 score unchanged.

Strict compilation, 2,509 unit tests, 1,177 legacy checks and 32
physical detachment tests passed after replacing three stale list
fixtures with real leaves. Index scan regression, stress, concurrent
uniqueness, portal snapshots and spilled cursor parking passed.
Parking needed a canonical temporary path for its spill check.
The local archive `../pg-ha-artifacts/pg-range-tids.Bj5cow` retains
the initial failures and corrected logs under `validated/` for the
unit and legacy runs.

## P03 ordered range planning

[PostgreSQL's index planner](../backend/optimizer/path/indxpath.c)
considers restriction clauses and ordering for each index. The
[Lisp planner](backend/executor/exec_scan_paths.lisp) can reuse an
unordered scan's static range for the same index, with private order
flags. Runtime ranges still rebuild because they can carry lateral loop
estimates. An ordered candidate that already beats the input cost
also beats that input plus a sort. Later candidates compete against
the winner. Other cases still estimate sort CPU and spill I/O.

For 100 indexed queries the trace showed 200 → 100 range constructions,
300 → 100 scalar bounds estimates and 100 → 0 sort cost estimates.
Scan filter costing stayed at 400 calls. In 162 comparisons against
`3d09cebb630`, plans and rows matched across one composite index, an
additional single-column index and a third partial index.

On CPU 9 each block alternated new, parent, parent, new on 16,384 rows.
The main cases ran 100 queries per arm and the indexed controls ran
120. Changes are medians of paired differences. Indexed CPU fell in
31/42 pairs and allocation in 41/42.

| Case | Pairs | CPU change | Allocation change |
|---|---:|---:|---:|
| Indexed composite | 10 | −7.53% | −5.00% |
| Smallint prefix | 8 | −5.01% | −5.19% |
| Bigint prefix | 8 | −4.17% | −4.96% |
| Additional lower bound | 8 | −1.72% | −5.87% |
| Nullable prefix | 8 | −1.72% | −4.44% |
| Sequential composite | 10 | +0.85% | +0.04% |

Fresh C pairs for the indexed case measured 3.020×, 2.976× and 2.397×
CPU. The sequential median was 2.747×. Five of six CPU pairs met 3×
and all six RSS growth pairs met 2×. Absolute peaks reached 166,148 KiB
on Lisp and 29,808 KiB on C. The plans remained an index scan on Lisp
and a backward index-only scan on C. This diagnostic leaves Suite v1
unchanged. Local archive `../pg-ha-artifacts/pg-range-fetch.sFIZNC`.

## P03 fixed-prefix integer filters

The sequential profile on `21ba91ef50a` showed that the adaptive filter,
column predicate and scan wrapper together took about 15% of CPU samples.
The filter now binds the heap reader and offset once and checks the tuple
boundary inside the comparison. It can only reject rows. Survivors and
rows with NULL bitmaps still go through ordinary qualification.

On CPU 9, ten alternating pairs of 100 queries over 16,384 rows reduced
sequential median CPU from 111.43 to 97.85 ms. The median paired change
was −12.53% with ten wins. Allocation stayed near 14.88 MB per batch.
The indexed control split 5/10 at +0.55%. Across eight pairs each,
smallint and bigint reduced CPU by 14.02% and 13.65%, respectively.
Setting every fifth key to NULL saved 4.64% against the previous reader
on the same data. An always-true first comparison split 4/8 at +0.29%.
P02 scan controls across four modes changed by −0.77% to −2.47%.

Three fresh C pairs per plan measured sequential CPU at 2.56–2.63×
and indexed CPU at 2.68–3.16× (median 2.95×). Five of six CPU pairs
met 3×. All six RSS growth pairs met 2×. Maximum growth above ready
was 6,036 KiB for Lisp and 15,552 KiB for C. Absolute peaks were
164,444 and 29,996 KiB, respectively.

Local archive `../pg-ha-artifacts/pg-range-plan.OS87cU` contains
`ihabpol` (final comparison), `ihabhold`, `ihabscan` and `ihref`.
The strict build, legacy tests, 2,426 Rove test groups, index regression
and streaming joins passed. Checks against C covered 22 SQL results
and 48 EXPLAIN pairs.

## P03 early integer rejection

The [scan executor](backend/executor/exec_scan_scalar.lisp) can now reject a
visible tuple when its first integer comparison is false. Like
[ExecScanExtended](../include/executor/execScan.h), it tests the filter
before projection. It also avoids decoding unrelated fields on rejected
rows. A NULL bitmap or unsupported layout sends the tuple through ordinary
decoding. Survivors recheck the first comparison with a bound operator
and evaluate the remaining terms in order. A NULL operand requires the
original expression so the right side still runs.

On CPU 9, six alternating pairs used the old and new filter constructors
in the same server. Each batch executed the existing composite range query
100 times over 16,384 rows. The sequential plan improved in all six pairs.

| Median per batch | Old | New |
| --- | ---: | ---: |
| Sequential CPU | 673.36 ms | 114.35 ms |
| Sequential allocation | 272.75 MB | 14.86 MB |
| Sequential GC CPU | 26.99 ms | 1.62 ms |
| Sequential wall | 703.65 ms | 136.68 ms |
| Indexed CPU | 19.67 ms | 19.43 ms |
| Indexed allocation | 4.81 MB | 4.81 MB |

The indexed plan bypasses this code and won three pairs. A separate
regression check prepended `id >= 0` to the sequential query so every
row passed the first comparison. Interpreting that comparison again
cost 7.46%. Reusing the Top-N pause after eight consecutive survivors
reduced the overhead to 1.92%. Binding the row test as well reduced
CPU from 951.92 to 713.14 ms, winning six of six pairs.

Three fresh C pairs measured sequential CPU at 2.939×, 3.028× and 2.989×
and indexed CPU at 3.017×, 3.400× and 2.916×. Both cases remain open.
Absolute peaks were 309,128 KiB Lisp and 30,032 KiB C. The first
sequential sample overlapped a test rebuild in the shared compile cache.
Lisp was already at 281,296 KiB ready and reached its peak before timing.
Its RSS growth ratio was 1.88×. All other pairs were below 0.42×.
Local archive `../pg-ha-artifacts/pg-prefix-filter.T3APze` contains the
paired scripts, samples and profile. These diagnostics leave Suite v1
unchanged.

Verification covered a strict build, 2,411 Rove tests, 1,177 legacy
checks and 144 range queries against C including restart after immediate
shutdown. The TOAST test checks that a blocking sort fully fetches only
the surviving external value. Both Rove and a live SQL check exercised
division by zero after false and unknown left operands.

## P01 text COPY OUT

Like [CopySendEndOfRow](../backend/commands/copyto.c),
[exec-copy-to](backend/executor/exec_copy.lisp) reuses the row buffer
and sends one CopyData frame per row. SQL COPY OUT lets the socket buffer
fill between rows. CopyDone or ErrorResponse flushes the remaining bytes.
Replication keeps its existing flush behavior. The synchronous callback
borrows projected values until the next pull. Signed integers and unescaped
UTF-8 can use the DataRow encoders directly. The ordinary COPY writer
handles quoting, raw octets, NULL and buffer growth. The buffer retains
capacity for the largest row until the statement finishes.

On CPU 9 each batch copied 2,048 rows three times. Ten alternating pairs
on the same server switched between the old and new COPY functions with
the common protocol writer. The new sender won nine CPU pairs. Median
CPU fell from 15.29 to 4.12 ms, allocation from 6.12 to 1.19 MB and
wall time from 31.62 to 20.39 ms. Median GC CPU was zero for both.

Three fresh pairs measured COPY CPU at 3.213×, 3.078× and 3.223× C.
The [baseline](workload-reference.csv) was 12.61×. The independent
plain scan measured 1.49–1.64×. All six RSS growth ratios were below
0.15×. Absolute peaks across both cases were 158,856 KiB Lisp and
17,744 KiB C. These diagnostics leave Suite v1 unchanged.

A separate wire comparison matched C for every frame in the 2,048-row
batch, mixed integer widths, large and escaped text, sorted output,
computed expressions, an empty result and a set-returning function.
Both servers delivered a valid row before SQLSTATE 22012 and accepted
the next query. [copy-octets.py](t/copy-octets.py) checks completion,
error ordering and raw bytes. Local archive
`../pg-ha-artifacts/pg-copy-output.W8tG5Y` contains the comparisons.
The four COPY interop tests passed, including 100 generated encoding
trials. The full logical interop suite failed the same 11 tests on
`cbbfd6f1c53` and the candidate. The archive retains both failure lists.

## P02 instrumented aggregate scans

The [executor](backend/executor/exec_cursor_aggregate.lisp) can project one borrowed
integer column for several immediate, ungrouped aggregates. COUNT(*) also
works alongside these aggregates. With a fixed-width prefix and no NULLs,
the scan reads that field directly. Other layouts keep ordinary decoding.
The [per-node instrumentation](../backend/executor/execProcnode.c) model
still counts each visible row and includes the final pull in scan timing.

On CPU 9 the P02 query counted all rows and summed the first column
12 times over 2,048 rows. Ten alternating pairs on the same server
compared the previous and new aggregate input constructors.

| Mode | CPU before → after, ms | Allocation before → after, MB | Median CPU vs C | Worst CPU vs C |
| --- | ---: | ---: | ---: | ---: |
| Plain | 2.93 → 2.92 | 0.46 → 0.46 | 2.42× | 2.64× |
| Rows | 8.68 → 4.59 | 4.58 → 0.65 | 2.96× | 3.28× |
| Counters | 9.32 → 5.10 | 4.68 → 0.75 | 3.02× | 3.49× |
| Timing | 10.37 → 6.25 | 4.77 → 0.84 | 3.56× | 3.72× |

All 30 instrumented pairs improved. Plain execution bypasses the changed
path and won five pairs. Three fresh C comparisons per mode measured
RSS growth below 0.14× throughout. Absolute peaks were 159,376 KiB Lisp
and 17,812 KiB C. After extending the reader to fixed layouts, the
final A/B check won 27/30 instrumented pairs. Median CPU fell 48% for
rows, 45% for counters and 43% for timing. Plain CPU went from 2.88
to 2.96 ms, with three wins. All modes remain outside Suite v1 scoring.

Local archive `../pg-ha-artifacts/pg-instrumented-scan.yQdMth` includes
the results and an independent comparison of 16 SQL results and 30
EXPLAIN plans. It checks row counts, loops, timing and buffer counter
presence on the scan itself, including shared and different aggregate
inputs, NULLs, filters, empty tables and large text values.

## P02 shared integer transitions

The [aggregate iterator](backend/executor/exec_cursor_aggregate.lisp) can feed one
integer column to all plain transitions in descriptor order. It shares
the transition loop with the heap reducer. As in PostgreSQL's
[ExecBuildAggTrans](../backend/executor/execExpr.c), argument and
transition choices are bound before consuming rows. Origin capture,
TOAST context and statement statistics retain general evaluation. The
first pull checks for interrupts before initialization. Subsequent
physical heap pulls already check each line pointer and page boundary.

Five ABBA rounds on CPU 9 switched between the old and new iterator in
one server. Each batch ran 60 scans of 2,048 rows. Changes are medians
of ten paired differences as percentages of the old cost. The C ratios
use three fresh pairs per mode at the original repetition count.

| Mode | CPU ms before → after | CPU change | Faster pairs | Median × C | Worst × C |
|---|---:|---:|---:|---:|---:|
| Rows | 19.99 → 19.07 | −3.94% | 8/10 | 2.72 | 2.87 |
| Counters | 22.02 → 20.30 | −7.44% | 9/10 | 3.06 | 3.23 |
| Timing | 28.34 → 25.59 | −7.19% | 8/10 | 2.62 | 2.67 |

Median allocation decreased by less than 0.4% in each mode. Additional
row-counting runs with NULLs saved 10.34% CPU on smallint and 9.73%
on bigint, each faster in 8/8 pairs. Mixed columns and computed inputs
won 4/8 and 5/8 pairs with changes of −1.36% and −1.50%.

P01 memory scan measured 1.59× median and 1.64× worst. P02 plain
measured 2.37× and 2.62×. Overall 12/15 pairs met 3× CPU and 3/15
met 2×. All three counter pairs missed 3× despite the paired savings.
All RSS growth ratios were below 0.14×. Absolute peaks were 159,340 KiB
Lisp and 17,816 KiB C. These diagnostics leave Suite v1 unchanged.

All 22 SQL comparisons and 48 EXPLAIN checks matched C, including NULLs,
filters, empty tables and large text. The cancellation test covers both
polling and nonpolling input. Local archive
`pg-ha-artifacts/pg-scalar-transition.Jba0kt` includes the failed
smallint conversion setup and the corrected holdouts created directly
with their target types.

## P02 integer sort partitions

The [list sorter](backend/executor/exec_sort.lisp) follows the leading-key
partition strategy from [tuplesort.c](../backend/utils/sort/tuplesort.c).
Runs of at least 256 rows qualify when the first key contains only fixnums
and its maximum and minimum differ by at most 255. A fixed 256-slot
directory groups the existing list cells. Each bucket retains the full
SQL comparator and sequence tie breaker. The original stable sort handles
unordered buckets and runs that fail the range check.

On CPU 9 five ABBA rounds switched between the original stable sort and
the new sorter in one server. Each batch ran 36 sorts on 2,048 rows.
Percentages are medians of the ten paired changes per mode. Median
allocation changes stayed within 0.13% in all four modes. The last two
columns use fresh C comparisons at the original P02 repetitions.

| Mode | CPU ms before → after | CPU change | Faster pairs | Median × C | Worst × C |
|---|---:|---:|---:|---:|---:|
| Plain | 52.30 → 44.55 | −14.60% | 10/10 | 1.96 | 2.10 |
| Rows | 42.65 → 37.45 | −12.75% | 9/10 | 2.44 | 2.97 |
| Counters | 46.63 → 38.70 | −17.15% | 10/10 | 2.52 | 2.68 |
| Timing | 53.86 → 48.12 | −11.38% | 10/10 | 2.72 | 2.85 |

P01 memory sort had a median of 1.82× and worst of 2.22×. Together
the 15 fresh pairs all met 3× CPU and 2× RSS growth. Four CPU pairs
met 2×. Maximum growth was below 0.13× C, with absolute peaks of
159,360 KiB Lisp and 18,352 KiB C. These supplemental checks leave
Suite v1 unchanged.

Eight additional pairs per query used varchar(127) payloads and 36
repetitions with row instrumentation. A smallint key with reversed ties
improved 9.39% and computed bigint ordering improved 1.51%. Wide keys
and NULLs fell back to the original sort and cost 2.32% and 1.82% more.
The 64 KiB external merge improved 0.61%. Changes on fallback and spill
were inconsistent across runs. Before adding interrupt polls, the short
NULL test cost 4.49% more and a 48-repetition check cost 0.19% more.

All 52 result comparisons and 48 EXPLAIN checks matched C. Three more
queries at 128 KiB matched C while tracing confirmed five qualifying
spill runs each. Cancelling during the range check left all 131,072 list
cells intact for a successful retry. The local archive is
`pg-ha-artifacts/pg-sort-partition.toQ2Gz`.

## P02 sort input decoding

The counters profile attributed 21% of CPU samples to heap deformation.
Like [slot_deform_heap_tuple](../backend/executor/execTuples.c), the scan
can use the known fixed prefix to find the final field. When the query
needs that field, including for a hidden sort key, allow the existing
inline reader. NULLs, compression and external storage still fall back.

On CPU 9, alternate the scan constructor from `21ea3fc3fe5` and the
candidate in five ABBA blocks per mode. Each batch executes the same
2,048-row query 48 times to amortize GC. All 40 paired batches used less
server CPU. Median GC CPU was 3.0–3.3 ms and allocation changed by less
than 0.1% in each mode. The separate key-vector experiment gave mixed
results and is excluded from these numbers.

| Mode | Old → new CPU ms | Reduction | Median × C | Worst × C | CPU pairs ≤3× |
|---|---:|---:|---:|---:|---:|
| Plain | 85.92 → 75.31 | 12.4% | 2.42 | 2.53 | 3/3 |
| Rows | 72.11 → 61.90 | 14.2% | 3.11 | 3.26 | 0/3 |
| Counters | 76.79 → 66.73 | 13.1% | 3.01 | 3.19 | 1/3 |
| Timing | 87.77 → 77.12 | 12.1% | 3.15 | 3.34 | 0/3 |

C ratios use separate fresh pairs with the original 12 repetitions.
All 12 RSS growth ratios were below 0.12×. Absolute peaks reached
159,372 KiB for Lisp and 18,352 KiB for C. Holdouts matched 16 SQL
results and checked 48 EXPLAIN pairs across bigint, text, varchar and
bytea with NULLs, mixed directions, hidden keys and LIMIT.
Local archive `../pg-ha-artifacts/pg-sort.hsOkBu` contains the profile,
experiments and final `hrfinal`, `hrfinalref` and `hrfinalwire` scripts
and logs. These diagnostics leave Suite v1 unchanged.

## P02 projected integer hash counts

Archive `pg-projected-count.hDKehV` compares with `c5b559e13a4`.
The [count-only reader](#p02-count-only-hash-joins) already skipped
payload decoding. It still built row buckets and returned one marker per
match when either input had other columns. For a single integer equality
between sequential scans, the [executor](backend/executor/exec_cursor_hash_count.lisp)
can feed projected keys into the resident frequency table and add a
bucket's multiplicity directly. NULLs count toward the scan cardinality
and never enter a batch. Noncanonical tuples use the scalar scan's
ordinary deformation path, including missing ADD COLUMN defaults.

As in [ExecHashTableCreate](../backend/executor/nodeHash.c), size
the table before building. Use a physical upper bound independent
of ANALYZE. For a projected key, even a tuple with no stored datum
could contribute. Require a power of two with at least one third of
its slots free. Keep oversized builds and planned spills on the
existing paths. INT2, INT4 and INT8 can join across widths. The
wide batch stores both signed words, including the low sign bit.
EXPLAIN observes whole scan operations and records their visible
row counts, as for the existing single-column counter.

Run `shipcampaign.sh` on CPU 9 with the 2,048-row P02 fixture. In each
mode, alternate the old and new dispatchers in five ABBA blocks,
48 queries per batch. The CPU and allocation changes below are medians
of the ten paired changes. The last two columns compare fresh batches
of 12 queries against C. The earlier qualification ran on CPU 11,
so the paired changes give the better estimate of the effect.

| Mode | CPU | Allocation | Prior median / C | New median / C |
|---|---:|---:|---:|---:|
| Plain | −57.00% | −28.87% | 2.996× | 1.373× |
| Rows | −56.56% | −21.60% | 2.180× | 1.074× |
| Counters | −55.45% | −18.14% | 2.148× | 1.018× |
| Timing | −65.31% | −17.24% | 2.044× | 0.782× |

CPU and allocation fell in 40/40 comparisons. Median elapsed time
fell 41.92% and total GC CPU moved from 7.39 to 7.28 ms. All 12
fresh pairs passed 2× CPU and 2× RSS growth. No measured fresh batch
recorded GC CPU. Peak / growth reached 160,348 / 416 KiB for Lisp
and 18,856 / 4,412 for C.

Before the empty-build fix, the unchanged P05.join subset passed
44/45 CPU pairs at 3× and 21/45 at 2×. All 15 medians met 3×.
One int4 right join took 3.398× with a 2.203× median. Its grouped
outer join uses the ordinary executor. Peak / growth reached
166,320 / 6,864 KiB for Lisp and 28,256 / 13,488 for C.
The P05 spill subset passed 27/27 CPU pairs at 2× with peak / growth
of 256,500 / 94,412 and 111,876 / 97,092 KiB respectively. All 72
growth pairs met 2×. These controls leave Suite v1 unchanged.

Like [ExecHashJoinImpl](../backend/executor/nodeHashjoin.c), skip
the probe scan if no build row supplies a non-NULL key. The first
version scanned the full probe in that case. The differential tests
now require zero probe loops after replacing all build keys with
NULL without refreshing statistics. Other cases cover signed extremes,
mixed widths, different column positions, duplicate keys, and both build
orientations. Strict compilation, 2,580 unit tests, 1,178 legacy
checks and the ten-type hash join comparison passed.

## P02 count-only hash joins

The counters profile attributed 20% of CPU samples to the canonical
heap reader. Both scans decoded text that neither the equality check
nor COUNT(*) needed. C's [create_hashjoin_plan](../backend/optimizer/plan/createplan.c)
asks for a narrow build input and a narrow probe input when batching.
For a single equality covering the whole join condition, pg-lisp now
requests only that slot from each sequential scan. The vectors retain
their original width for the hash table, outer joins and spill replay.
The instrumented join also reuses its output vector while counting.

On CPU 9, alternate the constructors from `d3529caca21` and the change
in five ABBA blocks per mode. Each batch executes the 2,048-row query
48 times. The candidate won 39/40 CPU comparisons. Median allocation
fell 77–82% and median GC CPU fell from 0–3.47 ms to zero in all modes.

| Mode | CPU ms before → after | Allocated MB before → after | Median × C | Worst × C |
|---|---:|---:|---:|---:|
| Plain | 32.67 → 24.48 | 13.95 → 2.88 | 2.67 | 2.68 |
| Rows | 37.22 → 28.36 | 21.17 → 3.80 | 2.44 | 2.46 |
| Counters | 43.50 → 32.98 | 21.96 → 4.60 | 2.38 | 2.43 |
| Timing | 52.05 → 40.67 | 22.51 → 5.13 | 2.37 | 2.44 |

Separate fresh pairs used the original 12 repetitions. All 12 passed
3× CPU and 2× RSS growth. None passed 2× CPU. Peak growth was 412 KiB
on Lisp in each mode by median, at most 0.107× C across pairs.
Absolute RSS peaks were 159,220 KiB for Lisp and 18,996 KiB for C.

After grouping the build-side swaps, repeat the comparison on the padded
FULL JOIN fixtures in [hash-join.py](t/hash-join.py) at 64 KiB work_mem.
Across two ABBA blocks of eight queries per batch, median CPU fell 43%
for bigint and 38% for varchar. All eight comparisons improved. The
regression suite checks COUNT(*) and EXPLAIN ANALYZE join cardinality
against C results for ten types in three memory and padding configurations.

Local archive `../pg-ha-artifacts/pg-join-input.qrrHDB` contains the
profile, paired measurements and checks. Suite v1 is unchanged.

## P01 grouped aggregation

The GroupAggregate profile on `4343bf81c39` attributed 20% of samples
to heap deformation and 12% to estimating spill value sizes. The transition
row already starts with the group keys. Sorting on its projected slots
avoids a second key vector. Origin capture still uses the metadata-bearing
sort. Plain grouped aggregates bind column positions up front and can
read just a fixed prefix from a sequential scan. Group comparisons visit
the least significant slot first, as in [ExecBuildGroupingEqual](../backend/executor/execExpr.c).

On CPU 9, five ABBA blocks compared 36 executions per batch over 2,048
rows. The projected sort alone saved 9% CPU. With the prefix scan it
saved 33%. Binding direct slots and comparing integer keys directly
brought the total reduction to 49%. After consolidating the iterator's
pending-row handling, a second comparison confirmed a 47% reduction
(59.65 → 31.77 ms). Both comparisons improved all ten pairs.

| Workload | Median CPU ms before → after | Allocated MB before → after | CPU wins |
|---|---:|---:|---:|
| P01 grouped count and sum | 60.31 → 30.83 | 29.27 → 10.41 | 10/10 |
| Two grouping keys including bigint | 41.17 → 25.78 | 12.31 → 5.20 | 6/6 |
| Varchar grouping key | 26.44 → 23.22 | 11.21 → 8.84 | 6/6 |
| Filtered count and expression sum | 38.46 → 33.84 | 11.30 → 8.93 | 6/6 |

Holdouts used 12 executions per batch and compared complete results.
Five grouped queries matched C at 4 MiB and 64 KiB work_mem. All five
spilled at the smaller budget and stayed in memory at the larger one.
The original P01 diagnostic uses three executions without warmup.
Fresh CPU ratios were 2.42×, 2.66× and 2.85× C, down from a baseline
median of 4.64×. RSS growth stayed below 0.11× C. Absolute peaks reached
158,956 KiB on Lisp and 18,416 KiB on C. The local archive
`../pg-ha-artifacts/pg-group-input.O5Oxzl` contains profiles, scripts,
logs and the patches for each stage. These comparisons are outside Suite v1.

## P02 resource events

PostgreSQL's [instrumentation](../backend/executor/instrument.c) takes
buffer and WAL snapshots on entry and adds the deltas on exit. The
[Lisp iterator](backend/executor/exec_cursor.lisp) used to compare seven
fields per pull. It now binds the active statement and node accumulators
for the duration of a pull. [Resource events](backend/utils/query-observation.lisp)
credit the statement and every enclosing node observing that same
accumulator. This makes each event proportional to active plan depth
and avoids counter snapshots on rows with no I/O. Timers still run on
each timed pull. Tests cover nested statement isolation, nonlocal exits
and counters crossing the fixnum boundary.

On CPU 9 five ABBA rounds switched the iterator and storage read functions
between `d0c870d6b94` and the candidate. Each pair used 2,048 rows and
60 queries for scans or 48 for joins and sorts. Changes are medians of
the ten individual paired percentage changes. Median allocation changes
were within 0.23%. The last two columns use three fresh C pairs per mode
at the original P02 repetitions.

| Workload | Mode | CPU ms before → after | CPU change | Faster pairs | Median × C | Worst × C |
|---|---|---:|---:|---:|---:|---:|
| Scan | Rows | 19.04 → 18.54 | −4.16% | 8/10 | 3.07 | 3.49 |
| Scan | Counters | 21.52 → 19.65 | −8.94% | 10/10 | 2.68 | 2.87 |
| Scan | Timing | 27.39 → 25.72 | −3.95% | 8/10 | 2.54 | 2.55 |
| Join | Counters | 30.10 → 27.21 | −9.72% | 9/10 | 2.05 | 2.05 |
| Join | Timing | 37.69 → 36.51 | −3.93% | 8/10 | 2.21 | 2.23 |
| Sort | Counters | 54.00 → 50.69 | −7.06% | 9/10 | 2.41 | 2.44 |
| Sort | Timing | 66.20 → 67.03 | −0.10% | 5/10 | 2.46 | 2.65 |

Rows-only sort and join measured 2.40× and 2.33× median. Overall 25/27
CPU pairs met 3× and one met 2×. Both misses were rows-only scans,
which skip resource collection with statement tracking disabled.
All 27 RSS growth ratios were below
0.14×. Absolute peaks were 159,248 KiB Lisp and 18,996 KiB C.
These diagnostics leave Suite v1 unchanged.

Separate parent and candidate servers on CPU 6 used 64 KiB work memory.
Across four pairs, counter mode changed −7.32% for scans, −2.41% for
external sorts and +2.93% for spilling grouped aggregates. Plain scans
cost 4.69% more. Longer batches of 360 scans and 100 aggregates over
eight pairs measured −7.31% and +0.65% with counters, −0.44% and −0.71%
without EXPLAIN. With statement tracking enabled on CPU 11, four pairs
per case saved 3.4–4.1% across plain and counted scans, sorts and
aggregates. Tracked indexed INSERT cost 1.39% more with one win.

All 14 comparisons of plan shape, rows, loops and seven resource fields
matched the previous accounting at 4 MiB and 64 KiB. They include
external sort, grouped aggregation, DISTINCT, windows and joins. The
C checks matched 22 SQL results and 48 EXPLAIN checks. The local archive
is `pg-ha-artifacts/pg-plan-charges.1gvk84`.

## P02 plan instrumentation

Profiles of the scan and sort attributed 5–6% of samples to adding
resource deltas. The iterator now skips unchanged fields, forwards the
call after the outer interrupt check and uses a direct pull when neither
timing nor resource tracking is active. Timed and counted pulls still
credit inclusive work on unwind.

Five ABBA blocks switched the iterator constructor between `e2ebf35fc22`
and the candidate in one server per workload. Each batch ran 60 queries
for scans and the join holdout or 36 for sorts, with 2,048 input rows.
The table gives median server CPU in ms and the number of faster pairs
out of ten in parentheses. Median allocation changed by less than 1%.

| Workload | Rows | Counters | Timing |
|---|---:|---:|---:|
| Scan | 20.65 → 19.64 (8) | 23.02 → 21.92 (9) | 28.22 → 26.75 (10) |
| Sort | 43.46 → 41.54 (7) | 47.53 → 44.07 (9) | 55.16 → 53.69 (8) |
| Join | 34.88 → 33.02 (9) | 40.00 → 36.71 (10) | 50.42 → 47.46 (10) |

Fresh C comparisons used the original P02 settings. In plain, rows,
counters and timing order, median CPU ratios were 2.59×, 3.11×, 3.01×
and 2.76× for scans and 2.41×, 2.75×, 3.02× and 3.06× for sorts.
CPU met 3× in 15/24 pairs. RSS growth stayed below 0.14× in all 24.
Absolute peaks reached 159,324 KiB for Lisp and 18,352 KiB for C.
Sixteen SQL results matched C and 30 paired EXPLAIN checks covered
child counters and timing. The local archive
`../pg-ha-artifacts/pg-plan-metrics.zu583o` holds the profiles,
scripts, logs and patch. These diagnostics are outside Suite v1.

## Shared page cache

### Page ownership in P05 scans and joins

Run `python3 -B src/lisp/t/scan-page-copies.py` with the test server
environment. This standalone diagnostic uses the existing P05 SQL and
checks the results on disposable single-client servers at 64 kB work_mem.
Each query runs warm after CHECKPOINT and again inside a transaction
after `UPDATE ... SET k = k WHERE k = 1`. The update leaves the answers
unchanged and ensures dirty pages are present. Loading alone left the
int4 scan entirely clean.

| Case at `c8c099787e5` | Acquisitions per query | Clean after checkpoint | Clean after update | Dirty after update |
| --- | ---: | ---: | ---: | ---: |
| int4_scan | 433 | 433 | 431 | 2 |
| mixed_scan | 217 | 217 | 215 | 2 |
| wide_left | 1,028 | 1,028 | 1,024 | 4 |

Across both stages all 3,356 normal pins returned the original page
vector and registered the borrow. A zero-page borrow limit forced
3,356 copies over the same queries. Neither mode retained pins after
the statement or issued direct buffer reads, spilled dirty-page
reads or physical page reads.
The wide join made another 170 clean metapage lookups per query for
the TOAST index. These decode scalar fields under the cache lock.
The counters cover page ownership at the buffer boundary, excluding
tuple decoding and result materialization.

The [frozen run](performance-v1-packed.csv) timed the uninstrumented
workloads separately. Each cell gives Lisp / C. CPU per query and
growth above each server's ready RSS are medians over three samples.
The last column reports the highest absolute RSS.

| Case | CPU ms/query | Growth KiB | Peak KiB |
| --- | ---: | ---: | ---: |
| int4_scan | 4.611 / 2.296 | 6,756 / 13,740 | 165,592 / 28,252 |
| mixed_scan | 2.274 / 1.367 | 2,464 / 11,656 | 161,296 / 26,360 |
| wide_left | 2.938 / 5.097 | 3,452 / 9,476 | 164,900 / 23,984 |

The separate P05 allocation diagnostic measured median Lisp allocation
of 37,440, 41,109 and 3,646,176 bytes/query respectively, with zero
recorded GC time. The historical wide join allocated 22.63 MB/query.
The ownership check rules out a full-page copy per pin on these warm
queries. It does not isolate the cause of the historical improvement.

### Buffer access microbenchmarks

Compare resident dirty hits, spilled dirty reads, warm clean hits, and large
streaming scans separately. Measure copies, physical reads, allocation,
retained page versions, WAL-lock wait and writer latency.

A local SBCL microbenchmark compared the existing owned buffer API with
scoped reads over the same relation. The warm working set was 32 pages and
the streaming working set was 2,048 pages. The clean cache held 512 pages.
The warm clean and resident dirty samples returned the shared vector on
every scoped read. The suspended scan test separately verifies retirement
and release of old page versions.

| Workload | Reads | Physical reads, owned → scoped | Bytes allocated per read, owned → scoped |
| --- | ---: | ---: | ---: |
| Warm clean | 64,000 | 64,000 → 0 | 16,495 → 96 |
| Streaming clean | 16,384 | 16,384 → 16,352 | 16,493 → 8,339 |
| Resident dirty | 16,000 | 0 → 0 | 8,256 → 49 |
| Spilled dirty | 16,000 | 0 → 0 | 24,767 → 16,560 |

The physical-read column counts relation reads. Each spilled dirty read
still reads its WAL scratch slot. In a separate run with two clean readers
and one staging writer, mean WAL mutex wait per acquisition fell from
6.88 to 0.90 microseconds for readers and from 7.71 to 2.13 microseconds for
the writer. Writer median staging latency was 2 microseconds in both
samples, and the 95th percentile fell from 53 to 23 microseconds.

## Query observability

### P01 — Statement statistics

Initial memory comparison used SBCL 2.6.10.334-ab0880140 and
`t/workload-memory.py --rows 2048 --repeat 3 --runs 3 --case point_reads --case scan --case sort --case mixed`,
once with `--statement-statistics` and once without it. Medians across fresh
servers are below. The short-query optimization target is under 5%
throughput loss with collection enabled.

| Workload | Tracked calls | Allocated bytes off → on | Peak RSS bytes off → on | Post-GC heap bytes off → on |
| --- | ---: | ---: | ---: | ---: |
| Indexed point reads | 192 | 12272576 → 12894688 | 114667520 → 115367936 | 47524656 → 47562016 |
| Aggregate scan | 0 | 4230640 → 4231232 | 106733568 → 106688512 | 47496416 → 47533616 |
| Sort | 0 | 6218112 → 6218032 | 108695552 → 108695552 | 47520560 → 47550320 |
| Four-client mixed read/write | 384 | 375916656 → 381088256 | 479100928 → 484274176 | 47846768 → 47853024 |

The initial aggregate scan and sort rows had no identity coverage.
Point reads took
68.5 → 75.8 ms per sample and mixed took 1.076 → 1.094 s.
Fixed-width hashing preserved the version-one query ID. In the REPL,
hashing a prebuilt point-read shape 10000 times reduced measured
allocation from 21917424 bytes to zero for that fixnum-valued query ID.
Five fresh-server point-read samples per mode measured 12272560 bytes
off and 12471552 bytes on, with 192 calls tracked per enabled sample.
The enabled allocation premium fell from 622112 to 198992 bytes.
Median elapsed time was 69.9 → 73.1 ms, about 4.5% lower throughput.
After adding ordered SELECT fingerprints, the three-sort sample
tracked all three calls. Across three fresh servers per mode, elapsed
time was 30.9 → 31.3 ms and allocated bytes were 6217952 → 6207408.
Peak RSS and post-GC heap each differed by less than 5 KiB in this run.
After aggregate fingerprints were added, the plain aggregate scan and
grouped aggregate each tracked all three calls. Median allocation was
4230480 → 4254784 bytes for the scan and 5938592 → 5939792 bytes for
the grouped aggregate. Peak RSS differed by less than 80 KiB for each.
The benchmark also reports process CPU time and client SQL throughput,
median latency, and p95 latency. CPU time has Linux scheduler-tick
resolution. Client latency spans each simple-query protocol round trip,
including transaction commands in the mixed workload. Peak RSS is
sampled every 5 ms. GC time covers the server workload window, with
forced heap snapshots outside that window.

A fresh off/on comparison after adding join, builtin, and set-operation
identities used three fresh servers per mode and the same workload
sizes as the initial run. Each cell shows the sample median, off → on.

| Workload | Tracked calls | SQL queries/s | Median / p95 latency (ms) | Server CPU (s) |
| --- | ---: | ---: | ---: | ---: |
| Indexed point reads | 192 | 2558 → 2695 | 0.374 / 0.577 → 0.360 / 0.459 | 0.04 → 0.04 |
| Aggregate scan | 3 | 458 → 461 | 2.006 / 2.555 → 2.042 / 2.518 | 0 → 0 |
| Sort | 3 | 98.9 → 93.4 | 9.997 / 10.510 → 10.660 / 10.880 | 0.01 → 0.01 |
| Four-client mixed read/write | 384 | 702 → 704 | 4.510 / 16.230 → 4.470 / 16.280 | 0.89 → 0.88 |

| Workload | Allocated bytes | Peak RSS bytes | Post-GC heap bytes |
| --- | ---: | ---: | ---: |
| Indexed point reads | 12268192 → 12466560 | 114651136 → 115003392 | 47518976 → 47590160 |
| Aggregate scan | 4230480 → 4254784 | 106704896 → 106647552 | 47514736 → 47522832 |
| Sort | 6217952 → 6207424 | 108605440 → 108556288 | 47484640 → 47523424 |
| Four-client mixed read/write | 380327456 → 378746672 | 483598336 → 482037760 | 47848176 → 47932000 |

All samples reported 0 ms median process GC time. The point-read
allocation premium was 198368 bytes (1.6%). Sort throughput moved
in opposite directions across runs of similar size, so the three-query
samples do not establish a steady-state throughput difference.
A later warm point-read run after the portal and statistics-store
fixes measured 46486176 → 47252944 allocated bytes, 149389312 →
150274048 bytes peak RSS, and 47658752 → 47701600 bytes post-GC
heap. It used three fresh servers per mode, 2048 rows, and 768
tracked calls per enabled sample, with planning tracking off.
The allocation premium was 1.65%. A concurrent unit-suite run
makes the elapsed-time comparison unsuitable for a throughput claim.
A separate warm run without the unit suite used four fresh servers
per mode in alternating two-server groups, with 1024 lookups per
sample. Median throughput was 2741 → 2597 queries/s (5.3% lower
with tracking), median client latency 0.351 → 0.372 ms, and p95
0.454 → 0.488 ms. Allocation was 61872456 → 62937392 bytes (1.7%),
peak RSS 164784128 → 165941248 bytes, and post-GC heap
47696136 → 47721968 bytes. This run is slightly above the 5%
short-query throughput budget.
In an isolated renderer check with prebuilt point-read tokens,
writing single-digit placeholders directly reduced median CPU time
per 100000 renders from 41.4 to 38.3 ms. Allocation stayed near
32 MB. This measures only the renderer.
A subsequent alternating off/on run after the renderer change used four
fresh servers per mode and 1536 warmed lookups per sample. The medians
were 2861 → 2580 queries/s (9.8% lower with tracking), 0.339 → 0.380 ms
client latency, 0.428 → 0.461 ms p95, and 0.295 → 0.320 s server CPU.
Allocation was 92796128 → 94402856 bytes (1.7%), peak RSS was
195796992 → 197328896 bytes, and post-GC heap was 47693168 → 47689416
bytes. Each enabled sample counted 1536 calls. Enabled throughput
ranged from 2058 to 2862 queries/s. The rerun still exceeds the
throughput budget and does not isolate the cost of the renderer change.
A separate SB-SPROF CPU run sampled 8000 warmed lookups per mode at
2 ms intervals. It collected 393 samples with tracking off and 416
with tracking on. The enabled profile attributed three inclusive
samples to query fingerprinting, two to representative text, and
one to the statistics store update. The sample counts do not isolate
a single hot tracking function. Server CPU time was 1.57 → 1.66 s.
A follow-up ran four fresh servers per mode with 1536 warmed point
reads per sample. In disposable servers only, the control REPL
substituted either the template's representative string or a fixed
query ID after setup. Both substitutions kept the statement store
active, and every sample counted 1536 calls with zero evictions.
Normal tracking, fixed text, and fixed fingerprint used median
allocations of 94402856, 93930160, and 93746552 bytes. Median
throughput was 2633, 2723, and 2778 queries/s, and server CPU was
0.310, 0.315, and 0.305 s. Peak RSS differed by under 0.3 MB and
post-GC heap by under 18 KB. These substitutions estimate the
individual costs on a single query shape. They do not qualify a
general-purpose replacement, and the elapsed-time effect is larger
than the CPU-clock difference in these short samples.
Short simple-query messages now defer normalization until a statistics
entry is missing. The renderer runs outside the shard lock, then
publication rechecks the key. Extended Parse and simple messages over
4096 characters render eagerly, bounding how much scanner input a
deferred renderer can retain. The store retains only bounded strings.
A Rove fixture checks that a repeat hit skips rendering and that a
reset during rendering permits publication into the current entry.
In the first four-sample rerun with 1536 lookups per sample, enabled
median allocation fell from 94402856 to 94003488 bytes after deferring
text. Every enabled sample still recorded all calls with zero evictions.
A second, balanced-order run used four fresh servers per mode and
2048 lookups per sample. Tracking off → on, median throughput was
2679 → 2691 queries/s, median latency 0.357 → 0.361 ms, p95
0.447 → 0.454 ms, and server CPU 0.405 → 0.415 s. Measured
allocation was 123634896 → 125209416 bytes (1.27%), peak RSS
226750464 → 228210688 bytes, and post-GC heap 47734712 → 47707840
bytes. The enabled samples all recorded 2048 calls and zero evictions.
The median met the 5% throughput budget in this run. Dropping the
first pair, which contained the slowest disabled sample, yields a
3.3% throughput loss with tracking enabled.
To exercise same-entry contention, `t/workload-memory.py --rows 2048
--repeat 24 --runs 3 --case concurrent_point_reads --warmup` ran the
same 1536 lookups across four connections. With tracking off → on,
median throughput was 3747 → 3691 queries/s, client median latency
0.877 → 0.907 ms, p95 2.049 → 2.039 ms, and server CPU 0.44 s in
both modes. Allocation was 93177088 → 94836784 bytes, peak RSS
196460544 → 198004736 bytes, and post-GC heap 47819376 → 47826496
bytes. The enabled runs recorded all 1536 calls and zero evictions.
In a separate probe run, a temporary nonblocking attempt counted 18
failed immediate acquisitions of the statement-update shard mutex
across 8000 measured and 64 warmup lookups (0.22%). The probe retried
through the blocking lock path and was omitted from timing samples.
A warmed 16384-row aggregate scan exercised 32 queries in three
fresh servers per mode. The serial case used `--case scan --repeat 32`
and the four-client case used `--case concurrent_scan --repeat 8`.
Tracking counted 32 calls with zero evictions in every enabled sample.
The medians below compare tracking off → on. Median process GC time
was zero throughout.

| Clients | Queries/s | Median / p95 (ms) | Server CPU (s) | Allocated bytes | Peak RSS bytes | Post-GC heap bytes |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 81.4 → 81.2 | 12.234 / 12.791 → 12.142 / 12.955 | 0.39 → 0.39 | 297240416 → 297305136 | 405155840 → 405200896 | 49483520 → 49452720 |
| 4 | 269.5 → 282.7 | 13.356 / 18.732 → 13.162 / 13.861 | 0.43 → 0.41 | 297670768 → 297683728 | 405913600 → 405893120 | 49574336 → 49669680 |

Warmed mixed read/write samples used `--rows 4096 --repeat 6 --runs 3
--warmup` with `--case mixed_serial` (one connection) or
`--case mixed` (four). Each sample ran 384 transactions with a point
SELECT and UPDATE in each, plus the transaction commands. Every enabled
sample recorded 768 calls and zero evictions. The fixture checked the
selected keys and verified the resulting group sum. The table reports
medians, tracking off → on.

| Clients | Queries/s | Median / p95 (ms) | Server CPU (s) | GC (ms) | Allocated bytes | Peak RSS bytes | Post-GC heap bytes |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 393.7 → 390.1 | 2.372 / 5.083 → 2.403 / 5.076 | 2.10 → 2.09 | 2 → 2 | 1454584240 → 1455514736 | 982302720 → 982401024 | 47909936 → 47935728 |
| 4 | 587.1 → 591.4 | 4.492 / 20.858 → 4.442 / 20.460 | 3.09 → 3.06 | 2 → 3 | 1388598128 → 1387877616 | 965054464 → 965181440 | 48210240 → 48212960 |

A separate enabled serial mixed run hit the 20000-sample cap of
SB-SPROF's allocation profiler. Among the captured replenishments,
the direct caller of the allocator was tuple construction in 24.5%,
heap tuple deformation in 23.9%, and byte-to-string decoding in
25.0%. The UPDATE candidate heap scan accounted for 86.8% of the
sampled stacks. The profile covers only part of the run. It identifies
candidate scanning and tuple decoding as the main opportunities in
the roughly 1.45 GB allocated by either serial mixed mode.
Source-free UPDATE and DELETE with a sole integer column equality
on a table with variable-length columns now screen visible tuples
before full deformation. The screen uses
the heap's existing single-column demand to skip unrelated varlena
decoding. Matching rows still run the normal predicate, and a changed
target version still runs the concurrent-update recheck. The narrow
deformation still walks the row and allocates a values vector, so
the benefit is greatest when many rows with variable-length data fail
the predicate.
Repeating the serial mixed benchmark on three fresh servers per mode
gave the following medians before → after the change.

| Tracking | Queries/s | Server CPU (s) | GC (ms) | Allocated bytes | Peak RSS bytes | Post-GC heap bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Off | 393.7 → 559.2 | 2.10 → 1.00 | 2 → 0 | 1454584240 → 297242624 | 982302720 → 416665600 | 47909936 → 48029008 |
| On | 390.1 → 517.3 | 2.09 → 1.11 | 2 → 0 | 1455514736 → 298299824 | 982401024 → 417460224 | 47935728 → 47998304 |
| Off, four clients | 587.1 → 638.0 | 3.09 → 2.04 | 2 → 0 | 1388598128 → 231306768 | 965054464 → 335204352 | 48210240 → 48195776 |
| On, four clients | 591.4 → 643.5 | 3.06 → 2.01 | 3 → 0 | 1387877616 → 233101232 | 965181440 → 337272832 | 48212960 → 48201440 |

The four-client rerun used the same fixture and sample count with
the variable-length-column guard in place. Each enabled sample still
recorded 768 calls with zero evictions. Rove checks visibility before
screening and full values on matches. The SQL wire fixture changes
a matching row's key in another transaction and verifies that the
blocked UPDATE leaves that newer version alone.

### P02 — Execution and activity diagnostics

A point-read rerun after adding sort metadata used three fresh
servers per tracking mode and 2048 warmed lookups per sample.
Tracking off → on, median throughput was 2686 → 2658 queries/s,
allocation 123649168 → 125196048 bytes, peak RSS 226631680 →
228241408 bytes, and post-GC heap 47722912 → 47731936 bytes.
Every enabled sample counted 2048 calls and zero evictions.

The memory benchmark's `--warmup` and `--explain-mode` options run the
same read-only queries through plain SQL or JSON EXPLAIN ANALYZE. The
EXPLAIN modes are `rows` (BUFFERS OFF, TIMING OFF), `counters`
(BUFFERS ON, TIMING OFF), and `timing` (BUFFERS ON, TIMING ON).
All use statement tracking off and suppress plan estimates. Compare EXPLAIN modes directly to
see the incremental instrumentation and reporting costs. Plain SQL
can send more data, particularly when returning the full sorted result.

With `--rows 2048 --repeat 12 --runs 3 --warmup`, the medians below
compare plain SQL, rows-only EXPLAIN, counters, and counters with timing
in that order. Each point-read sample ran 768 queries. The other samples
ran 12 queries each.

| Workload | Queries/s | Client p95 (ms) | Server CPU (s) |
| --- | --- | --- | --- |
| Indexed point reads | 2837 / 2332 / 2391 / 2508 | 0.433 / 0.512 / 0.501 / 0.463 | 0.16 / 0.16 / 0.18 / 0.17 |
| Aggregate scan | 535 / 458 / 490 / 471 | 2.143 / 2.631 / 2.367 / 2.424 | 0.02 / 0.02 / 0.02 / 0.02 |
| Sort | 102 / 335 / 332 / 319 | 10.464 / 3.346 / 3.444 / 3.350 | 0.04 / 0.03 / 0.04 / 0.03 |
| Join | 121 / 116 / 117 / 114 | 8.584 / 9.159 / 9.069 / 9.376 | 0.10 / 0.10 / 0.10 / 0.11 |

| Workload | Allocated bytes | Peak RSS bytes |
| --- | --- | --- |
| Indexed point reads | 46572512 / 50843552 / 60022560 / 62583296 | 149426176 / 153718784 / 162930688 / 165478400 |
| Aggregate scan | 14396864 / 14462464 / 14586832 / 14656192 | 117219328 / 117334016 / 117493760 / 117563392 |
| Sort | 22321280 / 18374448 / 18526464 / 18562432 | 125173760 / 121114624 / 121225216 / 121303040 |
| Join | 39373616 / 39542352 / 39750064 / 39812144 | 142282752 / 142462976 / 142684160 / 142761984 |

Median post-GC heaps differed by less than 40 KiB across modes for each
workload. Median process GC time was 0 ms. Counters added 9179008
allocated bytes over rows-only EXPLAIN for the point-read sample.
SB-SPROF attributed 16.8% of sampled allocation to JSON plan
formatting. Writing the seven fixed resource labels as JSON syntax
reduced the counters sample from 60022560 to 59907248 allocated
bytes. This recovered 115312 bytes of the measured premium.
Reserving capacity once for each encoded frontend field and then
copying it in bulk reduced the same sample to 57464288 allocated
bytes and 160432128 bytes peak RSS. This recovered another 2442960
allocated bytes and 2412544 bytes peak RSS. Median elapsed time was
331 → 330 ms for the two runs after the JSON label change.
A later warmed 12-sort rerun on the projected-row path measured
18390144 allocated bytes with rows only, 18488448 with counters, and
18521024 with timing. Peak RSS ranged from 121262080 to 121372672
bytes, and post-GC heap from 47592592 to 47656672 bytes. These samples
used the default work-memory budget and overlapped the unit suite.

The same four-client point-read workload compared the EXPLAIN modes
with tracking off. Rows only, counters, and node timing respectively
used 101799968, 116449200, and 121961824 allocated bytes. Peak RSS was
205160448, 219783168, and 225198080 bytes, and post-GC heap ranged
from 47755360 to 47797392 bytes with 0 ms median GC time. Throughput
was 3947, 4118, and 4072 queries/s, median latency was 0.726, 0.669,
and 0.702 ms, and p95 was 2.106, 2.064, and 2.050 ms. Server CPU
time was 0.43, 0.42, and 0.44 s. These three samples per mode show
stepped memory costs with throughput varying across the modes.

The warmed 16384-row scans also ran all three EXPLAIN modes with
tracking off. Each series is rows only / counters / counters with
node timing, with 32 queries per sample and three fresh servers per mode.
Median process GC time was zero in all six cases.

| Clients | Queries/s | Median client latency (ms) | Client p95 (ms) | Server CPU (s) |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 80.0 / 78.0 / 76.6 | 12.442 / 12.766 / 13.021 | 13.113 / 13.284 / 13.769 | 0.39 / 0.40 / 0.40 |
| 4 | 281.9 / 268.6 / 269.9 | 13.312 / 13.564 / 13.875 | 14.395 / 14.690 / 15.744 | 0.41 / 0.43 / 0.44 |

| Clients | Allocated bytes | Peak RSS bytes | Post-GC heap bytes |
| ---: | ---: | ---: | ---: |
| 1 | 297374576 / 297689728 / 297880528 | 405303296 / 405659648 / 405811200 | 49459920 / 49521088 / 49451760 |
| 4 | 297751664 / 298189360 / 298330304 | 406110208 / 406462464 / 406593536 | 49629472 / 49729072 / 49760608 |

The activity polling benchmark used 30 admitted connections on one
server, with four clients doing 1024 warmed indexed reads each. The
poller selected PID, state, wait type, wait name, query ID, and query
text at a 10 ms interval. A control returned six comparable fields
from a 30-row table. The regular Python wire client reads type, length,
and body separately from the socket. With that client, both polling
queries reduced measured throughput from about 3692 to about 1610
lookups/s. The buffered rerun received up to 64 KiB at a time and
parsed complete frames from those bytes. Both polls then ran at the
target cadence without the large throughput drop.

| Poll source | Lookups/s | Lookup median / p95 (ms) | Poll median / p95 (ms) | Server CPU (s) | Allocated bytes | Peak RSS bytes | Post-GC heap bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| None | 6617 | 0.553 / 0.890 | — | 1.24 | 249727392 | 358100992 | 48655536 |
| Activity | 6494 | 0.575 / 0.927 | 0.725 / 1.053 | 1.29 | 253619504 | 362053632 | 48712800 |
| Control table | 6402 | 0.581 / 0.939 | 0.746 / 1.172 | 1.29 | 253367856 | 361701376 | 48679888 |

Each mode used three fresh servers in rotated order. Median activity
and control poll counts were 62 and 63. Every sample tracked exactly
4096 lookups, and median process GC time was zero in all modes.

The final cross-mode run used the same buffered 30-connection
workload with activity polling at 100 Hz in every mode. Statement
collection was disabled, all four workers checked 1024 indexed
lookups each, and each mode ran on three fresh servers in rotated
order. Mode medians follow. Rows only, counters, and timing used
JSON EXPLAIN ANALYZE with COSTS OFF and progressively enabled
BUFFERS and TIMING.

| Mode | Lookups/s | Lookup median / p95 (ms) | Poll median / p95 (ms) | Server CPU (s) | Allocated bytes | Peak RSS bytes | Post-GC heap bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Plain SQL | 6613 | 0.556 / 0.905 | 0.665 / 1.040 | 1.24 | 250443568 | 358772736 | 48744112 |
| Rows only | 6612 | 0.529 / 0.881 | 0.621 / 1.011 | 1.15 | 273504416 | 382078976 | 48740960 |
| Counters | 6393 | 0.529 / 0.923 | 0.642 / 0.992 | 1.18 | 313242032 | 421699584 | 48674880 |
| Counters and timing | 6397 | 0.541 / 0.932 | 0.645 / 0.989 | 1.20 | 327919232 | 436260864 | 48741168 |

Median process GC time was zero in all modes. The three EXPLAIN
variants all checked the same actual row count and presence of
the requested fields. A separate disposable-server probe replaced
the blocking activity mutex acquisition at frontend begin and
end with one immediate try before falling back to the blocking
path. With 4096 lookups and 59–62 polls per sample, misses in the
four modes were 152, 133, 137, and 137, respectively, across
roughly 8310 acquisitions per mode (1.6–1.8%). These counts
cover the two frontend activity publication sites and exclude
timing samples. They do not measure lock hold durations.

## Composite range and ordered B-tree scans

The localhost wire smoke test is `python3 src/lisp/t/btree-range.py`.
It covers composite bounds, empty results, ordered LIMIT, NULL placement,
portal suspension, and rebinding. The allocation comparison used three warm
runs with 16,384 rows and 100 ordered LIMIT queries per run.

```sh
python3 src/lisp/t/workload-memory.py --case composite_range --case composite_range_seq \
    --rows 16384 --repeat 100 --runs 3 --warmup
```

| Path | Allocated bytes | Peak RSS bytes | Median SQL latency |
| --- | ---: | ---: | ---: |
| Index with eager leaf decoding | 8,642,240 | 114,536,448 | 0.486 ms |
| Index with leaf images and on-demand decoding | 7,155,280 | 113,049,600 | 0.451 ms |
| Sequential reference | 799,807,840 | 909,606,912 | 12.577 ms |

Three warm runs at 131,072 rows with 20 ordered LIMIT queries each measured
1,841,696 bytes allocated and 0.500 ms median query latency with the index.
The sequential reference allocated 1,937,763,056 bytes at 89.358 ms median
latency. Peak RSS was 111,001,600 and 1,004,949,504 bytes respectively.

One warm run at 1,000,000 rows with three ordered LIMIT queries allocated
353,280 bytes with the index and 2,216,342,848 bytes for the sequential
reference. Median query latency was 0.680 ms and 676.746 ms, respectively.
Peak RSS was 110,612,480 bytes and 1,002,242,048 bytes, respectively.

The skewed range benchmark gives one tenant half the rows and spreads
the remainder over 63 smaller tenants. It checks the same sorted query
at 0.01%, 0.1%, 1%, 10%, and 50% selectivity and LIMIT 10, 100, and
10,000. The sequential, tenant-equality, and composite-index cases use
one data set. The benchmark records the unforced plan before measuring
each controlled path, so a cost-based sequential choice remains visible.
The diagnostic pass counts candidate TIDs and distinct heap blocks in
the index stream. The sequential case visits all heap blocks. The
warm-cache allocation and time samples follow the diagnostic pass
and run with diagnostic counting disabled.

```sh
python3 src/lisp/t/btree-range-memory.py
python3 src/lisp/t/btree-range-memory.py --writer-only
```

| Selectivity and limit | Path | Candidate TIDs | Heap blocks | Rows removed | Allocation MB | Time ms |
|---|---|---:|---:|---:|---:|---:|
| 0.01%, 10 | Sequential | — | 4,425 | 999,900 | 202.58 | 625 |
| 0.01%, 10 | Tenant equality | 500,000 | 4,425 | 499,900 | 358.72 | 1,010 |
| 0.01%, 10 | Composite | 10 | 1 | 0 | 0.16 | 0.8 |
| 0.01%, 10,000 | Composite | 100 | 2 | 0 | 0.23 | 1.4 |
| 50%, 10,000 | Sequential | — | 4,425 | 500,000 | 288.46 | 963 |
| 50%, 10,000 | Tenant equality | 500,000 | 4,425 | 0 | 444.58 | 1,548 |
| 50%, 10,000 | Composite | 10,000 | 89 | 0 | 6.17 | 38 |

The equality allocation check used three warm samples of 64,000
single-column point lookups over 16,384 rows. The pre-roadmap
baseline at `280ecd87618` allocated 4,325,832,832 bytes at the
median. The roadmap worktree allocated 4,340,205,632 bytes before
the planner skipped redundant range comparisons and 4,329,950,688
bytes afterward. The change saves about 160 bytes per lookup and
leaves the measured worktree allocation 0.10% above the baseline.
Range terms and composite equality prefixes still produce range
candidates.

## Partial and expression indexes

In a warmed SBCL REPL, 10,000 parses allocated 20.9 MB for a two-column
definition and 34.0 MB for a two-key definition with a qualified function
and predicate. Neither workload increased live Lisp data after full GC.

The definition analyzer resolves result types and typmods, requires a
Boolean predicate, and collects key and predicate column dependencies.
The initial volatility checks reuse the scalar builtin registry.
PostgreSQL C and the analyzer agree on the mixed timestamp-to-date
definition and six invalid definitions, including a session-dependent
timestamptz-to-date cast. After keeping the per-expression visitor
stack-local, three warmed runs of 10,000 analyses each allocated 16.9 MB
with no increase in post-GC live Lisp data.

The catalog codec persists ordered expression keys, the predicate and
referenced attribute numbers. Ordinary definitions retain the legacy
encoding. The shared row evaluator admits only SQL TRUE and evaluates
keys in definition order. In 10,000 operations, plain and expression
catalog round trips allocated 5.4 MB and 22.2 MB respectively. Plain and
expression row evaluations allocated 0.29 MB and 0.75 MB respectively.

On a 1,200-row table, 100 composite expression lookups allocated 6.1 MB
and took 38 ms with the index, versus 34.1 MB and 121 ms after dropping it.
Planning the same statements allocated 2.6 MB and 2.2 MB respectively.

Typed parameters can supply probe values for composite expression
indexes once independent query conjuncts prove the partial predicate.
The wire test holds a scan open, verifies DROP INDEX waits, then
replaces the index with a different predicate and rebinds the same
prepared statement. Over 100 prepared lookups, the indexed path
allocated 5.6 MB and took 39 ms. Dropping the index raised this to
34.8 MB and 122 ms.

On a 1,200-row table with 1% predicate selectivity, 100 descending
LIMIT queries allocated 5.4 MB and took 38 ms through the partial
index. After dropping it, they allocated 19.3 MB and took 92 ms.
The wire suite also checks that an excluded predicate falls back and
returns the non-indexed rows.

Across three 2,000-row builds at 10% selectivity, ordinary and concurrent
creation allocated a median of 6.24 MB and 6.21 MB and took 27 ms and
39 ms, respectively. Peak RSS was about 109 MB for both and post-GC
Lisp heap was about 48 MB. Moving the standalone build onto the shared
catalog publication path reduced ordinary build allocation from 11.0 MB
to 6.24 MB. The concurrent index still enforced uniqueness after
immediate restart.

With a live native subscriber, three 200-row builds at 10% selectivity
allocated a median of 1.38 MB for ordinary creation and 1.89 MB for
concurrent creation on the source. The subscriber allocated 1.49 MB and
1.52 MB respectively. Source and subscriber peak RSS was about 105 MB
in both cases. Median time to observe the valid index on the subscriber
was 124 ms and 160 ms, including polling.

The 2,000-row logical benchmark initially waited over 90 seconds for
bootstrap. The native client now sets `TCP_NODELAY` as libpq does.
Bootstrap completed in 1.96 seconds and allocated 5.86 MB on the
source and 192.93 MB on the subscriber. Sampled peak RSS was 105 MB
and 295 MB, with about 48 MB of live Lisp heap on each server after GC.
In three runs after bootstrap, ordinary and concurrent index creation
allocated 7.28 MB and 7.57 MB on the source and 7.43 MB and 7.66 MB on
the subscriber. The logical wire fixture now copies all 2,000 rows
before exercising ordinary and concurrent index DDL.

The expression-index benchmark seeds 10,000 rows, verifies 20 warm
point lookups, then inserts 1,000 more rows. It uses the same
`abs(key)` expression and lookup SQL across sequential, full,
and partial builds. Build allocation and time include the ordinary
catalog and WAL publication. Insert WAL numbers are the change
in durable WAL position.

```sh
python3 src/lisp/t/expression-index-memory.py
```

| Index | Index KiB | Build ms | Build allocation MB | Insert WAL KiB | Insert allocation MB |
|---|---:|---:|---:|---:|---:|
| Sequential baseline | 0 | — | — | 56.6 | 16.1 |
| Full expression | 408 | 362 | 224.6 | 120.8 | 46.5 |
| Partial, 1% | 16 | 38 | 6.3 | 72.6 | 16.5 |
| Partial, 10% | 48 | 64 | 21.6 | 88.7 | 19.9 |
| Partial, 90% | 368 | 331 | 200.2 | 120.8 | 43.8 |
| Partial, 100% control | 408 | 363 | 224.7 | 120.8 | 46.5 |

The indexed lookup reported one native clean-cache hit and removed
no rows. The sequential plan reported 55 hits and removed 9,999
rows. Twenty lookups allocated 32.9 MB sequentially,
1.34 MB with the full index, and 0.95–1.34 MB with the partial
indexes. Times were 129–136 ms sequentially and 7–9 ms indexed.
The all-qualifying control holds key count and size fixed. Its build
allocated about 24 kB more than the corresponding full index build,
and its insert WAL and allocation matched the full index in this
sample. The integer predicate added little allocation at equal
coverage.

At 1% coverage over 1,000 rows with external 6,400-byte payloads,
TOAST fetches fell from 1,000 to 10 per build. Median ordinary build
allocation fell from 89.0 MB to 2.23 MB and time from 91 ms to
19 ms. Concurrent build allocation fell from 89.2 MB to 2.37 MB
and time from 104 ms to 32 ms. Peak RSS fell from about 202 MB to
112 MB in both modes. Each build produced a 16 KiB index. The
10,000-row inline control at full coverage still allocated about
225 MB and produced a 408 KiB index for both full and partial indexes.

```sh
python3 src/lisp/t/expression-index-memory.py --external
```

## Spilling hash joins

Three warmed 10,000-row inner joins allocated 4.7–4.9 MB and produced
10,000 matches each. Hashing reads key components directly from row
vectors, avoiding a temporary composite key per row. Both inputs must
present keys in the same resolved equality domain.

At the memory boundary the iterator partitions both inputs into eight
initial batches. An oversized batch that cannot split streams bounded
build blocks and replays its probe spool for each block. This retains
all duplicate matches under skew. An oversized build row gets its own
replay block.
One decoded row can coexist with a charged block, and a single row can
exceed the workspace target. Temporary files remain subject to the
query's temp-file quota.
Replay releases the initial hash table and sizes a new table for its
build blocks. The peak build counter covers retained rows and their
estimated table overhead. Hash spill now uses 512-byte executor buffers
for each input, writer, and on-disk match map. This replaces SBCL's
32 KiB per direction, plus its character input cache. The initial build
reserves space for eight writers. Repartitioning runs without a retained
build block and opens at most eight writers and one reader. Replay
reserves two readers and, for probe-preserving joins, a disk match map.
The reservations include an allowance for stream metadata. Tiny
internal test budgets exercise the requested row cap with a separate
fixed buffer allowance.
Sealed replay now reads records sequentially. In three 100,000-row-per-side
runs at 64 KiB, removing the redundant seeks reduced median runtime from
3.22 s to 2.15 s. Median allocation stayed near 428 MB and peak RSS near
538 MB. All runs returned 100,000 matches.
The first executor-buffer implementation took a median 5.76 s with
1 KiB buffers. Reducing these to 512 bytes preserved an existing
in-memory build case, and the ASCII fast path cut median spill time
to 4.46 s. The latter runs allocated 430 MB with peak RSS of 539 MB.
Using typed byte-buffer state reduced the median to 3.06 s. Writing
disk-only partitions without copying their input rows, and returning
the rows already owned by the decoder, reduced median allocation to
324 MB and peak RSS to 434 MB. Median runtime was 3.03 s. The native
streams reached 2.15 s with their buffers outside the workspace charge.
With skewed keys and external text, 100,000 probes against 96 build
rows returned 140,325 matches in every sample. The copy and buffer
changes reduced the 64 KiB median from 0.93 s to 0.64 s, allocation
from 142 MB to 114 MB, and peak RSS from 252 MB to 222 MB.
On a 10,000-by-10,000 integer join, the 4 MiB, 256 KiB and 64 KiB budgets
all produced 10,000 matches. Allocations were 5.0 MB, 24.6 MB and
21.1 MB. The two spill runs took 92 ms and 152 ms respectively.

Ten 1,200-row-per-side SQL joins allocated 11.5 MB and took 41 ms in
memory, and allocated 28.3 MB and took 155 ms at a 64 KiB budget. Writing
one equality operand as `l.a + 0` kept the equivalent query on the
nested-loop path, where ten runs allocated 2.09 GB and took 7.93 s.

SQL work_mem now supplies executor workspace budgets and supports SET,
SET LOCAL, RESET, and pg_settings reporting. Unadorned values use
kilobytes. The wire tests verify session isolation and transaction restore.
At SQL settings of 4 MiB and 64 KiB, ten joins allocated 11.5 MB and
28.3 MB respectively. Peak temporary space was zero and 183,660 bytes.

With a 100,000-byte TOAST payload at a 64 KiB workspace target, the
join returns the same count and payload length as PostgreSQL C. Ten
runs allocated 57.4 MB after reusing owned replay rows, down from
58.5 MB. Peak temporary space was 293,253 bytes.

LEFT hash joins retain unmatched and NULL-key probe rows. A spilled
partition tracks probe matches by spool ordinal and emits each unmatched
row after the final build block. Match tracking can spill independently.
The fit and spill wire workloads both matched PostgreSQL C, including
an ON residual and a post-join WHERE filter. Ten runs allocated 15.3 MB
at 4 MiB and 37.0 MB at 64 KiB, with peak temporary space of zero and
195,744 bytes respectively.

RIGHT and FULL hash joins mark build rows only after the key and ON
checks pass. An unmatched build row is emitted after its block has
scanned the full probe partition. NULL keys and disjoint partitions
receive the same null-extension and source-presence treatment.
PostgreSQL C agreed on the RIGHT and FULL wire results in memory and
during spill. Ten FULL joins allocated 21.0 MB at 4 MiB and 42.9 MB at
64 KiB, with peak temporary space of zero and 196,004 bytes respectively.

The wire suite checks early close of a suspended spill portal, DDL
admission after close, quota failure cleanup, and startup cleanup after
an immediate stop with live spill files. The iterator now unlinks each
finished partition pair before opening the next one. At 64 KiB, a
1,200-row-per-side workload used 193,260 bytes of peak temporary space.
After the first one-row portal pull, 170,220 bytes remained on disk,
and closing the portal removed them. Ten runs allocated 29.9 MB.

The wire suite also sends CancelRequest after observing spill files,
checks SQLSTATE 57014 and verifies that rollback leaves the session
usable. Disconnecting a suspended portal releases its spill files.
A suspended join continues to return its captured rows after another
session updates and deletes build-side tuples. The initial hash-table
flush checks for interrupts between rows. Repeating the ten-run spill
workload preserved the 29.9 MB allocation and 193,260-byte temp peak.

With 10,000 probe rows, 512 build rows and 64 KiB of work_mem,
uniform keys used 8 batches and 8 blocks (65,454 peak build bytes,
765,644 temp bytes, 8.2 MB allocated, 112 MB peak RSS, 52 ms).
Skewed keys used 8 batches and 8 blocks (65,518 peak build bytes,
760,216 temp bytes, 13.5 MB allocated, 118 MB RSS, 72 ms). One key
used one batch and three blocks (65,455 peak build bytes, 746,352
temp bytes, 425.3 MB allocated, 530 MB RSS, 1.48 s). Candidate and
result counts agreed between the 64 KiB and 4 MiB runs at 512,
67,698 and 5,120,000 respectively. The single-key case also
allocated 411.2 MB without spill. SBCL allocation profiling attributed
99.6% of samples to vector concatenation in hash join row assembly.
Reusing the last immutable source-presence vector reduced single-key
allocation to 247.3 MB in memory and 261.4 MB during spill. Peak RSS
fell from 516 MB to 355 MB in memory and from 530 MB to 369 MB
during spill. The candidate count, peak charged build bytes and
temporary bytes agreed with the baseline. The join still allocates
an independently owned value vector for each emitted row.

At 100,000 probe rows and 512 build rows, uniform keys returned 512
matches and skewed keys returned 675,901 at both budgets. At 64 KiB
the respective spill peaks were 7.43 MB and 7.27 MB, allocation was
74.5 MB and 107.0 MB, and peak RSS was 183 MB and 216 MB. At 4 MiB
neither spilled and allocation was 13.2 MB and 45.7 MB. The uniform
case shows the cost of writing probe rows whose keys have no build
match when their partition contains at least one build row.

Spilling joins with a non-preserved probe side use a fixed 8,192-bit
build-hash filter during partitioning. Equal join keys must share a
hash, so a clear bit rules out a match. A set bit sends the row
through the existing batch and equality checks. The initial build
reserves space for the filter, and replay restores the full build
budget. Small budgets and joins that emit unmatched probe rows
skip the filter. The wire regression checks matched rows and
temporary writes for both INNER and LEFT joins.
In the same 100,000-probe-row benchmark at 64 KiB, the filter cut
uniform temp use from 7.43 MB to 0.53 MB, allocation from 74.5 MB
to 17.8 MB, peak RSS from 183 MB to 129 MB and time from 506 ms to
69 ms. Skewed temp use fell from 7.27 MB to 5.36 MB, allocation
from 107.0 MB to 91.0 MB, peak RSS from 216 MB to 203 MB and time
from 686 ms to 564 ms. Both distributions retained their candidate
and result counts.

Run the hash-join memory workload from the checkout root. It starts
a disposable pg-lisp instance, verifies query results against counts
computed independently of the executor, and prints JSON lines with
the plan counters, spill reads and writes, peak temp bytes, elapsed
time, allocations, and RSS. The external case checks that the payload
was stored out of line. The comparison option selects the loop
paths in the disposable instance so it can use the same SQL and
memory budgets; index creation is outside the measured window.

```sh
python3 src/lisp/t/hash-join-memory.py --probe-rows 1000000
python3 src/lisp/t/hash-join-memory.py --probe-rows 1000000 --build-rows 1000000 --work-mem 4MB
python3 src/lisp/t/hash-join-memory.py --distribution skew --payload external
python3 src/lisp/t/hash-join-memory.py --build-rows 256 --compare-loops
```

The one-million-row narrow uniform run used 512 build rows and
returned 512 matches at both budgets. At 4 MiB it took 384 ms and
allocated 202.8 MB, with 319 MB peak RSS and no spill. At 64 KiB it
took 667 ms and allocated 241.6 MB, with 356 MB peak RSS, 4.75 MB
of temporary data, eight batches and blocks, and a 64,394-byte
peak build block.

With 100,000 uniform rows on each side, the fixed-partition
executor returned 100,000 matches at both budgets and wrote
14.78 MB of temp. At 4 MiB it used eight build blocks and
allocated 177 MB in 1.07 s. At 64 KiB it used 408 blocks and
allocated 2.09 GB in 14.65 s, with 980 MB peak RSS. This isolates
the cost of repeatedly reading probe partitions for large
splittable build batches.
The balanced one-million-row baseline at 4 MiB returned a million
matches, with eight spill batches and 64 build blocks. It peaked at
4,194,303 charged build bytes, 149.8 MB of temp and 992 MB RSS,
and allocated 4.42 GB in 29.23 s.

At 100,000 rows per side and 64 KiB, repartitioning kept all
100,000 matches. Allocation fell from 2.09 GB to 428 MB, peak RSS
from 980 MB to 539 MB, and elapsed time from 14.65 s to 2.90 s.
Peak temp rose from 14.78 MB to 15.70 MB while a parent and its
children coexisted. Spill batch counts now include populated parent
and child partitions, while build blocks count leaf replay work.
In this run, the 584 partitions produced 512 blocks. The temporary
I/O counters recorded 44.33 MB of spill reads and writes each.
The balanced million-row run still returned one million matches.
At 4 MiB it allocated 2.95 GB in 19.70 s, versus 4.42 GB in
29.23 s before repartitioning. At 64 KiB it completed in 37.89 s
and allocated 5.48 GB, with 4,096 build blocks and a 65,399-byte
peak build block. Peak temp was 159.1 MB at both budgets. Spill
reads and writes were 299.6 MB each at 4 MiB and 599.1 MB each
at 64 KiB. Peak RSS was about 991 MB, with about 53 MB live
after forced collection.

With the serialization buffers included in the 64 KiB workspace,
the million-row run returned all one million matches in 43.06 s.
Sizing repartition fanout reduced build blocks from 32,768 to 8,192
and allocation from 5.56 GB to 5.12 GB compared with the fixed
eight-way split at the same budget. Peak charged build bytes were
59,094, with 986 MB peak RSS and 53 MB live after collection.
Peak temp was 159.1 MB, with 748.9 MB of spill reads and writes each.

The compact spill format stores a signed 32-bit key and one source identity
in nine bytes. Other rows use the general codec. At 64 KiB the million-row
join returned one million matches in a median 4.40 s across three runs,
with 2.68 GB allocated and 955 MiB peak RSS. Spill I/O fell to 90 MB in each
direction, and peak temp fell to 19.1 MB. In isolation, one million-row
`count(*)` heap scan took a median 0.41 s and allocated 219 MB.
Decoding single-column integer tuples directly into SQL rows cut the
scan to 0.26 s and 123 MB. Computing the page checksum without copying
the page cut scan allocation further to 86 MB, with a 0.25 s median
and 190 MiB peak RSS. At the same settings the full join still took
4.11 s and allocated 2.41 GB, with 934 MiB peak RSS.
Reading non-NULL keys into reusable 256-element integer batches took
0.088 s per million-row input and allocated 37 MB in an isolated
scan. The scan verified the key count and sum in four samples under a
registered snapshot.

On the same one-million-row-per-side query, five warmed samples at
`work_mem = '64kB'` verified one million matches each. PostgreSQL C
20devel ran serially with JIT disabled and its default
`hash_mem_multiplier = 2`. The median elapsed time and largest sampled
RSS were:

| Engine | Median elapsed | Peak RSS | Spill read | Spill written |
| --- | ---: | ---: | ---: | ---: |
| PostgreSQL C | 0.198 s | 96.2 MiB, query backend | 47.7 MB | 47.7 MB |
| pg-lisp | 0.273 s | 110.7 MiB, whole server | 16.0 MB | 16.0 MB |

The Lisp run allocated 12.2 MB per warmed query, used 8.1 MB peak
temporary space, and probed one million keys across 512 build blocks.
To reproduce the Lisp case, run `python3 src/lisp/t/hash-join-memory.py
--probe-rows 1000000 --build-rows 1000000 --work-mem 64kB --samples 5`.

### Performance holdouts

`python3 src/lisp/t/hash-join-holdout.py` verifies every result and reports
CPU time, cumulative allocations, and sampled whole-server RSS. It runs
each fixture in a fresh server, warms the query once, and collects three
samples. CPU time and allocations below are the sample medians divided by
the number of executions. Peak RSS is the largest sampled process RSS
across the three samples. Each scan sample contains seven executions and
each join sample contains three.

The controlled comparison runs the same roadmap checkout with the typed
scan and count path disabled, the copy-based page checksums restored,
and hash spill records restored to text serialization with a quota
writer per record. This keeps spilling hash joins available on both
sides of the comparison. The pre-roadmap commit `280ecd87618` is a
separate reference and runs nested loops for these joins.
Run the controlled baseline with
`--control-prelude src/lisp/t/hash-join-holdout-ablation.lisp`.
Pass `typed_skew typed_sparse` to select the two large typed holdouts
outside the six default cases.

| Holdout | Allocation, MB | Peak RSS, MiB | CPU, ms |
| --- | ---: | ---: | ---: |
| 100k nullable int4 scan | 20.97 → 11.37 | 244.4 → 179.9 | 45.7 → 31.4 |
| 40k mixed int/text filtered scan | 8.75 → 8.75 | 160.3 → 160.2 | 28.6 → 27.1 |
| int4 join with sum of projected keys | 2.20 → 1.45 | 106.0 → 103.4 | 16.7 → 3.3 |
| two-column int4 join with a residual | 1.94 → 1.80 | 105.1 → 104.5 | 13.3 → 13.3 |
| text join with length aggregation | 2.49 → 2.35 | 106.7 → 105.9 | 13.3 → 16.7 |
| LEFT JOIN with 6,400-byte external text | 23.85 → 23.79 | 172.0 → 171.8 | 43.3 → 40.0 |
| 5,200 by 4,400 nullable, skewed int4 count | 15.80 → 0.70 | 145.3 → 101.6 | 113.3 → 3.3 |
| 14k by 12k nullable, sparse signed int4 count | 38.00 → 0.72 | 209.6 → 102.6 | 336.7 → 6.7 |

Against the committed baseline, the text join dropped from 207 MB and
383 ms CPU per query to 2.35 MB and about 15 ms. The wide LEFT JOIN
dropped from 8.40 GB and 2.70 s CPU per query to 23.79 MB and 43 ms.
These larger differences include the change from nested loops to hash
joins. Pass `--engine-root /path/to/baseline/worktree` to rerun that
comparison. The large typed holdouts use the controlled comparison.

CPU samples for the smaller joins were coarse because Linux exposes
process CPU in ticks. A separate 30-execution comparison isolated a
planner change that skips a hash join's ON evaluation when the hash keys
cover every conjunct. It reduced median elapsed time from 4.15 to 3.50 ms
for the int4 projection and from 14.45 to 13.75 ms for the text join,
with allocations and peak RSS within one percent. Residual conditions
keep their ordinary evaluation path. The TOAST-heavy join stayed around
43 ms. A 30-execution rerun against the full controlled baseline also
put the text join at 13.7 ms CPU versus 14.3 ms. The residual join
stayed within one CPU tick per batch, and the TOAST-heavy join fell
from 44.7 to 43.0 ms. The exact million-row workload retained both
2× stretch thresholds on rerun.

### Fixed-width join keys

The heap layout registry has ten scalar types in the 4-, 8-, and
16-byte scope. The current key contracts are:

| Width | Type | Equality key requirements |
| --- | --- | --- |
| 4 | `int4`, `date` | Signed scalar. Generic hash equality is available. |
| 4 | `oid` | Unsigned catalog scalar. SQL table DDL rejects `oid`, so it has no user-table benchmark. |
| 4 | `float4` | Canonicalize signed zero and NaNs before hashing. |
| 8 | `int8`, `time`, `timestamp`, `timestamptz` | Signed scalar. Generic hash equality is available. |
| 8 | `float8` | Canonicalize signed zero and NaNs before hashing. |
| 16 | `interval` | Canonicalize the duration used for SQL comparison, including month/day equivalents. |

The heap stores `timetz` in 12 bytes, and UUID has no registered heap
layout. Both fall outside this inventory. The fused count path handles
the signed integer and temporal domains, including interval, plus both
float widths. Float keys normalize signed zero and NaN representations
before partitioning. Integer, date, time, and both timestamp types retain
their exact heap bits.

The generic spill codec now stores wide signed integer keys with a
single source identity in 13 bytes. The existing 9-byte frame continues
to cover values in signed int32 range. With 100,000 distinct `int8`
keys per side starting at 2^40 and 64 KiB of work memory, median time
fell from 2.862 s to 0.315 s, allocation from 279 MB to 171 MB, peak RSS
from 371 MiB to 268 MiB, and spill bytes from 49.8 MB to 7.8 MB in each
direction. The comparable PostgreSQL C result was 0.020 s. The generic
path still materializes rows, so this codec change alone falls short
of the runtime and RSS targets.

The fused eight-byte path reads each key as two signed 32-bit words,
preserving the full range without boxing a SQL value. It spills eight
bytes per key and uses the same partition lifecycle as the four-byte
path. Its frequency table has 4,096 slots at 10 bytes per slot. Mixed
leaves split before they reach 2,731 build rows, so a 16-bit frequency
is sufficient. Single-key leaves multiply their full input counts.

Interval comparison uses whole days and a nonnegative subday remainder.
This represents the exact PostgreSQL comparison span even when adding
the month, day, and time fields in microseconds would exceed signed
64 bits. The private spill record uses ten bytes. The 48 KiB frequency
table, up to sixteen 672-byte split writers, and a reusable 4 KiB reader
fit within the 64 KiB workspace target for the table and buffers.
Temporary file metadata is additional. If a split sends every build
key to the same child, its next split starts at the highest bit that
varies across the build keys. This bounds redundant rewrites for skewed
keys that share the mixed 64-bit hash.

Run `python3 src/lisp/t/hash-join-fixed-width.py --reference-bin /path/to/pg/bin`
to reproduce the one-million-row-per-side comparisons. Pass type names
to select cases. The harness warms each query, checks the input and
result counts, and emits timings, CPU, memory, and the hash plan as JSON.
The runs use 64 KiB work memory and serial execution. C uses its default
hash memory multiplier and JIT is disabled. The reference build was
PostgreSQL C 20devel. Times are medians of three
Lisp and five C executions. RSS is the largest whole-server sample for
Lisp and the largest query-backend sample for C.

| Key | Lisp s | C s | Time ratio | Lisp MiB | C MiB | RSS ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `int4` | 0.271 | 0.292 | 0.93× | 117.4 | 93.1 | 1.26× |
| `int8` starting at 2^62 | 0.338 | 0.202 | 1.67× | 111.8 | 93.2 | 1.20× |
| `float4` | 0.286 | 0.205 | 1.40× | 117.0 | 93.3 | 1.25× |
| `float8` | 0.380 | 0.207 | 1.84× | 118.0 | 93.5 | 1.26× |
| `date` | 0.268 | 0.194 | 1.38× | 110.7 | 93.4 | 1.19× |
| `time` | 0.343 | 0.204 | 1.68× | 118.0 | 93.4 | 1.26× |
| `timestamp` | 0.355 | 0.205 | 1.73× | 118.1 | 93.2 | 1.27× |
| `timestamptz` | 0.356 | 0.205 | 1.74× | 118.1 | 93.1 | 1.27× |
| `interval` | 0.420 | 0.221 | 1.90× | 112.2 | 109.1 | 1.03× |

The float fixtures vary the significand across both signs. The time
fixture spans almost 24 hours, and both timestamp fixtures start in
year 280000, beyond SBCL's signed fixnum range in epoch microseconds.
The interval fixture uses two billion base months and represents each
additional 32 days as one month plus two days on one side. All million
keys match despite the different stored fields. Packing the key and
reusing the reader reduced allocations from 24.2 MB to 13.6 MB and
spill traffic from 48 MB to 40 MB in each direction.

The holdout comparison used `a06eadacd44` as the baseline. Run
`python3 src/lisp/t/hash-join-holdout.py --repeats 20 int4_projection int4_residual text_join wide_left typed_skew typed_sparse int8_rows int8_residual`
and add `--engine-root` for a baseline checkout. Allocation and CPU are
medians per query across three batches. RSS is the highest sample over
the three batches and includes the whole Lisp server.

| Holdout | Allocation MB, before → after | Peak RSS MiB, before → after | CPU ms, before → after |
| --- | ---: | ---: | ---: |
| `int4_projection` | 1.43 → 1.43 | 126.45 → 126.48 | 3.5 → 3.5 |
| `int4_residual` | 1.77 → 1.77 | 133.04 → 133.27 | 14.5 → 14.0 |
| `text_join` | 2.33 → 2.33 | 143.79 → 143.84 | 14.0 → 14.0 |
| `wide_left` | 22.63 → 22.63 | 553.38 → 553.39 | 43.5 → 44.5 |
| `typed_skew` | 0.69 → 0.69 | 112.39 → 112.59 | 3.0 → 3.0 |
| `typed_sparse` | 0.70 → 0.70 | 113.63 → 113.83 | 4.5 → 4.5 |
| `int8_rows` | 3.13 → 2.74 | 159.10 → 151.52 | 17.5 → 7.0 |
| `int8_residual` | 1.98 → 1.98 | 137.13 → 137.36 | 16.0 → 16.0 |

The spill codec improvement carries over to row-producing joins on
single-column wide integer tables. The residual fixture spills wider
rows and continues to use the general frame. The other holdouts show
small variations and keep their prior execution paths.
