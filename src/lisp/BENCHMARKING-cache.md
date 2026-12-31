# Page caching, transaction state and wire protocol

[Benchmarking guide](BENCHMARKING.md) · [Performance TODO](TODO-performance.md)

## P08 million-row checkpointed fixtures

The [directory comparison](BENCHMARKING-probes.md#p08-shared-directory-sizing)
could not finish the million-row load. Run
`python3 -B t/varchar-point-read.py --reference-bin "$PG_C_BINDIR" --checkpoint-batches 100 --pipeline-depth 32`
from this directory. This requests a checkpoint on both engines
after every 50,000 rows except at the end, 19 times in all.
[PostgreSQL](../backend/access/transam/xlog.c) and
[pg-lisp](backend/storage/wal-recycling.lisp) can then recycle WAL
before the next group. Leave the interval at zero for the original
setup. Keep the two fixtures separate. Loading affects peak RSS
but falls outside the timed read batches.

At `456dab649f1`, pin the server and client together on CPU 6
for varchar at depth 32. Use CPU 9 for bigint at depth 32 and
serial varchar, starting fresh for each. Check literal and prepared
index access, rows and completion tags. Run five 20,000-probe samples
per outcome. Use process CPU seconds for both engines, including GC
within the measured call. Table entries give hits / misses, with
median paired ratios for CPU and elapsed time. These supplemental
measurements leave Suite v1 unchanged.

| Key and depth | CPU vs C | Elapsed vs C | Lisp bytes/read | GC ms/batch |
|---|---:|---:|---:|---:|
| varchar(127), 32 | 1.920 / 1.529 | 1.450 / 1.244 | 6,458 / 1,881 | 39 / 1 |
| int8, 32 | 2.000 / 2.200 | 1.316 / 1.326 | 1,828 / 1,750 | 1 / 1 |
| varchar(127), 1 | 1.766 / 2.085 | 1.154 / 1.539 | 6,459 / 1,881 | 38 / 2 |

| Key and depth | Ready KiB C / Lisp | Peak KiB C / Lisp | Growth KiB C / Lisp |
|---|---:|---:|---:|
| varchar(127), 32 | 14,652 / 159,724 | 165,560 / 592,772 | 150,908 / 433,048 |
| int8, 32 | 14,716 / 159,708 | 91,580 / 379,516 | 76,864 / 219,808 |
| varchar(127), 1 | 14,512 / 159,760 | 165,420 / 602,580 | 150,908 / 442,820 |

For varchar at depth 32, alternate the old 2,048 and current 16,384
directory sizes on one server for six pairs. Reset clean pages
under lock while idle, warm the random sequence and each outcome,
then measure scheduler CPU and allocation without forced collection.
All 14,336 resident slots filled. The larger directory exposed 3,995
pages after hits versus 1,585. Published vectors stay immutable on
eviction, so hit allocation grew from 3,927 to 6,451 bytes/read.
Median GC CPU rose from 19 to 142 ms. Hits lost 6/6 CPU pairs
(+29.19%), misses lost 4/6 (+3.37%). This regression escaped the
50,000-row controls where the working set fit in cache.

### Publication under eviction pressure

[PostgreSQL's replacement strategy](../backend/storage/buffer/freelist.c)
uses a page's usage count to protect frequently reused buffers.
Here the cost comes from losing the ability to reuse a vector
on eviction. Leave replacement order alone. When the cache is full,
record the first locked hit in a bit per resident slot and publish
on the second. With room left, continue sharing on the first hit.
Reset the bit whenever a page enters a slot. The default bit vector
uses 1,792 bytes of payload. Reader validation, pinning and the
lifetime of published pages stay unchanged.

Repeat the six alternating comparisons with the large directory in
both arms, switching only the admission rule on a live server.
Hits won 6/6, reducing CPU 13.86%, elapsed 8.69% and allocation
42.38% (6,453 to 3,718 bytes/read). Misses split 3/6, with CPU
down 0.11% and allocation down 5.42%. The count of published pages
after hits fell from 3,995 to 1,218.

On the compiled candidate, alternate the production check with
unconditional admission. Force GC outside each measurement as in
the fresh driver. At depth 32, varchar hits won 5/6 (CPU −5.47%,
elapsed −3.43%, allocation −42.37%, GC CPU 43.0 → 23.6 ms).
Misses won 2/6 (+3.25%, +3.23%, −5.46% respectively). Bigint
split 3/6 on hits (+0.51% CPU) and 3/6 on misses (−3.09% CPU).
It held 9,224 pages after each batch, below the pressure threshold.

Repeat the fresh measurements with the admission change. These
runs include host variation. In particular bigint hit CPU jumped
from 0.32 to 0.56 seconds between the second and third samples
with unchanged bytes per read. Keep all samples.

| Key and depth | CPU vs C | Elapsed vs C | Lisp bytes/read | GC ms/batch |
|---|---:|---:|---:|---:|
| varchar(127), 32 | 2.400 / 1.947 | 1.788 / 1.425 | 3,802 / 1,879 | 24 / 2 |
| int8, 32 | 3.333 / 2.400 | 2.002 / 1.395 | 1,828 / 1,750 | 2 / 2 |
| varchar(127), 1 | 1.047 / 1.099 | 0.847 / 0.945 | 3,802 / 1,879 | 23 / 1 |

| Key and depth | Ready KiB C / Lisp | Peak KiB C / Lisp | Growth KiB C / Lisp |
|---|---:|---:|---:|
| varchar(127), 32 | 14,776 / 159,720 | 165,644 / 590,876 | 150,868 / 431,156 |
| int8, 32 | 14,520 / 160,376 | 91,524 / 380,688 | 77,004 / 220,312 |
| varchar(127), 1 | 14,700 / 159,640 | 165,804 / 568,672 | 151,104 / 409,032 |

Across the three fresh fixtures, CPU passes at 3× went from 30 to
27/30 pairs and six to five of six medians. At 2× they went from
19 to 17 pairs and four to three medians. Both runs passed 30/30
growth pairs at 3× and none at 2×. Keep the allocation saving and
the repeated same-server hit win. Neither the serial speedup nor
the pipelined slowdown against C measures the policy in isolation.
At depth 32, median Lisp CPU per varchar batch rose from 0.48 to
0.59 seconds for hits and 0.26 to 0.36 for misses. Serial hits
changed from 1.36 to 1.35 seconds while C rose from 0.76 to 1.28.
Serial misses fell from 1.71 to 1.01 seconds on Lisp and rose
from 0.66 to 0.92 on C.

Repeat the [four-client controls](BENCHMARKING-probes.md#p08-shared-directory-sizing)
at 50,000 rows on CPUs 5, 7, 10 and 12 in both startup orders.
The candidate won 45/100 with paired CPU up 1.18%, elapsed up
2.67% and allocation flat. CPU passes changed from 81 to 78 at
3× and zero to six at 2×. Both builds passed nine of ten medians
at 3×. Bigint misses went from 3.121 to 3.369×. Varchar split
10/20 and passed all 20 at 3×. All candidate RSS growth pairs
met 2×. Maximum absolute peaks for C / parent / candidate were
48,668 / 197,648 / 197,680 KiB, with maximum growth of
34,348 / 37,144 / 37,224 KiB, using per-backend maxima for C.

The [retirement test](t/rove/wal-dirty-page-tests.lisp) initially
expected the publishing reader to skip the borrow after a rewrite.
It now checks that this reader still borrows, then the next reader
uses the immutable entry without borrowing. Strict compilation,
portal snapshots, 2,639 unit tests and 1,178 legacy checks passed.

Local archive `../pg-ha-artifacts/pg-wide-cache.mR0wbN` includes
the commands, raw measurements, boundary checks and report script.

### Second chance for published pages

At `19694c1ad44`, repeat the three million-row fixtures above. While
the cache is full, [the sweep](backend/storage/smgr.lisp#L390) can
spend the repeat-hit bit on a published page to pass it over once.
Only a locked hit at capacity can set the bit again. Prefer an
unmarked or private page since a private victim can donate its vector.
Skip borrowed pages without touching the bit. Remember the first
eligible slot so even a fully marked cache takes at most one lap.
Compare [StrategyGetBuffer](../backend/storage/buffer/freelist.c#L255),
which decrements usage counts while skipping pins.

On CPU 6 alternate the old and new victim functions for six pairs,
resetting the directory and warming before each arm. Verify 20,000
reads before timing each batch. Run four more pairs with a second
hit and miss batch before each reset. Collect before each timing.
Across the 28 varchar comparisons the new sweep won 21, with median
CPU down 5.73%, elapsed down 4.17% and allocation down 10.83%.
The first six hit pairs saved 12.69% allocation, the six misses 8.98%.
On the second cycle the savings were 14.78% and 8.04%.

Bigint on CPU 12 won 0/6 hits and 2/6 misses (+2.39% and +0.96%
CPU, allocation flat). It fit in cache. A separate instrumented
candidate on CPU 1 saw 10,743 free-slot selections and zero full
sweeps from loading through the last miss batch.

Fresh builds include the original runs on CPU 9 for bigint and serial
varchar and CPU 6 for pipelined varchar. Each cell gives hits / misses.
Use process CPU ticks for threshold comparisons. Subtracting floating
point seconds had put three exact 2× baseline ties just over the line.

| Key and depth | Parent CPU vs C | New CPU vs C | New elapsed vs C | New bytes/read | New GC ms |
|---|---:|---:|---:|---:|---:|
| bigint, 32 | 2.000 / 2.125 | 1.333 / 3.300 | 0.995 / 2.188 | 1,828 / 1,750 | 1 / 2 |
| varchar, 32 | 1.720 / 1.800 | 1.667 / 1.857 | 1.339 / 1.361 | 3,090 / 1,874 | 7 / 1 |
| varchar, 1 | 1.962 / 2.345 | 1.512 / 2.132 | 0.972 / 1.261 | 3,090 / 1,874 | 6 / 2 |

CPU pairs at 3× fell from 30 to 27/30 and at 2× rose from 17 to 21.
The three misses were bigint misses. Query backend scheduler CPU
rose from 247 to 624–660 ms across that series with 8,214–8,221
minor faults per sample. GC took at most 4 ms and C CPU fell from
240 to 100 ms. The cause of that variation remains unresolved.

All 30 growth pairs on each build met 3× and none met 2×. Maximum
peak / growth in KiB was 596,712 / 436,392 for the parent and
588,416 / 428,696 for the candidate. C reached 165,512 / 150,856
and 165,448 / 150,916 respectively. In separate parent traces,
bigint peaked at 189,444 KiB after setup, 298,844 after warmup and
379,560 after the first forced full collection. Varchar went from
403,948 to 578,740 during warmup and stayed at that peak.

Repeat the 50,000-row four-client controls in both startup orders
with the same CPU placement as above. The candidate won 44/100 CPU
pairs, median CPU rose 1.12%, elapsed rose 1.64% and allocation was
flat. CPU passes fell from 93 to 72/100 at 3× and held at six at
2×. Passing CPU medians fell from ten to seven. Bigint hits and
misses reached 3.029× and 3.182× and UUID misses 3.002×. All 100
candidate growth pairs passed 2×. Peak / growth reached 197,772 /
37,152 KiB for the parent, 197,560 / 37,164 for the candidate and
48,864 / 34,352 for C using per-backend maxima.

In a separate four-client trace, load each type, warm and check one
hit batch and one miss batch. Across all five types, `count4.log`
records 2,760 free-slot choices and zero full sweeps. Retain the
change for the repeated savings under pressure. The smaller controls
provide no evidence of an eviction cost and their CPU gaps remain open.

Keep compilation caches separate from integration tests. Two earlier
50-pair blocks overlapped live code reloads in shutdown and physical
replay, raising some candidate ready readings from about 160,000 KiB
to 237,172–243,056. Those blocks passed 41 and 46 CPU pairs at 3×
and 30 and 40 growth pairs at 2×. Archive them separately. Replay
initially stopped during compilation at the retired control check.
It passed in a fresh workspace. Shutdown, strict compilation, portal
snapshots, 2,646 unit tests and 1,178 legacy checks also passed.

In `../pg-ha-artifacts/pg-wide-cpu.Lxb7Op`, run `python3 summary.py`,
`python3 report.py bigint wide serial cbigint cwide cserial`,
`python3 paired.py trialv.jsonl triali.jsonl`, `python3 repeats.py steady.jsonl`,
`python3 stages.py` and `python3 controls.py isolated.jsonl reverse4.jsonl`.
The comparison scripts use `small` for the original sweep. Both arms
have the same capacity. Keep these diagnostics separate from Suite v1.

## Clean pages for demand reads

This trial raised the [storage manager](backend/storage/smgr.lisp) limit
to 2,048 clean pages (16 MiB of page data when full). The
[million-row trials](#million-row-index-working-sets) increased it further.
Use a fresh server for comparisons. Reloading a defvar preserves the
running image's previous limit.

[Heap initscan](../backend/access/heap/heapam.c) considers a bulk-read
strategy above a quarter of shared buffers. With 2,048 slots the
[sequential scan](backend/executor/exec_scan_iterator.lisp) uses that threshold
of 512 blocks for private scratch on misses. It can still borrow hits.
WAL publication checks total clean occupancy against the same 512-page
limit, both before transfer and under the lock for each admission.
Smaller configured capacities cap both thresholds. The
[boundary test](t/rove/wal-dirty-page-tests.lisp) exercises page 513.
On a 6,000-row heap with 1,000-byte bodies, 35 publication checks
accepted and nine declined. After clearing clean pages, a sum over
858 blocks left occupancy at zero. Indexed probes checked 858 bodies
and left 877 pages resident. Both sums returned 17,997,000.

To isolate capacity, alternate 512 and 2,048 pages in ABBA order four
times on one server per type. Clear the cache and warm with 4,096
prepared reads before each measured 12,288 probes at depth 32 on
50,000 rows. The table gives median server CPU changes and allocation
savings per probe. Process read calls include sockets and cached file
reads. They do not measure physical device I/O.

| Key | CPU hit / miss | Bytes saved hit / miss | Read calls for hits, old → new |
| --- | ---: | ---: | ---: |
| int4 | +0.3% / +1.1% | 1 / 0 | 12,673 → 12,673 |
| int8 | +0.9% / +0.6% | 0 / 0 | 12,673 → 12,673 |
| UUID | −3.5% / +0.5% | 43 / 1 | 16,485 → 12,673 |
| varchar(127) | −11.8% / −7.9% | 219 / 75 | 31,327 → 12,673 |
| multibyte varchar | −13.1% / −7.2% | 220 / 75 | 31,557 → 12,673 |
| 127-byte text | −5.2% / −9.7% | 170 / 95 | 33,688 → 19,575 |

With 156,000 probes per profile at depth 32, inclusive samples in
iterator construction were 6.1% / 6.0% for int4 hits / misses and
4.0% / 5.5% for varchar. Page acquisition accounted for 5.8% / 3.2%
and 6.8% / 6.0%, respectively. B-tree cursor node loading accounted
for 6.7–16.2% and Bind for 18.6–25.8%. These samples overlap.

For qualification, run [varchar-point-read.py](t/varchar-point-read.py)
on fresh servers pinned to the same core, with 3 × 3,000 probes per
outcome at each depth. Check results and index plans. Report ratios
of median server CPU and maxima in MiB for each engine. Across the
96 pairs, 23 of 48 serial and zero of 48 pipelined pairs met CPU.
Only multibyte varchar and int4 with many unrelated indexes passed all
six serial pairs. All 96 met RSS growth and 43 met its 2× stretch
target. The worst growth ratio was 2.58× for text.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 2.91× / 2.59× | 14.30 / 154.96 | 27.55 / 160.77 | 13.25 / 5.81 |
| uuid | 3.18× / 2.97× | 14.50 / 155.02 | 31.87 / 187.78 | 17.36 / 32.76 |
| int8 | 3.08× / 3.09× | 14.38 / 155.30 | 27.94 / 162.39 | 13.56 / 7.09 |
| varchar(127) | 3.00× / 3.01× | 14.38 / 155.30 | 47.63 / 232.99 | 33.26 / 77.69 |
| text | 4.14× / 3.41× | 14.32 / 155.07 | 49.62 / 241.02 | 35.30 / 85.95 |
| multibyte | 2.88× / 2.60× | 14.50 / 155.03 | 48.87 / 229.74 | 34.37 / 74.71 |
| unprepared | 3.29× / 3.08× | 14.17 / 155.37 | 47.40 / 231.70 | 33.23 / 76.33 |
| many indexes | 2.70× / 2.67× | 14.31 / 154.96 | 28.50 / 162.12 | 14.19 / 7.16 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.85× / 3.83× | 14.19 / 155.05 | 27.63 / 160.84 | 13.44 / 5.80 |
| uuid | 3.96× / 3.63× | 14.18 / 155.36 | 31.43 / 191.14 | 17.25 / 35.78 |
| int8 | 3.53× / 4.07× | 14.50 / 155.14 | 28.17 / 160.71 | 13.67 / 5.57 |
| varchar(127) | 3.65× / 3.58× | 14.25 / 155.26 | 47.42 / 234.62 | 33.17 / 79.36 |
| text | 4.34× / 4.00× | 14.38 / 155.07 | 49.68 / 246.01 | 35.30 / 90.93 |
| multibyte | 3.64× / 3.61× | 14.44 / 154.96 | 48.70 / 230.20 | 34.26 / 75.24 |
| unprepared | 4.49× / 4.23× | 14.38 / 154.98 | 47.64 / 232.80 | 33.26 / 77.83 |
| many indexes | 4.22× / 4.28× | 14.24 / 155.37 | 28.48 / 162.86 | 14.23 / 7.49 |

For one million varchar rows, five serial samples of 20,000 probes
each gave the following results. The 512-page and 2,048-page Lisp
runs used separate processes. The C run accompanied the latter.

| Engine | CPU ms hit / miss | Ready MiB | Peak MiB | Growth MiB |
| --- | ---: | ---: | ---: | ---: |
| C | 604.88 / 427.49 | 14.25 | 161.60 | 147.34 |
| Lisp 512 | 1,780.95 / 1,532.78 | 155.11 | 446.87 | 291.75 |
| Lisp 2,048 | 1,985.31 / 1,711.11 | 178.97 | 438.54 | 259.56 |

Median paired CPU ratios were 3.27× and 4.00×. Only two hit samples
met CPU. All ten pairs reached the RSS stretch target at 1.76×.

The fresh Lisp runs differed by about 11% in CPU. To check the
effect of capacity, repeat ABBA twice on one million-row server,
warming 8,192 serial probes after each reset and measuring another
8,192. Median CPU changed from 752.10 to 747.91 ms for hits (−0.6%)
and 654.44 to 633.19 ms for misses (−3.2%). Process read calls fell
from 38,857 to 34,792 and from 21,178 to 17,169. Allocation fell by
68 and 66 bytes per probe. The alternating trial used shorter probe
sequences and showed little change in hit CPU. Keep the million-row
qualification separate from the smaller working sets.

Strict compilation, five focused Rove cases (75 checks), 870 unit
cases (22,276 checks), 1,177 legacy checks, portal snapshots, index
regression, physical replay and shutdown passed. Verification took
270.05 s with 300.83 s of work across overlapping runs. Reusing the
focused test cache cut test loading from 33.03 to 0.56 s. The slowest
unit case was `queued-clog-and-pages-prefix-contract` at 1.10 s.
Shutdown took 94.37 s. Two outside processes briefly raised the host
count to nine SBCL processes during compilation. An idle worker was
released before two-server tests. Control and stalled-startup checks
used socket clients. The logs, profiles, commands and timing records
are in `pg-ha-artifacts/pg-readpages.zj6PCM` and the adjacent
`test-timings.jsonl`.

## Million-row index working sets

Profile [prepared varchar probes](t/varchar-point-read.py) on one
million rows with a fresh server pinned to CPU 6. Check each answer
and completion tag, then inspect the prepared plan. After one warm
pass per outcome, sample eight passes of 20,000 reads at depth 32
with SB-SPROF in CPU mode at 1 ms. The 1,150 hit and 922 miss samples
give overlapping inclusive percentages.

| Function | Hit | Miss |
| --- | ---: | ---: |
| Bind | 16.6 | 17.6 |
| Initialize SELECT portal | 12.3 | 14.1 |
| Choose or reuse SELECT plan | 8.7 | 9.9 |
| Execute | 52.4 | 47.1 |
| Construct iterator | 3.5 | 4.8 |
| Load B-tree node | 23.9 | 27.1 |
| Search page slots | 4.3 | 4.9 |
| Acquire read page | 25.1 | 17.6 |
| pread64 | 13.4 | 7.0 |
| Commit transaction | 8.5 | 9.1 |

Of 154 samples in pread64 on hits, 153 came through file transfers
and one through the direct CLOG byte reader. On misses 64 of 65 came
through file transfers. This points to relation reads before further
changes to key comparison.

[PostgreSQL's clock sweep](../backend/storage/buffer/freelist.c)
decrements usage counts while skipping pinned buffers. A disposable
Lisp variant gave an unborrowed page a second chance if it had a hit
since admission or the preceding sweep. With 2,048 slots and ABBA
order repeated three times, median process read calls fell from
65,612 to 60,768 for hits and 22,682 to 19,065 for misses. Median
server CPU fell only 1.9% and 1.2%, saving 37 and 28 bytes per probe.
This trial used a quiescent read-only fixture and reset the reference
bits and cache before each warm pass.

Keep the existing eviction order and alternate capacities on one
server per type. Clear the cache, warm with 20,000 reads and measure
another 20,000 at depth 32. Repeat the ascending and descending
sequence twice for four observations per capacity and outcome.
The table reports median CPU in ms, bytes allocated per probe and
process read calls including socket traffic. Each cell gives hits
followed by misses.

| Key | Pages | CPU ms | Bytes per probe | Read calls |
| --- | ---: | ---: | ---: | ---: |
| varchar | 2,048 | 558.82 / 440.80 | 6,415 / 5,649 | 65,612 / 22,682 |
| varchar | 8,192 | 539.80 / 420.09 | 6,327 / 5,583 | 53,827 / 13,719 |
| varchar | 16,384 | 521.40 / 387.80 | 6,268 / 5,488 | 45,407 / 626 |
| int8 | 2,048 | 494.23 / 337.28 | 5,989 / 5,299 | 52,012 / 626 |
| int8 | 8,192 | 475.43 / 342.21 | 5,829 / 5,298 | 29,735 / 626 |
| int8 | 16,384 | 455.32 / 343.68 | 5,763 / 5,299 | 20,626 / 626 |

At 16,384 pages varchar CPU fell 6.7% and 12.0%. The int8 hit
holdout improved 7.9%. Its misses already needed only 626 read
calls and CPU rose 1.9%. Repeated resets allocate new page vectors,
so use fresh processes to judge RSS.

The [storage manager](backend/storage/smgr.lisp) now admits up to
16,384 demand pages, or 128 MiB of page data when full. Allocate
pages on first use and preserve the 512-page bulk threshold. This
keeps sequential scans and WAL publication from using the larger
limit for bulk admission. A running image retains its previous
defvar value across reloads. Use fresh processes to test the default.

Before changing the default, set the limit just before seeding each
fresh Lisp process. All 36 serial pairs of three samples per outcome
met RSS. The worst ratio was 2.52× for million-row varchar (peak
161.52 / 526.25 MiB for C / Lisp). On one million rows all six int8
pairs and four of six varchar pairs met CPU. At 50,000 rows, six text
and five int4 pairs passed. UUID and varchar passed none.

### Saved build

Run both engines from fresh data directories on one core with the
same [driver](t/varchar-point-read.py). Check literal and prepared
index paths and all returned rows. The tables give ratios of median
server CPU and maximum ready, peak and growth in MiB for C / Lisp.
Use individual paired ratios to count passes.

| Million rows, serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| varchar(127) | 2.81× / 3.22× | 14.30 / 155.05 | 161.77 / 560.69 | 147.47 / 405.64 |
| int8 | 2.65× / 2.64× | 14.31 / 155.05 | 89.38 / 293.73 | 75.06 / 138.68 |

In five samples of 20,000 reads per outcome, all ten int8 and all
five varchar hit pairs met CPU. Each varchar miss exceeded the target
(3.13–3.38×). All 20 passed RSS. Varchar growth rose from 1.76× to
2.75× versus the [previous runs](#clean-pages-for-demand-reads).
The smaller margin and the higher peak argue against more capacity.
The same-server trials isolate capacity better than the fresh pairs.

At 50,000 rows, three samples of 3,000 probes per outcome gave 14
CPU passes in 48 serial pairs and zero in 48 pipelined pairs. All
96 met RSS, with the highest growth ratio of 2.81× on serial text.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.11× / 2.94× | 14.06 / 155.00 | 27.43 / 160.66 | 13.38 / 5.66 |
| uuid | 3.10× / 2.99× | 14.17 / 155.05 | 31.17 / 183.75 | 17.00 / 28.71 |
| int8 | 2.95× / 2.54× | 14.31 / 155.02 | 27.86 / 161.19 | 13.55 / 6.18 |
| varchar(127) | 3.78× / 3.61× | 14.44 / 155.30 | 47.82 / 233.06 | 33.38 / 77.77 |
| text | 3.31× / 3.31× | 14.18 / 155.02 | 49.50 / 254.25 | 35.32 / 99.23 |
| multibyte | 3.36× / 2.89× | 14.44 / 155.13 | 48.68 / 233.12 | 34.24 / 77.99 |
| unprepared | 3.18× / 2.92× | 14.37 / 155.07 | 47.44 / 233.40 | 33.07 / 78.33 |
| many indexes | 3.34× / 3.77× | 14.50 / 155.22 | 28.76 / 162.35 | 14.25 / 7.13 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.96× / 3.69× | 14.38 / 155.06 | 27.63 / 160.50 | 13.25 / 5.44 |
| uuid | 4.04× / 4.01× | 14.44 / 155.05 | 31.82 / 185.73 | 17.38 / 30.68 |
| int8 | 3.58× / 3.76× | 14.44 / 154.97 | 28.07 / 161.14 | 13.63 / 6.17 |
| varchar(127) | 3.23× / 3.17× | 14.18 / 154.98 | 47.60 / 233.09 | 33.42 / 78.11 |
| text | 3.56× / 3.48× | 14.24 / 154.97 | 49.29 / 239.21 | 35.05 / 84.24 |
| multibyte | 3.63× / 3.88× | 14.38 / 154.98 | 48.33 / 231.79 | 33.95 / 76.80 |
| unprepared | 4.46× / 4.18× | 14.25 / 155.16 | 47.44 / 232.13 | 33.20 / 76.97 |
| many indexes | 3.70× / 3.79× | 14.06 / 155.14 | 28.38 / 162.21 | 14.32 / 7.07 |

The serial CPU pass count fell from 23 to 14. For varchar hits the
C denominator fell 9.3% while Lisp CPU rose 14.4% between fresh runs.
To isolate capacity, alternate 2,048 and 16,384 slots in ABBA order
four times on the saved build. Clear the cache before warming and
measuring 4,096 serial probes each. Median CPU changes for hits and
misses were +4.0% / −1.8% for int4, −2.7% / flat for UUID,
−3.0% / +0.2% for text and +2.2% / −1.0% for varchar. Only text
hits saved process read calls (10,495 to 8,193). The larger working
sets benefit most. Follow up on shared per-request costs and the
small-key regressions before claiming a general CPU win.

The [Rove case](t/rove/wal-dirty-page-tests.lisp) checks that the
first block survives 2,049 demand reads and all remain resident.
A separate saturation check held block zero borrowed while filling
16,384 slots. The next demand read evicted block one. Reading it back
evicted block two without growing the cache. An 858-block streaming
sum after clearing the cache left no clean entries. Point probes
then retained 877 pages and a second sum agreed.

Strict compilation, five focused cases (77 checks), 870 unit cases
(22,276 checks), 1,177 legacy checks, portal snapshots, index
regression, physical replay and shutdown passed. Two test-only
revisions reran the focused cases. Verification took 271.79 s across
jobs summing to 297.32 s. The slowest unit case was
`queued-clog-and-pages-prefix-contract` at 1.07 s. Reuse the focused
cache for unit tests (31.43 s initial load, 0.56 s cached). Keep
shutdown (95.39 s) separate from CPU measurements. Socket clients
handled control and stalled-startup checks. Evidence is under
`pg-ha-artifacts/pg-bindlarge.reAETL` and in the adjacent
`test-timings.jsonl`.

## Frontend frame allocation

The [wire loop](backend/tcop/postgres.lisp) now reuses a four-byte
header and an empty payload per connection. Only a complete header
reaches length decoding. A partial read passes NIL to the admitted
validator even if bytes remain from the preceding request. Nonempty
bodies still own their storage and large Bind frames keep their
existing spool lifetime.

[Frame validation](backend/libpq/pqcomm.lisp) runs after admission.
Extended protocol and COPY consumers already have the type and body,
so they skip constructing a message just to discard it. Simple query
and replication paths still use the message constructor. As in
[exec_bind_message](../backend/tcop/postgres.c), empty names denote
unnamed portals and statements. The [extended parser](backend/tcop/extended-query.lisp)
consumes an empty field's terminator directly, skipping string
conversion. A field at the end of the buffer still needs a terminator.

Compare validation and parsing of the same prepared request with
a three-byte parameter in two fresh images. Exclude the first of six
200,000-call batches per frame. The table shows median CPU in ns per
frame and bytes allocated, excluding input and dispatch.

| Frame | CPU before / after | Bytes before / after |
| --- | ---: | ---: |
| Bind | 292.74 / 249.20 | 240 / 192 |
| Execute | 95.53 / 56.87 | 96 / 48 |
| Sync | 31.48 / 29.11 | 32 / 0 |

Together these save 128 bytes before counting header and empty-body
reuse. Validation alone saved 32 bytes per frame.

### Whole requests

Warm each fresh 50,000-row server with 4,096 probes per outcome and
time three more passes at pipeline depth 32. Check rows and command
tags and verify the prepared index path. Use ABBA startup order on
CPU 6, with the original build first. Each row gives the mean over
two servers per version. Hit and miss values are separated by a slash.

| Key | CPU change | Bytes saved per request |
| --- | ---: | ---: |
| int4 | −0.4% / −2.1% | 239 / 241 |
| int8 | +7.8% / +8.0% | 236 / 238 |
| UUID | −3.1% / −5.0% | 239 / 238 |
| varchar(127) | −2.3% / −0.3% | 242 / 239 |
| multibyte varchar | +7.1% / +8.3% | 242 / 240 |
| unprepared varchar | −0.1% / −0.9% | 33 / 29 |

Repeat the two apparent regressions in BAAB order twice, with the
new build first. Mean CPU changes for hits / misses were −0.9% /
−0.3% on int8 and −3.4% / −3.1% on multibyte varchar. Allocation
savings stayed within 238–242 bytes per request in these repeats.
The startup orders disagree on CPU. The repeatable gain is lower
allocation.

### Paired results

The [point-read driver](t/varchar-point-read.py) checked literal and
prepared plans and results on fresh servers. At one million varchar
rows, all five serial hit samples of 20,000 reads met CPU. Only two
miss samples met it (2.92–3.07×). Median server CPU in ms for C / Lisp
was 680.10 / 1,819.43 for hits and 505.53 / 1,519.94 for misses.
The ratios improved to 2.68× and 3.01× even though both Lisp times
rose since the [previous run](#million-row-index-working-sets).
C CPU rose more. Ready RSS was 14.18 / 155.09 MiB and peaks were
161.40 / 503.07 MiB. Growth was 147.21 / 347.98 MiB (2.36×).

At 50,000 rows, three samples of 3,000 probes per outcome gave 21
CPU passes in 48 serial pairs and one in 48 pipelined pairs. All 96
met RSS growth, with a worst ratio of 2.60×. The tables give ratios
of median CPU and maximum memory in MiB for each engine.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 2.45× / 2.33× | 14.44 / 155.02 | 27.63 / 160.45 | 13.19 / 5.43 |
| uuid | 3.19× / 2.89× | 14.39 / 155.34 | 31.64 / 190.31 | 17.25 / 34.96 |
| int8 | 3.35× / 3.37× | 14.50 / 155.01 | 28.18 / 161.89 | 13.68 / 6.89 |
| varchar(127) | 2.94× / 2.59× | 14.23 / 155.03 | 47.41 / 231.55 | 33.18 / 76.52 |
| text | 3.39× / 3.23× | 14.31 / 155.02 | 49.70 / 246.09 | 35.39 / 91.07 |
| multibyte | 3.06× / 2.71× | 14.18 / 155.12 | 48.50 / 233.33 | 34.33 / 78.21 |
| unprepared | 3.16× / 3.08× | 14.44 / 155.01 | 47.76 / 232.52 | 33.32 / 77.51 |
| many indexes | 2.99× / 3.22× | 14.24 / 155.25 | 28.29 / 162.82 | 14.05 / 7.57 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 4.64× / 3.70× | 14.04 / 155.13 | 27.36 / 160.31 | 13.31 / 5.19 |
| uuid | 4.01× / 3.77× | 14.38 / 155.09 | 31.57 / 183.93 | 17.19 / 28.85 |
| int8 | 4.07× / 4.59× | 14.37 / 155.02 | 27.93 / 161.84 | 13.56 / 6.82 |
| varchar(127) | 3.38× / 3.23× | 14.37 / 155.27 | 47.44 / 232.62 | 33.07 / 77.35 |
| text | 4.09× / 3.83× | 14.36 / 155.27 | 49.68 / 247.09 | 35.32 / 91.82 |
| multibyte | 3.57× / 2.97× | 14.24 / 155.30 | 48.48 / 234.30 | 34.24 / 79.00 |
| unprepared | 4.72× / 4.17× | 14.18 / 155.54 | 47.63 / 233.78 | 33.45 / 78.24 |
| many indexes | 3.94× / 4.26× | 14.25 / 155.35 | 28.27 / 162.77 | 14.02 / 7.42 |

### Verification

The [protocol tests](t/rove/logical-extended-protocol-tests.lisp)
send zero through four bytes of a Terminate header after a complete
empty CopyData frame. Only four bytes permit a clean disconnect.
They also verify the boundary between empty and named fields and
reject a missing terminator. The existing admission test now observes
validation inside the gate.

Strict compilation, seven focused cases (38 checks), 870 unit cases
(22,276 checks), 1,177 legacy checks, COPY octets, foreign-key
concurrency including COPY FROM, portal snapshots, index regression,
physical replay and shutdown passed. Serial verification took 319.34 s,
including a repeat of focused and legacy checks after test edits.
Shutdown took 96.19 s. The slowest unit case was
`queued-clog-and-pages-prefix-contract` at 1.08 s. Reuse the focused
cache for unit tests (31.01 s initial test load, 0.53 s cached).
Socket clients handled control and stalled-startup checks. The host
already had eight CL-MCP processes across sessions. Verification
added one or two Lisp images at a time. Local evidence is under
`pg-ha-artifacts/pg-frames.4iJHvV` and in the adjacent
`test-timings.jsonl`.

## Prepared query activity text

[PostgreSQL](../backend/utils/activity/backend_status.c) records bounded
query text, a start time and a query identifier in each activity
entry. The [Lisp publisher](backend/access/transam/xact.lisp) used to
copy the same string for Parse, statement storage, Bind and Execute.
In allocation profiles of warm varchar lookups, activity publication
accounted for 7.0% of hit and 8.7% of miss samples, mostly in SUBSEQ.
The profiler samples allocation-region replenishments.

[Parse](backend/tcop/extended-query.lisp) now retains the bounded
copy it publishes. Bind and Execute share this immutable text, still
publishing the time and query identifier under the activity mutex
on each call. The existing limit is 1,024 Lisp characters. The
[activity view](backend/catalog/pg-stat-rows.lisp) continues to copy the
captured text for each visible SQL result. Ordinary caller-owned query
strings are still copied on publication.

Alternate copying and sharing after Parse in ABBA order four times
per outcome, on one 50,000-row server per key. Each trial warms with
4,096 reads at depth 32, then measures three more passes. Both arms
use the same keyword interface and lock. Check every answer, command
tag and prepared index path. Results below give median server CPU
changes and allocated bytes saved per probe for hits / misses.

| Key | CPU change | Bytes saved |
| --- | ---: | ---: |
| int4 | +0.7% / −2.0% | 450 / 448 |
| int8 | +0.4% / −0.8% | 449 / 447 |
| UUID | −0.7% / −2.6% | 447 / 448 |
| varchar(127) | −0.4% / −2.2% | 446 / 448 |
| multibyte varchar | +0.7% / +0.4% | 446 / 448 |
| varchar with long SQL | −5.2% / −5.8% | 8,221 / 8,223 |

The last case prepends a comment with 1,100 Greek letters to the
same prepared SQL. The first attempt failed in the harness's ASCII
encoder before Parse. The retry sent a UTF-8 Parse frame. The long
text increased the cost of copying, while the key and result stayed
the same. For ordinary SQL the consistent saving was allocation.

Each allocation profile used 81,920 warm probes per outcome. The
publisher disappeared from the sampled stacks after the change.
Total samples fell from 14,732 to 13,612 for hits and from 13,245 to
12,100 for misses. Index scan iterator construction still accounted
for 15.5% / 22.8% of samples, including 6.9% / 8.9% for the TID
iterator. These percentages include callees and vary across runs.

Fresh servers on CPU 6 ran three pairs of 3,000 lookups per outcome
and key on 50,000 rows. The many-index fixture used int4. Tables show
ratios of median server CPU and maxima in MiB across both outcomes.
At the 3× threshold, 13 of 48 serial pairs passed CPU and none of
48 passed at depth 32. All 96 passed RSS growth. The worst growth
ratio was 2.84×.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.05× / 2.83× | 14.49 / 155.15 | 27.74 / 161.19 | 13.25 / 6.04 |
| uuid | 3.32× / 2.51× | 14.37 / 155.05 | 31.67 / 187.81 | 17.30 / 32.76 |
| int8 | 3.57× / 3.55× | 14.31 / 155.13 | 27.94 / 161.40 | 13.63 / 6.27 |
| varchar(127) | 3.72× / 3.77× | 14.32 / 155.02 | 47.82 / 232.88 | 33.51 / 77.86 |
| text | 3.62× / 2.76× | 14.19 / 155.15 | 49.53 / 247.01 | 35.34 / 91.86 |
| multibyte | 2.89× / 2.60× | 14.24 / 154.97 | 48.32 / 231.00 | 34.07 / 76.03 |
| unprepared | 3.29× / 3.21× | 14.18 / 155.08 | 47.61 / 232.54 | 33.43 / 77.46 |
| many indexes | 3.63× / 3.38× | 14.06 / 155.10 | 28.38 / 162.38 | 14.32 / 7.29 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.64× / 3.73× | 14.38 / 155.31 | 27.56 / 160.52 | 13.18 / 5.21 |
| uuid | 4.03× / 4.08× | 14.25 / 154.81 | 31.50 / 189.20 | 17.24 / 34.39 |
| int8 | 3.74× / 3.96× | 14.31 / 154.98 | 28.00 / 161.28 | 13.69 / 6.30 |
| varchar(127) | 3.44× / 3.26× | 14.44 / 155.07 | 47.82 / 233.01 | 33.38 / 77.95 |
| text | 4.35× / 4.47× | 14.43 / 155.23 | 49.68 / 255.29 | 35.25 / 100.06 |
| multibyte | 3.62× / 3.50× | 14.19 / 155.46 | 48.52 / 231.26 | 34.32 / 75.79 |
| unprepared | 4.53× / 4.68× | 14.50 / 155.04 | 48.01 / 232.69 | 33.50 / 77.64 |
| many indexes | 4.49× / 4.10× | 14.44 / 155.20 | 28.51 / 162.71 | 14.07 / 7.50 |

At one million varchar(127) rows, five serial pairs of 20,000
lookups per outcome gave the following medians. CPU met 3× in
three hit pairs and one miss pair. Both servers used less CPU
than in the preceding frame-allocation run. The larger relative
change on C raised the ratios. Use the alternating comparison
above to isolate the effect of sharing.

| Outcome | C CPU ms | Lisp CPU ms | Ratio |
| --- | ---: | ---: | ---: |
| Hit | 568 | 1,641 | 2.89× |
| Miss | 445 | 1,418 | 3.18× |

All ten pairs passed RSS growth. C and Lisp respectively started
at 14.31 and 155.33 MiB, peaked at 161.75 and 475.98 MiB, and
grew by 147.44 and 320.66 MiB (2.17×).

Strict compilation, five focused Rove cases, 870 unit cases
(22,276 checks) and 1,177 legacy checks passed. Tests mutate both
caller and result strings and check retained text identity, clipping
and activity timestamps. The statement statistics wire test observes
Bind from another connection, parses a long multibyte query, then
checks that Execute restores the original text and query ID. Portal
snapshots, index scans, physical replay and shutdown also passed.

Serial verification took 315.91 s in both elapsed and summed job
time, including two build warmups. Shutdown took 94.75 s and replay
37.98 s. The slowest unit case was the queued CLOG and pages prefix
contract at 1.10 s. Reusing the focused test cache reduced test load
from 33.59 to 0.54 s. Keep that cache for subsequent unit runs.
Eight CL-MCP processes were resident across sessions, including an
unrelated session. Tests used one or two server images and socket
clients for local control and stalled startup. Commands, raw samples,
profiles, source changes and timings are in the local archive
`pg-ha-artifacts/pg-bindowner.vhyA5j` and adjacent `test-timings.jsonl`.

## B-tree branch and leaf search bounds

CPU sampling on 50,000 varchar(127) rows changed the order of work.
The index scan iterator constructor accounted for 1.6% / 1.7% of
hit / miss samples despite a much larger share of allocation samples.
Binary search accounted for 4.5% / 5.7%. After the change those CPU
shares were 1.3% / 1.5% and 3.8% / 5.4%. Each profile covered 163,840
prepared probes per outcome at depth 32. SB-SPROF captured 986 / 808
samples before and 846 / 738 after. These short profiles identify
where to look. Use the paired times below to judge the change.

Like [PostgreSQL's _bt_binsrch](../backend/access/nbtree/nbtsearch.c),
the [page search](backend/access/btree/btsearch.lisp) positions a leaf
scan at its bound and descends through the preceding internal slot.
Keep the match at the bound and the preceding value offset as the
interval shrinks. A leaf miss no longer needs another key comparison.
Equality and insertion share the branch lookup. Slot one can be stale.
Use its downlink when the bound is slot two. A probed hole still
requires a linear scan.

In a first trial, bounding the slot arithmetic alone reduced median
CPU by 0.5–1.9% across int4 and varchar hits and misses. To measure
the combined change, alternate the old and new lookup functions in
ABBA order four times per outcome on one server per key. Each arm
warms with 4,096 reads at depth 32 and measures three more passes.
Validate all answers, command tags and the prepared index path.
Seeding precedes the switch, so these trials measure reads only.

| Key | CPU change hit / miss | Allocated bytes per lookup after, hit / miss |
| --- | ---: | ---: |
| int4 | −4.2% / −1.4% | 4,938 / 4,504 |
| int8 | −4.4% / −2.3% | 5,066 / 4,617 |
| UUID | −1.4% / +0.3% | 5,113 / 4,632 |
| varchar(127) | −3.1% / −1.7% | 5,392 / 4,804 |
| multibyte varchar | −0.8% / −5.2% | 5,966 / 5,100 |

Allocation changed by less than two bytes per lookup in each case.
Fresh C and Lisp servers pinned to CPU 6 ran three pairs of 3,000
lookups per outcome on 50,000 rows. The tables give ratios of median
CPU and RSS maxima in MiB across outcomes. All 96 pairs met the 3×
growth target. CPU passed in 23 of 48 serial pairs and none at depth
32. Serial C CPU varied between runs. On varchar hits C rose from
65 to 100 ms while Lisp fell from 242 to 221 ms. On int4 hits C fell
from 71 to 59 ms and Lisp from 218 to 200 ms. The ratios moved in
opposite directions despite lower Lisp times for both.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.38× / 3.40× | 14.43 / 155.19 | 27.74 / 160.81 | 13.31 / 5.62 |
| uuid | 3.56× / 3.34× | 14.24 / 155.14 | 31.24 / 190.20 | 17.00 / 35.06 |
| int8 | 2.74× / 2.13× | 14.37 / 155.18 | 27.93 / 161.61 | 13.56 / 6.43 |
| varchar(127) | 2.22× / 2.21× | 14.25 / 155.33 | 47.45 / 234.58 | 33.20 / 79.25 |
| text | 2.99× / 2.55× | 14.18 / 155.29 | 49.50 / 247.44 | 35.32 / 92.16 |
| multibyte | 3.10× / 3.20× | 14.06 / 155.05 | 48.32 / 233.21 | 34.27 / 78.16 |
| unprepared | 2.64× / 2.43× | 14.44 / 154.89 | 47.82 / 233.17 | 33.38 / 78.28 |
| many indexes | 3.63× / 3.70× | 14.24 / 155.21 | 28.18 / 162.27 | 13.94 / 7.06 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 4.60× / 4.76× | 14.25 / 155.00 | 27.57 / 160.51 | 13.31 / 5.51 |
| uuid | 3.68× / 3.84× | 14.50 / 155.14 | 31.87 / 184.08 | 17.37 / 28.94 |
| int8 | 3.96× / 3.86× | 14.30 / 155.05 | 27.93 / 161.24 | 13.63 / 6.19 |
| varchar(127) | 3.64× / 3.52× | 14.32 / 155.53 | 47.57 / 234.36 | 33.26 / 78.83 |
| text | 3.93× / 4.01× | 14.37 / 155.20 | 49.50 / 255.42 | 35.13 / 100.21 |
| multibyte | 3.97× / 4.47× | 14.25 / 155.02 | 48.50 / 232.29 | 34.24 / 77.27 |
| unprepared | 4.32× / 4.53× | 14.24 / 154.99 | 47.44 / 232.62 | 33.20 / 77.63 |
| many indexes | 3.47× / 3.78× | 14.44 / 155.00 | 28.57 / 162.09 | 14.13 / 7.09 |

At one million varchar(127) rows, all ten serial pairs met both
3× targets. Each outcome used five samples of 20,000 reads. These
ratios need replication given the variability across builds.

| Outcome | C median CPU ms | Lisp median CPU ms | Ratio | Worst pair |
| --- | ---: | ---: | ---: | ---: |
| Hit | 631 | 1,526 | 2.42× | 2.45× |
| Miss | 493 | 1,227 | 2.49× | 2.67× |

C and Lisp respectively started at 14.25 and 154.99 MiB, peaked
at 161.94 and 501.37 MiB and grew by 147.69 and 346.38 MiB (2.35×).
Lisp's peak grew by 25.39 MiB over the preceding run. The alternating
lookup trials showed no material allocation change.

Strict compilation, six focused tests, 870 unit cases (22,276
checks), 1,177 legacy checks, portal snapshots, index regression,
physical replay and shutdown passed. Generated tests compare both
bound modes with linear search and check the predecessor TID. Branch
fixtures check stale first separators and duplicate downlinks.

Serial verification took 401.38 s in elapsed and summed job time
including warmups and both revisions. Shutdown took 95.37 s and
replay 37.83 s. The slowest unit test was the queued CLOG and pages
prefix contract at 1.11 s. Reusing the focused cache reduced test
load from 28.03 to 0.54 s on the final revision. Use the same private
cache for successive unit runs. Tests used one or two server images
and socket clients for local control and stalled startup. The host
also had up to eleven observed CL-MCP processes across sessions.
See the local archive `pg-ha-artifacts/pg-iterator.t4F46Q` for raw
profiles, commands, patches and samples, and the adjacent
`test-timings.jsonl` for the timing record.

## Query owner reload wakeups

[PostgreSQL's condition variables](../backend/storage/lmgr/condition_variable.c)
skip the wakeup when their queue is empty. The [query owner registry](backend/executor/exec_owner.lisp)
used to broadcast on every close, including the end of each prepared
lookup. A reload waiter now requests a broadcast under the same mutex
as its census check. The next update broadcasts and clears the request
under that mutex. An unrelated change can wake the waiter, so it checks
its captured owners and renews the request before sleeping again.
Cancellation leaves the shared request alone.

In a separate syscall trace on 5,000 int4 rows, three passes of 256
hits issued 768 wakes at one futex address. Misses did the same.
With the guard, neither set issued any futex wake calls during the
measured reads. Exclude tracing from the CPU comparison.

For each key, alternate the original and guarded close functions
in ABBA order four times per outcome on one 50,000-row server.
Warm with 4,096 reads at depth 32, then measure three more passes.
Validate all answers, command tags and the prepared index path.
Median server CPU fell in all ten cases. Allocated bytes per lookup
changed by less than five in either direction.

| Key | CPU change hit / miss | Allocated bytes per lookup after, hit / miss |
| --- | ---: | ---: |
| int4 | −1.8% / −1.0% | 4,937 / 4,504 |
| int8 | −4.1% / −3.0% | 5,067 / 4,616 |
| UUID | −0.7% / −0.7% | 5,112 / 4,635 |
| varchar(127) | −0.6% / −2.9% | 5,392 / 4,804 |
| multibyte varchar | −1.2% / −1.2% | 5,970 / 5,100 |

Fresh servers pinned to CPU 6 ran three pairs of 3,000 reads
per outcome on 50,000 rows. Ratios compare median CPU. Memory
figures are maxima in MiB across outcomes. All 96 pairs met the
3× growth target. Only 22 of 48 serial pairs met CPU and none did
at depth 32. The first pipelined int4 run started at 178.20 MiB
on Lisp, above the roughly 155 MiB seen for the other keys.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.43× / 3.27× | 14.38 / 154.86 | 27.75 / 160.55 | 13.38 / 5.69 |
| uuid | 3.21× / 3.10× | 14.38 / 155.30 | 31.63 / 186.57 | 17.25 / 31.27 |
| int8 | 2.81× / 2.66× | 14.32 / 155.02 | 27.92 / 162.01 | 13.60 / 6.99 |
| varchar(127) | 2.98× / 2.76× | 14.49 / 154.87 | 47.97 / 233.83 | 33.48 / 78.96 |
| text | 3.34× / 3.46× | 14.18 / 154.86 | 49.31 / 253.14 | 35.13 / 98.28 |
| multibyte | 2.78× / 2.52× | 14.44 / 154.87 | 48.62 / 239.37 | 34.18 / 84.50 |
| unprepared | 2.45× / 2.33× | 14.44 / 154.98 | 47.73 / 232.31 | 33.29 / 77.33 |
| many indexes | 3.32× / 3.21× | 14.49 / 155.18 | 28.85 / 162.13 | 14.36 / 6.95 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 4.03× / 4.65× | 14.18 / 178.20 | 27.43 / 186.41 | 13.25 / 8.21 |
| uuid | 3.75× / 3.46× | 14.31 / 155.20 | 31.49 / 183.13 | 17.18 / 27.92 |
| int8 | 4.18× / 3.91× | 14.31 / 154.87 | 27.91 / 161.81 | 13.61 / 6.94 |
| varchar(127) | 3.74× / 3.48× | 14.31 / 154.87 | 47.54 / 232.88 | 33.23 / 78.01 |
| text | 3.50× / 3.46× | 14.44 / 155.18 | 49.64 / 254.72 | 35.20 / 99.54 |
| multibyte | 3.44× / 3.82× | 14.37 / 154.88 | 48.67 / 230.95 | 34.30 / 76.07 |
| unprepared | 3.34× / 3.56× | 14.25 / 155.11 | 47.42 / 240.03 | 33.17 / 84.91 |
| many indexes | 3.60× / 4.10× | 14.31 / 154.94 | 28.61 / 162.13 | 14.30 / 7.19 |

A separate serial diagnostic kept both servers on CPU 6 and
alternated the client between CPU 6 and CPU 10 in ABBA order three
times. Alternate which engine goes first. Each trial warms 256 reads
and checks 3,000 rows or misses, including completion tags. Both
placements met the CPU target in 13 of 36 pairs. Moving the client
helped int4 and varchar but hurt int8. Placement alone cannot account
for the gap. These trials share servers and are separate from fresh
qualification.

| Key | Client on CPU 6, CPU hit / miss | Client on CPU 10, CPU hit / miss |
| --- | ---: | ---: |
| int4 | 2.76× / 2.95× | 2.61× / 2.65× |
| int8 | 3.25× / 3.10× | 3.64× / 3.64× |
| varchar(127) | 3.62× / 3.51× | 3.34× / 3.28× |

Two fresh million-row varchar(127) runs each measured five serial
pairs of 20,000 reads per outcome. All 20 pairs met CPU. Only the
first ten met RSS growth. The repeat added RSS readings during setup.

| Run | Hit ms C / Lisp | Miss ms C / Lisp | CPU hit / miss | Ready MiB C / Lisp | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| First | 712 / 1,780 | 571 / 1,465 | 2.50× / 2.57× | 14.25 / 154.93 | 161.41 / 582.79 | 147.16 / 427.86 | 2.91× |
| Repeat | 720 / 1,550 | 571 / 1,223 | 2.15× / 2.14× | 14.31 / 155.35 | 161.78 / 636.04 | 147.47 / 480.69 | 3.26× |

The repeat reached its peak before the probes. Lisp's high-water
mark rose from 442.16 MiB after 950,000 inserts to 636.04 MiB by
the end of setup, then held steady. In three further Lisp runs
the high-water marks after insertion were 463, 455 and 456 MiB.
They rose to 525, 470 and 591 MiB after ANALYZE. The second rose
again to 578 MiB during the count check.

In three more fresh Lisp servers, a temporary definition gave
[ANALYZE](backend/commands/analyze.lisp) the reusable scratch page
already used by large sequential scans. The reservoir owns each
retained tuple. This lets clean misses use the same scratch buffer
instead of admitting every scanned page to the demand cache.
[PostgreSQL](../backend/commands/analyze.c) also uses a maintenance
read strategy for sampling.

Peak RSS after insertion was 449, 459 and 441 MiB. Neither ANALYZE
nor the count scan raised those peaks. Another 20,000 hits followed
by 20,000 misses at depth 32 yielded final peaks of 578, 528 and
441 MiB. All answers and the prepared index path checked out. These
are exploratory Lisp runs. The change remains outside the saved
source pending paired CPU, I/O and memory checks across key types
and the full read phase.

A Rove test registers two sleepers on a private queue, cancels
a reload before it sleeps and checks that materializing the owner
wakes both sleepers. It also checks that a close without a request
does not touch the queue. A separate 100-round stress run put two
full reload callers to sleep on the same captured owner. Each time,
an unrelated close woke them, both requested another wakeup, and
closing or materializing the captured owner let both reloads finish.
Ten rounds also cancelled a third wait after timeout with the registry
mutex released. A temporary wrapper signalled entry into each untimed
condition wait. The stress run restored the original function on exit.

Strict compilation, five focused tests, 871 unit cases (22,282
checks), 1,177 legacy checks, portal snapshots, index regression,
physical replay, shutdown and live reload passed. Serial verification
including two warmups and the stress test took 314.16 s in elapsed
and summed job time. Shutdown took 94.25 s and replay 38.26 s.
The slowest unit case was the queued CLOG and pages prefix contract
at 1.12 s. Keep the focused build cache for subsequent unit cases.
Test load fell from 32.42 to 0.55 s. Tests used one or two server
images with socket clients for local control and stalled startup.
Nine CL-MCP processes were resident across sessions at the start.
Commands, raw samples, traces and patches are in the local archive
`pg-ha-artifacts/pg-owner.nEa7x0` with timings in the adjacent
`test-timings.jsonl`.

## Bounded ANALYZE scans

[PostgreSQL](../backend/commands/analyze.c) uses a maintenance read
stream and copies the tuples kept in the sample. The [Lisp sampler](backend/commands/analyze.lisp)
still visits every block to count visible rows. It now shares the
[sequential scan buffer policy](backend/storage/bufmgr.lisp) with the
executor. A large scan reuses one scratch page for misses while
borrowing any pages already cached. The reservoir copies tuples
before the scratch page is reused. Each scan now caches terminal
transaction statuses by full XID. Every tuple still passes through
the snapshot and command visibility checks.

Measure the old and new builds on CPU 6 in fresh Lisp servers. Load
one million rows in 500-row inserts, analyze, check the exact count,
then run four batches of 20,000 hits and four of 20,000 misses at
depth 32. Verify answers, completion tags, constraint errors and
the prepared index path. Take server CPU, allocation, GC and Linux
process I/O readings around each phase. Allocation includes control
sampling overhead. Compare the same boundaries on each build.

| Key | ANALYZE CPU ms before / after | Allocation MiB before / after | Read calls before / after |
| --- | ---: | ---: | ---: |
| int4 | 352 / 58 | 36.18 / 1.03 | 1,004,426 / 6,426 |
| int8 | 370 / 60 | 44.26 / 1.30 | 1,005,407 / 7,407 |
| varchar(127) | 412 / 76 | 129.47 / 2.86 | 1,016,011 / 18,012 |

The count scan now rereads more data and the first random hits
populate the cache. The table below sums ANALYZE, the count check
and all eight probe batches. It excludes loading and preparation.
Read volume includes socket traffic. Linux charged zero physical
read bytes in these phases, so these results apply to files in the
OS cache. A cold-storage workload could see different costs.

| Key | CPU ms before / after | Allocation MiB before / after | GC ms before / after | Read MiB before / after | Peak MiB before / after |
| --- | ---: | ---: | ---: | ---: | ---: |
| int4 | 3,238 / 3,159 | 811 / 812 | 72 / 73 | 64 / 134 | 268 / 269 |
| int8 | 3,832 / 3,014 | 861 / 861 | 88 / 83 | 82 / 165 | 299 / 297 |
| varchar(127) | 5,794 / 4,137 | 1,071 / 1,073 | 175 / 116 | 990 / 1,142 | 606 / 462 |

Full-phase allocation was almost unchanged. Varchar first-hit
allocation rose from 106 to 233 MiB. The median of its three warm
hit batches held at 106 MiB and 550 ms. Warm int4 hit CPU rose from
378 to 410 ms and int8 fell from 464 to 391 ms. These are single
before and after runs with variable read timings. Use the independent
C pairs for qualification.

Fresh servers on CPU 6 measured five serial pairs of 20,000
reads per outcome on one million rows. Validate literal and
prepared index paths, constraint errors, answers and completion
tags. The second varchar run includes extra RSS readings during
setup. CPU ratios compare medians. RSS columns give maxima in MiB
across outcomes.

| Key | CPU hit / miss | CPU pairs ≤3× | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp | Growth ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| int4 | 3.19× / 3.62× | 2/10 | 14.44 / 155.10 | 81.73 / 265.16 | 67.29 / 110.06 | 1.64× |
| int8 | 2.86× / 2.70× | 10/10 | 14.30 / 155.27 | 89.36 / 295.53 | 75.06 / 140.26 | 1.87× |
| varchar(127) | 2.80× / 3.04× | 7/10 | 14.19 / 155.17 | 161.57 / 493.27 | 147.38 / 338.11 | 2.29× |
| varchar repeat | 2.70× / 2.78× | 10/10 | 14.17 / 155.20 | 161.57 / 566.93 | 147.41 / 411.72 | 2.79× |

All 40 pairs met the 3× RSS growth limit. The varchar repeat peaked
at 454.46 MiB by the end of setup and reached 566.93 MiB during
reads. The preceding repeat peaked at 636.04 MiB by setup. Keep
checking the entire run because the time and size of the peak vary.

On 50,000 rows, three pairs of 3,000 reads per key and outcome
all met the RSS target. CPU passed in 27 of 48 serial pairs and
one of 48 at depth 32. The many-index case uses int4. The tables
show ratios of median CPU and maximum RSS in MiB across outcomes.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 2.27× / 2.03× | 14.43 / 155.07 | 27.62 / 160.72 | 13.19 / 5.65 |
| uuid | 3.11× / 3.00× | 14.25 / 155.11 | 31.25 / 187.44 | 17.00 / 32.33 |
| int8 | 3.50× / 3.63× | 14.50 / 155.61 | 28.17 / 163.77 | 13.67 / 8.16 |
| varchar(127) | 2.24× / 2.10× | 14.38 / 155.30 | 47.61 / 234.52 | 33.23 / 79.23 |
| text | 2.28× / 2.29× | 14.33 / 155.10 | 49.50 / 248.41 | 35.17 / 93.31 |
| multibyte | 3.46× / 3.28× | 14.18 / 155.12 | 48.32 / 233.68 | 34.14 / 78.57 |
| unprepared | 2.94× / 2.79× | 14.25 / 155.26 | 47.64 / 233.25 | 33.38 / 77.99 |
| many indexes | 3.01× / 3.23× | 14.38 / 155.03 | 28.55 / 161.90 | 14.17 / 6.87 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.80× / 4.01× | 14.38 / 155.23 | 27.82 / 160.86 | 13.44 / 5.63 |
| uuid | 4.38× / 3.95× | 14.44 / 155.08 | 31.62 / 181.14 | 17.18 / 26.06 |
| int8 | 3.30× / 3.62× | 14.18 / 155.03 | 27.75 / 161.72 | 13.56 / 6.69 |
| varchar(127) | 3.13× / 3.01× | 14.31 / 155.09 | 47.61 / 234.08 | 33.29 / 78.99 |
| text | 4.30× / 4.40× | 14.24 / 155.43 | 49.29 / 245.90 | 35.05 / 90.46 |
| multibyte | 3.29× / 3.35× | 14.32 / 155.04 | 48.68 / 231.15 | 34.36 / 76.12 |
| unprepared | 4.37× / 4.41× | 14.18 / 155.19 | 47.44 / 236.23 | 33.25 / 81.04 |
| many indexes | 3.74× / 4.03× | 14.44 / 155.00 | 28.49 / 161.80 | 14.05 / 6.80 |

Strict compilation, eight focused cases, 872 unit cases (22,289
checks), 1,177 legacy checks, paired planner statistics, portal
snapshots, index regression, physical replay and shutdown passed.
A four-page fixture verifies that a warm page survives, the other
pages stay out of the clean cache, each sampled value survives
scratch reuse in physical order, and all four pages share one
committed status lookup.

The temporary runner initially misspelled LAMBDA in the strict
build command and omitted a here-document terminator before the
wire tests. Both commands were corrected and rerun. Serial verification
including two warmups took 288.52 s in elapsed and summed job time.
The shell parse failure lacks an end timestamp and is excluded.
Shutdown took 95.06 s and replay 37.72 s. The slowest unit case was
the queued CLOG and pages prefix contract at 1.12 s. Keep the
focused cache for the subsequent unit suite. Test load fell from
31.59 to 0.56 s. Jobs used one or two server images with local
socket clients for control and stalled startup. Five CL-MCP
processes were present initially across sessions and seven were
observed during testing. The local archive
`pg-ha-artifacts/pg-sample.LVbOh2` contains raw data, commands and
source changes. See the adjacent `test-timings.jsonl` for timings.

## Counting visible heap tuples

A plain ungrouped `count(*)` on a sequential scan needs visibility
and no attributes. PostgreSQL's [sequential scan](../backend/executor/nodeSeqscan.c)
can pass a tuple slot directly to the [aggregate](../backend/executor/nodeAgg.c).
The [Lisp executor](backend/executor/exec_cursor_aggregate.lisp) used to decode
a vector for every row. It now reuses the filtered count reader and
passes the aggregate a positive count for each page with visible
tuples. It still checks line pointers, interrupts and visibility
under the scan snapshot. Identity views can forward those counts.
Instrumentation still receives individual rows.

Use the [point-read fixture](t/varchar-point-read.py) on CPU 6.
Start each engine fresh, set work_mem to 64 KiB, disable C parallel
gather and JIT, insert 100,000 rows in batches of 500, analyze and
verify the count. Both plans use sequential scans. Measure five
samples of ten counts and check every result. Report median server
CPU per count. Sample Lisp allocation separately over ten more
counts, including control overhead. RSS covers setup through the
timed samples. Each RSS cell gives C / Lisp in MiB.

| Key | CPU ms before → after | C ms | CPU pairs ≤3× | Allocated MiB before → after | Ready | Peak | Growth |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| int4 | 7.67 → 2.04 | 1.41 | 5/5 | 3.22 → 0.17 | 14.36 / 155.54 | 30.22 / 159.84 | 15.86 / 4.30 |
| int8 | 8.67 → 2.50 | 1.40 | 5/5 | 4.84 → 0.27 | 14.25 / 155.04 | 31.10 / 159.38 | 16.85 / 4.34 |
| varchar(127) | 25.32 → 4.30 | 1.59 | 5/5 | 14.98 → 0.72 | 14.37 / 177.79 | 62.18 / 319.95 | 47.81 / 142.16 |
| varchar repeat | 4.45 | 1.59 | 5/5 | 0.72 | 14.25 / 155.09 | 61.83 / 293.51 | 47.58 / 138.42 |
| uuid | 10.90 → 5.46 | 1.43 | 1/5 | 7.93 → 0.30 | 14.30 / 155.51 | 36.09 / 257.29 | 21.79 / 101.78 |
| uuid repeat 1 | 2.74 | 1.39 | 5/5 | 0.30 | 14.18 / 155.26 | 36.15 / 255.88 | 21.97 / 100.62 |
| uuid repeat 2 | 2.71 | 1.43 | 5/5 | 0.30 | 14.31 / 155.18 | 36.11 / 249.80 | 21.80 / 94.62 |

Before the change none of the 20 CPU pairs passed. Afterward 31 of
35 passed including repeats. UUID growth exceeded the target before
the change (4.31×) and on all three new runs (4.34–4.67×). On both
repeats the peak at the end of ANALYZE was within 0.13 MiB of the
final peak. All other growth ratios stayed below 3×.

Sampling every 10,000 inserts on fresh Lisp servers isolated the
growth to loading the table. The two UUID loads started at 155.69
and 155.45 MiB, peaked at 177.48 and 177.19 MiB by 50,000 rows,
and reached 255.32 and 249.54 MiB by 100,000 rows. ANALYZE and
count added just 0.06 MiB to each peak. Allocation per 10,000
inserts rose from 59 to 149 MiB for UUID and from 100 to 204 MiB
for varchar. Ordered int8 inserts stayed near 26–28 MiB. Compare
ordered and shuffled keys of each type before attributing the
difference to a particular representation.

On one million rows, repeat the Lisp phase measurements from
[bounded ANALYZE scans](#bounded-analyze-scans). The count following
ANALYZE fell from 240 to 45 ms and 149.74 to 7.02 MiB for varchar,
86 to 27 ms and 48.20 to 2.44 MiB for int8, and 81 to 25 ms and
32.59 to 2.03 MiB for int4. These are single phase observations.

All ten serial varchar index pairs on one million rows met both
limits. Five samples of 20,000 reads gave median hit and miss CPU
ratios of 2.12× and 2.02×. Ready, peak and growth were 14.49,
161.96 and 147.47 MiB for C and 155.04, 449.88 and 294.84 MiB for
Lisp. The count runs during setup. These results do not establish
a lookup speedup. Median Lisp hit and miss CPU times of 1,640 and
1,288 ms fell between the previous two runs, while C rose from
574–600 and 452–458 ms to 775 and 636 ms.

Strict compilation, nine focused cases, 873 unit cases with 22,291
checks, 1,177 existing harness checks, planner statistics, portal
snapshots, index regression, physical replay and shutdown passed.
A three-page fixture verifies snapshot exclusions, an invisible
middle page and instrumented row pulls. Paired SQL covered empty
input, nested identity views, duplicate counts, NULLs, grouping,
filters, own writes, rollback, committed deletes and EXPLAIN ANALYZE.
The initial SQL probe took 2.27 s and failed on unsupported REPEAT.
The rerun supplied the same long text as a literal.

Serial verification took 290.98 s including both warmups and the
failed probe. Reusing the focused test cache reduced test load from
31.61 to 0.55 s. Shutdown took 95.35 s and replay took 37.95 s.
Two replay servers alongside seven existing SBCL workers brought
the host to nine images during replay. Reserve two free slots for
that suite. Local evidence is in `pg-ha-artifacts/pg-count.K7idgh`
and the adjacent `test-timings.jsonl`.

## Reusing WAL pages and transaction records

A 100,000-row UUID insert workload exceeded the RSS target before
its first count. To separate key shape from insertion order, generate
the [point-read keys](t/varchar-point-read.py), sort each type in
index order and compare with a deterministic shuffle (seed 4404).
Use fresh servers on CPU 6. Send 500 rows per auto-committed INSERT.
Measure server CPU, allocation, GC, process I/O and retained page
counts every 10,000 rows, then analyze and check the exact count.
Allocation includes control sampling. In a separate run count main
fork images for the primary-key relfilenode at transaction append.
Each image counts one modified block per commit, including changes
to internal pages and metadata.

| Key | Index images ordered / shuffled | Shuffled allocation MiB before → after | CPU ms before → after | Ready / peak / growth MiB after | Growth MiB before |
| --- | ---: | ---: | ---: | ---: | ---: |
| int4 | 672 / 30,561 | 890 → 505 | 1,671 → 1,623 | 155.84 / 193.53 / 37.70 | 46.95 |
| int8 | 781 / 39,092 | 1,058 → 539 | 1,824 → 1,757 | 155.87 / 203.65 / 47.78 | 74.27 |
| uuid | 896 / 45,113 | 1,160 → 517 | 1,917 → 1,840 | 179.29 / 222.60 / 43.31 | 77.20 |
| varchar(127) | 2,004 / 72,080 | 1,762 → 700 | 2,579 → 2,461 | 155.78 / 208.59 / 52.80 | 155.17 |

Shuffling touched many more index pages across transactions.
The same clean page counts remained at the end of the shuffled
runs before and after (445, 178, 54 and 27 in table order). No
dirty cache entries or page borrows remained. On ordered input,
allocation fell from 249 to 236 MiB for int4, 270 to 256 for int8,
281 to 265 for UUID and 437 to 403 for varchar. RSS growth increased
from 4.34 to 9.22, 5.16 to 8.43, 4.73 to 10.59 and 9.66 to 15.85
MiB respectively. Keep checking both orders.

PostgreSQL [modifies the target B-tree buffer](../backend/access/nbtree/nbtinsert.c)
and [registers buffers for WAL](../backend/access/transam/xloginsert.c).
The Lisp [publication queue](backend/storage/wal-page-publication.lisp)
owns staged page versions and record payloads until durable apply.
The [WAL code](backend/storage/wal-dirty-pages.lisp) can now reuse up to
4 MiB each of retired page vectors and closed transaction spool
payloads under the primary WAL lock. Borrowed pages and pages
admitted to the clean cache stay out of the pool. Owned reads can
reuse scratch for home or deferred images. Partial reads return
no page. A different WAL lock cannot take primary scratch.

Transaction publication and pressure projection both group up to
64 images per record, subject to the segment size limit. Maintenance
keeps the existing 512-image limit. In disposable servers, limiting
records alone to 128 images left shuffled UUID allocation near
1,162 MiB. Reusing pages alone took 831 MiB, reusing records at
128 images took 890 MiB, and combining them took 564 MiB. With
both pools active, 64 images reduced allocation further across
int4, int8, UUID and varchar in a second comparison.

For qualification, use the same pinned client and server CPU and
fresh engine pairs with the point-read driver's original key order.
Add shuffled int4 and int8 as holdouts. Disable parallel gather and
JIT on C, use 64 KiB work_mem and measure setup through the count.
Verify constraints, literal and prepared index paths and all answers.
Warm up, then time three serial batches each of 3,000 hits and
misses. RSS covers setup through reads. Each ready, peak and growth
cell gives C / Lisp in MiB. The setup columns show ratios to C.

| Key | Setup CPU | Setup growth | Read CPU pairs ≤3× | Ready | Peak | Growth | Worst growth ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| int4 | 3.25× | 0.53× | 6/6 | 14.44 / 155.45 | 30.48 / 175.28 | 16.04 / 19.82 | 1.24× |
| int4 shuffled | 8.07× | 2.19× | 5/6 | 14.31 / 155.45 | 30.86 / 202.45 | 16.54 / 47.00 | 2.84× |
| int8 | 3.27× | 0.50× | 4/6 | 14.31 / 155.03 | 31.22 / 173.22 | 16.91 / 18.19 | 1.08× |
| int8 shuffled | 8.58× | 2.71× | 5/6 | 14.44 / 154.93 | 31.82 / 221.94 | 17.38 / 67.00 | 3.86× |
| uuid | 8.12× | 1.92× | 1/6 | 14.25 / 155.57 | 35.95 / 218.91 | 21.70 / 63.34 | 2.92× |
| uuid repeat | 7.93× | 1.91× | 5/6 | 14.24 / 155.42 | 36.07 / 218.89 | 21.83 / 63.46 | 2.91× |
| varchar(127) | 5.81× | 1.04× | 1/6 | 14.24 / 155.52 | 61.80 / 254.50 | 47.57 / 98.98 | 2.08× |
| multibyte varchar | 6.20× | 1.19× | 0/6 | 14.44 / 155.00 | 63.69 / 266.26 | 49.25 / 111.26 | 2.26× |
| text, 127 bytes | 7.29× | 1.21× | 0/6 | 14.32 / 155.51 | 68.59 / 271.40 | 54.27 / 115.89 | 2.14× |

All nine setup growth ratios met the target. During reads, 48 of
54 pairs passed growth and 27 passed CPU. All six shuffled int8
pairs exceeded the growth threshold. The UUID runs had little
margin left after the reads. No setup CPU ratio met the target.
The event pool only recovers resident spool buffers. Large transactions
that spill can reuse a buffer during encoding but do not return their
spilled records to this pool.

For one million varchar rows, five serial pairs of 20,000 reads
per outcome gave median hit CPU of 619 / 1,838 ms (2.97×) and
miss CPU of 501 / 1,519 ms (3.03×). Six of ten pairs passed CPU.
All ten passed growth at 1.39×. Ready, peak and growth in MiB were
14.04, 161.37 and 147.34 for C and 155.66, 360.73 and 205.07 for
Lisp. The previous run had lower Lisp CPU and higher C CPU. Repeat
the measurements before attributing changes in lookup cost to
buffer reuse.

Strict compilation, 16 focused cases, 874 unit cases with 22,303
checks and 1,177 existing harness checks passed. The new ownership
case checks that pending data stays private, held pages survive
reuse, and the next publisher can reuse a closed record. Pressure
projection matched the actual 513-page spool. A forced stop after
three wide transactions recovered 4,800 complete rows and 50
index probes. A second stop recovered an uncertified page. Live
standby readers, pending page publication, TRUNCATE size, planner
statistics, portal snapshots, index regression, physical replay
and shutdown passed.

The first focused run (35.48 s) exposed a misplaced argument that
left publication on the old chunk limit. The corrected append
call passes the transaction option explicitly. A local NOTINLINE
declaration resolved the forward accessor warning. The first
crash probe (3.12 s) recovered all data, then the reader fixture
sent private contributor markers as XIDs. The corrected fixture
removes row certification from a private contributor map. The
first standby launch (21.30 s) missed the readiness deadline during
compilation. A separate cache warmup let it start in time. The
pending-page suite (49.09 s) hit a stale observer signature during
VACUUM. Forwarding the keyword arguments fixed the fixture.

Serial verification took 514.22 s including warmups and failed jobs.
Shutdown took 95.73 s and the pending-page rerun took 74.83 s.
Test load fell from 28.24 to 0.54 s with the warm focused cache.
The longest unit case was the queued CLOG and pages prefix contract
at 1.11 s. Jobs ran one at a time with up to two verification
servers, socket clients and separate caches for strict compilation
and wire tests. The host also ran up to nine persistent CL-MCP
processes across sessions. See `pg-ha-artifacts/pg-insert.G5uk2N`
for commands, raw results and patches, and the adjacent
`test-timings.jsonl` for the timing record.

## Smaller transaction WAL records

Shuffled int8 used 178 clean pages after setup, 1,051 after 3,000 hits
and 1,050 after 15,000 hits and 15,000 misses. No dirty or borrowed
pages remained at those checkpoints. Before the change the high-water
mark rose another 10–11 MiB after the first 3,000 hits. That increase
occurred while the clean cache stayed roughly the same size.

Vary the transaction record size in a disposable server. With 64,
32 and 16 images per record and a 4 MiB event pool, shuffled int8
setup allocated 539, 519 and 506 MiB. Growth through 12,000 hits
was 64.5, 52.9 and 42.7 MiB. Splitting the last chunk into powers
of two gave 41.1 MiB and required extra record boundaries. Varchar
showed no consistent improvement across policies. Use 16 images
per transaction record and up to 32 retired buffers. The byte limit
still applies including headers. Maintenance retains eight slots.
Use a fresh SBCL process when moving from the 64-image build since
the compiled constant changed.

Repeat the setup and cache trace in fresh processes with the saved
code. Use the same 100,000-row point-read fixture, shuffle integer
keys with seed 4404 and keep generated UUID and varchar order.
Each row reports one instrumented run. Allocation includes sampling.

| Key | Setup allocation MiB before → after | Growth through reads MiB before → after |
| --- | ---: | ---: |
| Shuffled int8 | 540 → 508 | 68.2 → 44.4 |
| Ordered int8 | 254 → 254 | 19.2 → 18.1 |
| Shuffled int4 | 501 → 472 | 49.7 → 38.5 |
| UUID | 524 → 490 | 63.9 → 43.0 |
| varchar(127) | 706 → 662 | 99.1 → 90.5 |
| Shuffled int8 repeat | 537 → 504 | 67.0 → 48.7 |

Run C then Lisp separately on CPU 6 without allocation sampling.
Use three batches each of 3,000 prepared hits and misses at depth
one. Compare each sample with its counterpart. Growth subtracts
each server's own ready RSS from its peak. All plans used indexes.

| Key | Setup CPU × C | Read CPU pairs ≤3× | Worst growth × C | Absolute peaks MiB C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| UUID | 7.70 | 4/6 | 2.37 | 36.11 / 229.68 |
| varchar(127) | 4.75 | 5/6 | 2.05 | 62.18 / 252.81 |
| Shuffled int8 | 8.55 | 6/6 | 2.63 | 31.63 / 200.89 |
| Shuffled int4 | 8.06 | 0/6 | 2.33 | 30.77 / 193.65 |
| UUID repeat | 7.94 | 0/6 | 2.10 | 35.88 / 200.68 |
| Ordered int4 | 3.25 | 1/6 | 1.22 | 30.34 / 175.36 |
| Ordered int8 | 3.48 | 3/6 | 1.05 | 31.02 / 172.85 |
| 127-byte text | 6.83 | 2/6 | 2.20 | 68.63 / 274.35 |
| Multibyte varchar(127) | 5.90 | 5/6 | 1.84 | 63.50 / 245.57 |

All 54 read pairs passed growth. CPU passed in 26 pairs, one fewer
than the prior run. Even the two UUID runs differed by four passes.
No setup met CPU. The largest read CPU ratio was 4.12× on text.

Repeat the million-row varchar workload twice with five batches of
20,000 reads per mode. Both runs passed growth throughout, though
the previous 1.39× result was lower. Trace the larger load before
attributing the increased peak to any particular allocation site.

| Run | Median CPU ratio hits / misses | CPU pairs ≤3× | Ready / peak / growth MiB C | Ready / peak / growth MiB Lisp | Growth × C |
| --- | ---: | ---: | ---: | ---: | ---: |
| First | 2.72 / 2.91 | 7/10 | 14.24 / 161.58 / 147.34 | 155.41 / 484.09 / 328.68 | 2.23 |
| Repeat | 2.72 / 2.82 | 10/10 | 14.25 / 161.40 / 147.16 | 155.01 / 465.57 / 310.56 | 2.11 |

Strict compilation, 18 focused cases, 875 unit cases with 22,314
checks and 1,177 existing harness checks passed. Forced stops recovered
4,800 rows, 50 index probes and an uncertified page. Pending pages,
planner statistics, portal snapshots, index regression, physical
replay and shutdown passed.

The subsequent recovery cleanup requires pending control and the
selected generation to agree on resource facts, including absence.
Cold promotion keeps the base checkpoint and manifest XID together.
Base scans no longer borrow a live checkpoint. Strict compilation
and 89 selected physical cases with 1,108 checks passed on that tree.

Serial verification took 657.40 s including warmups. The physical
batch took 266.85 s, including 40.21 s loading tests and 40.41 s
testing late exits in streaming recovery. Shutdown took 94.33 s
and pending pages took 76.31 s. Reusing the focused cache reduced
unit test load from 31.08 to 0.55 s. Servers and cold test children
ran in separate verification batches with socket clients for wire
tests. See `pg-ha-artifacts/pg-warm.QMf4gj` for commands, patches
and raw results and the adjacent `test-timings.jsonl` for timings.

## Backend transaction state and decimal wire output

C keeps the command-use flag, temporary-file accounting and exported
snapshot list in backend-local state. See `xact.c`, `fd.c` and
`snapmgr.c`. The Lisp backend now holds its command mark, transaction
gate stack, exported snapshot list and shared spill quota directly.
Global gate and snapshot token registries still synchronize access
between sessions. Savepoint rollback and transaction cleanup unwind
the same gate stack. Restart once to pick up the changed backend
structure before testing reload.

The final build also stores DataRow and FETCH buffers on the backend.
Nested encoders still use separate scratch. Following
`BuildQueryCompletionString` and `pg_ulltoa_n`, counted replies
write decimal bytes directly unless the response is deferred.
Small text DataRows use the same decimal encoder for int2, int4 and
int8. Deferred tags retain their original queue and string format.

Use the 50,000-row point-read fixture on CPU 6 at depth 32. Keep
one Sync per query. Check every row and completion tag, then check
the warmed index plan. Discard the first batch per mode. Report
medians over eight batches of 4,096 reads. Allocation includes
control sampling. Each triple is baseline, backend state alone and
the final build.

| Key | Hit CPU ms | Miss CPU ms | Bytes per hit | Bytes per miss |
| --- | ---: | ---: | ---: | ---: |
| int4 | 72.52 / 76.11 / 69.84 | 62.85 / 60.84 / 56.95 | 4956 / 4956 / 4930 | 4525 / 4526 / 4498 |
| int8 | 84.47 / 78.53 / 72.05 | 74.19 / 66.46 / 58.39 | 5090 / 5085 / 5059 | 4640 / 4636 / 4609 |
| UUID | 77.03 / 76.11 / 74.58 | 69.26 / 63.49 / 62.33 | 5135 / 5135 / 5103 | 4654 / 4656 / 4624 |
| varchar(127) | 79.56 / 79.38 / 78.47 | 67.91 / 64.63 / 66.73 | 5417 / 5418 / 5378 | 4826 / 4823 / 4794 |

Repeat the preceding 100,000-row serial pairs with fresh C and
Lisp servers. The intermediate build passed CPU in 38 of 54 pairs.
The final build passed 42. Both passed growth throughout. CPU ratios
below use the median of three individual pairs per mode. The two
UUID runs illustrate why a passing median cannot close this item.

| Key | Setup CPU × C | Hit / miss CPU × C | CPU pairs ≤3× | Worst growth × C | Peak MiB C / Lisp |
| --- | ---: | ---: | ---: | ---: | ---: |
| UUID | 7.95 | 2.39 / 2.24 | 6/6 | 2.07 | 36.41 / 200.94 |
| varchar(127) | 5.99 | 3.12 / 2.93 | 4/6 | 2.02 | 62.38 / 252.19 |
| Shuffled int8 | 8.45 | 2.35 / 2.29 | 6/6 | 2.87 | 31.57 / 204.53 |
| Shuffled int4 | 7.94 | 2.38 / 2.93 | 5/6 | 2.29 | 30.80 / 193.42 |
| UUID repeat | 8.02 | 2.86 / 2.77 | 5/6 | 2.21 | 36.18 / 203.59 |
| Ordered int4 | 3.30 | 2.83 / 2.35 | 6/6 | 1.20 | 30.73 / 174.72 |
| Ordered int8 | 3.44 | 3.01 / 3.03 | 2/6 | 1.06 | 31.03 / 173.04 |
| 127-byte text | 7.06 | 2.85 / 2.66 | 6/6 | 2.24 | 68.64 / 276.70 |
| Multibyte varchar(127) | 5.94 | 3.14 / 3.05 | 2/6 | 1.97 | 63.56 / 252.54 |

At one million varchar rows, run five 20,000-read serial batches
per mode. Median server CPU for C and Lisp was 625 and 1,548 ms
for hits and 496 and 1,356 ms for misses. One miss reached 3.38×.
Ready, peak and growth RSS in MiB were 14.31, 161.78 and 147.47
for C and 154.97, 489.36 and 334.39 for Lisp. Growth passed at
2.27×. The elevated absolute peak persists.

For independent payload checks, alternate values near the signed
minimum and maximum. Use 50,000 rows, three serial batches of
5,000 hits and three of 5,000 misses, with prepared and literal
index checks. Reserve row zero for the plan probe and store the
minimum at row two. CPU ratios here divide the two server medians.

| Key → payload | Hit / miss CPU × C | CPU pairs ≤3× | Worst growth × C | Peak MiB C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| UUID → int2 | 3.03 / 2.68 | 3/6 | 1.46 | 31.41 / 180.30 |
| int8 → int4 | 2.78 / 2.90 | 5/6 | 0.83 | 27.98 / 166.93 |
| 127-byte ASCII varchar → int8 | 3.06 / 2.83 | 3/6 | 1.89 | 49.87 / 223.04 |

The first UUID holdout returned the requested int2 minimum at key
zero, which broke the warmed cursor probe's fixed zero expectation.
The table uses the corrected run for all three types.

Both builds passed strict compilation and 1,177 existing harness
checks. The final build passed 14 focused and 885 selected unit
cases with 22,521 checks, plus nine physical cases. An additional
savepoint test verifies that rollback keeps earlier gates and
removes both later gates and their writer registrations. The first
launch missed the test because its private copy was one directory
above `rove`. Correcting the staging path and recompiling fixed the
launch. COPY octets, portal reload and quota, snapshots, planner
statistics, index regression, physical replay and shutdown passed.

Serial verification took 532.65 s including warmups and the failed
launch. Shutdown took 97.44 s and portal lifecycle took 76.12 s.
Reusing the focused cache reduced test load from 31.17 to 0.54 s.
The wire tests used separate caches and socket clients. Commands,
raw logs and patches are under `pg-ha-artifacts/pg-wire.Ugpp78`.
The adjacent `test-timings.jsonl` records per-case wall times.

## Batch uniqueness checks for unordered inserts

An ordered, empty key range still needs one range check. When that
proof fails, a chunk of at most 64 rows can still proceed together.
Under the index writer lock, compare the plain key bytes for repeats
and probe the tree for each key subject to uniqueness. Any physical
match or repeat sends the chunk back to scalar execution before any
write. This keeps visibility, waits and errors in input order. A late
conflict can cost a full chunk of probes per unique index. Multirow
statements now reuse a leaf buffer from the first clean probe.

The baseline CPU profiles for shuffled int8 and varchar attributed
15–16% of samples to equality probes and 32–33% to commit. A live
trial of the fallback alone still allocated 366–567 MiB per 100,000
shuffled rows. Clean page creation accounted for 16% of allocation
samples late in a 650,000-row varchar trial. The table compares the
original and final servers with 500 rows per statement, seed 4404
and samples every 10,000 rows. CPU times include only INSERT.

| Shuffled key | CPU ms before / after | Allocated MiB | Read MiB |
|---|---:|---:|---:|
| int4 | 2,139 / 1,116 | 456 / 313 | 419 / 451 |
| int8 | 2,389 / 1,378 | 491 / 349 | 556 / 589 |
| uuid | 2,287 / 1,489 | 468 / 332 | 689 / 719 |
| varchar(127) | 3,236 / 2,040 | 648 / 474 | 1,111 / 1,127 |

Ordered loads allocated within 1 MiB of baseline. Their CPU also
fell 2–16%, so the single before/after runs cannot isolate the
entire CPU change. Read volume counts bytes returned by syscalls.
For one million varchar rows in driver order, insert CPU fell from
33.60 to 32.91 seconds, allocation from 11,858 to 10,296 MiB and read
volume from 25,562 to 25,432 MiB. The instrumented Lisp run started
at 155.4 MiB, peaked at 362.1 through inserts and reached 510.7 during
reads (355.3 growth). The earlier peak was 493.9 (338.3 growth).

Fresh serial prepared runs paired each hit and miss sample with C.
Setup includes ANALYZE and verification. Each 100,000-row case ran
three samples of 3,000 reads per direction. The last four rows show
median hit / miss CPU ratios for five samples of 20,000 at one million
rows and three samples of 5,000 on 50,000 signed payload holdouts.
RSS columns show C / Lisp MiB through reads.

| Key and order | Setup CPU | Read CPU passes or ratios | Ready | Absolute peak | Growth |
|---|---:|---:|---:|---:|---:|
| uuid | 5.74× | 4/6 | 14.3 / 155.1 | 36.2 / 199.1 | 21.9 / 44.0 |
| varchar(127) | 3.98× | 6/6 | 14.4 / 155.0 | 62.2 / 235.1 | 47.8 / 80.1 |
| shuffled int8 | 6.17× | 2/6 | 14.4 / 155.1 | 31.7 / 201.3 | 17.3 / 46.2 |
| shuffled int4 | 6.44× | 0/6 | 14.5 / 155.1 | 31.0 / 184.6 | 16.5 / 29.5 |
| uuid repeat | 6.12× | 6/6 | 14.3 / 155.5 | 36.2 / 199.9 | 21.9 / 44.4 |
| ordered int4 | 3.48× | 6/6 | 14.4 / 155.1 | 30.4 / 174.8 | 16.0 / 19.7 |
| ordered int8 | 3.36× | 6/6 | 14.4 / 155.1 | 31.3 / 173.4 | 16.9 / 18.4 |
| text | 5.73× | 6/6 | 14.2 / 155.2 | 68.3 / 245.8 | 54.1 / 90.6 |
| multibyte varchar | 4.97× | 6/6 | 14.3 / 155.2 | 63.8 / 234.9 | 49.4 / 79.7 |
| million varchar | — | 2.01× / 2.03× | 14.4 / 155.2 | 161.4 / 446.0 | 147.0 / 290.8 |
| uuid → int2 | — | 3.36× / 2.73× | 14.3 / 155.3 | 31.6 / 181.7 | 17.3 / 26.4 |
| int8 → int4 | — | 2.68× / 2.71× | 14.4 / 155.1 | 28.0 / 166.9 | 13.6 / 11.9 |
| varchar → int8 | — | 2.40× / 2.34× | 14.4 / 155.3 | 50.1 / 218.0 | 35.7 / 62.7 |

All 82 read pairs passed RSS growth. CPU passed in 42/54 small
pairs, 10/10 million-row pairs and 15/18 signed holdouts. UUID hits
missed the signed target. The failing small cases shifted between
runs. Repeat shuffled and ordered comparisons before attributing
read CPU differences to key order.

Strict compilation, 894 Rove cases (22,595 checks), 1,177 legacy
checks, COPY, portals, planner statistics, index scans, physical
replay and shutdown passed. Two connections exercised commit and
rollback conflicts. Immediate restart preserved 6,206 rows after
shuffled inserts, duplicate errors, NULLs and INSERT SELECT.

Serial verification took 430.47 seconds including warmups and a
repeat after adding the clean multi-leaf test. Shutdown took 102.37
and portal lifecycle 83.57 seconds. Cache reuse reduced test load
from 40.11 to 0.57 seconds before the test edit. The wire suite used
a separate cache and socket clients. See `pg-ha-artifacts/pg-load.F28ZGU`
for commands, patches, profiles and raw measurements and the adjacent
`test-timings.jsonl` for per-case times.

## Transaction WAL page maps and XID lists

Profiles of 200,000 shuffled int8 and varchar inserts showed about
12% in write and 8% in pread. For int8, equality probes took 17%,
B-tree insertion 28% and applying the page spool 10%. These inclusive
costs overlap the system calls. A live trial retaining private probe
pages for insertion reduced read volume by 30–43% across four key
types but increased allocation. Batching all index edits in one
private WAL batch roughly doubled allocation for the integer cases.
Neither trial consistently improved CPU.

PostgreSQL [hashes the buffer tag](../backend/storage/buffer/buf_table.c)
for lookup. The Lisp [WAL maps](backend/storage/wal-dirty-pages.lisp) use
a page key containing the relation, fork and block. Transaction
publication now sizes the two fresh maps from the preceding dirty
set with room for an extra record after 16 pages. The initial size
is capped at 512, and the maps can still grow. Commit and batch
maps use the same hash as maintenance. Mixing the node into low bits
matters because SBCL masks the hash to select a bucket. For 32
adjacent nodes with 512 blocks each and a 15-bit mask, the first
trial used 512 buckets and the final one used 16,384. Key equality
still resolves collisions. Staged and pending pages can share the
immutable tail of the contributor list. Exported images own their
XID lists.

Use the [unordered insert fixture](#batch-uniqueness-checks-for-unordered-inserts)
with 500 rows per statement. In the first ordered comparison,
allocation fell by 3–4 MiB per 100,000 rows on each type. The first
shuffled runs allocated less on every type but took 9–13% more CPU.
A second baseline before the change was also slower than the first.
Repeat in ABBA order with fresh servers, reversing the key order in
the last two runs. The following values average the two observations
of each build. CPU includes INSERT only.

| Shuffled key | CPU ms before / after | Allocation MiB before / after |
|---|---:|---:|
| int4 | 1,223 / 1,216 | 313.1 / 305.1 |
| int8 | 1,359 / 1,396 | 343.9 / 337.3 |
| UUID | 1,452 / 1,504 | 328.6 / 321.7 |
| varchar(127) | 2,158 / 2,152 | 474.5 / 464.0 |

Allocation fell 1.9–2.6%. CPU varied from 0.6% lower to 3.6% higher.
For UUID the two baseline times were 1,546 and 1,358 ms. Neither a
consistent speedup nor a slowdown is established for single-table
loads.

The independent mixed workload uses eight tables, each with a primary
key, unique bigint and secondary varchar index. Insert shuffled rows
(seed 938) into all eight tables before each commit. Check counts and
indexed payloads afterward. The small case uses 150 transactions
with one row per table and the wide case uses 25 with 128 rows per
table. Allocation fell from 60.7 to 60.1 MiB and from 199.1 to
196.0 MiB respectively. CPU fell from 376 to 361 ms and 720 to
670 ms, still 4.45× C in both cases. Treat the single comparison as
indicative. RSS includes creating the tables and indexes.

| Workload | CPU passes | Ready MiB C / Lisp | Peak MiB C / Lisp | Growth MiB C / Lisp |
|---|---:|---:|---:|---:|
| Eight tables, small | 0/1 | 14.4 / 155.6 | 19.6 / 158.3 | 5.3 / 2.8 |
| Eight tables, wide | 0/1 | 14.2 / 155.4 | 31.6 / 176.2 | 17.4 / 20.8 |
| Varchar, one million rows | 10/10 | 14.2 / 155.5 | 161.4 / 487.2 | 147.1 / 331.6 |
| UUID → int2 | 4/6 | 14.2 / 155.2 | 31.3 / 181.0 | 17.1 / 25.8 |
| int8 → int4 | 5/6 | 14.3 / 155.6 | 28.0 / 166.2 | 13.7 / 10.6 |
| varchar → int8 | 6/6 | 14.3 / 155.3 | 49.7 / 219.6 | 35.4 / 64.3 |

The serial prepared sweep used the same sample counts and validation
as the preceding run. All 82 read pairs passed RSS growth. On 100,000
rows, setup took 3.43–5.76× C CPU and 42/54 read pairs passed CPU.
All ordered and shuffled integer pairs passed. UUID passed 6/12, text
1/6 and multibyte varchar 5/6. The largest absolute peak was 252.4 MiB
for Lisp text (155.7 ready, 96.8 growth) against 68.3 for C (14.2
ready, 54.1 growth). At one million rows median hit and miss CPU were
2.40× and 2.51×. The intermediate revision passed 32/54 small and
13/18 signed CPU pairs. Failing keys varied between runs.

Strict compilation, 33 focused cases, 894 Rove cases (22,596 checks),
1,177 legacy checks, COPY, portals, planner statistics, index scans,
physical replay and shutdown passed. The immediate restart test
verified 6,206 rows after concurrent commit and rollback conflicts.
The first temporary command misspelled three test names and stopped
on the first unknown name. The corrected selection passed twice.

Serial verification took 845.38 seconds across snapshots including
warmups and the failed launch. Final shutdown took 103.42 seconds
and portal lifecycle 76.47 seconds. Reusing the focused cache reduced
test load from 35.26 to 0.61 seconds. Wire runs used separate caches
and socket clients. Commands, raw logs, profiles, patches and per-case
timings are in `pg-ha-artifacts/pg-pages.MtYDNU` and the adjacent
`test-timings.jsonl`.

## Terminal projection on indexed reads

PostgreSQL [deforms a prefix of a tuple](../backend/executor/execTuples.c)
on demand. The [index iterator](backend/executor/exec_index_iterator.lisp)
now waits for a TID before allocating a page handle and building a
canonical row reader. A terminal single-column projection can pass
the last required column to the generic heap decoder and skip earlier
variable-width values. This requires a private row and a single
relation. Any remaining filter or origin capture needs the usual row.
The regression in [index-scan-regression.sh](t/index-scan-regression.sh)
checks a text key, an integer result and a trailing 5,000-byte text
predicate that both accepts and rejects the row. The registered path
is shared read-only when its expressions still match. Lock ordering
skips sorting an already strictly increasing list of relation IDs.

Use [varchar-point-read.py](t/varchar-point-read.py) with 50,000 rows,
4,096 prepared reads, pipeline depth 32, one warmup and eight measured
batches per phase. The medians below are bytes allocated per lookup.
These diagnostic runs use a fresh Lisp server for each key type.

| Key | Hit before / after | Miss before / after |
|---|---:|---:|
| int4 | 4,925 / 4,860 | 4,496 / 4,265 |
| int8 | 5,058 / 4,991 | 4,606 / 4,381 |
| UUID | 5,100 / 5,040 | 4,623 / 4,399 |
| varchar(127) | 5,385 / 5,170 | 4,794 / 4,650 |
| text | 6,189 / 5,922 | 5,584 / 5,405 |

Use depth one for acceptance. In nine 100,000-row cases with three
3,000-read samples per phase, 37/54 CPU pairs passed, down from 42/54.
All passed RSS growth, with a maximum ratio of 2.56×. Absolute peaks
reached 68 MiB for C and 256 MiB for Lisp. Setup CPU took 3.32–6.41× C.
At one million varchar rows all ten 20,000-read pairs passed both
targets. Median CPU ratios were 2.16× for hits and 2.40× for misses.
C grew from 14 to 162 MiB and Lisp from 156 to 425 MiB (1.83× growth).

Signed holdouts used 50,000 rows, three 5,000-read samples per phase
and UUID/int2, int8/int4 and varchar/int8 key/result pairs. All RSS
growth checks passed. CPU passed 7/18 initially, then 4/18 on the
unchanged baseline and 17/18 on a fresh repeat of the new build.
For int8 misses, median server CPU changed from 97 to 142 ms for C
and 319 to 333 ms for Lisp between baseline and repeat. The ratio
crossed the threshold despite higher CPU for both servers. Compare
absolute times as well as ratios and alternate build order before
attributing any CPU improvement to this change.

## Small protocol frames and normalized setting text

Depth-one profiling of 50,000 int8 keys showed socket reads and
writes alongside Bind, Execute and commit. On misses, reporting
session parameters took about 5% of CPU samples. The
[session accessor](backend/utils/session-config.lisp) can return
normalized strings directly. Treat them as read-only. Reporting
still checks for changes before ReadyForQuery, including application
name changes from a configuration reload.

As in [socket_putmessage](../backend/libpq/pqcomm.c), the
[frame writer](backend/libpq/pqcomm.lisp) prefixes each payload with
a type byte and a network-order length that includes the length word.
A 64-byte temporary buffer combines the header and up to 59 active
payload bytes in one stream write. Larger payloads use two writes.
The socket buffer and flush boundaries are unchanged.

Repeat the [terminal projection diagnostic](#terminal-projection-on-indexed-reads)
at depth one with one warmup and five measured batches of 4,096
reads per phase. Median bytes allocated per lookup fell by 154–167
across int4, int8, UUID, varchar and text, hits and misses alike.
Server CPU varied from 20% lower on varchar misses to 12% higher
on int8 hits. In the 100,000-row paired sweep 29/54 passed CPU and
54/54 passed RSS growth. Absolute peaks reached 69 MiB for C and
256 MiB for Lisp. Setup CPU took 3.31–5.91× C. At one million
varchar rows, all ten pairs passed both targets. Median hit and
miss CPU ratios were 2.34× and 2.28×. C grew from 14 to 161 MiB
and Lisp from 155 to 489 MiB, a growth ratio of 2.27×.

Repeat the signed holdouts in baseline, candidate, candidate,
baseline order. Reverse key order for the last two runs. Each run
starts fresh paired servers for UUID/int2, int8/int4 and varchar/int8,
with 50,000 rows and three 5,000-read samples per phase. CPU pass
counts were 8, 15, 6 and 17 out of 18. All growth checks passed.
Summing the six phase medians per run gives C totals of 650, 727,
612 and 719 ms, and Lisp totals of 1,903, 1,887, 1,973 and 1,905 ms.
The candidate used 1.4% more Lisp CPU overall in this comparison.
The change reduces allocation without establishing a CPU gain.

## Backend protocol state and empty owner cleanup

PostgreSQL [examines its local portal table](../backend/utils/mmgr/portalmem.c)
at commit. The [extended protocol](backend/tcop/extended-query.lisp)
now stores its state on the owning backend for the life of the connection.
The [execution owner registry](backend/executor/exec_owner.lisp) remains
global for reload. Under its lock, each backend counts registered owners,
including materialized cursors and pending cleanup. A zero count skips
scanning the registry. Normal and forced retirement remove an owner and
update the count together. Use a fresh image for the backend layout change.

To isolate the cost, run 50,000 calls to
`prepare-backend-portal-transaction-end` with commit enabled, each
followed by `publish-extended-held-portals`, on a backend with an empty
portal table. Repeat with a second session holding 1,024 named Bind
portals for a prepared `SELECT 1` inside BEGIN, then after its ROLLBACK.
Use one warmup and five timed batches. Median CPU in ms was as follows.

| Other session | Before | After |
|---|---:|---:|
| Absent | 13.74 | 2.90 |
| 1,024 open portals | 68.88 | 2.86 |
| After rollback | 28.55 | 2.92 |

End-to-end depth-one allocations were within 8 bytes per lookup of
baseline across all five key types. With the second session present,
4,096 int8 hits took 258 ms before and 301 ms after, while UUID hits
took 281 and 270 ms. Executing the first, middle and last bound
portals still returned the expected row.

The 100,000-row sweep passed CPU in 48/54 pairs and growth in 54/54.
Setup took 3.22–5.60× C CPU. Absolute peaks reached 69 MiB for C
and 255 MiB for Lisp. At one million varchar rows, all ten pairs
passed both targets. Median hit and miss ratios were 2.35× and
2.16×. C grew from 14 to 162 MiB and Lisp from 155 to 483 MiB,
a growth ratio of 2.23×.

The [alternating signed holdouts](#small-protocol-frames-and-normalized-setting-text)
passed CPU in 17, 18, 10 and 13 pairs out of 18, respectively.
All passed growth. Summed Lisp phase medians fell from 3,881 to
3,809 ms, while C fell from 1,466 to 1,367 ms. The candidate passed
28/36 compared with 30/36 on the baseline. The isolated cleanup gain
did not consistently carry through to the paired read ratios.

## Catalog expression comparison at Bind

Prepared scans still check the relation before and after reader admission.
Like the recheck after locking in C `CheckCachedPlan`, the second check
guards against a definition changing during admission. Some DDL updates
live objects in place, so identity alone cannot validate a class. Compare
default, missing and CHECK expressions directly with their saved list
structure. Use the catalog encoder for typed leaves.

On 50k rows, instrumenting one function at a time for 12,288 prepared
misses at depth 32 gave these elapsed times in µs per call. Bind includes
the comparison. The columns overlap and do not measure server CPU.

| int8 table | Class comparison before → after | Bind before → after |
|---|---:|---:|
| Two columns | 0.27 → 0.21 | 4.76 → 4.06 |
| 64 extra nullable columns | 2.46 → 1.36 | 6.41 → 5.04 |
| 16 extra integer defaults `(1+2)` | 7.19 → 2.16 | 11.05 → 5.79 |

Reader registration took about 0.3–0.4 µs. With 16 defaults, int8,
UUID and varchar(127) saved about 6.5 KiB per hit or miss. Median CPU
for 4,096 pipelined reads fell 9–26% across those six cases (one warmup,
five samples). Plain two-column serial allocations changed by under
10 bytes per read. Serial CPU increased in eight of ten plain cases
in the separate Lisp runs.

Fresh depth-one runs used three batches of 3,000 hits and three of
3,000 misses per table. Run baseline, candidate, candidate, baseline,
each with a fresh C reference. All used index plans. Hit and miss
columns give median paired CPU ratios before → after. Setup shows
both candidate runs as a range. Memory columns show candidate maxima.

| 50k table | Hit | Miss | Setup CPU | Peak MiB C / Lisp | Growth MiB C / Lisp |
|---|---:|---:|---:|---:|---:|
| int8 with 16 defaults | 3.08 → 3.27 | 2.85 → 3.33 | 6.61–7.12× | 34 / 181 | 19 / 26 |
| UUID with 16 CHECKs | 3.69 → 3.24 | 3.44 → 2.89 | 9.59–9.64× | 32 / 179 | 18 / 23 |
| varchar(127) with 64 extra columns | 3.04 → 2.68 | 2.68 → 2.66 | 6.15–6.35× | 49 / 216 | 34 / 60 |

CPU passed 9, 4, 9 and 6 pairs out of 18 in run order. All growth
ratios passed. The table with defaults fell from 7/12 to 1/12 CPU
passes despite the reduction in allocation. Retain all three fixtures
to check serial performance independently of pipelined diagnostics.

The 100k sweep passed CPU in 38/54 pairs and growth in 54/54.
Setup took 3.23–5.73× C CPU. Absolute peaks reached 68 MiB for C
and 256 MiB for Lisp. All ten million-row varchar pairs passed both
targets. Median hit and miss CPU ratios were 2.44× and 2.31×.
C grew from 14 to 162 MiB and Lisp from 155 to 424 MiB (1.82× growth).
The [signed holdouts](#small-protocol-frames-and-normalized-setting-text)
passed CPU in 30/36 baseline and 31/36 candidate pairs. All passed
growth.

## Same-server comparison of expression defaults

The [serial default case](#catalog-expression-comparison-at-bind) lost
CPU passes across fresh servers. To isolate the expression walk, keep
the server, connection, table, plan and requests fixed. On each warmed
50k table switch only `catalog-expression-matches-sexp-p` between
encoding then comparing with EQUAL (A) and the direct walk (B).
Use ABBA BAAB for each outcome with 4,096 serial requests per batch.
This isolates the expression check from the other codec changes and
from changes in C timing. It does not qualify a build against C.

| Key and extra defaults | Median hit CPU µs A → B | Median miss CPU µs A → B |
|---|---:|---:|
| int8, 16 | 79.76 → 73.06 | 66.16 → 60.89 |
| UUID, 16 | 72.80 → 65.00 | 63.76 → 58.05 |
| varchar(127), 16 | 81.95 → 75.62 | 72.02 → 67.85 |
| int8, none | 62.60 → 63.41 | 50.93 → 52.02 |

The direct walk saved about 6.5 KiB per read with defaults. The
two-column control varied by 1–2%. A syscall trace identified the
extra read on hits as one byte from `pg_xact`. Both outcomes used
one socket read and one write per request. Keep the transaction
status read for [truncation detection](BENCHMARKING-portals.md#positional-transaction-status-reads).

In a separate 50k test of plain int8, UUID and varchar keys, keeping
the server on CPU 6 and moving the client from CPU 6 to CPU 8 cut
serial Lisp CPU by 4.5–8.6 µs per request across hits and misses.
Keep placement fixed for paired comparisons. At depth 32 with both
on CPU 6 the median ratios were still 3.28–3.78×, so there is also
work to do in the executor and protocol paths.

## Simple Query terminators and index octet scans

C checks the first NUL in `pq_getmsgstring` and full consumption in
`pq_getmsgend`. The Lisp server checks for one final NUL before
reload admission and again during validation. SQL and replication
then decode the validated payload without searching it again.
Specializing POSITION for simple octet vectors also helps B-tree
key encoding decide when it must escape embedded zeros.

For each run, create the 100k table and primary key, insert 500 rows
per transaction, analyze and check the count. Run fresh C then Lisp
servers on CPU 6 in baseline, candidate, candidate, baseline order,
reversing the eight cases for the last two passes. Shuffle with seed
4404. Check rejection of duplicate keys and the prepared index plan
outside the setup interval. CPU ms are two-run means. Ratios compare
each candidate run with its own C reference. Memory columns give
maxima for each engine in MiB, with growth computed within each run.

| Key and order | Lisp CPU ms before → after | CPU ratios | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
|---|---:|---:|---:|---:|---:|
| int4 ordered | 553 → 538 | 2.97 / 3.05 | 14 / 179 | 30 / 191 | 16 / 11 |
| int4 shuffled | 1,025 → 1,024 | 4.98 / 5.01 | 14 / 155 | 31 / 178 | 17 / 23 |
| int8 ordered | 583 → 551 | 3.05 / 3.07 | 14 / 155 | 31 / 165 | 17 / 10 |
| int8 shuffled | 1,172 → 1,140 | 5.54 / 5.45 | 14 / 155 | 32 / 187 | 17 / 32 |
| UUID ordered | 623 → 558 | 3.02 / 2.96 | 14 / 155 | 35 / 163 | 21 / 8 |
| UUID shuffled | 1,282 → 1,199 | 5.01 / 5.19 | 14 / 155 | 36 / 178 | 22 / 23 |
| varchar(127) ordered | 779 → 584 | 1.86 / 1.83 | 14 / 155 | 59 / 169 | 44 / 14 |
| varchar(127) shuffled | 1,845 → 1,672 | 4.09 / 4.23 | 14 / 155 | 62 / 192 | 48 / 36 |

All 16 candidate pairs passed growth. Only ordered varchar passed CPU
twice. Separate 200k insert runs sampled CPU starting at row 50,001.
On ordered int8, UUID and varchar, inclusive samples in SBCL's
`%FIND-POSITION` fell from 7.8%, 10.4% and 20.5% to 1.0%, 0.5%
and 0.8%. Allocation across the full load changed by less than
2 MiB per case. On shuffled input, write, pread64 and fsync together
accounted for 27–29% of candidate samples. Trace relation and WAL
traffic separately before changing page admission or write batching.

In the standard 100k sweep, serial reads passed CPU in 41/54 pairs
and growth in 54/54. Setup CPU ranged from 3.01× to 5.51×. Peak RSS
reached 69 MiB in C and 255 MiB in Lisp. All ten million-row varchar
pairs passed both targets. Median hit and miss CPU were 2.10× and
2.20×. C went from 14 to 162 MiB and Lisp from 155 to 489 MiB,
a growth ratio of 2.26×.

The [signed holdouts](#small-protocol-frames-and-normalized-setting-text)
passed CPU in 24/36 baseline and 19/36 candidate pairs. Both candidate
runs missed all six int8 pairs each. The corresponding summed Lisp
phase medians for int8 rose from 1,014 to 1,125 ms while C fell from
432 to 339 ms. All passed growth. On fresh instrumented servers,
5,000 signed hits and 5,000 misses per key each reached Bind once
per request. Neither int8 nor UUID invoked the new byte search,
terminator check or decoder. Varchar invoked the byte search once
per request. A Simple Query control reached the check twice and the
decoder once. The changed code cannot directly explain the int8 gap.

Strict compilation, 900 selected cases (22,710 checks), 1,177 existing
harness checks and nine integration suites passed, including index
plans, physical replay and shutdown. Serial verification took 454.82 s
including warmups and the initial framing test run. Commands, patches
and logs are in `pg-ha-artifacts/pg-crossover.tPvs7n`.
