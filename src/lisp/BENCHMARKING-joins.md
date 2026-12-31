# Join execution, replay and spill

[Benchmarking guide](BENCHMARKING.md) · [Performance TODO](TODO-performance.md)

## P06 aggregate peer output and scan row reuse

The 64 KiB computed-key query repeated a GC pause in all three samples
on `c7fbdbc08fb`. The control REPL counted 1,000 replay appends and
1,000 padded projections for ten peer groups. As in PostgreSQL's
[WindowAgg](../backend/executor/nodeWindowAgg.c#L3260), equal ordering
keys share the end of a RANGE frame. For direct wire output of only
aggregate slots through CURRENT ROW, count peers and emit their common
results that many times. Keep normal replay for consumers needing the
input environment. A plain column window projection can also borrow
the sequential scan vector because it copies its slots before advancing.

The peer change alone reduced median paired CPU by 17.36% on the 64 KiB
computed key but still measured a median of 3.522× C with GC. With both changes the
same three samples went from 3.951–4.481× to 2.053–2.175×, with no GC
during those samples. The varchar(127) LAG control went from 2.449–3.113×
to 2.432–2.732×. Eight alternating pairs showed only a 1.06% median CPU
saving on varchar, so the passing tail has limited evidence of repeatability.

| Three samples per setting | CPU medians ≤3× | CPU pairs ≤3× | RSS growth pairs ≤3× | Lisp peak / growth KiB | C peak / growth KiB |
|---|---:|---:|---:|---:|---:|
| Parent | 29/30 | 85/90 | 90/90 | 162912 / 3532 | 20380 / 5932 |
| Combined | 30/30 | 90/90 | 90/90 | 160544 / 1808 | 20404 / 5968 |

Across all 240 alternating comparisons the combined build won 141 on
CPU. Median paired changes were −1.94% CPU, −1.28% wall time and −5.34%
allocation. Total GC CPU was 45.57 and 45.09 ms. The computed key at
64 KiB saved 15.73% CPU and 20.61% allocation. Run `python3 targets.py`,
`python3 summary.py` and `python3 paired.py` in
`../pg-ha-artifacts/pg-window-check.bZ2vN1`. These checks supplement
the frozen Suite v1 denominator.

## P06 streaming singletons from resident window sorts

For a sorted list in memory, the next key tells us whether the current
row forms a group on its own. Compare all ordering keys for RANGE peers
and only the partition prefix for whole partitions, following PostgreSQL's
[WindowAgg](../backend/executor/nodeWindowAgg.c#L1860) peer boundaries.
Stream singletons through the ROWS projection path. Resume buffering at
any tie, including NULLs. A pending row after a tie still occupies the
head of the resident list. Packed runs and spilled input keep their readers.

Before projecting a singleton, detach mutable columns and presence
metadata with `take-window-sort-row`. A property that mutates both
outputs failed on the initial shortcut and passed with detachment.

Against `1645bd0ac57`, seven 4 MiB cases used this path. Eight alternating
pairs per case measured five statements over 1,000 rows. The corrected
build reduced allocation with no consistent CPU improvement.

| Comparison | CPU wins | Median CPU change | Wall | Allocation |
|---|---:|---:|---:|---:|
| Live function swap | 30/56 | −0.98% | −1.82% | −9.75% |
| Separate builds | 25/56 | +1.91% | +0.50% | −10.21% |

Across all twelve cases in separate builds, median paired CPU rose
1.91% at 4 MiB and 2.26% at 64 KiB. No 64 KiB case used the shortcut.
The 48 additional spill controls had a median CPU change of −0.07%.

Fresh C comparisons used three samples per setting, separate from Suite v1.

| Build | CPU pairs ≤3× / ≤2× of 90 | CPU medians ≤3× / ≤2× of 30 | RSS growth ≤2× | Lisp peak / growth KiB | C peak / growth KiB |
|---|---:|---:|---:|---:|---:|
| Parent | 86 / 68 | 29 / 25 | 90/90 | 164068 / 3832 | 20264 / 5800 |
| Candidate | 86 / 64 | 29 / 23 | 90/90 | 163624 / 3500 | 20204 / 5800 |

Lisp allocation fell from 213.53 to 207.28 MB while GC CPU rose from
14.26 to 27.23 ms. At 64 KiB NULLS FIRST improved from 3.359× to 2.031×.
All three computed-key samples incurred GC on the candidate and missed
at 3.657× median. One varchar(127) spill sample also missed.

In `../pg-ha-artifacts/pg-window-resident.qwIePL/owned`, run
`python3 affected.py`, `python3 summary.py`, `python3 sixdual-report.py`
and `python3 breakdown.py`. See `count.log` for branch counts.

## P06 singletons in packed window sorts

PostgreSQL's [WindowAgg](../backend/executor/nodeWindowAgg.c#L1860)
compares peers as it finds frame boundaries. When one packed integer
sort fits in memory, pg-lisp already has the keys and sorted permutation.
Check adjacent entries before unpacking rows. If every RANGE peer group
has one row, stream each result without lookahead or replay storage.
Whole partitions require uniqueness of the partition prefix alone.
With no partition columns the entire input stays together. A single
duplicate retains the group reader for the whole run.

Against `d57099d51cb`, repeat the [packed sort controls](#p06-accounting-for-packed-integer-sorts).
Tracing the decision separately identified seven eligible queries at
64 KiB, covering integer frames, partitioned rank, reverse order,
NULLS FIRST, opposite partition orders, LIMIT and singleton partitions.
None qualified at 4 MiB. In eight alternating comparisons per query
on two warm builds, the eligible group won 46/56 with median CPU down
13.01%, allocation down 14.26% and elapsed time down 2.48%.

| Alternating builds | CPU wins | Median CPU change | Median allocation change |
|---|---:|---:|---:|
| All twelve at 64 KiB | 68/96 | −7.19% | −7.37% |
| All twelve at 4 MiB | 45/96 | +0.52% | <0.01% |
| Six additional spill controls | 34/48 | −3.33% | <0.01% |

Three fresh samples per setting against C gave 29 → 30/30 CPU medians
and 87 → 85/90 pairs at 3×. At 2×, CPU medians rose from 19 to 21
and pairs from 53 to 60. All 90 RSS growth pairs met 2× on both builds.
Candidate peak / growth reached 163,896 / 3,864 KiB for Lisp and
20,360 / 5,976 KiB for C. Total Lisp allocation fell from 225.33 to
213.36 MB. Both engines used more CPU across these fresh runs, from
451 to 649 ms for Lisp and 225 to 351 ms for C.

NULLS FIRST at 64 KiB moved from 3.776× to 2.867×, with GC on every
sample and one remaining miss at 4.436×. Use the paired 9.86% CPU
and 12.36% allocation reductions for attribution. Peers, 4 MiB LIMIT,
frame and varchar each missed once without GC. All four had lower
median CPU in alternating measurements. Track 64 KiB LAG separately,
up 10.02% in alternating builds with no singleton shortcut. An isolated
24-pair follow-up won 9/24 with CPU up 2.93%, elapsed down 0.64%
and allocation unchanged. Keep this possible slowdown visible.

The [window tests](t/interop/windows.py) passed 367 C comparisons plus
resume, spill, cancellation and recovery checks. A separate 54-case
comparison covered late duplicates, NULLs and whole partitions.
Run `python3 affected.py`, `python3 summary.py` and the three
`*dual-report.py` scripts in `../pg-ha-artifacts/pg-window-peer.a2T21W`.
The supplemental comparisons leave Suite v1 unchanged.

## P06 accounting for packed integer sorts

PostgreSQL's [tuplesort_puttuple_common](../backend/utils/sort/tuplesort.c#L1076)
charges the tuple size supplied by its caller. In pg-lisp, the window
and projection packers already validate fixed vector lengths, key types
and payload layouts before accepting a row. On builds with 32-bit signed
integers fitting in fixnums, each accepted row has the same logical
charge. Store it on that run. Recompute the ordinary charge on rejection
and keep the maximum across runs for the merge. A prior oversized spill
can make that maximum much larger than the current charge.

At `42dbc16fc62`, the generic value charge accounted for 24/333 CPU
samples on 64 KiB NULLS FIRST and 14/291 on partitioned rank. A separate
scan and projection reuse trial saved 5.8% allocation but won only
61/128 CPU pairs on the eight window controls. Discarded it.

Alternate two warm builds eight times per case and memory setting,
checking five executions of each 1,000-row query against C per observation.
Use CPU 10 for the eight window controls and CPU 12 for four partition
stacks. Each cell reports medians of paired changes.

| work_mem | CPU wins | CPU | Elapsed | Allocation |
|---|---:|---:|---:|---:|
| 64 KiB | 81/96 | −10.09% | −1.69% | <0.01% |
| 4 MiB | 58/96 | −4.54% | −3.03% | <0.01% |

In a separate trace of the four partition stacks, all four 4 MiB cases
accepted zero packed offers. At 64 KiB, LIMIT accepted 1,030 and the
others accepted 1,930 each. These counts exclude the ordinary prefix.
Three fresh samples per setting on CPUs 8 and
16 plus six spill controls on CPU 6 gave the following results against C.

| Workload | CPU pairs ≤3× | CPU pairs ≤2× | Candidate C peak / growth KiB | Candidate Lisp peak / growth KiB |
|---|---:|---:|---:|---:|
| Windows | 45 → 45/48 | 27 → 26/48 | 17,464 / 3,104 | 163,384 / 3,764 |
| Partitions | 24 → 22/24 | 10 → 17/24 | 17,788 / 3,336 | 161,308 / 1,748 |
| Spill | 18 → 18/18 | 12 → 14/18 | 20,420 / 5,972 | 160,728 / 696 |

Both builds passed 29/30 CPU medians at 3× and 90/90 RSS growth pairs
at 2×. NULLS FIRST at 64 KiB moved from 4.364× to 3.893× with median GC
CPU of 5.446 and 4.094 ms. The two additional misses were LIMIT at
4 MiB (2.989× median, 3.569× worst) and singleton partitions at 64 KiB
(2.538×, 3.040×). Their alternating CPU changes were −0.57% and −9.69%.
Across all 90 fresh pairs, Lisp CPU rose from 529 to 559 ms and C CPU
from 261 to 292 ms. Allocation stayed near 225 MB.

Run `python3 dual-report.py`, `python3 gdual-report.py` and
`python3 summary.py` in `../pg-ha-artifacts/pg-window-order.BNkKo4`.
These supplemental measurements leave Suite v1 unchanged.

## Consuming compact hash buckets in aggregates

Plain equijoin aggregates can consume every match for a probe row
before the next iterator pull. With a resident compact build, walk
the bucket directly and skip reconstructing a resumable entry for
each pair. As in [ExecScanHashBucket](../backend/executor/nodeHash.c),
check key equality after comparing hashes. Poll for interrupts and
mark preserved build rows only on matches. Spilled, instrumented and
residual joins retain the single-entry path.

Against `84665163240`, two warm servers alternated in ABBA order with
64 kB work memory. Plans and results matched. CPU 9 ran ten pairs of
60 queries each. CPU 8 separately ran 30 pairs of three queries, the
batch size used by these [P05 cases](t/hash-join-holdout.py). Times
are median server CPU in ms including GC.

| Case | 60 queries | Wins | 3 queries | Wins | Fresh median × C |
|---|---:|---:|---:|---:|---:|
| Integer projection | 41.69 → 37.83 | 10/10 | 2.36 → 2.15 | 29/30 | 1.893 → 1.808 |
| Right join | 47.99 → 45.26 | 9/10 | 2.71 → 2.47 | 27/30 | 1.750 → 2.512 |
| Full join | 49.23 → 48.20 | 8/10 | 2.76 → 2.50 | 29/30 | 1.949 → 1.831 |

Across the 30 long pairs, median CPU fell 7.47%, elapsed time fell
4.14% and allocation rose 0.47%. GC CPU totaled about 9.4 ms per
arm. Median CPU in the four controls (int4 and int8 residuals, text
and wide left joins) fell 0.65–2.09%.

Fresh P05.join subsets on CPUs 6, 8, 10 and 12 kept 15/15 CPU
medians within 3× C. CPU pairs at 3× moved from 45 to 44 of 45 and
at 2× from 32 to 31. The last projection pair took 3.626 / 1.066 ms
(Lisp / C). The fresh right join slowed from 2.791 to 3.564 ms on
Lisp despite the paired gains. All 45 growth pairs stayed within 2×.
Maximum growth went from 3,136 / 13,300 to 3,676 / 13,404 KiB and
absolute peaks from 164,336 / 27,824 to 166,524 / 28,196 KiB.
These subset runs leave the Suite v1 qualification unchanged.

The [collision test and full-join property](t/rove/join-tests.lisp)
cover unequal keys with identical hashes, duplicate matches, both
build orientations and spill. Strict compilation, 2,586 Rove tests,
1,178 legacy checks, portal snapshots and the join differential
against C passed. Archive `../pg-ha-artifacts/pg-bucket.aYWkrc`
includes the initial prototype separately.

## Counting hash pairs with integer comparisons

For COUNT(*) over an equijoin with a residual integer comparison
such as `l.id < r.id`, test the columns on the two input rows after
the equality recheck. As in [ExecHashJoinImpl](../backend/executor/nodeHashjoin.c),
only a passing pair marks either row matched. Null extension skips
the comparison. The count consumer needs only a marker, so it avoids
assembling the row and presence metadata. Instrumentation, origin
tracking and general expressions retain the ordinary row path.

On CPU 9 with 64 kB work memory, two warm servers alternated in
ABBA order against `997f9962d92`. Each arm ran ten batches of 60
checked queries per case. Plans matched. Times are medians in ms,
including GC. The last column compares separate frozen P05.join
subset runs against C, starting with the Cartesian sum milestone.

| Key | CPU before → after | Elapsed before → after | Allocation change | CPU wins | Median × C |
|---|---:|---:|---:|---:|---:|
| int4 | 49.89 → 44.34 | 65.73 → 56.90 | −0.02% | 10/10 | 2.24 → 1.748 |
| int8 | 55.10 → 47.12 | 72.04 → 60.59 | −0.21% | 10/10 | 2.07 → 1.903 |

Across the ten batches, GC CPU changed from 3.77 to 4.04 ms for
int4 and from 3.92 to 3.64 ms for int8. Five control CPU changes
ranged from −3.79% for full joins to +1.30% for text joins.

All 15 P05.join CPU medians met 3×. Full phases fell from 15 to 13,
pairs from 45 to 43 at 3× and from 30 to 28 at 2×. The first
int4 residual and parameterized index samples reached 3.094× and
3.085×. The frozen samples lack GC counters. Follow-up ABBA controls
with 12 executions per batch measured +0.84% CPU for parameterized,
+0.49% for lateral, +0.40% for int4 scan and +2.05% for mixed scan.
Mixed scan median allocation rose from 290,360 to 344,848 bytes.
All 45 RSS growth pairs met 2×. Maximum absolute peak and growth
were 164,900 and 3,268 KiB on Lisp, 28,260 and 13,484 KiB on C.
The subset leaves the full Suite v1 score unchanged.

Archive `../pg-ha-artifacts/pg-pairqual.FF3Xn3` includes the scripts,
plans, results and test logs. Strict compilation, portal lifecycle,
2,584 Rove tests, 1,178 legacy checks and the join differential passed.
Full joins exercise reversed inputs and spill at 64 kB. The property
compares count markers with ordinary rows for nullable operands,
both build sides and all six comparison operators.

## Integer sums over Cartesian products

The P05 cross join sums two integer columns over 200 × 240 pairs.
As in [ExecNestLoop](../backend/executor/nodeNestloop.c), the executor
pulls the outer row first. The first inner pass still evaluates each
pair. For a sealed resident replay, the non-NULL count, sum and largest
absolute value of the inner operand suffice for subsequent addition,
subtraction and multiplication. The outer loop still polls each time.
An instrumented check observed one initial pass and 199 reductions.

The bounds must prove that every term fits its SQL type and every
intermediate bigint transition fits, even if later terms cancel it.
All sums must pass before any state changes. Uncertain outer rows and
spilled inputs replay normally. Tests compare mixed sums, reversed
operands, NULLs and overflow with C for int2, int4 and int8. The
instrumented differential run reduced 1,610 scans and declined 326.

Two warmed servers on CPU 9 alternated in ABBA order against
`d270f0a6117` at 64 kB. Plans and results matched. Across ten pairs
of 12 executions, median CPU fell from 43.77 to 3.28 ms (10/10 wins)
and wall time from 48.66 to 6.14 ms. Median allocation was nearly
unchanged at 911,728 vs 911,752 bytes. Neither arm recorded GC.
The six controls used 24 executions per arm. Median CPU changes ranged
from −0.65% to +2.46%, including +2.46% and +2.20% for right and full.

The separate frozen P05.join subset passed 45/45 at 3× CPU, 30/45
at 2× CPU (previously 24) and 45/45 at 2× RSS growth. The cross median
fell from 2.424× to 0.200× C, accounting for three new 2× passes.
Lisp and C absolute peaks reached 166,384 and 27,980 KiB, respectively.
Maximum growth above ready reached 6,980 and 13,420 KiB.

The int4 residual lost two 2× passes. Additional ten-pair comparisons
of 60 executions per arm measured +4.02% and +6.12% CPU for int4 and
int8 residuals. Reversing launch and trial order gave −0.88% and
−1.54%. With two candidate servers the second took 1.53% and 2.31%
more CPU. These HashAggregate plans do not enter the Cartesian path.
Keep watching both in future qualifications. Suite v1 is unchanged.

Archive `../pg-ha-artifacts/pg-cross-reduction.W05hlj` contains raw
traces, scripts and tests. Strict compilation, portal lifecycle,
2,582 Rove tests, 1,178 legacy checks and the join differential passed.
The first property fixture omitted the reordered outer row's padding.
The corrected fixture passed all 96 trials.

## Aggregating hash join pairs directly

For plain ungrouped counts and integer transitions over an equijoin,
bind input slots once as in PostgreSQL's `ExecBuildAggTrans`. Consume
each pair after the key recheck and logical side selection, before
copying a joined row or assembling presence metadata. The same join
loop owns null extension, match tracking, interrupts and spill replay.
Residuals, instrumentation and expressions still use row delivery.

Against `c3db7ce4900`, two fresh servers shared one CPU and alternated
in ABBA order at 64 kB. Ten pairs per case each ran 60 checked queries
per arm. Plans matched. Times are medians in ms including GC. The
last two columns use independent three-pair P05.join control runs.

| Case | CPU before → after | Wall before → after | CPU wins | Previous × C | New × C |
|---|---:|---:|---:|---:|---:|
| int4_right | 54.49 → 48.32 | 68.89 → 60.13 | 10/10 | 2.203 | 1.847 |
| int4_full | 58.33 → 51.84 | 74.15 → 66.41 | 10/10 | 2.388 | 2.040 |
| int4_projection | 49.11 → 41.53 | 63.41 → 53.78 | 10/10 | 2.417 | 1.819 |

Median allocated bytes fell 0.24–0.66%. The four unchanged paths had
mixed CPU results. Ratios of medians changed +1.38% for int4 residual,
+1.07% for int8 residual, +3.55% for text and −2.87% for wide left.
CPU wins were 3, 4, 4 and 7 of ten respectively. Watch the residuals
in the next qualification. All 45 P05.join pairs passed 3× CPU, up
from 44. At 2×, CPU passed 24 vs 21 previously and RSS growth passed
45. These controls preceded moving key validation into the key binder
and guarding the right width. The final build passed all 27 fixed
P05.spill pairs at 2× CPU and RSS growth.

| Maximum KiB | Lisp peak | C peak | Lisp growth | C growth |
|---|---:|---:|---:|---:|
| P05.join | 166200 | 28036 | 6932 | 13488 |
| P05.spill | 247668 | 111872 | 87936 | 97156 |

This subset leaves Suite v1 qualification unchanged. See
`../pg-ha-artifacts/pg-join-count.qTBG58` for paired inputs, traces,
controls and test logs. Strict compilation, portal lifecycle, 2,581
Rove tests, 1,178 legacy checks and C differential tests across ten
key types passed. The property checks duplicate matches and both
unmatched sides under build reversal and two memory budgets.

## Sorting relative windows on scan rows

On `9a2fd32e957`, four of the [twelve LEAD/LAG cases](#terminal-lead-and-lag)
copied the scan row into a padded vector before building the window sort
keys. The [terminal reader](backend/executor/exec_cursor_window.lisp)
now keeps the owned scan row and restores column references for both
LEAD/LAG and the final sort. The window sort computes keys only if it can
preserve their evaluation order and multiplicity. A computed key reused
by an argument or the final sort still needs a materialized slot.

Six alternating pairs per case, eight executions per arm, include GC.
Changes are paired medians on the four affected cases. Pass counts cover
all twelve cases.

| work_mem | CPU change | Allocation change | CPU ≤3× | CPU ≤2× |
|---|---:|---:|---:|---:|
| 4 MiB | −11.39% | −16.24% | 68 → 71/72 | 33 → 39/72 |
| 64 KiB | −6.35% | −14.73% | 64 → 66/72 | 19 → 20/72 |

At 64 KiB small partitions cost 15.75% more CPU in the short comparison.
Repeating all four affected cases with 16 pairs of 20 executions each,
small partitions won 13/16 and saved 7.89% CPU. Together they won 52/64,
saved 7.21% CPU and 14.81% allocation, and went from 59 to 64/64 at 3×.
All 15 moving RANGE control medians passed 3× at both settings, with
178 → 179/180 passing observations.

Three fresh starts per setting went from 65 to 72/72 at 3× CPU and
27 to 34/72 at 2×. Small partitions at 4 MiB fell from 7.192× to
1.978× and wide partitions at 64 KiB from 6.806× to 1.866×. Measured
GC CPU fell from 14.27 ms to zero. All 72 RSS growth pairs passed 2×.
Maxima in KiB were 1,664 growth and 161,904 absolute for Lisp, 5,924
and 20,192 for C. A separate 4 MiB run overlapping formatting passed
36/36 CPU and 24/36 RSS. Its second server had already peaked at
351,636 KiB before sampling. The archive retains that run alongside
the stable-cache measurements.

Archive `pg-relative-cost.SBFuiD` includes the parent definitions, plans,
profiles, raw results and 18 additional SQL comparisons against C.
These are supplemental measurements. Suite v1 is unchanged.

## Reverse-ordered projections

On `e084552b12a`, [ordered projection collection](backend/executor/exec_sort.lisp)
abandoned a run on the first inversion. The first unequal pair now
establishes direction. For reverse input, the stack already has the
requested key order. The reader relinks each equal-key group in arrival
order. A turn or budget rejection still replays the original prefix
before sorting. Only the reverse reader counts the retained rows.

Use the [same six cases in both directions](#fixed-point-float-coefficients)
and four decimal controls with ten alternating pairs each. CPU includes
GC. Changes are medians of paired differences.

| Group | CPU wins | CPU change | Allocation change | CPU ≤3× | CPU ≤2× |
|---|---:|---:|---:|---:|---:|
| DESC | 50/60 | −6.71% | −22.98% | 56 → 58 | 2 → 8 |
| ASC | 27/60 | +1.43% | −0.04% | 53 → 51 | 4 → 0 |
| Decimal ASC | 21/40 | −0.32% | +0.01% | 40 → 40 | 12 → 6 |

The initial version counted rows on every input. It gained 16 DESC
passes at 3× and lost five forward passes. In the final comparison
the total held at 149/160 with all 16 medians passing, while 2× fell
from 18 to 14. Forward controls cost 0.55% more CPU overall. The
largest ASC slowdowns were decimal multiplication and reverse division
at 8.59% and 6.52%. Keep both as controls. DESC allocation fell in
60/60 pairs and GC CPU fell from 27.11 to 7.01 ms. Excluding GC as a
diagnostic, DESC still won 51/60 pairs with a 4.77% median reduction.

Fresh processes ran each direction separately three times. ASC used
CPU 12 and DESC used CPU 8. All RSS growth pairs met 2×. Maximum peak
and growth above ready are in KiB.

| Run | Float4 CPU | Float8 CPU | CPU ≤3× / ≤2× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|
| ASC parent | 3.054× | 2.818× | 16 / 0 of 18 | 161,344 / 1,060 | 17,568 / 3,108 |
| ASC final | 2.180× | 2.466× | 18 / 1 of 18 | 161,356 / 1,044 | 17,564 / 3,172 |
| DESC parent | 2.558× | 2.917× | 15 / 0 of 18 | 161,332 / 1,028 | 17,536 / 3,204 |
| DESC final | 2.671× | 2.876× | 17 / 0 of 18 | 161,300 / 1,000 | 17,564 / 3,236 |

C timing varied. For example, fresh ASC float4 took 3.88 then 5.87 ms
on C and 11.74 then 12.75 ms on Lisp. Use the paired results to judge
the change. The remaining fresh miss was DESC reverse division at
3.471×. All 96 integer width, NULL placement, inversion and memory
checks matched C. See supplemental archive `pg-sort-direction.ZCK5ic`.
Suite v1 is unchanged.

## Fixed-point float coefficients

On `80e9304eb12`, [float encoding](backend/executor/exec_result.lisp)
still allocated a string of decimal digits per nonzero value. The
[converter](backend/utils/adt/float.lisp) now searches for the shortest
decimal inside PostgreSQL's [open rounding interval](../common/ryu_common.h)
and gives the wire integer writer the coefficient and scale. This covers
default shortest output from 1/32 in magnitude up to the scientific
notation cutoff. The general printer handles the remaining cases.

Repeat the [same ten alternating pairs](#binding-arithmetic-projections)
per case with 18 executions per arm. CPU includes GC. Ratios are
medians relative to C and changes are medians of paired differences.

| Division | Parent | Final | CPU wins | CPU change | Allocation change |
|---|---:|---:|---:|---:|---:|
| Float4 ASC | 3.113× | 2.594× | 10/10 | −14.62% | −21.17% |
| Float8 ASC | 3.130× | 2.671× | 9/10 | −14.35% | −22.71% |
| Float4 DESC | 3.127× | 2.934× | 9/10 | −7.12% | −16.62% |
| Float8 DESC | 3.264× | 3.034× | 7/10 | −6.27% | −18.30% |

Float CPU passes rose from 8 to 31 of 40 at 3×. Allocation fell in
all 40 pairs. The 120 integer and decimal controls went from 113
to 115 passes. Combined CPU passes rose from 121 to 146 of 160 and
held at 11 within 2×. The initial version using fixnum declarations
passed 148/160 against 125/160, with 6 against 7 at 2×.

Fresh processes ran all six ASC cases three times on CPU 12. All 18
RSS growth pairs passed 2× in each run. Peak and maximum growth
above ready are in KiB.

| Build | Float4 CPU | Float8 CPU | CPU ≤3× / ≤2× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|
| Parent | 3.336× | 3.311× | 12 / 0 of 18 | 161,268 / 1,056 | 17,500 / 3,172 |
| Initial | 2.457× | 2.165× | 18 / 2 of 18 | 161,224 / 912 | 17,628 / 3,364 |
| Final | 2.544× | 2.737× | 17 / 1 of 18 | 161,340 / 1,028 | 17,692 / 3,428 |

Fresh float4/float8 CPU went from 12.44/12.38 to 10.93/11.09 ms
on Lisp and 3.73/3.74 to 4.30/4.05 ms on C. One float8 sample took
3.039×. GC moved from multiplication to reverse division. Float text
encoding accounted for 21/264 CPU samples, down from 48/229.

SQL and wire spelling matched the pinned C build's
[float4](../common/f2s.c) and [float8](../common/d2s.c) converters on
102,156 and 224,694 sampled values respectively. All 864 precision
fields and 1,568 arithmetic outcomes matched C. See supplemental
archive `pg-float-digits.EacPZz`. Suite v1 is unchanged.

## Binding arithmetic projections

Starting from `80707c375cf`, use the same [ordered expressions](#already-ordered-projections)
and decimal controls. Following [ExecBuildProjectionInfo](../backend/executor/execExpr.c),
the [projection binder](backend/executor/exec_projection.lisp) resolves
operators and cast types once per iterator. It shares the interpreter's
operand validation and the routine executor's row readers. Nine of ten
expressions bound in a server trace. The nullable division with NULLIF
remained on the interpreter.

Ten alternating pairs per expression compared the parent and final
evaluators against C with 18 executions per arm. CPU includes GC.
Changes are medians of paired differences.

| Group | CPU wins | CPU change | Allocation change | CPU ≤3× | CPU ≤2× |
|---|---:|---:|---:|---:|---:|
| Six ASC | 49/60 | −11.42% | +0.49% | 37 → 57 | 0 → 2 |
| Six DESC | 48/60 | −13.71% | +0.02% | 26 → 36 | 0 → 0 |
| Decimal controls | 37/40 | −11.08% | +0.28% | 40 → 39 | 1 → 7 |

Across 140 bound pairs CPU fell 13.86% and elapsed fell 3.08%.
The 20 NULLIF controls held at 17 passes with CPU up 0.25%.
The signed decimal control lost one pass but improved in nine pairs.
Float4 and float8 medians reached 2.733× and 2.845× ASC, and 3.181×
and 3.329× DESC. The earlier version without unary binding passed
128/160 at 3× against 92/160 for its parent. The final comparison
passed 132/160 against 103/160.

Fresh processes ran the six ASC cases three times on CPU 12. All 18
RSS growth pairs passed 2× and no CPU pair met 2× in each run.
Peak RSS and maximum growth above ready are in KiB.

| Build | Float4 CPU | Float8 CPU | CPU ≤3× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|
| Parent | 3.493× | 3.508× | 9/18 | 161,348 / 1,160 | 17,696 / 3,236 |
| Initial | 2.931× | 3.168× | 14/18 | 161,324 / 1,096 | 17,628 / 3,364 |
| Final | 3.588× | 3.577× | 11/18 | 161,216 / 940 | 17,440 / 2,916 |

Fresh float4/float8 CPU went from 14.10/13.91 to 13.21/13.90 ms on
Lisp and 4.06/4.44 to 3.82/3.80 ms on C. Both widths still miss the
target. Float text encoding accounted for 48/229 CPU and 137/676
allocation samples in the final profile. All 113 row and error checks
and 1,568 arithmetic outcomes matched C. See supplemental archive
`pg-expr-init.bhHorq`. Suite v1 is unchanged.

## Floating-point arithmetic and exception modes

On `30444364ff0`, reading and setting floating-point modes accounted
for 60/349 CPU samples on the two [ordered float divisions](#already-ordered-projections).
The [arithmetic evaluator](backend/utils/adt/float.lisp) can keep the
current modes for bounded operands when the inexact flag is already
set and its trap is disabled. Outside these bounds it retains the
guarded operations and [PostgreSQL range checks](../include/utils/float.h).
The mode functions accounted for 2/266 samples after the change.

Use the same ten alternating pairs of 18 executions per arm and
expression, with CPU including GC. Ratios are medians relative to C.
Changes are medians of paired differences.

| Division | Parent | Candidate | CPU wins | CPU change | Elapsed change |
|---|---:|---:|---:|---:|---:|
| Float4 ASC | 4.083× | 3.451× | 8/10 | −17.16% | −4.11% |
| Float8 ASC | 4.188× | 3.541× | 10/10 | −14.29% | −2.45% |
| Float4 DESC | 4.440× | 3.633× | 9/10 | −19.16% | −5.65% |
| Float8 DESC | 4.373× | 3.805× | 10/10 | −14.84% | −1.28% |

Across 40 affected pairs median CPU fell 15.35% with flat allocation.
Each arm met 3× once, on different float4 pairs. The 120 integer and decimal controls
do not call this evaluator. Their median CPU rose 0.75%, elapsed fell
0.19% and allocation changed by less than 0.01%. Each group lost one
3× observation, from 31 to 30 of 60 ASC, 32 to 31 of 60 DESC and 35 to
34 of 40 decimal. The sole 2× observation on signed decimal was lost.

Fresh processes ran all six ASC cases three times on CPU 12. Parent
and initial candidate passed 8/18 CPU at 3×. Float4 gained one pass
while decimal multiplication lost one. The final build passed 10/18
with two more integer passes than the parent. Every build passed
18/18 RSS growth at 2× and none met 2× CPU. Peak and maximum growth
are in KiB.

| Build | Float4 CPU | Float8 CPU | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|
| Parent | 4.233× | 4.466× | 161,344 / 1,032 | 17,568 / 3,172 |
| Candidate | 3.432× | 3.909× | 161,424 / 1,092 | 17,820 / 3,364 |
| Final | 3.133× | 3.311× | 161,456 / 1,144 | 17,744 / 3,300 |

C CPU medians rose from 3.82/3.76 ms to 4.78/4.86 ms for float4/float8
between parent and final. Lisp went from 16.27/16.64 to 14.98/16.11 ms.
Use the alternating pairs above to estimate the arithmetic speedup.

After the paired runs, the mode property exposed a fallback issue on
both builds. SBCL's generic zero comparison set inexact on fractions.
The final build compares against floating-point zero and passed the
server check with inexact traps and accrued flags independently toggled.
All 1,568 arithmetic outcomes matched C, including 52 division errors
and 48 range errors. All 864 text precision fields matched. See
supplemental archive `pg-float-cpu.sCEO7C`. Suite v1 is unchanged.

## Already ordered projections

On `cf6bc05ecc2` the [six ordered expressions and four decimal controls](#exact-integer-casts-in-ordered-arithmetic)
all sort on a single integer column. Following the adjacent comparisons in
[tuplesort.c](../backend/utils/sort/tuplesort.c), the [executor](backend/executor/exec_sort.lisp)
checks order while collecting projections. A single forward reader can
reuse one sort record. An inversion or a charge above one eighth of
work_mem sends the saved keys and projections to the ordinary sorter.

Each alternating pair compares 18 executions per arm against the same
C server. CPU includes GC. Changes are medians of paired differences.

| Cases | CPU wins | CPU change | Allocation change | CPU pairs ≤3× | CPU pairs ≤2× |
|---|---:|---:|---:|---:|---:|
| Six ordered expressions | 51/60 | −6.34% | −22.62% | 22 → 30 | 1 → 1 |
| Four decimal controls | 30/40 | −5.51% | −19.01% | 24 → 31 | 0 → 0 |
| Six expressions with DESC fallback | 31/60 | −0.56% | +0.05% | 36 → 31 | 1 → 0 |

Allocation fell in all 100 ordered pairs. DESC retained the same four
passing medians. Its five lost observations were in reverse, integer
and nullable division. The largest paired median slowdown was 3.91%
on integer division. The ordered large decimal control still took 3.071×.

Fresh processes on CPU 12 ran the same six expressions three times.
Peak RSS and maximum growth above ready are in KiB.

| Build | Float4 CPU | Float8 CPU | CPU ≤3× / ≤2× | RSS ≤2× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|---:|
| Parent | 4.238× | 3.995× | 6 / 0 of 18 | 18/18 | 161,180 / 1,044 | 17,568 / 3,176 |
| Candidate during rebuild | 3.434× | 3.846× | 11 / 0 of 18 | 12/18 | 341,568 / 87,744 | 17,720 / 3,300 |
| Final with warm build cache | 3.657× | 3.246× | 11 / 2 of 18 | 18/18 | 161,316 / 948 | 17,812 / 3,364 |

The first candidate process overlapped formatting and recompilation.
Its peak was already 341,568 KiB before the first measurement and stayed
there for all six queries. The final run used the same warm cache
protocol as the parent. See supplemental archive `pg-sort-ordered.62kXVj`.
Suite v1 is unchanged.

## Floating-point text in DataRow buffers

On `063b26b8437`, [float output](backend/utils/adt/float.lisp) built
strings for fixed-point values before the [wire encoder](backend/executor/exec_result.lisp)
copied them into DataRow buffers. The encoder now uses the rounded digits
and point position directly. SQL and wire output share notation selection
and read the current integer `extra_float_digits` setting without a text
round trip, as in [float8out_internal](../backend/utils/adt/float.c).

Use the [same six cases and four controls](#exact-integer-casts-in-ordered-arithmetic)
with ten alternating pairs each. CPU includes GC. On CPU 8 all 20
float batches allocated less and 17 used less CPU. Neither width met
3×. The table shows median ratios and paired changes before the final
cleanup that combined precision calculations.

| Division | Parent | Candidate | CPU | Elapsed | Allocation |
|---|---:|---:|---:|---:|---:|
| Float4 | 5.254× | 4.416× | −13.91% | −4.22% | −30.52% |
| Float8 | 5.411× | 4.799× | −12.57% | −2.60% | −29.70% |

Across all six cases CPU passes held at 25/60 within 3×. Integer
division lost one pass and nullable division gained one. The separate
decimal controls on CPU 12 went from 28 to 29 of 40. No arm reached
2× CPU. The CPU 6 profile attributed 62/351 CPU and 134/763 allocation
samples to small-row encoding, down from 162/585 and 464/1,106.

Fresh runs on CPU 12 used three pairs per case. All RSS growth pairs
met 2× and no CPU pair met 2×. Peak and maximum growth are in KiB.

| Build | Float4 CPU | Float8 CPU | CPU pairs ≤3× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|
| Parent | 5.255× | 6.042× | 6/18 | 161,240 / 1,012 | 17,824 / 3,364 |
| Candidate | 3.503× | 3.746× | 9/18 | 161,300 / 1,036 | 17,696 / 3,364 |
| Final | 3.905× | 4.182× | 9/18 | 161,048 / 788 | 17,496 / 3,236 |

C CPU varied and runs overlapped work on separate cores. In the final
sequence GC moved from float8 to the decimal product expression, which
missed twice at 3.099× median. All 864 fields in the precision comparison
matched C, including both setting extremes, reset and rollback. See
supplemental archive `pg-float-wire.qhPZeZ`. Suite v1 is unchanged.

## Exact integer casts in ordered arithmetic

Starting at `4cc0033464f`, compare the [six ordered expressions](#typed-arithmetic-in-ordered-projections)
on CPU 8 and the four decimal division controls on CPU 12. Alternate
ten pairs per case with C between arms, 18 executions per batch and
4 MiB work memory. Check every result. Like [C integer casts](../backend/utils/adt/float.c),
the [Lisp cast dispatcher](backend/utils/adt/sql-casts.lisp) can convert
an integer directly when its magnitude is at most 2²⁴ for float4 or
2⁵³ for float8. Larger magnitudes retain masked conversion for rounding.
Both signs and both tie directions were checked. All 506 integer cast
outputs and 324 decimal values agreed with C in separate boundary checks.

| Expression | Median CPU ratio before / after | Paired CPU | Wins | Elapsed | Allocation |
|---|---:|---:|---:|---:|---:|
| Float4 division | 6.109× / 5.034× | −15.36% | 9/10 | −5.24% | −0.05% |
| Float8 division | 6.485× / 5.280× | −20.97% | 10/10 | −5.81% | +0.14% |

Neither float case met 3×. The six cases went from 28 to 27 of 60
within 3× CPU, losing one reversed decimal division sample. Separate
decimal controls went from 33 to 38 of 40. Neither comparison had a
2× CPU pass. The candidate profile recorded 42/585 CPU samples setting
floating-point modes, down from 81/483. Encoding small rows accounted
for 162/585 samples. Float output recorded 76 and session
setting lookup recorded 45, including 43 from VALUE->TEXT. Row encoding also accounted for 464/1,106 allocation
samples. Investigate text output and per-field setting conversion next.

Three fresh server pairs per case on CPU 12 passed 8/18 then 10/18
at 3× CPU, and 0/18 then 1/18 at 2×. Use the alternating comparison
to estimate gains. Fresh float8 CPU rose from 29.08 to 29.93 ms while
C rose from 3.72 to 5.68 ms. Every fresh RSS growth pair met 2×.
Peak and maximum growth in KiB went from 161,092 / 884 to 161,124 / 784
for Lisp and 17,696 / 3,172 to 17,560 / 3,172 for C. Other work ran
on separate cores. See archive `pg-float-cast.3oQ06P`. Suite v1 is unchanged.

## Typed arithmetic in ordered projections

On `84dbd4ce25b`, binary expression evaluation accounted for 207 of
426 CPU samples on the four ordered numeric divisions below, including
41 in decimal division. The sort comparator accounted for three and
numeric text encoding for 19. [C expression setup](../backend/executor/execExpr.c)
selects a strict two-argument step for eligible functions.
The [Lisp evaluator](backend/executor/exec_expr.lisp) now uses the
analyzed operand and result types to reach numeric and floating-point
arithmetic before testing unrelated operators. Both arguments still run
before the NULL check. Operand checks keep overloaded subtraction on
its existing path, including dates and WAL positions.

On CPU 12 alternate ten pairs per case with C between arms. Each
batch executes the same ordered projection 18 times over 1,000 rows
at 4 MiB, checking every result. Ratios are medians versus C. Changes
are median paired percentages. CPU includes GC.

| Division | Parent | Candidate | CPU | CPU pairs ≤3× |
|---|---:|---:|---:|---:|
| Signed | 3.399× | 2.809× | −16.51% | 0 → 8 |
| Fractional | 3.107× | 2.660× | −16.04% | 3 → 8 |
| Large | 3.654× | 2.932× | −18.85% | 0 → 8 |
| Scaled | 3.029× | 2.463× | −16.73% | 4 → 7 |

CPU improved in 34/40 pairs with a median reduction of 16.92%.
Elapsed time fell 3.88% and allocation changed by +0.02%. Neither
arm reached 2× CPU. Three fresh pairs per case on CPU 12 went from
1/12 to 11/12 within 3× CPU and 0/12 to 1/12 within 2×. Large inputs
still missed once at 3.347×. C CPU varied between runs. Use the
alternating pairs to estimate the gain. All fresh RSS growth pairs
met 2×. Peak and maximum growth in KiB were 161,172 / 776 Lisp and
17,344 / 3,076 C before, 161,160 / 1,004 Lisp and 17,664 / 3,204 C after.

Six controls on CPU 14 went from 3/36 to 14/36 at 3×. The integer
control slowed 29.94% while C CPU ranged from 1.9 to 3.9 ms. Repeat
all six on CPU 8 with ten pairs of 18 executions. Integer CPU changed
by −1.16% and both arms passed 8/10. Across all six, passes went
from 12/60 to 36/60. Decimal multiplication and addition, reversed
division and nullable division reached 2.543×, 2.572× and 2.814×.
Float4 and float8 improved 14.75% and 10.82% but remained at 5.123×
and 5.625×. A candidate profile attributed 81/483 samples to setting
floating-point modes and 48/483 to float output. Runs overlapped
other work on separate cores. See archive `pg-numeric-sort.myq2wM`.
These diagnostics leave Suite v1 unchanged.

## Decimal division in moving averages

On `6b492b3e94d` an allocation profile of the same 15 RANGE queries
recorded 275 of 4,449 samples in single-digit bignum division and 274
in generic multiplication. [Numeric division](backend/utils/adt/numeric.lisp)
now carries the exact remainder through two decimal chunks for signed
32-bit coefficients at shifts 10–18. This keeps both scaled dividends
within 64-bit SBCL fixnums. The final coefficient can still be large.
As in [div_var_int64](../backend/utils/adt/numeric.c), round once after
the last digit. Weight selection and division share powers of ten through
exponent 38. SQL scale selection is unchanged.

On CPU 10 run three fresh server pairs at default work memory, three
executions per query. All 45 results matched C. The int2 AVG CPU median
went from 3.180× to 1.392×. Its three original samples incurred GC.
All 45 RSS growth pairs met 2× in both runs. Memory below is in KiB.

| Build | CPU ≤2× / ≤3× | Allocated MB per sequence | GC CPU total | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|
| Parent | 42 / 42 | 12.69 | 6.52 ms | 161,028 / 824 | 17,808 / 3,468 |
| Candidate | 45 / 45 | 11.70 | 0 ms | 160,996 / 940 | 17,716 / 3,272 |

Alternate six paired batches per query on the same Lisp server with C
between arms. All 84 AVG batches allocated less, by a median 11.41%
at 4 MiB and 9.39% at 64 KiB. All 30 CPU medians met 3× in both arms.
Across the 15 queries, 4 MiB CPU pairs held at 89/90 within 3× and
fell from 87 to 85 within 2×. At 64 KiB they fell from 88 to 87
within 3× and rose from 49 to 50 within 2×. The candidate missed on
int8 AVG and conditional SUM with GC, and COUNT at 3.017× without GC.

The sustained test alternated 12 pairs of ten complete sequences at
4 MiB on CPU 8. Allocation fell in every pair, by 7.91% at the median.
Total GC CPU fell from 27.96 to 23.12 ms. CPU and elapsed time were
flat (−0.38% and −0.23%). Both arms passed 12/12 at 2×. Treat the
fresh result as evidence of lower allocation with variable GC timing.

Independent ordered numeric divisions on CPU 12 used ten pairs of 18
executions each for signed, fractional, large and scaled inputs.
Splitting alone cost 1.99% CPU and reduced 3× passes from 18 to 12
of 40. With shared powers the paired median change was −0.73% and
passes went from 13 to 14 of 40. In this second comparison only the
scaled case met 3× at the median in either arm. Large inputs reached
3.392× and 3.494×. The holdouts remain open. See supplemental archive
`pg-window-entries.iGnKgV`. Suite v1 is unchanged.

## Reusing RANGE boundary positions

[PostgreSQL](../backend/executor/nodeWindowAgg.c) advances separate head
and tail positions within the partition. Each [RANGE seeker](backend/executor/exec_cursor_window.lisp)
now keeps its current row index and spill offset in one reader-owned
bookmark. Frame consumers copy the ordinal or reposition their reader
before the next seek. Other [replay readers](backend/executor/exec_iterator.lisp)
still return independent bookmarks by default.

Compare `3ffed5f447b` with the change in `../pg-ha-artifacts/pg-range-position.0pU0xI`.
Use the [same 15 queries](#scalar-keys-for-ordered-range-windows) and six
alternating pairs per query with C between arms. All 30 CPU medians
remained within 3×. Paired CPU changes were small and mixed.

| Memory and CPU | Allocation wins | Allocation | Median CPU change | CPU pairs ≤3× | CPU pairs ≤2× |
|---|---:|---:|---:|---:|---:|
| 4 MiB, CPU 10 | 82/90 | −5.95% | +0.63% | 89 → 90 | 88 → 90 |
| 64 KiB, CPU 14 | 81/90 | −3.50% | −0.05% | 89 → 88 | 63 → 63 |

Both candidate 64 KiB misses included GC. At 4 MiB on CPU 8, run ten complete
sequences per observation. All 12 pairs allocated less (median −7.76%).
GC CPU fell from 23.746 to 18.394 ms. CPU fell in 9/12 pairs (median
−2.34%). Both arms passed all 12 at 2×.

On three fresh server pairs per build, reverse the query order. Measured
GC CPU fell from 8.132 ms to zero. Int4 AVG accounted for both original
misses. CPU pairs at 3× rose from 43 to 45 of 45 and at 2× from 41 to 44.
Median summed CPU was 46.37 → 46.73 ms for Lisp and 85.74 → 88.02 ms
for C. Maximum peak / growth in KiB was 161,844 / 1,796 → 160,672 / 476
for Lisp and 17,892 / 3,408 → 17,612 / 3,412 for C. All 45 growth
pairs met 2×. The nine extrema controls retained 27/27 CPU pairs at 3×
and 27/27 growth pairs at 2×. Run `range-report.py`, `sequence-report.py`,
`fresh-total.py` and `control-report.py` with Python 3 in the archive.
These supplemental results leave Suite v1 unchanged.

## Scalar keys for ordered RANGE windows

On `cf8b49199a9`, window row decoration and ordered collection together
accounted for 2,991 of 7,291 allocation samples across the 15 moving
RANGE queries. For a terminal aggregate with a single integer ordering
column and no partition key, keep that value directly with the private
input row. Each [reader](backend/executor/exec_cursor_window.lisp) can
present it in a reusable one-element vector. As in PostgreSQL's
[WindowAgg](../backend/executor/nodeWindowAgg.c), frame boundaries
advance independently. The [collector](backend/executor/exec_sort.lisp)
still charges the ordinary representation. An inversion or budget
overflow restores key vectors before sorting or spilling.

Use the [moving average sequence](#decimal-division-in-moving-averages)
in `../pg-ha-artifacts/pg-range-alloc.PP6A6F`. Alternate the parent and
candidate functions around C six times per query, three executions per
observation. Compare all 1,000 rows. Changes include GC.

| Memory and CPU | CPU wins | Paired CPU | Allocation | CPU pairs ≤3× | CPU pairs ≤2× |
|---|---:|---:|---:|---:|---:|
| 4 MiB, CPU 10 | 55/90 | −3.43% | −11.79% | 90 → 90 | 85 → 89 |
| 64 KiB, CPU 14 | 48/90 | −0.94% | +0.04% | 87 → 88 | 70 → 70 |

All 30 CPU medians met 3× on both builds. At 4 MiB all 90 batches
allocated less. In 12 alternating pairs of ten complete sequences
on CPU 8, CPU fell in every pair (median −4.55%). Allocation fell
14.59% and total GC CPU fell from 25.095 to 21.879 ms. Both arms
passed 12/12 at 2×.

Three fresh server pairs per build ran the queries in reverse order.
Median allocation per sequence fell from 11.60 to 10.13 MB, but GC
CPU rose from 4.708 to 8.495 ms. One bigint AVG miss became three
int4 AVG misses (3.218× median), leaving 42/45 within 3× and 39/45
within 2×. Median summed fresh CPU rose from 45.34 to 48.23 ms for
Lisp and 82.32 to 87.27 ms for C. The sustained gain did not carry
over to fresh runs. All 45 growth pairs met 2×. Maximum peak / growth in KiB
was 161,024 / 1,360 → 161,824 / 1,772 for Lisp and 17,732 / 3,400 →
17,660 / 3,216 for C. The nine 5,000-row extrema cases retained 27/27
CPU pairs at 3× and 27/27 growth pairs at 2×, though their median
CPU ratio rose from 1.495× to 1.616×. All 72 integer ordering,
NULL and fallback comparisons matched C across both memory settings.
Run `final-report.py`, `final-long.py` and `control-report.py` with
Python 3 in the archive. Suite v1 is unchanged.

## Already ordered window inputs

On `4ca4466dbf4`, sort records accounted for 1,087 of 5,631 allocation
samples across the [15 moving RANGE queries](#terminal-range-input-rows).
The [sort collector](backend/executor/exec_sort.lisp) can keep the
evaluated rows with their source presence directly for the partition
readers. As in [spool_tuples](../backend/executor/nodeWindowAgg.c),
the readers need stable rows in window order. Verify every adjacent
pair before handing over the complete input. At the first inversion,
unsupported key or charge over one eighth of work_mem, feed the saved
rows to the ordinary sort in arrival order. Key expressions run once.

Alternate six paired batches per query on one Lisp server, with C
between arms. Disable the ordered collector for the original arm.
Each RANGE batch runs three executions. Each [relative and frame
batch](#sorting-projected-lead-and-lag-results) runs eight. CPU includes
GC. Changes are paired medians. At 4 MiB all 15 RANGE cases and four
of the 12 other cases took the ordered path. All 114 affected batches
allocated less. The four cases were nullable LEAD, variable LEAD and
LAG offsets and small partitions. Their median allocation fell 20.49%
and CPU fell 4.65%. At 64 KiB the collector fell back to sorting.

| work_mem, CPU | Cases | CPU wins | CPU | Elapsed | Allocation | CPU pairs ≤3× | CPU pairs ≤2× |
|---|---|---:|---:|---:|---:|---:|---:|
| 4 MiB, 14 | RANGE | 61/90 | −4.64% | −1.02% | −17.93% | 90 → 90 | 85 → 85 |
| 4 MiB, 14 | Relative and frame | 47/72 | −2.99% | −0.45% | −0.35% | 69 → 70 | 20 → 25 |
| 64 KiB, 10 | RANGE | 44/90 | +0.03% | +0.88% | +0.05% | 87 → 89 | 68 → 68 |
| 64 KiB, 10 | Relative and frame | 36/72 | +0.15% | +0.78% | +0.03% | 67 → 65 | 15 → 14 |

Both arms met 3× for all 54 CPU medians. Fresh server pairs on CPU 10
for RANGE and CPU 8 for relative and frame queries recorded more misses.
All RSS growth pairs met 2×. Peak and maximum growth below are in KiB.

| Fresh run | CPU medians ≤3× | CPU pairs ≤3× | CPU pairs ≤2× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|
| RANGE default parent | 15/15 | 43/45 | 39/45 | 161,088 / 880 | 17,604 / 3,408 |
| RANGE default candidate | 14/15 | 41/45 | 38/45 | 160,952 / 676 | 17,792 / 3,528 |
| Relative 4 MiB parent | 12/12 | 36/36 | 13/36 | 161,604 / 1,280 | 20,384 / 5,924 |
| Relative 4 MiB candidate | 11/12 | 33/36 | 15/36 | 161,432 / 1,116 | 20,192 / 5,796 |
| Relative 64 KiB candidate | 11/12 | 33/36 | 9/36 | 161,736 / 1,864 | 20,180 / 5,796 |

Median RANGE allocation per sequence fell from 15.42 to 12.73 MB.
GC hit all three int2 AVG samples (3.085× median), small partitions
at 4 MiB (6.936×) and wide partitions at 64 KiB (6.735×). One
SUM/COUNT sample missed without GC. For a sustained check, repeat the
same 12 relative and frame queries ten times per batch at 4 MiB.
Both arms passed 12/12 at 3×. Allocation fell 4.18%, CPU fell 0.59%
and total GC CPU went from 39.50 to 38.31 ms. GC remains an open gap.
Runs overlapped other work on separate cores. See supplemental archive
`pg-window-input.DN7Oe1`. Suite v1 is unchanged.

## Sorting projected LEAD and LAG results

The 4 MiB allocation profile attributed 1,096 of 8,290 sampled
regions to vector copies from `window-output-item`. A terminal
[sort](backend/executor/exec_cursor_sort.lisp) can consume an input row
before the next pull, as in [ExecSort](../backend/executor/nodeSort.c).
For bare LEAD and LAG targets the [window reader](backend/executor/exec_cursor_window.lisp)
now hands it a fresh target vector and a borrowed input row.
The sort extracts unprojected column keys immediately. Keys that
require an unwritten window slot still take the ordinary path.

Use the [same 12 queries](#reusing-resident-rows-for-window-lookups)
at `12c538c0246`. Tracing identified four affected queries at each
memory limit. They cover partitioned LEAD, variable offsets on wide
partitions, skewed LAG and small partitions. Alternate six pairs of
eight executions per query in one Lisp server, replacing the new input
helper with a function returning NIL for the ordinary arm. Run C between
arms and check every result. Include GC in paired median changes.

| work_mem, CPU | Cases | CPU wins | CPU | Elapsed | Allocation | CPU pairs ≤3× | CPU pairs ≤2× |
|---|---|---:|---:|---:|---:|---:|---:|
| 4 MiB, 14 | Four affected | 12/24 | −0.24% | +0.03% | −22.86% | 22 → 24 | 4 → 9 |
| 4 MiB, 14 | All 12 | 39/72 | −0.81% | +0.03% | −0.79% | 70 → 72 | 29 → 35 |
| 64 KiB, 10 | Four affected | 14/24 | −5.07% | −0.30% | −24.07% | 22 → 23 | 2 → 4 |
| 64 KiB, 10 | All 12 | 40/72 | −3.07% | −0.40% | −0.62% | 67 → 69 | 14 → 17 |

All 48 affected pairs allocated less. CPU changes were variable,
especially at 4 MiB. All 12 CPU medians met 3× in both arms at both
limits. Fresh runs on CPU 8 used three pairs per case. All RSS growth
pairs met 2×. Peak and maximum growth below are in KiB.

| Run | CPU medians ≤3× | CPU pairs ≤3× | CPU pairs ≤2× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|
| 4 MiB parent | 11/12 | 33/36 | 14/36 | 161,560 / 1,352 | 20,188 / 5,796 |
| 4 MiB candidate | 12/12 | 35/36 | 19/36 | 161,648 / 1,360 | 20,416 / 5,960 |
| 64 KiB candidate | 11/12 | 33/36 | 10/36 | 161,744 / 1,520 | 20,188 / 5,828 |

Mean allocation per 4 MiB sequence fell from 8.14 to 7.55 MB.
GC CPU across three fresh servers fell from 6.74 ms to zero, though
the longer 4 MiB A/B run still recorded GC in both arms. At 64 KiB
all three wide partition samples incurred GC and the median reached
6.899× C. The fresh runs overlapped work on separate cores.
Another 288 output comparisons matched C with the helper enabled,
disabled and enabled again. See local archive `pg-window-alloc.l9VqUa`.

## Reusing resident rows for window lookups

The [window executor](backend/executor/exec_cursor_window.lisp) used
the [ordinary sort's rows](#reusing-ordinary-resident-sorts-for-window-frames)
for aggregates but built a second replay store for value functions.
As in [spool_tuples](../backend/executor/nodeWindowAgg.c), multiple
readers need stable partition rows. When a full sort already owns those
rows, transfer the row and presence references into a vector and let
each reader detach mutable values. Partition metadata briefly overlaps
the sort list. Release the exhausted vector before taking the next one.

Stateless relative lookups can reuse the readers, rewinding output
and seeking each nonlocal lookup explicitly. IGNORE NULLS and frame
state still require new readers per partition. Streaming sources keep
their lookahead. Tracing the 4 MiB small and skewed cases showed 1,000
replay appends and 334 and 101 producer stores respectively. Each now
uses one sealed view with no appends. The mixed partition case uses
ten views. At 64 KiB all seven traced cases retained their prior counts.

Use the [same 12 queries](#terminal-lead-and-lag). Alternate four
functions from `c77f486176a` with the candidate on one Lisp server,
with C between arms. Six pairs per case each measure eight executions.
Changes are paired medians with GC. The two fixed backward controls
retain their bounded histories.

| work_mem, CPU | Cases | CPU wins | CPU | Elapsed | Allocation | CPU pairs ≤3× | CPU pairs ≤2× |
|---|---|---:|---:|---:|---:|---:|---:|
| 4 MiB, 14 | Ten buffered | 57/60 | −27.04% | −8.46% | −12.90% | 36 → 59 | 0 → 11 |
| 4 MiB, 14 | All 12 | 65/72 | −25.89% | −7.55% | −10.67% | 48 → 71 | 7 → 19 |
| 64 KiB, 10 | All 12 | 31/72 | +1.61% | +0.93% | 0.00% | 71 → 69 | 10 → 14 |

At 4 MiB all 60 buffered comparisons allocated less. Small partitions
saved 59.92% and skewed partitions saved 33.91%. CPU medians within
3× rose from eight to 12. Nullable LEAD went from 3.012× to 2.264×,
skewed partitions from 3.703× to 2.536× and small partitions from
4.105× to 2.568×. At 64 KiB all 12 medians passed both times. All
three candidate misses recorded GC.

Fresh servers on CPU 8 used three pairs per case. Every RSS growth
pair met 2×. Peak and maximum growth below are in KiB.

| Run | CPU medians ≤3× | CPU pairs ≤3× | CPU pairs ≤2× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|---:|
| 4 MiB parent | 8/12 | 24/36 | 4/36 | 161,828 / 1,560 | 20,376 / 5,856 |
| 4 MiB candidate | 11/12 | 32/36 | 11/36 | 161,664 / 1,392 | 20,224 / 5,832 |
| 64 KiB candidate | 12/12 | 34/36 | 11/36 | 161,880 / 1,644 | 20,372 / 5,860 |

At 4 MiB mean allocation per measured sequence fell from 10.06 to
8.16 MB. GC shifted from wide to skewed partitions on all three
servers. Total GC CPU stayed near 7.2 ms across the three sequences.
The skewed median reached 7.908× C. Mixed partitions missed once
without GC. Another 132 result comparisons matched C with terminal
projection enabled, disabled and enabled again. See archive
`pg-resident-relative.zBPATo` for the supplemental data and scripts.
Suite v1 is unchanged.

## Terminal LEAD and LAG

The [window iterator](backend/executor/exec_cursor_window.lisp) can
project bare LEAD and LAG results directly to the synchronous wire
receiver. Like [WinGetFuncArgInPartition](../backend/executor/nodeWindowAgg.c),
it keeps current-row and target-row access separate. The output reader
now borrows scalar rows and detaches mutable values. A reusable vector
holds one result per function, including when a target repeats. Fixed
backward calls retain bounded history. Origin capture, instrumentation,
RANGE offsets and additional sorts keep their previous paths.

Use the 12 existing [low-memory cases](#terminal-range-input-rows).
Alternate six functions from `e510cead0d4` with the candidate, six pairs
per query with C between arms. Nullable LEAD with IGNORE NULLS and
dynamic LEAD and LAG use this path. The nine controls include partitioned
lookups with a final sort and fixed backward offsets. Changes below are
paired medians including GC. The last two columns include all 12 cases.

| work_mem, CPU, statements per batch | Affected CPU wins | CPU | Elapsed | Allocation | Control CPU | All CPU pairs ≤3× | All CPU pairs ≤2× |
|---|---:|---:|---:|---:|---:|---:|---:|
| 64 KiB, 10, 3 | 18/18 | −14.23% | −5.53% | −44.33% | +0.11% | 70 → 66 | 15 → 23 |
| 4 MiB, 14, 3 | 13/18 | −9.86% | −2.26% | −33.34% | −0.07% | 43 → 51 | 7 → 9 |
| 4 MiB, 10, 12 | 16/18 | −11.44% | −2.02% | −36.50% | +1.55% | 36 → 41 | 8 → 6 |

All 54 affected pairs allocated less. At 64 KiB all 18 affected CPU
pairs passed 3×, up from 16. Five of six candidate control misses
recorded GC. At 4 MiB nullable LEAD CPU rose 9.04% in the short run.
With reversed starting order and longer batches it fell 10.37%, still
3.43× C. Skewed and small partitions also missed on median in both
4 MiB comparisons. The longer run passed nine CPU medians, up from six.

On CPU 8 across three fresh server pairs at 64 KiB, all 12 medians
passed 3× on both revisions. Nullable LEAD went from 2.916× to 1.894×
median with one miss each. Across all cases, CPU pairs at 3× fell
from 34 to 32 of 36 and pairs at 2× rose from three to 12. Neither run
recorded GC. All RSS growth pairs passed 2×. Maximum peak and growth
were 161,792 and 1,528 KiB Lisp, 20,176 and 5,796 KiB C.

An additional 64 comparisons matched C with terminal projection
enabled, disabled and re-enabled, including text, repeated targets,
NULL offsets and computed keys. After timing, a lifetime guard removed
unused frame-head bookmarks for terminal relative calls. None of the
timed cases had a moving frame head. The 64 comparisons passed again,
as did 32 checks with both RANGE bounds at CURRENT ROW.
Two exploratory ROWS bounds were
unsupported by pg-lisp. The archive `pg-relative-wire.Sq69Fz` retains
both errors and the checks using supported frames. These measurements
are supplemental to Suite v1.

## Terminal RANGE input rows

C's [create_windowagg_plan](../backend/optimizer/plan/createplan.c)
requests a small input target list to limit tuplestore space. For bare
RANGE aggregate results on a sequential scan, the
[terminal iterator](backend/executor/exec_cursor_window.lisp) can keep
the scan row and read column keys directly. It removes the padded key
projection only when all keys are columns. The parser can also substitute
key slots inside aggregate arguments and FILTER, so restore those column
references on a private copy of the stage. Computed keys still use
the ordinary projection to preserve evaluation order.

Use the 15 [moving window queries](#direct-projection-of-range-aggregates)
and alternate the entry point from `a1377969efd` with the candidate,
with C between arms. Six pairs per query and memory setting include GC.
All 180 candidate batches allocated less. Changes are paired medians.

| work_mem | CPU wins | CPU | Elapsed | Allocation | CPU pairs ≤3× before → after | CPU pairs ≤2× before → after |
|---|---:|---:|---:|---:|---:|---:|
| Default, CPU 10 | 66/90 | −6.30% | +0.16% | −16.88% | 90 → 90 | 83 → 83 |
| 64 KiB, CPU 14 | 73/90 | −6.00% | −0.87% | −14.89% | 89 → 89 | 54 → 72 |

Across three fresh server pairs per version, median measured allocation
per sequence fell from 18.65 to 15.45 MB. Total measured GC CPU across
the three sequences was nearly unchanged at 6.66 and 6.57 ms. Bigint SUM
fell from 3.282× to 1.473× median CPU versus C. GC moved to the SUM/COUNT
control, now at 3.094×. Both versions passed 14/15 medians and 42/45
pairs at 3×. At 2×, CPU pairs rose from 41 to 42 and all 45 RSS growth
pairs passed. Candidate peak and maximum growth were 160,984 and 820 KiB
for Lisp, 17,860 and 3,476 KiB for C.

The 12 separate low-memory controls use row lookups outside this path.
They passed 11/12 CPU medians and 26/36 pairs at 3×. Nullable LEAD with
IGNORE NULLS took 3.495× median without GC. All RSS growth pairs passed
2×. Peak and maximum growth were 161,744 and 1,460 KiB for Lisp, 20,576
and 6,116 KiB for C. Terminal and ordinary execution matched C for 16
queries at both memory settings. Another 56 partitioned comparisons
matched C. Archive `pg-window-input.EdlPku` contains the supplemental
scripts and measurements. Suite v1 is unchanged.

## P06 startup for dynamic and noninteger RANGE bounds

The [window estimator](backend/executor/exec_plan_cost.lisp) used to
omit both costs for a lazy RANGE lookup unless the key and constant
offsets were integers. Retain the [integer calculation](#p06-startup-for-integer-range-lookups)
and follow [get_windowclause_startup_tuples](../backend/optimizer/path/costsize.c)
for other FOLLOWING ends. Estimate one third of the partition plus
the current peer group and one boundary row, capped at the partition
size. Assume an unknown PRECEDING offset is positive. For a FOLLOWING
start, use the same one-third distance to estimate where the native
reader begins searching. These are estimates for unknown distances.
EXPLAIN never evaluates the bound to obtain its value.

Compare `3cf1c3d2fa2` and the candidate on CPU 10. Four dynamic integer
queries and eight float8, numeric, date and timestamp cases gained
costs. All 12 total costs and ten startup costs matched C within 0.02.
With a dynamic start and unbounded end, NTH_VALUE at position five
cost 70.73 versus C's 82.31 because it can stop before partition end.
LEAD by 500 cost 73.58 versus 70.67 because it needs more rows than
the estimated frame. All 12 integer controls retained their costs.
All 24 queries returned the same 1,000 rows as C. A separate volatile
bound test checked that only execution advanced its sequence.

Alternate the two estimator versions on one server for eight pairs
of 16 statements per query and mode. Both EXPLAIN and execution use
LIMIT 1. The controls include four more queries without RANGE offsets.
Changes below are paired medians.

| Queries | Mode | Pairs | CPU | Elapsed | Allocation |
|---|---|---:|---:|---:|---:|
| 12 newly priced | EXPLAIN JSON | 96 | +1.70% | −0.73% | +0.25% |
| 12 newly priced | LIMIT 1 | 96 | −0.53% | −2.77% | +0.005% |
| 16 controls | EXPLAIN JSON | 128 | −1.01% | +0.61% | −0.05% |
| 16 controls | LIMIT 1 | 128 | +1.04% | +0.14% | −0.02% |

On CPU 6 both builds passed all 24 P06 CPU pairs at 3× and all 24
RSS growth pairs at 2×. CPU pairs at 2× rose from 22 to 23. Range
planning median allocation changed from 12.64 to 12.67 MB and join
planning stayed at 17.50 MB. Candidate peak and maximum growth were
166,092 and 5,760 KiB for Lisp and 28,496 and 13,768 KiB for C.
Other jobs ran on separate cores. The supplemental archive is
`../pg-ha-artifacts/pg-range-following.LK7ANs`. Suite v1 is unchanged.

## P02 and P06 peer tracking and private window rows

Like [window_row_number](../backend/utils/adt/windowfuncs.c#L80),
ROW_NUMBER only needs the position in the partition. Grouped stages
now retain peer keys for RANK, DENSE_RANK and RANGE frames that reset
at the current peer group. The reader still finds the end of each
group before emitting shared aggregate results. Consecutive stages
transfer writable rows because each reserves the full output width
and replay provides private output rows. Borrowed scan rows still need
padding. Terminal projections have a separate path.

Repeat the [packed sort experiment](#p02-and-p06-packed-sorts-for-window-groups)
against `6112fc26968`. Skipping unnecessary peer tracking alone won
89/128 paired CPU comparisons and saved 16.54% median allocation.
Fresh CPU passes fell from 40 to 39/48 at 3×. All six shorter-prefix
samples included GC. With row transfer as well, the same-server test
alternated the planner and both transition functions on CPU 10. The
combined change won 101/128, saving 8.76% median CPU, 2.90% elapsed and
23.01% allocation. Each row below combines both memory settings for
the paired comparison. The last columns use fresh servers on CPU 8.

| Query | CPU wins | Paired CPU | CPU/C at 4 MiB | CPU/C at 64 KiB |
|---|---|---|---|---|
| Computed peers | 13/16 | −9.41% | 2.067 → 2.174 | 2.229 → 2.359 |
| Integer frames | 15/16 | −13.64% | 2.149 → 2.132 | 2.799 → 2.405 |
| Partition | 8/16 | +0.04% | 1.795 → 1.994 | 2.024 → 2.180 |
| Shorter prefix | 14/16 | −9.13% | 3.033 → 1.988 | 2.066 → 2.259 |
| LAG | 12/16 | −5.79% | 1.950 → 1.734 | 2.061 → 3.544 |
| Reverse order | 14/16 | −12.55% | 2.619 → 2.299 | 3.152 → 2.792 |
| NULLS FIRST | 16/16 | −11.25% | 2.605 → 2.450 | 3.166 → 2.885 |
| Single window | 9/16 | −1.06% | 1.961 → 2.077 | 2.404 → 2.342 |

Fresh CPU medians at 3× rose from 13 to 15/16 and pairs from 40 to
43/48. Both builds passed 12/48 at 2× and all 48 RSS growth pairs at
2×. Allocation over the full sequence fell from 198.38 to 156.07 MB.
GC moved from the 4 MiB shorter prefix to all three 64 KiB LAG
samples, rising from 7.30 to 11.30 ms total. Subtracting measured GC
for diagnosis gives 2.175× median on LAG. All scores include GC.
Peak / growth in KiB was 162,368 / 2,860 → 163,008 / 3,508 for Lisp
and 17,464 / 3,104 → 17,660 / 3,212 for C.

The six independent controls held 18/18 CPU pairs at 3× and 18/18
RSS growth pairs at 2×. CPU pairs at 2× fell from 12 to 11. Peak /
growth was 160,652 / 696 → 160,236 / 696 KiB for Lisp and
20,288 / 5,780 → 20,404 / 5,968 KiB for C. Fourteen additional
three-stage checks matched C. Archive `../pg-ha-artifacts/pg-window-rank.lkyswO`
contains the initial and combined runs, `report-owned.py`, `six-owned.py`
and `verify.py`. These diagnostics are separate from Suite v1.

## P02 and P06 packed sorts for window groups

The [group reader](backend/executor/exec_cursor_window.lisp) can take
two positions in an ordinary resident list. Asking for that list used
to disable [integer packing](#packed-integer-window-runs) for the whole
sort. Let the sorter choose. If it returns a packed index, read private
rows and use the existing bounded group replay. Ordinary lists still
transfer directly. Compare PostgreSQL's separate key and tuple storage
in [tuplesort_puttupleslot](../backend/utils/sort/tuplesortvariants.c#L747).

Repeat the [single-row group comparison](#p02-and-p06-single-row-window-groups)
against `a53e57e2b8c`. Six 64 KiB queries each went from three spilled
runs at sort completion to none. Reverse order and NULLS FIRST now pack
both sorts where previously they packed one. Prefix and LAG already packed. All
eight 4 MiB cases kept ordinary resident runs. Replay counts were unchanged.
CPU 10 alternated the stage source on the same server for eight pairs
of five requests per cell. CPU 8 used three fresh pairs per cell per
revision against C. Check every result and retain GC.

| 64 KiB query | Paired CPU | Parent vs C | Packed vs C |
|---|---:|---:|---:|
| Computed peers | −29.14% | 3.573× | 2.589× |
| Integer frames | −22.77% | 5.011× | 2.621× |
| Partitioned rank | −28.63% | 3.092× | 2.320× |
| Reverse order | −18.34% | 3.698× | 3.051× |
| NULLS FIRST | −18.44% | 3.882× | 3.263× |
| Single window | −32.42% | 5.376× | 2.532× |

Integer frames and the single window each recorded GC in all three
fresh parent samples and none of the candidate samples. These six
queries won 45/48 paired comparisons with median CPU down 24.63%, wall time down
9.18% and allocation down 6.40%. The other 80 rose 0.91% in CPU with
flat allocation. The largest slowdown was computed peers at 4 MiB,
up 10.14% with GC in two candidate samples and zero parent samples.
Fresh medians rose from 2.217× to 2.341× there. The shorter prefix at
4 MiB remained high at 3.309× → 3.344×.

Across all 16 cells, CPU medians within 3× rose from 9 to 13. Fresh
CPU pairs within 3× rose from 26 to 40 of 48 and those within 2× fell
from five to four. RSS growth met 2× in all 48 on both revisions.
Peak / growth above ready in KiB was 162,920 / 3,136 → 163,204 / 3,044
for Lisp and 17,740 / 3,272 → 17,804 / 3,348 for C.

The independent [six window controls](#streaming-forward-window-targets)
kept 18/18 CPU pairs within 3× and 18/18 RSS growth pairs within 2×.
CPU pairs within 2× rose from 10 to 13. The varchar LAG median rose
from 1.980× to 2.606× while Lisp CPU fell from 1.779 to 1.746 ms.
Peak / growth in KiB was 160,516 / 696 → 160,760 / 696 for Lisp
and 20,444 / 6,116 → 20,384 / 5,916 for C.

Local archive `../pg-ha-artifacts/pg-window-packed.ZFqyk6` contains
`stack.py`, `meter.py`, `holdout.py`, raw samples and the summaries
`report.txt` and `six.txt`. Suite v1 is unchanged.

## P02 and P06 single-row window groups

On the [stacked window fixture](#p02-and-p06-stacked-window-ordering)
at 64 KiB, integer frames, partitioned rank, reverse order and NULLS FIRST
each opened 1,000 replay stores for 1,000 rows. The
[group iterator](backend/executor/exec_cursor_window.lisp) can keep one
private scalar row and a copy of its presence metadata within the same
budget. A second peer moves both rows into ordinary spillable replay
in order. Origin capture keeps the original path. Compare lookahead in
[spool_tuples](../backend/executor/nodeWindowAgg.c#L1358).
All four cases now open zero replay stores. Ten-group cases still open ten.

Use the same eight queries at both memory settings, alternating both
orders for eight pairs of five requests per cell against `103534620f8`.
Check every result against C and retain GC samples. The initial CPU 10
comparison won 28/32 affected pairs with median CPU down 12.29% and
allocation down 30.22%. The other 96 pairs rose 1.72% in CPU. After
sharing the admission cons, CPU 9 gave the following paired changes.

| Queries | CPU wins | CPU | Wall | Allocation |
|---|---:|---:|---:|---:|
| Four affected cases at 64 KiB | 27/32 | −10.49% | −4.79% | −31.00% |
| Other cases | 47/96 | +0.27% | −0.05% | 0.00% |
| All | 74/128 | −1.20% | −0.66% | −0.04% |

Across both comparisons, computed peers and shorter prefixes trended
slower. Their final CPU changes across both memory settings were +2.53%
and +2.34%. Keep these multirow cases as controls.

Separate CPU 8 builds before the admission cleanup gave 27 → 29 of 48
CPU pairs within 3× C and 7 → 9 within 2×. Both had 9/16 medians within
3×. At 64 KiB the affected medians moved from 6.511× to 4.344× for
integer frames, 3.721× to 3.004× for partitioned rank, 4.545× to 3.860×
for reverse order and 4.586× to 3.964× for NULLS FIRST. Single-window
CPU rose from 3.949× to 4.845× with GC in 0 → 3 samples out of three.
The 4 MiB shorter prefix stayed high at 3.289× → 3.296×.
All 48 RSS growth pairs met 2× in each build. Maximum absolute peak
and growth above ready in KiB were 163,172 / 3,088 → 163,372 / 3,280
for Lisp and 17,660 / 3,136 → 17,788 / 3,328 for C.

Local evidence in `../pg-ha-artifacts/pg-window-peers.KHAwy3` includes
`stack.py`, replay counters, raw samples, `report.txt` and `confirm.txt`.
These supplemental queries leave Suite v1 unchanged.

## P02 and P06 stacked window ordering

After frame normalization, [adjacent window stages](backend/executor/exec_window_group.lisp)
can use the same order when the later partition and peer keys match
a prefix of the earlier ones. Check the projected slots, direction
and NULL placement. Keep separate frame transitions and output slots.
Like [create_one_window_path](../backend/optimizer/plan/planner.c#L4976),
skip a sort only when the entire requested order is available.

The [computed-key comparison](#p02-and-p06-computed-window-keys) below
previously lacked costs for the two frames ordered by `k+1`. Both engines
now estimate 104.83 total. Startup is 69.08 in Lisp and 69.11 in C.
The upper ROWS prefix emits immediately, while C budgets for lookahead.
The window suite checks the first row under LIMIT and a later division
error on full consumption, plus resident and spilled results.

Use the existing 1,000-row window cost fixture on CPU 10. Alternate
`8685726921a` and revised stage planning in both orders for eight pairs
of five complete requests per query and memory setting. Compare all
rows to C. Opposite directions and different NULL placement have no
final ORDER BY and can return different sequences, so compare those
two as multisets. A preliminary run stopped at the first ordering
difference. In a separate pass, count sort iterator constructions.
Four queries dropped from two sorts to one. The partitioned rank
control already normalized to one stage. Keep all eight queries.

| Query | CPU wins | CPU at 4 MiB | CPU at 64 KiB | Allocation across both |
|---|---:|---:|---:|---:|
| Computed peers | 12/16 | −4.72% | −12.80% | −14.17% |
| Integer frames | 10/16 | −11.83% | −0.29% | −9.55% |
| Shorter prefix | 9/16 | +7.49% | −36.24% | −13.46% |
| LAG | 16/16 | −20.31% | −16.82% | −15.66% |
| Four unchanged sort counts | 26/64 | +0.76% | +5.43% | 0.00% |
| All | 73/128 | −0.51% | −8.61% | −2.65% |

Across 64 affected pairs, median CPU fell 11.73%, elapsed 4.06% and
allocation 10.94%. Control CPU rose 1.84%. With controls included,
CPU fell 3.93% and elapsed 2.11%. An earlier prototype disabled
bounded LAG history and raised LAG CPU 19.65%. The final version
preserves the ordering requirement separately from sort construction.

On CPU 8 run three fresh pairs per query and setting against C.
Both builds passed 27/48 CPU pairs at 3× and 48/48 RSS growth pairs
at 2×. CPU pairs at 2× rose from 4 to 11. Maximum peak / growth in
KiB was 162,992 / 3,012 → 162,916 / 3,044 for Lisp and
17,728 / 3,280 → 17,664 / 3,392 for C. Other jobs ran on separate cores.
Shorter prefix at 64 KiB fell from 3.979× to 2.215×. At 4 MiB it rose
from 2.271× to 3.201×, with GC on all three new samples. The upper
stage now uses peer replay instead of a resident second sort's rows.
Measure replay and GC separately before attributing the slowdown.
Integer frames at 64 KiB still measured 5.606×.

Archive `../pg-ha-artifacts/pg-window-order.EwHCtJ` includes
`stack.py`, `observe.py` and `observedreport.py`. The timing builds
precede extraction of the shared sort predicate. The final source
passed 362 C differential cases. These probes are outside Suite v1.

## P06 costs across stacked window sorts

The [EXPLAIN estimator](backend/executor/exec_plan_cost.lisp) used to
lose the table and projected key expressions at the first incompatible
window ordering. Follow the shared inputs through every adjacent
WindowAgg. Each stage still starts with its immediate child's estimates
and charges its own sort when needed. This mirrors the shared projection
in [create_one_window_path](../backend/optimizer/plan/planner.c#L4946).
Execution and path selection are unchanged.

Local archive `../pg-ha-artifacts/pg-window-costs.0KPZL3` compares
`82218afec5c` and the revised estimator on the same analyzed 1,000-row
fixture. The original 26 window-key cases all have costs on both
builds, including the previously repaired shared ordering. Both builds
match C on 26 totals and 24 startup costs. The native ROWS prefix emits
immediately, giving 69.08 versus C's 69.11 with lookahead. For repeated
partition and order keys, native startup estimates count shared
columns once when sizing peer groups.
All 100 rows in each partition are peers for `PARTITION BY k ORDER BY k`.
C estimates ten peers by estimating distinct order keys again within
each partition. Four separate checks of overlapping keys matched C on
total cost and differed on startup on both builds.

Ten further stacks previously lacked both costs. Now all ten have
estimates. Nine totals and two startup costs match C to printed
precision. For example, opposite orderings of `k+1` give 138.91 startup
and 157.16 total on both engines. Startup depends on which window runs
last, its peer count and ROWS lookahead. For opposite orders within
the same partition, C uses an incremental sort on the presorted
partition key (see `plans.txt` in the archive). Lisp prices its
full sort at 134.68 startup and 154.66 total versus 70.25 and 148.25.
Sort I/O still approximates width from the heap.

On CPU 10 alternate the estimators in both orders for eight pairs of
16 requests per case. The 24 newly priced EXPLAIN JSON pairs cost
4.05% more median CPU and 4.06% more allocation. On 72 computed-key
and 16 plain controls, EXPLAIN CPU changed +1.28% and −0.69%.
Corresponding LIMIT 1 CPU changed +0.87% and +3.48% with allocation
within 0.01%. No execution speedup is claimed.

On CPU 6 both builds passed all 24 P06 CPU pairs at 3× and all 24 RSS
growth pairs at 2×. CPU pairs at 2× fell from 24 to 23, with one range
residual at 2.342×. Peak / growth in KiB was 165,964 / 5,928 →
165,848 / 5,892 for Lisp and 28,620 / 13,896 → 28,672 / 13,908 for C.
Run `cost-report.py`, `paired.py` and `p06summary.py parent candidate`
in the archive. These checks are separate from Suite v1.

## P06 incremental window sorting under LIMIT

When consecutive window stages share a strict ordering prefix, the
last stage can return rows after sorting just the first group. Use
this path for a positive constant LIMIT with no offset, ties, DISTINCT,
set expansion or intervening final sort. Compare with PostgreSQL's
[incremental sort](../backend/executor/nodeIncrementalSort.c) and
[group cost model](../backend/optimizer/path/costsize.c#L2058).
Lisp passes singletons through and uses the existing spillable window
sort for larger groups. The first stage still sorts the input.

Local archive `../pg-ha-artifacts/pg-prefix-sort.sgEF9I` compares
`bf04c9187ee` with this change. Run `python3 greport.py` for the
four cases in `groups.py`. Each sample executes five queries on
1,000 rows. The LIMIT 1 query computes count and sum over ten
partitions with opposite orders. Alternating the planner on CPU 10
won all 16 LIMIT comparisons, reducing median CPU by 45.58% and
allocation by 50.33%. Three fresh pairs per setting on CPU 8 gave
the following results against C.

| work_mem | CPU median before | CPU median after | Pairs within 3× after | Median Lisp allocation before → after (bytes) |
|---|---:|---:|---:|---:|
| 4 MiB | 3.770× | 2.200× | 3/3 | 3,142,080 → 1,637,200 |
| 64 KiB | 4.979× | 2.285× | 2/3 | 3,597,664 → 1,737,024 |

The remaining LIMIT miss was 3.038×. Across all four cases, CPU
pairs within 3× rose from 12 to 20/24 and within 2× from 4 to 11/24.
All 24 RSS growth pairs passed 2× on both builds. Peak / growth in
KiB was 161,636 / 1,608 → 161,428 / 1,572 for Lisp and 17,712 /
3,276 → 17,656 / 3,212 for C.

The unrestricted prototype in `unrestricted/` raised median CPU by
13.61% on full reads at 4 MiB and 17.25% on running windows at
64 KiB. Keep the whole-stage sort for those plans. The three
unlimited controls still measured +2.62%, +2.03% and +5.58% median
paired CPU for full, running and singleton partitions respectively,
with median allocation changes within 0.01%. Singleton partitions at 4 MiB
still took 3.457× C. The unrestricted cost discrepancy above remains.

The eight prior window controls (`python3 report.py`) moved −0.09%
in paired CPU across 128 comparisons, with unchanged median allocation.
Both builds passed 44/48 fresh CPU pairs at 3× and all 48 RSS growth
pairs at 2×. CPU pairs at 2× rose from 8 to 10. The 64 KiB LAG median
remained over target at 3.566×. Peak / growth in KiB was 163,036 /
3,400 → 163,188 / 3,444 for Lisp and 17,540 / 3,212 → 17,792 / 3,356
for C.

Both builds passed all 24 P06 CPU and RSS growth pairs at 2×
(`python3 p06summary.py p06parent p06candidate`). Peak / growth in KiB
was 165,988 / 5,936 → 165,792 / 6,136 for Lisp and 28,536 / 13,852 →
28,548 / 13,836 for C. The first baseline jobs shared an output path.
Exclude `collided.jsonl` and use the separate complete replacement
files `parent.jsonl` and `p06parent.jsonl`. All results here are
supplemental to Suite v1.

## P02 and P06 window key projection

The first window stage now projects its private input and reads the
sort keys in one iterator callback. As in PostgreSQL's
[window plan](../backend/optimizer/plan/createplan.c) and
[WindowAgg](../backend/executor/nodeWindowAgg.c), shared expressions
are evaluated once and later stages read their slots. One or two
column keys can be read directly. Instrumentation and origin capture
retain the separate input node. A trial checking sort direction alone
won only 67/128 and 30/64 CPU pairs and was discarded.

Against `d1e415d91e7`, alternate the original and new iterator functions
eight times per query and memory setting on the same server. Each
observation checks five executions against C on 1,000 rows at 4 MiB
or 64 KiB. Median paired changes follow.

| Workload | CPU wins | CPU | Wall | Allocation |
|---|---:|---:|---:|---:|
| Eight window controls | 95/128 | −5.00% | −1.91% | <0.01% |
| Four partition stacks | 49/64 | −6.97% | −4.47% | <0.01% |

All twelve queries improved across both settings combined. LAG saved
11.65% CPU and the partition LIMIT saved 8.73%. Integer and prefix
controls at 4 MiB each split 4/8 with CPU up less than 1%.
All 24 EXPLAIN comparisons were unchanged between builds.

Three fresh samples per setting against C included six additional
64 KiB spill controls. Peak columns give the candidate run's maximum
absolute RSS and maximum growth above ready in KiB.

| Workload | CPU ≤3× before → after | CPU ≤2× | RSS growth ≤2× | C peak / growth | Lisp peak / growth |
|---|---:|---:|---:|---:|---:|
| Window controls | 45 → 45/48 | 19 → 24/48 | 48/48 | 17652 / 3204 | 163336 / 3844 |
| Partition stacks | 22 → 23/24 | 10 → 12/24 | 24/24 | 17624 / 3176 | 161560 / 1576 |
| Spill controls | 15 → 17/18 | 7 → 13/18 | 18/18 | 20084 / 5716 | 160868 / 696 |

CPU medians within 3× rose from 27 to 29 of 30. The remaining
64 KiB NULLS FIRST median moved from 4.226× to 3.975× with 4.2–4.9 ms
of GC CPU in each candidate sample. Singleton partitions (2.710×)
and the spill frame (2.126×) missed once each without GC. Spill
varchar(127) moved from 1.987× to 2.280× despite lower Lisp CPU.
These are supplemental results. Suite v1 is unchanged.

The window differential tests passed, including cursor resume,
forced spill, cancellation and recovery. A property checks that the
projected slots and keys survive reuse of the source row. Drivers,
plans, results and test logs are in
`../pg-ha-artifacts/pg-sort-direction.eUkSZQ`.

## P02 and P06 scalar window state reuse

Reuse scalar transition and result vectors across frame resets, following
[initialize_windowaggregate](../backend/executor/nodeWindowAgg.c#L249).
The group iterator copies each result into the output before reusing
the vector. Clear snapshots on buffered group retirement, reset and
close so an old extremum cannot retain a large value. Ordered and
filtered aggregates, interval accumulators, floating averages, origin
capture and statement statistics keep the general path.

Local archive `../pg-ha-artifacts/pg-window-state.PKRMrI` compares
`1d044c6f74d` with this change. Alternate the old and new group
iterator constructors on CPU 10 for eight pairs of five executions
at each memory setting. The same-server arms share the new transition
structure and fallback checks. Separate builds use three fresh server
pairs per setting on CPU 8. Run `python3 greport.py` for the four
incremental sort cases and `python3 report.py` for the eight earlier
window controls. Keep both sets separate from Suite v1.

| Workload | Paired CPU wins | Median CPU change | Median allocation change | Fresh CPU within 3× | Within 2× |
|---|---:|---:|---:|---:|---:|
| Four partition cases | 44/64 | −4.52% | −15.71% | 18 → 24/24 | 4 → 12/24 |
| Eight controls | 99/128 | −5.59% | −17.67% | 43 → 45/48 | 9 → 21/48 |

Singleton partitions won 14/16 pairs, with CPU down 12.87% and
allocation down 25.16%. Fresh medians fell from 3.558× to 2.208× at
4 MiB and from 3.366× to 2.608× at 64 KiB. LIMIT 1 cost 5.17% more
paired CPU overall, including +12.44% at 64 KiB. Fresh LIMIT medians
were 1.966× and 2.427× respectively. The initial prototype in `first/`
showed +10.07% CPU for partitioned ranking. With 15 executions per
sample that case moved −1.89%, then −3.67% on the final five-execution
comparison after fixing snapshot retention.

GC moved from 64 KiB LAG to 64 KiB NULLS FIRST on all three servers.
Their medians went from 3.541× to 1.593× and 2.697× to 3.876×,
respectively. NULLS FIRST still won seven of eight low-memory paired
comparisons. All RSS growth pairs passed 2× on both builds. Peak /
growth in KiB for the four cases was 161,604 / 1,596 → 161,876 /
1,888 for Lisp and 17,588 / 3,200 → 17,652 / 3,208 for C. On the
eight controls it was 163,328 / 3,416 → 163,784 / 3,760 for Lisp and
17,536 / 3,276 → 17,724 / 3,216 for C.

On CPU 6 both builds passed all 24 P06 CPU and RSS growth pairs at
2× (`python3 p06summary.py p06parent p06candidate`). Peak / growth
in KiB was 165,652 / 6,024 → 165,864 / 5,856 for Lisp and 28,356 /
13,896 → 28,344 / 13,836 for C.

## P02 and P06 computed window keys

The [EXPLAIN estimator](backend/executor/exec_plan_cost.lisp) prices
shared partition and order expressions before sorting. As in
[create_windowagg_path](../backend/optimizer/util/pathnode.c#L3477),
the target charge also contributes to total cost after startup has
been prorated. Execution still computes a shared key once. This change
affects EXPLAIN estimates only and leaves path selection unchanged.

On the [1,000-row window fixture](t/interop/windows.py), compare
WindowAgg startup and total costs for 24 computed shapes and two plain
controls. At `60b8dfb3bc7` only the controls had both costs. Now 24/26
match C to the printed precision. For example, ordering by `k*2+1`
gives 71.58 startup and 92.33 total on both engines. Ordering by
a volatile stored call with cost seven gives 84.08 and 117.33.

Two exceptions remain. With `PARTITION BY k+1 ORDER BY k+1`, both totals
are 89.83. Lisp counts the shared column once and estimates startup at
69.31. C estimates order groups inside the partition and gives 67.53.
Two frames requiring stacked sorts still lack a top-level cost.
Group counts use component column statistics, treat variable-free
stored calls conservatively as volatile, and lack joint statistics.
Sort I/O still uses heap width, which can understate wide computed keys.

On CPU 10 alternate the original and new estimators in both orders
on one server. Run eight pairs of 16 requests per shape for nine
computed orderings and two plain controls. Check the estimated row
count and presence of startup cost for EXPLAIN, or the first result
row for LIMIT. The table gives paired median changes including GC.
Computed EXPLAIN now produces additional JSON fields.

| Keys | Request | Pairs | CPU | Elapsed | Allocation |
|---|---|---:|---:|---:|---:|
| Computed | EXPLAIN JSON | 72 | +6.92% | +2.83% | +5.20% |
| Computed | LIMIT 1 | 72 | −0.18% | −0.34% | −0.02% |
| Plain | EXPLAIN JSON | 16 | +0.35% | +0.43% | +1.41% |
| Plain | LIMIT 1 | 16 | +0.30% | −0.95% | −0.001% |

On CPU 6 both builds passed all 24 P06 CPU pairs at 3× and all 24
RSS growth pairs at 2×. CPU pairs at 2× fell from 24 to 23, with one
narrow range execution at 2.013×. Both planning medians improved
relative to C and all three execution medians rose. These controls
do not use window keys. Other work ran on separate cores. Peak and
maximum growth in KiB were 165,896 / 6,096 → 165,680 / 5,784 for Lisp
and 28,600 / 13,848 → 28,356 / 13,896 for C.
The archive `../pg-ha-artifacts/pg-window-key-cost.AgQrm2` contains
`parent.log`, `more.log`, `allkeys.log`, `paired.py` and
`p06summary.py parent candidate`. Suite v1 is unchanged.

## P06 startup for integer RANGE lookups

The [estimator](backend/executor/exec_plan_cost.lisp) can now price
RANGE offsets on integer ordering keys with constant nonnegative integer
bounds and row lookups. It uses the peer-group approximation from
[get_windowclause_startup_tuples](../backend/optimizer/path/costsize.c)
for the end boundary. A following start advances FIRST_VALUE and NTH_VALUE.
LEAD and LAG measure from the current row. The native reader can seek an
ordinary NTH_VALUE target past the end before testing membership. IGNORE
NULLS checks membership as it scans. An unbounded end alone does not force
FIRST_VALUE to read the entire partition.

The estimate assumes dense integer keys with uniform peer sizes. Sparse
keys, skew and NULL groups can change the number of rows read. The
estimator combines mean relative demand with the boundary estimate and
caps the result at the estimated partition size. A required sort still
blocks. The estimator never executes offset expressions.

All 12 previously unpriced queries returned the same 1,000 rows as C.
All total costs and nine startup costs matched within 0.02. On ascending
unique keys, LEAD by 300 required 301 rows versus C's estimate of four.
NTH_VALUE at position 25 from ten following required 35 versus 14.
FIRST_VALUE from ten following through an unbounded end needed 11 versus
1,000. Generated tests compare the estimate with actual pulls on ordered
input, including descending keys, without an intervening sort.

Adding the missing fields initially increased JSON EXPLAIN allocation
13.37%. The [shared cost writer](backend/executor/exec_explain_text.lisp)
now prints whole units and cents for ordinary doubles, retaining the
standard formatter near half cents and outside the supported range.
All 17 text and 17 JSON plans matched the standard formatter byte for
byte. Another check covered 20,001 values around a large half cent.

On CPU 10 alternate the three original functions from `f5bbd494c15`
and the final patch in one server. Each query uses eight paired batches
of 16 statements per mode. Changes are medians of paired differences.

| Queries | Mode | Pairs | CPU | Elapsed | Allocation |
|---|---|---:|---:|---:|---:|
| 12 newly priced | EXPLAIN JSON | 96 | +0.15% | −3.43% | −0.65% |
| 12 newly priced | LIMIT 1 | 96 | −0.66% | −0.77% | +0.003% |
| Four existing controls | EXPLAIN JSON | 32 | −4.11% | −1.74% | −14.64% |
| Four existing controls | LIMIT 1 | 32 | −0.70% | −2.46% | −0.08% |

On CPU 6 both builds passed all 24 P06 reference pairs at 3× CPU and
2× RSS growth. CPU pairs at 2× fell from 24 to 23. One range planning
sample reached 2.196× with 2.11 ms GC. Range and join planning medians
changed from 1.930× and 1.510× to 1.695× and 1.635×. Their median
allocations fell from 14.94 and 20.64 MB to 12.64 and 17.50 MB.
Lisp peak and growth reached 166072 and 5820 KiB, C 28644 and
13868 KiB. An initial parent run overlapped recompilation and missed
three RSS pairs. Its logs are retained alongside the isolated parent
run in `../pg-ha-artifacts/pg-range-demand.gieFbn`. These measurements
are supplemental to Suite v1.

## Direct projection of RANGE aggregates

The allocation profile attributed 22% of sampled allocation for
conditional SUM and 33% for mixed bounds to copying writable window
rows. Like [ExecWindowAgg](../backend/executor/nodeWindowAgg.c), the
[buffered iterator](backend/executor/exec_cursor_window.lisp) computes
aggregate results before projection. When all targets directly select
aggregate results from one RANGE offset stage, the synchronous wire
encoder can consume a reusable vector of those slots. The output reader
only needs keys. Aggregate readers retain their usual input and presence
handling. Resumable execution, origin capture, instrumentation and
expressions over the results keep the ordinary projection.

Use the same 15 queries as [moving extrema](#moving-integer-minima-and-maxima).
Alternate five functions from `a1b4b1d0ae7` with the candidate using
six triples per query and C between arms. All 180 pairs allocated less.
Percentages below are medians of paired changes.

| work_mem | CPU wins | CPU | Elapsed | Allocated | CPU ≤3× C before → after | CPU ≤2× C before → after |
|---|---:|---:|---:|---:|---:|---:|
| Default, CPU 10 | 83/90 | −12.83% | −4.54% | −25.35% | 88 → 90 | 70 → 86 |
| 64 KiB, CPU 14 | 69/90 | −6.83% | −2.21% | −28.56% | 87 → 87 | 36 → 44 |

Across three fresh server pairs per version, CPU passes held at 42/45
at 3× and rose from 35 to 41 at 2×. Conditional SUM went from 3.980× to
1.705× C. The three misses moved to SUM(b * 2) with bigint input, from
1.919× to 3.212× and 2.18–2.52 ms GC per batch. Total measured GC CPU
was 6.73 ms before and 6.89 ms after. Bigint SUM improved in all six
default-memory A/B pairs. The fixed sequence still incurs collection.

All 45 fresh RSS growth comparisons met 2× in both versions. Maximum
peak and growth in KiB were 161264 and 1012 for Lisp and 17656 and 3336
for C before, 161200 and 784 for Lisp and 17796 and 3464 for C after.
The 12 separate 64 KiB controls passed 32/36 CPU pairs at 3× and 36/36
RSS growth pairs at 2×. Their maximum peaks and growth were 161728 and
1396 for Lisp and 20376 and 5920 for C.

The binary portal tests compare 4,096 rows against C in one Execute
and across a partition boundary with suspension. Another 32 differential
checks cover nullable inputs, text extrema, filtered sums and empty
frames at both memory settings. The supplemental archive is
`../pg-ha-artifacts/pg-window-rows.2LC3kI`. Suite v1 is unchanged.

## Sorting mixed window results

The [relative and frame workload](#terminal-lead-and-lag) includes
FIRST/LAST/NTH_VALUE and two combinations of LEAD/LAG, ranking and
aggregates. At 64 KiB these three queries allocated 991–1,061 bytes
per output row. Skewed LAG allocated 474. A fresh server collected
garbage on skewed LAG in all three repetitions, pushing its median
to 6.94× C. Eight executions per sample put it at 2.26×.

For a default ordered RANGE frame with a final sort, use the
[projected window path](#projecting-sorted-range-results). After
restoring the private scan, map ranking and aggregate slots to the
same dense vector as the value functions. As in
[ExecWindowAgg](../backend/executor/nodeWindowAgg.c), evaluate the
window calls before aggregate transitions and project from both.
Keep ordinary execution for distribution functions, moving frame
heads and expressions needing the padded row. The [interop tests](t/interop/windows.py)
cover repeated results, peer groups, filters and a final sort on
an unprojected column. Tracing confirmed both queries took this path
at both memory limits.

Against `df12ec9d1f9`, alternate six triples on CPU 10 per query at
64 KiB and 4 MiB, eight executions per sample, comparing every row
against C. The prototype improved CPU in 29/36 affected pairs
(median −9.40%) and allocated less in 36/36 (−28.61%). All 24 CPU
medians met 3× in both arms. Counts include the nine controls.

| work_mem | CPU pairs ≤3× | CPU pairs ≤2× | Control CPU change |
|---|---:|---:|---:|
| 64 KiB | 68 → 68 of 72 | 18 → 17 | +3.58% |
| 4 MiB | 69 → 72 of 72 | 29 → 41 | −2.79% |

Both arms shared a process and inherited prior high-water marks.
RSS growth met 3× in 144/144 per arm and 2× in 104 → 103. Maximum growth reached
14,020 KiB (174,604 KiB peak) versus 5,712 KiB (20,032 KiB) for C.

With separate compiled builds on CPU 10, three samples per shape,
all 24 CPU medians and 72 RSS growth pairs stayed within 3× and
2× respectively. CPU pairs at 3× rose from 69 to 70 of 72, at
2× from 25 to 31. Plans matched. Absolute CPU rose 3.58% on
affected queries and 15.61% on controls, while paired C times rose
21.35% and 16.36%. The median change in CPU relative to C was
−14.77% and −0.37% respectively. All 18 affected comparisons
allocated less (−29.18%). Peak/growth in KiB was 165,308/5,272 →
164,640/5,164 for Lisp and 20,024/5,648 → 20,024/5,712 for C.

For the original single-execution sequence on three fresh server
pairs per build at 64 KiB on CPU 6, median allocation per measured
sequence fell from 8.32 to 7.44 MB. CPU passes rose from 31 to 32
of 36 at 3× and from 16 to 21 at 2×. All 36 RSS pairs met 2×.
Lisp peak/growth was 161,776/2,268 → 162,532/2,300 KiB, C
20,148/5,840 → 20,224/5,968 KiB. Skewed LAG fell to 2.21×,
but small partitions took all three collections and reached 7.81×.
Measured GC CPU rose from 7.95 to 8.92 ms. This leaves 11/12
medians passing on both builds. See local archive
`pg-skew-cost.qmNn2e`. Suite v1 is unchanged.

## Projecting sorted RANGE results

The [bounded extrema workload](#bounded-queues-for-moving-extrema)
selects a scan column alongside three aggregates. Six of eight shapes
require a final sort. As in [ExecWindowAgg](../backend/executor/nodeWindowAgg.c),
project output from the current input and the aggregate results. A private
sequential scan can omit the padded key and result slots when the final
sort uses projected keys. Copy integer targets before advancing the
partition reader. Keep ordinary projection if the input or FILTER
reuses a computed key. The stage must evaluate those keys exactly once.

The first prototype allocated 43% more on the resident ten-partition
cases. Depending on the row crossing the packing threshold, the sorter
could reserve arrays from the remaining budget before discovering NULLs
in the buffered rows. Check the prefix for integer fields and a common
trailing NULL layout before reserving that space. The regular sorter
retains all items on rejection.

Against `318c4fb43eb`, alternate six triples per shape on CPU 10,
three executions per measurement. Compare all 5,000 rows with C.
With the prefix check, CPU improved in 35/36 final-sort pairs and
allocation in 36/36. Median paired changes were −18.67% and −37.31%.
Both versions passed 48/48 at 3× CPU, with 35 → 36 at 2×.
The shared process accumulated a 28,480 KiB high-water increase
(189,768 KiB peak), versus 4,028 KiB for C (18,412 KiB peak).
Only 13/48 per arm met 2× RSS in that process. Both arms inherited
the same peaks. Use separate builds to compare memory.

On CPU 6, three fresh server pairs per build gave the following
median CPU ratios to C for the [eight queries](#bounded-queues-for-moving-extrema).
The ascending single partition bypasses the final sort.

| work_mem | Partitions | ASC before | ASC after | DESC before | DESC after |
|---|---:|---:|---:|---:|---:|
| 64 KiB | 1 | 1.532 | 1.467 | 1.650 | 1.478 |
| 64 KiB | 10 | 2.800 | 2.332 | 2.726 | 2.528 |
| 4 MiB | 1 | 0.718 | 0.620 | 0.671 | 0.540 |
| 4 MiB | 10 | 1.645 | 1.239 | 1.533 | 1.503 |

Both builds passed 24/24 at 3× CPU and 2× RSS growth. CPU passes
at 2× rose from 18 to 19. Final-sort CPU improved in 15/18 pairs
(median −13.87%) and allocation in 18/18 (−37.40%). Plans matched.
Maximum growth fell from 6,612 to 5,676 KiB and absolute peak from
166,592 to 165,192 KiB. C grew by 4,340 and 4,412 KiB respectively
and peaked at 18,796 and 18,840 KiB.

The intermediate build tested the source column index on every
LEAD/LAG target too. It had one 3.05× descending spill sample with
1.53 ms GC and lost six 2× pairs on the 12 relative controls.
Alternating eight pairs of 24 executions per control on CPU 9
showed +7.95% CPU for fixed LAG and +9.17% for variable LAG.
Select the original results-only projector once when no target
needs a scan column. The same 96 comparisons then measured −0.23%
overall with unchanged median allocation. The two LAG deltas
were +3.07% and +1.78%. Skewed partitions still cost +4.68%.

Fresh controls on CPU 6 gave a weaker result. All 45 aggregate pairs
stayed within 2× CPU and RSS growth (+1.49% median paired CPU).
The 12 relative controls kept 11/12 CPU medians within 3× but lost
two 3× pairs (33 → 31 of 36) and five 2× pairs (23 → 18). Median
paired CPU rose 5.90% for Lisp and 6.85% for C. Small partitions
and nullable LEAD each missed
once without GC. Skewed LAG missed all three times on both builds
(7.02× → 6.45×), spending 2.42–2.67 ms per final observation in GC.
All 36 RSS growth pairs remained within 2×. Across both control sets,
maximum Lisp growth and peak were 2,268 and 161,912 KiB, versus
5,648 and 20,032 KiB for C. The fresh control losses remain a risk
despite the flat alternating comparison.

The [window tests](t/interop/windows.py) compare repeated targets,
nullable bigint values and FILTER across resident and spilled sorts.
An admission trace showed that ordering by `i / 2` accepts
`sum(i)` but declines `sum(i / 2)` and a FILTER on the same key.
Local archive `pg-window-targets.fNVxZU` includes the drivers, query
plans and raw measurements. Use `alt3` for the alternating RANGE
prototype and `isolated` for the final build. These are supplemental
measurements. Suite v1 is unchanged.

## Flat partition replay

The [bounded queue workload](#bounded-queues-for-moving-extrema) spilled
each 500-row partition at 64 KiB. A diagnostic that relaxed only the
partition budget saved 33% CPU. Two spill codec experiments saved about
4% each. The [window executor](backend/executor/exec_cursor_window.lisp)
now packs immediate integers and NULLs into 32-row blocks, including
keys and source presence. Each partition used 42,496 charged bytes
and retained both queues. The sort can still spill. At 4 MiB both
versions reused the sorted rows.

As in [tuplestore_puttuple_common](../backend/utils/sort/tuplestore.c),
crossing the memory limit transfers buffered rows to ordinary spill
handling. An incompatible value also restores the prefix. Each block
is released after copying and the directory stays charged until the
end. When inverse transitions are available and partition-wide queues
fit alone but cannot coexist with the blocks, spill the partition.
This can spill even for a narrow frame. A 90-row test exercises the
case where ordinary rows also fit alone but crowd out 74 queues.

On CPU 10, alternate six triples per shape against `16c343c4db9` and C
with the same eight queries and three executions per sample as below.
All 12 affected pairs improved CPU, elapsed time and allocation. Paired
medians fell 26.72%, 15.87% and 42.22%. GC CPU fell from 25.07 to
12.72 ms. CPU passes at 3× rose from 36 to 47 of 48. All 36 controls
met 2×. The 4 MiB ten-partition ASC control cost 6.85% more CPU in
the short run. With 16 triples per direction and eight executions
on CPU 6, ASC changed −2.96% and DESC +0.39%. All 32 met 2×.

Three fresh server pairs per version on CPU 6 gave these ten-partition
CPU medians at 64 KiB. ASC fell from 3.735× to 2.771× and DESC from
3.893× to 2.729×. Allocation fell from 1,728 to 999 bytes per output
row. Across all eight shapes, 3× CPU passes rose from 18 to 23 of 24
with one DESC at 3.07×. Both versions passed 18/24 at 2× CPU and
24/24 at 2× RSS growth. Median ready, maximum peak and maximum growth
in MiB were 156.54 / 162.40 / 5.79 for Lisp and 13.97 / 18.36 / 4.42
for C after the change.

The 15-query sequence passed 45/45 at 3× CPU. Low-memory controls
passed 35/36 with one mixed sample at 3.73× and a 2.00× median.
All 81 met 2× RSS growth. Local archive `pg-window-sort.3twfxe`
contains the drivers, storage traces and raw results. Suite v1 is unchanged.

## Moving extrema with wide peer groups

The [executor](backend/executor/exec_cursor_window.lisp) now checks the
number of candidates retained by each MIN/MAX queue after discarding
values displaced by the incoming row. NULLs and filtered rows take
no slots. Ties remain in arrival order. If a queue would overflow,
close both inverse readers and restart all aggregates from the current
frame head, as in [eval_windowaggregates](../backend/executor/nodeWindowAgg.c#L914).
Only replayable inputs qualify. The memory budget and the planner's
conservative admission estimate are unchanged.

On the existing 5,000-row [spill test](t/interop/windows.py) at 64 KiB,
the 4,200-row peer group now stays in two queues of 4,080 slots each.
Replacing the nullable input with constant 4 forced a genuine overflow
and one restart. Both results matched C. Each timed observation executes
the original query three times. On CPU 10 alternate the order of the
two implementations around C for six triples per case.

| Case | CPU wins | Paired CPU | Elapsed | Allocation | CPU pairs within 3× C |
|---|---:|---:|---:|---:|---:|
| Wide peer group | 6/6 | −17.02% | −7.92% | −12.49% | 6 → 6 |
| Eight bounded queue controls | 25/48 | −0.73% | −1.70% | 0.00% | 45 → 47 |

Across three fresh server pairs per build on CPU 6, wide-peer CPU
fell from 2.663× to 2.295× C. Both builds passed 27/27 CPU pairs at
3×, 18/27 at 2× and 27/27 RSS growth pairs at 2×. Maximum peak /
growth in MiB was 162.08 / 5.88 → 161.30 / 5.44 for Lisp and
18.41 / 4.24 → 18.34 / 4.23 for C.

The separate 15-query sequence on CPU 8 passed 45 → 44 of 45 CPU
pairs at 3× and 44 → 42 at 2×. All growth pairs passed 2×. Bigint AVG
uses no extrema queue. Its three samples incurred 7.735 ms of GC CPU
in total versus zero before. Median CPU rose from 1.593× to 2.851× C
with one 3.004× miss. Keep this sequence as a GC control.
Run `python3 results.py` in `../pg-ha-artifacts/pg-extrema-live.GaKzib`
for comparisons against `ef494e08351`. Suite v1 is unchanged.

## Bounded queues for moving extrema

The [executor](backend/executor/exec_cursor_window.lisp) divides spare
partition memory among circular MIN/MAX queues. The planner still
requires room for the entire estimated input to price inverse
transitions. In this earlier version, the actual frame width determined
whether the queues could advance. Before the first oversized frame, close both
inverse readers and restart aggregation from that frame's head as in
[eval_windowaggregates](../backend/executor/nodeWindowAgg.c). Replay
continues until partition end. A 4,200-row peer group triggered exactly
one switch after opening two queues. All 5,000 rows matched C.

The earlier eight 5,000-row checks below now include timing. Use the same
nullable bigint, filtered MAX, MIN and COUNT over 23 preceding through
two following. Time three executions per sample after warmup. On CPU 10
alternate parent and candidate functions around C for six triples per
shape. At 64 KiB with one partition, all 12 pairs improved CPU, elapsed
time and allocation. Paired medians fell 77.69%, 60.39% and 73.49%.
GC CPU fell from 59.59 to 7.86 ms. The 36 controls changed +0.43% CPU
and +0.02% allocation. Single-partition 4 MiB CPU rose 2.99% ascending
and 3.59% descending. All 12 of those pairs still met 2× CPU.

Three fresh server pairs per version on CPU 6 gave these CPU medians.

| Work memory and partitions | ASC before / after | DESC before / after |
|---|---:|---:|
| 64 KiB, one | 7.055× / 1.504× | 7.090× / 1.674× |
| 64 KiB, ten | 3.788× / 3.596× | 3.764× / 3.703× |
| 4 MiB, one | 0.604× / 0.701× | 0.746× / 0.694× |
| 4 MiB, ten | 1.548× / 1.742× | 1.735× / 1.568× |

CPU pairs at 3× rose from 12 to 19 of 24 and at 2× from 12 to 17.
Affected allocation fell from 5,390 to 1,431 bytes per output row.
All RSS growth pairs met 3×. At 2× the count fell from 24 to 21.
Three 4 MiB observations shared one server peak, reaching 2.233× growth.
Median ready / maximum peak / maximum growth in MiB were
156.54 / 165.47 / 8.98 Lisp and 14.05 / 18.35 / 4.31 C after the change,
versus 156.43 / 163.25 / 6.77 and 14.10 / 18.54 / 4.43 before.

The 15-query sequence and 12 low-memory controls passed 45/45 and
36/36 at 3× CPU and 2× RSS growth. Local archive
`pg-control-floor.bs5pla` contains raw results, plans and drivers.
Suite v1 is unchanged.

## Moving integer minima and maxima

PostgreSQL's [eval_windowaggregates](../backend/executor/nodeWindowAgg.c)
can restart a moving aggregate when no inverse transition exists.
For deterministic int2, int4 and int8 MIN/MAX, pg-lisp keeps a monotone
queue per aggregate. Each eligible value enters once. A better value
discards strictly worse candidates, with ties retained in arrival order.
The original [executor](backend/executor/exec_cursor_window.lisp) reserved
128 + 8 × partition rows per queue from work memory after accounting for
owned replay storage. Lazy or oversized partitions retained frame replay.
The planner bounds queue space using the full input row estimate.

Supplemental measurements use 1,000 rows, RANGE from 100 preceding to
current row and batches of three queries. Six alternating A/B blocks
per query exchanged five definitions from `2148e0b4913` in the same
server. Every result matched C. Across five extrema queries all 30
pairs improved both CPU and allocation. Median paired changes were
−90.22% CPU, −69.09% wall time and −20.61% allocation. The ten existing
controls changed −1.19% CPU and 0.00% allocation across 60 pairs.

| Three fresh server pairs per version | CPU ≤3× | CPU ≤2× | RSS growth ≤2× | Peak KiB Lisp / C | Growth KiB Lisp / C |
|---|---:|---:|---:|---:|---:|
| Before | 42/45 | 11/45 | 45/45 | 161096 / 17864 | 784 / 3600 |
| With queues | 42/45 | 38/45 | 45/45 | 161244 / 17860 | 968 / 3464 |
| Separate 64 KiB controls with patch | 35/36 | 13/36 | 36/36 | 161760 / 20224 | 1488 / 5860 |

Fresh extrema all passed 2×. Mixed MIN/MAX with SUM and COUNT went
from 3.388× to 0.294× C. The three misses moved to conditional SUM,
from 2.060× to 3.485× median with 2.17–2.26 ms GC in every batch.
Its alternating median was 1.947× versus 1.885× before. Keep this
cost in the fresh sequence open. The nullable 64 KiB control had one 3.043×
sample and a 2.770× median. Eight separate 5,000-row checks traced
fallback at 64 KiB, two queues at 4 MiB and 20 across ten partitions
at either limit in both sort directions.

Both fresh comparisons used precompiled caches. An earlier cold-build
trial peaked at 336228 KiB with 145488 KiB growth, missing 3× RSS on
all 15 queries on its first server. The archive retains that trial,
scripts, raw observations and test logs under
`../pg-ha-artifacts/pg-window-extrema.Z5Vu2J`. A concurrent pg-are
vendor update landed between baseline and commit. Suite v1 is unchanged.

## Window offsets with a constant divisor

For `LEAD` and `LAG` with integer offsets such as `v % 17`, histogram
endpoints can straddle many wraps. The [cost estimator](backend/executor/exec_plan_cost.lisp)
assumes a uniform integer distribution inside each bucket. It sums full
periods and the two partial intervals, accounting for the sign of the
dividend, the non-NULL search rate and the partition limit. The calculation
is constant work per bucket. Common values retain their own frequencies.
Zero and variable divisors still decline estimates.

PostgreSQL's [cost_windowagg](../backend/optimizer/path/costsize.c)
uses the unordered frame for startup. Lisp prices the mean first lookup.
On 1,000 rows, LEAD and LAG totals matched C at 30.00. Native startup
costs were 0.24 and 0.00. The first lookups read two rows and one row
respectively. On 200 rows with half NULL inputs, LEAD IGNORE NULLS
read three rows and both totals were 7.00.

Against `f5e0f84a239` on CPU 10, eight alternating blocks of 64
JSON EXPLAINs now returned cost fields for the remainder query.
This additional coverage cost 9.35% CPU and 32.15% allocation
(28,100 → 37,310 bytes per call). The existing addition estimate used
35,813 bytes. Executing the remainder query with LIMIT 1 changed CPU
by +2.09% and allocation by +0.72%. The four execution controls
changed by −3.11% and +0.02%. No execution speedup is claimed.

| Supplemental controls | CPU ≤3× | CPU ≤2× | Growth ≤2× | Lisp peak / growth KiB | C peak / growth KiB |
|---|---:|---:|---:|---:|---:|
| P06 planner | 24/24 | 22/24 | 24/24 | 165,564 / 6,276 | 28,556 / 13,832 |
| 64 kB windows | 34/36 | 8/36 | 36/36 | 161,892 / 2,080 | 20,184 / 5,920 |

All twelve window CPU medians met 3×. Frame and small partitions
missed once each without GC. All 342 C differential cases passed,
as did separate checks of costs, forced spills and portal cleanup.
Scripts and results are in `../pg-ha-artifacts/pg-window-rem.8x3jpG`.
Suite v1 is unchanged.

## Reusing ordinary resident sorts for window frames

PostgreSQL's [spool_tuples](../backend/executor/nodeWindowAgg.c) keeps
partition rows in a tuplestore for multiple readers. When an ordinary
sort already holds all rows in memory, the [window executor](backend/executor/exec_cursor_window.lisp)
can reuse those rows for buffered RANGE aggregates. It closes the sort
reader and builds one vector of row and presence references per partition.
This metadata briefly overlaps the resident sort outside replay memory
accounting. Output readers still copy writable values. Origin tracking,
lazy value functions, packed indexes and spills retain their existing paths.
Tracing plain SUM/COUNT and mixed expressions showed 1,000 replay appends
per query before and zero after.

Repeat the [ten moving cases](#computed-inputs-in-moving-window-aggregates)
against `8d9d813c59e` on CPU 10. All plans matched between Lisp versions
and all results matched C. Across six alternating blocks per case, Lisp
won 56/60 CPU comparisons. Median paired CPU fell 12.9–17.5% and allocation
fell 5.9–11.4% per case. Elapsed changes ranged from −3.8% to +0.2%.
CPU pairs within 3× C rose from 57 to 59/60 and within 2× from 6 to 54/60.
All ten CPU medians reached 1.75–1.85× C. Total GC CPU fell from 9.43 to
3.63 ms. The remaining int8 miss at 3.23× included 2.46 ms of GC.

In reverse order on three fresh server pairs per version, 27/30 CPU pairs
met 3× both times and 6 → 14 met 2×. All three GC misses shifted from
plain SUM/COUNT (median 4.31 → 2.10×) to mixed (2.01 → 3.15×).
Separately, all 36 pairs across twelve 64 KiB controls met 3× CPU and
nine met 2×. Every RSS growth comparison below met 2×.

| Run | Lisp max peak / growth KiB | C max peak / growth KiB |
|---|---:|---:|
| Alternating parent | 162996 / 3272 | 17572 / 3396 |
| Alternating candidate | 162496 / 3072 | 17572 / 3396 |
| Fresh parent | 161328 / 1528 | 17768 / 3320 |
| Fresh candidate | 161112 / 1684 | 17768 / 3380 |
| 64 KiB candidate | 161528 / 2260 | 20232 / 5784 |

Scripts and raw samples are in `../pg-ha-artifacts/pg-window-alloc.MeAsbn`.
Timings precede the review fix skipping the first partition key's
self-comparison. These supplemental runs leave Suite v1 unchanged.

## Computed inputs in moving window aggregates

The [window executor](backend/executor/exec_cursor_window.lisp) used to
replay each moving frame if any aggregate argument was computed. It now
uses the existing integer expression binder to check whether the argument
can be evaluated again on a row leaving the frame. As in PostgreSQL's
[`advance_windowaggregate_base`](../backend/executor/nodeWindowAgg.c),
FILTER runs before the argument on both boundaries. This covers integer
SUM and AVG and supported COUNT expressions. Ordered aggregates, volatile
arguments and expressions the binder cannot handle retain general replay.
The [cost model](backend/executor/exec_plan_cost.lisp) uses the same check.

Use the 1,000-row [moving average fixture](#moving-integer-averages)
with RANGE from 100 preceding through the current row. On CPU 10,
alternate `520a959ab23` and the candidate around C for six blocks per
case, each measuring three queries after warmup. Every row matched C.
All 30 computed blocks used less CPU. Median paired changes follow.

| Input | CPU | Elapsed | Allocation | Median CPU / C before → after |
|---|---:|---:|---:|---:|
| Filtered AVG(v + k) | −80.56% | −57.14% | −22.09% | 10.756× → 2.099× |
| Bigint SUM(b × 2) | −83.50% | −58.85% | −26.43% | 12.493× → 2.016× |
| Filtered smallint arithmetic, SUM and COUNT | −87.44% | −69.24% | −24.92% | 16.680× → 2.203× |
| SUM of CASE | −82.75% | −55.63% | −22.38% | 13.053× → 2.136× |
| COUNT(v − k) | −81.38% | −53.62% | −18.65% | 11.218× → 2.105× |

The five original controls passed 28/30 CPU pairs at 3× on both builds.
Median changes ranged from −8.55% for int2 to +6.41% for int8. Including
computed inputs, 3× CPU passes rose from 28/60 to 55/60 and 2× passes
from 8/60 to 15/60. Four of five candidate misses recorded GC CPU.
Lisp GC totaled 11.01 ms before and 12.80 ms after. All RSS growth
pairs met 2×. Maximum absolute peak / growth above ready in KiB was
162,976 / 3,200 before, 162,456 / 3,316 after and 17,572 / 3,252 for C.

Three fresh server pairs in reverse query order passed 23/30 CPU pairs
at 3× and 30/30 RSS growth pairs at 2×. All five computed medians
passed 3× (2.29–2.53×). The second server missed four computed cases
without measured GC. The original SUM/COUNT control missed on all
three servers at 4.17× median, with 2.40–2.56 ms GC CPU per block.
Maximum peak / growth was 160,952 / 1,676 KiB Lisp and 17,776 / 3,380 C.

The separate P06 control kept all eight medians below 2×. CPU pairs
went from 24/24 to 23/24 at 3× and 24/24 to 22/24 at 2×.
Range EXPLAIN took 144.49 ms against 42.62 ms once (3.39×).
It has no window node. All 24 RSS growth pairs passed 2× on both
builds. Suite v1 is unchanged.

The [window differential](t/interop/windows.py) passed 342 cases.
Tracing the overlapping frame confirmed that two filtered peers leave
through the inverse reader for each of int2, int4 and int8. The archive
`../pg-ha-artifacts/pg-moving-input.0VhJM5` contains the trace, benchmark
scripts, raw records and test logs.

## Counting duplicate and unequal integer keys

The [range counter](backend/executor/exec_nestloop.lisp) can now count
computed integer equality and `<>` after one complete inner replay.
It sorts non-NULL int8 keys once. Two binary searches locate the first
and last boundaries of the equal group. For `<>`, subtract the size
of that group from the non-NULL count. A NULL probe always returns
zero. The existing direct equality probe takes precedence. Spilled
inputs, insufficient memory, outer joins and instrumented execution
keep their existing paths.

The [cost model](backend/executor/exec_plan_cost.lisp) follows PostgreSQL's
[`neqjoinsel`](../backend/utils/adt/selfuncs.c) for a bare column on each
input, using one minus the equality estimate. That approximation can
overestimate matches on nullable columns. In the 240 × 240 fixture both
engines estimate 50,400 rows for `l.k <> r.k` and return 25,200.
For a hash join this filter applies after candidate selection.
Computed equality and inequality still lack column distributions.

On CPU 10, use the [join differential](t/hash-join.py) fixture at 64 kB
and alternate `9b324d29818` and the candidate around C. Each case had
six matched blocks of twelve counts per engine after warmup. The table
gives median paired changes and median server CPU ratios. All counts
matched C. Both Lisp builds used nested loops except for the hash
control. C chose a merge join for computed equality.

| Predicate | CPU wins | CPU | Elapsed | Allocation | CPU / C before → after |
|---|---:|---:|---:|---:|---:|
| l.k <> r.k | 6/6 | −90.07% | −84.42% | +3.26% | 2.227× → 0.224× |
| r.k::bigint − 1 <> l.k | 6/6 | −92.40% | −87.62% | +3.07% | 2.789× → 0.204× |
| l.id + 1 = r.id × 2 | 6/6 | −92.31% | −88.10% | +1.49% | 13.243× → 1.020× |
| l.k < r.k | 4/6 | −2.02% | +8.64% | +1.44% | 0.242× → 0.242× |
| r.k::bigint − 1 >= l.k | 2/6 | +4.26% | +12.82% | +0.20% | 0.216× → 0.226× |
| l.k = r.k AND r.id <> l.id | 2/6 | +2.04% | +4.20% | +2.47% | 1.820× → 1.863× |

CPU pairs rose from 30/36 to 36/36 at 3× and from 18/36 to 35/36
at 2×. The shifted range control rose from 4.06 to 4.25 ms per block.
RSS growth passed 36/36 at 2× on both. Maximum peak / growth above
ready in KiB was 160,572 / 1,352 before, 160,736 / 1,604 after and
18,600 / 4,148 for C. Measured Lisp GC CPU totaled 2.63 and 2.65 ms.

The independent controls below used fresh server pairs. All RSS growth
pairs met 2×. Peak and growth columns are separate maxima in KiB.

| Control | CPU ≤3× | CPU ≤2× | Lisp peak / growth | C peak / growth |
|---|---:|---:|---:|---:|
| P05.join | 45/45 | 23/45 | 165,928 / 6,800 | 28,260 / 13,552 |
| P05 supplemental | 39/39 | 30/39 | 183,212 / 23,796 | 101,308 / 87,052 |
| P06 parent | 24/24 | 21/24 | 195,020 / 6,348 | 28,500 / 13,932 |
| P06 candidate | 24/24 | 21/24 | 165,708 / 6,484 | 28,692 / 14,052 |

All 45 P05.join Lisp plans and repeat counts matched the archived
Suite v1 run. These controls leave that score unchanged. The C
differential checks plan rows, actual rows and incremental costs.
The reordered replay property covers duplicates, NULLs and int8 limits
for all six comparisons. See `../pg-ha-artifacts/pg-join-negator.ZBDaFu`
for scripts, raw results and checks.

## Estimating arithmetic window lookups

The [column offset estimator](#estimating-column-offsets-in-lead-and-lag)
now applies a single built-in integer operation with a literal before
pricing each LEAD or LAG distance. This preserves the direction, NULL
mass and per-lookup partition cap. Division and remainder need a nonzero
literal divisor. Remainder needs full common-value coverage because
histogram endpoints can conceal wraps. Unknown joint distributions,
sampled int4 overflow and unsupported expressions leave costs unavailable.
For IGNORE NULLS, strict integer arithmetic propagates the NULL rate of
one nullable column, even if the expression mentions it twice.

As in PostgreSQL's `cost_windowagg` in `optimizer/path/costsize.c`,
charge for arguments and prorate run cost by first-row input demand.
Native startup uses the lazy reader's demand. C prices the entire
unordered frame. The [window checks](t/interop/windows.py) compare
total costs against C and check actual input under LIMIT 1 separately.
On 200 rows with alternating NULLs, LEAD with `step + 1` predicted and
read 83 rows. LAG with `1 - step` predicted and read 79. Both returned
the same values as C. For `10 - skew`, LEAD predicted 11 on average
and read one for the actual first row. No SQL evaluation is needed to
transform the sample.

Against `ca7589cc540`, two servers alternated first position on CPU 10
for eight blocks of 64 statements per case. The four cases were fixed,
column and shifted LEAD offsets and FIRST_VALUE over an integer sum
with IGNORE NULLS. Percentages are median paired changes.
Execution CPU fell in 21/32 blocks (−6.00%)
and allocation changed by −0.10%. JSON EXPLAIN CPU fell in 23/32
(median −4.44%). EXPLAIN allocation rose 26.60% and 18.38% for the
two newly costed expressions and stayed within 0.02% for the controls.
Execution skips this estimator, so the timing differences do not
establish a faster executor.

The supplemental [P06 comparison](t/planner-reference.py) on CPU 6
passed all eight CPU medians and 23/24 pairs at 3× on both revisions.
CPU pairs at 2× went from 18 to 19. All 24 ready-relative RSS pairs
passed 2× on both. Absolute peak / maximum growth in KiB was
28,520 / 13,932 for C and 166,168 / 6,368 for Lisp before, then
28,352 / 13,896 and 165,860 / 6,480. The first narrow range missed
twice (4.63× then 3.67×) with the same Index Scan plan and zero
measured Lisp GC CPU. The other four narrow range pairs passed.
Suite v1 is unchanged. See `../pg-ha-artifacts/pg-window-demand.TyIGTy`
for paired samples, plan evidence, scripts and tests.

## Sharing scan identity across nested-loop replays

The [unkeyed OR case](#disjunctions-in-join-filters) below spilled
after retaining 231 of 240 inner rows at 64kB. Both COUNT and the
projected query copied the same source identity into every tuple.
In C, [ExecMaterial](../backend/executor/nodeMaterial.c) stores tuple
data in a [tuplestore](../backend/utils/sort/tuplestore.c). The Lisp
join now retains and charges one immutable identity vector for an
inner sequential or index scan. Per-row metadata remains necessary
for variable sources and datum origin capture. The 240 rows now
occupy 37,000 charged bytes plus that vector. Neither query spills.

The initial version reduced CPU 41.92% at 64kB but cost 5.37% at 4MB,
where resident rows went through general replay decoding. The final
version reads sealed, read-only rows by the join's inner ordinal.
The first pass, candidate filters, spills and final unmatched rows
still use the reader. A FULL join test checks source presence after
rewind and null extension under both resident and forced-spill budgets.

On CPU 10, alternate the two join constructors from `b269e9faac1`
with their compiled replacements on the same fixtures as below.
Each arm gets a warmup and six samples of 12 counts per query.

| Unkeyed OR | Lower CPU | Paired CPU | Elapsed | Allocation | Median CPU ms before → after | Median bytes before → after |
|---|---:|---:|---:|---:|---:|---:|
| 64kB | 6/6 | −47.32% | −45.16% | −98.21% | 99.26 → 52.04 | 57,221,520 → 1,025,640 |
| 4MB | 5/6 | −8.57% | −6.22% | −13.95% | 55.25 → 50.83 | 1,182,792 → 1,019,928 |

Across all 18 pairs at each budget, shared Lisp peaks reached 163,956
and 162,008 KiB. GC CPU changed from 19.70 to 0 ms and 2.58 to 4.03 ms.
The two unchanged hash controls had median paired CPU changes of −0.28%
and +0.08% at 64kB, −1.62% and +2.35% at 4MB.

The independent 64kB C comparison passed 9/9 CPU and RSS growth at
3×, 5/9 CPU and 9/9 RSS growth at 2×. Median CPU ratios for the two
hash cases were 1.968× and 1.853×. The unkeyed loop fell from 4.740×
to 2.596×, worst 2.642×. Median Lisp / C CPU was 52.37 / 20.18 ms
and elapsed was 56.38 / 24.34 ms. No Lisp sample recorded GC CPU.
Across all nine pairs, worst RSS growth was 0.155× with absolute
peaks of 160,504 / 18,312 KiB.

The supplemental join diagnostics passed 39/39 CPU and RSS growth
pairs at 3× and 29/39 CPU and 39/39 RSS growth at 2×. Absolute peaks
were 189,348 / 101,340 KiB. Frozen P05.join passed 44/45 CPU and
45/45 RSS growth at 3×, 23/45 CPU and 45/45 RSS growth at 2×.
Absolute peaks were 164,976 / 28,052 KiB. The int8_residual hash
join took 3.607 / 1.139 ms once (3.166×, median 2.059×). Its plan
does not use nested-loop replay. The initial version also passed
39/39 and 44/45 CPU, with one int4_residual miss at 3.017×.
Neither run changes the full Suite v1 qualification.

Strict compilation, 2,499 Rove tests, 1,177 legacy checks and the
hash join C differential passed. The local archive is
`../pg-ha-artifacts/pg-replay.LyLqmP`.

## Disjunctions in join filters

On the existing 240 × 240 analyzed integer fixture in
[hash-join.py](t/hash-join.py), the hash join ignored an OR filter in
its estimate. It predicted 7,200 rows against 4,000 in C and 3,200
actual. The reordered nested loop sent all 57,600 pairs to a separate
filter. C estimated 32,000 rows and returned 25,600 at the join.

The planner now combines recognized comparison and routine branches
using [clauselist_selectivity_or](../backend/optimizer/path/clausesel.c)
and charges both sides. A one-sided restriction or unrecognized branch
declines the estimate. The executor binds integer OR trees at the join
and shares the short-circuit logic with DML. The C differential checks
join kind, estimated and actual rows, and incremental cost within 0.02.

For diagnosis, count the same results 12 times per sample at 64kB.
On CPU 10 alternate the functions from `aa30e8b278a` with the compiled
version after one warmup per arm. All 18 comparisons saved CPU.
The shared process peaked at 167,832 KiB. GC CPU totaled 35.02 ms
before and 23.05 ms after.

| Filter | Count | Median paired CPU | Elapsed | Allocation | Median bytes before → after |
|---|---:|---:|---:|---:|---:|
| Key and OR | 3,200 | −72.28% | −67.44% | −82.84% | 4,970,744 → 855,608 |
| Key and OR containing AND | 6,400 | −76.26% | −71.46% | −82.70% | 5,019,328 → 869,320 |
| Unkeyed OR | 25,600 | −66.04% | −65.05% | −36.68% | 90,360,120 → 57,211,856 |

Separate C comparisons used three pairs per filter. The first script
took RSS after setup. The corrected script captured each server at
ready before creating tables. Both are archived. The latter gave
the following results, with times in ms for Lisp / C.

| Filter | CPU | Elapsed | CPU median / worst | Worst RSS growth | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|
| Key and OR | 9.41 / 4.56 | 12.04 / 6.98 | 2.101× / 2.206× | 0.155× | 160,392 / 18,312 |
| Key and OR containing AND | 10.38 / 5.47 | 12.71 / 7.78 | 1.921× / 1.988× | 0.482× | 161,672 / 18,316 |
| Unkeyed OR | 96.10 / 20.39 | 99.03 / 23.05 | 4.740× / 4.796× | 0.483× | 161,672 / 18,312 |

The unkeyed loop missed all three CPU pairs and spent 1.13–3.48 ms
in GC per sample. Both hash cases passed all six CPU pairs at 3× with zero GC.
All nine RSS growth pairs were within 2×.

The independent [join diagnostics](t/join-reference.py) passed 38/39
CPU and 39/39 RSS growth at 3×, 28 and 39 at 2×. The 64kB loops hash
control reached 3.115× once (1.078 / 0.346 ms), with median 2.169×
and identical allocation each time. It uses no OR. Absolute peaks
were 189,888 / 101,448 KiB.

Frozen P05.join passed 45/45 CPU and 42/45 RSS growth at 3×, 26 and
42 at 2×. Formatting rewrote a Lisp source during the control run.
All three text_join samples shared a 335,316 KiB peak already reached
before timing, giving 24.703× RSS growth. C peaked at 28,184 KiB
across controls. A separate warm text_join check passed 3/3 at 2×
on both metrics, with peaks of 160,488 / 18,812 KiB. The original
counts stand. These diagnostics leave Suite v1 unchanged.

Strict compilation, 2,498 Rove tests, 1,177 legacy checks, the C
join differential and DML regressions passed. The local archive
is `../pg-ha-artifacts/pg-bind-profile.2GABZa`.

## Private index rescans after join reordering

In the P05.loops parameterized control, 36.2% of allocation samples
included MAKE-SELECT-INDEX-SCAN-ITERATOR. The planner put hash_build
first, so the outer key occupied its original query slot after the
indexed relation's columns. Reordering disabled the memo table and
also prevented the join from reusing its private scan. The frozen
parameterized_index control already reused scans in a left join.

The executor now checks the global key slot against the original
environment and the inner relation's slot interval. As in
[ExecReScanIndexScan](../backend/executor/nodeIndexscan.c), the direct
scan can keep its private state and take the current outer value on
each restart. Reordered joins still bypass memoization. Instrumentation,
origin tracking, prefixed joins and lateral subqueries keep their
previous paths.

Run the [paired diagnostics](#p05-paired-hash-and-loop-diagnostics)
and `python3 -B hash-join.py --reference-bin "$PG_C_BINDIR"`.
The C differential tests reverse source order and exercise repeated
keys, misses, NULLs, multiple hits, sorting and suspension between
rows. The Rove property varies input widths and slot positions.
Local archive `../pg-ha-artifacts/pg-loop-probe.752wwO` includes the
profiles, raw samples and plans. `ab.sh` alternates the old reordered
guard and the new binding for six pairs of 32 checked queries per
budget. Constructor counts are measured outside timing.

| work_mem | Median CPU × before → after | Worst × after | Lisp CPU / wall ms | C CPU ms | Lisp bytes before → after |
|---|---:|---:|---:|---:|---:|
| 4MB | 3.619 → 2.147 | 2.425 | 0.538 / 0.962 | 0.229 | 459,968 → 287,040 |
| 64kB | 4.248 → 2.615 | 2.659 | 0.550 / 1.006 | 0.211 | 531,664 → 170,512 |

All six formerly missing pairs met 3× with zero measured GC. These
single-query samples include startup costs and coarse allocation
counters. The longer alternating runs below isolate the change.

The scan constructor ran once instead of 256 times. Across alternating
pairs median CPU fell 49.1% and 48.5%, respectively, and allocation fell
77.7% and 77.6%. All 12 pairs improved on both measures.

All 39 supplemental CPU and RSS growth pairs met 3×. At 2×, CPU
passed 30/39 and RSS growth passed 39/39. Worst RSS growth was 0.500×.
Absolute peaks were 189,788 KiB for Lisp and 101,308 KiB for C.
The separate frozen P05.join controls passed 45/45 at 3× on both measures,
with peaks of 165,180 and 28,188 KiB. RSS growth passed 45/45 at 2×.
CPU passed 24/45 at 2×, down from 28. Five pairs lost that margin
(int4_projection, both residual joins, parameterized_index and text_join)
and one int8_rows pair gained it. These cases do not use the new
reordered index path. The parameterized left join changed from
5.166 to 5.265 ms median Lisp CPU while C went from 2.784 to 2.563 ms.
These controls leave the full Suite v1 qualification unchanged.

## Counting integer matches across nested-loop replays

Using the original P05.loops inputs, swapping the two sequential scans
cut the 64kB spill from 190,000 bytes to 4,864 bytes. Both orientations
still read 48,640,000 bytes and allocated over 205 MB. Keep the planner
choice. As in [ExecReScanMaterial](../backend/executor/nodeMaterial.c),
the inner producer executes once and subsequent passes rewind the
materialized rows.

For a plain inner COUNT(*) with only integer column equality, the first
pass records the non-NULL inner key bounds. The second ordinary pass can
fill a vector of frequencies relative to the minimum key. A complete
pass publishes it for subsequent probes. The vector needs at most one
counter per input row and must fit alongside the replay storage or spill
reader. Sparse keys and insufficient budgets keep ordinary replay.
The existing tiny resident lookup still works after one pass.
EXPLAIN ANALYZE deliberately counts pairs individually for instrumentation.
Its spill bytes describe that execution, not the timed COUNT(*) shortcut.

The [paired diagnostic](#p05-paired-hash-and-loop-diagnostics) on CPU 6
passed 33/39 CPU pairs at 3× and 29/39 at 2×, up from 31 and 28.
All 39 RSS growth pairs passed 2× with a worst ratio of 0.468×.
Absolute peaks were 189,776 KiB for Lisp and 101,332 KiB for C.

| Plain loop | Median CPU × before → after | Worst × after | Lisp CPU / wall ms | C CPU ms | Lisp bytes before → after |
|---|---:|---:|---:|---:|---:|
| 4MB | 1.757 → 0.072 | 0.074 | 3.165 / 3.459 | 43.311 | 1,752,448 → 1,770,224 |
| 64kB | 4.713 → 0.298 | 0.312 | 12.974 / 13.330 | 43.489 | 205,523,776 → 2,360,016 |

Neither plain loop collected during timing. All six parameterized
controls missed 3× CPU, including one previously passing pair. Their
medians were 3.619× and 4.248×. Parameterized scans use a separate
iterator and cannot reuse a fixed inner replay.

The local archive `../pg-ha-artifacts/pg-loop-order.ASepw7` contains
`try.sh` (join order), `run.sh` (paired diagnostics), `ab.sh` (six
alternating pairs per budget with the iterator functions from
`52369624781`), and `control.sh` (the 15 frozen P05.join jobs).
The A/B median CPU reductions were 96% and 93% at 4MB and 64kB.
Allocation rose 0.8% at 4MB and fell 98.9% at 64kB. The controls
passed 45/45 CPU and RSS growth pairs at 3× and 28/45 CPU and
45/45 RSS pairs at 2×. These checks do not change Suite v1 scores.

The preliminary loops-only run in `loops.jsonl` included compilation
on the first Lisp startup. That server was ready at 281,332 KiB with
a 314,480 KiB high-water mark already recorded before timing. Its six
RSS pairs exceeded 3×. The complete comparison used a warm build cache
after the differential tests. The generated Rove checks cover resident
and spilled replays, NULLs, duplicates, sparse keys, signed offsets,
memory limits and counter widths.

## Resident fixed-width hash counts

A scalar COUNT(*) over an inner equality join can add the build key's
frequency for each probe. This eliminates pair enumeration for duplicates
and lets the same fixed-width heap readers serve both resident and
partitioned joins. As in [ExecHashJoinImpl](../backend/executor/nodeHashjoin.c),
the build side comes from the chosen plan. C uses estimates to
[choose the batch count](../backend/executor/nodeHash.c). The Lisp
resident counter requires a physical bound because its open-addressed
table has a fixed 4,096 slots. Heap capacity must guarantee at most
2,730 non-NULL build keys. Larger cases retain their prior execution
paths, even when statistics underestimate the table.

Repeat the [paired diagnostics](#p05-paired-hash-and-loop-diagnostics)
on CPU 6. The local archive `../pg-ha-artifacts/pg-key-count.gmCGtO`
contains the plans, raw measurements, comparison script and test logs.
The first run, before the missing-attribute fix below, covered the same
39 supplemental pairs. The 3× CPU count
rose from 22 to 30 and the 2× count from 17 to 27. All 27 hash pairs
passed 3× CPU and 24 passed 2×. All 39 pairs passed 2× RSS growth.
The worst growth ratio was 0.435×. Absolute peaks were 190,180 KiB
for Lisp and 101,428 KiB for the C backend.

| Hash case | work_mem | CPU median × before → after | Worst × after | Lisp CPU / wall ms after | Lisp allocation bytes after |
|---|---|---:|---:|---:|---:|
| probe | 4MB | 3.759 → 1.596 | 1.626 | 42.514 / 42.986 | 753,024 |
| probe | 64kB | 2.304 → 1.566 | 1.594 | 42.609 / 43.001 | 675,968 |
| single | 4MB | 1.540 → 0.005 | 0.005 | 0.703 / 1.056 | 254,944 |
| single | 64kB | 0.009 → 0.005 | 0.005 | 0.688 / 1.107 | 195,952 |
| loops | 4MB | 3.673 → 1.793 | 2.082 | 0.684 / 1.145 | 248,176 |
| loops | 64kB | 6.873 → 2.005 | 2.104 | 0.667 / 1.058 | 195,904 |

These six paths had no GC or spill. Million-row build stayed on the
partitioned path at 0.923× median. Wide hash stayed at 0.042× and
0.081×. The forced plain loop passed at 4MB (1.802×) and missed at
64kB (4.616×, about 206 MB allocated). Parameterized controls missed
at 3.593× and 3.482×. One formerly passing parameterized pair crossed
3×, with both medians still above target. None uses the new counter.

After sharing heap readers with the partitioned path, `ab.sh` alternated
the old iterator from `f50cd7c1fac` and the new one on the same loaded
server. Four pairs per budget followed warmup. Each sample executed one
probe or single query, or ten queries for the smaller cases. The million-row
probe used 61% and 33% less CPU respectively at 4MB and 64kB, allocating
68% and 53% less. Wide control CPU stayed within 1% at both budgets.
As a separate generalization check, the existing `hash-join-fixed-width.py`
fixtures at 1,024 rows covered nine key types, including both integer
widths, float, temporal and interval keys. Median paired CPU fell 49–63%
at 4MB and 84–91% at 64kB. Allocations fell 63–84% and 84–92%.
These small fixtures exercise resident admission separately from the
million-row partitioned workload.

Run `python3 -B hash-join.py --reference-bin "$PG_C_BINDIR"` for C
differential checks, including duplicate and NULL keys, signed zeros,
NaNs, month/day equivalence, actual scan rows, cancellation and cleanup.
The Rove property checks capacity against aligned heap sizes.

The table and alternating runs above preceded a correction for old rows
in a table whose first column was added with ALTER TABLE. Such rows have
no physical attributes. Like C's [getmissingattr](../backend/access/common/heaptuple.c),
ordinary deformation supplies the missing value. Direct readers skip absent
NULL keys and defer to ordinary deformation for non-NULL missing values.
The regression compares scans, join counts and deletes against C under
both defaults.

The final guarded run (`checked.jsonl`) passed 31/39 CPU pairs at 3×
and 28/39 at 2×, including 27/27 and 25/27 hash pairs respectively.
All 39 RSS growth pairs passed 2×, with a worst ratio of 0.439×.
Absolute peaks were 189,968 KiB for Lisp and 101,392 KiB for C.
The million-row probe used 45.756 and 47.905 ms CPU (1.673× and
1.760×) and allocated 726,656 and 683,904 bytes. Small hash took
1.722× and 2.014×. The single-key case stayed at 0.005× for both.
The million-row build used 187.767 ms versus 183.721 ms initially.
C took 259.329 ms versus 202.695 ms initially, so the lower ratio
on this unchanged partitioned control reflects C timing variation.
The 64kB plain loop and both parameterized medians still missed.

## P05 paired hash and loop diagnostics

At engine `4120c99f1be`, run from `src/lisp/t` with the qualification
environment and a dedicated CPU. These five existing diagnostic jobs
remain outside the 167 Suite v1 phases.

```sh
taskset -c 6 python3 -B join-reference.py --postgres-bin "$PG_C_BINDIR" > join.jsonl
python3 -B join-reference.py --report join.jsonl > join.json
python3 -B performance-report-tests.py
```

Each job uses three fresh server pairs. The runner shares the original
fixtures, independent result checks and index definitions. It warms
each query with EXPLAIN ANALYZE, then times one execution. It records
the C session backend and the Lisp server. RSS growth includes setup,
warmup and earlier phases on that server. A flat high-water mark during
timing therefore says little about a single query's memory use.

C runs serially with merge joins disabled and the requested join method
favored. Lisp uses its existing diagnostic overrides for the two loop
controls. Both engines used indexed probes into hash_probe 256 times
for the parameterized control. C used an index-only scan. In the plain
loop C materialized 256 inner rows and Lisp buffered 10,000. Compare
these as explicit algorithm controls, with different physical plans.
Equal work_mem settings also permit different hash budgets in C and Lisp.

Of 39 pairs, 22 passed 3× CPU and 17 passed 2×. Seven of 13 CPU medians
passed 3×. All 39 passed 2× RSS growth. Absolute peaks reached 190,524 KiB
for Lisp and 101,492 KiB for C. Ratios below are median / worst across
pairs. CPU time and Lisp allocation are medians.

| Job and path | work_mem | CPU × | CPU ms Lisp / C | Lisp bytes | Worst RSS growth × |
|---|---|---:|---:|---:|---:|
| probe hash | 4MB | 3.759 / 3.801 | 102.492 / 27.008 | 2,221,104 | 0.423 |
| probe hash | 64kB | 2.304 / 2.306 | 61.775 / 26.944 | 1,490,848 | 0.424 |
| build hash | 4MB | 0.906 / 0.918 | 183.721 / 202.695 | 11,129,952 | 0.343 |
| wide hash | 4MB | 0.042 / 0.043 | 4.149 / 97.641 | 2,178,448 | 0.361 |
| wide hash | 64kB | 0.078 / 0.080 | 7.748 / 99.215 | 4,718,352 | 0.364 |
| single hash | 4MB | 1.540 / 2.066 | 208.928 / 135.816 | 318,928 | 0.133 |
| single hash | 64kB | 0.009 / 0.009 | 1.167 / 135.543 | 217,968 | 0.142 |
| loops hash | 4MB | 3.673 / 3.955 | 1.350 / 0.357 | 254,816 | 0.129 |
| loops hash | 64kB | 6.873 / 7.214 | 2.317 / 0.343 | 696,832 | 0.137 |
| loops plain | 4MB | 1.894 / 1.960 | 81.857 / 42.866 | 1,702,224 | 0.291 |
| loops plain | 64kB | 4.505 / 4.580 | 191.731 / 42.217 | 205,579,008 | 0.617 |
| loops parameterized | 4MB | 3.427 / 3.626 | 0.775 / 0.217 | 460,000 | 0.511 |
| loops parameterized | 64kB | 3.478 / 3.804 | 0.753 / 0.220 | 524,000 | 0.511 |

The million-row probe spent no measured CPU in GC. At 4MB it used the
general hash iterator. At 64kB it used the fixed-width key counter and
4,002,048 temporary bytes. The single-key case repeated the same split
over 5,120,000 matches. In the 64kB plain loop, GC took 8.6–9.3 ms of
roughly 192 ms CPU. Replay allocation and inner orientation merit study.

Local archive `../pg-ha-artifacts/pg-join-reference.LUdfk0` contains
the raw pairs, JSON report, plans and all five original diagnostic
reruns. Their match counts, spill sizes and loop counts agreed with the
December 20 archive. The report reproduced byte for byte.

## Pulling plain aggregate inputs directly

The P05 cross join profile attributed 9.4% of self samples to the
mapping iterator. The projection and text joins spent 5.3% and 4.4%
there. The first experiment moved evaluation into a separate callback
and left CPU essentially flat. The retained version pulls rows directly
in the ungrouped scalar transition loop. Like PostgreSQL's
[ExecBuildAggTrans](../backend/executor/execExpr.c), it binds argument
evaluation and transition steps together. General expressions still
receive row metadata. Ordered and filtered aggregates keep their existing
input iterator.

The local archive `../pg-ha-artifacts/pg-query-cost.tA6oXO` includes
CPU profiles, the previous functions from `d315330ad77` and the trials
in `gzab.log` and `gzloopab.log`. On CPU 6 with 64 kB work memory, use
one warmed server per existing join case and alternate the previous and
candidate functions in ABBA order four times. Each measurement averages
three times the case's default repetition count. The table gives medians
per query including GC. Allocation includes measurement overhead.

| Case | CPU ms before → after | Faster batches | Allocated bytes before → after |
|---|---|---|---|
| Cross join | 4.122 → 3.509 | 8/8 | 87,438 → 87,406 |
| int4 projection | 0.910 → 0.858 | 7/8 | 100,877 → 101,316 |
| int4 full | 1.001 → 0.917 | 7/8 | 104,549 → 105,772 |
| Text join | 1.116 → 1.047 | 7/8 | 172,799 → 173,689 |
| int4 right | 0.972 → 0.904 | 7/8 | 107,370 → 102,547 |
| int4 residual | 0.807 → 0.808 | 5/8 | 101,304 → 98,664 |
| int8 residual | 0.892 → 0.901 | 3/8 | 135,240 → 136,347 |
| Nested full | 1.244 → 1.161 | 7/8 | 71,514 → 71,949 |
| Parameterized index | 0.776 → 0.755 | 7/8 | 95,226 → 95,546 |
| Lateral index | 0.823 → 0.806 | 6/8 | 145,208 → 144,891 |

The two residual medians were within 1% of baseline. Fresh C comparisons
in `gzpairs.log` and `gzremaining.log` covered the nine comparable joins
above plus mixed scan, wide left and int8 rows. The driver rejected nested
full after cross join because C cannot execute this inequality FULL JOIN.
Nested full remains a Lisp diagnostic. The remaining cases ran separately.
All 12 CPU medians and 35/36 CPU pairs met 3×. The parameterized index
miss measured 7.85 ms Lisp and 2.51 ms C (3.132×). Its median was 2.368×.
All 36 RSS growth pairs met 2×, peaking at 1.397×. Independent absolute
peaks were 172,244 KiB Lisp and 26,380 KiB C. Suite v1 scores are unchanged.

## P03 and P05 integer text batches

Like [printtup_prepare_info](../backend/access/common/printtup.c),
the [batch sender](backend/tcop/extended-query.lisp) can inspect
the target list once. After the immediate first row, all-integer
text results skip per-field type and format dispatch. Both encoders
share the integer writer and frame header. A short buffer drains
prior complete frames before generic retry. Binary and mixed formats
keep the generic encoder.

At `33c8e223389`, alternate the original and compiled functions in
one server per fixture. Each observation checks four repetitions of
the usual query batch, reversing the order of C and both Lisp arms
on alternate steps. CPU and elapsed changes are median paired deltas.

| Workload | CPU wins | CPU | Elapsed | CPU ≤3× | CPU ≤2× |
|---|---:|---:|---:|---:|---:|
| P05 bigint rows | 10/12 | −5.08% | +0.42% | 12 → 12 | 4 → 10 |
| P05 all nine joins including bigint rows | 53/108 | +0.30% | +0.98% | 107 → 105 | 68 → 72 |
| P03 bounded probes returning 10,000 rows | 16/24 | −6.77% | −3.14% | 24 → 24 | 23 → 22 |
| P03 all 15 bounded cases | 62/120 | −1.86% | +1.14% | 117 → 115 | 104 → 104 |

Bigint output moved from 2.033× to 1.923× C. The other eight
queries return a single aggregate row and never enter the batch
encoder. All nine CPU medians met 3×. The two additional misses were
the integer residual counts. For P03 use the million-row fixture
after sequential and equality scans, verifying ordered index plans.
An abbreviated setup stopped at the C bitmap scan for 0.01% LIMIT
100. With the full setup, all 15 bounded medians met 3×. The three
10,000-row results moved from 1.775× to 1.692× together. The other
96 pairs split 46 wins with CPU up 1.39%.

Separate builds compared three C/Lisp samples per case. Joins shared
a server pair per case. Window controls used three fresh server pairs.
All 15 CPU
medians met 3× on both builds, but individual passes fell from 45
to 39 at 3× and 27 to 25 at 2×. Text join and parameterized index
each missed once. Four 64 KiB window controls missed once each
(bigint LAG, smallint LEAD, frame and varchar). The six window
controls won 37/72 same-server CPU pairs (−1.45%), with bigint LAG
up 12.08%. The wider window matrix won 65/128 (−1.01%) and the
partition stacks 38/64 (−6.44%). Median allocation changed by less
than 0.01% in all three groups. Increasing the spill checks from
eight to 32 queries per timing split 36/72 CPU wins (−0.46%).
Bigint LAG split 6/12 (+1.67%). The varchar control went from
−3.15% to +9.84% despite using the generic encoder throughout.
Keep watching short and spill cases.

All 45 fresh RSS growth pairs met 2× on each build. Maximum peak /
growth in KiB was 164,380 / 4,852 → 164,848 / 5,028 Lisp and
26,688 / 11,988 → 26,364 / 11,652 C. An earlier build shared a
compiler cache with a reload test, timed out starting a join server
and missed 18/18 spill RSS comparisons. Isolate reloads from timing.

In the final wire check, all 2,048 rows matched C for default text,
explicit text, binary and mixed formats. The sender called the integer encoder 2,047
times in each text mode and never in the other two. Suite v1 is
unchanged. In `../pg-ha-artifacts/pg-row-layout.NFWUUO` use
`balanced-report.py`, `range-report.py`, `summary.py`, `paired.py`,
`holdouts.py`, `holdreport.py`, `longreport.py` and `final.py`.

## Integer text output for returned rows

The `int8_rows` profile in `../pg-ha-artifacts/pg-row-joins.7HGNKM`
attributed 19.7% of self samples to integer sizing and formatting.
Use the bit-length estimate and power-of-ten correction from PostgreSQL's
[decimalLength64](../backend/utils/adt/numutils.c) and emit pairs of digits
backwards. DataRow text fields and command counts share the encoder.

The local archive `../pg-ha-artifacts/pg-wire-decimal.yHRsej` includes the
previous functions and scripts. In `gtcompare.log`, switch both functions
in ABBA order four times per warmed server. Each timing averages eight
three-query batches for returned rows and the 2,048-row workload-memory
sort, or 24 batches for the aggregate control. The table gives medians.

| Workload | CPU ms before / after | Allocated bytes before / after |
|---|---:|---:|
| int8_rows | 5.628 / 4.953 | 367,023 / 369,585 |
| sort | 4.826 / 4.699 | 2,082,665 / 2,081,785 |
| int4_projection | 2.659 / 2.658 | 264,937 / 265,940 |

CPU fell 12% for returned int8 rows and 2.6% for the sort returning short
integers. Allocation stayed within 1% on each workload. The same nine
P05 cases as the wire batch check below ran separately against C.
The three int8_rows samples measured 2.175×, 2.062× and 2.877× CPU.
Across the nine cases 26/27 CPU pairs met 3×. One parameterized index
sample reached 3.103×. All 27 ready-relative RSS pairs met 2×, peaking at
1.419×. Absolute peaks reached 168.21 MiB for Lisp and 25.76 MiB for C.
These targeted checks leave the full Suite v1 report unchanged.

## Private index rescans in nested loops

Like ExecReScanIndexScan, the join resets its private streaming scan for
the next outer row. Release the previous probe's heap page, key and cursor
before publishing a memo result. The idle SQL iterator stays registered
until the join closes. Detached or buffered scans require full cleanup.
An explicit close still forces a fresh handle so stale callers cannot
affect the next probe.

The local archive `../pg-ha-artifacts/pg-rescan-lifetime.GNGIDm` includes
the previous factory, scripts, raw samples and summary. Compare the old
factory closing each probe with the new factory on one live server per
fixture. Use four ABBA rounds of 40 checked seven-query batches per timing.
The final version keeps idle state in the callbacks so live reload can
preserve the existing scan structure. Medians of the eight timings per
mode in `grcompare.log` follow.

| P05 case | CPU ms before / after | Allocated bytes before / after |
|---|---:|---:|
| parameterized_index | 5.613 / 5.261 | 898,562 / 628,715 |
| lateral_index | 5.955 / 5.567 | 1,240,582 / 972,088 |

Allocation fell 30% and 22% respectively. CPU medians fell 6.3% and 6.5%.
For each workload all eight reuse timings were faster than the fastest
control. A separate instrumented run recorded 2.19 ms and 2.42 ms of
GC CPU in the first batches.

The same nine cases as the wire batch check below ran against C
(`grpairs.log`). Parameterized index CPU ratios were 1.970×, 2.749×
and 2.356×. Lateral index ratios were 2.297×, 1.675× and 1.802×.
All 27 CPU pairs met 3× and all 27 ready-relative RSS pairs met 2×,
with a 1.430× maximum growth ratio. Absolute peaks reached 168.23 MiB
for Lisp and 26.13 MiB for C. This targeted comparison leaves the
frozen Suite v1 report unchanged.

## Hash join output for wire batches

For a direct projection of bare columns over a hash join, bind the source
slots once and reuse the projection vector until the next pull. The join
can also reuse its output when its residual predicate permits it. Only a
fresh unbounded wire batch without a row receiver can use this path.
Suspended portals, expression evaluation, origin capture, instrumentation
and sorting retain their ordinary ownership rules.

The local archive `../pg-ha-artifacts/pg-row-joins.7HGNKM` contains the
profile, paired scripts and logs. In one server per fixture, disable the
terminal helper or use it in ABBA order four times. Each timing averages
eight checked batches for `int8_rows` or 24 for each aggregate control.
The table gives medians of eight timings per mode.

| P05 case | CPU ms before / after | Allocated bytes before / after |
|---|---:|---:|
| int8_rows | 7.583 / 5.853 | 1,698,552 / 370,010 |
| int4_projection | 2.747 / 2.774 | 265,784 / 265,915 |
| wide_left | 19.444 / 19.361 | 20,647,018 / 20,645,634 |

CPU fell 23% and allocation fell 78% for returned rows. The aggregate
controls stayed within 1%. In separate paired checks against C,
`int8_rows` measured 2.239×, 2.327× and 2.310× CPU and 0.080× RSS growth.
The other eight cases were int4_projection, both integer residuals,
mixed_scan, wide_left, text_join, parameterized_index and lateral_index.
Across the nine cases 26/27 CPU pairs met 3×. The first parameterized
index batch reached 3.123×. All 27 ready-relative RSS pairs met 2×,
with a 1.431× maximum. Absolute peaks reached 168.33 MiB for Lisp and
26.14 MiB for C. These targeted checks leave Suite v1 unchanged.

## Cross-type hash keys

PostgreSQL's hashint8 deliberately agrees with hashint4 and hashint2 for
equal keys. The Lisp executor already hashes equal integers identically,
and TEXT and VARCHAR use the same string representation. Use these
families for planning and equality rechecks. Preserve the datum and
declared type on each side, including through spill and MERGE.

The local archive `../pg-ha-artifacts/pg-mixedkeys.ykybhV` contains an
admission A/B in `gkab.log` using the existing differential fixture on
CPU 6. Alternate same-type admission and shared families in ABBA order
four times. Each measurement averages eight FULL JOIN queries for a
single key or 60 with an additional ID equality. These are diagnostics
outside the frozen Suite v1 scoreboard.

| Key types | Single key CPU ms before / after | Bytes per query before / after | Two keys CPU ms before / after |
|---|---|---|---|
| Integer and bigint | 4.641 / 1.486 | 139,683 / 110,147 | 0.391 / 0.361 |
| Bigint and smallint | 4.674 / 1.504 | 142,107 / 110,249 | 0.384 / 0.380 |
| Varchar and text | 21.424 / 1.612 | 10,258,157 / 122,794 | 0.452 / 0.397 |

The single-key plans changed from nested loops to hash joins. Composite
plans now hash both equalities. In `gkc.log`, five paired batches of
20 queries per case gave single-key CPU medians of 2.34×, 2.21× and
2.00× C in table order. All 15 pairs met 3×. Composite medians were
2.50×, 2.66× and 2.88×, with 10/15 pairs meeting 3× and a maximum of
3.80×. Each type pair ran on fresh servers. Peak RSS growth stayed
below 0.22× C, with absolute peaks of 159,160 KiB Lisp and 18,544 KiB C.
Both planners estimated 324 rows for each composite full join. Single-key
estimates were 2.0–3.4% higher in Lisp.

In the nine unchanged P05 cases in
`gkpaired.log`, all CPU medians and 25/27 CPU pairs met 3×. Int4
projection reached 3.005× and parameterized index reached 3.004×.
All RSS growth pairs met 2×. Absolute peaks across these cases were
172,180 KiB Lisp and 26,376 KiB C.

## Computed join comparisons

The [hash join fixture](t/hash-join.py) has 7,200 equality candidates
on two 240-row inputs. C estimates 2,400 rows after one cross-input
inequality and 800 after two. Lisp previously estimated 7,200 for both
when the operands included arithmetic. Reordered nested loops left
those comparisons above the join and reported no final row estimate.

Use the [scalar join default](../backend/utils/adt/selfuncs.c) once
per supported comparison and charge its operators on candidate pairs
before applying the [outer row floor](../backend/optimizer/path/costsize.c).
The executor binds checked integer conjunctions and evaluates them on
the joined slots, preserving SQL UNKNOWN through the last comparison.
Ungrouped COUNT can reuse the output row on the next pull.

`../pg-ha-artifacts/pg-join-estimates.MwHQkg/slot.log` alternates the
planner and executor entry points from `003bb107de5` and this revision
in one process on CPU 9. Each of eight pairs per query times five
COUNTs per arm and checks each result against C. The range adds two
computed inequalities to the key equality. The unkeyed comparison uses
arithmetic on both sides. The smaller input retains only 60 unmatched
rows, with reversed input order for the range. The last column uses
three fresh C/Lisp pairs per query in `finalpairs.log`.

| Input and predicate | CPU change | Allocation change | Wall change | Median CPU vs C |
|---|---:|---:|---:|---:|
| 240 × 240, key and simple inequality | −1.19% | −3.89% | +1.83% | 1.99× |
| 240 × 240, keyed range | −65.01% | −80.29% | −58.50% | 2.49× |
| 240 × 240, unkeyed | −73.14% | −96.13% | −71.77% | 3.15× |
| 240 × 60, key and simple inequality | −25.15% | −87.55% | −22.99% | 8.76× |
| 60 × 240, keyed range | −71.59% | −86.78% | −67.39% | 11.67× |
| 240 × 60, unkeyed | −70.16% | −87.51% | −67.08% | 3.24× |

CPU and allocation fell in all 40 affected pairs. The first row is an
unchanged hash control. The supplemental comparison passed 7/18 CPU
pairs at 3× and 18/18 RSS growth pairs at 2×. Absolute peaks reached
160,856 KiB on Lisp and 18,604 KiB on C. For both keyed comparisons
with the 60-row input, C used a hash join and Lisp scanned all 14,400
pairs. The previous cutoff required more than 64 times the sum of input
rows before evaluating a hash plan.

The 15 unchanged P05.join controls in `controls.log` passed 45/45 CPU
pairs at 3×, 23/45 at 2× and 45/45 RSS growth pairs at 2×. Absolute
peaks were 165,284 KiB on Lisp and 28,060 KiB on C. This targeted
control run leaves the full Suite v1 score unchanged.

## Integer calls in join comparisons

The [computed comparison fixture](t/hash-join.py) now checks casts
and built-in calls against PostgreSQL. With `abs(l.id) < r.id` after
the equality, the hash join estimate fell from 7,200 to 2,400 rows.
For the inequality alone the nested loop previously returned all
57,600 pairs to a filter. It now estimates and emits 19,200 rows.
Window and join estimates share the scalar cost calculation. The
comparison must reference both inputs to use the join default.

Only exact, strict, immutable integer calls use the bound evaluator.
This also lets eligible COUNT queries reuse the resident range counter
after a full inner replay. Parameterized operands still require replay.

Archive `pg-joinquals.6Xecz9` compares `267a11c4177` with the change
on CPU 7. Each of four rounds used fresh servers, alternating build
order around C. Each batch repeated one COUNT eight times at 64 KiB.
Both inputs use the fixture's 240 rows and bucket frequencies with
keys 1, 2, NULL and one unmatched value (3 or 4). Hash cases include
`l.k = r.k`. The table shows median paired changes and CPU ratios.

| Join | Comparison | CPU change | Allocation change | Before CPU/C | After CPU/C |
|---|---|---:|---:|---:|---:|
| Hash | `abs(l.id) < r.id` | −67.9% | −86.2% | 6.96 | 2.23 |
| Hash | `gcd(l.id, 2) <= abs(r.id)` | −77.0% | −89.8% | 9.30 | 2.18 |
| Hash | `l.id::bigint + 2 < abs(r.id)` | −73.6% | −87.0% | 9.87 | 2.51 |
| Nested loop | `abs(l.id) < r.id` | −98.0% | −97.6% | 12.91 | 0.27 |
| Nested loop | `gcd(l.id, 2) <= abs(r.id)` | −98.6% | −98.4% | 16.13 | 0.23 |
| Nested loop | `l.id::bigint + 2 < abs(r.id)` | −98.3% | −97.7% | 16.40 | 0.29 |

CPU improved in all 24 comparisons. Pairs within 3× rose from 0 to
21. Plain `l.id < r.id` controls won 6/8 and moved from 8 to 7 passes.
All four misses occurred on the third hash run without recorded GC.
All 32 growth pairs passed 2×. Maximum absolute peak / growth in KiB
was 162,544 / 2,648 before, 160,480 / 544 after and 18,156 / 3,652 for C.

Separately, all 15 frozen P05.join control medians and 44/45 pairs
met 3× CPU. One int4 full join measured 3.013×. At 2×, CPU passed
23/45 and RSS growth passed 45/45. Absolute peaks reached 167,132 KiB
for Lisp and 28,056 KiB for C. The full Suite v1 score is unchanged.

## Negated join comparisons

The planner now follows [negate_clause](../backend/optimizer/prep/prepqual.c)
for join predicates. It looks up the negator by exact operand types,
swaps AND and OR under NOT and keeps operand order. A missing negator
leaves the whole qualification unchanged. The [join tests](t/hash-join.py)
check that `NOT (l.k <> r.k)` exposes a hash key for inner, left and full
joins with NULLs. A separate wire test rebound an integer parameter
five times each for keyed and unkeyed inner joins, including NULL,
and compared counts with C.

Archive `pg-negjoin.HlaZS9` uses the [same two inputs and timing protocol](#integer-calls-in-join-comparisons)
with baseline `dcdf02a832b`. The table shows medians of four paired
changes or ratios. Each predicate applies NOT to the following expression.

- A uses `l.id < r.id`.
- B uses `l.id < r.id OR l.k > r.k`.
- C uses `l.id < r.id AND r.id + 1 > l.id`.

| Join | Predicate | CPU change | Allocation change | Before CPU/C | After CPU/C |
|---|---|---:|---:|---:|---:|
| Hash | A | −57.7% | −82.4% | 4.37 | 1.88 |
| Hash | B | −65.8% | −82.6% | 5.43 | 1.85 |
| Hash | C | −61.2% | −81.4% | 5.14 | 2.00 |
| Nested loop | A | −96.8% | −97.0% | 6.99 | 0.22 |
| Nested loop | B | −78.1% | −96.9% | 10.48 | 2.28 |
| Nested loop | C | −74.1% | −96.7% | 8.55 | 2.23 |

CPU improved in 24/24 pairs. Passes rose from zero to 24 at 3× and
14 at 2×. All eight plain controls passed 3× in both builds. The
plain nested loop lost all four pairs with a median 7.23% increase.
An isolated check alternated 64-query batches on four pairs of warm
servers, reversing startup order. The change won 10/24 with a median
0.56% increase. Median CPU was 19.236 ms before and 19.235 ms after.
All 32 original growth pairs met 2×. Maximum absolute peak / growth
in KiB was 162,420 / 2,704 before, 160,408 / 544 after and 17,840 /
3,392 for C.

All six join nodes matched C's row estimates and actual row counts.
The 15 frozen P05.join controls passed 45/45 at 3× CPU, 20/45 at 2×
CPU and 45/45 at 2× RSS growth. Absolute peaks reached 167,304 KiB
for Lisp and 27,868 KiB for C. This subset leaves Suite v1 unchanged.

## Computed join filters

Against `1923718a582`, EXPLAIN prices computed `=` and `<>` filters on
candidate pairs. Only actual hash keys reduce the candidates. Following
[eqjoinsel_inner and neqjoinsel](../backend/utils/adt/selfuncs.c),
a computed input without statistics uses up to 200 distinct values.
A direct column from an unfiltered sequential scan on the other side
keeps its statistics, including the NULL fraction. For these inner joins,
`<>` complements equality.

On two analyzed 240-row inputs, `l.id + 1 <> r.id * 2` estimated 7,164
rows after the hash key and 57,312 on a nested loop. With a nullable
column in `l.k <> abs(r.id)` these became 7,173 and 57,384. All 18
computed `<>` estimates and incremental costs matched C, including casts,
reversed operands, AND and OR. Base costs still differed by 16 for hash
and 429 for nested loops. Three of four computed equality estimates
matched. For `l.k = r.k AND l.k = abs(r.id)`, C inferred a right-scan
filter and estimated 30 rows, Lisp estimated 27, and both returned
2,400. Actual counts agreed for all 24 cases including two plain controls.

The supplemental run in `pg-derivedqual.khoMlN` alternated build order
over four fresh server sets, timing eight COUNT queries per batch.
All 24 computed and eight plain CPU pairs passed 3× in both builds.
Computed pairs had a median CPU change of +0.71% and allocation change
of 0.00%. This is an estimate correction with no measured speedup.
All 32 candidate RSS growth pairs met 2×. Maximum absolute peak / growth
in KiB was 160,248 / 544 before, 160,412 / 548 after and 17,984 / 3,548
for C. Neither Lisp build recorded GC CPU in the timed batches.

The frozen P05.join subset passed 15/15 CPU medians and 44/45 CPU
pairs at 3×. The one miss was int4_full at 3.022× with a 2.702×
median. At 2×, 26/45 CPU and 45/45 RSS growth pairs passed. Maximum
absolute peak / growth in KiB was 166,400 / 7,032 for Lisp and
28,200 / 13,556 for C. The full Suite v1 score is unchanged.

## Computed integer hash keys

Archive `pg-exprkey.gpefJK` starts at `b29613839bc`. Use the same
240-row inputs and two equality expressions from
[computed join filters](#computed-join-filters). Without a second
bare key, projection visited 57,600 candidate pairs. In a separate
three-sample baseline the arithmetic and ABS projections cost
8.56× and 6.50× C CPU. Their COUNT queries already used sorted
integer bounds and cost 1.11× and 1.06×.

Following [ExecInitHashJoin](../backend/executor/nodeHashjoin.c),
bind one expression per input and recheck equality on collisions.
Keep the original row through spill and bind the local slot numbers
again when opening a cursor. EXPLAIN charges the expressions on input
rows. A direct column retains its statistics. Computed operands use
the default distinct estimate.

Only top-level inner joins over two sequential scans qualify. Keep
the single-comparison COUNT shortcut, bounded queries and queries
with WHERE, HAVING or residual ON terms on their existing paths.
An earlier restriction could guard arithmetic such as division by
zero. An empty build without preserved probe rows now finishes
without evaluating probe keys. As in C, unguarded keys can raise
arithmetic errors during hashing before matching rows are known.

### Projected and counted join measurements

Run `checkedbench.sh` on CPU 7. Alternate baseline/C/candidate and
candidate/C/baseline over four fresh sets. Check result multisets
and plans, then time eight queries per batch at 64 KiB. Each batch
also checks the result length. The compound queries add `l.k = r.k`.
The arithmetic comparison is `l.id + 1 = r.id * 2` and the ABS
comparison is `l.k = abs(r.id)`.

| Comparison | Output | Before / C | After / C | CPU change | Allocation change |
|---|---|---:|---:|---:|---:|
| Arithmetic | Rows | 8.31 | 2.34 | −72.21% | −94.70% |
| ABS | Rows | 6.63 | 2.40 | −64.07% | −93.30% |
| Arithmetic | Count | 1.14 | 1.09 | −2.77% | +0.05% |
| ABS | Count | 1.00 | 0.96 | −2.22% | +0.22% |
| Compound arithmetic | Rows | 3.90 | 1.85 | −52.49% | +0.06% |
| Compound ABS | Rows | 3.03 | 2.14 | −29.43% | +12.44% |
| Compound arithmetic | Count | 4.69 | 2.13 | −54.77% | +5.62% |
| Compound ABS | Count | 4.18 | 2.74 | −34.49% | +0.21% |

These are median paired ratios and changes. The six cases switching
to computed keys won 24/24 CPU comparisons. Including the two COUNT
controls, CPU passes rose from 10 to 32 of 32 at 3× and from 8 to 12
at 2×. All RSS growth pairs met 2×. Summed CPU fell from 581 to 232 ms,
elapsed time from 2,572 to 2,188 ms and allocation from 222.24 to
28.05 MB. Allocation rose in six cases, most visibly for compound ABS
projection. All eight single-key projection batches previously incurred
GC. The final build recorded no timed GC CPU. Maximum absolute peak /
growth in KiB was 162,480 / 2,692 before, 160,008 / 612 after and
17,880 / 3,564 for C.

The strict build, 2,578 unit tests and 1,178 legacy checks passed.
[Differential tests](t/hash-join.py) compare multisets, resident and
spilled results, guarded division, CTEs, UNION arms and DML with C.
The compound ABS estimate remains 27 versus 30 in C. Both return
2,400 rows. C derives a scan filter that Lisp does not yet infer.

### Join controls

The separate `controls.sh` run retained the eight plain and computed
inequality cases from the filter comparison. Both builds passed all
32 CPU pairs at 3× and all 32 RSS growth pairs at 2×. CPU passes at
2× fell from 16 to 15. Summed CPU rose 1.28% from 304.4 to 308.3 ms.
The nested disjunction lost all four CPU comparisons (+2.64% median).
Peak / growth reached 160,388 / 548 KiB before, 160,380 / 548 after
and 17,932 / 3,552 for C.

Before the guard and empty-build fixes, the first compiled build
passed 30/32 supplemental CPU pairs at 3× and all 32 RSS growth
pairs at 2×. The frozen P05.join subset passed 42/45 CPU pairs at
3×, 18/45 CPU pairs at 2× and 45/45 RSS growth pairs at 2×.
Absolute peak / growth reached 166,616 / 7,236 KiB for Lisp and
28,064 / 13,492 for C. Int4 projection missed once. Parameterized
index missed twice with a 5.30× median.

The same-core check in `paired.py` used that first compiled candidate.
It ran the original parameterized, lateral, int4 projection, residual,
scan and int8 row jobs in baseline, candidate, candidate, baseline
order. Parameterized index passed 6/6 in both builds, at 2.45× and
2.07× median. Across six jobs the baseline passed 36/36 CPU pairs
at 3× and the candidate 35/36, with one residual miss. CPU passes
at 2× rose from 15 to 16. All growth pairs passed 2×. Neither
measurement changes the Suite v1 qualification.

## Implied equality filters

Archive `pg-eqfilter.qYOuzA` compares against `f321df49630`. Follow
[generate_base_implied_equalities_no_const](../backend/optimizer/path/equivclass.c)
for two integer equalities sharing one bare key. For
`l.k = r.k AND l.k = abs(r.id)`, test `r.k = abs(r.id)` on reusable
right scan rows and hash only `k`. This avoids evaluating ABS again
for each candidate pair. Both engines estimate 30 joined rows and
return 2,400. The previous estimate was 27. The default 0.005
selectivity predicts one passing scan row where 40 pass. Correlated
expressions can still underestimate memory needs.

Keep the computed-key admission rules and original conjunct order.
A NULL first key skips the second expression. Choose the build side
before reducing row estimates so an empty build still suppresses
probe arithmetic. An earlier draft could swap inputs and divide by
zero on a previously untouched probe row. The regression uses 200
all-NULL build keys and 240 probe rows. The separate differential
fixture includes 2000000000 in place of 2 and passes 20 scan rows.

Run `campaign.sh` with the preceding comparison's eight equality
and eight inequality cases, four alternating fresh sets on CPU 7.
Each pair measures eight queries at 64 KiB. Check plans, result
multisets, counts and RSS bounds. The first compiled draft won
7/8 affected CPU comparisons but missed one inequality control
(3.83×). The corrected build also won 7/8. Changes below are
medians of paired differences relative to the baseline.

| Compound ABS | CPU / C before | CPU / C after | CPU change | Allocation change |
| --- | ---: | ---: | ---: | ---: |
| Projection | 2.44× | 2.17× | −10.07% | −22.98% |
| COUNT | 3.02× | 2.48× | −16.61% | −16.80% |

Equality CPU passes rose from 30 to 32/32 at 3× and 12 to 13 at
2×. Summed CPU fell from 229.47 to 222.21 ms. Inequality controls
held 32/32 at 3× and fell from 17 to 16 at 2×, with summed CPU
down from 309.64 to 301.19 ms. Neither build recorded GC CPU.
All 64 RSS growth pairs passed 2× in both builds. Maximum absolute
peak / growth in KiB across both sets was 160,384 / 608 before,
160,428 / 612 after and 18,000 / 3,564 for C.

The frozen P05.join subset passed 45/45 at 3× CPU, 20/45 at
2× CPU and 45/45 at 2× RSS growth. Peak / growth reached
166,500 / 7,196 KiB for Lisp and 28,192 / 13,428 for C.
This subset leaves the full Suite v1 qualification unchanged.
Strict compilation, 2,579 unit tests, 1,178 legacy checks,
planner statistics, differential joins across ten key types
and seven additional comparisons at both memory budgets passed.

## Counting joins after implied equality filters

Archive `pg-hash-estimate.lh6psN/fixed` compares with `15a8f34e068`. For
integer COUNT joins, feed the accepted keys from the implied equality
filter into the existing frequency table. Consume each borrowed row
before advancing the scan. Count accepted NULL rows for EXPLAIN and
omit their keys. Open the probe only after finding a nonempty build.

The first draft let a reordered input pad its row to the full join
width. A mixed-width key test caught COUNT returning zero instead of
16,384. Both hash paths now clear the nested-loop placement flag on
private relation descriptors. Regression cases cover signed minima,
a key above 32 bits and a nullable text prefix. The parent archive
holds that rejected draft and the diagnostic traces.

The ABS estimate remains one row for 40. PostgreSQL can increase
batches at runtime (see `ExecHashIncreaseNumBatches` in
[nodeHash.c](../backend/executor/nodeHash.c)). Our resident counter
requires a physical upper bound from heap pages. Keep the ordinary
path for planned spills and inputs beyond that bound. With 64 KiB
and 1,800 integer rows per side the build filter passed 300 rows,
returned 135,000 matches and avoided 34,792 bytes each of writes
and reads. At 2,400 rows the join still used two batches. Scaling
the fixture from 240 to 4,800 rows in both orientations matched C
in 30/30 checks across smallint, integer and bigint including keys
above 32 bits. The reversed orientation plans a spill even at 240
rows. The differential test checks that path and resident execution
at 4 MiB, including an empty build suppressing division by zero.

Repeat the preceding eight equality cases on CPU 7 and eight
inequality controls on CPU 16. Each uses four fresh alternating
comparisons of eight executions at 64 KiB. Compound ABS COUNT won
4/4 with median paired CPU down 43.84% (2.24× to 1.30× C) and
allocation down 0.95%. All 16 CPU medians passed 3×. No GC CPU
was recorded. Maximum absolute peak / growth in KiB was
160,824 / 608 before, 160,780 / 608 after and 17,948 / 3,564 for C.
All 64 candidate RSS growth pairs passed 2×.

| Supplemental CPU | Total ms before → after | Pairs ≤3× | Pairs ≤2× |
| --- | ---: | ---: | ---: |
| Equality | 259.67 → 244.12 | 30 → 32 | 18 → 20 |
| Inequality | 352.32 → 363.89 | 31 → 31 | 19 → 19 |

Inequality controls cost 3.28% more total CPU. The missed 3× pair
moved from arithmetic inequality to ABS inequality in sample three.
Neither query uses the new reader. Across the 24 computed inequality
comparisons the candidate won only eight. On the existing
P02 join, separate builds moved between −0.30% and +4.37% CPU
across the four instrumentation modes. Timing lost all ten pairs.
Switching readers on one server for 192 executions per sample won
22/40 including five timing pairs. Median changes ranged from
−2.07% to −0.32% CPU and −0.33% to +0.52% allocation.

The frozen P05.join subset passed 45/45 at 3× CPU, 40/45 at 2×
CPU and 45/45 at 2× RSS growth. Peak / growth reached 166,316 /
3,676 KiB for Lisp and 27,804 / 13,284 for C. This leaves the full
Suite v1 scoreboard unchanged. Strict compilation, 2,648 unit tests,
1,178 legacy checks, planner statistics, differential joins across
ten key types, physical replay and shutdown passed.

## Choosing hash joins for small inputs

The [planner](backend/executor/exec_plan.lisp) can now choose a resident
hash build below the usual size cutoff when the ON clause has a residual
filter. Following [costsize.c](../backend/optimizer/path/costsize.c),
compare work on the inputs with work on candidate pairs. Use the same
CPU charges as EXPLAIN. Require statistics for each equality key and
count only pairs that hashing can eliminate. A local LIMIT, a predicted
spill or a single shared value covering both inputs keeps the small
nested loop. A parent query's LIMIT may still be invisible here.

On CPU 9, `../pg-ha-artifacts/pg-join-choice.E5co8N/ab.log` alternates
the selector from `bfbecf18217` and the new selector on the same six
[comparison queries](#computed-join-comparisons). Each arm runs five
checked counts. The two small keyed cases switched to hash joins.
`matching.log` repeats both after changing the 60-row input to a shared
key, yielding 1,200 and 400 matches. All 32 affected pairs improved
both CPU and allocation.

| Predicate | Key overlap | Median CPU change | Allocation change | Wall change |
|---|---|---:|---:|---:|
| Single inequality | None | −75.09% | −32.09% | −62.77% |
| Range | None | −77.30% | −29.04% | −65.38% |
| Single inequality | Partial | −60.48% | −33.79% | −48.90% |
| Range | Partial | −59.78% | −26.76% | −47.53% |

Across three fresh server pairs the two small keyed CPU medians fell
from 13.05× and 12.79× to 2.50× and 2.69× C. The six cases improved
from 7/18 to 14/18 CPU passes at 3×. One keyed pair and three unkeyed
pairs missed. No timed Lisp batch in these fresh comparisons recorded
GC. Two arms of the separate A/B run recorded GC. The cold baseline passed
12/18 RSS comparisons at 2× and peaked at 374,448 KiB Lisp and 18,280
KiB C. The warm comparison passed 18/18 at 2× and peaked at 160,580
KiB and 18,464 KiB. Cache state prevents attributing the peak change
to the planner.

All 15 fixed P05.join controls passed 45/45 CPU pairs at 3× and 24/45
at 2×. RSS growth passed 45/45 at 2×. Absolute peaks reached 165,300
KiB Lisp and 28,252 KiB C. These diagnostics leave Suite v1 unchanged.

## Counting integer ranges in nested loops

For an eligible inner join feeding COUNT(*), the [iterator](backend/executor/exec_nestloop.lisp)
checks the first outer row against every inner row in the usual
[nested-loop order](../backend/executor/nodeNestloop.c). For a single
integer inequality with independent operands, later outer rows can
count matches by binary search over sorted, non-NULL inner values.
The signed 64-bit vector must fit beside the resident replay in work_mem.
Spills and instrumented plans keep evaluating pairs individually.

`../pg-ha-artifacts/pg-range-count.qIIm7C/ab.log` alternates the
iterator from `1be72281746` with this version on CPU 9. Each arm checks
five counts against C. Both unkeyed cases improved in all eight CPU
pairs each. The four keyed controls ranged from −5.62% to +3.67%
median CPU change. The last two columns use three fresh server pairs
per case from `baseline.log` and `finalpairs.log`.

| Input rows | Median CPU change | Allocation change | Wall change | Before vs C | After vs C |
|---|---:|---:|---:|---:|---:|
| 240 × 240 | −92.22% | +0.52% | −88.71% | 3.10× | 0.23× |
| 240 × 60 | −77.34% | +7.30% | −69.45% | 3.09× | 0.85× |

Across all six cases CPU passed 12/18 before and 18/18 after at 3×.
RSS growth passed 12/18 cold and 18/18 warm at 2×. Absolute peaks
were 374,360/18,548 KiB Lisp/C cold and 160,820/18,608 KiB warm.
Cache state confounds the RSS comparison. The 15 fixed P05.join
controls passed 45/45 at 3× CPU, 26/45 at 2× CPU and 45/45 at 2×
RSS growth. Their absolute peaks were 167,284/28,252 KiB Lisp/C.
These supplemental measurements leave Suite v1 unchanged.

## Binding integer column pairs

Like ExecInitExprRec in execExpr.c, bind the operand slots once. A binary
operator over two columns reads both directly. Computed operands still
use child evaluators. Both paths use the same SQL arithmetic and width
checks. A separate attempt to bypass the aggregate mapping iterator did
not produce repeatable gains and was dropped.

The local archive `../pg-ha-artifacts/pg-cross.4Pe6cf` contains the
parent evaluator from `7ea5d7b5e42` in `old.lisp`. In `gjfinal.log`,
alternate parent and candidate on CPU 6 in ABBA order four times per
fixture with 64 KiB work_mem. Each observation averages six batches for
nested loops or twelve for hash joins.

| Case | CPU ms per batch before / after | Change | Allocated bytes before / after |
|---|---|---:|---|
| Nested cross | 22.497 / 20.270 | −9.9% | 420,171 / 420,000 |
| Nested full | 6.612 / 6.263 | −5.3% | 332,701 / 332,771 |
| Text join | 3.352 / 3.395 | +1.3% | 491,525 / 489,846 |
| Wide left | 19.444 / 19.066 | −1.9% | 20,649,533 / 20,651,428 |

An earlier A/B measured −6.7% and −6.1% for the nested loops. The two
controls changed direction between runs. In separate comparisons with C
(`gjpaired.log`), nested cross measured 2.67× median and 2.80× maximum
CPU, 0.062× RSS growth and absolute peaks of 158,660 KiB Lisp and
17,672 KiB C. Across the nine selected P05 cases, all CPU medians and
26/27 CPU pairs met 3×. The first parameterized index sample reached
3.26×. All RSS growth pairs met 2×, with absolute peaks across these
cases of 172,564 KiB Lisp and 26,764 KiB C. Suite v1 remains unchanged.

## Nested loop input and unmatched output slots

Scalar consumers can reuse the outer scan slot across index probes and
the join output slot across matches and NULL-extended rows. Each inner
scan still closes before its outer row changes.

On CPU 6 with 64 KiB work_mem, alternate parent `1ebb0a2162f` and candidate
in the same server in ABBA order four times. Each observation averages
40 batches of seven queries for indexed joins, or six batches of five
for the controls. The local archive `../pg-ha-artifacts/pg-rescan.0Vu7CR`
contains the paired medians' inputs in `gifinal.log` and separate C
comparisons in `gipaired.log`. These targeted checks leave Suite v1 unchanged.

| Case | CPU ms per batch before / after | Allocated bytes before / after | CPU vs C median / max | Max RSS growth vs C | Peak KiB Lisp / C |
|---|---|---|---|---|---|
| Parameterized index | 5.674 / 5.701 | 1,162,005 / 897,926 | 2.45 / 2.87 | 0.24 | 159,988 / 19,820 |
| Lateral index | 6.028 / 5.986 | 1,475,345 / 1,239,384 | 1.84 / 2.49 | 0.24 | 159,896 / 19,964 |
| Nested cross | 21.475 / 21.606 | 419,937 / 420,117 | 3.17 / 3.20 | 0.06 | 158,976 / 17,496 |
| Nested full | 6.759 / 6.772 | 332,537 / 332,628 | — | — | — |

Allocation fell 23% and 16% on indexed joins. All four A/B CPU changes
were under 1%. The cross join exceeded 3× in all three C comparisons.
C rejects the full inequality join. Separate instrumented runs still
showed 2.35 and 2.24 ms of GC CPU around the first indexed batches and
none around the next nine per case.

## Binding hash join equality keys

Resolve the two column positions and type of a single equality once at
iterator creation. Like ExecScanHashBucket, recheck equality before
applying the residual condition. Composite keys use the same per-value
comparator. Inline the cursor advance and candidate check in the probe
loop. The same test applies to resident rows and replayed partitions.

On CPU 6 with 64 KiB work_mem, alternate the parent (`e38089a3985`) and
candidate iterators in ABBA order four times per case. Each observation
averages 100 batches of three queries, or 20 batches for wide left and
int8 rows. The local archive `../pg-ha-artifacts/pg-hashchain.3WI5oR`
contains `ghfinal.log` (off and original respectively). Measure C ratios
separately using the frozen commands.

| Case | CPU ms per batch before / after | CPU change | CPU vs C median / max |
|---|---|---:|---|
| int4 projection | 2.892 / 2.632 | −9.0% | 2.53 / 2.80 |
| int4 residual | 2.672 / 2.470 | −7.5% | 2.07 / 2.40 |
| text join | 3.585 / 3.250 | −9.3% | 2.19 / 2.37 |
| wide left | 18.971 / 19.254 | +1.5% | 1.29 / 1.48 |
| int4 right | 3.108 / 2.866 | −7.8% | 2.58 / 2.59 |
| int4 full | 3.229 / 2.951 | −8.6% | 2.16 / 2.45 |
| int8 rows | 7.082 / 6.792 | −4.1% | 2.74 / 2.79 |
| int8 residual | 2.860 / 2.593 | −9.3% | 2.18 / 2.36 |

The six largest gains held in all eight adjacent comparisons per case.
Wide left was faster four times and slower four times. Its median paired
change was −0.3%, while the table compares the two separate medians.
Median allocated bytes per batch changed by less than 0.2% throughout.

The targeted check ran all 24 paired P05 phases in two groups
(`ghpairs.log` and `ghrest.log`). The frozen validator counted 23/24
CPU phases and 71/72 observations within 3×, with 13/24 and 44/72
within 2×. All growth pairs passed 2×. Peak RSS reached 239,136 KiB
Lisp and 111,724 KiB C. All nine million-row spill cases passed both
2× limits. The only 3× miss was the separate parameterized nested loop
on its first batch, at 9.15 ms Lisp / 2.72 ms C (3.36×). Its three-pair
median was 2.31×. These checks leave the full Suite v1 report unchanged.

## Binding length arguments in scalar aggregate lists

The P05 text join profile at `d55a9d9cffd` put 8.2% of self samples
in GETF and 6.2% in EVAL-EXPR. Plain ungrouped aggregates now bind
native column length readers once, as single SUM already did. TOAST
slices, origin tracking and statement statistics retain general evaluation.

On CPU 6 at 64 KiB work_mem, alternate A, B, C, C, B, A four times.
A uses the parent evaluator, B adds length binding and C also bypasses
the mapping iterator. Each sample averages 50 batches of three queries.
The local archive `../pg-ha-artifacts/pg-hashcpu.iq0Q3l` contains the
profile and `ggabc.log` (off, bound and original respectively).

| Case | A CPU ms | B CPU ms | C CPU ms | A / B bytes per batch |
|---|---:|---:|---:|---:|
| text join | 4.412 | 3.606 | 3.600 | 481,853 / 482,180 |
| int4 projection | 2.989 | 2.969 | 2.995 | 262,443 / 262,096 |
| int4 right | 3.177 | 3.147 | 3.196 | 277,859 / 277,873 |
| int4 full | 3.262 | 3.233 | 3.223 | 278,056 / 278,092 |

Keep B. Text join median CPU fell 18.3% with essentially flat allocation.
The extra iterator change added no consistent benefit. In a separate
paired check the text join reached 2.25× median and 2.57× worst C CPU,
with 256 / 4,300 KiB growth and 158,604 / 18,960 KiB peak RSS (Lisp / C).

Across the same eight cases below, 22/24 targeted pairs passed 3× CPU
and 21/24 passed 3× growth. Projection and full join missed CPU once
each. The first server recompiled after copying source files and recorded
318,980 KiB peak and 28,736 KiB growth for all three projection pairs.
A separate warm projection check reached 158,900 KiB peak and 244 KiB
growth (0.07× C), with worst CPU 2.94×. Both runs are archived separately
from the frozen Suite v1 report.

## Reusing sequential scan rows in hash joins

On December 18, 2026, the join began borrowing one vector per physical
heap scan. Build tables copy retained rows as in C's ExecHashTableInsert.
Spill writers serialize each row before the next pull. The probe consumes
its bucket before advancing. Origin and TOAST slice contexts keep owned
rows, and the scan never overwrites a retained datum.

The local archive `../pg-ha-artifacts/pg-hashinput.J4qgvp` contains
`gffinal.sh` and `gfpairs.sh`. On CPU 6 with 64 KiB work_mem, alternate
ordinary and reusable inputs in ABBA order four times per case. Each
sample averages 100 batches of three queries, or 20 batches for wide left
and int8 rows. Measure C ratios separately with the frozen join commands.

| Case | CPU ms per batch before / after | Bytes per batch before / after | CPU vs C median / max | Max growth vs C |
|---|---|---|---|---|
| int4 projection | 2.890 / 2.876 | 471,956 / 261,211 | 2.63 / 3.11 | 0.07 |
| int4 residual | 2.712 / 2.665 | 470,631 / 259,679 | 2.26 / 2.29 | 0.07 |
| text join | 4.379 / 4.370 | 691,558 / 480,765 | 2.68 / 3.27 | 0.06 |
| wide left | 19.090 / 19.209 | 20,753,453 / 20,645,646 | 1.32 / 1.52 | 1.46 |
| int4 right | 3.179 / 3.173 | 487,096 / 276,227 | 2.50 / 2.95 | 0.07 |
| int4 full | 3.244 / 3.207 | 487,192 / 276,649 | 2.51 / 2.81 | 0.07 |
| int8 rows | 7.162 / 7.164 | 1,899,806 / 1,688,987 | 2.77 / 2.87 | 0.08 |
| int8 residual | 2.867 / 2.858 | 578,799 / 368,003 | 2.35 / 2.49 | 0.07 |

Allocation fell 30–45% on six cases. Median CPU differences stayed
within 2%. An earlier short trial showed a 5% int4 residual slowdown
that did not repeat. Among these 24 targeted pairs, 22 passed 3× CPU
and all passed 2× RSS growth. Peak RSS reached 172,348 KiB Lisp and
24,008 KiB C. Projection and text join still exceeded 3× on the third
pair, as in the combined qualification. Suite v1 scores are unchanged.

## Binding scalar aggregate arguments

In a 120-query cross join profile, GETF accounted for 23% of resident
samples and 19% with spill. Following the argument preparation in C's
[ExecBuildAggTrans](../backend/executor/execExpr.c), bind the inputs of
ungrouped COUNT, SUM, MIN, MAX and AVG once per iterator. Reuse checked
integer callbacks. Evaluate the remaining arguments in descriptor order
and fill the scratch row before stepping transitions. The ordinary path
handles FILTER, sorting, origin capture, TOAST context and statistics.

Four fresh-server rounds ran baseline, change, change, baseline on CPU 6,
reversing case and engine order each round. The two changed snapshots had
identical backend sources. Each server ran EXPLAIN, checked warmup, three
checked timing samples and one separate allocation sample. Each sample
ran five queries for nested loops, seven for the parameterized index and
three for hash joins. Use 64 kB work memory except for the 4 MB resident
case. The int8 and nullable smallint cross joins add COUNT(column), MAX
and MIN to the count and sum. The inequality LEFT JOIN uses the 121-row
inputs of the FULL JOIN fixture because C rejects that FULL JOIN with
SQLSTATE 0A000. Both engines used nested loops for cross and inequality
joins, and hash joins for wide and text inputs. On the indexed fixture,
C used a hash right join and Lisp used an indexed nested loop.

Times are medians in ms per query. Allocation is decimal MB per query
and GC is ms per query for the changed build. RSS entries are independent
maxima of ready, peak and growth in MiB across changed runs and their C
references.

| Case | CPU C | CPU Lisp before → after | After / C | Wall C / Lisp | Alloc / GC | C RSS | Lisp RSS |
| --- | ---: | ---: | ---: | --- | --- | --- | --- |
| int4 cross | 1.52 | 16.50 → 11.45 | 7.55 | 1.71 / 11.81 | 7.09 / 0.53 | 14.18 / 17.26 / 3.20 | 153.99 / 154.93 / 0.93 |
| resident | 1.50 | 14.42 → 9.96 | 6.64 | 1.70 / 10.26 | 4.72 / 0 | 14.19 / 17.21 / 3.08 | 153.99 / 155.20 / 1.37 |
| int8 | 2.06 | 26.81 → 18.07 | 8.77 | 2.32 / 18.47 | 7.09 / 0.51 | 14.12 / 17.50 / 3.43 | 153.93 / 155.32 / 1.39 |
| nullable int2 | 2.07 | 25.36 → 16.74 | 8.10 | 2.25 / 17.13 | 7.10 / 0.55 | 14.13 / 17.25 / 3.13 | 153.93 / 155.06 / 1.13 |
| inequality left | 0.51 | 5.22 → 4.47 | 8.75 | 0.67 / 4.81 | 1.49 / 0 | 14.18 / 17.18 / 3.12 | 153.73 / 154.00 / 0.29 |
| wide left | 5.07 | 31.74 → 32.13 | 6.34 | 5.30 / 32.66 | 17.33 / 1.22 | 14.13 / 23.73 / 9.74 | 153.89 / 168.67 / 14.91 |
| text join | 0.49 | 3.29 → 3.17 | 6.53 | 0.66 / 3.46 | 1.17 / 0 | 14.13 / 18.53 / 4.40 | 153.80 / 154.20 / 0.41 |
| indexed | 0.37 | 2.32 → 2.32 | 6.33 | 0.56 / 2.60 | 1.10 / 0 | 14.19 / 19.56 / 5.37 | 153.66 / 155.29 / 1.63 |

Neither build met the CPU goal on any of the 48 pairs. All 48 in each
build met 2× growth. The wide left join used 1.2% more CPU. Its 17.33 MB
allocation and 1.13 MB of process writes per query barely moved. The
int4 cross join wrote 5,621 bytes per query versus 101 resident, including
wire traffic. These counts include writes outside the spool.

All 31 differential checks matched, including parameter rebinding, NULLs,
error order and a rejected overflowing argument in a two-row FILTER case.
Two earlier probes exposed existing differences on the unchanged build.
C reports 22003 even during EXPLAIN for the single constant row
`SELECT count(*),sum(x+1) FILTER(WHERE x<10) FROM (SELECT 2147483647 AS x) d`.
Lisp evaluates the filter at runtime and returns one and NULL. SQL
`PREPARE ag(int) AS SELECT count(*),sum(x+$1),avg(y*$1)::text FROM nums`
returned 42601 on Lisp. The protocol Parse and Bind version matched C.

A 360-query follow-up found GETF at 12.8% resident and 13.7% spilling.
Join qualification appeared in 24.8% and 22.1% of samples respectively,
including callees. Copying replay values appeared in 17.2% resident and
decoding spilled values in 27.8% with spill. The next comparison should
isolate borrowing immutable replay values and binding join metadata once.

Strict compilation, 967 selected test heads, 1,177 legacy checks,
60 malformed SQL comparisons, the 6,206-row crash replay, the 31
aggregate comparisons and 12 integration suites took 402.4 s combined.
The 23 jobs took 981.8 s combined including the three failed probes
described above. The archive at `pg-ha-artifacts/pg-quota.XzQ4hd`
contains the scripts, raw plans, logs and summary tables.

## Nested-loop qualification and replay ownership

PostgreSQL's `nodeNestloop.c` pulls the next inner slot and
`nodeMaterial.c` can read tuplestore slots without copying them.
The Lisp executor binds the join layout and condition once. A matched
candidate can borrow an in-memory scalar row while constructing a fresh
output vector. Mutable values still need copies. Outer unmatched rows
keep the ordinary reader. A replay item with presence and no captured
origins stores just the row and presence. Hash spill keeps its own layout.

The live control REPL trials separated the effects. Binding and borrowing
reduced resident int4 cross join CPU from 10.18 to 6.06 ms and saved
3.07 MB per query. At 64 kB, CPU fell from 11.68 to 9.74 ms with little
allocation change. Testing the smaller replay layout separately reduced
64 kB CPU from 10.01 to 6.61 ms and saved 5.44 MB. The resident
five-aggregate case cost 3.7% more CPU in that isolated trial.

Each of the first eight cases has six paired samples per revision,
reversing engine and workload order. The last five are independent
holdouts with three pairs each. CPU and elapsed times are medians in
ms/query. Ratios divide candidate medians. RSS columns show independent
maximum ready, absolute peak and growth in MiB. Separate instrumented
samples report Lisp allocation in decimal MB/query and GC ms/query.

| Case | C CPU | Lisp CPU before → after | × C | Elapsed C / Lisp | C RSS | Lisp RSS | Allocated before → after | GC |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| parameterized index | 0.368 | 2.41 → 2.128 | 5.78 | 0.562 / 2.346 | 14.07 / 19.37 / 5.43 | 153.93 / 155.73 / 1.81 | 1.11 → 1.11 | 0.0 |
| text join | 0.494 | 3.069 → 3.001 | 6.07 | 0.659 / 3.322 | 14.13 / 18.4 / 4.34 | 153.76 / 154.15 / 0.39 | 1.17 → 1.17 | 0.0 |
| wide left | 5.056 | 32.553 → 32.45 | 6.42 | 5.336 / 32.789 | 14.13 / 23.59 / 9.45 | 153.81 / 168.83 / 15.02 | 17.33 → 17.33 | 1.28 |
| left | 0.483 | 4.392 → 1.905 | 3.94 | 0.669 / 2.145 | 14.13 / 17.25 / 3.12 | 153.65 / 153.93 / 0.28 | 1.49 → 0.55 | 0.0 |
| nullable | 2.072 | 17.434 → 11.733 | 5.66 | 2.285 / 12.135 | 14.13 / 17.39 / 3.26 | 154.06 / 154.34 / 0.29 | 7.10 → 1.65 | 0.0 |
| int8 | 2.055 | 19.105 → 12.948 | 6.30 | 2.268 / 13.317 | 14.2 / 17.5 / 3.3 | 153.68 / 154.02 / 0.36 | 7.10 → 1.65 | 0.0 |
| memory | 1.501 | 10.162 → 6.618 | 4.41 | 1.688 / 6.928 | 14.06 / 17.08 / 3.08 | 153.72 / 154.08 / 0.36 | 4.72 → 1.64 | 0.0 |
| nested cross | 1.516 | 11.929 → 6.847 | 4.52 | 1.737 / 7.144 | 14.19 / 17.08 / 3.0 | 154.1 / 154.39 / 0.3 | 7.09 → 1.64 | 0.0 |
| window | 0.535 | 3.533 → 3.522 | 6.58 | 0.729 / 3.789 | 14.18 / 17.39 / 3.21 | 153.55 / 153.91 / 0.36 | 2.58 → 2.33 | 0.0 |
| lateral index | 0.456 | 3.091 → 3.033 | 6.65 | 0.619 / 3.281 | 13.99 / 19.52 / 5.53 | 153.76 / 155.61 / 1.84 | 2.03 → 2.02 | 0.494 |
| unicode last | 2.208 | 10.556 → 4.383 | 1.99 | 2.518 / 4.653 | 13.93 / 18.28 / 4.35 | 153.57 / 163.38 / 9.81 | 8.39 → 3.82 | 0.0 |
| unicode first | 2.287 | 4.614 → 4.599 | 2.01 | 2.548 / 4.887 | 13.99 / 18.15 / 4.16 | 153.67 / 163.71 / 10.04 | 4.03 → 3.87 | 0.0 |
| spill | 5.106 | 38.561 → 31.001 | 6.07 | 5.379 / 31.397 | 13.86 / 17.34 / 3.48 | 153.96 / 155.27 / 1.31 | 22.74 → 17.73 | 0.873 |

The reordered nested loop now keeps the 240 × 200 int4 fixture in
memory at 64 kB. Process writes fell from 5,621 to 101 bytes/query,
matching the 4 MB run. The 440 × 355 int8 holdout still spilled
(10,222 → 8,462 bytes written) and CPU fell 20%. Both Unicode
orders passed 3× CPU. The wide hash left join, LATERAL and window
controls saw little CPU change. Window allocation fell 10%.

Of 63 pairs, 63 met 3× RSS growth, 61 met 2× and the worst was 2.41×.
Six met 3× CPU and one met 2×. All six CPU passes were Unicode cases.
The resident cross join profiles at 4 MB and 64 kB had 605 and 620
samples. Aggregate transitions accounted for 22.1% and 23.9% inclusive,
and nested-loop iteration for 33.1% and 34.5%. Investigate per-row
transition dispatch and row construction while preserving interrupt
checks, row ownership and SQL overflow behavior.

Three earlier verification attempts exposed a stale reordered join
helper call, a missing guard for atomic predicates, and a legacy
assertion counting evaluation of constant TRUE. The stop check now
counts pulls on both inputs. The mixed spill property checks presence
and mutates decoded Unicode text against an independent expected value.
The first integration attempt found a similar counter in the SQL
LIMIT suite. It now checks 20,201 constructed pairs, 20,100 top-N
offers and a maximum heap size of one.

Strict compilation, 969 selected test heads, 1,177 legacy checks,
60 malformed SQL comparisons against C, the 6,206-row crash replay
and 16 integration suites including physical replay and shutdown passed
in 408.8 s combined. All 20 jobs including failed attempts took 849.4 s
combined. The scripts, plans, raw logs and tables are archived in
`pg-ha-artifacts/pg-replay-join.pQJ2wl`.

## Binding scalar aggregate transitions

PostgreSQL prepares transition steps in `ExecBuildAggTrans` and runs
the expression in `nodeAgg.c:advance_aggregates`. The ungrouped Lisp
iterator now records the scalar transition kinds once, using the same
eligibility check as argument binding. SUM takes its result type from
its state. The general and bound loops share transition logic. Input
evaluation still finishes before any state advances, including when
row metadata requires the general evaluator. Ordered and filtered
inputs keep the general transition loop.

In alternating live REPL trials, binding both kinds and result types
saved 8–15% CPU for two aggregates and 20–21% for five. Keeping only
kinds saved 12–16% and 21–22% respectively. Fresh paired runs below
reverse workload and engine order across six samples per revision
for the first eight cases, with three pairs each for the last five
holdouts. CPU and elapsed times are median ms/query. Ratios divide
candidate medians. RSS is maximum ready / absolute peak / growth
in MiB, each measured independently. Separate instrumented samples
give Lisp allocation in MB/query and GC ms/query.

| Case | C CPU | Lisp CPU before → after | × C | Elapsed C / Lisp | C RSS | Lisp RSS | Allocated | GC |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| parameterized index | 0.348 | 2.384 → 2.129 | 6.12 | 0.508 / 2.412 | 14.13 / 19.43 / 5.3 | 153.8 / 155.67 / 1.87 | 1.11 | 0.0 |
| text join | 0.475 | 3.097 → 2.909 | 6.12 | 0.656 / 3.167 | 14.0 / 18.34 / 4.4 | 153.75 / 154.16 / 0.41 | 1.17 | 0.0 |
| wide left | 5.04 | 32.405 → 31.014 | 6.15 | 5.314 / 31.445 | 14.13 / 23.84 / 9.7 | 153.61 / 169.03 / 15.42 | 17.33 | 1.237 |
| left | 0.493 | 1.697 → 1.426 | 2.89 | 0.683 / 1.653 | 14.12 / 17.24 / 3.12 | 154.0 / 154.29 / 0.28 | 0.54 | 0.0 |
| nullable | 2.068 | 11.876 → 8.843 | 4.28 | 2.238 / 9.147 | 14.19 / 17.44 / 3.32 | 153.9 / 154.18 / 0.29 | 1.65 | 0.0 |
| int8 | 2.066 | 13.272 → 9.531 | 4.61 | 2.303 / 9.861 | 14.13 / 17.24 / 3.18 | 153.64 / 153.93 / 0.29 | 1.65 | 0.0 |
| memory | 1.522 | 6.501 → 5.079 | 3.34 | 1.71 / 5.385 | 14.19 / 17.14 / 2.95 | 153.91 / 154.19 / 0.3 | 1.64 | 0.0 |
| nested cross | 1.533 | 6.517 → 4.942 | 3.23 | 1.726 / 5.196 | 14.0 / 17.0 / 3.06 | 153.89 / 154.17 / 0.3 | 1.64 | 0.0 |
| window | 0.52 | 3.411 → 3.222 | 6.19 | 0.675 / 3.534 | 14.18 / 17.7 / 3.52 | 153.8 / 154.17 / 0.37 | 2.34 | 0.0 |
| lateral index | 0.501 | 3.034 → 3.066 | 6.12 | 0.808 / 3.347 | 13.87 / 19.39 / 5.53 | 153.56 / 155.32 / 1.76 | 2.03 | 0.425 |
| unicode last | 2.272 | 4.53 → 4.482 | 1.97 | 2.476 / 4.883 | 13.98 / 18.08 / 4.1 | 153.59 / 163.38 / 9.79 | 3.82 | 0.0 |
| unicode first | 2.234 | 4.644 → 4.653 | 2.08 | 2.495 / 4.923 | 14.0 / 18.03 / 4.04 | 153.65 / 163.72 / 10.07 | 3.88 | 0.0 |
| spill | 4.945 | 31.442 → 27.255 | 5.51 | 5.23 / 27.595 | 13.93 / 17.36 / 3.42 | 153.59 / 155.27 / 1.68 | 17.73 | 0.946 |

The int4, int8 and nullable int2 cross joins used 22–28% less CPU.
The larger int8 spill improved 13% with the same 8,462 bytes written
per query. The wide hash join still allocated 17.33 MB. LATERAL
and Unicode-first CPU rose 1.1% and 0.2%. All 63 pairs passed 3×
RSS growth, 61 passed 2× and the worst was 2.50×. Ten pairs met 3×
CPU, including four of six inequality joins. Only three met 2× CPU.
The worst CPU ratio was 7.78×.

The 4 MB and 64 kB int4 profiles had 470 and 460 samples. Scalar
transitions accounted for 12.1% and 11.1% inclusive, down from
22.1% and 23.9%. Interrupt checks alone accounted for 8.5% and
7.2%. Check where consecutive iterator pulls poll twice before
the same work. Preserve cancellation during rejected rows and spill
reads. The 4 MB nested loop still accounted for 43% inclusive.

Strict compilation, 969 selected test heads, 1,177 legacy checks,
60 malformed SQL comparisons, 40 aggregate comparisons with C, the
6,206-row crash replay and all 16 integration suites passed. The
selected tests passed again after extending randomized slot coverage
and float and interval cases. Verification took 471.3 s including
the repeat. All 14 jobs took 594.1 s combined. The 3.3 MiB archive
at `pg-ha-artifacts/pg-transition.keazLZ` contains scripts, plans,
snapshots of changes, logs and summary tables.

## Reusing nested-loop rows for scalar aggregates

PostgreSQL checks interrupts on entry to `ExecNestLoop` in
`nodeNestloop.c`. A resumed Lisp loop can forward its caller's poll to
the first inner pull. New outer rows, rejected pairs and unmatched right
rows still take the ordinary polling path. The cancellation test interrupts
a replay after the first rejection and before the next candidate.

A plain ungrouped scalar aggregate may borrow one joined vector until
the next pull. Each pair overwrites both inputs. Ordinary consumers
retain owned rows. The SQL test observed no reuse for LIMIT and verified
reuse for COUNT, SUM, MIN and MAX. The first attempt failed because the
planner moved the inequality into a Filter above a reordered inner join.
Passing the borrowing contract through a simple scalar filter kept both
instrumentation wrappers. The observed 3 × 3 join then reused the row
eight times. A shared checked evaluator handles integer comparisons
between columns in both nodes, with SQL NULL rejecting the candidate.

The 16 cases each have six paired samples per revision with reversed
workload and engine orders. Each cell reports median server CPU or
elapsed ms/query, ratios of CPU medians, or maximum ready, peak and
growth RSS in MiB. Allocation in MB/query and GC ms/query come from
separate instrumented samples. The last three cases compare 140 × 120
nullable keys with 9,609 matches. The text variant takes MIN and MAX
over 127-byte ASCII varchar values. An initial setup run inserted
unquoted digits, which lost their leading zeros. The corrected runs
quote the strings and verify the full output on both engines.

| Case | C CPU | Lisp CPU before → after | × C | Elapsed C / Lisp | C RSS | Lisp RSS | Allocated before → after | GC |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| parameterized index | 0.347 | 2.175 → 2.206 | 6.36 | 0.517 / 2.45 | 14.01 / 19.38 / 5.37 | 153.89 / 155.84 / 1.95 | 1.104 → 1.109 | 0.0 |
| text join | 0.513 | 2.888 → 2.846 | 5.55 | 0.749 / 3.101 | 14.12 / 18.4 / 4.46 | 153.62 / 154.02 / 0.4 | 1.174 → 1.179 | 0.0 |
| wide left | 5.08 | 32.362 → 31.816 | 6.26 | 5.312 / 32.351 | 14.19 / 23.83 / 9.7 | 153.92 / 169.1 / 15.18 | 17.329 → 17.329 | 1.255 |
| left | 0.489 | 1.418 → 1.342 | 2.74 | 0.664 / 1.527 | 14.18 / 17.18 / 3.0 | 153.68 / 153.89 / 0.2 | 0.544 → 0.083 | 0.0 |
| nullable | 2.086 | 8.592 → 8.889 | 4.26 | 2.28 / 9.314 | 13.93 / 17.19 / 3.26 | 153.75 / 153.95 / 0.21 | 1.651 → 0.117 | 0.0 |
| int8 | 2.083 | 9.454 → 9.548 | 4.58 | 2.284 / 9.827 | 14.13 / 17.37 / 3.3 | 153.89 / 154.09 / 0.2 | 1.651 → 0.117 | 0.0 |
| memory | 1.498 | 5.266 → 4.971 | 3.32 | 1.69 / 5.18 | 14.0 / 17.07 / 3.2 | 153.87 / 154.08 / 0.21 | 1.638 → 0.111 | 0.0 |
| nested cross | 1.492 | 4.964 → 4.977 | 3.34 | 1.668 / 5.252 | 14.12 / 17.14 / 3.02 | 153.89 / 154.09 / 0.21 | 1.641 → 0.111 | 0.0 |
| spill | 4.907 | 26.669 → 25.062 | 5.11 | 5.121 / 25.43 | 14.12 / 17.48 / 3.36 | 153.77 / 154.97 / 1.24 | 17.715 → 12.716 | 0.833 |
| unicode first | 2.215 | 4.551 → 4.873 | 2.20 | 2.406 / 5.217 | 14.19 / 18.48 / 4.29 | 153.65 / 163.54 / 9.89 | 3.875 → 3.875 | 0.0 |
| unicode last | 2.241 | 4.375 → 4.341 | 1.94 | 2.422 / 4.721 | 14.18 / 18.28 / 4.16 | 153.58 / 163.28 / 9.7 | 3.823 → 3.823 | 0.0 |
| lateral index | 0.446 | 3.089 → 3.076 | 6.89 | 0.63 / 3.334 | 14.19 / 19.59 / 5.4 | 153.87 / 155.77 / 1.9 | 2.031 → 2.027 | 0.391 |
| window | 0.542 | 3.26 → 3.257 | 6.00 | 0.72 / 3.527 | 14.19 / 17.59 / 3.39 | 153.83 / 155.54 / 1.71 | 2.324 → 2.337 | 0.0 |
| filter text | 0.835 | 6.312 → 4.099 | 4.91 | 1.018 / 4.37 | 14.12 / 18.11 / 3.98 | 153.83 / 154.83 / 1.0 | 3.933 → 3.126 | 0.0 |
| filter8 | 0.663 | 5.97 → 4.301 | 6.48 | 0.831 / 4.591 | 14.06 / 17.8 / 3.74 | 153.7 / 154.61 / 0.91 | 3.933 → 3.130 | 0.0 |
| filter4 | 0.663 | 6.045 → 4.308 | 6.50 | 0.847 / 4.583 | 14.19 / 18.09 / 4.02 | 153.63 / 154.64 / 1.0 | 3.933 → 3.138 | 0.0 |

All 96 RSS pairs met 3× and 92 met 2×. The worst was 2.40×. Only
18 CPU pairs met 3×, including all six inequality left joins and
both Unicode orders. Five met 2×. The worst was 9.82×. An intermediate
spill run saw C take 12–13 ms for two samples. Repeating in both
orders gave a final median of 4.91 ms on C and 25.06 ms on Lisp.

The cross joins allocated about 93% less. The 4 MB case used 5.6%
less CPU, while int8 and nullable int2 took 1.0% and 3.5% more.
Unicode-first CPU increased 7.1% and parameterized index CPU rose
1.4%. Row reuse alone left the filtered cases at 6.36–6.39 ms.
Binding their comparisons cut CPU 28–35% relative to the original
baseline. These cases still allocate over 3 MB each. Profile retained
varchar fields and replay decoding before extending the optimization.
The 4 MB and 64 kB profiles had 439 and 440 samples. Interrupt checks
fell to 5.7% and 4.8% of samples, while the join pair function
accounted for 20.0% and 18.6% inclusive.

The final strict compile, 971 selected tests, 1,177 legacy checks,
60 malformed SQL comparisons, 40 aggregate comparisons, 33 mixed join
comparisons, 6,206-row crash replay and 16 integration suites passed.
The suites include physical replay and shutdown. Final verification
took 407.8 s combined. The 47 jobs including the two failed attempts
above took 1,298.8 s combined. Find raw plans, scripts, logs, patches
and summaries in `pg-ha-artifacts/pg-loop-poll.vCcStS`.

## Borrowing replay values and sizing compact frames

Following the noncopying tuplestore read in `nodeMaterial.c`, the
nested loop can now read the replay store's own row directly for a
synchronous scalar consumer. The pair binder grants read-only access
only if it can also reuse the joined vector. A simple filter can pass
that vector to the aggregate. The vector expires on the next pull.
MIN and MAX retain individual values, which the producer detached
when filling the store. Disk replay decodes fresh values. Ordinary
join consumers still get private mutable values, including unmatched
right rows. The direct pair reader skips candidate and origin handling
only when both are absent.

The 140 × 120 filtered joins copied 16,940 strings per query even when
only the integer columns were selected. In alternating live trials,
borrowing reduced CPU 32–36% and saved about 2.95 MB/query. The
additional direct pair path reduced integer cross join CPU 9–12%
relative to the original build.

Five new left-join holdouts use 48 smallint outer keys and 90 bigint
inner keys with nullable text. The short variants use 16-byte ASCII
or variable-length Unicode. A separate IS NOT NULL filter tests the
ordinary path. Two more variants put six wide Unicode strings before
or after the short rows. In the first order a narrow incoming row
triggered spill after wide rows had accumulated. Selecting a 4 KiB
frame forced text escapes for the retained rows. Trying 16 KiB in
the REPL cut CPU from 10.85 to 4.35 ms. The final implementation uses
the existing memory estimate at append time to select the larger
capacity without rescanning the retained rows. Expansion is capped
at a quarter of the spool budget and the compact frame limit. The
regression checks the first frame tag and replays its contents.

Each of the 21 cases has six samples per revision with reversed engine
and workload order. CPU and elapsed times are median ms/query. Ratios
divide candidate medians. RSS shows independent maxima for ready,
absolute peak and growth in MiB. Allocation in decimal MB/query and
GC ms/query come from separate instrumented samples.

| Case | C CPU | Lisp CPU before → after | × C | Elapsed C / Lisp | C RSS | Lisp RSS | Allocated before → after | GC |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| parameterized index | 0.345 | 2.143 → 2.248 | 6.52 | 0.546 / 2.473 | 14.2 / 19.62 / 5.43 | 153.98 / 155.52 / 1.68 | 1.104 → 1.109 | 0.0 |
| text join | 0.475 | 3.045 → 2.859 | 6.01 | 0.683 / 3.107 | 14.18 / 18.41 / 4.28 | 153.97 / 154.38 / 0.41 | 1.174 → 1.168 | 0.0 |
| wide left | 5.123 | 32.856 → 30.686 | 5.99 | 5.433 / 31.143 | 13.98 / 23.73 / 9.8 | 153.98 / 168.85 / 14.88 | 17.329 → 17.329 | 1.343 |
| left | 0.474 | 1.381 → 1.203 | 2.54 | 0.652 / 1.416 | 14.07 / 17.07 / 3.0 | 153.97 / 154.18 / 0.2 | 0.083 → 0.084 | 0.0 |
| nullable | 2.085 | 8.871 → 8.488 | 4.07 | 2.294 / 8.728 | 14.18 / 17.2 / 3.2 | 153.75 / 153.96 / 0.21 | 0.117 → 0.117 | 0.0 |
| int8 | 2.073 | 9.476 → 9.164 | 4.42 | 2.267 / 9.451 | 14.19 / 17.37 / 3.24 | 153.66 / 153.87 / 0.2 | 0.117 → 0.117 | 0.0 |
| memory | 1.511 | 4.937 → 4.661 | 3.08 | 1.714 / 4.922 | 13.99 / 17.01 / 3.14 | 153.67 / 153.88 / 0.21 | 0.111 → 0.111 | 0.0 |
| nested cross | 1.504 | 4.972 → 4.649 | 3.09 | 1.707 / 4.885 | 14.19 / 17.15 / 3.02 | 153.67 / 153.88 / 0.21 | 0.111 → 0.111 | 0.0 |
| window | 0.548 | 3.316 → 3.333 | 6.08 | 0.73 / 3.584 | 14.12 / 17.64 / 3.52 | 153.99 / 154.36 / 0.37 | 2.324 → 2.325 | 0.0 |
| lateral index | 0.461 | 2.913 → 3.15 | 6.83 | 0.638 / 3.368 | 14.06 / 19.45 / 5.53 | 153.91 / 155.43 / 1.52 | 2.026 → 2.026 | 0.427 |
| unicode last | 2.223 | 4.514 → 4.692 | 2.11 | 2.43 / 5.097 | 14.07 / 18.48 / 4.41 | 153.65 / 163.43 / 9.78 | 3.823 → 3.819 | 0.0 |
| unicode first | 2.213 | 4.939 → 4.554 | 2.06 | 2.405 / 4.851 | 14.12 / 18.34 / 4.22 | 153.93 / 164.09 / 10.18 | 3.875 → 3.871 | 0.0 |
| spill | 4.895 | 25.449 → 23.812 | 4.87 | 5.138 / 24.219 | 14.19 / 17.55 / 3.42 | 153.84 / 155.36 / 1.52 | 12.715 → 12.716 | 0.787 |
| filter text | 0.846 | 3.968 → 2.389 | 2.82 | 1.029 / 2.599 | 14.13 / 17.91 / 3.79 | 153.91 / 154.12 / 0.21 | 3.130 → 0.164 | 0.0 |
| filter8 | 0.673 | 4.308 → 2.687 | 3.99 | 0.856 / 2.927 | 14.2 / 18.18 / 3.98 | 153.91 / 154.12 / 0.21 | 3.130 → 0.180 | 0.0 |
| filter4 | 0.654 | 4.086 → 2.604 | 3.98 | 0.832 / 2.829 | 14.18 / 17.9 / 3.83 | 153.89 / 154.11 / 0.21 | 3.130 → 0.171 | 0.0 |
| utf filter | 0.274 | 1.03 → 1.13 | 4.13 | 0.483 / 1.399 | 14.13 / 18.13 / 4.0 | 153.76 / 154.12 / 0.36 | 0.663 → 0.663 | 0.0 |
| ascii16 | 0.249 | 0.892 → 0.601 | 2.42 | 0.395 / 0.817 | 14.13 / 17.95 / 3.82 | 153.91 / 154.12 / 0.21 | 0.418 → 0.098 | 0.0 |
| utf first | 0.644 | 10.997 → 4.15 | 6.44 | 0.88 / 4.458 | 14.0 / 18.09 / 4.16 | 153.81 / 162.46 / 8.65 | 8.355 → 3.809 | 0.0 |
| utf late | 0.574 | 4.393 → 4.407 | 7.67 | 0.78 / 4.706 | 13.92 / 18.14 / 4.22 | 153.89 / 162.44 / 8.67 | 3.847 → 3.814 | 0.0 |
| utf memory | 0.258 | 0.987 → 0.69 | 2.67 | 0.441 / 0.91 | 13.99 / 17.99 / 4.06 | 153.66 / 153.93 / 0.27 | 0.454 → 0.098 | 0.0 |

CPU passes rose from 17 to 38 of 126 at 3×. Three samples reached 2×.
All 126 passed 3× RSS growth, 114 reached 2× and the worst was 2.44×.
The worst CPU sample was 13.66×. All six filtered varchar pairs passed
3× CPU, as did all 12 short ASCII and Unicode pairs. Wide-first CPU
fell 62% while wide-last stayed within 1%. Both wide orders still
exceed 6× C. The filtered integer cases still cost about 4× C.

The two int4 cross joins finished around 3.09×, with only two of
12 samples meeting 3×. The earlier candidate using an extra sizing
pass had ten passes. Both int4 cases stay resident, so the spill
buffer itself cannot explain that variation. LATERAL CPU rose 8.1%,
the parameterized index case rose 4.9%, and the separate Unicode
IS NOT NULL filter rose 9.7%. A longer LATERAL control with the
borrowing change alone rose 4.3%. Profile these separately. The
4 MB and 64 kB int4 profiles had 409 and 404 samples. The pair
function accounted for 16.4% and 14.4% inclusive, the replay reader
12.5% and 9.9%, and scalar transitions 11.7% and 17.1%.

The final strict compile, 974 selected tests, 1,177 legacy checks,
60 malformed SQL comparisons, 40 aggregate comparisons, 33 mixed join
comparisons, 6,206-row crash replay and all 16 integration suites
including physical replay and shutdown passed in 408.0 s combined.
All 58 jobs took 1,713.7 s combined. The 5.7 MiB archive at
`pg-ha-artifacts/pg-borrow.3H3fbH` contains raw plans, logs, scripts,
patches and tables.

## Reusing B-tree pages during equality rescans

PostgreSQL's `ExecReScanIndexScan` evaluates new keys and calls
`index_rescan` on the existing descriptor. pg-lisp keeps each equality
cursor's positions and duplicate TIDs separate. From the second probe on
the same read lease it copies the root and retains at most one private
leaf. Two successive leaf-cache misses must target the same block before
it is copied. Scattered reads retain ordinary clean-cache admission.
The cache holds no shared pins between pulls. Lease release drops it.
Writer-reentrant leases and private replacements bypass it. Heap reads
still check tuple visibility.

The initial live trial alternated original and trial code in ABBA order
for 250 checked queries per interval. CPU fell from 2.14 to 1.64 ms for
parameterized joins and from 3.09 to 2.59 ms for LATERAL. In separate
1,300-query profiles, B-tree key lower bounds accounted for 10.1% self
time after the change on the parameterized plan. LATERAL still spent
9.8% in GETF and 30% inclusive building physical iterators.

The table uses fresh paired servers, two engine orders and three timed
samples per order. A fourth pass measures Lisp allocation and GC.
CPU and elapsed times are median ms/query. RSS columns give independent
maxima for ready, absolute peak and growth above each server's own ready
measurement in MiB. The last six cases use 864 probes including NULLs
and misses at 64 kB. Their inner relations have 4,992 keys, except for
86 in the tiny case. The duplicate case has three rows per key.
The two varchar orders use the same 127-byte ASCII keys. The bigint
keys start at five billion.

| Case | C CPU | Lisp CPU before → after | CPU × | Elapsed C / Lisp | C RSS | Lisp RSS | Lisp MB/query before → after | GC ms/query |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| parameterized index | 0.343 | 2.246 → 1.715 | 5.00 | 0.529 / 1.979 | 13.99 / 19.43 / 5.49 | 153.74 / 155.19 / 1.45 | 1.107 → 1.121 | 0.0 |
| text join | 0.486 | 2.866 → 2.833 | 5.83 | 0.667 / 3.087 | 14.19 / 18.34 / 4.4 | 153.91 / 154.32 / 0.41 | 1.179 → 1.173 | 0.0 |
| wide left | 5.095 | 32.113 → 31.042 | 6.09 | 5.381 / 31.512 | 14.07 / 23.64 / 9.64 | 153.89 / 168.82 / 15.17 | 17.329 → 17.329 | 1.252 |
| left | 0.491 | 1.194 → 1.217 | 2.48 | 0.673 / 1.445 | 14.12 / 17.13 / 3.06 | 153.91 / 154.11 / 0.2 | 0.083 → 0.083 | 0.0 |
| nullable | 2.086 | 8.203 → 8.236 | 3.95 | 2.339 / 8.488 | 14.13 / 17.26 / 3.32 | 153.85 / 154.05 / 0.21 | 0.117 → 0.117 | 0.0 |
| int8 | 2.094 | 9.024 → 9.084 | 4.34 | 2.43 / 9.36 | 14.18 / 17.41 / 3.24 | 153.9 / 154.1 / 0.2 | 0.117 → 0.117 | 0.0 |
| memory | 1.508 | 4.596 → 4.157 | 2.76 | 1.793 / 4.428 | 14.13 / 17.09 / 2.95 | 153.63 / 153.84 / 0.21 | 0.111 → 0.111 | 0.0 |
| nested cross | 1.482 | 4.659 → 4.159 | 2.81 | 1.675 / 4.415 | 14.18 / 17.26 / 3.14 | 153.67 / 153.88 / 0.21 | 0.111 → 0.111 | 0.0 |
| window | 0.544 | 3.271 → 3.176 | 5.84 | 0.732 / 3.412 | 14.12 / 17.52 / 3.39 | 153.82 / 154.19 / 0.37 | 2.331 → 2.320 | 0.0 |
| lateral index | 0.463 | 3.02 → 2.515 | 5.43 | 0.619 / 2.776 | 14.12 / 19.59 / 5.65 | 153.88 / 155.18 / 1.3 | 2.030 → 2.047 | 0.402 |
| unicode last | 2.198 | 4.48 → 4.33 | 1.97 | 2.384 / 4.588 | 14.05 / 18.28 / 4.35 | 153.74 / 163.52 / 9.77 | 3.819 → 3.819 | 0.0 |
| unicode first | 2.249 | 4.652 → 4.459 | 1.98 | 2.52 / 4.776 | 14.13 / 18.48 / 4.35 | 153.84 / 163.73 / 9.89 | 3.871 → 3.871 | 0.0 |
| spill | 4.9 | 23.971 → 23.173 | 4.73 | 5.135 / 23.525 | 14.13 / 17.43 / 3.3 | 153.61 / 154.79 / 1.18 | 12.716 → 12.719 | 0.885 |
| int tiny | 0.358 | 13.048 → 12.991 | 36.24 | 0.535 / 13.353 | 13.99 / 17.91 / 3.98 | 153.64 / 155.82 / 2.18 | 3.322 → 3.320 | 0.152 |
| int duplicate | 0.628 | 2.787 → 2.287 | 3.64 | 0.818 / 2.518 | 14.19 / 21.48 / 7.29 | 153.61 / 156.82 / 3.25 | 1.382 → 1.399 | 0.049 |
| varchar cluster | 0.896 | 4.562 → 3.985 | 4.45 | 1.08 / 4.202 | 14.06 / 23.34 / 9.29 | 153.89 / 159.87 / 5.97 | 2.680 → 2.697 | 0.154 |
| varchar scatter | 0.968 | 4.591 → 4.271 | 4.42 | 1.206 / 4.505 | 14.06 / 23.34 / 9.29 | 153.64 / 159.35 / 5.71 | 2.677 → 2.696 | 0.151 |
| bigint scatter | 0.67 | 3.531 → 3.235 | 4.83 | 0.849 / 3.479 | 14.13 / 19.18 / 5.06 | 153.63 / 155.96 / 2.34 | 2.225 → 2.243 | 0.102 |
| smallint reverse | 0.584 | 3.431 → 2.914 | 4.99 | 0.751 / 3.155 | 14.06 / 19.12 / 5.06 | 153.91 / 156.18 / 2.31 | 2.142 → 2.159 | 0.157 |

All 114 growth pairs passed 3× and 110 passed 2×. CPU passes rose from
21 to 30 at 3× and from two to five at 2×. No indexed join met 3×.
Parameterized and LATERAL probes saved 24% and 17% CPU, with an extra
14–17 kB allocated per query. Reverse smallint, clustered varchar
and duplicate int4 saved 13–18%. Shuffled bigint and varchar saved
8% and 7%. Both int4 cross joins passed all six pairs in this run.
Neither reads an index. Earlier 54-query controls on the version with
unconditional leaf copies passed just three of six at 64 kB. Repeat
before treating those passes as consistent.

Copying every visited leaf initially raised shuffled varchar CPU 2%.
Interleaving four 72-query batches per mode showed that root-only reuse
beat unconditional copying for shuffled bigint and varchar by 5% and
4%. A follow-up with 108 queries per batch confirmed that waiting for
a repeat miss recovered those gains with a 2% cost on clustered varchar.
The table reports the final version against the original baseline.

The tiny case cost 36.24× C. Both plans scan the inner table sequentially.
PostgreSQL adds Memoize with an estimated 87.62% hit rate. pg-lisp
reopens the scan for each row. See `nodeMemoize.c` for completeness
tracking, eviction and bypass when a result exceeds the memory budget.
For the duplicate case PostgreSQL uses a hash right join while pg-lisp
uses a parameterized nested loop.

### Prepared point lookup controls

Load 50,000 rows for each type. Both string types use 127 ASCII bytes.
Run three samples of 8,192 checked hits and misses per engine order
at depth 32. Verify literal plans and the warmed prepared index path.
Each request has its own Sync. The table shows median CPU in µs/read,
RSS as above through the final misses, then same-server measurements.
The latter alternate the previous and current cursor open, advance
and page load functions on the revised structures. Each mode gets
eight 12,000-read batches per type and outcome. Report mean CPU change
and current bytes allocated per read. Each pair of values lists hits
first and misses second.

| Type | CPU passes / 12 before → after | C CPU | Lisp CPU | CPU × | C RSS | Lisp RSS | Same-server CPU change | Bytes/read |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| int4 | 1 → 2 | 5.444 / 4.283 | 17.206 / 13.621 | 3.161 / 3.18 | 14.43 / 27.57 / 13.19 | 154.05 / 160.68 / 6.68 | +1.3% / +1.2% | 4298 / 3705 |
| int8 | 0 → 1 | 5.023 / 3.65 | 16.275 / 12.986 | 3.24 / 3.558 | 14.44 / 28.17 / 13.79 | 154.07 / 163.29 / 9.48 | +0.1% / +0.7% | 4394 / 3785 |
| uuid | 10 → 3 | 5.269 / 4.483 | 18.005 / 14.763 | 3.417 / 3.294 | 14.44 / 31.62 / 17.25 | 153.99 / 169.29 / 15.3 | +0.9% / -0.8% | 4474 / 3832 |
| varchar(127) | 11 → 11 | 6.126 / 5.231 | 17.418 / 14.008 | 2.844 / 2.678 | 14.32 / 49.62 / 35.31 | 153.98 / 206.64 / 52.89 | -2.3% / +0.4% | 4642 / 4122 |
| text | 11 → 0 | 5.627 / 4.834 | 20.951 / 17.121 | 3.723 / 3.542 | 14.32 / 49.61 / 35.3 | 154.04 / 206.18 / 52.36 | +1.4% / +1.5% | 5260 / 4744 |

All 60 growth pairs passed 2×. CPU passes fell from 33 to 17 at 3×,
with none at 2×. UUID and text lost seven and eleven passes. On text
the fresh-server C hit median fell from 6.94 to 5.63 µs while Lisp
rose from 18.52 to 20.95 µs. The same-server function swap changed
text by only 1.4–1.5% and allocation by at most four bytes across
types. It does not isolate structure layout or explain the fresh-server
regression. Repeat the serial and pipelined comparisons with separate
client and server CPU placement before assigning a cause.

The final strict compile, 975 selected tests, 1,177 legacy checks,
60 malformed SQL comparisons, 40 aggregate comparisons, 33 mixed join
comparisons, 6,206-row crash replay and 17 integration suites passed
in 437.4 s combined. The parking suite exercised spilled cursor tails,
replay, promotion, splits, exactly-once effects and reload. The first
build caught an accessor name collision. The next run caught an
unquoted condition type in the new test. An intermediate parking run
failed a spool location assertion because the wrapper used a symlink.
The rerun and final suite used the canonical tmpfs path. The full
campaign took 1,539.5 s of job time. Scripts, source deltas, raw plans,
profiles, logs and summary tables occupy 4.5 MiB in
`pg-ha-artifacts/pg-rescan.lzWlTh`. Only docstring wording changed in
the Lisp sources after the final snapshot.

## Sharing one iterator for TID and heap reads

PostgreSQL's `IndexNext` pulls tuples through a scan descriptor using
`table_index_getnext_slot`. pg-lisp now uses one registered iterator
for the index and its heap fetches. The heap reader takes exclusive
ownership of the TID iterator and replaces its pull function. It keeps
the close callback and releases the heap page even when releasing TID
resources fails. As with mapping iterators, the caller polls before
the first pull. A rejected tuple triggers another poll before advancing.

### Separate client and server CPUs

Start each server on CPU 6, move the client to CPU 10 on another core,
and check every visible server thread's affinity before seeding. Use
50,000 rows, 127-byte ASCII strings and one Sync per prepared key.
Run both engine orders with three timed samples each for hits and misses.
Check index selection for literal and warmed prepared statements. Values
in pairs give hits then misses. CPU times are medians per lookup. RSS
gives independent maxima in MiB for ready, absolute peak and growth
through misses. CPU passes count individual pairs within 3×.

First reverse the previous rescan patch on a private copy and repeat
the depth 32 comparison. CPU passes changed from 25 to 29 of 60 with
page reuse. The earlier drop from 33 to 17 did not repeat. Text misses
still rose from 15.45 to 17.10 µs and int8 misses from 12.31 to 13.32 µs.
The previous result remains unexplained. The rescan version is the
baseline for both tables below.

At pipeline depth 32, time 8,192 reads per sample. CPU passed 29 → 20
of 60 at 3× and 7 → 6 at 2×.

| Key | CPU passes / 12 | C µs | Lisp µs before → after | CPU × | C RSS | Lisp RSS |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 7 → 0 | 4.708 / 3.88 | 15.703 / 12.817 → 15.905 / 13.016 | 3.378 / 3.355 | 14.31 / 27.49 / 13.18 | 153.83 / 160.2 / 6.37 |
| int8 | 1 → 1 | 4.965 / 3.834 | 17.095 / 13.318 → 16.051 / 12.614 | 3.233 / 3.29 | 14.25 / 28.01 / 13.77 | 153.81 / 163.07 / 9.27 |
| uuid | 6 → 0 | 5.163 / 4.501 | 17.296 / 14.937 → 18.007 / 15.474 | 3.488 / 3.438 | 14.31 / 31.44 / 17.25 | 154.1 / 169.43 / 15.33 |
| varchar(127) | 12 → 10 | 5.895 / 5.006 | 16.773 / 13.978 → 16.876 / 14.335 | 2.863 / 2.864 | 14.37 / 49.68 / 35.31 | 153.86 / 206.28 / 52.5 |
| text | 3 → 9 | 8.177 / 7.677 | 19.463 / 17.1 → 18.737 / 15.518 | 2.291 / 2.021 | 14.44 / 49.61 / 35.17 | 154.2 / 206.47 / 52.66 |

At depth one, time 3,000 reads per sample. CPU passed 56 → 48 of 60 at
3× and 3 → 1 at 2×. All 120 revised growth pairs passed 2×.

| Key | CPU passes / 12 | C µs | Lisp µs before → after | CPU × | C RSS | Lisp RSS |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 12 → 8 | 20.193 / 18.425 | 59.435 / 48.996 → 61.279 / 51.017 | 3.035 / 2.769 | 14.38 / 27.75 / 13.38 | 153.85 / 160.75 / 6.91 |
| int8 | 12 → 12 | 21.217 / 19.04 | 56.989 / 47.705 → 53.265 / 45.067 | 2.51 / 2.367 | 14.37 / 28.04 / 13.67 | 153.83 / 163.05 / 9.23 |
| uuid | 9 → 11 | 24.089 / 22.201 | 61.423 / 53.017 → 63.704 / 54.145 | 2.644 / 2.439 | 14.31 / 31.38 / 17.06 | 153.81 / 168.5 / 14.68 |
| varchar(127) | 12 → 12 | 23.65 / 21.874 | 67.466 / 57.647 → 58.082 / 48.095 | 2.456 / 2.199 | 14.31 / 49.68 / 35.37 | 153.91 / 206.57 / 52.66 |
| text | 11 → 5 | 22.021 / 20.977 | 69.893 / 58.527 → 73.079 / 61.705 | 3.319 / 2.942 | 14.32 / 49.49 / 35.18 | 154.05 / 206.09 / 52.32 |

The fresh-server drop needs follow-up. For example, the C varchar
hit median at depth 32 moved from 8.52 to 5.90 µs while Lisp moved from
16.77 to 16.88 µs. A second test alternated just the iterator function
on each loaded Lisp server. Each arm ran four batches of 12,000 requests
at depth 32 and four of 2,400 at depth one, separately for hits and
misses. These are changes in median CPU and reductions in allocated
bytes per request.

| Key | CPU change depth 32 | Bytes saved depth 32 | CPU change depth 1 | Bytes saved depth 1 |
|---|---:|---:|---:|---:|
| int4 | −1.3% / −0.4% | 85 / 79 | +2.6% / +1.9% | 77 / 85 |
| int8 | −1.8% / −1.0% | 78 / 80 | +2.4% / −2.7% | 74 / 70 |
| UUID | +1.3% / +0.8% | 83 / 81 | −0.2% / +0.5% | 91 / 84 |
| varchar(127) | −3.0% / −4.3% | 81 / 83 | −0.7% / −3.2% | 89 / 72 |
| text | −4.4% / +0.8% | 80 / 80 | +2.9% / +3.5% | 73 / 87 |

Allocation fell across all controls. The median CPU change across the
ten cases was −1.15% at depth 32 and +1.2% at depth one. Investigate
serial int4 and text as both their live and fresh-server CPU rose.
At depth 32, the int4 hit profile had 505 samples. Mutex acquisition
and release accounted for 7.4% combined self time, GETF for 3.6% and
the write syscall for 5.3%. Measure lock frequency and portal setup
separately before changing synchronization.

### Join controls

Run the preceding eight parameterized and LATERAL cases on separate
cores with 45 queries per sample. Repeat in reverse engine and workload
order. Use three CPU samples per order and measure allocation and GC
separately on the fourth. Times are ms/query. RSS has the same units
and ordering as above.

| Case | C CPU | Lisp CPU before → after | CPU × | Elapsed C / Lisp | C RSS | Lisp RSS | Lisp MB/query before → after | GC ms/query |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| int tiny | 0.35 | 13.196 → 12.978 | 37.12 | 0.518 / 13.3 | 14.07 / 17.92 / 3.85 | 153.8 / 157.56 / 3.76 | 3.319 → 3.317 | 0.151 |
| int duplicate | 0.626 | 2.323 → 2.249 | 3.59 | 0.784 / 2.474 | 14.13 / 21.32 / 7.32 | 153.89 / 158.16 / 4.37 | 1.396 → 1.327 | 0.078 |
| varchar cluster | 0.939 | 4.023 → 3.943 | 4.20 | 1.206 / 4.189 | 14.12 / 23.54 / 9.6 | 153.67 / 159.48 / 5.8 | 2.694 → 2.626 | 0.124 |
| varchar scatter | 0.958 | 4.348 → 4.262 | 4.45 | 1.137 / 4.47 | 14.07 / 23.6 / 9.54 | 153.68 / 160.37 / 6.69 | 2.693 → 2.625 | 0.132 |
| bigint scatter | 0.671 | 3.251 → 3.247 | 4.84 | 0.851 / 3.496 | 14.12 / 19.19 / 5.06 | 153.83 / 157.01 / 3.39 | 2.239 → 2.172 | 0.081 |
| smallint reverse | 0.599 | 2.951 → 2.86 | 4.78 | 0.791 / 3.078 | 14.19 / 19.06 / 4.87 | 153.7 / 156.64 / 2.99 | 2.157 → 2.088 | 0.107 |
| lateral index | 0.458 | 2.567 → 2.546 | 5.56 | 0.632 / 2.751 | 14.11 / 19.52 / 5.53 | 153.83 / 156.52 / 2.69 | 2.028 → 1.964 | 0.082 |
| parameterized index | 0.345 | 1.712 → 1.685 | 4.89 | 0.527 / 1.871 | 14.12 / 19.48 / 5.43 | 153.83 / 156.3 / 2.47 | 1.105 → 1.043 | 0.025 |

Each indexed case saved 63–70 kB/query and 0.1–3.2% CPU. Shuffled
bigint changed by just 0.004 ms. The tiny sequential case remained
above 37× C. All 48 growth pairs met 2× and no CPU pair met 3×.

The strict build, 977 selected tests, 1,177 legacy checks, 133 SQL
comparisons, 6,206-row crash replay and all 17 integration suites
passed. The final test-only revision repeated the selected tests,
including cancellation before a second TID and heap cleanup after
a TID release error. Verification took 502.0 s combined. The 26 jobs
took 1,219.5 s including a 2 s live trial with an undefined Python PID
variable, corrected before measurements. The 3.6 MiB archive at
`pg-ha-artifacts/pg-point-cpu.lZ5m7p` contains snapshots as deltas,
scripts, profiles, timing records, plans and measurements.

## Backend-local relation replacements

A backend now owns its private main and visibility fork replacements.
It allocates the table on first use and skips the WAL lock at transaction
reset when there is no table. Private page changes and publication still
take the lock. Restart existing Lisp images for the new backend layout.

Count mutex acquisitions in the control REPL separately from timed runs.
Across 50 int4 hits, acquisitions fell from 3,100 to 2,800. The read path
and reset avoided 250 synchronized hash lookups and 50 WAL acquisitions.
For 50 misses the total fell from 2,800 to 2,550. Text hits fell from
3,660 to 3,258 and misses from 3,350 to 3,000.

Repeat the preceding separate-core protocol with fresh pairs in both
orders. Point times are median server CPU per read for hits / misses.
Pass counts use individual paired ratios, while CPU × divides medians.
RSS shows independent maxima in MiB for ready / absolute peak / growth
over ready, including both hits and misses.

### Depth 32

| Key | CPU passes before → after | C µs | Lisp µs before → after | CPU × | C RSS | Lisp RSS |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 4 → 1 | 5.162 / 4.012 | 15.632 / 12.417 → 16.238 / 13.287 | 3.145 / 3.312 | 14.44 / 27.82 / 13.38 | 154.25 / 161.75 / 7.5 |
| int8 | 3 → 4 | 5.194 / 4.015 | 15.606 / 12.491 → 15.638 / 12.243 | 3.011 / 3.049 | 14.44 / 27.98 / 13.67 | 153.89 / 163.25 / 9.35 |
| uuid | 2 → 6 | 5.67 / 4.715 | 17.408 / 15.386 → 16.829 / 14.387 | 2.968 / 3.051 | 14.44 / 31.56 / 17.25 | 154.08 / 170.23 / 16.15 |
| varchar(127) | 12 → 7 | 6.002 / 5.065 | 17.59 / 14.138 → 17.707 / 14.454 | 2.95 / 2.854 | 14.18 / 49.31 / 35.25 | 154.15 / 205.75 / 51.6 |
| text | 10 → 12 | 6.896 / 5.597 | 19.181 / 15.756 → 18.398 / 14.832 | 2.668 / 2.65 | 14.32 / 49.62 / 35.3 | 153.9 / 206.38 / 52.48 |

### Depth one

| Key | CPU passes before → after | C µs | Lisp µs before → after | CPU × | C RSS | Lisp RSS |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 12 → 12 | 21.414 / 19.282 | 58.692 / 46.621 → 55.231 / 45.386 | 2.579 / 2.354 | 14.44 / 27.57 / 13.12 | 153.95 / 160.51 / 6.64 |
| int8 | 7 → 11 | 19.261 / 18.16 | 62.388 / 52.464 → 54.909 / 47.554 | 2.851 / 2.619 | 14.38 / 28.05 / 13.67 | 153.9 / 162.47 / 8.68 |
| uuid | 12 → 11 | 23.223 / 23.146 | 64.768 / 55.477 → 63.724 / 51.963 | 2.744 / 2.245 | 14.49 / 31.8 / 17.31 | 153.89 / 169.3 / 15.42 |
| varchar(127) | 12 → 11 | 26.688 / 23.821 | 68.275 / 57.944 → 62.898 / 49.304 | 2.357 / 2.07 | 14.43 / 49.43 / 35.06 | 154.0 / 205.7 / 51.7 |
| text | 7 → 10 | 25.495 / 22.577 | 69.753 / 60.165 → 70.914 / 61.991 | 2.781 / 2.746 | 14.38 / 49.68 / 35.36 | 154.16 / 205.75 / 51.58 |

Across the ten cases, median Lisp CPU fell 6.1% at depth one and 0.9%
at depth 32. Small differences varied by key. Serial text cost 1.7–3.0%
more and pipelined int4 cost 3.9–7.0% more. Serial CPU passes rose from
50 to 55 of 60 and pipelined passes fell from 31 to 30. The worst paired
CPU ratios reached 3.56× and 4.01× respectively.

### Repeated inner scans

| Case | C CPU ms | Lisp CPU ms before → after | CPU × | Elapsed ms C / Lisp | C RSS | Lisp RSS | Lisp MB/query before → after | GC ms/query |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| int tiny | 0.34 | 13.21 → 13.161 | 38.76 | 0.488 / 13.478 | 14.13 / 17.98 / 3.91 | 153.89 / 157.09 / 3.26 | 3.318 → 3.318 | 0.155 |
| int duplicate | 0.631 | 2.25 → 2.201 | 3.49 | 0.827 / 2.415 | 14.18 / 21.37 / 7.2 | 153.62 / 157.33 / 3.71 | 1.326 → 1.326 | 0.077 |
| varchar cluster | 0.962 | 4.054 → 3.927 | 4.08 | 1.138 / 4.182 | 14.07 / 23.46 / 9.54 | 153.71 / 160.05 / 6.34 | 2.625 → 2.626 | 0.129 |
| varchar scatter | 0.968 | 4.466 → 4.248 | 4.39 | 1.18 / 4.475 | 14.18 / 23.47 / 9.59 | 153.7 / 159.97 / 6.27 | 2.626 → 2.624 | 0.136 |
| bigint scatter | 0.667 | 3.168 → 3.116 | 4.67 | 0.859 / 3.346 | 14.06 / 19.0 / 4.94 | 153.89 / 156.99 / 3.09 | 2.171 → 2.171 | 0.078 |
| smallint reverse | 0.587 | 2.859 → 2.812 | 4.79 | 0.763 / 3.019 | 14.19 / 19.18 / 5.05 | 153.77 / 156.1 / 2.32 | 2.088 → 2.089 | 0.104 |
| lateral index | 0.45 | 2.589 → 2.541 | 5.64 | 0.621 / 2.798 | 14.13 / 19.53 / 5.4 | 154.05 / 157.01 / 2.96 | 1.963 → 1.964 | 0.081 |
| parameterized index | 0.344 | 1.655 → 1.575 | 4.58 | 0.503 / 1.762 | 13.94 / 19.37 / 5.43 | 153.68 / 156.01 / 2.33 | 1.043 → 1.043 | 0.025 |

All eight join medians improved by 0.4–4.9%, with little change in
allocation. No join CPU pair met 3×. All 168 growth pairs met 2×.
C used Memoize on the tiny LATERAL case, estimating 107 distinct keys
for 864 probes. Lisp repeated the sequential scan for every probe.

The timed build passed 979 selected tests, 133 SQL comparisons and all
17 integration suites including physical replay and shutdown. A subsequent
cleanup change keeps an empty table attached until the spill file closes.
The first test fixture lost the file on stream abort. The second reached
the normal WAL fail-stop path. The final fixture finishes the stream and
injects unlink failure under the caller's WAL lock, then checks that
another discard releases the file, store and backend slot. This does
not permit ordinary WAL operations after a fail-stop.

The final build passed 980 selected tests and repeated the strict build,
1,177 legacy checks, 60 malformed SQL comparisons and 6,206-row crash
replay. Timings and integration suites above precede the cleanup change.
Verification took 672.8 s combined including the two fixture failures.
All 22 jobs took 1,157.8 s. The 3.8 MiB archive at
`pg-ha-artifacts/pg-read-locks.kK6pxe` contains source deltas, scripts,
mutex counts, plans, measurements and timing records.

## Reusing completed parameterized scans

PostgreSQL's `get_memoize_path` checks parameter dependencies and
volatility. Its `nodeMemoize.c` keeps an LRU cache, records completeness
and bypasses results too large to retain. The Lisp nested loop now
caches completed inner results within one iterator for a bare indexed
equality parameter or a LATERAL table projection filtered by a single
equality with an immediate outer column. A fixed LIMIT is allowed.
A second dependency, volatile projection, row source, prefix, reordered
join or datum-origin capture disqualifies reuse. The join condition still
runs on every pair. A lazy scalar filter binds a bare outer column from
the active subquery frame when its scan opens.

Charge retained keys and copied rows against work_mem. A probe checks
at most four slots and compares the full key, including UUID contents.
A full cluster evicts its home entry. An incomplete or oversized fill
may leave a hole, so lookups check past empty slots. Only EOF followed
by a successful close publishes a result, including an empty one.
Indexed probes wait for a repeated hash before starting a fill. This
avoids copying every key in a stream of distinct probes. EXPLAIN still
shows the underlying join and scan nodes. Hit counts below come from
a separate instrumented control REPL run.

### Paired measurements

Reuse the separate-core protocol with 64 KiB work_mem, one warmup, three
timed samples and one allocation sample per engine order. Run 45 queries
per sample for the first eight controls and 16 for the others. Compare
fresh pairs in both orders. Check count, count of non-null inner values
and sum against independently computed results. CPU and elapsed times
are medians in ms/query. RSS shows independent maxima in MiB for ready /
absolute peak / growth over ready. CPU × divides medians. Pass counts
use individual server CPU ratios ≤3× out of six.

The added cases use 864 probes. Repeated keys cycle over 107 integers
plus NULL against 86 rows. Their bigint, UUID, 127-character ASCII
varchar and multibyte text variants use the same distribution. The
three-match case uses three copies of each key and LIMIT 3. The miss
case alternates absent keys and NULL. Indexed repeats spread keys over
4,992 rows. Other controls use distinct non-null keys, a 701-key cycle,
seven hot keys among scattered values, four hot keys, or a hot key
after 480 distinct probes.

| Case | C CPU | Lisp CPU before → after | CPU × | Elapsed C / Lisp | C RSS | Lisp RSS | Lisp MB/query before → after | GC ms/query | CPU passes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| int tiny | 0.346 | 13.308 → 0.945 | 2.73 | 0.507 / 1.153 | 14.19 / 18.1 / 3.91 | 153.63 / 154.79 / 1.16 | 3.319 → 0.359 | 0.0 | 4 |
| int duplicate | 0.633 | 2.201 → 2.263 | 3.57 | 0.805 / 2.468 | 14.18 / 21.43 / 7.25 | 153.95 / 157.3 / 3.42 | 1.327 → 1.327 | 0.079 | 0 |
| varchar cluster | 0.889 | 3.906 → 4.006 | 4.51 | 1.074 / 4.233 | 13.94 / 23.47 / 9.57 | 153.71 / 159.94 / 6.23 | 2.626 → 2.596 | 0.124 | 0 |
| varchar scatter | 0.957 | 4.141 → 4.267 | 4.46 | 1.153 / 4.488 | 14.12 / 23.34 / 9.35 | 153.79 / 159.86 / 6.07 | 2.625 → 2.598 | 0.125 | 0 |
| bigint scatter | 0.669 | 3.193 → 3.103 | 4.64 | 0.879 / 3.332 | 14.07 / 19.19 / 5.31 | 153.69 / 156.68 / 2.99 | 2.171 → 2.140 | 0.108 | 0 |
| smallint reverse | 0.599 | 2.809 → 2.836 | 4.74 | 0.777 / 3.061 | 14.13 / 19.06 / 4.99 | 153.7 / 156.89 / 3.23 | 2.089 → 2.061 | 0.108 | 0 |
| lateral index | 0.475 | 2.474 → 2.651 | 5.58 | 0.679 / 2.93 | 14.19 / 19.66 / 5.47 | 153.91 / 156.8 / 2.89 | 1.964 → 1.993 | 0.11 | 0 |
| parameterized index | 0.347 | 1.579 → 1.664 | 4.79 | 0.526 / 1.882 | 14.13 / 19.62 / 5.49 | 153.78 / 156.42 / 2.74 | 1.042 → 1.071 | 0.093 | 0 |
| int skew | 0.326 | 3.052 → 1.318 | 4.04 | 0.49 / 1.548 | 14.13 / 19.08 / 4.95 | 153.68 / 155.49 / 1.8 | 2.232 → 0.885 | 0.0 | 0 |
| int cycle | 0.519 | 3.007 → 3.025 | 5.83 | 0.666 / 3.253 | 14.06 / 18.82 / 4.75 | 153.8 / 155.32 / 1.54 | 2.231 → 2.259 | 0.157 | 0 |
| int distinct | 0.59 | 2.811 → 2.864 | 4.86 | 0.762 / 3.108 | 14.06 / 19.05 / 5.04 | 153.78 / 156.11 / 2.34 | 2.149 → 2.119 | 0.171 | 0 |
| int many | 0.547 | 34.216 → 1.581 | 2.89 | 0.721 / 1.78 | 14.19 / 18.04 / 3.85 | 153.79 / 154.14 / 0.35 | 8.258 → 0.702 | 0.076 | 4 |
| int miss | 0.183 | 19.012 → 0.387 | 2.12 | 0.346 / 0.578 | 14.18 / 18.12 / 3.94 | 153.91 / 154.26 / 0.35 | 4.201 → 0.136 | 0.0 | 4 |
| varchar repeat | 0.439 | 20.74 → 2.152 | 4.91 | 0.61 / 2.397 | 14.19 / 18.95 / 4.76 | 153.67 / 155.21 / 1.54 | 11.929 → 0.797 | 0.0 | 0 |
| bigint repeat | 0.346 | 13.18 → 0.935 | 2.70 | 0.536 / 1.107 | 14.05 / 18.03 / 3.98 | 153.69 / 154.04 / 0.35 | 3.322 → 0.364 | 0.0 | 4 |
| int repeat | 0.358 | 12.891 → 0.925 | 2.59 | 0.532 / 1.125 | 14.19 / 18.04 / 3.86 | 153.75 / 154.09 / 0.35 | 3.323 → 0.364 | 0.0 | 4 |
| int hot | 0.181 | 2.972 → 0.412 | 2.28 | 0.339 / 0.613 | 14.19 / 19.08 / 4.95 | 153.63 / 153.97 / 0.34 | 2.231 → 0.184 | 0.0 | 6 |
| int late | 0.415 | 2.949 → 1.858 | 4.47 | 0.573 / 2.077 | 14.19 / 19.13 / 5.0 | 153.64 / 155.35 / 1.71 | 2.229 → 1.322 | 0.0 | 0 |
| uuid indexed repeat | 0.265 | 3.459 → 1.324 | 4.99 | 0.424 / 1.566 | 13.93 / 19.52 / 5.64 | 153.69 / 155.16 / 1.48 | 2.325 → 0.747 | 0.0 | 0 |
| bigint indexed repeat | 0.257 | 3.084 → 1.346 | 5.24 | 0.417 / 1.551 | 14.06 / 19.17 / 5.11 | 153.79 / 155.5 / 1.79 | 2.179 → 0.726 | 0.0 | 0 |
| varchar indexed repeat | 0.345 | 4.272 → 1.685 | 4.89 | 0.539 / 1.872 | 14.07 / 23.45 / 9.44 | 153.82 / 159.75 / 6.11 | 2.637 → 0.903 | 0.0 | 0 |
| int indexed repeat | 0.271 | 3.008 → 1.117 | 4.13 | 0.442 / 1.331 | 14.19 / 19.3 / 5.11 | 153.84 / 155.68 / 1.97 | 2.152 → 0.682 | 0.0 | 0 |
| text repeat | 0.515 | 42.799 → 13.056 | 25.36 | 0.701 / 13.383 | 14.0 / 19.11 / 5.19 | 153.7 / 158.63 / 4.93 | 30.327 → 10.380 | 0.627 | 0 |
| uuid repeat | 0.354 | 13.778 → 1.074 | 3.03 | 0.53 / 1.289 | 14.07 / 18.22 / 4.15 | 153.82 / 154.19 / 0.36 | 5.563 → 0.431 | 0.0 | 1 |

Only 27 of 144 CPU pairs met 3× and none met 2×. All 144 growth
ratios were below 1×. On the tiny LATERAL case CPU fell 93% and
allocation fell 89%. The ratio of medians was 2.73× but only four of
six pairs met 3×. Repeated indexed probes saved 56–63% across all four
types. Six of the seven original indexed joins cost more CPU, especially
LATERAL (+7.2%) and parameterized (+5.4%). The non-null distinct and
701-key cycle controls gained no consistent benefit.

Of 864 probes, repeated integer and bigint keys each hit 756 times.
Checking four slots instead of one raised repeated UUID hits from 624
to 756 and ASCII varchar from 688 to 756. Repeated indexed integer
hits rose from 398 to 646. The cycle never hit. The distinct case hit
26 times, all from NULL. Repeated multibyte text hit only 582 times.
Its 25.36× CPU and 10.38 MB/query warrant measuring UTF-8 decoding,
the ASCII-only inline text filter and retained key sizes separately.

The final build passed strict compilation, 983 selected tests, 1,177
legacy checks, 60 malformed SQL comparisons, 33 join and 40 aggregate
comparisons, and 125 additional comparisons covering both operand
orders, correlated scalar subqueries, LATERAL, NULLs, Unicode and UUID.
The 18 integration suites included 125 HAVING/LATERAL comparisons,
cancellation, physical replay and shutdown. Crash restart recovered
6,206 rows. The first holdout script expected zero for SUM over no
matches. Correcting it to SQL NULL preceded both measured orders.
Verification across revisions took 1,394.7 s combined. All 55 jobs
took 2,077.6 s including the first failed script. The 5.5 MiB archive
at `pg-ha-artifacts/pg-lateral.iLkTTy` contains source deltas, scripts,
plans, counters, measurements and timing records.

## Comparing validated UTF-8 heap spans

PostgreSQL's `varstr_cmp` uses byte comparison for the C locale and
`texteq` can compare bytes under a deterministic collation. pg-lisp's
`sql-string-compare` orders Unicode scalars. Valid UTF-8 preserves that
order. Encode the constant once per scan, skip matching whole words,
then validate the remaining bytes before accepting **or rejecting** a
row. When the prefix ends inside a character, start validation at that
character's lead byte. Invalid input falls through to the ordinary
decoder. Regex programs and Top-N cutoffs still require ASCII.

After visibility checks, the generic scan can now reject canonical
inline mismatches even when projection or TOAST requires the full
decoder for matches. It rechecks survivors after materialization.
The repeated multibyte LATERAL case went from 14,903 tuple decodes
to 332. A separate 6,000-row emoji equality scan went from 6,000
decodes to 208, including 207 rows with NULLs. Count these calls
in the control REPL separately from timings.

### Scalar scan and LATERAL controls

Use the preceding paired separate-core protocol. The new heap scans
load 6,000 rows with one NULL per 29 rows and compare against key
5,783 by equality or lower bound. Return count, non-null count and sum.
The key ends with six decimal digits after a common prefix of 121
ASCII, Latin, CJK or emoji characters, 14 Greek letters, or 28 groups
of four mixed-width characters. ASCII, Latin and emoji use varchar(127).
The rest use text. Repeat 14 queries per sample for scans and 16 for
the preceding LATERAL controls. Check results independently on each
engine. CPU and elapsed times are median ms/query. RSS gives independent
maxima for ready / absolute peak / growth in MiB. CPU × divides medians.
Pass counts use individual server CPU ratios ≤3× out of six.

| Case | C CPU | Lisp CPU before → after | CPU × | Elapsed C / Lisp | C RSS | Lisp RSS | Lisp MB/query before → after | GC ms/query | CPU passes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| mix range | 0.253 | 3.889 → 1.187 | 4.69 | 0.426 / 1.418 | 14.19 / 24.27 / 10.14 | 153.72 / 160.94 / 7.25 | 3.180 → 0.231 | 0.0 | 0 |
| mix eq | 0.244 | 3.984 → 0.977 | 4.00 | 0.415 / 1.197 | 14.12 / 24.2 / 10.08 | 153.72 / 157.34 / 3.62 | 3.179 → 0.120 | 0.146 | 0 |
| emoji range | 0.329 | 5.248 → 1.416 | 4.31 | 0.518 / 1.617 | 14.11 / 29.36 / 15.43 | 153.76 / 163.05 / 9.29 | 3.415 → 0.288 | 0.0 | 0 |
| emoji eq | 0.3 | 5.268 → 1.164 | 3.88 | 0.481 / 1.358 | 14.19 / 29.36 / 15.3 | 153.95 / 163.36 / 9.41 | 3.415 → 0.171 | 0.0 | 0 |
| cjk range | 0.274 | 4.594 → 1.162 | 4.24 | 0.43 / 1.349 | 14.19 / 25.3 / 11.31 | 153.89 / 163.14 / 9.26 | 3.387 → 0.261 | 0.0 | 0 |
| cjk eq | 0.26 | 4.539 → 1.026 | 3.95 | 0.401 / 1.214 | 14.12 / 25.49 / 11.37 | 153.89 / 163.13 / 9.25 | 3.386 → 0.143 | 0.0 | 0 |
| latin range | 0.249 | 3.638 → 1.047 | 4.21 | 0.42 / 1.275 | 14.19 / 23.44 / 9.25 | 153.91 / 154.92 / 1.01 | 3.356 → 0.227 | 0.0 | 0 |
| latin eq | 0.248 | 3.635 → 0.941 | 3.80 | 0.428 / 1.222 | 14.07 / 23.32 / 9.31 | 153.85 / 154.86 / 1.01 | 3.356 → 0.112 | 0.0 | 0 |
| short range | 0.199 | 1.893 → 0.813 | 4.09 | 0.361 / 1.023 | 14.19 / 19.37 / 5.24 | 153.73 / 154.08 / 0.35 | 0.802 → 0.087 | 0.0 | 0 |
| short eq | 0.205 | 1.927 → 0.717 | 3.50 | 0.386 / 0.918 | 14.19 / 19.55 / 5.43 | 153.72 / 154.07 / 0.35 | 0.802 → 0.061 | 0.0 | 0 |
| ascii range | 0.225 | 1.568 → 0.805 | 3.58 | 0.4 / 1.019 | 14.0 / 20.91 / 6.91 | 153.72 / 154.09 / 0.36 | 1.102 → 0.120 | 0.0 | 0 |
| ascii eq | 0.219 | 1.574 → 0.734 | 3.36 | 0.375 / 0.955 | 14.13 / 20.95 / 6.82 | 153.8 / 154.16 / 0.36 | 1.101 → 0.082 | 0.0 | 0 |
| int skew | 0.347 | 1.297 → 1.313 | 3.78 | 0.524 / 1.519 | 14.0 / 19.01 / 5.07 | 153.82 / 155.61 / 1.82 | 0.886 → 0.884 | 0.0 | 0 |
| int cycle | 0.52 | 3.055 → 3.054 | 5.87 | 0.704 / 3.285 | 14.07 / 19.01 / 5.13 | 153.8 / 155.71 / 2.0 | 2.259 → 2.257 | 0.155 | 0 |
| int distinct | 0.585 | 2.84 → 2.871 | 4.91 | 0.771 / 3.115 | 14.0 / 18.91 / 4.92 | 153.97 / 156.36 / 2.65 | 2.118 → 2.118 | 0.167 | 0 |
| int many | 0.543 | 1.561 → 1.59 | 2.93 | 0.704 / 1.81 | 14.12 / 17.98 / 3.98 | 153.73 / 154.09 / 0.35 | 0.701 → 0.700 | 0.077 | 4 |
| int miss | 0.185 | 0.403 → 0.39 | 2.11 | 0.362 / 0.581 | 14.18 / 17.87 / 3.69 | 153.82 / 154.17 / 0.41 | 0.135 → 0.135 | 0.0 | 4 |
| varchar repeat | 0.424 | 2.121 → 1.488 | 3.51 | 0.589 / 1.696 | 14.19 / 18.7 / 4.57 | 153.77 / 155.38 / 1.67 | 0.797 → 0.802 | 0.0 | 0 |
| bigint repeat | 0.352 | 0.976 → 0.944 | 2.69 | 0.529 / 1.181 | 14.19 / 17.92 / 3.73 | 153.96 / 154.31 / 0.35 | 0.364 → 0.364 | 0.0 | 4 |
| int repeat | 0.353 | 0.904 → 0.924 | 2.62 | 0.531 / 1.163 | 14.13 / 17.95 / 3.91 | 153.8 / 154.15 / 0.35 | 0.364 → 0.364 | 0.0 | 4 |
| int hot | 0.173 | 0.414 → 0.414 | 2.40 | 0.335 / 0.618 | 14.18 / 19.07 / 4.89 | 153.73 / 154.07 / 0.34 | 0.185 → 0.184 | 0.0 | 6 |
| int late | 0.408 | 1.927 → 1.913 | 4.69 | 0.557 / 2.132 | 14.13 / 19.07 / 4.94 | 154.02 / 156.25 / 2.24 | 1.321 → 1.320 | 0.0 | 0 |
| uuid indexed repeat | 0.27 | 1.335 → 1.407 | 5.21 | 0.441 / 1.618 | 14.12 / 19.82 / 5.7 | 154.01 / 155.84 / 2.19 | 0.747 → 0.748 | 0.0 | 0 |
| bigint indexed repeat | 0.262 | 1.195 → 1.21 | 4.62 | 0.438 / 1.391 | 14.12 / 19.24 / 5.24 | 153.83 / 155.46 / 1.75 | 0.726 → 0.726 | 0.0 | 0 |
| varchar indexed repeat | 0.342 | 1.712 → 1.709 | 5.00 | 0.514 / 1.957 | 14.19 / 23.64 / 9.45 | 153.71 / 159.96 / 6.25 | 0.902 → 0.902 | 0.0 | 0 |
| int indexed repeat | 0.274 | 1.069 → 1.077 | 3.94 | 0.45 / 1.274 | 14.0 / 19.1 / 5.09 | 153.7 / 155.66 / 1.96 | 0.682 → 0.681 | 0.0 | 0 |
| text repeat | 0.552 | 13.167 → 4.476 | 8.11 | 0.758 / 4.799 | 14.11 / 19.11 / 5.0 | 153.85 / 156.6 / 2.78 | 10.382 → 2.384 | 0.166 | 0 |
| uuid repeat | 0.351 | 1.079 → 1.118 | 3.19 | 0.515 / 1.342 | 14.0 / 18.03 / 4.09 | 153.9 / 154.27 / 0.36 | 0.431 → 0.432 | 0.0 | 1 |

Standalone scan CPU fell 49–78% but all 72 pairs missed 3×. Repeated
multibyte text CPU fell 66% and allocation fell 77%. Repeated ASCII
varchar saved 30% CPU with little allocation change. Across all cases
23 of 168 CPU pairs passed 3×, down from 25. Two passed 2×.
Indexed UUID repeats were 5.4% slower. All 168 growth ratios were
below 1×. The largest absolute Lisp peak appears in the table separately
from its own ready reading and growth.

In separate SB-SPROF runs, EQUAL-PACKED-WORD-PREFIX accounted for
16.1% of CJK equality self time (286 samples) and 17.6% for emoji
range (387 samples). On repeated multibyte text it took 10.8% and
%DECODE-SHORT-UTF8-OCTETS took 9.1% (715 samples). Measure longer
word comparisons and retained key sizes with mixed-prefix controls.

Strict compilation, 989 selected tests, 1,177 legacy checks, 382 SQL
comparisons and 6,206-row crash replay passed. The comparisons included
124 TOAST, regex and Top-N cases. All 19 integration suites passed,
including physical replay and shutdown. The TOAST suite passed again
with distinct external payloads and verified a single fetch. Verification
took 492.4 s combined. The 32 jobs took 851.9 s. The 3.4 MiB archive at
`pg-ha-artifacts/pg-utf8.rxWUT0` contains source deltas, scripts, plans,
profiles, measurements and timing records.

## Packed join keys and longer text comparisons

Four-word groups amortize bounds checks on long equal prefixes. On a
difference, resume one word at a time at the beginning of that group.
The caller still receives an exact whole-word boundary for UTF-8 validation.
The join memo stores owned copies of wide strings with only BMP characters
as 16-bit character codes. Hash the original value and compare probe characters
directly with stored codes. Keep base strings and strings with supplementary
characters in their original widths. Charge the copy and each result against
the same work_mem allowance before admission.

Use the preceding scan and LATERAL protocol in both run orders. Add two
holdout sets. For **div** scans, move the six decimal digits to character
offset `i % 37` and use row 5,919 as the comparison key. For **latin**,
**mixed** and **emoji** repeats, replace the original text prefix with
121 copies of é, 30 copies of AΩ中à followed by ä, or 121 owl characters
(U+1F989). Use 86 inner rows for sequential probes and 4,992 for the
indexed variant. Check all 864 probes at 64 KiB work_mem. Both engines
retained their respective EXPLAIN plans in the forward run across revisions.

In a separate instrumented run, repeated CJK text rose from 582 to 756
hits in 864 probes. All 108 distinct keys fit. CPU fell 46% and allocation
fell 44%. The Latin and mixed sequential holdouts improved 45–47% and
their indexed variants improved 26–27%. Supplementary keys still face
cache pressure. Early differences moved between −2% and +3%.

Times are median ms/query. RSS columns give independent maxima in MiB
for ready / absolute peak / growth. Allocation is mean decimal MB/query
in separate samples. Pass counts use the six paired CPU ratios per case.

| Case | C CPU | Lisp CPU before → after | CPU × | Wall C / Lisp | C RSS | Lisp RSS | Lisp MB before → after | GC ms | Pass |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| mix range | 0.246 | 1.13 → 1.092 | 4.43 | 0.407 / 1.323 | 14.06 / 24.08 / 10.02 | 153.66 / 160.95 / 7.29 | 0.230 → 0.230 | 0.0 | 0 |
| mix eq | 0.256 | 0.965 → 0.829 | 3.24 | 0.42 / 1.045 | 14.06 / 24.46 / 10.39 | 153.91 / 157.44 / 3.62 | 0.122 → 0.122 | 0.159 | 0 |
| emoji range | 0.308 | 1.464 → 1.105 | 3.59 | 0.47 / 1.288 | 13.99 / 29.16 / 15.24 | 153.93 / 163.29 / 9.36 | 0.289 → 0.288 | 0.0 | 0 |
| emoji eq | 0.281 | 1.286 → 0.963 | 3.42 | 0.444 / 1.175 | 14.13 / 29.18 / 15.05 | 153.79 / 163.29 / 9.57 | 0.171 → 0.171 | 0.0 | 1 |
| cjk range | 0.279 | 1.285 → 1.064 | 3.81 | 0.442 / 1.257 | 14.19 / 25.5 / 11.31 | 153.89 / 163.13 / 9.24 | 0.261 → 0.261 | 0.0 | 0 |
| cjk eq | 0.265 | 1.01 → 0.919 | 3.48 | 0.436 / 1.152 | 14.0 / 25.12 / 11.12 | 153.85 / 163.09 / 9.24 | 0.143 → 0.143 | 0.0 | 1 |
| latin range | 0.245 | 1.047 → 0.934 | 3.81 | 0.403 / 1.113 | 14.06 / 23.31 / 9.25 | 153.77 / 154.78 / 1.01 | 0.228 → 0.228 | 0.0 | 0 |
| latin eq | 0.244 | 0.889 → 0.831 | 3.41 | 0.414 / 1.052 | 13.93 / 23.5 / 9.56 | 153.88 / 154.89 / 1.01 | 0.112 → 0.113 | 0.0 | 0 |
| short range | 0.211 | 0.841 → 0.774 | 3.67 | 0.393 / 0.993 | 14.12 / 19.36 / 5.24 | 153.86 / 154.21 / 0.36 | 0.087 → 0.088 | 0.0 | 0 |
| short eq | 0.21 | 0.725 → 0.732 | 3.48 | 0.38 / 0.925 | 14.0 / 19.24 / 5.25 | 153.77 / 154.12 / 0.35 | 0.061 → 0.061 | 0.0 | 0 |
| ascii range | 0.232 | 0.807 → 0.761 | 3.28 | 0.425 / 0.94 | 14.12 / 21.09 / 6.97 | 153.72 / 154.08 / 0.36 | 0.121 → 0.120 | 0.0 | 0 |
| ascii eq | 0.224 | 0.729 → 0.7 | 3.13 | 0.4 / 0.904 | 14.11 / 21.0 / 7.07 | 153.7 / 154.07 / 0.36 | 0.083 → 0.082 | 0.0 | 1 |
| int skew | 0.339 | 1.346 → 1.329 | 3.92 | 0.507 / 1.547 | 14.07 / 18.89 / 4.82 | 153.66 / 155.6 / 1.94 | 0.885 → 0.884 | 0.0 | 0 |
| int cycle | 0.536 | 3.111 → 3.088 | 5.76 | 0.729 / 3.331 | 14.12 / 19.0 / 4.88 | 153.85 / 155.67 / 1.94 | 2.258 → 2.258 | 0.161 | 0 |
| int distinct | 0.59 | 2.91 → 2.796 | 4.74 | 0.757 / 3.022 | 14.13 / 19.36 / 5.23 | 153.68 / 156.34 / 2.66 | 2.119 → 2.120 | 0.153 | 0 |
| int many | 0.542 | 1.62 → 1.603 | 2.96 | 0.698 / 1.833 | 14.07 / 18.04 / 4.1 | 153.67 / 154.02 / 0.35 | 0.703 → 0.698 | 0.074 | 2 |
| int miss | 0.18 | 0.415 → 0.395 | 2.20 | 0.349 / 0.581 | 14.12 / 18.12 / 4.0 | 153.92 / 154.27 / 0.35 | 0.135 → 0.135 | 0.0 | 4 |
| varchar repeat | 0.423 | 1.529 → 1.497 | 3.54 | 0.592 / 1.703 | 14.0 / 18.76 / 4.76 | 153.8 / 155.21 / 1.6 | 0.800 → 0.802 | 0.0 | 0 |
| bigint repeat | 0.359 | 0.965 → 0.946 | 2.64 | 0.53 / 1.146 | 14.12 / 17.91 / 3.85 | 153.85 / 154.2 / 0.35 | 0.364 → 0.364 | 0.0 | 4 |
| int repeat | 0.348 | 0.919 → 0.909 | 2.61 | 0.525 / 1.106 | 14.2 / 18.05 / 3.85 | 153.86 / 154.21 / 0.35 | 0.364 → 0.364 | 0.0 | 4 |
| int hot | 0.172 | 0.426 → 0.426 | 2.48 | 0.328 / 0.629 | 14.13 / 19.13 / 5.02 | 153.85 / 154.2 / 0.35 | 0.184 → 0.184 | 0.0 | 6 |
| int late | 0.408 | 1.979 → 1.893 | 4.64 | 0.56 / 2.101 | 14.19 / 19.13 / 5.07 | 153.72 / 156.11 / 2.52 | 1.322 → 1.321 | 0.0 | 0 |
| uuid indexrepeat | 0.267 | 1.393 → 1.324 | 4.96 | 0.454 / 1.517 | 14.19 / 19.96 / 5.77 | 153.89 / 155.72 / 1.96 | 0.748 → 0.748 | 0.0 | 0 |
| bigint indexrepeat | 0.256 | 1.204 → 1.204 | 4.71 | 0.441 / 1.382 | 14.07 / 19.18 / 5.24 | 154.02 / 155.8 / 1.98 | 0.726 → 0.726 | 0.0 | 0 |
| varchar indexrepeat | 0.34 | 1.742 → 1.676 | 4.93 | 0.492 / 1.868 | 14.07 / 23.32 / 9.32 | 153.81 / 159.74 / 6.01 | 0.902 → 0.903 | 0.0 | 0 |
| int indexrepeat | 0.257 | 1.105 → 1.087 | 4.22 | 0.418 / 1.304 | 14.12 / 19.29 / 5.16 | 153.7 / 155.67 / 1.97 | 0.681 → 0.679 | 0.0 | 0 |
| text repeat | 0.532 | 4.216 → 2.281 | 4.29 | 0.718 / 2.503 | 14.19 / 19.25 / 5.18 | 153.67 / 156.46 / 2.8 | 2.383 → 1.330 | 0.0 | 0 |
| uuid repeat | 0.353 | 1.15 → 1.064 | 3.01 | 0.53 / 1.301 | 14.19 / 18.21 / 4.15 | 153.73 / 154.08 / 0.36 | 0.432 → 0.433 | 0.0 | 2 |
| emoji indexrepeat | 0.446 | 3.61 → 3.397 | 7.61 | 0.634 / 3.646 | 14.07 / 29.37 / 15.3 | 153.83 / 170.85 / 17.17 | 2.112 → 2.111 | 0.154 | 0 |
| mixed indexrepeat | 0.381 | 2.898 → 2.126 | 5.58 | 0.554 / 2.311 | 14.13 / 25.73 / 11.61 | 153.67 / 161.63 / 7.99 | 1.879 → 1.359 | 0.0 | 0 |
| latin indexrepeat | 0.379 | 2.845 → 2.103 | 5.54 | 0.567 / 2.304 | 13.98 / 25.48 / 11.61 | 153.6 / 161.59 / 7.99 | 1.880 → 1.359 | 0.0 | 0 |
| emoji repeat | 0.575 | 4.472 → 4.065 | 7.07 | 0.742 / 4.305 | 14.07 / 20.15 / 6.08 | 153.6 / 156.96 / 3.36 | 2.481 → 2.478 | 0.169 | 0 |
| mixed repeat | 0.467 | 3.846 → 2.056 | 4.40 | 0.621 / 2.311 | 14.05 / 18.93 / 5.0 | 153.75 / 155.52 / 1.87 | 2.272 → 1.281 | 0.182 | 0 |
| latin repeat | 0.462 | 3.79 → 2.069 | 4.48 | 0.631 / 2.265 | 14.0 / 19.0 / 5.0 | 153.89 / 155.43 / 1.81 | 2.274 → 1.284 | 0.181 | 0 |
| div emoji range | 0.298 | 1.339 → 1.327 | 4.46 | 0.461 / 1.536 | 14.05 / 28.98 / 14.99 | 153.8 / 163.28 / 9.48 | 0.173 → 0.173 | 0.0 | 0 |
| div emoji eq | 0.279 | 1.354 → 1.379 | 4.93 | 0.449 / 1.586 | 14.13 / 29.37 / 15.24 | 153.89 / 163.31 / 9.41 | 0.171 → 0.171 | 0.0 | 0 |
| div cjk range | 0.263 | 1.317 → 1.295 | 4.93 | 0.426 / 1.482 | 14.05 / 25.28 / 11.31 | 153.82 / 163.05 / 9.29 | 0.145 → 0.145 | 0.0 | 0 |
| div cjk eq | 0.258 | 1.303 → 1.315 | 5.10 | 0.417 / 1.503 | 14.07 / 25.12 / 11.06 | 153.81 / 163.03 / 9.29 | 0.145 → 0.145 | 0.0 | 0 |
| div ascii range | 0.232 | 0.696 → 0.713 | 3.08 | 0.426 / 0.917 | 13.99 / 21.13 / 7.2 | 153.84 / 154.21 / 0.36 | 0.084 → 0.083 | 0.0 | 3 |
| div ascii eq | 0.213 | 0.682 → 0.689 | 3.24 | 0.388 / 0.884 | 14.13 / 21.26 / 7.13 | 153.67 / 154.04 / 0.36 | 0.083 → 0.082 | 0.0 | 1 |

All 240 growth ratios met 2×, with a worst ratio of 1.151×. CPU met
3× in 29 pairs, down from 32, and none met 2×. The 28 original cases
passed 25 of 168 pairs against 27 before. These remain open. The most
expensive indexed repeat was supplementary text at 7.61× C.

The control REPL profiler attributed 12.7% of 395 repeated CJK join
samples to short UTF-8 decoding and 3.0% to prefix comparison. For
standalone CJK equality the prefix share fell from 16.1% to 6.9%.
For emoji range it fell from 17.6% to 7.9%.

Strict compilation, 991 selected tests, 1,177 legacy checks, 382
comparisons against C, crash replay of 6,206 rows and 19 integration
suites passed on x86-64. The RAM workspace was released after archiving
the commands, source changes, profiles and logs in
`../pg-ha-artifacts/pg-prefix.tkywry` (3.6 MiB).

## Scalar LATERAL replay and indexed admission

PostgreSQL's `ExecNestLoop` keeps the outer tuple until the inner scan
finishes. Apply the same lifetime to a reusable sequential scan row
when a plain scalar aggregate consumes an eligible parameterized join.
The join memo owns the copied keys and results. The aggregate can borrow
the joined row and replayed fields for simple qualifications. Recognize
typed TRUE by its tag and value, as `eval-expr` does. Ordinary consumers
still get independent replay values. On the final accepted cached row,
advance to the next outer row on the next pull.

Direct index probes continue to wait for a repeated hash. Recreating
a LATERAL frame, filter and projection on a miss costs more. Start
caching those indexed results on first use while more than a quarter
of work_mem remains. Then require a repeated hash. Record first sightings
in both phases and always compare the entire key on lookup. The threshold
controls admission only. A single fill may cross it, subject to the
existing overall budget.

Use both orders of the preceding join controls. Add **newhot** runs
with 480 different integers starting at zero followed by 384 probes
cycling over 2,000 through 2,006. Apply the same key generators for
varchar, UUID and text. Also run the distinct-key control for varchar
and text. Unconditional first-use caching increased newhot CPU by
roughly half or more. The pressure check brought those medians back
within 5.2% of baseline. Both orders retained identical EXPLAIN plans
before and after on each engine.

Times are median ms/query. RSS columns give independent maxima in MiB
for ready / absolute peak / growth. Allocation is mean decimal MB/query
in separate samples. Pass counts use the six paired CPU ratios per case.

| Case | C CPU | Lisp CPU before → after | CPU × | Wall C / Lisp | C RSS | Lisp RSS | Lisp MB before → after | GC ms | Pass |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| int skew | 0.331 | 1.346 → 1.305 | 3.94 | 0.499 / 1.526 | 14.07 / 19.01 / 5.07 | 153.95 / 155.56 / 1.85 | 0.885 → 0.839 | 0.0 | 0 |
| int cycle | 0.53 | 3.016 → 2.629 | 4.96 | 0.713 / 2.857 | 14.13 / 19.01 / 4.94 | 153.85 / 156.09 / 2.38 | 2.256 → 1.848 | 0.075 | 0 |
| int distinct | 0.581 | 2.841 → 2.828 | 4.87 | 0.735 / 3.048 | 14.14 / 19.06 / 4.98 | 153.72 / 156.47 / 2.75 | 2.121 → 2.115 | 0.156 | 0 |
| int many | 0.545 | 1.603 → 1.533 | 2.81 | 0.724 / 1.754 | 14.0 / 17.91 / 3.91 | 153.91 / 154.32 / 0.41 | 0.702 → 0.581 | 0.075 | 4 |
| int miss | 0.192 | 0.42 → 0.394 | 2.05 | 0.366 / 0.565 | 14.19 / 18.07 / 3.94 | 153.82 / 154.16 / 0.35 | 0.136 → 0.135 | 0.0 | 4 |
| varchar repeat | 0.438 | 1.498 → 1.465 | 3.35 | 0.6 / 1.685 | 14.07 / 18.6 / 4.53 | 154.0 / 155.47 / 1.62 | 0.802 → 0.734 | 0.0 | 0 |
| bigint repeat | 0.357 | 0.938 → 0.89 | 2.49 | 0.563 / 1.086 | 14.19 / 18.1 / 3.98 | 153.95 / 154.29 / 0.36 | 0.364 → 0.296 | 0.0 | 4 |
| int repeat | 0.36 | 0.918 → 0.875 | 2.43 | 0.53 / 1.075 | 14.19 / 17.92 / 3.73 | 153.91 / 154.26 / 0.35 | 0.364 → 0.325 | 0.0 | 4 |
| int hot | 0.185 | 0.407 → 0.371 | 2.01 | 0.353 / 0.542 | 14.06 / 18.95 / 5.02 | 153.92 / 154.26 / 0.34 | 0.184 → 0.119 | 0.0 | 6 |
| int late | 0.412 | 1.933 → 1.933 | 4.70 | 0.591 / 2.152 | 14.13 / 19.01 / 5.0 | 153.72 / 156.25 / 2.53 | 1.324 → 1.297 | 0.0 | 0 |
| uuid indexrepeat | 0.27 | 1.35 → 0.937 | 3.47 | 0.426 / 1.162 | 14.06 / 19.7 / 5.64 | 153.85 / 154.2 / 0.35 | 0.749 → 0.412 | 0.096 | 0 |
| bigint indexrepeat | 0.266 | 1.206 → 0.854 | 3.21 | 0.429 / 1.041 | 14.13 / 19.3 / 5.18 | 153.75 / 154.09 / 0.35 | 0.726 → 0.434 | 0.098 | 0 |
| varchar indexrepeat | 0.332 | 1.664 → 1.019 | 3.07 | 0.493 / 1.234 | 14.19 / 23.45 / 9.26 | 153.65 / 158.81 / 5.16 | 0.902 → 0.539 | 0.0 | 1 |
| int indexrepeat | 0.248 | 1.082 → 0.786 | 3.17 | 0.407 / 0.985 | 14.06 / 19.09 / 5.09 | 153.92 / 154.26 / 0.41 | 0.682 → 0.411 | 0.095 | 2 |
| text repeat | 0.517 | 2.342 → 2.232 | 4.32 | 0.699 / 2.488 | 14.18 / 18.99 / 5.12 | 153.7 / 156.02 / 2.33 | 1.330 → 1.287 | 0.174 | 0 |
| uuid repeat | 0.359 | 1.096 → 1.097 | 3.06 | 0.523 / 1.314 | 14.07 / 17.96 / 3.96 | 153.89 / 154.31 / 0.42 | 0.431 → 0.364 | 0.0 | 2 |
| emoji indexrepeat | 0.454 | 3.39 → 3.051 | 6.73 | 0.626 / 3.267 | 14.19 / 29.37 / 15.24 | 153.85 / 167.76 / 13.91 | 2.112 → 1.850 | 0.0 | 0 |
| mixed indexrepeat | 0.382 | 2.126 → 1.883 | 4.93 | 0.558 / 2.121 | 14.12 / 25.73 / 11.61 | 153.77 / 161.97 / 8.2 | 1.357 → 1.040 | 0.079 | 0 |
| latin indexrepeat | 0.39 | 2.111 → 1.627 | 4.17 | 0.576 / 1.819 | 14.13 / 25.67 / 11.61 | 154.13 / 161.95 / 8.11 | 1.365 → 1.039 | 0.073 | 0 |
| emoji repeat | 0.57 | 3.961 → 3.992 | 7.00 | 0.749 / 4.226 | 14.05 / 19.96 / 6.02 | 153.95 / 156.95 / 3.26 | 2.479 → 2.448 | 0.162 | 0 |
| mixed repeat | 0.469 | 2.003 → 2.022 | 4.31 | 0.653 / 2.233 | 13.94 / 19.19 / 5.25 | 153.75 / 155.62 / 1.87 | 1.283 → 1.242 | 0.168 | 0 |
| latin repeat | 0.469 | 2.001 → 2.069 | 4.41 | 0.626 / 2.307 | 14.19 / 18.88 / 4.81 | 153.9 / 155.7 / 1.88 | 1.283 → 1.241 | 0.174 | 0 |
| text distinct | 0.889 | 5.699 → 5.806 | 6.53 | 1.102 / 6.084 | 14.05 / 28.99 / 14.93 | 153.82 / 165.09 / 11.28 | 3.624 → 3.623 | 0.153 | 0 |
| varchar distinct | 0.893 | 3.926 → 3.981 | 4.46 | 1.09 / 4.188 | 14.19 / 23.41 / 9.41 | 153.67 / 160.25 / 6.57 | 2.603 → 2.577 | 0.074 | 0 |
| text newhot | 0.781 | 3.631 → 3.784 | 4.84 | 0.973 / 4.018 | 13.99 / 27.01 / 13.14 | 153.72 / 164.92 / 11.2 | 2.474 → 2.463 | 0.15 | 0 |
| uuid newhot | 0.441 | 2.418 → 2.468 | 5.60 | 0.584 / 2.693 | 14.06 / 19.61 / 5.55 | 153.72 / 156.34 / 2.63 | 1.472 → 1.423 | 0.08 | 0 |
| varchar newhot | 0.601 | 2.677 → 2.815 | 4.68 | 0.783 / 3.037 | 14.0 / 22.78 / 8.83 | 153.84 / 158.67 / 4.83 | 1.696 → 1.657 | 0.0 | 0 |
| int newhot | 0.416 | 2.046 → 1.979 | 4.76 | 0.579 / 2.171 | 14.19 / 19.2 / 5.07 | 153.67 / 155.92 / 2.25 | 1.349 → 1.330 | 0.0 | 0 |
| int tiny | 0.346 | 0.967 → 0.915 | 2.64 | 0.512 / 1.105 | 14.19 / 18.04 / 3.98 | 153.95 / 154.79 / 1.03 | 0.359 → 0.319 | 0.0 | 4 |
| int duplicate | 0.626 | 2.271 → 2.338 | 3.73 | 0.806 / 2.537 | 14.0 / 21.18 / 7.25 | 153.89 / 157.74 / 4.04 | 1.327 → 1.229 | 0.026 | 0 |
| varchar cluster | 0.889 | 4.013 → 4.216 | 4.74 | 1.065 / 4.441 | 14.18 / 23.4 / 9.29 | 153.89 / 159.78 / 5.92 | 2.597 → 2.573 | 0.133 | 0 |
| varchar scatter | 0.954 | 4.205 → 4.257 | 4.46 | 1.148 / 4.481 | 13.87 / 23.4 / 9.53 | 153.8 / 160.2 / 6.55 | 2.599 → 2.575 | 0.127 | 0 |
| bigint scatter | 0.657 | 3.238 → 3.121 | 4.75 | 0.843 / 3.381 | 14.13 / 19.24 / 5.13 | 153.8 / 157.07 / 3.36 | 2.140 → 2.106 | 0.106 | 0 |
| smallint reverse | 0.584 | 2.834 → 2.901 | 4.96 | 0.745 / 3.117 | 14.13 / 19.06 / 4.93 | 153.84 / 156.96 / 3.17 | 2.060 → 2.027 | 0.109 | 0 |
| lateral index | 0.464 | 2.574 → 2.655 | 5.73 | 0.679 / 2.888 | 14.12 / 19.53 / 5.59 | 153.65 / 157.18 / 3.54 | 1.993 → 1.987 | 0.118 | 0 |
| parameterized index | 0.337 | 1.664 → 1.672 | 4.96 | 0.503 / 1.892 | 14.13 / 19.43 / 5.3 | 153.83 / 156.57 / 2.74 | 1.071 → 1.045 | 0.027 | 0 |

All 216 growth ratios met 2× and the maximum was 0.938×. CPU met 3×
in 31 pairs, up from 28. Five met 2×. Indexed repeats for int4, bigint,
UUID and varchar cut CPU by 27–39% and allocation by 40–45%. Their
median ratios remain above 3×. The original LATERAL index case rose
3.1%, clustered varchar rose 5.1%, and supplementary text remains
expensive. Short UTF-8 decoding accounted for 57 of 377 self samples
on repeated CJK text.

The control REPL checked scratch use before, during and after EXPLAIN
ANALYZE on four scalar joins. Only ordinary execution reused the outer
scan vector. An additional 300 comparisons with C covered aggregate
and materialized results, NULL extension, multiple matches, LIMIT,
filters and variable join qualifications across five key types.

The final x86-64 run passed strict compilation, 993 selected tests,
1,177 legacy checks, 682 comparisons with C, crash replay of 6,206
rows and 19 integration suites including physical replay and shutdown.
The intermediate run that mishandled symbolic test qualifiers is
preserved alongside the corrected rerun. Commands, patches and logs
occupy 5.4 MiB in `../pg-ha-artifacts/pg-probe.ZCNiSS` after teardown.

## Binding index rescans for parameterized joins

PostgreSQL's `ExecReScanIndexScan` refreshes runtime keys on a retained
scan descriptor. The Lisp join now binds the admitted path, canonical
row reader, output identity and column placement once. Each probe owns
a fresh cursor, visibility state, page handle and LIMIT counter. The
outer row remains current until the scan closes.

For a simple LATERAL projection, require an exact forward equality on
one plain index column, a single matching runtime term and a bare
immediate outer column of the same type. The original range resolver
already reduces this full inclusive range to a point probe. Use the
direct parameter path and project the requested slots after visibility
checks. Retain the general plan for instrumented execution, partial or
expression indexes, prefix ranges, offsets, additional predicates and
nontrivial projections.

Use the preceding paired protocols. The 22 join cases cover the original
eight controls, repeated index probes and late arrivals, including
the switch from 480 distinct keys to seven unseen hot keys. Each engine
retained identical EXPLAIN plans in both orders across revisions. The
control REPL confirmed binding for direct, LATERAL and scattered varchar
probes. In 1,900 LATERAL repetitions the share of samples in GETF fell
from 10.4% to 2.1%. Page reads and B-tree searches remain visible.

Times are median ms/query. RSS columns give independent maxima in MiB
for ready / absolute peak / growth. Allocation is mean decimal MB/query
in separate samples. Pass counts use the six paired CPU ratios per case.

| Case | C CPU | Lisp CPU before → after | CPU × | Wall C / Lisp | C RSS | Lisp RSS | Lisp MB before → after | GC ms | Pass |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| int hot | 0.176 | 0.388 → 0.348 | 1.98 | 0.341 / 0.53 | 14.19 / 19.14 / 5.02 | 153.86 / 154.2 / 0.34 | 0.119 → 0.115 | 0.0 | 6 |
| int late | 0.409 | 1.888 → 1.181 | 2.88 | 0.581 / 1.361 | 14.07 / 19.13 / 5.07 | 153.91 / 155.23 / 1.32 | 1.296 → 0.692 | 0.0 | 5 |
| uuid indexrepeat | 0.259 | 0.91 → 0.736 | 2.84 | 0.413 / 0.971 | 14.12 / 19.88 / 5.77 | 153.86 / 154.28 / 0.41 | 0.414 → 0.270 | 0.0 | 5 |
| bigint indexrepeat | 0.262 | 0.825 → 0.666 | 2.54 | 0.433 / 0.879 | 14.0 / 19.11 / 5.24 | 153.9 / 154.26 / 0.41 | 0.435 → 0.261 | 0.0 | 6 |
| varchar indexrepeat | 0.378 | 1.034 → 0.92 | 2.43 | 0.584 / 1.133 | 14.19 / 23.7 / 9.57 | 153.86 / 159.38 / 5.53 | 0.538 → 0.401 | 0.0 | 5 |
| int indexrepeat | 0.257 | 0.755 → 0.595 | 2.32 | 0.416 / 0.81 | 14.0 / 19.14 / 5.13 | 153.84 / 154.18 / 0.35 | 0.412 → 0.261 | 0.0 | 6 |
| text repeat | 0.524 | 2.247 → 2.215 | 4.23 | 0.702 / 2.442 | 14.18 / 19.18 / 5.0 | 154.02 / 156.21 / 2.2 | 1.287 → 1.289 | 0.174 | 0 |
| uuid repeat | 0.347 | 1.057 → 1.068 | 3.07 | 0.521 / 1.27 | 14.0 / 18.01 / 4.15 | 153.86 / 154.21 / 0.36 | 0.364 → 0.364 | 0.0 | 2 |
| text distinct | 0.887 | 5.698 → 4.105 | 4.63 | 1.073 / 4.308 | 14.12 / 29.12 / 15.0 | 153.98 / 165.72 / 11.87 | 3.623 → 2.559 | 0.149 | 0 |
| varchar distinct | 0.896 | 4.358 → 2.712 | 3.02 | 1.067 / 2.98 | 13.98 / 23.38 / 9.47 | 153.96 / 159.78 / 5.82 | 2.578 → 1.515 | 0.075 | 3 |
| text newhot | 0.789 | 3.751 → 2.809 | 3.56 | 0.975 / 3.005 | 14.2 / 27.11 / 12.93 | 153.93 / 165.18 / 11.25 | 2.462 → 1.833 | 0.072 | 0 |
| uuid newhot | 0.463 | 2.392 → 1.453 | 3.14 | 0.664 / 1.651 | 14.19 / 19.61 / 5.68 | 153.96 / 155.62 / 1.7 | 1.422 → 0.755 | 0.0 | 0 |
| varchar newhot | 0.601 | 2.716 → 1.886 | 3.14 | 0.775 / 2.088 | 14.13 / 22.84 / 8.83 | 153.85 / 158.65 / 4.82 | 1.656 → 1.025 | 0.0 | 3 |
| int newhot | 0.414 | 1.945 → 1.185 | 2.86 | 0.57 / 1.376 | 14.2 / 19.07 / 5.01 | 153.9 / 155.66 / 1.76 | 1.330 → 0.709 | 0.0 | 4 |
| int tiny | 0.351 | 0.903 → 0.925 | 2.64 | 0.502 / 1.108 | 14.19 / 17.91 / 3.73 | 153.73 / 154.77 / 1.05 | 0.318 → 0.319 | 0.0 | 4 |
| int duplicate | 0.634 | 2.238 → 1.971 | 3.11 | 0.83 / 2.148 | 14.12 / 21.26 / 7.32 | 153.85 / 157.91 / 4.06 | 1.229 → 1.098 | 0.075 | 1 |
| varchar cluster | 0.908 | 3.993 → 2.557 | 2.81 | 1.122 / 2.769 | 14.07 / 23.54 / 9.47 | 153.88 / 159.97 / 6.21 | 2.574 → 1.510 | 0.077 | 6 |
| varchar scatter | 0.946 | 4.203 → 2.899 | 3.06 | 1.142 / 3.105 | 14.0 / 23.45 / 9.45 | 153.96 / 159.83 / 5.88 | 2.574 → 1.510 | 0.083 | 3 |
| bigint scatter | 0.668 | 3.155 → 1.947 | 2.92 | 0.865 / 2.142 | 14.05 / 18.93 / 4.94 | 153.98 / 156.62 / 2.64 | 2.105 → 1.069 | 0.081 | 5 |
| smallint reverse | 0.585 | 2.847 → 1.783 | 3.05 | 0.76 / 2.004 | 14.19 / 19.06 / 4.99 | 153.89 / 156.46 / 2.57 | 2.027 → 1.046 | 0.029 | 2 |
| lateral index | 0.452 | 2.591 → 1.535 | 3.40 | 0.621 / 1.749 | 14.13 / 19.47 / 5.53 | 153.88 / 155.96 / 2.13 | 1.988 → 1.011 | 0.028 | 0 |
| parameterized index | 0.343 | 1.722 → 1.459 | 4.26 | 0.525 / 1.633 | 14.12 / 19.49 / 5.37 | 153.84 / 156.24 / 2.4 | 1.045 → 0.933 | 0.025 | 0 |

Indexed repeats across int4, int8, UUID and varchar met 3× CPU in
22 of 24 pairs. The original LATERAL case used 41% less CPU and 49%
less allocation, but still took 3.40× C. The direct parameterized case
took 4.26× C. Overall 3× CPU passes rose from 23 to 66 of 132 and
three met 2×. All growth ratios met 2×, with a maximum of 0.871×.
The tiny sequential case rose 2.4% and repeated UUID rose 1.0%.

### Pipelined point reads after binding rescans

Repeat the 50,000-row prepared controls on separate cores with 8,192
reads per sample at pipeline depth 32. Use two runs in each order.
Each row reports median server CPU in µs/read for both revisions,
the final ratio of medians, final maximum ready / peak / growth in
MiB and 3× CPU passes out of 12. All warmed index checks passed.

| Case | C CPU before → after | Lisp CPU before → after | CPU × | C RSS | Lisp RSS | Pass before → after |
|---|---:|---:|---:|---:|---:|---:|
| int4 hit | 5.312 → 5.108 | 15.826 → 15.271 | 2.99 | 14.43 / 27.82 / 13.44 | 154.05 / 160.58 / 6.53 | 6 → 7 |
| int4 miss | 4.062 → 3.897 | 12.543 → 12.289 | 3.15 | 14.43 / 27.82 / 13.44 | 154.05 / 160.61 / 6.56 | 4 → 4 |
| int8 hit | 5.004 → 4.872 | 15.656 → 15.864 | 3.26 | 14.51 / 28.23 / 13.73 | 154.05 / 163.38 / 9.39 | 4 → 1 |
| int8 miss | 3.806 → 3.865 | 12.411 → 12.482 | 3.23 | 14.51 / 28.23 / 13.73 | 154.05 / 163.43 / 9.44 | 0 → 0 |
| uuid hit | 5.529 → 5.095 | 17.038 → 16.952 | 3.33 | 14.31 / 31.44 / 17.25 | 154.06 / 169.64 / 15.66 | 6 → 1 |
| uuid miss | 4.933 → 4.422 | 14.072 → 14.303 | 3.23 | 14.31 / 31.44 / 17.25 | 154.06 / 169.64 / 15.66 | 9 → 3 |
| varchar(127) hit | 6.824 → 6.427 | 16.463 → 16.334 | 2.54 | 14.25 / 49.5 / 35.31 | 154.12 / 205.84 / 51.86 | 12 → 12 |
| varchar(127) miss | 5.932 → 5.46 | 13.531 → 13.859 | 2.54 | 14.25 / 49.5 / 35.31 | 154.12 / 205.84 / 51.87 | 12 → 12 |
| text hit | 6.175 → 5.724 | 17.815 → 18.841 | 3.29 | 14.38 / 49.67 / 35.36 | 154.13 / 206.48 / 52.35 | 7 → 0 |
| text miss | 5.2 → 4.911 | 14.834 → 15.61 | 3.18 | 14.38 / 49.67 / 35.36 | 154.13 / 206.49 / 52.36 | 9 → 1 |

CPU passes fell from 69 to 41 of 120. One pair met 2× CPU. All 120
growth pairs met 2× with a maximum of 1.486×. Both reference and Lisp
CPU changed across runs. For example, text hit CPU rose 5.8% in Lisp
and fell 7.3% in C. Track these regressions separately from join gains.

As a control, switch just `make-select-index-scan-iterator` inside
each running Lisp server. Alternate four batches per version in balanced
order with 12,000 reads per batch. A first version captured a LIMIT
counter even on ordinary point reads, adding 30–37 bytes/read. Giving
only limited rescans their own pull wrapper brought the final differences
to −5 through +2 bytes/read. Same-server median CPU changed by −2.76%
to +2.27%. These swaps do not establish the cause of the fresh-server
pass decline.

The final x86-64 run passed strict compilation, 994 selected tests,
1,177 legacy checks, 1,102 comparisons with C, crash replay of 6,206
rows and 19 integration suites including parking, physical replay and
shutdown. The indexed comparison fixture runs ANALYZE and asserts an
index scan for each of five key types. Its first unanalysed trial chose
a sequential scan. The archived runs also include an early REPL probe
that misread a direct index node as a subquery, corrected before timing
the new code. Commands, patches and logs occupy 5.3 MiB in
`../pg-ha-artifacts/pg-rescan.Zrynw0` after RAM disk teardown.

## Reusing B-tree match offsets and transferring TID ownership

As in PostgreSQL's `_bt_binsrch` in `nbtsearch.c`, the high bound
identifies the first candidate. Retain the checked value offset and
count when that candidate compares equal. Start the remaining leaf
or separator walk one slot later. A hole during the search still
requires a linear walk. A cursor now hands out its own detached TID
pairs. Only cloning copies the unread pairs. A disabled statement
snapshot test hook also skips its mutex.

Repeat the preceding depth-32 prepared reads in both orders, three
samples each, on CPU 6 with clients on CPU 10. Each sample has 8,192
reads over 50,000 rows. The table shows final median server CPU in
µs/read, maximum absolute RSS and maximum growth from ready in MiB,
and pairs meeting 3× CPU. Peak and growth maxima can differ by run.

| Probe | C CPU | Lisp CPU | Ratio | C peak / growth | Lisp peak / growth | Pass / 6 |
|---|---:|---:|---:|---:|---:|---:|
| int4 hit | 4.81 | 19.06 | 3.96 | 27.75 / 13.38 | 160.66 / 6.68 | 0 |
| int4 miss | 3.75 | 12.50 | 3.33 | 27.75 / 13.38 | 160.69 / 6.72 | 0 |
| int8 hit | 4.85 | 15.41 | 3.18 | 28.03 / 13.79 | 163.41 / 9.42 | 0 |
| int8 miss | 3.81 | 12.19 | 3.20 | 28.03 / 13.79 | 163.45 / 9.45 | 0 |
| UUID hit | 4.85 | 17.13 | 3.54 | 31.57 / 17.12 | 168.87 / 14.75 | 0 |
| UUID miss | 4.22 | 14.31 | 3.39 | 31.57 / 17.12 | 168.89 / 14.76 | 0 |
| varchar(127) hit | 7.58 | 17.31 | 2.28 | 49.49 / 35.31 | 205.73 / 51.61 | 4 |
| varchar(127) miss | 5.55 | 13.75 | 2.48 | 49.49 / 35.31 | 205.73 / 51.61 | 6 |
| text hit | 5.89 | 18.47 | 3.14 | 49.48 / 35.17 | 206.38 / 52.29 | 1 |
| text miss | 5.02 | 15.17 | 3.02 | 49.48 / 35.17 | 206.39 / 52.29 | 3 |

Point CPU passes fell from 38 to 14 of 60. The eight original join
cases fell from 21 to 18 of 48, and eight repeat and late-key controls
rose from 35 to 38 of 48. The parameterized join measured 1.525 ms
against 0.339 ms and LATERAL 1.511 ms against 0.450 ms. Maximum
absolute join RSS including allocation samples was 23.47 MiB for C
and 160.09 MiB for Lisp.
All 156 final RSS growth pairs met 2×, with a worst ratio of 1.487×.
Five CPU pairs met 2×.

Both engines varied across fresh starts. UUID hit medians changed
from 6.38 to 4.85 µs in C and 16.91 to 17.13 µs in Lisp. Alternating
the six changed functions within each live server gave −2.19% to
+2.60% median CPU change for points and −3.45% to +1.65% for joins.
Use four 12,000-read batches per version and eight 45-query batches
per join version. Hits saved 14–17 bytes each, misses changed by at
most one byte, and the duplicate join saved 32,603 bytes per query.
The allocation reduction is repeatable. A CPU gain remains unproven.

Strict compilation, 994 selected tests, 32 cursor detachment tests,
1,177 legacy checks, 1,102 comparisons with C, replay of 6,206 rows,
concurrent DELETE and VACUUM during the snapshot pause and 19
integration suites passed. Normal reads no longer took the pause
mutex. See `../pg-ha-artifacts/pg-point-search.jEnJvo` for the
3.6 MiB archive including commands, source deltas, compressed logs
and per-case tables in `point.txt`, `finalorig.txt` and `finalextra.txt`.

## Reusing the terminal projection on prepared index scans

Like PostgreSQL's `PortalStart` and `PortalRunSelect` in `pquery.c`,
keep the running scan with the portal. A reusable single-table plan
can now share its canonical row reader, source identity and single
column projection. Each Execute that opens a scan validates its exact
equality path and parameter width. The cursor, row scratch, snapshot
and visibility cache remain private. A residual predicate, unsuitable
parameter, instrumentation or origin capture uses the ordinary plan.

Start a fresh image for the changed statement cache and execution
structure layouts. A subsequent code reload replaces the reader builder.
The next Bind rejects the old entry and plans again. A live reload
test retained the prepared statement and verified a new reader and
correct results on the same connection.

Use the preceding five-type point protocol with 50,000 rows, 8,192
reads per sample and three samples in each order. The pipeline has
depth 32 with 127-character ASCII string keys. The serial holdout has
19–127 character keys containing two-, three- and four-byte Unicode
characters. The table shows final median CPU in µs/read for C and
Lisp, the ratio of medians and the count meeting 3× in six pairs.

| Probe | Pipeline C / Lisp | Ratio | Pass | Serial C / Lisp | Ratio | Pass |
|---|---:|---:|---:|---:|---:|---:|
| int4 hit | 5.05 / 15.83 | 3.13 | 0 | 19.96 / 64.39 | 3.23 | 3 |
| int4 miss | 3.84 / 12.39 | 3.23 | 0 | 18.44 / 50.57 | 2.74 | 3 |
| int8 hit | 5.28 / 15.55 | 2.94 | 3 | 21.00 / 58.11 | 2.77 | 6 |
| int8 miss | 3.94 / 12.33 | 3.13 | 3 | 21.57 / 45.30 | 2.10 | 6 |
| UUID hit | 6.16 / 16.40 | 2.66 | 6 | 19.56 / 65.68 | 3.36 | 2 |
| UUID miss | 5.56 / 13.67 | 2.46 | 6 | 18.73 / 52.44 | 2.80 | 3 |
| varchar(127) hit | 5.88 / 17.80 | 3.03 | 3 | 23.33 / 63.94 | 2.74 | 3 |
| varchar(127) miss | 5.04 / 14.53 | 2.88 | 4 | 21.29 / 52.85 | 2.48 | 6 |
| text hit | 6.12 / 17.64 | 2.88 | 3 | 24.19 / 67.36 | 2.79 | 5 |
| text miss | 5.07 / 14.76 | 2.91 | 5 | 20.29 / 56.42 | 2.78 | 6 |

Pipeline passes improved from 18 to 33 of 60. Serial passes fell
from 47 to 43 of 60. The original eight join cases fell from 21 to
10 of 48, and repeat and late-key controls rose from 34 to 36 of 48.
The direct parameterized join measured 4.34× and LATERAL 3.34×.
Three of 216 CPU pairs met 2×. All 216 RSS growth pairs met 2×
with a maximum of 1.486×. Across point samples absolute peaks were
49.68 MiB C and 206.47 MiB Lisp, with maximum growth 35.43 and
52.43 MiB. Joins including allocation samples peaked at 23.66 and
160.56 MiB with growth of 9.47 and 6.75 MiB.

A trace confirmed 500 uses of the layout across the five key types.
Switching just the reader on a single cached plan per type saved
1.16–5.71% CPU in all ten hit and miss cases. Four 12,000-read batches
per mode saved 157–240 bytes per hit and 126–129 per miss. The first
toggle attempt stopped when the catalog generation advanced from 3
to 4. Disable autovacuum on the disposable table for that control
and the reload probe only. Paired timings retain ordinary settings.

Strict compilation, 995 selected tests, 32 cursor tests, 1,177 legacy
checks, 1,102 comparisons with C, crash replay of 6,206 rows and 19
integration suites passed. The portal test suspends a warm scan across
a differently keyed probe, a bigint outside the smallint domain and
a NULL before consuming the exact remaining rows. Commands, patches
and logs occupy 3.2 MiB in `../pg-ha-artifacts/pg-owner.hO3tke`.
See `stable.txt`, `point.txt`, `hold.txt`, `finalorig.txt` and
`finalextra.txt` in the archived run for per-case results.

## Backend query generations for deferred cancellation

PostgreSQL clears idle cancellations in ProcessInterrupts in
`src/backend/tcop/postgres.c`. In pg-lisp a deferred request can outlive
the command it targeted. Capture the backend and its active generation
under the admission lock and check both at delivery. Advancing a local
integer removes the shared hash lookup and token allocation on every
command. The backend structure changed, so start a fresh image.

For 1,024 prepared int4 hits, Linux process I/O counters showed 2,048
reads at depth one and 1,056 at depth 32. Both depths used 1,024 writes
and zero disk bytes. The kernel denied attaching strace. In a separate
control with no cancellation traffic, alternate the old and new begin
and end functions on one server for four 12,000-read batches each.
Allocation fell 44–51 bytes per lookup. CPU ranged from 5.35% faster
on int4 misses to 7.17% slower on text misses.

Fresh-server median CPU in microseconds per lookup, C followed by Lisp.
Pass counts are out of six paired samples at 3×. Serial controls use
mixed widths and multibyte strings.

| Probe | Pipeline C / Lisp | Ratio | Pass | Serial C / Lisp | Ratio | Pass |
|---|---:|---:|---:|---:|---:|---:|
| int4 hit | 4.946 / 16.93 | 3.42 | 2 | 26.079 / 56.599 | 2.17 | 5 |
| int4 miss | 3.72 / 13.369 | 3.59 | 0 | 18.336 / 53.024 | 2.89 | 3 |
| int8 hit | 5.137 / 16.21 | 3.16 | 2 | 20.391 / 62.292 | 3.05 | 3 |
| int8 miss | 4.083 / 12.34 | 3.02 | 2 | 19.11 / 51.666 | 2.7 | 5 |
| uuid hit | 5.541 / 15.569 | 2.81 | 4 | 22.131 / 59.559 | 2.69 | 3 |
| uuid miss | 4.937 / 13.606 | 2.76 | 5 | 20.682 / 52.123 | 2.52 | 6 |
| varchar(127) hit | 5.69 / 16.291 | 2.86 | 6 | 22.845 / 58.364 | 2.55 | 6 |
| varchar(127) miss | 4.987 / 13.95 | 2.8 | 5 | 22.049 / 48.305 | 2.19 | 6 |
| text hit | 6.577 / 18.73 | 2.85 | 4 | 26.023 / 63.588 | 2.44 | 6 |
| text miss | 6.342 / 15.804 | 2.49 | 3 | 23.724 / 55.499 | 2.34 | 6 |

Against the starting snapshot, pipeline passes stayed at 33/60,
serial passes fell from 55 to 49/60 and joins rose from 53 to 55/96.
Direct parameterized probes used 0.333 / 1.514 ms and LATERAL used
0.448 / 1.547 ms. Overall CPU passes fell from 141 to 137/216 with
five at 2×. All growth pairs met 2×, with a maximum ratio of 1.477×.
The maxima below are independent across runs and include the separate
join allocation samples.

| Group | Engine | Ready MiB | Peak MiB | Growth MiB |
|---|---|---:|---:|---:|
| Points | C | 14.49 | 49.50 | 35.31 |
| Points | Lisp | 154.20 | 206.09 | 52.04 |
| Joins | C | 14.19 | 23.60 | 9.47 |
| Joins | Lisp | 154.08 | 160.38 | 6.61 |

Strict compilation, 996 selected tests, 96 physical and admission tests,
1,177 legacy checks, 1,102 comparisons with C, crash replay of 6,206 rows
and 21 integration suites passed. The integration harness used Python
stand-ins for the control and stalled-startup clients. The archived
commands, patches and logs occupy 3.0 MiB in
`../pg-ha-artifacts/pg-socket.WVl0eZ`. See `swap.txt`, `point.txt`,
`hold.txt`, `finalorig.txt` and `finalextra.txt` for the individual runs.

## Reuse B-tree page counts during binary search

Like `_bt_binsrch` in `src/backend/access/nbtree/nbtsearch.c`, use one
line pointer count for the page. The caller passes the count separately
from the exclusive upper bound because a search can cover a subrange.
The comparison yields −1, 0, 1 or NIL for a hole. Declaring that range
removed three generic numeric calls from the compiled bound update.
SBCL emitted 2,862 bytes for the function, down from 3,005. Reload the
whole B-tree file under the admission gate to update all callers together.

On one server per workload, alternate the original and new branch and
leaf searches in eight batches, four per version. All seven indexed
joins used 2.13–6.93% less median server CPU. The tiny sequential control
ran 4.80% slower. Point CPU varied from 6.94% faster to 1.38% slower,
with allocation differences within four bytes per lookup.

Fresh-server median CPU in microseconds per lookup, C followed by Lisp.
Pass counts are out of six paired samples at 3×. Serial controls use
mixed widths and multibyte strings.

| Probe | Pipeline C / Lisp | Ratio | Pass | Serial C / Lisp | Ratio | Pass |
|---|---:|---:|---:|---:|---:|---:|
| int4 hit | 4.993 / 14.552 | 2.91 | 6 | 23.545 / 53.3 | 2.26 | 6 |
| int4 miss | 3.883 / 11.849 | 3.05 | 1 | 19.396 / 44.316 | 2.28 | 6 |
| int8 hit | 4.933 / 15.412 | 3.12 | 2 | 21.284 / 57.344 | 2.69 | 5 |
| int8 miss | 3.754 / 12.508 | 3.33 | 0 | 18.764 / 46.994 | 2.5 | 6 |
| uuid hit | 5.259 / 15.587 | 2.96 | 4 | 23.184 / 62.204 | 2.68 | 5 |
| uuid miss | 4.609 / 12.95 | 2.81 | 6 | 21.255 / 53.443 | 2.51 | 6 |
| varchar(127) hit | 6.657 / 16.388 | 2.46 | 6 | 22.424 / 65.479 | 2.92 | 4 |
| varchar(127) miss | 5.562 / 13.593 | 2.44 | 6 | 20.828 / 54.659 | 2.62 | 6 |
| text hit | 7.329 / 17.965 | 2.45 | 6 | 24.725 / 64.187 | 2.6 | 6 |
| text miss | 6.118 / 15.044 | 2.46 | 6 | 21.683 / 55.321 | 2.55 | 6 |

Pipeline CPU passes rose from 30 to 43/60 and serial from 49 to 56/60.
Join passes fell from 53 to 47/96. Direct parameterized probes moved
from 0.338 / 1.516 ms to 0.343 / 1.498 ms and LATERAL moved from
0.449 / 1.491 ms to 0.458 / 1.524 ms. The ratios also reflect movement
in the C baseline. For example, pipelined text hits went from
6.372 / 17.721 to 7.329 / 17.965 µs. Overall 146/216 CPU pairs met
3×, up from 132, with five at 2×. All growth pairs met 2×, peaking at
1.496×. Independent maxima include join allocation samples.

| Group | Engine | Ready MiB | Peak MiB | Growth MiB |
|---|---|---:|---:|---:|
| Points | C | 14.49 | 49.68 | 35.31 |
| Points | Lisp | 154.25 | 206.67 | 52.42 |
| Joins | C | 14.20 | 23.57 | 9.60 |
| Joins | Lisp | 154.07 | 160.32 | 6.54 |

Strict compilation, 996 selected tests, 96 physical and admission tests,
1,177 legacy checks, 1,102 comparisons with C, crash replay of 6,206 rows
and 21 integration suites passed. As in the preceding run, Python handled
the control and stalled-startup client calls. The archive at
`../pg-ha-artifacts/pg-search.1gH8HO` holds 3.0 MiB of commands, patches
and logs. Use `dcdis` for the baseline disassembly after a launcher error
in `dcdumpbase`. See `swap.txt`, `jswap.txt`, `point.txt`, `hold.txt`,
`finalorig.txt` and `finalextra.txt` for per-case results.

## Heap visibility state for indexed probes and fixed-width batches

As in `heap_hot_search_buffer` in `src/backend/access/heap/heapam_indexscan.c`,
test the candidate tuple against the scan snapshot before returning it.
The previous iterator created a fresh visibility reader per heap page.
Tracing one direct or LATERAL join counted 546 readers called once.
Scattered smallint, bigint and varchar joins each had 690. A duplicate
join instead used 684 readers three times each.

The index iterator now allocates visibility state on its first successful
page acquisition and resets it before reading each replacement page.
The common check always tests invalid xmin first and reads the current
tuple's infomask. Reuse requires the same raw insertion XID and epoch
reference, no current writer XID and no deleting XID. Sequential readers
share the check. Fixed-width hash batches use page-local state with
dynamic extent and retain their existing committed-transaction cell.

Deferring the reader until the second tuple lost the first status lookup
and cost 9.88% CPU on duplicate joins. Capturing the fields individually
added 45–51 bytes per miss. Grouping them and using direct slot access
removed two generic writes in SBCL disassembly. On the final version,
alternating old and new iterators on the same server saved 60–68 bytes
per hit, with misses within two bytes. Duplicate CPU changed by +0.36%.
The direct and LATERAL joins allocated 889 and 966 kB per execution,
down 35 kB each in fresh-server samples.

Fresh-server median CPU in microseconds per lookup, C followed by Lisp.
Pass counts are out of six paired samples at 3×.

| Probe | Pipeline C / Lisp | Ratio | Pass | Serial C / Lisp | Ratio | Pass |
|---|---:|---:|---:|---:|---:|---:|
| int4 hit | 5.986 / 14.377 | 2.4 | 6 | 20.686 / 55.255 | 2.67 | 6 |
| int4 miss | 4.469 / 11.532 | 2.58 | 6 | 18.354 / 47.645 | 2.6 | 4 |
| int8 hit | 5.161 / 15.226 | 2.95 | 4 | 19.469 / 60.629 | 3.11 | 2 |
| int8 miss | 4.208 / 11.999 | 2.85 | 3 | 16.784 / 51.069 | 3.04 | 3 |
| uuid hit | 5.091 / 16.851 | 3.31 | 2 | 19.801 / 60.956 | 3.08 | 3 |
| uuid miss | 4.493 / 13.74 | 3.06 | 3 | 21.035 / 53.406 | 2.54 | 3 |
| varchar(127) hit | 5.941 / 19.084 | 3.21 | 3 | 25.813 / 57.294 | 2.22 | 6 |
| varchar(127) miss | 5.085 / 15.961 | 3.14 | 3 | 23.906 / 49.816 | 2.08 | 6 |
| text hit | 5.806 / 20.768 | 3.58 | 3 | 24.572 / 60.639 | 2.47 | 6 |
| text miss | 5.012 / 16.849 | 3.36 | 3 | 21.253 / 49.838 | 2.34 | 6 |

Pipeline passes fell from 38 to 36/60, serial rose from 36 to 45/60,
and indexed joins and controls fell from 59 to 52/96. Direct probes
moved from 0.341 / 1.448 ms to 0.330 / 1.463 ms and LATERAL from
0.446 / 1.483 ms to 0.446 / 1.531 ms. Overall CPU passes stayed at
133/216 with six at 2×. All 216 growth pairs met 2×.

The independent spill sweep uses `t/hash-join-fixed-width.py` fixtures
with 100,000 rows per side and 64 KiB work memory. Two fresh server
pairs per type ran in opposite orders on CPU 6 with clients on CPU 10.
Each checked the hash plan and result, warmed once and timed three
batches of seven joins. A fourth batch measured allocation and GC.
Times are medians in ms per join, C followed by Lisp. Spill bytes are
the Lisp plan's writes per join, equal to bytes read.

| Key | Prior CPU | Final CPU | Ratio | Lisp CPU saved | Final elapsed | Spill bytes |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 18.358 / 21.871 | 18.44 / 18.771 | 1.018 | 14.2% | 18.863 / 19.215 | 1600000 |
| int8 | 19.731 / 25.912 | 19.676 / 23.499 | 1.194 | 9.3% | 20.075 / 24.003 | 3200000 |
| float4 | 19.316 / 22.21 | 19.178 / 19.142 | 0.998 | 13.8% | 19.696 / 19.576 | 1600000 |
| float8 | 20.034 / 27.37 | 20.568 / 24.752 | 1.203 | 9.6% | 21.057 / 25.16 | 3200000 |
| date | 18.462 / 21.536 | 18.453 / 18.678 | 1.012 | 13.3% | 18.868 / 19.09 | 1600000 |
| time | 19.716 / 26.368 | 19.681 / 24.419 | 1.241 | 7.4% | 20.105 / 24.848 | 3200000 |
| timestamp | 19.858 / 26.326 | 20.022 / 23.511 | 1.174 | 10.7% | 20.451 / 23.933 | 3200000 |
| timestamptz | 19.724 / 26.491 | 19.716 / 23.748 | 1.205 | 10.4% | 20.184 / 24.178 | 3200000 |
| interval | 20.624 / 27.065 | 20.782 / 24.373 | 1.173 | 9.9% | 21.184 / 24.77 | 2000000 |

All 54 spill pairs met 2× CPU and 3× growth. Growth met 2× on 51/54,
down from 53/54, with a maximum of 2.031×. The per-type allocation
means increased by 18–36 kB to 1.58–2.09 MB per join. Mean GC CPU
ranged from 0 to 0.218 ms. Independent RSS maxima include the separate
allocation batches.

| Group | Engine | Ready MiB | Peak MiB | Growth MiB |
|---|---|---:|---:|---:|
| Points | C | 14.50 | 49.68 | 35.17 |
| Points | Lisp | 154.16 | 205.84 | 51.95 |
| Indexed joins and controls | C | 14.19 | 23.68 | 9.54 |
| Indexed joins and controls | Lisp | 153.95 | 160.38 | 6.57 |
| Fixed-width spill | C | 14.19 | 32.13 | 18.07 |
| Fixed-width spill | Lisp | 154.15 | 187.41 | 33.63 |

Strict compilation, 997 selected tests, 96 physical and admission tests,
1,177 legacy checks, 1,102 comparisons with C, crash replay of 6,206 rows
and 21 integration suites passed. Tests place an invalid tuple after a
visible tuple with the same xmin on both index and fixed-width paths.
The integration harness used Python for the control and stalled-startup
clients. Only the state docstring changed after the final code snapshot.
The 5.7 MiB archive at `../pg-ha-artifacts/pg-visible.GKk4n3` includes
the intermediate trials and final DD5 scripts. See `swap.txt`, `jswap.txt`,
`point.txt`, `hold.txt`, `finalorig.txt`, `finalextra.txt` and `fixed.txt`.

## Stack allocation for fixed-width visibility state

PostgreSQL's `page_collect_tuples` in `src/backend/access/heap/heapam.c`
keeps its batch MVCC state local to the page walk. The Lisp walkers
declared dynamic extent, but SBCL still called the out-of-line constructor.
Proclaiming the constructor inline before its structure definition removed
that call from all three walkers. Across 25,000, 100,000 and 400,000 empty
page visits, int4, int8 and interval each went from about 32 bytes per page
to zero measured allocation. Sequential readers and index iterators retain
ordinary heap state across calls.

Repeat the preceding 100,000-row spill comparison with the same CPU pins,
plans, paired counts and separate allocation batches. CPU and elapsed
columns show median ms per execution for C / Lisp. Allocation columns give
Lisp bytes per join, rounded independently. All 54 pairs met 2× CPU and
3× growth. The highest CPU ratio was 1.286×. Growth met 2× in 48/54,
down from 53/54, with a maximum of 2.087×. The consistent gain was
allocation. Median CPU moved in both directions.

| Key | Prior CPU | Final CPU | Ratio | Final elapsed | Allocation before → after | Bytes saved |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 18.4 / 18.916 | 18.41 / 18.889 | 1.026 | 18.862 / 19.344 | 1988447 → 1955081 | 33366 |
| int8 | 19.527 / 24.09 | 19.833 / 24.128 | 1.217 | 20.204 / 24.571 | 2089890 → 2070703 | 19187 |
| float4 | 19.348 / 19.263 | 19.075 / 19.515 | 1.023 | 19.484 / 19.921 | 1995511 → 1953773 | 41738 |
| float8 | 20.213 / 25.688 | 19.861 / 24.996 | 1.259 | 20.215 / 25.393 | 2093239 → 2068175 | 25064 |
| date | 18.574 / 19.089 | 18.801 / 19.128 | 1.017 | 19.19 / 19.555 | 1980863 → 1955393 | 25470 |
| time | 19.931 / 24.375 | 19.97 / 24.381 | 1.221 | 20.348 / 24.844 | 2073861 → 2050637 | 23224 |
| timestamp | 19.69 / 24.064 | 20.453 / 24.626 | 1.204 | 20.926 / 25.031 | 2080022 → 2047673 | 32349 |
| timestamptz | 19.897 / 24.252 | 19.802 / 24.34 | 1.229 | 20.195 / 24.79 | 2076200 → 2048213 | 27987 |
| interval | 20.772 / 24.807 | 24.318 / 24.527 | 1.009 | 25.145 / 24.885 | 1576037 → 1542622 | 33415 |

The pipelined point control rose from 34 to 41/60 CPU passes and the
eight original join cases fell from 22 to 20/48. Direct indexed joins
took 0.344 / 1.460 ms and LATERAL 0.465 / 1.525 ms. All 108 growth
comparisons met 2×. These controls still miss the CPU goal.

## Storage, view and foreign-key regression sweeps

The following fresh-server results use the standard image on CPU 6,
client on CPU 10 and a 12 GiB noswap RAM disk. Allocation and GC runs
are separate from timing. RSS columns give independent maximum MiB
for C / Lisp, including setup above each engine's own ready baseline.

| Workload | Ready | Absolute peak | Growth | Worst growth ratio |
|---|---:|---:|---:|---:|
| Fixed-width spill | 14.20 / 183.81 | 32.14 / 205.97 | 18.20 / 34.16 | 2.087 |
| Pipeline points | 14.43 / 154.21 | 49.67 / 206.38 | 35.36 / 52.48 | 1.484 |
| Indexed joins and controls | 14.19 / 153.91 | 23.66 / 160.45 | 9.54 / 6.57 | 0.665 |
| Catalog, containment and rewrites | 14.44 / 154.06 | 29.86 / 162.97 | 15.50 / 9.01 | 0.724 |
| Views, 31 samples | 14.19 / 153.95 | 25.41 / 159.72 | 11.29 / 5.81 | 0.532 |
| Foreign keys | 14.27 / 153.98 | 20.68 / 160.00 | 7.89 / 6.11 | 0.813 |

All 33 storage pairs passed. Five catalog cases over 100 cycles each
met 2× CPU, including three autocommit pairs at 1.682–1.797×. Keep
backing-filesystem results separate. Maximum CPU for 400 containment
scans of 2,048 rows was 2.516× on nullable int2. The 36,000-row rewrites
peaked at 2.486× for text to int4. The shuffled int4 to int8 case
reached 2.382×. These results cover containment and rewrites independently
of scalar point probes.

Three sweeps of primary, ordered holdout and shuffled holdout views
used 12,000 rows and checked counts and plans. All 84 ratios of
nine-sample CPU medians met 3×. Another three sweeps at 31 samples
passed 84/84 CPU and 36/36 growth comparisons. Nested varchar counts
reached 2.938× and ordered varchar joins 2.690×. Individual CPU
pairs exceeded 3× in 26/756 and 101/2,604 samples respectively.
The largest 31-sample outlier was a UUID join at 7.04×.

Each of three foreign-key sweeps ran 22 isolated cases with nine
connections each. All 198 phase medians met 3× CPU, peaking at 2.470×,
and all 66 growth ratios met 2×. Float4 plain inserts measured
2.197×, 2.277× and 2.164×. Nullable composite inserts measured
1.667×, 1.544× and 1.485×. Of 1,782 individual pairs, 81 exceeded 3×,
including an int4 cascade at 39.35× (0.311 / 12.232 ms).

In separate instrumented repeats, all eight misses in 162 foreign-key
pairs coincided with GC. Seven of 20 misses in 496 view pairs recorded
GC. The other 13 were joins. Control reads bracket a slightly wider
window than statement CPU, so these observations cannot attribute
every outlier to GC. Preserve the individual samples alongside medians.

Strict compilation, 997 selected tests, 96 physical and admission tests,
1,177 legacy checks, 1,102 comparisons with C, crash replay of 6,206 rows
and 21 integration suites passed. Python handled control and stalled
startup client calls in the integration harness. The 3.3 MiB archive at
`../pg-ha-artifacts/pg-batch.EwWHSj` includes scripts, disassembly, plans
and logs. See `delta.txt`, `fixed.txt`, `point.txt`, `finalorig.txt`,
`storage.txt`, `views31.txt`, `raw31.txt`, `fk.txt` and `gc.txt`.

## Reusing closed index probes within a join

Like PostgreSQL's `ExecReScanIndexScan` in `nodeIndexscan.c`, the inner
scan refreshes its key for each outer row. The join keeps callbacks and
private scratch while each streaming probe gets a fresh registered SQL
iterator. Protected release drops the outer row, cursor and replay data
even on early LIMIT. Buffered or detached probes retire on close. A
changed snapshot or TOAST demand requires fresh setup. Restart the Lisp
image for the changed TID state layout.

The direct and LATERAL workloads each opened once and reopened 799 times.
Alternating old and new functions in the same server reduced median CPU
2.9–9.3% on all seven indexed joins. The tiny sequential control ran 5.9%
slower and never called the reopener. Ordinary point reads allocated
30–36 more bytes per lookup. Their CPU changes ranged from −5.8% to +2.3%.
The old functions in this comparison used the new structure layout.

Fresh servers ran both engine orders. Times below are median server CPU
in milliseconds per query. Allocation comes from separate instrumented
repeats and uses decimal kB per query.

| Join | C | Lisp before | Lisp after | After / C | Lisp kB before → after |
| --- | ---: | ---: | ---: | ---: | ---: |
| Direct | 0.347 | 1.458 | 1.361 | 3.92× | 889 → 417 |
| LATERAL | 0.452 | 1.487 | 1.400 | 3.10× | 967 → 429 |

| Paired trials | CPU ≤3× before | CPU ≤3× after | Growth ≤2× after |
| --- | ---: | ---: | ---: |
| Original joins | 26/48 | 34/48 | 48/48 |
| Repeated-key holdouts | 36/48 | 37/48 | 48/48 |
| Pipelined reads | 24/60 | 46/60 | 60/60 |
| Serial reads | 51/60 | 54/60 | 60/60 |

No revised CPU pair reached 2×. The repeated text and UUID joins still
measured 4.13× and 3.01×. The same-server results suggest that run
variation contributed to the large change in pipelined pass counts.
Peak RSS growth reached 1.47× C. Independent maxima in MiB for ready,
absolute peak and growth were 14.49 / 49.48 / 35.42 for C and
154.17 / 205.53 / 51.58 for Lisp, including allocation repeats.

Strict compilation, 998 selected cases, 96 physical and admission tests,
1,177 legacy checks, 1,102 comparisons with C, crash replay of 6,206 rows
and 21 integration suites passed. Python handled control and stalled
startup clients. The initial final-snapshot run omitted a test name
prefix and stopped during selection. The corrected run is `df3verifyok`.
The 12 GiB noswap tmpfs held active workloads, caches and logs. See
`../pg-ha-artifacts/pg-rescan.bPOn8N` for the 3.6 MiB archive including
`df3.patch`, `jswap.txt`, `swap.txt`, `finalorig.txt`, `finalextra.txt`,
`point.txt`, `hold.txt` and `maxima.txt`.

## Runtime keys and transaction status across index probes

Bind the admitted outer column and index types once per join. Like
`ExecIndexEvalRuntimeKeys` in `nodeIndexscan.c`, each probe reads the
current outer row. Both paths use the same representation and integer
width checks. The encoder consumes a stack-allocated singleton list and
returns owned bytes. Start a fresh Lisp image for the TID state and
rescan layout changes.

The join bound one reader for 800–838 probes with no generic key calls.
Alternating functions on one server saved 25.6–27.6 kB per indexed join.
CPU ranged from 2.75% faster to 0.68% slower. Profiling this intermediate
build found 550 CLOG calls for 28 XIDs in both direct and LATERAL joins.
Of 546 inner heap acquisitions, 519 repeated the previous block. Scattered
bigint probes repeated just 28 of 690, yet made 694 calls for 24 XIDs.

The final build counts page acquisitions across same-snapshot reopens.
After eight acquisitions it keeps the existing full-XID cache until the
join replaces or retires the probe. As in PostgreSQL's `TransactionLogFetch`
in `transam.c`, only final statuses qualify. Page-local visibility still
resets and every tuple must pass the snapshot check. Direct and LATERAL
calls fell to 35, scattered calls to 31. Alternating the cache change
alone saved 12.2–16.8% CPU on all seven indexed cases at a cost of
0.9–2.6 kB per join. The sequential control ran 3.7% slower.

Fresh servers ran both engine orders. Times are median server CPU in
milliseconds per query. Allocation uses separate instrumented repeats.

| Join | C | Lisp before | Lisp after | After / C | Lisp kB before → after | CPU ≤3× |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Direct | 0.348 | 1.363 | 1.193 | 3.430× | 417 → 392 | 0/6 |
| LATERAL | 0.457 | 1.417 | 1.165 | 2.549× | 429 → 405 | 6/6 |
| Reverse smallint | 0.579 | 1.599 | 1.357 | 2.341× | 416 → 392 | 6/6 |
| Scattered bigint | 0.666 | 1.891 | 1.545 | 2.321× | 446 → 421 | 6/6 |
| Scattered varchar | 0.959 | 2.682 | 2.397 | 2.499× | 888 → 863 | 6/6 |

| Paired trials | CPU ≤3× before | CPU ≤3× after | Growth ≤2× after |
| --- | ---: | ---: | ---: |
| Original joins | 34/48 | 40/48 | 48/48 |
| Repeated-key holdouts | 36/48 | 38/48 | 48/48 |
| Pipelined reads | 36/60 | 32/60 | 60/60 |
| Serial reads | 40/60 | 37/60 | 60/60 |

Only 10/216 final CPU pairs met 2×. The point-read regression needs
further isolation. Alternating the key and scan functions while keeping
the current TID state showed −4.1% to +6.1% CPU and allocation deltas
within four bytes per lookup. Int4 misses and text hits and misses
were slower. Repeated text measured 4.31× C and repeated UUID 2.98×.
Short UTF-8 decoding led the intermediate text profile at 14.4%.
B-tree lower-bound search led final indexed profiles at 9.5–16.8%.

Maximum paired RSS growth was 1.48× C. Independent maxima in MiB for
ready, absolute peak and growth including allocation repeats were
14.49 / 49.85 / 35.36 for C and 154.11 / 206.28 / 52.21 for Lisp.

Strict compilation, 1,000 selected cases, 96 physical and admission tests,
1,177 legacy checks, 1,102 comparisons with C, crash replay of 6,206 rows
and 21 integration suites passed. Python handled control and stalled
startup clients. The 4.6 MiB archive at `../pg-ha-artifacts/pg-key.T6sHLX`
includes `dg3.patch`, `jswap3.txt`, `pswap3.txt`, `finalorig3.txt`,
`finalextra3.txt`, `point3.txt`, `hold3.txt`, profiles and counts.

## Reusing the inner row across index probes

Keep one decode vector per bound join scan. Both the canonical and
general decoders can write into it. The general decoder initializes all
slots to SQL NULL before reading the tuple. Join assembly copies slots
and memo admission copies retained rows. Close clears the vector, so a
later memo hit cannot keep an earlier wide row alive. Reopened probes
reuse the visibility record and reset page-local fields on acquisition.
EOF and page switches check the actual handle for a pin. Validation can
fail after pinning but before recording a block number.

### Search experiments

PostgreSQL's `_bt_binsrch` selects its comparison threshold outside the
loop. Trying this here reduced generated code from 2,862 to 2,576 bytes
without a consistent CPU benefit. Splitting by page and key type grew
the function to 5,479 bytes. A checked slot prediction saved 4.5% and
6.9% on regular direct and LATERAL inputs but gave little improvement
on independently sampled keys. A wider neighborhood slowed shuffled
bigint by 4.9%. All these B-tree experiments were removed.

### Results

On one server per case, alternate the two scan and binder implementations
for eight batches. The final implementation saved 17.8–99.7 kB per
indexed join. On six independent cases with irregular gaps, including
reverse order, duplicates and two shuffled orders, savings were
21.6–96.9 kB. CPU ranged from −0.72% to +2.49% on the original indexed
cases and −1.50% to +2.83% with irregular keys. The sequential control
ran 4.28% slower. Treat this as an allocation improvement.

Fresh servers ran both engine orders. Times are median server CPU in
milliseconds per query. Allocation uses separate instrumented repeats.

| Join | C before → after | Lisp before → after | Final ratio | Lisp kB before → after |
| --- | ---: | ---: | ---: | ---: |
| Direct | 0.427 → 0.346 | 1.141 → 1.129 | 3.261× | 393 → 349 |
| LATERAL | 0.440 → 0.453 | 1.178 → 1.189 | 2.624× | 405 → 388 |

| Paired trials | CPU ≤3× before | CPU ≤3× after | Growth ≤2× after |
| --- | ---: | ---: | ---: |
| Original joins | 41/48 | 40/48 | 48/48 |
| Repeated-key holdouts | 39/48 | 37/48 | 48/48 |
| Pipelined reads | 25/60 | 23/60 | 60/60 |
| Serial reads | 56/60 | 32/60 | 60/60 |

Only 12/216 final CPU pairs met 2×. Direct joins missed all six pairs
despite the lower Lisp median. Repeated text and UUID reached 4.04×
and 3.03×. Serial text hits went from 23.634 / 68.049 µs to
19.694 / 69.406 µs (C / Lisp). Alternating functions on one server
showed −1.01% to +4.08% CPU across serial reads and −2.74% to +2.43%
at depth 32. Allocation varied by at most eight bytes per read. The
serial pass-count decrease remains unresolved.

Worst paired RSS growth was 1.49× C. Independent maxima in MiB for
ready, absolute peak and growth including allocation repeats were
14.50 / 49.87 / 35.37 for C and 154.20 / 206.35 / 52.32 for Lisp.

Strict compilation, 1,000 selected cases, 96 physical and admission tests,
1,177 legacy checks, 1,102 comparisons with C, crash replay of 6,206 rows
and 21 integration suites passed. Python handled control and stalled
startup clients. Untimed final verification overlapped an earlier
integration run. Timed runs were serial. The 5.1 MiB archive at
`../pg-ha-artifacts/pg-search.eUxOS1` includes `dh4.patch`, `jswap4.txt`,
`irregular4.txt`, `pswap4.txt`, `hswap4.txt`, `finalorig4.txt`,
`finalextra4.txt`, `point4.txt`, `hold4.txt` and `maxima4.txt`.

## Prepared equality keys across portal executions

Following PostgreSQL's `ExecReScanIndexScan`, bind the invariant part of
a single-column equality once. A warm portal checks that the table,
columns and admitted path still match, then checks its parameter against
the indexed width. The streaming iterator keeps that value until first
pull. NULL, overflow and changed paths retain the ordinary filter.

With server and client on CPUs 6 and 10, 16,384 serial int4 hits took
22.55–23.64 µs of server CPU in C and 59.58–59.67 µs in Lisp. Both
backends switched context about once per request. Neither showed disk
I/O. At depth 32 the ranges were 5.66–5.93 and 15.13–15.22 µs.
Alternating the original and revised functions in one Lisp process
saved 11–22 bytes per read across five types, hits and misses. Median
CPU changes ranged from −4.04% to flat serially and −3.91% to +1.43%
at depth 32. Pipelined text hits were the slowest relative change.

Fresh processes with both engine orders gave these server CPU results.
The last column counts individual pairs meeting 3×. The serial holdout
varied string lengths from 19 to 127 and included multibyte characters.

| Workload | Median C | Median Lisp | Ratio | Before → after |
|---|---:|---:|---:|---:|
| Depth 32, int4 hit | 5.460 µs | 14.193 µs | 2.60× | 5 → 5 of 6 |
| Depth 32, int8 miss | 3.759 µs | 12.458 µs | 3.31× | 0 → 0 of 6 |
| Depth 32, text miss | 5.059 µs | 18.747 µs | 3.71× | 4 → 0 of 6 |
| All depth 32 | | | | 27 → 29 of 60 |
| Serial varchar miss | 19.314 µs | 59.143 µs | 3.06× | 4 → 4 of 6 |
| All serial | | | | 51 → 51 of 60 |
| Direct indexed join | 0.343 ms | 1.135 ms | 3.31× | 0 → 0 of 6 |
| LATERAL indexed join | 0.456 ms | 1.164 ms | 2.55× | 6 → 6 of 6 |
| All original joins | | | | 40 → 40 of 48 |
| Irregular joins | | | | 38 → 38 of 48 |

Overall 158/216 met 3× CPU and 22 met 2×. All met 2× RSS growth,
with a worst ratio of 1.49×. Independent maxima in MiB for ready,
absolute peak and growth including allocation repeats were
14.50 / 49.69 / 35.43 for C and 154.09 / 206.30 / 52.30 for Lisp.
Repeated text joins still took 4.16× C. The serial baseline itself
recovered from the prior 32/60, so the change cannot explain that gain.
Pipelined text fell from 7/12 to 1/12. Lisp hit and miss medians rose
from 18.190 and 15.087 µs to 21.551 and 18.747 µs. The same-process
comparison showed +1.43% and −3.58%, so repeat the fresh-process
comparison with alternating text and varchar before attributing the gap.

Strict compilation, 1,000 selected cases, 96 physical and admission tests,
1,177 legacy checks, 1,102 comparisons with C, tmpfs process-crash replay
of 6,206 rows and 21 integration suites passed. Python handled control
and stalled startup clients. An additional live probe hid the parameter
vector at first pull and checked 1,280 streaming and 1,280 forced buffered
lookups. The 3.4 MiB archive at `../pg-ha-artifacts/pg-wire.EEJhUG`
includes `di2.patch`, `di2capture.sh`, `pswap.txt`, `hswap.txt`,
`point.txt`, `hold.txt`, `finalorig.txt`, `finalextra.txt` and `maxima.txt`.

## Encoding text directly into single-column B-tree keys

First repeat the [prepared equality](#prepared-equality-keys-across-portal-executions)
comparison in all six orders of C, the earlier Lisp and the revised Lisp.
Alternate 127-byte ASCII text and varchar, three samples each for hits and
misses at depth 32. The prior text regression did not repeat. Text passed
25 → 26 of 36 pairs and varchar 24 → 34. Median Lisp CPU in µs went
from 20.023 to 20.300 for text hits and 16.586 to 16.249 for misses.
Individual process medians ranged from 0.75× to 1.64× the earlier Lisp
on text. Worst RSS growth was 1.66× C. Independent maxima in MiB for
ready / peak / growth were 14.50 / 49.85 / 35.36 for C and
183.73 / 233.46 / 58.58 for the revised Lisp.

Next, size the UTF-8 payload and write directly into the final key between
its tag and two zero terminators. This preserves byte ordering for the
C collation (see PostgreSQL's `varstr_cmp`). Embedded NUL still takes
the escaped composite path. The sizing helper moved beside `string->bytes`
so the B-tree and parser use the same implementation.

Alternate the whole encoder on one server because the singleton helper
is inline. Replacing just that helper had no effect and those trials
are excluded. Across text and varchar hits and misses the direct path
saved 140–145 bytes per 127-byte ASCII lookup and 102–105 bytes on
mixed Unicode. CPU changes ranged from −2.88% to +8.39% on ASCII and
−2.46% to +3.16% on mixed input. Retain the allocation reduction.
The timings do not establish a consistent CPU improvement.

Fresh-process comparisons with both engine orders gave these server
CPU medians and counts of individual pairs meeting 3×.

| Workload | C | Lisp | Ratio | Before → after |
|---|---:|---:|---:|---:|
| Depth 32, text hit | 7.120 µs | 20.407 µs | 2.87× | 2 → 4 of 6 |
| Depth 32, text miss | 5.883 µs | 16.902 µs | 2.87× | 6 → 6 of 6 |
| Depth 32, varchar hit | 6.514 µs | 18.912 µs | 2.90× | 4 → 3 of 6 |
| Depth 32, varchar miss | 6.246 µs | 16.066 µs | 2.57× | 6 → 3 of 6 |
| Direct indexed join | 0.354 ms | 1.260 ms | 3.56× | 0 → 0 of 6 |
| LATERAL indexed join | 0.481 ms | 1.240 ms | 2.58× | 6 → 6 of 6 |
| Repeated text join | 0.549 ms | 2.365 ms | 4.31× | 0 → 0 of 6 |

CPU passed 37/60 pipelined, 60/60 serial, 40/48 original joins and
34/48 irregular joins. That is 171/216 at 3× and 13/216 at 2×.
The previous code passed 156/216 at 3× in this run. All 216 RSS growth
ratios met 2× with a maximum of 1.43×. Including allocation repeats,
independent ready / peak / growth maxima in MiB were 14.45 / 49.49 /
35.30 for C and 154.15 / 204.27 / 50.23 for Lisp.

Both engines used a sequential inner scan in the repeated text case.
A separate Lisp run counted 864 lookups, 108 misses and 108 entries
started for 107 non-null keys plus NULL. The short UTF-8 decoder accounted
for 19.8% inclusive in 334 CPU samples. Investigate the outer row decode
and compare with UUID and multibyte holdouts.

Strict compilation, 1,001 selected cases, 96 physical and admission tests,
1,177 legacy checks, 1,102 comparisons with C, tmpfs process-crash replay
of 6,206 rows and 21 integration suites passed. Python handled control and
stalled startup clients. The selected cases ran again after adding direct
checks at the 4,096-character sizing boundary. The 3.4 MiB archive at
`../pg-ha-artifacts/pg-bind-cycle.OZDrMn` includes `djfinal.patch`,
`repeat.txt`, `asc.txt`, `mix.txt`, `point.txt`, `hold.txt`,
`finalorig.txt`, `finalextra.txt`, `maxima.txt` and `dj1memo.log.gz`.

## Reusing validated UTF-8 prefixes in sequential scans

A canonical scan of a final inline text or varchar column can copy
a decoded prefix from a private sample. Keep the first validated
64–1,024 byte value containing a multibyte character in the first
64 bytes. Compare whole words and require at least 64 matching bytes.
Rewind a split UTF-8 scalar to its lead before decoding the suffix into
a fresh output. Preserve full-field errors via the ordinary decoder.
The sample owns both the bytes and decoded characters, independent of
the source page and any string given to the caller. Wire fields, Top-N
key reuse and index readers keep their existing paths.

Use the [packed join key controls](#packed-join-keys-and-longer-text-comparisons)
with 864 probes at 64 KiB. For the early-difference case move all six
digits before the CJK characters. Alternate old and saved readers on the
same server in ABBA BAAB order with 52 queries per sample. Count prefix
matches before timing. The last three columns use separate fresh processes
in both engine orders, with median server CPU in ms/query.

| Probe | Prefix matches | Same-server CPU change | C | Lisp before → after | CPU × |
|---|---:|---:|---:|---:|---:|
| CJK | 835 | −11.14% | 0.524 | 2.473 → 2.206 | 4.21 |
| Latin | 835 | −6.20% | 0.481 | 2.162 → 2.102 | 4.37 |
| Mixed | 835 | −6.89% | 0.494 | 2.221 → 2.103 | 4.26 |
| Supplementary | 835 | −13.72% | 0.614 | 4.272 → 4.174 | 6.79 |
| Early difference | 8 | +2.30% | 0.515 | 2.824 → 2.915 | 5.66 |
| Indexed CJK | 835 | −12.67% | 0.440 | 1.820 → 1.339 | 3.05 |
| Indexed ASCII | 0 | −1.68% | 0.341 | 0.860 → 0.884 | 2.59 |
| UUID | 0 | +0.43% | 0.370 | 1.093 → 1.138 | 3.08 |

Shared-prefix cases allocated 352–1,905 extra bytes/query in the
same-server trials. In the separate irregular suite CJK went from
2.300 to 2.329 ms against 0.551 ms in C. The fresh-process CPU gain
varies between runs. Across the extra eight cases CPU passed 10/48
pairs at 3×, up from 7. All 48 met 2× growth. Independent maxima in
MiB for ready / absolute peak / growth were 14.20 / 27.72 / 13.53
for C and 153.93 / 164.44 / 10.51 for Lisp.

In the regular set the CPU pass count held at 170/216, with 15 at 2×.
Pipelined and serial reads passed 47/60 each, original joins 41/48 and
irregular joins 35/48. Direct indexed joins still cost 3.34× C and
serial text misses 3.63×. All growth ratios met 2×, worst 1.43×.
Including allocation repeats, independent maxima in MiB were
14.51 / 49.50 / 35.25 for C and 154.19 / 204.31 / 50.28 for Lisp.

All 96 join plan comparisons matched between revisions. Strict compilation,
1,001 selected cases, 96 physical and admission tests, 1,177 legacy
checks, 1,102 comparisons with C, tmpfs process-crash replay of 6,206
rows and 21 integration suites passed on x86-64. Python handled control
and stalled startup clients. After the timed revision only a docstring
and a split-boundary assertion changed. Strict compilation, selected
and legacy tests, malformed-input comparisons and replay passed again.
The 3.4 MiB archive at `../pg-ha-artifacts/pg-memo.SAPZWB` includes
`dk1.patch`, `dk2.patch`, `reuse.txt`, `finalutf8.txt`, `plans.txt`,
`point.txt`, `hold.txt`, `finalorig.txt`, `finalextra.txt` and `maxima.txt`.

## Sharing long text prefixes in join memo keys

With 64 KiB of work memory, repeated supplementary characters exposed a
capacity problem. Of 864 probes, 282 missed even though only 108 distinct
keys were used. PostgreSQL charges retained tuples to Memoize and frees
their space on eviction (see `src/backend/executor/nodeMemoize.c`). Here
we retain one owned text sample after a complete result fits. Subsequent
entries can store a prefix length and their own suffix when cheaper than
the existing representation. The sample stays charged even if its first
entry is evicted. The lookup still checks the entire value.

In a single server alternating old and new probes (ABBA then BAAB, two
warmups and 52 measured queries per block), misses fell to 108. CPU fell
from 4.383 to 2.193 ms per query and allocation fell by 1,128,119 bytes.
CJK, Latin and mixed text saved 10.3%, 7.7% and 6.2% CPU respectively.
Indexed CJK saved 15.7%. Early differences cost 0.35% more CPU.

Fresh paired runs used both orders over loopback TCP. Each row below
counts individual pairs at or below 3× C server CPU. The two additional
sets include repeated controls and are reported separately.

| Workload | Before | After |
| --- | ---: | ---: |
| Pipelined indexed reads | 36/60 | 38/60 |
| Serial indexed reads | 58/60 | 58/60 |
| Original joins | 40/48 | 39/48 |
| Additional joins | 31/48 | 36/48 |
| Text and UUID controls | 9/48 | 11/48 |
| Wide text holdouts | 4/48 | 6/48 |

The repeated supplementary case improved from 7.46× to 3.88×
(580 µs C and 2,249 µs Lisp after the change). Changing the first digits
instead gave 584 µs and 5,808 µs, or 9.94×. The indexed version with
a common prefix reached 2.99×. Pipelined int8 misses still took
14.99 µs against 4.37 µs C. Plans matched across revisions.

All pairs met 3× RSS growth and all except three wide pairs met 2×.
Independent maxima in MiB include the separate allocation samples.

| Set | C ready / peak / growth | Lisp ready / peak / growth |
| --- | --- | --- |
| Regular | 14.49 / 49.65 / 35.31 | 154.28 / 209.05 / 55.03 |
| Text and UUID | 14.19 / 27.47 / 13.41 | 154.00 / 164.36 / 10.43 |
| Wide | 14.19 / 29.11 / 15.02 | 154.10 / 168.68 / 14.58 |

The `pg-keys.sGX1w2` archive contains the DL3 scripts, patch, timing
data, plans and paired samples. Forced collisions verified sample
ownership and accounting for both packed and full-width keys.
The 1,002 unit tests, 1,177 legacy checks, 96 physical tests and 21
integration jobs passed, including crash replay of 6,206 rows.

## Sharing both ends of join memo keys

A change near the beginning used to force a full copy of a wide key.
The memo now checks the matching tail when the leading match alone
cannot fit or save space. It copies the intervening characters and
compares all three regions on lookup. Both backward searches stop at
the shared prefix, including for different lengths. The in-memory key
layout changed, so start a fresh image for this revision.

The early-edit case went from 282 misses to 108 in 864 probes with
64 KiB of work memory. In one server, alternating the two versions
(ABBA then BAAB, 52 queries after two warmups per block) gave these
median CPU changes. The last three columns use separate fresh servers
in both orders with six timed pairs per workload.

| LATERAL keys | CPU change | Bytes saved/query | C µs | Lisp µs | Lisp/C |
| --- | ---: | ---: | ---: | ---: | ---: |
| Early digits | −48.2% | 1,126,217 | 546 | 2,775 | 5.09× |
| Interior edit | −46.9% | 1,037,932 | 548 | 2,381 | 4.35× |
| Variable middle | −49.6% | 1,254,639 | 542 | 2,887 | 5.33× |
| Indexed domain | −8.6% | 54,214 | 408 | 1,371 | 3.36× |
| Random repeated | −1.2% | 300 | 554 | 5,598 | 10.10× |
| Random unique | −0.1% | −72 | 947 | 4,585 | 4.84× |

CPU passes at 3× fell from 104 to 102 of 240. The two lost passes
were in the additional join set. Original joins passed 40/48,
additional joins 37/48, text and UUID 12/48, wide 13/48 and the new
holdouts 0/48. Plans stayed unchanged. All 240 met 3× growth and 234
met 2×. Maximum ready, peak and growth in MiB across these jobs,
including allocation samples, were 14.20 / 31.23 / 17.24 for C and
154.02 / 181.72 / 27.87 for Lisp. These maxima are independent.

Separate depth-32 prepared point profiles used 50,000 rows, 8,192
reads per batch and 22 batches per CPU profile. The 7,129 samples
across five types and hits and misses showed 6.3% self time in write,
6.0% in mutex grab/release and 3.2% in B-tree page lower bound.
Allocation ranged from 3,443 to 4,340 bytes per miss and 3,843 to
4,743 per hit. Preserve the end-of-cycle flush in
`src/backend/tcop/dest.c` when measuring protocol overhead.

Archive `pg-fragments.c5fy6n` contains DM2, paired scripts, profiles
and timing records. Strict compilation, 1,002 unit tests, 1,177 legacy
checks, 96 physical tests, crash replay and all 21 integration jobs
passed.

## Nested-loop replay and spill formats

The [cross join](BENCHMARKING-portals.md#join-holdouts) produced 48,000 pairs from 240 and
200 rows. With 64 kB of work memory, the replay reader appeared in
1,563 of 2,059 CPU samples over 120 executions. Reading text spill
records accounted for 1,446 of those samples. At 4 MB, the same plan
held its inner input in memory and replay accounted for 76 of 431
samples. In a disposable Lisp server, switching to the existing compact
codec lowered CPU from 65.9 to 17.5 ms per query at 64 kB. Both formats
took about 14 ms at 4 MB.

[ExecNestLoop](../backend/executor/nodeNestloop.c) rescans its inner
plan for each outer row. [ExecReScanMaterial](../backend/executor/nodeMaterial.c)
can rewind the same [tuplestore](../backend/utils/sort/tuplestore.c)
when parameters have not changed. The [Lisp nested loop](backend/executor/exec_cursor_join.lisp)
now requests compact records for its unparameterized inner input.
Once sealed, the [reader](backend/executor/exec_iterator.lisp) can
reuse the open file and 4 KiB scratch buffer. Rewinding discards
read-ahead and resets the decoder. Only memory-resident rows qualify
for the small integer match-count cache.

### Wide records

A holdout with six wide Unicode strings exposed a regression. Three
joins took 37.05 ms with compact framing and 17.58 ms on the previous
build. Switching formats within one server confirmed the cost of reading
fallback records through a stream that supports both bytes and characters.

When a sequential replay first spills, the writer now checks whether
the incoming row or any retained row fits a compact frame. If none
fits, it opens a character stream. The format is fixed for the file.
A compact stream can still contain individual text fallback records.
This choice also applies to eager sequential window partitions.
Indexed and wire-text spools keep their existing formats.

### Paired results

Four rounds on CPU 6 alternated engine order in an ABBA sequence.
Each case used a fresh server for each engine in each round. Each
server ran EXPLAIN, a checked warmup and three checked samples. CPU
shows medians in ms per sample over 12 observations. The first four
cases ran five queries per sample, the three wide cases ran three,
the memory case ran 25 and the two indexed cases ran 35. A separate
fifth round measured median Lisp allocation in decimal MB per query.
Memory columns show maxima in MiB, with growth computed from each
server's own ready reading before setup. Work memory was 64 kB except
for the 4 MB memory case.

| Case | CPU C | CPU Lisp before / after | CPU ratio | Allocation before / after | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| nested_cross | 7.53 | 330.61 / 83.77 | 11.12× | 17.61 / 7.09 | 14.36 / 155.29 | 17.32 / 155.59 | 2.95 / 0.30 |
| int8 | 8.84 | 400.45 / 97.31 | 11.01× | 20.03 / 8.10 | 14.38 / 155.21 | 17.27 / 155.61 | 3.14 / 0.40 |
| varchar | 26.02 | 460.67 / 97.43 | 3.74× | 38.47 / 10.86 | 14.44 / 155.38 | 17.95 / 155.75 | 3.50 / 0.43 |
| left | 8.25 | 429.69 / 116.25 | 14.09× | 21.86 / 8.81 | 14.37 / 155.41 | 17.53 / 155.51 | 3.16 / 0.30 |
| wide | 4.61 | 17.30 / 16.96 | 3.68× | 11.96 / 11.87 | 14.38 / 155.30 | 17.99 / 165.47 | 3.68 / 10.31 |
| wide_first | 5.12 | 34.92 / 34.27 | 6.70× | 13.47 / 13.38 | 14.25 / 155.31 | 17.96 / 162.96 | 3.91 / 7.66 |
| short_first | 5.07 | 34.95 / 40.96 | 8.09× | 13.41 / 12.37 | 14.44 / 155.40 | 18.28 / 162.98 | 3.84 / 7.57 |
| memory_cross | 37.32 | 359.67 / 360.18 | 9.65× | 4.70 / 4.70 | 14.25 / 155.34 | 17.07 / 155.94 | 2.89 / 0.75 |
| lateral_index | 15.66 | 137.46 / 138.62 | 8.85× | 2.22 / 2.22 | 14.38 / 155.44 | 19.59 / 156.62 | 5.21 / 1.36 |
| parameterized_index | 12.10 | 109.48 / 107.94 | 8.92× | 1.29 / 1.29 | 14.30 / 155.41 | 19.38 / 156.66 | 5.21 / 1.36 |

The first four workloads used 73–79% less CPU and allocated 59–72%
less per query. All 120 pairs met the RSS growth target. The worst
growth ratio was 2.80×. None met the CPU target. The largest CPU
ratio was 15.28× for an inequality left join.

The two mixed tests use the same six 5,100-character strings and
90 short strings in opposite orders. Starting with short rows selected
compact framing and made later wide records expensive. Starting with
wide rows avoided that penalty. The short-first case cost 17–19% more CPU in every round. Test a
compact representation for long strings against both orders and the
all-wide case before expanding this approach.

All cases except `parameterized_index` used nested loops on both
engines. For that case C chose a hash right join and Lisp used an
indexed nested loop. The memory-resident cross join still spends
substantial CPU on each pair. Next profile expression evaluation,
row binding and aggregate updates against the inner and outer slots
in C's executor.

Strict compilation, 861 unit tests, 1,177 existing checks, 127 physical
tests and 88 differential join cases passed. Tests also covered streaming,
windows, index scans, physical replay and crash recovery with 30,000
rows and spill quotas. Parking and shutdown passed before the final
change to poll for cancellation while choosing a format. The final
tests include a narrow resident row followed by a wide incoming row.
The local evidence directory is
`../pg-ha-artifacts/pg-loop.NGIMq4`.

## Wider sequential replay frames

[Earlier measurements](#nested-loop-replay-and-spill-formats) found
a CPU regression when short rows preceded wide Unicode text. The 4 KiB
writer sent large strings through the text fallback. In a disposable
server, increasing only the buffer to 16 KiB raised all-wide CPU from
17.16 to 35.86 ms. The UTF-8 decoder also had a 4 KiB cutoff. Extending
both paths brought that case down to 10.79 ms and both mixed orders
to about 14 ms in a second experiment.

The [replay writer](backend/executor/exec_iterator.lisp) first tries
the row that triggered spilling. If the ordinary buffer cannot hold
it, a second attempt can use up to one quarter of the spool budget.
The [codec](backend/executor/exec_spill_values.lisp) reserves the leading
byte `ff` for fallback records, so the largest two-byte frame length
is `feff` (65,279 bytes including the header). The
[bounded decoder](backend/libpq/pqcomm.lisp) accepts compact UTF-8
fields through 65,535 bytes. Malformed input still goes through SBCL
for error reporting.

Like [C tuplestore](../backend/utils/sort/tuplestore.c), the spool
chooses its format before writing the first record. If the triggering
row still requires text, any retained row that fits can justify compact
framing. Later rows can fall back individually. The writer releases
its buffer at seal. Each active reader owns a buffer of the selected
size outside the retained-row accounting. Concurrent readers can
multiply this scratch cost. Restart the Lisp server after this layout
change.

The paired results use the same CPU, RSS and allocation protocol as
the preceding table. The previous Lisp build here includes 4 KiB
compact replay. The five added cases ran three queries per sample.
`ascii` used nine 9,200-character values and `emoji` used nine
2,600-character values. `outlier` placed one 8,100-character string
of three-byte scalars between groups of 90 and 100 short values.
`late` placed 590 short values before six wide strings. `window`
computed a partition sum over 4,000 integers.

| Case | CPU C | CPU Lisp before / after | CPU ratio | Allocation before / after | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| nested_cross | 7.54 | 83.44 / 85.18 | 11.29× | 7.08 / 7.08 | 14.31 / 179.24 | 17.15 / 180.81 | 2.84 / 1.57 |
| int8 | 8.84 | 99.88 / 98.20 | 11.10× | 8.10 / 8.10 | 14.25 / 155.41 | 17.27 / 155.60 | 3.08 / 0.31 |
| varchar | 26.04 | 97.06 / 97.02 | 3.73× | 10.86 / 10.86 | 14.38 / 155.36 | 18.01 / 155.69 | 3.63 / 0.32 |
| left | 8.31 | 112.50 / 116.01 | 13.96× | 8.81 / 8.81 | 14.38 / 155.30 | 17.54 / 155.53 | 3.16 / 0.25 |
| wide | 4.67 | 16.78 / 11.65 | 2.50× | 11.87 / 5.16 | 14.32 / 155.35 | 18.11 / 169.30 | 3.86 / 14.04 |
| wide_first | 5.10 | 34.32 / 15.42 | 3.02× | 13.37 / 5.72 | 14.38 / 155.30 | 18.22 / 166.29 | 3.85 / 11.09 |
| short_first | 5.10 | 41.00 / 14.91 | 2.93× | 12.38 / 5.67 | 14.38 / 155.58 | 18.15 / 166.40 | 3.90 / 10.91 |
| ascii | 8.73 | 35.08 / 3.98 | 0.46× | 32.67 / 3.62 | 14.38 / 155.34 | 18.20 / 160.28 | 3.88 / 4.94 |
| emoji | 8.22 | 19.05 / 15.02 | 1.83× | 9.00 / 4.09 | 14.38 / 155.47 | 18.29 / 160.65 | 3.91 / 5.29 |
| outlier | 2.54 | 21.81 / 21.91 | 8.61× | 4.88 / 4.91 | 14.36 / 155.33 | 18.20 / 156.80 | 3.96 / 1.48 |
| late | 7.14 | 63.02 / 62.96 | 8.81× | 15.48 / 15.46 | 14.30 / 155.37 | 18.20 / 162.96 | 3.99 / 7.66 |
| window | 1.68 | 55.43 / 57.29 | 34.02× | 3.96 / 3.96 | 14.38 / 155.25 | 17.46 / 155.60 | 3.33 / 0.36 |
| memory_cross | 37.31 | 362.62 / 364.75 | 9.78× | 4.70 / 4.70 | 14.44 / 155.30 | 17.29 / 155.88 | 2.95 / 0.62 |
| lateral_index | 16.03 | 137.68 / 137.45 | 8.57× | 2.22 / 2.22 | 14.25 / 155.21 | 19.43 / 156.49 | 5.30 / 1.28 |
| parameterized_index | 11.95 | 107.40 / 107.19 | 8.97× | 1.28 / 1.29 | 14.43 / 155.38 | 19.57 / 156.57 | 5.14 / 1.22 |

The short-first case saved 63–64% CPU across the four rounds. The all-wide case
saved 29–33%. Both ASCII and emoji met both limits in all 12 pairs
each. Across 180 pairs, 45 met the CPU limit, 175 met the growth limit
and 40 met both. Four all-wide pairs and one short-first pair missed
the growth target on their third sample. The worst ratio was 4.07×.
The largest ready and peak readings came from the first cross join.
The inequality join used about 3% more CPU with unchanged allocation.
Late wide rows and the oversized outlier showed little change.

The window plan used a separate aggregate buffer. At 64 kB, writing
and reading text records appeared in 279 and 159 of 542 samples over
120 queries. At 4 MB the query avoided those paths. A disposable
server used 52.46 ms CPU for three queries with ordinary replay and
11.29 ms with compact replay. These probe results are separate from
the paired table.

Strict compilation, 864 unit tests, 1,177 existing checks, 127 physical
tests and 88 differential joins passed. Coverage included window
execution, streaming joins, index scans, physical replay, shutdown and
30,000-row spill crash recovery. The evidence directory is
`../pg-ha-artifacts/pg-mixed.tZZoqh`.

## Window cast costs and partition demand

The [window tests](t/interop/windows.py) now compare another 12
WindowAgg startup and total estimates against C within 0.02 cost
units. The planner checks catalog casts first, then charges both
built-in I/O functions for supported conversions through text, as in
[cost_qual_eval_walker](../backend/optimizer/path/costsize.c).
The varchar and numeric checks share the rules used to preserve
datum origins. Widening at constant scale costs nothing. Narrowing
or changing scale costs one additional call per row.

On 1,000 rows, 14 direct cast probes matched C total cost, up from
three. For example, COUNT of an integer converted to varchar(4)
costs 35.00. Widening to varchar(6) leaves it at 35.00. Reversing
the two widths raises the estimate to 37.50. A dynamic offset or
IGNORE NULLS still leaves startup unknown unless a function already
needs the full partition. The tests cover each case independently
and in combination with a whole-frame aggregate.

These are EXPLAIN changes. To measure execution separately, repeat
the [13 existing cases](#shared-results-for-unpartitioned-windows)
on CPU 9 with the 12 additions after them. Each of three fresh
server pairs runs the engines in alternating order. Each engine
returns 1,000 rows before timing. The second engine's results must
match the first. The samples preceded the final
guard for missing type annotations. No sample recorded Lisp GC CPU.

| Group | CPU ≤3× | CPU ≤2× | RSS growth ≤2× | Max growth ratio | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|
| Existing | 38/39 | 23/39 | 39/39 | 0.141× | 160,856 / 18,228 |
| Added | 23/36 | 5/36 | 36/36 | 0.218× | 160,860 / 18,316 |

All existing CPU medians met 3×. Four additions exceeded it.

| Expression | Median / worst CPU ratio | Elapsed ms Lisp / C | Median Lisp bytes |
|---|---:|---:|---:|
| Dynamic LEAD with SUM | 3.015× / 3.085× | 4.81 / 4.06 | 588,592 |
| LAST_VALUE IGNORE NULLS | 3.287× / 4.851× | 4.53 / 3.42 | 719,648 |
| COUNT with narrower numeric precision | 3.053× / 3.311× | 6.87 / 3.56 | 262,080 |
| COUNT with Boolean-to-text FILTER | 3.354× / 4.648× | 6.98 / 3.49 | 197,856 |

The four frozen P02 and seven P06 diagnostic jobs passed. All 118
planner reference records and nine execution node sequences matched
the previous qualification. The 332-case window differential,
forced spill, cancellation and connection recovery passed. The archive
is `../pg-ha-artifacts/pg-window-cost.9ogDeq`. These checks leave
the Suite v1 score unchanged.

## Whole-frame window endpoints

For an unordered, unpartitioned frame whose entire output repeats,
the synchronous encoder can consume the input once and repeat a
single result row. The [executor](backend/executor/exec_cursor_window.lisp)
retains the first, last or positive constant Nth eligible column
value, counting NULLs only under RESPECT NULLS. This follows the
head and tail semantics of [C window functions](../backend/utils/adt/windowfuncs.c).
It requires LAST_VALUE or unfiltered COUNT(*) so the first output
already needs the entire partition. Computed arguments, unbounded
types, dynamic offsets and suspended portals retain normal frame
lookup. The work_mem check includes both copies during replacement.

On CPU 9, alternate the original iterator from `c389d2568b0` and
the compiled replacement in one server. Check all 1,000 output
rows against C on each execution. After one warmup, each arm ran
six batches of 12 queries. All 18 endpoint pairs used less CPU.

| Expression | Median paired CPU | Elapsed | Allocation | Median batch CPU ms before → after |
|---|---:|---:|---:|---:|
| FIRST_VALUE IGNORE NULLS and COUNT(*) | −59.17% | −15.55% | −86.81% | 10.718 → 4.358 |
| LAST_VALUE IGNORE NULLS | −57.97% | −15.26% | −86.77% | 9.396 → 4.000 |
| int2 LAST_VALUE, int8 NTH_VALUE(401) IGNORE NULLS and FIRST_VALUE | −98.46% | −87.16% | −89.12% | 316.464 → 4.883 |

Dynamic LEAD with SUM changed by +0.22% CPU. Numeric narrowing
initially cost 6.29% more. On 12 further pairs of 48 executions,
each control improved in six pairs, with median CPU changes of
+0.78% and +0.52% respectively. Allocation changed by under 0.1%.

The [same 25 cases](#window-cast-costs-and-partition-demand)
in three fresh server pairs gave the following results for batches
of 12. Both Lisp versions shared the same C comparison per case.

| Version | CPU ≤3× | CPU ≤2× | FIRST_VALUE median / worst | LAST_VALUE median / worst |
|---|---:|---:|---:|---:|
| Original | 67/75 | 29/75 | 2.977× / 3.057× | 3.213× / 3.221× |
| Compiled | 70/75 | 35/75 | 1.230× / 1.463× | 1.363× / 1.381× |

Other cases moved from 65 to 64 of 69 at 3×. Dynamic LEAD with SUM
was the only remaining median miss. Both arms passed 75/75 at 2×
RSS growth, worst 0.646×. Shared peaks were 162,848 KiB Lisp and
18,252 KiB C. GC CPU totaled 18.923 and 18.845 ms respectively.

Single executions still expose pauses. The separate one-query run
passed 57/75 at 3× CPU and 7/75 at 2×, down from 61 and 28 above.
All three FIRST_VALUE samples incurred GC (2.060–2.293 ms),
reaching 9.298× median and 10.329× worst including GC. LAST_VALUE
reached 2.048× median and 2.158× worst. Other median misses were
the partitioned filter, MIN/MAX expression, ordered LEAD, dynamic
LEAD with SUM and Boolean-to-text filter. All 75 RSS growth samples
passed 2× with peaks of 160,956 KiB Lisp and 18,220 KiB C.
The archive is `../pg-ha-artifacts/pg-window-endpoints.dCv2iZ`.
These supplemental measurements leave Suite v1 unchanged.

## Sealed partitions for relative window lookups

Like [leadlag_common](../backend/utils/adt/windowfuncs.c), the
[window executor](backend/executor/exec_cursor_window.lisp) reads
the offset from the current row and the value from the target row.
When an aggregate already requires the entire partition and lookup
arguments are columns or constants, it can seal the indexed store
before opening the readers. The resident readers then use array
positions. Lookups detach mutable values and output owns writable
slots. Computed arguments and NTH_VALUE retain lazy evaluation.
Both paths now transfer metadata as multiple values, saving a list
per row except at partition boundaries.

On CPU 9, alternate the six original functions from `ccd1a904053`
and their replacements in the same server. Compile both before
measurement and compare every 1,000-row result with C. In six pairs
of 12 executions dynamic LEAD with SUM used 9.42% less CPU, but
ordered LEAD used 11.54% more. To check the control, repeat with
12 pairs of 36 executions after warmup.

| Longer batches | Lower CPU | Median paired CPU | Elapsed | Allocation |
|---|---:|---:|---:|---:|
| Dynamic LEAD with SUM | 10/12 | −6.49% | −1.74% | −13.88% |
| int8 LAG, int2 LEAD with dynamic offsets and COUNT | 11/12 | −8.90% | −0.90% | −12.45% |
| Ordered LEAD | 5/12 | +1.86% | +0.14% | −8.69% |
| Moving int4 AVG | 8/12 | −3.92% | −2.02% | −7.63% |

Shared Lisp peak was 177,388 KiB. GC CPU fell from 55.776 to
50.975 ms. The ordered control still showed a small CPU increase.

The [same 25 cases](#whole-frame-window-endpoints) in three fresh
server pairs used one C batch per comparison and 12 queries per
batch. CPU passes rose from 73 to 75 of 75 at 3× and 45 to 46 at
2×. Both original misses included GC, on moving int2 AVG and
varchar narrowing. Both versions already passed all 25 medians in
this run. Dynamic LEAD with SUM moved from 2.497× to 2.381× median
and 2.836× to 2.614× worst. Across all cases the median pair rose
from 1.840× to 1.923× and GC CPU rose from 15.751 to 22.812 ms.
All 75 RSS growth pairs met 2× in both arms, worst 0.631×.
Absolute peaks were 162,324 KiB Lisp and 18,448 KiB C.

Single queries passed 72/75 at 3× CPU, 28/75 at 2× CPU and 75/75
at 2× RSS growth. All medians met 3×. Dynamic LEAD with SUM reached
2.608× median and 2.846× worst, with median elapsed 4.454 ms Lisp
and 3.760 ms C. Peaks were 161,184 and 18,504 KiB respectively.
No measured single query incurred Lisp GC. The 335 C differential
cases, binary portal resume across spilled partitions, cancellation
and same-connection recovery passed. The supplemental archive is
`../pg-ha-artifacts/pg-window-replay.P0MPqE`. Suite v1 is unchanged.

## Window function and cast estimates

The [cost estimator](backend/executor/exec_plan_cost.lisp) now uses the
resolved scalar signature and charges its catalog cost on every input row
as in [cost_windowagg](../backend/optimizer/path/costsize.c). It walks
arguments, FILTER, CASE and COALESCE. Function casts use the conversion
procedure. Binary relabels are free. The accumulator uses double precision
so adding finite single-precision routine costs cannot overflow it.
At this point conversions via I/O, typmod enforcement and unknown
signatures left the cost absent.

The [window differential](t/interop/windows.py) checks eight more
expressions against C within 0.02 startup and total cost units on 1,000
rows. For example, both engines report 47.45 startup and 47.50 total
for SUM over ABS of a stored call with COST 7. The local diagnostic
also checks unordered LEAD. Both totals are 32.50, while native lazy
startup is 0.03 and C estimates 32.47 for the whole frame.

These estimates affect EXPLAIN. The following execution measurements
are a separate baseline outside Suite v1. Three fresh pairs on CPU 9
alternated engine order, checked all 1,000 rows before timing each query,
and measured a single execution. The five moving aggregate controls use
the existing 100 PRECEDING frame. LEAD adds v to its ordering to break
ties for row comparison. The table shows medians of paired CPU ratios,
per-engine elapsed milliseconds and Lisp MB allocated per query.

| Expression | CPU vs C | Wall ms Lisp / C | MB |
|---|---:|---:|---:|
| Moving AVG int2 | 3.48× | 7.35 / 7.13 | 0.88 |
| Moving AVG int4 | 2.38× | 5.13 / 3.79 | 0.88 |
| Moving AVG int8 | 2.58× | 5.70 / 4.83 | 0.88 |
| Moving AVG, SUM and COUNT | 1.94× | 7.37 / 6.57 | 0.98 |
| Moving SUM and COUNT | 2.92× | 7.04 / 5.06 | 0.82 |
| MAX of ABS cast to bigint | 2.61× | 6.14 / 8.59 | 0.79 |
| Partitioned SUM of MOD with FILTER | 6.79× | 7.85 / 4.62 | 1.11 |
| SUM of ABS over stored SQL call | 13.28× | 16.01 / 5.90 | 7.91 |
| OID, smallint and numeric casts | 2.17× | 6.94 / 6.50 | 0.88 |
| Searched CASE | 3.46× | 6.08 / 6.54 | 0.82 |
| Simple CASE | 3.33× | 6.71 / 5.23 | 0.79 |
| Nested GREATEST and LEAST | 4.40× | 5.77 / 4.71 | 0.85 |
| Ordered LEAD | 3.73× | 6.13 / 4.31 | 1.28 |

CPU passed 18/39 pairs at 3× and 5/39 at 2×. RSS growth passed 39/39
at 2× with a maximum of 0.362×. Absolute peaks were 159,832 KiB on Lisp
and 18,232 KiB on C. Median GC CPU was zero for each case. The largest
gap is the stored function with OFFSET 0, which prevents C inlining.
The local archive `../pg-ha-artifacts/pg-window-cost.zn8uDl` retains
the final pairs in `izfinalpaired.log`, the earlier 12-case probe,
a script syntax failure and a cold compilation startup timeout.
Precompiling the isolated cache allowed the window checks to finish.

## Reusing scalar SQL evaluators

The [scalar executor](backend/executor/exec_routine_ddl.lisp) can reuse
compiled, dependency-free expressions across VOLATILE calls. Like
[fmgr_sql](../backend/executor/functions.c), it preserves the per-command
snapshot boundary. It detaches index scans before volatile execution,
advances the command ID, checks for interrupts and restores the caller's
snapshot. A literal LIMIT or OFFSET may keep the sole row of a source-free
SELECT. Such bodies remain ineligible for portal inlining. Dynamic counts,
suppressed rows and statement statistics retain normal execution.

Tracing five 1,000-row queries with the stored call from the preceding
section showed 5,000 inner plans consuming 26.0 MB before the change.
After warming, the same calls made no inner plans and still started
5,005 statements including the five outer queries. Inclusive allocation
in the scalar executor fell from 36.3 to 1.21 MB. Counts include the
tracing overhead.

Four ABBA blocks on CPU 9 switched between the evaluator from
`c602dbead60` and the revised one with separate caches. Each trial
checked 1,000 results. All 48 newly eligible pairs used less CPU and
allocated less. Changes are medians of paired differences. The last
column uses three fresh C/Lisp pairs on the same fixture.

| Case | CPU | Allocation | Median CPU vs C |
|---|---:|---:|---:|
| Stored call in SUM with OFFSET 0 | −76.19% | −86.85% | 2.26× |
| Same call in projection | −79.99% | −93.54% | 1.61× |
| Plain volatile int4 | −85.58% | −93.13% | 7.71× |
| Strict bigint with NULLs and LIMIT 2 | −85.78% | −93.39% | 1.47× |
| Stable smallint input with LIMIT 1 before cancellation fix | −91.71% | −96.52% | 0.82× |
| Text concatenation with FETCH FIRST | −84.95% | −92.47% | 1.47× |
| Plain stable control | +3.37% | −0.36% | 4.34× |
| OFFSET 1 fallback | −2.44% | +0.02% | 11.54× |

The stable control retained the direct evaluator call. An additional
32 pairs showed 20 faster, with median CPU down 2.66% and allocation
up 0.14%. Against C the eight cases passed 15/24 CPU pairs at 3× and
13/24 at 2×. RSS growth passed 24/24 at 2×. Absolute peaks were 159,828
and 18,116 KiB on Lisp and C.

Review added a cancellation check for stable and immutable routines
with row counts, matching the first pull of the original iterator.
The stable smallint case was the only affected row in this comparison.
Its separate eight-pair check reduced CPU by 90.86% and allocation by
96.27%. All three fresh pairs passed 2× CPU and RSS growth with median
CPU 0.705× C. Peaks were 159,288 and 17,968 KiB.

In the full 13-case window sequence, the stored call fell from 13.28×
to 5.72× median CPU. All three samples included GC (2.28–3.09 ms CPU).
Median elapsed time was 8.22 ms on Lisp and 4.04 ms on C. Allocation
fell from 7.91 to 1.01 MB. Keep this result separate from the 2.26×
case above, where the stored function ran first. Across the sequence,
13/39 CPU pairs passed 3× (previously 18/39), three passed 2× and all
39 RSS pairs passed 2×. Absolute peaks were 159,860 and 18,300 KiB.
In a same-backend ABBA comparison of these 13 cases the stored call
improved in 8/8 pairs (−78.22% CPU and −86.75% allocation). The other
12 do not invoke stored routines. They split 47/96 faster with median
changes of +0.67% CPU and −0.002% allocation. Moving int4 and int2
AVG had higher CPU medians by 12.72% and 6.43% respectively.

The local archive `../pg-ha-artifacts/pg-scalar-call.nbJI7t` includes
the comparisons in `javab.log`, `javhold.log`, `javpairs.log` and
`jawab.log`, plus `japollab.log` and `japollhold.log` after review.
It retains earlier trials, including an initial server whose pre-query
high-water mark reached 325,352 KiB during a cold build. The final
comparison precompiled the system separately from unit tests. These
diagnostics leave Suite v1 unchanged.

## Window group replay

The FILTER profile in `jbprof.log` put 12.0% of 266 samples in copying
sort values and 11.7% in spill sizing, inclusive. Like PostgreSQL's
[WindowAgg](../backend/executor/nodeWindowAgg.c), the iterator evaluates
FILTER and aggregate arguments before projecting results. Buffered groups
now store ranks in the padded row and replay that row once to fill the
aggregate slots. A sole reader can take the resident vector and retire
the store immediately. Spill and datum origins use the general reader.

Local archive `../pg-ha-artifacts/pg-window-input.AhJzkd` holds the
scripts and logs. In `jbfab.log` four ABBA blocks on CPU 9 switched
between `c22353645e7` and the candidate in the same server. Each arm ran
one 1,000-row query. The seven buffered cases used less CPU in 52/56
pairs and allocated less in all 56. Values are median paired changes.
The five moving cases and LEAD served as controls.

| Buffered case | CPU | Allocation | Median CPU vs C in jbfpairs.log |
|---|---:|---:|---:|
| cast | −16.0% | −25.5% | 3.98× |
| filter | −13.7% | −19.7% | 4.54× |
| stored | −7.7% | −19.7% | 2.23× |
| casts | −15.6% | −29.6% | 3.04× |
| case | −18.6% | −25.6% | 4.26× |
| minmax | −11.2% | −25.2% | 4.28× |
| simple | −11.7% | −26.8% | 4.16× |

On CPU 6, three ABBA blocks per holdout in `jbfhold.log` covered
4,000 integer or 2,500 text rows. All nine buffered medians improved
by 4.2–20.2% CPU, including nullable smallint, bigint, varchar(127),
Unicode, partitions and peers. Resident replay at 4 MB saved 33.5%
allocation. The other cases used 64 kB. Splitting projection also on
streaming prefixes initially cost 11% CPU in six pairs. Restoring one
projection pass gave +5.5% with three wins in six, then −3.5% with
18 wins in 24 in `jbprefix.log`. Allocation fell in all 30 pairs.

The separate C comparison checked results and measured three pairs
per case across all 13 queries. At 3×, CPU passed 17/39 and RSS growth
39/39. At 2× the counts were 2/39 and 39/39. Absolute peaks were
159,888 KiB Lisp and 18,236 KiB C. These diagnostics leave Suite v1
unchanged. The remaining CPU gap includes aggregate transitions,
which accounted for 28.9% of inclusive FILTER samples before this change.

## Window group transitions

A whole partition shares one aggregate result. A RANGE peer group shares
one result until the order keys change. Compare the required prefix of
the decorated key vector directly and let the first row establish the
frame. Following rows in aggregate-only groups can skip ranking and key
copies. They still run FILTER, argument evaluation, origin tracking and
the aggregate transition in order, as in PostgreSQL's
[advance_windowaggregate](../backend/executor/nodeWindowAgg.c).
Stages with rankings still advance position and rank on every row.

The local archive `../pg-ha-artifacts/pg-window-transition.dgRdAg`
uses the same cases and ABBA schedule as [group replay](#window-group-replay).
Both arms share the extracted aggregate step and key comparison helper.
Only the iterator changes between the version from `de34148c048` and the
candidate. The initial `jcab` driver failed to rename a Lisp return target.
The corrected comparison in `jcpaired.log` and holdouts in `jchold.log`
preceded the review change that retains only the key during group input.

In the final `jcfhold.log`, 44/54 buffered pairs improved CPU and all
54 reduced allocation. Resident replay saved 16.1% CPU and 26.3%
allocation. Unicode text was split three wins and three losses at
+1.6% median paired CPU and −6.6% allocation. The streaming prefix
control bypasses buffered replay.

For the seven buffered expressions in `jcfab.log`, 44/56 CPU pairs
improved and all 56 allocated less. Median paired savings ranged from
3.2–9.3% CPU and 14.5–19.8% allocation. FILTER saved 9.3% CPU and
18.5% allocation. The five moving frames and LEAD stayed on separate
execution paths.

The 13-query C comparison in `jcfpairs.log` passed 19/39 CPU and
39/39 ready-relative RSS pairs at 3×, with 6/39 CPU and 39/39 RSS
at 2×. Absolute peaks were 159,960 KiB Lisp and 18,236 KiB C.
The stored call reached 1.99× median CPU. FILTER at 3.98×,
min/max at 4.14× and simple CASE at 4.23× still need work.
These supplemental results do not change Suite v1.

## Window argument binding

The FILTER profile in `jdprof.log` attributed 33.8% of 201 CPU samples
to window input evaluation, including nested work. In the same profile
`eval-expr` accounted for 17.9% inclusive. The stage now binds exact
strict immutable integer built-ins and their operands once and reuses
a private argument vector. As in PostgreSQL's
[advance_windowaggregate](../backend/executor/nodeWindowAgg.c), FILTER
runs before arguments. A strict binary call still evaluates both arguments
before testing for NULL. Origin and statement statistics capture use
the general input path. Restart the Lisp image when moving across this
change because the in-memory `window-transition` structure gained a slot.

The local archive `../pg-ha-artifacts/pg-window-arguments.jnJBKx`
uses the [group replay](#window-group-replay) cases and ABBA schedule.
The old iterator from `fb8d3dd4dbc` leaves the new reader unset, so both
arms share transition code. The first comparison (`jdab.log`) saved
30.6% CPU for FILTER and 22.2% for cast. After review and explicit reader
cleanup, `jdfab.log` showed 28.1% and 15.8% median paired CPU savings
respectively. Both won seven of eight pairs. In `jdfprof.log`,
`eval-expr` accounted for 1.6% of 126 FILTER samples.

Across the seven buffered cases CPU improved in 38/56 pairs and allocation
in 50/56. The ten holdouts in `jdfhold.log` improved in 46/60 CPU pairs
and 59/60 allocation pairs. Nullable smallint moved from −3.4% CPU
in `jdhold.log` to +4.5% in the final comparison. Its allocation fell
in all twelve pairs. Moving frames return before binding. Moving int4
varied from −1.1% to +11.1% in the two comparisons.

The full supplemental comparison in `jdfpairs.log` passed 27/39 CPU and
39/39 ready-relative RSS pairs at 3×, with 5/39 CPU and 39/39 RSS at
2×. Absolute peaks were 159,760 KiB Lisp and 17,980 KiB C. Cast
reached 2.70× median CPU and FILTER 2.77× with a 3.25× worst pair.
All 15 moving frame pairs passed 3×. Suite v1 remains unchanged.

Searched CASE took 12.30× median CPU with 2.713 ms median GC CPU.
Min/max took 7.05× with no measured GC. Simple CASE and LEAD took
3.11× and 3.99×. Running those four cases alone in the same order
(`jdisolate.log`) gave 3.61×, 3.72×, 3.82× and 4.01× with no measured
GC. CPU passed 2/12 and RSS 8/12 at 3×. The first server already had a
325,588 KiB peak before measurement, against 177,044 KiB ready RSS.
All four of its observations inherited that peak with unchanged
177,504 KiB RSS before and after each query. C peaked at 17,836 KiB.
These observations cannot establish the first server's post-ready peak.

## Window conditional expressions

In `jeprof.log`, expression evaluation accounted for 46.3% of 147 simple
CASE samples and 28.0% of 186 min/max samples, inclusive. Window inputs
now share the checked integer CASE reader with aggregate sort keys.
The window reader also binds simple CASE, COALESCE, GREATEST and LEAST.
Like [ExecInitExprRec](../backend/executor/execExpr.c), it saves the
simple CASE test once and skips unselected arms. For extrema, it evaluates
all arguments into private slots before calling the existing syntax-only
built-in. If a child cannot be bound, the interpreter evaluates the
expression.

Local archive `../pg-ha-artifacts/pg-window-conditional.CCijQm` uses the
[group replay](#window-group-replay) cases and ABBA schedule. Swap the
window argument binder from `fec4aaa66e8` and the candidate on the same
server. The initial prototype compared extrema as it read each argument.
It won all 24 affected CPU pairs in `jeab.log`. After reusing the built-in
descriptor, the final version won 23/24 CPU and 19/24 allocation pairs
in `jefab.log`. Changes are medians of paired percentages.

| Case | CPU | Allocation | Faster pairs |
|---|---:|---:|---:|
| Searched CASE | −26.6% | −3.9% | 7/8 |
| GREATEST and LEAST | −19.1% | −13.4% | 8/8 |
| Simple CASE | −29.8% | −7.0% | 8/8 |

The ten holdouts in `jefhold.log` exercise existing input shapes.
CPU improved in 25/60 pairs and allocation in 34/60. Whole and partition
spill controls slowed by 9.9% and 10.4%. In twelve reversed ABBA blocks
per case (`jecheck.log`), whole slowed by 5.2% with 9/24 CPU wins and
partition by 4.0% with 11/24. Individual whole pairs ranged from −59%
to +132%. Both versions bind the same column reader for these queries
and allocation moved by less than 1%. The CPU effect remains uncertain.
Smallint and Unicode follow-ups measured −1.7% and +0.5% CPU.

The 13-query C comparison (`jefpairs.log`) passed 28/39 CPU and
39/39 ready-relative RSS pairs at 3×, with 3/39 CPU and 39/39 RSS
at 2×. Absolute peaks were 159,980 KiB Lisp and 18,200 KiB C.
The first prototype passed 26/39 CPU pairs at 3×. The table keeps
the full comparison separate from the four-case diagnostic in
`jeisolate.log`. Suite v1 is unchanged.

| Median CPU vs C | All 13 queries | Four queries only |
|---|---:|---:|
| Searched CASE | 11.71× | 2.27× |
| GREATEST and LEAST | 3.03× | 3.09× |
| Simple CASE | 2.60× | 2.62× |
| LEAD | 3.14× | 4.15× |

Searched CASE incurred 2.589 ms median GC CPU in the full order.
The isolated comparison passed 5/12 CPU and 12/12 RSS pairs at 3×,
with peaks of 159,376 KiB Lisp and 17,856 KiB C. LEAD uses a separate
path. Copying sort values accounted for 33.1% of its 242 profile samples
before the change and 25.2% of 262 afterward (`jefprof.log`), inclusive.

## Lazy window partition replay

[window_gettupleslot](../backend/executor/nodeWindowAgg.c) requires fetched
values to survive subsequent spool operations. Private decorated rows
with scalar keys and payloads can transfer to the Lisp spool as they
arrive. Lookup readers keep those immutable values. Output readers copy
the writable row vector. Mutable payloads still need independent copies.
Spilled rows follow the indexed decoder, and metadata keeps its existing
copy and restore rules. The regression test holds a lookup across the
first spill and seeks the output reader back to the original row.

Local archive `../pg-ha-artifacts/pg-window-relative.aHHCKV` uses the
[group replay](#window-group-replay) cases and ABBA schedule. Swap the
partition producer, partition reader and row-value projector from
`cb110d9219a` with the new versions in the same server. Both arms share
the replay implementation. The prior versions use its default copies.
LEAD saved 19.6% CPU in `jfab.log` and 22.7% in `jffab.log` after
review. The final change saved 32.4% allocation. LEAD improved in
seven of eight CPU pairs and all eight allocation pairs.

The extra comparisons in `jfflookup.log` use the same 1,000-row inputs,
four ABBA blocks on CPU 6 and 4 MB work memory except for the 64 kB
spill control. Every query checks all rows against C. The varchar
fixture uses explicit 118–127 character values after two setup attempts
with unsupported SQL (`jfrel`, `jfrelative`). The table reports median
paired changes.

| Lookup | CPU | Allocation | Faster pairs |
|---|---:|---:|---:|
| bigint LAG | −17.6% | −28.1% | 8/8 |
| Partitioned smallint LEAD | −22.4% | −28.7% | 7/8 |
| LEAD IGNORE NULLS | −15.4% | −25.5% | 6/8 |
| FIRST, LAST and NTH_VALUE | −21.4% | −32.2% | 7/8 |
| LAG, SUM and RANK | −17.7% | −23.7% | 8/8 |
| varchar(127) LAG | −2.0% | −3.5% | 6/8 |
| bigint LAG at 64 kB | −0.1% | −2.3% | 4/8 |

The full supplemental comparison (`jffpairs.log`) passed 30/39 CPU and
39/39 ready-relative RSS pairs at 3×. At 2× the counts were 8/39 and
39/39. Absolute peaks were 159,992 KiB Lisp and 18,232 KiB C.
LEAD took 2.67× median CPU with a 3.19× worst pair. FILTER took
3.22×. Searched CASE took 11.99× with 2.64 ms median GC CPU.

In the separate four-case diagnostic (`jfisolate.log`), LEAD took
3.36× and searched CASE 2.17× with no measured GC. At 3×, CPU
passed 7/12 and RSS 12/12 with peaks of 159,016 KiB Lisp and
17,908 KiB C. Suite v1 is unchanged. In the new LEAD profile
(`jffprof.log`), copying sort values accounted for 5.6% of 214 samples
and sizing spill values accounted for 20.1%, inclusive.

## Projected sort keys with metadata

The [tuplesort implementation](../backend/utils/sort/tuplesortvariants.c)
can read secondary keys from retained tuples. Lisp sorts already reused
projected slots for bare vectors. Rows carrying source metadata now use
the same lookup on the projection half of the pair. Orders with any
computed expression still cache their evaluated keys. Top-N keeps its
existing collector. Run accounting now measures the smaller item using
the existing spill estimator.

Local archive `../pg-ha-artifacts/pg-spill-sizing.1UEQUw` includes the
discarded sizing experiment in `candidate.patch`. It matched all 5,076
byte-count comparisons in `jgverify.log`, but had inconsistent CPU gains.
The retained sort change is in `milestone.patch`. The A/B scripts swap
`prepare-select-sort` from `18d935a90e6` and the candidate on the same
server, sharing the slot accessor. They use the existing [window
cases](#window-group-replay) and [relative lookups](#lazy-window-partition-replay).

At 64 kB work memory, `jgbytes.log` measured initial sort runs before
intermediate merges. Each of the six lookup queries saved one run.
Together they fell from 90 to 84 runs and from 850,699 to 793,699
bytes. Both arms matched all 1,000 C result rows per query.

In `jgfhold.log` all 24 sorted partition, whole, peer and prefix pairs
allocated less, with median paired savings of 7.1–10.5%. CPU improved
in 13/24. Peers took 8.7% more CPU, while partition took 7.3% less.
In `jgfab.log` and `jgflookup.log`, the five moving frames, FILTER,
LEAD and seven lookup cases allocated less in 87/112 pairs and used
less CPU in 64/112. The 64 kB LAG control used 7.4% more CPU with
three wins in eight. These timings do not establish a uniform CPU gain.

The 13-query C comparison (`jgfpairs.log`) passed 33/39 CPU and
39/39 ready-relative RSS pairs at 3×. At 2× the counts were 4/39 and
39/39. Peaks were 159,900 KiB Lisp and 18,364 KiB C. FILTER and LEAD
took 3.27× and 3.11× median CPU. Searched CASE took 2.57× with no
median GC CPU. The four-query diagnostic (`jgisolate.log`) passed
5/12 CPU and 12/12 RSS pairs at 3×. Peaks were 159,256 KiB Lisp and
17,832 KiB C. Searched CASE took 3.20× and LEAD 3.05×. The
supplemental comparisons leave Suite v1 unchanged.

## Window value lookups

The [window executor](backend/executor/exec_cursor_window.lisp) binds
value, offset and default expressions once per partition. As in
[leadlag_common](../backend/utils/adt/windowfuncs.c), it evaluates the
offset and any needed default on the current row and the value on the
target row. Origin capture keeps the general evaluator. Value functions
share one indexed replay reader and reuse its seek position. Presence
metadata stays read-only and mutable resident values still detach.

`pg-window-access.9uYG5L` compares the parent projectors at
`78cea5b94d0` with the new ones in the same server. After warmup,
four ABBA rounds per query checked all 1,000 rows. The 13-query run
used the initial Lisp result as its reference. The seven lookup cases
and the separate 13-query comparison used C as their reference. Across
LEAD in `jkfab.log` and the seven [lookup cases](#lazy-window-partition-replay)
in `jkflookup.log`, 43/64 pairs used less CPU and 58/64 allocated less.
The other twelve queries in the first log serve as unchanged controls.

| Median paired change | CPU | Allocated bytes |
|---|---:|---:|
| LEAD | −6.2% | −7.7% |
| int8 LAG | −0.9% | −7.0% |
| Partitioned int2 LEAD | −2.6% | −5.0% |
| IGNORE NULLS | −5.6% | −3.1% |
| First, last and nth | −3.3% | −6.4% |
| LAG, sum and rank | −3.5% | −3.4% |
| varchar(127) LAG | −5.2% | −1.7% |
| int8 LAG at 64 kB | +5.0% | −3.2% |

The spill case saved allocation in all eight pairs but used less CPU
in only three. The earlier shared-reader trial (`jkgen.log`) showed
−0.35% spill CPU. A spill CPU improvement remains unproven.

In the supplemental 13-query C comparison (`jkfpairs.log`), 32/39 CPU
and 39/39 ready-relative RSS pairs passed 3×. At 2× the counts were
1/39 and 39/39. Absolute peaks reached 159,744 KiB Lisp and 18,096 KiB C.
LEAD passed all three pairs at 2.81× median CPU. FILTER was the only
median over target at 3.46×, with zero median GC CPU. Suite v1 is unchanged.

## Sequential reads in indexed window spills

The [C executor](../backend/executor/nodeWindowAgg.c) drains a spilled
partition to avoid alternating reads and writes. The [Lisp replay reader](backend/executor/exec_iterator.lisp)
keeps demand-driven execution. A private input stream already points to
the next record after a successful read. Restoring that ordinal preserves
its position. The first disk access and jumps to other rows still consult
the offset index. A new append is flushed before reading. The regression
test checks the producer count and compares bytes read when advancing
and seeking back to the same record.

The [lookup cases](#lazy-window-partition-replay) use 1,000 rows. At
64 kB, three queries spilled indexed partitions. The table counts
temporary-file seeks in separate syscall traces, then gives median paired
changes over eight pairs of ten executions each on CPU 6. Four blocks
alternated which reader ran first and last. The final execution in
every batch matched C row for row.

| Lookup | Seeks before → after | CPU | Allocation | Median CPU vs C |
|---|---:|---:|---:|---:|
| bigint LAG | 9,580 → 887 | −34.40% | −1.77% | 9.65× |
| LEAD IGNORE NULLS | 9,147 → 1,236 | −30.92% | −1.50% | 9.60× |
| varchar(127) LAG | 9,877 → 914 | −27.82% | −0.95% | 7.63× |

CPU and allocation fell in all 24 affected pairs against `ca922812e57`.
The other three queries had no temporary seeks in either trace. CPU
changed +2.40% for partitioned smallint LEAD, −0.59% for frame lookups
and +1.86% for mixed functions. These measurements repeat the paired
tests and traces after invalidating the cursor before decode so retries
seek again. The initial version saved 28.61–33.74% CPU across the same
three spilling partitions and 33.05% in the single-query spill control.
The C ratios and RSS figures below and in the table use that first version.

Three fresh C comparisons for each of the six distinct 64 kB cases
passed 0/18 CPU at 3× and 18/18 RSS growth at 2×. The three partitioned
controls measured 4.04–4.88× median CPU. Peak RSS reached 160,764 KiB
Lisp and 20,168 KiB C. The separate 13-expression run passed 36/39 CPU
at 3× and 39/39 RSS growth at 2×, peaking at 159,332 and 17,976 KiB
respectively. All CPU medians passed 3× there, including LEAD at 2.71×
without GC. Neither diagnostic changes Suite v1. The local archive
`../pg-ha-artifacts/pg-window-spill.6WtYeX` includes the traces, row
checks and raw measurements. In the final profiles (`keprof.log`), value
encoding and decoding together accounted for 66/507 direct samples for
bigint LAG and 43/397 for partitioned LEAD. The latter used external
merge sort even though it needed no partition seeks.

## Recent indexed spill frames

The [spool writer](backend/executor/exec_spool.lisp) now uses its 4 KiB
scratch buffer to retain the latest compact frames. Two-byte offsets grow
from the opposite end. The writer still writes and charges every record
and publishes the cached position only after the index write succeeds.
Readers decode owned rows without flushing the stream. Wire readers use
private storage because they may borrow bytes. When space runs out the
writer retries with its whole buffer. Sealing releases the buffer.
After the measurements, review added cleanup for an incomplete first
spill. A partially written prefix must never be treated as the latest
rows. A quota regression stops after one of three retained rows.

The same six 64 kB queries and eight paired batches of ten executions
on CPU 6 compared the new reader and writer against `7f8f6e08719`.
All results matched C. Each affected query used less CPU in all eight
pairs. The table gives median paired changes and separate syscall counts
across all temporary files. The C column uses three fresh server pairs.

| Lookup | Reads | Writes | CPU | Allocation | Median CPU vs C |
|---|---:|---:|---:|---:|---:|
| bigint LAG | 1,985 → 90 | 884 → 69 | −23.75% | +0.16% | 6.81× |
| LEAD IGNORE NULLS | 1,857 → 98 | 971 → 49 | −22.75% | −0.02% | 5.40× |
| varchar(127) LAG | 2,284 → 254 | 920 → 128 | −15.52% | +0.01% | 6.24× |

Partitioned smallint LEAD took 6.33% more CPU, with GC in five candidate
batches and one parent batch. The earlier prototype also measured +8.47%.
Reversing the starting order and using 16 pairs of 20 executions gave
−0.10% paired CPU with GC in 12 batches per arm and eight wins each.
Frame and mixed controls moved −2.00% and +0.08% in the main comparison,
then +0.98% and −1.83% in the longer check. All three kept the same
temporary-file syscall counts.

The 64 kB cases still passed 0/18 at 3× CPU and 18/18 at 2× RSS growth.
Peak RSS reached 160,776 KiB Lisp and 20,224 KiB C. The 13-expression
diagnostic passed 34/39 CPU at 3× and 39/39 RSS growth at 2×, peaking at
159,136 and 18,188 KiB respectively. FILTER and LEAD measured 3.101× and
3.006× median CPU. Suite v1 is unchanged. The local archive
`../pg-ha-artifacts/pg-compact-spill.G6Flw9` includes the controls,
traces, tests and a discarded scalar dispatch experiment.

## Reusing window order for the final projection

PostgreSQL's [WindowAgg path](../backend/optimizer/util/pathnode.c)
preserves the input ordering. The Lisp planner and executor now share the
last stage's ordering definition. A direct projection can omit a final
sort if its ORDER BY matches a prefix of those slots, including partition
keys, direction and NULL placement. The planner resolves aliases and
ordinals before checking. Arrays, WITH TIES, DISTINCT, and intervening
ProjectSet nodes keep their existing paths.

The six lookups above ran in balanced order against `4f3a71c1d0a` on
CPU 6, eight pairs of ten executions at each memory setting. Every result
matched C. Median paired changes for the three matching orders follow.

| Lookup | 64 kB CPU | Allocation | 4 MB CPU | Allocation |
|---|---:|---:|---:|---:|
| bigint LAG | −14.18% | −19.65% | −17.18% | −21.17% |
| LEAD IGNORE NULLS | −8.68% | −17.96% | −8.95% | −18.81% |
| varchar(127) LAG | −16.47% | −19.13% | −5.49% | −9.22% |

Allocation fell in 48/48 affected pairs. All six queries together saved
6.73% CPU and 10.29% allocation at 64 kB, then 4.15% CPU and 7.40%
allocation at 4 MB. The partitioned controls still sort on the final
key. Smallint LEAD, frame and mixed CPU changed +0.42%, +1.51%, −1.45%
at 64 kB and −0.61%, +4.01%, −0.01% at 4 MB. The resident frame
control saw GC in three candidate and zero parent batches. An earlier
16-pair check before sharing the stage helper measured +3.96% with
13 versus seven batches collecting. Track this control across sequences.

The three fresh-server comparisons per 64 kB query passed 0/18 at 3×
CPU and 18/18 at 2× RSS growth. Matching orders measured 6.29×, 6.58×
and 5.31× median CPU respectively. The frame control incurred 2.24–2.72 ms
of GC each time and reached 9.27×. Peak RSS was 160,788 KiB Lisp and
20,284 KiB C. The 13-expression diagnostic passed 33/39 CPU at 3× and
39/39 RSS growth at 2× with peaks of 159,536 and 18,300 KiB. FILTER and
LEAD remained above target at 3.29× and 3.34× median CPU. These checks
are separate from Suite v1. The local archive
`../pg-ha-artifacts/pg-window-order.zpaxwj` contains measurements for both revisions,
including the final `kgfab`, `kgfresident`, `kgfspairs` and `kgfpairs` logs.

## Reserving window result slots during key projection

The [C planner](../backend/optimizer/plan/createplan.c) requests a small
input tuple for WindowAgg. In Lisp the key projection created a private
row that the first window copied just to add output slots. The projection
now reserves those slots, including origin metadata when active. Only the
immediate window can take ownership. Subsequent stages still detach their
inputs. The sort and partition spill formats are unchanged.

The same six lookups ran against `8fbd9dfbf37` in eight balanced pairs
of ten executions per memory setting. The final comparison switched all
three functions, including the parent's original projection body. The
parent ignored the new width argument in the measurement harness.
Every row matched C. Allocation fell in all 96 pairs.

| Lookup | 64 kB CPU | Allocation | 4 MB CPU | Allocation |
|---|---:|---:|---:|---:|
| bigint LAG | −6.97% | −4.96% | −2.37% | −11.00% |
| smallint LEAD | −7.25% | −4.77% | +0.28% | −7.65% |
| LEAD IGNORE NULLS | +3.29% | −4.62% | −0.50% | −9.04% |
| Frame | +3.72% | −3.88% | −5.76% | −6.15% |
| Mixed | +4.48% | −3.59% | +0.99% | −5.19% |
| varchar(127) LAG | +3.36% | −2.62% | −1.46% | −3.05% |

The table gives median paired changes. Summed CPU changed +0.25% at
64 kB and −1.84% at 4 MB. Allocation fell 3.90% and 6.15% respectively.
The 64 kB varchar case collected in all eight candidate batches and two
parent batches. Running all six queries in order five times per batch
with the opposite starting arm saved 3.95% allocation and 1.00% CPU in
median, with four CPU wins in eight pairs. The clearest gain is memory
allocation. The independent 13-expression sequence saved 8.22% allocation
and 4.01% CPU in median, winning eight and seven pairs respectively.

Three fresh server pairs per query passed 39/39 CPU at 3× and 39/39
ready-relative RSS at 2× for the expression run. Peak RSS reached
159,448 KiB Lisp and 18,176 KiB C. The six 64 kB cases still passed
0/18 CPU at 3× and 18/18 RSS at 2×, peaking at 160,816 and 20,384 KiB.
The frame control collected in all three trials. The local archive
`../pg-ha-artifacts/pg-window-input.JFxBZf` contains the final
`khfab`, `khfresident`, `khsequence` and `khspillseq` measurements,
the preliminary runs and a discarded trial that deferred peer keys.
Suite v1 is unchanged.

## Retained memory for sorts with row metadata

[PostgreSQL tuplesort](../backend/utils/sort/tuplesort.c) debits the
tuple array and the storage used by each tuple. Lisp's ordinary sorts
with row metadata used a generic spill estimate even for inline fixnums
and shared SQL markers. A sample window item with one key and six source
slots occupied 192 bytes including its list cell on 64-bit SBCL. The old
charge was 585 bytes. The projected row estimator now charges 200 bytes,
including alignment slack. It counts both vectors in the pair even when
they alias, since spill decoding can recreate them separately. Arena
and top-N accounting are unchanged.

The six lookups ran against `0069762862d` on CPU 6 in eight balanced
pairs of ten executions at each memory setting. Every result matched C.
The table gives median paired changes and separate counts of initial sort
runs across each query, including the final sort where required.

| Lookup | 64 kB runs | CPU | Allocation | Median CPU vs C |
|---|---:|---:|---:|---:|
| bigint LAG | 10 → 4 | +1.44% | −5.26% | 5.66× |
| smallint LEAD | 13 → 6 | −13.23% | −5.65% | 4.65× |
| LEAD IGNORE NULLS | 10 → 4 | −12.57% | −4.65% | 6.02× |
| Frame | 15 → 8 | −10.80% | −4.53% | 4.40× |
| Mixed | 15 → 8 | −0.95% | −4.25% | 3.78× |
| varchar(127) LAG | 12 → 6 | −5.95% | −3.05% | 5.20× |

Total CPU fell 6.07% at 64 kB and allocation fell 4.43%, improving
in all 48 allocation pairs. At 4 MB CPU rose 1.06% and allocation fell
0.04%. Bigint LAG at 64 kB and mixed at 4 MB both collected in six
candidate batches and zero parent batches. Mixed measured +10.69% CPU.
Reversing the start order with 16 pairs of 20 executions gave −9.63%
for LAG and +0.23% for mixed.

The three existing 2,048-row external sorts at 128 kB changed +0.34%
in total CPU on the terminal path. Running the same sorts in derived
tables exercised row metadata. Their combined run count fell from 45
to 28. Total CPU fell 6.67% and allocation fell 2.82%. CPU improved
in 22/24 pairs and allocation in 24/24.

Three fresh server pairs per query passed 0/18 CPU at 3× and 18/18
ready-relative RSS at 2× for the spill cases, with peak RSS of 160,644
KiB Lisp and 20,408 KiB C. Frame ran without GC in all three trials.
The 13-expression diagnostic passed 39/39 CPU at 3× and 39/39 RSS
growth at 2×, peaking at 159,428 and 18,044 KiB respectively.
The local archive `../pg-ha-artifacts/pg-sort-retained.V9wvsI` contains
the allocation probe, run lengths, comparisons and regression logs.
Suite v1 is unchanged.

## Trimming fixed offset window partitions

PostgreSQL's [leadlag_common](../backend/utils/adt/windowfuncs.c)
allows a mark for stable offsets. [WindowAgg](../backend/executor/nodeWindowAgg.c)
trims its tuplestore after advancing the frame cursors. Lisp now releases
resident rows after all fixed LAG and LEAD calls and peer comparisons
have passed them. Readers retain absolute position across compaction
and subsequent spills. Dynamic offsets, IGNORE NULLS, mixed functions
and offset RANGE frames retain the full history. An unsealed peer
reader can compare private keys without copying the projected payload.

At 64 kB both 1,000-row LAG partitions previously spilled. The bigint
case now finished with 20 resident rows and varchar(127) with 50.
IGNORE NULLS still spilled. This removes partition I/O while the sorts
can still write runs. The new property checks a zero-quota stream and
a late peer group that starts spilling after several resident trims.

The six lookups ran on CPU 6 in 12 balanced pairs of 20 executions,
alternating the three changed reader and frame functions with their
`a13eb02e778` definitions on one server. Both arms used the enlarged
store structure. All rows matched C. The table shows median paired
changes at 64 kB and separate fresh-server CPU ratios.

| Lookup | CPU | Allocation | Median CPU vs C |
|---|---:|---:|---:|
| bigint LAG | −25.41% | −25.83% | 4.50× |
| smallint LEAD | +5.61% | +0.08% | 4.69× |
| LEAD IGNORE NULLS | +0.56% | −0.10% | 6.57× |
| Frame | +0.46% | −0.08% | 4.82× |
| Mixed | +0.22% | 0.00% | 3.96× |
| varchar(127) LAG | −23.40% | −8.35% | 3.50× |

Both LAG queries improved CPU and allocation in all 12 pairs each.
Smallint LEAD measured +0.51% CPU with 8/16 pairs faster when starting
in the opposite order and doubling batch length. Total CPU fell 7.64%
and allocation fell 5.18% at 64 kB. At 4 MB CPU fell 1.25% and allocation
fell 4.00%. Before the peer reader change, varchar allocation rose
3.28% at 64 kB because resident reads detached the mutable payload.

Three fresh server pairs per query passed 0/18 CPU at 3× and 18/18
ready-relative RSS at 2×, peaking at 160,832 KiB Lisp and 20,368 KiB C.
The 13-expression diagnostic passed 35/39 CPU and 39/39 RSS growth,
peaking at 159,088 and 18,236 KiB respectively. LEAD had the only CPU
median over target at 3.05×. No GC occurred in either fresh comparison.
The same 13 expressions in eight balanced pairs of ten executions on
CPU 9 used 1.32% more total CPU, including 8.05 ms more GC out of a
13.12 ms increase. Allocation fell 0.06%. LEAD measured +4.61% CPU
and then +1.02% in 16 pairs of 40 executions with reversed start order.

The store layout change requires a fresh image. The prefix rule assumes
all readers open before the first trim. A large peer group can still force
spill, after which the remaining file offsets stay fixed. An extra check
hit the existing parser restriction on CURRENT ROW to UNBOUNDED FOLLOWING.
The supported CURRENT ROW to CURRENT ROW case and 23 other SQL checks
matched C.
The local archive `../pg-ha-artifacts/pg-replay-retained.I7D7hJ` includes
the traces, timings, early trials and correctness logs. Suite v1 is unchanged.

## Forward IGNORE NULLS replay

[WinGetFuncArgInPartition](../backend/executor/nodeWindowAgg.c) keeps
its mark at the current row when skipping nulls forward. A search can
pass the next output row before finding its target. The following search
still starts after that next output row. Lisp now admits fixed forward
offsets to prefix trimming, including negative LAG. Backward IGNORE NULLS
can require the first row across a long null run. Those searches and dynamic
offsets keep full history. The nullness cache retains absolute indexes.

On CPU 6 the six lookups alternated the `9b055aeba8e` and candidate
lookback functions for 12 balanced pairs of 20 executions per setting.
All rows matched C. At 64 kB, LEAD IGNORE NULLS finished with 53 of
1,000 rows resident and no partition spill. Median paired CPU fell
21.98% and allocation fell 24.65%, both improving in all 12 pairs.
Total CPU fell 3.57% and allocation fell 3.74% across the six queries.
Bigint LAG, whose retention rule was unchanged, measured +6.20% CPU
and then −0.62% in 16 pairs of 40 executions with reversed start order.

At 4 MB total CPU rose 2.25% and allocation rose 0.03%. LEAD IGNORE
NULLS measured +5.88% CPU and then +1.99% with the longer reversed
control. Its aggregate CPU increase was 15.03 ms including 15.01 ms
of additional GC. Long null runs and large peer groups can still
force partition spill before the store can discard a prefix.

Three fresh server pairs per query passed 0/18 CPU at 3× and 18/18
ready-relative RSS at 2×. CPU medians ranged from 3.75× to 5.07×,
with IGNORE NULLS highest. Peak RSS reached 160,980 KiB Lisp and
20,384 KiB C. The independent 13 expressions passed 38/39 CPU and
39/39 RSS growth, with all CPU medians below 3× and peaks of 159,244
and 18,364 KiB. Suite v1 is unchanged. The local archive
`../pg-ha-artifacts/pg-forward-null.hlGQAC` contains the traces, timings,
332 window differential cases and 33 additional SQL comparisons.

## Writing blocks of sorted records

The six 64 kB queries used 36 initial runs. Three queries streamed
disjoint runs and the other three merged two to five inputs at a time.
Trying the sequential spill block reader saved 0.64% CPU overall while
raising allocation 0.93%. The independent derived and terminal sorts
used 1.06% and 4.79% more CPU. That read experiment was discarded.

PostgreSQL's [LogicalTapeWrite](../backend/utils/sort/logtape.c) fills
a block before sending it to the tape set. Ordinary Lisp sorts now pack
complete frames in the existing 4 KiB scratch buffer before writing
and charging them together. A record that does not fit is retried
after flushing the completed prefix. An empty-buffer miss goes directly
to the general writer. A separate trace counted 290 temporary-file
accounting calls across the six queries, down from 9,000. Both arms
charged 595,340 bytes with identical totals per query.

On CPU 6 the final writer alternated with the `3061e9ce1c7` run writer
in 12 balanced pairs of 20 executions each. All rows matched C. Total
CPU fell 2.03% and allocation rose 0.01%. Median paired CPU fell for
all six queries. The earlier trial with the opposite start order and
an extra encoding attempt on empty-buffer misses saved 3.19% total CPU.

| Lookup | Paired CPU | Accounting calls | Median CPU vs C |
|---|---:|---:|---:|
| bigint LAG | −2.11% | 1,000 → 26 | 3.95× |
| smallint LEAD | −3.37% | 2,000 → 48 | 4.34× |
| LEAD IGNORE NULLS | −3.42% | 1,000 → 26 | 4.60× |
| Frame | −1.07% | 2,000 → 52 | 4.57× |
| Mixed | −1.24% | 2,000 → 52 | 3.90× |
| varchar(127) LAG | −2.36% | 1,000 → 86 | 3.63× |

The three existing 2,048-row external sorts at 128 kB used eight pairs
of ten executions. Total CPU fell 3.34% inside derived tables and 2.96%
on the terminal path. Allocation fell 0.07% and 0.09% respectively.

Three fresh server pairs per query passed 1/18 CPU at 3× and 18/18
ready-relative RSS at 2×, peaking at 160,372 KiB Lisp and 20,352 KiB C.
All six CPU medians remain above target. The 13-expression control
passed 39/39 CPU and RSS growth with peaks of 159,292 and 18,104 KiB.
The local archive `../pg-ha-artifacts/pg-sort-read.x4DIIl` contains
the traces, comparisons, discarded read patch and regression logs.
Suite v1 is unchanged.

## Keeping the final sort run in memory

The scalar spill codec accounted for many samples in the preceding
profile. Inlining its scalar cases grew compiled encoder and decoder
code from 11,038 to 26,170 bytes. CPU fell 1.44% across the six lookups
and changed by +0.12% and −0.07% on the independent external sorts.
That trial was discarded.

[PostgreSQL tuplesort](../backend/utils/sort/tuplesort.c) flushes the
last run before merging. The Lisp trace showed ordinary sorts with
8–488 rows still resident at that point. The final merge now takes a
sorted list directly if the input count fits the fan-in and the retained
rows leave room for the shared 4 KiB decode buffer and a decoded item
per file. This estimates row storage and omits small merge bookkeeping
objects. The resident run participates in the disjoint range check
and otherwise joins the merge heap with its original tie breakers.
The 488-row LEAD output still required a file under this budget.

The six lookups at 64 kB alternated the `d9a3f7b3e89` and candidate
merge functions on CPU 6 in 12 balanced pairs of 20 executions each.
Every row matched C. Total CPU fell 3.77% and allocation fell 3.38%.
CPU improved in 52/72 pairs and allocation in all 72. A separate
trace measured 532,317 spill bytes, down 10.59% from 595,340.

| Lookup | Paired CPU | Allocation | Median CPU vs C |
|---|---:|---:|---:|
| bigint LAG | −4.22% | −5.02% | 3.18× |
| smallint LEAD | −5.90% | −4.81% | 4.62× |
| LEAD IGNORE NULLS | −5.53% | −4.44% | 4.54× |
| Frame | −1.77% | −2.34% | 4.72× |
| Mixed | −1.49% | −2.11% | 7.15× |
| varchar(127) LAG | −2.05% | −3.27% | 3.40× |

The three independent 2,048-row sorts at 128 kB used eight pairs of ten
executions per query. Terminal CPU fell 5.56% and allocation fell 6.93%.
Derived tables used 0.13% more CPU and 0.44% less allocation. Reverse
and forward order measured +9.49% and −9.54% CPU with opposing GC
imbalances. Reversing the start order with 12 pairs of 20 executions
gave +1.66% and +0.24%, with total derived CPU up 0.46%.

Three fresh server pairs per lookup passed 2/18 CPU at 3× and 18/18
ready-relative RSS at 2×, peaking at 160,652 KiB Lisp and 20,192 KiB C.
Mixed collected in all three trials, spending 2.22–2.90 ms on GC.
Its median ratio excluding GC was 4.18×. The table includes GC.
The 13-expression control passed 35/39 CPU and 39/39 RSS growth, with
all CPU medians below 3× and peaks of 159,564 and 18,044 KiB.
Suite v1 is unchanged. The local archive
`../pg-ha-artifacts/pg-spill-scalars.MHudgg` includes the discarded
codec patch, timings, quota boundary and early-close test logs.

## Buffered window prefix transitions

In the 64 kB LAG, SUM and RANK query, the frame aggregate callback
accounted for 646/4,000 allocation samples. Buffered frames now use the
same argument readers and transition state as streaming windows. Replay
can borrow immutable slots and still detaches mutable values. As in
[eval_windowaggregates](../backend/executor/nodeWindowAgg.c), an unbounded
prefix advances through the current frame once. When the remaining
lookups have bounded history, the partition can release rows behind
that history. Moving aggregate heads still retain their input. The
callback fell to 192/4,000 allocation samples.

The supplemental runs in `../pg-ha-artifacts/pg-window-prefix.DU6wJ3`
alternate the previous functions from `b39b0cae440` with the candidate
in a warmed server. Each of 12 pairs per query includes 20 executions
per arm checked against C. Changes below are medians of paired changes.

| Mixed query | CPU | Faster pairs | Allocation | Lower allocation |
|---|---:|---:|---:|---:|
| 64 kB | −8.13% | 12/12 | −13.45% | 12/12 |
| 4 MB | −9.22% | 11/12 | −18.64% | 12/12 |

Across all six queries total CPU fell 3.08% and 1.71% respectively.
The 13 expression controls (eight pairs of ten executions) used 0.82%
more CPU, with 8.28 ms of additional GC accounting for 8.57 ms of
additional CPU. Allocation changed by −0.06%.

Three fresh server pairs per case gave the following comparisons to C.
RSS growth uses each server's own ready baseline. Peaks are absolute KiB.

| Group | CPU ≤3× | CPU ≤2× | RSS ≤2× | Peak Lisp / C |
|---|---:|---:|---:|---:|
| Expressions | 37/39 | 12/39 | 39/39 | 159,144 / 18,172 |
| 64 kB | 1/18 | 0/18 | 18/18 | 160,808 / 20,368 |

All 13 expression CPU medians met 3×. All six 64 kB medians missed.
Mixed collected in all three trials, with median CPU 6.59× including
GC and 3.85× excluding it. Suite v1 is unchanged.

## Reusing external sort envelopes

The compact decoder accounted for 963/4,000 allocation samples on the
mixed window query. PostgreSQL's [final merge](../backend/utils/sort/tuplesort.c)
recycles memory when the caller requests the next tuple. For ordinary
SELECT sorts the merge reader owns the outer record vector, while its
row, keys and metadata can outlive that pull. Decode with reuse depth
zero to replace the outer slots without modifying their previous contents.
DISTINCT and callbacks that see sort items keep independent records.
The decoder fell to 586/4,000 samples.

The supplemental archive `../pg-ha-artifacts/pg-sort-envelope.5G7hkP`
contains the paired scripts and logs. The `kol` runs alternate the
previous SELECT iterator from `8f576c7f396` and the new one on the same
server. Every result matched C. The six 64 kB queries used 12 pairs of
20 executions each. The two independent groups of three 2,048-row sorts
used eight pairs of ten executions each at 128 kB.

| Group | Total CPU | Allocation | Lower allocation | Faster pairs |
|---|---:|---:|---:|---:|
| Windows | −1.61% | −6.49% | 72/72 | 43/72 |
| Terminal sorts | −1.27% | −6.23% | 24/24 | 13/24 |
| Derived sorts | −3.34% | −6.15% | 24/24 | 17/24 |

Allocation is the repeatable gain. Clearing each vector first cost 1.16%
window CPU. The first depth-based version measured +0.15% window CPU
and −6.49% allocation. Its 13 expression controls measured +3.20% CPU
and +0.01% allocation. With the starting order reversed the final version
measured −0.90% CPU and +0.04% allocation on those controls.

Three fresh server pairs per case passed 38/39 expression CPU comparisons
at 3× (7/39 at 2×) and 39/39 ready-relative RSS comparisons at 2×.
Absolute peaks were 159,308 KiB Lisp and 18,236 KiB C. All six 64 kB
CPU medians still missed, with 0/18 raw CPU passes and 18/18 RSS passes
at 2×. Peaks were 160,904 and 20,192 KiB respectively. The mixed query
collected in all three trials, with median CPU 6.86× including GC and
3.92× excluding GC. These diagnostics leave Suite v1 unchanged.

## Packed integer window runs

The mixed window charged 264 bytes per decorated row and required four
initial runs at 64 kB. Following the separate tuple and sort workspace
accounting in [tuplesort.c](../backend/utils/sort/tuplesort.c), reserve
space for the ordinary prefix, radix permutation, histogram and spill
workspace. Store one or two integer keys and the non-padding fields in
signed 32-bit arrays when the observed values fit. The reader rebuilds
private rows. Only the synchronous spill writer can reuse their fields.
Keep the resident list when a window requests two read positions.
Late fallback may temporarily hold packed and reconstructed rows together.

`pg-update-stages.MBL2yu/writerab.log` alternates the sort entry point
from `1fcfc93ea7b` and the packed version on CPU 9 with the shared writer.
Each of eight pairs per case runs ten queries per side and checks the
1,000 ordered rows against C. The last column uses three fresh server
pairs per case in `verified.log`.

| 64 kB case | Median paired CPU change | Allocated bytes change | Median CPU vs C |
|---|---:|---:|---:|
| bigint lag | −26.47% | −9.44% | 2.70× |
| smallint lead | −11.88% | −3.03% | 3.87× |
| nullable lead | −23.08% | −7.25% | 3.53× |
| frame | −18.38% | −5.77% | 3.87× |
| mixed | −14.36% | −5.91% | 3.06× |
| varchar(127) control | −1.91% | +0.02% | 3.43× |

All 40 integer pairs improved CPU and allocation. The varchar control
split 4/8 on CPU. At 4 MB the six cases measured −0.42% median CPU and
−0.01% allocation across 48 pairs (`resident.log`). With 4,000 rows,
the first writer increased allocation 6.7–7.8% on lag, lead and mixed.
Sharing the block encoder and reusing private rows brought the median
to −9.15% allocation and −1.77% CPU over 24 pairs (`fullrun.log`).

The final comparison passed 3/18 CPU pairs at 3× and 18/18 RSS growth
pairs at 2×. Absolute peaks were 161,188 KiB Lisp and 20,576 KiB C.
Before the writer change, `warm.log` passed 7/18 CPU and 18/18 RSS.
The first run (`pairs.log`) passed 5/18 CPU and 12/18 RSS. Its first
server already had a 332,724 KiB peak before measurement, well above
202,144 KiB ready RSS. All three reports are supplemental to Suite v1.

## Packed projected results with separate sort keys

The final ORDER BY in three partitioned cases sorts by a column absent
from the output. The [sorter](backend/executor/exec_sort.lisp) can keep
one or two evaluated signed 32-bit integer keys beside a flat vector
of projected fixnums and NULLs. Stable radix ordering preserves ties.
Like [tuplesort.c](../backend/utils/sort/tuplesort.c), the sorter can
return a resident run directly. It shares the window run budget and
spill writer. A NULL or wider key or an unsupported result layout
resumes ordinary sorting without evaluating expressions again. As with
window runs, late fallback can temporarily retain both the packed and
ordinary rows. Six 4,000-row wire checks matched C for ascending and
descending external merges with NULL and out-of-range keys.

On CPU 9 the same six queries and controls as the
[window run comparison](#packed-integer-window-runs) alternated the
sort entry point from `afccd810c5f` and the new one. Each arm ran ten
queries with all 1,000 ordered rows checked against C. EXPLAIN ANALYZE
confirmed that all three final sorts moved from disk to memory at
64 kB. CPU fell in 23/24 affected pairs and allocation in 22/24.
The last two columns use three fresh server pairs per case.

| Case | Paired CPU | Allocation | Wall | Before vs C | After vs C |
|---|---:|---:|---:|---:|---:|
| Smallint lead | −22.80% | −2.09% | −8.55% | 3.63× | 2.52× |
| Frame | −26.03% | −0.64% | −11.28% | 3.61× | 2.79× |
| Mixed | −11.95% | −0.26% | −5.88% | 2.85× | 2.33× |

The controls without a final sort changed +5.64% CPU for bigint lag,
−0.02% for nullable lead and −3.06% for varchar. At 4 MB median CPU
changed +1.03% and allocation was flat across 48 pairs. The 4,000-row
check across lag, lead and mixed saved 2.58% median CPU in 24 pairs.

At 64 kB CPU passed 12/18 at 3×, up from 3/18. Nullable lead and
varchar still missed on median. RSS growth passed 12/18 cold and
18/18 warm at 2×. Absolute peaks were 374,600/19,972 KiB Lisp/C cold
and 161,376/20,128 KiB warm. The cold server compiled during startup.
The peak difference cannot be attributed to sorting. Scripts, plans
and raw results are in `../pg-ha-artifacts/pg-projected-sort.k9IPmK`.
These diagnostics leave Suite v1 unchanged.

## Streaming forward window targets

Archive `pg-forward.A3LoQ2` starts at `c3b6e522363`. Reuse the
[six window cases](#bounded-backward-window-history) and the separate
[four scale checks](#forward-ignore-nulls-searches). Follow
[leadlag_common](../backend/utils/adt/windowfuncs.c) for forward
LEAD and negative LAG with IGNORE NULLS. The first row of each
partition can never be a target. For a fixed distance D, the newest
non-NULL value answers every remaining row before the oldest of
the last D matches. Track those positions in a ring bounded by
work_mem. Emit the default for the remaining rows at partition end.

Only a terminal projection of one repeatable lookup after a required
sort can discard source rows this way. Keep replay for row-dependent
defaults, dynamic offsets, oversized rings and volatile expressions.
The terminal reader copies partition keys and consumes a packed sort
row before the next pull. Reusing the private row matters. An earlier
version allocating fresh rows saved 13% CPU on nullable LEAD but
raised allocation 11% for offset 400 and 25% for the long NULL tail.

On CPU 9, `paired.sh` alternated the parent and candidate terminal
dispatchers within each server. Each arm checked ten ordered 1,000-row
results against C in each of eight pairs. On CPU 7, `compare.sh`
used three fresh server pairs per revision for each set with warm
caches. Cases in the same set shared each pair.
The C columns below are fresh median ratios at 64 KiB.

| Lookup | Paired CPU | Allocation | CPU wins | Parent / C | Candidate / C |
|---|---:|---:|---:|---:|---:|
| Nullable LEAD | −15.71% | −45.04% | 8/8 | 2.592× | 1.945× |
| Offset 400 | −12.93% | −34.20% | 7/8 | 0.949× | 0.866× |
| Negative LAG with NULL tail | −15.63% | −24.17% | 7/8 | 0.917× | 0.798× |

At 4 MiB nullable LEAD saved 9.49% CPU and 24.94% allocation.
Control timings varied. At 64 KiB bigint LAG rose 9.15% with
6.51 ms more GC CPU while varchar LAG fell 13.47%. At 4 MiB
the frame control rose 8.06%. Control allocation stayed within
0.6% of baseline. The sparse case uses a row-dependent default
and the ten-partition case needs a final sort. Both retain replay.

Fresh CPU passes at 3× rose from 17 to 18/18 on the six cases.
The sole parent miss was varchar LAG. The four scale checks held
12/12. At 2× CPU the two sets held 5/18 and 9/12. All RSS growth
pairs met 2× with no measured GC CPU on fresh servers.

| 64 KiB set | Lisp peak / growth KiB | C peak / growth KiB |
|---|---:|---:|
| Six before | 160,528 / 696 | 20,164 / 5,656 |
| Six after | 160,484 / 696 | 20,036 / 5,656 |
| Scale before | 160,508 / 652 | 20,228 / 5,848 |
| Scale after | 160,436 / 652 | 20,420 / 5,912 |

Eight 70,000-row comparisons at 64 KiB and 4 MiB matched C,
including offset 9,000 and a default using the requesting row.
The window differential suite covered cancellation, forced spill,
portal resume and first-row division guards. These supplemental
checks leave Suite v1 unchanged.

## Bounded backward window history

For sorted stages with only fixed backward column references, keep
one ring of preceding values per call. Following PostgreSQL's
[leadlag_common](../backend/utils/adt/windowfuncs.c), evaluate the
default only when the target is missing. IGNORE NULLS advances the
ring only on non-NULL input. All rings share a work memory budget.
The current partition key is separate. Dynamic offsets, unbounded
values and forward lookups still use replay.

On CPU 9, alternate the previous dispatcher from `4ee5ecf36eb` and
the new one in eight paired blocks per case. Each arm checked ten
1,000-row results against C. The last two columns give median CPU
ratios from three fresh server pairs per revision with warm caches.

| 64 kB case | Paired CPU | Allocation | Wall | Before vs C | After vs C |
|---|---:|---:|---:|---:|---:|
| Bigint lag | −34.93% | −39.43% | −7.18% | 3.02× | 2.22× |
| Varchar(127) lag | −41.15% | −44.78% | −18.39% | 3.65× | 2.36× |

CPU improved in 15/16 affected pairs and allocation in 16/16. At
4 MB both improved in 16/16, with CPU down 39% and 45%. At 4,000
rows bigint saved 28% CPU and 42% allocation. The four unchanged
64 kB controls varied from −15.93% to −0.37% CPU with allocation
within 0.02%. Timing differences on those controls suggest noise.

Across all six 64 kB cases, the fresh comparison passed 14/18 CPU
pairs at 3× against 10/18 on the parent. Nullable lead missed all
three (3.21× median) and varchar missed once (3.32×). No measured
query recorded GC CPU. RSS growth passed 18/18 at 2× on both builds.
Absolute Lisp/C peaks were 161,292/20,336 KiB before and
161,168/20,192 KiB after. Scripts, raw results and six additional
wire comparisons are in `../pg-ha-artifacts/pg-lag-history.E8Bj4C`.
These supplemental checks leave Suite v1 unchanged.

## Reusing readers across window partitions

PostgreSQL resets window read positions in
[begin_partition](../backend/executor/nodeWindowAgg.c). For LEAD and
LAG with RESPECT NULLS over a resident integer sort, the
[window executor](backend/executor/exec_cursor_window.lisp) can keep
the bound arguments and readers across partitions. Shift the view to
the next group, update its row count and rewind the output reader.
Every nonlocal lookup already seeks to a partition-local ordinal.
IGNORE NULLS, aggregates and RANGE offsets keep fresh partition state.

On the existing 1,000-row fixture at 64 kB, the 334-partition LEAD
query went from 334 replay views, 668 readers and 1,002 argument
bindings to one view, two readers and three bindings. The 101-partition
LAG query went from 202 readers to two. Mixed LAG, LEAD and SUM
kept 40 readers. All 16 Lisp plans matched `bc9665bc8a4` and every
result matched C.

On CPU 9 alternate six paired blocks of ten executions, then reverse
server startup and alternate eight blocks of 24. Between runs we
localized the callback that shifts the view and expanded the Rove
fixture to cross the packing threshold. The new fixture uses six
argument bindings across all 334 partitions.

| 64 kB case | CPU wins | CPU change, first / reversed | Allocation change, first / reversed | Fresh CPU median vs C, before → after |
|---|---:|---:|---:|---:|
| 334 partitions | 14/14 | −25.38% / −19.70% | −51.08% / −51.36% | 3.04× → 2.47× |
| 101 partitions | 12/14 | −6.34% / −6.54% | −22.50% / −22.53% | 2.86× → 2.28× |

Elapsed time fell 8.27% and 5.22% on the 334-partition case.
The two smaller groups of two and ten partitions split 14/28 CPU
pairs. The twelve controls outside the new path changed −0.78%
and +2.36% CPU, with only 23/96 wins in reverse order. Allocation
changed +0.01% in both. Bigint and varchar history LAG ran 4–6%
slower in both orders despite using the separate history iterator.
Keep those controls in future checks.

Three fresh server pairs per build raised passing CPU medians from
11 to 12 of 12 at 3× and from zero to two at 2×. Individual CPU
pairs went from 33 to 35 of 36 at 3× and three to ten at 2×.
Nullable LEAD missed once at 3.32× with a 2.53× median. Neither
build recorded timed Lisp GC CPU in these fresh comparisons. All
36 RSS growth pairs passed 2× on both. Absolute Lisp / C peak KiB
went from 161,104 / 20,188 to 161,568 / 20,220. Maximum growth
went from 2,232 / 5,924 to 1,396 / 5,828 KiB.

The supplemental archive is `../pg-ha-artifacts/pg-window-partitions.lOwNPX`.
All 11 P02/P06 diagnostic jobs passed. Suite v1 is unchanged.

## Partition slices over resident window sorts

PostgreSQL's [spool_tuples](../backend/executor/nodeWindowAgg.c)
checks partition equality while collecting input. For one resident
integer sort run the [window executor](backend/executor/exec_cursor_window.lisp)
can instead search the sorted partition keys for the next boundary.
Each partition gets local bookmarks into the same permutation. Each
lookup reader reuses its own decoded vectors until its next pull.
Writable output rows keep independent values and presence vectors.
External sorts, origin capture and unsupported layouts keep ordinary replay.
All seven partition queries below went from 1,000 replay appends to zero.

Compare with `1d8e79b2767` on CPU 9 at 64 kB, checking every result
against C. Alternate six pairs of ten executions, then reverse server
startup and alternate eight pairs of 24. Median paired changes follow.
The second run used less CPU in all 56 partition batches.

| Partition case | CPU change, first | CPU change, reversed | Allocation change, reversed |
|---|---:|---:|---:|
| Fixed LEAD | −28.45% | −26.61% | −20.41% |
| Frame values | −16.28% | −12.69% | −13.27% |
| LAG, SUM and RANK | −12.67% | −15.39% | −13.48% |
| Two equal partitions | −52.44% | −52.62% | −41.44% |
| Skewed partitions | −50.24% | −48.49% | −36.78% |
| 334 small partitions | −18.19% | −19.67% | −18.23% |
| LAG, LEAD and SUM | −15.39% | −14.69% | −13.03% |

Without reader-local buffers, frame and mixed queries allocated
29–44% more than the parent. The buffers also cut allocation for the
two unpartitioned dynamic offsets by 23% on reversal. The out-of-range
integer key still took ordinary replay and used 3.78% and 2.33% more
CPU across the two runs with allocation within 0.05%. Varchar LAG
moved −1.54% then +3.04%. No consistent improvement there.

Fresh C comparisons used three server pairs after compiler warmup.
Keep the original controls, dynamic offsets and four new partition
checks separate. These supplemental results leave Suite v1 unchanged.

| Case | Median CPU vs C, before → after | CPU pairs ≤3×, before → after | Final elapsed ms Lisp / C | Final Lisp bytes/query |
|---|---:|---:|---:|---:|
| Six original controls | 2.75× → 2.29× | 16/18 → 18/18 | 5.07 / 4.06 | 943,256 |
| Two dynamic offsets | 2.36× → 2.11× | 6/6 → 6/6 | 4.30 / 3.59 | 569,808 |
| Two equal partitions | 4.62× → 2.05× | 0/3 → 3/3 | 4.69 / 3.77 | 859,008 |
| Skewed partitions | 5.18× → 2.67× | 0/3 → 3/3 | 4.83 / 3.82 | 1,039,888 |
| 334 small partitions | 3.68× → 3.29× | 0/3 → 1/3 | 4.92 / 3.73 | 1,602,784 |
| LAG, LEAD and SUM | 2.26× → 2.22× | 3/3 → 3/3 | 5.41 / 4.40 | 1,134,576 |

CPU pairs at 2× rose from 3 to 8 of 36. All 36 RSS growth pairs
passed 2× before and after. Absolute peak KiB in Lisp / C went from
161,480 / 20,376 to 161,664 / 20,388. Timed Lisp GC CPU fell from
6.89 ms on varchar LAG to zero across the run.
Logs and scripts are in `../pg-ha-artifacts/pg-window-slices.yhoJO8`.

## Reusing a resident sort for window lookups

The [window executor](backend/executor/exec_cursor_window.lisp)
used to unpack a sorted run and build a second indexed copy. On each
1,000-row dynamic offset case at 64 kB, 869 rows arrived after the
replay file opened. PostgreSQL's [spool_tuples](../backend/executor/nodeWindowAgg.c)
avoids interleaving reads and writes once the tuplestore spills.
Here the [compact sort](backend/executor/exec_sort.lisp) already
has a random-access permutation. An unpartitioned window can use
that permutation directly when the whole sort fits in one compact
run and origin tracking is off. Each reader gets private decoded
values. Relative-only calls also skip the peer scan. External sorts,
partitioned windows and streaming input keep their existing behavior.
Both dynamic cases now append zero rows to replay.

On CPU 9, alternate the parent `f9e2d4b3a96` and the indexed reader
on live servers. Check every answer against C. The first run used
six paired batches of ten queries per case. The second reversed server
startup order and used eight batches of 24. All 84 affected batches
used less CPU. The six other cases had median paired CPU changes of
+2.87% and +1.00%, with allocation up 0.02% in both. The initial
varchar LAG increase of 10.81% narrowed to 1.24% on reversal.

| Affected case | CPU change, first | CPU change, reversed | Allocation change, reversed |
|---|---:|---:|---:|
| Dynamic LEAD | −58.24% | −60.59% | −37.86% |
| Dynamic LAG | −58.22% | −59.21% | −38.04% |
| Signed offsets and default | −56.18% | −58.65% | −37.73% |
| FIRST_VALUE and NTH_VALUE | −82.06% | −82.41% | −16.22% |
| Dynamic LEAD and LAG with SUM | −46.89% | −51.35% | −11.84% |
| Nullable LEAD | −27.82% | −24.27% | −2.40% |

Fresh C comparisons after compiler warmup used the same six controls
and two dynamic queries as the [offset estimate checks](#estimating-column-offsets-in-lead-and-lag).
These supplemental measurements leave Suite v1 unchanged.

| 64 kB case | Median CPU vs C, before → after | CPU pairs ≤3×, before → after | Final elapsed ms Lisp / C | Final Lisp bytes/query |
|---|---:|---:|---:|---:|
| Dynamic LEAD | 5.22× → 2.34× | 0/3 → 3/3 | 4.43 / 3.68 | 685,072 |
| Dynamic LAG | 5.20× → 2.08× | 0/3 → 3/3 | 4.28 / 3.71 | 684,400 |
| Six original controls | 2.83× → 2.78× | 10/18 → 13/18 | 5.53 / 3.93 | 1,013,568 |

The frame and varchar LAG medians still missed at 3.11× and 3.29×.
Varchar LAG recorded 6.49 ms GC CPU across three executions.
Neither dynamic case recorded GC. All 24 growth pairs passed 2×
before and after. Absolute peak KiB in Lisp / C went from
161,472 / 20,224 to 161,916 / 20,404.

An intermediate run after formatting had a 338,260 KiB Lisp peak
before its first timed query, with 191,144 KiB resident at ready.
All eight growth pairs on that first server missed. The other
16 passed at 2×. CPU passed 15/18 controls and 6/6 dynamic pairs.
The [property](t/rove/window-tests.lisp) checks writable output,
presence and forced spill. [Interop](t/interop/windows.py) checks
binary portal resumption without spill. Portal lifecycle and spill
crash recovery passed. Raw samples, including the intermediate run,
are in `../pg-ha-artifacts/pg-window-storage.t7HDui`.

## Estimating two-column offsets in LEAD and LAG

The [startup estimator](backend/executor/exec_plan_cost.lisp) can now
price `lead(v, k + v)` and other single integer sums, differences and
products returning int4. Like PostgreSQL's [eqjoinsel_inner](../backend/utils/adt/selfuncs.c),
it pairs common values using their frequencies. It also integrates the
remaining histogram buckets using the [single-column rule](#estimating-column-offsets-in-lead-and-lag).
Two different columns are assumed independent. Correlation may bias
the result. Two references to the same column use a single draw.
Variable divisors, sampled overflow and incomplete histograms can still
leave costs unavailable.

The [interop test](t/interop/windows.py) checks C total cost and native
first-row demand. In 200 rows, four equally frequent offsets (−20, 500,
zero and NULL) each occur with both +10 and −10. Only three of the
eight sums require reading ahead. Capping each at the partition end
gives mean demand of 52 rows. The first lookup reads 200 under LIMIT 1.
Subtracting a column from itself requires one row, for both common
values and histogram data. A [property](t/rove/window-tests.lisp)
checks weighted estimates against explicit nullable pairs.

This changes EXPLAIN estimates only. The twelve 64 KiB controls passed
12/12 CPU medians and 35/36 CPU pairs at 3×. Bigint LAG measured 1.80×
median and 3.255× worst with no GC. Nine CPU pairs and all 36 RSS growth
pairs met 2×. Maximum peak / growth in KiB was 161456 / 2072 for Lisp
and 20300 / 5848 for C. The supplemental archive is
`../pg-ha-artifacts/pg-window-columns.7yIZBc`. Suite v1 is unchanged.

## Estimating column offsets in LEAD and LAG

[WindowAgg startup](backend/executor/exec_plan_cost.lisp) now uses
ANALYZE statistics when the offset is a direct `int4` column.
As in [cost_windowagg](../backend/optimizer/path/costsize.c), total
cost includes the window function and input expressions. Native
startup also accounts for the rows the executor reads to reach the
first target. NULL, zero and backward offsets need only the current
row. Forward demand includes the current row and uses the analyzed
non-NULL density of the value column for IGNORE NULLS.

Cap each distance at the partition size before averaging. Weight
common values by frequency and use the mean demand at each pair of
histogram endpoints for the remaining equal-depth buckets. This
assumes a representative first offset. Ordering and correlations can
violate that assumption. For multiple calls the planner uses the
largest individual estimate. Computed offsets and residual samples
without histogram bounds still leave the estimate unavailable.

The [interop checks](t/interop/windows.py) compare total cost with C
and check native startup separately from actual input under LIMIT 1.
With equal frequencies of −20, 500, zero and NULL on 200 rows,
LEAD estimates 51 rows and LAG estimates six. The first offset is
500, so actual demand is 200 and one respectively. A column of
40s against alternating NULLs consumes the predicted 81 rows.
All 118 P06 reference records and nine execution node sequences
matched the integrated qualification.

This changes EXPLAIN only. In the separate 64 kB execution checks,
the original six controls passed 12/18 CPU pairs at 3×. Nullable LEAD
and varchar LAG each missed all three. Two additional queries on the
same 1,000 rows ordered by v used offsets k from zero through nine.

| Expression | CPU median vs C | Elapsed ms Lisp / C | Lisp bytes/query | CPU pairs ≤3× |
|---|---:|---:|---:|---:|
| lead(v, k) | 4.84× | 5.51 / 3.67 | 1,025,200 | 0/3 |
| lag(b, k) | 5.06× | 5.46 / 3.65 | 993,632 | 0/3 |

Neither dynamic case recorded GC time. All 18 original and six
additional RSS growth pairs passed 2×. Absolute peaks across both
sets reached 161,572 KiB in Lisp and 20,028 KiB in C. The archive
is `../pg-ha-artifacts/pg-window-offset.blrKih`.

## Estimating IGNORE NULLS startup

The [WindowAgg estimator](backend/executor/exec_plan_cost.lisp)
now uses analyzed non-NULL density for fixed lookups on base columns,
including windows without a sort. As in
[WinGetFuncArgInPartition](../backend/executor/nodeWindowAgg.c),
an offset of zero selects the current row. A forward offset of N
starts after that row. Its estimated demand is one plus N divided by
the density. Frame searches start at the first eligible row. The
estimate accounts for stopping at a peer boundary or probing once
beyond a ROWS frame, and caps demand at the estimated partition size.
Clustered NULLs can violate the independent draw assumption.

[Window interop](t/interop/windows.py) checks C total costs and native
first-row demand under LIMIT 1. The 200-row fixture fits in the ANALYZE
reservoir. Alternating NULLs gave 80 scan rows for the 40th non-NULL
frame value and 81 for LEAD or negative LAG by 40. An all-NULL forward
search reached 200 rows. With ROWS ending at the current row, the
40th-value search stopped at row two. Dynamic offsets and expressions
of unknown density can still leave costs unavailable.

This affects EXPLAIN estimates only. The six supplemental 64 kB
controls passed 13/18 CPU pairs at 3× and 18/18 RSS growth pairs at
2×, with absolute peaks of 161256 / 20008 KiB for Lisp / C. Nullable
LEAD and the frame case each missed once. Varchar LAG missed three
times with GC taking 2.17–2.52 ms per query and median allocation
of 982944 bytes. The local archive is
`../pg-ha-artifacts/pg-window-demand.ratfZP`.

## Forward IGNORE NULLS searches

The fixed forward LEAD and negative LAG paths used to restart at each
output row and recount cached non-NULL rows. A long NULL tail could
require quadratic work. Each partition now keeps the previous target
position. If the current row is NULL, re-evaluate that target. Otherwise
find one new match. Exhaustion lasts until the partition ends, with the
default still evaluated on each requesting row. This preserves the
target evaluation in C's WinGetFuncArgInPartition. Dynamic offsets and
uncached expressions keep the original search.

Supplemental diagnostics against `0b27528af34`, 1,000 rows, 64 kB,
three independent C pairs each. The four scale checks are separate
from the existing six cases and from frozen Suite v1. A/B columns are
median paired changes from switching the binder and scanner in one
live server, eight alternating pairs of ten queries per case.

| Scale check | Parent CPU / C | Final CPU / C | A/B CPU | A/B allocation |
|---|---:|---:|---:|---:|
| Every 300th value present | 5.98× | 2.05× | −66.4% | −3.9% |
| Offset 400 | 8.03× | 2.38× | −70.1% | −5.2% |
| Negative LAG with NULL tail | 6.49× | 2.26× | −69.2% | −9.1% |
| Ten partitions | 3.19× | 2.96× | −0.5% | −1.0% |

CPU improved in all 24 A/B pairs for the first three cases. Scale
checks passed 10/12 CPU pairs at 3×, up from 0/12. Offset 400 and
ten partitions each missed once. The existing six cases passed 12/18,
down from 13/18. Short nullable LEAD moved from 3.30× to 3.57× C,
flat in A/B (−0.09%). The varchar LAG control remained over budget
(6.52× to 7.11×). Unaffected controls varied from −3.7% to +4.4%
CPU in A/B. All 12 and 18 RSS growth pairs passed 2× on both builds.
Absolute Lisp/C peaks in KiB were 161,576/20,024 to 161,060/20,028
for scale and 161,288/20,220 to 161,324/19,968 for the existing cases.

Archive `../pg-ha-artifacts/pg-window-forward.jZ8knL` contains
`finalreport.py`, `abrept.py`, scripts and logs. The exploratory
`after` logs include a discarded peer reader change. The final logs
retain ordinary peer handling. Binary portal tests crossed replay
spill, exhaustion and partition reset. A separate 70,000-row 64 kB
comparison exceeded the resident nullness map budget and matched C.

## Resident window group replay

The FILTER profile in `pg-window-access.9uYG5L/jkprof.log` showed
27/147 samples in recursive row sizing. Both the sort and the window
buffer charged rows. PostgreSQL's [WindowAgg](../backend/executor/nodeWindowAgg.c)
uses separate read positions in its tuplestore. For whole partitions
and RANGE peers, pg-lisp can keep two forward positions in the sorted
list when it fits in memory. The aggregate cursor reads ahead by up to
one row. The output cursor consumes exactly the rows in the completed
group, detaching mutable fields and presence metadata. Unsorted input,
origin capture and external sorts retain the spillable group buffer.

`pg-window-groups.OQrJs9` alternates the window executor from
`20c079ab714` and the new executor in one server with a shared sorter.
`jlfab.log` checks all 1,000 rows against the initial Lisp result across
four ABBA blocks. The other twelve queries do not use the new cursor.
`jlfresident.log` uses the 4,000-row [group cases](#window-group-replay)
at 4 MB on CPU 6 with three ABBA blocks, checking totals against C and
the fixture. Median paired changes follow.

| Case | CPU | Allocated bytes | Faster pairs |
|---|---:|---:|---:|
| Partitioned FILTER | −14.0% | −8.3% | 8/8 |
| Partition | −8.8% | −11.5% | 5/6 |
| Whole frame | −13.8% | −11.0% | 5/6 |
| RANGE peers | −12.9% | −9.5% | 5/6 |

Allocation fell in all 26 affected pairs. The prefix control skips
group replay. All ten controls in `jlfhold.log` matched C. At 64 kB
the partition, whole and peer cases changed allocation by less than
0.4% each. Their CPU changes ranged from −28.4% to +1.2% on the
unchanged spill path.

In the supplemental 13-query C comparison (`jlfpairs.log`), FILTER
passed all three pairs at 2.56× median CPU. Its Lisp median was 1.01 ms
and C took 0.40 ms. Overall 31/39 CPU and 39/39 ready-relative RSS
pairs passed 3×. At 2× the counts were 1/39 and 39/39. Absolute peaks
were 159,792 KiB Lisp and 18,356 KiB C. Min/max and simple CASE took
3.29× and 3.11× median CPU. Both use unsorted whole partitions and
showed no paired CPU regression in `jlfab.log`. Suite v1 is unchanged.

## Shared results for unpartitioned windows

When a fresh, unbounded wire Execute projects only aggregate slots
from one unordered, unpartitioned whole frame, every row has the same
output. As in [eval_windowaggregates](../backend/executor/nodeWindowAgg.c),
the executor runs each transition once per input row and reuses the
result across peers. It counts rows while consuming input and releases
the transition state before sending the repeated result. Aggregate
state can still spill. Empty input emits nothing. Source columns, row
receivers, suspended execution, origin capture, instrumentation and
running ROWS frames retain the ordinary executor.

Local archive `pg-window-repeat.RBpXuh` compares the admission check
enabled and disabled in one server on top of `cffd88754c3`. Each
query has four ABBA rounds after warmup. `jmfab.log` checks all 1,000
rows against the initial Lisp result. The six affected queries used
less CPU in 44/48 pairs and allocated less in 48/48. The table shows
median paired changes and separate median C ratios from `jmfpairs.log`.

| Expression | CPU | Allocated bytes | CPU vs C |
|---|---:|---:|---:|
| Integer cast | −29.1% | −53.2% | 2.08× |
| Stored function | −14.1% | −32.7% | 1.76× |
| Multiple casts | −30.3% | −53.1% | 2.02× |
| Searched CASE | −29.5% | −49.8% | 1.82× |
| Min/max | −29.2% | −49.8% | 2.42× |
| Simple CASE | −27.4% | −48.1% | 1.95× |

The [window tests](t/interop/windows.py) supply the count, filtered
count, text length and lookup controls in `jmfhold.log`. All rows
matched C. Count, filtered count and text length saved 31.0%, 25.1%
and 22.0% CPU at 4 MB. Count saved 54.9% CPU at 64 kB. Together these
four cases saved CPU in 31/32 pairs and allocation in 32/32.

The supplemental C comparison passed 35/39 CPU and 39/39 ready-relative
RSS pairs at 3×, including all 18 affected pairs. At 2× the counts were
12/39 and 39/39. Absolute peaks reached 159,876 KiB Lisp and 18,236 KiB C.
One FILTER pair and all three LEAD pairs exceeded 3×. LEAD took 9.30×
median CPU. All three fresh servers recorded GC during LEAD, the last
query, with 2.44 ms median GC CPU out of 4.04 ms total CPU.

For a separate check, `jmfull.log` alternates complete 13-query sequences
on one warm server. LEAD recorded no GC in either arm and used 5.6% more
paired CPU (0.9% more in the per-query comparison). The full sequence
used 10.7% less paired CPU including GC and allocated 15.3% less.
These diagnostics leave Suite v1 unchanged.

## Numeric text output for window results

On `fd9e77585ac`, SB-SPROF attributed 11.1% of int4 AVG samples and
8.6% of mixed samples to SQL-NUMERIC-OUTPUT. The [DataRow encoder](backend/executor/exec_result.lisp)
now writes finite numeric coefficients with up to 64 magnitude bits
directly into the frame using the integer wire encoder. It places the
decimal point and preserves display scale as in [numeric.c](../backend/utils/adt/numeric.c).
Large coefficients and special values use the general formatter.

The local archive `../pg-ha-artifacts/pg-window-profile.gtSk7i` includes
profiles, the REPL trial and five compiled ABBA rounds on CPU 6 switching
the encoder against `fd9e77585ac`. Times are median ms per query and
allocation is decimal MB. Both median GC CPU times were zero. All output
matched C. The four AVG cases used less CPU in 35/40 comparisons.

| Case | CPU before / after | Wall before / after | Allocation before / after | Faster pairs | Fresh CPU median vs C |
| --- | ---: | ---: | ---: | ---: | ---: |
| int2 | 1.70 / 1.46 | 5.14 / 4.87 | 1.21 / 0.88 | 9/10 | 2.897× |
| int4 | 1.69 / 1.49 | 5.07 / 5.12 | 1.21 / 0.88 | 8/10 | 2.830× |
| int8 | 1.62 / 1.43 | 5.07 / 4.84 | 1.21 / 0.88 | 9/10 | 2.790× |
| Mixed | 2.04 / 1.86 | 5.73 / 5.65 | 1.29 / 0.98 | 9/10 | 2.544× |
| SUM and COUNT | 1.38 / 1.37 | 4.94 / 5.06 | 0.85 / 0.85 | 4/10 | 2.885× |

Three fresh pairs of servers on CPU 9 passed 14/15 CPU comparisons at
3×, up from 4/15. One int4 observation reached 3.095×. RSS growth passed
15/15 at 2× and peaked at 0.160× C. Absolute peaks were 159,388 KiB Lisp
and 17,652 KiB C. These diagnostics are outside Suite v1.

The ten [replay controls](#compact-replay-for-window-aggregates) return
one summary row each. In three ABBA rounds peer CPU rose 15.92% (1/6
faster) and partition CPU rose 4.51% (0/6 faster). Twelve BAAB rounds
with the same controls put peers 0.74% faster (12/24) and partitions
0.85% slower (13/24). The other eight medians ranged from 1.68% faster
to 2.19% slower. All results matched C in both comparisons.

The [numeric text property](t/rove/logical-extended-protocol-tests.lisp)
compares 300 generated coefficients and scales with the general formatter
and checks that an undersized field stays untouched. Strict compilation,
2,410 Rove tests, 1,177 legacy checks, 331 window cases, 1,680 C comparisons
and sort arena recovery passed.

## Moving aggregate inputs

Like [C WindowAgg](../backend/executor/nodeWindowAgg.c),
the [window executor](backend/executor/exec_cursor_window.lisp) prepares
the argument and FILTER for reuse on both frame boundaries. Rejected rows
skip argument evaluation. Integer comparisons use the existing row predicate
and other filters retain ordinary expression evaluation.

The local archive `../pg-ha-artifacts/pg-frame-inputs.RSFnqc` compares
the compiled change with the functions from `97f40e54ca1`. Five ABBA rounds
on CPU 6 measured median CPU and elapsed ms and decimal MB per query.
Median GC CPU was zero for both paths. All rows matched C.

| Case | CPU before / after | Wall before / after | Allocation before / after | Faster pairs | Fresh CPU median vs C |
| --- | ---: | ---: | ---: | ---: | ---: |
| int2 | 1.69 / 1.75 | 4.95 / 5.10 | 1.21 / 1.21 | 4/10 | 2.903× |
| int4 | 1.72 / 1.71 | 5.05 / 5.05 | 1.21 / 1.21 | 5/10 | 3.202× |
| int8 | 1.73 / 1.66 | 5.07 / 5.00 | 1.21 / 1.21 | 10/10 | 3.240× |
| Mixed | 2.48 / 2.07 | 6.10 / 5.71 | 1.29 / 1.31 | 9/10 | 2.870× |
| SUM and COUNT | 1.40 / 1.45 | 4.95 / 4.97 | 0.85 / 0.84 | 4/10 | 3.021× |

The mixed query improved 16.7%, consistent with 16.4% in the initial
REPL trial. Unfiltered int2 and SUM with COUNT were slower in the compiled
comparison and faster in the trial. The ten [replay controls](#compact-replay-for-window-aggregates)
matched C. Their CPU medians varied from 3.63% faster to 3.73% slower.
Those frames do not exercise inverse transitions.

Three fresh pairs of servers on CPU 9 passed 4/15 CPU comparisons at 3×
and 15/15 RSS growth comparisons at 2×. Maximum growth was 0.156× C.
Absolute peaks were 159,236 KiB Lisp and 17,652 KiB C. These diagnostics
are separate from Suite v1.

After measurement, the input reader vectors were named explicitly and
their construction was tightened to match the simple-vector declarations.
The archive includes both patches. Verification covered 2,409 Rove tests,
1,177 legacy checks, strict compilation, 331 window cases, 1,680 C
comparisons for defaults, constraints and aggregates, and sort arena recovery.

## Resident window partition readers

The [WindowAgg executor](backend/executor/exec_cursor_window.lisp) can
read sealed, resident partitions directly when each entry pairs a decorated
row with its source presence. Boundary and transition readers borrow
the item. Projection borrows the key and copies the padded row and presence.
Spilled, lazy and origin-bearing partitions use the general replay reader.

The local archive `../pg-ha-artifacts/pg-row-copy.vEnRZ2` compares the
reader against the [previous replay path](#window-replay-ownership) with
five ABBA rounds on CPU 6. Every result matched C. Times are median ms per
query, allocation is decimal MB and median GC CPU was zero for both paths.

| Case | CPU before / after | Wall before / after | Allocation before / after | Faster pairs | Fresh CPU median vs C |
| --- | ---: | ---: | ---: | ---: | ---: |
| int2 | 1.96 / 1.74 | 5.36 / 5.13 | 1.24 / 1.21 | 8/10 | 3.302× |
| int4 | 2.00 / 1.78 | 5.45 / 5.36 | 1.24 / 1.21 | 10/10 | 3.177× |
| int8 | 2.03 / 1.91 | 5.39 / 5.37 | 1.24 / 1.21 | 8/10 | 3.185× |
| Mixed | 2.71 / 2.51 | 6.36 / 6.11 | 1.33 / 1.30 | 8/10 | 3.327× |
| SUM and COUNT | 1.57 / 1.43 | 4.99 / 4.88 | 0.88 / 0.85 | 9/10 | 2.718× |

Three fresh server pairs on CPU 9 passed 5/15 CPU comparisons at 3×
and 15/15 RSS growth comparisons at 2×. Maximum growth was 0.153× C.
Absolute peaks were 159,180 KiB Lisp and 17,716 KiB C. The ten
[replay controls](#compact-replay-for-window-aggregates) matched C in
three ABBA rounds. Their median CPU changes ranged from 4.05% faster
to 1.64% slower. These controls use other frames and do not demonstrate
a general speedup. Suite v1 is unchanged.

The table reports the final reader with a closed-store check. Before
that check the reader won 46/50 Lisp comparisons and passed 4/15 against
C. Both trials are archived. Strict compilation, 2,408 Rove tests, 1,177
legacy checks, 331 window cases, 1,680 C comparisons and sort arena
recovery passed. The bookmark test verifies shared keys and isolates
scalar rows, mutable values and presence vectors across readers.

## Window replay ownership

Window decoration allocates private key and row vectors. Eager partition
and peer buffers can keep those vectors when all slots are immutable
scalars. Mutable payloads and metadata still follow the ordinary copying
rules. Window projection fills the private output vector after transition
evaluation, copying shared aggregate values for each peer. An independent
experiment removing duplicate sort keys saved about 32 KB per query but
showed no consistent CPU benefit, so the sort implementation is unchanged.

The local archive `../pg-ha-artifacts/pg-window-sort.58Ke5w` uses the
same five moving queries as the [decimal comparison](#decimal-division-in-moving-aggregates).
Five ABBA rounds on CPU 6 alternated the buffered iterator and projector
from `72b35bb8541` with the revised functions. Every result matched C.
Median GC CPU was zero for both. CPU and elapsed times are milliseconds,
and allocation is MB per query.

| Case | CPU before / after | Wall before / after | Allocation before / after | Faster pairs | Fresh CPU median vs C |
| --- | ---: | ---: | ---: | ---: | ---: |
| int2 | 1.96 / 1.93 | 5.39 / 5.34 | 1.40 / 1.24 | 7/10 | 3.25× |
| int4 | 2.06 / 1.90 | 5.53 / 5.27 | 1.41 / 1.24 | 10/10 | 3.43× |
| int8 | 2.03 / 1.97 | 5.49 / 5.38 | 1.42 / 1.24 | 8/10 | 3.38× |
| Mixed | 2.74 / 2.63 | 6.30 / 6.47 | 1.54 / 1.33 | 8/10 | 3.61× |
| SUM and COUNT | 1.70 / 1.64 | 5.33 / 5.27 | 1.08 / 0.88 | 6/10 | 2.91× |

On CPU 9 the three fresh server pairs met 3× CPU in 3/15 observations,
down from 8/15. Median C CPU fell for all five cases, including 0.72 to
0.58 ms on int2. Median Lisp CPU fell in four cases but rose from 2.09
to 2.15 ms on int4. All 15 growth ratios were below 0.16× C. Absolute
peaks were 159,276 KiB Lisp and 17,460 KiB C. Suite v1 is unchanged.

Three more ABBA rounds used the ten [compact replay window cases](#compact-replay-for-window-aggregates)
with one query per sample. All ten allocated less. Resident allocation
fell from 3.18 to 2.56 MB and CPU improved in six of six pairs from
3.34 to 2.99 ms at the median. Spilling partition, whole and peer CPU
medians changed by less than 1%.

## Decimal division in moving aggregates

The [mixed window profile](#moving-integer-averages) attributed 13.3%
of samples to numeric division. The numeric routines now count decimal
digits using integer bit lengths and exact comparisons against powers
of ten. They preserve [PostgreSQL's scale choice](../backend/utils/adt/numeric.c)
and use integer quotient and remainder for division, rounding and DIV.
The same bounds check covers input exponents and finite results.

The local archive `../pg-ha-artifacts/pg-numeric-division.3UGFkd`
uses the five queries below. Five ABBA rounds on CPU 6 alternated the
division and result routines from `933ce414458` with the revised ones.
Both used the current parser and all rows matched C. Times are median
server CPU and elapsed milliseconds. Allocation is MB per query.

| Case | CPU before / after | Wall before / after | Allocation before / after | Faster pairs | Fresh CPU median vs C |
| --- | ---: | ---: | ---: | ---: | ---: |
| int2 | 2.26 / 2.00 | 5.69 / 5.52 | 1.57 / 1.41 | 9/10 | 2.72× |
| int4 | 2.28 / 2.04 | 5.80 / 5.52 | 1.57 / 1.41 | 9/10 | 3.47× |
| int8 | 2.38 / 2.07 | 5.66 / 5.52 | 1.54 / 1.41 | 10/10 | 2.97× |
| Mixed | 3.14 / 2.86 | 6.93 / 6.87 | 1.80 / 1.54 | 8/10 | 3.15× |
| SUM and COUNT | 1.77 / 1.70 | 5.49 / 5.33 | 1.08 / 1.08 | 7/10 | 2.75× |

Median GC CPU was zero throughout. Three fresh server pairs on CPU 9
met 3× CPU in 8/15 observations and 2× RSS growth in all 15. Absolute
peaks were 159,156 KiB Lisp and 17,652 KiB C. CPU ratios varied from
1.79× to 5.47× across these short queries. The control does no division.
Use the paired changes to assess the improvement. Suite v1 is unchanged.

The archive includes 272 additional C comparisons for division, DIV,
ROUND and TRUNC, covering signed ties at the 1,000-digit display cap
and inputs down to exponent −16,383. A generated property checks the
scaled integer quotient against exact rational arithmetic.

## Moving integer averages

The [window iterator](backend/executor/exec_cursor_window.lisp) can now
remove outgoing rows for integer AVG in the same pass as SUM and COUNT.
It follows the [C transitions](../backend/utils/adt/numeric.c) for int2
and int4 with a checked bigint accumulator. Bigint inputs use a wider
total. The result uses numeric division, including its rounding and scale.
Inputs must be columns or constants with replayable filters. Other AVG
inputs keep the ordinary frame replay path. The planner uses the same
eligibility test for moving-frame costs.

The local archive `../pg-ha-artifacts/pg-window-avg.OGOB6R` uses the
1,000-row window cost fixture with smallint and bigint copies of the
integer column. Each query orders by the integer column with
`RANGE BETWEEN 100 PRECEDING AND CURRENT ROW`. The mixed case combines
filtered AVG, SUM and COUNT. The control uses SUM and COUNT. All rows
were checked against C. These diagnostics leave the frozen suite unchanged.

Three ABBA rounds on CPU 6 swapped the eligibility predicate and
aggregator from `a7535708f30` with the revised functions on one server.
In `hffinal.log`, all 24 AVG pairs improved. Median CPU fell from
21.63–23.76 to 2.14–2.18 ms for the three integer widths and from
50.26 to 3.26 ms for mixed. Allocation fell from 17.75–17.77 to
1.56 MB and from 20.96 to 1.81 MB respectively. Median GC CPU was zero
afterward. The first implementation increased control allocation by
125 KB per query. Final control allocation stayed near 1.08 MB and
CPU went from 1.77 to 1.71 ms with three of six pairs faster.

In `hfref.log`, three fresh server pairs each ran the five queries on CPU 9
after a correctness pass. Median CPU ratios were 4.16× for int2, 4.00× for
int4, 4.02× for int8, 4.23× for mixed and 3.34× for the control. All 15
missed 3× CPU. Peak growth stayed below 0.43× C and absolute peaks were
159,864 KiB Lisp and 17,644 KiB C. These comparisons preceded the final
change to identify AVG slots once per partition.

The final mixed profile over 500 queries collected 398 samples. Frame
adjustment appeared in 13.6%, numeric division in 13.3%, copying sort
values in 11.8% and estimating spill size in 8.3%. These inclusive
figures can overlap. See `mixed.flat` and `mixed.graph` in the archive.

The window differential passed 331 cases plus cost, binary portal
resume, spill, cancellation and recovery checks. A cold build exceeded
the test server startup timeout. After compilation the same script
passed with the final code.

## Compact replay for window aggregates

The [preceding table](#wider-sequential-replay-frames) measures the
window aggregate before this change. Like PostgreSQL's
[WindowAgg](../backend/executor/nodeWindowAgg.c), the
[Lisp executor](backend/executor/exec_cursor_window.lisp) can compute
a shared result once for all rows in a frame. It now requests compact
replay for rows held until the partition or peer group is complete.
The aggregate transitions, lookahead and cleanup are unchanged.

A disposable server traced the spill decision. The explicit whole
frame used one compact spill. The default ordered frame used four,
one for each peer group. The unordered default also used the peer
path with a single group. The streaming prefix and resident controls
did not spill. A generated property forces a one-byte budget and
checks both explicit frame types in every trial.

The [paired protocol](#nested-loop-replay-and-spill-formats) used
four rounds for CPU and RSS and a separate allocation round. Each
sample ran three queries except for the resident control (nine) and
the cross join (five). Work memory was 64 kB except for 4 MB in the
resident case. The integer cases used 4,000 rows, with large int8
values and nullable smallints as holdouts. The text cases projected
the input and a partition count over 2,500 rows. Partition and peer
keys formed four groups of 1,000. The last two cases are join controls.

| Case | CPU C | CPU Lisp before / after | CPU ratio | Allocation before / after | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| window | 1.92 | 55.14 / 12.05 | 6.29× | 4.22 / 2.76 | 14.25 / 178.53 | 17.59 / 178.70 | 3.34 / 0.73 |
| int8_sum | 2.05 | 56.21 / 12.13 | 5.92× | 4.22 / 2.75 | 14.32 / 155.32 | 17.66 / 156.27 | 3.48 / 1.09 |
| smallint | 1.90 | 56.41 / 12.75 | 6.71× | 4.22 / 2.76 | 14.38 / 155.36 | 17.82 / 156.18 | 3.51 / 0.95 |
| varchar127 | 2.34 | 58.29 / 10.34 | 4.41× | 6.37 / 2.31 | 14.30 / 155.40 | 19.15 / 156.46 | 4.91 / 1.14 |
| unicode | 5.68 | 57.57 / 24.02 | 4.23× | 8.55 / 5.03 | 14.38 / 155.45 | 22.32 / 162.25 | 8.01 / 6.86 |
| partition | 2.73 | 71.51 / 26.06 | 9.56× | 6.74 / 5.24 | 14.43 / 155.27 | 17.90 / 156.37 | 3.60 / 1.17 |
| whole | 2.78 | 71.51 / 25.40 | 9.14× | 6.60 / 5.08 | 14.37 / 155.36 | 17.74 / 156.34 | 3.62 / 1.02 |
| peers | 3.13 | 72.06 / 29.49 | 9.43× | 6.80 / 5.29 | 14.25 / 155.36 | 17.93 / 156.59 | 3.80 / 1.22 |
| prefix | 2.65 | 20.51 / 21.12 | 7.95× | 4.14 / 4.15 | 14.44 / 155.45 | 17.80 / 156.20 | 3.50 / 0.74 |
| resident | 4.52 | 34.47 / 37.76 | 8.35× | 3.20 / 3.20 | 14.32 / 155.37 | 17.69 / 157.52 | 3.44 / 2.23 |
| short_first | 5.10 | 14.43 / 14.74 | 2.89× | 5.66 / 5.66 | 14.38 / 155.34 | 17.96 / 166.25 | 3.84 / 10.92 |
| nested_cross | 7.57 | 84.34 / 87.60 | 11.58× | 7.08 / 7.08 | 14.37 / 155.32 | 17.08 / 155.63 | 2.95 / 0.44 |

The eight spilling window workloads used 58–82% less median CPU and
22–64% less allocation per query. All 120 window pairs met the RSS
growth target, including the two controls. The largest growth ratio
was 0.86×. No window pair met the CPU target. The two join controls
contributed another 24 pairs. Six short-first pairs passed both
limits and two exceeded the growth target.

The resident control allocated 3.20 MB per query on both builds.
The second round took 79, 63 and 65 ms on the new build. The other
three rounds took 33–42 ms. The streaming prefix and cross join also
had higher medians with little change in allocation.
Four additional ABBA rounds of five samples per engine gave median
CPU before and after of 34.11 and 34.63 ms for the resident case,
20.11 and 19.86 ms for the prefix, and 83.20 and 83.74 ms for the
cross join. The large slowdown did not repeat. All 60 additional
pairs met the growth target.

Strict compilation, 865 unit cases, 1,177 existing checks, 127 physical
cases and 88 differential joins passed. Streaming joins, index scans,
windows, physical replay, shutdown and spill crash recovery also passed.
After review, the revised property and two related window tests passed
in a separate run. Only test and documentation changes followed the
production snapshot. The evidence directory is
`../pg-ha-artifacts/pg-window.JBRous`.

## Projecting lengths before the hash build

PostgreSQL requests a small inner target list in `create_hashjoin_plan`.
For a plain aggregate over a hash join, pg-lisp can retain the native
length of a build column in its slot. This preserves NULLs for COUNT
and avoids carrying an external payload through the join. Computed keys,
key overlap, conflicting modes and residuals keep the general path.

The external payload cases in `t/hash-join-memory.py` build 96 rows with
6,400-byte values. Compare separate builds against `aa2c0c9c25f` on CPU 11,
alternating execution order. Each row gives median paired changes.

| Probes | Budget | CPU wins | CPU | Allocation |
| --- | --- | ---: | ---: | ---: |
| 10k skew | 64 KiB | 6/6 | −56.5% | −53.9% |
| 100k skew | 64 KiB | 6/6 | −52.0% | −86.6% |
| 100k single key | 64 KiB | 3/3 | −61.9% | −98.7% |
| 10k skew | 4 MiB | 6/6 | −14.6% | +0.02% |
| 100k skew | 4 MiB | 6/6 | −17.3% | +0.27% |
| 100k single key | 4 MiB | 3/3 | −38.9% | +4.0% |

Counting calls to `spill-hash-join-inputs` during ordinary execution
showed 15 spills falling to zero at 64 KiB. Neither build spilled at
4 MiB. EXPLAIN ANALYZE uses the general instrumented executor.
At 9.6 million matches the single-key allocation median at 64 KiB fell
from 166.4 to 2.2 MB. Its 4 MiB median grew from 2.13 to 2.22 MB.

An additional diagnostic in `guard.py` moved the uniform build keys
outside the range of 10k probes. Eager `octet_length(text)` still scans
unmatched strings. At 4 MiB CPU rose 1.6% with 2/6 wins. At 64 KiB
CPU fell 24.2% with 6/6 wins.

The skewed cases already passed against C. Fresh paired runs kept the
same Lisp plans and passed 12/12 at 2× CPU and RSS growth. Maximum
absolute peaks were 165,780 KiB Lisp and 29,852 KiB C. The 15 frozen
P05.join controls passed 45/45 at 3× CPU, 35/45 at 2× CPU and 45/45
at 2× RSS growth. Their absolute peaks were 164,224 and 28,196 KiB.
The single-key comparison was Lisp only. See `compiled.py`, `pair.py`
and `audit.py` in `../pg-ha-artifacts/pg-hash-external.uby7qX`.

## Other join paths

Re-run the loop cases with
`python3 src/lisp/t/hash-join-holdout.py nested_cross nested_full lateral_index parameterized_index`.
The reference checkout was `976722fac52`. Allocation and CPU are medians
per execution, and RSS is the largest whole-server sample across three
batches at 64 KiB.

| Holdout | Allocation, MB | Peak RSS, MiB | CPU, ms |
| --- | ---: | ---: | ---: |
| Cross join with 48k projected pairs | 23.01 → 21.48 | 213.3 → 201.6 | 84 → 84 |
| Full nested loop with inequality | 6.94 → 6.47 | 132.3 → 130.0 | 22 → 24 |
| Indexed LATERAL with 800 outer rows | 411.27 → 5.95 | 921.1 → 139.6 | 1,430 → 22.9 |
| Parameterized index join with 800 probes | 30.01 → 4.52 | 300.4 → 130.1 | 28.6 → 20.0 |

With 20 executions per sample, cross-join CPU moved from 87.5 to
89.5 ms, and inequality full-join CPU moved from 24.5 to 24.0 ms.
Their allocation reductions persisted.

The correlated subquery uses the bound outer column as a runtime index
equality. Forward full-key equality ranges use the point cursor, and
point cursors retain only matching TIDs from each leaf. Heap lookup
deforms tuple bytes directly from the borrowed page. Nested loops and
LATERAL reuse their last immutable source-presence vector across pairs.
The PostgreSQL C differential also checks both predicate orientations
for a correlated indexed probe with NULL outer keys and an inner filter.

The row-producing hash join holdouts covered integer projection, an
integer join with a residual, text equality, and LEFT, RIGHT and FULL
joins. In separate 20-execution samples, the narrow cases stayed within
1 MiB peak RSS and 1 ms CPU per execution of the baseline. The
external-text LEFT JOIN allocated 22.63 MB per execution versus 23.75 MB
and peaked at 553 MiB versus 572 MiB. Its median CPU was 44.0 ms versus
42.5 ms. The original million-row count still met the stretch thresholds
at 0.290 s and 111 MiB in five warmed samples.

In the same-SQL comparison with 10,000 probe rows and 256 build
rows, all three plans returned 256 rows. At 64 KiB, the hash join
processed 256 candidates in 7 ms and allocated 2.0 MB, with 37 kB
of temp and 106 MB peak RSS. The parameterized loop used 256
index probes in 9 ms and allocated 9.3 MB, with no temp and
113 MB peak RSS. The plain loop rejected 2,559,744 pairs in 6.98 s
and allocated 823.7 MB, with 739 kB of temp and 928 MB peak RSS.
At 4 MiB the three times were 4 ms, 10 ms and 6.87 s.

With 10,000 skewed probe rows and 96 build rows carrying external
6,400-byte text, ANALYZE reported a 46-byte mean physical build
tuple. Both budgets returned 14,069 matches and the expected
maximum payload length. At 4 MiB, the hash join used one build
block, took 18 ms and allocated 11.1 MB, with 117 MB peak RSS.
At 64 KiB it used eight batches and 51 build blocks, took 102 ms
and allocated 32.8 MB, with 139 MB peak RSS and 859 kB temp.
With the same 96 external build rows and 100,000 probes, skewed
keys returned 140,325 matches at both budgets. At 64 KiB they used
75 build blocks, 3.46 MB peak temp and 142 MB of allocation in
0.63 s. A single key returned 9.6 million matches at both budgets.
At 64 KiB it stayed in one spill batch with 48 build blocks,
51,810 peak build bytes, 7.62 MB peak temp and 3.29 GB allocated
in 17.50 s. At 4 MiB the same output allocated 1.41 GB in 4.25 s
without spill.

The planner chooses the build side using estimated retained bytes.
ANALYZE records the mean physical width of visible tuples during its
existing scan. The planner adds entry and row-container overhead and
uses TOAST heap pages as a proxy for external payloads. Older statistics
fall back to heap pages and estimated rows. The estimate guides
orientation. The iterator still charges each decoded row against
work_mem.

When the estimated build exceeds work_mem, EXPLAIN charges startup
for scanning and partitioning both inputs. Total cost also includes
reading the spilled data. The cost uses estimated input bytes as a
page proxy and models one write and read pass, following the initial
hash join cost model in PostgreSQL C. For an unordered
constant LIMIT over a bare integer inner equality, the planner can
choose a lazy nested loop when ANALYZE statistics predict that the
requested matches cost less than hash spill startup. ORDER BY,
post-join filtering and whole-input operators leave the existing
selection rule in place.

On a 10,000-by-10,000 uniform integer join with LIMIT 1 and 64 KiB,
the median five-execution sample allocated 0.29 MB and took 2.6 ms.
Forcing the same query onto a hash join allocated 45.1 MB and took
291 ms. The hash plan peaked at 1.57 MB of temp and 150 MB RSS.
The nested loop used no temp and 104 MB peak RSS. Each sampled
execution verified that the returned keys matched.

The iterator restores SQL column order and source presence before
evaluating residual ON conditions and emitting rows. Wire cases cover
all four join types with the left input built, including a spilled
FULL join. EXPLAIN JSON identifies the build side.

The width regression leaves dead pages in a narrow table, restarts
after ANALYZE, and verifies that the planner builds the narrow input
with both inline and external wide payloads on the probe side. Eight
INNER, LEFT, RIGHT and FULL cases matched PostgreSQL C. On ten joins
of 100 rows with 1,500-byte text against 400 integer rows at 128 KiB,
the row-count choice allocated 37.7 MB, took 65 ms and used 186,080
temporary bytes. Selecting by width allocated 8.4 MB, took 15 ms and
used no temporary space. Peak RSS fell from 144 MB to 112 MB.

For ten 200-by-1,201-row INNER joins at 64 KiB, the smaller build
allocated 4.4 MB and took 29 ms. Changing only the estimates to force
the larger build allocated 16.3 MB and took 107 ms. Peak temporary
space was zero and 119,010 bytes respectively.
