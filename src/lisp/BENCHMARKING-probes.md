# Point reads and repeated index probes

[Benchmarking guide](BENCHMARKING.md) · [Performance TODO](TODO-performance.md)

## P08 prepared scan checks after reader registration

At `a7f64d7ab6b`, a prepared point lookup could reuse its binding check
but still acquired the catalog writer mutex after registering readers.
Following [CheckCachedPlan](../backend/utils/cache/plancache.c#L961),
register the files on every admission and recheck validity afterwards.
Save a token only after a locked check of the table, columns, TOAST,
index and physical identities. Reuse that result only while the same
token and generation survive registration. Writers revoke the token
before editing, including edits that abort without advancing generation.

Toggle the post-registration check on the final build in ABBA order
three times per type and outcome. Each sample verified 3,000 lookups
per client at depth 32 with 50,000 keys. CPU fell 6.55% in the median
paired comparison for one client (39/60 wins) and 5.48% for four
clients on four cores (48/60 wins). Shared peak / growth reached
196,092 / 35,444 and 197,628 / 36,652 KiB respectively.

Compare separate builds against C in both startup orders, with four
clients, five samples per order after warmup, hits and misses on int4,
int8, UUID, text and varchar(127). The one-core and four-core campaigns
partly overlapped on disjoint CPUs. CPU changes are paired medians.

| Server cores | CPU wins | CPU | Elapsed | Allocation | Median CPU / C | Pairs ≤3× | Pairs ≤2× |
|---|---:|---:|---:|---:|---:|---:|---:|
| 4 | 77/100 | −10.66% | −5.70% | −0.01% | 2.508 → 2.249 | 83 → 94 | 5 → 17 |
| 1 | 69/100 | −2.71% | −2.54% | +0.01% | 1.736 → 1.667 | 100 → 100 | 97 → 97 |

Four-core medians within 3× rose from eight to ten. Five individual
int4 pairs and one UUID hit still missed. One-core UUID hit CPU rose
2.28%. All 200 RSS growth pairs met 2× on both builds. Maximum peak /
growth in KiB was 197,500 / 37,188 before, 197,420 / 37,140 after
and 48,876 / 34,368 for C.

All 12 four-client mixed controls passed 3× CPU and 2× growth on both
builds. CPU rose 1.00% (5/12 wins), elapsed fell 2.55%, allocation
fell 1.50% and CPU pairs at 2× fell from four to two. Peak / growth
reached 161,192 / 504, 161,028 / 508 and 71,496 / 19,052 KiB for
parent, candidate and C respectively.

Run `python3 validate.py` and `python3 summary.py r` in
`../pg-ha-artifacts/pg-bind-path.jRkhrW`. The first exploratory run
stopped on token revocation. An intermediate build broke lexical
reader overrides in two unit tests and one legacy test. Its separate
results (`python3 summary.py ''`) are excluded. The final macro version
passed 2,647 unit tests, 1,178 legacy checks, strict compilation,
portal snapshots, TRUNCATE portals, concurrent index DDL, physical
replay and shutdown. An additional prepared statement returned correct
results for 1,680 reads per engine across five cycles of DROP INDEX,
UPDATE, CREATE INDEX, TRUNCATE and reload of table data by another
session. These supplemental comparisons leave Suite v1 unchanged.

### Frozen P08 jobs after descriptor reuse

Compare `a7f64d7ab6b` and `7796f48c4b5` on all 22 P08 jobs. This
supplemental run used four concurrent shards on CPUs 6, 10, 12 and 16.
Run both builds on the same core per job, alternate which goes first
and start C afresh for each. Verify the v1 manifest and all Python
file hashes. Leave the serial Suite v1 scoreboard unchanged.

Both builds passed all 123 pairs at 3× CPU and 2× RSS growth. CPU
medians within 2× rose from 36 to 39 of 41, complete phases from
32 to 38, and pairs from 105 to 116. Only UUID pipeline hits and
misses remained above 2× at 2.463× and 2.349× median. Peak / growth
in KiB was 208,540 / 48,552 → 208,852 / 48,900 for Lisp and
50,660 / 36,072 → 50,868 / 36,220 for C.

The change in pass counts overstates the Lisp improvement. Pairing
by job, outcome and sample, Lisp CPU rose 2.16% in the median and
C CPU rose 3.18%. All 30 pipelined comparisons together improved
from 13 to 23 pairs within 2× while Lisp CPU fell only 0.63% and C
CPU rose 11.28%. The 30 simple-query samples showed 4.86% higher
Lisp CPU. A separate control alternated the two Lisp builds in ABBA
order three times per type and outcome on five disjoint cores. The
increase did not reproduce. Lisp CPU fell 2.61% with 42/60 wins,
elapsed fell 0.74% and median allocation was unchanged. Varchar
won 6/12 with CPU up 0.85%. Peak / growth was 196,796 / 37,328
before and 197,376 / 37,272 KiB after.

Run `python3 -B check.py` and `python3 -B serial-report.py` in
`../pg-ha-artifacts/pg-bind-check.1PZPP0`. Both builds passed their
own portal snapshot checks. The archived portal test expected a
streaming fallback on multiple physical versions, superseded by
`4889f555ac9`. It failed on both builds before the measurements.

## P08 transaction cleanup without an assigned XID

At `ec8f37089ac` use the [four-client placement](#p08-scheduling-across-identical-servers)
on CPUs 5, 7, 10 and 12. Alternate sampling each backend's Linux
wait channel with uninstrumented batches. Stop sampling at the first
client completion to exclude idle backends waiting for the slowest
client. Across two Lisp instances, 59,687 of 191,192 samples landed in
poll and 5,607 in a futex wait. C spent 39,820 of 65,732 in epoll.
Sampling added 2.10% Lisp and 4.51% C CPU on median. Without sampling,
the four backends made 768 voluntary switches per Lisp batch versus 376
for C, which matches four clients sending 94 batches each.

Long waits are more likely to appear in samples. In a separate Lisp
run, count voluntary switches around each dispatch using thread
resource counters. Of 37,237 switches, Bind accounted for 9,390,
Execute 2,396 and Sync 6,596. This cost 9.91% CPU. A more intrusive
run (+44.81%) found 4,955 switches inside transaction reset and
eight inside ReadyForQuery across 600,000 reads. The nested counts
overlap. They identify where to experiment, without attributing
every switch to a particular lock.

[PostgreSQL](../backend/replication/logical/logicalctl.c#L290)
applies pending logical decoding updates at transaction end.
[Backend cleanup](backend/access/transam/xact-lifecycle.lisp#L159)
now skips the XID mutex only on the owning thread when it has no
real or retained XID, no pending change and a valid cache matching
the current reporting generation, bit and storage identity. The
reader never writes on a match. Both policy publication and CLOG
rebinding publish initialized immutable objects. A mismatch still
requires the original locked transition.

Alternate the original and trial resets six times per outcome and
type in one server per type. The prototype won 46/60 CPU pairs.
On the compiled candidate, alternate the locked helper and the
owner-checked helper. CPU fell 4.38% (37/60 wins), elapsed fell
1.47%, voluntary switches fell 16.55% and allocation was flat.
Bigint CPU rose 0.18%. The first UUID server compiled during startup
and reached 330,644 KiB ready and 361,296 KiB peak. Keep all samples.
Across the five servers maximum growth was 35,808 KiB. Fresh builds
below used separate warm caches and the usual reference comparisons.

Compare fresh servers against C in both startup orders. Keep the
50,000 rows, 3,000 probes per client, all five key types, depth 32,
both outcomes and five samples after warmup. Check each response and
the prepared index plan. On four cores all ten candidate CPU medians
met 3×, up from nine. Bigint misses improved from 3.024× to 2.460×.
UUID misses rose 6.07% in paired CPU, reaching 2.808×. All three
remaining 3× misses were UUID samples. Median allocation per read
was 1,856 → 1,855 bytes and GC CPU was 1.22 → 1.14 ms per batch.

| Placement | CPU wins | Median CPU | Elapsed | CPU pairs ≤3× | CPU pairs ≤2× |
|---|---:|---:|---:|---:|---:|
| Four cores | 62/100 | −4.95% | −3.98% | 84 → 97 | 9 → 11 |
| One core | 58/100 | −0.47% | +1.22% | 100 → 100 | 87 → 86 |

Both builds passed all 200 read comparisons at 2× RSS growth. On
four cores the maximum absolute peak / growth in KiB was 197,652 /
37,064 for the parent, 197,528 / 37,168 for the candidate and
48,944 / 34,368 for C. On one core these were 197,660 / 37,232,
197,592 / 37,180 and 48,704 / 34,456, using backend maxima for C.

On 12 fresh P01 mixed runs, the candidate won four. Paired CPU rose
2.33%, elapsed rose 4.14% and allocation rose 0.21%. Median CPU
went from 2.082× to 2.089× C. Both builds passed 12/12 at 3× CPU
and 2× growth. CPU passes at 2× fell from three to two. Maximum
peak / growth in KiB was 161,140 / 504, 161,112 / 504 and 19,792 /
5,216 for parent, candidate and C respectively.

Strict compilation, 2,647 unit tests, 1,178 legacy checks, portal
snapshots, physical replay and shutdown passed. In a separate
process four owner threads completed two million cleanup calls while
a publisher toggled the logical status 50,000 times including 50
storage rebases. All 62,500 intermediate cache checks under the XID
lock and the final checks matched the published state.

In `../pg-ha-artifacts/pg-read-waits.kHAmtQ` run `python3 report.py
waits.jsonl cs.jsonl probe.jsonl`, `python3 paired.py reset.jsonl
compiled.jsonl`, `python3 controls.py guardadapt.jsonl reverse4.jsonl`,
`python3 controls.py finalshared.jsonl reverse1.jsonl`, `python3
mixedreport.py` and `python3 audit.py`. These supplemental comparisons
leave Suite v1 unchanged.

## P08 scheduling across identical servers

After the [four-client threshold losses](BENCHMARKING-cache.md#second-chance-for-published-pages),
compare two instances A and B of `8b2318aa174` against the same C
observations. Keep the 50,000-row fixtures, all five key types, hits
and misses, depth 32, four clients checking 3,000 reads each and five
samples after warmup. Reverse startup and type order in the second
block. Verify prepared index use after timing.

The earlier comparison used server CPUs 5, 7, 10 and 12 with clients
on 14, 16, 18 and 4. CPUs 4 and 5 share a physical core here. Alternate
the fourth client between CPU 4 and CPU 2 in the same sessions.
Separately, repeat the first block with the original client placement,
alternating the shared four-core server mask with one fixed core per
query backend. Apply each change to both engines before timing.

| Placement | CPU pairs ≤3× A / B | CPU pairs ≤2× A / B | Median absolute A/B difference |
|---|---:|---:|---:|
| Original | 76 / 73 of 100 | 2 / 3 | 11.42% |
| Separate client core | 77 / 69 of 100 | 2 / 2 | 11.88% |
| Shared mask, separate run | 48 / 47 of 50 | 2 / 1 | 6.13% |
| Fixed backend cores | 50 / 48 of 50 | 1 / 1 | 6.71% |

Divide absolute differences by the slower server's CPU. In the
original placement B lost all 20 int4 pairs to A. The faster instance
used fewer backend scheduler time slices in 82/100 pairs, allocated
less in 48 and spent less CPU in GC in 41. Median allocation was
1,849 / 1,854 bytes per read and GC took 1.16 / 1.17 ms per batch.
Socket waits can affect time-slice counts. The counts alone cannot
identify a specific lock.

Moving the client won 87/200 Lisp comparisons (+0.97% median CPU,
+0.63% elapsed) and 45/100 C comparisons (+0.74% CPU). Fixed backend
cores won 57/100 Lisp comparisons (−1.00% CPU, +0.22% elapsed) and
28/50 C comparisons (−0.43% CPU). Keep the original placement. Within
each experiment both placements share process peaks. Every RSS growth
pair met 2×. Maximum peak / growth in KiB was 198,116 / 37,532 for
Lisp and 48,836 / 34,324 for C in the client comparison, 198,160 /
37,544 and 48,584 / 34,180 in the backend comparison.

In `../pg-ha-artifacts/pg-read-scheduling.cp6cFC` run
`python3 report.py first.jsonl second.jsonl`, `python3 report.py pin.jsonl`
and `python3 verify.py`. The two Lisp instances share a C denominator.
Keep both experiments separate from Suite v1.

## P08 shared directory sizing

On `064c5b225ef`, a fresh 50,000-row prepared varchar(127) fixture
had only 1,791 clean pages after warming hits. Yet 2,252 of 6,813
page probes hit a slot occupied by another tag. All 2,252 found
the requested page under the storage lock. Misses had 926 such
collisions in 3,754 probes. Relation IDs affect which runs of heap
and index blocks overlap in the low bits of the tag.

[PostgreSQL](../backend/storage/buffer/buf_table.c) resolves full
buffer tags through a shared hash table. Lisp already has the full
table under lock. Size its optional direct lookup directory from
the resident slot count, rounded up to a power of two. At 14,336
pages this changes pointer storage from 16 to 128 KiB on demand.
The page budget stays at 112 MiB. A reader masks against the
directory it captured and rechecks its identity and the WAL token.
Collisions still take the locked path so published pages stay
immutable through eviction. More published pages can mean fewer
recyclable vectors under eviction pressure. Repeating the fresh
probe found zero collisions on both hits and misses.

Run the four-client comparison in both server startup orders.
Reverse the order of the key types and keep probe order fixed
within each fixture. Each client checks 3,000 prepared reads
at depth 32 per sample. Keep five samples after warmup per outcome
and order. Verify constraints and prepared index access separately.
These are supplemental measurements outside Suite v1.

| Key | CPU wins / 20 | Paired hit / miss CPU change | Median hit / miss CPU vs C after |
|---|---:|---:|---:|
| varchar(127) | 20 | −15.72% / −8.69% | 2.038 / 2.161 |
| UUID | 17 | −6.56% / −7.10% | 2.785 / 2.754 |
| text | 10 | +3.44% / +3.03% | 2.360 / 2.475 |
| int4 | 4 | +8.63% / +2.14% | 2.526 / 2.367 |
| int8 | 4 | +9.51% / +7.63% | 2.697 / 2.828 |

Across 100 pairs, 3× CPU passes rose from 87 to 95 and 2× from
10 to 13. All ten candidate medians met 3×. Median paired CPU
fell 1.64% and elapsed time fell 2.50%. Allocation changed by
−0.01%. The median of all CPU ratios to C rose from 2.384 to
2.469. All 100 candidate growth pairs met 2×. Maximum absolute
peak RSS was 48,684 / 198,020 / 197,900 KiB for C / parent / new,
with maximum growth of 34,360 / 37,308 / 37,176 KiB. For C use
the maximum per backend, measuring growth from each backend's
own ready reading.

To isolate directory width, alternate both sizes on one candidate
server per type for six pairs. Clear the clean cache under lock with
clients idle before each arm, then warm each outcome twice. Varchar
won 9/12 with CPU down 10.85% on hits and 6.10% on misses. The
other types split 23/48. Int4 split 6/12. Int8 hits improved 5.68%
but misses still cost 6.00% more. Text hits cost 5.67% more.
The UUID gain in separate builds largely disappeared. Across all
60 pairs CPU fell 1.62% and elapsed changed by +0.04%. Retain the
varchar improvement and track the two control losses separately.

The separate million-row varchar setup failed on the parent while
writing WAL segment E0 with ENOSPC. It supplied no read measurements
or evidence about eviction pressure at that scale.

Strict compilation, portal snapshots, 2,638 unit tests and 1,178
legacy checks passed. The [directory test](t/rove/wal-dirty-page-tests.lisp)
checks rounding, distinct blocks, real collisions and removal.
Drivers, logs and samples are in
`../pg-ha-artifacts/pg-point-scopes.qLjHUt`.

## P05 equality probe experiments

At `7be05c7fb6a`, profile the existing parameterized and LATERAL
index joins with 64 kB work memory. Both use a nested loop with
800 outer rows and 546 matches. Over 6,000 executions per case,
leaf lower bounds and plain branch searches together accounted for
6.2% and 6.9% of CPU samples respectively. The executor already
[reuses the leased root and predicts interior leaf positions](backend/access/btree/btequal.lisp#L184).

On CPU 9 alternate the original and trial functions in ten ABBA
blocks per case and batch size. Each trial starts a fresh server.
Check every result. Changes below are median paired ratios across
the two joins and both batches of seven and 60 queries.

| Trial | CPU wins | CPU change | Allocation change |
|---|---:|---:|---:|
| Reject keys strictly beyond a proven end leaf | 63/80 | −3.93% | 0.00% |
| Register a borrowed cursor only if the first pull leaves work | 49/80 | −1.33% | −12.25% |

Like [ExecNestLoop](../backend/executor/nodeNestloop.c#L142), the second
trial pulls the first result after a rescan. If that pull exhausts
the cursor, pg-lisp can skip registering it for detachment. This saved
allocation in 80/80 pairs, but LATERAL CPU rose 0.86% at seven queries.
Repeat the six [irregular-key controls](BENCHMARKING-joins.md#reusing-the-inner-row-across-index-probes)
with four ABBA blocks and 24 queries per sample. All six used
index scans. Allocation fell 4.99% with 47/48 wins, while CPU rose
0.70% with 18/48 wins. Clustered varchar rose 2.98%.

Discarded both trials. The end check applies only at the extremes
of a two-level tree and the cursor change failed to generalize.
Archive `../pg-ha-artifacts/pg-join-probes.fRu5mB` holds the profiles,
original fixture source, trial functions and raw timings. These
same-server comparisons have no C denominator. Suite v1 is unchanged.

## Scattered index and heap probes under a read lease

PostgreSQL [rescans the inner plan](../backend/executor/nodeNestloop.c#L142)
and separates [tree descent](../backend/access/nbtree/nbtsearch.c) from
[heap fetching](../backend/access/heap/heapam_indexscan.c). Reuse the
existing multilevel pin directory when shallow probes switch leaves
before the predictor settles. After two consecutive heap block changes,
one reader can claim another 32 slots under the same lease and shared
borrow limit. Each hit takes an independent consumer borrow. Every TID
still undergoes visibility checks. Clustered probes retain the private
image path. Unconditional shallow pinning won only 36/80 CPU comparisons
and a singleton cursor shortcut saved just 1.04% across six probe cases.
Discarded both.

Compared with `b3d614b9619` on the existing 72 supplemental joins.
Within each fixture server, swapped both functions in four old/new/new/old
blocks of 24 checked queries per sample. Counted acquisitions separately
on one execution per case. The 29 cases with heap hits cut acquisitions
from 11,523 to 5,820 and won 143/232 CPU pairs (median −3.36%, wall
−2.85%, allocation +0.98%). The other 43 won 173/344 (−0.09% CPU).

| Case | Acquisitions before → after | CPU wins | Paired CPU change |
|---|---:|---:|---:|
| jbase/bigint_scatter | 1,435 → 55 | 8/8 | −22.79% |
| jbase/varchar_scatter | 1,217 → 1,033 | 8/8 | −9.03% |
| twarm/varchar_unique | 891 → 60 | 7/8 | −8.93% |
| twarm/varchar_start | 173 → 59 | 3/8 | +12.30% |
| twarm/varchar_middle | 173 → 59 | 3/8 | +5.73% |
| wide/varchar_variable | 323 → 250 | 2/8 | +5.76% |

Fresh builds ran three samples in each engine order with identical SQL
and unchanged plans. Four shards overlapped other checks on separate
cores. CPU medians stayed 72/72 at 3× and rose from 31 to 40 at 2×.
Pairs fell from 424 to 419/432 at 3× and rose from 194 to 217 at 2×.
Median paired CPU changed −2.45%, wall −2.78% and separately measured
allocation +0.02%. Bigint scatter went from 2.242× to 1.573× C.
Varchar middle and variable also cost more CPU in fresh builds (+15.04%
and +3.18%). Varchar start reversed direction (−11.79%).

Cases with pin hits fell from 174 to 168/174 at 3×. Three misses were
twarm/varchar_wide in C-first order (3.12–5.28×). Lisp used 1.34–2.27 ms
there and 0.93–0.98 ms in reverse order. Same-server CPU fell 9.09%
with 5/8 wins. The remaining misses were varchar_unique, uuid_shuffle
and wide/varchar_alpha. Controls went from 250 to 251/258. Keep these
varchar cases in follow-up comparisons. All 432 growth pairs met 2×
in both builds. Maximum timed peak and growth in KiB changed from
29,608/15,348 to 29,404/15,028 for C and from 175,884/15,864 to
175,356/15,736 for Lisp.

The frozen P05 join subset passed 15/15 CPU medians and 45/45 pairs
at 3×, 11/15 and 31/45 at 2×. Parameterized and lateral index joins
measured 2.372× and 1.573×. All growth pairs passed 2×. Maximum peak
and growth were 28,144/13,488 KiB for C and 164,568/4,996 for Lisp.
Suite v1 qualification remains unchanged.

Strict build, 2,634 unit and 1,178 legacy checks, join differential,
index scan and portal lifecycle passed. Parking passed after resolving
the workspace symlink and extending the external control client timeout
from 30 to 180 seconds for reload. Six cases at borrow limits 0, 1, 2,
8, 64 and 512 left no borrowed pages. Cancellation during fourth heap
pin admission also released all pins and a fresh reader queried and
dropped the index. Archive `../pg-ha-artifacts/pg-join-direct.nWeOod`
includes the trial functions, drivers, timings and test logs.

## P08 four-client consistency after index builds

Compare `d8646b9cd17` with `83ea6ad5f52`, 42 commits later, using
the [four-client reference](#p08-four-client-reference). Both revisions
already cache terminal transaction status. Each observation checks
12,000 prepared responses at depth 32. Use five batches per outcome
and type in each of two opposite startup and type orders. For each
type in a block, both builds share one fresh C reference server.

| Key | Hit CPU / C prior → current | Miss CPU / C prior → current | Paired CPU | Pairs ≤3× |
|---|---:|---:|---:|---:|
| UUID | 2.343 → 2.243 | 2.474 → 2.518 | −2.15% | 19 → 20 |
| int8 | 2.595 → 2.643 | 2.704 → 2.593 | +0.58% | 18 → 17 |
| text | 2.617 → 2.456 | 2.737 → 2.386 | −10.61% | 19 → 20 |
| int4 | 2.348 → 2.283 | 2.650 → 2.468 | −6.86% | 20 → 20 |
| varchar(127) | 2.666 → 2.451 | 2.427 → 2.321 | −9.03% | 20 → 20 |

Both builds passed all ten four-core CPU medians at 3×. The current
build won 73/100 comparisons with median paired CPU down 4.69%, elapsed
down 2.20% and allocation up 0.01%. CPU pairs at 3× rose from 96 to
97, with zero and two at 2×. The [earlier run](#p08-terminal-transaction-status-reuse)
recorded 99/100 for the prior revision. This comparison spans multiple
changes and cannot identify the effect of an individual commit.

The three current misses were int8 in the second block. Both revisions
missed the same hit and one of the same absent-key batches. The extra
miss took 3.057× C with zero measured GC. Between blocks, current
median miss CPU rose from 175.53 to 189.56 ms while prior CPU fell
from 185.71 to 180.03 ms and C fell from 70.76 to 62.17 ms.

On one server core the original control passed 50/50 pairs at 3×
on each build. CPU pairs at 2× rose from 39 to 44. Current int8 lost
10/10 paired CPU comparisons (+8.91%), so repeat the full control
once with reversed startup and type order. That follow-up passed
50/50 at 3× on both builds and 47 → 50 at 2×. Int8 lost 7/10 (+1.15%).
Across both controls int8 used 2.51% more CPU, int4 used 2.25% less
and overall CPU fell 0.59%. Four-core P01 mixed held 12/12 CPU pairs
at 3× and three at 2×. Median CPU / C was 2.100 → 2.051 with paired
CPU down 1.34% and allocation down 10.59%.

All RSS growth pairs met 2×. Maximum absolute peak and growth above
ready are independent maxima in KiB, using the largest C backend.

| Run | Peak prior / current / C | Growth prior / current / C |
|---|---:|---:|
| Four cores | 197,548 / 197,644 / 48,736 | 36,896 / 37,144 / 34,172 |
| One core | 196,784 / 197,524 / 49,068 | 36,896 / 37,088 / 34,560 |
| One core reversed | 197,040 / 196,876 / 49,068 | 36,704 / 36,848 / 34,564 |
| Mixed | 161,088 / 161,160 / 19,712 | 508 / 508 / 5,140 |

Separate counters across 288,000 prepared reads recorded 49,153
brief mutex waits. The write mutex accounted for 27,763, XID wraparound
20,967, WAL 391, relation locks 18 and CLOG 14. In another run,
sample every hundredth wait starting with the first, up to 16 per
mutex, type and outcome for text, int8 and UUID. Of 96 write mutex
samples, 58 came from transaction startup and 38 from prepared scan
revalidation. All 96 wraparound samples came from statement snapshots.
These counts measure frequency. The [startup-only probe](#reader-contention-after-dependency-reuse)
and [wrap gate probe](#p08-session-branch-reuse) previously saved little
CPU. Keep catalog invalidation, post-registration validation and
snapshot safety intact. Archive `../pg-ha-artifacts/pg-reader-repeat.D0Aurl`
contains the drivers, raw rows, traces and independent audits. This
supplemental comparison leaves Suite v1 unchanged.

## P08 terminal transaction status reuse

On `89f71fd9cc0`, four clients doing 48,000 prepared hits per type
entered the CLOG mutex wait helper 3,226 times for text, 3,780 for
int8 and 3,656 for UUID. Misses recorded zero. After the TOAST
change at `691724b84e6`, text hits still recorded 3,785 waits.
These counts measure contention frequency.
The [C lookup](../backend/access/transam/transam.c)
remembers the last terminal transaction status across calls.

[Prepared probes](backend/executor/exec_cursor_probe.lisp) can reuse the
[bounded visibility cache](backend/access/transam/clog.lisp) after
finding a TID under a current shared B-tree lease. The branch token
must still be valid and the CLOG stream must match. Only committed
and aborted statuses persist, keyed by full XID. Each tuple still
goes through the current snapshot's visibility checks. When replacing
a pair, clear the key, store the status and publish the key last so
cancellation cannot leave a mismatched pair for the next statement.
The optimized x86-64 disassembly retained this order.

With 5,000 rows, compare 128 prepared reads per step against C.
The warmed batch used the cache 128 times with zero raw lookups.
Results also matched during an uncommitted update, after rollback,
across a concurrent commit under repeatable read, after snapshot
release, after deletion and after reinsertion. A generated test
checks in-progress status, snapshot exclusion, stream replacement,
token revocation and lease release.

Compare the final build with `691724b84e6` using the
[four-client reference](#p08-four-client-reference), both startup
orders and reversed type order. Each sample verifies 12,000 prepared
responses at depth 32. Each outcome has ten comparisons per type.

| Key | Hit CPU / C before → after | Miss CPU / C before → after | Paired CPU, both | Pairs ≤3× |
|---|---:|---:|---:|---:|
| UUID | 3.176 → 2.566 | 2.573 → 2.671 | −7.90% | 11 → 20 |
| int8 | 2.805 → 2.334 | 2.508 → 2.555 | −5.53% | 19 → 20 |
| text | 3.013 → 2.508 | 2.606 → 2.648 | −10.85% | 14 → 20 |
| int4 | 3.201 → 2.369 | 2.912 → 2.651 | −16.71% | 9 → 20 |
| varchar(127) | 2.993 → 2.511 | 2.426 → 2.645 | −3.97% | 15 → 19 |

CPU medians within 3× rose from 7 to 10 of 10. Hits won 50/50
comparisons (−18.89% CPU, −13.13% elapsed), misses 24/50 (+0.45%
CPU, −0.54% elapsed). Overall CPU fell 9.32%, elapsed 7.54% and
allocation 0.02%. CPU pairs within 3× rose from 68 to 99 of 100.
The remaining varchar hit measured 3.030× versus 3.063× before.
Pairs within 2× fell from one to zero. Both builds passed 100/100
growth comparisons at 2×. Maximum absolute RSS in KiB was
196,792 / 197,212 / 48,636 for parent / candidate / C. Maximum
growth was 36,836 / 36,828 / 34,248 KiB in the same order.

To isolate the effect of reuse, alternate the normal cache helper
with a function returning NIL on the same server in ABBA order.
Across six comparisons per type and outcome, hits won 30/30
(−18.94% CPU, −13.34% elapsed) and misses won 15/30 (+0.26% CPU).
Overall CPU fell 8.29%, elapsed 6.60% and allocation 0.09%.
Maximum RSS was 198,440 / 198,204 KiB with reuse off / on and
growth was 37,924 / 37,688 KiB. Repeating the mutex diagnostic
recorded one CLOG wait on text hits, five on int8 and nine on UUID.
All three miss batches still recorded zero.

With four clients sharing one server core, CPU changed −0.56%,
elapsed −0.19% and allocation −0.01%. Both passed 50/50 CPU
comparisons at 3× and 50/50 growth comparisons at 2×. CPU pairs at
2× fell from 46 to 45. Int4 slowed 7.40% while varchar saved 4.14%.
Maximum RSS was 197,520 / 197,752 / 48,820 KiB and growth was
37,084 / 37,376 / 34,368 KiB.

For four-core P01 mixed transactions, CPU changed −4.36%, elapsed
−4.64% and allocation −0.01%. Median CPU / C moved from 2.123 to
2.019, with 12/12 pairs within 3× on both builds and two versus six
within 2×. All growth pairs passed at 2×. Maximum RSS was
161,016 / 161,012 / 19,516 KiB and growth was 504 / 500 / 5,032 KiB,
using the largest C backend. Treat these controls as variable. Before
the cancellation fix, mixed CPU rose 6.22% and one-core varchar rose
16.96%, while one-core int4 fell 7.05%. That earlier build won 49/50
four-core hits and passed 87/100 CPU pairs at 3× overall.

## P08 TOAST index extent checks

On `89f71fd9cc0`, four clients running 48,000 prepared reads recorded
9,528 calls to the brief WAL mutex wait helper for text hits and 9,990
for misses. Int8 and UUID recorded at most three each. This counts
observed contention, not time blocked. The [width comparison](#p08-declared-width-and-toast)
identified the TOAST index size check. A read-only experiment that
kept the file size lookup but avoided nesting it under WAL exclusion
saved just 2.23% CPU for text. Reusing the size in a clean interval
saved 10.28% (11/12 wins).

The [plan check](backend/executor/exec_plan_select.lisp) remembers
only that one TOAST index had at least two blocks. Unlike a general
size cache, this cannot supply a block count or page contents.
[smgrnblocks_cached](../backend/storage/smgr/smgr.c) documents the need
for shared invalidation. Here, staging WAL pages revokes the clean
token and SMGR changes its generation before resetting or forgetting
a fork. Recheck storage identity and exclude private batches,
replacements, deferred storage and recovery. Keep reader registration,
catalog validation, ordered leases and actual TOAST fetches unchanged.
A 12,000-character payload test saw three file-size checks in 150
initial probes, zero in the next 150 and 150 each after TRUNCATE and
reinsertion. All rows and completions matched C. On the candidate
the four-client text probe recorded three WAL waits on hits and two
on misses over the same 48,000 reads per outcome.

Use the [four-client reference](#p08-four-client-reference) with both
startup orders and reverse the key order for the second run. Each
sample checks 12,000 responses at depth 32. The two builds used
independent compiler caches. CPU includes GC.

| Key | CPU wins | Paired CPU | Median CPU / C before → after | CPU pairs ≤3× |
|---|---:|---:|---:|---:|
| UUID | 8/20 | +1.88% | 2.768 → 2.908 | 12 → 13 |
| int8 | 13/20 | −4.83% | 2.575 → 2.475 | 16 → 18 |
| text | 19/20 | −16.63% | 3.212 → 2.557 | 7 → 19 |
| int4 | 3/20 | +9.74% | 2.746 → 3.005 | 19 → 10 |
| varchar(127) | 12/20 | −10.04% | 2.940 → 2.783 | 11 → 16 |
| All | 55/100 | −3.21% | 2.770 → 2.740 | 65 → 76 |

CPU medians within 3× rose from seven to eight of ten. Text hits
and misses reached 2.644× and 2.432×. UUID and int4 hits still
missed at 3.051× and 3.199×. CPU pairs at 2× rose from one to four.
All 100 RSS growth pairs met 2× on both builds. Peak/growth in KiB
was 197,128/36,908 → 197,340/37,088 for Lisp and 48,688/34,324 for C.

Within one candidate server per type, alternate the original extent
check and the cached one in ABBA order three times per outcome.
Text won 11/12 pairs (−8.89% CPU, −1.55% allocation). The independent
varchar(1024) control used the same varchar parameter type and key
lengths as varchar(127), with TOAST storage. It won 9/12 (−6.11%
CPU, −1.43% allocation). Int4 again won only 3/12 (+1.81% CPU).
It never invokes the TOAST check. Keep its separate-build loss visible
when comparing new revisions.

With four clients on CPU 2 and both servers on CPU 0, all 50 CPU
pairs met 3× and all 50 RSS growth pairs met 2× on both builds.
Text used 6.86% less CPU. Int8 used 11.94% more. Overall CPU fell
2.46% and 2× passes fell from 44 to 43. Peak/growth in KiB was
197,152/36,644 → 196,832/36,704 for Lisp and 48,876/34,372 for C.
On four cores, mixed transaction CPU rose 3.19% (2.064× → 2.172× C),
with elapsed up 0.44% and allocation up 0.52%. Both builds passed
12/12 at 3× CPU and 2× RSS growth. Peak/growth was 161,100/508 →
161,032/440 KiB for Lisp and 19,684/5,160 KiB for C. See local
archive `pg-reader-cost.Dz0bCh`. Suite v1 is unchanged.

## P08 declared width and TOAST

At `4dc64a5c957`, identical 127-byte ASCII keys cost more to look up in
`text` than in `varchar(127)` on pg-lisp. Changing only the varchar column
declaration to `varchar(1024)` also gives that table TOAST storage. The
prepared parameter stays varchar and the keys, integer payloads and wire
messages stay the same for the varchar trials.

Each row below compares text to varchar **within one engine**, using the
median of paired ratios and the median allocation difference per read.
A ratio above one means text took longer. These diagnostics leave Suite v1
unchanged.

| Varchar limit | Engine | Text used more CPU | CPU ratio | Elapsed ratio | Extra bytes/read |
|---|---|---|---|---|---|
| 127 | pg-lisp | 60/64 | 1.070 | 1.035 | 433 |
| 127 | C | 32/64 | 1.001 | 1.004 | unmeasured |
| 1024 | pg-lisp | 35/64 | 1.002 | 1.002 | 0 |
| 1024 | C | 29/64 | 0.997 | 1.000 | unmeasured |

Each engine used a single connection to both 50,000-row tables. Two fresh
server starts reversed creation order. Each included hits and misses at
depths 1 and 32, server on CPU 6, client on 6 or 14, four alternating
rounds after warmup and 3,000 reads per batch. The harness checked rows,
completion and prepared index plans. Both tables contribute to the same
server high-water mark, so this cannot isolate per-type RSS.

The allocation profiles show extra work even for a query returning only
an integer. In pg-lisp, `parameter-scan-reader-nodes` includes the TOAST
heap and index. Before probing, `query-plan-index-relfilenodes` checks
the TOAST index size and the executor takes a second B-tree read lease.
The profiles include reader registration, lease management and block
counts. Sampling cannot assign the entire difference to one function.

C PostgreSQL opens TOAST storage when fetching an external value in
`toast_fetch_datum` in `src/backend/access/common/detoast.c`. Investigate
whether pg-lisp can prove a projection needs no external data before
acquiring leases. Preserve ordered acquisition for paths that may fetch
external values, including fallback decoding, and retain missing-index
checks and catalog revalidation.

The diagnostic archive is `pg-ha-artifacts/pg-key-width.dTrw6I`.
Use `python3 summary.py paired.jsonl wider.jsonl` there to reproduce the
table. In `wider.jsonl`, the varchar label records the original fixture name.
See `wider.py` for the DDL substitution.

### Fixed-width terminal probes

At `e076697fa48` a prototype kept all registrations, index-size checks
and catalog validation. It omitted the TOAST index lease for a direct
fixed-width projection when no preceding or projected column had an
external missing value. On a table with a 12,000-character value, the
prepared integer lookup took one lease and the text lookup took two.
Both returned the expected hits and misses.

For 127-byte text keys, the separate builds split depth-32 CPU wins
6/12, with median paired CPU up 0.43%. Serial CPU fell 0.58% over four
pairs. The text miss allocation sample fell from 2,464 to 2,158 bytes
per read. Across text and varchar(127), 3× CPU pairs went from 32/32
to 31/32, with the miss on the varchar control. All 32 RSS growth pairs
met 2× in both builds.

Four clients on one candidate server alternated full and reduced lease
sets in ABBA order three times each for hits and misses. With 12,000
reads per batch, allocation fell 12.47% and elapsed time fell 1.91%.
CPU rose 0.65% with 3/6 wins on hits and 3/6 on misses. Discarded the
prototype because neither comparison established a CPU benefit. See
`../pg-ha-artifacts/pg-toast-lease.d9P05Q` for the patch, drivers,
measurements and lease traces. Suite v1 was unchanged.

## P08 four-client reference

Run the [four-session comparison](t/point-concurrency-reference.py) from
`src/lisp/t` inside the RAM test workspace. Set `PG_C_BINDIR` to the C
installation's bin directory. The default server CPUs are 6, 8, 10 and
12. Each client runs on its own CPU from 14, 16, 18 and 4. To change
placement, supply the same `--server-cpus` and `--client-cpus` lists to
both commands.

```bash
python3 -B point-concurrency-reference.py --postgres-bin "$PG_C_BINDIR" >point.jsonl
python3 -B point-concurrency-reference.py --report point.jsonl
```

Each type gets a fresh server pair and 50,000 rows. Four independent
clients each check 3,000 prepared reads at depth 32. After one warmup
per outcome, alternate engine order over five rounds. Check the index
plan on each connection. The report requires all 50 supplemental pairs.
CPU includes GC and sums the four C session backends. For C, use
the largest individual peak and the largest growth from each backend's
own ready RSS. The raw C records retain all four readings.

On `5bb4e9dd3a8`, all ten medians exceeded 3× CPU. UUID hits and
misses reached 5.868× and 5.187×. The first run preceded recording
CPU placement in JSON. Both runs used the same placement.

| Run | Median CPU / C | CPU ≤3× | Growth ≤2× | Peak KiB Lisp / C | Max growth KiB Lisp / C | Median bytes per read | GC CPU ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| Initial | 4.171 | 1/50 | 50/50 | 196,388 / 48,660 | 36,080 / 34,084 | 1,905 | 73.709 |
| With placement recorded | 4.586 | 0/50 | 50/50 | 196,104 / 48,688 | 35,476 / 34,316 | 1,902 | 70.182 |

An isolated probe skipped the transaction-start writer mutex when
the backend had no relation names cached. It won 29/60 comparisons
with median CPU up 0.51% and elapsed up 0.40%. Discarded. Archive
`../pg-ha-artifacts/pg-name-cache.dvLnIs` contains both runs,
the probe and the nine P01 concurrent controls.

### Scaling the server with fixed clients

On `9500fa7d07f`, hold the four clients on CPUs 14, 16, 18 and 4.
Use the four-client reference above with six rounds. Within each
round, rotate the server affinity among CPU 6, CPUs 6 and 8, and
CPUs 6, 8, 10 and 12. Reverse the rotation after three rounds.
Apply the mask to every Lisp server thread and each C session
backend. Keep the same sessions and prepared plans throughout each
type. Check every response and verify the plans after all rounds.
These 180 supplemental pairs are separate from Suite v1.

| Server cores | Median CPU µs/read Lisp / C | Median paired CPU / C | CPU ≤3× | CPU ≤2× | Median voluntary switches per batch Lisp / C |
|---|---:|---:|---:|---:|---:|
| 1 | 11.670 / 5.841 | 1.994 | 60/60 | 31/60 | 443 / 376 |
| 2 | 18.586 / 6.594 | 2.897 | 34/60 | 3/60 | 971.5 / 376 |
| 4 | 32.181 / 7.232 | 4.501 | 0/60 | 0/60 | 2,276 / 376 |

Pair by type, outcome and round. Going from one to four cores raised
Lisp CPU in 60/60 comparisons, with a median increase of 189.2%.
Elapsed time rose 2.5% for Lisp and fell 15.4% for C. Voluntary
switch counts include socket waits and the Lisp counter collection
calls. They cannot identify a contended mutex. Median allocation
ranged from 1,898 to 1,905 bytes per read.
GC took 0.31% of four-core CPU. Peak RSS reached 199,164 / 48,736
KiB and growth reached 39,088 / 34,244 KiB for Lisp / C. Shared
process lifetimes prevent attributing peaks to a particular mask.

In a separate four-core probe, finish query execution and return
the admission credit under one mutex acquisition. Both modes used
the same release wrapper in disposable, read-only sessions. Alternate
original, probe, probe, original three times per type and outcome.
The probe won 36/60 comparisons with median CPU down 0.78%, elapsed
up 0.61% and allocation up 0.15%. Discarded before testing reload
or shutdown. Local archive `../pg-ha-artifacts/pg-affinity.dMVtm1`
contains both drivers, raw measurements and analysis.

### Four-client admission contention

At `66541fa58bc`, four clients on CPUs 14, 16, 18 and 4 each sent
3,000 prepared reads at depth 32. Each key type used 50,000 rows.
Within each server, pin all threads to CPU 6, then CPUs 6, 8, 10 and 12.
The following medians cover two hit and two miss batches per placement,
before enabling the CPU profiler. The units are microseconds per read.
Elapsed time divides batch duration by total reads across all clients.

| Key | CPU on one / four cores | Elapsed on one / four cores |
|---|---:|---:|
| UUID | 9.950 / 28.015 | 10.060 / 10.382 |
| int8 | 9.550 / 30.132 | 9.605 / 10.904 |
| text | 13.211 / 40.595 | 13.876 / 14.023 |

In separate instrumented batches, count calls to
`wait-for-brief-mutex-release` over 288,000 reads per placement.
On four cores, 188,118 of 389,673 calls concerned live operations,
112,356 the write lock, 28,997 XID wraparound, 28,661 relation locks,
20,361 WAL and 11,180 CLOG. On one core there were 553 calls in total.
These counts cover only locks using that helper. They measure how often
a thread observed an owner, including cases resolved without sleeping.

Two disposable probes isolated the cost of sharing the live-operation
mutex and counters during extended frames. Each used a fresh server
per key type on four cores. Alternate shared, private, private, shared
three times each for hits and misses. Compare adjacent batches within
each sequence. Check rows, completion tags, balanced private credits
and prepared index use after restoring dispatch. No reload, cancellation
or shutdown ran during the private intervals. Both probes would hide
active frames from the global drain and cannot be used in production.

| Scope of private state | CPU wins | Median paired CPU | Elapsed | Allocation | Peak / growth KiB |
|---|---:|---:|---:|---:|---:|
| Whole frame | 60/60 | −12.02% | −9.80% | +0.02% | 197,392 / 37,220 |
| Keep transaction state and query text publication shared | 58/60 | −10.81% | −8.25% | −0.08% | 197,252 / 37,280 |

Peak and growth are maxima across both modes. The second probe used the
shared mutex in `set-backend-state` and `publish-backend-activity-query`.
Query start and end still used the private mutex.

The second probe reduced median CPU for UUID, int8, text, int4 and
varchar(127) by 8.67%, 14.03%, 9.84%, 11.16% and 10.35% respectively.
Both measurements compare pg-lisp modes. They leave Suite v1 and
the four-client C comparison unchanged. Local archive
`../pg-ha-artifacts/pg-core-cost.Z94itY` contains the drivers, profiles,
raw measurements and reports. Run `python3 report.py` and
`python3 admit-report.py` there to regenerate both summaries.

### Backend-local frontend admission

For ordinary concurrent extended frames, a registered backend now records
one active operation under its own mutex. Reload and terminal shutdown
close admission first, then take each backend mutex under the global lock
and transfer any outstanding operation into the existing drain count.
A concurrent exit rechecks the token before releasing it. Parking and
backend retirement transfer ownership under the same lock order. This
follows the handoff in [FastPathTransferRelationLocks](../backend/storage/lmgr/lock.c).
Standalone simple queries, nested work, blocked admission and drain lanes retain
their existing admission paths.

Compare with `4b0dabd58c0` and C on the four-client reference above.
Each startup order contributes five pairs per key and outcome. The second
order also reverses the order of the key types. CPU changes are medians
of paired percentage changes. CPU multiples are medians of individual
ratios to C. These diagnostics leave Suite v1 unchanged.

| Key | CPU wins | Paired CPU | Elapsed | Median CPU / C | CPU pairs ≤3× |
|---|---:|---:|---:|---:|---:|
| UUID | 9/20 | +8.53% | +4.82% | 3.387 → 3.765 | 1 → 3 |
| int8 | 6/20 | +2.66% | +2.27% | 3.690 → 3.953 | 0 → 1 |
| text | 12/20 | −10.03% | −7.62% | 4.047 → 3.806 | 0 → 1 |
| int4 | 12/20 | −5.54% | −1.66% | 3.275 → 3.144 | 4 → 7 |
| varchar(127) | 17/20 | −13.16% | −8.57% | 3.761 → 3.276 | 0 → 4 |
| All | 56/100 | −3.60% | −2.02% | 3.712 → 3.497 | 5 → 16 |

All ten CPU medians still exceeded 3×. No CPU pair reached 2×.
All 100 RSS growth pairs met 2× on both builds. Maximum ready RSS
was 160,284 / 160,648 / 14,584 KiB for parent / candidate / C.
Absolute peaks were 195,488 / 195,852 / 48,864 KiB and maximum
growth was 35,448 / 35,352 / 34,344 KiB. Median allocation was
1,899 → 1,900 bytes per read. GC took 135.3 → 144.4 ms.

On one shared server core, four clients retained 30/30 CPU pairs
at 3× and improved from 10 to 13 at 2× with paired CPU up 0.29%.
One session retained 74/80 at 3×. Pipeline passes fell 55 → 54
and serial passes rose 19 → 20. At 2× the combined count fell
16 → 15. Watch pipelined int4 (+9.78% CPU). All 110 growth pairs
met 2× in both builds.

P01 kept all 9/9 concurrent CPU controls at 3×. At 2×, passes
fell from eight to six. Mixed transactions took 4.77% more CPU
over three samples (1.935 → 2.053× C). Six longer batches with
128 transactions per client instead of 48 took 2.66% less CPU
(2.199 → 2.118× C). All 15 growth comparisons passed 2× on
both builds. Retain the short mixed result for future checks.

To check the UUID and int8 differences, switch only
`try-enter-frontend-frame` between returning NIL and its normal
implementation inside each candidate server. Use the same four-client
placement and three off/on/on/off sequences for each outcome. Local
admission won 60/60 CPU pairs (−13.12% CPU, −10.06% elapsed,
−0.01% allocation). UUID and int8 saved 14.75% and 14.12% CPU.
The consistent improvement in this comparison supports keeping the
change. The whole-build differences above remain open.

Strict compilation, 2,595 Rove tests and 1,178 legacy checks passed.
The [lifecycle tests](t/rove/backend-lifecycle-tests.lisp) cover interrupted
closure, parking, nonlocal exits, a closed shutdown lane and a closer
waiting on another thread's active frame. A separate 100-iteration check
raced release against reload and ended with a shutdown fence. Physical
replay and WAL crash recovery passed.

The first development build won 89/100 CPU pairs (−11.12%). Two later
comparisons shared compiler caches with reload tests. Candidate ready RSS
reached 312,940 and 195,556 KiB, respectively, and absolute peaks reached
331,628 and 332,552 KiB. These runs won 34/50 and 71/100 CPU comparisons.
Keep them separate from the isolated comparison above. Hot reload passed.
The first parking server missed its startup deadline after hot reload.
A separate invocation passed SQL parking, snapshot and peer cleanup checks
and the shutdown tests. The local archive
`../pg-ha-artifacts/pg-frame-credit.9cVBIQ` retains all measurements,
patches, test logs and reports, including the failed startup.

### Concurrent prepared scan validation

After `e71f9190d69`, the writer mutex accounted for 115,902 of 206,430
observed brief waits on four cores. The frontend admission mutex had
none. On one core all mutexes together accounted for 342. Each placement
used 288,000 prepared reads over UUID, int8 and text. Counts measure
contention events, not time.

An eligible primary backend can reuse a previous dependency check on one
ordinary relation. A writer revokes the shared token before entering its
critical section, even if the operation later fails. The token weakly
identifies the catalog. A hit outside the mutex lets the backend proceed
directly to reader registration. As in PostgreSQL's
[`CheckCachedPlan`](../backend/utils/cache/plancache.c), verify validity
again after locking. Always check storage, descriptors and generation.
A revoked token requires a fresh dependency check. A regression test
changes the definition during registration without advancing generation.

In the four-client depth-32 comparison above, toggling reuse within the
same process won 60/60 pairs (median CPU −13.40%, elapsed −9.20%,
allocation −0.26%). With separate builds and both startup orders the
results against `e71f9190d69` and C were as follows.

| Key | CPU wins | Paired CPU | Elapsed | Median CPU / C | CPU pairs ≤3× |
|---|---:|---:|---:|---:|---:|
| UUID | 19/20 | −12.79% | −5.61% | 3.686 → 3.172 | 1 → 3 |
| int8 | 20/20 | −20.80% | −10.77% | 3.814 → 3.103 | 1 → 7 |
| text | 18/20 | −15.54% | −10.27% | 4.271 → 3.576 | 0 → 0 |
| int4 | 20/20 | −24.28% | −15.99% | 4.357 → 3.321 | 0 → 4 |
| varchar(127) | 19/20 | −9.03% | −7.59% | 3.644 → 3.268 | 0 → 4 |
| All | 96/100 | −16.77% | −10.07% | 3.993 → 3.252 | 2 → 18 |

All ten hit and miss medians improved relative to C. Only int8 misses
met 3× (2.914×). No CPU pair reached 2×. Median allocation changed by
−0.04%. All 100 RSS growth pairs met 2× on both builds. Maximum peak
RSS was 195,588 / 196,356 / 48,904 KiB for original / candidate / C.
Maximum growth was 35,292 / 35,968 / 34,396 KiB.

After factoring out the token comparison, the one-core four-client
control won 22/30 CPU pairs (−4.18%, 1.904 → 1.808× C). CPU passes
went from 30 to 29 at 3× and 24 to 26 at 2×. The int8 miss outlier
took 254 ms against 114 ms original and 77 ms C. The first UUID pair
overlapped unit compilation before it moved to another core. Both builds
passed all 30 RSS growth checks at 2×.

The nine P01 controls met 3× on both builds. At 2× CPU fell from nine
passes to seven. Mixed CPU rose 9.39% across three samples. With 12
additional paired fresh starts it changed by +0.23% (2.047 → 2.056× C).
Both builds passed all 12 at 3× and passes at 2× rose from three to five.
Maximum candidate RSS was 161,020 KiB with growth up to 500 KiB.

One session passed 75 → 78 of 80 CPU pairs at 3× and 11 → 6 at 2×.
All 80 growth pairs met 2×. Depth 32 saved 2.58% median CPU in 39/60
wins. At depth 1 the candidate used 8.16% more CPU in the median paired
comparison (5/20 wins). The serial path does not reuse dependency checks.

The depth-1 difference varied with placement. Repeat in reverse key order
with four trials per outcome and server on CPU 6 instead of 0. Sharing
CPU 6 with the client gave −11.12% CPU (33/40 wins, 39/40 at 3× on
both builds). Moving the client to CPU 14 gave +2.44% CPU and +0.48%
elapsed (17/40 wins, 40/40 at 3× on both). All 80 growth pairs met
2×. These controls do not establish a consistent serial speedup.

Strict compilation, 2,596 Rove tests and 1,178 legacy checks passed.
Physical replay, WAL crash recovery, shutdown, portal snapshots, catalog
transactions, TRUNCATE across portal phases and concurrent index DDL passed.
See `../pg-ha-artifacts/pg-read-admission.rQ5DRm` for raw observations,
scripts, patches and checksums. These diagnostics leave Suite v1 unchanged.

### Separating reader admission from server variation

The [local grant comparison](#transferring-local-reader-grants) measured
12.12% more varchar CPU across builds but 9.94% less within one server.
For each of the five [four-client cases](#p08-four-client-reference),
start the parent `f3a518e9eee`, C and two independent servers A and B
from the same `cb929c1f3e0` build. On A and B switch between shared and
local admission between batches. Check that the registries drain.
Rotate and reverse the six measurements per round. Each outcome gets
two warmups then six rounds of 12,000 reads at depth 32. Check responses
and prepared index use. Keep the two build caches separate from reloads
and verify compiled file names, sizes and modification times after testing.

Each row pairs local admission with shared admission on the same server
and with the parent in the same round. Both current servers share one
parent and one C observation per round. The last column compares identical
builds with local admission, taking the median absolute CPU difference
as a percentage of the slower measurement.

| Key | Local wins vs shared | CPU vs shared | CPU vs parent | A/B difference |
|---|---:|---:|---:|---:|
| varchar(127) | 20/24 | −7.20% | −21.64% | 7.81% |
| text | 24/24 | −11.76% | −17.04% | 2.15% |
| int4 | 20/24 | −9.87% | −1.97% | 27.56% |
| int8 | 23/24 | −9.18% | −11.29% | 16.24% |
| UUID | 24/24 | −12.45% | −19.56% | 6.22% |
| All | 111/120 | −9.58% | −17.30% | 8.90% |

Both servers beat the parent on all 12 varchar batches. The earlier
slowdown did not recur. For int4, A beat the parent in 10/12 and B in
2/12, even though each improved with local admission. Across 60 local
A/B pairs the faster server had fewer voluntary context switches in
48, lower GC CPU in 30 and lower allocation in 28. Switches include
socket waits. These associations do not identify the cause of the
variation. Keep both startup orders and use within-server comparisons
when attributing a change to a particular lock.

| Server | CPU medians ≤3× | CPU pairs ≤3× | CPU pairs ≤2× | Peak / growth KiB |
|---|---:|---:|---:|---:|
| Parent | 6/10 | 32/60 | 0/60 | 197676 / 37204 |
| A shared | 8/10 | 47/60 | 0/60 | 197196 / 36300 |
| A local | 9/10 | 57/60 | 4/60 | 197136 / 36240 |
| B shared | 5/10 | 31/60 | 1/60 | 198248 / 37356 |
| B local | 8/10 | 46/60 | 4/60 | 197980 / 37088 |

All growth pairs met 2× C. C peaked at 48,864 KiB with growth up to
34,504 KiB. RSS is cumulative across modes in each process. Local text
hit and miss medians reached 3.028× / 2.791× on A and 2.900× / 2.840×
on B. These are supplemental diagnostics. Suite v1 is unchanged.

Two further read-only experiments used all five types and six comparisons
per outcome. Neither justified changing production code.

- Rotate the ordinary B-tree lease path, lookup in a fixed lock map,
  and thread-private lock state through all six orders. Check idle reader
  and writer state between batches. Fixed lookup won 33/60 CPU pairs
  (−1.57%). Private state against the original won 40/60 (−2.07% CPU,
  −1.72% elapsed, +0.07% allocation). This would hide readers from writers.
  Keep the existing shared leases.
- Alternate ordinary snapshot retirement with completing unpinned,
  non-imported releases under the first snapshot-count lock. Retain the
  existing second cleanup step for WAL pins and boundaries, importer
  associations, pending retries and release hooks.
  The probe won 35/60 CPU pairs (−2.26% CPU, −0.65% elapsed, +0.14%
  allocation). Keep the existing importer and retry synchronization.

See `../pg-ha-artifacts/pg-read-split.FpMnVT` for raw samples, drivers,
cache checks and reports.

### Transferring local reader grants

The [private registration diagnostic](#isolating-virtual-reader-registration)
left readers invisible to DDL. As in PostgreSQL's
[FastPathTransferRelationLocks](../backend/storage/lmgr/lock.c), the shared
path now collects local grants before it checks for conflicts. Each slot
serializes grant, transfer and retirement with its own mutex. Only
transfer and opening take both locks, always the registry first. Shared
waiters keep admission closed while they sleep, including during XID
wraparound. If transfer wins, the owner retires through shared cleanup
and wakes waiters.

On a primary, a connected frontend's first implicit read set can
occupy one of 16 slots. A slot copies at most four distinct storage
identities and draws virtual IDs from a disjoint block of 4,096. Opening
requires an empty shared registry and capacity for all 64 possible
object and owner pairs, regardless of how many clients remain connected.
Collisions and later registrations use normal shared admission.

Compare with `f3a518e9eee` using [four-client placement](#four-client-admission-contention),
both server startup orders and reversed key order. Each order includes
five hits and five misses per key, each with a fresh C comparison.
An initial version expanded adaptive spinning and won 66/100 pairs
(−5.49% CPU), but mixed CPU rose 4.53% across 12 fresh starts. Restoring
the previous spin policy gave 69/100 wins (−5.50%) and mixed CPU fell
2.40%. That build used shared admission for a lone frontend and took
14.12% more CPU than the parent on pipelined UUID probes across two
startup orders. The final build uses local grants for single sessions too.

| Key | CPU wins | CPU | Elapsed | Allocation | Median CPU / C | Pairs at 3× |
|---|---:|---:|---:|---:|---:|---:|
| UUID | 19/20 | −14.22% | −11.80% | −2.38% | 2.716 → 2.329 | 18 → 20 |
| int8 | 17/20 | −7.46% | −1.21% | −2.55% | 3.118 → 2.786 | 8 → 15 |
| text | 8/20 | +1.90% | −2.62% | −3.43% | 3.452 → 3.258 | 1 → 7 |
| int4 | 9/20 | +5.02% | +1.55% | −2.69% | 2.700 → 2.741 | 16 → 16 |
| varchar(127) | 2/20 | +12.12% | −0.23% | −2.44% | 2.447 → 2.703 | 19 → 14 |
| All | 55/100 | −2.18% | −1.31% | −2.65% | 2.830 → 2.734 | 62 → 72 |

Hit and miss medians at 3× rose from six to eight of ten. Both int8
medians passed. Text still missed at 3.176× and 3.273×. CPU pairs at
2× rose from two to four. Both builds met 2× growth on 100/100 pairs.
Peak RSS reached 197,472 / 197,260 / 48,772 KiB for parent / candidate / C,
with maximum growth of 36,916 / 36,804 / 34,280 KiB. Total GC CPU fell
from 147.8 to 136.6 ms.

To isolate the slot decision, alternate shared / local / local / shared
three times for each outcome and key on the same build. Check that the
registries drain between batches. Local admission won 54/60 comparisons
(−9.42% CPU, −5.86% elapsed, −2.70% allocation), including 11/12 for
varchar (−9.94% CPU). Peak RSS was 198,700 → 198,664 KiB, growth
38,180 → 38,144 KiB. This isolates an improvement within the candidate.
The separate-build varchar regression remains unexplained. It occurred
in both orders (+12.87% and +10.04%). Keep monitoring int4 as well.

All nine P01 controls met 3× CPU. At 2×, passes fell from eight to seven.
Mixed CPU rose 2.47% over three samples and fell 1.39% across 12 fresh
starts (2.072 → 2.027× C, three → four pairs at 2×). All 12 met 3×.
Mixed peak RSS reached 160,940 / 161,012 / 19,420 KiB and growth
504 / 500 / 5,032 KiB.

Single-session controls used CPU 0 then CPU 6 in reversed startup and
key order. At depth 32, CPU fell 1.99% with 76/120 wins. Pairs at 3×
rose from 109 to 113 and at 2× from 12 to 17. Depth 1 saved 3.24% CPU
in 29/40 wins, with 40/40 at 3× and 30 → 32 at 2×. UUID saved 0.92%
at depth 32 and 6.90% at depth 1. Four clients on one core won 20/30
comparisons (−2.44% CPU, −2.76% allocation) with 30/30 CPU pairs at
3× on both builds and 28 → 30 at 2×.

The initial one-core controls overlapped compiler cache rewrites.
Keep all observations. Candidate peak RSS reached 338,420 KiB and
growth 157,752 KiB across both single-session runs. Growth passed
128/160 at 2× against the parent's 160/160. Four clients on one core
peaked at 335,224 KiB with growth 138,108 KiB and 20/30 pairs at 2×
against 30/30. With a separate warmed cache, all 42 affected growth
pairs met 2×. CPU at 3× passed 15/16 for int4, 15/16 for varchar and
10/10 for four-client UUID. Keep caches separate from integration jobs.

Strict compilation, 2,602 Rove tests and 1,178 legacy checks passed.
Checks included DDL waiting for a transferred reader, transfer racing
with retirement, quota and ID ownership, concurrent indexes, catalog
transactions, portal snapshots, TRUNCATE, promotion with forced wraparound
and suspended portals, physical replay, WAL crash recovery and shutdown.
The first suspended promotion attempt did not start its target on the
expected port. The isolated retry passed. See the `all/` results in
`../pg-ha-artifacts/pg-reader-slots.rgtqPO`. Suite v1 is unchanged.

### Isolating virtual reader registration

At `370cb0caad6`, sample the callers of the brief mutex wait helper
during 48,000 four-client int8 reads. The relation mutex accounted
for 4,788 observations. Two of six sampled stacks showed registration,
four showed release. Virtual ID enrollment takes this mutex directly,
outside the helper. The wraparound samples came from statement snapshots,
WAL from primary snapshot settlement and CLOG from heap visibility.
Leave all three paths intact for the following comparison.

Use the [four-client placement](#four-client-admission-contention) and
12 alternating batches per outcome and type. Each batch checks 3,000
prepared reads per client at depth 32. Compare adjacent batches within
each original / private / private / original sequence. Run two separate
diagnostics on isolated servers after seeding. No other transactions,
maintenance or DDL run during the measurements.

1. Give each backend private relation registration tables and a mutex.
   Keep the ordinary registration, resource checks and release scans.
2. Keep one slot per backend for the first read set, with a private
   mutex, virtual ID and up to four nodes. Check the worst case of
   16 registrations against the installed 17,408 object and 34,816
   owner limits. Assert balanced grants and releases between batches.

| Key | Private tables CPU | Single slot CPU | Slot wins | Slot elapsed | Slot allocation |
|---|---:|---:|---:|---:|---:|
| UUID | −8.88% | −6.90% | 10/12 | −1.26% | −2.79% |
| int8 | −3.90% | −11.77% | 12/12 | −8.19% | −2.30% |
| text | −5.38% | −11.19% | 12/12 | −8.58% | −3.49% |
| int4 | −2.61% | −12.51% | 12/12 | −8.28% | −2.43% |
| varchar(127) | −7.03% | −6.62% | 10/12 | −1.02% | −2.51% |
| All | −5.50% | −9.59% | 56/60 | −5.84% | −2.70% |

Private tables won 46/60 CPU pairs. The single slot won 28/30 hits
and 28/30 misses. Peak RSS with private tables was 198,908 → 198,556
KiB and maximum growth 38,652 → 38,300 KiB. For the slot these were
198,472 → 198,408 KiB and 38,152 → 38,088 KiB. Both four-core runs
checked prepared index use after restoring shared registration.

On one server core the slot won 44/60 CPU pairs (median −5.58% CPU,
−4.83% elapsed, −2.55% allocation). Int4 split 6/12 at +0.06% CPU.
Peak RSS reached 198,344 → 198,336 KiB, growth 37,872 → 37,864 KiB.
All 20 sessions counted 45,000 private grants each, including warmup.
The driver initially expected 42,000, omitting one warmup. Keep all UUID
timings collected before that assertion stopped the run. The final UUID
plan check was skipped in this control. Resume with the other four types.

Neither diagnostic publishes readers to global observers. They measure
the opportunity only. See PostgreSQL's [LockAcquireExtended](../backend/storage/lmgr/lock.c)
for how strong lockers interlock with local grants. Archive
`../pg-ha-artifacts/pg-mutex-source.WrsAE3` includes the drivers, sampled
stacks and paired measurements. Suite v1 is unchanged.

### Reader contention after dependency reuse

At `9f82e6e72ab`, repeat the [four-client profile](#four-client-admission-contention).
On four cores, brief waits fell from 206,430 to 109,667 per 288,000 reads.
The writer mutex dropped from 115,902 to 23,296. Relation locks accounted
for 32,867, XID wraparound for 22,908, WAL for 19,801 and CLOG for 10,795.
On one core there were 295 total. Virtual reader enrollment acquires the
relation mutex directly, outside this counter.

Two independent same-server probes used three off/on/on/off sequences
per outcome and key across all five types. Neither justified a source change.

| Probe | CPU wins | Median CPU | Elapsed | Allocation |
|---|---:|---:|---:|---:|
| Skip startup mutex for absent name cache and matching generation | 38/60 | −2.49% | −2.71% | +0.02% |
| Enroll virtual reader and grant access under one mutex acquisition | 32/60 | −0.83% | −2.45% | +0.74% |

The first follows the early return in [SIGetDataEntries](../backend/storage/ipc/sinvaladt.c).
Both probes lost on varchar. The second also lost on int8.
See `../pg-ha-artifacts/pg-after-check.3RyjkI` for profiles, counters
and paired measurements.

### Isolating shared page reads

On `e25c86ba90f`, alternate original, probe, probe, original three
times for each of the five key types and both outcomes. Use the same
four-core placement in each disposable server. Warm the probe before
timing and verify prepared index use after restoring the original.
Each row compares 60 paired observations within its own experiment.

| Probe | CPU wins | Median paired CPU | Elapsed | Allocation | Peak / growth KiB across both modes |
|---|---:|---:|---:|---:|---:|
| Poll numeric mutex owner during spin | 12 | +3.56% | +4.41% | +0.05% | 197,332 / 36,972 |
| Reuse clean main-fork pages | 51 | −7.27% | −5.77% | +0.15% | 231,428 / 71,176 |
| Reuse only B-tree leaves | 46 | −3.63% | −3.85% | +0.13% | 220,156 / 59,908 |

The shared read probe used a 2,048-slot direct-mapped cache of
private copies, replacing stale entries after token or storage
generation changes. An earlier version left stale slots occupied.
Separate counters found zero hits on both text batches in that
version. Exclude it from the table. The corrected probe logged
occupied and current slot counts after each timed batch, reaching
1,783 occupied slots. The leaf probe used 1,024
slots under the existing branch validity check.

For successful lookups, median CPU fell 11.00% across heap and index
pages versus 1.06% for leaves alone. For misses the reductions were
5.02% and 7.97%. Different capacities and separate runs prevent
isolating the heap contribution. These read-only probes share high-water marks
between modes and omit initial fill from timed allocation. They
cannot establish safe publication or eviction during writes. Pursue
shared reads across heap and index pages within the clean buffer
budget. PostgreSQL's [PinBuffer](../backend/storage/buffer/bufmgr.c)
uses per-buffer atomic state and private reference counts. Local
archive `../pg-ha-artifacts/pg-read-locks.9CavTh` retains all runs.

### Sharing resident clean pages

Compare against `ef3b7f8268f`. On concurrent repeat reads,
[SMGR](backend/storage/smgr.lisp) can publish an existing cache
entry in a 2,048-slot directory. The directory adds about 16 KiB
of pointers on demand. Page bytes count against the existing cache.
The [buffer manager](backend/storage/bufmgr.lisp) checks the clean
WAL token across lookup. A reader taking an entry before removal
can finish with its immutable vector. Eviction unlinks the entry
and forgoes recycling that vector. A writable read must obtain
its own storage. Heap visibility still runs for every lookup.

Run the four-client reference with both server startup orders,
reversing type order for the second block. Each block contributes
50 comparisons against parent and C. Before the final publication
barrier and capacity check, the prototype won 66/100 with CPU down
7.97%, though UUID rose 5.65%. Switching shared lookup on and off
within that build won 51/60 with CPU down 8.86% and elapsed down
8.42%. The mixed P01 control lost one 3× pair despite median CPU
falling 8.72%. Keep this preliminary run separate from the final build.

The one-core four-session control covers UUID, int8 and text.
The single-session controls cover all five types. Single-session
int8 CPU rose 4.07% at depth 32 and 15.33% at depth one. At depth
one, overall elapsed time rose 4.83%. Single-session dispatch
disables the new lookup. These controls measure whole builds.

| Final build | Paired CPU | Median CPU / C before → after | CPU ≤3× | CPU ≤2× | Growth ≤2× after |
|---|---:|---:|---:|---:|---:|
| Four cores | −7.22% | 4.630 → 4.347 | 1 → 1 | 0 → 0 | 100/100 |
| One core | −4.35% | 2.175 → 2.115 | 30 → 30 | 3 → 9 | 30/30 |
| One session, depth 32 | −3.80% | 2.539 → 2.393 | 58 → 59 | 3 → 3 | 60/60 |
| One session, depth 1 | −4.28% | 2.194 → 2.156 | 20 → 20 | 5 → 6 | 20/20 |
| P01 concurrent controls | +0.69% | 1.483 → 1.401 | 9 → 9 | 7 → 7 | 9/9 |

| Peak / growth KiB | Parent | Final | C |
|---|---:|---:|---:|
| Four cores | 195,724 / 35,848 | 196,256 / 35,752 | 48,808 / 34,500 |
| One core | 194,488 / 34,540 | 195,248 / 34,632 | 48,832 / 34,380 |
| One session, both depths | 195,520 / 35,420 | 195,544 / 35,444 | 48,824 / 34,376 |
| P01 concurrent controls | 161,084 / 488 | 161,056 / 488 | 19,412 / 5,104 |

Four cores won 61/100 comparisons, with elapsed down 5.83% and
median allocation 1,901 → 1,900 bytes per read. At 3× an int4
miss lost its pass and an int8 miss gained one. All ten phase
medians still exceed 3×. CPU fell 15.30% on int8 and 21.88% on
text, but rose 6.69% on UUID, 6.17% on int4 and 5.24% on varchar.
Within each final server, alternate disabled, enabled, enabled,
disabled three times per outcome. Shared lookup won 52/60 with
median CPU down 9.09%, elapsed down 7.55% and allocation flat.
The three slower types above saved 6.69%, 9.86% and 6.71%
respectively in this comparison. Keep the whole-build differences
open for qualification. Suite v1 was unchanged.

The [retirement test](t/rove/wal-dirty-page-tests.lisp) holds an
immutable vector through eviction and replacement. In a separate
two-session check, a reader verified visibility through ten commits
and ten rollbacks while a saved heap image remained unchanged.
After rollback, two dirty pages prevented reuse until the next
commit. Physical replay, WAL crash recovery, reload and shutdown
passed. The VACUUM concurrency test intermittently timed out
waiting for its page-retry hook. In three trials on different
CPU pairs the parent passed once and the candidate twice.
These trials only establish that both builds can time out. Local archive
`../pg-ha-artifacts/pg-clean-index.AbbV7H` includes the patches,
drivers, measurements and failure logs.

On `58bf9a5f738`, a two-second delay before hook installation
reproduced the timeout. The maintenance scheduler had already
published block zero twice by the time the test installed the hook.
The fixture loads 2,064 rows and deletes two.
With autovacuum disabled on the [fixture table](t/vacuum-update-concurrency.sh),
the same delayed run showed the manual backend rejecting its first
proposal and accepting the retry. Three ordinary runs also passed.
Traces are in `../pg-ha-artifacts/pg-vacuum-hook.BWzEdp`.

## P08 prepared reader validation

On `8bc22dab6f8`, profile the [four-core workload](#p08-concurrent-prepared-reads)
for 12 alternating hit and miss batches per type. Bind accounted for
34.2% of 920 UUID CPU samples, 31.9% of 697 int8 samples and 27.7%
of 798 text samples. Portal initialization accounted for 23.5%, 23.2%
and 20.2% respectively, included in Bind. A separate wait sampler on
the same backend code recorded 17,628 blocked-thread observations.
One wait can appear in several samples. WAL and page cache
accounted for 3,370, XID wraparound 3,363, writes 3,006 and live
operations 2,888. Wait counts do not measure CPU time.

Isolate the two catalog checks around [reader registration](backend/tcop/extended-query.lisp)
in disposable servers with read-only clients. Alternate original,
probe, probe, original three times per outcome for UUID, int8, text,
int4 and varchar(127). Each row compares 60 pairs against its own
original. Both modes retain reader registration, snapshots, row checks
and completion tags. The driver restores the original mode before the
index plan check. Each type uses one server per experiment. RSS columns
show cumulative high-water marks sampled in each mode, so they cannot
isolate memory effects. These experiments omit correctness checks
and cannot qualify for production or Suite v1.

| Probe | CPU wins | Median paired CPU | Elapsed | Allocation | Peak KiB original / probe | Growth KiB original / probe |
|---|---:|---:|---:|---:|---:|---:|
| Only check generation before registration | 60/60 | −13.71% | −9.89% | −0.15% | 197,204 / 197,008 | 37,020 / 36,824 |
| Check generation under the write lock before and after registration | 57/60 | −11.66% | −9.30% | −0.13% | 197,328 / 197,168 | 37,544 / 37,384 |
| Keep both checks except saved dependencies beyond search path | 57/60 | −7.50% | −5.16% | −0.17% | 197,688 / 197,504 | 37,316 / 37,132 |

Target dependency validation inside the lock. The initial probe
asserted a constant generation and stopped when it advanced from
3 to 4. All measured probes rebuild on a generation mismatch.
Like [CheckCachedPlan](../backend/utils/cache/plancache.c), retain
checks around acquisition. A durable generation alone cannot rule
out in-place descriptor changes. Local archives
`../pg-ha-artifacts/pg-prune-into.lX8GU4` (waits) and
`../pg-ha-artifacts/pg-lock-profile.Mx90pZ` (profiles and probes)
include the drivers, initial failure and raw observations.

### Catalog validation reuse prototype

An eligible prepared scan reused its last locked dependency check until
a writer revoked a shared token. Reader registration, the catalog mutex,
and table, index and TOAST checks still ran at each Bind. A second check
detected revocation during registration and reran dependency validation.
Luna's checkpoint review found that required second check. Strict
compilation, 2,594 unit checks, 1,178 legacy checks, portal snapshots,
concurrent index DDL, TRUNCATE portals and portal reload passed.

The corrected prototype won 58/60 alternating comparisons within the
same four-client server and saved 7.54% median CPU. The following
comparisons use separate parent and prototype builds paired with C.
Counts show parent → prototype. Every RSS growth comparison met 2×.

| Clients | Server cores | Depth | CPU wins | Median paired CPU | CPU ≤3× | CPU ≤2× |
|---:|---:|---:|---:|---:|---:|---:|
| 4 | 4 | 32 | 81/100 | −11.69% | 2 → 5 | 0 → 0 |
| 4 | 1 | 32 | 16/30 | −1.26% | 30 → 30 | 11 → 12 |
| 1 | 1 | 32 | 41/60 | −3.18% | 60 → 60 | 1 → 4 |
| 1 | 1 | 1 | 5/20 | +4.40% | 20 → 20 | 6 → 8 |

Across both four-core startup orders, varchar(127) CPU rose 5.26%
and the prototype won only 9/20 comparisons. On nine P01
controls, mixed CPU fell 1.50%, point reads fell 6.39% and concurrent
scans rose 2.04%. All these controls passed 3× CPU and 2× RSS growth.

| Placement | Peak RSS KiB, parent / prototype / C | Maximum growth KiB, parent / prototype / C |
|---|---:|---:|
| Four clients on four cores | 195,608 / 196,072 / 48,864 | 35,500 / 35,488 / 34,400 |
| Four clients on one core | 194,572 / 195,192 / 48,676 | 34,692 / 34,456 / 34,444 |
| Single session, both depths | 195,784 / 195,104 / 48,888 | 35,572 / 34,776 / 34,572 |

The mixed varchar result and shallow-read slowdown leave the prototype
unqualified. It was removed. Local archive
`../pg-ha-artifacts/pg-reader-check.D6a4xI` contains the exact
patch, test logs and paired measurements. Suite v1 was not
rerun for this discarded change.

## P08 session branch reuse

Follow-up on `7d1cf206c5e` with the same four-client CPU placement
and data below measured the cost of the outer XID wrap gate. A
diagnostic in isolated servers checked the epoch and pending and
failure flags under the XID mutex while keeping WAL settlement
and snapshot registration. This does not establish safety during
wraparound. Across six alternating pairs per hit/miss and type,
it won 35/60, saved 1.35% CPU and 2.07% elapsed, and increased
allocation 1.55%. The wrapper itself can contribute to allocation.
Discarded. No change to snapshot synchronization. See `gate.py`
and `gate.jsonl` in `../pg-ha-artifacts/pg-snapshot-gate.GQUWB8`.

Repeat the [concurrent prepared reads](#p08-concurrent-prepared-reads)
against `e38255571ed` with both server startup orders and reversed type
order. Like PostgreSQL's [_bt_getroot](../backend/access/nbtree/nbtpage.c),
reuse routing information only while it can be validated. A shared
index lease excludes structural writers during traversal. Between
leases the [session cache](backend/access/btree/btequal.lisp) checks
the storage generation and a token revoked before staging any WAL
page. It copies at most one root and 32 internal pages (264 KiB)
for one index per session. Leaves still use ordinary page reads.
Unrelated writes can invalidate the whole cache.

| Four clients on four cores | CPU wins | Paired CPU | Elapsed | Median CPU / C |
|---|---:|---:|---:|---:|
| UUID | 10/20 | −4.99% | −4.82% | 5.089 → 5.181 |
| int8 | 13/20 | −5.64% | −7.41% | 4.888 → 4.664 |
| text | 19/20 | −12.71% | −13.87% | 5.954 → 5.218 |
| int4 | 20/20 | −17.43% | −14.26% | 5.749 → 4.524 |
| varchar(127) | 10/20 | −0.60% | +0.13% | 4.075 → 3.910 |
| All | 72/100 | −10.02% | −9.79% | 5.331 → 4.667 |

Both builds missed 3× CPU in all 100 pairs. Median allocation was
flat and total GC CPU went from 144.4 to 136.1 ms. UUID CPU changed
+20.48% then −27.68%, int8 −17.36% then +0.78%, and varchar +2.22%
then −6.06%. Only text and int4 improved consistently across orders.
Peak RSS (old / new / largest C backend, KiB) was 194,720 / 195,508 /
48,852. Maximum growth above ready was 34,420 / 35,188 / 34,352 KiB.
All 100 growth pairs met 2×.

On one shared core, four clients saved 4.18% CPU. UUID fell 3.20%,
int8 rose 1.73% and text fell 8.88%. Both passed 30/30 at 3×,
with two → five at 2×. Peak RSS was 193,872 / 195,308 / 48,912 KiB.

A single session skips the cache. On the four-core mask, CPU fell
4.28% overall (UUID −6.17%, int8 −5.38%) but varchar rose 24.49%.
Passes fell from 48 to 45/50 at 3×, all losses on varchar, and rose
from five to six at 2×. Peak RSS was 195,148 / 195,284 / 48,912 KiB.
Pinned to CPU 0, depth 32 saved 3.93% CPU (UUID −5.27%, int8 −5.33%,
varchar −3.19%). Depth one saved 12.46%. Combined CPU passes rose
from 74 to 75/80 at 3× and 14 to 19 at 2×. Peak RSS was 195,768 /
194,572 / 48,924 KiB. All 160 shared-core and single-session
growth pairs met 2×.

A separate sample of blocked threads on UUID, int8 and text found
3,757 waits on the WAL page cache out of 20,992, down from 6,131
of 22,330. The XID wrap gate accounted for 4,119, the write lock
3,655 and live operations 3,329. These counts measure sampling frequency.
An attempt to bypass snapshot settlement failed a safety assertion
on text. No snapshot or durability checks were removed.

The initial comparison above exposed 16.31% more allocation in P01
mixed transactions, where an update could invalidate a copy after a
single read. The final build skips starting a cache in explicit
read-write transactions. A previously warmed tree can still serve
probes and fill empty branch slots until a write invalidates it.

With that guard, mixed allocation rose 0.60% and paired CPU rose
2.31% (2.118 → 2.110× C). Concurrent point reads used 1.79% less
CPU and 3.31% more allocation. Scans used 0.28% less CPU. Across
the nine P01 pairs, CPU fell 0.37% and elapsed fell 4.34%. Both
builds passed all nine at 3× CPU and 2× growth. One mixed pair
lost 2× CPU, leaving six of nine. Peak RSS was 160,948 / 160,872 /
19,524 KiB and maximum growth 488 / 500 / 4,960 KiB.

The final four-core comparison won 46/50 pairs against `e38255571ed`.
CPU fell 10.86% (5.182 → 4.361× C), elapsed fell 7.63% and allocation
rose 0.04%. CPU fell 11.06% for UUID, 6.14% for int8, 2.83% for text,
32.79% for int4 and 11.29% for varchar. Neither build met 3× CPU
on any pair. All 50 growth pairs met 2×. Peak RSS was 194,628 /
195,676 / 48,660 KiB and maximum growth 34,252 / 35,748 / 34,276 KiB.

Three prepared readers checked 6,000 varchar probes while a fourth
session inserted 5,000 more rows. They also checked results after
vacuum and both rollback and commit of TRUNCATE followed by an insert.
Local archive `../pg-ha-artifacts/pg-snap-read.l9NNca` contains both
startup orders, final guard measurements, mutation tests and profiles.
These diagnostics leave the frozen Suite v1 counts unchanged.

## P08 concurrent prepared reads

The [point-read workload](t/varchar-point-read.py) exposed contention when
four independent client processes each sent 3,000 checked prepared
probes at depth 32. Each type used 50,000 rows and five alternating
rounds per outcome against `9b687d9499b` and C. The servers shared
CPUs 6, 8, 10 and 12. Clients used 14, 16, 18 and 4. Each timed batch
used one engine. The driver summed CPU across the four C backends and
checked prepared index use in every connection. These diagnostics
leave Suite v1 unchanged.

Of 68,335 sampled mutex waits during UUID, int8 and text reads,
25,955 involved WAL and the page cache, 18,559 the write lock and
12,004 the XID wrap gate. Like [finish_spin_delay](../backend/storage/lmgr/s_lock.c),
the [wait helper](backend/utils/lwlock.lisp) backs off if a brief wait
fails. It polls at most 64 times before normal acquisition. A lone
backend skips polling. A fixed wait had raised CPU 3.19% on one shared
core. In that placement the final change cost 0.99% CPU and 0.81%
elapsed across UUID, int8 and text. Both builds passed 30/30 at 3×.

| Four sessions, four cores | CPU wins | Paired CPU | Elapsed | Allocation | Median CPU / C |
|---|---:|---:|---:|---:|---:|
| UUID | 10/10 | −22.08% | −21.15% | +0.03% | 5.573 → 4.418 |
| int8 | 10/10 | −37.77% | −35.58% | −0.11% | 7.277 → 4.616 |
| text | 10/10 | −37.05% | −41.46% | +0.04% | 8.158 → 5.145 |
| int4 | 10/10 | −32.46% | −31.49% | +0.07% | 8.121 → 5.572 |
| varchar(127) | 10/10 | −33.42% | −35.38% | +0.01% | 6.986 → 4.701 |
| All | 50/50 | −33.00% | −34.22% | +0.01% | 7.491 → 4.822 |

Both builds missed all 50 CPU pairs at 3×. GC took 68.2 → 67.9 ms.
Peak RSS reached 194,648 / 194,252 / 49,032 KiB for baseline / candidate /
C with maximum growth of 34,420 / 34,096 / 34,456 KiB. Report the
largest individual C backend peak and growth separately. Summing
high-water marks would double count shared pages. On the [P01 controls](BENCHMARKING-diagnostics.md#p01-four-session-diagnostics)
all nine CPU pairs still met 3×, with seven → six at 2× and median
CPU +0.35%. Mixed transactions went from 2.037× to 2.116× C.

Single-session results varied by placement. With the same four-core
mask, CPU rose 15.86% and passes fell from 43 to 30/50 at 3×.
Pinning both client and server to CPU 0 gave +1.67% CPU at depth 32
(59 → 57/60 at 3×) and +2.78% at depth one (20/20 for both).
These 80 pinned pairs went from 21 to 22 at 2× CPU and all met
2× RSS growth. Peak RSS was 194,592 / 195,396 / 48,924 KiB.
With a single session on the four-core mask, peak RSS reached
195,600 / 195,652 / 48,468 KiB. All 50 growth pairs met 2×.

Pinning the server to CPU 14 and a separate client to CPU 4 for
three fresh sets gave +1.79% CPU and +0.03% elapsed. Passes went
from 137 to 136 of 150 at 3× and four to 14 at 2×. Text was flat,
UUID fell 3.68% and varchar fell 4.80%. Integer reads rose 6.79%
for int4 and 11.82% for int8. Keep the second int8 run in the data.
It overlapped a shutdown test reloading code in the same compilation
cache. Its ready RSS was 208,796 KiB and peak was 330,412 KiB.
All ten of its growth measurements missed 3×. Overall 140/150 met 2×,
with peak RSS of 195,300 / 330,412 / 48,908 KiB. In that same set int4
also started high at 312,504 KiB.

Reversing startup order on CPUs 14 and 4 saved 2.70% CPU and won
35/50 pairs. Int4 fell 2.34% and int8 fell 6.50%. CPU passes rose
from 43 to 47 at 3× and 11 to 12 at 2×. Again int8 started high
at 265,688 KiB during reload testing. Peak RSS was 195,740 / 305,316 /
48,816 KiB. All 50 growth pairs passed 3× and 40 passed 2×.

After the reload tests, repeat both startup orders with independently
warmed caches on CPUs 14 and 4. The driver checked startup logs for
compilation and required ready RSS below 190,000 KiB before loading data.
All ten server sets passed those checks. CPU changed +1.45%, elapsed
−1.55% and median CPU / C 2.504 → 2.498. CPU passes changed 88 → 87
of 100 at 3× and two → one at 2×. Int8 changed +0.01%, int4 +1.64%,
text −15.22%, UUID +9.82% and varchar +15.59%. All growth pairs passed
2×, with peak RSS of 195,324 / 195,604 / 48,896 KiB. The consistent
gain was confined to multicore contention. Single-session regressions
varied by type and startup order and remain worth monitoring.

Local archive `../pg-ha-artifacts/pg-admit-cost.V7dUVE` contains the
paired scripts, lock samples, profiles, raw records and test logs.

## P08 tracking overhead after scan reuse

At `9e873489177`, all ten Suite v1 prepared and pipeline jobs ran as
supplemental checks with Lisp tracking on and off. C used its usual
settings. Plans and growth accounting passed in all 240 records. The untracked UUID
pipeline server exited at startup. The archive retains the incomplete
C measurements separately. Only that job was repeated.

| Tracking | CPU medians ≤3× | CPU pairs ≤3× / ≤2× | RSS growth pairs ≤2× | Max growth KiB Lisp / C | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|
| On | 15/20 | 42/60 / 20/60 | 60/60 | 36,596 / 34,160 | 196,104 / 48,932 |
| Off | 19/20 | 57/60 / 35/60 | 60/60 | 35,260 / 34,224 | 195,316 / 48,936 |

All median misses were pipelined. With tracking, int4 hits and misses
took 3.145× and 3.174× C, int8 took 3.582× and 3.113×, and UUID misses
took 3.183×. Without tracking, text hits took 3.057×.

To isolate collection costs, alternate the store off/on/on/off three
times per outcome in one server per type at depth 32. Each tracked
batch reported 3,000 calls, zero plans and the expected row count.
Tracking increased CPU in 51/60 comparisons. Median paired changes
were +7.54% CPU, +3.68% elapsed and +226 allocated bytes per lookup.
Separate instrumented frame timings put median Bind at 12,026–13,572
timestamp counter ticks across UUID, int8 and text, while Execute
ranged from 9,484 to 21,660. These timings include wrapper overhead.
In a read-only diagnostic, retaining branch copies without invalidation
saved 7.89% median CPU on UUID, 3.67% on int8 and 4.43% on text.
Production still validates page visibility on every descent.
Local archive `../pg-ha-artifacts/pg-frames.gG1h4D` contains the scripts,
frame traces, allocation counts and paired results.

## P08 pipeline costs after scan reuse

On `e0e2c873c59`, UUID input appeared in 13 of 1,142 CPU samples across
prepared hits and misses at depth 32. A prototype followed up to two
unambiguous B-tree links under the WAL and storage locks. On 8,192 UUID
misses, page pins fell from 24,576 to 8,192. Alternating descent on and off
in one process per type saved median CPU of 2.65% for UUID, 0.23% for int8
and 4.61% for text across ten hit and ten miss pairs each.

Separate builds used 50,000 rows and 3,000 probes per observation for
those keys plus int4 and varchar(127). At depth 32 the prototype won
28/60 pairs with median CPU up 1.64%. Passes at 3× fell from 60 to 52,
all eight losses on UUID. UUID CPU rose 23.74% in this comparison, which
the same-process toggle did not reproduce. At depth one it won 15/20
with median CPU down 4.43%. Both builds passed 80/80 at 2× RSS growth.
Peak RSS reached 47.8 MiB for C, 190.6 for baseline and 190.4 for the
prototype. Serial misses allocated more on every type. Discarded.

At depth 32, UUID and int8 misses averaged one read syscall per 32 probes
and one write per probe. Hits added one read each. In a separate hit-only
diagnostic, reusing the terminal status cache across probes removed
the steady 8,192 raw CLOG reads per batch after warming 100 XIDs.
Instrumented hit CPU fell 3.06% for UUID, 3.58% for int8 and 3.88% for
text. The raw read counter adds work on cache misses. We measured no
miss workload in this cache experiment. Cache lifetime stays unchanged.

Local archive `../pg-ha-artifacts/pg-pipeline.MRd9Dr` contains profiles,
the discarded patch, scripts, counters and raw pairs. These diagnostics
leave Suite v1 unchanged.

## Revalidating simple-query index readers

Each simple query still parses, resolves names and coerces the new literal.
When the unique index, table, analyzed predicate and projection match,
the connection can reuse Bind's reader registration and validation code.
Each execution acquires fresh readers and keeps its own snapshot. An
unbounded single-column result can use the existing singleton probe.
Multiple physical versions still require normal iterator visibility checks.

The local archive `../pg-ha-artifacts/pg-simple-path.XRdJlz` contains the
previous admission function, scripts and raw logs. In `gsab.log`, alternate
the previous and current functions on one warmed server per key type for
three paired 3,000-read batches each of hits and misses. Each phase uses
the median of the three within-pair CPU reductions. This limits the effect
of large timing swings in the integer batches. Allocation columns give
median decimal MB per batch before and after the change.

| Key | Hit CPU saved | Miss CPU saved | Hit MB | Miss MB |
|---|---:|---:|---:|---:|
| int4 | 13.9% | 16.0% | 36.73 → 30.46 | 36.01 → 30.24 |
| int8 | 6.0% | 5.2% | 37.22 → 30.93 | 36.44 → 30.67 |
| UUID | 12.8% | 10.7% | 37.44 → 31.18 | 36.55 → 30.86 |
| text | 7.9% | 9.5% | 39.24 → 32.82 | 38.73 → 32.57 |
| varchar(127) | 8.2% | 9.0% | 37.77 → 31.76 | 37.26 → 31.57 |

CPU improved in 28/30 pairs. One int8 miss and one varchar hit took longer.

Separate comparisons against C used the frozen 50,000-row point fixture
with three samples per phase (`gspairs.log`). All 30 simple-query pairs
met 3× CPU, peaking at 2.775× on text hits. UUID hit and miss medians
were 2.381× and 2.259×. The prepared int8, pipelined UUID and multibyte
varchar controls passed 17/18 at 3×. One pipelined UUID hit took 3.095×.
Across the 48 pairs only one met 2× CPU. All 48 met 2× RSS growth above
ready, peaking at 1.300×. Absolute peaks reached 199.03 MiB for Lisp and
48.30 MiB for C. These targeted comparisons leave Suite v1 unchanged.

## Random varchar primary-key reads

Run `python3 src/lisp/t/varchar-point-read.py --reference-bin /path/to/pg/bin`
for the idempotency-key workload. The fixture inserts one million unique
URL-safe ASCII keys, 60 to 127 characters long, into a `varchar(127)`
primary key. Each warmed batch checks 20,000 seeded random lookups over
one persistent connection. Hits fetch and verify an integer payload.
Misses use keys generated outside the inserted row domain.

For a shorter comparison use `--rows 50000 --reads 5000 --samples 3
--skip-allocation`. Repeat with `--no-prepared` and with
`--min-length 127 --key-type text`. At 50,000 rows and above the fixture
checks the literal plan and verifies the warmed prepared index probe after
the last measurement. Require successful exit before accepting the JSON.
Precompile the system before starting fresh servers. A compilation peak
before ready remains in Linux's lifetime high-water mark.

On the 50,000-row comparison at `28374ad66ee` with measurement changes,
SBCL 2.6.11.261-e6edfc582 and C 20devel pinned to one CPU, prepared hit
and miss batches took 0.75 and 0.69 s of server CPU versus 0.14 and 0.13 s
for C. Ready, peak and growth were 155.7, 240.2 and 84.5 MiB for Lisp and
14.0, 47.6 and 33.6 MiB for C. The 127-byte text holdout reached 5.47×
and 5.69× C CPU. Unprepared varchar reached 3.40× and 3.08×.

The relation admission check now counts registrations as an upper bound
before building exact ownership sets. Alternating the previous and new
checks in one server for three batches each reduced median allocation per
prepared hit from 24,939 to 23,828 bytes and per miss from 24,060 to 22,947
bytes. CPU did not consistently improve. On a separate allocation profile
Bind accounted for 75% of samples, including 65% in SELECT portal setup.

Reusing a direct parameterized index plan across Binds reduced prepared
varchar allocation to about 15.6 kB per hit and 14.7 kB per miss. The
timing sweep used 0.59 and 0.49 s Lisp CPU against 0.11 s each for C.
The 127-byte text holdout used 0.59 and 0.53 s against 0.10 and 0.09 s.
CPU remains above target. Ready, peak and growth for varchar were 155.7,
229.2 and 73.5 MiB for Lisp and 14.3, 47.9 and 33.6 MiB for C. Text
growth reached 110.4 MiB against 35.3 MiB for C.

For scalar holdouts use the same point-read fixture with `--rows 50000
--reads 3200 --samples 3 --skip-allocation` and each `--key-type` below.
The int8 keys start at 2^62. UUIDs have a dispersed prefix and a unique
row suffix. Each run checks both the literal plan and the prepared cursor.
The historical batches below used process CPU ticks. For short runs with
`--skip-allocation`, use `server_cpu_ns` for both engines. It sums Linux
scheduler runtime across the server threads visible at the end of the
batch. The C backend and Lisp query worker persist across batches. CPU
spent in a thread that exits during the batch is omitted. Compare with
`server_cpu_seconds`, the process counter rounded to clock ticks, and
repeat close results with larger batches. Keep allocation and GC runs
separate since the Lisp allocation probe requests a collection.

| Key | CPU seconds hits / misses, C | CPU seconds hits / misses, Lisp | C ready / peak / growth MiB | Lisp ready / peak / growth MiB |
| --- | --- | --- | --- | --- |
| int4 | 0.09 / 0.08 | 0.35 / 0.32 | 14.5 / 27.8 / 13.3 | 155.6 / 193.0 / 37.4 |
| int8 | 0.06 / 0.06 | 0.34 / 0.33 | 14.2 / 28.0 / 13.8 | 155.7 / 196.0 / 40.4 |
| uuid | 0.08 / 0.08 | 0.34 / 0.30 | 14.4 / 31.6 / 17.2 | 155.7 / 217.1 / 61.4 |

With `--engine lisp --engine-root` pointing to `28374ad66ee`, the int4
and int8 hit batches took 0.45 and 0.50 s and misses took 0.43 and
0.46 s. A separate 500-row UUID check failed to open the equality cursor
before typed UUID parameters were eligible. It passed after the change.

On 2026-12-15 a sweep on CPU 6 used one fresh pair per key type with
`--rows 50000 --reads 3000 --samples 3 --skip-allocation`. CPU ratios
divide median scheduler time for Lisp by the corresponding C median.
Snapshots bracket the batch monitor and include background work in the
Lisp process. RSS uses the lifetime high-water mark including setup.
These are diagnostic results. The three int8 miss batches, for example,
used 298–502 ms of Lisp CPU. Repeat with fresh pairs before qualification.

| Key | CPU ratio hit / miss | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
|---|---|---|---|---|
| int4 | 5.32 / 5.11 | 27.5 / 193.3 | 13.1 / 38.1 | 2.91 |
| int8 | 4.58 / 6.00 | 27.8 / 192.7 | 13.7 / 37.8 | 2.75 |
| UUID | 5.92 / 5.22 | 31.7 / 212.0 | 17.3 / 57.1 | 3.30 |
| varchar(127) | 4.86 / 4.35 | 47.4 / 261.2 | 33.1 / 106.1 | 3.21 |
| 127-byte text | 5.84 / 5.69 | 49.7 / 253.9 | 35.3 / 98.6 | 2.79 |
| unprepared varchar(127) | 3.55 / 3.49 | 47.4 / 247.1 | 33.2 / 92.0 | 2.77 |

Separate int4 allocation probes recorded 13.7 / 13.0 kB per prepared
hit / miss and 22.6 / 21.9 kB unprepared. In the prepared hit profile,
Bind accounted for 49% of allocation samples, including 40% in SELECT
portal initialization. Running the portal slice accounted for 32%.
Unprepared planning alone accounted for 26% of unprepared hit samples.
These percentages include callees and describe allocations, not CPU.

The first allocation profile showed a heap scan for the bound equality.
The planner now uses the existing runtime probe for a compatible
single-column index. Bind values alone cannot prove a partial-index
predicate. In the next profile, decoding internal separator entries
accounted for 32% of sampled allocation. Plain separators are now
compared in place. The equality cursor still includes the child before
the first equal separator, where duplicates can survive a split.

| Prepared batch | Hit median s | Miss median s | Hit peak RSS MiB | Hit allocation per lookup |
| --- | ---: | ---: | ---: | ---: |
| PostgreSQL C 20devel | 2.946 | 2.701 | 153.6 | unavailable |
| Lisp with bind equality probe | 7.758 | 7.244 | 936.9 | 95.1 kB |
| Lisp with in-place separators | 7.176 | 6.972 | 940.1 | 63.1 kB |
| Lisp with one-plan Bind and startup GC cap | 7.662 | 7.082 | 253.8 | 51.0 kB |
| Lisp with binary equality searches | 6.354 | 5.829 | 254.1 | 51.1 kB |

RSS is the C query backend or the whole Lisp server. The startup GC
cap bounds SBCL's allocation interval to 128 MiB and preserves a lower
runtime-selected value. The uncapped interval on the measured build was
about 819 MiB. The one-plan Bind validates the Parse signature against
the execution plan and admits relation readers before capturing the
read-committed snapshot. This preserves the Bind-time view when a
concurrent TRUNCATE holds the relation. With planning tracking enabled,
a completed plan can be counted even if Bind subsequently rejects
the result descriptor or format. No execution is counted in that case.

The final equality cursor binary-searches ordered leaf keys and
internal separators. It includes the preceding child at an equal
internal separator and scans the equal run. A probe of an unused slot
falls back to linear traversal. Each million-row timing used five
samples after warming, with every result checked. The harness confirms
that the prepared query opens an equality index cursor before timing.

Using the faster C baseline above, Lisp hits were 2.16× C elapsed and
1.65× C peak RSS. Misses were 2.16× elapsed and 1.64× peak RSS. Median
server CPU was 3.25 s for Lisp hits and 2.91 s for misses, versus
0.50 s and 0.39 s for C. Lisp allocated 40.3 kB per miss. A second fresh
C run on the shared host measured 4.166 s for hits and 3.910 s for
misses with similar peak RSS. The faster denominator gives the
conservative target comparison.

For holdouts, use `--rows 50000 --reads 3000 --samples 3` with the
options below. Add `--engine lisp --engine-root /path/to/baseline` to
compare an earlier checkout. The unprepared baseline was `a06eadacd44`.
Each table cell reports median elapsed seconds, median server CPU seconds,
and peak RSS MiB. Allocation is Lisp kilobytes per lookup.

| Holdout | Lookups | C elapsed / CPU / RSS | Lisp elapsed / CPU / RSS | Lisp kB |
| --- | --- | ---: | ---: | ---: |
| `--no-prepared` | hits | 0.591 / 0.15 / 40.1 | 1.156 / 0.57 / 229.0 | 43.3 |
| `--no-prepared` | misses | 0.595 / 0.15 / 40.1 | 1.123 / 0.52 / 201.4 | 33.8 |
| `--min-length 60 --max-length 60` | hits | 0.507 / 0.09 / 36.0 | 1.086 / 0.54 / 211.7 | 37.3 |
| `--min-length 60 --max-length 60` | misses | 0.471 / 0.09 / 36.0 | 1.013 / 0.47 / 185.0 | 28.0 |
| `--min-length 127 --max-length 127 --key-type text` | hits | 0.498 / 0.07 / 43.6 | 1.080 / 0.56 / 232.8 | 44.6 |
| `--min-length 127 --max-length 127 --key-type text` | misses | 0.478 / 0.07 / 43.6 | 0.955 / 0.48 / 203.9 | 34.6 |

Unprepared hits went from 66.0 to 43.3 kB per lookup, 294.5 to
229.0 MiB peak RSS, and 0.61 to 0.57 s CPU per batch. The elapsed median
rose from 1.045 to 1.156 s on this shared host. The smaller fixtures
produce a much smaller C backend RSS, so their whole-server RSS ratios
are higher than the primary comparison.

### Extended SELECT output

The frontend can pipeline Bind, Execute and Sync. Small SELECT replies
now share the socket buffer. A frontend that needs a reply before Sync
must send Flush, as described in the [extended query protocol](../../doc/src/sgml/protocol.sgml).
Flush leaves the transaction and portal open. Errors, notices and
PortalSuspended still force pending frames. Large streamed fields retain
their guarded writes. The C differential in
[returning_portals.py](t/interop/returning_portals.py) checks Flush after
Bind and Execute and verifies row order when the third row raises an error.

An alternating trial on CPU 6 used one Lisp server, 50,000 int4 keys and
four 3,000-lookup batches per mode for hits and misses. Median process
write calls per hit fell from four to one and per miss from three to one.
Median server CPU fell from 332 to 302 ms for hits and from 293 to 266 ms
for misses. Elapsed time fell from 830 to 728 ms and 755 to 661 ms.
The installed implementation also recorded 3,000 writes per 3,000 reads
in each of six separate batches. Use the alternating comparison to estimate
the effect of buffering. Separate server runs also reflect host load.

The follow-up sweep repeated the six 50,000-row cases above on CPU 6.
Use a private warmed compiler cache for the benchmark. A concurrent reload
in the statement statistics suite rebuilt files in the original shared
cache and raised int8 ready RSS to 260 MiB. The table uses the complete
rerun with a separate cache. All six Lisp servers started at 155–156 MiB.

| Key | CPU ratio hit / miss | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
|---|---|---|---|---|
| int4 | 3.64 / 3.58 | 27.4 / 193.4 | 13.1 / 37.9 | 2.88 |
| int8 | 4.20 / 3.96 | 27.9 / 194.0 | 13.8 / 38.8 | 2.82 |
| UUID | 4.10 / 4.19 | 31.2 / 211.4 | 17.2 / 55.9 | 3.25 |
| varchar(127) | 4.63 / 4.42 | 47.4 / 238.8 | 33.2 / 83.3 | 2.51 |
| 127-byte text | 3.89 / 4.37 | 49.5 / 255.7 | 35.3 / 100.5 | 2.85 |
| unprepared varchar(127) | 4.06 / 3.81 | 47.6 / 239.6 | 33.3 / 84.0 | 2.53 |

Separate int4 probes still allocated 13.7 / 13.0 kB per prepared hit /
miss and 22.9 / 22.2 kB unprepared. Only the unprepared hits recorded GC
time (3 ms). CPU sampling over 15,000 prepared hits and 15,000 misses
attributed 29–33% to Bind, 26–28% to Execute and about 10% to commit.
SELECT portal initialization accounted for 21–23% of prepared samples
and 32–34% of unprepared samples. These inclusive samples overlap.
Use them to prioritize shared setup costs and confirm each change with
fresh timed pairs.

### Portal binding storage

Each portal now saves its dynamic bindings in one vector. Held portals
can still resume after a reload changes the binding order. In three
30,000-cycle trials, creating an owner, resuming twice and closing it
fell from 2,383 to 1,616 bytes per cycle and from 2.36 to 1.76 µs of
median CPU time.

The alternating int4 trial above measured 13,666 → 12,892 bytes per hit
and 13,042 → 12,269 per miss. Median server CPU per 3,000 lookups
changed from 282.0 to 282.6 ms for hits and 251.6 to 250.2 ms for
misses. The allocation savings carried over to SQL. The CPU changes
were small and went in opposite directions.

The same six cases used one fresh pair each, three timed batches per
outcome and a separate warm compiler cache. These ratios compare each
Lisp server with its paired C server. Use repeated pairs for acceptance.

| Key | CPU ratio hit / miss | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
|---|---|---|---|---|
| int4 | 3.71 / 4.15 | 27.6 / 193.4 | 13.3 / 38.1 | 2.86 |
| int8 | 5.10 / 5.09 | 27.9 / 194.2 | 13.6 / 38.7 | 2.85 |
| UUID | 5.37 / 4.99 | 31.5 / 208.8 | 17.1 / 53.6 | 3.13 |
| varchar(127) | 3.45 / 4.40 | 47.8 / 238.9 | 33.5 / 83.6 | 2.50 |
| 127-byte text | 5.62 / 5.04 | 49.5 / 244.9 | 35.1 / 89.4 | 2.54 |
| unprepared varchar(127) | 3.28 / 3.62 | 48.0 / 246.0 | 33.5 / 90.5 | 2.70 |

Separate int4 probes allocated 12.9 / 12.3 kB per prepared hit / miss
and 22.1 / 21.4 kB unprepared. All four recorded zero milliseconds of GC.

### Plan traversal and XID wraparound

The executor now visits physical nodes directly when retaining tables and
checking index leases. It still validates each scan before deduplicating
leases, including repeated scans of one index. In the alternating prepared
int4 trial this saved about 500 bytes per lookup. CPU varied substantially
between batches. The first run showed faster misses and slower hits, and
both were slower in the second run. Treat this as an allocation improvement
only.

Unprepared int4 reads spent 6–7% of sampled CPU in the wraparound
coordinator. Statement admission now checks the next FullXID before
entering the coordinator. Startup and promotion still check the durable
marker. Every statement checks the pending and failure flags. Allocation
rechecks the boundary under the XID lock, as in
[GetNewTransactionId](../backend/access/transam/varsup.c). An unexpected
marker placed on disk during normal operation away from the boundary
will no longer be discovered by an ordinary statement.

Two alternating trials used separate Lisp servers, each with 50,000 int4
keys. Each batch ran 3,000 unprepared lookups. The table shows median
server CPU in ms before and after the boundary check. Allocations dropped
by 1.36–1.39 kB per lookup.

| CPU | Batches per mode and outcome | Hits before / after | Misses before / after |
|---|---|---|---|
| 6 | 4 | 435.6 / 403.6 | 420.6 / 388.7 |
| 8 | 8 | 477.8 / 439.4 | 431.4 / 383.4 |

Separate allocation probes measured 12.5 / 11.8 kB per prepared hit /
miss and 20.3 / 19.6 kB unprepared, with zero recorded GC milliseconds.
The six-case sweep below includes both changes, one fresh pair per case,
with the same settings as the previous sweep.

| Key | CPU ratio hit / miss | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
|---|---|---|---|---|
| int4 | 3.54 / 3.72 | 27.6 / 193.2 | 13.3 / 38.0 | 2.86 |
| int8 | 4.53 / 4.70 | 27.9 / 192.9 | 13.6 / 37.7 | 2.78 |
| UUID | 4.24 / 4.20 | 31.4 / 218.6 | 17.1 / 63.5 | 3.72 |
| varchar(127) | 3.55 / 1.77 | 47.6 / 255.0 | 33.3 / 99.5 | 2.99 |
| 127-byte text | 4.63 / 4.10 | 49.5 / 267.6 | 35.0 / 112.3 | 3.20 |
| unprepared varchar(127) | 3.88 / 2.73 | 47.7 / 240.0 | 33.4 / 84.7 | 2.53 |

The low varchar miss ratios reflect unusually high C medians of 160 ms
prepared and 171 ms unprepared. The preceding sweep recorded 68 and
113 ms. Neither miss result establishes a consistent pass.

An additional fresh pair for each memory outlier sampled the process
high-water mark immediately before ANALYZE, after ANALYZE and after
the timed reads. The count check after ANALYZE did not raise either
engine's peak. All sizes below are MiB.

| Key and engine | Ready RSS | Peak after inserts | After ANALYZE | After reads | Growth |
|---|---|---|---|---|---|
| UUID C | 14.17 | 26.39 | 31.48 | 31.48 | 17.31 |
| UUID Lisp | 155.25 | 209.86 | 209.92 | 212.39 | 57.14 |
| 127-byte text C | 14.36 | 40.81 | 49.31 | 49.31 | 34.95 |
| 127-byte text Lisp | 155.34 | 261.04 | 261.11 | 267.70 | 112.36 |

By the end of the 100 batches of 500 inserts, Lisp had already reached
96% of its final UUID growth and 94% of its text growth. Both exceeded
three times C's **final** growth before the first lookup.

### Multirow VALUES and unique indexes

The point-read fixture inserts 500 rows per statement. Integer keys
increase, so a single empty-range check can admit an entire chunk.
The shuffled UUID and string keys usually require a uniqueness probe per
row. A clean leaf fetched for that check often becomes stale on the very
next write. Multirow VALUES now reuses private leaf space across probes.
Clean roots still enter the page cache. Each probe checks the current
page version and nested probes have independent buffers.

To separate insert allocations from query timing, seed 45,000 rows as
usual and wrap the last ten INSERT statements in
[workload-memory.py](t/workload-memory.py)'s `measure` with allocation
profiling enabled. Check the final count outside the measurement. The
collection before sampling changes the RSS baseline, so use fresh
uninstrumented servers for the memory comparison.

| Key | Bytes allocated per inserted row before / after | Reduction |
|---|---|---|
| int4 | 2,646 / 2,638 | 0.3% |
| int8 | 2,881 / 2,881 | 0.0% |
| UUID | 15,925 / 12,830 | 19.4% |
| varchar(127) | 26,604 / 20,283 | 23.8% |
| 127-byte text | 29,030 / 22,302 | 23.2% |

Using retired dirty pages for writable index reads as well saved no
additional allocation. It left fewer retired buffers for heap inserts.

The six-case sweep ran on CPU 6, with two more fresh pairs each for UUID
and text on CPU 8. Each pair used 50,000 rows and three batches of 3,000
lookups per outcome, with allocation sampling disabled. The table shows
the range of per-pair results where repeated.

| Key | CPU ratio hit / miss | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
|---|---|---|---|---|
| int4 | 3.82 / 3.64 | 27.6 / 193.5 | 13.4 / 38.3 | 2.85 |
| int8 | 3.52 / 3.96 | 28.1 / 193.0 | 13.7 / 37.7 | 2.76 |
| UUID | 3.54–4.20 / 3.39–4.11 | 31.4–31.6 / 205.9–206.7 | 17.1–17.3 / 51.0–51.4 | 2.948–2.999 |
| varchar(127) | 3.30 / 2.99 | 47.6 / 222.3 | 33.3 / 67.0 | 2.01 |
| 127-byte text | 2.46–4.60 / 2.20–4.62 | 49.5–49.9 / 224.7–224.9 | 35.2–35.4 / 69.4–69.6 | 1.96–1.98 |
| unprepared varchar(127) | 2.69 / 2.59 | 47.6 / 227.7 | 33.4 / 72.5 | 2.17 |

All ten pairs met the RSS target. The closest UUID pair had only 16 KiB
of headroom. Keep it in the regression set. The workspace affects seed
insertion. Lookup CPU is still above target on repeated runs.

### Prepared relation checks at Bind

Prepared statements retain a relation definition because DDL can change
a column on the same table object. Bind now compares each column with its
saved representation using the catalog codec's encoding and default rules.
It still checks the visible relation's identity. Each connection also
retains the effective search path until the session setting changes.
These checks serve the same purpose as PostgreSQL's `RevalidateCachedQuery`
in [plancache.c](../backend/utils/cache/plancache.c).

On one server, four alternating batches per implementation and outcome
used 3,000 prepared int4 reads each. Median allocation per hit fell from
12,400 to 11,094 bytes and per miss from 11,778 to 10,476 bytes. Median
server CPU per batch fell from 316.6 to 309.5 ms for hits and from 279.7
to 265.0 ms for misses. The first hit batch took 529 ms of CPU before
the change and 526 ms after. Treat small CPU differences as provisional.

The fresh C and Lisp pairs used the same 50,000 rows, three samples per
outcome and CPU affinity as the multirow VALUES sweep above. These ratios
compare the two engines. Independent verification ran on separate cores
during the sweep.

| Key | CPU ratio hit / miss | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
|---|---|---|---|---|
| int4 | 4.72 / 4.65 | 27.4 / 193.7 | 13.2 / 38.4 | 2.91 |
| int8 | 3.87 / 5.13 | 27.9 / 193.7 | 13.8 / 38.5 | 2.80 |
| UUID | 3.31 / 4.04 | 31.6 / 207.1 | 17.1 / 51.9 | 3.03 |
| varchar(127) | 5.02 / 3.84 | 47.8 / 220.1 | 33.3 / 64.8 | 1.94 |
| 127-byte text | 3.57 / 3.78 | 49.9 / 224.5 | 35.4 / 69.1 | 1.95 |
| unprepared varchar(127) | 3.13 / 2.46 | 47.6 / 230.1 | 33.3 / 74.9 | 2.25 |

Two more UUID pairs on CPU 8 reached 2.83× and 3.01× growth. C peaked
at 31.7 and 31.5 MiB, Lisp at 204.2 and 206.8 MiB. Hit and miss CPU
ratios were 2.48 / 3.05 and 4.47 / 4.36. UUID growth exceeded 3× in
two of the three pairs, so it remains open alongside lookup CPU.

Separate phase measurements on CPU 8 sampled the process high-water
mark after loading, ANALYZE and the count check, then after each batch.
The first 3,000 warmup reads raised the Lisp peak in all three pairs.
It stayed flat through the last timed miss batch. C reached its peak
during setup. The later control connection for plan verification is
outside this measurement.

| Key | Lisp growth after setup / warmup MiB | C growth MiB | Peak MiB C / Lisp |
|---|---|---|---|
| UUID | 48.4 / 53.0 | 17.3 | 31.4 / 208.2 |
| UUID repeat | 48.0 / 52.2 | 17.1 | 31.5 / 207.4 |
| int4 | 34.7 / 38.1 | 13.1 | 27.5 / 193.6 |

### Reload and shutdown notifications

A 500-row prepared int4 run under `strace -f -c` grew from 100 to
1,100 reads per batch, with one timed batch per outcome. Including
warmup and result checks, that adds 5,000 lookups. The increase in
futex calls across client and server fell from 80,472 to 25,468.
A separate thread trace found 11 broadcasts per lookup on the admission
queue that woke no threads. As in PostgreSQL's
[ConditionVariableBroadcast](../backend/storage/lmgr/condition_variable.c),
skip unneeded wakeups. Here the admission mutex protects the check.
Only a closed gate waits for changes to active work. Parking, cancellation
and gate transitions keep their own notifications.

Eight alternating batches per implementation and outcome measured these
median CPU times in milliseconds per 3,000 prepared reads. Each key used
one Lisp server with 50,000 rows. Allocation changed by less than 1%.
UUID misses were slightly slower.

| Key | Hit before / after | Miss before / after |
|---|---|---|
| int4 | 284.3 / 278.3 | 261.0 / 248.6 |
| UUID | 295.0 / 288.2 | 249.1 / 252.1 |

Fresh pairs on CPU 6 used three samples per outcome, 50,000 rows and
3,000 lookups per sample. Independent tests ran on other cores.
Single-pair ratios varied more than the alternating measurements.

| Key | CPU ratio hit / miss | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
|---|---|---|---|---|
| int4 | 3.10 / 2.96 | 27.6 / 193.8 | 13.2 / 38.5 | 2.91 |
| int8 | 3.87 / 4.64 | 27.9 / 194.1 | 13.7 / 38.6 | 2.81 |
| UUID | 4.52 / 3.99 | 31.4 / 206.8 | 17.0 / 51.5 | 3.03 |
| varchar(127) | 4.59 / 4.04 | 47.8 / 226.8 | 33.4 / 71.4 | 2.14 |
| 127-byte text | 4.44 / 4.19 | 49.3 / 224.4 | 35.1 / 68.9 | 1.97 |
| unprepared varchar(127) | 3.30 / 5.40 | 47.6 / 221.6 | 33.4 / 66.2 | 1.98 |

Before the notification change, a separate cache probe saw UUID grow
from 323 clean pages after setup to 512 at 500 reads. RSS stayed flat
through 1,500 reads. The next 1,500 reads added 4.7 MiB while GC time
advanced and the cache stayed at 512 pages. Int4 grew from 356 to 360
pages between 500 and 1,500 reads while RSS rose 3.1 MiB and GC time
advanced. Cache occupancy alone does not explain the extra memory.

An exploratory change skipped a preliminary admission wait when the
gate looked open. It saved about 195 bytes per lookup but changed int4
CPU by less than 2% in opposite directions. Keep the existing wait.

To separate backend work from round trips, a diagnostic client also
sent 32 complete Bind/Execute/Sync sequences together. Each query kept
its own transaction and response check. For 3,000 int4 hits, median
server CPU fell from 57.9 to 16.4 ms in C and 304.6 to 101.3 ms in Lisp.
For misses it fell from 51.9 to 10.7 ms and from 361.1 to 84.1 ms.
One backend thread accounted for over 99% of Lisp CPU in every sample.
In separate profiles of 60,000 pipelined reads per outcome, portal
initialization accounted for 26–27% of CPU samples, iterator creation
about 5%, and commit 13–15%, including 7–8% in portal cleanup.
Keep the single-request workload as the performance gate.

### Session settings and portal creation

Transactions now save the settings table before the first change. Like
[push_old_value and AtEOXact_GUC](../backend/utils/misc/guc.c), transaction
end skips restoration work when there are no saved settings. Lisp saves
the whole table on that first write. It still refreshes the activity name
after configuration reload. Extended Bind captures parameters and formats
directly in each portal's saved context.

Two alternating trials used 50,000 rows and eight batches of 3,000
prepared lookups per implementation and outcome. The UUID session also
held 32 custom settings. Every setting retained its value after the trial.
The table reports median allocation per lookup and server CPU per batch.

| Session | Outcome | Bytes before / after | CPU ms before / after |
|---|---|---|---|
| int4 | hit | 11,089 / 10,271 | 270.0 / 258.6 |
| int4 | miss | 10,477 / 9,657 | 239.7 / 235.0 |
| UUID with extra settings | hit | 19,709 / 11,251 | 348.2 / 321.2 |
| UUID with extra settings | miss | 18,985 / 10,533 | 254.2 / 259.6 |

A failing multi-statement packet exposed a separate rollback bug.
A statement could abort the implicit transaction and clear its block flag
before packet cleanup restored the settings table. The packet now finishes
that undo when the backend has already returned to idle. The two error
paths, explicit rollback, a commit between packet segments and savepoint
restoration matched C over the wire.

The following fresh pairs used ordinary settings, CPU 6 and the same
sample sizes as the preceding sweep. The alternating trials above isolate
the settings and portal changes. These pairs also include the rollback
fix. Client parity and transaction tests ran concurrently on separate cores.

| Key | CPU ratio hit / miss | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
|---|---|---|---|---|
| int4 | 3.98 / 3.97 | 27.5 / 193.9 | 13.2 / 38.5 | 2.91 |
| int8 | 4.75 / 4.53 | 27.8 / 193.1 | 13.6 / 37.7 | 2.78 |
| UUID | 5.57 / 4.66 | 31.5 / 207.2 | 17.2 / 51.8 | 3.01 |
| varchar(127) | 3.81 / 3.67 | 47.6 / 226.4 | 33.3 / 70.9 | 2.13 |
| 127-byte text | 3.18 / 3.53 | 49.7 / 228.5 | 35.4 / 73.2 | 2.07 |
| unprepared varchar(127) | 2.92 / 2.73 | 47.8 / 222.6 | 33.4 / 67.1 | 2.01 |

Only unprepared varchar met both targets for hits and misses in this
sweep. The earlier unprepared run exceeded 3× CPU, so keep it in the
holdouts. UUID growth remains just over the target.

### Rebinding a single-table scan

Twenty warm int4 Binds walked the plan for expression subqueries 20 times
and opened 100 iterators across their executions. A reused parameter scan
already excludes subqueries and other tables. Bind now retains the one
registered table directly, so closing another portal cannot let
[TRUNCATE](../backend/commands/tablecmds.c) replace it. Execute still
checks the index handles. Bind also applies the zero, one or per-column
format codes in one pass as in [PortalSetResultFormat](../backend/tcop/pquery.c).

With the same eight alternating batches per outcome and ordinary settings,
median int4 CPU fell from 269 to 262 ms for hits and 243 to 236 ms for
misses. UUID hits fell from 285 to 275 ms, but misses rose from 250 to
259 ms. Both types saved about 120–140 bytes per lookup.

Fresh C and Lisp pairs used 50,000 rows, three samples of 3,000 lookups
per outcome and CPU 6. Other tests ran on separate cores. Each repeat
used fresh servers. The CPU columns compare medians.

| Key | CPU ratio hit / miss | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
|---|---|---|---|---|
| int4 | 2.96 / 1.63 | 27.6 / 193.5 | 13.4 / 38.9 | 2.89 |
| int4 repeat | 2.91 / 2.74 | 27.4 / 193.5 | 13.2 / 37.9 | 2.87 |
| int8 | 3.50 / 3.18 | 27.9 / 193.0 | 13.8 / 37.8 | 2.73 |
| UUID | 3.95 / 1.65 | 31.5 / 203.3 | 17.3 / 48.7 | 2.81 |
| UUID repeat | 3.58 / 3.50 | 31.4 / 205.8 | 17.1 / 50.6 | 2.95 |
| varchar(127) | 3.72 / 3.21 | 47.6 / 220.8 | 33.3 / 65.9 | 1.98 |
| 127-byte text | 5.38 / 3.72 | 49.3 / 227.5 | 35.1 / 72.4 | 2.06 |
| unprepared varchar(127) | 3.002 / 3.12 | 47.4 / 223.2 | 33.2 / 68.1 | 2.05 |

All eight pairs met the growth target. Only int4 met both CPU targets.
The unusually low first miss ratios depended on slow C samples. Median
C miss CPU changed from 154 to 108 ms for int4 and 174 to 86 ms for
UUID. Lisp changed from 251 to 296 ms and 287 to 300 ms respectively.
Keep both cases in the sweep.

### Reusing the reader list at Bind

Prepared scans retain the admitted relation description and the heap,
index and optional TOAST file numbers. As in
[CheckCachedPlan](../backend/utils/cache/plancache.c), each Bind still
acquires readers and checks validity on both sides of acquisition.
The registration path borrows small distinct lists and takes private
copies before waiting. A live probe changed a cached file number before
registration and again between registration and revalidation. Both
cases rebuilt the plan for int4 and text. Unchanged scans were reused.

The DO2 comparison alternated the old and new Bind paths within one
server, then reversed trial and type order in fresh servers. Each
version had eight timed batches of 32,768 depth-32 reads per outcome.
Values below use medians for hits and misses separately.

| Type | Bytes saved per hit / miss | Server CPU change hit / miss |
| --- | ---: | ---: |
| int4 | 64 / 63 | −0.37% / −0.36% |
| int8 | 63 / 65 | −2.91% / −0.94% |
| UUID | 62 / 63 | +1.92% / +0.77% |
| varchar(127) | 62 / 65 | −1.20% / −0.10% |
| text | 272 / 273 | −0.37% / −0.51% |

Fresh paired runs against C passed 171/216 CPU comparisons at 3×,
down from 178. Pipeline passes held at 39/60 and joins held at 79/96.
Serial passes fell from 60/60 to 53/60, including six misses of the
target for int8. Median serial int8 hit CPU moved from 24.20 to 21.26 µs
for C and 60.42 to 65.53 µs for Lisp. In a separate alternating serial
run, int8 hit and miss CPU fell 0.45% and 2.34%. The CPU loss in the
paired runs did not reproduce consistently. All 216 growth comparisons
met 2×. Independent maxima for ready / peak / growth in MiB were
14.50 / 49.69 / 35.37 for C and 154.20 / 204.00 / 49.95 for Lisp.

Use a fresh image when moving to this scan layout. Two same-layout
code reloads retained the prepared statements and rebuilt their scans.
All plans matched across versions. Strict compilation, 1,004 unit
tests, 1,177 legacy checks, 96 physical tests, 6,206-row crash replay
and 21 integration jobs passed. Scripts, timing, plans and allocation
records are in `pg-bind.oeIyvD`.

### Reusing the first portal row buffer

The December 17 run in `pg-ha-artifacts/pg-execute.eN67N0` compares the
same source snapshot with and without `dp3.patch`. Following PostgreSQL's
`pq_beginmessage_reuse` in `src/backend/access/common/printtup.c`, the
first and bounded portal rows borrow idle backend scratch through the
write. Nested sends keep their own storage. A buffered small binary row
now honors a false flush request and may wait for the next protocol flush.
The ordinary and explicit Flush-before-Sync comparisons each matched C
on 132 cases and 207 rows.

An instrumented trial over 40,960 hits per key type put the median
DataRow send at 508 ns before and 249 ns with reuse. In the final
same-server ABBA BAAB comparison, median hit allocations fell by
239–242 bytes. CPU fell by 1.57% for int4, 4.22% for int8, 0.04% for
UUID, 3.54% for varchar(127) and 1.62% for text. Misses allocated the
same bytes and CPU varied from −0.32% to +3.65%.

The first trial rendered 8 KiB text arrays and records twice. Skipping
all composite batching added 223 bytes per small row. Restricting the
guard to immediate sends restored the original wire hashes and allocation
rates of 376 and 328 bytes per row over 8,192 rows. CPU measured 782 and
534 ns per row versus 750 and 528 before. The large single-row probes
rendered once each at Execute limits zero and one.

| Paired workload | CPU ≤3× before | CPU ≤3× after | CPU ≤2× after | Worst CPU after | Worst RSS growth ratio after |
|---|---:|---:|---:|---:|---:|
| Pipelined payload | 31/60 | 31/60 | 3/60 | 4.07× | 1.44× |
| Serial payload | 55/60 | 58/60 | 2/60 | 3.13× | 1.19× |
| Original joins | 41/48 | 40/48 | 0/48 | 3.56× | 0.70× |
| Additional joins | 36/48 | 40/48 | 1/48 | 4.45× | 0.62× |
| Independent pipelined key and payload | 18/60 | 22/60 | 0/60 | 4.00× | 1.21× |

Each case has six pairs across forward and reverse runs. All 64 join
plans matched. The two-column check compares the same index and conditions,
ignoring C's sampled width estimate. Across the final samples including
join controls, independent maxima for ready, absolute peak and growth in
MiB were 14.50 / 49.46 / 35.30 for C and 154.19 / 204.68 / 50.62 for
Lisp. Ratios use each pair's own ready subtraction.

The two-column int4 and int8 hits took 3.13× and 3.21× by ratio of
medians. Their misses took 3.18× and 3.32×. Parameterized index joins
still took 3.35× and repeated text joins 3.56×. The 3× CPU target
remains open. The final snapshot passed 1,006 unit cases, 163 legacy
cases with 1,177 checks, 96 physical cases, 21 integration jobs and
shuffled crash replay of 6,206 rows. The 12 GiB noswap tmpfs was torn
down after archiving logs, scripts, patches and timings (5.6 MiB).

### Dispatching validated extended frames

The December 17 snapshot in `pg-ha-artifacts/pg-frame.KIiOxB` compares
the saved baseline and `dq2.patch`. PostgreSQL reads Bind fields directly
from the message in `src/backend/tcop/postgres.c` (`exec_bind_message`).
The Lisp parser now passes the complete operation to a synchronous
receiver. SBCL can stack-allocate the fixed-length argument list. Names,
OID lists and Bind ranges retain their own lifetimes. Spool verification
is unchanged. The callback parser has a distinct name so a handler already
waiting for admission can resume through its existing function after reload.

The same-server ABBA BAAB comparison (`dq2swap.sh`) saved 143–145 bytes
per read for both hits and misses across int4, int8, UUID, varchar(127)
and text. CPU shifts ranged from −4.07% to +2.25%. Reversing the order
and projecting the key as well (`dq2keys.sh`) saved 143–146 bytes, with
CPU shifts from −1.15% to +1.84%. The earlier `dq2key.sh` attempt used
the one-column verifier in its timed loop and was excluded. The allocation
saving reproduced across projections. CPU did not improve consistently.

| Six pairs per case | CPU ≤3× before | CPU ≤3× after | CPU ≤2× after | Worst CPU after | Worst RSS growth ratio after |
|---|---:|---:|---:|---:|---:|
| Pipelined payload | 44/60 | 45/60 | 1/60 | 4.63× | 1.44× |
| Serial payload | 46/60 | 60/60 | 2/60 | 2.91× | 1.20× |
| Original joins | 39/48 | 40/48 | 1/48 | 3.56× | 0.69× |
| Additional joins | 39/48 | 38/48 | 3/48 | 4.93× | 0.58× |
| Independent pipelined key and payload | 26/60 | 20/60 | 0/60 | 3.76× | 1.25× |

The 64 join plans matched. The two-column plan comparison ignores C's
sampled width estimate. Across final samples including join controls,
independent ready, absolute peak and growth maxima were 14.50 / 49.48 /
35.30 MiB for C and 154.20 / 204.75 / 50.75 MiB for Lisp. All growth
ratios use each engine's own ready subtraction. Two-column int4 and int8
hit ratios of medians were 3.30× and 3.40×. Misses took 3.26× and 3.41×.
For the next CPU pass, the instrumented baseline averaged 586 ns for
statement start, 462 ns for prepared dependency validation and 653 ns
for owner close. These include probe overhead.

All 1,008 unit cases, 1,177 checks in 163 legacy cases, 96 physical cases
and 21 integration jobs passed. The ordinary and explicit Flush comparisons
each matched C on 132 cases and 207 rows. Crash replay verified 6,206
shuffled rows. The 4 GiB noswap tmpfs was torn down after archiving
3.3 MiB of scripts, patches, logs and timings.

### Checking wraparound once at snapshot capture

The December 17 run in `pg-ha-artifacts/pg-owner.8n8UDv` compares the
saved baseline with `dr2.patch`. PostgreSQL's `GetSnapshotDataReuse`
checks transaction completions under ProcArrayLock. Lisp still settles
WAL and registers a fresh horizon. A backend with a real or virtual XID
cannot coordinate wraparound. An active read-committed transaction
taking a new statement snapshot without advancing the command can check
for failure just once under the capture mutex. Other paths keep their
early check. Two synchronous callbacks now have dynamic extent.

In six measurements of 200,000 acquisitions and releases per variant,
median CPU fell from 465 to 375 ns per cycle. Removing the duplicate
check alone took 384 ns. Stack allocation alone took 454 ns and reduced
allocation from 160 to 96 bytes. The single-column and two-column
same-server trials saved 63–66 bytes per read across five key types.
CPU fell in six of ten single-column and eight of ten two-column cases.
The serial and join results below still vary across fresh processes.

| Six pairs per case | CPU ≤3× before | CPU ≤3× after | CPU ≤2× after | Worst CPU after | Worst RSS growth ratio after |
|---|---:|---:|---:|---:|---:|
| Pipelined payload | 26/60 | 33/60 | 2/60 | 4.35× | 1.42× |
| Serial payload | 55/60 | 53/60 | 10/60 | 3.18× | 1.20× |
| Original joins | 40/48 | 40/48 | 0/48 | 3.54× | 0.69× |
| Additional joins | 41/48 | 37/48 | 4/48 | 4.65× | 0.59× |
| Independent pipelined key and payload | 19/60 | 31/60 | 0/60 | 3.54× | 1.20× |

The first two-column baseline started with a cold compiler cache. Its
first Lisp process reached 223.45 MiB ready, 336.39 MiB peak and
112.95 MiB growth. Including it yielded 14/60 CPU and 54/60 growth
passes. The table uses the complete forward repeat with a warm compiler
cache (`drwarm.sh`) and the original reverse run. Both series are saved.
Across final read and join samples including controls, independent ready,
peak and growth maxima were 14.50 / 49.68 / 35.36 MiB for C and
154.25 / 204.01 / 49.98 MiB for Lisp. Ratios use each pair's own ready
subtraction. All 64 join plans matched. The two-column plan comparison
ignores C's sampled width estimate. Two-column int8 hit and miss ratios
of medians were 3.31× and 3.35×. Parameterized index joins reached 3.39×
and repeated text joins 3.62×.

The separate `dr2storage.sh` sweep used three fresh pairs per case,
alternating engine order on CPU 6 with clients on CPU 10. The allocation
run was separate. Each containment case performed 400 scans of 2,048
rows. Rewrites converted 36,000 keys and verified aggregates, index
selection and a point lookup. Catalog cases ran 100 cycles each.

| Workload | Pairs meeting both 3× targets | Worst CPU | Worst RSS growth | Peak MiB C / Lisp |
|---|---:|---:|---:|---:|
| Integer arrays including nullable int2 | 9/9 | 2.44× | 0.52× | 19.08 / 156.26 |
| ALTER TYPE including shuffled input | 9/9 | 2.55× | 0.56× | 29.87 / 162.64 |
| Catalog including rollback and constraints | 15/15 | 1.82× | 0.70× | 25.51 / 161.58 |

The archive includes per-case CPU, wall time, ready RSS, peak, growth,
allocations and GC CPU in `storage.txt`. All 1,010 unit cases, 1,177
legacy checks, 96 physical cases and 21 integration jobs passed. Both
ordinary and explicit Flush comparisons matched C in 132 cases and 207
rows each. Crash replay verified 6,206 shuffled rows. Teardown of the
4 GiB noswap tmpfs left a 3.6 MiB archive.

### Repeated LATERAL equality probes

The first dependent join can amortize heap and index page visits over
the referenced base table's row estimate. This follows `cost_index` and
`genericcostestimate` with the planner's existing bounded distinct-page
estimate. Every probe still pays B-tree descent and tuple CPU. A parent
WHERE or LIMIT, an earlier join, a virtual source, deeper references,
multiple terms, ordered paths and relations exceeding the clean cache
budget retain the original pricing. Use a fresh Lisp image for the
changed scan range layout.

The paired run in `pg-join.pJlIsG` used both engine orders, three timed
samples per order and separate join allocation controls. DS is the
baseline and DS3 the candidate. Each row counts individual pairs.
Peak and growth are separate maxima in MiB across candidate samples,
including the join allocation controls.

| Workload | CPU ≤3× before → after | CPU ≤2× after | Growth ≤3× / ≤2× | Peak C / Lisp | Growth C / Lisp |
|---|---:|---:|---:|---:|---:|
| Four join suites | 108 → 169 / 192 | 39 | 192 / 186 | 29.16 / 168.51 | 15.12 / 14.67 |
| Point reads at depth 32 | 40 → 48 / 60 | 0 | 60 / 60 | 49.55 / 203.83 | 35.36 / 49.87 |
| Point reads at depth 1 with multibyte strings | 55 → 58 / 60 | 6 | 60 / 60 | 44.30 / 191.86 | 29.98 / 38.00 |
| Two-column reads | 19 → 20 / 60 | 2 | 60 / 60 | 44.24 / 189.78 | 30.06 / 35.82 |

Only the inner Lisp scan changed on 13 of 32 join cases, counting
repeated controls separately. The tiny integer case stopped the first
reverse run before timing because the harness required a sequential
scan. Both orders then required the named index. The SQL differential
also verifies sequential scans for single, filtered and limited inputs.
In the mixed-script suite, median Lisp CPU per query fell from 1.973 to
0.963 ms for repeated text and 1.080 to 0.659 ms for UUID. Mean allocated
bytes fell from 1,263,741 to 711,568 and 359,611 to 175,993 respectively.
Unique emoji keys still cost 4.33× C and the direct parameterized join
3.33×. Point plans were unchanged. Two-column int8 hit and miss CPU rose
from 15.21 / 12.00 to 17.06 / 13.37 µs, so remeasure before attributing
any point-read change to the planner.

The strict build, 1,011 selected unit tests, 96 physical tests, 21
integration jobs including shutdown and 6,206 shuffled crash-replay rows
passed. The 4 GiB noswap tmpfs was torn down after archiving the scripts,
plans, timing and allocation measurements (3.5 MiB including checksums).

### Reusing a prepared reader for multiple columns

The December 17 run in `pg-ha-artifacts/pg-read.u0BqtV` compares the
saved baseline with `dt2.patch`. Like PostgreSQL's
[ExecReScanIndexScan](../backend/executor/nodeIndexscan.c), the reader
retains invariant scan metadata and reads the current parameter on each
probe. The existing column projector accepts repeated and reordered
columns. Wider projections retain the source environment in the ordinary
Project result and require a fresh scan row. The single-column wire
consumer can still borrow scratch. Residual filters, expressions and
out-of-range keys keep their existing execution paths.

In one live process per type, eight alternating trials of 32,768 reads
per outcome saved 143–146 bytes per miss, 254–256 bytes per fixed-width
hit and 175–177 bytes per text or varchar hit. Median miss CPU fell
4.4–5.8%. Integer hit timings varied widely, including an int8 baseline
batch at 41.6 µs per lookup. Fresh processes gave mixed results. For
two-column int8, Lisp median hit CPU rose from 15.73 to 15.89 µs and
miss CPU fell from 12.78 to 12.26 µs. C fell from 5.65 to 4.88 µs and
4.30 to 3.70 µs respectively.

Each case has three timed pairs in each engine order. The three-column
holdout selected payload, key and payload again from 24,000 rows with
ASCII strings at depth 7, with 4,096 reads per sample. The two-column
suite selected key and payload from 50,000 rows with multibyte strings
at depth 32, with 8,192 reads per sample. Plans matched across revisions.
The table reports separate maxima in MiB, including allocation controls
for joins. Each growth ratio uses the paired servers' own ready readings.

| Workload | CPU ≤3× before → after | CPU ≤2× after | Worst CPU | Worst growth ratio | Peak C / Lisp | Growth C / Lisp |
|---|---:|---:|---:|---:|---:|---:|
| Two columns | 32 → 36 / 60 | 0 | 4.14× | 1.21× | 44.11 / 189.88 | 29.73 / 35.75 |
| Three columns | 56 → 58 / 60 | 2 | 3.16× | 0.86× | 35.16 / 171.91 | 20.84 / 17.75 |
| Payload at depth 32 | 42 → 46 / 60 | 0 | 3.39× | 1.45× | 49.67 / 205.14 | 35.30 / 51.00 |
| Payload at depth 1 | 59 → 58 / 60 | 3 | 3.06× | 1.20× | 44.27 / 189.65 | 30.05 / 35.57 |
| Two join suites | 87 → 85 / 96 | 18 | 3.79× | 0.66× | 23.66 / 160.38 | 9.54 / 6.54 |

All 336 met 2× growth. CPU passes rose from 276 to 283 at 3×.
The strict build, 1,011 selected unit tests, 1,177 legacy checks,
96 physical tests and 21 integration jobs passed. The portal test
suspended a warm projection across NULL, overflow and alternate keys.
Replay verified 6,206 shuffled rows. Ordinary and explicit Flush runs
each matched C on 132 cases and 207 rows. A nested shell wrapper aborted
before the first reverse three-column measurement. The corrected run
used the original workload body. The archive retains that failed script,
the measured scripts and checksums (3.3 MiB after tmpfs teardown).

### Reporting settings after changes

The December 17 run in `pg-ha-artifacts/pg-bind.SHqxwL` compares the
saved baseline with `du3.patch`. Across 5,216 CPU samples from two-column
int8, UUID and text probes, 98 included session parameter reporting.
Like [ReportChangedGUCOptions](../backend/utils/misc/guc.c), Lisp checks
for changes before ReadyForQuery. Session writes and restoration clear
the last checked descriptor table. Replacing the table on reload also
triggers a check. Suppressed output leaves the check pending. The
application name still follows the installed configuration at every
boundary. Sync and explicit Flush retain their existing wire behavior.

Use a fresh image for the changed backend layout. Savepoints now accept
only the vector captured by the current transaction code. The retired
list reader served only savepoints from an earlier version.

Eight alternating trials of 32,768 reads per outcome in one server per
type compared the old and new reporting functions. Median CPU fell in
all ten cases, by 0.9–3.6%. Allocation differed by at most one byte per
read after rounding. Fresh processes used the preceding point and join
workloads in both engine orders. The table counts individual CPU pairs.
Peak and growth are separate maxima in MiB, including join allocation
controls. Each ratio uses growth from each server's own ready baseline.

| Workload | CPU ≤3× before → after | CPU ≤2× after | Worst CPU | Worst growth ratio | Peak C / Lisp | Growth C / Lisp |
|---|---:|---:|---:|---:|---:|---:|
| Payload at depth 32 | 34 → 47 / 60 | 3 | 3.55× | 1.44× | 49.86 / 204.91 | 35.37 / 50.89 |
| Payload at depth 1 | 54 → 52 / 60 | 8 | 3.34× | 1.21× | 44.46 / 190.36 | 30.13 / 36.15 |
| Two columns | 45 → 49 / 60 | 0 | 3.45× | 1.20× | 44.28 / 189.87 | 29.96 / 35.81 |
| Three columns | 59 → 58 / 60 | 0 | 3.22× | 0.86× | 35.15 / 171.88 | 20.93 / 17.87 |
| Two join suites | 82 → 87 / 96 | 19 | 3.82× | 0.69× | 23.69 / 160.77 | 9.56 / 6.71 |

All 336 met 2× growth. CPU passes rose from 274 to 293 at 3×.
Plans matched. The serial and three-column controls lost passes, and
two-column int8 miss CPU rose from 11.55 to 11.67 µs while C fell from
3.95 to 3.79 µs. The direct parameterized join still missed all six
pairs. The strict build, 1,011 selected unit tests, 1,177 legacy checks,
96 physical tests and 21 integration jobs passed. The wire comparison
included TimeZone across savepoints and LOCAL commit, DateStyle on
abort, and a live application name reload. Replay verified 6,206 shuffled
rows. Ordinary and explicit Flush each matched 132 cases and 207 rows.
After teardown of the 4 GiB noswap tmpfs the archive occupied 3.7 MiB.

### Reuse closed equality probes

Archive `pg-btree.j6Bnpn` contains both engine orders, the source delta
in `dv2.patch`, same-server trials and timing records. Like
[btrescan](../backend/access/nbtree/nbtree.c), each new probe drops the
old traversal state. Only a closed equality rescan under a borrowed
lease can donate its private cursor and scan. Opening checks the current
lease again. The old iterator stays closed. Detached scans keep their
spool. Start a fresh Lisp image for the changed iterator state layout.

The leaf callback now has dynamic extent. Alternating the old and new
functions in one server saved 46–49 bytes per point read across all ten
type and outcome combinations. The shared process used the new state
layout for both versions. Median point CPU changes ranged from −2.0%
to +2.9%. Seven full join cases saved 127,707–133,915 bytes per query.
The tiny join saved 16,552 bytes. Direct and lateral CPU fell 2.8% and
4.3% respectively, while the duplicate-key join rose 0.1%.

Fresh-process CPU passes rose from 288 to 296 of 336. All growth pairs
met 2× and plans matched. Peak and growth columns are separate maxima
in MiB, with growth measured above each engine's own ready baseline.

| Workload | CPU ≤3× before → after | CPU ≤2× after | Worst CPU | Worst growth ratio | Peak C / Lisp | Growth C / Lisp |
|---|---:|---:|---:|---:|---:|---:|
| Payload at depth 32 | 51 → 45 / 60 | 2 | 4.37× | 1.45× | 49.67 / 204.92 | 35.50 / 50.97 |
| Payload at depth 1 | 60 → 60 / 60 | 5 | 2.96× | 1.20× | 44.49 / 190.14 | 30.12 / 36.14 |
| Two columns | 35 → 47 / 60 | 0 | 3.48× | 1.20× | 44.38 / 189.73 | 30.07 / 35.78 |
| Three columns | 58 → 58 / 60 | 0 | 3.05× | 0.86× | 35.34 / 171.87 | 20.96 / 17.84 |
| Two join suites | 84 → 86 / 96 | 18 | 3.71× | 0.68× | 23.65 / 160.47 | 9.54 / 6.55 |

The direct join fell from 3.37× to 3.24× and still missed all six pairs.
For int8 misses at depth 32, Lisp used 15.91–17.53 µs in the forward
run and 11.73–11.96 µs in reverse. The baseline two-column int8 miss
showed a similar split in the opposite order. Keep both samples and
investigate the process variation before attributing CPU changes to
the new cursor code.

Two launches rejected a duplicate test selector before running tests.
After deduplication both passed. The final strict build, 1,012 selected
tests, 163 legacy cases, 96 physical tests and 21 integration jobs
passed. Crash replay verified 6,206 rows. Both wire modes matched 132
cases and 207 rows. The compressed archive occupied 4 MiB after checksum
verification and teardown of the 4 GiB noswap RAM disk.

### Checking a private B-tree root once per lease

The DW3 archive `pg-point.31SK0K` includes the source delta, profiles,
scripts, timing records and both engine orders. Binary search accounted
for 12.6% of direct, 15.9% of shuffled bigint and 10.2% of shuffled
varchar self samples. Following the separator rules in
[_bt_binsrch](../backend/access/nbtree/nbtsearch.c), an immutable root
copy now carries its validated slot count. The source pin is released
before checking the copy. A hole, packed key or invalid extent disables
the shortcut. The first downlink may have a stale key. On equality the
ordinary search collects the predecessor and every equal separator.
Closing the most recently registered scan pops it from the list. Other
close orders still use removal by identity. Restart the Lisp image for
the changed rescan structure.

Eight alternating batches of 100 queries in the same server reduced
median CPU in all eight indexed join cases. Direct and lateral probes
saved 5.3% and 4.9%, reverse smallint 6.8%, scattered bigint 4.1%,
scattered and clustered varchar 3.1% and 3.7%, duplicate integers 6.0%
and the small inner table 4.6%. Absolute allocation differences stayed
below 500 bytes per query. In fresh processes the direct join fell from
1.117 to 1.043 ms and allocated 222 kB per query. It passed one of six
CPU pairs at a median ratio of 3.08×. Lateral passed six at 2.37×.

The C default for the direct case was a hash right join. In a separate
C session, alternating default plans with hash joins, merge joins and
bitmap scans disabled gave 0.348 ms for hash and 0.433 ms for the indexed
loop. With three matches per key the default hash cost 0.624 ms and the
loop cost 0.552 ms. ANALYZE retained both plan choices and the timing
order. Compare [join costs](../backend/optimizer/path/costsize.c) across
both distributions. The table uses the default C plan throughout.

| Workload | CPU ≤3× before → after | CPU ≤2× after | Worst CPU | Worst growth ratio | Peak C / Lisp MiB | Growth C / Lisp MiB |
|---|---:|---:|---:|---:|---:|---:|
| Payload at depth 32 | 28 → 45 / 60 | 7 | 4.47× | 1.43× | 49.88 / 204.77 | 35.51 / 50.83 |
| Payload at depth 1 | 55 → 55 / 60 | 3 | 3.24× | 1.20× | 44.33 / 189.95 | 30.05 / 36.00 |
| Two columns | 38 → 30 / 60 | 0 | 3.73× | 1.19× | 44.45 / 189.93 | 30.13 / 35.91 |
| Three columns | 56 → 51 / 60 | 0 | 3.28× | 0.86× | 35.29 / 171.83 | 20.92 / 17.88 |
| Two join suites | 84 → 89 / 96 | 18 | 3.59× | 0.68× | 23.72 / 160.73 | 9.60 / 6.86 |

CPU passes rose from 261 to 270 of 336. All met 2× growth from each
server's ready state. Columns show independent maxima. Plans matched
across revisions. Point reads do not share a root across statements.
Their variation limits conclusions about the aggregate change.

In the separate baseline diagnostic `dwnet.sh`, four fresh server pairs
per type ran two batches of 32,768 misses each, alternating launch order.
The server used CPU 6 and the client CPU 10. Every Lisp batch made
1,024 reads and 32,768 writes. Warm int8 took 11.19–12.65 µs and
3,218–3,220 allocated bytes per read. Client TCP data segments received
ranged from 8,479 to 10,931 for Lisp and 3,699 to 6,878 for C. The first
compiling process in `dwsplit.sh` took 16.22–18.94 µs with 24–30 kernel
ticks per 49,152 misses versus 3–7 ticks in the warmed int8 runs.
Both engines slowed in the same UUID round even with warmed compilation
caches. These observations do not isolate a single cause. Two live
experiments reordering DDL and WAL metadata checks saved under 10 ns
combined per isolated call pair with mixed end-to-end results. Neither
change was retained.

DW2 failed compilation on an inferred array index range. DW3 bounded
the search indices and passed strict compilation, 1,013 selected tests,
1,177 legacy checks, 96 physical tests and 21 integration jobs. Both
wire modes matched 132 cases and 207 rows. Crash replay verified 6,206
rows. The archive occupied 3.7 MiB after teardown of the noswap tmpfs.

### Packed TIDs for equality scans

Archive `pg-loops.eypngg` contains the original baseline, the discarded
two-slot cursor experiment and final `dx3.patch`. Start a fresh image.
The existing cursor slot now holds a packed TID or a list of packed
duplicates. An old suspended cursor could contain pairs from the prior
reader. No disk format change or migration is needed.

[PostgreSQL's nested loop cost](../backend/optimizer/path/costsize.c)
includes the inner rescan cost for subsequent outer rows. To isolate
that cost, the warmed Lisp baseline ran the indexed left joins, dropped
the index and reran the same queries with a hash join. The comparison
used four batches of 32 queries and checked every result. At 64 KiB of
work memory the direct join used 1.064 ms with the index and 1.915 ms
with hashing. Three matches per key cost 1.509 and 3.891 ms respectively.
The hash plans wrote 23,163 and 68,245 bytes per query including replies.
At 4 MiB they wrote only the 129 and 131 reply bytes but still cost
1.091 and 2.295 ms against 1.004 and 1.474 ms with the index. The C
default hash plans cost 0.336 and 0.631 ms in a separate run. Forced
indexed loops cost 0.425 and 0.551 ms. Keep Lisp's indexed paths for
these cases.

DX2 added two fields to each cursor and saved 14–17 bytes per point
hit but added 14–18 per miss. DX3 uses the same 48-bit encoding as
index builds and vacuum. A clone shares immutable duplicate locations
and advances its own list head. The iterator lends a scratch pair for
immediate consumption. Other callers receive an owned pair. Lease
coverage checks cardinality and active status in one pass.

Fresh processes measured 65,536 two-column reads per outcome and key
type. DX3 saved 30–33 bytes per hit on int4, int8, UUID, varchar and
text. Miss allocation changed by less than one byte. Alternating both
implementations in one process per case saved 17–33 kB per full indexed
join and 2.6 kB on the small inner table. CPU fell 1.1–4.8% in six join
cases but rose 0.9% on direct and 0.3% on lateral. Point CPU changes
ranged from −1.4% to +2.4%.

| Workload | CPU ≤3× before → after | CPU ≤2× after | Worst CPU | Worst growth ratio | Peak C / Lisp MiB | Growth C / Lisp MiB |
|---|---:|---:|---:|---:|---:|---:|
| Payload at depth 32 | 51 → 47 / 60 | 0 | 4.03× | 1.45× | 49.52 / 204.89 | 35.27 / 50.98 |
| Payload at depth 1 | 60 → 60 / 60 | 7 | 2.88× | 1.27× | 44.34 / 191.93 | 30.01 / 37.97 |
| Two columns | 51 → 47 / 60 | 0 | 3.53× | 1.20× | 44.46 / 189.81 | 30.18 / 35.77 |
| Three columns | 58 → 60 / 60 | 0 | 2.95× | 0.87× | 35.34 / 171.79 | 21.03 / 17.80 |
| Two join suites | 88 → 88 / 96 | 17 | 3.60× | 0.69× | 23.64 / 160.76 | 9.57 / 6.76 |

Fresh servers in both orders passed 302 of 336 CPU pairs, down from
308. All met 2× growth above each engine's own ready baseline. Peak and
growth columns are independent maxima. Plans matched. The direct join
used 1.072 ms versus 0.334 ms C and missed all six pairs. Pipelined
int8 misses fell from 12.79 to 12.24 µs while C fell from 4.66 to
3.76 µs, leaving a 3.25× ratio. Two-column int8 misses reached 3.05×.

The final storage sweep passed all 33 pairs. The nine containment pairs
peaked at 2.53× CPU and 0.52× growth, the nine rewrites at 2.62× and
0.58×, and 15 catalog pairs at 1.74× and 0.72×. Absolute peak MiB
(C / Lisp) were 18.93 / 156.13, 29.87 / 162.73 and 25.57 / 161.82
respectively. Allocation and GC samples are separate in `storage.txt`.

Strict compilation, 1,021 selected tests, 1,177 legacy checks, 96
physical tests and 21 integration jobs passed. Replay verified 6,206
rows. Both wire modes matched 132 cases and 207 rows. The verified
archive used 5.3 MiB after teardown of the noswap tmpfs.

### Page acquisition during index rescans

[PostgreSQL's heap index scan](../backend/access/heap/heapam_indexscan.c)
keeps the current buffer pin across rescans. A Lisp handle protects one
page image. A fresh probe must still resolve private replacements and
WAL publication before reusing a clean image. In separate SB-SPROF runs,
acquisition and release together accounted for about 14% of direct join
samples, 24% for scattered bigint and 26% for scattered varchar. These
counts include index and heap pages.

A live experiment skipped the shared WAL hash lookup when the table was
empty and checked for a zero page LSN before looking up checksum mode.
Across eight alternating intervals of 100 queries each and a reversed
sequence of 300 queries per interval, scattered bigint CPU fell 2.2% in
both runs. The direct join changed by +1.1% and −3.5%, scattered varchar
by −1.5% and +0.6%. Neither change was retained.

The unchanged direct join measured 4.11× C CPU across both engine orders.
Lisp took 1.04–1.09 ms in one order and 1.85–2.11 ms in the other.
An isolated repeat in both orders gave 0.337 / 1.048 ms C / Lisp CPU
(3.11×), 0.515 / 1.247 ms elapsed and 203,862 Lisp bytes per query.
Maximum ready / peak / growth in MiB were 14.12 / 19.43 / 5.43 for C
and 154.05 / 156.37 / 2.32 for Lisp. Keep both results when assessing
variability. The 2.1 MiB archive at `../pg-ha-artifacts/pg-pages.8lzqsr`
contains the source snapshot delta, commands, profiles, initial pairs,
alternating trials and isolated repeats.

### Indexed join memo admission

[PostgreSQL Memoize](../backend/executor/nodeMemoize.c) checks complete
entries and evicts under memory pressure. Lisp also uses a bitmap to
avoid copying one-off results. With N slots, the old 8N-bit bitmap
mapped hashes differing by 8N to both the same bit and the same home
slot. With 64 KiB work_mem, 800 distinct int4 probes at stride 11
touched only 494 bits on this SBCL build. Using 8N−1 bits touched 736.
The new length is odd and coprime to N within the same byte budget.
Admission can still be speculative. Reuse requires an exact key match
and a completed result.

Alternating the old and new functions in one process for eight intervals
of 320 checked queries each reduced direct CPU from 1.044 to 1.010 ms
and allocation from 201,405 to 182,924 bytes/query. LATERAL fell from
1.103 to 1.050 ms and 240,316 to 227,560 bytes. A shorter trial in the
opposite order saved 4.9% and 4.5% CPU. Separate byte-comparison and
leaf-search experiments had mixed results across UUID, varchar and
integer keys and were discarded.

On fresh paired servers, 88/96 established join samples met 3× CPU
(previously 87), 38 met 2× and all met 2× RSS growth. Plans were
unchanged. Direct CPU was 0.445 / 1.278 ms C / Lisp, or 2.87× versus
3.04× before. Absolute times rose for both engines. Only 3/6 direct
pairs and 4/6 LATERAL pairs met 3×. Direct ready / peak / growth in MiB
were 14.18 / 19.55 / 5.43 for C and 154.11 / 155.95 / 2.04 for Lisp.

Eight additional direct left joins use 864 probes, 4,992 inner rows and
64 KiB work_mem. Strided probes advance by eight, dense probes by one.
Repeats cycle through 107 strided keys. Mixed probes alternate odd
integers with a repeated multiple of 1,024. The CPU change comes from
the longer alternating runs. Other columns use fresh servers, three
45-query samples per engine order and a separate allocation repeat.
C loop CPU disables hash and merge joins only for diagnosis.

| Probe | CPU change | C default / C loop / Lisp ms | Default CPU × | C / Lisp peak MiB | Lisp bytes/query |
|---|---:|---:|---:|---:|---:|
| smallint stride | −5.8% | 0.336 / 0.466 / 1.147 | 3.41 | 18.98 / 154.25 | 169,234 |
| int4 stride | −6.6% | 0.325 / 0.451 / 1.116 | 3.44 | 19.15 / 155.77 | 196,865 |
| bigint stride | −6.2% | 0.345 / 0.465 / 1.134 | 3.29 | 19.10 / 156.83 | 193,889 |
| int4 dense | −0.3% | 0.247 / 0.475 / 1.163 | 4.71 | 19.02 / 156.06 | 184,146 |
| int4 repeat | −0.1% | 0.258 / 0.231 / 0.669 | 2.60 | 19.04 / 154.27 | 132,888 |
| bigint repeat | +1.9% | 0.257 / 0.247 / 0.675 | 2.63 | 18.98 / 154.25 | 110,190 |
| varchar(127) repeat | +0.2% | 0.354 / 0.320 / 1.124 | 3.17 | 22.89 / 158.64 | 471,348 |
| int4 mixed | +0.9% | 0.299 / 0.403 / 0.858 | 2.87 | 18.96 / 154.16 | 165,195 |

19/48 extra CPU samples met 3× and all growth ratios were below 0.58×.
C selected a merge right join for dense keys and hash right joins for
strided and mixed keys. Against C indexed loops, dense and strided
ratios were 2.44–2.47×. Investigate ordered range scans and merge joins
for dense inputs. Repeated varchar still cost 3.52× C with indexed loops.

Strict compilation, 1,022 selected cases, 1,177 legacy checks, 73 C
comparisons and crash replay of 6,206 rows passed. The 3.0 MiB archive
at `../pg-ha-artifacts/pg-search.2AtPms` includes the final patch, plans,
commands, measurements and checksums. The failed reverse wrapper never
started the workload and was replaced by `dzfourreverse`.

### Private runtime keys for index rescans

[ExecIndexEvalRuntimeKeys](../backend/executor/nodeIndexscan.c) refreshes
scan keys in per-tuple memory. Lisp needs an encoded octet vector for its
B-tree. A streaming join now retains one private key of at most one page
and reuses it on a successful reopen after close. The byte length must
match exactly. A fresh streaming scan gets its own reader. Buffered probes
share the invariant layout and resolve their keys through the buffered
path. Singleton text encoding writes both terminators even on reused
storage. Embedded zeros still take the escaping path.

Eight alternating intervals of 320 checked queries per case isolated
reuse by swapping the join reader. Allocation fell in all 16 cases.
The direct and LATERAL joins saved 25.4 kB per query and scattered and
clustered varchar saved 133.2–133.5 kB. The three strided integer cases
saved 27.4–27.6 kB. CPU changes ranged from −1.56% to +1.02%. Keeping
the buffer's simple octet vector type visible to SBCL mattered. Without
the inline typed allocator the two long varchar cases slowed by 27–30%.

Fresh paired servers used both engine orders. All 24 join plans matched
their baselines. Times are median ms/query, RSS values are independent
maxima in MiB for ready / absolute peak / growth, and allocation comes
from a separate pass. CPU passes count individual pairs at 3×.

| Join | C / Lisp CPU | CPU × | C / Lisp elapsed | C RSS | Lisp RSS | Lisp bytes/query | CPU passes |
|---|---:|---:|---:|---:|---:|---:|---:|
| Direct | 0.344 / 0.996 | 2.90 | 0.521 / 1.215 | 14.12 / 19.43 / 5.49 | 153.96 / 155.21 / 1.25 | 159,370 | 6/6 |
| Scattered varchar | 0.964 / 2.178 | 2.26 | 1.164 / 2.392 | 13.99 / 23.33 / 9.47 | 153.97 / 160.58 / 6.61 | 424,505 | 6/6 |
| Dense int4 | 0.246 / 1.160 | 4.72 | 0.404 / 1.351 | 14.13 / 19.10 / 5.09 | 154.02 / 154.36 / 0.34 | 156,768 | 0/6 |
| Repeated varchar | 0.365 / 1.136 | 3.11 | 0.563 / 1.343 | 14.12 / 22.77 / 8.72 | 153.93 / 158.57 / 4.70 | 438,879 | 3/6 |

CPU passes rose from 92 to 94/96 on established joins and 18 to 21/48 on
additional joins. Dense and strided probes still missed every CPU pair.
In baseline profiles B-tree lower bounds and plain branch searches took
14.1% of dense samples and 12.6% of strided int4 samples. Repeated
varchar spent 7.9% hashing strings and 3.5% in string equality. Follow
up with ordered scans for dense inputs and hash cost for repeated text.

Point CPU passes changed from 58 to 53/60 for payload, 41 to 51/60 for
two columns, 57 to 60/60 for three columns and 53 to 56/60 for serial
holdouts. Two-column int8 hits and misses still took 3.21× and 3.27×.
Payload UUID hits rose from 2.56× to 3.02×. Alternating the encoders
in one image changed UUID CPU by less than 1% in both projection modes.
Point allocations changed by at most one byte per query in those trials.

Across points and joins, 335/384 CPU pairs passed 3× and 40 passed 2×.
All growth ratios stayed below 1.46×. Absolute peaks reached 49.48 MiB
for C and 204.84 MiB for Lisp. All 33 storage pairs passed both 3× goals.
Maximum CPU ratios were 2.38× for containment, 2.58× for rewrites and
1.79× for catalog workloads.

Strict compilation, 1,023 selected cases, 1,177 legacy checks, 96 physical
tests, crash replay of 6,206 rows and 21 integration suites passed.
The 40 materialized CTE comparisons used sequential scans. Forcing the
buffered index path separately matched C on 20 queries with 136 opens
and no scratch readers. The 4.7 MiB archive at
`../pg-ha-artifacts/pg-ordered.FS8v2N` includes `ea2.patch`, commands,
profiles, plans, sample logs, allocation results and timing records.

### String hashing for join memoization

[PostgreSQL Memoize](../backend/executor/nodeMemoize.c) hashes probe
values before comparing candidate keys. SBCL's string SXHASH took 6.1%
of samples on the repeated middle-difference workload. The memo probe
now hashes four ASCII characters per multiply on long strings. Compact
strings on x86-64 SBCL Unicode builds can load each complete group as
one little-endian word. Wide and displaced strings produce the same
words. A group containing non-ASCII characters mixes all four scalars
individually, avoiding a restart at the beginning of a long prefix.
Every hit still requires exact equality. Short strings retain SXHASH.

Use 864 shuffled probes of 107 distinct keys against 4,992 inner rows
at 64 KiB work_mem. Place six varying decimal digits in 127 characters
at offsets 0, 60, 121 or 28. Also test Greek lambda padding at offset
77, the six digits alone, digits separated by 18 characters, and 864
distinct probes. The change column alternates old and new probes for
eight 320-query intervals in one server. Fresh pairs use both engine
orders, three timed 45-query samples per order and a separate allocation
repeat. CPU times are median ms/query. RSS columns give absolute peaks
in MiB. The pass count tests each CPU pair against 3×.

| Keys | CPU change | C / Lisp CPU | CPU × | C / Lisp peak | Lisp bytes/query | Passes |
|---|---:|---:|---:|---:|---:|---:|
| Start | −5.3% | 0.371 / 1.135 | 3.06 | 22.85 / 158.52 | 438,862 | 2/6 |
| Middle | −7.9% | 0.366 / 1.089 | 2.98 | 23.02 / 158.58 | 438,837 | 5/6 |
| End | −6.3% | 0.357 / 1.119 | 3.14 | 23.00 / 158.62 | 438,749 | 2/6 |
| Offset 28 | −6.3% | 0.366 / 1.086 | 2.97 | 22.77 / 158.58 | 438,879 | 4/6 |
| Greek padding | +1.2% | 0.396 / 2.579 | 6.51 | 25.38 / 162.11 | 1,235,889 | 0/6 |
| Short | −0.4% | 0.308 / 0.867 | 2.82 | 19.77 / 156.73 | 215,621 | 5/6 |
| Spread | −4.5% | 0.372 / 1.050 | 2.82 | 22.18 / 158.42 | 405,564 | 6/6 |
| Distinct | −3.5% | 0.567 / 2.248 | 3.97 | 22.84 / 158.84 | 441,602 | 0/6 |

Warmed CPU passes rose from 121 to 138/192 across 32 join cases, with
16 reaching 2×. Established joins fell from 93 to 92/96, additional
joins rose from 18 to 22/48 and new string cases rose from 10 to 24/48.
Plans matched throughout. The original repeated varchar case took 2.96×
with 4/6 passes. All 192 RSS growth ratios stayed below 0.74×. Maximum
ready / peak / growth in MiB were 14.20 / 25.38 / 11.25 for C and
154.06 / 162.11 / 8.23 for Lisp. The cold baseline build in `ebtbase`
reached 337.06 MiB peak and 109.31 MiB growth on the first case.
Keep that startup observation separate. The warmed repeat is `ebtwarm`.

With counters enabled the Greek case hit 331/864 probes at 64 KiB and
651 at 128 KiB. CPU fell from 2.62–2.73 ms to 1.61–1.70 ms in two
200-query intervals per setting. The middle ASCII case already hit
651 at 64 KiB. Investigate retained key and row duplication for wide
values under the original 64 KiB budget. Eight mixed Unicode controls
placed a non-ASCII character at varying offsets, including a final
partial block. CPU changes ranged from −7.5% to +0.03%.

Strict compilation, 1,024 selected cases, 1,177 legacy checks, 1,102
comparisons with C, crash replay of 6,206 rows and 21 integration
suites passed. The 5.0 MiB archive at
`../pg-ha-artifacts/pg-memokey.3qxlin` includes `eb2.patch`, commands,
profiles, memory and CPU samples, counters, timings and checksums.

### Sharing wide text in memoized join rows

[PostgreSQL cache_store_tuple](../backend/executor/nodeMemoize.c)
stores a compact tuple for each match. A Lisp row can retain a second
four-byte-per-character string even when the probe key already encodes
its exact contents. For each admitted row, omit one such matching field
and charge the index cons and placeholder word. Compare the actual field
because a LATERAL projection can change between rows. Read-only consumers
borrow the equal probe until the next pull. Writable rows reconstruct the
field from the owned key, so mutating an earlier result cannot affect it.

Repeat the preceding 32 join cases in both engine orders. With 64 KiB
work_mem, hits for Greek padding rose from 331 to 610 of 864. At 128 KiB
the new code hit 651. Median CPU in ms/query and maximum RSS in MiB
for the 64 KiB case were as follows.

| Run | C / Lisp CPU | CPU × | C / Lisp peak | C / Lisp growth | Lisp bytes/query |
|---|---:|---:|---:|---:|---:|
| Before | 0.415 / 2.606 | 6.28 | 25.24 / 161.97 | 11.31 / 8.09 | 1,236,243 |
| After | 0.431 / 1.874 | 4.35 | 25.12 / 162.10 | 10.94 / 8.18 | 1,117,252 |

Alternating eight 320-query intervals in one server reduced Greek CPU
30.3% and mixed Unicode CPU 30.5–34.3% across eight additional controls.
Omitting compact text too slowed the varying-end ASCII case by 7% in
the first trial. Restricting omission to wide strings kept changes for
the seven ASCII controls between −4.7% and +0.5%.

CPU passes rose from 127 to 133/192, with 23 reaching 2×. Established
joins passed 92/96, additional joins 20/48 and the string set 21/48.
Plans matched throughout. All RSS growth ratios stayed below 0.75×.
Maximum ready / peak / growth in MiB were 14.20 / 25.12 / 10.94 for C
and 154.12 / 162.10 / 8.18 for Lisp. Dense integer joins still took
4.70× C CPU and distinct varchar probes took 4.01×.

Strict compilation, 1,025 selected cases, 1,177 legacy checks, 1,102
comparisons with C, crash replay of 6,206 rows and 21 integration suites
passed. The 4.5 MiB archive at `../pg-ha-artifacts/pg-memorow.v0tL0m`
includes the final `ec3.patch`, earlier experiments, commands, samples,
plans, timing data and checksums.

### Sharing both ends of a wide memo key

In the preceding Greek case, 148 admissions copied 46 or 47 characters
each because sharing the prefix alone let one entry fit. Searching back
from the end, bounded by the prefix in both strings, cut those copies
to 1–3 characters across 106 admissions after the first packed key.
The property checks the same minimum charge with tight and generous
budgets, including unequal lengths. At 64 KiB the cache now hits 652/864
probes, up from 610. It hit 651 at 128 KiB and 650 at 256 KiB. Admission
bits and collision patterns vary with table size.

Repeat the preceding protocol with 917 shuffled probes over 121 distinct
keys spaced by 11, seed 228113, against 4,992 inner rows. The first four
cases place six digits between 84 and 32 copies of the indicated scalar.
The mixed case combines ASCII and Greek. The variable case uses unpadded
decimal digits. The controls end with digits or separate the final two
digits from the first four. CPU change uses 24 alternating intervals of
128 queries within one server. C and Lisp times are fresh paired medians
in ms/query. Peaks are absolute MiB.

| Key | Hits before / after | CPU change | C / Lisp CPU | CPU × | C / Lisp peak | Lisp bytes/query |
|---|---:|---:|---:|---:|---:|---:|
| λ | 611 / 676 | −8.8% | 0.435 / 1.811 | 4.16 | 25.25 / 161.60 | 1,119,793 |
| é | 611 / 665 | −8.7% | 0.429 / 1.842 | 4.29 | 25.44 / 161.88 | 1,122,670 |
| 中 | 610 / 675 | −7.6% | 0.475 / 1.936 | 4.07 | 27.60 / 163.94 | 1,124,199 |
| 🦉 | 615 / 675 | −9.5% | 0.547 / 2.078 | 3.80 | 28.97 / 167.86 | 1,128,458 |
| Mixed | 616 / 676 | −6.3% | 0.417 / 1.644 | 3.94 | 23.59 / 159.97 | 1,116,315 |
| Variable | 627 / 675 | −6.0% | 0.411 / 1.804 | 4.40 | 24.96 / 162.00 | 1,114,273 |
| Tail | 677 / 677 | +0.2% | 0.427 / 1.853 | 4.34 | 25.12 / 161.67 | 1,089,734 |
| Split | 639 / 639 | +1.2% | 0.417 / 1.869 | 4.49 | 24.20 / 161.90 | 1,074,037 |

The original Greek case improved 5.6% in eight 320-query intervals and
4.6% in the shorter repeat. Allocation fell from 1,117,286 to 1,085,208
bytes/query. Fresh pairs went from 4.29× to 4.45× C. The split control
slowed 7.3% in the first run. ASCII end digits slowed 6.4% on repeat.
In the shorter repeat the 16 indexed and strided controls ranged from
−2.3% to +2.8%. Across the original 32 cases CPU passes fell from 135 to 119/192, with
25 at 2× after the change. The new cases passed 0/48 before and after.
Plans matched. All 240 RSS growth ratios stayed below 0.95× after the
change. Maximum ready / peak / growth in MiB were 14.19 / 28.97 / 14.91
for C and 154.09 / 167.86 / 14.03 for Lisp.

On the original Greek workload the scan text reader accounted for 8.4%
of samples including callees, memo hashing 6.0% self and UTF-8 encoding
3.0% self. Profile the cost of decoding the same probe for the scan and
encoding it for the index. Strict compilation, 1,025 selected cases,
1,177 legacy checks, 1,102 comparisons with C, crash replay of 6,206
rows and 21 integration suites passed. The 3.6 MiB archive
`../pg-ha-artifacts/pg-memotext.d5ZMaA` includes `ed1.patch`, commands,
profiles, samples, plans, counters, timings and checksums.

### Borrowed text for scalar index joins

[ExecIndexEvalRuntimeKeys](../backend/executor/nodeIndexscan.c) relies
on the outer tuple remaining stable during the inner scan. For direct
indexed text joins feeding ungrouped COUNT, SUM and AVG on columns,
the outer sequential scan can reuse one exact-length string. MIN, MAX,
expressions, intervening filters and instrumented plans keep owned text.
On consecutive matches of the same words against a private sample, the
reader keeps the decoded prefix through the last complete scalar. It
validates each new suffix and resets the match before a full decode.
Caching just the scalar count had mixed results. A generic comparison
to skip a shared suffix cost 12–23% on several Unicode trials.

Repeat the preceding 40 cases. CPU change uses 24 alternating intervals
of 128 queries in one server. Fresh pairs give median CPU in ms/query,
absolute peak RSS in MiB and allocated bytes per Lisp query.

| Key | CPU change | C / Lisp CPU | CPU × | C / Lisp peak | Lisp bytes/query |
|---|---:|---:|---:|---:|---:|
| Original Greek | −5.9% | 0.435 / 1.704 | 3.92 | 25.25 / 162.13 | 629,838 |
| λ | −6.1% | 0.439 / 1.893 | 4.31 | 25.00 / 161.93 | 651,322 |
| é | −5.2% | 0.463 / 1.872 | 4.05 | 25.52 / 161.78 | 653,214 |
| 中 | −9.4% | 0.515 / 1.946 | 3.78 | 27.53 / 164.32 | 656,782 |
| 🦉 | −7.9% | 0.649 / 2.183 | 3.36 | 29.16 / 167.98 | 660,087 |
| Mixed | −5.6% | 0.459 / 1.746 | 3.80 | 23.84 / 160.25 | 649,069 |
| Variable | −2.0% | 0.424 / 1.882 | 4.44 | 24.70 / 162.00 | 877,830 |
| Tail | −7.2% | 0.435 / 1.737 | 3.99 | 25.18 / 162.16 | 636,929 |
| Split | −6.5% | 0.450 / 1.835 | 4.08 | 24.20 / 161.98 | 635,519 |

Original Greek allocation fell from 1,085,172 bytes/query and CPU from
4.19× C with hits unchanged at 652/864. Eight single-character Unicode
controls improved 0.9–5.2%. Seven ASCII controls ranged from −2.8% to
+0.5%, saving 27–124 KB/query. Dense integer CPU rose 1.8% in alternating
trials and measured 4.53× C. Overall CPU passes fell from 136 to 132/240,
with 30 at 2× after the change. All plans matched. All 240 RSS growth
ratios were below 1×. Maximum ready / peak / growth in MiB were
14.20 / 29.16 / 15.03 for C and 154.25 / 167.98 / 14.12 for Lisp.
Memo hashing took 6.2% of Greek samples, the scan reader 7.9% including
callees, and UTF-8 encoding 4.2% self.

Strict compilation, 1,026 selected cases, 1,177 legacy checks, 1,142
comparisons with C, crash replay of 6,206 rows and 21 integration suites
passed. The original instrumentation probe counted a bypassed helper.
Counting scratch at sequential scan creation verified normal, instrumented
and resumed execution. The 4.2 MiB archive at
`../pg-ha-artifacts/pg-scantext.1NjCaD` includes the original diagnostic
and corrected probe, commands, profiles, plans, counters and checksums.
`ee2.patch` adds test assertions to the timed `ee1.patch` implementation.

### Predicting the first equal leaf slot

Dense int4 joins spent 10.9% of samples in the page lower bound. Like
[PostgreSQL _bt_binsrch](../backend/access/nbtree/nbtsearch.c), equality
probes must find the first matching slot. On a private leaf copy under a
read lease, try advancing by the distance between the last two hits.
Accept only a live equal key at slot one or after a live strictly smaller
key. Otherwise use the existing lower bound and hole fallback. The hint
resets on replacement. Posting lists and later duplicates still use the
normal traversal. The hinted search took 4.9% including callees.

Use the preceding 40 cases plus 911 probes from 73 through 983 against
4,992 inner keys. Reverse the order for descending int8, multiply by three
for strided int8, and repeat each inner key three times for duplicate
int4. Alternate between the low and high ends for zigzag and shuffle
with seed 714121 for random. CPU change alternates 24 intervals of 128
queries in one server. Predictions count successful shortcuts over
cached leaf searches. Fresh pairs give median CPU in ms/query, peak RSS
in MiB and Lisp allocation per query.

| Probe | Predicted | CPU change | C / Lisp CPU | CPU × | C / Lisp peak | Lisp bytes |
|---|---:|---:|---:|---:|---:|---:|
| Original dense int4 | 854/859 | −8.4% | 0.243 / 1.121 | 4.61 | 19.16 / 154.36 | 156,831 |
| Ascending int2 | 901/906 | −6.1% | 0.265 / 1.326 | 5.00 | 19.00 / 154.07 | 131,893 |
| Descending int8 | 897/905 | −8.6% | 0.261 / 1.227 | 4.69 | 19.12 / 154.12 | 159,028 |
| UUID | 895/904 | −10.5% | 0.275 / 1.564 | 5.69 | 19.83 / 156.10 | 263,426 |
| Varchar(127) | 853/890 | −5.1% | 0.496 / 2.135 | 4.30 | 22.81 / 158.85 | 335,348 |
| Zigzag int4 | 0/245 | +0.6% | 0.269 / 1.441 | 5.36 | 18.98 / 154.08 | 160,437 |
| Random int2 | 0/327 | −0.2% | 0.261 / 1.612 | 6.18 | 19.00 / 154.45 | 131,859 |
| Strided int8 | 862/889 | −9.1% | 0.320 / 1.271 | 3.97 | 19.22 / 154.48 | 161,114 |
| Duplicate int4 | 863/904 | −4.0% | 0.478 / 1.684 | 3.53 | 21.42 / 156.81 | 211,131 |

The original parameterized and LATERAL index cases improved 6.0% each
and passed 6/6 at 2.81× and 2.15× C. The original eight join cases
passed 48/48. CPU passes across all cases fell from 137 to 132/288,
including 21 at 2× after the change. The new cases passed 0/48.
All plans matched. All 288 RSS growth ratios stayed below 1×. Maximum
ready / peak / growth in MiB were 14.19 / 28.89 / 14.91 for C and
154.12 / 167.89 / 14.08 for Lisp.

Strict compilation, 1,027 selected cases, 1,177 legacy checks, 1,142
comparisons with C, crash replay of 6,206 rows and 21 integration suites
passed. Use a fresh Lisp image for the changed in-memory rescan structure.
The 4.2 MiB archive at `../pg-ha-artifacts/pg-keyprobe.JbzBTC` includes
commands, profiles, plans, counters and checksums. `ef2.patch` adds a
multi-TID posting test to the measured `ef1.patch` implementation.

### Reusing a heap page across index probes

[PostgreSQL heapam_index_heap_fetch](../backend/access/heap/heapam_indexscan.c)
keeps the current buffer when the next TID uses the same block. Lisp
closes the inner probe between keys. After two misses on the same block,
copy one page into private storage so close can release the shared
handle. Reuse requires the same active nonwriter equality lease, backend,
registered primary statement snapshot and command ID. An assigned XID,
private replacement or detached cursor forces fresh acquisition. A parked
reader may retain one private page until close. Check line pointers and
visibility for each TID, including on hits.

Repeat the preceding 48 cases. Hits count acquisitions saved in a
separate instrumented query. CPU change uses 24 alternating intervals
of 128 queries. Fresh C/Lisp pairs supply median CPU in ms/query,
absolute peak RSS in MiB and Lisp allocation per query.

| Probe | Hits | CPU change | C / Lisp CPU | CPU × | C / Lisp peak | Lisp bytes |
|---|---:|---:|---:|---:|---:|---:|
| Parameterized | 491/546 | −11.4% | 0.348 / 0.904 | 2.60 | 19.37 / 156.68 | 168,046 |
| LATERAL | 491/546 | −11.9% | 0.451 / 0.927 | 2.06 | 19.59 / 155.98 | 212,888 |
| Dense int4 | 855/864 | −18.5% | 0.252 / 0.902 | 3.58 | 18.90 / 154.19 | 164,332 |
| Ascending int2 | 900/911 | −15.9% | 0.262 / 1.076 | 4.11 | 18.88 / 154.14 | 139,869 |
| Descending int8 | 898/911 | −16.4% | 0.274 / 0.975 | 3.55 | 19.14 / 154.71 | 167,323 |
| UUID | 896/911 | −14.7% | 0.278 / 1.314 | 4.73 | 19.51 / 156.18 | 271,770 |
| Varchar(127) | 870/911 | −9.7% | 0.501 / 2.029 | 4.05 | 22.92 / 158.75 | 343,791 |
| Zigzag int4 | 78/911 | −0.05% | 0.261 / 1.476 | 5.65 | 19.04 / 154.17 | 168,386 |
| Random int2 | 198/911 | −0.95% | 0.268 / 1.594 | 5.94 | 19.06 / 154.18 | 139,965 |
| Wide variable text | 2/242 | +3.3% | 0.420 / 1.763 | 4.19 | 24.82 / 162.09 | 886,305 |

CPU passes at 3× rose from 136 to 140 of 288, including all 48 original
pairs. The stride group improved from 22 to 33. Text fell from 18 to 13,
wide text from two to zero. Only 33 pairs cleared 2× CPU. All 288 RSS
growth ratios were below 1× (maximum 0.971). Maximum C / Lisp peaks
were 28.99 / 168.32 MiB and maximum growth was 14.91 / 14.48 MiB.
All 192 plans matched their respective baselines.

Page acquisition fell from 15.9% to 1.1% of dense int4 samples and
12.1% to 1.0% on ordered UUID. Zigzag still spent 20.1% there. Wide
text saw 0–11 hits per query, added about 8 KiB and cost 0.5–3.3%
more CPU. Requiring four adjacent repeats in the first 16 reads saved
the extra allocation on wide text but slowed five of eight cases in a
shorter trial. Leave that heuristic out.

The strict build, 1,028 selected tests, 1,177 legacy checks, shuffled
crash replay and 21 integration cases passed. In a separate two-session
check, pause after four hits, commit a delete of an upcoming key, then
resume. The old snapshot included the row and the next statement
excluded it for int2, int8, UUID and varchar. The archived scripts,
profiles, timing ledger and checksums are in
`../pg-ha-artifacts/pg-heapprobe.h9aRco` relative to the repository root.
Use the `eg2` runs for the final candidate.

### Sharing fixed heap readers

[PostgreSQL heap_deform_tuple](../backend/access/common/heaptuple.c)
uses cached offsets up to the first noncached or null attribute.
Lisp previously sent even a plain smallint row through the generic
decoder. Compile the same scalar readers into both decoders and use
registry widths and alignments for all fixed layouts. Rows with nulls
or a changed physical attribute count retain the general path.

Wait for three matching heap misses before copying a page. An isolated
pair no longer allocates an image. With four private pages, zigzag
int4 and random int2 took 12.9% and 7.7% less CPU in an eight-interval
trial, but ordered joins allocated another 24 KiB. Keep one page.

Repeat the preceding 48 cases. Add eight left joins probing 911 int4
keys against 4,992 rows with an int4 key, one scalar payload and an
int4 value. Count rows and non-null payloads and sum the trailing
value. Use both server orders, three CPU samples per order and a
separate allocation sample. Each sample runs 45 queries. CPU below
is median server ms/query, peak RSS is absolute MiB and bytes are
Lisp allocation per query.

| Probe or payload | C / Lisp CPU | CPU × | C / Lisp peak | Lisp bytes |
|---|---:|---:|---:|---:|
| Strided int2 | 0.349 / 0.936 | 2.68 | 18.97 / 154.38 | 149,571 |
| Ordered int2 | 0.249 / 0.984 | 3.95 | 19.19 / 154.31 | 140,348 |
| Random int2 | 0.267 / 1.437 | 5.38 | 19.12 / 154.28 | 140,373 |
| Zigzag int4 | 0.275 / 1.443 | 5.24 | 19.03 / 154.49 | 168,946 |
| Wide variable text | 0.406 / 1.708 | 4.21 | 24.70 / 162.12 | 878,199 |
| Bool | 0.258 / 0.920 | 3.56 | 19.00 / 156.20 | 168,274 |
| Int2 | 0.268 / 0.973 | 3.63 | 19.07 / 156.53 | 172,363 |
| Int8 control | 0.246 / 0.972 | 3.96 | 19.29 / 156.59 | 172,735 |
| Float4 | 0.267 / 0.999 | 3.74 | 19.16 / 156.55 | 212,039 |
| Float8 | 0.277 / 1.013 | 3.66 | 19.58 / 156.42 | 255,964 |
| Timetz | 0.260 / 1.004 | 3.87 | 19.38 / 156.27 | 241,052 |
| Interval | 0.277 / 1.031 | 3.72 | 19.38 / 156.49 | 240,861 |
| Name | 0.287 / 1.112 | 3.88 | 20.13 / 156.28 | 262,103 |

Alternating the old and new layout selection and page admission in
24 intervals of 128 queries cut int2 CPU 9.9% strided, 12.3% ordered,
11.3% reversed and 12.1% shuffled. Generic deformation dropped out
of the random int2 profile. Page acquisition still took 18.5% and
the B-tree lower bound took 7.5%. Seven wide-text cases saved about
8 KiB each. CPU varied from −3.1% to +1.3% across the eight cases.
The ASCII case with digits at the start cost 3.4% more CPU.

The warm baseline passed 143/336 CPU pairs at 3×. The candidate
passed 156/336, including 48/48 original and 2/48 scalar pairs.
Only 36/336 reached 2× CPU. All candidate growth ratios were below
1× (maximum 0.959). Maximum C / Lisp peak RSS was 28.85 / 167.97 MiB
and maximum growth was 14.84 / 14.11 MiB. All 224 plans matched.
The first baseline reverse run started duplicate int4 at 235.05 MiB
and peaked at 332.67 MiB with a cold build cache. Including that
run gives 144/336 CPU and 333/336 growth passes. Repeating the entire
reverse group warm gave 154.02 / 158.11 MiB ready / peak on duplicate
int4 and 336/336 baseline growth passes.

The strict build, 1,030 selected tests, 1,177 legacy checks, shuffled
crash replay, four concurrent delete cases and 21 integration checks
passed. The first cursor fixture failed during setup because the loader
issued ANALYZE inside a transaction. Load directly and analyze after
commit. FETCH and equality results matched C across 5,180 rows. Seven
private index builds encoded all 512 keys each. Timetz used the fallback.
The analyzed int2, int8 and interval predicates chose index scans.
See `../pg-ha-artifacts/pg-locality.De0D5B` for the scripts, profiles,
timings, cold and warm runs, and checksums. The candidate is `eh2`.

### Checking a predicted leaf before descent

[PostgreSQL _bt_binsrch](../backend/access/nbtree/nbtsearch.c) finds
the first possible match. For repeated probes under one read lease,
the private leaf can sometimes prove the entire match without descending
from the root. Check the predicted slot for equality and require live
immediate neighbors strictly below and above the key. This confines the
equal run to one slot even at a duplicate split. Copy the packed TID
or the complete posting list in physical order. Edges, holes, equal
neighbors, segmented keys and invalid extents require ordinary descent.
A speculative lookup must not signal corruption on an unrelated leaf.
A directed read still checks the entry and reports corruption.

Repeat the preceding 56 cases. Hits count successful predictions over
rescan attempts in a separate instrumented query. CPU change compares
24 alternating intervals of 128 queries in one server. Fresh pairs
supply median server CPU in ms/query, peak RSS in MiB and Lisp bytes
allocated per query.

| Probe | Hits | CPU change | C / Lisp CPU | CPU × | C / Lisp peak | Lisp bytes |
|---|---:|---:|---:|---:|---:|---:|
| Parameterized | 476/799 | −3.3% | 0.362 / 0.895 | 2.47 | 19.37 / 156.22 | 168,863 |
| LATERAL | 476/799 | −5.7% | 0.462 / 0.876 | 1.90 | 19.46 / 156.08 | 213,242 |
| Dense int4 | 852/863 | −10.5% | 0.255 / 0.819 | 3.22 | 19.23 / 154.21 | 164,284 |
| Ordered int2 | 899/910 | −9.9% | 0.249 / 0.814 | 3.27 | 18.99 / 154.18 | 140,786 |
| Descending int8 | 894/910 | −12.8% | 0.280 / 0.887 | 3.17 | 19.11 / 154.72 | 167,051 |
| UUID | 891/910 | −12.7% | 0.269 / 1.187 | 4.42 | 19.69 / 156.09 | 271,819 |
| Varchar(127) | 835/910 | −27.0% | 0.508 / 1.429 | 2.82 | 22.95 / 158.82 | 344,182 |
| Duplicate int4 | 843/910 | −7.3% | 0.462 / 1.284 | 2.78 | 21.36 / 158.04 | 219,747 |
| Zigzag int4 | 0/910 | −1.5% | 0.264 / 1.470 | 5.58 | 19.11 / 154.21 | 168,992 |
| Random int2 | 0/910 | −0.2% | 0.257 / 1.454 | 5.66 | 19.18 / 154.27 | 139,555 |

CPU passes at 3× rose from 149 to 168 of 336, including all 48 original
pairs. Only 35 pairs reached 2× CPU. All 336 growth ratios stayed below
1× (maximum 0.973). Maximum C / Lisp absolute peaks were 28.85 / 168.04
MiB and maximum growth was 14.72 / 14.23 MiB. All 224 plans matched.

The eight scalar payloads each hit 899/910 and saved 7.5–10.8% CPU,
but only one of 48 pairs met 3×. The worst name sample reached 10.23×.
Repeating the forward group gave a name median of 3.66× and 0/24 CPU
passes. Keep the original pairs in the totals. All eight ASCII text
holdouts missed every prediction and cost 1.0–3.1% more CPU. Requiring
a previous successful prediction gave mixed results and slowed ordered
varchar by 2.5% in a shorter trial. Random int2 still spent 18.5% of
samples acquiring pages and 9.2% finding the lower bound.

In 48 instrumented cases, 17,989 of 29,402 attempts succeeded. All
matched an independent traversal from the root, including the TID order
of 1,278 posting lists. Five forced detachments immediately after a hit
released the lease and replayed the unread spool correctly. The strict
build, 1,031 selected tests, 1,177 legacy checks, shuffled crash replay,
four concurrent deletes, 5,180 FETCH and equality rows and 21 integration
checks passed. Scripts, timings, profiles and checksums are in
`../pg-ha-artifacts/pg-leafcompare.ymoD4N` relative to the repository
root. Use the `ei1` runs for the candidate.

### Reusing buffer pins during multilevel index rescans

On the two persistent varchar misses, loading B-tree nodes accounted
for 35–39% of CPU samples including callees. PostgreSQL's
[_bt_search](../backend/access/nbtree/nbtsearch.c) descends one level
at a time. Here the index read lease excludes writers throughout
repeated equality searches. It can protect validated branch and leaf
images while each cursor keeps its own downlinks and duplicate TIDs.

The trial on `9ab8d40e680` replaced one parent pin and up to 32 leaf
pins on conflicts. Scattered varchar lost all eight pairs (+8.75% CPU).
The final version gives each shared lease four branch slots and 32
leaf slots on trees with an intermediate level. Each slot attempts
admission once. A branch collision uses a short read to avoid repeatedly
validating new parent pages. Leaf prediction reads directly from a
retained pin or copies a short read to private scratch. Admission
requires a shared pin with at most half the global borrow allowance
in use. The directory never retains a spill read or private copy.
Release drops pins before the reader lock.
Shallower indexes keep the existing private leaf prediction.

Alternate eight batches of 64 checked queries per case. Count buffer
acquisitions in a separate query after timing. Fourteen multilevel
cases won 96/112 CPU comparisons with a median change of −11.58% CPU,
−11.41% elapsed and −4.43% allocation. Their acquisitions fell from
16,531 to 8,207. Peak concurrent borrowed vectors rose from two to
37 including short reads. No query left any borrowed vectors behind.

| Varchar input | Acquisitions before / after | CPU | Allocation |
|---|---:|---:|---:|
| Distinct | 2,558 / 891 | −22.6% | −5.7% |
| Churn | 2,134 / 738 | −17.1% | −5.1% |
| Scattered | 2,300 / 1,217 | −10.2% | +0.7% |
| Clustered | 1,100 / 498 | −10.2% | +0.7% |

The six controls kept 489 acquisitions. They won 25/48 comparisons
with median changes of −0.34% CPU, −0.87% elapsed and +0.08% allocation.
GC CPU was 89.4 / 91.3 ms on multilevel inputs and 44.1 / 49.1 ms
on controls.

An intermediate version bypassed private leaf prediction on conflicts.
Clustered varchar lost all eight pairs and took 9.2% more CPU in the
matrix. The archived intermediate run passed 71/72 CPU medians at 3× and
423/432 RSS pairs at 2× growth. Nine RSS misses came from the first
three servers started during a concurrent code reload (maximum growth
154,884 KiB). A fourth server exited during startup. The failed batch
was resumed. Subsequent reload tests used separate compiler caches.

Restoring prediction for conflicting leaves alone still cost 25.9%
CPU on the ordered varchar walk (0/12 wins). With prediction restored
on pinned leaves too, that walk split 6/12 at +0.07% CPU and −5.5%
allocation. Indexed UUID repeats also split 6/12 at −0.94% CPU.

The final 72-case matrix retained all queries and plans. Distinct
varchar went from 3.43× to 2.63× C CPU and churn from 3.32× to 2.57×.
Clustered varchar passed all six pairs at 2×. The ordered walk passed
all six at 3×. Indexed UUID repeats used 11.0% more CPU in the matrix
and had the slowest candidate median at 2.72×.

| Supplemental CPU | Before | After |
|---|---:|---:|
| Cases with median ≤3× | 70/72 | 72/72 |
| Cases with median ≤2× | 18/72 | 26/72 |
| Pairs ≤3× | 410/432 | 423/432 |
| Pairs ≤2× | 133/432 | 156/432 |

Across both orders the fourteen multilevel cases above saved 9.34%
CPU, 8.78% elapsed and 3.78% allocation on median. All 432 RSS growth
pairs passed 2×, with a maximum ratio of 1.252×. In the candidate run,
C / Lisp absolute peaks were 29,712 / 174,656 KiB and maximum growth was 15,276 /
15,456 KiB. Checksums of all 1,093 compiled files were unchanged
throughout the measurements.

The frozen P05 join subset passed all 15 CPU medians, 42/45 CPU
pairs at 3×, 23/45 at 2× and 45/45 RSS growth pairs at 2×. The
three individual misses were the final samples of int4 projection,
int4 right and int8 residual. All used hash joins. The LATERAL
index control lost 8/8 alternating pairs (+9.4%), kept 121 buffer
acquisitions and used 1.8% less CPU across both matrix orders.

The multilevel fixture checks pressure, colliding leaves, switching
between pinned and private prediction, duplicate TIDs, unwinding and
reading a replacement page after the lease ends. Injecting a 57014
cancellation error during the fourth admission left zero borrowed
pages. A new client verified
the result and dropped the index.

All 13 P05/P06 diagnostics passed. Index parking through promotion,
portal lifecycle, WAL crash recovery and shutdown passed with the
reload tests isolated from the measurement cache. The full Suite v1
scoreboard is unchanged. The archive at
`../pg-ha-artifacts/pg-rescan-pins.fBXm1C` includes the intermediate
trials in `single/`, `bounded/` and `fallback/`. The final measured
source differs from the commit only in a leaf predictor docstring.

### Reusing repeated index probes

The smallint cycle queried 150 keys six times each. With `8f26865e498`
it missed the memo 468 times. Admitting the first completed result
reduced misses to 360. Four adjacent slots still evicted one another
even though the directory had 682 slots. Using the hash quotient for
the probe step reduced misses to 150. The home slot still uses the
remainder. Three steps span less than one directory length, so four
probes visit four different slots even across the end of the array.

The executor uses analyzed group counts as in
[cost_memoize_rescan](../backend/optimizer/path/costsize.c). A direct
index probe can fill on the first search when a base sequential scan
averages at least two rows per key and the estimated groups fit the
directory. Stale statistics can waste a fill. Actual byte charges,
the last-quarter reserve, full key comparison and completion before
replay still apply. Forcing first fills on distinct varchar cost
16% more allocation in the exploratory trial, so that case retains
the existing repeat check.

Alternate eight batches of 64 checked queries per case. Count misses
in a separate instrumented query after timing. The twelve cases using
the new policy won 91/96 CPU pairs. Their median CPU fell 11.7%,
elapsed time 9.8% and allocation 1.0%. Misses fell from 3,219 to 2,112.

| Input | Misses before / after | CPU | Allocation |
|---|---:|---:|---:|
| Smallint cycles | 468 / 150 | −32.5% | −19.2% |
| Integer repeats | 252 / 107 | −17.4% | −6.7% |
| Bigint repeats | 239 / 107 | −28.9% | −8.9% |
| UUID cycles | 300 / 186 | −13.9% | −2.2% |
| Varchar churn | 778 / 718 | −6.3% | −1.0% |
| Wide varchar | 167 / 109 | −11.7% | +0.7% |

The eight controls won 25/64 CPU pairs. Median CPU rose 0.45%,
elapsed fell 0.73% and allocation was flat. The controls retained
the same 3,176 misses. GC CPU totaled 79.4 / 76.5 ms on repeated
inputs and 55.6 / 52.1 ms on controls.

The full supplemental matrix preserved every query and plan in both
orders. The twelve repeated cases above improved from 54 to 66/72
CPU pairs at 3× and from 1 to 16 at 2×. Smallint cycles moved from
3.51× to 2.30× C and passed all six. Split varchar and varchar gap
also crossed below 3×.

| Supplemental CPU | Before | After |
|---|---:|---:|
| Cases with median ≤3× | 67/72 | 69/72 |
| Cases with median ≤2× | 20/72 | 19/72 |
| Pairs ≤3× | 389/432 | 413/432 |
| Pairs ≤2× | 120/432 | 125/432 |

Distinct varchar (3.57×), accented varchar (3.25×) and varchar churn
(3.24×) missed. Accented varchar rose from 2.95×. In twelve separate
alternating pairs it won 12/12, saving 9.65% CPU and reducing lookups
from 193 to 138. The two slowest controls in the first alternating
run were mixed integer (+8.47%) and hot integer (+6.09%). Across both
matrix orders they used 5.0% and 3.1% more CPU. In the separate check
mixed integer won 10/12 (−2.17%) and hot integer won 2/12 (+1.57%).
Mixed integer kept 496 lookups. Hot integer uses a hash join.

All 432 RSS growth pairs passed 2× with a maximum ratio of 1.238×.
Absolute C / Lisp peaks were 29,592 / 174,484 KiB and maximum growth
was 15,208 / 15,124 KiB. The frozen P05 join subset passed all 15
CPU medians, 44/45 CPU pairs at 3×, 22/45 at 2× and 45/45 RSS pairs
at 2×. One hash right join sample reached 3.10× CPU. All 13 P05/P06
diagnostic jobs passed. The full Suite v1 scoreboard is unchanged.

The archive at `../pg-ha-artifacts/pg-probe-profile.Ow0Gye` contains
the profiles, first-fill trial, alternating comparisons, matrix and
verification scripts. The first alternating run and frozen P05 join
subset preceded naming the probe width constant. The matrix and
follow-up comparisons used the final source.

### Pricing cached index descents

The [previous comparison](#checking-resident-hash-buckets-before-heap-decoding)
left eight nested loops above 3× C. The planner used squared correlation
to discount B-tree search CPU. With perfectly ordered input, even a
sparse walk paid nothing for comparisons during descent. PostgreSQL's
[btcostestimate](../backend/utils/adt/selfuncs.c) charges CPU for those
comparisons even on cached pages.

On `c2725295297`, forcing a resident hash build won 30/30 CPU
comparisons across three integer strides, bigint triples and late UUIDs.
It cost 56% more CPU on the ordered UUID walk and 18–24% more on the
two repeated integer cases. The revised estimate charges descent for
overlapping probes, capped at two searches per distinct key for memo
admission. It prices one tuple and hash per build row and includes
bucket lookup on the probe side. Correlation still influences whether
hashing takes precedence over an eligible ordered UUID merge.

Eight alternating batches of 64 checked queries per case gave these
median changes. Each row weights cases equally.

| Input | CPU wins | CPU | Elapsed | Allocation | GC CPU before / after |
|---|---:|---:|---:|---:|---:|
| Five plan changes | 40/40 | −16.42% | −11.93% | −26.62% | 28.1 / 17.9 ms |
| Fifteen controls | 59/120 | +0.31% | +1.00% | +0.02% | 95.7 / 96.4 ms |

The 72-case supplemental comparison preserved all SQL and C plans.
Exactly those five nested loops became hash joins. Their 3× CPU
passes increased from 17 to 30/30 across both orders. Their median
Lisp CPU fell 24.2%, elapsed time 20.2% and allocation 26.2%.
Late UUIDs moved from 3.52× to 2.41× C CPU. The four integer cases
finished at 1.99–2.50×. The sparse ordered UUID differential test
also verifies a left build with no spill at 64 KiB.

| Supplemental CPU | Before | After |
|---|---:|---:|
| Cases with median ≤3× | 67/72 | 67/72 |
| Cases with median ≤2× | 19/72 | 25/72 |
| Pairs ≤3× | 368/432 | 378/432 |
| Pairs ≤2× | 122/432 | 129/432 |

Unchanged plans lost three 3× CPU pairs (351 to 348 of 402).
Bigint repeats and lateral index lost every alternating batch, by
4.1% and 2.8% on median. In the matrix bigint repeats used 4.4% less
CPU and lateral index rose 7.6% on both engines. UUID shuffle moved
below 3× while split varchar and indexed UUID repeats moved above it.
In a separate check of those two newly missing cases, alternating
the same SQL and plans gave split varchar +1.9% CPU (4/8 wins) and
indexed UUID repeats −1.7% (7/8 wins). Both misses remain in the
matrix totals.

All 432 RSS growth pairs passed 2×, with a maximum ratio of 1.214×.
Candidate C / Lisp absolute peaks were 29,704 / 174,740 KiB and
maximum growth was 15,204 / 15,176 KiB.

The frozen P05 join subset passed 45/45 at 3× CPU, 24/45 at 2× CPU
and 45/45 at 2× RSS growth. All 27 P05 spill pairs passed 2× CPU
and RSS growth. All 13 P05/P06 diagnostics passed.
This supplemental run leaves the full Suite v1 scoreboard unchanged.
The archive at `../pg-ha-artifacts/pg-resident-cost.RwIme3` includes
SQL, plans, both orders, alternating controls and checks. The measured
planner differs from the final source only in a local variable name
and docstring.

### Reusing the decoded integer hash key

The [join qualification](BENCHMARKING.md#suite-v1-after-join-and-window-changes)
showed an int8 residual allocation increase. In eight alternating
blocks of twelve executions, `4839588e466` used 16.2% more bytes
and 7.3% more CPU than `c8c099787e5` for that query. The key starts
at 2⁶², outside the SBCL fixnum range. A bucket hit decoded the key
once for hashing and boxed it again when filling the scan row.

PostgreSQL retains the outer tuple slot and hash in
[ExecHashJoinImpl](../backend/executor/nodeHashjoin.c). On a resident
integer bucket hit pg-lisp now fills the scan row around the decoded
key. The [page reader](backend/executor/exec_index_iterator.lisp) can accept
that complete row directly. The join still rechecks equality and any
residual condition. UUID hashes read raw octets and still require
ordinary decoding on a hit.

Against `4839588e466` on CPU 6, alternate eight blocks of twelve
executions and then reverse server startup for eight blocks of 64.
The final two columns show median bytes per query with the original
three-execution allocation diagnostic on fresh servers.

| Case | CPU change, short / long | Allocation change, short / long | Before | After |
|---|---:|---:|---:|---:|
| Int8 residual | −1.67% / −4.93% | −12.39% / −14.49% | 174,288 | 152,096 |
| Int8 rows | −1.98% / −9.71% | −16.51% / −19.40% | 128,581 | 117,008 |
| Int4 residual | −2.77% / −5.30% | −2.42% / +0.21% | 117,077 | 117,093 |
| Int4 projection | −1.23% / −6.29% | +7.34% / +0.12% | 95,301 | 95,301 |

Both int8 cases allocated less in all 32 paired blocks. In the
longer batches elapsed time fell 6.67% for residual and 6.52% for
rows. Across eight resident integer and UUID controls the candidate
used less CPU in 39/64 pairs. Median allocation changes stayed
within 0.7% per case.

The P05 subset retained all 45 join plans. On CPU 14, while other
checks ran on separate cores, 14/15 CPU medians and 42/45 individual
join pairs passed 3×. Parameterized index used a nested loop and
missed at 4.94× and 4.13×. Int4 right missed once at 4.31×.
All 45 RSS growth pairs passed 2×. The nine million-row spill cases
on CPU 11 passed 27/27 pairs at 2× for both metrics. Absolute peaks
in Lisp / C were 165,768 / 28,060 KiB for joins and 234,668 /
111,816 KiB for spill.

Typed skew and sparse used 5.06% and 5.83% more CPU in the
64-execution trial. To check those controls and the misses above,
run both revisions and C together on CPU 6 after the other checks.
Use two startup orders and eight alternating 32-query batches per
order. All 96 CPU comparisons against C passed 3× on each build.
These separate batches leave the three misses above in the record.

| Case | CPU wins | Paired CPU change | Median CPU vs C, before → after |
|---|---:|---:|---:|
| Int4 residual | 16/16 | −5.43% | 2.297× → 2.173× |
| Int8 residual | 14/16 | −6.60% | 2.502× → 2.308× |
| Int4 right | 7/16 | +0.51% | 2.461× → 2.414× |
| Parameterized index | 7/16 | +0.70% | 2.182× → 2.160× |
| Typed skew | 5/16 | +0.41% | 0.564× → 0.566× |
| Typed sparse | 10/16 | −0.53% | 1.363× → 1.358× |

Int8 residual allocation fell 14.41% across those batches. Both
typed cases stayed within 0.05% on median. All six P05 diagnostics,
the C differential joins, portal lifecycle, spill crash recovery
and shutdown passed. Scripts and samples are in
`../pg-ha-artifacts/pg-residual-alloc.pBdPVB`. Suite v1 is unchanged.

### Checking resident hash buckets before heap decoding

The [preceding run](#borrowing-rows-for-column-equality) left four
UUID hash joins at 3.30–3.41× C CPU. In profiles of burst and pairs,
fixed-row decoding accounted for 21–22% of samples and byte hashing
for 8–10%. Both queries scan 4,992 rows against a smaller build.
Most probe keys have no matching bucket entry.

After visibility checks, a canonical fixed row can supply a signed
integer or the 16 UUID octets directly to the resident hash lookup.
The byte hash reads a bounded span of the heap page with the same
mixing as an owned UUID. No page pointer escapes. A miss skips the
rest of the row. A hit transfers the bucket cursor to the join, which
still checks equality and residual predicates as in PostgreSQL's
[ExecScanHashBucket](../backend/executor/nodeHash.c).

Only a completed in-memory build publishes a table to the scan.
Preserved probes and instrumented plans keep ordinary row processing.
NULL bitmaps and older tuple layouts still use general deformation.
The collision test forces the same hash on heap and decoded keys,
and forced spill checks that the scan never sees a partial table.

Against `6c21f20d975`, alternate the two servers for eight batches of
64 checked queries per case. The four UUID misses won 32/32 CPU
comparisons. The other four resident builds won 32/32 as well.
Allocation changed by less than 0.1% on median in both groups.

| Input | CPU | Elapsed | GC CPU before / after |
|---|---:|---:|---:|
| UUID pairs, prefix, burst and churn | −25.5% | −22.1% | 30.8 / 26.6 ms |
| Integer prefix, bigint burst, hot int4 and UUID | −18.9% | −15.6% | 17.0 / 16.2 ms |
| Twelve loop and merge controls | +2.9% | +3.3% | 72.4 / 72.3 ms |

Controls won 30/96 CPU comparisons. The largest loss was the ordered
UUID merge at +6.5%. None of the twelve controls uses a hash build.

The full comparison kept all 72 queries and plans unchanged. Against
C in both engine orders, the four UUID misses went from 0 to 24 of
24 passing CPU pairs. All eight resident hash medians passed. Only
one bigint burst pair exceeded 3×. The other 64 cases held at 56
passing medians and 333/384 passing pairs. The ordered UUID merge
used 3.2% less CPU in this run and passed 6/6.

| UUID case | CPU median before / after | Lisp CPU ms/query before / after |
|---|---:|---:|
| Pairs | 3.55× / 2.55× | 1.170 / 0.832 |
| Burst | 3.35× / 2.44× | 1.176 / 0.865 |
| Prefix | 3.23× / 2.52× | 1.154 / 0.839 |
| Churn | 3.78× / 2.56× | 1.128 / 0.771 |

Across all cases, 3× CPU medians rose from 59 to 64 and passing pairs
from 353 to 380 of 432. The 2× CPU count fell from 127 to 107 pairs.
Resident builds gained one while the remaining cases lost 21. All
432 RSS growth pairs passed 2×. Candidate absolute peaks for C / Lisp
were 28.89 / 170.44 MiB and maximum growth was 14.97 / 14.79 MiB.

The frozen P05 join subset passed all 15 CPU medians, 44/45 CPU pairs
at 3× and all 45 RSS growth pairs at 2×. One int4 projection measured
3.09×. All nine million-row spill cases passed 27/27 at 2× for both
CPU and growth, with absolute peaks of 109.25 / 231.68 MiB and growth
of 94.88 / 75.88 MiB. The strict build, C differential joins, portal
lifecycle, 13 diagnostics, 2,519 Rove groups including cl-spec and
1,177 legacy checks passed. The archive is
`../pg-ha-artifacts/pg-hash-probe.0aWev8`. Suite v1 remains unchanged.

### Borrowing rows for column equality

After [UTF-8 reuse](#reusing-utf-8-across-indexed-join-probes), a
380-query allocation profile put 67% of repeated Greek allocation
samples in `copy-join-memo-key`. The corresponding share was 40.5%
with variable-length padding. The scalar aggregate could borrow the
outer key, but the join only recognized integer comparisons and
unconditional predicates as safe for read-only replay.

Like [ExecNestLoop](../backend/executor/nodeNestloop.c), recheck ON
for every pair, including memo hits. For equality between two bare
columns, bind the same type and NULL rules used to recheck hash keys.
This lets scalar consumers reuse the joined vector and borrow omitted
keys from the current outer row. Writable consumers still get owned
copies. Wrapped expressions and prefixed environments retain ordinary
evaluation. Neither allocation profile now shows key reconstruction.

Against `7c4e4d540f8`, alternate two live servers for eight batches of
64 checked queries per case. The table shows medians across the case
medians and total GC CPU per group.

| Input | CPU wins | CPU | Elapsed | Allocation | GC CPU before / after |
|---|---:|---:|---:|---:|---:|
| Nine multibyte cases | 68/72 | −21.2% | −19.5% | −76.6% | 174 / 67 ms |
| Twelve ASCII cases | 89/96 | −10.9% | −9.9% | −55.3% | 91 / 63 ms |
| Four direct UUID loops | 31/32 | −14.1% | −10.8% | −28.8% | 39 / 30 ms |
| Eight controls, including text and UUID LATERAL | 32/64 | 0.0% | +2.0% | <0.1% | 54 / 54 ms |

Six-byte ASCII won 8/8 at 17.5% less CPU and 48.7% less allocation.
Distinct varchar won 7/8 at 5.9% less CPU. The largest control loss
was bigint stride at 3.45% more CPU in eight of eight comparisons.

Against C in both engine orders, multibyte CPU medians at 3× rose
from 1 to 8 of 9 and pairs from 7 to 43 of 54. Repeated Greek went
from 3.35× to 2.50×, allocating 125,217 bytes/query instead of
545,617. Variable-length text still cost 3.78×. It won all eight
alternating pairs but used 1.84–2.96 ms in the forward run and
1.21–1.39 ms in reverse. Allocation fell from 866,359 to 459,353
bytes/query. Preparing the outer string and its UTF-8 image accounted
for 70.6% of the remaining allocation samples.

The full supplemental matrix used the same 72 cases, SQL and plans
in both server orders. Against a fresh build of the preceding commit,
3× CPU medians rose from 49 to 62 of 72 and 2× medians from 18 to 19.
Of 432 pairs, 3× CPU passes rose from 302 to 364 and 2× passes from
112 to 126. All 432 RSS growth pairs stayed under 2×. Candidate
absolute peaks for C / Lisp were 28.89 / 170.66 MiB and maximum
growth from ready was 14.91 / 15.05 MiB. Suite v1 remains unchanged.

Varchar medians rose from 11 to 21 of 24. Churn (3.40×) and distinct
keys (3.66×) still missed alongside variable-length text. Direct UUID
cycles and shuffle fell to 2.73× and 2.68×. Four UUID hash builds
remained above 3×. Bigint stride passed 6/6 at 2.80× on median.
The parameterized integer control moved from 2.30× to 3.19×.
Its candidate samples ranged from 0.80 to 2.50 ms. In alternating
comparisons it used 1.5% less CPU.

The archive `../pg-ha-artifacts/pg-join-equality.JN36ko` retains an
incomplete forward run. A Lisp server exited on startup before the
first wide query. Fixture cleanup removed its log, leaving the cause
unknown. Restarting that arm on the same cores completed the shard.
Verification covered all 40 runs, 2,304 samples, 288 plans and the
264 separate alternating comparisons.

The frozen P05 subset passed all 15 CPU medians and 44/45 CPU pairs
at 3×. All 45 growth pairs passed 2×. One int8 residual sample cost 3.11× C.
The strict build, portal lifecycle, C differential joins, 13 P05/P06
diagnostics, 2,517 Rove groups including cl-spec and 1,177 legacy
checks passed.

### Reusing UTF-8 across indexed join probes

The server profile for repeated Greek keys showed both heap decoding
and UTF-8 encoding on the index path. Like PostgreSQL's
[ExecIndexEvalRuntimeKeys](../backend/executor/nodeIndexscan.c), the
inner scan can rely on the current outer tuple until the next probe.
For direct sequential inputs feeding read-only scalar aggregates,
keep a private copy of the validated bytes alongside the decoded text.
Use it to encode a single text or varchar index key when the parameter
is that same string. Embedded zeros go through the escaping encoder.

The inner heap decoder can borrow that string for any plain text field
whose length and bytes match exactly, as in the deterministic comparison
in [texteq](../backend/utils/adt/varlena.c). This check is independent
of index equality. Compressed and external values keep their usual paths.
The sample holds at most one inline field outside the memo budget and
never references a shared page. The memo still owns its retained values.

Against `df9b5bcf403`, alternate two live servers for eight batches of
64 checked queries per case. Changes below are medians across the case
medians. Negative values mean less work.

| Input | CPU wins | CPU | Elapsed | Allocation | Total GC CPU before / after |
|---|---:|---:|---:|---:|---:|
| Nine multibyte cases | 68/72 | −7.4% | −6.4% | −14.6% | 179 / 170 ms |
| Twelve ASCII cases | 62/96 | −1.6% | −2.1% | −9.2% | 113 / 95 ms |

Distinct ASCII probes won 8/8 comparisons with 6.1% less CPU and
44.3% less allocation. Varying the UTF-8 length requires replacing
the exact-size byte vector. That case used 1.0% more allocation and
4.7% less CPU. Short ASCII probes split 4/8 with 2.5% higher CPU.

The 24 varchar cases went from 12 to 13 passing CPU medians and
72 to 74 of 144 passing pairs. Across nine multibyte cases, 3× CPU
passes rose from 3 to 13 of 54 pairs. The accent and owl medians
reached 2.95× and 2.87×. Churn remained at 3.018× and distinct
ASCII at 3.75×. No SQL or plan changed.

Four ASCII controls showed enough variation to warrant 16 more
alternating comparisons each. Leading digits used 4.2% less CPU,
middle digits 6.0% more and scattered digits 0.6% more. Six-byte
keys cost 4.3% more CPU, a possible copy cost for short strings.
All four allocated less. For the three integer medians that crossed
3× in the wrong direction, alternating runs on separate server and
client cores showed +0.4% for dense int4, +1.1% for bigint stride
and +1.8% for bigint triples. Dense int4 used 1.11 ms in the candidate
forward run and 0.46–0.54 ms in reverse. That merge never borrows text.

Across all 72 supplemental cases the paired comparison lost ground.
CPU medians at 3× went from 52 to 50. Pairs at 3× fell from 306 to
294 of 432, and at 2× from 114 to 100. All 432 growth ratios stayed
within 2×. Candidate absolute peaks for C / Lisp were 29.07 / 170.43 MiB,
and maximum growth above each server's ready reading was 14.91 /
14.79 MiB. The preceding milestone's independent 53/72 result used
different server processes. Suite v1 remains unchanged.

The archive `../pg-ha-artifacts/pg-keyspan.wxdS4o` includes the
original 51 → 50 comparison. A control client shared the UUID server
core during both candidate runs. Repeat only that seven-case shard
with exclusive cores in both orders for the figures above. Preserve
the other 65 cases and use the uncontended alternating integer controls
in `nontext-alone.txt`.

The frozen P05 subset passed 15/15 CPU medians and 43/45 pairs.
One int4 residual and one right join measured 3.39× and 4.18×.
All 45 RSS growth pairs passed 2×. The 13 P05/P06 diagnostics,
join differential, portal lifecycle, strict build, 2,515 Rove groups
including cl-spec and 1,177 legacy checks passed.

### Ordered UUIDs and monotone merge inputs

The [previous comparison](#scattered-probes-and-compact-hash-builds)
left the ordered UUID walk at 4.10× C CPU. PostgreSQL chose a merge
right join. The Lisp planner lacked UUID endpoints for estimating
where to stop a forward index scan.

ANALYZE now maps UUIDs to unsigned 128-bit histogram bounds. This
preserves the byte order of PostgreSQL's `uuid_internal_cmp` and the
Lisp B-tree, including differences confined to the last byte. Common
values stay typed. Scattered UUIDs still get the resident hash option
first. For a merge, check the actual preserved keys for ascending or
descending order before sorting. Equal keys can trade places only
because this shortcut requires a single-column input without origins.

An initial version passed a runtime comparator to the general sort.
Shuffled int2 and alternating int4 used 9.3% and 12.2% more CPU in
eight alternating batches. The final version retains the specialized
integer sort for mixed inputs and reverses descending runs in place.

Against `5c6eafa383a`, alternate two live servers for eight batches
of 64 checked queries per case. The seven monotone inputs won 56/56
CPU comparisons. Across those case medians, CPU fell 24.0%, elapsed
time fell 17.8% and allocation rose 0.02%. Total GC CPU on these
batches went from 37.9 to 39.3 ms.

| Input | CPU change | Allocation change |
|---|---:|---:|
| Ordered UUID | −51.3% | −6.4% |
| Ascending int2 | −25.1% | +0.02% |
| Descending int8 | −23.8% | +0.01% |
| Dense int4 | −28.3% | +0.02% |
| Duplicate int4 | −14.1% | +0.01% |
| int2 / int8 payloads | −23.2% / −24.0% | +0.02% / +0.07% |

Across all 22 A/B cases the candidate won 100/176 CPU comparisons.
The other 15 controls used 1.86% more CPU and 0.28% more allocation
on median. Shuffled int2 was −0.5%, alternating int4 +3.7%. The nine
other UUID cases used 3.0% more CPU and 1.9% more allocation on median,
including +9.8% CPU for shuffled repeats. Projecting typed common
values during planning still allocates large integers.

The supplemental matrix checks both server orders on all 72 archived
cases. Only the ordered UUID walk switched plans. Its median moved from
3.85× to 2.17× C, with all six CPU pairs now passing. Across the 15
candidate merge joins, CPU passes at 3× rose from 77 to 90 of 90 and
2× passes rose from zero to 44. Median paired Lisp CPU fell 22.4% on
these joins and 0.18% overall.

| Metric | Baseline | Candidate |
|---|---:|---:|
| Cases at ≤3× / ≤2× CPU on median | 51 / 10 of 72 | 53 / 24 of 72 |
| CPU pairs at ≤3× / ≤2× | 296 / 73 of 432 | 307 / 123 of 432 |
| Median CPU ratio | 2.67× | 2.43× |
| RSS growth pairs at ≤2× | 432/432 | 432/432 |
| Max Lisp ready / peak / growth KiB | 159884 / 175320 / 15720 | 159800 / 174684 / 15464 |
| Max C ready / peak / growth KiB | 14516 / 29876 / 15360 | 14520 / 29768 / 15392 |

Across all 12 UUID cases the 3× CPU count rose from 23 to 26 of
72, but the median ratio increased from 3.19× to 3.26×. Shuffled
repeats used 3.8% more CPU here. The eight wide text controls kept
their plans and only 4/48 passed at 3× on either build.

The frozen P05 join subset passed 45/45 at 3× CPU, 24/45 at 2× and
45/45 at 2× RSS growth. Maximum ready / peak / growth in KiB was
159436 / 165632 / 6196 for Lisp and 14776 / 27864 / 13288 for C.
All 13 P05/P06 diagnostic jobs passed. The ordered UUID walk kept
its result and merge plan after checkpoint, ANALYZE, immediate stop,
replay and a second clean restart. See `restart.log`, `ab.txt`,
`ab2.txt` and `report.txt` in `../pg-ha-artifacts/pg-uuid-order.D9ySAS`.

### Scattered probes and compact hash builds

Compared with `49b83ed8668` on the same 72 cases at 64 kB. Original
SQL, data, expected answers, C plans and server orders are checked in
`../pg-ha-artifacts/pg-uuid.ohjlTv`. The driver admits an additional
Hash Left Join plan and verifies each change against its indexed loop.
Suite v1 remains frozen.

First isolate the crossover on Lisp by omitting the probe index.
On UUID pairs, churn and prefix, forcing a hash join increased CPU by
11–29% at 64 kB. With 4 MB for hashing it saved 32–38%. The original
build charged each key for a row vector and boxed value. Keep the
integer or owned UUID bytes directly in the compact table and expose
one scratch row for candidate checks and spill writes. Non-preserved
UUID probes can reuse their decode buffer until a candidate needs it.
As in PostgreSQL's `ExecChooseHashTableSize`, include the bucket array
in the fit estimate. Use the same array layout at execution.

The planner accounts for repeated keys, index range overlap and
correlation between key order and physical order. The mixed integer
control cost 40% extra CPU before discounting out-of-range misses.
It kept the loop after that change (+1.6%). UUID cycles kept the loop
too (+11.4% in alternating batches, +0.06% allocation).

On the eight switches, two live servers alternated eight batches of
64 queries per case. The compact builds won 64/64 CPU comparisons.
Across case medians, CPU fell 37.9%, elapsed time 32.2% and allocation
25.5%. Summed GC CPU was 69.9 ms before and 51.1 ms after.

| Case | CPU change | Allocation change |
|---|---:|---:|
| UUID pairs | −44.3% | −39.2% |
| UUID prefix | −39.6% | −19.1% |
| UUID burst | −39.3% | −24.3% |
| UUID churn | −33.2% | −42.0% |
| UUID hot | −27.8% | −22.9% |
| int4 prefix | −39.8% | −26.7% |
| int4 hot | −21.9% | −20.5% |
| int8 burst | −36.6% | −42.6% |

In both server orders combined, 3× CPU medians rose from 49 to 52
of 72. Two gains came from changed plans, int4 prefix (4.86× → 2.76×)
and int8 burst (4.66× → 2.70×). Four changed UUID medians still
missed at 3.22–3.63×. The maximum over all 72 fell from 6.19×
(UUID pairs) to 4.10× (ordered UUID walk, previously 4.03×).

| Metric | Baseline | Compact build candidate |
|---|---:|---:|
| 3× / 2× CPU pairs | 285 / 63 of 432 | 293 / 78 of 432 |
| Median CPU ratio | 2.63× | 2.66× |
| 3× / 2× CPU pairs on changed plans | 12 / 4 of 48 | 23 / 12 of 48 |
| Median CPU ratio on changed plans | 5.065× | 3.113× |
| 2× RSS growth pairs | 432/432 | 432/432 |
| Max Lisp ready / peak / growth KiB | 159692 / 174704 / 15300 | 159812 / 174656 / 15296 |
| Max C ready / peak / growth KiB | 14528 / 29464 / 15008 | 14524 / 29592 / 15328 |

On the other 384 pairs, 3× CPU passes fell from 273 to 270, while
2× passes rose from 59 to 66. Median paired Lisp CPU fell 1.0% and
allocation was flat. UUID cycles showed +0.47% CPU in this comparison.

The 15 frozen P05 join controls passed 45/45 at 3× CPU, 23/45 at
2× CPU and 45/45 at 2× RSS growth. Maximum ready / peak / growth
in KiB was 159388 / 165628 / 6392 for Lisp and 14772 / 27848 / 13480
for C. All 13 P05/P06 diagnostics passed. The C differential test
checks that sorted output retains both UUIDs through later probes with
a resident and a spilled left build.

### Ordered index merge for left joins

Compare against `5ead98d0371` on the same 72 cases and server orders
[below](#indexed-loops-versus-ordered-merge-inputs). This supplemental
comparison leaves the frozen Suite v1 score unchanged.

For a direct LEFT equality on compatible integer or temporal columns,
compare repeated probes with sorting the preserved input and walking
the right B-tree once. As in C's `initial_cost_mergejoin`, charge for
the portion of the index needed before the preserved input runs out.
Include skipped heap rows, sort spill and repeated keys. Unlike the
mark/restore strategy in `ExecMergeJoin`, spool repeated left rows
for replay against each matching right row. The sorter can keep a
single signed key per row and transfer its prefix to the spill sorter
without rescanning. Duplicate spool I/O still lacks a separate cost.

| Metric | Indexed loops baseline | First merge candidate |
|---|---:|---:|
| Cases at ≤3× CPU on median | 36/72 | 47/72 |
| CPU pairs at ≤3× / ≤2× | 229 / 69 of 432 | 271 / 74 of 432 |
| Median CPU ratio | 2.92× | 2.69× |
| RSS growth pairs at ≤2× | 432/432 | 432/432 |
| Max Lisp ready / peak / growth KiB | 159768 / 174556 / 15144 | 159892 / 174632 / 15232 |
| Max C ready / peak / growth KiB | 14528 / 29648 / 15328 | 14528 / 29584 / 15136 |

Fifteen plans switched. On the other 342 pairs, 3× CPU passes fell
from 204 to 197 while 2× passes rose from 68 to 74. Median paired
CPU rose 1.45% and allocation 0.03%. On the 14 retained switches,
3× passes rose from 24 to 74 of 84, median paired CPU fell 17.4%,
wall 15.4% and allocation 17.1%. Alternating two live servers for
eight batches of 64 queries per case confirmed 112/112 CPU wins,
including 52.6% lower shuffled int2 and 53.7% lower zigzag int4 CPU.

The fifteenth switch, `smallint_cycles`, lost all eight batches
(+19.1% CPU and +192% allocation). Charging a tuple copy for each
repeated preserved row restored the loop (+1.4% CPU and +1.6%
allocation versus baseline). Dense int4 still won 8/8 at −20.7%.
Keep an eye on `int_stride`. Its unchanged loop cost 6.4% more CPU
in the follow-up A/B and 0.25% more in the matrix. The table keeps
the original observations, including the rejected switch.

On the final planner the 15 frozen P05 join controls passed on median
(44/45 CPU at 3×, 28/45 at 2×, all 45 growth at 2×). The lone miss
was a hash full join at 3.29×, median 2.65×. Lateral and parameterized
indexes kept nested loops. Maximum ready / peak / growth in KiB was
159780 / 165780 / 6364 for Lisp and 14772 / 28064 / 13360 for C.
The controls report no allocation counter. Allocation comparisons
above use the separate supplemental measurements.

See `../pg-ha-artifacts/pg-ordered.sFqxQl` for the matrix, alternating
batches, plan checks, P05 subset and correctness logs. The C differential
test covers duplicate replay, NULLs, a spilling sort and early portal
close. A separate check used a second-column sort key with payloads.

### Indexed loops versus ordered merge inputs

Replayed the [72 archived cases](#admitting-repeated-probes-and-replaying-uuids)
at `fb531280ba7` with 64 kB work_mem. Each case used three CPU samples
in both server orders and separate allocation measurements. Four shards
pinned the server and client to separate cores. This supplemental matrix
leaves Suite v1 unchanged.

The C plan predicts where indexed loops struggle. Of 36 missed Lisp
medians, 19 were on queries where PostgreSQL chose a merge right join.
The Lisp plans used indexed nested loops. The table groups all 432
pairs by the unmodified C plan.

| C join | Cases at ≤3× CPU on median | Pairs at ≤3× CPU | Median CPU ratio |
|---|---:|---:|---:|
| Merge right | 2/21 | 24/126 | 3.45× |
| Hash right | 8/14 | 46/84 | 2.90× |
| Nested loop left | 23/34 | 126/204 | 2.66× |
| Hash left | 3/3 | 17/18 | 1.94× |

On C alone, alternate the original plan with hash and merge disabled
for the same 21 queries. Verify both plans and every result in six
paired batches per case. The indexed loop used **1.90× the CPU and
1.55× the elapsed time** on median. Merge won 120/126 CPU comparisons.
These controls isolate plan choice and leave the C denominator above
unchanged. Separate EXPLAIN ANALYZE runs showed one forward index search
for every merge. The sort was in memory except for the three varchar cases.

| Case | Index rows read by merge | Loop index searches | C loop / merge CPU | Sort blocks written |
|---|---:|---:|---:|---:|
| Shuffled int2 | 985 | 911 | 2.11× | 0 |
| Alternating int4 | 963 | 911 | 1.98× | 0 |
| Ordered UUID | 985 | 911 | 2.04× | 0 |
| Duplicate int4 | 2,953 | 911 | 1.35× | 0 |
| Distinct varchar | 865 | 864 | 1.34× | 17 |
| Varchar churn | 938 | 313 | 0.91× | 17 |

For shuffled int2 the forward scan stopped after 985 of 4,992 rows.
The index scan recorded nine shared block hits, versus 2,531 under
the loop. Varchar churn favored the loop in all six batches. Its
repeated probes reduced the number of searches and the merge spilled.
When costing a merge path, follow
[initial_cost_mergejoin](../backend/optimizer/path/costsize.c)
and charge for the estimated fraction scanned on the indexed side,
the complete preserved input and its sort. Include duplicate replay,
NULL keys and unmatched rows in checks against
[ExecMergeJoin](../backend/executor/nodeMergejoin.c).

#### Branch reuse experiment

The trial copied one repeatedly visited parent of leaves per read
lease. Index page acquisitions fell from 1,688 to 827 on distinct
varchar and from 775 to 208 on clustered varchar. In eight alternating
pairs of 64 executions per case, these saved 11.69% and 9.63% CPU.
Scattered varchar saved fewer page acquisitions (1,592 to 1,245) and used 1.25%
more CPU. Wide text used 2.03% more CPU and 8,196 extra bytes/query
on median. Accented text lost all eight pairs. Across all 576 pairs,
median CPU changed −0.33%, elapsed −0.65% and allocation +0.17%.
GC CPU totaled 681 / 705 ms. The branch copy was discarded.

Fresh C comparisons passed 213 → 208 of 432 CPU pairs at 3× and
69 → 67 at 2×. Passing medians fell from 36 to 34 of 72 at 3×.
All plans were stable across builds. Both passed all 432 RSS growth
pairs at 2×. Maximum ready / peak / growth in KiB was
159,796 / 174,468 / 15,140 for baseline Lisp and
14,520 / 29,592 / 15,284 for C. The trial measured
159,640 / 174,444 / 15,164 and 14,516 / 29,576 / 15,264 respectively.
The archive at `../pg-ha-artifacts/pg-scattered.DjezoP`
contains the discarded patch, tests, scripts, raw results and checksums.

### Admitting repeated probes and replaying UUIDs

[PostgreSQL Memoize](../backend/executor/nodeMemoize.c) reuses complete
results and checks keys for equality. Lisp uses a bitmap to avoid
retaining one-off index results. A direct scan normally waits for a
repeated bit. The first hit on a completed nonempty entry now permits
up to four new bits while more than a quarter of work_mem remains.
Further hits on that entry cannot renew the allowance. LATERAL retains
its eager policy. Bitmap aliases can admit a key early. Replay still
requires exact equality and a complete result.

One hot UUID produced zero hits in 900 lookups because the row collector
rejected UUIDs even when the cache owned the matching key. Omit one
matching UUID column, as for wide text. Read-only consumers can borrow
the probe. Writable results receive a copy of the stored key. A second
UUID or a different UUID still disqualifies the row because the generic
row copier would borrow its mutable octets.

Keep the preceding 56 cases and add eight distribution changes over
900 probes into 4,992 rows. Use seed 84051. Cold keys are sampled without
replacement from 900 through 4799. Hot keys shuffle 83 multiples of nine.
Test three initial equal probes followed by cold keys (int4, varchar),
180 hot probes then cold (int8), cycles over 150 keys (int2), one key
every fourth probe (UUID, int4), 313 shuffled keys (varchar), and 270
cold probes then hot (varchar). Add eight UUID controls covering the
initial triple, burst, cycles, churn, late repeats, shuffled hot keys,
shuffled keys with even values missing, and 450 keys each seen twice.
The second hot UUID run repeats an existing case. Use the first in the
totals and count the twice-only case instead.

Compare 24 alternating intervals of 128 checked queries per version.
Hits come from separate instrumented queries. Fresh pairs in both
orders give median CPU in ms/query, peak RSS in MiB and Lisp allocation
in bytes/query.

| Probe | Old / new hits | CPU change | C / Lisp CPU | CPU × | C / Lisp peak | Lisp bytes |
|---|---:|---:|---:|---:|---:|---:|
| ASCII digits in middle | 651 / 693 | −6.4% | 0.370 / 1.018 | 2.75 | 22.89 / 158.40 | 311,800 |
| ASCII unique | 0 / 0 | +0.5% | 0.597 / 2.330 | 3.90 | 23.06 / 159.14 | 325,826 |
| Wide variable | 675 / 734 | −9.0% | 0.419 / 1.572 | 3.75 | 24.71 / 162.23 | 869,296 |
| Supplementary characters | 675 / 734 | −10.4% | 0.553 / 1.772 | 3.21 | 28.82 / 168.13 | 658,570 |
| UUID hot | 0 / 223 | −16.5% | 0.671 / 1.757 | 2.62 | 19.61 / 156.09 | 264,695 |
| UUID cycles | 0 / 600 | −30.2% | 0.263 / 0.868 | 3.31 | 19.98 / 155.82 | 267,860 |
| UUID late repeats | 0 / 497 | −37.0% | 0.342 / 1.366 | 3.99 | 19.55 / 156.81 | 261,671 |
| UUID shuffled | 0 / 772 | −56.2% | 0.265 / 0.883 | 3.33 | 19.82 / 156.62 | 251,303 |
| UUID partly missing | 371 / 768 | −43.4% | 0.250 / 0.768 | 3.07 | 19.70 / 156.09 | 215,396 |
| UUID twice only | 0 / 21 | −0.2% | 0.325 / 2.144 | 6.59 | 19.67 / 156.34 | 316,549 |

CPU passes at 3× rose from 192 to 213 of 432, including 48/48 original
pairs, 32/48 text and 1/48 wide-text pairs. Only 53 reached 2× CPU.
The hot UUID repeat passed 5/6 versus 6/6 in the first run. All plans
matched and all 432 growth ratios stayed below 1× (maximum 0.978).
Maximum ready / peak / growth in MiB were 14.20 / 28.82 / 14.97 for C
and 154.27 / 168.13 / 14.27 for Lisp. Shuffled UUID allocation fell
90,706 bytes/query in alternation. Twice-only UUIDs added 8,316 bytes
and the initial UUID triple followed by cold probes added 5,855 bytes
and 1.2% CPU. Keep these controls when tuning admission.

The strict build, 1,033 selected tests, 1,177 legacy checks, shuffled
process-crash replay on tmpfs, four concurrent delete cases, 5,180
FETCH and equality rows and 21 integration checks passed. Nine left,
inner and LATERAL queries with nulls and two rows per matching key
matched C as multisets across 14,136 rows. The left and LATERAL queries
reconstructed 5,160 UUIDs. The inner join used no replay.

Scripts, logs and checksums are in `../pg-ha-artifacts/pg-memokey.Qp0YoZ`
relative to the repository root. Use `ej3` for the final candidate and
`dedup.txt` for totals. The archive retains two failed experiments.
The first live UUID trial encountered a caller compiled for a string
return. The final implementation uses a new general key copier in a
fresh image. The first missing-key fixture selected every multiple of
three from multiples of nine, yielding an empty sum. The corrected
fixture moves only even values out of range and checks mixed results.

### Exact equality probes

Like [IndexNext](../backend/executor/nodeIndexscan.c), an exact B-tree
probe can use the visible heap row without testing the index condition
again. Lisp skips the filter iterator only when the admitted single-column
probe enforces the entire predicate. It still checks heap visibility and
retains a filter after sequential fallback. An integer that wraps to the
same encoded key as a narrower value needs a recheck. An overflowing
negation cannot supply a probe at all. The executor raises the error only
if evaluation reaches the negation. The [wire regression](t/expression-index-differential.py)
covers both outcomes. Index scans also skip initialization of sequential
page readers and scratch state. Twenty prepared int4 hits created 80
iterators, down from 100, and no sequential scan state.

Alternating the two changes on the previous build gave these medians over
eight batches of 3,000 lookups per implementation and outcome. These
measurements used the initial implementation before the overflow fix.
None of the probes in these batches used negation.

| Key | Outcome | Bytes per lookup before / after | CPU ms per batch before / after |
|---|---|---|---|
| int4 | hit | 10,140 / 9,629 | 265.8 / 261.5 |
| int4 | miss | 9,526 / 9,012 | 239.4 / 240.9 |
| UUID | hit | 11,121 / 10,673 | 270.6 / 259.3 |
| UUID | miss | 10,408 / 9,964 | 229.9 / 225.9 |

A separate diagnostic interleaved C and Lisp, alternating engine order
over four batches per outcome. Every lookup still sent Bind, Execute and
Sync. The client checked all rows and completion tags. With both servers
and the client on CPU 8, sending 32 lookups together lowered int4 hit CPU
from 115.5 to 19.6 ms on C and from 358.8 to 131.4 ms on Lisp. The CPU
ratio rose from 3.11× to 6.69×. UUID hit ratios rose from 3.35× to 6.10×.
Moving just the serial client to CPU 10 gave 3.33× and 3.55×. Use batches
to expose executor overhead while tracking serial performance separately.

Fresh pairs after the overflow fix used CPU 6, 50,000 rows and three
serial samples of 3,000 lookups per outcome. Client parity and executor
regressions ran concurrently on other cores.

| Key | CPU ratio hit / miss | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
|---|---|---|---|---|
| int4 | 1.60 / 4.06 | 27.4 / 193.3 | 13.2 / 38.2 | 2.90 |
| int4 repeat | 3.05 / 3.90 | 27.6 / 193.1 | 13.3 / 37.9 | 2.85 |
| int8 | 4.16 / 3.85 | 27.9 / 193.7 | 13.5 / 38.6 | 2.86 |
| UUID | 3.79 / 3.46 | 31.4 / 206.9 | 17.2 / 51.8 | 3.02 |
| UUID repeat | 3.83 / 3.99 | 31.7 / 205.1 | 17.3 / 50.1 | 2.89 |
| varchar(127) | 3.45 / 3.66 | 47.5 / 223.6 | 33.1 / 68.4 | 2.06 |
| 127-byte text | 4.27 / 3.82 | 49.7 / 229.4 | 35.3 / 74.2 | 2.10 |
| unprepared varchar(127) | 3.51 / 3.65 | 47.4 / 231.3 | 33.4 / 76.0 | 2.28 |

The C int4 hit median changed from 172.5 to 89.5 ms on repeat while
Lisp stayed within 4 ms of its first median. No pair met both CPU targets.
UUID crossed the growth threshold again. Keep the repeat runs in the
qualification set.

### Reader cleanup and wakeups

On 50,000 rows, profiles of 60 × 3,000 prepared int4 lookups with 32
requests per send put about 9–10% of samples in mutex acquisition and
release. Transaction completion accounted for 13.6% of hit samples,
including callers of those mutex operations. Virtual reader retirement
now skips real-XID cleanup. Relation and wraparound waiters share one
counted queue, and only the last B-tree reader wakes queued writers.

The same profiles attributed 24.1% of hits and 26.6% of misses to
`extended-apply-bind`, including its callees. Portal cleanup took 7.6%
and 9.2% respectively. Of the 94 hit samples in cleanup, 77 included
`extended-close-portal`. Measure owner creation and retirement together
before changing registry lookups. Keep savepoint and held-portal tests
alongside the one-shot read workload.

The table compares the old and new release functions in the same server
on CPU 6. Each cell gives the median of eight alternating trials of
12,288 lookups. Each request still used its own Sync. Both runs checked
the results and prepared index plan.

| Key | Hit CPU ms | Miss CPU ms | Bytes per hit | Bytes per miss |
|---|---|---|---|---|
| int4 | 398 → 363 | 324 → 306 | 9,593 → 9,531 | 8,982 → 8,922 |
| UUID | 438 → 427 | 377 → 346 | 10,628 → 10,565 | 9,926 → 9,862 |

Allocation savings were repeatable. CPU varied with concurrent work.
The first run on CPU 8 during compilation and client checks showed
int4 hits improving from 493 to 434 ms but UUID hits rising from 493
to 566 ms. Misses rose by about 1% for both. Treat the CPU 6 gains
as provisional.

Two fresh serial sweeps used the preceding 50,000-row protocol on CPU 6.
The first overlapped compilation and other benchmarks on separate cores.
Peak and growth columns describe the repeat. Growth ratios use unrounded
KiB and each server's own ready measurement.

| Key | First CPU hit / miss | Repeat CPU hit / miss | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio first / repeat |
|---|---|---|---|---|---|
| int4 | 3.88 / 3.54 | 3.35 / 3.23 | 27.6 / 193.8 | 13.3 / 38.5 | 2.89 / 2.90 |
| int8 | 2.84 / 2.32 | 3.04 / 3.19 | 27.9 / 193.1 | 13.7 / 37.7 | 2.79 / 2.75 |
| UUID | 3.35 / 3.04 | 3.80 / 2.73 | 31.2 / 206.5 | 17.1 / 51.2 | 3.01 / 3.0005 |
| varchar(127) | 2.33 / 2.82 | 4.76 / 4.56 | 47.4 / 221.1 | 33.3 / 65.8 | 2.09 / 1.98 |
| 127-byte text | 7.02 / 5.28 | 4.46 / 4.53 | 49.3 / 224.7 | 35.1 / 69.5 | 1.96 / 1.98 |
| unprepared varchar(127) | 2.69 / 2.40 | 3.63 / 3.72 | 47.6 / 224.0 | 33.6 / 68.6 | 2.10 / 2.04 |

No key met both CPU limits across the two sweeps. For prepared varchar
hits, C fell from 196 to 68 ms and Lisp from 457 to 326 ms. Keep both
absolute CPU times with the ratios to distinguish changes in the reference.

### Portal execution state

Each portal now holds its SELECT or DML execution directly, like
`PortalData.queryDesc` in C. Bind and cleanup no longer update two
global weak tables under a mutex. The query owner still protects
snapshots, reload and unfinished cleanup. Restart the Lisp server
when switching to this portal layout.

The point-read driver accepts `--pipeline-depth`. The default of 1
retains the serial workload. At depth 32 it sends up to 32 complete
requests before draining the replies, with one Sync per prepared
lookup. The driver checks every row, including the final short batch,
and verifies command tags before timing. Use the same command without
the depth option for serial qualification.

```sh
taskset -c 6 python3 src/lisp/t/varchar-point-read.py \
  --reference-bin "$PG_C_BINDIR" --key-type int4 --rows 50000 \
  --reads 3000 --samples 3 --skip-allocation --pipeline-depth 32
```

In the first alternating trials, replacing the old execution functions
in the same server improved five of six CPU medians. Int4 hits rose
from 408 to 454 ms, while misses fell from 334 to 319 ms. Int8 hit and
miss times fell from 367 and 332 to 351 and 312 ms. UUID fell from
465 and 356 to 418 and 326 ms. Each median covers eight trials of
12,288 requests at depth 32. Concurrent reload work makes these
comparisons provisional. Both versions used the new portal layout.

Fresh C and Lisp servers ran the following pairs sequentially after
the client and reload checks finished. CPU columns show ratios of
median server CPU for hits and misses. Absolute peaks and growth are
from the serial run. The two growth ratios compare maximum RSS above
each server's own ready value at depths 1 and 32.

| Key | Serial CPU | Depth 32 CPU | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio 1 / 32 |
|---|---|---|---|---|---|
| int4 | 3.12 / 3.04 | 5.67 / 6.45 | 27.5 / 193.3 | 13.3 / 38.2 | 2.87 / 2.90 |
| int8 | 3.91 / 3.72 | 6.04 / 6.29 | 28.2 / 193.4 | 13.8 / 38.4 | 2.79 / 2.78 |
| UUID | 3.58 / 4.63 | 8.35 / 5.56 | 31.6 / 206.3 | 17.2 / 51.3 | 2.98 / 3.08 |
| varchar(127) | 4.45 / 4.32 | 5.36 / 5.19 | 47.8 / 229.6 | 33.5 / 74.7 | 2.23 / 2.23 |
| 127-byte text | 4.35 / 4.27 | 6.86 / 6.70 | 49.5 / 225.2 | 35.3 / 70.1 | 1.99 / 2.08 |
| unprepared varchar(127) | 3.14 / 2.96 | 6.44 / 5.74 | 47.6 / 231.5 | 33.4 / 76.4 | 2.29 / 2.23 |

Int4 hit CPU fell from 82.4 to 15.8 ms in C and from 257.4 to 89.6 ms
in Lisp at depth 32. A separate allocation profile of 32,768 int4
reads per outcome measured 9,544 bytes per hit and 8,928 per miss.
The profile showed repeated allocation of closures for admission
and WAL sender checks on the frontend path. Keep allocation sampling
separate from CPU and RSS qualification.

An in-memory trial gave synchronous callbacks dynamic extent and
checked replication mode before consulting sender shutdown state.
Across eight alternating trials at depth 32, int4 hits and misses
used 8,780 and 8,166 bytes per lookup, down from 9,546 and 8,936.
UUID used 9,812 and 9,109, down from 10,581 and 9,877. CPU medians
changed by less than 3% in either direction.

### Admission and sender callbacks

Ordinary connections skip the sender shutdown lock, following the
`am_walsender` guard in C's `PostgresMain`. The lock callbacks used
for operation admission and sender state run synchronously. Only those
callbacks have dynamic extent. A captured cleanup check can still run
after its stream exits. With no active streams, an empty shutdown plan
still stops both physical and logical replication connections.

Fresh Lisp servers ran 32,768 prepared reads per outcome at depth 32.
Int4 allocation per hit / miss fell from 9,537 / 8,926 to 8,772 / 8,159
bytes. UUID fell from 10,587 / 9,871 to 9,819 / 9,101 bytes. The two
outcomes took 3–5 ms of GC time each across all four runs.

Eight alternating trials per implementation at depth 32 used 12,288
requests per trial. Median CPU fell 0–1.4% on int4 and UUID. Int8 hits
took 0.4% more CPU and misses took 3.7% less. The consistent gain was
in allocation, including 769–770 bytes saved per int8 lookup.

The paired runs used 50,000 rows, three samples of 3,000 reads, one
pinned CPU and `--skip-allocation`. CPU ratios are hit / miss medians
relative to C. Memory columns give serial MiB for C / Lisp, followed
by the paired growth ratios at both depths.

| Key | Serial CPU | Depth 32 CPU | Ready | Peak | Growth | Growth ratio 1 / 32 |
|---|---|---|---|---|---|---|
| int4 | 3.64 / 3.61 | 5.33 / 5.83 | 14.4 / 155.2 | 27.6 / 193.6 | 13.2 / 38.4 | 2.92 / 2.86 |
| int8 | 3.64 / 3.52 | 5.74 / 6.02 | 14.2 / 155.3 | 27.7 / 192.9 | 13.6 / 37.5 | 2.77 / 2.74 |
| UUID | 3.67 / 3.42 | 6.13 / 5.94 | 14.4 / 155.2 | 31.6 / 205.7 | 17.1 / 50.5 | 2.95 / 3.18 |
| varchar(127) | 4.99 / 4.10 | 5.42 / 5.21 | 14.2 / 155.2 | 47.6 / 226.7 | 33.4 / 71.4 | 2.14 / 2.17 |
| 127-byte text | 3.50 / 3.12 | 6.57 / 5.88 | 14.2 / 155.2 | 49.5 / 229.3 | 35.3 / 74.1 | 2.10 / 1.96 |
| unprepared varchar(127) | 3.26 / 2.98 | 4.63 / 4.19 | 14.4 / 155.2 | 47.8 / 221.8 | 33.4 / 66.6 | 2.00 / 2.14 |

A second UUID pair reached 2.97× growth serially and 2.997× at depth
32. The first depth-32 pair grew by 16.9 / 54.0 MiB to peaks of
31.2 / 209.2 MiB. No key met both CPU limits. Keep the serial
qualification and the pipeline diagnostic separate.

The [bounded sort and ASCII validation](BENCHMARKING-storage.md#bounded-sort-and-ascii-validation)
changes also affect decoding and string comparison outside sorts. A fresh
serial holdout used the same six pairs with index plans and result checks.
The measurements below are independent runs. CPU varied in both engines,
so use alternating trials to attribute any change to a specific function.

| Key | CPU hit / miss | Ready MiB C / Lisp | Peak MiB C / Lisp | Growth MiB C / Lisp | Growth ratio |
|---|---|---|---|---|---|
| int4 | 3.84 / 3.65 | 14.2 / 155.1 | 27.4 / 193.1 | 13.1 / 38.0 | 2.89 |
| int8 | 4.32 / 4.43 | 14.4 / 155.0 | 28.1 / 192.9 | 13.7 / 37.9 | 2.76 |
| UUID | 3.94 / 3.39 | 14.2 / 155.0 | 31.5 / 205.3 | 17.3 / 50.3 | 2.90 |
| varchar(127) | 4.39 / 4.85 | 14.3 / 155.2 | 47.6 / 231.0 | 33.3 / 75.9 | 2.28 |
| 127-byte text | 4.40 / 4.10 | 14.4 / 155.1 | 49.7 / 226.3 | 35.3 / 71.2 | 2.02 |
| unprepared varchar(127) | 3.45 / 2.80 | 14.4 / 155.0 | 47.6 / 229.7 | 33.2 / 74.7 | 2.25 |

A second UUID pair measured 3.78× hit CPU, 3.84× miss CPU and
2.81× growth. Ready, peak and growth were 14.4 / 155.3, 31.7 / 203.8
and 17.2 / 48.5 MiB. All seven pairs passed the growth limit.

### Empty temporary file scopes

An ordinary query that never acquired files or a directory now resolves
its temporary file owner under the cleanup lock. This avoids publishing
an empty cleanup request. Adopted owners still need to leave their domain.
The directory, cleanup failure and pending retry paths remain covered by
the ownership tests. In C, `CleanupTempFiles` in `storage/file/fd.c`
also avoids scanning for temporary files when none were opened.

Eight alternating trials per version used 12,288 prepared probes per
outcome at depth 32. Median server CPU changed as follows. Allocation
changed by fewer than three bytes per lookup across these trials.

| Key | Hit CPU | Miss CPU |
|---|---:|---:|
| int4 | −3.4% | −5.2% |
| int8 | +0.6% | −2.8% |
| UUID | −4.1% | +0.7% |
| varchar(127) | −2.6% | −1.4% |
| 127-byte text, repeat | −2.2% | −2.3% |

The initial text hit samples ranged from 435 to 967 ms. The apparent
11.8% hit gain shrank on repeat. A separate experiment replaced the
transaction status stream seek with a positioned read. It added about
16 bytes per hit and changed int4 and UUID hit CPU by −0.6% and +2.6%.
We kept the existing reader.

Fresh C and Lisp servers used the same 50,000 rows, three samples of
3,000 probes and `--skip-allocation`. CPU ratios give hit / miss medians.
Ready, peak and growth are serial MiB for C / Lisp. Depth 32 is diagnostic.

| Key | Serial CPU | Depth 32 CPU | Ready | Peak | Growth | Growth ratio 1 / 32 |
|---|---|---|---|---|---|---|
| int4 | 2.92 / 3.09 | 5.95 / 6.39 | 14.3 / 155.4 | 27.6 / 193.5 | 13.3 / 38.1 | 2.86 / 2.83 |
| int8 | 4.31 / 3.96 | 5.49 / 6.43 | 14.0 / 155.3 | 27.7 / 192.9 | 13.7 / 37.6 | 2.74 / 2.82 |
| UUID | 4.04 / 3.98 | 5.93 / 5.35 | 14.4 / 155.2 | 31.5 / 208.0 | 17.1 / 52.8 | 3.08 / 3.04 |
| UUID repeat | 3.74 / 4.14 | 6.40 / 5.13 | 14.2 / 154.9 | 31.5 / 205.5 | 17.2 / 50.6 | 2.94 / 3.05 |
| varchar(127) | 3.93 / 3.54 | 5.75 / 5.32 | 14.2 / 154.8 | 47.6 / 230.3 | 33.4 / 75.5 | 2.26 / 2.28 |
| 127-byte text | 4.13 / 3.72 | 4.99 / 5.02 | 14.2 / 155.2 | 49.5 / 230.7 | 35.3 / 75.5 | 2.14 / 2.06 |
| unprepared varchar(127) | 3.36 / 3.23 | 5.48 / 5.86 | 14.4 / 155.0 | 47.4 / 229.6 | 33.1 / 74.5 | 2.25 / 2.29 |

### Sync and resumable plans

On implicit Sync, commit already retires portals before releasing the
transaction's resources. Removing two further cleanup passes leaves one
registry scan. An idle Sync still clears leftover portals. A held cursor
survives commit, and a suspended portal remains available in an explicit
transaction. The portal lifecycle tests also exercised reload, snapshot
retention, quota errors and cleanup.

The static `pg_catalog` descriptors now have an index keyed by exact name
and OID. This avoids walking the list on every lookup of a public table
through the default search path. The live catalog, search path and prepared
plan validity checks are unchanged. Each resumable plan installs its pull
callback on the newly built root iterator. The same iterator owns close
and release. This saves one registration even for a plan that returns no rows.

At depth 32, the first Sync change alone reduced median int4 hit and miss
CPU by 1.4% and 2.2%. The following trials compare all three changes with
the original code in one server per key. Each version ran eight alternating
trials of 12,288 probes per outcome. The driver checked index plans, rows
and command tags. Times are median server CPU in ms per trial.

| Key | Hit before / after | Miss before / after | Bytes saved per hit / miss |
|---|---|---|---|
| int4 | 348.95 / 328.45 | 290.25 / 275.02 | 80 / 80 |
| int8 | 335.29 / 312.79 | 276.26 / 257.87 | 78 / 82 |
| UUID | 390.53 / 373.85 | 302.20 / 279.77 | 83 / 80 |
| varchar(127) | 436.47 / 411.36 | 344.51 / 319.75 | 79 / 78 |

Fresh server pairs used 50,000 rows, three samples of 3,000 probes,
one CPU and `--skip-allocation`. CPU ratios give hit / miss medians.
Ready, peak and growth are serial MiB for C / Lisp. Depth 32 is diagnostic.

| Key | Serial CPU | Depth 32 CPU | Ready | Peak | Growth | Growth ratio 1 / 32 |
|---|---|---|---|---|---|---|
| int4 | 3.94 / 3.35 | 4.52 / 5.11 | 14.0 / 154.8 | 27.4 / 192.7 | 13.4 / 37.8 | 2.83 / 2.91 |
| int8 | 3.91 / 3.22 | 4.38 / 5.17 | 14.3 / 155.1 | 27.9 / 193.2 | 13.6 / 38.1 | 2.80 / 2.83 |
| UUID | 3.79 / 3.61 | 5.27 / 5.44 | 14.4 / 155.0 | 31.6 / 205.6 | 17.3 / 50.6 | 2.93 / 2.90 |
| UUID repeat | 3.21 / 3.03 | 5.69 / 5.47 | 14.2 / 155.2 | 31.5 / 205.0 | 17.3 / 49.8 | 2.87 / 2.89 |
| varchar(127) | 3.78 / 3.54 | 5.42 / 5.54 | 14.2 / 155.2 | 47.7 / 229.5 | 33.5 / 74.3 | 2.22 / 2.25 |
| 127-byte text | 4.07 / 3.87 | 5.15 / 5.50 | 14.4 / 154.8 | 49.5 / 227.8 | 35.1 / 73.0 | 2.08 / 2.02 |
| unprepared varchar(127) | 3.04 / 3.29 | 5.77 / 5.31 | 14.2 / 155.2 | 47.6 / 229.7 | 33.4 / 74.5 | 2.23 / 2.43 |

## P08 tracking after local reader admission

At `d24efec0a10`, repeat the ten prepared and pipeline jobs from
[the earlier tracking probe](#p08-tracking-overhead-after-scan-reuse)
as supplemental measurements. Each job ran tracked first and untracked
second on the same core with fresh servers. Only Lisp changed settings.
All 240 records passed the literal index plan and growth accounting checks.

| Tracking | CPU medians ≤3× | CPU pairs ≤3× / ≤2× | RSS growth pairs ≤2× | Max growth KiB Lisp / C | Peak KiB Lisp / C |
|---|---:|---:|---:|---:|---:|
| On | 14/20 | 42/60 / 22/60 | 60/60 | 39,636 / 34,192 | 199,288 / 48,912 |
| Off | 20/20 | 60/60 / 36/60 | 60/60 | 35,744 / 34,028 | 195,512 / 48,720 |

All tracked median misses occurred at depth 32. The hit and miss ratios
were 3.135× and 3.468× for int4, 3.225× and 3.308× for int8, and
4.334× and 3.195× for text. UUID passed at 2.598× and 2.787×.

C CPU also varied substantially between the fresh-server series.
For text hits, C took a median 26.38 ms in the tracked series and
36.79 ms in the untracked series. Lisp took 114.35 and 82.50 ms.
To isolate tracking, alternate off/on/on/off three times per outcome
at depth 32 on one Lisp server per type. Each tracked batch verified
3,000 calls, zero plans, the expected row count and stable query identity.
Tracking cost more CPU in 49/60 comparisons. Median paired increases
were 9.43% CPU, 6.62% elapsed and 219 allocated bytes per lookup.
For text alone the CPU increase was 10.77% across hits and misses.
The fresh-server gap overstates the measured cost of tracking for text.
Keep the shared pipeline path in scope for the integer and text gaps.

Local archive `../pg-ha-artifacts/pg-stat-cost.8ijUOy` contains the
drivers, samples, checks and summary in `report.txt`.

## P08 single-client extended queries

At `c5b10ba469f`, keeping an idle second connection open cut CPU for
one active client in 59/60 tracked pipeline comparisons. Median paired
CPU fell 15.33%. The backend count controlled both mutex spinning and
access to local frame admission, prepared dependency checks, B-tree
branch copies and clean-page reads. The seven extended message types
now use those paths even with a lone connection. Other frames keep
the existing policy. As in [PostgreSQL Bind](../backend/tcop/postgres.c),
each lookup still starts its portal and uses its own snapshot. Every
request includes Sync.

The cache-only prototype won 41/60 same-server pairs (−4.79% CPU).
On that build, switching on the remaining concurrent paths won 43/60
(−8.82%). These are separate comparisons. On the final build, alternate
the complete policy off/on/on/off three times per type and outcome in
one server per type. Each batch verified 3,000 calls, zero plans and
the expected rows. The new policy won 46/60 pairs with median changes
of −8.98% CPU, −6.19% elapsed and +0.02% allocation.

Compare separate builds with C on 50,000 rows per key type. Use UUID,
int8, text, int4 and varchar(127), 3,000 reads per sample, hits and
misses, alternating measurement order. Tracked runs used CPU 14 and
untracked runs used CPU 0. Only Lisp enabled tracking. Compare each
row to its own parent measurements. These supplemental results leave
Suite v1 unchanged.

| Tracking | Depth | CPU wins | Paired CPU | Median CPU / C | CPU pairs ≤3× | CPU pairs ≤2× |
|---|---:|---:|---:|---:|---:|---:|
| On | 32 | 52/60 | −17.99% | 2.535 → 2.155 | 51 → 59 | 4 → 20 |
| On | 1 | 15/20 | −3.26% | 1.910 → 1.769 | 20 → 20 | 17 → 18 |
| Off | 32 | 51/60 | −9.88% | 2.473 → 2.056 | 53 → 59 | 7 → 24 |
| Off | 1 | 17/20 | −10.32% | 1.802 → 1.620 | 20 → 20 | 16 → 19 |

All 20 hit and miss CPU medians met 3× in each mode. Tracked pipeline
hits and misses reached 2.320× / 2.680× for int4, 2.130× / 2.197× for
int8 and 2.161× / 1.977× for text. One tracked UUID miss took 3.521×
and one untracked int8 hit took 3.075×. Both builds met 2× growth on
all 160 pairs. Maximum RSS in KiB for parent / candidate / C was
197,120 / 198,076 / 49,116 with tracking and 196,096 / 196,484 / 48,960
without it. Maximum growth was 37,532 / 37,964 / 34,668 and
35,772 / 36,452 / 34,496 respectively.

The cache-only prototype raised P01 mixed allocation 22.46% in three
pairs. The final build kept all nine four-client P01 controls at 3× CPU
and 2× growth, with seven at 2× CPU on both builds. Mixed allocation
fell 1.49%, but concurrent scan CPU rose 25.10%. Across 12 additional
fresh starts per workload, mixed CPU fell 3.23% and allocation rose
1.80%. Scan CPU rose 1.18% and allocation rose 0.05%. All 24 met 3× CPU
and 2× growth, including all 12 scans at 2× CPU. Maximum candidate peak
and growth across the 33 controls were 161,008 and 508 KiB.

Local archive `../pg-ha-artifacts/pg-stat-profile.nLyPu8` holds CPU
profiles, the idle-client probe and the cache-only prototype. The
`combined/` directory holds the final patch, drivers and raw measurements.

Strict compilation, formatting, 2,602 Rove tests, 1,178 legacy checks,
statement statistics, physical replay, WAL crash recovery and shutdown
passed. Portal snapshots, catalog transactions, TRUNCATE across portal
phases, concurrent index DDL and portal lifecycle including reload passed.
