[Development TODO](TODO.md) · [P14 scheduler](TODO-autovacuum.md#L2751)

## P15 — Automatic ANALYZE

The primary's [maintenance worker](backend/postmaster/autovacuum.lisp) refreshes
planner statistics through the same [ANALYZE executor](backend/executor/exec_analyze.lisp)
as a manual request. See the [SQL example and supported columns](README.md#automatic-analyze).

### Implementation and correctness

- [x] Track changes since ANALYZE independently of vacuum counters. Check
  committed inserts, updates and deletes, rollback, savepoints, truncation
  and concurrent writes against [C transaction accounting](../backend/utils/activity/pgstat_relation.c#L626).
  Test when manual and automatic ANALYZE reset the counter against
  [pgstat_report_analyze](../backend/utils/activity/pgstat_relation.c#L337).
- [x] Match [C eligibility](../backend/postmaster/autovacuum.c#L3303).
  Test below, at and above the threshold. Only counts strictly greater than
  the base plus scale factor times estimated rows qualify. Cover new tables,
  configuration defaults, relation overrides, disabled maintenance and
  excluded relations.
- [x] Register a [bounded job selector](backend/executor/exec_analyze.lisp).
  Preserve mandatory freeze priority and ordinary vacuum progress. Recheck
  relation identity and eligibility before execution. Exercise cancellation,
  errors, drop/recreate, recovery, shutdown and restart.
- [x] Expose changes since ANALYZE, last automatic analysis time and count.
  Verify that automatic refresh changes stale planner estimates on skewed
  data and compare resulting plans with C PostgreSQL.

### Behavior and limits

The worker checks mandatory freeze work first, then rotates through
ordinary VACUUM and registered sources. ANALYZE considers user heaps
across databases. It prefers the least recently attempted ready group
and uses the ratio of changes to threshold to break ties. A failed
attempt gets a five-second retry delay. A successful refresh releases
the delay. The worker admits one relation per pass and skips busy heaps.
It yields to a waiting DDL command after `deadlock_timeout`.

Both automatic phases use the row estimate from before either starts,
as in [table_recheck_autovac](../backend/postmaster/autovacuum.c#L2904).
If both qualify, the worker runs VACUUM first. A skipped VACUUM skips the
paired ANALYZE. For the second phase it releases the vacuum gates and
takes a [fresh statement snapshot](../backend/commands/vacuum.c#L633).
It checks the database, descriptor, storage generation, settings and
activity again under the sampling gate. A manual VACUUM that changes
the row estimate between these checks cannot undo the decision. The
P14 scheduler rotates sources. It does not implement C's weighting
across VACUUM and ANALYZE scores or expose `autovacuum_analyze_score_weight`.

The [transaction journal](backend/access/transam/xact-relation-locks.lisp)
counts committed row changes, including COPY rows and conflict updates.
Failed statements can leave dead tuples without increasing this count.
TRUNCATE discards earlier changes in the same transaction on the main
heap. It preserves committed history. Heap rewrites and VACUUM FULL
carry the history to the replacement. A successful whole-table ANALYZE
resets changes reported through completion, including commits during
the sample. The SQL views expose a subset of C's fields for the current
database. The all-tables view includes owned TOAST heaps, which never
qualify for a separate automatic ANALYZE.

The primary saves [activity counters](backend/utils/activity/pgstat_relation.lisp)
in a checksummed, bounded `global/pg_analyze.stat` at clean shutdown.
Startup verifies the shutdown and heap identities and consumes the file.
A crash, promotion, stale image or unreadable file starts fresh. The
planner statistics themselves use the catalog WAL path. A crash after
the WAL flush and before the catalog file write recovers the published
estimates. The sample itself is transient.
As with other catalog maintenance, this subset does not support manual
ANALYZE inside an explicit transaction block.

### Qualification

- [x] Add cl-spec and Rove tests where appropriate and paired live tests
  against C PostgreSQL. Measure foreground latency and throughput before,
  during and after maintenance. Separate backend, worker and total CPU.
  Verify maintenance keeps up under sustained writes.
- [x] Profile allocations and tune CPU and peak RSS growth from ready.
  Target at most 3× C for each, with 2× as the stretch goal. Report the
  Lisp RSS floor separately. Validate improvements on independent holdouts
  spanning int4, int8, other small types and 127-byte ASCII varchar(127).
  Keep Suite v1 unchanged.

Run from `src/lisp` with `PG_C_BINDIR` pointing to the matching C build.
The [Rove tests](t/rove/autoanalyze-tests.lisp) run the three cl-spec
properties with seeds 1515, 1516 and 1517 and 150 trials each. The
[paired SQL fixture](t/autoanalyze.py) uses a separate C server with
a one-second autovacuum nap. The Lisp half also injects lock contention,
publication failure, cancellation, shutdown and crash recovery.

```sh
t/compile.sh
t/run-system-tests.sh unit --strict
python3 t/autoanalyze.py --postgres-bin "$PG_C_BINDIR"
python3 t/autovacuum-freeze.py
python3 t/autovacuum-freeze.py --check-reloptions-with "$PG_C_BINDIR"
python3 t/concurrent-index-ddl.py
python3 t/planner-statistics.py --reference-bin "$PG_C_BINDIR"
```

In the skew test 10,000 copies of a new key followed 5,000 distinct
keys. Both engines switched from an index scan to a sequential scan.
In the paired run C estimated 1 matching row before and 10,000 after.
Lisp estimated 3 before and 9,500 after. Sample-dependent estimates vary.

The strict unit run passed 2,684 tests. The combined run also passed all
163 legacy cases and 1,180 legacy checks. The cl-spec replays matched
the three definition digests. They did not measure rejection counts or
input coverage. The transactional catalog, concurrent index, VACUUM FULL,
concurrent update, control data, physical standby and SQL smoke runs passed.
The [logical replication fixture](t/transactional-catalog.py) checks the
decoded table options and replays SET and RESET on a subscriber. After an
immediate restart its counters start at zero. With the replicated threshold
of 21, the next 22 updates trigger both VACUUM and ANALYZE.

### Performance method

The [diagnostic](t/autoanalyze-performance.py) starts fresh servers in
alternating order. It times manual ANALYZE to isolate the shared sample
and publication path from the scheduling interval. Each pair uses a
30,000-row heap and 30 refreshes. The default C statistics target can
sample all 30,000 rows. The control sets it to 1 to match the Lisp
reservoir of 300 rows. C can still read fewer pages for wide rows.
Lisp visits the entire heap to preserve its exact visible row count
and average tuple width. It uses the previous density to reduce copying
while filling the reservoir and retries with the same snapshot if it
finds too few candidates.

```sh
for control in '' '--sample-control'; do
  log="analysis${control}.jsonl"
  taskset -c 6 python3 t/autoanalyze-performance.py --postgres-bin "$PG_C_BINDIR" \
    --samples 5 --repeat 30 $control > "$log"
  python3 t/autoanalyze-performance.py --report "$log" --samples 5 --repeat 30 $control
done
taskset -c 2,3,4,5 python3 t/autoanalyze-performance.py --postgres-bin "$PG_C_BINDIR" \
  --worker --samples 3 --rows 50000 --seconds 12 > workers.jsonl
```

Worker mode verifies the indexed lookup plan, then changes another
row to trigger a refresh. It records lookup latency and throughput in
the 200 ms windows before the change and after the refresh, as well as
during the refresh. Times in the statistics view delimit the job to
millisecond precision. A query that began before the sample can overlap
the publication pause, so the diagnostic also reports the longest
overlapping query. In a separate phase the client inserts 100 rows
every 50 ms for 12 seconds and waits for pending changes to reach zero.

### Measurements

The C reference was PostgreSQL 20devel at `83650b6e8cda`. The Lisp runs
used SBCL `2.6.11.441.riscv-qemu-uarch-detect.1-225bd19bd` with compiled
systems and disk-backed data. These are diagnostic results on one host.
The nullable int2, permuted date and skewed float8 cases were holdouts.

At the default targets all 35 pairs met both 2× stretch goals. The table
gives median milliseconds per ANALYZE over five pairs, with Lisp first,
then C. CPU ratios are the median and maximum of the paired ratios.
Allocation is the Lisp median per command. The last column repeats the
CPU comparison with both reservoirs limited to 300 rows.

| Key | CPU ms | Wall ms | CPU ratio | KiB allocated | 300-row CPU ratio |
|---|---:|---:|---:|---:|---:|
| int4 | 1.220 / 4.764 | 8.00 / 5.98 | 0.256 / 0.266 | 132.7 | 2.393 / 2.484 |
| int8 | 1.228 / 4.818 | 7.89 / 5.83 | 0.242 / 0.270 | 140.3 | 2.390 / 2.404 |
| uuid | 1.379 / 7.018 | 8.33 / 8.12 | 0.175 / 0.210 | 185.5 | 2.496 / 2.537 |
| varchar(127) | 1.639 / 10.453 | 8.23 / 11.82 | 0.151 / 0.164 | 233.6 | 3.009 / 3.131 |
| int2 | 1.195 / 4.096 | 7.98 / 5.17 | 0.292 / 0.304 | 128.2 | 2.339 / 2.530 |
| date | 1.156 / 5.325 | 7.84 / 6.36 | 0.217 / 0.228 | 123.3 | 2.255 / 2.282 |
| float8 | 1.249 / 4.283 | 8.42 / 5.41 | 0.290 / 0.291 | 158.7 | 2.239 / 2.361 |

Memory columns show median ready RSS, maximum absolute peak and median
growth in MiB for each engine at the default targets. Growth subtracts
each process's own ready value in each run, including heap setup in the
peak. The maximum peak and the median ready value can come from different
runs. For example, the first Lisp int4 process was already at 169.51 MiB
when ready. The last two columns show median and maximum paired growth
ratios at both sample sizes.

| Key | Lisp ready / peak / growth | C ready / peak / growth | Growth ratio | 300-row growth ratio |
|---|---:|---:|---:|---:|
| int4 | 151.32 / 169.88 / 0.33 | 14.30 / 24.88 / 10.39 | 0.032 / 0.036 | 0.042 / 0.042 |
| int8 | 151.39 / 151.82 / 0.34 | 14.24 / 25.62 / 10.99 | 0.031 / 0.031 | 0.041 / 0.043 |
| uuid | 151.42 / 152.32 / 0.64 | 14.23 / 27.66 / 13.14 | 0.049 / 0.053 | 0.076 / 0.078 |
| varchar(127) | 151.39 / 154.11 / 2.67 | 14.30 / 36.53 / 21.96 | 0.121 / 0.124 | 0.192 / 0.196 |
| int2 | 151.37 / 151.84 / 0.35 | 14.36 / 24.95 / 10.45 | 0.033 / 0.034 | 0.044 / 0.045 |
| date | 151.39 / 152.05 / 0.36 | 14.48 / 25.09 / 10.45 | 0.035 / 0.037 | 0.046 / 0.048 |
| float8 | 151.32 / 151.72 / 0.35 | 14.23 / 25.10 / 10.79 | 0.033 / 0.033 | 0.043 / 0.057 |

The 300-row control met the CPU goal in 31 of 35 pairs. All four misses
used 127-byte ASCII keys. The two heaps each had 613 pages. C's
[block sampler](../backend/commands/analyze.c#L1314) targets 300 pages
at [statistics target 1](../backend/commands/analyze.c#L2053). A separate
probe recorded 301 heap block accesses and an estimate of 30,037 rows.
Lisp scanned 613 pages and counted 30,000. The other six heaps used
133–192 pages, small enough for both servers to read every page.

The first matrix ran alongside regression tests on separate cores. In
a second run of the same 300-row control with no simultaneous test jobs,
33 of 35 pairs met the CPU goal and all 35 met the RSS stretch goal.
Both CPU misses used varchar(127), with a median of 2.906× and a maximum
of 3.054× across its five pairs. The wide-row CPU goal remains open for
this control.

The [P06 planner diagnostic](t/planner-reference.py) also passed. All
24 default pairs including planning and execution met both 2× goals.
With `--sample-control`, all nine integer, float and numeric ANALYZE
pairs met both 3× goals. The worst CPU ratio was 2.742 and the worst
growth ratio was 0.192.

### Tuning and holdouts

Allocation profiles showed repeated hash table growth while counting
sampled values. Each ANALYZE now sizes one table to the sample and clears
it between columns. In a separate comparison this reduced allocated bytes
by 15–28% across the seven cases. Reserving fewer initial candidates when
the previous row count is high reduced reservoir replacement work.
The decoder now checks the width of plain inline datums without copying
their payload first. The column pass reuses bounded values for equality
checks and most-common values.

The table compares the first working P15 path with the tuned version on
the same seven cases, using three fresh pairs and 12 commands per pair.
Values are changes in Lisp medians. Negative numbers indicate a reduction.
The two runs were at different times, so small changes can reflect host
load. CPU, allocation and peak growth decreased on all three holdouts.

| Key | CPU | Allocated bytes | Peak growth from ready | Wall |
|---|---:|---:|---:|---:|
| int4 | −27.1% | −27.7% | −22.9% | −12.0% |
| int8 | −12.6% | −25.7% | −20.8% | −1.3% |
| uuid | −18.9% | −20.8% | −32.6% | −7.3% |
| varchar(127) | −18.8% | −30.5% | −5.6% | −5.6% |
| int2 | −17.3% | −27.7% | −21.9% | −7.5% |
| date | −15.8% | −27.4% | −18.8% | −3.5% |
| float8 | −1.7% | −19.6% | −14.6% | +1.6% |

VACUUM now publishes a live row estimate for the main heap. Preserving
the previous density lets it skip eligible all-visible pages on subsequent
passes. On 50,000-row int4, varchar(127) and date heaps the second pass
examined zero heap pages, down from 222, 1,021 and 222. The row estimates
stayed at 50,000. Median CPU per pass fell from 438, 1,515 and 418 µs to
53, 68 and 47 µs.

### Foreground impact and worker throughput

The worker run covered 21 pairs, three per type, with 50,000 rows before
the triggering update. The table gives medians across runs for indexed
lookups starting in each window. Latencies are milliseconds.

| Window | Lisp queries/s | C queries/s | Lisp p50 / p95 / p99 | C p50 / p95 / p99 |
|---|---:|---:|---:|---:|
| Before | 3,720 | 5,340 | 0.256 / 0.345 / 0.413 | 0.171 / 0.257 / 0.311 |
| During | 556 | 4,450 | 0.286 / 7.903 / 7.903 | 0.209 / 0.373 / 0.452 |
| After | 3,680 | 5,330 | 0.259 / 0.343 / 0.407 | 0.171 / 0.268 / 0.334 |

The median refresh lasted 9 ms in Lisp and 17 ms in C. Only 3–9 lookups
started during each Lisp refresh, so both upper percentiles reflect the
slowest lookup. Including queries already in progress, the median longest
overlapping query was 7.90 ms in Lisp and 0.46 ms in C. The worst was
11.60 ms in Lisp and 1.33 ms in C.

An instrumented run of 13 refreshes traced the pause to catalog publication.
The median catalog save took 7.06 ms, including a 4.35 ms WAL flush and a
2.61 ms catalog write. A snapshot can wait on the same lock. On tmpfs the
median save took 0.18 ms. The disk-backed run retains the synchronous
durability and snapshot ordering guarantees.

| CPU over the lookup stream | Lisp median | C median | Median paired ratio | Maximum |
|---|---:|---:|---:|---:|
| Foreground per lookup | 102.20 µs | 46.36 µs | 2.209 | 2.746 |
| Worker per refresh | 1.52 ms | 14.77 ms | 0.099 | 0.134 |
| Cluster per lookup | 108.60 µs | 66.86 µs | 1.683 | 2.114 |

CPU uses Linux scheduler counters. The stream includes the wait for the
worker. The cluster total includes the observer. The last observation of
the short-lived C worker gives a lower bound on its CPU. Median total
cluster CPU was 328.75 ms for Lisp and 256.05 ms for C. The runs issued
different numbers of lookups, with medians of 3,138 and 3,800 respectively.

Lisp median ready RSS, maximum peak and median growth were 151.98, 170.03
and 1.75 MiB. The two persistent C backends summed to 26.87, 56.71 and
17.97 MiB. Their peaks can occur at different times and count shared
pages twice. The transient C worker reached a separate median peak of
18.59 MiB. Use the single-backend results above for the memory target.

In the paced write phase both servers accepted 24,000 inserts per run
in 12 seconds. Lisp completed 12 refreshes during the stream and C
completed 11. The highest observed backlogs were 2,100 and 2,200 changes.
The final backlog drained in at most 0.911 s in Lisp and 0.809 s in C.
