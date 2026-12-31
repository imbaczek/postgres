# Planner statistics, catalogs, stored types, rewrites, foreign keys and views

[Benchmarking guide](BENCHMARKING.md) · [Performance TODO](TODO-performance.md)

## P11 private VALUES rows

For a single uncached simple INSERT, the parser can give the analyzer
exclusive use of its VALUES list. Reuse bare literals and attach the
destination type once per column. As in PostgreSQL's
[transformInsertRow](../backend/parser/analyze.c), process assignments in
column order. Quoted values still go through type input. Keep execution
checks for narrowing and overlength varchar, including trailing spaces.
Rows containing DEFAULT or expressions keep two-pass analysis. Cached,
prepared, tracked and multi-statement input retains reusable syntax.

Against `7280382a01e`, repeat the [scanner comparison](#p11-scanner-storage)
in both startup orders. Setup CPU fell in 22/24 pairs, total CPU in 15/24
and allocation in 24/24. Both builds met 2× C for total CPU and RSS growth
in all 24. These are diagnostics outside the frozen Suite v1 score.

| Input | Setup CPU | Total CPU | Allocation | Total GC ms before / after |
|---|---:|---:|---:|---:|
| UUID | −17.96% | −7.57% | −23.61% | 0 / 0 |
| int8 | −14.84% | −8.77% | −27.05% | 0 / 0 |
| int4 | −12.49% | −7.98% | −25.15% | 0 / 0 |
| varchar(127) | −12.25% | +4.22% | −18.25% | 27.03 / 18.95 |
| All | −14.76% | −6.13% | −25.14% | 27.03 / 18.95 |

P08 indexed setup provides an independent check across nine workloads
and three trials. CPU fell in 19/27 pairs (median −6.03%) and allocation
in 27/27 (−13.70%). Ordered CPU fell 11.55%, shuffled 2.77%. CPU pairs
within 3× rose from 23 to 24 as shuffled int8 moved from 3.066× to
2.896× at the median. Shuffled text remained over target at 3.047×.
Both builds passed 12/27 CPU and 27/27 growth pairs at 2×. Total GC CPU
fell from 1,219 to 1,066 ms.

For P10, six alternating trials per case on CPU 10 gave 227/396 CPU
wins (median −2.94%) and 309/396 allocation wins (−4.57%). Plain INSERT
saved 3.91% CPU and FK INSERT 2.96%. GC CPU rose from 17.96 to 39.25 ms.
Grouped runs in opposite orders against C gave a much larger 14.58%
CPU reduction, including 13.35% for cascade alone. Use the alternating
estimate given this movement in the control. In the grouped comparisons
against C, both builds met 3× on 66/66 medians and 2× on 63/66.
CPU pairs rose from 383 to 390 at 3×
and 325 to 354 at 2×. All 396 growth pairs met 2×.

Run the 12 uninstrumented P11 jobs separately on CPU 6, parent first.
All 28 read medians met 3×, with 27 → 28 at 2×. CPU pairs at 3× rose
from 844 to 854 (14 → 19 complete phases), and at 2× from 691 to 754
(one → zero complete phases). All 868 growth pairs met 2×. Median
paired read CPU moved −1.48% for Lisp and −1.81% for C. Varchar reads
alone moved −0.02% for Lisp and −2.22% for C. A separate candidate trace
found no collections in 868 measured windows, including 28 CPU misses
at 3×. Collections remain possible given the combined results above.

| Diagnostic | Peak RSS KiB, parent / new / C | Maximum growth KiB, parent / new / C |
|---|---:|---:|
| P11 combined | 165540 / 165528 / 25840 | 5088 / 5224 / 11452 |
| P08 setup | 226008 / 231120 / 70584 | 65744 / 71572 / 55892 |
| P10 grouped | 165264 / 166072 / 28176 | 5180 / 6056 / 15192 |
| P11 reads | 165192 / 161164 / 25868 | 5140 / 1608 / 11472 |

Archive `pg-input.z39Lmz` contains the drivers and raw measurements.
After timing, the reusable syntax branch returned to collecting its
output in one pass. The private branch still updates the same lists.

## P11 scanner storage

The scanner used to allocate a list cell per token. The recursive descent
parser copied that list to a vector for lookahead and backtracking. It now
uses the vector for source spans too. PostgreSQL's [base_yylex](../backend/parser/parser.c)
needs only one lookahead token, while pg-lisp also revisits earlier offsets
for grammar alternatives, representative SQL and activity text.

The scanner stages 128 tokens on the stack, spills full blocks and returns
an owned vector. Untracked simple messages outside the short syntax cache
can borrow one cleared vector per frontend, capped at 8,192 slots. The
parser detaches it before scanning and only returns it cleared on success.
Deferred normalization and PL/pgSQL caches retain independently owned tokens.

Compare with `40c290f35af` on CPU 6 in both startup orders. Each comparison
includes the 12,000-row setup, one warmup and 31 rounds of every query in
that job. The three jobs per type cover primary, ordered and shuffled
inputs. Each engine ran its sequence uninterrupted. The driver checked
outputs across all engines. CPU and allocation changes are paired medians.
GC CPU is summed over both orders. These diagnostics leave Suite v1 unchanged.

| Input | Setup CPU | Total CPU | Allocation | Total GC ms before / after |
|---|---:|---:|---:|---:|
| UUID | −5.44% | −7.82% | −12.15% | 18.06 / 0.00 |
| int8 | +2.57% | +1.44% | −15.18% | 0 / 0 |
| int4 | −0.65% | +0.72% | −15.50% | 0 / 0 |
| varchar(127) | −7.92% | +3.87% | −9.86% | 22.50 / 23.26 |
| All | −3.49% | +0.60% | −14.31% | 40.56 / 23.26 |

Allocation fell in 24/24 comparisons. The vector alone saved 4.86%
before adding reuse. With reuse, setup CPU fell in 17/24 pairs and total
CPU in 10/24. Total CPU passed 23 → 24 pairs at 2× C. Both builds met
2× RSS growth in every pair. Peak RSS reached 165,804 / 165,588 / 25,884
KiB for parent / candidate / C. Maximum growth was 5,364 / 5,152 / 11,384 KiB.

Separately, run the 12 original P11 jobs without allocation counters or
GC logging on CPU 6, parent first and candidate second. Both passed 28/28 CPU
medians and 868/868 growth pairs at 2×. CPU pairs at 3× rose from 848 to
859 and complete phases rose from 17 to 20. At 2× they fell from 771 to
761 and from nine to four. Median paired server CPU increased 5.08% for
Lisp and 4.39% for C between runs. A separate candidate GC trace on CPU 8
found collections in varchar primary direct sample 12 and both varchar
join samples 6. The same three samples missed without logging. No timed
UUID window collected in the trace. Keep monitoring varchar.

For P10, alternate builds per case and sample over all 22 cases, six
rounds each, on CPU 10. Plain and FK INSERT allocations fell 12.23%
and 6.33% respectively. Cascade changed by −0.02%. Across 396 pairs,
median CPU changed by −1.08% and GC CPU totaled 33.55 → 18.52 ms.
A separate comparison grouped by suite in both orders passed 65 → 66
of 66 CPU medians at 3× C and all 396 growth pairs at 2×. Its larger
CPU effect varied by startup order and did not repeat when interleaved.
The nine P01 controls met 3× on both builds, seven at 2×.

See `../pg-ha-artifacts/pg-values.faWywt` for raw observations and
reports. Use `report.py combined.jsonl`, `views-report.py`, `summary.py`,
`alt-report.py`, `fkreport.py` and `finalreportctrl.py` in that directory.

## P11 UUID collections

At `9f82e6e72ab`, a diagnostic replay of all 12 P11 jobs on CPU 6
recorded a collection in the measurement window for **bounded sample 22**
for both ordered and shuffled UUID. No other window contained a collection. All
866 other CPU pairs met 3×. This reproduces the position of the shuffled
miss in the [last qualification](BENCHMARKING.md#suite-v1-after-shared-clean-reads).
The original records have no GC counters.

The launcher set `sb-ext:gc-logfile` to a file on the RAM disk. With
the usual 12,000 rows, 31 samples and allocation sampling off, the driver
read the log size around each Lisp measurement, including resource reads
and JSON output outside the SQL timer. Both changed
byte ranges contained GC start and end records. Logging itself adds work
to collections, so keep these timings separate from Suite v1.

In fresh servers, measure byte and GC CPU counters around setup and then
around 31 executions of each warmed query separately. The empty counter
pair cost about 131 kB. Figures below include that overhead once per cell.

| UUID input | Setup bytes | Bounded bytes | Join bytes | Bounded GC CPU |
|---|---:|---:|---:|---:|
| Ordered | 14,053,040 | 2,733,312 | 2,002,192 | 3.379 ms |
| Shuffled | 13,958,560 | 2,730,352 | 1,933,840 | 2.590 ms |

Setup includes 24 batches of 500 literal rows, ANALYZE and view creation.
In separate shuffled setup allocation profiles, `parse-simple-message`
and `analyze-insert-values-rows` appeared on the stack in 180 and 146
of 486 UUID samples, 131 and 105 of 346 int8 samples, 131 and 93 of
333 int4 samples and 205 and 117 of 569 varchar(127) samples. Shuffled
varchar setup used 18,286,496 bytes and already collected during setup.
Track total allocation and GC across setup and reads so that moving a
collection across a timing boundary cannot by itself count as a win.

Archive `../pg-ha-artifacts/pg-after-check.3RyjkI` contains the drivers,
raw logs, offsets and allocation profiles. Run `python3 summary.py` there
to check all 868 observations against the logs.

## P11 sequential page readers

At `64ca12c7fb3`, constructing readers accounted for 42% and 41% of
allocation samples in the ordered varchar bounded sort and join. Like
[heap_prepare_pagescan](../backend/access/heap/heapam.c), the
[sequential scan](backend/executor/exec_scan_iterator.lisp) can keep its scan
state and refresh the current page. Each move resets visibility proofs,
line positions, the predicate and wire projection. The scan-wide terminal
transaction cache survives. The reader releases its reference to the
page before the scan releases the pin.

On CPU 8, alternate the old and revised functions within each fixture’s backend for
eight pairs of 12 queries per phase after one warm pair. Include GC.
Across all 224 pairs the median allocation change was −7.40%. The
−1.08% CPU change overall is too small to interpret. The 64 bounded
sort pairs all allocated less (median −21.17%, varchar −42.57% to
−42.98%). CPU fell in 51/64 (median −4.45%) and elapsed time fell
3.76%. Join allocation fell 7.40%. GC CPU rose from 8.06 to 21.96 ms
across the shared backend comparisons, all revised pauses in sorts.

Separate fresh servers on CPU 6 used all 12 P11 jobs with 31 samples.
Counter queries change allocation and collection timing. Keep the
uninstrumented result separate.

| Run | CPU pairs ≤3× | ≤2× | Whole phases ≤3× | Medians ≤2× | GC CPU |
|---|---:|---:|---:|---:|---:|
| Parent with counters | 855/868 | 666 | 19/28 | 24/28 | 9.25 ms |
| Revised with counters | 859/868 | 682 | 21/28 | 24/28 | 13.89 ms |
| Revised without counters | 850/868 | 794 | 19/28 | 28/28 | unavailable |

All RSS growth pairs met 2×. Without counters, median ready, maximum
peak and maximum growth were 160,312 / 164,400 / 4,028 KiB for Lisp
and 14,324 / 25,896 / 11,564 KiB for C. Sixteen misses were primary
counts. Ordered int8 join and shuffled int8 bounded each missed once
with RSS rising over 1 MiB. Only three of nine revised misses with
counters coincided with measured GC. These runs do not establish a
reduction in GC pauses.

The 15 P05 join controls passed 44/45 CPU pairs at 3× and all RSS pairs
at 2×. One int4 projection reached 3.54×. In 16 alternating comparisons
of 24 executions around a shared C sample both versions passed 16/16
with median CPU ratios 2.44× and 2.40×. Local archive
`pg-view-budget.dZQaS6` holds the profiles, results and audit scripts.
These supplemental runs leave Suite v1 unchanged.

## P11 planning through derived tables and set operations

The nested varchar allocation profile in the preceding scan investigation
attributed 37.2% of samples to PLAN-PREPARED-SELECT, including 16.1% to
rebasing child plan trees. Ordinary portals already omitted the root's
logical plan. Their derived tables still built logical trees, alternatives
and node metadata, then copied logical trees into the parent.

Following the separation of path selection and plan creation in C
`standard_planner` and relation numbering in `set_plan_references`,
propagate the portal's request for just the selected physical tree into
FROM children and set-operation arms. Keep physical relation offsets,
registration and access-path reconciliation. Plan inspection, row
instrumentation and estimates retain full trees. CTE producers and
expression subplans still use their own planning contexts.

Two builds alternated first position on CPU 6 against `eab44e77cf8`.
Each P11 primary type ran eight blocks of 32 queries per phase.
Three independent UNION ALL controls from `limit-numeric.py` and
`scalar-functions-from.py` ran eight blocks of 128 queries each.
Changes are medians of paired block differences relative to the parent.

| Workload | Lower allocation | Allocation | Lower CPU | CPU |
|---|---:|---:|---:|---:|
| Direct count | 16/32 | +0.03% | 14/32 | +1.71% |
| Single view | 30/32 | −6.14% | 13/32 | +0.81% |
| Nested view | 32/32 | −12.57% | 13/32 | +1.84% |
| Set operations | 24/24 | −17.87% | 17/24 | −4.08% |

Across count blocks GC CPU totaled 8.77 vs 7.91 ms. Set operations
used 8.90 vs 9.12 ms. In an interleaved comparison of all 12 P11 jobs
the candidate won 475/868 CPU pairs, with median change −2.63% and
total CPU 979 vs 970 ms. Int8 direct rose 8.38% while view and nested
fell 5.29% and 4.58%. These measurements support lower planning
allocation. Count CPU changes varied between experiments.

Separate supplemental C runs used 31 samples per phase. Both passed
28/28 CPU medians and 868/868 ready-relative RSS pairs at 2×.
Individual CPU passes went from 845 to 859 at 3× and 769 to 826 at 2×.
Peak RSS / maximum growth in KiB was 25,764 / 11,312 for C in both
runs and 164,488 / 4,752 then 164,052 / 4,956 for Lisp. Absolute int8
direct CPU medians varied from 1.09 to 0.43 ms across these runs, so
use interleaved measurements for attribution. Suite v1 is unchanged.

The differential check covered UNION, INTERSECT and EXCEPT with and
without ALL, both directly and under a count. EXPLAIN and EXPLAIN
ANALYZE each showed two index scans for the indexed UNION ALL.
SQL PREPARE returned 42601 on Lisp. A named wire statement returned
17 and 25, then just 17 after replacing the view, matching PostgreSQL.
Scripts, logs and samples are in `../pg-ha-artifacts/pg-plan-rebase.UGI0UF`.

## P11 fixed columns after inline text

On `12cdc726cfc` the ordered varchar(127) bounded sort spent 42.7% of
CPU samples inside DEFORM-HEAP-TUPLE. The trailing integer bucket
prevented the scan from using its existing inline text reader. The nested
count and ordered join spent 37.7% and 25.4% respectively inside the
octet comparison instead. In 60-query blocks these three workloads
allocated about 186, 60 and 105 kB per query respectively.

The sequential reader now accepts one plain text, varchar or bytea
field followed by fixed-width fields. As in PostgreSQL's `nocachegetattr`
in `access/common/heaptuple.c`, advance past the variable datum before
aligning subsequent attributes relative to the tuple. Check the actual
variable column against projection demand. Keep ordinary decoding for
NULLs, old layouts, compressed or external values, and index probes
that can borrow the matching outer text key.

On CPU 6 two servers alternated first position for eight blocks of ten
bounded queries per layout. Each table used 12,000 rows and LIMIT 128.
Median paired CPU changes follow. Negative values mean lower CPU.

| Payload | Ordered | Shuffled |
|---|---:|---:|
| 127 ASCII characters | −25.05% | −5.24% |
| 32 ASCII characters | −27.96% | −5.67% |
| 250 ASCII characters | −24.85% | −3.03% |
| 127 characters with multibyte padding | −13.15% | −14.50% |
| 8 ASCII characters | −17.33% | −6.46% |

CPU improved in 38/40 ordered and 31/40 shuffled blocks. Across all
80 blocks median CPU fell 13.75%, allocation changed by +0.01% and GC
CPU totaled 9.85 vs 9.50 ms. In a separate interleaved comparison
of all 12 P11 jobs, ordered and shuffled bounded varchar CPU fell
27.61% and 7.08%. Total CPU across 868 pairs fell from 1,007 to
950 ms. Individual controls moved both ways, including +8.06% for the
varchar view count and +5.83% for the nested count. Both use the
separate count path.

Reversing startup order and alternating eight blocks of 32 queries
per primary phase gave +1.06% for varchar view and −0.12% for nested.
Across all 96 count blocks the median was +2.11%. The candidate was
slower in all 24 int8 blocks (+5.35 to +7.46% by phase). Keep int8
as a control. Call tracing on int8 and varchar showed all six primary
counts using REDUCE-SCALAR-HEAP without entering the changed reader
or demand checks. Only the varchar bounded sort built a suffix reader.
The cause of the int8 difference remains unresolved.

Separate supplemental C comparisons used fresh servers per job, 31
samples and no probes. Ordered bounded varchar fell from 1.906× to
1.354× and shuffled from 1.241× to 1.228× C CPU. Both revisions passed
28/28 CPU medians and 868/868 ready-relative RSS pairs at 2×. Individual
CPU passes declined from 862 to 859 at 3× and 827 to 795 at 2×.
Absolute peak / maximum growth in KiB was 25,508 / 11,256 for C and
164,332 / 4,700 for Lisp on the parent run, then 25,828 / 11,312 for C
and 164,224 / 4,956 for Lisp. Suite v1 was unchanged.

Profiles, comparison scripts, raw samples and test logs are in
`../pg-ha-artifacts/pg-view-scan.abq0LH`.

## P09 decimal input during heap rewrites

The [C integer reader](../backend/utils/adt/numutils.c) tries signed
decimal digits before general syntax. For a direct cast of the column
being rewritten, the private scan now tries the existing Bind decimal
reader over the bounded plain text span. This avoids constructing an
intermediate string. The normal assignment still handles overflow,
other syntax, missing values and TOAST. In particular a failed probe
does not raise a cast error before the rest of the tuple is decoded.

Compare against `30f1c1cc82d` using the 36,000-row storage workloads.
Alternate build order over six fresh pairs per case on CPU 6. Each arm
has a separate C server. Include commit and verify totals, index choice
and lookup. The table shows medians and the paired change in Lisp CPU.

| Rewrite | CPU ms before → after | Paired CPU | CPU / C before → after | Worst new CPU / C |
|---|---:|---:|---:|---:|
| Ordered int4 → int8 | 19.07 → 19.08 | +0.60% | 1.328 → 1.337 | 2.354 |
| Shuffled int4 → int8 | 22.97 → 23.23 | +2.79% | 1.562 → 1.572 | 1.660 |
| Text → int4 | 37.86 → 23.55 | −37.58% | 2.110 → 1.549 | 1.599 |

Both builds passed all 18 pairs at 3× CPU and 2× RSS growth. CPU
pairs at 2× rose from 14 to 17. One ordered ALTER used 37.01 ms.
Peak RSS maxima in KiB for Lisp / C went from 172,552 / 30,644 to
165,260 / 30,604. Maximum growth went from 12,980 / 15,944 to
5,028 / 15,980. Median ordered growth increased from 1,450 to 2,834 KiB.

The fresh timing gain includes effects outside decimal parsing. In
four separate allocation samples, both text builds collected every
time. Median ALTER allocation fell from 11.02 to 9.86 MB. Paired
CPU fell 15.2%, or 11.9% in a separate run with a full collection
before timing. The ordinary timing runs did not measure GC.

Alternate eight batches per build on CPU 8. Each batch averages eight
ALTERs with transaction control outside the timer. Verify a final
committed ALTER. Text won 8/8 within one server (−7.8% CPU, −17.4%
allocation) and 8/8 across separate builds (−6.1%, −17.6%).
The within-server comparison switches the rewrite callback and keeps
the new heap decoder in both arms. The separate builds include the
decoder change. Their ordered and shuffled controls changed −0.25%
and +5.32% CPU, respectively, with allocation within 0.1%.

The integer controls warrant attention. Four fresh instrumented ALTERs
showed +26.1% ordered and +15.5% shuffled CPU. With a full collection
before timing, the differences were −2.6% and +6.5%. Including setup
in four fresh runs cost +7.9% ordered, +4.4% shuffled and +3.6% text.
Across eight alternating setup and ALTER pairs on long-lived servers,
the totals changed +2.1%, +3.5% and −5.0%. The shuffled slowdown
recurred despite the integer conversion never using the byte reader.

All 45 P05.join control pairs passed 3× CPU and 2× RSS growth, with
32 at 2× CPU. The four P02 diagnostics and P05 wide and single passed
manifest validation. Crash recovery verified all three committed
rewrites, including index selection. See `campaign.sh`, `production.py`,
`corrected.py` and `pairedwhole.py` in
`../pg-ha-artifacts/pg-rewrite-text.mX5nlt`.

## P09 private replacement pages

On `43567c75b26`, the [rewrite trace](#p09-after-local-reader-admission)
again showed collections after the executor returned for shuffled
integer and text keys. Copying 36,000 rows allocated 4.19–5.03 MB.
The executor flushed after 256 tuples or at least 64 KiB, so a
partially filled page could be published, read back and published
again. PostgreSQL's [ATRewriteTable](../backend/commands/tablecmds.c)
keeps bulk insertion state across rows.

The [heap writer](backend/access/heap/heap_insert.lisp) now owns a
replacement page until the next tuple needs another page. Each tuple
is copied before the caller reuses its buffer. On overflow, search
the free space map if an earlier page might fit this row. Only the
new slots enter savepoint undo. Publication still covers both heap
and visibility map. The same trace measured 2.34–3.19 MB for copying.

The first prototype always extended the heap on overflow. Widening
an integer key to bigint on 80 alternating 1,920 and 6,168 byte
PLAIN payloads took 80 pages versus 50 before. The revised writer
matched the parent at 50 pages, at 107 for 1,000 mixed-width rows
and at 23 for 700 rows including external text. Each check read back
every key and payload. The page test also checks the slot numbers,
tuple identifiers and savepoint records after returning to block zero.

Alternate candidate, parent, parent, candidate four times on CPU 8
in one process per case. Each batch averages eight timed ALTERs,
with BEGIN and ROLLBACK outside the timer. Verify a final committed
rewrite. Across 24 comparisons the writer won 24, with paired CPU
down 10.74% and allocation down 20.63%, including GC.

| Rewrite | Median batch CPU ms per ALTER, before → after | Paired CPU | Paired allocation |
|---|---:|---:|---:|
| Ordered int4 → int8 | 19.43 → 17.49 | −11.10% | −20.52% |
| Shuffled int4 → int8 | 23.61 → 21.20 | −7.16% | −20.60% |
| Text → int4 | 26.32 → 23.80 | −9.29% | −22.08% |

For the [fresh-server comparison](#p09-after-local-reader-admission),
alternate build order for six rounds on CPU 6, with a separate C
reference for each arm. Include commit. All 18 comparisons improved
(median −7.98% CPU and −8.08% elapsed). Both builds passed 18/18
at 3× CPU and 2× RSS growth. CPU pairs at 2× rose from 6 to 12.

| Rewrite | Median CPU ms before → after | Paired CPU | Median CPU / C before → after | Worst new CPU / C |
|---|---:|---:|---:|---:|
| Ordered int4 → int8 | 21.24 → 19.56 | −7.98% | 1.484 → 1.325 | 1.363 |
| Shuffled int4 → int8 | 34.23 → 24.17 | −29.18% | 2.324 → 1.608 | 1.637 |
| Text → int4 | 34.48 → 32.40 | −5.16% | 2.237 → 2.100 | 2.209 |

Maximum absolute Lisp / C RSS in KiB was 176,520 / 30,432 before
and 172,488 / 30,680 after. Maximum growth was 16,876 / 15,916
and 12,844 / 16,052. Median text growth increased from 11,536
to 12,206 KiB. Four more instrumented rounds per case showed
13.05% lower median paired ALTER allocation. Shuffled ALTER incurred
GC in four parent runs and zero candidate runs. Text still collected
in all four on both builds. A separate single candidate stage trace
also caught GC on shuffled keys, so collection can still overlap ALTER.

With CREATE and population included, 11/12 CPU comparisons improved
(median −2.42% CPU, −4.01% elapsed, −3.51% allocation). Text alone
changed −0.40% CPU. Maximum Lisp RSS went from 177,844 to 173,200 KiB
and growth from 17,816 to 13,552 KiB. Collecting immediately before
ALTER in a separate diagnostic left no GC inside the timer and
showed 9.54% lower CPU across 12 pairs. This changes memory residency
and excludes the collection itself.

All three cases passed immediate restart after checkpoint and ALTER,
including type, aggregate, plan and lookup checks. The combined runs
checked every ordered key and payload. The local archive
`../pg-ha-artifacts/pg-rewrite-stage.v3f6yE/checked` contains the
final drivers, results and logs. These are supplemental comparisons.

## P09 heap batch append

On `d6533e6c5b1`, PAGE-ADD-ITEM accounted for 10–14% of inclusive
CPU samples in repeated 36,000-row rewrites. As in C heap_multi_insert,
the executor already grouped tuples by page. On private pages with
no unused line pointers the heap now appends the whole contiguous
prefix, storing page boundaries once. Ordinary page insertion handles
slot reuse and compaction. Both paths use the same CTID writer, undo
accounting, WAL publication and visibility map updates.

The supplemental comparison pinned storage-performance.py to CPU 6.
Each arm used three fresh C/Lisp pairs per case, including commit, with
allocation and GC capture. Each checked counts, sums, index plan and
lookup. For the live A/B, switch just heapam-insert-formed-tuples in
one server per case. Alternate implementations for eight pairs of four
BEGIN, ALTER and ROLLBACK cycles after warmup, then verify a committed
rewrite. A/B retains the shared page helpers in both arms.

| Rewrite | Fresh median CPU / C, parent → new | Fresh Lisp CPU ms | A/B CPU change | Faster batches |
|---|---:|---:|---:|---:|
| Ordered int4 → int8 | 1.676 → 1.563 | 22.77 → 23.16 | −15.0% | 7/8 |
| Shuffled int4 → int8 | 1.822 → 1.595 | 25.90 → 25.59 | −8.7% | 8/8 |
| Text → int4 | 2.212 → 1.995 | 32.49 → 31.35 | −9.7% | 5/8 |

Fresh CPU passed 9/9 at 3× on both builds and improved from 6/9 to
8/9 at 2×. The largest ratio was 2.002×. C timings also moved, and
fresh paired Lisp CPU fell only 1.0% on median. The live A/B showed
the more consistent gain, with substantial time variation on text.
Median paired allocation changed by less than 0.1% per case. Median
GC CPU during the fresh text rewrite rose from 3.13 to 3.50 ms.
Neither integer case had GC at the median. RSS growth passed 9/9
at 2× on both builds, with absolute Lisp/C peaks of 171,080/30,628
and 171,236/30,440 KiB.

The shared-server P10 control reused the preceding commit's archived
comparison. CPU fell within 3× on 191/198 pairs, down from 193. At
2× it passed 151, up from 130. Phase medians improved from 65/66 to
66/66 within 3×. Median paired INSERT CPU rose 0.69% and allocation
was flat. The worst individual CPU ratio was 17.60×. RSS growth passed
198/198 at 2× and absolute Lisp/C peaks moved from 165,012/27,964 to
165,136/28,040 KiB.

In the live comparison of the same 22 plain INSERT statements on
fresh tables, the batch path used less CPU in 99/132 pairs and on
20/22 case medians. Median paired CPU fell 3.65%. Reusing the table
after rollback gave a 1.44% reduction. Physical scan order changed
in both implementations as slots became reusable, so the reused
table check compared all rows with multiplicity. Fresh tables also
matched in scan order. The new property test compares the complete
page image and unconsumed list with single inserts.

Archive `../pg-ha-artifacts/pg-rewrite-path.q2KYPW` includes the
fresh rewrite logs, `final-ab.log`, `fk-before.log`, `fk-after.log`,
`fresh.log` and `order.log`. Use `validated/` for the final strict
build and tests after correcting the indexed VACUUM caller. The
transactional catalog, VACUUM, physical replay and spill recovery
checks passed. This work leaves Suite v1 unchanged.

## P09 after local reader admission

The [qualification](BENCHMARKING.md#suite-v1-after-local-reader-admission)
showed opposite movements for ordered and shuffled ALTER TYPE. Repeat the
[paired check](#p09-rewrite-timing-and-collection) on CPU 6 with
`0d5a4e44347` and `becb504dacd`. Alternate revision order across six rounds
per case, each with a fresh server and C reference, 36,000 rows and one
timed ALTER including commit. Both builds passed their own portal snapshot
tests before restoring the frozen Python harness for measurement.

| Rewrite | Median Lisp CPU ms old → new | Median paired change | New CPU / C median, max | New max RSS growth / C |
|---|---:|---:|---:|---:|
| Ordered int4 → int8 | 28.82 → 21.51 | −26.66% | 1.526×, 1.840× | 0.21× |
| Shuffled int4 → int8 | 24.39 → 32.89 | +35.15% | 2.347×, 2.435× | 1.09× |
| Text → int4 | 26.20 → 34.31 | +31.86% | 2.282×, 2.371× | 0.74× |

All six pairs per case moved in the indicated direction. Both revisions
passed 18/18 CPU pairs at 3× and 18/18 growth pairs at 2×. CPU passes
at 2× fell from 12 to 6. Absolute Lisp/C peaks were 171,024/30,656 KiB
before and 176,976/30,592 KiB after.

Four separate instrumented pairs per case showed median GC CPU moving
from 6.36 ms to zero for ordered keys, zero to 7.69 ms for shuffled keys
and zero to 5.91 ms for text. Median ALTER allocation changed by less
than 0.1 MB in each case. In one stage trace per build and case the new
shuffled and text runs accumulated GC CPU after the rewrite executor
returned, outside heap copying and index construction. The trace ends
after the timed call and cannot identify the precise triggering allocation.

As a diagnostic, collect the full heap immediately before ALTER in four
more pairs per case. Neither revision collected during ALTER. Median
paired CPU changed +0.17%, −5.83% and +1.88% respectively. The control
changes memory residency and excludes collection cost from the timer.

Including CREATE, INSERT, ANALYZE and ALTER, the newer build used less
CPU in 12/12 pairs. Median paired changes were −14.24%, −6.86% and
−6.95%. Median allocation fell by 13.7–13.8 MB per case. Median peak
growth rose from 10,304 to 17,674 KiB for shuffled and 6,842 to 11,716
KiB for text. Every run checked count, sums, index plan and point lookup.
The combined runs also verified all ordered key and payload pairs.

Keep the setup improvements and track both timing boundaries. Production
collection policy and Suite v1 are unchanged. The local archive
`../pg-ha-artifacts/pg-rewrite-admission.DPZ2VR` contains raw results,
stage traces and verification scripts.

## P09 rewrite timing and collection

The [December 20 qualification](BENCHMARKING.md#december-20-2026-suite-v1-qualification)
showed a 15.6% increase in shuffled rewrite CPU since December 19.
To check it, alternate `0c67efd907a` and `28fe5b5dd14` on CPU 6 in
six fresh pairs per case, reversing revision order each round. Each
revision used the December 19 Python harness, 36,000 rows, one sample
per invocation and its own C comparison. The timer includes commit.
Every invocation checks sums, row count, index plan and point lookup.

| Rewrite | Lisp CPU ms old → new | Median paired change | New CPU / C median, max | New max RSS growth / C |
|---|---:|---:|---:|---:|
| Ordered int4 → int8 | 25.73 → 23.01 | −9.90% | 1.643×, 1.829× | 0.31× |
| Shuffled int4 → int8 | 26.23 → 29.00 | +9.70% | 1.978×, 2.098× | 0.72× |
| Text → int4 | 27.37 → 29.27 | +7.14% | 2.000×, 2.111× | 0.42× |

All six pairs per case moved in the indicated direction. Both revisions
passed 18/18 CPU pairs at 3× and 18/18 growth pairs at 2×. CPU passes
at 2× fell from 17 to 13. Absolute Lisp/C peaks were 166,876/30,688 KiB
before and 170,916/30,848 KiB after.

Four separate allocation pairs per case showed slightly lower bytes
allocated during ALTER on the newer revision. Median GC CPU moved from
2.23 ms to zero on ordered integers, zero to 2.92 ms on shuffled keys
and zero to 1.90 ms on text. A stage trace placed the shuffled collection
during key extraction for the index rebuild and the text collection
during heap copying. The shuffled sort itself recorded no GC.

As a diagnostic, collect the full heap immediately before timing ALTER.
In four such pairs per case, neither revision collected during ALTER.
Median paired CPU changed +0.01%, +0.18% and −0.61% respectively.
This control changes the initial heap state and increases peak RSS.
It explains why setup needs separate measurement. Production collection
policy and Suite v1 are unchanged.

Finally, time CREATE, all INSERTs, ANALYZE and ALTER together on Lisp.
All 12 pairs used less CPU on the new revision. The ordered, shuffled
and text cases saved 14.11%, 5.88% and 11.53% on median respectively.
Median allocation dropped from 93.65 to 79.25 MB, 101.45 to 89.29 MB
and 111.27 to 92.84 MB. The shuffled median peak growth increased
from 6,744 to 10,588 KiB. Each arm also verified all 36,000 ordered
key and payload pairs outside the timer. These results support keeping
the setup improvements while tracking the two slower ALTER timings.
Scripts, traces and raw observations are in the local archive
`../pg-ha-artifacts/pg-rewrite-ab.PYBNMV`.

## Bounded sorts on improving input

For ORDER BY with a bound, the executor keeps the best rows in the
existing vector. While each admitted row beats the previous best, it
replaces the worst in constant time and advances the first retained slot.
The first admitted row that breaks this order restores the vector to
worst-first order once. That gives the ordinary max-heap used for the
rest of the scan, following the bounded sort in PostgreSQL's `tuplesort.c`.
Sequence numbers preserve input order among ties.

On the ordered P11 inputs, heap replacement accounted for 26–35% of CPU
samples including callees. The table compares the previous collector
from `2e8a48c3636` with the new one on CPU 6 in the same server per case.
Each median covers eight batches of 24 bounded queries, with GC included,
in four ABBA rounds. All 32 ordered batches improved. Median allocation
changed by less than 1% in every case.

| Key | Ordered CPU ms A → B | Shuffled CPU ms A → B |
|---|---|---|
| int4 | 2.634 → 1.887 | 1.567 → 1.574 |
| int8 | 2.690 → 1.932 | 1.614 → 1.629 |
| UUID | 3.831 → 2.421 | 1.052 → 1.030 |
| varchar(127) | 6.288 → 4.400 | 1.307 → 1.308 |

The local archive `../pg-ha-artifacts/pg-bounded-sort.Y7mwHg` contains
the profiles, patches, scripts and raw logs. The eight P11 holdout cases
in `hapair.log` use the frozen arguments and include their join controls.
All 496 pairs met 3× CPU and 444 met 2×. Every ordered bounded pair met
2×. Shuffled int4 and int8 bounded medians were 2.04× and 2.22×.

RSS growth met 2× in 434/496 pairs. The first ordered int4 server started
during recompilation and recorded a high-water mark of 298,296 KiB against
193,952 KiB ready, giving 16.79× growth for both phases. Remaining Lisp
peaks were at most 161,644 KiB. C peaked at 25,836 KiB across all cases.
A separate ordered int4 check with the compiled cache ready
(`hacached.log`) peaked at 159,868 / 20,664 KiB Lisp / C, with all 62
growth ratios at 0.24×. CPU met 3× in 61/62 pairs with one 3.57× join.
These diagnostics leave the full Suite v1 score unchanged.

## Reusing heap tuple headers and layouts

The P09 profiles from the page field trials below attributed 16–18% of
CPU samples to tuple formation including callees. ALTER TYPE and generated
INSERT SELECT now prepare a zeroed tuple with its transaction header and
fixed offsets once per statement. Rows with NULLs or variable-width columns
still compute their own layout. Both paths write attributes and bitmap bits
in the same pass, following PostgreSQL's `heap_fill_tuple`.

The local archive `../pg-ha-artifacts/pg-tuple-batch.8g9ySy` contains
the previous functions from `87fd28793ca`, scripts and logs. On CPU 6,
`gytrial.log` and `gyhold.log` use the same BAAB method and controls as
the page field trials. Each measurement averages eight statements with
GC included and rollback outside the timer. The table shows medians per
statement. Allocation changed little.

| Workload | CPU ms A → B | Faster batches | Allocated MB A → B | CPU vs C median / max | Max RSS growth vs C | Peak KiB Lisp / C |
|---|---|---|---|---|---|---|
| Integer to bigint | 21.23 → 19.73 | 8/8 | 9.06 → 9.05 | 1.796 / 1.841 | 0.45 | 165,608 / 30,268 |
| Text to integer | 26.57 → 25.09 | 8/8 | 8.37 → 8.38 | 1.864 / 1.874 | 0.31 | 163,348 / 30,704 |
| Shuffled integer to bigint | 24.15 → 22.98 | 7/8 | 9.05 → 9.05 | 1.803 / 1.840 | 0.52 | 166,688 / 30,388 |
| Plain insert | 0.98 → 0.85 | 6/8 | 0.58 → 0.57 | — | — | — |
| Indexed insert | 19.67 → 18.10 | 8/8 | 23.46 → 23.45 | — | — | — |

Fresh-server comparisons including commit in `gypair.log` passed all
nine P09 pairs at 2× CPU and RSS growth. After a checkpoint before
each rewrite and an immediate stop after commit, all three cases
recovered with the expected type, values and index scan. These targeted
results leave the frozen Suite v1 score unchanged.

## Writing 16-bit page fields

CPU profiles of the three P09 rewrites attributed 12–14% of samples
to `page-add-item` including callees. PostgreSQL's `PageAddItemExtended`
writes page boundaries directly. Specialize the existing two byte stores
for simple octet vectors, also used in tuple headers and index entries.
Keep the same low bits and return value for large and negative integers.

The local archive `../pg-ha-artifacts/pg-rewrite-profile.TIZJYC` holds
the profiles, scripts and logs. On CPU 6 alternate the setter from
`ea7ce429c4b` (A) and the candidate (B) on one warmed server per case.
Single statements in `gxtrial.log` showed mixed results with GC included.
In `gxbatch.log` and `gxcontrol.log`, repeat BAAB four times, averaging
eight timed statements per batch with rollback outside each timer.
Report medians per statement including GC. The two INSERT SELECT controls
use the same fixtures as the assignment trials below.

| Workload | CPU ms A → B | Faster batches | Allocated MB A → B | CPU vs C median / max | Max RSS growth vs C | Peak KiB Lisp / C |
|---|---|---|---|---|---|---|
| Integer to bigint | 22.19 → 20.83 | 8/8 | 9.06 → 9.06 | 1.900 / 1.945 | 0.43 | 165,296 / 30,252 |
| Text to integer | 28.33 → 26.79 | 8/8 | 8.38 → 8.39 | 2.021 / 2.097 | 0.30 | 163,496 / 30,664 |
| Shuffled integer to bigint | 25.33 → 24.00 | 8/8 | 9.05 → 9.07 | 1.953 / 1.973 | 0.49 | 166,396 / 30,444 |
| Plain insert | 1.00 → 0.97 | 7/8 | 0.58 → 0.59 | — | — | — |
| Indexed insert | 20.69 → 19.98 | 7/8 | 23.45 → 23.46 | — | — | — |

Separate fresh-server comparisons including commit in `gxpair.log`
passed all nine CPU pairs at 3× and seven at 2×. The one text pair
within 2× included a 28.17 ms C sample versus 14.56 and 15.14 ms
in the other two. All nine RSS growth ratios were below 0.5×.
All three rewrites passed crash recovery, value and index plan checks.
These diagnostics leave the frozen Suite v1 score unchanged.

## Binding repeated row assignments

Prepare column positions and assignment metadata before processing
successive rows, as ATRewriteTable prepares expression states once.
For a direct cast from a signed integer or string column to the destination
integer type, assignment already performs the required conversion. Keep
separate conversions when the intermediate width differs or the explicit
cast applies a length limit.

On CPU 6, alternate the functions from `2f037e04df4` and the candidate in
ABBA order four times per workload. Time the statement inside a transaction
and roll back outside the timer. The local archive
`../pg-ha-artifacts/pg-assignment.X9k55D` contains the rewrite A/B in
`gmfold.log` and two generated INSERT SELECT controls in `gmfoldhold.log`.
The controls use 1,200 rows from hash-join.py and 16,000 indexed rows
from autovacuum-freeze.py. Allocation includes measurement overhead.

| Workload | Median CPU ms before / after | Allocated MB before / after | CPU vs C median / max | Max RSS growth vs C | Peak KiB Lisp / C |
|---|---|---|---|---|---|
| Integer to bigint | 23.78 / 22.46 | 9.06 / 9.04 | 1.996 / 2.019 | 0.45 | 165,432 / 30,000 |
| Text to integer | 29.83 / 26.89 | 8.36 / 8.36 | 2.093 / 2.497 | 0.31 | 163,688 / 30,340 |
| Shuffled integer to bigint | 26.94 / 24.89 | 9.04 / 9.07 | 2.033 / 2.058 | 0.49 | 166,556 / 30,636 |
| Plain insert | 1.02 / 0.99 | 0.60 / 0.60 | — | — | — |
| Indexed insert | 21.47 / 19.52 | 23.43 / 23.48 | — | — | — |

GC contributed to the text and indexed differences. Subtracting separately
sampled GC CPU per observation reduced the estimated improvements there
to 6.5% and 4.7%. All five medians improved with either calculation.
The earlier binder without cast folding increased shuffled median CPU
by 2% in `gmtrial.log`. Separate fresh-server comparisons including commit
(`gmpaired.log`) passed all nine P09 pairs at 3× CPU and 2× RSS growth.
Three CPU pairs met 2×. These checks leave Suite v1 unchanged.

## Page insertion during ALTER TYPE

Compute the slot and fit from the current page boundaries, refreshing
both boundaries after compaction. Like PageAddItemExtended, keep the
aligned item offset available when updating the page. Return that offset
to the heap so it can write the tuple's CTID directly. B-tree callers
still receive the line pointer number.

The local archive `../pg-ha-artifacts/pg-rewrite.QWe81w` holds
`glfinal.log`. On CPU 6, alternate the insertion functions from
`a20febea532` and the candidate in ABBA order four times per case.
Time ALTER on 36,000 rows inside a transaction, roll back outside the
timer and verify a committed rewrite afterward. Allocation includes
the measurement calls. Separately, `glpaired.log` records three fresh
server pairs per frozen storage case with commit included.

| Rewrite | A/B median CPU ms | Allocated MB before / after | CPU vs C median / max | Max RSS growth vs C | Peak KiB Lisp / C |
|---|---|---|---|---|---|
| Integer to bigint | 26.37 / 24.08 | 9.05 / 9.02 | 2.23 / 2.24 | 0.43 | 165,240 / 30,176 |
| Text to integer | 32.14 / 29.07 | 8.36 / 8.35 | 2.24 / 2.24 | 0.31 | 163,648 / 30,588 |
| Shuffled integer to bigint | 29.57 / 27.12 | 9.07 / 9.05 | 2.21 / 2.31 | 0.48 | 166,068 / 30,828 |

CPU fell 8–10% with little allocation change. All nine rewrite pairs
met 3× CPU and 2× RSS growth. All 15 P07 catalog pairs met 2× for
both metrics. Catalog peak RSS reached 162,116 KiB Lisp and 26,116 KiB C.
After a checkpoint before each ALTER and an immediate shutdown after
commit, all three cases preserved the new type, row count, sums, index
plan and point result on restart (`glrestart.log`). These targeted checks
leave the full Suite v1 result unchanged.

## P06 paired planner diagnostics

Use the six P06 performance fixtures from [planner-statistics.py](t/planner-statistics.py)
with the same batches and one warmup batch per phase. Start three
fresh server pairs for each fixture, alternating engine order. The three
execution phases share a server within each sample. These measurements
supplement the frozen Suite v1 diagnostics.

```sh
taskset -c 6 python3 -B src/lisp/t/planner-reference.py \
  --postgres-bin "$PG_C_BINDIR" > planner.jsonl
python3 -B src/lisp/t/planner-reference.py --report planner.jsonl
```

At `c94546c0d28` all eight CPU medians and 23/24 CPU pairs passed 3×.
At 2×, CPU passed 18/24 and ready-relative RSS growth passed 24/24.
Absolute peaks reached 166,172 KiB Lisp and 28,616 KiB C. CPU ratios
are computed per pair. Allocation is the median per Lisp batch.

| Phase | Statements | CPU median / worst | Worst RSS growth | Allocated MB |
|---|---:|---:|---:|---:|
| Integer ANALYZE | 15 | 0.273× / 0.279× | 0.359× | 8.36 |
| Float ANALYZE | 15 | 0.233× / 0.245× | 0.374× | 10.17 |
| Numeric ANALYZE | 15 | 0.159× / 0.160× | 0.434× | 8.90 |
| Range EXPLAIN | 600 | 1.863× / 1.897× | 0.139× | 14.97 |
| Join EXPLAIN | 600 | 1.689× / 1.787× | 0.111× | 20.66 |
| Narrow range | 200 | 2.736× / 3.014× | 0.124× | 4.02 |
| Range with residual | 200 | 2.710× / 2.943× | 0.129× | 4.48 |
| Numeric join | 30 | 1.614× / 1.694× | 0.126× | 2.59 |

Only numeric ANALYZE recorded GC CPU, 3.02–3.08 ms. Both engines used
the range index for the narrow query and scanned for the broad one.
The larger planning join produced 979,200 rows. C chose a merge join
and estimated 979,200. Lisp chose a hash join and estimated 996,624.
Both used hash joins on the smaller execution fixture.

### ANALYZE sample size control

The default comparison uses different statistics budgets.
[PostgreSQL](../backend/commands/analyze.c) targets 300 times the
statistics target, normally 30,000 rows, and samples heap blocks.
[Lisp](backend/commands/analyze.lisp) counts visible tuples across the
heap and retains a reservoir of 300 rows. For a separate comparison
with a 300-row target on both sides, use `--sample-control` on both
commands above. This sets C's statistics target to 1. It also changes
the detail retained in C's statistics. Neither page sampling nor
histogram capacity is identical across engines.

On three additional pairs per type, median CPU reached 5.428× C for
integer, 5.239× for float and 5.655× for numeric. All nine CPU pairs
missed 3×. RSS growth passed all nine at 2×, peaking at 0.728×.
Absolute peaks reached 166,624 KiB Lisp and 24,416 KiB C. After
measurement, both engines returned 28,800 matching rows for the
high-frequency value.

The final CLI verification passed 24/24 default CPU pairs at 3× and
17/24 at 2×. All nine sample controls again missed 3× CPU, ranging
from 5.097× to 5.855×. All 33 RSS growth pairs met 2×. Absolute
peaks were 166,244/28,680 KiB Lisp/C for the default comparison and
165,996/24,228 KiB for the control. The original P06 diagnostic
commands reproduced the 118 reference records and all nine execution
node sequences from December 20.

Five instrumented Lisp batches per type placed 28.81–29.59 ms of
36.97–39.14 ms median table statistics CPU in the visibility scan
and reservoir selection. Building column statistics used 6.96–9.75 ms.
Raw results, scripts and stage traces are archived locally in
`../pg-ha-artifacts/pg-planner-reference.k7fQEw`.

### Shared visibility and reservoir selection

The heap layer now supplies the same page visibility check to ANALYZE
and executor scans. A page can reuse a visible insertion after checking
the tuple's invalid flag, raw insertion and deletion IDs, the active
transaction and the XID epoch reference. ANALYZE still counts all visible
tuples and their exact byte total. Like PostgreSQL's
[acquire_sample_rows](../backend/commands/analyze.c), it skips rejected
rows between reservoir replacements. Lisp uses Algorithm L to draw a
geometric skip from a changing probability threshold. It keeps an owned
copy of each selected tuple and reuses that storage on equal-width
replacements. The random sequence changes, so sampled estimates can move.

On CPU 6 alternate the sampling functions from `ec0821b2d68` with the
new functions on the same server in ABBA and BAAB order twice. Each
arm runs 15 ANALYZE statements on 36,000 rows and checks the 28,800-row
skew predicate outside timing. All 24 pairs used less CPU and allocated
less. Allocation includes measurement overhead.

| Input | CPU ms before → after | Paired CPU | Paired allocation | Paired wall |
|---|---:|---:|---:|---:|
| Integer | 45.76 → 22.08 | −52.53% | −11.12% | −48.95% |
| Float | 42.28 → 20.79 | −51.11% | −9.29% | −48.17% |
| Numeric | 45.30 → 24.73 | −46.36% | −6.17% | −44.80% |

With shared visibility alone, paired CPU fell 33–37%. The first skip
implementation increased allocation 44–54% through boxed arithmetic.
Declaring the draw bounds and double precision weight removed that cost.
Before buffer reuse, the default P06 run passed 22/24 CPU pairs and the
300-row control passed 5/9. The P04 holdout passed all 38 CPU medians,
112/114 CPU pairs and 114/114 RSS growth pairs. Full expression 90%
and concurrent distinct unique builds each missed once. P04 absolute
peaks were 172,244 KiB Lisp and 31,512 KiB C.

The final default check passed 24/24 CPU pairs at 3× and 17/24 at 2×.
All RSS growth pairs met 2×. Absolute peaks reached 166,608 KiB Lisp
and 28,540 KiB C. In the 300-row comparison, CPU passed 5/9 at 3×,
up from 0/9. Median / worst ratios were 2.972× / 3.019× for integer,
2.654× / 2.859× for float and 3.208× / 3.428× for numeric. Numeric
recorded 2.94–3.31 ms GC CPU per batch. All nine growth pairs met
2×, peaking at 0.694×. Absolute peaks reached 166,600/24,168 KiB.

The 118 P06 reference records and nine execution node sequences
matched the parent. All 45 P03 million-row checks passed. In a separate
seeded check of 3,000 reservoirs of size 300 drawn from 3,000 rows,
each tenth of the input contributed 89,514–90,741 of 900,000 total
selections. No sample contained duplicate positions. Scripts, results
and checks are in `../pg-ha-artifacts/pg-sample-scan.pD4MgV`.

### Reusing the ANALYZE row buffer

Like [std_fetch_func](../backend/commands/analyze.c), the sampler reads
only through the requested field. Each column gets one scratch vector.
The decoder clears its slots on each call and leaves previously returned
values intact. A selected external field still uses the table snapshot
and TOAST reader. This removes a heap tuple wrapper and demand list
from ordinary field reads.

On CPU 6 alternate the column statistics function from `4ee0eb2c42b`
and its replacement in the same 15-statement batches as above.
All 24 pairs allocated less and 21 used less CPU. The last two columns
give the fresh 300-row comparison against C, three pairs per type.

| Input | Paired CPU | Paired allocation | Paired wall | Median CPU / C | Worst CPU / C |
|---|---:|---:|---:|---:|---:|
| Integer | −8.21% | −45.11% | −8.72% | 2.720× | 2.839× |
| Float | −4.91% | −39.07% | −3.65% | 2.374× | 2.661× |
| Numeric | −8.52% | −37.68% | −3.97% | 2.393× | 2.439× |

All nine control pairs passed 3× CPU and 2× RSS growth. No timed
control recorded GC CPU. Absolute peaks reached 165,232 KiB Lisp and
24,244 KiB C. At default settings P06 passed 24/24 CPU pairs at 3×,
19/24 at 2× and 24/24 growth pairs at 2×. Absolute peaks reached
165,732 KiB Lisp and 28,540 KiB C.

On CPU 11 the existing skew fixture with wide text padding saved
16.81% CPU and 19.56% allocation. On the varchar join's left table,
CPU changed −1.65%, wall time +0.91% and allocation −49.93%.
All 16 holdout pairs allocated less. The 118 P06 reference records,
nine execution node sequences and all 45 P03 million-row results,
scan choices and candidate counts matched the parent. See the local
archive `../pg-ha-artifacts/pg-sample-decode.ktPovy` for raw evidence.
These diagnostics leave the frozen Suite v1 score unchanged.

### ANALYZE visibility loop

The [reservoir scan](backend/commands/analyze.lisp) can inline the
existing checked XID and infomask readers. On 64-bit SBCL, the exact
visible row count and tuple byte total fit fixnums even at the heap
block limit. The next selection ordinal stays unbounded because a
geometric skip can overshoot the table. Against `682c19a20aa`, compare
all five return values under identical random draws on newly loaded
tables, after DELETE and after VACUUM FREEZE. All 135 comparisons
matched, including the owned sample bytes and physical ordering.

On the candidate server alternate the parent sampler and compiled
candidate in both orders, eight pairs per input, 15 ANALYZE calls
per batch. Use CPU 9 for the three 36,000-row inputs and CPU 11
for the skew and varchar controls. Last column uses three fresh
server pairs per input on CPU 6 at the 300-row target.

| Input | CPU wins | Paired CPU | Allocation | Median CPU / C before → after |
|---|---:|---:|---:|---:|
| Integer | 6/8 | −10.32% | +0.38% | 2.598× → 2.293× |
| Float | 8/8 | −18.44% | −0.33% | 2.260× → 1.966× |
| Numeric | 6/8 | −14.90% | +0.32% | 2.477× → 2.145× |
| Wide skew | 5/8 | −3.14% | +0.04% | |
| Varchar join input | 5/8 | −2.61% | −0.60% | |

At the 300-row target, CPU passes rose from 8 to 9/9 at 3× and
zero to two at 2×. At default settings passes fell from 24 to 23/24
at both thresholds. One residual range execution took 3.186× C
with a 1.588× median. Default float ANALYZE rose from 18.30 to
24.31 ms while C rose from 169.61 to 260.41 ms. All 33 RSS growth
pairs met 2× on both builds. Maximum peak / growth in KiB was
166,368 / 6,248 → 166,528 / 6,480 for Lisp and 28,712 / 14,124 →
28,564 / 13,896 for C.

Strict compilation, 2,631 unit tests, 1,178 legacy checks and portal
snapshots passed. All 118 planner records and nine execution node
sequences matched. See `paired-ab.log`, `paired-extra.log`, `seed.log`
and `verify.py` in `../pg-ha-artifacts/pg-sample-loop.AK1W2u`.
The supplemental runs leave Suite v1 unchanged.

## Planner statistics and costing

The same harness accepts `--analyze-memory` and an optional
`--engine-root /path/to/baseline`. For batches of 15 ANALYZE calls
on 36,000 rows, allocation fell from 45.65 to 44.56 MB, median CPU
from 390 to 380 ms, and peak whole-server RSS from 148.7 to 143.6 MiB
relative to `153c1ed0f5d`.

Run the same harness with `--range-planning-memory` or
`--join-planning-memory` for batches of 600 EXPLAIN calls. Against
`153c1ed0f5d`, range allocation rose from 15.59 to 18.36 MB, peak
RSS from 114.2 to 116.8 MiB, and median CPU stayed at 90 ms. The
allocation profile was dominated by JSON rendering and plan
bookkeeping. Range interpolation counts full buckets as integers
and only computes a fraction for the bin containing the constant.
Typed join allocation rose from 26.09 to 26.41 MB, peak RSS from
124.3 to 124.7 MiB, and median CPU from 100 to 110 ms.

Standalone scan selection and EXPLAIN now charge filter CPU per input
row using the same function. EXPLAIN uses the fractional candidate
estimate for index recheck cost and caps residual filter output at
the index input estimate. Filter selectivity groups predicates by
column. NULL tests on a range column share the same non-NULL mass,
and predicates on separate columns assume independence. A sequential
filter can estimate a comparable literal outside the indexed key
width. The differential checks a three-conjunct mixed filter, an
out-of-range bigint bound on int4, and a displayed 0.75 cost increment
for rechecking 300 rows against one predicate.

For ANALYZE allocation holdouts, use `--analyze-memory --sample-kind float`
or `--analyze-memory --sample-kind numeric`. In the 15-call float
batch, allocation fell from 50.47 to 49.14 MB, CPU stayed at 390 ms,
and peak RSS rose from 149.8 to 152.0 MiB. The numeric batch went from
48.92 to 47.41 MB and 148.2 to 147.0 MiB, with CPU at 400 ms. The
current 600-call range-planning batch used 18.46 MB, 117.0 MiB peak
RSS, and 100 ms CPU.

Run the same harness with `--execution-memory` to reproduce the
end-to-end holdouts below. Use `--engine-root` for the baseline
`153c1ed0f5d`. Each batch checks every result, records selected plan
nodes, and reports elapsed time, CPU, allocation, and whole-server RSS.

| Holdout | Calls per batch | CPU ms, before → after | Allocation MB, before → after | Peak RSS MiB, before → after |
| --- | ---: | ---: | ---: | ---: |
| Narrow integer range | 200 | 550 → 50 | 110.01 → 10.34 | 204.27 → 109.49 |
| Integer range with residual expression | 200 | 560 → 50 | 110.39 → 10.73 | 204.52 → 109.29 |
| Numeric equality hash join | 30 | 50 → 50 | 16.21 → 16.21 | 114.46 → 114.56 |

## Transactional catalogs

Run `python3 src/lisp/t/storage-performance.py --postgres-bin "$C_BIN" --case implicit`
and repeat for `explicit`, `autocommit`, `rollback` and `constraints`.
Each sample starts fresh C and Lisp servers. The default is three samples
of 100 cycles, alternating the engine that runs first. Prime the Lisp
compilation cache before collecting RSS. For allocation and GC, run a
separate pass with `--allocation --samples 1`.

Each cycle creates a table, inserts a row and builds an index. The implicit
case sends these commands in one Simple Query message. The explicit and
rollback cases send separate messages inside a transaction. Autocommit
commits each command separately. The constraints holdout creates a primary
key and a unique index with the table in an explicit transaction. Committed
cycles read the row back and drop the table. The driver checks every
command tag, result and ReadyForQuery status, then checks the catalog for
leftover table and index names outside the timed interval.

The CPU series compares the C backend and the Lisp server process.
`cluster_cpu_ns` also counts persistent auxiliary processes, including
the C WAL writer. It includes only threads present at both boundaries.

On CPU 6, three fresh pairs per case measured the following results.
Times are medians in ms for 100 cycles, C / Lisp. Memory columns report
the largest readings in MiB for C / Lisp. Ratios show the median and
maximum across individual pairs.

| Case | CPU ms | Wall ms | CPU ratio median / max | Ready MiB | Peak MiB | Growth MiB | Growth ratio median / max |
|---|---|---|---|---|---|---|---|
| autocommit | 102.2 / 419.9 | 422.5 / 3824.7 | 4.068 / 4.139 | 14.3 / 155.2 | 21.8 / 156.1 | 7.5 / 0.9 | 0.105 / 0.124 |
| constraints | 113.0 / 290.3 | 335.0 / 2144.3 | 2.512 / 2.568 | 14.4 / 155.2 | 25.6 / 162.0 | 11.2 / 7.0 | 0.616 / 0.624 |
| explicit | 97.3 / 282.7 | 333.6 / 2067.6 | 2.914 / 2.945 | 14.4 / 155.2 | 21.8 / 156.3 | 7.5 / 1.1 | 0.124 / 0.154 |
| implicit | 80.9 / 241.5 | 259.9 / 1991.4 | 2.990 / 2.991 | 14.4 / 155.2 | 21.9 / 156.1 | 7.5 / 1.0 | 0.125 / 0.133 |
| rollback | 56.6 / 43.7 | 137.0 / 256.3 | 0.749 / 0.825 | 14.4 / 155.2 | 20.2 / 155.2 | 5.9 / 0.008 | 0.001 / 0.001 |

Autocommit exceeded the CPU limit in every pair. Including persistent
auxiliary processes, its ratio of median CPU times was 4.083×. Rollback
grew by only 8 KiB in each Lisp server. The implicit workload passed
with less than 1% CPU headroom. Keep it alongside autocommit when
profiling publication, WAL flush and storage synchronization.

A separate allocation pass measured 442 kB per cycle for autocommit,
495 kB for constraints, 388 kB for explicit commit, 386 kB for implicit
commit and 100 kB for rollback. GC took 9.1–9.9 ms of CPU per 100
committed cycles and no measurable CPU in the rollback run.

### Catalog publication profile

Before the temporary-file cleanup change, 300 autocommit cycles on CPU 6
gave these median Lisp server CPU times per statement. CREATE TABLE took
832 µs, INSERT 634 µs, CREATE INDEX 1,522 µs, SELECT 266 µs and DROP
TABLE 803 µs. In an explicit transaction, CREATE INDEX took 144 µs and
COMMIT took 1,137 µs. These are instrumented statement boundaries.
Use the fresh server pairs for qualification.

Of 287 autocommit CPU samples, 35% included `atomic-replace-file` and
25% included `wal-save-control-fields`. These stacks overlap. Each
replacement now probes the parent once and walks its ancestors only if
the parent is missing. It still syncs the file before rename and the
directory afterward, as in [durable_rename](../backend/storage/file/fd.c).
Cleanup relinquishes the temporary name at rename, before a pending
interrupt or a failed directory sync can cause it to delete a reused name.

An ordinary index build [reserves the relfilenode](backend/executor/exec_table_index.lisp)
before creating its file and publishes the completed index separately.
PostgreSQL [logs OIDs in batches](../backend/access/transam/varsup.c).
Any attempt to combine reservations must still prevent reuse of a file
left by a crash between the reservation and final publication.

### Catalog results after the file replacement change

On one warm server per case, I alternated the old and new functions for
eight trials of 24 cycles per version. Median autocommit CPU fell from
3,901 to 3,660 µs per cycle (6.2%), while elapsed time barely changed
(37.21 to 37.19 ms). The constraints holdout used 3.9% less CPU.
Explicit commit used 0.34% more. Allocation fell by 23.0, 10.7 and
9.3 kB per cycle respectively.

Fresh pairs used the same CPU, cycle counts and units as the first
[transactional catalog measurements](#transactional-catalogs). Repeat
rows include three more fresh pairs each for the two cases that missed
the CPU target.

| Case | CPU ms | Wall ms | CPU ratio median / max | Ready MiB | Peak MiB | Growth MiB | Growth ratio median / max |
|---|---|---|---|---|---|---|---|
| autocommit | 105.9 / 392.0 | 439.2 / 3775.4 | 3.701 / 3.801 | 14.4 / 154.9 | 21.7 / 156.6 | 7.3 / 1.7 | 0.240 / 0.241 |
| constraints | 116.9 / 282.9 | 344.7 / 2177.6 | 2.356 / 2.533 | 14.4 / 154.9 | 25.5 / 161.4 | 11.1 / 6.5 | 0.590 / 0.594 |
| explicit | 93.0 / 258.4 | 339.2 / 2059.8 | 2.776 / 2.840 | 14.4 / 155.0 | 21.4 / 156.4 | 7.3 / 1.6 | 0.187 / 0.222 |
| implicit | 84.3 / 253.4 | 272.8 / 1950.7 | 3.007 / 3.106 | 14.4 / 155.1 | 21.9 / 156.6 | 7.5 / 1.8 | 0.227 / 0.238 |
| rollback | 53.1 / 43.6 | 122.4 / 251.9 | 0.805 / 0.926 | 14.4 / 155.0 | 20.3 / 155.0 | 5.9 / 0.008 | 0.001 / 0.001 |
| autocommit repeat | 101.1 / 369.6 | 423.5 / 3636.5 | 3.620 / 3.799 | 14.4 / 154.9 | 21.8 / 156.7 | 7.5 / 1.8 | 0.227 / 0.246 |
| implicit repeat | 81.5 / 240.2 | 254.3 / 1925.2 | 2.949 / 3.125 | 14.4 / 155.0 | 21.9 / 156.6 | 7.5 / 1.7 | 0.223 / 0.237 |

Across six pairs each, autocommit used a median 3.661× C CPU and
exceeded 3× in five pairs. Implicit commit used a median 2.978× and
exceeded 3× in three. The other nine pairs met both targets. All 21
pairs used less than 0.6× C RSS growth above ready.

A separate allocation pass measured 419 kB per cycle for autocommit,
487 kB for constraints, 379 kB for explicit commit, 376 kB for implicit
commit and 100 kB for rollback. GC used 8.6–9.3 ms of CPU per 100
committed cycles and no measurable CPU on rollback.

### Detached index reservations and compact catalog images

A detached index build used to save a complete catalog to reserve each
relfilenode and save another to publish the index. Ordinary and concurrent
builds now share [one range of 64 OIDs](backend/catalog/catalog-storage.lisp).
The writer persists the exclusive end before the first file is created.
Other object types allocate above the range. Restart discards the unused
suffix, and a new catalog or WAL storage incarnation cannot reuse it.
Transactional builds still stage their files privately.

This follows [GetNewObjectId8](../backend/access/transam/varsup.c) with a
smaller range to limit gaps on frequent development restarts. PostgreSQL
[checks for file collisions](../backend/catalog/catalog.c). The Lisp B-tree
initializer can open an existing file, so a refill must finish its durable
catalog save before issuing any OID. Reuse retains the WAL checks for pending
page and CLOG work. Index publication still needs its own durable record.

Catalog serialization now uses the standard readable printer without
pretty printing. Start these tests with fresh data on both peers. On a
warm server, eight alternating 24-cycle trials per version showed the
following median costs per cycle. The first pair compares reservation
alone with the previous code. The remaining pairs include compact output.

| Case | CPU µs before / after | Wall ms before / after | Allocated kB before / after |
|---|---|---|---|
| Autocommit, reservation only | 3,476 / 3,015 | 36.95 / 30.79 | 413 / 377 |
| Autocommit, both changes | 3,595 / 2,969 | 36.12 / 29.70 | 414 / 345 |
| Implicit | 2,083 / 2,084 | 18.57 / 18.60 | 371 / 350 |
| Explicit | 2,332 / 2,227 | 20.08 / 19.92 | 372 / 351 |
| Constraints | 2,476 / 2,352 | 20.62 / 20.52 | 482 / 460 |

Two earlier sweeps on the same catalog path passed 24 of 30 CPU comparisons
and all 30 RSS comparisons. Autocommit missed four of six times, with a
median of 3.138× C. Explicit commit and constraints each missed once
(3.828× and 3.080×). Implicit commit peaked at 2.804×. Those runs preceded
the view binding and replication admission fixes.

The following fresh pairs use the [catalog protocol](#transactional-catalogs)
on CPU 6 after those fixes. Each row covers six pairs of 100 cycles.
Engine columns list C / Lisp. Times are medians, memory columns are maxima, and each ratio compares
the two engines within a single pair.

| Case | CPU ms | Wall ms | CPU ratio median / max | Ready MiB | Peak MiB | Growth MiB | Growth ratio median / max |
|---|---|---|---|---|---|---|---|
| autocommit | 96.5 / 303.6 | 420.3 / 2971.8 | 3.107 / 4.138 | 14.4 / 154.8 | 21.8 / 156.7 | 7.5 / 1.9 | 0.247 / 0.261 |
| constraints | 115.4 / 247.8 | 338.7 / 2100.9 | 2.096 / 2.393 | 14.4 / 155.0 | 25.6 / 158.3 | 11.2 / 3.5 | 0.312 / 0.318 |
| explicit | 87.2 / 232.3 | 314.9 / 1978.3 | 2.674 / 3.979 | 14.4 / 154.9 | 21.7 / 156.2 | 7.4 / 1.4 | 0.165 / 0.189 |
| implicit | 79.4 / 220.1 | 258.7 / 1881.7 | 2.906 / 4.007 | 14.4 / 155.0 | 21.9 / 156.4 | 7.5 / 1.6 | 0.175 / 0.211 |
| rollback | 51.7 / 43.2 | 120.1 / 248.9 | 0.848 / 0.901 | 14.4 / 155.0 | 20.3 / 155.0 | 5.9 / 0.008 | 0.001 / 0.001 |

CPU passed 21 of 30 comparisons. Five autocommit pairs, three implicit
pairs and one explicit pair exceeded 3×. All 30 growth ratios were below
0.32×. Autocommit improved from 3.66× median CPU to 3.107×, though its
worst pair still reached 4.138×. The wall time gap remains large.

Separate allocation runs measured 351 kB per autocommit cycle, 466 kB
with constraints, 358 kB for explicit commit, 355 kB for implicit commit
and 100 kB for rollback. GC used 8.53–9.45 ms of CPU per 100 committed
cycles and no measurable CPU on rollback.

### WAL commit timestamps and word access

Ordinary commits require an eight-byte timestamp, including when a
logical reader skips the transaction. Catalog commits use the same signed
integer codec in place. Both formats use the page accessors for unaligned
little-endian words. See [XactLogCommitRecord](../backend/access/transam/xact.c)
and [the native record codec](backend/storage/wal-record.lisp).

In six alternating warm trials, one iteration encoded and decoded both an
ordinary commit and a catalog commit for a 64-byte image. Median CPU per
200,000 iterations fell from 30.85 to 14.71 ms, and allocation fell from
144 to 80 bytes per iteration. These local compiled functions isolate the
codec. The server measurements include durable writes and syncs.

The next P07 sweep used three fresh pairs per case, each running 100 cycles
on CPU 6. Engine columns list C / Lisp. Times are medians, memory columns
are maxima and ratios compare the engines in the same pair.

| Case | CPU ms | Wall ms | CPU ratio median / max | Ready MiB | Peak MiB | Growth MiB | Growth ratio median / max |
|---|---|---|---|---|---|---|---|
| autocommit | 95.6 / 296.9 | 419.2 / 2986.7 | 3.056 / 3.105 | 14.4 / 155.2 | 21.8 / 156.7 | 7.5 / 1.5 | 0.200 / 0.206 |
| constraints | 114.5 / 259.2 | 338.1 / 2101.6 | 2.259 / 2.319 | 14.4 / 155.1 | 25.6 / 158.4 | 11.1 / 3.7 | 0.292 / 0.333 |
| explicit | 95.5 / 231.0 | 336.7 / 1947.2 | 2.419 / 2.523 | 14.4 / 154.9 | 21.7 / 155.9 | 7.3 / 1.0 | 0.137 / 0.141 |
| implicit | 77.5 / 228.8 | 259.8 / 1888.6 | 2.893 / 3.014 | 14.4 / 176.1 | 21.7 / 186.6 | 7.3 / 10.5 | 0.136 / 1.476 |
| rollback | 52.8 / 42.1 | 131.2 / 251.3 | 0.777 / 0.873 | 14.4 / 154.9 | 20.3 / 154.9 | 5.9 / 0.008 | 0.001 / 0.001 |

Twelve of 15 CPU pairs passed. Two autocommit pairs and one implicit
pair exceeded 3×. All 15 RSS growth ratios were below 1.5×. The first
implicit server reached 186.6 MiB after starting at 176.1 MiB. The
other two started near 155 MiB. All samples are included.

Separate allocation runs measured 351 kB per cycle for autocommit, 465 kB
with constraints, 358 kB for explicit commit, 355 kB for implicit commit and
100 kB for rollback. GC used 8.16–9.83 ms of CPU per 100 committed cycles.
The codec change saves little of the total allocation for DDL.

### Direct staging for WAL and catalog images

The [file port](port/sbcl/files.lisp) writes complete images directly to
the staging descriptor, as [update_controlfile](../common/controldata_utils.c)
writes its buffer. Both stream callbacks and byte images sync the file,
rename it and sync the directory. See [durable_rename](../backend/storage/file/fd.c).

Eight alternating warm trials per version ran 24 cycles each. With the
direct-write prototype, median autocommit CPU fell from 3.092 to 2.921 ms
per cycle and allocation fell from 346 to 324 kB. Elapsed time barely
changed at 31.24 and 30.97 ms. Implicit, explicit and constraints CPU
fell from 2.138, 2.285 and 2.456 to 2.057, 2.230 and 2.291 ms respectively.

The final version shares interrupt-safe descriptor cleanup with stream
writers. Two sweeps on CPU 6 each used three fresh pairs of 100 cycles
per case. Some verification ran concurrently on other cores sharing the
filesystem. Columns show C / Lisp median times and maximum memory.
Ratios use matched pairs.

| Case | CPU ms | Wall ms | CPU ratio median / max | Ready MiB | Peak MiB | Growth MiB | Growth ratio median / max |
|---|---|---|---|---|---|---|---|
| autocommit | 100.8 / 304.9 | 436.7 / 3073.8 | 2.985 / 3.330 | 14.4 / 155.3 | 21.9 / 156.3 | 7.5 / 1.1 | 0.135 / 0.144 |
| constraints | 114.1 / 249.0 | 348.8 / 2087.5 | 2.214 / 2.397 | 14.4 / 155.3 | 25.4 / 158.5 | 11.2 / 3.2 | 0.291 / 0.291 |
| explicit | 92.5 / 237.7 | 328.3 / 2158.8 | 2.618 / 2.908 | 14.4 / 155.4 | 21.9 / 156.6 | 7.5 / 1.2 | 0.150 / 0.167 |
| implicit | 79.2 / 222.2 | 262.3 / 1987.9 | 2.807 / 3.068 | 14.4 / 155.3 | 21.8 / 156.6 | 7.5 / 1.3 | 0.175 / 0.181 |
| rollback | 51.8 / 42.7 | 127.4 / 250.7 | 0.823 / 0.879 | 14.4 / 155.4 | 20.2 / 155.4 | 6.0 / 0.008 | 0.001 / 0.001 |

All RSS growth pairs passed. Three autocommit and two implicit pairs
exceeded 3× CPU. Separate allocation runs measured 328, 454, 346, 343 and
100 kB per cycle in table order. GC consumed 8.33–8.85 ms of CPU per 100
committed cycles. The warm savings alone did not close the fresh-server gap.

### Encoding DDL only when a reader needs it

The default replica configuration discarded all 18 catalog events in a
12-cycle probe after paying to encode them. PostgreSQL checks
[RelationIsLogicallyLogged](../backend/access/heap/heapam.c) before adding
logical row data. Native DDL replication also has to account for provisional
snapshots. The [publisher](backend/storage/wal-catalog-publication.lisp)
checks interest under the WAL lock. If encoding is needed, it releases
the lock before encoding and checks interest again before publication.
The writer still captures both schema contracts and checks subscriber drift.

Eight alternating 24-cycle trials per version measured median autocommit
CPU of 2.793 and 2.596 ms per cycle, with allocation falling from 325 to
256 kB. Implicit and explicit CPU fell from 1.945 and 2.118 ms to 1.885
and 2.071 ms. Constraints rose from 2.292 to 2.329 ms while allocation
fell from 448 to 428 kB.

Two fresh sweeps on CPU 6 each used three pairs of 100 cycles per case.
Verification shared the filesystem on separate cores. Engine columns
give C / Lisp median times and maximum memory. Ratios compare matched
pairs.

| Case | CPU ms | Wall ms | CPU ratio median / max | Ready MiB | Peak MiB | Growth MiB | Growth ratio median / max |
|---|---|---|---|---|---|---|---|
| autocommit | 106.7 / 318.6 | 442.0 / 3104.7 | 2.986 / 3.236 | 14.3 / 155.4 | 21.7 / 156.5 | 7.5 / 1.2 | 0.154 / 0.156 |
| constraints | 123.4 / 266.9 | 370.6 / 2216.6 | 2.177 / 2.436 | 14.4 / 155.3 | 25.5 / 157.0 | 11.2 / 2.2 | 0.150 / 0.197 |
| explicit | 99.8 / 263.2 | 354.5 / 2110.0 | 2.589 / 2.701 | 14.4 / 155.3 | 21.8 / 156.3 | 7.5 / 1.4 | 0.118 / 0.190 |
| implicit | 82.8 / 233.7 | 270.4 / 2012.8 | 2.700 / 3.260 | 14.4 / 155.3 | 21.9 / 156.2 | 7.5 / 0.9 | 0.121 / 0.122 |
| rollback | 56.8 / 46.4 | 134.8 / 263.9 | 0.817 / 0.882 | 14.4 / 155.4 | 20.1 / 155.4 | 5.8 / 0.008 | 0.001 / 0.001 |

Three autocommit pairs and one implicit pair exceeded 3× CPU. All 30 pairs
met the RSS goal. Separate runs measured 254, 426, 317, 315 and 100 kB
allocated per cycle in table order. GC used 8.70–9.32 ms of CPU per 100
committed cycles.

Separate 600-cycle CPU profiles attributed 138 of 463 autocommit samples
and 65 of 297 implicit samples to atomic replacement, including callees.
Control publication accounted for 95 and 36 samples respectively, with
only five and two in control encoding. These counts overlap. In the
autocommit profile, fsync, open and rename together accounted for 150
samples across all callers. File publication remains a larger opportunity
than formatting the control fields.

### Synchronous staging writes

The [SBCL file port](port/sbcl/files.lisp) uses `O_SYNC` for
nonempty byte images up to one 8 KiB block. PostgreSQL uses this flag for
[open_sync WAL writes](../backend/access/transam/xlog.c). Streams, empty
images, slot failpoints and caller-supplied sync functions retain explicit
sync. The directory sync follows rename in both paths. A syscall trace
confirmed the ordering. An injected write failure closed the descriptor,
removed the staging file and left the old target intact.

The prototype applied synchronous writes to all image sizes.
In eight alternating warm trials of 24 cycles per version, median CPU
per cycle fell from 2.726 to 2.571 ms for autocommit, 1.972 to 1.863 ms for
implicit, 2.079 to 2.003 ms for explicit and 2.182 to 2.129 ms for constraints.
Elapsed time moved by less than 0.4 ms per cycle in each case.

With concurrent verification the prototype missed five of 30 CPU
comparisons. Autocommit reached 3.738× and implicit commit 3.082×.
All RSS ratios were below 0.25×. An isolated comparison alternated two
pairs per version in baseline, prototype, prototype, baseline order. Each
fresh server ran 100 cycles. CPU times are medians, memory is the maximum
in MiB and each engine column gives C / Lisp.

| Case | CPU ms | CPU ratio median / max | Ready | Peak | Growth | Growth ratio max |
|---|---|---|---|---|---|---|
| Autocommit baseline | 103.5 / 332.2 | 3.301 / 3.530 | 14.4 / 155.3 | 21.9 / 156.8 | 7.5 / 1.5 | 0.207 |
| Autocommit prototype | 106.9 / 310.1 | 2.798 / 3.600 | 14.4 / 155.3 | 21.7 / 157.0 | 7.3 / 1.7 | 0.225 |
| Implicit baseline | 81.8 / 214.9 | 2.666 / 2.823 | 14.4 / 155.4 | 21.9 / 156.8 | 7.5 / 1.4 | 0.201 |
| Implicit prototype | 80.1 / 221.1 | 2.662 / 3.053 | 14.3 / 155.2 | 21.7 / 156.7 | 7.4 / 1.5 | 0.207 |
| Constraints baseline | 109.6 / 223.2 | 2.021 / 2.042 | 14.4 / 155.3 | 25.5 / 157.5 | 11.1 / 2.1 | 0.194 |
| Constraints prototype | 109.6 / 224.4 | 2.071 / 2.297 | 14.4 / 155.2 | 25.5 / 157.4 | 11.1 / 2.1 | 0.194 |

Separate file trials checked every byte after publication. Across 28
adjacent pairs, synchronous writes took 0.963× the CPU of explicit sync
at 8 KiB, 1.012× at 256 KiB and 1.034× at 16 MiB by median paired ratio.
This led to the one-block cutoff. The boundary test reads back 8,192
and 8,193 bytes. Tracing the larger case showed a single file sync after
the full transfer, followed by rename and directory sync.

After verification stopped, two isolated sweeps on CPU 6 ran three pairs
per case each, with 100 cycles per fresh server. Times are medians, RSS
figures are maxima in MiB and values for the two engines appear as C / Lisp.
Ratios use measurements from the same pair.

| Case | CPU ms | Wall ms | CPU ratio median / max | Ready MiB | Peak MiB | Growth MiB | Growth ratio median / max |
|---|---|---|---|---|---|---|---|
| autocommit | 94.8 / 273.3 | 419.6 / 2923.7 | 2.851 / 2.922 | 14.4 / 155.4 | 21.9 / 156.7 | 7.5 / 1.4 | 0.172 / 0.202 |
| constraints | 108.7 / 228.7 | 331.4 / 2041.3 | 2.108 / 2.228 | 14.4 / 155.4 | 25.5 / 157.0 | 11.2 / 1.6 | 0.146 / 0.148 |
| explicit | 91.5 / 219.4 | 327.9 / 1971.0 | 2.360 / 2.563 | 14.4 / 155.3 | 21.9 / 156.4 | 7.5 / 1.3 | 0.138 / 0.172 |
| implicit | 77.6 / 197.1 | 255.8 / 1813.2 | 2.600 / 2.802 | 14.4 / 155.4 | 21.8 / 156.7 | 7.5 / 1.4 | 0.145 / 0.192 |
| rollback | 52.9 / 43.2 | 123.7 / 250.0 | 0.808 / 0.859 | 14.4 / 155.3 | 20.2 / 155.3 | 5.9 / 0.008 | 0.001 / 0.001 |

All 30 pairs met both 3× targets. All met the RSS stretch goal, while
only rollback met the 2× CPU goal. Wall time remains substantially higher
for commits. Lisp allocated approximately 254, 426, 317, 314 and 100 kB
per cycle in table order. GC used 8.37–9.48 ms of CPU per 100 committed
cycles. Earlier runs shared the filesystem with builds and tests, so the
cutoff alone cannot explain the difference between sweeps.

### Earlier catalog measurements

Catalog object addresses include the database, relation OID and column
attribute number. Staged indexes validate their owner and key columns on
insertion and again before publication, without allocating an address per
key. The 100-cycle implicit catalog workload allocated 78.7 MB with these
checks versus 78.8 MB in the prior run.

Retaining those identities reuses the dependency records from staging
and allocates no history for tables without sequence references. The
20-cycle SQL benchmark stayed at 85.4 MB with capture disabled and
89.6 MB with capture enabled, with about 48 MB live after full GC.
In a separate 20-cycle workload that created and dropped a table with
a sequence default in each transaction, allocation was 0.79 MB locally
and 1.67 MB with logical capture, with about 48 MB live in both cases.

The native protocol can create a `pg_lisp_transactional` slot and
requires `transactional_ddl 'true'` before streaming it. The slot
retains its plugin and confirmed position across restart, using the
existing slot file format. Standard publication streams reject the
private option. The capability requires modern slot provenance.
The wire fixture confirms initial copy with the binary bytea profile,
rejects mismatched START options in both directions, and resumes the
confirmed slot after an immediate restart. In a 10,000-round-trip
PGSLOT6 codec benchmark, the legacy and transactional images allocated
95.7 MB and 90.3 MB and took 112 ms and 116 ms, respectively. The sample
slot image grew by 14 bytes.

Across three runs of 20 create/insert/index/update transactions, with
50 rows per transaction, ordinary publication allocated 85.4 MB and
opt-in capture allocated 89.2 MB. Peak RSS was 194 MB and 199 MB, with
about 48 MB of live heap after full GC in both cases. Median elapsed
time was 484 ms and 520 ms. The local-only path skips replay AST
construction and avoids an extra catalog lock acquisition.

For a separate 200-row subscriber workload with 20 alternating index
creates/drops and row updates, issuing DDL as standalone commands
allocated 77.6 MB on the source and 79.0 MB on the target. Combining
each pair into one transaction allocated 118.1 MB and 112.7 MB,
with median end-to-end time of 587 ms versus 1,050 ms. Post-GC live
heap was about 48 MB on both servers. Streaming the SQL frame for
large apply payloads reduced sender allocation from 171.7 MB to
25.6 MB over twelve 1 MiB payloads in a REPL sink benchmark. It
increased CPU time for those large messages, so smaller payloads
keep the inline query path.

With the commit-wide check enabled, the same mixed workload allocated
120.3 MB on the source and 113.6 MB on the subscriber and took a median
605 ms. The schema footer transmits unchanged sections once. In a
1,000-table serialization benchmark with one added index, this reduced
each footer from 294 KB to 147 KB and allocation over 30 encodes from
97.7 MB to 52.2 MB.

After enabling durable slot negotiation, the live mixed workload
allocated 120.3 MB on the publisher and 113.6 MB on the subscriber,
took 601 ms, and retained about 48 MB of Lisp heap on both after GC.

Wire tests cover cross-backend visibility, rollback, committed uniqueness,
and immediate restart. Crash tests cover the interval before the terminal
record and the interval after WAL flush but before primary fork creation.
On a disposable server, 100 create/insert/create-index transactions
allocated 12.1 MB when rolled back and 77.4 MB when committed and followed
by an autocommit drop. After full GC, live Lisp data changed by +124 KB and
−22 KB respectively. RSS grew by 12.2 MB and 82.5 MB before the final GC.
In a separate cold-server comparison with identical SQL operations, the
explicit transaction reduced allocation from 84.8 MB to 77.4 MB and elapsed
time from 4.30 s to 2.20 s versus committing each statement separately.

Transactional CREATE TABLE stages the empty indexes for column and table
PRIMARY KEY and UNIQUE constraints. They enforce writes in the owning
transaction and recover with the table. In 100 create/insert/drop cycles
with two constraints, the explicit transaction allocated 105.1 MB and
took 2.42 s, compared with 122.5 MB and 3.41 s for autocommit. Post-GC live
Lisp data changed by −77 KB and −4 KB respectively.

Eligible multi-statement Simple Query messages stage table and ordinary
index DDL alongside row writes and TRUNCATE. A later statement error rolls
back the block. The commit and rollback cases also pass against PostgreSQL C.
Messages containing utilities outside the implicit-block allowlist, such
as CREATE SEQUENCE, still use the existing per-statement path.
In 100 create/insert/index/drop cycles, the implicit
message allocated 78.8 MB and took 1.95 s, compared with 79.0 MB and
2.01 s for the corresponding explicit transaction. Post-GC live Lisp
data changed by −43 KB and −47 KB respectively.

Mixed logical DDL uses the transactional native slot and its schema
contract. Admission checks slots when staging a catalog command and
again under the WAL lock before commit. The commit check remembers
effective staging even when create and drop cancel out in the final
catalog. A wire regression starts a standard slot during such a
transaction and verifies that commit fails and the original table's
rows stay unchanged. Without slot interest, the same local sequence
commits on the existing row-only path. In three warmed samples of 20
such transactions, median allocation was 3.75 MB, peak RSS was
107 MB, and elapsed time was 132 ms. The workload verified all
durable row inserts and the same catalog generation after the run.
With a standard slot present, four conditional DDL no-ops can commit
alongside an INSERT. The corresponding effective commands still fail
admission. Across 20 warmed transactions, adding the four no-ops raised
allocation from 5.63 MB to 5.99 MB. Both workloads took about 99 ms,
peaked at about 109 MB RSS, and preserved the catalog generation.

## Common stored types

The tuning pass measured 3,200 indexed probes per scalar type and 400
containment scans per integer array type. Shared array decoding and
comparison changes reduced CPU on both array holdouts from 1.15 and 1.11 s
to about 1 s each. The workloads still exceeded the 3× C targets. Native
CPU was about 3.5–4× for indexed probes and 11× for array scans. Peak
process RSS was about 9–11× the C session backend's RSS. The native runs
allocated about 90–102 MB per indexed workload and 537 MB per array workload.

### Paired storage workloads

Run from the repository root with a free CPU and a C installation. Repeat
with `--allocation --samples 1` for allocation and GC counters separately.

```sh
for workload in int4 int8 int2_nullable int4_int8 text_int4 shuffled_int4_int8
do
  taskset -c 6 python3 src/lisp/t/storage-performance.py \
    --postgres-bin "$PG_BIN" --case "$workload" --samples 3
done
```

Each pair starts fresh servers and alternates measurement order. C parallel
workers are disabled because CPU covers the session backend. The Lisp counter
covers the server process. Each array case checks a sequential plan and every
count across 400 warmup and 400 measured singleton containment scans of 2,048
rows. The bigint values exceed the int4 range. The smallint holdout varies
array length and includes NULL elements.

2026-12-15 array results and pre-tuning rewrite baselines below give medians
in C / Lisp order. Ratios show the
median and maximum of three paired ratios. RSS growth includes setup from
each server's ready reading. Each column has its own median.

| Case | CPU ms | Wall ms | CPU ratio median / max | Ready MiB | Peak MiB | Growth MiB | Growth ratio median / max |
|---|---|---|---|---|---|---|---|
| int4 | 92 / 262 | 154 / 363 | 2.85 / 2.97 | 14.3 / 155.0 | 18.7 / 155.6 | 4.4 / 0.6 | 0.14 / 0.15 |
| int8 | 93 / 229 | 153 / 309 | 2.47 / 2.47 | 14.2 / 155.1 | 18.8 / 164.0 | 4.5 / 9.0 | 1.97 / 1.99 |
| nullable int2 | 88 / 228 | 147 / 298 | 2.59 / 2.67 | 14.4 / 155.1 | 18.7 / 155.6 | 4.4 / 0.6 | 0.13 / 0.14 |
| int4 → int8 | 13 / 549 | 18 / 561 | 40.64 / 42.02 | 14.3 / 155.1 | 29.4 / 212.9 | 15.0 / 57.7 | 3.84 / 4.06 |
| text → int4 | 15 / 561 | 18 / 573 | 38.48 / 39.02 | 14.2 / 155.1 | 29.5 / 215.0 | 15.5 / 59.9 | 3.88 / 3.96 |

Before comparing inline array elements directly on heap pages, median CPU
ratios on these fixtures were 9.43, 11.28 and 8.18 respectively. Lisp
allocation fell from 210, 552 and 190 MB to 14.0, 15.3 and 13.6 MB
(35, 38 and 34 kB per scan). The separate allocation runs recorded zero
GC CPU. All nine measured pairs met both 3× targets. The narrow int4 CPU
margin warrants another sweep with the broader regression workloads.

### Packed array membership

On December 18, 2026, compare the packed word search against
`c7b4fe2c965` using the three containment cases above. Run one sample per
case on CPU 6 in ABBA ABBA order with fresh servers and precompiled builds.
A is the parent and B is the candidate. Each run checks the sequential
plan and 400 measured counts after 400 warmup scans. This targeted
comparison leaves the frozen Suite v1 report unchanged.

| Case | A CPU ms median (range) | B CPU ms median (range) | B / C CPU median (worst) | B / C wall ms | Allocation A / B bytes per scan |
|---|---|---|---|---|---|
| int4 | 181.0 (178.6–184.9) | 162.2 (157.9–165.1) | 1.80 (1.82) | 232 / 151 | 26,785 / 27,090 |
| int8 | 183.3 (182.7–187.0) | 163.8 (160.6–177.6) | 1.77 (1.88) | 234 / 159 | 29,280 / 29,278 |
| nullable int2 | 198.3 (196.4–306.2) | 179.6 (177.8–182.8) | 2.06 (2.11) | 253 / 150 | 26,107 / 26,179 |

| Case | B / C ready KiB | B / C peak KiB | B / C growth KiB | Worst paired growth ratio |
|---|---|---|---|---|
| int4 | 158,696 / 14,688 | 159,572 / 19,174 | 860 / 4,454 | 0.20 |
| int8 | 158,670 / 14,712 | 159,626 / 19,470 | 952 / 4,756 | 0.22 |
| nullable int2 | 158,552 / 14,716 | 159,022 / 19,140 | 470 / 4,520 | 0.17 |

Each column uses its own median unless marked otherwise. All 12 candidate
pairs met both 3× limits. CPU pairs within 2× rose from 4 to 8. The
306 ms parent observation is included. Separate allocation runs recorded
zero GC CPU on both builds, with int4 allocation up 1.1%. These scans
read packed heap values directly and require no spill.

### Scalar reductions over array predicates

The [executor](backend/executor/exec_scan_predicates.lisp) can now use the same
packed containment and overlap predicates for row scans, COUNT(*) and
plain aggregates sharing one integer input. The scalar scan checks
visibility, tests the array and reads the integer directly from the
tuple. The existing variable-length field reader handles alignment
when the integer follows the array. Noncanonical tuples still use
deformation and external array values are fetched on demand. The
supported orientations follow
[array_contain_compare](../backend/utils/adt/arrayfuncs.c).

Against `b6b5dbb75d1`, four ABBA blocks switched the aggregate reader
in a live server on CPU 6. Each arm ran 101 queries over 2,048 rows.
The count case used singleton containment. The separate overlap control
tested two probes and NULL, computing SUM, MIN, MAX and COUNT(*) and
checking the answers against C. Both used sequential plans.

| Input | Count CPU change | Count allocation change | Overlap CPU change | Overlap allocation change |
|---|---:|---:|---:|---:|
| int4 | −4.98% | −4.37% | −83.48% | −92.98% |
| int8 | −6.07% | −11.57% | −86.44% | −97.26% |
| nullable int2 | −6.56% | −1.66% | −75.84% | −92.32% |

These are median paired changes. Count CPU improved in 23/24 pairs.
All 24 overlap pairs used less CPU and allocated less. Median int8
overlap allocation fell from 139.76 to 3.83 MB per batch. Median GC
CPU fell from 6.61 ms to zero. Neither shape needs spill.

Three fresh server pairs per type used 400 measured scans per count
case and 101 per overlap case. Absolute peaks are Lisp / C in KiB.

| Comparison | Median CPU / C in int4, int8, nullable int2 order | CPU ≤3× | CPU ≤2× | Worst RSS growth / C | Absolute peaks |
|---|---|---:|---:|---:|---:|
| Parent counts | 1.760, 1.772, 2.037 | 9/9 | 7/9 | 0.162 | 161008 / 19464 |
| Direct counts | 1.675, 1.633, 1.951 | 9/9 | 8/9 | 0.162 | 160932 / 19524 |
| Direct overlap aggregates | 1.773, 1.709, 1.969 | 9/9 | 9/9 | 0.147 | 160840 / 19116 |

One int8 count sample measured 2.684×. The fresh runs overlapped
compilation on separate cores. Use the same-server comparisons for
attribution. These supplemental results leave frozen Suite v1 unchanged.
Scripts, wall times, ready RSS and raw measurements are in
`../pg-ha-artifacts/pg-packed-layout.oBGTF5`.

## Column schema evolution

In three 36,000-row runs, reusing the current heap page during index builds
saved about 300 MB of allocation for both rewrite conversions. The integer
and text rewrites still used about 2.7 and 2.6 GB of allocations respectively.
Peak RSS was about 411 MiB for the Lisp server and 29 MiB for the C session
backend. Both rewrites remained above the 3× CPU and RSS targets.

The [paired storage workloads](#paired-storage-workloads) time ALTER TYPE
on a 36,000-row primary key and check row count, sums, index plan and a point
lookup afterward. Before tuning, both conversions allocated about 2.19 GB
each (61 kB per row). In a sampled int4 → int8 rewrite, index construction
accounted for 62% of CPU samples.

The replacement heap now batches formed tuples and reuses row buffers.
Following [nbtsort.c](../backend/access/nbtree/nbtsort.c), the private
index builder packs sorted leaves, builds successive levels and installs
the root last. It skips sorting strictly increasing input. The first
implementation handles distinct plain keys within the session's work memory.
Duplicates, compressed keys, expressions, predicates and larger runs use
ordinary insertion. The latter preserves visibility checks for retained
versions and posting lists for duplicate keys.

### Rewrite results after batching and private index builds

The 2026-12-15 sweep used three fresh pairs per case with the same units
and aggregation as the [storage baselines](#paired-storage-workloads).
The holdout shuffles the integer input with seed 37. Its separate baseline
on revision `28374ad66ee` used 42.96× C CPU and 4.77× C RSS growth.

| Case | CPU ms | Wall ms | CPU ratio median / max | Ready MiB | Peak MiB | Growth MiB | Growth ratio median / max |
|---|---|---|---|---|---|---|---|
| int4 → int8 | 13.6 / 33.1 | 16.9 / 44.0 | 2.47 / 2.49 | 14.4 / 155.2 | 29.2 / 189.2 | 14.9 / 34.0 | 2.29 / 2.29 |
| text → int4 | 14.6 / 34.9 | 17.3 / 45.7 | 2.39 / 2.41 | 14.3 / 155.2 | 29.8 / 189.6 | 15.5 / 34.4 | 2.21 / 2.25 |
| shuffled int4 → int8 | 14.3 / 41.8 | 18.0 / 52.5 | 3.01 / 4.33 | 14.2 / 155.1 | 29.5 / 201.4 | 15.3 / 46.3 | 3.03 / 3.05 |

Separate allocation runs measured 415, 362 and 415 bytes per row, respectively.
The shuffled case spent 4.3 ms of CPU in GC. The other two recorded zero.
Both original workloads passed all six pairs in this sweep. The holdout
missed both limits in two of three pairs. Lisp RSS had already grown by
38–41 MiB before the shuffled rewrite started. Include setup when evaluating
further reductions. An experiment sharing equality probes across unordered
literal INSERT batches did not reliably lower the peak and was removed.

### Rewrite results after WAL publication changes

Replacement pages already have their LSN and checksum cleared. Publication
now reads spilled pages into one reusable buffer. WAL makes its own copy
for resident pages and writes spills directly from the supplied bytes.
In an isolated 144-page publication with no resident slots, allocation fell
from 2.48 MB to 0.12 MB. With enough slots for both maps it stayed near
1.25 MB.

On 2026-12-15 two sweeps of three and five fresh pairs per case used the
same 36,000 rows and CPU 6. The second sweep reversed the case order.
Values are medians across eight pairs, C / Lisp, except for ratio columns
which show the median and maximum of the individual Lisp / C ratios.

| Case | CPU ms | Wall ms | CPU ratio median / max | Ready MiB | Peak MiB | Growth MiB | Growth ratio median / max |
|---|---|---|---|---|---|---|---|
| int4 → int8 | 14.2 / 33.1 | 18.0 / 44.4 | 2.35 / 2.47 | 14.3 / 155.1 | 29.4 / 189.2 | 15.0 / 34.0 | 2.26 / 2.31 |
| text → int4 | 14.4 / 34.7 | 17.4 / 46.3 | 2.43 / 2.52 | 14.3 / 155.2 | 29.7 / 189.4 | 15.5 / 34.4 | 2.22 / 2.25 |
| shuffled int4 → int8 | 14.1 / 35.9 | 17.7 / 50.0 | 2.56 / 2.93 | 14.3 / 155.1 | 29.8 / 197.8 | 15.5 / 42.7 | 2.76 / 2.97 |

All 24 pairs passed both 3× limits. The largest absolute peaks were
30.1 MiB for C and 200.2 MiB for Lisp. Separate allocation runs measured
379, 359 and 379 bytes per row respectively. Only the shuffled run recorded
GC CPU (4.1 ms). Keep the shuffled case in future sweeps given the small
RSS margin. In an allocation profile of its setup, READ-PAGE and MAKE-PAGE
accounted for about 29% of samples together. Investigate clean-page reads
when working on the 2× stretch target.

### Storage regression after the Sync and iterator changes

All 18 additional fresh pairs passed both limits. Each case used three
samples on CPU 6 with the same rows, scan counts, result and plan checks
as above. Times are medians in ms for C / Lisp. Memory columns give
maxima in MiB for C / Lisp. Each ratio comes from a single pair before
computing the median and maximum. The int4, int8 and nullable int2 cases
use containment. Names with two integer types or text denote rewrites.

| Case | CPU ms | Wall ms | CPU ratio median / max | Ready MiB | Peak MiB | Growth MiB | Growth ratio median / max |
|---|---|---|---|---|---|---|---|
| int2_nullable | 87.5 / 219.6 | 146.7 / 297.3 | 2.481 / 2.564 | 14.4 / 155.2 | 18.7 / 155.7 | 4.5 / 0.5 | 0.108 / 0.120 |
| int4 | 90.0 / 208.9 | 150.5 / 296.5 | 2.327 / 2.406 | 14.4 / 155.3 | 18.8 / 155.7 | 4.4 / 0.7 | 0.108 / 0.158 |
| int4_int8 | 13.5 / 34.4 | 16.5 / 46.3 | 2.542 / 2.569 | 14.4 / 155.2 | 29.4 / 189.4 | 15.1 / 34.3 | 2.277 / 2.284 |
| int8 | 95.7 / 210.5 | 167.8 / 280.3 | 2.190 / 2.223 | 14.4 / 155.2 | 19.0 / 159.9 | 4.7 / 4.8 | 1.045 / 1.083 |
| shuffled_int4_int8 | 14.6 / 36.5 | 18.0 / 48.5 | 2.439 / 2.545 | 14.4 / 155.3 | 29.8 / 195.0 | 15.5 / 39.7 | 2.513 / 2.575 |
| text_int4 | 14.8 / 36.4 | 18.6 / 48.1 | 2.461 / 2.496 | 14.2 / 155.2 | 29.7 / 190.4 | 15.5 / 35.2 | 2.268 / 2.293 |

## Foreign keys

  The tuning pass shares a registered visibility snapshot across immediate
  checks within each statement. Median allocations for 1,000 child inserts
  fell from about 16.7 to 16.4 MB for integer keys and from 18.4 to 18.2 MB
  for text keys. Median server CPU was 97 and 99 ms versus 2.1 and 2.2 ms for
  C PostgreSQL. Deleting one referenced row with CASCADE took 1.8 and 2.3 ms
  versus 0.41 and 0.32 ms. Peak RSS was about 411 MiB for the Lisp server
  process and 18–21 MiB for a C backend. These workloads missed the 3× targets.

### P10 performance follow-up

Use [the FK performance harness](t/foreign-key-performance.py) to measure
server CPU, peak RSS and allocations against C PostgreSQL. Target at most 3×
C server CPU, with 2× as a stretch goal. For the compact SBCL runtime, use
provisional fresh-server RSS ceilings of 75 MiB for fixed-width keys and
85 MiB for `varchar(127)` keys with 60–127 ASCII characters.

The compact profile was tested with SBCL revision `ab0880140`, built from its
checkout with `sh make.sh --dynamic-space-size=512Mb --prefix="$prefix"` and
installed with `sh install.sh`. Build the pg-lisp core from the PostgreSQL
checkout and use its launcher for the benchmark.

```sh
export SBCL_HOME="$prefix/lib/sbcl"
profile_dir="$(mktemp -d)"
python3 src/lisp/t/build-performance-core.py "$profile_dir/runtime" --sbcl "$prefix/bin/sbcl"
export SBCL="$profile_dir/runtime/sbcl"
for suite in primary width work holdout
do
  python3 src/lisp/t/foreign-key-performance.py --postgres-bin "$c_postgres_bin" \
    --suite "$suite" --isolate-cases --samples 9 --skip-allocation > "$profile_dir/$suite.jsonl"
done
```

Set `c_postgres_bin` to the directory containing the reference PostgreSQL
binaries. Each isolated case starts a fresh server per engine and reports
per-statement CPU samples and process high-water RSS in JSONL. Compare the
median CPU for each engine and phase. Repeat without
`--skip-allocation` to collect Lisp allocations through the control socket.
For the controlled CPU comparison, run both engines on the same CPU using
`taskset -c "$cpu"` before the harness command.
The compact profile preloads pg-lisp with reduced debug metadata and uses a
72 MiB dynamic space and a 7 MiB nursery. It is optional for regular
development.

#### Foreign key checks after relation admission changes

The standard SBCL runtime passed all 66 CPU comparisons. Eight of 22 cases
exceeded 3× C RSS growth, including the last three rows, which are independent
holdouts. The largest growth ratio was 4.93× for mixed intervals. Absolute
peaks reached 20.5 MiB for C and 190.3 MiB for Lisp. OID now runs through
all three phases and passes both limits.

The four suites above ran on CPU 6 with nine samples per isolated case,
without the compact core or allocation instrumentation. Each sample checked
the child count after the cascade. CPU columns divide the Lisp median by
the C median. Memory columns show independent maxima in MiB for C / Lisp.
Each new C connection accounts for its own backend's ready RSS. Lisp keeps
one process and its high-water mark across all nine connections in a case.
Compute growth before taking maxima, so the ready and peak columns need
not subtract to the displayed growth.

| Key | Plain CPU | FK insert CPU | Cascade CPU | Ready MiB | Peak MiB | Growth MiB | Growth ratio |
|---|---:|---:|---:|---:|---:|---:|---:|
| int2 | 1.50 | 1.48 | 2.18 | 14.1 / 155.1 | 19.3 / 156.1 | 6.6 / 0.9 | 0.14 |
| int4 | 2.15 | 1.71 | 1.95 | 14.2 / 155.2 | 19.3 / 155.6 | 6.5 / 0.4 | 0.06 |
| int8 | 1.42 | 1.55 | 2.02 | 14.1 / 155.1 | 19.5 / 157.2 | 6.8 / 2.0 | 0.30 |
| uuid | 2.52 | 2.17 | 2.25 | 14.1 / 155.3 | 19.2 / 166.6 | 6.5 / 11.3 | 1.74 |
| varchar127 | 1.61 | 2.13 | 1.64 | 14.0 / 155.2 | 20.1 / 189.6 | 7.5 / 34.4 | 4.57 |
| oid | 2.36 | 1.82 | 2.65 | 14.1 / 155.2 | 19.2 / 159.3 | 6.5 / 4.2 | 0.64 |
| float4 | 2.50 | 1.95 | 2.32 | 14.1 / 155.3 | 19.2 / 163.7 | 6.6 / 8.4 | 1.27 |
| float8 | 2.48 | 2.12 | 2.15 | 14.2 / 155.1 | 19.3 / 168.3 | 6.6 / 13.2 | 2.00 |
| time | 1.96 | 1.78 | 2.03 | 14.0 / 155.3 | 18.9 / 159.7 | 6.4 / 4.4 | 0.69 |
| timetz | 1.93 | 1.88 | 1.85 | 14.3 / 155.1 | 19.3 / 166.4 | 6.5 / 11.3 | 1.74 |
| timestamp | 2.19 | 1.91 | 2.13 | 14.2 / 155.3 | 19.4 / 162.4 | 6.6 / 7.1 | 1.07 |
| timestamptz | 2.30 | 1.94 | 2.06 | 14.2 / 155.1 | 19.3 / 163.2 | 6.6 / 8.1 | 1.24 |
| interval | 2.20 | 1.96 | 1.90 | 14.1 / 155.1 | 19.2 / 166.9 | 6.6 / 11.8 | 1.78 |
| numeric18 | 1.69 | 1.73 | 2.11 | 13.9 / 155.3 | 19.5 / 172.4 | 7.0 / 17.1 | 2.44 |
| bool_reuse | 2.79 | 1.48 | 2.09 | 14.3 / 155.1 | 18.9 / 155.5 | 6.2 / 0.4 | 0.07 |
| varchar_prefix_reverse | 1.61 | 2.12 | 1.61 | 14.2 / 155.2 | 20.5 / 187.1 | 7.7 / 31.9 | 4.14 |
| interval_mixed_reverse | 2.54 | 2.09 | 2.00 | 14.1 / 155.3 | 19.4 / 188.6 | 6.8 / 33.3 | 4.93 |
| date_reverse | 2.73 | 2.24 | 1.76 | 14.2 / 155.1 | 20.2 / 184.0 | 7.5 / 28.9 | 3.87 |
| composite_reverse | 1.79 | 1.66 | 1.74 | 14.3 / 155.2 | 19.6 / 177.1 | 6.9 / 21.9 | 3.14 |
| composite_nullable | 1.92 | 2.04 | 1.92 | 14.0 / 155.2 | 19.3 / 183.3 | 6.9 / 28.0 | 4.06 |
| varchar_alternating_lengths | 1.70 | 2.39 | 1.51 | 14.1 / 155.3 | 20.3 / 190.3 | 7.7 / 35.1 | 4.56 |
| timestamp_fractional | 2.48 | 2.33 | 1.27 | 14.3 / 155.1 | 19.9 / 187.9 | 7.0 / 32.8 | 4.71 |

The three holdouts grew by 0.0, 2.3 and 0.1 MiB respectively through the
first cascade, then by 28.0, 35.1 and 32.8 MiB cumulatively through the
ninth. A single connection would miss the problem. A high-water mark alone
cannot distinguish retained objects from space awaiting garbage collection.

A separate two-sample pass measured median Lisp allocation in decimal MB
per statement. Each insert had 1,000 rows. The cascades removed 30, 1 and
21 child rows respectively.

| Holdout | Plain | FK insert | Cascade |
|---|---:|---:|---:|
| Nullable composite | 1.951 | 2.763 | 1.159 |
| Alternating varchar lengths | 2.184 | 3.476 | 0.202 |
| Fractional timestamp | 2.993 | 3.919 | 0.651 |

#### Foreign keys with a 32 MiB collection interval

Three standard-runtime sweeps repeated all four suites with the settings
above after [bounding transient server allocations](BENCHMARKING-portals.md#bounding-transient-server-allocations).
Each row shows the maximum per column across 22 isolated cases. CPU and
growth ratios use Lisp / C within the same case. Memory columns show
C / Lisp in MiB.

| Sweep | Plain CPU | FK insert CPU | Cascade CPU | Ready | Peak | Growth | Growth ratio |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 3.799 | 2.374 | 2.798 | 14.3 / 155.3 | 20.3 / 159.3 | 7.8 / 4.2 | 0.541 |
| 2 | 2.625 | 2.284 | 2.538 | 14.3 / 155.2 | 20.5 / 159.2 | 7.7 / 4.2 | 0.547 |
| 3 | 2.606 | 2.333 | 2.232 | 14.3 / 155.3 | 20.3 / 160.4 | 7.7 / 5.5 | 0.715 |

All 66 growth ratios were below 2× and 196 of 198 CPU comparisons met 3×.
The two misses occurred during plain insertion in sweep 1. Float4 measured
3.648×, 2.394× and 2.462× across sweeps. Nullable composite measured 3.799×,
1.947× and 2.147×. Both remained below 3× for FK inserts and cascades.

The separate two-sample allocation pass gave 2.748, 3.476 and 3.908 MB
per 1,000 FK inserts for nullable composite, alternating varchar and
fractional timestamp respectively. These values are close to the preceding
measurements even though the RSS growth fell substantially.

#### Earlier compact runtime results

- [x] Reduce sparse CASCADE CPU across fixed-width keys. Test isolated point
  deletes on integers, UUID and temporal types and range deletes on
  `date_reverse` and `composite_reverse`. Preserve snapshot visibility and
  concurrent rechecks.
- [x] Bring long ASCII `varchar(127)` inserts and cascades within the CPU target.
  Exercise both short distinguishing prefixes and the long shared prefixes in
  `varchar_prefix_reverse`.
- [x] Bring mixed interval inserts and cascades within the CPU target in
  `interval_mixed_reverse`. Check fractional input, mixed signs and calendar
  units alongside the existing single-unit interval workload.
- [x] Verify the Boolean `bool_reuse` cascade reaches the CPU target consistently
  and retains its allocation reduction across repeated runs. Verify savepoint
  rollback, concurrent child updates, and recovery for page-batched cascades.
- [x] Verify CPU and RSS across the supported key types up to 16 bytes and long
  ASCII `varchar(127)` keys. Run the promoted cases with `--suite work` and
  validate generalization separately with `--suite holdout`, which covers
  permuted nullable composite rows, alternating varchar lengths, and
  fractional timestamp expressions.

The final Linux x86-64 sweep used 11 samples per case, pinned both engines to
one CPU, and repeated the holdout suite three times in fresh server processes.
Across the 21 supported cases and nine additional holdout runs, the maximum
median was 2.89× C CPU for inserts and 2.49× for CASCADE. Fixed-width cases
peaked at 74.93 MiB RSS and long varchar cases at 74.90 MiB. The harness
reported OID separately because that revision lacked stored OID support.

In the separate allocation pass, the median for 1,000 FK inserts was 2.69 MB
for integers and 5.30 MB for varchar. The 500-row Boolean cascade allocated
0.99 MB. The live fixture also verifies blocked parent changes, savepoint
rollback, concurrent child updates, and crash recovery.

## P11 integer keys in bounded sorts

[PostgreSQL's bounded sorter](../backend/utils/sort/tuplesort.c)
discards candidates that cannot beat the worst retained tuple. A
[fixed-width scan](backend/executor/exec_scan_reader.lisp) can make that
decision before decoding the rest of a canonical tuple. For a single
signed integer key, later equal keys lose the stable arrival-order tie.
NULLs and noncanonical layouts still reach the collector. Spill clears
the live cutoff. The scan starts testing on the next page after the
[collector](backend/executor/exec_order.lisp) first rejects a row.

The P11 bounded view keeps 128 of 12,000 rows. Switching the reader
on immediately cost 3.6–6.1% CPU on ordered inputs, where every row
improves the result. The final same-server comparison switched the
collector's rejection signal over four ABBA blocks on CPU 6, with 12
queries per arm. All 24 shuffled pairs used less CPU. The first
ordered int4 comparison still measured +4.74% during concurrent
compilation. A separate ordered check used 48 queries per arm in
four BAAB blocks with compilation finished and disabled construction
of the rejector in the baseline. Each arm checked the 128 output
rows against C before timing and checked every count. Smallint is a
supplemental control.

| Key | Shuffled CPU | Shuffled elapsed | Shuffled allocation | Ordered CPU, longer batches |
|---|---:|---:|---:|---:|
| int2 | −41.57% | −38.23% | −1.20% | −0.60% |
| int4 | −45.59% | −41.65% | +1.08% | −0.84% |
| int8 | −45.32% | −40.94% | +0.76% | −0.14% |

These are median paired changes. The separate fresh P11 check used
all 12 manifest commands. All 28 CPU medians met 2× C. Shuffled
bounded int4 and int8 measured 1.189× and 1.291×, compared with
2.010× and 2.253× in the prior qualification. Ordered bounded int4
and int8 measured 1.312× and 1.441×. CPU passed 21/28 complete phases
and 860/868 pairs at 3×, 11/28 and 796/868 at 2×. All RSS growth
pairs met 2×, worst 0.308×. Absolute peaks were 164100 / 25704 KiB
for Lisp / C.

Five primary, two ordered and one shuffled CPU samples exceeded 3×.
Both int4 bounded misses occurred at sample three. The largest ratio
was 10.024× on a direct int4 count. These runs lack per-query GC
measurements, so the cause remains open. The frozen score is unchanged.
The local archive `../pg-ha-artifacts/pg-topn-fixed.in8O0X` includes
156 additional comparisons with C covering signed widths, ties, NULL
ordering, transaction-local edits, offsets and two memory settings.

## Views

The first P11 performance pass used 12,000 rows per type, seven CPU samples,
and the preloaded 72 MiB dynamic-space runtime. Run
`python3 src/lisp/t/view-performance.py --postgres-bin "$c_postgres_bin" --suite primary`
for direct, ordinary-view and nested-view scans. Use `--suite holdout` for
the join and ordered LIMIT cases. Both suites cover int4, int8, UUID and
127-byte ASCII varchar. Use `--skip-allocation` for the pinned CPU and RSS pass.

Moving an entirely pushed predicate out of a single-source caller reduced
nested-view median CPU from 12.2–15.7 ms to 9.8–13.0 ms across the four types.
The resulting ordinary and nested scans still used 26.9–32.9× C CPU, while
the direct scans used 24.0–26.3×. The holdout used 5.9–11.3× for ordered LIMIT
and 20.9–25.2× for joins. Peak RSS was 87.1 MiB against 25.7 MiB for C.
Nested scans allocated 2.78–3.37 MB for fixed-width types and 9.15 MB for
varchar. The view and underlying scan costs both need further work.

Reusing the input row for identity projections reduced nested-view CPU by
10–18% and allocations by 8–28% across the four types versus the predicate
pushdown pass. The join holdout improved by 11–14% and ordered LIMIT by
4–11%. The ordinary UUID view was flat in this run.
The ordinary and nested scans used 21.3–27.6× C CPU, and peak RSS across
both suites was 87.2 MiB.

CPU profiling attributed 15–16% of samples to generic SQL comparison
dispatch in direct and nested integer scans. Resolving the comparison
operator and column slot once per iterator reduced ordinary-view median CPU
by 21–29%, nested-view CPU by 18–28%, and join holdout CPU by 11–21% across all
four types. Ordered LIMIT did not improve. Ordinary and nested view scans
still used 17.8–21.2× C CPU.

Choosing the integer datum comparator at scan initialization saved another
6–7% on int4 and int8 view scans. Text and UUID kept the generic comparator
after direct dispatch failed to produce a consistent improvement. The
integer join holdout split, with int8 10.5% faster and int4 2.2% slower in
the measured run.

Sequential scans that need neither TOAST fetches nor datum provenance can
return decoded values directly, avoiding heap tuple objects and redundant
header reads. The compact-runtime comparison improved ordinary views by
7–32%, nested views by 12–22%, the join holdout by 7–31%, and ordered LIMIT
by 6–13%. Direct scans were mixed, including roughly 10% increases in the
UUID and varchar cases. Relative to the previous allocation sweep, view
and nested-view allocations fell 43–58% for fixed-width values and roughly
14% for varchar. Ordinary and nested views still used 13.9–16.7× C CPU,
with peak RSS of 87.0 MiB for Lisp and 25.7 MiB for C.

Removing the redundant outer-loop interrupt check while a heap page reader
is active reduced ordinary-view CPU by 2–8%, nested-view CPU by 1.5–4.3%,
and ordered LIMIT by 1–4%. Join CPU improved in three holdouts and increased
4% for int8. Per-line-pointer checks and checks at page transitions remain
in place. Ordinary and nested view scans still used 13.3–16.4× C CPU.

Precomputing fixed-width tuple offsets and readers saved 18–20% on both
ordinary and nested int4, int8, and UUID views. The fixed-width join and
ordered LIMIT holdouts improved 11–21% and 8–9% respectively. The varchar
view scans were flat. With this change fixed-width views used 10.9–11.9×
C CPU, compared with 15.4–15.7× for varchar.

Decoding verified inline ASCII heap text into base strings dropped varchar
view allocations from roughly 7.25 MB to 2.65–2.68 MB per scan. Varchar CPU
fell about 13% for ordinary and nested views and 10% for ordered LIMIT.
The varchar join improved about 2%, and fixed-width results were mixed.
Mixed-width layout caching alone did not produce a consistent benefit.

SELECT scans that retain compressed-datum provenance now skip tuple identity
fields after the visibility check. Direct-scan median CPU fell 6–11% across
the four types. View and holdout timings were mixed. The initially slower
int8 join did not repeat in a pinned fifteen-sample run, which measured
5.60 ms versus 5.78 ms before the change.

Passing decoded values and compression provenance directly through the
sequential SELECT iterator removed the temporary heap tuple object.
Direct-scan allocation fell to 0.85 MB for either integer width, 1.41 MB
for UUID, and 2.64 MB for varchar. Direct CPU improved for the fixed-width
types, while varchar and view/holdout CPU results were mixed.

Sequential page scans now reuse a committed insertion's visibility for
undeleted rows with the same insertion XID, snapshot, and XID reference.
Fixed-width nested views improved 4–8%, and the join holdouts improved
4–17% across all four types. Varchar direct and ordinary-view CPU improved
about 4–5% in a pinned repeat, but varchar nested-view CPU increased 7%
in that repeat after falling 6% in the first sweep.

The sequential scan now uses a page-local row reader. The outer scan
iterator owns the page handle and visibility snapshot. Median ordinary
and nested view CPU fell 4–8% for integers, while UUID changed by up to
3% and varchar results varied by query. The bounded and join holdouts
changed by at most 5%. The compact run measured 4.7–15.2× C CPU and
3.4–4.0× C peak RSS.

The allocation sweep on the same runtime measured 0.85–1.47 MB per
fixed-width primary query and 2.64–2.65 MB per varchar primary query.
Join holdouts allocated 2.44–4.22 MB, and ordered LIMIT holdouts allocated
3.86–5.63 MB.

Executions that omit plan instrumentation now use the underlying iterators
directly. In a pinned seven-sample comparison, nested views used 10–16% less
CPU, join holdouts 10–17% less, and ordered LIMIT holdouts 2–18% less.
Ordinary integer views improved 12–13%, UUID was flat, and varchar rose 3%.
Across both suites, Lisp used 4.6–13.5× C CPU and 3.4–4.0× C peak RSS.

The cooperative interrupt check now reads the backend once and calls the
delivery handlers only when their flags are set. A pinned seven-sample pass
used 7–24% less CPU for ordinary views and 8–17% less for nested views.
Integer and UUID joins used 9–19% less CPU, varchar joins were flat, and
ordered LIMIT results moved by at most 4%. The pass measured 4.4–12.9× C
CPU and 3.4–4.0× C peak RSS across both suites. Repeating the allocation
sweep put each workload family within 0.02 MB of its previous range.

Sequential and index scans now resolve reordered-join row placement when
opening the scan. Direct CPU fell 6–7% for fixed-width inputs, nested integer
views improved 7–16%, and joins improved 1–7% across all four types. The
ordinary UUID and varchar views were approximately flat, and ordered LIMIT
results were mixed. The pinned pass measured 4.4–12.7× C CPU.

Ungrouped COUNT(*) now reduces the input iterator to a single count without
hash-group state. Ordinary views improved 5–23%, nested views 1–11%, and
ordered LIMIT and join holdouts were mixed. The initially slower int4 join
measured 3.47 ms versus 3.62 ms in a pinned 21-sample repeat. The full
benchmark pass measured 4.3–11.8× C CPU and 3.4–4.0× C peak RSS. After
the placement and count changes, primary queries allocated 0.75–2.55 MB,
joins 2.42–4.19 MB, and ordered LIMIT queries 3.86–5.66 MB.

Eligible fixed-width sequential scans now test the predicate column before
allocating a full row. NULL-bearing and older tuple layouts use the general
decoder. In a pinned seven-sample run, ordinary and nested integer views
used 12–14% less CPU. UUID and varchar view timings changed by about 1%,
and holdouts changed by at most 4%. Integer view allocations dropped 35–37%
to 0.49–0.51 MB per query. The run measured 4.4–12.2× C CPU.

Matching fixed-width rows now reuse the decoded predicate datum. UUID
ordinary and nested view allocations fell 22–24% to about 1.05 MB.
Ordinary UUID view CPU improved 14–17%, and nested UUID view CPU improved
24–27% across two runs. A pinned alternating repeat measured the UUID join
at 4.17 ms versus 4.61 ms and varchar view timings within 3%.

Specializing vector accesses and offset arithmetic in the fixed-width
decoder was tested and reverted. The alternating sweep improved integer
views by 3–5%, but the UUID join shifted from 18% faster in that sweep
to 12% slower in a focused repeat. The apparent slowdowns for ordered UUID
and nested varchar views were within 1% in that repeat.

Text three-way comparison now uses a single mismatch search. A pinned
alternating repeat reduced varchar ordered LIMIT CPU from 17.97 to 16.99
ms and ordinary views from 6.16 to 5.63 ms. The varchar join improved
about 2%. Nested varchar view results differed across runs, with the
alternating repeat rising from 5.36 to 5.79 ms.

Bounded sorts now recycle a candidate item and its key vector, releasing
references when a row is rejected or evicted. Ordered LIMIT allocated
20–29% less across all four types. A pinned alternating run measured
4–12% lower ordered LIMIT CPU. The join control also ran faster in that
repeat despite using no bounded sort, so the CPU delta includes run
variation. The varchar ordered LIMIT case measured 4.0× C CPU.

Bounded heap replacement now moves each displaced child once, following
PostgreSQL's tuplesort implementation. The pinned alternating benchmark
reduced ordered LIMIT CPU by 7–14% across all four types, with varchar
at 3.74× C CPU. The reverse-input checks changed by at most 5%, and
shuffled results were mixed, from 4% faster to 9% slower. These inputs
replace the heap root much less frequently than the original workload.

Single-key bounded sorts now resolve sort direction and NULL placement once
and use one comparator for heap maintenance and final output. The pinned
alternating comparison reduced ordered LIMIT CPU by 6–8% across all four
types, with varchar at 3.58× C CPU. In a focused repeat, int8 ordered LIMIT
fell from 7.53 to 6.99 ms while the int8 join control moved from 3.44
to 3.50 ms.

TOAST demand no longer disables fixed-width sequential decoding. Direct
int4, int8 and UUID queries used 45–54% less CPU and allocated 22–39%
less in the alternating comparison and allocation sweep. CPU measured
4.46–6.32× C for those direct queries. Varchar direct CPU rose 3%, and
the join and ordered LIMIT holdouts changed by at most 7%.

Ungrouped counts over eligible fixed-width filters now receive a match
marker from the scan. They skip decoding the other attributes of a
matching canonical tuple. Direct fixed-width CPU fell 4–12%, to
4.07–5.87× C CPU, and allocations fell 28–64%. Ordinary and nested views
and both holdouts changed by at most 4%.

Ungrouped counts now use the match markers through row-preserving identity
views. Fixed-width ordinary and nested views used 7–13% less CPU and
allocated 26–62% less, with CPU at 4.24–5.65× C. Direct scans changed by
at most 2%. Varchar view timing was mixed and allocation was flat.

Count markers also cover inline variable-width rows on tables without
TOAST storage. The decoder still materializes the predicate value.
The focused alternating varchar run reduced direct CPU by 5% and nested
view CPU by 14%. Ordinary views rose 4%, and the bounded and join
holdouts moved by less than 2%. Direct and nested counts measured
9.57× C CPU.

The scalar scan chooses the text comparison function when planning its
predicate. Direct, ordinary and nested varchar counts used 4–5% less
CPU in an alternating run, and varchar holdouts improved by about 1%.
Fixed-width primary cases changed by at most 4%. The varchar primary
cases used 9.15–10.57× C CPU.

Count-only ASCII text predicates with fixed-width prefixes can compare
the inline bytes on the page. Unicode, NULL-bearing and older tuple
layouts, and compressed or external datums use the general decoder.
The pinned alternating run reduced varchar count CPU by 36–47% and
allocations by 88–91%. Direct, ordinary and nested counts used
5.92–6.18× C CPU. The varchar join control was approximately flat.

A typed octet comparison loop replaced the generic sequence operation.
The pinned alternating run reduced varchar count CPU by another 21–23%,
to 4.63–4.85× C. Both varchar holdouts stayed within 4%, and the fixed-width
primary queries also stayed within 4%.

On x86-64, ASCII validation tests the high bits eight bytes at a time for
long spans, with a byte loop for the tail. Varchar count CPU fell another
27–29% to 3.29–3.47× C, with about 0.26 MB allocated per query.
The varchar ordered LIMIT and join holdouts used 4% and 8% less CPU,
respectively.

Combining four word checks into a 32-byte block was tested and reverted.
The pinned alternating run increased varchar count CPU by 2–8%. The
word-boundary regression now also checks that a high bit immediately
after the span does not affect validation.

Reading the backend XID once per page-reader pull was tested and reverted.
Direct integer counts improved about 2%, while ordinary and nested UUID
views and direct varchar counts slowed 3–4% in the alternating run.

Eligible text filters now reject ASCII rows on the page even when the
caller needs full rows. Matching rows retain their normal decoder. The
varchar join used 30% less CPU and allocated 28% less, at 6.67× C CPU.
The int8 join was slower in both runs, with the difference falling to
9% in the focused repeat. That plan does not use the text predicate path.

Nested loops now rewind their reader when the inner replay is fully
cached in memory. Disk replay and unmatched-right output retain their
separate reader lifetimes. The alternating join run used 21–28% less
CPU and allocated 47–66% less across all four types. Join CPU measured
5.26–6.01× C, and the ordered LIMIT control changed by at most 4%.

Nested-loop replay now reuses a successful integer equality check when
it proves the entire join predicate. The alternating join run used
1–6% less CPU, with ordered LIMIT controls within 4%. Join CPU measured
4.97–5.93× C. Mixed-width keys, NULLs, duplicate matches, full joins and
residual qualifications were checked over the wire.

When all WHERE conjuncts move into one view below inner or cross joins,
the planner drops the redundant filter above the join. The ungrouped
count can then consume markers for matches already proven by replay.
The alternating join run used 4–7% less CPU and allocated 4–10% less,
at 4.51–5.58× C CPU. Ordered LIMIT controls changed by at most 5%.

Replay readers now return the count marker before copying a proven
matching inner row. This reduced join allocations by 6–16% across
the four holdouts. CPU improved 0–4%, leaving the joins at 4.54–5.38× C.

Replay readers now resolve the spool's immutable origin and source-presence
flags when they open. The alternating holdout run changed join CPU by at
most 3%, and varied from 4.49–5.66× C.

Ungrouped counts use the interrupt check in each iterator pull. Removing
the extra check between pulls reduced direct fixed-width count CPU by
1–8% and fixed-width view CPU by up to 4%. Varchar and join results
were mixed. A 160,000-row view count raised the expected statement
timeout and succeeded on the same connection after resetting it.

Subquery iterators now forward the pull after the caller's interrupt
check. Nested view CPU improved 2–5% across all four types. Direct and
join controls stayed within 4%. A timed-out nested view count completed
correctly after the same connection reset its timeout.

Reusing the caller's check for the first pull of a mapping iterator was
tested and reverted. Cancellation after a rejected row worked, but the
alternating run slowed ordinary and nested varchar views by 4–6% and
nested UUID views by 5%. Join controls changed by at most 4%.

Ungrouped counts over a bare integer inner join can count matches from a
small in-memory replay in one pull. The alternating join run used 7–12%
less CPU, at 3.91–5.41× C. Direct and view controls changed by at most 5%.
Wire checks covered empty inner stores, NULL and duplicate keys, and the
32-row batch boundary.

The small inner replay now builds an integer-key frequency table once.
The alternating join holdout used 6–13% less CPU, at 3.38–4.50× C,
and the ordered LIMIT control changed by at most 6%. Additional wire
checks covered bigint extrema and the fallback beyond 32 cached rows.

Count-only UUID filters can compare the field directly on a canonical
fixed-width tuple. UUID count CPU fell 25–28%, to 3.70–4.01× C, and all
three UUID count shapes allocated about 0.20 MB per query. The UUID join
and ordered LIMIT controls changed by less than 3%. Seventy-two wire
queries matched C across all comparison operators, reversed operands,
NULLs and pre-ALTER tuple layouts.

UUID filters can also reject canonical rows on the page when the caller
needs full row output. The alternating run reduced UUID join CPU by 7%
and allocation by 27%, at 3.93× C CPU. The initial slower int4 ordered
LIMIT control did not repeat. Thirty-six UUID output and join queries
agreed with C PostgreSQL.

Signed integer predicates now select the two-argument comparison
operator directly. Primary integer queries used 1–5% less CPU, and
integer join controls improved 1–4%. The C int4 samples varied between
legs, so the comparison uses the pooled C medians, giving 3.56–4.09× C
CPU across int4 and int8 primary queries. One hundred twenty wire
queries matched C across reversed operators, NULLs and bigint extrema.

Compiling a closure around each selected integer operator was tested and
reverted. It improved int4 view CPU by up to 4%, but the int8 cases
were flat or slower in the alternating sweep.

Eligible count-only scans now accumulate a tally per heap page. The
alternating run used 5–13% less CPU for direct and view counts, at
3.02–3.63× pooled C CPU. Join controls moved by at most 5%. Peak RSS
across the suites measured 3.35–4.02× pooled C. Wire checks matched
full-row filtering across pages with zero, some, and all rows qualifying.

The pre-tally profiles found most nested-view samples under the subquery
iterator, with heap visibility and tuple access consuming substantial CPU.
The varchar join still spends time decoding matched rows. The int8 ordered
LIMIT holdout spends about 29% in bounded heap replacement (inclusive)
and 14% in spill-size estimation (inclusive).

Bounded sort memory accounting now sizes the retained fields without
constructing a spill item for each candidate. Ordered LIMIT allocations
fell 17–29% and CPU fell 2–6% across all four types. The varchar case
measured 3.17× pooled C CPU. A regression checks that the direct charge
matches the charge for a constructed spill item.

Bounded heap replacement now uses the collector's backing vector and
computes the last parent position before descending the heap. Ordered
LIMIT CPU fell 7–14% across all four types in the alternating run, with
varchar at 3.09× pooled C CPU. Join controls changed by at most 5%.

Single-key bounded sorts now select the text or UUID comparator at
startup. UUID ordered LIMIT used 8% less CPU. Varchar used 1–3% less
and reached 2.93× pooled C CPU in both the broad sweep and a focused
38-sample repeat. Twenty-four wire queries matched C for text and UUID
ordering, NULL placement and varying limits.

The bounded-sort memory estimator now sizes a projected row and its
environment directly when both are vectors. Integer and UUID ordered
LIMIT CPU fell 2–4%. The initial varchar slowdown did not repeat in
the focused alternating run, which measured 11.81 ms versus 11.94 ms
and 2.87× pooled C CPU. The charge regression covers both row layouts.

Spill-memory accounting now rounds integer bit lengths to whole bytes
with a shift. Fixed-width ordered LIMIT CPU fell 1–3%. Varchar changed
by about 1%, and join controls stayed within 3%. The old and new memory
charges matched for 16,388 signed values near bit-length boundaries.

On x86-64, in-bounds 32-bit reads from simple octet vectors now use one
pinned load. Direct and view count CPU generally improved by up to 5%,
and integer joins by 4–9%. The initial int8 ordered LIMIT and varchar join
slowdowns did not recur in a focused alternating repeat. Unaligned loads
and invalid offsets were verified against byte-wise reads.

On x86-64, 64-bit page reads now share the bounds check and use one
pinned load. Direct and view int8 counts used 9–10% less CPU. The UUID
primary control was 4–5% slower in a focused repeat. In that repeat the
varchar ordered LIMIT case improved 2%, while the varchar join rose 4%.
The page-load regression covers unaligned and invalid offsets for both
word sizes.

A single pinned 16-bit load was tested and reverted. It helped the
varchar join but slowed both int4 view counts and int8 ordered LIMIT
by up to 5% in the alternating run. The new 16-bit unaligned and
invalid-offset regression remains useful for the retained byte reader.

Heap int4 and int8 readers now use signed pinned loads on x86-64. On a
mixed-sign view workload int8 CPU fell 15% and allocation fell from
0.59 to 0.20 MB. Int4 CPU fell 3% in the same workload. The ordinary
benchmark improved integer joins 3–5%, and direct and view integer
counts ranged from 7% faster to 1% slower. Signed extrema and unaligned
offsets were verified directly.

Count-only inner integer equality joins now pass the probe key through
identity view projections to eligible heap filters. The page predicate
checks the payload before the scan skips its SQL value conversion. In the
alternating holdout run, UUID join CPU fell 21% and varchar join CPU fell
17%. Median allocations fell from 819 to 491 KB for UUID and from 1,441 to
557 KB for varchar. Integer join CPU rose 1–4% and allocations stayed
flat. The holdout joins remain at 3.11–4.10× pooled C CPU. The Rove checks
cover key decoding for fixed and inline tuples, and wire checks cover
duplicate keys, NULLs, non-ASCII text, outer joins and computed projections.

Two octet-span comparison experiments were reverted after alternating
primary and holdout runs. Calling libc's memcmp slowed the varchar join
by 6% and the UUID join by 5%. Skipping equal 64-bit words helped the
UUID join by 4% but slowed varchar counts by 5–9% and its join by 5%.
An idle Linux process had 50 MiB resident from the saved Lisp core and
23 MiB in anonymous mappings before the benchmark fixture was installed.

The heap visibility reader now loads adjacent xmin and xmax fields as
one word on x86-64 and returns the two raw IDs separately. This keeps
the snapshot checks and avoids allocating a boxed 64-bit value for
large delete XIDs. A REPL check measured zero allocation in 100,000
high-XID visibility checks, compared with 3.2 MB when the combined word
was returned to the caller. The alternating run improved int4, UUID
and varchar primary queries by 1–7% and int8 by up to 3%. A focused
repeat put the int8 join and ordered LIMIT within 2% of baseline.

Single-key top-N comparisons now order fixnums directly. The integer
ordered LIMIT holdouts used about 10% less CPU and measured 3.55× C for
int4 and 3.80× C for int8. UUID and varchar ordered LIMIT changed by
about 2%. A regression compares the fast and general orderings for both
directions, explicit NULL placement, signed extremes and stable ties.
An alternating holdout with shuffled signed keys, duplicates and NULLs
used 5% less int4 CPU and 2% less int8 CPU. Allocation stayed flat
across the standard ordered LIMIT cases.
Fresh profiles attribute 16% of int8 and 25% of UUID time to replacing
the top-N heap root. Spill-item memory accounting takes about 11% of
the int8 profile.

Top-N root replacement now uses a bottom-up sift after the previous
replacement reached a leaf. The standard ordered LIMIT holdout used
7% less int4 CPU, 10% less UUID CPU and 9% less varchar CPU in the
alternating run. Int8 was flat in that run and improved 3% in a focused
repeat. Shuffled inputs ranged from flat to 4% slower. Workloads that
repeatedly replaced at the root or its child stayed within 2% of
baseline. Unconditional bottom-up replacement was rejected after
shallow placements regressed. A REPL stress check validated the
heap after 66,240 offers across 69 bounds and all four order modes,
including 6,197 changes between replacement strategies.

An eligible identity projection below a top-N sort now shares a
read-only vector between its projected values and its source environment.
This removed about 0.6 MB of allocation per ordered LIMIT query across
int4, int8, UUID and varchar. CPU fell 20–24% for fixed-width values and
7% for varchar in the alternating run. Memory accounting now measures
the shared vector once and charges for both serialized copies. That
saved a further 1–6% of CPU. Ordered LIMIT measured 2.58× C for int4,
2.89× for int8, 3.11× for UUID and 2.48× for varchar. Ten wire queries
matched C at 64 kB and 4 MB work memory, including aliases, computed
targets, reordered projections and NULL placement. A missing descriptor
width takes the ordinary projection path.
Shuffled and shallow-placement holdouts improved 23–27% for integers,
19–20% for UUID and 12% for varchar after both changes.

The resumable heap reader now reuses the immutable page's line-pointer
count for bounds checks. Count-only joins on canonical inline text
tuples read the demanded int4 or int8 key directly when the columns
between the key and text are fixed-width. Other layouts use the
ordinary decoder. The alternating suite improved primary CPU by
3–9% and the varchar join by 25%, to 3.04× C. Joins for int4, int8
and UUID measured 2.95–2.96× C. Separate layouts with the key before
text or after a fixed-width suffix improved about 25% with the key
decoder alone. The extra-varlena layout, NULL keys, non-ASCII text
and rows written before a column addition matched C results.

Inlining the line-pointer decoder at the resumable heap scan call site
cut primary CPU 6–17% across all four types. Those counts used
2.48–2.83× pooled C CPU, and all four joins used 2.55–2.79× in that sweep.
Pre-resolving sort columns was reverted after slowing the integer
ordered LIMIT cases. Charging UUID spill memory from its fixed byte
width improved UUID ordered LIMIT CPU by 6% in an alternating run.
Separate pinned sweeps still place UUID sort CPU on either side of 3×.

Reusing the existing compact SBCL build from P10 brought full-server
peak RSS to 68–72 MiB from 84–88 MiB with the same application code.
With a 2 MiB allocation threshold between GCs the compact server
peaked at 63–66 MiB, or 2.58–3.03× pooled C peak RSS. The smaller
threshold raised ordered LIMIT CPU to 3.07× for int4 and 3.42× for
UUID, so it does not meet both targets together.

A fresh compact-runtime sweep after the catalog and deparser fixes
measured 2.36–2.99× C CPU across all primary and holdout cases at 7 MiB
between GCs. Fixed-width peak RSS was 67–68 MiB, or 3.12–3.21× C.
At 2 MiB, peak RSS was 63–66 MiB, but UUID's ordered LIMIT and join
medians exceeded the CPU target. The joint target remains open.

Keeping the identity projection's vector in the top-N heap removes a
per-input cons. The sorter forms the projected/source pair when it
emits or spills the row and charges for both serialized copies. Median
allocation per ordered LIMIT fell by 181–225 kB across the four types.
In a fresh pinned sweep at 7 MiB between GCs, all eight holdout CPU medians
were 2.29–2.93× C. UUID primary scans were 3.18–3.21× C, and fixed-width
peak RSS was 3.13–3.25× C. At 3 MiB, UUID ordered LIMIT was 3.23× C
CPU and the largest peak RSS ratio was 3.08×. At 2 MiB, the largest
peak RSS ratio was 3.04× and UUID ordered LIMIT was 3.44× C CPU.

The top-N collector now retains the scan's immutable source identities
with bare rows and takes the direct key path for single-key ordering.
UUID comparison skips equal native words on 64-bit SBCL and compares
the first differing octet in unsigned order. Alternating runs at 2 MiB
between GCs lowered shared-prefix UUID ordered LIMIT CPU from 5.50–5.52 ms
to 5.19–5.27 ms. A shuffled, dispersed UUID holdout used 2.84–2.94 ms,
compared with 2.96–3.03 ms before the comparator change and 0.68–0.70 ms
for C. At 3 MiB, the standard shared-prefix UUID sort used 2.48× C CPU,
with peak RSS still reaching 3.07× C on int4.
Process high-water sampling at the 3 MiB threshold put the int4 peak at
63.7 MiB during fixture ANALYZE and the UUID peak at 64.7 MiB at the
same stage. The varchar fixture reached 69.5 MiB during ordered LIMIT.

Fixture profiling found avoidable copying in integer tokenization and
ANALYZE. The lexer now parses validated integer spans in the original
statement, with a temporary string only for embedded separators.
ANALYZE copies a tuple slice only when it admits or replaces a
reservoir entry, while it still counts every visible tuple. Across the
four types, measured allocation fell by 67–107 kB per 500-row INSERT
and by 0.68–2.31 MB per ANALYZE. The compact-runtime sweep at 3 MiB
measured 2.17–2.78× C CPU on the eight holdouts. Fixed-width process
peak RSS reached 3.09× C, and the highest primary CPU median was
3.04× C for the direct UUID count.

The 72 MiB benchmark heap cap exhausted SBCL during the physical-reader
suite's large INSERT. The same application core passed the full suite
with a 1 GiB heap cap. At that cap and a 3 MiB GC threshold, the P11
benchmarks peaked at 89–97 MiB (3.74–4.31× C), and CPU medians ranged
from 2.22× to 3.06× C. Treat the 72 MiB results as constrained benchmark
measurements.

Simple query frames now use compact strings for validated ASCII input.
Decoding and parsing a 1 MiB ASCII INSERT allocated 2.9 MB in the REPL,
down from 9.1 MB. ASCII, UTF-8 and multi-statement wire cases matched C.
The physical-reader suite passed with a 128 MiB heap cap. At 96 MiB it
passed the large INSERT and both replay crash/restart checks, then
exhausted the heap during standby shutdown. At 128 MiB with a 3 MiB GC
threshold, all 20 primary and holdout CPU medians were 2.23–2.82× C.
The largest peak RSS ratio was 3.09× C, on the UUID primary case.
Lowering the threshold to 2.25 MiB brought the largest RSS ratio to
3.03× C, with UUID primary CPU reaching 3.10× C. At 2.5 MiB the maxima
were 3.08× C RSS and 3.07× C CPU. These sweeps leave the joint target open.

The lexer now reuses the fixed punctuation spellings. In the REPL, this
saved about 80 kB per 500-row INSERT tokenization. The regression test
checks token text and positions around a leading-dot numeric literal.

`view-performance.py --suite holdout --shuffled` permutes the insertion
order for every type and spreads UUIDs across their range. It checks the
same result counts before timing. A direct sort-key slot experiment was
reverted after shuffled UUID CPU regressed in the alternating run. With
the retained implementation, shuffled ordered LIMIT used 4.41× C CPU for
UUID and 4.81× for varchar(127). Allocation profiles attributed about 84%
of UUID samples to row and UUID decoding, and 89% of varchar samples to
tuple deformation and string decoding.

UUID decoding now copies simple octet vectors directly with SUBSEQ.
The copied UUID owns its bytes. At a 2.25 MiB GC threshold, alternating
runs reduced UUID ordered LIMIT CPU from 5.20–5.22 ms to 5.01–5.11 ms
on ascending input and from 2.84–2.90 ms to 2.71 ms on shuffled input.
The shuffled case still used 3.93–3.94× C CPU. Eight UUID wire sorts
matched C across 64 kB and 4 MB work memory.

Eligible identity scans now deform into a reusable row vector. The top-N
heap takes ownership on admission and returns the evicted vector to
the scan. After a spill transition, external-run buffering copies the
borrowed vector before the next pull. This cut median allocation by
0.56–0.59 MB per bounded query across int4, int8, UUID, and varchar(127)
in both insertion orders. The alternating runs improved UUID CPU by
17–20% on ascending input and 28–30% on shuffled input. The integer
and varchar CPU medians varied by up to 5% in either direction.

At the 128 MiB heap cap and 2.25 MiB GC threshold, the primary suite
used 2.48–2.94× C CPU and up to 2.98× C peak RSS.
The ordered holdout used 2.16–3.00× C CPU and up to 2.98× C
peak RSS. Shuffled UUID ordered LIMIT used 2.90–2.91× C CPU, while
shuffled varchar ordered LIMIT used 4.87–5.02×. The physical-reader and
transactional catalog suites passed at this configuration.

An exact identity scan can now reject canonical ASCII text or fixed
UUID rows at the page reader once a single-key top-N heap fills. The
cutoff uses the worst retained key and the arrival-order tie rule.
NULLs, unsupported tuple layouts, and non-ASCII text still use the
ordinary decoder. A spill transition clears the cutoff before the
next scan pull. The wire fixture fills the heap with short rows before
introducing wider rows and Unicode, and checks the results with 64 kB
and 4 MB work memory.

The compact benchmark core was built with `--heap-mib 128
--gc-threshold-kib 2048`. Two pinned sweeps over all 28 primary,
ordered holdout, and shuffled holdout cases reached at most 2.92× C
median CPU. Shuffled bounded UUID used 1.55–1.57× C CPU at 0.26 MB
allocated per query. Shuffled varchar used 1.70–1.73× C CPU at 0.43 MB.
Peak RSS still reached 3.10× C on int4. A separate int4 trace put the
high-water mark at 64,536 KiB during the fixture INSERTs, before ANALYZE
and the view queries. The joint target remains open on RSS.

An indexed lexer buffer reduced allocation in a REPL INSERT probe, but
raised process peak RSS in alternating server runs and was reverted.
Literal INSERT batches now reuse value and tuple-layout vectors when
there are no foreign-key probes. The encoded tuples own their bytes,
and foreign-key batches still retain per-row values and varlena data.
Median allocation fell by 90–113 kB per 500-row INSERT across all four
types. A 120 MiB heap with a 2.125 MiB GC threshold passed the physical
reader suite and peaked at 3.06× C RSS. The same sweep reached 3.18× C
CPU. A 112 MiB heap completed both crash/restart checks, then exhausted
the heap while verifying a retained WAL extent during standby shutdown.

Retained WAL checksum verification now continues the CRC over four
zero bytes after hashing the prefix, avoiding a full-size temporary
extent copy. The retained payload still has independent storage.
At a 2 MiB GC threshold both builds passed physical replay with a
112 MiB heap. At 104 MiB the earlier build exhausted the heap during
standby shutdown and the new build passed. With the latter configuration,
peak RSS reached 3.05× C and ordered UUID LIMIT reached 3.50× C CPU.
The shuffled holdout medians all stayed at or below 2.63× C CPU.

The page cutoff now pauses for 64 rows after eight comparable rows
in a row pass it, then checks again. Paused comparisons use the
ordinary decoder and the heap still decides whether each row qualifies.
At a 104 MiB heap cap and 2 MiB GC threshold, alternating runs lowered
ordered UUID LIMIT from 3.30–3.41× C CPU to 3.09–3.19×.
Shuffled UUID and varchar LIMIT medians stayed below 1.79× C, and
int4 peak RSS reached 3.07× C. Physical replay passed at this setting.
Replay exhausted the heap during standby shutdown at the same cap
with a 2.125 MiB GC threshold. The joint target remains open.

Retained-WAL publication can validate a borrowed extent payload from
its fresh file image. Hashing that displaced slice uses the existing
span kernel. A 1 MiB slice matched the direct span checksum with zero
reported allocation in the REPL probe. Restartpoint reconstruction
reuses an exact anchor when the checked spool records agree, and builds
a fresh prefix at the first mismatch.

Physical replay passed with a 104 MiB heap cap at both 2 and 2.125 MiB
GC thresholds. At 2.125 MiB, the 28-case sweep reached 3.01× C peak RSS
and 3.19× C median CPU. At 2 MiB the ordered holdout stayed below 2.91×
CPU, while the direct UUID count reached 3.33×. Specializing the UUID
heap comparator was reverted after the gain failed to repeat. The
104 MiB replay run at 2.1875 MiB between collections failed, and the
joint 3× target remains open.

On x86-64, canonical UUID filters now compare the first octet before
loading the two words of a validated heap span. The word comparison
preserves unsigned byte order and avoids decoding a SQL UUID.
The bytewise comparator handles other architectures. The direct filter
matched C for 216 queries spanning all six operators, both operand
orders, NULLs, and rows written before a column addition.

At a 104 MiB heap cap with a 2 MiB GC threshold, two complete sweeps
reached exactly 3.00× C peak RSS. Every CPU median was within the
target except ordered UUID LIMIT, at 3.05–3.10× C. Both attempts to
change the heap comparator were reverted after their end-to-end runs
failed to improve that case consistently. Physical replay passed at
the selected setting. A 2.0625 MiB threshold at the same heap cap
exhausted the heap during standby shutdown. The joint target remains
open on ordered UUID CPU.

For eligible fixed-width identity scans with a single sort key, the
top-N heap now uses a conservative upper bound for the retained rows'
spill charge. The bound includes NULLs and the serialized row metadata.
If the bound reaches work_mem, per-item charging determines when to spill.
At the same 104 MiB cap and 2 MiB GC threshold, ordered UUID LIMIT used
at most 2.78× C CPU across two sweeps. Occasional varchar CPU and int4
peak RSS misses remained.

At 1,856 KiB between collections, three sweeps of 28 comparisons reached
2.984× C peak RSS. All CPU medians were within 3× except the ascending
varchar join, which ranged from 2.98× to 3.55× C. The same join ran at
2.78× C in isolation. In the interleaved allocation run, the preceding
ordered LIMIT allocated 2.06 MB per query and the join allocated 0.56 MB.
Physical replay, including both crash points and standby shutdown,
passed at this heap cap and threshold.

The benchmark now alternates which engine runs first in each sample
while preserving the query order within each engine. At 104 MiB and
1,856 KiB between collections, all paired CPU medians stayed below
2.78× C. Int4 peak RSS reached 3.07× C. The allocation pass is measured
separately and reports 2.03 MB for varchar LIMIT and 0.59 MB for the join.

Validation-only retained WAL scans can borrow each record's payload
from the private raw record buffer. Scans that pass records to an
observer retain independent payload storage. The physical replay suite
passed with a 102 MiB heap cap and a 1,856 KiB GC threshold after this
change. At that setting, one complete paired sweep stayed within 3×
for both CPU and peak RSS. Another reached 3.69× CPU on the ascending
varchar join and 3.02× peak RSS on the shuffled int4 holdout.

Final retained WAL publication skips copying a prefix when the scan
has no group left to start. This allowed the physical replay suite to
finish with a 100 MiB heap cap at the same threshold. Two paired sweeps
at that setting reached 2.72× C CPU and 3.021× C peak RSS. The int4
RSS high-water mark was established during data and view setup.

The 100 MiB preloaded core at a 1,664 KiB GC threshold passed physical
replay, including standby shutdown. Three paired sweeps each covered
28 comparisons at 31 samples per engine. All CPU medians were at most
2.655× C. Two sweeps were within the 3× RSS target in every case, with
maxima of 2.9965× and 2.9951×. In the remaining sweep seven int4 or
int8 comparisons exceeded the target, reaching 3.014×. Absolute Lisp
peak RSS was at most 66.9 MiB across these runs.
In a separate allocation sweep, per-query medians ranged from 164 to
262 kB in the primary suite, 229 kB to 2.03 MB in the ordered holdout,
and 249 to 557 kB in the shuffled holdout.

To reproduce the setting, use `t/build-performance-core.py` with a
matching compact SBCL executable and core directory, `--heap-mib 100`,
and `--gc-threshold-kib 1664`. Set `SBCL` to the generated launcher
and run the primary, ordered holdout, and shuffled holdout suites with
`--samples 31 --skip-allocation` on a single pinned CPU. Save each suite
to a separate log so the ordered and shuffled comparisons stay distinct.

#### View costs after ready

Three sweeps used the standard pinned SBCL runtime, C PostgreSQL 20devel
and CPU 6. Run `t/view-performance.py --postgres-bin "$bin" --rows 12000
--samples 31 --skip-allocation` for the primary suite, then add
`--suite holdout` and finally `--suite holdout --shuffled`. Each type
starts a fresh server pair. Ready RSS comes from each connected server
before the first CREATE TABLE. The peak covers setup, warmup and queries.

Each column reports its maximum across the three sweeps. Ratios were
computed within each pair before taking maxima. Primary CPU ratios of
medians follow direct / view / nested order. Holdouts show bounded
ORDER BY / join. Memory columns show MiB for C / Lisp.

| Suite and key | CPU | Ready | Peak | Growth | Growth ratio |
|---|---|---|---|---|---|
| primary int4 | 2.14 / 2.20 / 2.30 | 14.1 / 155.2 | 20.4 / 156.7 | 6.3 / 1.6 | 0.26 |
| primary int8 | 2.11 / 2.22 / 2.36 | 14.1 / 155.0 | 21.1 / 156.5 | 7.0 / 1.5 | 0.22 |
| primary UUID | 2.31 / 2.35 / 2.47 | 14.0 / 155.1 | 20.9 / 156.6 | 6.9 / 1.6 | 0.23 |
| primary varchar(127) | 2.80 / 2.99 / 3.33 | 14.1 / 155.2 | 25.1 / 168.8 | 11.1 / 13.8 | 1.26 |
| ordered int4 | 1.83 / 2.34 | 14.2 / 155.1 | 20.3 / 156.6 | 6.3 / 1.5 | 0.25 |
| ordered int8 | 1.92 / 2.39 | 14.2 / 155.2 | 21.0 / 156.7 | 6.9 / 1.5 | 0.22 |
| ordered UUID | 2.37 / 2.63 | 14.1 / 155.2 | 21.2 / 177.7 | 7.1 / 22.5 | 3.31 |
| ordered varchar(127) | 4.32 / 3.07 | 14.2 / 155.2 | 25.2 / 190.8 | 11.1 / 35.6 | 3.29 |
| shuffled int4 | 2.00 / 2.18 | 14.1 / 155.1 | 20.3 / 156.6 | 6.2 / 1.5 | 0.25 |
| shuffled int8 | 2.27 / 2.25 | 14.1 / 155.0 | 21.1 / 156.6 | 6.9 / 1.6 | 0.23 |
| shuffled UUID | 1.51 / 2.26 | 14.2 / 155.1 | 21.0 / 160.9 | 7.0 / 5.9 | 0.86 |
| shuffled varchar(127) | 2.12 / 3.18 | 14.1 / 155.2 | 25.2 / 177.6 | 11.3 / 22.5 | 2.05 |

All 63 non-varchar CPU comparisons passed. Varchar missed on all
three nested counts, all three ordered LIMITs, one ordered join and
all three shuffled joins. Ordered UUID and varchar exceeded the RSS
growth limit in every sweep. Lisp peaks after warmup were at most
156.9 and 157.2 MiB respectively. The excess came during the 31
measured repetitions. All other pairs met the growth target.

Separate EXPLAIN runs found sequential scans on both engines. C pulled
up the simple views. Lisp retained Subquery Scan nodes and pushed the
payload filter down to the scan. Both applied the bucket filter above
the limit. C used merge joins and Lisp used nested loops against the
three selected buckets. In three allocation samples per phase, median
Lisp bytes per bounded query fell from 823,648 to 294,784 for UUID
and from 2,070,528 to 431,216 for varchar when insertion order was
shuffled. Join allocations stayed near 524 and 589 kB respectively.

Repeating only the ordered LIMIT on fresh servers reproduced the
varchar gap at 4.02× CPU and 3.30× growth. The isolated join measured
2.96× CPU and 1.22× growth. UUID reached 1.53× growth for LIMIT and
0.22× for the join in isolation. Keep both phases in the same process
for qualification. Ascending input replaces every retained minimum
after the first 128 rows of this descending sort. Profile reuse of
evicted row payloads and check that a spill cannot retain a buffer
the scan will overwrite.

#### Bounded sort and ASCII validation

The identity scan can reuse the string or UUID in a rejected or evicted
row once the top-N heap is full. A non-NULL catalog missing value makes
that column ineligible. A spill clears the cutoff before subsequent
shallow row copies enter run buffers. For bounded varchar columns the
spill estimate allows four bytes per character and covers the actual
catalog missing value. The sorter still charges individual items when
the bound could reach work_mem. Compact strings skip equal whole words
and compare the remaining characters in order.

An initial per-row eligibility check saved allocation but slowed ordered
UUID by 11%. Preparing a private fixed-layout reader and specializing
the UUID copy brought the alternating median from 4.02 to 3.91 ms.
Eight alternating batches of ten ordered varchar queries per version
measured 9.54 ms before and 6.33 ms after the combined changes. The
corresponding shuffled pair went from 1.87 to 1.72 ms.

The first three paired sweeps then met all memory limits. Five of 84
CPU comparisons remained above 3×. On x86-64 the ASCII test now checks
four words per iteration, overlapping the final group so that it ends
exactly at the span boundary. Like PostgreSQL's `pg_utf8_verifystr`,
it checks a complete chunk before falling back. This predicate checks
the high bits only. Zero-byte policy stays with each caller. In separate
alternating trials the ordered varchar nested count fell 7%, the shuffled
join fell 5.5%, and nested counts on 32- and 250-byte strings fell 1.6%
and 4.1%. The eight-byte holdout continued to use the scalar loop.

Repeating the [same three sweeps](#view-costs-after-ready) gave the
following maxima. Primary CPU order is direct / view / nested. Holdouts
show bounded ORDER BY / join. Memory columns show MiB for C / Lisp.

| Suite and key | CPU | Ready | Peak | Growth | Growth ratio |
|---|---|---|---|---|---|
| primary int4 | 2.164 / 2.206 / 2.324 | 14.2 / 155.2 | 20.4 / 157.2 | 6.4 / 2.0 | 0.32 |
| primary int8 | 2.388 / 2.581 / 2.472 | 14.0 / 155.1 | 21.0 / 156.9 | 7.1 / 2.0 | 0.29 |
| primary UUID | 2.252 / 2.306 / 2.383 | 14.2 / 155.3 | 21.2 / 157.0 | 7.1 / 1.8 | 0.25 |
| primary varchar(127) | 2.622 / 2.860 / 3.053 | 14.2 / 155.2 | 25.1 / 169.0 | 11.0 / 14.0 | 1.29 |
| ordered int4 | 1.895 / 2.387 | 14.0 / 155.1 | 20.3 / 156.8 | 6.4 / 1.6 | 0.26 |
| ordered int8 | 2.009 / 2.324 | 14.1 / 155.1 | 21.2 / 156.8 | 7.1 / 2.0 | 0.28 |
| ordered UUID | 2.228 / 2.369 | 14.0 / 155.3 | 21.3 / 160.2 | 7.2 / 5.0 | 0.71 |
| ordered varchar(127) | 2.682 / 2.984 | 14.2 / 154.9 | 25.3 / 175.1 | 11.2 / 20.2 | 1.80 |
| shuffled int4 | 2.114 / 2.224 | 14.0 / 155.1 | 20.4 / 156.6 | 6.3 / 1.6 | 0.25 |
| shuffled int8 | 2.358 / 2.195 | 14.0 / 154.9 | 21.1 / 156.9 | 7.1 / 2.0 | 0.29 |
| shuffled UUID | 1.529 / 2.117 | 14.0 / 155.1 | 21.1 / 159.9 | 7.2 / 5.0 | 0.70 |
| shuffled varchar(127) | 1.758 / 2.844 | 14.2 / 155.2 | 25.3 / 174.8 | 11.1 / 19.8 | 1.81 |

All 36 paired growth ratios were below 2×. Of 84 CPU comparisons,
83 passed. In the third sweep the nested varchar count took 1.443 ms
against 0.473 ms in C. The first two sweeps passed. Keep the three
sweeps together when deciding whether the CPU gap has closed.

Allocation measurements on separate fresh servers showed 229,280
bytes per ordered UUID LIMIT and 360,288 for varchar, down from
823,648 and 2,070,528. All 56 wire comparisons matched C for ascending
and descending sorts at 64 kB and 4 MB, with and without OFFSET. The
no-offset queries selected top-N. At 64 kB the variable-width tests
confirmed actual external runs, including mixed UTF-8. At 4 MB no
bounded query wrote a run. A separate ADD COLUMN check verified that
subsequent replacements preserved the original missing value.

After the [Sync and iterator changes](BENCHMARKING-probes.md#sync-and-resumable-plans), three
more 31-sample sweeps on 12,000 rows again passed 83 of 84 CPU comparisons.
The ordered varchar join measured 2.936×, 3.078× and 2.950× C. The shuffled
join stayed within 2.737×. The nested varchar count reached 2.981×.
All 36 growth ratios stayed below 2×, with a maximum of 1.823×.
Across the fresh server pairs C started at 13.8–14.2 MiB and peaked at
20.1–25.3 MiB. Lisp started at 154.6–155.2 MiB and peaked at 155.8–174.6
MiB. Growth ranged from 5.9 to 11.2 MiB for C and 1.2 to 19.7 MiB for Lisp.
