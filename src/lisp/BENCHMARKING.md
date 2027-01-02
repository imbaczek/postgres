# Benchmarking pg-lisp

[Active TODO](TODO.md) · [Completed development work](COMPLETED.md)

## P36 application compatibility

The [seven workload comparisons](BENCHMARKING-compatibility.md) cover
upserts, foreign keys, COPY, reflection, database lookup, publishing changes
and aggregates. They include the cost of retaining row locks over large
batches and of advancing a moving window.

## P33 backend refactor

The [paired results](BENCHMARKING-refactor.md) compare P32 and P33 on
the same SQL, startup and recovery workloads. The [module guide](MODULES.md)
shows which code each workload exercises.

## P32 promotion and commit WAL

* [Promotion validation](STORAGE-BACKENDS.md#p32--promotion-validation)
  reduced reads of each retained extent from 21 to seven. The large
  standby read 536 MiB, down from 1,046 MiB on the same 45 MiB fixture.
  With compact INSERTs the workload generated a smaller standby and
  read 493 MiB. Median promotion time fell from 6.64 to 2.96 seconds.
* [Indexed INSERT publication](BENCHMARKING-writes.md#p32-indexed-insert-publication)
  reduced WAL for 256 autocommitted integer inserts from 4,258,816
  to 290,560 bytes. Grouped WAL fell from 24,852 to 16,488 bytes.
  The report includes record counts, CPU, elapsed time, memory, shuffled
  keys and [reproduction commands](BENCHMARKING-writes.md#reproduction-and-failure-boundaries).

## P30 scoped agent views

[Compare delivery costs and reader interference](AGENT-VIEWS.md#measurements)
with the [agent benchmark](AGENT-VIEWS.md#reproduce-the-checks). It also
measures the cost of repeatedly using the control REPL to capture a view.

## P29 observability

See the [observability experiments](OBSERVABILITY.md#measurements) for
recorder CPU and memory overhead, statement collection costs, latency
under concurrent scrapes and WAL attribution by transaction.
[Run the benchmark suites](OBSERVABILITY.md#reproduce-the-checks)
with `t/observability-performance.py`.

## P28 coverage, bitmap, and sparse-write qualification

Run the C and Lisp servers from separate fresh data directories on the RAM
disk. Pin a CPU, use the same PostgreSQL build and workload parameters, and
measure RSS growth from each server's ready state. The P28 covering-index
matrix uses `t/index-only-performance.py --rows 100000 --samples 3
--queries 60`; it crosses int4, int8, UUID, numeric, and ASCII varchar(127)
with quiet and churned heaps, plain and covering indexes, and visibility-map
coverage of 100%, 75%, 25%, and 0%. It includes sparse DELETE and a second
VACUUM. The bitmap holdout uses `t/bitmap-performance.py --rows 1000000
--queries 5 --samples 3 --cases clustered wide scattered correlated`.

| Covering matrix, 450 paired cases | P28 baseline | Final P28 tree |
| --- | ---: | ---: |
| CPU medians above 3× C | 100 | 83 |
| RSS growth medians above 3× C | 0 | 0 |
| WAL volume medians above 3× C | 70 | 4 |
| Median WAL ratio, 25% visibility | 59.26× | 1.19× |
| Median WAL ratio, 75% visibility | 60.79× | 1.54× |
| Median WAL ratio, 0% visibility | 59.56× | 1.63× |
| Median WAL ratio, second VACUUM | 130.07× | 2.39× |

The remaining WAL misses are quiet enough to isolate: int4 and numeric
churn/plain second VACUUM measured 3.05× C, and int8 and UUID churn/covering
75% visibility measured 4.79× and 4.66×. Sparse-write CPU still exceeds 3× C
in some cases. The matched median CPU ratios for 25%, 75%, and 0% visibility
fell from 6.90×, 5.86×, and 5.90× to 4.77×, 4.52×, and 4.33×. Treat the
remaining CPU and WAL misses as holdouts; the matrix deliberately retains
plain indexes, short fixed-width types, numeric, and wide text together.

Paired before/after runs of the index-only and bitmap cleanup measured a
0.995× native CPU median in 345 covering cases, with unchanged median
allocation and RSS growth. A second pair around the shared visibility
macro measured 0.98× native CPU, with unchanged allocation and RSS growth.
The isolated ten-head strict physical test run fell from 1077 to 659 seconds
when native child processes reused the verified plain ASDF cache; the first
cleanup head fell from 277 to 20 seconds. These are execution-time comparisons,
not evidence of a change to the query engine's CPU ratio.

The `sb-cover` production denominator excludes `pg-are`. The unit run covered
253,349 of 485,184 expressions (52.22%) and 36,977 of 80,554 branches
(45.90%), up from approximately 51.77% and 45.47% at P28 start. Including
the client workloads raised observed production coverage to 290,122
expressions (59.80%) and 41,432 branches (51.43%). The final frozen tree
passed 2,957 Rove tests, 1,180 legacy checks, 98 bitmap SQL comparisons,
and the 441-case paired wire suite. Coverage additions exercise VM-miss lease
invalidation, skewed and balanced bitmap intersections, BRIN terminal page
clamping, pg_trgm catalog support links, and float/interval leaf-key mismatch.

The separate P28 trigram repeat reduced 100,000-document COPY CPU to 0.67×
its previous value (2.30× C) and COPY RSS growth from 2.6 to 1.1 MiB. Build
RSS fell from 51.8 to 43.8 MiB, versus 38.6 MiB for C. The final
one-million-row bitmap matrix passed all 720 result pairs and 240 of 240
three-sample CPU medians at 3× C, versus 229 of 240 at baseline. All 240
RSS-growth medians passed in both. The matrix includes the four previously
slow forced-bitmap controls, automatic planning, sequential and single-index
scans, COPY, index builds and ANALYZE. The 20,000-row text cursor previously
took 4.96–5.42× C CPU; the mixed and dense cases now take approximately
2.45–2.52× C at 192 KiB.

## Native index-only scans

See [P27](TODO-indexes.md#p27-index-only-scans) for the return format
and the [visibility contract](LOCKING.md#index-only-visibility). Set
`PG_C_BINDIR` to the absolute bin directory of the matching C build.
Install contrib/pg_visibility and contrib/pgstattuple there first. The
benchmark creates both extensions. Pick an available CPU in place of
6. The [RAM workspace launcher](t/test-ramdisk.sh) sets `TMPDIR` and
`PG_LISP_TEST_RUN_DIR` together so the servers, temporary data and checked
image all use the same private run directory.

```sh
cd src/lisp
./t/test-ramdisk.sh setup 4G
./t/test-ramdisk.sh run bash -eu <<'SH'
  : "${PG_C_BINDIR:?set PG_C_BINDIR to the C installation bin directory}"
  image="$PG_LISP_TEST_RUN_DIR/checked-server"
  python3 t/build-performance-core.py --server-image --strict "$image"
  export PG_LISP_CORE="$image/pg.core"
  export ASDF_OUTPUT_TRANSLATIONS="(:output-translations (t \"$image/fasl/\") :ignore-inherited-configuration)"
  python3 -u t/index_only.py --postgres-bin "$PG_C_BINDIR"
  python3 -u t/index_only_recovery.py
  python3 -u t/btree-range.py --reference-bin "$PG_C_BINDIR"
  ./t/unique-index-concurrency.sh
  taskset -c 6 python3 -u t/index-only-performance.py \
    --postgres-bin "$PG_C_BINDIR" --rows 100000 --samples 6 --queries 60
SH
```

Each pair loads 98,000 wide rows, builds a B-tree on `tenant_id`,
appends 2,000 rows and runs VACUUM ANALYZE. The plain index supplies
the write control. The covering variant adds `INCLUDE (id,status)`.
The projected status cycles through int4, int8, UUID, numeric with four
decimal places and varchar(127) filled with ASCII. Every nineteenth
status is NULL. Keys use smallint, integer or bigint. Compare exact
text results across engines, both indexes and all scan choices.

* The point query returns `id,status` for tenant 42. The range computes
  `count(status),min(id)` for tenants 42 through 45. Neither has an
  ORDER BY or LIMIT. Each timed result includes execution and delivery.
* The read-mostly run starts at 100% visibility and deletes one row
  in 16 in successively larger physical prefixes to reach 75%, 25%
  and 0%. The churn run changes status instead, accounting for the new
  versions appended to the heap. It ends at 100% after another vacuum.
  A second connection retains a snapshot during the transitions to
  prevent opportunistic pruning from certifying the new versions.
* Check the actual map against nonempty heap pages. C may reserve
  unused pages which VACUUM leaves uncertified. Intermediate coverage
  must be within one percentage point and both endpoints must match
  exactly. At zero, force a leaf read with the previous estimate before
  ANALYZE to exercise every fallback. Automatic decisions use the
  refreshed estimate. A forced heap-index run disables index-only scans.
* An untimed SELECT measures distinct heap blocks, leaf decodes and
  scalar reduction use independently of EXPLAIN. This catches accidental
  heap reads and generic aggregation that produce correct answers.
  The hooks are removed before timing. A forced leaf scan still decodes
  the leased leaf after a successful heap visibility check.

### Which changes helped

The first 100,000-row matrix used one pair and 16 executions per read.
It identified problems to investigate. Use the independent final samples
below to evaluate the result. The host speed varied substantially.

* Building the read-mostly int4 index took 26.63× C CPU, allocated
  538.71 MiB and used 1,318 leaves against 483 on C. At 4 MiB of
  work_mem, profiling attributed 89% of build CPU to insertion one row
  at a time after a failed in-memory sort. Bounded sort runs keep
  eligible builds on the bulk path. The smaller return image also
  reduced WAL bytes by 7–27% across the five data types in alternating
  runs. Returning retired staging pages to the private pool saved
  35.6 MB of allocation per 240,000-row ASCII build.
* Fully visible read-mostly int4 point and range queries began at 3.28×
  and 7.45× C CPU. The range allocated 129.91 KiB per execution. The
  scalar reduction now decodes only its inputs after proving all
  filters, and plain projections can omit an unused comparison key.
  A live leaf can supply output after a successful heap recheck.
  Alternating tests at 75% coverage cut allocation by 85–88% for the
  range and improved CPU in 22 of 24 pairs.
* With churn and no visibility coverage, the first int4 range plan
  scanned the whole table at 17.32× C CPU. A bounded bitmap path
  reduced visits from 5,313 to 2,015 heap blocks. Four alternating
  pairs measured 17.1 and 1.54 ms per query before and after the
  change. This saves heap work even when index-only scans are disabled.
* Splitting packed leaves directly preserved per-TID payloads and
  avoided rebuilding the full leaf as Lisp objects. Appending 16,000
  rows to an 84,000-row index used 12–22% less CPU and 36–49% less
  allocation. All 25 pairs improved. A separate DELETE change copied
  current pages from the scan window and roughly halved physical read
  calls. Its CPU results varied. It leaves the WAL format unchanged.

### Final read costs

The frozen tree `d3e39393254` ran 120 fresh pairs of servers and
produced 5,400 records. Each engine executed 86,400 timed reads.
Six samples alternate engine and index order. Each read sample timed
60 executions. Use the median paired CPU ratio within each case, then
the median across cases. Other columns show the median for each engine
or counter separately. All timings include GC. Native and C count
server CPU. Elapsed time also includes the client reading the result.

| Strategy | ≤2× C CPU | ≤3× C CPU | Median | Worst |
| --- | ---: | ---: | ---: | ---: |
| Automatic | 32/80 | 80/80 | 2.13× | 2.72× |
| Forced index-only | 35/80 | 80/80 | 2.07× | 2.70× |
| Forced heap index | 11/80 | 68/80 | 2.34× | 3.73× |

The slowest automatic case was the fully visible UUID point query
after churn. Of the 12 heap controls over 3×, seven used numeric,
four used varchar and one used int4. The maximum was a fully visible
numeric range. The table below reports CPU ratios for all three scan
choices. Absolute times, native GC and allocation refer to one automatic
execution. The final column divides native heap control CPU by native
automatic CPU.

| VM | Query | CPU × C auto / leaf / heap | CPU µs native / C | Elapsed µs native / C | GC µs | KiB | Heap / auto |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 100% | Point | 2.25 / 2.33 / 2.24 | 347 / 138 | 2064 / 1815 | 0 | 32.3 | 1.73× |
| 100% | Range | 2.54 / 2.45 / 2.64 | 421 / 163 | 608 / 330 | 0 | 27.2 | 3.00× |
| 75% | Point | 2.24 / 2.21 / 2.20 | 394 / 163 | 2098 / 1847 | 0 | 34.6 | 1.47× |
| 75% | Range | 2.25 / 2.21 / 2.65 | 537 / 239 | 740 / 412 | 0 | 29.6 | 2.21× |
| 25% | Point | 1.99 / 1.94 / 2.49 | 463 / 215 | 2133 / 1873 | 0 | 34.1 | 1.29× |
| 25% | Range | 0.97 / 1.91 / 2.33 | 776 / 807 | 983 / 1002 | 5 | 29.6 | 1.41× |
| 0% | Point | 1.64 / 1.81 / 2.04 | 571 / 345 | 2190 / 1951 | 26 | 215.2 | 0.97× |
| 0% | Range | 1.85 / 1.82 / 2.37 | 1563 / 798 | 1800 / 1001 | 40 | 948.9 | 0.81× |

Each forced index-only scan read one VM page. Measured coverage was within
0.02 percentage points of each intermediate target. At 100% all 240
native index-only observations made zero heap fetches, including
automatic execution.
At zero coverage all 120 forced observations checked every candidate.
Here each fetch required a separate heap block. A candidate can be an
invisible version, so fetches plus direct returns can exceed scan rows.
Half units come from medians across the two activity patterns.

| VM | Query | Scan rows | Direct returns | Heap fetches | Distinct blocks, heap control |
| ---: | --- | ---: | ---: | ---: | ---: |
| 100% | Point | 474 | 474 | 0 | 474 |
| 100% | Range | 1896 | 1896 | 0 | 1896 |
| 75% | Point | 470.5 | 358.5 | 119 | 477.5 |
| 75% | Range | 1881 | 1432.5 | 477.5 | 1910 |
| 25% | Point | 463 | 121.5 | 363.5 | 485 |
| 25% | Range | 1851.5 | 485 | 1455 | 1940 |
| 0% | Point | 459 | 0 | 489 | 489 |
| 0% | Range | 1836.5 | 0 | 1955.5 | 1955.5 |

Native planning chose index-only scans at every positive coverage.
C chose the same paths except for ranges at 25%, where it used a
bitmap. At zero C used bitmaps for both queries. Native planning
chose an ordinary index scan except on the range after churn. That
bitmap visited 2,015 blocks and took 1.79 ms of CPU against 1.17 ms
for the forced heap index. The forced leaf plan took 0.87 ms and
allocated 29.7 KiB against 1,122 KiB for the bitmap. The current
P27 planner required some estimated heap savings before considering
index-only execution. P28 removed that eligibility gate; at zero VM
coverage the current planner can consider the path and choose it on cost.
Cost comparisons should still measure narrow decoding when every candidate
needs a visibility check.

For comparison with the first int4 run, the final read-mostly build
took 3.12× C CPU and allocated 33.55 MiB. Fully visible point and
range queries took 2.05× and 2.50× C CPU. The range allocated 26.18
KiB per execution. The zero-coverage range after churn took 1.96× C.

### Cost of storing included columns

The control has the same key and no included columns. COPY loads
98,000 rows before index creation. Append adds the last 2,000 with
the index live. DELETE and UPDATE each touch 6,250 rows in three
steps. Sum the three phase medians per type before taking the median
across types. For this table CPU and WAL ratios use each engine's
phase medians. A ratio of medians can differ from the median paired
ratio above. GC time and allocation are native covering costs.

| Phase | CPU × C plain / cover | Cover CPU ms native / C | Cover elapsed ms native / C | GC ms | Alloc MiB | Cover WAL MiB native / C | Native cover / plain CPU | Native cover / plain WAL |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| COPY | 2.44 / 2.46 | 255.8 / 107.2 | 271.1 / 124.1 | 12.0 | 121.5 | 40.56 / 36.65 | 1.00 | 1.00 |
| Build | 1.88 / 3.17 | 109.9 / 32.1 | 110.4 / 37.9 | 3.3 | 36.7 | 5.38 / 3.45 | 2.22 | 8.26 |
| Append | 2.93 / 2.22 | 17.1 / 7.7 | 18.2 / 8.8 | 0 | 5.1 | 2.54 / 0.90 | 1.64 | 1.73 |
| VACUUM ANALYZE | 1.07 / 1.07 | 29.1 / 27.4 | 29.5 / 28.0 | 0 | 1.5 | 0.01 / 0.02 | 0.99 | 1.00 |
| DELETE | 7.41 / 7.56 | 126.5 / 16.7 | 127.6 / 17.5 | 0 | 9.0 | 41.31 / 0.38 | 1.01 | 1.00 |
| UPDATE | 4.54 / 5.53 | 200.1 / 35.7 | 201.2 / 36.9 | 2.8 | 26.0 | 50.72 / 4.27 | 1.19 | 1.08 |
| VACUUM after churn | 3.27 / 3.44 | 146.7 / 42.8 | 147.2 / 43.2 | 3.5 | 61.5 | 89.52 / 0.69 | 1.06 | 1.05 |

Counting the transitions and ANALYZE steps separately gives 105 cases
per definition. The 3× CPU target held for 61 covering and 63 plain
cases. All 30 separate ANALYZE steps per definition passed, with
covering medians of 0.40–0.45× C. Seven covering builds exceeded the
target, reaching 3.52× for numeric. Both UUID appends exceeded it at
3.53× and 3.65×. Every sparse mutation and all five covering cleanup
vacuums exceeded it.

Full-page logging dominates sparse writes. DELETE already logged
41.34 MiB on the plain index. With INCLUDE the paired WAL ratio
against C was 110.13× for DELETE, 11.44× for UPDATE and 129.74× for
cleanup. The corresponding plain ratios were 110.20×, 13.14× and
130.41×. Reducing this overhead would require work on WAL and replay.

Leaf counts and total index sizes after append show the extra space
needed to retain each TID's values. Counts below are native / C.

| Status | Plain leaves | Covering leaves | Plain MiB | Covering MiB |
| --- | ---: | ---: | ---: | ---: |
| int4 | 80 / 85 | 580 / 483 | 0.64 / 0.68 | 4.57 / 3.81 |
| int8 | 106 / 85 | 681 / 483 | 0.84 / 0.68 | 5.36 / 3.81 |
| UUID | 80 / 85 | 681 / 584 | 0.64 / 0.68 | 5.36 / 4.60 |
| numeric | 80 / 85 | 570 / 468 | 0.64 / 0.68 | 4.48 / 3.70 |
| varchar | 106 / 85 | 2388 / 2322 | 0.84 / 0.68 | 18.73 / 18.24 |

### Resident memory

Each pair starts fresh. Subtract each process's own ready RSS from
its Linux high-water mark over the complete fixture, including setup
and maintenance. The plain control checks results without the timed
read sweep. The difference between these runs includes that extra work.

| Definition | Native ready / peak / growth MiB | C ready / peak / growth MiB | Growth ratio |
| --- | ---: | ---: | ---: |
| Plain, read-mostly | 93.71 / 174.25 / 80.56 | 14.35 / 83.11 / 68.72 | 1.19× |
| Plain, churn | 93.71 / 202.52 / 108.78 | 14.35 / 85.51 / 71.25 | 1.56× |
| Covering, read-mostly | 93.70 / 192.17 / 98.48 | 14.39 / 86.54 / 72.14 | 1.37× |
| Covering, churn | 93.71 / 238.74 / 144.99 | 14.32 / 90.47 / 76.17 | 1.90× |

Across the ten covering fixtures, median growth was 1.57× C.
All 20 plain and covering medians met the 3× target. Only covering
numeric after churn exceeded 2×, with 93.73 / 255.28 / 161.51 MiB
against 14.32 / 89.67 / 75.31 MiB, or 2.14×.

### Earlier workloads on the final tree

The 100,000-row trigram repeat matched C in all 189 pairs. With
three samples, 56 of 63 CPU medians fell within 3× C. The short and
broad searches used two executions each. Other indexed searches used
20. The unindexed loads took 3.68–3.95× C CPU. Product and random
deletes took 3.16× and 3.17×. The random build took 3.29×. Since the
original run its median CPU fell from 2.53 to 2.18 s while C fell
from 1.01 to 0.66 s. The broad name query took 4.36×. For the two
executions, median native CPU was 18.58 ms, including 10.09 ms of GC.
Separate warm ASDF processes used the same startup policy as the
original trigram measurement.

| Corpus | Native ready / peak / growth MiB | C ready / peak / growth MiB | Growth ratio |
| --- | ---: | ---: | ---: |
| Products | 154.62 / 281.35 / 126.73 | 19.28 / 57.83 / 38.51 | 3.29× |
| Names | 154.58 / 228.22 / 73.64 | 19.36 / 41.30 / 21.93 | 3.36× |
| Random | 154.63 / 337.38 / 182.75 | 19.38 / 88.88 / 69.50 | 2.63× |

The one-million-row bitmap repeat on the P27 tree used the P26 command
below. All 720 pairs matched. Native plans, visited pages, exact and lossy
counts, rechecks and candidate storage were unchanged from the P26
run. The two C runs differed in some costing and page counts. There
were 63 of 64 automatic medians within 3× C CPU, 64 of 64 sequential,
28 of 32 forced single-index and 59 of 64 forced bitmap. The four
unindexed loads took 3.40–4.89× C. The slowest forced bitmap measured
18.12× on the wide intersection below 10. GC accounted for 89 of
97 ms and 97 of 107 ms in two of the three samples.

The sole automatic miss was the wide equality intersection at 4 MiB.
It took 3.82× C CPU. It allocated 1.95 MB per query against 0.14 MB
at 64 KiB. Both used the same two indexes and touched one exact page.
The [sparse bitmap follow-up](#sparse-exact-bitmaps) measures the fix.

| Heap | Native ready / peak / growth MiB | C ready / peak / growth MiB | Growth ratio |
| --- | ---: | ---: | ---: |
| Clustered | 154.57 / 268.86 / 114.29 | 14.34 / 99.79 / 85.52 | 1.34× |
| Scattered | 154.58 / 299.63 / 145.05 | 14.42 / 99.93 / 85.58 | 1.69× |
| Correlated | 153.57 / 300.99 / 147.42 | 14.46 / 99.07 / 84.60 | 1.74× |
| Wide | 153.55 / 452.13 / 298.57 | 14.48 / 158.77 / 144.25 | 2.07× |

### Verification time and memory

On the final tree, the 24 correctness and build jobs took 161.85 s
elapsed and 303.16 s summed. The unit runner spent 32.47 s loading
production, 44.06 s loading tests and 30.76 s in execution. Its cold
cache was separate from the parallel strict compiler and checked server
image. The slowest SQL schedules were the two DROP waits at 24.27 s
combined and the GIN and BRIN recovery suite at 18.45 s. The separate
covering benchmark took 511.35 s. Its 120 pairs include fresh database
creation, startup, validation, timing and shutdown. Including the
short bitmap check, trigram repeat and full bitmap repeat, all 28
jobs took 1,122.94 s elapsed and 1,263.77 s summed. Sampling the
verification jobs and their descendants every 50 ms observed at
most four simultaneous Lisp images.

The recovery suite starts an isolated server 44 times. Repeating the same
selection with a warm ASDF cache took 55.8 s median in a no-init SBCL,
with 46.6 s in server startup. A preloaded image reduced this to 12.7 s
including 3.3 s of startup, plus a one-time 34.1 s image build. The
database, connection and recovery cut still start fresh each time.

Use the strict server image command above for cold qualification. Its
independent compiler must exit successfully and report completion. Only
its new private cache feeds the second, fresh image builder. A real
undefined constant, a missing completion marker and an incompatible mode
each failed closed. An alternating cold comparison on CPU 6 included
strict compilation, image creation, 412 paired statements and the
identical recovery tests. The original cold workflow compiled the backend
twice and took 98.54 and 85.48 s end to end. Sharing the checked cache
took 60.11 and 56.31 s. The second process compiled ten support files and
zero of the 546 backend files. Peak observed concurrency was three Lisp
images. Keep Quicklisp test caches separate from these no-init server
caches.

The harness now waits for the control socket before checking process
ownership and SQL readiness. Short control requests use the existing
Python client. The interactive client still exercises recovery after a
crash. With an already built server image the same suite took 14.65 and
13.97 s before these changes and 11.21 and 10.56 s after. Time in control
requests fell from 2.48–2.55 s to 0.43–0.50 s. Shutdown still took about
1.2 s.

A second comparison used eight fresh pairs, int8 and varchar(127), both
activity patterns, both indexes, 12 queries per measurement and 360
records per run. A warm no-init ASDF launch took 30.39 and 30.05 s, a
preloaded launch 22.46 and 21.82 s. The eight Lisp starts fell from
8.06–8.34 s to 0.35–0.44 s. Loading the two fixtures took 7.1–7.3 s,
measured reads 3.6–3.8 s, C initialization and startup 2.7–2.8 s, and
both shutdowns together 1.8–1.9 s. Ready and peak RSS also changed. Warm
launches measured 154 and 284 MiB, preloaded launches 93 and 239 MiB.
Growth was about 130 and 147 MiB respectively. C used 14 and 86 MiB.
Compare RSS deltas only within one launch policy.

A final check kept the same client, 36 queries per measurement and the
same two types while changing just the preloaded server. The last round
of leaf decoding and buffer reuse improvements reduced CPU or allocation
for individual operations. Wall time for this mixed suite was essentially
unchanged at 29.91 and 28.10 s before, 30.07 and 29.23 s after. The next
verification experiment should target cold test loading and measure a
full suite with and without a populated test-only cache. The unit runner
can overlap the server checks while it uses an independent cache and
private data directory.

## Native bitmap scans

See [P26](TODO-indexes.md#p26-bitmap-scans) for the candidate budget,
counter definitions and snapshot rules. Use the same RAM workspace and
C installation as the trigram checks. The C build needs contrib/pg_trgm
for the mixed predicates in the correctness suite.

```sh
cd src/lisp
python3 -u t/bitmap.py --postgres-bin "$PG_C_BINDIR"
taskset -c 6 python3 -u t/bitmap-performance.py \
  --postgres-bin "$PG_C_BINDIR" --rows 1000000 --queries 5 --samples 3 \
  --cases clustered wide scattered correlated
```

Each pair loads a million rows, builds two B-trees and runs ANALYZE.
Independent integer columns cover the Cartesian product of 1,000 values.
One layout clusters on a, another scatters the same rows. The holdouts
use bigint keys with 90% agreement, and scattered smallint keys with
a 127-byte varchar. Each comparison uses the same work_mem on both
engines. It disables parallelism on C and index-only scans on both engines.
It compares normal planning, sequential scans, single indexes for AND,
and forced bitmaps. One index cannot cover the disjunction. The Lisp
harness checks the physical scan used for plain COUNT separately from
EXPLAIN. It changes cost and planner hooks only in the disposable server.

Sweep both keys together through `= 1`, `< 10`, `< 50`, `< 500`.
Each sample times five uninstrumented counts per query, one for the
broadest term. Reverse the strategy order on even samples. All counts
must agree across engines and methods. EXPLAIN ANALYZE is a separate
execution. Its startup and total scan times include instrumentation and
can exceed plain query time. Single-index page counts are distinct
blocks over a separate run. C uses the matching CTIDs on a static heap.

The search used the placement of the heap, the selectivity of each
candidate and the number of pages that fit in memory. In the first
million-row run, the clustered `a<10 AND b<10` at 64 KiB picked a
single index that touched 1,001 blocks when the other needed only 55.
Pricing each single scan with its measured correlation brought the
median paired CPU ratio from 9.19× to 2.14× and native CPU from 6.69
to 1.13 ms. Repeated parameterized scans in joins still use a separate
random-page model. On the wide heap, the compact singleton offsets cut
`a=1 AND b=1` from 28 heap visits and 948 rechecks to one of each at
64 KiB. At 4 MiB the two exact arrays cost 1,877,792 bytes for that
same one match. A broad disjunction still favors sequential scans.

The following medians cover the wide heap. Time is in milliseconds per
query. Heap pages and candidate counts come from the native path.
The startup and total columns are instrumented. CPU and elapsed pairs
give native / C. Allocation is native decimal MB per timed query.

| Query and method | KiB | Exact / lossy | Rechecks | Candidate bytes | Startup / total | CPU | Elapsed | Alloc |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| AND =1 auto bitmap | 64 | 1 / 0 | 1 | 65,536 | 0.18 / 0.18 | 0.37 / 0.22 | 0.63 / 0.41 | 0.145 |
| AND =1 auto bitmap | 4096 | 1 / 0 | 1 | 1,877,792 | 0.56 / 0.56 | 0.60 / 0.23 | 0.84 / 0.47 | 1.949 |
| OR <10 bitmap | 64 | 9,193 / 2,561 | 130,247 | 65,520 | 0.67 / 64.93 | 27.01 / 34.98 | 27.46 / 35.49 | 0.131 |
| OR <10 bitmap | 4096 | 11,754 / 0 | 19,900 | 938,896 | 1.07 / 38.90 | 17.12 / 10.97 | 17.61 / 11.48 | 1.002 |
| OR <500 auto sequential | 64 | 21,277 heap pages | 1,000,000 rows | 0 | 0.04 / 316.64 | 73.74 / 50.29 | 74.36 / 62.09 | 0.370 |

For the scattered heap at 4 MiB, `a<10 AND b<10` read 100 pages via
BitmapAnd, 5,400 through the single native index and 5,406 sequentially.
The corresponding native CPU times were 7.07, 45.96 and 82.43 ms.
The correlated case visited 6,312 blocks through either bitmap budget.
At 4 MiB all were exact, with 9,900 rechecks. At 64 KiB 3,161 became
lossy and the executor rechecked 499,855 rows.

The six final jobs on tree `122f475bb17` took 1,787.6 s elapsed,
2,063.7 s summed. All 1,440 records passed, including setup and three
pairs per comparison. Use the median of the three paired CPU ratios.
Absolute CPU and wall times varied substantially during this run,
especially on the scattered and correlated heaps. Compare within pairs.

| Method | ≤2× C | ≤3× C | Median | Worst |
| --- | ---: | ---: | ---: | ---: |
| Automatic | 53/64 | 64/64 | 1.42× | 2.83× |
| Sequential | 63/64 | 64/64 | 1.29× | 2.30× |
| Single index | 28/32 | 30/32 | 1.47× | 5.85× |
| Bitmap | 34/64 | 62/64 | 1.92× | 3.22× |

All four misses were forced plans. At 64 KiB, the clustered bitmap
intersection below 50 took 3.02× and the scattered bitmap union below
500 took 3.22×. The wide single-index intersection below 50 took
5.56× at 4 MiB and 5.85× at 64 KiB.

Median ready / high-water / growth RSS in MiB over the whole run of
each fixture, including loading and building both indexes, was as follows.

| Heap | Native | C | Growth ratio |
| --- | ---: | ---: | ---: |
| Clustered | 153.02 / 280.72 / 127.67 | 14.35 / 99.83 / 85.52 | 1.49× |
| Scattered | 152.96 / 279.22 / 126.23 | 14.36 / 99.87 / 85.58 | 1.47× |
| Correlated | 152.95 / 286.16 / 133.29 | 14.48 / 99.08 / 84.65 | 1.57× |
| Wide | 152.96 / 449.10 / 296.11 | 14.35 / 158.58 / 144.23 | 2.05× |

### Sparse exact bitmaps

On the reviewed P27 tree the wide equality intersection returned one
tuple but reserved two arrays of 21,277 bitsets. More work_mem gave
the same plan and result at higher allocation cost. Deferring the
whole array until the first page with two offsets saved most allocation
on perfectly scattered inputs. Adding just one such page brought the
cost back, and dense intersections slowed by 6–14% in that trial.
The next version assigned a compact slot per touched block. A 25%
allowance for error still caused a second allocation on the wide heap.
Reserving twice the estimated input cardinality initially avoided it
on the same data. The [growth rules](TODO-indexes.md#candidate-sets-and-memory)
preserve exact capacity even if every estimate is wrong.

Each comparison ran twice in forward order and twice in reverse order
on one million rows. Each measurement used three groups of 24
equality intersections per server. The four standard layouts used the
P26 generator. One extra wide fixture put two matching rows on
the same page. Another drew both integer columns independently with
seed 82605. Each query matched C and kept the same native plan,
candidate count, heap pages and exact and lossy counts.

| 4 MiB equality intersection | CPU µs before / after | Paired CPU change | Allocation KiB before / after | Faster pairs |
| --- | ---: | ---: | ---: | ---: |
| Clustered | 297 / 290 | −5% | 514 / 323 | 3/4 |
| Scattered | 314 / 300 | −6% | 520 / 217 | 2/4 |
| Correlated | 939 / 846 | −13% | 603 / 247 | 3/4 |
| Wide | 577 / 330 | −40% | 1886 / 345 | 4/4 |
| Wide with two matches on one page | 592 / 297 | −50% | 1887 / 346 | 4/4 |
| Wide with random keys | 623 / 316 | −46% | 1883 / 384 | 4/4 |

The change column uses the median percentage change within pairs.
Absolute times and allocation use independent medians. Each version
ran twice with C first and twice with Lisp first. Pairing by server
startup order instead of adjacent runs still gave 12 wins in 12
wide-heap pairs, with median CPU savings of 40%, 50% and 46%. The
clustered saving fell to 0.2%, within noise. At 64 KiB the same
intersection still used the tight budget layout. Changes there
ranged from −13% to +2%. The dense 4 MiB intersection below 50 ranged
from −10% to +3%.

On tree `9d5698a51c6` the standard three-sample sweep matched all
720 C results. The 108 extra pairs on the six layouts also matched.
Compared with the P27 run, all native plans, index choices, candidate
counts, exact and lossy counts and heap page counts were unchanged.
The reserved bytes changed in 45 samples. For the wide equality
intersection they rose from 1,877,792 to 2,201,568 across both maps.
This includes the full growth reserve. Actual allocation per automatic
query fell from 1,902 to 392 KiB and median CPU from 745 to 319 µs.
The paired CPU median fell from 3.82× to 1.55× C.

In that sweep 62 of 64 automatic CPU medians met 3× C. The wide
intersection below 50 took 4.59× at 4 MiB. Two groups included 93
and 95 ms of GC. The clustered equality union at 64 KiB took 3.52×.
Its three samples ranged from 1.78× to 8.66× without GC or a change
in candidate storage.

The repeat ran all four layouts with `--samples 4`. C and Lisp each
started first twice per layout, reversing the sequence of plan modes
on alternate samples. All 960 pairs matched. The repeat met the CPU
goal in 63 of 64 automatic cases. Its one miss was the correlated
equality intersection at 4 MiB, at 3.20× C including GC in two groups.

Combining all seven paired ratios per case, including GC, gave a
median of 1.54× C and a worst of 2.96× for the 64 automatic cases.
All 64 sequential, 62 of 64 forced bitmap and 30 of 32 forced
single-index cases met 3×. At 64 KiB the forced clustered bitmap
intersection below 10 and union below 50 took 3.11× and 3.12×.
The forced wide single-index intersection below 50 took 5.22×
at 4 MiB and 5.72× at 64 KiB. Unindexed COPY took 3.59–4.89×.

The same revision matched all 189 trigram and 2,700 covering pairs.
For trigrams, 56 of 63 CPU medians met 3× C. The misses were three
loads, two deletes, the random build and the broad name query. On the
covering workload all 80 automatic reads and all 80 forced index-only
reads met 3×, with medians of 2.10× and 2.06×. All 240 fully visible
index-only observations avoided the heap. Forced heap reads met 3×
in 69 of 80 cases. Load and maintenance met 3× in 61 of 105 covering
cases and 59 of 105 plain cases. The first covering DELETE and UPDATE
batches took 7.69× and 5.58× C.

Median process RSS includes setup and the full workload. The bitmap
rows use all seven samples. The trigram and B-tree rows use the
original three- and six-sample protocols respectively. The B-tree
rows summarize the ten combinations of type and workload per index
definition. Each column has its own median.

| Workload | Native ready / peak / growth MiB | C ready / peak / growth MiB | Growth ratio |
| --- | ---: | ---: | ---: |
| Bitmap clustered | 153.44 / 268.50 / 115.07 | 14.28 / 99.93 / 85.58 | 1.34× |
| Bitmap scattered | 154.27 / 291.74 / 137.48 | 14.17 / 99.76 / 85.57 | 1.61× |
| Bitmap correlated | 154.27 / 309.58 / 155.37 | 14.34 / 98.95 / 84.66 | 1.84× |
| Bitmap wide | 154.21 / 454.38 / 300.18 | 14.29 / 158.59 / 144.31 | 2.08× |
| Trigram products | 154.27 / 283.85 / 129.63 | 19.41 / 57.95 / 38.60 | 3.36× |
| Trigram names | 154.25 / 226.71 / 72.51 | 19.41 / 41.32 / 21.95 | 3.30× |
| Trigram random | 154.21 / 335.48 / 181.27 | 19.28 / 88.86 / 69.58 | 2.61× |
| Plain B-tree | 94.47 / 195.23 / 100.74 | 14.35 / 83.90 / 69.58 | 1.44× |
| Covering B-tree | 94.48 / 212.40 / 117.95 | 14.29 / 89.35 / 75.01 | 1.60× |

## Native trigram search

See the [P25 contract](TODO-indexes.md#p25-trigram-search). Install the
matching C build of contrib/pg_trgm. Use a fresh RAM test workspace and a
free CPU. The measurement harness creates the C extension.

```sh
cd src/lisp
python3 -u t/trigram.py --postgres-bin "$PG_C_BINDIR"
python3 -u t/lossy-index-recovery.py trgm-crashes trgm-physical trgm-logical
taskset -c 6 python3 -u t/trigram-performance.py \
  --postgres-bin "$PG_C_BINDIR" --rows 100000 --samples 3 --queries 20
```

The P25 qualification tree `128535edb0d` ran against PostgreSQL 20devel
with C parallelism disabled and GIN fastupdate off. Each paired sample
starts fresh servers, loads 100,000 rows and verifies counts and ordered
top tens. Products and random strings use varchar(127), names use text.
The seed is 2505. Each thousand rows contains one exact needle and ten
lowercase variants with an extra word. Random alphanumerics hold out a
much larger vocabulary. All figures below are medians, with CPU ratios
calculated within each pair before taking the median.

### Search cost

Wall time and Lisp allocations are per query over 20 repetitions, two
for short and broad LIKE. Short uses two literal characters and a heap
scan. Folded uses ILIKE. The exact, one-typo and two-typo probes use
thresholds 1, 0.65 and 0.3. Ordered uses the two-typo filter and sorts
by the original needle's similarity and ID with LIMIT 10. Its separate
timing includes sorting and returning the ten rows.

Candidates, posting seeks and scalar CPU come from one additional
instrumented native EXPLAIN ANALYZE. For indexed filters the harness
requires one scalar call per candidate. Timing each call adds overhead,
especially for the short sequential control. That diagnostic CPU is
outside the timed latency and CPU columns.

| Data | Probe | Wall ms Lisp / C | CPU ratio | Lisp KiB | Candidates / hits | Seeks | Scalar µs |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| products | short | 9.31 / 5.67 | 1.68 | 119.8 | 100000 / 100 | 0 | 40643 |
| products | infix | 1.27 / 0.75 | 1.91 | 144.2 | 1100 / 100 | 8405 | 448 |
| products | folded | 1.33 / 0.87 | 1.67 | 145.8 | 1100 / 1100 | 8405 | 320 |
| products | broad | 6.45 / 2.83 | 2.50 | 1087.0 | 12390 / 12390 | 46695 | 4885 |
| products | exact | 5.60 / 3.17 | 1.89 | 497.5 | 1100 / 100 | 46224 | 2866 |
| products | one-typo | 6.94 / 3.08 | 2.26 | 497.5 | 1100 / 100 | 39900 | 2898 |
| products | two-typos | 6.10 / 3.02 | 2.12 | 496.7 | 1100 / 1100 | 33600 | 2855 |
| products | ordered | 11.26 / 4.39 | 2.71 | 983.5 |  |  |  |
| people | short | 6.79 / 4.53 | 1.55 | 124.7 | 100000 / 100 | 0 | 31090 |
| people | infix | 1.12 / 0.71 | 2.01 | 135.8 | 1100 / 100 | 6298 | 429 |
| people | folded | 1.23 / 0.93 | 1.63 | 160.3 | 1100 / 1100 | 12595 | 389 |
| people | broad | 8.50 / 2.97 | 3.03 | 826.4 | 10849 / 10849 | 61807 | 3502 |
| people | exact | 3.46 / 2.05 | 1.80 | 420.9 | 1100 / 100 | 31486 | 1889 |
| people | one-typo | 3.98 / 1.94 | 2.19 | 419.1 | 1100 / 100 | 25200 | 1910 |
| people | two-typos | 4.10 / 1.94 | 2.20 | 419.3 | 1100 / 1100 | 18900 | 2023 |
| people | ordered | 7.83 / 2.98 | 2.84 | 853.1 |  |  |  |
| random | short | 10.81 / 6.12 | 1.78 | 144.9 | 100000 / 2870 | 0 | 43246 |
| random | infix | 1.54 / 0.76 | 2.33 | 128.5 | 1101 / 1101 | 4211 | 393 |
| random | folded | 1.59 / 0.79 | 2.23 | 137.3 | 1100 / 1100 | 6301 | 328 |
| random | broad | 0.68 / 0.39 | 2.91 | 95.9 | 56 / 56 | 113 | 26 |
| random | exact | 4.55 / 2.33 | 1.91 | 437.7 | 1100 / 100 | 35702 | 2165 |
| random | one-typo | 5.12 / 2.22 | 2.45 | 438.5 | 1100 / 100 | 35275 | 2211 |
| random | two-typos | 6.18 / 2.27 | 2.87 | 436.8 | 1100 / 1100 | 35343 | 2143 |
| random | ordered | 9.01 / 3.30 | 2.97 | 892.0 |  |  |  |

Before building the index the two-typo probes took 315.0, 122.5 and
286.3 ms on Lisp and 177.0, 67.5 and 139.0 ms on C in the same corpus
order. After churn and VACUUM they took 3.44, 2.75 and 2.92 ms on Lisp
and 2.22, 1.57 and 1.58 ms on C. The live posting cutoff permits seeking
to the first position that can still satisfy the required count. In the
50,000-product development fixture this cut two-typo seeks from 549,280
to 16,800.

### Build and write cost

COPY precedes index creation. Update suffixes are the divisor selecting
every thousandth, hundredth or twentieth ID, for 0.1%, 1% and 5% churn.
The insert and delete each affect 1,000 rows. Build and VACUUM rates use
100,000 input rows. Allocation and GC CPU are for the whole Lisp phase.

| Data | Phase | CPU ms Lisp / C | Ratio | Alloc MiB | GC ms | WAL MiB Lisp / C | krows/s Lisp / C |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| products | copy | 115.5 / 25.9 | 4.46 | 40.8 | 3.2 | 6.0 / 3.9 | 836.7 / 3422.0 |
| products | build | 307.5 / 263.9 | 1.17 | 108.1 | 31.1 | 20.7 / 2.9 | 324.5 / 377.6 |
| products | update-1000 | 7.2 / 14.0 | 0.56 | 2.9 | 0.0 | 1.0 / 3.2 | 13.1 / 6.9 |
| products | update-100 | 107.9 / 63.8 | 1.60 | 134.4 | 10.4 | 8.8 / 9.9 | 9.2 / 15.3 |
| products | update-20 | 237.0 / 360.3 | 0.66 | 284.9 | 29.6 | 10.5 / 37.8 | 21.1 / 13.8 |
| products | insert | 4.2 / 57.5 | 0.07 | 3.8 | 0.0 | 0.3 / 20.3 | 220.6 / 17.1 |
| products | delete | 16.7 / 4.7 | 3.58 | 2.3 | 0.0 | 6.1 / 0.1 | 58.4 / 199.7 |
| products | vacuum | 64.9 / 30.3 | 2.14 | 22.3 | 2.4 | 32.3 / 3.0 | 1531.5 / 3188.8 |
| people | copy | 93.8 / 22.6 | 4.15 | 33.7 | 2.8 | 4.6 / 2.5 | 1034.4 / 3916.9 |
| people | build | 132.6 / 93.1 | 1.46 | 58.8 | 11.1 | 8.3 / 1.3 | 751.8 / 1066.6 |
| people | update-1000 | 6.4 / 7.9 | 0.88 | 1.9 | 0.0 | 0.9 / 2.5 | 14.7 / 12.1 |
| people | update-100 | 48.7 / 33.9 | 1.44 | 61.9 | 4.3 | 5.7 / 5.8 | 20.3 / 29.0 |
| people | update-20 | 111.3 / 145.5 | 0.76 | 148.4 | 14.1 | 6.3 / 17.0 | 44.7 / 33.9 |
| people | insert | 3.3 / 57.0 | 0.06 | 2.5 | 0.0 | 0.2 / 23.0 | 270.8 / 17.3 |
| people | delete | 13.8 / 4.6 | 2.95 | 1.4 | 0.0 | 4.6 / 0.1 | 70.8 / 197.8 |
| people | vacuum | 38.8 / 14.8 | 2.60 | 18.5 | 0.0 | 18.8 / 1.3 | 2542.0 / 6312.6 |
| random | copy | 112.1 / 27.9 | 3.81 | 40.4 | 3.3 | 5.8 / 3.7 | 867.3 / 3133.5 |
| random | build | 2528.6 / 1005.4 | 2.48 | 547.4 | 115.0 | 22.4 / 7.5 | 39.5 / 99.1 |
| random | update-1000 | 8.1 / 10.9 | 0.74 | 2.4 | 0.0 | 1.0 / 3.2 | 11.7 / 8.9 |
| random | update-100 | 195.0 / 69.7 | 2.86 | 80.5 | 8.0 | 25.3 / 10.5 | 5.1 / 14.2 |
| random | update-20 | 811.6 / 338.5 | 2.54 | 288.8 | 89.3 | 28.2 / 37.1 | 6.2 / 14.7 |
| random | insert | 5.5 / 61.6 | 0.09 | 2.8 | 0.0 | 0.2 / 19.1 | 170.7 / 16.1 |
| random | delete | 16.5 / 4.9 | 3.38 | 4.5 | 0.0 | 5.8 / 0.1 | 59.0 / 189.8 |
| random | vacuum | 97.2 / 54.6 | 1.67 | 20.8 | 5.1 | 35.6 / 7.6 | 1023.2 / 1782.3 |

### Space and remaining costs

All sizes are MiB. Posting payload counts the packed TIDs. Index size
includes the rest of the trees. The high-water mark spans the entire
run. Growth subtracts each process's own ready RSS within the sample.

| Data | Built index Lisp / C | Lisp postings | Ready Lisp / C | Peak Lisp / C | Growth Lisp / C |
| --- | ---: | ---: | ---: | ---: | ---: |
| products | 18.66 / 5.18 | 15.34 | 152.8 / 19.4 | 280.0 / 57.9 | 127.1 / 38.5 |
| people | 8.30 / 2.52 | 6.89 | 152.8 / 19.4 | 223.5 / 41.3 | 70.6 / 22.1 |
| random | 20.17 / 14.35 | 14.29 | 152.9 / 19.4 | 338.1 / 88.9 | 185.2 / 69.5 |

Of 63 phase medians, 57 were within 3× C CPU. The misses were the three
unindexed COPYs, two scattered deletes and the broad people search.
Random-string RSS growth was 2.67× C. Product and name growth missed the
target at 3.29× and 3.22×. The native format spends six bytes per posting
and logs page images. The remaining costs include that space and WAL,
repeated page visits on broad searches and the writer's transient pages.

Packed token grouping and in-page tuple replacement brought a 50,000-row
random build from 10.49 s and 11,003 MiB allocated to 2.76 s and 1,813 MiB
in development. Retiring private writer pages for reuse reduced a 100,000-row
random 5% update from 1,020 to about 289 MiB allocated. As a cross-class
check, one paired run on each 50,000-row JSONB workload gave 1.76× and
1.58× C build CPU and 46.7 and 47.4 MiB RSS growth. Their deletes still
cost 4.70× and 4.65× C, and VACUUM on the varied layout cost 4.20×.

## Native JSONB GIN

Run inside a leased RAM test workspace with the pinned C installation
and matching SBCL. The optional case names on the recovery test select
individual crash, physical replay and logical replication runs.

```sh
cd src/lisp
python3 -u t/lossy_indexes.py --postgres-bin "$PG_C_BINDIR"
python3 -u t/lossy-index-recovery.py gin-crashes gin-physical gin-logical
taskset -c 6 python3 -u t/lossy-index-performance.py \
  --postgres-bin "$PG_C_BINDIR" --samples 3 --queries 25
taskset -c 6 python3 -u t/lossy-index-performance.py \
  --postgres-bin "$PG_C_BINDIR" --workload varied --rows 100000 --samples 3 --queries 25
```

[Method and test coverage](TODO-indexes.md#p19-jsonb-gin). The P19
tree at `5ed8204c0b9` ran against C `0e073152f5f` with C parallelism
disabled and `fastupdate=off`. Each sample starts fresh servers.
The main case loads a million JSONB documents with repeating keys,
deep objects, 128-element arrays and structural near misses. The
100,000-row holdout adds a bigint ID, a varchar prefix, non-ASCII keys,
distinct numbers and a partial target list. Each selective phase runs
25 count queries. Sequential controls, common and empty predicates run
once. An untimed EXPLAIN ANALYZE observes the candidate stream and pages.

Medians of three paired CPU ratios follow. CPU and allocated MiB refer
to the whole phase on the million-document data. A page count is the
number of distinct candidate heap pages per query, independent of cache hits.

| Phase | Lisp/C CPU ms | CPU ratio | Holdout ratio | Lisp MiB allocated | Candidates / hits | Pages of 20,977 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Load | 1,570 / 593 | 2.66 | 1.72 | 357.2 | | |
| Heap rare | 242 / 77 | 3.16 | 2.59 | 0.3 | 1,000,000 / 100 | 20,977 |
| Heap deep | 218 / 106 | 2.06 | 1.87 | 0.3 | 1,000,000 / 100 | 20,977 |
| Heap array | 242 / 124 | 1.94 | 1.50 | 0.3 | 1,000,000 / 100 | 20,977 |
| Build | 3,115 / 1,743 | 1.79 | 1.31 | 2,515.0 | | |
| Rare key | 6.61 / 3.59 | 1.84 | 1.70 | 0.8 | 300 / 100 | 123 |
| Deep | 8.65 / 5.48 | 1.61 | 1.68 | 1.8 | 200 / 100 | 141 |
| Array | 10.50 / 5.01 | 2.04 | 1.01 | 1.0 | 200 / 100 | 124 |
| Union | 8.51 / 4.91 | 1.73 | 1.59 | 1.1 | 500 / 200 | 146 |
| Intersection | 11.63 / 26.58 | 0.44 | 1.00 | 1.0 | 100 / 100 | 100 |
| Common, heap | 233 / 91 | 2.56 | 2.20 | 0.3 | 1,000,000 / 1,000,000 | 20,977 |
| Empty, heap | 204 / 110 | 1.84 | 1.55 | 0.3 | 1,000,000 / 1,000,000 | 20,977 |
| Insert | 28 / 85 | 0.33 | 1.02 | 28.3 | | |
| Update | 390 / 138 | 2.95 | 2.65 | 215.9 | | |
| Delete | 285 / 58 | 4.96 | 4.45 | 84.1 | | |
| Vacuum | 457 / 146 | 3.13 | 4.58 | 253.0 | | |

Million-row write rates use elapsed time. Each churn statement affects
10,000 rows. The update and delete select different scattered IDs.

| Phase | Rows/s Lisp / C | WAL MiB Lisp / C |
| --- | ---: | ---: |
| Load | 635,051 / 1,678,295 | 165.1 / 190.1 |
| Build | 320,749 / 567,914 | 85.3 / 12.6 |
| Insert | 351,502 / 115,413 | 1.7 / 8.4 |
| Update | 25,531 / 62,419 | 80.1 / 8.6 |
| Delete | 34,870 / 129,714 | 78.7 / 1.1 |
| Vacuum | 2,183,121 / 5,823,938 | 231.4 / 11.2 |

The main native index occupies 69,607,424 bytes including 67,317,600
posting bytes, versus 15,056,896 bytes for the C index. The holdout
occupies 8,896,512 bytes including 5,390,988 posting bytes, versus
6,602,752 bytes for C. Native postings store uncompressed TIDs.

| Data set | Engine | Ready MiB | Peak MiB | Growth MiB |
| --- | --- | ---: | ---: | ---: |
| Million | Lisp | 153.3 | 431.6 | 278.2 |
| Million | C | 14.3 | 214.0 | 199.6 |
| Varied | Lisp | 153.3 | 240.6 | 87.4 |
| Varied | C | 14.4 | 63.0 | 48.6 |

Growth ratios were 1.39× and 1.80×. Every selective pair was within
3× CPU. The main sequential rare control, sparse DELETE and VACUUM
exceeded 3× on median. UPDATE reached 3.08× in one pair. Reusing the
posting page across seeks cut intersection allocation from 60 to 1 MiB,
and streaming unsorted tokens reduced build CPU from 4.30 s to 3.04 s
in the isolated trial. Skipping posting lists outside the dead block
span helped VACUUM on the larger heap. The remaining sparse-write cost
includes full-page WAL and scanning the heap for IDs. DELETE leaves
index cleanup to VACUUM. Compare any smaller log representation against
the existing replay, torn-write and heap slot reuse guarantees.

### JSONB GIN after the shared changes

The same commands on the final combined tree (`314703c53c3`) gave
the following medians. CPU time, GC time and WAL refer to 1M documents.
The allocation column shows both data sets.

| Phase | CPU ms Lisp / C | CPU ratio | Varied ratio | Lisp MiB 1M / varied | GC ms | WAL MiB Lisp / C |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Load | 1463.0 / 582.8 | 2.52 | 1.61 | 357.4 / 106.0 | 41.3 | 165.2 / 190.1 |
| Heap rare | 201.5 / 73.4 | 2.75 | 2.67 | 0.4 / 0.2 | 0.0 |  |
| Build | 2867.4 / 1745.6 | 1.64 | 1.32 | 2401.0 / 255.1 | 196.8 | 85.3 / 12.6 |
| Insert | 27.3 / 84.1 | 0.32 | 0.15 | 27.4 / 2.4 | 1.5 | 1.5 / 8.4 |
| Update | 357.9 / 128.5 | 2.74 | 1.47 | 235.1 / 14.4 | 17.1 | 80.1 / 8.6 |
| Delete | 250.2 / 54.3 | 4.61 | 4.16 | 13.6 / 1.1 | 0.0 | 78.8 / 1.1 |
| Vacuum | 366.8 / 139.1 | 2.64 | 3.33 | 190.2 / 26.5 | 9.6 | 226.8 / 11.2 |

The million-row index occupied 69,640,192 bytes, including 67,317,600
posting bytes. Rare, deep, array, union and intersection probes read
100, 145, 127, 145 and 100 of 20,982 native heap pages respectively.
Their candidate and result counts were unchanged. Across both workloads,
the 12 build and selective query medians ranged from 0.43× to 2.18×
C CPU. All 36 pairs were within 2.64×. Across all phases 29 of 32
medians were within 3×. Both DELETE cases and the varied VACUUM
exceeded 3×. The main UPDATE reached 3.01× in one pair.

The sparse DELETE has no ID index. It scans for `id % 100 = 1` and
writes full heap pages to native WAL. The following VACUUM must
also remove postings before slot reuse. Sharing the write workspace
reduced allocation in both phases. Trials of faster posting seeks
and integer remainder did little for total CPU. In a separate profile
before workspace reuse, the scan and row changes took 162–185 ms and
commit alone took 105–109 ms. Any change to page logging needs to
preserve crash recovery and slot reuse guarantees.
See [final RSS measurements](#memory-across-both-methods).

## Native BRIN min/max

[Supported SQL and summary rules](TODO-indexes.md#p24-brin-minmax).
Run the paired correctness test at the top of this file, then run each
measurement separately on an idle host. Use one available core in place
of CPU 6 if necessary.

```sh
cd src/lisp
python3 -u t/lossy-index-recovery.py brin-crashes brin-physical brin-logical
brin_trial() {
  taskset -c 6 python3 -u t/lossy-index-performance.py \
    --postgres-bin "$PG_C_BINDIR" --workload brin --samples 3 --queries 27 "$@"
}
for size in 1000000 10000000
do
  for order in sorted partial random
  do
    brin_trial --rows "$size" --order "$order" --widths 4 32 128
  done
done
brin_trial --kind int4 --widths 4 32 --payload
for kind in timestamp int2 date timestamptz
do
  brin_trial --kind "$kind" --widths 4 32
done
```

The combined run compared `314703c53c3` on SBCL 2.6.11.441 with C
`0e073152f5f` on a private RAM disk. Each sample used fresh servers
with C parallelism disabled. CPU ratios are medians of three paired
Lisp/C ratios. Times, rates and sizes are separate medians.

### Range width and physical order

The bigint key is a permutation of the same values for each size.
Partial shuffling permutes each 10,000-row group separately. Random
order uses a coprime stride across the table. The three queries select
0.01%, 1% and 25% of the rows starting at the midpoint. The narrow
probe ran 27 times, the medium probe five times and the broad probe
once. Random-order probes ran once each. An untimed EXPLAIN ANALYZE
precedes each timed series.

Each triple lists narrow, medium and broad results in that order. The
last column starts with build CPU, then gives the three query ratios.
Size is rounded to bytes per million rows. Read counts are distinct
candidate heap pages, including cache hits. Both engines have 5,406
pages at 1M and 54,055 at 10M.

| Order | Pages/range | Bytes/M Lisp / C | Pages read | Lisp ms/query | CPU build / narrow / medium / broad |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1M sorted | 4 | 40,960 / 57,344 | 4 / 60 / 1,356 | 0.39 / 0.80 / 9.24 | 1.55 / 1.08 / 0.94 / 0.79 |
| 1M sorted | 32 | 16,384 / 24,576 | 32 / 96 / 1,376 | 0.53 / 0.92 / 9.27 | 1.28 / 1.29 / 0.89 / 0.79 |
| 1M sorted | 128 | 16,384 / 24,576 | 128 / 128 / 1,408 | 1.05 / 1.15 / 9.52 | 1.29 / 1.02 / 1.00 / 0.81 |
| 1M partial | 4 | 40,960 / 57,344 | 60 / 60 / 1,356 | 0.69 / 0.74 / 9.46 | 1.55 / 1.03 / 0.88 / 0.82 |
| 1M partial | 32 | 16,384 / 24,576 | 96 / 96 / 1,376 | 0.99 / 0.92 / 9.56 | 1.28 / 1.22 / 0.95 / 0.82 |
| 1M partial | 128 | 16,384 / 24,576 | 128 / 128 / 1,408 | 1.06 / 1.08 / 9.39 | 1.29 / 1.02 / 0.94 / 0.80 |
| 1M random | 4 | 40,960 / 57,344 | 5,406 / 5,406 / 5,406 | 34.31 / 34.17 / 32.33 | 1.54 / 0.99 / 1.67 / 1.45 |
| 1M random | 32 | 16,384 / 24,576 | 5,406 / 5,406 / 5,406 | 33.28 / 34.12 / 32.68 | 1.27 / 0.99 / 1.66 / 1.46 |
| 1M random | 128 | 16,384 / 24,576 | 5,406 / 5,406 / 5,406 | 33.62 / 33.85 / 32.73 | 1.29 / 1.68 / 1.66 / 1.46 |
| 10M sorted | 4 | 33,587 / 47,514 | 12 / 544 / 13,520 | 0.91 / 4.27 / 80.71 | 1.50 / 0.69 / 0.73 / 0.73 |
| 10M sorted | 32 | 4,915 / 7,373 | 32 / 576 / 13,536 | 0.52 / 3.87 / 79.12 | 1.25 / 0.95 / 0.76 / 0.72 |
| 10M sorted | 128 | 2,458 / 3,277 | 128 / 640 / 13,568 | 1.02 / 4.24 / 78.64 | 1.26 / 0.97 / 0.78 / 0.72 |
| 10M partial | 4 | 33,587 / 47,514 | 60 / 544 / 13,520 | 1.22 / 4.39 / 81.68 | 1.47 / 0.76 / 0.74 / 0.74 |
| 10M partial | 32 | 4,915 / 7,373 | 96 / 576 / 13,536 | 0.93 / 3.91 / 79.93 | 1.23 / 0.91 / 0.75 / 0.72 |
| 10M partial | 128 | 2,458 / 3,277 | 128 / 640 / 13,568 | 1.02 / 4.29 / 80.37 | 1.21 / 0.93 / 0.77 / 0.73 |
| 10M random | 4 | 33,587 / 47,514 | 54,055 / 54,055 / 54,055 | 315.31 / 312.99 / 295.78 | 1.45 / 0.87 / 1.49 / 1.26 |
| 10M random | 32 | 4,915 / 7,373 | 54,055 / 54,055 / 54,055 | 305.84 / 310.32 / 304.98 | 1.22 / 0.84 / 1.47 / 1.32 |
| 10M random | 128 | 2,458 / 3,277 | 54,055 / 54,055 / 54,055 | 306.09 / 305.52 / 304.98 | 1.24 / 1.43 / 1.45 / 1.30 |

With four-page ranges the narrow sorted probe skipped 5,402 pages at
1M and 54,043 at 10M. The same probe without an index took 30.20 and
282.57 ms in Lisp. At 10M, 32-page ranges were faster. The
probe read 20 more heap pages and inspected fewer summaries.
Random input skipped zero pages at every range width.

### Writes and summary maintenance

After building the 128-page index, append 5% more rows, invalidate
range zero and time `brin_summarize_new_values`. Next, time an
UPDATE to a negative key on the last 10,000 or 100,000 rows and the first
VACUUM. Repeat VACUUM after an untimed UPDATE of the same rows to a
second negative key. All values in this table are Lisp/C CPU ratios.

| Order | Load | Append | Summarize | Update | Vacuum | Repeat |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1M sorted | 1.68 | 1.18 | 1.22 | 2.14 | 3.80 | 1.16 |
| 1M partial | 1.78 | 1.12 | 1.36 | 2.05 | 3.81 | 1.36 |
| 1M random | 1.75 | 1.06 | 1.26 | 2.09 | 3.42 | 0.90 |
| 10M sorted | 1.72 | 1.59 | 1.26 | 2.08 | 1.16 | 0.59 |
| 10M partial | 1.81 | 1.60 | 1.26 | 2.10 | 1.17 | 0.62 |
| 10M random | 1.78 | 1.59 | 1.28 | 2.12 | 1.49 | 0.98 |

For sorted input the rates below use elapsed time and count rows,
except for summarization (three and 22 ranges) and VACUUM (live table
rows, including those on skipped pages). WAL is the change in insert
position. Allocation and GC CPU cover the entire native phase.

| Phase | CPU ms Lisp / C | Units/s Lisp / C | WAL bytes Lisp / C | Lisp MiB / GC ms |
| --- | ---: | ---: | ---: | ---: |
| 1M Load | 619.68 / 362.72 | 1,607,767 / 2,736,224 | 44,582,242 / 72,211,664 | 219.35 / 21.4 |
| 1M Build | 71.54 / 55.46 | 13,895,301 / 17,905,163 | 18,035 / 30,744 | 0.32 / 0.0 |
| 1M Append | 32.85 / 27.73 | 1,500,375 / 1,777,326 | 2,243,784 / 4,927,784 | 21.90 / 3.6 |
| 1M Summarize | 4.02 / 3.29 | 686 / 837 | 8,308 / 432 | 1.18 / 0.0 |
| 1M Update | 54.92 / 25.68 | 180,282 / 384,817 | 904,180 / 1,525,008 | 6.22 / 0.0 |
| 1M Vacuum | 1.79 / 0.48 | 494,651,172 / 1,472,431,868 | 68,339 / 30,104 | 0.97 / 0.0 |
| 1M Repeat | 1.08 / 0.96 | 675,099,625 / 825,883,991 | 66,736 / 27,408 | 0.88 / 0.0 |
| 10M Load | 6154.16 / 3576.35 | 1,618,071 / 2,776,021 | 446,257,470 / 722,116,440 | 2044.09 / 152.1 |
| 10M Build | 695.17 / 549.44 | 14,371,752 / 16,565,870 | 26,309 / 64,280 | 0.66 / 0.0 |
| 10M Append | 313.79 / 196.70 | 1,590,228 / 2,516,192 | 22,338,816 / 37,312,232 | 207.29 / 16.8 |
| 10M Summarize | 35.76 / 28.41 | 609 / 757 | 16,516 / 6,936 | 1.29 / 0.0 |
| 10M Update | 514.45 / 248.42 | 191,862 / 330,800 | 8,945,032 / 19,535,264 | 60.10 / 8.1 |
| 10M Vacuum | 20.46 / 17.36 | 505,517,604 / 541,608,283 | 545,530 / 18,084,784 | 9.79 / 0.0 |
| 10M Repeat | 7.22 / 12.11 | 1,385,153,372 / 847,951,136 | 545,406 / 266,056 | 5.93 / 0.0 |

### Holdouts

Each sorted holdout loads 1M rows with four- and 32-page ranges.
The int4 table places 127 ASCII bytes before the key and omits the
tag on append. The int2 and date cases each have 10,000 distinct
values. Timestamps advance by one second. Build and narrow reads
below use width four, query ratios span both widths and writes use
width 32.

| Key | Heap pages | Narrow reads | Load | Build | Queries | Append | Summarize | Update | Vacuum | Repeat |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| int2 | 4,425 | 4 | 1.60 | 1.57 | 0.81–1.17 | 1.43 | 1.20 | 2.20 | 3.05 | 0.79 |
| int4 + tag | 21,277 | 8 | 2.49 | 1.78 | 0.83–1.59 | 2.59 | 2.48 | 2.54 | 4.47 | 0.13 |
| date | 4,425 | 4 | 1.72 | 1.54 | 0.79–1.67 | 1.55 | 1.26 | 2.25 | 3.08 | 0.75 |
| timestamp | 5,406 | 4 | 1.97 | 1.55 | 0.81–1.85 | 1.73 | 1.22 | 2.15 | 2.59 | 2.87 |
| timestamptz | 5,406 | 4 | 1.99 | 1.55 | 0.82–1.85 | 1.71 | 1.22 | 2.20 | 2.69 | 2.85 |

All 112 build and query medians were within 2× C CPU (0.69–1.85×).
The largest of 336 individual ratios was 2.12×. This includes the
random-order negative control. Both engines used sequential scans
for its broad queries. Native narrow and medium scans used BRIN but
read the whole heap.

Across all 189 BRIN phases, 183 medians were within 3×. The six misses
were first VACUUM runs at 1M rows. The widest gap was 4.47× for int4
with a tag (2.96 vs 0.62 ms). Visibility map coverage matters at this
scale. C scans can mark pages all-visible and a native ordinary index
build can prove visibility on uniform pages. In a separate C run,
VACUUM visited 56 of 5,730 blocks after the scans and width sweep.
A shorter sequence with one build and no prior full counts visited
5,677. Keep the sequence fixed for comparisons.
Both timestamp types also exceeded 3× on individual repeat samples.

The baseline streamed build allocated 122–165 MiB at 1M rows. Reusing
the heap read window and decoding just the key brought the sorted
four-page build to 0.42 MiB. On the int4 holdout, remembering the
bulk target page and avoiding nearly full pages cut WAL for the
narrow append from 167.8 to 1.7 MiB in an isolated trial. This left
about 0.9% more heap pages after the append.

### Memory across both methods

The workload measures the pg-lisp server process and the single C
backend serving the connection. Each sample resets the process high-water
mark at readiness. The three figures are ready RSS, absolute peak and
growth in MiB. The last column uses the median of the three paired
growth ratios.

| Case | Lisp ready / peak / growth | C ready / peak / growth | Growth ratio |
| --- | ---: | ---: | ---: |
| 1M sorted | 152.6 / 176.8 / 24.2 | 14.3 / 71.1 / 56.7 | 0.43 |
| 1M partial | 153.0 / 176.9 / 23.9 | 14.3 / 71.0 / 56.7 | 0.42 |
| 1M random | 153.1 / 179.5 / 26.5 | 14.3 / 71.0 / 56.8 | 0.47 |
| 10M sorted | 152.4 / 243.1 / 90.7 | 14.3 / 154.5 / 140.2 | 0.65 |
| 10M partial | 152.4 / 242.7 / 90.3 | 14.3 / 154.5 / 140.3 | 0.64 |
| 10M random | 153.0 / 247.6 / 94.6 | 14.4 / 154.7 / 140.2 | 0.67 |
| int2 | 152.5 / 177.3 / 24.8 | 14.3 / 62.7 / 48.4 | 0.51 |
| int4 + tag | 153.1 / 187.4 / 34.3 | 14.2 / 156.7 / 142.5 | 0.24 |
| date | 152.5 / 177.1 / 24.7 | 14.3 / 62.6 / 48.3 | 0.51 |
| timestamp | 153.2 / 180.5 / 27.3 | 14.3 / 71.0 / 56.7 | 0.48 |
| timestamptz | 153.0 / 180.6 / 27.5 | 14.3 / 71.0 / 56.8 | 0.49 |
| GIN 1M | 153.0 / 447.5 / 294.5 | 14.3 / 214.0 / 199.6 | 1.47 |
| GIN varied | 153.1 / 229.4 / 76.3 | 14.3 / 63.2 / 48.9 | 1.56 |

## GIN and BRIN verification time

On `0f1a88ede87` with unit phase reporting, the same GIN and BRIN
tests ran on pinned SBCL with private RAM fixtures and an
eight-image ceiling. Each strict compile and each combined unit suite
started with a separate cold cache. Native jobs each copied that run's
completed strict cache. The unit runner kept its own Quicklisp cache.

| Wall seconds | Serial | Strict first | Concurrent load |
| --- | ---: | ---: | ---: |
| Strict compile | 32.2 | 31.8 | 32.5 |
| Combined unit suite | 103.4 | 107.9 | 108.9 |
| Crash tests | 60.7 | 64.0 | 64.1 |
| Paired SQL | 22.2 | 23.6 | 23.8 |
| Physical and logical replication | 22.8 | 24.4 | 24.3 |
| Sum of batches | 241.2 | 251.7 | 253.6 |
| Elapsed including coordination | 241.5 | 140.0 | 109.1 |
| Peak observed Lisp processes | 3 | 6 | 6 |

In both parallel runs, strict compilation finished before the native
jobs started. One job ran crash tests. Another ran paired SQL, then
replication. The strict-first run also waited for the compiler before
starting the unit runner. The concurrent run started loading the unit
suite alongside strict compilation. The compiler finished over 40 seconds
before the first unit test ran in that trial.

Reserve capacity for subscribers and transient control clients. Check
the strict result before accepting any run. Run performance comparisons
separately on an idle host.

On the serial run, production compilation and loading took 30.9 s of
unit time, loading tests 42.0 s and execution 29.5 s. The same 2,819
Rove tests, 163 legacy cases (1,180 checks), 254 paired statements,
25 recovery scenarios and four clone tests passed in all schedules.
Loading the cold unit suite took longer than the entire crash batch.
Reuse an already loaded development image for focused checks between
full qualifications.

For repeated recovery tests on an immutable revision, an independent
trial used `t/build-performance-core.py --server-image` and set
`PG_LISP_CORE` to the resulting `pg.core`. The 53 disposable starts
in the crash batch fell from 56.8 to 3.7 s. Fixture creation and directory
cleanup each took under 0.01 s, control clients took 1.9 s and server
shutdown took 0.5 s. Paired SQL, crash and replication jobs passed
serially in 24.0 s, or 57.9 s including the 33.8 s image build. This
trial reused one private cache across the three jobs. Rebuild the image
on source or runtime changes and keep strict compilation separate.

## Fixed P01–P11 qualification

Run from the checkout root with a warm compilation cache, an installed C
PostgreSQL build and the same SBCL launcher and CPU as the baseline.
Choose a new output directory for each run. Keep both engine logs.

```sh
python3 -B src/lisp/t/performance-report-tests.py
taskset -c 6 python3 src/lisp/t/performance-suite.py \
  --postgres-bin "$PG_C_BINDIR" --output "$RESULTS"
python3 -B src/lisp/t/performance_report.py "$RESULTS"
```

[Suite v1](t/performance-suite.py) runs 161 jobs serially. The exact commands,
phase labels and sample counts are frozen by the manifest SHA-256. Changes
to workload definitions, sample counts or scoring require a new version and
a fresh comparison on both revisions. Keep experimental cases separate.
Historical results below use other selections and cannot establish a v1 delta.

| Group | Paired phases | Paired observations | Diagnostic jobs |
| --- | ---: | ---: | ---: |
| P01 statistics, tracking, concurrency and workload memory | 0 | 0 | 6 |
| P02 plain SQL and three EXPLAIN modes | 0 | 0 | 4 |
| P03 composite ranges, selectivity and writer contention | 0 | 0 | 3 |
| P04 expression, external and concurrent index builds | 0 | 0 | 3 |
| P05 scans, joins, fixed-width spill, skew and replay | 24 | 72 | 6 |
| P06 planner comparisons, ANALYZE, planning and execution | 0 | 0 | 7 |
| P07 catalogs | 5 | 15 | 0 |
| P08 array containment and point reads | 41 | 123 | 0 |
| P09 type rewrites | 3 | 9 | 0 |
| P10 foreign keys across primary, width, work and holdout suites | 66 | 198 | 0 |
| P11 primary views and ordered and shuffled holdouts | 28 | 868 | 0 |
| **Total** | **167** | **1,285** | **29** |

The primary score counts phases where **every pair** meets the limit.
Report CPU and RSS growth independently and together at 3× and 2×.
Also report passing observations out of 1,285. A phase with 31 view
samples has one vote in the primary score, just like a three-sample
catalog phase. Report diagnostic completion out of 29 separately.
These jobs check results, plans, spill, allocations, GC or contention.
They lack matched CPU and ready-relative RSS measurements and cannot
demonstrate the 3× target. P05 includes a Lisp-only inequality FULL JOIN
that C cannot execute. P06 compares plans on both engines.

[The report](t/performance_report.py) checks job status and paired labels,
engines and sample numbers. Missing, unsupported or duplicate measurements
leave the affected job incomplete. Denominators stay fixed. Preserve
`manifest.json`, `status.jsonl`, the per-job output and errors, and
`report.json`. Each phase records median CPU and elapsed milliseconds,
median ready RSS and growth, maximum absolute peak in KiB, median and worst
paired ratios and threshold counts. A zero C growth leaves the ratio
undefined. The gate directly compares absolute growth in that case.

CPU covers the Lisp process and the C session backend. P07 also records
`cluster_cpu_ns` for both engines as a separate series. Point reads use
50,000 rows, 3,000 reads per batch and both hits and misses. P10 isolates
each case on three fresh pairs. P11 uses 12,000 rows per type and 31
samples per phase. Measure allocations separately when the control socket
or forced collection would change the RSS high-water mark.

Judge changes by paired A/B measurements, phase medians, 2× headroom and
correctness on the affected workloads and independent holdouts. Reject
reproducible regressions. Keep reporting both all-sample phase and observation
counts. Investigate losses before attributing them to the patch. A single
outlier can move a whole phase across the threshold. Reserve full runs for
qualification and keep all observations, including outliers.

## Suite v1 after window peer and projection changes

The [current phase table](performance-v1-current.csv) covers `92a95349b14`
on CPU 6. All 167 phases and all 1,285 observations met both 3× limits.
The highest CPU ratio was 2.439× on the direct P11 primary varchar(127)
query. All 29 diagnostics passed. This qualification includes the changes
since `8a0f98ab596`. The [window comparisons](BENCHMARKING-joins.md#p06-aggregate-peer-output-and-scan-row-reuse)
isolate the latest change.

| Selection | Lisp peak KiB | Lisp growth KiB | C peak KiB | C growth KiB |
|---|---:|---:|---:|---:|
| Suite v1 | 249892 | 91228 | 111856 | 97288 |
| Independent groups | 274268 | 115324 | 99668 | 85304 |

Each column shows its own maximum. Growth uses each server's ready RSS.
The four independent groups passed 121/121 CPU medians, 118/121 complete
CPU phases, 360/363 CPU pairs and 363/363 RSS growth pairs. Three P03
bounded ranges each missed once, without measured GC.

| Range | Median CPU | Worst CPU |
|---|---:|---:|
| bp1_limit10 | 2.435× | 3.858× |
| bp100_limit10000 | 2.013× | 5.498× |
| bp1000_limit10000 | 1.869× | 3.256× |

The archive in `../pg-ha-artifacts/pg-window-check.bZ2vN1/suite` includes
the frozen harness revision, raw logs, independent reports and checksums.
The manifest matched the previous run. Regenerating the report from raw
logs reproduced both JSON and CSV byte for byte. All 132 scored job
checksums matched before and after the diagnostics.

## Suite v1 after shared page admission changes

The [phase table](performance-v1-shared-pages.csv) covers `8a0f98ab596`
on CPU 6. Changes since the [visibility run](#suite-v1-after-shared-heap-visibility-reads)
include fixed-width index build keys, transaction status reads,
scattered equality probes, window projections, integer output and
shared page admission. All growth pairs passed 2×, so joint scores
equal CPU scores.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 167/167 | 161/167 | 1,278/1,285 | 167/167 | 1,285/1,285 |
| 2× | 159/167 | 125/167 | 1,133/1,285 | 167/167 | 1,285/1,285 |

Maximum absolute peak RSS was 247,280 KiB for Lisp and 111,892 KiB
for C. Maximum growth above ready was 87,620 and 97,116 KiB.
The highest growth ratio was 1.346× on a full-width point miss.
The eight CPU medians above 2× were all point reads. Int8 hits at
depth 32 were highest at 2.319×. The parameterized index join
reached 1.862× with both engines taking more CPU than last time.

P11 accounted for all seven 3× misses. At 2×, 114 P11 observations
started missing and nine started passing, accounting for 105 of
the net loss of 107 pairs. Primary UUID views missed 3× twice.
Primary int4 direct,
primary int8 nested, ordered UUID join and ordered and shuffled
varchar joins each missed once. The worst was 3.367× for nested
int8 sample 19. All 28 view medians met 2×. Across those phases
the median change in median CPU was +26.08% for Lisp and +18.22%
for C. The frozen commands omit GC counters.

Four separate reference groups passed all 121 CPU medians and
359/363 CPU pairs at 3×. Every growth pair passed 2×. Peak and
growth are independent maxima in KiB.

| Supplemental run | CPU core | CPU pairs ≤3× | CPU pairs ≤2× | Peak Lisp / C | Growth Lisp / C |
|---|---:|---:|---:|---:|---:|
| Workload | 11 | 89/90 | 59/90 | 165,404 / 29,564 | 5,356 / 15,172 |
| Range | 9 | 132/135 | 122/135 | 274,620 / 111,620 | 115,080 / 97,176 |
| Index | 8 | 114/114 | 95/114 | 172,684 / 31,444 | 12,656 / 17,000 |
| Planner | 14 | 24/24 | 24/24 | 166,244 / 28,544 | 6,228 / 13,892 |

P01 indexed insert missed once at 3.097×. P03 bounded queries
missed once each at 1% LIMIT 10 and 100 (4.853× and 5.029×)
and 50% LIMIT 10 (3.059×). None recorded GC CPU.

The archive `../pg-ha-artifacts/pg-cache-suite.d9j3Qx` contains
the commands and raw results. The manifest and all 232 frozen Python
hashes matched. The portal snapshot check, 13 report tests and all
161 jobs including 29 diagnostics passed without retries. The 132
scored outputs kept their hashes through diagnostics. Regenerating
the report reproduced the JSON and phase CSV byte for byte.

All 45 P05 Lisp plans, 118 P06 reference records, nine execution
node sequences and 48 supplemental planner node sequences matched
the prior run. C retained the mixed sequential scan and changed
its row estimate from 20,065 to 20,015. P01 point reads held at
3,715 bytes/query without tracking and 6,083 with tracking, with
no measured GC. P02 sort CPU exceeded 2× in both qualifications
in rows, counters and timing modes (2.470×, 2.403× and 2.612×
respectively in this run).

### Alternating P11 checks after shared page admission changes

The 105-pair P11 loss at 2× did not repeat when alternating
`4e312ddad4b` and `8a0f98ab596` on CPU 6. Run all 12 frozen commands
twice per build with separate warm caches. Reverse build order
for each command in round two. Keep all 31 observations per phase
per round. These supplemental results in `view-comparison/` leave
the qualification counts above unchanged.

| Group | CPU pairs ≤3× old → new | CPU pairs ≤2× old → new | Median paired Lisp CPU change | C change |
|---|---:|---:|---:|---:|
| Primary | 722 → 728 of 744 | 610 → 628 | −4.01% | −2.77% |
| Ordered | 495 → 493 of 496 | 457 → 476 | −0.25% | +0.58% |
| Shuffled | 491 → 494 of 496 | 471 → 477 | −2.73% | −1.38% |
| All | 1,708 → 1,715 of 1,736 | 1,538 → 1,581 | −2.33% | −1.00% |

Both builds passed all 28 pooled CPU medians and all 1,736 RSS
growth pairs at 2×. Primary UUID fell from 140 to 131/186 at 2×,
with median paired CPU down 1.33% for Lisp and 1.96% for C.
Maximum absolute peak RSS on the new comparison was 161,896 KiB
for Lisp and 25,788 KiB for C, with growth up to 2,180 and
11,324 KiB respectively.

## Suite v1 after shared heap visibility reads

The previous qualification covered `4e312ddad4b`
on CPU 6. Changes since the [window state run](#suite-v1-after-window-state-reuse)
include partial index filtering, numeric storage, moving extrema,
RANGE positioning, ANALYZE sampling and shared heap visibility reads.
Every scored pair met both 3× limits. All RSS growth pairs met 2×,
so joint counts equal CPU counts.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 167/167 | 167/167 | 1,285/1,285 | 167/167 | 1,285/1,285 |
| 2× | 158/167 | 143/167 | 1,240/1,285 | 167/167 | 1,285/1,285 |

The highest CPU ratio was 2.496× on P11 nested UUID, sample 13.
The highest growth ratio was 1.344× on a P08 full-width miss.
Maximum absolute peak RSS was 247,584 KiB for Lisp and 111,904 KiB
for C. Maximum growth above each server's ready RSS was 87,948 and
97,388 KiB respectively.

At 2× CPU the suite gained seven medians, 17 complete phases and
59 pairs. P11 gained 36 pairs, P08 gained 18, P10 gained three and
P05 gained two. The remaining nine medians above 2× were six point
reads and three joins. The highest was P08 text127 hits at 2.223×.
Separate qualifications include changes in both engines' measured
CPU. For example, P08 full-width hits went from 2.099× to 1.911×
while Lisp rose from 150.20 to 164.04 ms and C rose from 70.65 to
85.92 ms. See the [paired scan results](BENCHMARKING-diagnostics.md#p02-shared-visibility-readers)
for the isolated effect of inlining visibility reads.

The four independent groups passed 121/121 CPU medians and 358/363
pairs at 3×, up three pairs. All RSS growth pairs met 2×. Peak and
growth are independent maxima in KiB.

| Supplemental run | CPU core | CPU pairs ≤3× | CPU pairs ≤2× | Peak Lisp / C | Growth Lisp / C |
|---|---:|---:|---:|---:|---:|
| Workload | 11 | 89/90 | 56/90 | 165,176 / 29,812 | 5,160 / 15,564 |
| Range | 9 | 133/135 | 128/135 | 275,032 / 100,044 | 114,884 / 85,664 |
| Index | 8 | 112/114 | 98/114 | 172,824 / 31,376 | 12,816 / 17,060 |
| Planner | 14 | 24/24 | 24/24 | 165,620 / 28,628 | 6,088 / 13,908 |

Each miss occurred once without measured GC. P01 tracking-off serial
mixed reached 3.047× (median 2.437×). P03 bounded 1% LIMIT 10000 and
10% LIMIT 100 reached 3.034× and 3.949× (medians 1.840× and 1.730×).
P04 concurrent distinct unique and four equal key groups reached
3.163× and 3.123× on their first samples (medians 2.431× and 2.107×).
Lisp allocated 1,876,832 and 1,924,288 bytes respectively in every
sample of those builds.

Archive `../pg-ha-artifacts/pg-visibility-suite.dT7CvT` retains the
single run. The manifest and 232 frozen Python hashes matched. All
13 report tests and all 161 jobs including 29 diagnostics passed
without retries. Hashes of the 132 scored jobs held through diagnostics.
Regeneration reproduced the report JSON and phase CSV byte for byte.
All 45 P05 Lisp plans, 118 P06 reference records, nine P06 execution
node sequences and 48 supplemental planner node sequences matched.
C retained the P05 mixed sequential scan with a new row estimate.
P01 point reads held at 3,715 bytes per query without tracking and
6,083 with tracking, with no measured GC.

## Suite v1 after window state reuse

The earlier qualification covered `203c6166e1a`
on CPU 6. The 12 commits since the [packed sort run](#suite-v1-after-packed-window-sorts)
include aggregate transitions, stacked windows, incremental sorting
under LIMIT and P01 allocation changes. All RSS growth pairs met 2×,
so joint counts equal CPU counts.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 167/167 | 166/167 | 1,283/1,285 | 167/167 | 1,285/1,285 |
| 2× | 151/167 | 126/167 | 1,181/1,285 | 167/167 | 1,285/1,285 |

Both 3× misses came from P11 primary int4 view (median 1.482×).
Samples 15 and 25 took 0.966 and 1.185 ms of Lisp CPU against
0.301 and 0.352 ms of C CPU. The scored records omit GC counters.
Maximum absolute Lisp / C RSS reached 246,232 / 111,860 KiB. Maximum
growth above ready was 86,656 / 97,272 KiB. The highest paired
growth ratio was 1.364×.

At 2×, CPU lost nine medians, 16 complete phases and 21 pairs.
P05 lost two pairs and P11 gained two. P08 fell from 107 to 86 of
123 pairs. Twelve P08 medians moved above 2× and three UUID medians
moved below. Prepared UUID hits improved from 2.365× to 1.552×,
with median Lisp CPU down from 170.62 to 127.59 ms and C up from
72.19 to 86.47 ms. Prepared int8 hits went from 1.864× to 2.129×,
with Lisp up from 145.97 to 170.11 ms and C up from 78.40 to
81.02 ms. Prepared text hits crossed 2× even though Lisp fell from
166.82 to 162.96 ms, as C fell from 107.25 to 79.85 ms. These
separate runs cannot isolate the effect of any one change.
P01 point reads held at 3,715 bytes per query without tracking and
6,083 with tracking, with no measured GC.

The independent holdouts passed 121/121 CPU medians and 355/363
pairs at 3×, down five pairs. All growth pairs met 2×. Peak and
growth are independent maxima in KiB.

| Supplemental run | CPU core | CPU pairs ≤3× | CPU pairs ≤2× | Peak Lisp / C | Growth Lisp / C |
|---|---:|---:|---:|---:|---:|
| Workload | 11 | 89/90 | 49/90 | 165,728 / 29,808 | 5,636 / 15,432 |
| Range | 9 | 130/135 | 122/135 | 274,584 / 99,680 | 115,112 / 85,488 |
| Index | 8 | 112/114 | 88/114 | 172,836 / 31,576 | 12,772 / 17,132 |
| Planner | 14 | 24/24 | 24/24 | 166,268 / 28,536 | 6,172 / 13,816 |

Each miss occurred once without measured GC. All five affected
bounded P03 ranges used less median Lisp CPU than before. The worst
pair at one basis point and LIMIT 100 took 0.413 versus 0.080 ms
(5.184×), with 131,040 bytes allocated in all three samples.
P01 tracking-off serial mixed reached 3.038× (median 2.014×).
P04 partial expression lookup and ordinary external build reached
3.063× and 3.425×. Their medians were 2.691× and 2.888×. Lisp CPU
rose from 2.224 to 2.870 ms and 1.530 to 1.668 ms respectively.

Archive `../pg-ha-artifacts/pg-state-suite.OOPmOt` retains the single
run. The manifest and all 232 frozen Python hashes matched. All 13
report tests and 29 diagnostics passed. Hashes of the 132 scored
jobs held through diagnostics. Regeneration reproduced the JSON and
CSV byte for byte. All 45 P05 Lisp plans, 118 P06 reference records,
nine P06 execution node sequences and 48 supplemental planner node
sequences held. C retained the mixed sequential scan with new estimates.

## Suite v1 after packed window sorts

The earlier qualification covered `b96433d83da`
on CPU 6. The 26 commits since the [previous run](#suite-v1-after-private-replacement-pages)
include heap visibility, hash builds, rewrites and window execution.
Joint counts equal CPU counts because every growth pair met 2×.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 167/167 | 166/167 | 1,284/1,285 | 167/167 | 1,285/1,285 |
| 2× | 160/167 | 142/167 | 1,202/1,285 | 167/167 | 1,285/1,285 |

P11 primary UUID view sample 23 took 1.165 ms of Lisp CPU and 0.381 ms
of C CPU (3.055×). The median was 1.829×. Scored samples do not record
GC. Maximum absolute Lisp / C RSS was 243,528 / 111,868 KiB. Maximum
growth above ready was 83,956 / 97,292 KiB, with worst paired ratio 1.352×.

At 2×, three more phases passed every sample, while two fewer medians
and eight fewer pairs passed. P11 lost eight pairs, P10 two and P05 one.
P09 gained three. Text to int4 moved from 2.072× to 1.510× with Lisp
CPU down from 31.22 to 22.49 ms and C down from 15.07 to 14.99 ms.
P08 held 107/123 pairs within 2×. Prepared int4 and full-width medians
now met 2×. UUID prepared and pipelined hits and misses and the int8
pipeline miss exceeded 2×. For UUID pipeline misses, Lisp rose from
29.46 to 33.83 ms while C fell from 15.45 to 13.55 ms (2.541×).
The other two medians above 2× were P05 text join and parameterized
index at 2.023× and 2.004×. Tracked P01 point reads held at 6,083
median bytes per query with no measured GC.

The separate holdouts passed 121/121 CPU medians and 360/363 pairs at
3×. All growth pairs met 2×. Peak and growth are independent maxima in KiB.

| Supplemental run | CPU core | CPU pairs ≤3× | CPU pairs ≤2× | Peak Lisp / C | Growth Lisp / C |
|---|---:|---:|---:|---:|---:|
| Workload | 11 | 90/90 | 50/90 | 165,476 / 30,080 | 5,476 / 15,560 |
| Range | 9 | 132/135 | 115/135 | 274,432 / 100,380 | 114,352 / 85,916 |
| Index | 8 | 114/114 | 95/114 | 172,964 / 31,480 | 12,932 / 17,160 |
| Planner | 14 | 24/24 | 23/24 | 166,312 / 28,540 | 6,288 / 13,832 |

Three P03 bounded probes missed once each without measured GC.
At 10 basis points with LIMIT 10, sample 3 used 3.260 ms versus
0.131 ms (24.973×). Lisp allocated 414,736 bytes versus 135,952–163,808
in the other two samples. The median was 2.139×. At one basis point
with LIMIT 10000 and 100 basis points with LIMIT 100 the respective
medians were 2.557× and 1.780×.

Archive `../pg-ha-artifacts/pg-packed-suite.ly7Qom` retains both attempts.
The frozen manifest and all 232 Python hashes matched. All 13 frozen
report tests passed. The first run completed all 132 scored jobs and
28/29 diagnostics. A port collision prevented P01 tracking-off startup.
Only that diagnostic was rerun on CPU 6, completing 29/29. The original
and recovered phase tables matched byte for byte, and all 132 scored
hashes held through diagnostics. Regeneration reproduced the recovered
JSON and CSV exactly. The separate workload run stopped at server startup
after 14 pairs with no surviving server log. Its complete replacement
supplies all 90 workload pairs. All 45 P05 Lisp plans and P06 execution
node sequences held. C retained the mixed sequential scan with new estimates.

## Suite v1 after private replacement pages

The earlier qualification covered `2f87dedf53d`
on CPU 6. Every growth pair met 2×, so joint counts equal CPU counts.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 167/167 | 166/167 | 1,284/1,285 | 167/167 | 1,285/1,285 |
| 2× | 162/167 | 139/167 | 1,210/1,285 | 167/167 | 1,285/1,285 |

P11 primary UUID direct was the only phase with a miss at 3×.
Sample 11 took 1.135 ms of Lisp CPU and 0.329 ms of C CPU (3.454×).
Its phase median was 1.657×. The same phase missed once in the
[previous qualification](#suite-v1-after-local-reader-admission).
The scored observations do not measure GC. Maximum absolute Lisp / C
RSS was 245,324 / 111,744 KiB and maximum growth was 85,660 / 97,164
KiB. The worst paired growth ratio was 1.360×.

CPU pairs at 2× rose by 46. P11 gained 19, P08 gained 17, P05 five,
P09 three and P10 two. P07 held all 15. Within P08, depth-32
pipelines went from 8 to 27 of 30 and serial prepared reads from
26 to 24 of 30. Prepared int4 misses used slightly less Lisp CPU
(123.82 → 122.66 ms) while C fell from 75.37 to 57.14 ms. Four P08
medians remained above 2×, covering hits and misses for prepared
int4 and the full-width point case. P01 tracked point reads stayed
at 6,083 median bytes per query with no measured GC.

The fifth median above 2× was P09 text to int4 (2.072×). The
[private replacement writer](BENCHMARKING-storage.md#p09-private-replacement-pages)
also had separate paired comparisons. In Suite v1 shuffled int4 to
int8 fell from 33.01 to 22.76 ms of Lisp CPU (2.327× → 1.551×).
Ordered int4 to int8 fell from 21.14 to 18.80 ms and text to int4
from 32.72 to 31.22 ms. The suite spans multiple changes.

Separate holdouts passed 121/121 CPU medians and 361/363 pairs at
3×. All 363 growth pairs met 2×. Peak and growth are independent
maxima in KiB.

| Supplemental run | CPU core | CPU pairs ≤3× | CPU pairs ≤2× | Peak Lisp / C | Growth Lisp / C |
|---|---:|---:|---:|---:|---:|
| Workload | 11 | 90/90 | 51/90 | 164,992 / 29,824 | 5,004 / 15,368 |
| Range | 9 | 134/135 | 114/135 | 273,364 / 100,020 | 113,616 / 85,564 |
| Index | 8 | 113/114 | 92/114 | 172,336 / 31,448 | 12,500 / 17,132 |
| Planner | 14 | 24/24 | 24/24 | 165,508 / 28,536 | 5,704 / 13,896 |

Both misses were sample 2 with zero measured GC. P03 bounded at
5,000 basis points and LIMIT 10000 reached 3.924× (median 1.711×).
P04 external concurrent build reached 3.766× (median 2.529×).
The previously flagged P03 bounded LIMIT 10000 at 100 basis points
fell from 2.960× to 1.928× on median.

Archive `../pg-ha-artifacts/pg-rewrite-suite.fYOcGQ` holds the
observations and independent counts. The manifest and all 232
Python files matched the frozen harness. All 13 report tests and
161 jobs passed, including 29/29 diagnostics. The 132 scored files
retained their hashes through diagnostics. Regenerating the report
reproduced JSON and CSV byte for byte. All 45 P05 Lisp join plans
and P06 execution node sequences held. C's mixed scan retained its
node types with different cost and row estimates.

## Suite v1 after local reader admission

The previous phase table covered `becb504dacd`
on CPU 6. Every growth pair met 2×, so joint counts equal CPU counts.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 167/167 | 165/167 | 1,283/1,285 | 167/167 | 1,285/1,285 |
| 2× | 151/167 | 131/167 | 1,164/1,285 | 167/167 | 1,285/1,285 |

Compared with [shared clean reads](#suite-v1-after-shared-clean-reads),
both previous 3× misses cleared. Two P11 primary samples missed.
UUID direct sample 29 took 1.300 ms against 0.402 ms (3.230×,
phase median 1.458×). Nested varchar127 sample 7 took 1.401 ms
against 0.458 ms (3.057×, phase median 1.840×).

At 2× seven more CPU medians passed, but 26 fewer pairs passed.
P11 fell from 847 to 800 of 868. Primary UUID and varchar accounted
for 39 of the 47 lost pairs. Across direct, view and nested varchar,
the median of Lisp phase CPU medians rose from 0.739 to 0.865 ms
and C rose from 0.459 to 0.494 ms. Across all 28 P11 phases the
median of CPU ratios stayed close (1.371× to 1.364×).

P08 gained 28 pairs at 2× (62 → 90 of 123). Prepared reads improved
from 12 to 26 of 30 and pipelines from 1 to 8 of 30. Across ten phases
per mode, median changes in Lisp CPU were −11.7% and −13.8% respectively.
Simple reads increased 3.4% and kept all 30 pairs within 2×. P01 tracked
point reads fell from 6,252 to 6,083 median bytes/query with zero measured GC.

P09 ordered int4 to int8 rewrites fell from 28.47 to 21.14 ms of median
Lisp CPU. Shuffled rewrites rose from 25.17 to 33.01 ms and text to int4
from 29.46 to 32.72 ms. In both slower cases all three samples grew RSS
during the rewrite, up from zero change previously. These cross-run
comparisons cannot isolate the cause. All nine pairs met 3×.

Lisp peaked on int4 spill at 159,888 / 247,796 / 87,908 KiB ready /
peak / growth. C peaked on interval spill at 14,708 / 111,896 / 97,188 KiB.

Separate holdouts passed 121/121 CPU medians and 359/363 pairs at 3×.
All 363 growth pairs met 2×. Peak and growth are independent maxima in KiB.

| Supplemental run | CPU core | CPU pairs ≤3× | CPU pairs ≤2× | Peak Lisp / C | Growth Lisp / C |
|---|---:|---:|---:|---:|---:|
| Workload | 11 | 90/90 | 49/90 | 164,904 / 30,056 | 5,144 / 15,556 |
| Range | 9 | 131/135 | 118/135 | 273,580 / 100,092 | 113,636 / 85,780 |
| Index | 8 | 114/114 | 90/114 | 172,668 / 31,468 | 12,656 / 17,084 |
| Planner | 14 | 24/24 | 23/24 | 165,832 / 28,544 | 6,192 / 13,964 |

All four supplemental P03 bounded misses came in sample 3 with zero measured GC.
At 10 basis points LIMIT 10 and 100 reached 4.422× and 4.017×.
At 100 basis points LIMIT 100 and 10000 reached 4.795× and 3.130×.
The last median rose from 1.785× to 2.960×. Range plans were unchanged.

Archive `../pg-ha-artifacts/pg-admission-suite.dpcpE3` holds the raw
records, comparisons and independent counts. The manifest and 232 Python
files matched the frozen harness. All 13 report tests and all 161 jobs
passed. The 132 scored files retained their hashes through the 29
diagnostics. Regenerated JSON and CSV matched byte for byte. All 45
P05 Lisp join plans and P06 execution node sequences held. Only costs
and row estimates changed in C's mixed scan.

### Paired range and view checks after local reader admission

Compare `0d5a4e44347` and `becb504dacd` on the workloads that lost
pairs in qualification. Each build passed its portal snapshot test
and used its own compilation cache. These are supplemental comparisons.
The [qualification counts](#suite-v1-after-local-reader-admission) stand.

On CPU 9 alternate build order across six rounds of the full
million-row range matrix with fresh C and Lisp servers per build.
Both builds passed all 270 CPU pairs at 3× and all 270 growth pairs
at 2×. All 45 CPU medians met 2×. Ordered results and plan checks
passed. Plans matched after removing cost and row estimates.

| P03 scan | CPU pairs ≤2× old → new | Median paired Lisp CPU change | C change |
|---|---:|---:|---:|
| Sequential | 86 → 90 of 90 | +1.56% | +0.08% |
| Equality | 90 → 90 of 90 | −2.90% | −0.35% |
| Bounded | 84 → 84 of 90 | +1.58% | +0.39% |

At 100 basis points and LIMIT 10000, bounded median CPU moved from
1.868× to 1.866× with a new maximum of 2.023×. Neither build recorded
GC in that phase. The other three bounded phases that missed 3× in
the supplemental qualification run all passed 6/6 at 2× on both builds, though median paired
Lisp CPU increased 5.53–11.22% on those short probes. Median paired
allocation change across bounded probes was zero. Maximum Lisp/C RSS
was 274,056/108,048 KiB on the newer comparison with maximum growth
114,196/93,652 KiB.

On CPU 6 run all 12 frozen P11 commands twice per build, reversing
build order for each command in the second round. Each command keeps
31 observations per phase. Validate with the frozen report reader.
All 28 pooled CPU medians met 2× on each build. The prior 47-pair
drop at 2× did not repeat. Counts moved from 819 to 823 in round one
and 799 to 806 in round two, out of 868 each.

| P11 group | CPU pairs ≤3× old → new | CPU pairs ≤2× old → new | Median paired Lisp CPU change | C change |
|---|---:|---:|---:|---:|
| Primary | 741 → 744 of 744 | 645 → 658 | −3.14% | −2.59% |
| Ordered | 496 → 495 of 496 | 484 → 481 | −0.92% | +0.96% |
| Shuffled | 494 → 495 of 496 | 489 → 490 | +0.26% | −0.51% |

Primary UUID and varchar improved from 139 to 153 and 138 to 140
of 186 pairs at 2× respectively. C CPU also fell on both types.
The two new 3× misses were ordered UUID join sample 11 in round one
(3.101×) and shuffled varchar join sample 31 in round two (7.095×).
All 1,736 growth pairs per build met 2×. Maximum Lisp/C RSS on the
new build was 165,368/25,952 KiB with growth up to 5,508/11,588 KiB.
The frozen view commands omit allocation counters. Keep the two misses
without assigning a cause.

See `../pg-ha-artifacts/pg-range-admission.Zjf2ZF` for the raw
comparisons, phase reports and scripts.

## Suite v1 after shared clean reads

The [shared clean read phase table](performance-v1-clean-reads.csv) covers
`0d5a4e44347` on CPU 6. Every growth pair met 2×, so the joint
counts equal the CPU counts.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 167/167 | 165/167 | 1,283/1,285 | 167/167 | 1,285/1,285 |
| 2× | 144/167 | 125/167 | 1,190/1,285 | 167/167 | 1,285/1,285 |

Compared with the [previous qualification](performance-v1-scan-reuse.csv),
six previous 3× misses cleared and one new miss appeared. P08 UUID
pipeline hits and misses now have medians of 2.458× and 2.561×.
All six UUID pipeline pairs passed. P08 text127 hit sample 2 reached
3.029×. P11 shuffled UUID bounded sample 22 reached 4.999× and
missed at the same position in the previous run. Neither record
measured GC. The [four-client P08 gap](BENCHMARKING-probes.md#sharing-resident-clean-pages)
remains separate from these single-session results.

Lisp reached its highest absolute RSS on int4 spill at 159,400 /
248,236 / 88,836 KiB ready / peak / growth. C peaked on interval
spill at 14,512 / 111,668 / 97,156 KiB.

The separate holdouts passed 121/121 CPU medians at 3× and
363/363 growth pairs at 2×. P03 bounded LIMIT 100 at one basis
point missed once at 3.287× with zero measured GC. Peak and
growth are independent maxima in KiB.

| Supplemental run | CPU core | CPU pairs ≤3× | CPU pairs ≤2× | Peak Lisp / C | Growth Lisp / C |
|---|---:|---:|---:|---:|---:|
| Workload | 11 | 90/90 | 52/90 | 163,060 / 29,804 | 3,080 / 15,484 |
| Range | 9 | 134/135 | 118/135 | 264,860 / 111,592 | 104,744 / 97,348 |
| Index | 8 | 114/114 | 88/114 | 171,816 / 31,468 | 12,172 / 17,020 |
| Planner | 14 | 24/24 | 23/24 | 165,864 / 28,476 | 6,112 / 13,764 |

Archive `../pg-ha-artifacts/pg-clean-suite.Yl6kMJ` holds the raw
records and independent calculations. The frozen manifest and all
232 Python files matched. All 13 report tests passed. The 132 scored
jobs finished before the 29 diagnostics. All jobs succeeded, and the
scored files kept their hashes through the statistics reload. After
restoring the baseline and previous CSV inputs for comparison, the
regenerated JSON and CSV matched the original outputs byte for byte.
All 45 P05 Lisp plans and the P06 node sequences held. Only costs and
row estimates changed in C's mixed scan. P01 tracked point reads
stayed at 6,252 median bytes per query with no measured GC.

## Suite v1 after scan reuse and vacuum changes

The [scan reuse phase table](performance-v1-scan-reuse.csv) covers
`29dccbd250a` on CPU 6. All 161 jobs completed, including all 29
diagnostics. Joint scores equal CPU scores because every growth pair
met 2×.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 165/167 | 162/167 | 1,278/1,285 | 167/167 | 1,285/1,285 |
| 2× | 142/167 | 122/167 | 1,158/1,285 | 167/167 | 1,285/1,285 |

Compared with the [join and VALUES run](performance-v1-join-values.csv),
the 3× phase count held while two fewer medians met the target.
Five pairs newly missed and three previous misses cleared.
At 2×, P11 gained 19 pairs, P05 gained nine, P10 gained
two and P08 lost two. Across three qualifications, 16 P08 point phases
and the P05 parameterized index join consistently exceeded 2× median CPU.

| Phase missing 3× CPU | Samples | Median | Worst |
|---|---|---:|---:|
| P08 UUID pipeline hit | 1, 2 | 3.094× | 3.236× |
| P08 UUID pipeline miss | 0, 2 | 3.183× | 3.361× |
| P11 primary varchar(127) nested | 13 | 1.862× | 3.176× |
| P11 ordered UUID join | 22 | 1.592× | 6.223× |
| P11 shuffled UUID bounded | 22 | 1.371× | 4.896× |

Both P11 UUID samples also missed at sample 22 previously. The
timed records cannot attribute these spikes to GC. P08 UUID
pipeline hits rose from 38.63 to 48.67 ms of median Lisp CPU as
C fell from 19.80 to 15.78 ms. Misses rose from 32.23 to 41.39 ms
as C fell from 15.70 to 13.45 ms.

A separate CPU 16 check alternated the two Lisp revisions around C
for four fresh server sets per type, using the same 3,000 reads,
depth 32, three samples and prepared index checks. UUID hits and
misses each won 6/12 comparisons (+3.66% and −0.02% paired median
CPU). UUID passes at 3× fell from 23/24 to 17/24, with current
medians of 2.715× and 2.429×. Int8 won 18/24 comparisons and both
builds passed all 24 at 3×. All growth pairs passed 2×. The UUID
gap warrants investigation even though the slowdown varied by run.
This comparison leaves the qualification above unchanged.

P01 tracked point reads fell from 15,128 to 6,252 median allocated
bytes per query and tracked concurrent reads from 18,020 to 9,344.
Neither recorded GC. The maximum absolute Lisp RSS came from timestamp
spill at 159,408 / 248,592 / 89,184 KiB ready / peak / growth.
C peaked on interval spill at 14,788 / 111,904 / 97,116 KiB.
The highest paired growth ratio was 1.320×.

After all 132 scored jobs, the supplemental matrices passed 121/121
CPU medians at 3× and 363/363 growth pairs at 2×. Bounded P03 LIMIT
10 missed once each at one and 100 basis points, with zero measured GC.
Peak and growth are independent maxima in KiB.

| Supplemental run | CPU core | CPU pairs ≤3× | CPU pairs ≤2× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|
| P01–P02 workloads | 11 | 90/90 | 49/90 | 163,008 / 3,112 | 29,644 / 15,324 |
| P03 ranges | 9 | 133/135 | 119/135 | 265,896 / 105,984 | 99,580 / 85,256 |
| P04 indexes | 8 | 114/114 | 86/114 | 172,096 / 12,212 | 31,652 / 17,260 |
| P06 planner | 14 | 24/24 | 24/24 | 165,388 / 5,864 | 28,352 / 13,900 |

Archive `../pg-ha-artifacts/pg-scan-suite.MOw9ty` contains the logs
and checks. All 232 frozen Python files and the manifest matched.
The 13 report tests passed. Scored records retained their hashes
through statistics reload, which changed 296 compiled files after
scoring. Independent recalculation verified the scores and regenerated
JSON and CSV matched byte for byte. P05 Lisp plans and P06 node
sequences held. Physical replay, spill crash recovery, shutdown and
streaming shutdown passed.

## Suite v1 after join and VALUES changes

The [join and VALUES phase table](performance-v1-join-values.csv) covers
`d495a3a06fc` on CPU 6. All 161 jobs completed, including the 29
diagnostics. Every median met 3× CPU, with a maximum of 2.576× on
int4 pipeline misses. RSS growth met 2× throughout, so joint scores
equal CPU scores.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 167/167 | 162/167 | 1,280/1,285 | 167/167 | 1,285/1,285 |
| 2× | 137/167 | 116/167 | 1,130/1,285 | 167/167 | 1,285/1,285 |

Compared with the [previous run](performance-v1-indexed-windows.csv),
two fewer phases passed 3×. Each of the following phases missed once.
The ordered varchar join also missed previously, at sample 19.
The two previous int8 view misses cleared. Neither the repeated UUID
sample number nor RSS changes establish GC without per-query counters.

| Phase | Sample | Median | Worst | Lisp / C CPU on miss (ms) |
|---|---:|---:|---:|---:|
| P10 width timestamp cascade | 1 | 1.230× | 3.153× | 1.011 / 0.321 |
| P11 primary UUID direct | 13 | 1.697× | 3.156× | 1.030 / 0.326 |
| P11 ordered UUID join | 22 | 1.562× | 6.015× | 3.690 / 0.613 |
| P11 ordered varchar(127) join | 25 | 1.790× | 3.160× | 1.884 / 0.596 |
| P11 shuffled UUID bounded | 22 | 1.322× | 4.257× | 3.328 / 0.782 |

At 2× CPU the net change was −32 pairs. P05 joins gained six and
P08 containment gained two. Point reads lost three, P10 lost two and
P11 lost 35. Primary UUID direct, view and nested queries accounted
for 21 of those P11 losses. Their median Lisp CPU rose 1.7–3.6%
while C fell 4–7%. All 28 P11 CPU medians remained below 2×.
Across the last three qualifications, 16 P08 point and five P05
phases consistently exceeded 2× median CPU.

P05 passed 72/72 CPU pairs at 3×. The Cartesian sum fell from 2.199×
to 0.185×, right join from 2.167× to 1.788× and int4 residual from
2.021× to 1.811×. All 27 spill pairs passed 2× CPU. Setup growth
fell in seven of nine spill cases, with a median change of −6,880 KiB.
Timed queries added at most 1,100 KiB. Maximum absolute Lisp RSS
occurred on timestamp, with ready / peak / growth of 159,440 /
247,580 / 88,140 KiB. C peaked on interval at 14,604 / 111,888 /
97,284 KiB. The highest paired growth ratio was 1.349×.

Separate comparisons began after the 132 scored jobs. All 121 CPU
medians met 3× and all 363 growth pairs met 2×. P02 plain join
fell from 2.996× to 1.180×. Three bounded P03 ranges and one P04
partial expression lookup missed 3× once each, with zero measured
GC CPU. Peak and growth columns are independent maxima in KiB.

| Supplemental run | CPU core | CPU pairs ≤3× | CPU pairs ≤2× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|
| P01–P02 workloads | 11 | 90/90 | 45/90 | 162,968 / 3,128 | 29,812 / 15,360 |
| P03 ranges | 9 | 132/135 | 111/135 | 266,632 / 107,004 | 100,272 / 86,016 |
| P04 indexes | 8 | 113/114 | 79/114 | 172,120 / 12,540 | 31,536 / 17,280 |
| P06 planner | 14 | 24/24 | 24/24 | 165,808 / 6,024 | 28,544 / 13,832 |

P01 tracking off/on again measured 3,716 / 15,128 median allocated
bytes per point read. Concurrent reads measured 6,641 / 18,020.
Neither recorded GC. The tracking diagnostics use coarse CPU samples.
Measure this overhead separately before changing plan reuse.

Archive `../pg-ha-artifacts/pg-join-suite.uIzCA7` contains raw records,
scripts and checks. All 232 frozen Python files and the manifest matched.
The 13 report tests passed. All scored output hashes held through the
statistics reload, which changed 298 compiled files after scoring.
Independent recalculation confirmed the thresholds and ratios. Regeneration
reproduced the JSON and CSV byte for byte. P05 Lisp plans and P06 node
sequences held. C's mixed scan row estimate changed with the same plan.
Physical replay, spill crash recovery, shutdown and streaming shutdown passed.

## Suite v1 after indexed reads, joins and windows

The [indexed read and window phase table](performance-v1-indexed-windows.csv) covers
`14e4e9b404e` on CPU 6, 15 commits after the
[aggregate and INSERT run](performance-v1-aggregate.csv).
Every CPU median met 3×. The complete CPU phase count fell by one
at 3× and rose by three at 2×. Every RSS growth pair met 2×,
so joint pass counts match CPU at both thresholds.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 167/167 | 164/167 | 1,282/1,285 | 167/167 | 1,285/1,285 |
| 2× | 136/167 | 119/167 | 1,162/1,285 | 167/167 | 1,285/1,285 |

The three CPU misses were all P11 samples. All 28 P11 medians met
2×. Both int8 misses repeated at the same positions, with RSS up
1,664 and 1,672 KiB during those queries. RSS stayed flat during
the varchar miss. These records have no per-query GC counters.

| P11 miss | Sample | Median | Worst | Lisp / C CPU on miss (ms) |
|---|---:|---:|---:|---:|
| Ordered int8 join | 30 | 1.354× | 7.227× | 4.417 / 0.611 |
| Ordered varchar(127) join | 19 | 1.765× | 3.488× | 2.426 / 0.696 |
| Shuffled int8 bounded | 31 | 1.239× | 5.998× | 4.230 / 0.705 |

At 2× CPU the net gain of 34 pairs came from P11 (+24), P08 (+6),
P10 (+5) and P09 (−1). P05 and P07 held steady.

P08 point reads passed all 114 CPU pairs at 3×. At 2×, prepared
reads moved from 3 to 17/30. The median change across their phases
was −4.2% Lisp CPU and +16.7% C CPU. Depth-32 reads fell from 5 to
1/30 with both engines up 1.2%. Across the scan, aggregate and
current runs, 18 phases exceeded 2× median CPU every time. Twelve
were P08 point reads and six were P05 joins.

All 27 P05 spill pairs met both 2× targets. Lisp RSS growth before
the first measured query increased in all nine million-row cases by
12,608–26,280 KiB, median 20,396 KiB. Timed queries added at most
2,560 KiB to the setup peak. The largest absolute Lisp peak came
from float8 with ready / peak / growth of 159,444 / 250,960 / 91,516
KiB. C peaked on interval at 14,768 / 112,052 / 97,284 KiB.
The largest paired growth ratio was 1.282× on a text127 point miss.

The separate comparisons used three fresh pairs per case after all
132 scored jobs. All 363 RSS growth pairs met 2×. The peak and
growth columns report separate maxima in KiB.

| Supplemental run | CPU | Medians ≤3× | Pairs ≤3× | Pairs ≤2× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|---:|
| P01–P03 single session | 11 | 30/30 | 89/90 | 36/90 | 163,040 / 3,192 | 29,796 / 15,360 |
| P03 ranges | 9 | 45/45 | 134/135 | 115/135 | 277,016 / 117,776 | 99,508 / 85,132 |
| P04 indexes | 8 | 38/38 | 113/114 | 75/114 | 171,612 / 12,132 | 31,536 / 17,152 |
| P06 planner | 14 | 8/8 | 24/24 | 23/24 | 166,428 / 6,672 | 28,536 / 13,896 |

P02 plain join rose from 2.495× to 2.996× median CPU. The P03
bounded 10% range with LIMIT 100 and P04 ordinary external build
reached 1.432× and 2.664×. Each missed once without recorded GC.
External build median allocation held at 879,184 bytes. P01 mixed
allocation rose from 4,354,128 to 4,418,416 bytes per 768 queries.
The previous P03 broad equality LIMIT 10 miss fell to 1.925×.

All 29 diagnostics passed. All 45 P05 Lisp plans matched the prior
run and C changed only mixed scan estimates. All 118 P06 reference
records and nine execution node sequences matched. Physical replay,
spill crash recovery, shutdown and streaming shutdown passed.

Archive `../pg-ha-artifacts/pg-window-suite.kDMupT` contains raw
records and checks. All 232 frozen Python files matched `9e7930012ba`,
13 report tests passed and the manifest matched byte for byte.
The statistics reload changed 296 compiled files after scoring.
All scored record hashes held through diagnostics. Regenerating
the report reproduced both JSON and phase CSV byte for byte.

## Suite v1 after aggregate and indexed INSERT changes

The [aggregate phase table](performance-v1-aggregate.csv) covers `ace62e06572`
on CPU 6, 16 commits after [the scan run](performance-v1-scan.csv).
The 3× counts held steady. At 2× CPU, passing medians fell from 141
to 133, complete phases from 120 to 116 and pairs from 1,158 to 1,128.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 167/167 | 165/167 | 1,283/1,285 | 167/167 | 1,285/1,285 |
| 2× | 133/167 | 116/167 | 1,128/1,285 | 167/167 | 1,285/1,285 |

P08 point reads lost 19 pairs at 2×, P11 lost ten, P05 joins lost two
and P09 gained one. Prepared reads fell from 15/30 to 3/30 at 2×.
Across those ten phases the median change in Lisp CPU was +5.97%
and in C CPU −1.55%. All 114 point pairs still met 3×. These two
qualifications cannot isolate the effect of any single change.

| P11 miss | Sample | Median | Worst | Lisp / C CPU on miss (ms) |
|---|---:|---:|---:|---:|
| Ordered int8 join | 30 | 1.435× | 6.286× | 3.650 / 0.581 |
| Shuffled int8 bounded | 31 | 1.291× | 6.388× | 4.511 / 0.706 |

Both misses repeated at the same positions as in the scan run. Each
raised peak RSS by 1,668 KiB. A separate probe on CPU 12 enabled SBCL
GC logging before the two int8 workloads. Its only two misses coincided
with collections during ordered join 24 and shuffled bounded 25.
The frozen run lacks GC counters for those views, so the cause there
remains unconfirmed. The probe contributes no pairs to the score.

Interval spill set both absolute peaks. Ready / peak / growth in KiB
were 159,336 / 232,836 / 73,500 for Lisp and 14,588 / 111,684 / 97,096
for C. All 27 spill pairs met both 2× targets. The largest RSS growth
ratio was 1.305× on a P08 full point miss.

The separate comparisons below used three fresh pairs per case after
all 132 scored jobs. All 363 RSS growth pairs met 2×. Peak and growth
columns show independent maxima in KiB.

| Supplemental run | CPU | Medians ≤3× | Pairs ≤3× | Pairs ≤2× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|---:|
| P01–P03 single session | 11 | 30/30 | 89/90 | 36/90 | 163,120 / 3,304 | 29,816 / 15,424 |
| P03 ranges | 9 | 44/45 | 133/135 | 107/135 | 266,732 / 107,432 | 100,024 / 85,572 |
| P04 indexes | 8 | 38/38 | 114/114 | 77/114 | 172,468 / 12,620 | 31,544 / 17,088 |
| P06 planner | 14 | 8/8 | 24/24 | 24/24 | 165,704 / 6,376 | 28,552 / 13,892 |

P03 `equality.bp5000_limit10` rose from 2.571× to 3.189×.
Lisp used 125.5, 105.7 and 165.5 ms against 39.4, 41.4 and 43.9 ms
in C. All 135 range plans per engine matched the scan run after
removing cost estimates. C used a bitmap heap scan for that case.
The separate P03 diagnostic counted 500,000 candidate TIDs across
4,425 heap pages on the Lisp equality path. The ordered composite
index needed ten candidates on one page for the same limit.

The other CPU miss was P01 indexed INSERT
at 3.024× with a 2.356× median. None of the three misses recorded GC
CPU. P02 timing scan and point medians fell to 2.065× and 2.335×.
P04 ordinary external build fell to 2.414×.

P01 memory median allocation per indexed INSERT batch moved from
6,459,072 to 6,459,584 bytes. All 45 P05 Lisp plans matched. C changed
only estimates on the mixed sequential scan. All 118 P06 reference
records and nine execution node sequences matched. Physical replay,
spill crash recovery, shutdown and streaming shutdown passed.

All 29 diagnostics passed. After warming with the current portal test,
we verified all 232 Python files against `9e7930012ba` and ran 13
report tests. The manifest matched byte for byte. The statistics reload
changed 296 compiled files after scoring. Scored records retained their
original hashes. Archive `../pg-ha-artifacts/pg-key-suite.mf2n05` contains
the raw records and independent checks. Regeneration reproduced the
JSON report and phase CSV byte for byte.

## Suite v1 after scan and transaction changes

The [scan phase table](performance-v1-scan.csv) covers `85254049d4c`
on CPU 6, 17 commits after [the previous run](performance-v1-projection.csv).
All 29 diagnostics passed. At 3× CPU, complete phases rose from 163 to
165 and passing observations from 1,281 to 1,283. At 2×, passing medians
rose from 134 to 141 and complete phases from 117 to 120.

| Limit | CPU medians | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs |
|---|---:|---:|---:|---:|---:|
| 3× | 167/167 | 165/167 | 1,283/1,285 | 167/167 | 1,285/1,285 |
| 2× | 141/167 | 120/167 | 1,158/1,285 | 167/167 | 1,285/1,285 |

The 2× CPU pair total held steady. P08 gained 14 pairs, P11 lost 13
and the shuffled P09 rewrite lost one. Across ten prepared phases the
median change in Lisp CPU was −1.8% and in C CPU +10.5%. The P08 ratio
improvement includes that change in reference timing.

| P11 miss | Sample | Median | Worst | Lisp / C CPU on miss (ms) |
|---|---:|---:|---:|---:|
| Ordered int8 join | 30 | 1.340× | 7.293× | 4.224 / 0.579 |
| Shuffled int8 bounded | 31 | 1.278× | 6.030× | 4.218 / 0.699 |

Both positions also missed in the [standalone scan run](BENCHMARKING-storage.md#p11-sequential-page-readers).
Each added 1,664 KiB of resident memory during the sample here.
Neither run collected GC counters during those samples. All 28 view
medians passed 2×.

Interval spill set both absolute peaks. Ready / peak / growth in KiB
were 159,288 / 231,112 / 71,824 for Lisp and 14,584 / 111,684 / 97,100
for C. Interval and float8 timed batches added 16 and zero KiB to
their respective Lisp peaks. All 27 spill pairs met both 2× targets.
The largest RSS growth ratio was 1.282× on a P08 text127 miss.
P01 tracking-on sort allocation fell from 719,067 to 709,280 bytes
per query and tracking-off from 719,728 to 709,317.

The following separate comparisons started after all 132 scored jobs.
Each used three fresh pairs per case and a private compilation cache.
All 363 RSS growth pairs passed 2×. The four CPU misses had no measured
GC and occurred in a plain join, two bounded ranges and a partial
expression lookup.

| Supplemental run | CPU | Medians ≤3× | Pairs ≤3× | Pairs ≤2× | Lisp peak / growth KiB | C peak / growth KiB |
|---|---:|---:|---:|---:|---:|---:|
| P01–P03 single session | 11 | 30/30 | 89/90 | 32/90 | 163,028 / 3,344 | 29,792 / 15,560 |
| P03 ranges | 9 | 45/45 | 133/135 | 115/135 | 267,500 / 107,820 | 100,164 / 85,716 |
| P04 indexes | 8 | 38/38 | 113/114 | 76/114 | 172,044 / 12,308 | 31,488 / 17,196 |
| P06 planner | 14 | 8/8 | 24/24 | 23/24 | 165,720 / 6,360 | 28,716 / 14,060 |

All 45 P05 Lisp join plans and 135 supplemental Lisp range plans matched.
C retained the mixed sequential scan and the same range plans after
removing estimates. All 118 P06 reference records and nine execution
node sequences matched. Physical replay, spill crash recovery, shutdown
and streaming shutdown passed.

The unscored frozen portal warm-up failed its old assertion that both
multi-version probes must fall back. Since `4889f555ac9` both can resolve
a single visible row directly. The [current portal test](t/portal-snapshot.py)
passed, including a forced ambiguous result that must fall back.
The suite started with an empty output directory after verifying all
232 Python files against `9e7930012ba`. Its manifest matched byte for
byte. The statistics reload changed 298 compiled files after scoring.
Archive `../pg-ha-artifacts/pg-scan-suite.KGC0I7` includes both portal
logs, raw records, comparisons and independent checks. Regeneration
reproduced the JSON report and phase CSV byte for byte.

## Suite v1 after projection and window changes

The [projection phase table](performance-v1-projection.csv) covers `bf3f463a3e5`
on CPU 6, 31 commits after the [index and WAL run](performance-v1-index-wal.csv).
All 167 CPU medians met 3× again. At 2×, passing medians fell from
137 to 134 while complete phases rose from 114 to 117 and passing
pairs rose from 1,135 to 1,158. All 29 diagnostics passed.

| Limit | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs | Both phases | Both pairs |
|---|---:|---:|---:|---:|---:|---:|
| 3× | 163/167 | 1,281/1,285 | 167/167 | 1,285/1,285 | 163/167 | 1,281/1,285 |
| 2× | 117/167 | 1,158/1,285 | 167/167 | 1,285/1,285 | 117/167 | 1,158/1,285 |

The four remaining 3× CPU misses repeated at the same sample numbers.
All 28 P11 medians passed 2×. Three misses coincided with RSS increases
above 1 MiB. The timed records lack GC counters.

| P11 phase | Sample | Median | Worst | Lisp / C CPU on miss (ms) | Lisp RSS increase during sample (KiB) |
|---|---:|---:|---:|---:|---:|
| Ordered int4 join | 27 | 1.401× | 6.882× | 3.457 / 0.502 | 1,564 |
| Ordered int8 bounded | 24 | 1.406× | 3.115× | 4.241 / 1.362 | 76 |
| Shuffled int4 join | 29 | 1.132× | 5.986× | 3.358 / 0.561 | 1,520 |
| Shuffled int8 bounded | 26 | 1.341× | 5.078× | 4.133 / 0.814 | 1,652 |

All 114 P08 point-read pairs met 3×. Prepared UUID hit and miss medians
both crossed above 2×. Median hit CPU fell from 185.43 to 174.78 ms for
Lisp and from 93.56 to 64.93 ms for C. On misses Lisp fell from 159.49
to 154.04 ms and C from 88.38 to 57.84 ms. The faster C measurements
explain the higher ratios on these two phases.

Interval hash spill recorded the highest absolute peaks at 234,020 KiB
for Lisp and 111,888 KiB for C. Lisp median growth rose from 58,120
to 74,612 KiB on interval and from 53,076 to 70,228 KiB on float8.
Both increases were already present before the first timed sample.
The three timed samples added just 16 KiB to the interval peak and
688 KiB to the float8 peak. The score includes growth since ready.
All 27 spill pairs met 2× CPU and RSS growth. The worst RSS growth
ratio across the suite was 1.304× on a P08 text127 miss.

All 45 P05 Lisp join plans matched the preceding run. C retained the
mixed sequential scan with 20,039 estimated rows versus 19,991.
All 118 P06 reference records and nine execution node sequences matched.
In the P01 memory diagnostic, median allocation per batch fell from
1,146,176 to 196,560 bytes for COPY OUT and from 2,115,920 to 1,872,944
for UPDATE. Mixed transactions rose from 4,299,616 to 4,342,480 bytes.
Portal, physical replay, spill crash recovery, shutdown and streaming
shutdown checks passed.

The following comparisons ran after all scored jobs, with three fresh
pairs per case and private caches. They overlapped unscored diagnostics.
Each RSS growth pair met 2×. These results remain outside Suite v1.

| Supplemental run | CPU | Medians ≤3× | Pairs ≤3× | Pairs ≤2× | Lisp peak / growth KiB | C peak / growth KiB |
|---|---:|---:|---:|---:|---:|---:|
| P01–P03 single session | 11 | 30/30 | 89/90 | 32/90 | 163,112 / 3,312 | 29,756 / 15,304 |
| P03 ranges | 9 | 45/45 | 131/135 | 91/135 | 266,312 / 107,032 | 100,340 / 85,820 |
| P04 indexes | 8 | 38/38 | 112/114 | 68/114 | 171,748 / 12,124 | 31,592 / 17,196 |
| P06 planner | 14 | 8/8 | 24/24 | 21/24 | 166,196 / 6,496 | 28,604 / 13,836 |

The timing scan, four bounded ranges, sequential expression lookup
and ordinary external build each missed once without GC. The bounded
misses took 296–343 µs of Lisp CPU. All 135 Lisp range plans matched.
The C plans matched after removing cost and row estimates.

Archive `../pg-ha-artifacts/pg-projection-suite.uPMERK` contains raw
records, plans and independent checks. The manifest and all 232 Python
files matched the frozen harness at `9e7930012ba`. Regeneration reproduced
the JSON report and phase CSV byte for byte. All 132 scored jobs finished
before the statistics reload changed 296 of 546 compiled file checksums.

## Suite v1 after index and WAL changes

The [phase table](performance-v1-index-wal.csv) covers engine
`07062e83a0b` on CPU 6 with the frozen harness at `9e7930012ba`.
The run used a separate checkout throughout, so it excludes the later
pg-are update at `656b1e0c410`. Compared with the [previous qualification](performance-v1-windows.csv),
CPU medians stayed at 167/167 within 3× and 137/167 within 2×.
Two fewer complete phases met 3× and 15 fewer pairs met 2×.

| Limit | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs | Both phases | Both pairs |
|---|---:|---:|---:|---:|---:|---:|
| 3× | 161/167 | 1,279/1,285 | 167/167 | 1,285/1,285 | 161/167 | 1,279/1,285 |
| 2× | 114/167 | 1,135/1,285 | 167/167 | 1,285/1,285 | 114/167 | 1,135/1,285 |

Each miss occurred once. Four view misses coincided with the only
increases of at least 1 MiB in Lisp RSS during the 868 timed view
comparisons. The timed records lack GC counters. None of the four
previous misses repeated at the same sample. All 28 view medians
remained within 2× C CPU.

| CPU miss | Sample | Median | Worst | Lisp / C CPU on miss (ms) |
|---|---:|---:|---:|---:|
| P08 int8 pipeline hit | 2 | 2.706× | 3.166× | 41.605 / 13.139 |
| P11 primary varchar127 view | 11 | 1.687× | 3.125× | 1.269 / 0.406 |
| P11 ordered int4 join | 27 | 1.389× | 7.921× | 3.596 / 0.454 |
| P11 ordered int8 bounded | 24 | 1.391× | 3.378× | 5.093 / 1.508 |
| P11 shuffled int4 join | 29 | 1.175× | 6.761× | 3.791 / 0.561 |
| P11 shuffled int8 bounded | 26 | 1.334× | 5.198× | 3.778 / 0.727 |

All 72 P05 pairs passed 3× CPU, including 27/27 spill pairs within
2×. The 45 Lisp join plans matched the preceding run. At 2× CPU,
P05 gained two pairs. P08 lost three, P10 lost two and P11 lost
twelve. P07 and P09 retained every pair at 2×. Maximum growth was
1.286× C on a text127 point miss. Absolute peaks reached 224,004 KiB
in Lisp on date spill and 111,884 KiB in C on interval spill.

All 161 jobs completed in 1,016 seconds of job time. All 29 diagnostics
passed. The P05 allocation check reproduced the [integer hash key
result](BENCHMARKING-probes.md#reusing-the-decoded-integer-hash-key)
at 152,096 bytes per int8 residual query, down from 174,288.
P01 median allocation fell from 4,293,792 to 3,729,520 bytes for heap
INSERT, 7,066,416 to 6,458,816 for indexed INSERT and 2,608,896 to
2,115,920 for UPDATE. The C mixed scan retained the same shape, with
19,991 estimated rows versus 19,617. All 118 P06 reference records
and nine execution node sequences matched the prior qualification.
Separate portal, physical replay, spill crash recovery, shutdown and
streaming shutdown checks passed.

The archive at `../pg-ha-artifacts/pg-write-window-suite.7yZYx9`
contains raw job records, plans, counters and independent checks.
The manifest and 232 Python files matched the frozen harness. Regeneration
reproduced the JSON report and phase CSV byte for byte. All 132 scored
jobs finished before the statement statistics reload changed 295 of
546 compiled file checksums.

After scored timing ended, the four independent reference scripts
ran the same engine revision on separate cores with private warmed
caches. These checks overlapped some unscored diagnostics and each
other. Each case used three pairs. Every RSS growth pair met 2×.
The table keeps these denominators separate from Suite v1.

| Supplemental run | CPU | Medians ≤3× | Pairs ≤3× | Pairs ≤2× | Lisp peak / growth KiB | C peak / growth KiB |
|---|---:|---:|---:|---:|---:|---:|
| P01–P03 single session | 11 | 30/30 | 87/90 | 32/90 | 162,640 / 3,220 | 29,636 / 15,368 |
| P03 million-row ranges | 9 | 45/45 | 133/135 | 93/135 | 267,080 / 107,696 | 99,896 / 85,712 |
| P04 indexes | 8 | 38/38 | 114/114 | 75/114 | 172,808 / 13,204 | 31,708 / 17,196 |
| P06 planner | 14 | 8/8 | 24/24 | 24/24 | 166,284 / 6,660 | 28,544 / 13,960 |

COPY OUT, serial mixed and the rows-only scan missed once each at
3.136×, 3.074× and 3.025×. Their medians were 2.716×, 2.287× and
2.635×. Bounded LIMIT 100 at 10 and 100 basis points missed once
each at 5.157× and 3.550× with medians of 1.753× and 2.188×.
None of these five samples recorded GC CPU.

## Suite v1 after join and window changes

The [join and window phase table](performance-v1-windows.csv) covers `07430d09b47`
on CPU 6 with the frozen Python harness from `9e7930012ba`. Compared
with the [previous qualification](performance-v1-packed.csv), complete
CPU phases at 3× rose from 160 to 163. All 167 CPU medians passed 3×
in both runs. At 2×, CPU pairs rose from 1,142 to 1,150 while passing
medians fell from 138 to 137.

| Limit | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs | Both phases | Both pairs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 3× | 163/167 | 1,281/1,285 | 167/167 | 1,285/1,285 | 163/167 | 1,281/1,285 |
| 2× | 115/167 | 1,150/1,285 | 167/167 | 1,285/1,285 | 115/167 | 1,150/1,285 |

All four CPU misses occurred in P11. All 28 view medians passed 2×.
The three int4 misses repeated at the same sample numbers as in the
previous run. They were the only samples among the 868 view pairs
where Lisp RSS grew by at least 1 MiB during the timed query in either
run. The timed records lack GC counters. The varchar miss moved from
sample 10 to 23, with no RSS change on either miss.

| View | Sample | Median CPU | Worst CPU | Lisp / C CPU on miss (ms) | Lisp RSS change on miss (KiB) |
|---|---:|---:|---:|---:|---:|
| Primary int4 direct | 5 | 1.228× | 10.215× | 3.307 / 0.324 | 1,492 |
| Primary varchar127 direct | 23 | 1.686× | 3.176× | 1.783 / 0.561 | 0 |
| Ordered int4 bounded | 3 | 1.316× | 3.459× | 4.990 / 1.443 | 1,576 |
| Shuffled int4 bounded | 3 | 1.138× | 4.765× | 3.955 / 0.830 | 1,568 |

All P08 pairs passed 3× CPU, up from 120/123. At 2× CPU, P08 gained
four pairs, P10 gained one and P11 gained eight. P05 fell from 55 to
50 of 72 at 2×. The nine spill cases kept all 27. Int8 residual lost
two as Lisp median CPU rose 2.3% and C fell 9.8%. Int4 residual,
int4 right, int8 rows, parameterized index and text join lost one
each. Int4 scan and projection gained one each. All 45 Lisp join
plans matched. The C mixed scan retained its shape with a row
estimate of 19,617 instead of 20,015.

The separate P05 allocation diagnostic measured 174,288 bytes per
int8 residual query, up 14.8% from 151,861. Both typed skew and
typed sparse rose 4%. Int4 projection and int8 rows fell 18.7%
and 7.6%. At 2× CPU, P05 passed 16 medians instead of 19 while
P08 passed 19 instead of 17. Check the residual allocation increase
with matched builds before attributing it to a particular change.

The largest RSS growth ratio was 1.331× on a text127 point miss.
Absolute peaks were 231,548 KiB in Lisp on int8 spill and 111,896 KiB
in C on interval spill.

All 161 jobs completed in 989 seconds of job time. All 29 diagnostics
passed. The 118 P06 reference records and nine execution node sequences
matched the previous run. Independent checks verified all 45 P03 range
cases and three writer probes. Portal snapshots, physical replay,
spill crash recovery, shutdown and streaming shutdown passed separately.

The archive at `../pg-ha-artifacts/pg-join-window-suite.kInsnc`
includes raw data and independent CPU and RSS checks. The manifest
and 232 Python files matched the frozen harness. Regeneration reproduced
the JSON report and phase CSV byte for byte. Of 546 compiled files,
294 changed checksum during the P01 statement statistics reload test.
All 132 scored jobs finished before that diagnostic started.

## Suite v1 after packed scans and bounded sorts

The [packed scan phase table](performance-v1-packed.csv) covers engine
`c8c099787e5` on CPU 6 with the frozen harness from `9e7930012ba`.
All 167 CPU medians met 3×. Seven phases missed on one observation
each. Compared with the [post-build run](performance-v1-postbuild.csv),
2× CPU coverage rose from 133 to 138 medians and from 1,120 to
1,142 individual pairs. The number of phases passing every sample
at 2× fell from 120 to 115.

| Limit | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs | Both phases | Both pairs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 3× | 160/167 | 1,278/1,285 | 167/167 | 1,285/1,285 | 160/167 | 1,278/1,285 |
| 2× | 115/167 | 1,142/1,285 | 167/167 | 1,285/1,285 | 115/167 | 1,142/1,285 |

| Phase missing 3× | CPU median | Worst pair | Lisp / C CPU on that pair (ms) |
| --- | ---: | ---: | ---: |
| P08 int8 pipeline32 hit | 2.499× | 3.181× | 50.045 / 15.735 |
| P08 uuid prepared miss | 2.285× | 3.740× | 247.566 / 66.194 |
| P08 varchar(127) prepared miss | 2.555× | 3.009× | 187.452 / 62.300 |
| P11 primary int4 direct | 1.290× | 10.420× | 3.205 / 0.308 |
| P11 primary varchar127 direct | 1.720× | 3.312× | 1.997 / 0.603 |
| P11 ordered int4 bounded | 1.348× | 3.515× | 5.010 / 1.425 |
| P11 shuffled int4 bounded | 1.141× | 4.938× | 3.837 / 0.777 |

On the largest ratio, the Lisp batch rose from its 0.417 ms median
to 3.205 ms while C stayed close to its 0.318 ms median. The timed
records do not identify a cause for the extra CPU. Keep all seven
observations in the score.

P08 fell from 65 to 52 CPU pairs at 2×. The ten named prepared
hit/miss phases dropped from 16 to 1 such pair. Across those phases
the median change in server CPU was +10.3% in Lisp and −9.5% in C.
Simple reads kept all 30 pairs and pipeline32 rose from 1 to 7.
The eight other point phases lost five pairs. A separate
[prepared-read comparison](#p08-serial-prepared-reads-across-revisions)
examined the change across fresh and warm servers.
P09 passed all nine rewrite pairs at 2×, up from five. P11 gained
22 pairs at 2×, including a drop in shuffled int4 bounded median
CPU from 2.010× to 1.141×.

The largest RSS growth ratio was 1.321× on a text127 point miss.
Absolute peaks reached 228,632 KiB in Lisp and 111,860 KiB in C
on interval spill. P01 heap insert allocation fell from 5.01 to
4.29 MB and indexed insert from 7.75 to 7.07 MB. The separate
[page ownership audit](BENCHMARKING-diagnostics.md#page-ownership-in-p05-scans-and-joins)
used disposable servers outside the timed suite.

All 161 jobs completed in 999 seconds of job time, including
29/29 diagnostics. All 45 P03 range cases and three writer probes
passed independent checks. All 45 Lisp join plans, 118 P06 reference
records and nine P06 execution node sequences matched the prior run.
The C mixed scan retained its shape with a row estimate of 20,015
instead of 19,991. Portal snapshots, physical replay, spill crash
recovery, shutdown and streaming shutdown passed.

The archive at `../pg-ha-artifacts/pg-integrated-suite.zPzj1P`
contains raw samples, logs and the independent CPU and RSS audit.
The manifest and harness matched the prior run byte for byte.
Regeneration reproduced the JSON report and phase CSV exactly.

### P08 serial prepared reads across revisions

Outside qualification, A (`9e7930012ba`) and B (`c8c099787e5`) ran
on CPU 6 with the frozen harness. The nine serial prepared configurations
alternated between A, B, C PostgreSQL, B, A and B, A, C PostgreSQL, A, B
on fresh servers. Each server used 50,000 rows, three 3,000-read
hit batches and three miss batches. Match the same C sample to both
rounds, giving 54 distinct C samples. The harness checked answers,
command tags and use of the prepared index.

| Revision | CPU medians ≤3× | CPU pairs ≤3× | CPU pairs ≤2× | RSS growth pairs ≤2× | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|
| A | 36/36 | 106/108 | 39/108 | 108/108 | 206,288 / 50,856 |
| B | 35/36 | 102/108 | 10/108 | 108/108 | 206,868 / 50,856 |

B used more server CPU in 30 of 36 comparisons of three-sample
medians. Median change was +13.62% overall, +12.32% with A first
and +15.19% with B first. The second text hit batch group on B
missed at 3.296× median. These supplemental results leave the
qualification counts above unchanged.

Two additional checks alternated the same 3,000 requests between
two live servers on CPU 6. They covered int8, UUID, varchar(127)
and multibyte varchar, with hits and misses measured separately.
The first used six matched batches per phase. The second reversed
server startup order and switched the client between CPUs 6 and 10
on the same connections, four matched batches per phase per CPU.
Both alternated which revision ran first. Changes below are medians
of paired B/A changes. Allocation snapshots bracketed each batch.

| Warm check | Client CPU | B slower | Server CPU | Elapsed | Allocation | Server CPU without recorded GC |
|---|---:|---:|---:|---:|---:|---:|
| First | 6 | 25/48 | +0.97% | +1.08% | −0.001% | +5.71% (29 pairs) |
| Reversed | 6 | 19/32 | +1.03% | −0.41% | +0.001% | −0.55% (16 pairs) |
| Reversed | 10 | 29/32 | +13.21% | +7.10% | +0.007% | +12.56% (21 pairs) |

With the client on CPU 10, client CPU also rose 6.35%. The difference
varied with placement and server instance. Allocation was stable and
excluding batches with recorded GC did not remove the larger slowdown.
The responsible change remains unresolved. The scripts and raw samples
are archived in `../pg-ha-artifacts/pg-p08-ab.J9Sbxf`.

The [phase timings](BENCHMARKING-portals.md#serial-prepared-read-controls)
include a same-build control for server variability.

## Suite v1 after bottom-up index builds

The [post-build phase table](performance-v1-postbuild.csv) covers `9e7930012ba`.
On CPU 6 all 167 phases and all 1,285 observations met both 3×
targets. The first qualification passed 112 CPU phases. The
[preceding qualification](performance-v1-prebuild.csv) passed 160.
This comparison spans 17 commits, including point reads, mixed
updates, join replay, windows and index construction.

| Limit | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs | Both phases | Both pairs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 3× | 167/167 | 1,285/1,285 | 167/167 | 1,285/1,285 | 167/167 | 1,285/1,285 |
| 2× | 120/167 | 1,120/1,285 | 167/167 | 1,285/1,285 | 120/167 | 1,120/1,285 |

CPU passed 133 medians at 2×. The worst CPU pair was 2.842× on
the shuffled int8 bounded view. The largest RSS growth ratio was
1.327× on a text127 point miss. Absolute peaks reached 236,664 KiB
in Lisp and 111,888 KiB in C, both on interval spill.

| Scored group | CPU phases ≤2× | CPU pairs ≤2× |
|---|---:|---:|
| P05 joins and spill | 15/24 | 48/72 |
| P07 catalogs | 5/5 | 15/15 |
| P08 reads and containment | 20/41 | 65/123 |
| P09 rewrites | 1/3 | 5/9 |
| P10 foreign keys | 63/66 | 193/198 |
| P11 views | 16/28 | 794/868 |

Across the 38 point-read phases, the median change in Lisp CPU
was −8.05% from the preceding qualification. Array containment
medians were 1.700× for int4, 1.778× for int8 and 2.017× for
nullable int2. The int4-to-int8 rewrite measured 1.650×. The
text-to-int4 rewrite moved from 1.983× to 2.021×, losing its 2×
pass. The shuffled rewrite moved from 2.052× to 2.071×, with
Lisp CPU rising from 28.94 to 30.98 ms.

In the separate P01 memory diagnostic, point-read allocation fell
from 1.01 to 0.71 MB and elapsed time from 49.1 to 42.7 ms. Mixed
transaction allocation fell from 5.17 to 4.34 MB and elapsed time
from 106.2 to 100.0 ms. Neither recorded GC time. The
[paired mixed comparison](BENCHMARKING-diagnostics.md#p01-mixed-transactions-after-bottom-up-builds)
and [million-row build measurements](BENCHMARKING-diagnostics.md#p03-bottom-up-posting-lists)
remain outside the frozen score.

All 161 jobs completed in 990 seconds of job time, including
**29/29 diagnostics**. The manifest, driver and scorer matched the
previous qualification byte for byte. All 45 P03 range cases and
three writer probes passed independent checks. All 45 Lisp join
plans, 118 P06 reference records and nine P06 execution node
sequences matched. The C mixed scan retained the same plan shape
with a row estimate of 19,991, previously 20,115.

Portal snapshots, physical replay, spill crash recovery, shutdown
and streaming shutdown passed. The archive at
`../pg-ha-artifacts/pg-postings-suite.fXnZVA` contains raw pairs,
job logs and the independent audit. Regenerating the report reproduced
both the JSON and the phase table byte for byte. A passing run does
not establish repeatability for the earlier misses or coverage for
workloads without C pairs.

## Suite v1 after mixed transaction, join and ANALYZE changes

The [phase table](performance-v1-prebuild.csv) covers `33eb6f05728`.
All 161 jobs completed on CPU 6 in 1,024 seconds of job time. The
manifest, driver and scorer matched the previous run byte for byte.
This run used the engine revision's Python harness, including the
repaired P03 probes. **All 29 diagnostics passed.** Independent checks
confirmed all 45 million-row range cases and three writer probes.

| Limit | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs | Both phases | Both pairs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 3× | 160/167 | 1,275/1,285 | 167/167 | 1,285/1,285 | 160/167 | 1,275/1,285 |
| 2× | 110/167 | 1,115/1,285 | 167/167 | 1,285/1,285 | 110/167 | 1,115/1,285 |

CPU passed 165 medians at 3× and 133 at 2×. Compared with `28fe5b5dd14`,
six fewer phases passed 3×. At 2× ten fewer phases passed despite five
more passing pairs. RSS growth peaked at 1.318× on a text127 miss.
Absolute peaks reached 232.24 MiB Lisp on date spill and 109.06 MiB C
on interval spill.

| Phases with any CPU sample over 3× | Prior median | Median | Worst | Passing pairs |
|---|---:|---:|---:|---:|
| P08 int4 pipeline miss | 2.306× | 5.323× | 6.686× | 0/3 |
| P08 varchar(127) pipeline hit | 2.377× | 3.979× | 5.500× | 1/3 |
| P08 varchar(127) pipeline miss | 2.226× | 2.733× | 4.912× | 2/3 |
| P08 UUID pipeline hit | 2.507× | 2.757× | 3.091× | 2/3 |
| P08 int8 prepared hit | 2.473× | 2.635× | 3.002× | 2/3 |
| P08 short hit | 2.443× | 2.464× | 3.204× | 2/3 |
| P11 shuffled int8 bounded | 2.232× | 2.174× | 4.163× | 30/31 |

All 45 P05 Lisp plans, 118 P06 reference records and nine P06 execution
node sequences matched the previous qualification. C kept the same
mixed scan plan shape with an estimate of 20,115 rows, previously 19,666.
Across revisions, median Lisp allocation for mixed transactions in
`P01.memory` fell from 6.29 to 5.17 MB and elapsed time from 111.5 to
106.2 ms. Point reads allocated 1.01 MB, down from 1.24 MB,
while elapsed time rose from 44.7 to 49.1 ms. Both workloads measured 0 ms
of GC time. The scored P08 samples do not measure GC.

Portal snapshots, physical replay, spill crash recovery, shutdown and
streaming shutdown passed. The local archive
`../pg-ha-artifacts/pg-dec20-combined.0Kiw3r` includes the raw observations
and independent checks of paired ratios and counts. Regeneration
reproduced the JSON report and CSV byte for byte.

### P08 pipeline comparison across revisions

Outside qualification, two rounds reversed revision order for each of
the five existing pipeline jobs on CPU 6. Both revisions used the current
point harness. Each job seeded a fresh table per engine and measured
three hit and three miss batches. The earlier engine passed its own
portal warmup after the current warmup expected a newer DML optimization.
No timed comparison had started at that point.

| Revision | CPU ≤3× | CPU ≤2× | RSS growth ≤2× | Absolute peak KiB Lisp / C |
|---|---:|---:|---:|---:|
| `28fe5b5dd14` | 58/60 | 6/60 | 60/60 | 197,452 / 49,124 |
| `33eb6f05728` | 55/60 | 3/60 | 60/60 | 197,780 / 49,112 |

Across 60 matched samples the median change in Lisp CPU was +0.91%
and elapsed time +0.66%. The two qualification median misses did
not recur. Int4 misses reached 2.573× median and varchar(127) hits
2.462×, each passing 6/6. All five current misses came from text
in the first round. Text misses used 25–30% more Lisp CPU in that
round and ranged from −5.6% to +1.4% in the second. Both revisions
passed all six text pipeline pairs in qualification. These observations
leave the cause unresolved. Keep the original qualification counts.

## December 20, 2026 Suite v1 qualification

The [earlier phase table](performance-v1-dec20.csv) covers `28fe5b5dd14`.
I ran the 161 jobs once on CPU 6 with the Python harness from
`0c67efd907a` and the same C installation and SBCL launcher. Job time
totaled 997 seconds. The manifest matched byte for byte. All 1,285
pairs were present. **27/29 diagnostics passed in the run.** Two P03
probes relied on executor hooks that the new scan paths bypass.

| Limit | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs | Both phases | Both pairs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 3× | 166/167 | 1,284/1,285 | 167/167 | 1,285/1,285 | 166/167 | 1,284/1,285 |
| 2× | 120/167 | 1,110/1,285 | 167/167 | 1,285/1,285 | 120/167 | 1,110/1,285 |

All CPU medians met 3× and 135 met 2×. The only miss was short-key
P08 hit sample 2 at 194.75 ms Lisp versus 64.11 ms C (3.038×).
Its phase median improved from 2.606× to 2.443×. GC was unmeasured.
RSS growth peaked at 1.306× on a text127 miss. Absolute peaks during
interval spill reached 229.88 MiB Lisp and 109.25 MiB C.

At 2× the CPU phase counts were P05 14/24, P07 5/5, P08 19/41,
P09 1/3, P10 63/66 and P11 18/28. The shuffled int4 to int8 rewrite
rose from 25.42 to 29.39 ms Lisp CPU while C stayed near 14.2 ms.
Track that change separately. All 45 P05 Lisp plans, 118 P06 reference
records and nine P06 execution node sequences matched December 19.
P01 mixed median allocation fell from 34.99 to 6.29 MB and elapsed
time from 234.7 to 111.5 ms. These are cross-revision observations.

The old P03 range counter missed batched TIDs. The current harness
counts consumed TIDs on both paths. The old writer probe timed out
waiting for a row reader that scalar top-N never constructs. The
updated probe pauses after acquiring a main-fork page of the target
heap. Indexed reads still pause before pulling a TID under the lease.
Separate million-row checks passed all 45 range cases and three
writer probes. The sequential writer finished while the reader was
paused. Both indexed writers acquired their locks after release.
The recorded diagnostic count remains 27/29.

Report tests, portal snapshots, physical replay, spill crash recovery,
shutdown and streaming shutdown all passed.

Local archive `../pg-ha-artifacts/pg-dec20-suite.Ji1Xr0` contains
the raw jobs, failures and independent counts. Regeneration reproduced
both the report and phase table byte for byte.

## December 19, 2026 Suite v1 qualification

The [December 19 phase table](performance-v1-dec19.csv) covers `0c67efd907a`.
One run on CPU 6 passed all 161 jobs in 1,054 seconds of job time. The
local archive `../pg-ha-artifacts/pg-dml-suite.uQqad9` includes the frozen
manifest, raw logs, statuses and independent counts. Regeneration reproduced
the JSON and CSV byte for byte. All 29 diagnostics passed. Those jobs
do not establish paired CPU or RSS ratios for P01–P04, P06 or extra P05 cases.

| Limit | CPU phases | CPU pairs | RSS growth phases | RSS growth pairs | Both phases | Both pairs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 3× | 167/167 | 1,285/1,285 | 167/167 | 1,285/1,285 | 167/167 | 1,285/1,285 |
| 2× | 101/167 | 1,019/1,285 | 167/167 | 1,285/1,285 | 101/167 | 1,019/1,285 |

Every group passed every 3× pair. At 2× the CPU phase counts were P05
14/24, P07 5/5, P08 8/41, P09 3/3, P10 60/66 and P11 11/28.
CPU medians passed 2× in 120 phases, up from 114 at `18731a9657e`
and 68 at baseline. The largest CPU ratio was 2.915× for a parameterized
index join (median 2.169×). The highest CPU median was 2.759× for UUID
pipeline hits. RSS growth peaked at 1.462× for a text127 miss, measured
from each server's ready RSS. Absolute peaks during interval spill
were 229.18 MiB Lisp and 109.26 MiB C.

Against the index and wire run, P01 indexed UPDATE median allocation fell
from 23.94 to 2.66 MB, elapsed time from 25.77 to 5.97 ms and RSS growth
from 23,744 to 2,688 KiB. P01 point reads slowed from 49.98 to 57.48 ms
with unchanged allocation of 2,190,672 bytes. Across the 38 P08 point
phases the median change in Lisp CPU was −2.51% and elapsed time was
−2.85%. Three phases increased CPU by over 10%, led by full hits at
+11.30%. All 114 point pairs passed. Track the diagnostic separately.

All 45 P05 Lisp plans, 118 P06 reference records and nine P06 execution
node sequences matched the prior run. The C mixed scan retained its
sequential scan and filter with a changed row estimate. Separately,
[moving window diagnostics](BENCHMARKING-joins.md#window-replay-ownership)
still showed AVG medians of 3.25–3.61× C.

Four report tests, portal snapshots, spill crash recovery, shutdown and
streaming shutdown passed. The first physical replay attempt lost
`wal-core.hot.fasl` during standby startup in a shared compilation cache.
The same replay test passed on retry. Both attempts are archived.

## December 18, 2026 index and wire qualification

The [index and wire phase table](performance-v1-admission.csv) covers `18731a9657e`.
All 161 jobs finished on CPU 6 in 1,061 seconds of job time. All 29
diagnostics passed. The local archive `../pg-ha-artifacts/pg-admission-suite.WDPswl`
contains the frozen manifest, raw logs, statuses and an independent count
of the 1,285 pairs. Regeneration reproduced the JSON and CSV byte for byte.

| Limit | CPU phases | CPU observations | RSS growth phases | RSS growth observations | Both phases |
| --- | ---: | ---: | ---: | ---: | ---: |
| 3× | 164/167 | 1,282/1,285 | 167/167 | 1,285/1,285 | 164/167 |
| 2× | 89/167 | 928/1,285 | 167/167 | 1,285/1,285 | 89/167 |

CPU medians held at 167/167 within 3× and 114/167 within 2×.
The largest RSS growth ratio was 1.47×. Independent absolute peaks
were 230.09 MiB Lisp and 109.26 MiB C.

All five previous misses passed. Each new miss occurred once.
The two view phases together passed 60/62 pairs. The int8 pipeline
miss exceeded the limit by 18 µs in one of three pairs.

| Phase | Previous CPU median | Current median | Current worst |
|---|---:|---:|---:|
| P08 int8 pipeline miss | 2.681 | 2.901 | 3.002 |
| P11 int8 view | 1.903 | 1.885 | 3.850 |
| P11 UUID nested view | 1.919 | 1.912 | 3.433 |

P05 passed 72/72 CPU comparisons at 3×. Median Lisp CPU for int8 rows
fell from 6.70 to 4.98 ms and allocation fell from 598,069 to 151,141
bytes per query. Parameterized and lateral index joins allocated 29%
and 21% less. Parameterized index CPU changed little on Lisp (5.79 to
5.76 ms) while C rose from 2.49 to 2.67 ms.

P08 simple reads passed 30/30 CPU pairs at 3×. Median Lisp CPU fell
in all ten phases. In 11 of 20 prepared and pipelined phases, median
Lisp CPU rose by more than 10%. The largest increase was the int4
pipeline miss, from 27.56 to 36.09 ms (+31%). These separate runs
cannot isolate the cause.

A separate CPU check compared `8401161848e` (A) and `18731a9657e`
(B) in ABBA order on CPU 6. Each of the ten key and protocol
combinations used four fresh Lisp servers. Each server ran five
3,000-read batches each for hits and misses against 50,000 rows.
All 400 batches passed result checks. For each phase, compare the
mean of the two server medians per revision. Across 20 phases the
median change was −1.92%, ranging from −12.97% for prepared UUID
misses to +9.24% for prepared varchar(127) misses. The int4 pipeline
miss changed by +0.33%. The widespread increases above 10% did not
recur. One ABBA block per case leaves smaller changes uncertain.
The [Suite v1 score](performance-v1-admission.csv) excludes this diagnostic.
The local archive `../pg-ha-artifacts/pg-prepared-ab.bFIe47` holds
the commands, raw measurements and per-server medians.

P01 point reads with tracking off dropped from 13,453
to 11,410 bytes per query and P02 plain reads from 13,028 to 10,732.
Tracking on stayed at 17,552. Both engines varied between qualifications.
See the [join and wire trials](BENCHMARKING-joins.md) and [index trials](BENCHMARKING-probes.md)
for isolated comparisons.

## December 18, 2026 join and rewrite qualification

The [join and rewrite phase table](performance-v1-joins.csv) covers `8401161848e`.
All 161 jobs finished on CPU 6 in 1,063 seconds of job time. All 29
diagnostics passed, including P01 statistics. The local archive
`../pg-ha-artifacts/pg-qualification.FSlTAt` contains both engine logs,
the unchanged manifest, job statuses and an independent tally from the raw
measurements. Regeneration reproduced the JSON and CSV byte for byte.

| Limit | CPU phases | CPU observations | RSS growth phases | RSS growth observations | Both phases |
| --- | ---: | ---: | ---: | ---: | ---: |
| 3× | 162/167 | 1,280/1,285 | 167/167 | 1,285/1,285 | 162/167 |
| 2× | 85/167 | 893/1,285 | 167/167 | 1,285/1,285 | 85/167 |

All 167 CPU medians met 3×. The number meeting 2× rose from 112 to
114 since the combined qualification. The all-sample CPU score fell by
one phase at each limit. The original 3× baseline was 112 phases and
1,120 observations. The largest RSS growth ratio was 1.47×. Absolute
peaks were 227.71 MiB Lisp and 109.29 MiB C.

Each phase below missed once in three CPU comparisons. Only the
parameterized index also missed in the preceding qualification.

| Phase | Previous median | Current median | Current worst |
|---|---:|---:|---:|
| P05 parameterized index | 2.538 | 2.432 | 3.363 |
| P05 int8 rows | 2.820 | 2.836 | 3.257 |
| P08 UUID simple hit | 2.615 | 2.930 | 3.040 |
| P08 UUID pipeline hit | 2.707 | 2.963 | 3.161 |
| P10 timestamptz plain insert | 1.924 | 1.882 | 3.978 |

UUID simple hits took less CPU on both engines. Median Lisp CPU fell
from 341 to 321 ms and C fell from 131 to 109 ms. Pipeline hits went
from 39.9 to 42.7 ms Lisp and 15.6 to 14.7 ms C. The suite does not
isolate a cause for these changes. P11 passed all 868 comparisons at 3×.

P09 median Lisp CPU fell 16–20% across the three rewrites. The CPU
ratios were 2.006× for integer widening, 2.020× for text conversion and
1.991× for shuffled widening. P05 allocation per query fell 39–40% for
int4 projection, residual, right and full joins, 25% for the text join
and 20% for parameterized index. See the [join](BENCHMARKING-joins.md)
and [storage](BENCHMARKING-storage.md) A/B measurements for individual changes.

## December 18, 2026 combined qualification

The [combined phase table](performance-v1-combined.csv) covers `979696800cd`
on CPU 6. The 161 frozen jobs took 1,045 seconds. All 1,285 paired
observations were present. The suite exited with one failed diagnostic
(28/29 passed). Local archive `../pg-ha-artifacts/pg-combined.Kg2FLr`
retains the original failure and logs. Regenerating the report reproduced
both JSON and CSV byte for byte.

| Limit | CPU phases | CPU observations | RSS growth phases | RSS growth observations | Both phases |
| --- | ---: | ---: | ---: | ---: | ---: |
| 3× | 163/167 | 1,281/1,285 | 167/167 | 1,285/1,285 | 163/167 |
| 2× | 86/167 | 896/1,285 | 167/167 | 1,285/1,285 | 86/167 |

All 167 CPU medians met 3× and 112 met 2×. Absolute peaks reached
226.40 MiB Lisp and 109.20 MiB C. The largest growth ratio was 1.47×.
P07, P09, P10 and P11 passed every 3× pair, including all 868 view
comparisons. Each of the four remaining phases missed once in three pairs.

| Phase | Median CPU ratio | Worst CPU ratio |
| --- | ---: | ---: |
| P05 int4 projection | 2.61 | 3.06 |
| P05 text join | 2.75 | 3.09 |
| P05 parameterized index | 2.54 | 3.24 |
| P08 text pipeline hit | 2.72 | 3.01 |

Compared with [the previous run](performance-v1-keypages.csv), 3× CPU
gained four phases and twelve observations. At 2×, CPU gained seven phases
and 113 observations overall, while P10 fell from 181 to 178 of 198.
P05 allocation diagnostics recorded 42–58% fewer median bytes per query
on projection, text join, int4 right and full joins and both residual joins.

P01 statistics expected absent costs for `sum(x) OVER ()`. The new
WindowAgg estimate charges 2047/2048 of the 90.08 total before first
output, giving 90.04 startup. The diagnostic passed separately after
updating that assertion. The 325 C window comparisons, buffered cost
checks, spill, cancellation and recovery checks also passed separately.

## December 18, 2026 scan and portal changes

These are separate frozen v1 runs against `81a7983e12d` on CPU 6.
The [phase table](performance-v1-keypages.csv) records that reference.
Each separate run passed 29/29 diagnostics and
1,285/1,285 observations at 3× RSS growth. Absolute peaks are in MiB.

| Change and local archive under `../pg-ha-artifacts/` | CPU medians ≤3× /167 | CPU phases ≤3× /167 | CPU pairs ≤3× /1,285 | CPU pairs ≤2× /1,285 | RSS phases ≤2× /167 | Peak Lisp / C |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Reference · `pg-keypages.dqhwyz` | 166 | 159 | 1,269 | 783 | 166 | 230.71 / 109.44 |
| Inline varlena · `pg-bind.tIgIRK` | 163 | 156 | 1,268 | 879 | 166 | 233.45 / 109.44 |
| Hash join rows · `pg-hashrows.E49eKU` | 166 | 158 | 1,273 | 824 | 167 | 229.69 / 109.25 |
| Deferred scope · `pg-pointgc.585hS4` | 167 | 157 | 1,268 | 794 | 166 | 226.37 / 109.26 |

Inline decoding reduced primary varchar CPU by about 32%. Its four median
misses were int4 pipeline hits and misses, int8 pipeline misses and nested
cross. None uses the inline varchar comparison. Alternating hash row reuse
saved 43–63% of allocations across six joins (`fyab.log`). Deferred execution
saved 5–16% median CPU across ten pipeline cases in the alternating trial
(`fzab.log`). All 30 pipeline observations passed in its v1 run. P11 fell to
21/28 phases. A separate instrumented P11 replay attributed 4 of 47
misses to GC (`spikes.txt`). Keep the order and denominator fixed.

## December 18, 2026 count joins over filtered pages

The [reference phase table](performance-v1-keypages.csv) uses the frozen v1
manifest and CPU 6. All 161 jobs passed validation in 1,072 s, including
29/29 diagnostics. Local archive `../pg-ha-artifacts/pg-keypages.dqhwyz`.

| Limit | CPU phases | CPU observations | RSS growth phases | RSS growth observations | Both phases |
| --- | ---: | ---: | ---: | ---: | ---: |
| 3× | 159/167 | 1,269/1,285 | 167/167 | 1,285/1,285 | 159/167 |
| 2× | 79/167 | 783/1,285 | 166/167 | 1,284/1,285 | 78/167 |

CPU gained seven phases and 24 observations at 3× over `eb937b4a98f`,
up from 112 phases and 1,120 observations originally. P11 reached 26/28.
All 248 join observations passed. Once the inner replay has a frequency
table, the outer scan counts matches on each new page. Ordered and
shuffled varchar join medians fell from 1.98/2.01 to 1.55/1.58 ms.
Worst ratios fell from 9.03/8.21 to 2.79/2.73. Across all eight joins,
alternating the page counter on and off saved 24–38% median CPU
(`fwab2.log`) and 75–84% allocated bytes per query (`fwalloc.log`).
Primary varchar direct and view counts missed six and two samples.

P05 reached 21/24. Projection, full join and nested cross recovered.
Int4 right slipped to 3.004× worst. Text join and parameterized index
each missed once. P08 stayed at 38/41. Both text hit phases recovered,
UUID hits still missed once and int8 and UUID pipeline misses lost their
passes. Only UUID misses exceeded 3× at the median (3.25×). Lisp rose
from 36.87 to 43.57 ms while C stayed near 13.4 ms. P07, P09 and P10
retained all passes. At 2× CPU gained 151 observations but lost one
phase (P05 +1, P08 −3, P10 −2, P11 +3). Absolute RSS peaked at
230.71 MiB Lisp and 109.44 MiB C. Wide left had the largest growth
ratio at 2.72×.

## December 18, 2026 prepared unique lookups

The phase table at `eb937b4a98f` uses the frozen v1
manifest and CPU 6. All 161 jobs passed validation in 1,077 s, including
29/29 diagnostics. Local archive `../pg-ha-artifacts/pg-singleton.szea4X`
also retains an interrupted attempt and a discarded implementation that
failed 13 cursor checks. Only the complete run contributes to this table.

| Limit | CPU phases | CPU observations | RSS growth phases | RSS growth observations | Both phases |
| --- | ---: | ---: | ---: | ---: | ---: |
| 3× | 152/167 | 1,245/1,285 | 167/167 | 1,285/1,285 | 152/167 |
| 2× | 80/167 | 632/1,285 | 166/167 | 1,284/1,285 | 79/167 |

CPU gained four phases and one observation at 3× over `6064042083c`,
up from 112 phases and 1,120 observations originally. P08 rose from
32 to 38 phases and 106 to 117 observations. Eligible unbounded prepared reads
use the leased index cursor directly for zero or one physical match.
Suspension and multiple heap versions still use the iterator. Alternating
both paths saved 926–1,023 bytes per read and lowered median CPU in
13/14 pipeline, text127 and UTF-8 comparisons. UUID pipeline hits rose
1.1% in that comparison and missed once in v1.

In v1, int8 pipeline hits and misses fell from 46.14/38.69 ms to
41.13/32.82 ms. Text127 fell from 193.65/163.18 to 165.35/136.56 ms.
Variable-length text hits were the only medians above 3×. Prepared
hits lost all three passes as Lisp rose from 177.67 to 190.76 ms and
C fell from 64.97 to 61.01 ms (3.21×). Pipeline hits rose from
52.91 to 53.52 ms (3.04×) despite improving in the alternating run.

P05 fell to 19/24 as nested cross and full join missed one sample each.
P11 held at 21/28 with 839 passing observations, down eight. Primary
varchar view and nested counts and ordered UUID join lost passes while
ordered int4 and int8 joins and shuffled int8 join recovered. P07, P09
and P10 retained all passes. Maximum absolute RSS was 229.38 MiB Lisp
and 109.26 MiB C. Wide left remained the worst growth ratio at 2.69×.

## December 18, 2026 scalar page scans

The phase table at `6064042083c` uses the frozen v1
manifest and CPU 6. All 161 jobs finished in 1,075 s, including 29/29
diagnostics. Local archive `../pg-ha-artifacts/pg-pages.gey7Tf`.

| Limit | CPU phases | CPU observations | RSS growth phases | RSS growth observations | Both phases |
| --- | ---: | ---: | ---: | ---: | ---: |
| 3× | 148/167 | 1,244/1,285 | 167/167 | 1,285/1,285 | 148/167 |
| 2× | 78/167 | 574/1,285 | 166/167 | 1,284/1,285 | 77/167 |

CPU held at 148 phases and gained 39 observations over `db6b75268c6`
at 3×, up from 112 phases and 1,120 observations originally. P05 reached
21/24. Reading scalar inputs on visible pages cut int4 scan CPU from
67.81 to 31.84 ms (1.96× C) and mixed scan CPU from 57.11 to 22.52 ms
(2.49×). Median allocations over seven executions fell from 23.56 to
0.25 MB and 9.67 to 0.32 MB. Full join passed. Text and parameterized
joins lost one sample each despite flat or lower median Lisp CPU.

P11 rose from 18 to 21 phases and 806 to 847 observations. Alternating
the reducer on and off saved 8–18% median CPU in all 12 primary counts.
Only one of 372 primary samples missed 3×. Ordered integer joins and
shuffled bounded int8 lost passes to spikes. P07, P09 and P10 passed.

P08 fell from 36 to 32 phases and 113 to 106 observations. Int4 pipeline
recovered. UUID pipeline hit/miss C medians fell from 23.59/22.04 to
16.34/13.05 ms while Lisp rose from 46.47/38.35 to 49.88/40.53 ms.
Text pipeline hit, varchar prepared and pipeline hits and text127 miss
each lost one sample. All five CPU medians above 3× are P08. At 2× CPU
gained 77 observations but lost two phases overall (P10 −1, P08 −2,
P05 +1). Peak RSS was 224.81 MiB Lisp and 109.24 MiB C. Wide left
still had the worst growth ratio at 2.68×.

## December 18, 2026 compact hash builds

The phase table at `db6b75268c6` covers the same v1
manifest and CPU as the point-read run. All 161 jobs finished in 1,072 s,
including 29/29 diagnostics. Local archive `../pg-ha-artifacts/pg-join.ZMMR52`.

| Limit | CPU phases | CPU observations | RSS growth phases | RSS growth observations | Both phases |
| --- | ---: | ---: | ---: | ---: | ---: |
| 3× | 148/167 | 1,205/1,285 | 167/167 | 1,285/1,285 | 148/167 |
| 2× | 80/167 | 497/1,285 | 166/167 | 1,284/1,285 | 79/167 |

CPU at 3× rose from 141 phases and 1,183 observations at `c2a36aaa0e4`
and 112 and 1,120 originally. P05 rose from 14 to 20 of 24 phases.
Compact buckets let narrow builds retain rows within 64 KiB. Median
residual CPU fell from 6.90 to 2.78 ms for int4 and 7.55 to 3.03 ms for
int8 (2.41× and 2.38× C). Median allocations per three executions fell
from 3.27 to 1.37 MB and 3.47 to 1.47 MB. Text, right join and int8 row
output also crossed 3×. The parameterized index barely passed at 2.98×
worst and uses a different path. Full join and projection missed at
3.15× and 3.07× worst. Int4 and mixed scans still cost 4.15× and 6.54×
at the median.

P08 stayed at 36/41. Text pipeline hits and short misses passed while
both int8 pipeline phases slipped above 3× with lower C and higher Lisp
CPU. P11 rose to 18/28 with 806/868 passing observations. One spike each
cost primary int4 and int8 nested, primary UUID direct and shuffled UUID
join. At 2×, P11 lost 38 observations, accounting for the overall decline
from 528 to 497. P07, P09 and P10 retained all 3× passes.

Maximum absolute peaks were 227.59 MiB Lisp and 109.06 MiB C. Wide left
was the only 2× RSS loss. Lisp peak growth rose across the three samples
from 10,116 to 26,004 KiB against 9,672 KiB C (2.69× worst), despite
median allocations falling from 25.75 to 21.02 MB in the separate probe.

## December 18, 2026 simple point reads

The phase table at `c2a36aaa0e4` uses the frozen v1
manifest, CPU and binaries. All 161 jobs finished in 1,072 seconds with
29/29 diagnostics validated. The local archive is
`../pg-ha-artifacts/pg-point.6lhPXG`. CPU passed 141/167 phases and
1,183/1,285 observations at 3×, up from 138 and 1,179 at the previous
commit and 112 and 1,120 originally. At 2×, 75 phases and 528 observations
passed. Every RSS growth observation passed 2×, worst 1.456×. Independent
maxima for ready / absolute peak / growth were 14.5 / 109.2 / 94.8 MiB
for C and 155.2 / 235.7 / 80.3 MiB for Lisp.

Simple queries still parse and analyze each literal. One connection-local
plan can serve successive equalities on a sole plain unique index. Each
execution binds its own value, registers readers and revalidates the plan.
All ten simple point phases and 30 observations passed. Median Lisp CPU
fell 7–24% across the ten phases. P08 reached 36/41. The failures were
int4 pipeline hits and misses, text pipeline hits, short varchar misses
and text127 hits. The latter two and int4 pipeline hits lost prior passes.

An alternating comparison enabled and disabled the simple-query cache
path in the same server. All 30 paired batches across the
five simple key types used 11–18% less CPU with reuse enabled. Median
allocation fell by 9.6–9.7 MB per 3,000 reads for each type.

P05 reached 14/24, P07 5/5, P09 3/3 and P10 66/66. P11 fell to 17/28
and 806/868 observations. New losses were direct int4 and int8, the int8
view, ordered int4 join, ordered varchar bounded scan and shuffled int8
join. Of the 26 CPU misses overall, 13 failed at the median.

The discarded aggregate scan trial in `../pg-ha-artifacts/pg-scan.yLMYOA`
passed int4 scan and reduced mixed scan to 3.21×. It failed the overall
gate at 134/167 and 1,165/1,285. Its changes are absent from this run.

### Tail diagnosis

Two separate diagnostic passes on 30aac112cd9 sampled allocations and
SBCL GC CPU around each Simple Query frame. The probes add overhead and
cannot attribute individual historical spikes. Of 132 P11 observations
over 3× across those passes, six coincided with GC. Both passes recorded
4.5–4.9 ms of GC in the varchar127 view and the ordered and shuffled
varchar127 joins. Of the other 126 misses, one allocated over 1.5× its
phase median. Median allocation matched the phase median, Lisp process
CPU was 5% higher and C backend CPU was 10% lower. Those are medians of
per-observation ratios. Neither pass reproduced the original 25.77× int8
cascade. One int8 cascade reached 3.18× with no GC and 90,528 bytes
allocated, equal to its phase median.

## December 18, 2026 compact hash spill

The fourth v1 run used the same manifest, CPU and binaries and finished in
1,095 seconds. CPU passed 138/167 phases and 1,179/1,285 observations at
3×, and 73/167 and 479/1,285 at 2×. All 29 diagnostics passed. All RSS
growth observations passed 2×, worst 1.450×. Independent maxima for ready /
absolute peak / growth were 14.5 / 109.1 / 94.8 MiB for C and
155.1 / 236.7 / 81.8 MiB for Lisp. The complete results are in the local
archive `../pg-ha-artifacts/pg-wide.xlWaxh/v1`.

A page-sized scratch buffer keeps wide records on the binary spill path.
For wide_left the median Lisp CPU per batch fell from 93.15 to 29.44 ms,
with 1.94× median and 2.15× worst paired CPU. Median diagnostic allocation
fell from 51.90 to 25.75 MB and GC from 1 to 0 ms. P05 stayed at 13/24
because nested_cross, a nested loop, lost its pass. The mixed scan still
took 6.60× C. P08 reached 30/41 but lost text simple and pipeline hits
and UTF-8 hits and misses. P11 reached 22/28 but lost the primary UUID
view. P10 passed 65/66 with int4 cascade at 1.77× median and 3.10× worst.
P07 and P09 passed throughout. Of 29 CPU misses, 18 exceeded 3× at the median.

## December 18, 2026 hash join residuals

The third v1 run took 1,084 seconds on CPU 6 with the same binaries and
manifest. All 29 diagnostics passed. The local archive
`../pg-ha-artifacts/pg-p05.xIqpbG/v1` contains the complete phase table,
report and raw samples.

| CPU limit | Original baseline | Loader collection | Hash join residuals |
| --- | ---: | ---: | ---: |
| 3× phases | 112/167 | 128/167 | 137/167 |
| 3× observations | 1,120/1,285 | 1,164/1,285 | 1,171/1,285 |
| 2× phases | 54/167 | 75/167 | 70/167 |
| 2× observations | 430/1,285 | 475/1,285 | 456/1,285 |

Hash joins now evaluate only predicates left after checking bucket keys.
Median Lisp CPU per batch fell from 12.03 to 6.74 ms for int4 and 11.79 to
7.21 ms for int8. Both still fail at 5.42× and 5.51×. Allocation remained
near 3.27 and 3.47 MB with zero reported GC ms in the separate diagnostics.
P05 stayed at 13/24. P08 reached 29/41 and P11 reached 21/28, though P11
observations fell from 818 to 810/868. The unrelated pass changes do not
establish a join speedup. Newly failing phases were parameterized_index,
int8 pipeline hit and direct UUID view-suite query, all with passing medians.
P07, P09 and P10 retained every pass at 3×. P10 fell from 58 to 52 passes
at 2×. Of 30 misses, 19 exceeded 3× at the median.

All RSS growth observations passed 2×, worst 1.439×. Independent maxima
for ready / absolute peak / growth were 14.5 / 109.1 / 94.8 MiB for C and
155.2 / 226.0 / 71.2 MiB for Lisp.

## December 18, 2026 loader collection

The [second v1 run](performance-v1-loader.csv) used the same manifest,
CPU and binaries as the baseline. All 161 jobs finished in 1,077 seconds.
CPU passed 128/167 phases and 1,164/1,285 observations at 3×, up from
112 and 1,120. At 2× it passed 75 phases and 475 observations. All 29
diagnostics passed. RSS growth passed every pair at 2×, worst 1.439×.
Independent maxima for ready / absolute peak / growth were
14.5 / 109.1 / 94.9 MiB for C and 155.4 / 226.9 / 71.7 MiB for Lisp.
Raw results are in the local archive `../pg-ha-artifacts/pg-p10.OaXlfs`.

P10 rose from 44 to 66/66 phases and 136 to 198/198 observations.
The worst ratio was 2.39×. The int8 cascade peaked at 1.58×.
Collecting the nursery after loading shifts work into startup. In separate
alternating fresh launches of float8, int4, varchar127, date_reverse and
timestamp_fractional, measured statements spent 103 ms total in GC before
and zero after across ten launches each. Allocations were 51.8 and 52.0 MB.
Median launch times of 1.154 and 1.151 seconds are indistinguishable with
50 ms polling. This measures early query latency, with no demonstrated
reduction in total process work. Fully preloaded images skip the collection.

P08 fell from 33 to 22/41. Thirteen point phases lost passes and two
gained them. C median CPU fell for all thirteen losses and Lisp median CPU
fell for nine. P05 fell to 13/24 as nested_cross reached 3.01×. P11 rose
to 19/28, losing ordered int4 join and ordered UUID bounded at the tail.
P07 and P09 retained every pass. All 39 misses count, including 15 with
passing medians.

## December 18, 2026 baseline

The [complete phase table](performance-v1.csv) records the first v1 run.
It establishes a starting point for comparisons. The earlier experiments
used changing workload sets, so they cannot show how the accumulated
changes affected this score.

The run used CPU 6, PostgreSQL 20devel and SBCL 2.6.11.261-e6edfc582.
All 161 commands completed in 1,098 seconds and all 29 diagnostic jobs
passed validation. Raw output and timings are in the local archive
`../pg-ha-artifacts/pg-probe.Y1nVvl` under the v1 run logs.
The suite manifest SHA-256 is
`d277b04b6352704da9b23b09b004d0fd44023a88eaea7978dc969fc2c8ab4a83`.

All 167 phases and all 1,285 observations met the 2× RSS growth stretch
goal. The memory columns below show the largest phase median ready RSS,
highest absolute peak and largest phase median growth, in MiB. Each
maximum is independent. The final column is the worst individual growth
ratio.

| Group | CPU phases ≤3× | CPU phases ≤2× | CPU observations ≤3× | C ready / peak / growth | Lisp ready / peak / growth | RSS growth ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| P05 | 14/24 | 12/24 | 43/72 | 14.4 / 109.2 / 95.1 | 155.0 / 233.4 / 77.9 | 1.634 |
| P07 | 5/5 | 5/5 | 15/15 | 14.3 / 25.5 / 10.9 | 154.8 / 158.6 / 3.8 | 0.350 |
| P08 | 33/41 | 3/41 | 111/123 | 14.5 / 49.9 / 35.4 | 155.0 / 205.7 / 50.8 | 1.447 |
| P09 | 3/3 | 0/3 | 9/9 | 14.3 / 29.9 / 15.4 | 154.8 / 164.3 / 8.8 | 0.623 |
| P10 | 44/66 | 33/66 | 136/198 | 14.2 / 20.6 / 6.4 | 154.8 / 155.2 / 0.4 | 0.068 |
| P11 | 13/28 | 1/28 | 806/868 | 14.2 / 25.3 / 11.2 | 154.9 / 160.8 / 6.1 | 0.542 |
| **All** | **112/167** | **54/167** | **1,120/1,285** | | | **1.634** |

At 2× CPU, 430/1,285 observations passed. Of 55 failing phases, 35
exceeded 3× even at the median. Residual joins were the largest sustained
gap at 9.28× for int4 and 9.24× for int8. The int8 foreign-key cascade
had a 1.33× median but reached 25.77× in one sample. The 20 phases with
passing medians remain failures. All array and rewrite pairs passed.

The P01 point-read diagnostic allocated a median 3,239,152 bytes per
batch with zero measured GC milliseconds. The wide skewed join allocated
4,987,632 bytes at 4 MiB work memory and 22,408,816 bytes at 64 KiB.
The smaller budget spilled 677,836 bytes. Both samples reported zero GC
milliseconds. These allocation runs use separate diagnostic workloads.

## Workload memory targets

The target for RSS growth above ready is 3× C PostgreSQL, with 2× as the
stretch target. For each run, subtract RSS immediately before workload setup
from the peak RSS through the end of the measured workload. Use each engine's
own ready measurement and the same readiness and workload boundaries for both.
The routine, client, vacuum, view, foreign key and varchar point-read
benchmarks report `ready_rss_kib` and `peak_growth_kib` on each measured
phase, even when setup timing is off.
The peak comes from the process lifetime's Linux `VmHWM` at that phase.
Report ready RSS, whole-process peak RSS, and growth in MiB alongside the
paired growth ratio. When C's growth is too small for a stable ratio, use the
absolute growth and repeat the measurement before drawing a conclusion.
Historical whole-process ratios describe the runtime footprint and remain
useful for capacity planning.

Use `--skip-allocation` for timing the view, foreign key and varchar
point-read suites. For paired foreign key RSS use `--isolate-cases --samples 1` and
repeat the invocation for independent pairs. Otherwise the Lisp process
retains its high-water mark across connections while C starts a new backend.
For point reads, `peak_after_kib` includes setup and all preceding batches.
The older `peak_rss_bytes` samples only the timed batch.
Allocation runs include control requests, forced collections and any profile
report in the lifetime peak. Use only the separate timing run for RSS comparisons.

## Workload guides and historical results

- [Query diagnostics, range scans, expression indexes and hash joins](BENCHMARKING-diagnostics.md)
- [Point reads and repeated index probes](BENCHMARKING-probes.md)
- [Index descent, portals and query ownership](BENCHMARKING-portals.md)
- [Page caching, transaction state and wire protocol](BENCHMARKING-cache.md)
- [Indexed writes, WAL and prepared execution](BENCHMARKING-writes.md)
- [Join execution, replay and spill](BENCHMARKING-joins.md)
- [Planner statistics, catalogs, stored types, rewrites, foreign keys and views](BENCHMARKING-storage.md)
- [Automatic ANALYZE, sample size controls and foreground latency](TODO-analyze.md#qualification)
