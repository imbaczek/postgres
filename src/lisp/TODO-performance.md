[Development TODO](TODO.md) · [Benchmarking](BENCHMARKING.md)

## P28 follow-ups after the coverage and holdout pass

The [P28 paired measurements](BENCHMARKING.md#p28-coverage-bitmap-and-sparse-write-qualification)
closed the large full-page WAL amplification on covering-index sparse writes:
70 of 450 WAL medians exceeded 3× C at baseline, versus four on the final
tree. The matrix still has 83 CPU medians above 3× C. Retain all five data
types, plain-index controls, quiet/churn variants, and 0/25/75/100% VM
coverage when changing these paths.

- [ ] Profile the remaining sparse-write CPU phases, especially 25%, 75%,
  and 0% visibility where matched medians are 4.77×, 4.52×, and 4.33× C.
  Separate heap/index page work, WAL encoding, visibility checks, and GC.
  Preserve the 450-case C pair and snapshot/restartpoint/promotion controls.
- [ ] Isolate the four remaining covering-matrix WAL misses: int4/numeric
  churn/plain second VACUUM at 3.05× C, and int8/UUID churn/covering 75%
  visibility at 4.79×/4.66×. Compare actual page changes and C full-page
  image records before changing WAL policy.
- [ ] Repeat the 100,000-document trigram write controls with JSONB GIN
  DELETE and VACUUM on the same frozen tree. COPY is now 2.30× C CPU and
  1.1 MiB RSS growth, but earlier trigram DELETE still took 3.32× C and
  the JSONB GIN sparse-write holdouts exceeded 3× CPU with large VACUUM WAL.
  Keep different document distributions as holdouts.
- [ ] Extend the production-only `sb-cover` pass beyond the current 59.80%
  expression and 51.43% branch coverage with client workloads. Target
  uncovered crash/error and iterator cleanup paths that can change results;
  keep `pg-are` out of the denominator and avoid vacuous coverage tests.

## Fixed qualification baseline

Use the [frozen P01–P11 suite](BENCHMARKING.md#fixed-p01p11-qualification)
for qualification. The [first run](BENCHMARKING.md#december-18-2026-baseline)
passed 112/167 CPU phases, 167/167 RSS growth phases and 29/29 diagnostics.
All 1,285 paired observations count. The historical pass counts below
describe different selections. Keep the v1 denominator fixed. Use paired
A/B measurements, medians, 2× headroom and holdout checks to evaluate
changes. Reserve full runs for qualification and report both phase and
observation counts. See the [scan and portal evidence](BENCHMARKING.md#december-18-2026-scan-and-portal-changes).

The [window peer and projection qualification](BENCHMARKING.md#suite-v1-after-window-peer-and-projection-changes)
at `92a95349b14` passed 167/167 phases and 1,285/1,285 pairs for both
CPU and RSS growth within 3×, plus 29/29 diagnostics. Independent checks
passed 121/121 CPU medians, 360/363 CPU pairs and 363/363 RSS growth
pairs. Three P03 bounded ranges each had one CPU miss.
The [P03 follow-up](BENCHMARKING-diagnostics.md#p03-bounded-range-tail-checks)
on the same engine passed 54/54 CPU pairs for those three phases and
809/810 across six full range matrices. Repeated probes still showed
occasional misses under concurrent load. Run the standalone range check
separately when diagnosing these tails.
The remaining 5000 bp LIMIT 10000 miss is consistent with
[insert-triggered autovacuum](BENCHMARKING-diagnostics.md#p03-autovacuum-overlap-on-the-broad-bounded-range).
Six timed overlaps exceeded 3× process CPU. All six immediate repeats passed.

The [shared page admission qualification](BENCHMARKING.md#suite-v1-after-shared-page-admission-changes)
at `8a0f98ab596` passed 167/167 CPU medians, 161/167 complete phases
and 1,278/1,285 pairs at 3×. All seven misses were in P11, where
all 28 medians passed 2×. [Alternating P11 checks](BENCHMARKING.md#alternating-p11-checks-after-shared-page-admission-changes)
gained 43 pairs at 2× across 1,736 comparisons. Watch primary UUID
(140 → 131/186). Every Suite v1 growth pair met 2× and all 29
diagnostics passed. At 2× CPU passed 159 medians, 125 phases and
1,133 pairs. All eight median misses were point reads. Only the
two text127 medians exceeded 2× in both recent qualifications.
The four independent groups passed 121/121 CPU medians and 359/363
pairs at 3×. P02 sorts in rows, counters and timing modes remain
above 2× across both runs. Keep P01 indexed insertion and short
bounded ranges as controls.

The [shared heap visibility qualification](BENCHMARKING.md#suite-v1-after-shared-heap-visibility-reads)
at `4e312ddad4b` passed 167/167 CPU phases and 1,285/1,285 pairs
at 3×. Every RSS growth pair met 2× and all 29 diagnostics passed.
At 2× CPU passed 158 medians, 143 phases and 1,240 pairs. Only the
parameterized index join exceeded 2× on median in each of the three
qualifications ending there (2.004×, 2.067× and 2.042×). The independent
groups passed 121/121 CPU medians and 358/363 pairs at 3×. Keep
serial mixed transactions, bounded ranges and concurrent builds in
the controls. The separate post-delete VACUUM gap remains open.

[Scattered equality probes](BENCHMARKING-probes.md#scattered-index-and-heap-probes-under-a-read-lease)
kept all 72 supplemental join CPU medians within 3× and raised 2×
medians from 31 to 40. Track the six misses on cases with pin reuse
and the repeated varchar costs. The frozen P05 subset passed 45/45
at 3× with parameterized index joins still above stretch at 2.372×.

The [window state qualification](BENCHMARKING.md#suite-v1-after-window-state-reuse)
at `203c6166e1a` held 167/167 CPU medians and 166/167 complete phases
at 3×. Two P11 int4 view samples missed, leaving 1,283/1,285 pairs.
Every growth pair met 2× and all 29 diagnostics passed. At 2× CPU
fell to 151 medians, 126 phases and 1,181 pairs. P08 lost 21 pairs
despite better UUID results. Keep int8 hits and text reads in paired
comparisons. The holdouts passed 121/121 CPU medians and 355/363
pairs at 3×. Watch P04 partial expression lookup and external build.

The [packed window qualification](BENCHMARKING.md#suite-v1-after-packed-window-sorts)
at `b96433d83da` held 167/167 CPU medians, 166/167 complete phases and
1,284/1,285 pairs at 3×. Every growth pair met 2×. At 2×, CPU passed
160 medians, 142 phases and 1,202 pairs. P11 UUID view missed once.
The tracking-off diagnostic needed a startup retry after a port collision
to complete 29/29. All 121 supplemental CPU medians passed, with three
single misses in bounded ranges. Keep UUID prepared and pipeline reads
in the stretch comparison. Text to int4 now costs 1.510× C.

The [private replacement qualification](BENCHMARKING.md#suite-v1-after-private-replacement-pages)
at `2f87dedf53d` passed 167/167 CPU medians, 166/167 complete phases,
1,284/1,285 pairs at 3× and all 29 diagnostics. CPU at 2× rose to
162 medians and 1,210 pairs. All RSS growth pairs passed 2×.
P11 primary UUID direct missed once. The four supplemental groups
passed all 121 CPU medians and 361/363 pairs at 3×. P03 bounded
LIMIT 10000 at 5,000 basis points and P04 external concurrent build
each missed once without measured GC. Keep deletion cleanup separate
from these groups. It still missed 93/96 CPU pairs in the
[vacuum comparison](BENCHMARKING-diagnostics.md#p03-vacuum-of-single-row-inserts).
The [separate DELETE diagnostic](BENCHMARKING-diagnostics.md#separating-delete-from-vacuum)
also missed all 96 DELETE pairs at 3× CPU, median 5.847×. Keep those
timings separate from the 396 cleanup pairs.
With [integer DML filtering](BENCHMARKING-diagnostics.md#filtering-integer-dml-before-allocating-candidate-rows),
paired DELETE CPU fell 17.27% to a median 4.776× C. Combined DELETE
and VACUUM CPU fell 7.23%. Post-delete VACUUM still missed all 96
CPU pairs in the unchanged cleanup run. The [stage profile](BENCHMARKING-diagnostics.md#cpu-inside-post-delete-vacuum)
puts 22–45% of indexed cleanup CPU in heap slot reuse. A [packed copy](BENCHMARKING-diagnostics.md#packed-heap-proposals-and-delete-scan-costs)
still needed to walk every tuple and saved only 1.71% after subtracting GC CPU.
Leave that approach aside. [Shared visibility checks](BENCHMARKING-diagnostics.md#sharing-page-visibility-during-writer-scans)
reduced DELETE CPU 5.03% across 96 pairs, with 7.13% savings on integer
tables and 0.71% on varchar. Both builds passed just 6/96 at 3×.
Track varchar and separate-transaction inserts independently.
With [offset-only DELETE batches](BENCHMARKING-diagnostics.md#passing-qualified-heap-offsets-to-delete),
CPU fell 12.57% and allocation fell 26.95%. All nine DELETE medians
still exceeded 3×. Integer cases reached 3.681× and varchar 7.153× C.
The combined DELETE and VACUUM cost fell 7.33% across 96 pairs.
With [direct integer comparisons](BENCHMARKING-diagnostics.md#reading-integer-predicates-directly-from-heap-pages),
DELETE CPU fell another 24.01% and 3× passes rose from 2 to 45 of 96
in a fresh comparison. Bulk and shuffled integer medians met 3×.
Separate inserts and varchar still missed, and post-delete VACUUM
remained near 5× C. Combined CPU fell 10.99%.
The [exclusive CPU profile](BENCHMARKING-diagnostics.md#separating-publication-cpu-from-vacuum-page-work)
puts slot reuse at 7–13% of indexed cleanup after accounting for
publication separately. Even excluding all publication CPU leaves
every varchar median above 3×. [Packing visible survivors during the scan](BENCHMARKING-diagnostics.md#packing-visible-survivors-during-the-heap-scan)
eliminated the initial page copy and separate compaction and freeze
walks on eligible pages. Post-delete CPU fell 6.63% in 67/96 wins
and all-phase 3× passes rose from 293 to 294 of 396. All nine
cleanup medians still miss. Watch initial int8 VACUUM and the
varying-density shuffled int8 control. Further work needs to address
both page staging and durable publication.
[Reusing private visibility map pages](BENCHMARKING-diagnostics.md#reusing-visibility-map-pages-during-row-changes)
cut DELETE CPU 8.82% and allocation 75.21%. DELETE passed 48/96
at 3× and combined DELETE plus VACUUM CPU fell 5.81%. The original
cleanup run kept 28/38 passing medians but lost three 3× pairs net.
Track repeat heap varchar GC and separate-insert costs. The two
varchar layouts and separate inserts still miss the DELETE target.
The [DELETE profile](BENCHMARKING-diagnostics.md#delete-execution-and-publication-costs)
places 53–55% of bulk and indexed varchar CPU in publication.
Even subtracting encoding and append leaves bulk heap varchar at
3.606× C. Address application and execution together. Copying shared
clean hits saved no read calls and was discarded.
[Using all-visible pages during DELETE](BENCHMARKING-diagnostics.md#using-all-visible-pages-during-delete)
cut CPU 9.43%, bringing both separate-insert integer medians under 3×.
All six integer medians passed. All three varchar medians still missed,
and indexed varchar rose 7.44% in the separate builds. Track the P01
allocation control. Combined DELETE and VACUUM CPU fell 4.92%.
  [Clear visibility ranges](BENCHMARKING-diagnostics.md#visibility-map-lookups-during-deletion-cleanup)
  eliminated individual status reads but won only 37/72 cleanup pairs.
  Leave that approach aside. The compactor accepted 13,320/13,320
  attempts. Page staging and append together accounted for a median
  90.80% of allocated bytes across 30 VACUUMs.
  The [publication trace](BENCHMARKING-diagnostics.md#p03-publication-after-pruning)
  found all 5,085 indexed first-pass images already deferred.
  Slot reuse still publishes a second image after index cleanup.
  [Compact replay from retained images](BENCHMARKING-diagnostics.md#compact-replay-from-retained-pruned-images)
  reduced process write volume 19–30% on indexed layouts but raised allocation 4.61%
  and slowed both bulk integers. Leave the WAL format alone. Revisit
  only with a way to avoid staging another full local image.
  The [paired CPU breakdown](BENCHMARKING-diagnostics.md#how-much-can-the-second-heap-pass-save)
  leaves every median above 3× even after subtracting reuse publication.
  Removing the entire second pass in the estimate still leaves all
  three varchar layouts over target. Address first-pass preparation
  and publication together across indexed and heap-only layouts.
  [Reusing maintenance record capacity](BENCHMARKING-diagnostics.md#reusing-maintenance-record-capacity-across-vacuums)
  cut cleanup allocation 37.63% but left all nine CPU medians above
  3× and raised total measured CPU. Skip further pool sizing trials.
  [Packed transaction status hits](BENCHMARKING-diagnostics.md#p03-packed-transaction-status-hits)
  cut scan and ANALYZE CPU 7.77% across single-row loads. All 24
  passed 2×. The complete comparison reached 297/396 CPU pairs at
  3× and 396/396 growth pairs at 2×. Watch initial bulk VACUUM.
  Cleanup still missed all nine medians and 94/96 CPU pairs.
  [Retaining retired pages across scans](BENCHMARKING-diagnostics.md#retired-pages-across-vacuum-statements)
  cut allocation 26.80% but won only 27/48 cleanup CPU pairs and
  slowed heap varchar 7.63%. Keep recycling local to the scan.
  [Heap validation after DELETE](BENCHMARKING-diagnostics.md#vacuum-page-validation-after-delete)
  needed zero comparison reads in 13,542 checks across all nine layouts.
  Preserve the fallback for concurrent modifications.
  [Cleanup CPU and page changes](BENCHMARKING-diagnostics.md#p03-cpu-above-target-and-page-changes-after-pruning)
  put 392.44 of 393.58 excess ms in post-delete VACUUM. Every indexed
  second-pass proposal in the trace changed only line pointers while
  rebuilding 32.08 MB of survivor tuples. Preserve the visibility checks
  and durable index boundary. Varchar accounts for 98.8% of excess CPU
  in the separate DELETE diagnostic.
  [Retaining a packed copy](BENCHMARKING-diagnostics.md#retaining-packed-pages-for-slot-reuse)
  skipped the survivor walk on 13,152 proposals but won only 18/40 indexed
  CPU pairs. Avoid adding another page copy to prove visibility.
  [Repeated pruning of frozen pages](BENCHMARKING-diagnostics.md#repeated-pruning-of-frozen-pages)
  cut later cleanup CPU 13.46% in 107/120 wins. The ordinary controls
  held at 295/396 CPU pairs at 3×. All 96 post-delete pairs still
  missed in both builds.
  [Smaller maintenance records](BENCHMARKING-diagnostics.md#smaller-maintenance-records-during-cleanup)
  improved buffer reuse but left median CPU flat over 12 deletion
  samples and slowed forced freeze by 7.87%. Leave record sizing alone.
  [LZ4 maintenance compression](BENCHMARKING-diagnostics.md#lz4-during-post-delete-vacuum)
  reduced WAL 63.44% but lost 36/36 CPU pairs. Even subtracting
  decoder time left all 24 traced pairs slower than default.
  [Sharing a DELETE image across both pruning passes](BENCHMARKING-diagnostics.md#pruning-and-slot-reuse-from-the-same-delete-image)
  cut combined WAL by 50.19% but saved only 1.05% median CPU with
  11.76% more allocation. Combined CPU rose on both heap-only
  controls in a separate run. Keep receipt collection off DELETE.

The [local reader qualification](BENCHMARKING.md#suite-v1-after-local-reader-admission)
at `becb504dacd` passed 167/167 CPU medians, 165/167 complete phases,
1,283/1,285 CPU pairs at 3× and 29/29 diagnostics. At 2×, 151 CPU
medians and 1,164 pairs passed, up seven medians and down 26 pairs.
Every growth pair met 2×. Both misses were P11 primary samples.
All 121 supplemental CPU medians met 3×. Watch P03 bounded LIMIT 10000
at 100 basis points (2.960×), P09 shuffled and text rewrite CPU and
P11 primary varchar across paired builds.

The [paired P03 and P11 checks](BENCHMARKING.md#paired-range-and-view-checks-after-local-reader-admission)
passed all 270 range CPU pairs at 3× per build. The newer build passed
1,734/1,736 P11 CPU pairs at 3× and gained 11 pairs at 2×. The
qualification losses did not repeat. Keep the original scores.

The [paired P09 comparison](BENCHMARKING-storage.md#p09-after-local-reader-admission)
reproduced the shuffled and text ALTER slowdowns in 12/12 pairs.
Both incurred GC during ALTER. Including setup, all 12 comparisons
used less CPU and median allocation fell by 13.7–13.8 MB per case.
Keep tracking both timing boundaries and peak growth.

The [P09 decimal reader](BENCHMARKING-storage.md#p09-decimal-input-during-heap-rewrites)
reduced text ALTER CPU from 2.110× to 1.549× C. All 18 rewrite pairs
passed 3× CPU and 2× RSS growth, with 17 at 2× CPU. Track shuffled
integer CPU in the next qualification. It rose 2.8% in fresh timings
and 5.3% in separate-build batches.

The [P09 private replacement writer](BENCHMARKING-storage.md#p09-private-replacement-pages)
won 18/18 fresh ALTER CPU comparisons. Shuffled int4 to int8
fell from 2.324× to 1.608× C. Text to int4 still collected during
ALTER and reached 2.100×. All 18 growth comparisons met 2×.

The [shared clean read qualification](BENCHMARKING.md#suite-v1-after-shared-clean-reads)
at `0d5a4e44347` passed 167/167 CPU medians, 165/167 complete phases,
1,283/1,285 CPU pairs at 3× and 29/29 diagnostics. At 2×, CPU passed
1,190 pairs and RSS growth passed all 1,285. All 121 supplemental CPU
medians met 3×. The two individual misses were P08 text127 hit
sample 2 and P11 shuffled UUID bounded sample 22.

The [scan and vacuum qualification](BENCHMARKING.md#suite-v1-after-scan-reuse-and-vacuum-changes)
at `29dccbd250a` passed 165/167 CPU medians, 162/167 complete phases,
1,278/1,285 CPU pairs at 3× and 29/29 diagnostics. Every growth pair
met 2×. At 2× CPU, 1,158 pairs passed. All 121 supplemental CPU
medians met 3×.

- [x] Profile [P08 pipeline costs](BENCHMARKING-probes.md#p08-pipeline-costs-after-scan-reuse)
  across UUID, int8 and text. Check int4 and varchar(127) controls.
- [x] Bring UUID pipeline hit and miss medians below 3×.
  At `0d5a4e44347` they reached 2.458× and 2.561× with all six
  samples passing, after 3.094× and 3.183×. Fewer page pins gave
  inconsistent results and the status cache experiment covered hits only.
  An alternating comparison on CPU 16 still missed 7/24 UUID pairs
  at 3×, with both medians under 3×. Keep all samples in the score.
- [x] Check whether fixed-width projections can avoid unnecessary TOAST
  index leases. With identical keys, the [P08 declared width comparison](BENCHMARKING-probes.md#p08-declared-width-and-toast)
  measured 433 extra bytes/read and 7% extra CPU for text against
  varchar(127). Against varchar(1024), the CPU gap fell to 0.2% and
  the allocation gap rounded to zero. [Omitting the second lease](BENCHMARKING-probes.md#fixed-width-terminal-probes)
  saved 12.47% allocation with four clients but split CPU wins 6/12 in
  both pipelined comparisons. Discarded the prototype.
- [ ] Reduce contention on [concurrent prepared reads](BENCHMARKING-probes.md#p08-concurrent-prepared-reads).
  Adaptive waiting reduced four-core CPU in 50/50 pairs, from 7.491×
  to 4.822× C. [Branch reuse](BENCHMARKING-probes.md#p08-session-branch-reuse)
  then won 46/50 in a separate comparison (5.182 → 4.361× C).
  All 50 still missed 3× CPU and met 2× RSS growth.
  [Shared clean reads](BENCHMARKING-probes.md#sharing-resident-clean-pages)
  won 61/100 pairs across both startup orders (4.630 → 4.347× C).
  All ten medians still miss 3×. Watch UUID, int4 and varchar across
  independent servers. [Prepared reader validation](BENCHMARKING-probes.md#p08-prepared-reader-validation)
  remains expensive, but its reuse prototype slowed shallow reads.
  Isolating saved dependency checks saved 7.50% CPU in a read-only
  probe. Preserve checks before and after registration, including
  in-place DDL changes. Shortening the XID wrap gate alone saved only
  1.35% with settlement intact and was discarded.
  Monitor mixed transactions and single-session varchar separately.
  [Sizing the shared directory](BENCHMARKING-probes.md#p08-shared-directory-sizing)
  cleared the measured varchar collisions and raised four-client
  3× CPU passes from 87 to 95/100. All ten medians passed. Watch
  int8 misses and text hits, slower in both comparisons.
  At one million rows the larger directory reduced vector reuse.
  [Delaying publication at capacity](BENCHMARKING-cache.md#publication-under-eviction-pressure)
  cut varchar hit allocation 42% and won 11/12 hit CPU comparisons
  across two same-server experiments. Monitor misses and bigint
  separately. At 50,000 rows, four-client 3× CPU passes slipped
  from 81 to 78/100. Bigint misses still exceeded 3× on median.
  [Second chance for published pages](BENCHMARKING-cache.md#second-chance-for-published-pages)
  cut million-row varchar CPU 5.73% and allocation 10.83% across 28
  comparisons. Fresh CPU passes at 3× fell from 30/30 to 27/30, with
  all three losses on bigint misses. Four-client controls dropped
  from 93/100 to 72/100. Separate
  traces never entered the full-cache sweep on bigint or the smaller
  tables. Investigate four-client bigint and UUID variation separately.
  [Identical servers](BENCHMARKING-probes.md#p08-scheduling-across-identical-servers)
  differed by 11.42% on median CPU relative to the slower instance.
  Moving a client off a sibling core and fixing backend placement
  did little. Separate socket and lock waits before changing scheduling.
  [Transaction cleanup](BENCHMARKING-probes.md#p08-transaction-cleanup-without-an-assigned-xid)
  reduced voluntary switches 16.55% in the compiled comparison. Skipping
  redundant logical status updates brought four-core CPU passes from
  84 to 97/100 at 3×. All ten medians passed. UUID misses rose 6.07%
  to 2.808×. All 100 one-core CPU pairs passed 3× and all 200 read
  comparisons passed 2× growth. Profile Bind and snapshot acquisition
  together if four-core misses persist.
- [x] Prototype [backend-local frame admission](BENCHMARKING-probes.md#four-client-admission-contention).
  Isolating admission while retaining shared transaction state and query text
  publication saved 10.81% CPU in a read-only diagnostic (58/60 wins).
  Model the handoff on PostgreSQL's [fast-path lock transfer](../backend/storage/lmgr/lock.c).
  Limit local ownership to one outer frame per registered backend.
  Close admission before collecting local credits into the global drain.
  Always take the global lock before a backend lock when both are needed.
  Verify races with cancellation, parking, termination, reload and shutdown,
  including interrupted closure, physical slot cleanup and PID reuse.
  Preserve query generations on retries and deferred cancellation on reopen.
  [Transferring active frames to the drain](BENCHMARKING-probes.md#backend-local-frontend-admission)
  won 56/100 four-core CPU comparisons (3.712 → 3.497× C, 5 → 16
  pairs at 3×). All ten medians still miss. Same-server CPU fell 13.12%
  in 60/60 wins. Watch whole-build UUID, int8 and short P01 mixed CPU.
- [x] [Reuse dependency checks across concurrent prepared reads](BENCHMARKING-probes.md#concurrent-prepared-scan-validation)
  until the next potential catalog edit. Four-core CPU fell in 96/100
  comparisons (3.993 → 3.252× C). Int8 misses met 3×.
- [x] [Reprofile concurrent readers](BENCHMARKING-probes.md#reader-contention-after-dependency-reuse).
  Neither skipping the startup mutex nor combining virtual reader
  enrollment with registration gave a consistent improvement.
- [x] [Isolate virtual reader registration](BENCHMARKING-probes.md#isolating-virtual-reader-registration).
  Private registration tables saved 5.50% CPU and one slot per backend
  saved 9.59% in 56/60 four-core wins. Neither diagnostic supports DDL.
- [x] [Transfer local reader grants](BENCHMARKING-probes.md#transferring-local-reader-grants)
  before shared observers inspect the registry. Four-core pairs at 3×
  rose from 62 to 72 of 100. Alternating admission modes on the final
  build saved 9.42% CPU in 54/60 wins.
- [x] [Compare two instances of the same build](BENCHMARKING-probes.md#separating-reader-admission-from-server-variation).
  Both beat the parent on all 12 varchar batches. Local admission won
  111/120 comparisons within the same process. Isolating B-tree lease
  state and combining snapshot release locks gave small gains and were
  discarded.
- [ ] Close four-core text hits and misses consistently (3.176× and
  3.273× in the first comparison, 3.028× / 2.791× and 2.900× / 2.840×
  in the follow-up). Monitor varchar and int4 across independent servers.
  Preserve one-core and mixed controls. Keep compiler caches separate
  from reload tests.
  [Clean TOAST index extent checks](BENCHMARKING-probes.md#p08-toast-index-extent-checks)
  brought text to 2.644×/2.432× with 19/20 CPU pairs within 3×.
  All five types together passed 76/100 CPU pairs at 3× and 100/100
  RSS growth pairs at 2×. UUID and int4 hits still exceeded 3×.
  [Terminal transaction status reuse](BENCHMARKING-probes.md#p08-terminal-transaction-status-reuse)
  then brought all ten four-core medians within 3×. Hits won 50/50
  comparisons. All outcomes together passed 99/100 CPU pairs at 3×
  and 100/100 RSS growth pairs at 2×. One varchar hit remained at
  3.030×. Check consistency at the next broad qualification and track
  one-core int4 (+7.40% CPU). Avoid tuning a single outlier.
  The [four-client repeat](BENCHMARKING-probes.md#p08-four-client-consistency-after-index-builds)
  at `83ea6ad5f52` held all ten CPU medians and 97/100 pairs within
  3×, including 20/20 for text. All growth pairs passed 2×. Keep
  int8 in both startup orders. It missed three four-core samples in
  the second block and cost 2.51% more CPU across both one-core controls.
  [Rechecking prepared scans after registration](BENCHMARKING-probes.md#p08-prepared-scan-checks-after-reader-registration)
  reduced four-core CPU 10.66% and raised passes from 83 to 94/100.
  All ten medians met 3×, including text at 2.239× / 2.157×. Five
  int4 pairs and one UUID hit still missed. All 100 one-core and 12
  mixed CPU pairs passed 3×. Mixed CPU rose 1.00%.

The [join and VALUES qualification](BENCHMARKING.md#suite-v1-after-join-and-values-changes)
at `d495a3a06fc` passed 167/167 CPU medians, 162/167 complete phases,
1,280/1,285 pairs at 3× and 29/29 diagnostics. Every growth pair met
2×. CPU pairs at 2× fell from 1,162 to 1,130, including 35 fewer P11
pairs. P05 gained six. All 121 supplemental CPU medians met 3×.

- [x] Measure [P01 tracked point reads](BENCHMARKING-diagnostics.md#p01-tracked-point-reads)
  and mixed transactions. Reusing validated plans cut tracked CPU in
  30/32 pairs and allocation in 32/32. All 12 tracked P01 pairs passed
  3× CPU and all 30 tracked P08 simple read pairs passed 2×. Monitor
  untracked four-client mixed CPU, up 4.02% in the warm comparison.
- [x] Reuse validated [P08 tracked prepared scans](BENCHMARKING-diagnostics.md#p08-tracked-prepared-reads)
  with independent portal statistics. CPU improved in 48/48 warm and
  60/60 fresh comparisons. Tracked medians at 3× rose from 1 to 18 of 20.
- [x] Check [pipeline misses with tracking enabled](BENCHMARKING-probes.md#p08-tracking-overhead-after-scan-reuse).
  Collecting statistics added 7.54% median CPU across five types.
- [x] Close [tracked pipeline median gaps](BENCHMARKING-probes.md#p08-single-client-extended-queries)
  for int4, int8 and text. After [isolating tracking costs](BENCHMARKING-probes.md#p08-tracking-after-local-reader-admission),
  enabling local frame admission and validated reads for single-client
  extended queries brought all 20 medians in each mode within 3× CPU.
  Watch the tracked UUID miss and untracked int8 hit in longer runs.
- [x] Drain [compact hash buckets in aggregates](BENCHMARKING-joins.md#consuming-compact-hash-buckets-in-aggregates).
  Projection, right and full joins won 85/90 three-query CPU pairs
  and 27/30 long pairs. All 15 P05.join medians passed 3×. Watch the
  right join at qualification after a slower fresh median of 2.512×.

The [indexed read, join and window qualification](BENCHMARKING.md#suite-v1-after-indexed-reads-joins-and-windows)
at `14e4e9b404e` passed 167/167 CPU medians, 164/167 complete phases
and 1,282/1,285 observations at 3×. All RSS growth pairs met 2× and
29/29 diagnostics passed. At 2× CPU, pairs rose from 1,128 to 1,162.
All three misses at 3× were P11 samples. All 121 supplemental CPU
medians passed 3×, with P02 plain join at 2.996×. The
[P05 setup comparison](BENCHMARKING-writes.md#p05-heap-projection-setup)
traced the 12–26 MiB increase to loading after transaction pools grew.
Batching independent heap projections cut setup CPU 75% and allocation
70% across nine types. All 27 matched setup pairs passed 3× CPU and
2× RSS growth. All 27 frozen spill pairs passed 2× on both measures.
Across the last three runs, twelve P08 point and six P05 join phases
consistently exceeded 2× median CPU.

The [aggregate and indexed INSERT qualification](BENCHMARKING.md#suite-v1-after-aggregate-and-indexed-insert-changes)
at `ace62e06572` retained 167/167 CPU medians, 165/167 phases and
1,283/1,285 pairs at 3×. All RSS growth pairs met 2× and all 29
diagnostics passed. CPU pairs at 2× fell from 1,158 to 1,128,
including 19 fewer point reads. Two P11 misses repeated. A separate
probe observed GC during both of its misses at different positions.
The supplemental P03 broad equality range with LIMIT 10 rose from
2.571× to 3.189× without measured GC. The [indexed scalar sort follow-up](BENCHMARKING-diagnostics.md#p03-indexed-scalar-top-n-input)
brought that median to 1.630× and all 45 equality pairs under 2×.
All 45 range medians met 3×. Two ordered composite samples missed
without measured GC, leaving the full matrix at 133/135 CPU pairs.

The [scan and transaction qualification](BENCHMARKING.md#suite-v1-after-scan-and-transaction-changes)
at `85254049d4c` passed 165/167 CPU phases, 167/167 CPU medians
and 1,283/1,285 CPU pairs at 3×. All RSS growth pairs met 2×.
All 29 diagnostics passed. Two P11 int8 samples also missed in the
standalone run. All 121 supplemental CPU medians met 3×. P02 timing
scan and point reads were above 2.6× in both qualifications. The P04
ordinary external build rose from 2.61× to 2.87× with median allocation
up from 812,112 to 879,184 bytes. Check these under sustained load.

The [projection and window qualification](BENCHMARKING.md#suite-v1-after-projection-and-window-changes)
at `bf3f463a3e5` passed 163/167 complete CPU phases, 167/167 CPU
medians and 1,281/1,285 CPU pairs at 3×. All RSS growth pairs passed
2× and all 29 diagnostics passed. Four P11 misses repeated at the
same sample positions. All 28 view medians met 2×. Monitor interval
and float8 spill growth, up about 16 MiB each. All 27 spill pairs
passed both 2× targets. Separately, all 121 supplemental CPU medians
met 3× and all 363 RSS growth pairs met 2×.

The [index and wire qualification](BENCHMARKING.md#december-18-2026-index-and-wire-qualification)
at `18731a9657e` passed 164/167 CPU phases, 1,282/1,285 observations and
29/29 diagnostics. All CPU medians met 3× and all RSS growth pairs met
2×. P05, P07, P09, P10 and all P08 simple reads passed every 3× pair.
P08 int8 pipeline misses, P11 int8 views and P11 nested UUID views each
exceeded 3× once. None repeated from the previous qualification.

The [December 19 qualification](BENCHMARKING.md#december-19-2026-suite-v1-qualification)
at `0c67efd907a` passed 167/167 phases and 1,285/1,285 pairs at 3× for
both metrics. At 2× all RSS growth pairs and 1,019 CPU pairs passed,
covering 101 complete phases. All 29 diagnostics passed. Keep separate
paired checks for workloads outside the scored groups.

The [December 20 qualification](BENCHMARKING.md#december-20-2026-suite-v1-qualification)
at `28fe5b5dd14` passed 166/167 CPU phases, 1,284/1,285 CPU pairs and
all RSS comparisons at 3×. All CPU medians passed. At 2×, CPU passed
120 phases and 1,110 pairs. Two P03 hooks in the previous harness missed
new scan paths, leaving 27/29 diagnostics in the recorded run. Track
P09 shuffled rewrite CPU, up 15.6% since December 19. The
[paired rewrite check](BENCHMARKING-storage.md#p09-rewrite-timing-and-collection)
reproduced a 9.7% increase and traced the extra GC to index key
extraction. With setup included, all 12 pairs used less CPU.

The [combined qualification](BENCHMARKING.md#suite-v1-after-mixed-transaction-join-and-analyze-changes)
at `33eb6f05728` passed 160/167 CPU phases, 1,275/1,285 CPU pairs,
all RSS growth pairs at 2× and all 29 diagnostics. Int4 pipeline misses
and varchar(127) pipeline hits exceeded 3× on median. Both passed 6/6
in the [paired comparison](BENCHMARKING.md#p08-pipeline-comparison-across-revisions).
Text lost five pairs in one round. The cause remains open.

The [integrated qualification](BENCHMARKING.md#suite-v1-after-packed-scans-and-bounded-sorts)
at `c8c099787e5` passed 167/167 CPU medians and 160/167 complete
phases at 3×. Seven of 1,285 observations missed across P08 and P11.
All RSS growth observations passed at 2×. The
[post-build run](BENCHMARKING.md#suite-v1-after-bottom-up-index-builds)
had passed every observation at 3×. Keep supplemental comparisons separate.

The [join and window qualification](BENCHMARKING.md#suite-v1-after-join-and-window-changes)
at `07430d09b47` passed 163/167 complete CPU phases, 167/167 CPU
medians and 1,281/1,285 CPU pairs at 3×. All RSS growth pairs passed
2× and all 29 diagnostics passed. Three P11 int4 misses repeated at
the same sample positions with RSS increases over 1 MiB. All 28 view
medians passed 2×. P05 int8 residual allocation rose 14.8% in the
separate diagnostic. [Reusing the decoded integer hash key](BENCHMARKING-probes.md#reusing-the-decoded-integer-hash-key)
reduced allocation from 174,288 to 152,096 bytes per query.
Int4 and int8 residual won 30/32 CPU comparisons. Both revisions
passed all 96 separate C comparisons. The P05 subset still missed
three individual join pairs, including two on parameterized index.

The [index and WAL qualification](BENCHMARKING.md#suite-v1-after-index-and-wal-changes)
at `07062e83a0b` passed 161/167 complete CPU phases, 167/167 CPU
medians and 1,279/1,285 CPU pairs at 3×. All RSS growth pairs met
2× and all 29 diagnostics passed. P08 int8 pipeline hits missed once.
Five P11 phases missed once each, all with medians below 2×.
All P05 pairs passed 3×. Keep the four supplemental comparisons
separate from the frozen score. All 30 single-session, 45 range,
38 index and eight planner medians met 3× CPU. COPY OUT, serial mixed,
the rows-only scan and two bounded LIMIT 100 cases each missed once.

With [COPY frame batching](BENCHMARKING-diagnostics.md#p01-copy-frame-batching-and-borrowed-text),
COPY OUT allocated 81% less in paired tests and met 3× on all three
fresh pairs at 2.12× median CPU. The supplemental single-session run
passed 30/30 CPU medians and 89/90 pairs at 3×. Only the P02 rows-only
scan missed once at 3.04×. All 90 RSS growth pairs met 2×.

[Counting rows during scalar reduction](BENCHMARKING-diagnostics.md#p02-counting-scan-rows-during-scalar-reduction)
reduced P02 rows-only and counters CPU by 25% and 22% in paired runs.
Fresh medians reached 1.94× and 1.69× C. The four P02 scan modes and
two P01 controls passed 18/18 CPU pairs at 3× and RSS growth at 2×.
The timed scan still came close to the limit at 2.998× worst.

- [ ] Close the [single-session gaps](BENCHMARKING-diagnostics.md#paired-single-session-workload-diagnostics).
  [Direct JSON plan rendering](BENCHMARKING-diagnostics.md#p02-json-plan-rendering)
  saved 9.43% CPU and 23.44% allocation on timed point reads. All
  48 fresh P02 CPU pairs passed 3×, eight passed 2×. Timed scans
  reached 2.74× before [timing inside scalar scans](BENCHMARKING-diagnostics.md#p02-timing-inside-scalar-scans)
  reduced paired CPU by 19.99% and reached 1.99× in fresh comparisons.
  All 90 single-session CPU pairs passed 3×. The nullable MIN/MAX
  and COUNT(column) holdouts still missed seven pairs, with bigint
  at 3.04× median. [Direct integer comparisons](BENCHMARKING-diagnostics.md#p02-integer-comparisons-in-scalar-aggregates)
  brought all 18 timed extrema pairs within 3×. [Projected aggregate columns](BENCHMARKING-diagnostics.md#p02-projected-aggregate-columns)
  saved 50–61% CPU in all three non-integer groups. Fresh numeric,
  varchar and float8 medians still reached 3.62×, 3.04× and 3.61×.
  [Decimal alignment](BENCHMARKING-diagnostics.md#p02-decimal-ordering)
  cut numeric extrema allocation 78% on mixed rows and 71% on varying
  scales. All 16 isolated varying-scale extrema pairs passed 3×.
  [Inline field traversal](BENCHMARKING-diagnostics.md#p02-inline-field-traversal)
  improved 24/24 mixed non-integer CPU comparisons. Fresh medians
  passed 3× but six pairs missed. Float8 reached 3.06× paired and
  2.93× fresh. [Direct float loads](BENCHMARKING-diagnostics.md#p02-direct-heap-float-loads)
  cut mixed float8 allocation 45% and reached 2.99× paired. [Multiple aggregate input columns](BENCHMARKING-diagnostics.md#p02-multiple-aggregate-input-columns)
  lowered float4/float8 SUM CPU by 25% and allocation by 49%. All
  16 pairs still missed at 4.20× median. The integer holdout improved
  48/48 times with 25 pairs within 3×. [Typed floating sums](BENCHMARKING-diagnostics.md#p02-typed-floating-sums)
  then cut dual SUM CPU 52% and allocation 90%. All 64 paired CPU
  ratios passed 3×, including both separate widths and reordered counts.
  [Direct integer transitions](BENCHMARKING-diagnostics.md#p02-direct-integer-transitions)
  brought the prefix holdout to 48/48 at 3× CPU. The wider holdout
  passed 45/48, with two mixed SUM misses and one count miss.
  All six medians passed 3×. All 96 RSS growth pairs passed 2×.
  Warm compiled files after formatting before starting independent
  RSS measurements.
  [UUID and bigint MIN/MAX](BENCHMARKING-diagnostics.md#p02-uuid-extrema)
  with COUNT reached 1.84× and 1.88× C median CPU. All 16 affected pairs
  passed 3×, including 14 at 2×. Float8 missed once among 24 controls.
  [Numeric totals and scalar extrema](BENCHMARKING-diagnostics.md#p02-numeric-totals-and-scalar-extrema)
  cut SUM and AVG allocation by 48%. CPU pairs within 3× rose from 229
  to 233/244 and those within 2× from 45 to 63. Five SUM batches still
  missed 3× without GC in the reverse run.
  [Direct numeric packing](BENCHMARKING-diagnostics.md#p02-packed-numeric-storage)
  reduced full-load allocation by 13.44% for varying scales and 5.29%
  for mixed rows. All 64 SUM and AVG pairs passed 3× on both builds.
  Watch mixed INSERT batches, with two GC misses in 32 statements.
  The [integrated refresh](BENCHMARKING-diagnostics.md#p01p03-after-scan-and-write-changes)
  passed 30/30 CPU medians and 88/90 pairs at 3×. Plain and timed
  scans each missed once without GC. CPU pairs at 2× fell from 32 to
  30. All 90 RSS growth pairs and all nine separate four-session CPU
  pairs passed 2×.
  [P03 early rejection](BENCHMARKING-diagnostics.md#p03-early-integer-rejection)
  reduced sequential composite median CPU from 17.36× to 2.99× C across runs.
  [P01 COPY OUT](BENCHMARKING-diagnostics.md#p01-text-copy-out) fell from
  12.61× to 3.21× C and still missed all three pairs.
  [Indexed DML](BENCHMARKING-writes.md#p01-unique-key-updates-and-deletes)
  reduced serial mixed transactions from 7.46× to 3.78× C.
  [P02 scan projection](BENCHMARKING-diagnostics.md#p02-instrumented-aggregate-scans)
  brought instrumented scan medians to 2.96–3.56× C.
  [P02 sort input decoding](BENCHMARKING-diagnostics.md#p02-sort-input-decoding)
  reduced CPU by 12–14% with instrumented medians still at 3.01–3.15× C.
  [Terminal sort projections](BENCHMARKING-diagnostics.md#p02-terminal-sort-projections)
  cut CPU by 7–8% and allocation by 19% across all four modes. The independent
  run passed all 12 sort pairs at 3×. Instrumented medians still ranged
  from 2.06× to 2.45× C against the stretch goal.
  [Shared sort key extraction](BENCHMARKING-diagnostics.md#p02-shared-sort-key-extraction)
  won 32/40 comparisons (−7.00% CPU). Fresh sort pairs at 2× rose
  from 4 to 7/12. Counters and timing still exceeded stretch at
  2.031× and 2.149×. All 45 P03 range medians passed 2×.
  [P02 count-only hash joins](BENCHMARKING-diagnostics.md#p02-count-only-hash-joins)
  passed all 12 CPU pairs at 2.30–2.68× C.
  [Projected integer hash counts](BENCHMARKING-diagnostics.md#p02-projected-integer-hash-counts)
  cut paired CPU by 55–65% across all four modes. Plain COUNT fell
  from 2.996× to 1.373× C across fresh runs. All 12 pairs met 2× CPU
  and RSS growth. Keep the empty-build and missing-default checks.
  The P05 right join control missed once with a 2.203× median.
  [P01 grouped aggregation](BENCHMARKING-diagnostics.md#p01-grouped-aggregation)
  passed all three CPU pairs at 2.42–2.85× C.
  [P01 TOAST compression](BENCHMARKING-writes.md#p01-toast-compression)
  brought RSS growth below 0.24× C and median CPU to 2.88× with one
  3.13× pair.
  [P02 plan instrumentation](BENCHMARKING-diagnostics.md#p02-plan-instrumentation)
  cut median CPU across scans, sorts and joins by 2.7–8.2%. Four scan
  and sort medians still exceeded 3× at 3.01–3.11×.
  [WAL page buffers](BENCHMARKING-writes.md#p01-wal-page-buffers)
  reduced mixed allocation by 23–37% with no clear CPU gain.
  [Synchronous admission](BENCHMARKING-writes.md#p01-synchronous-wal-admission)
  saved another 8% of mixed allocation. Serial transactions still had
  a median paired CPU ratio of 3.73× C.
  [Control image encoding](BENCHMARKING-writes.md#p01-wal-control-image)
  saved 6–7% of allocation over longer batches.
  [Simple query buffering](BENCHMARKING-writes.md#p01-simple-query-response-buffering)
  reduced socket writes from ten to four per transaction. Serial mixed
  CPU still missed two of three pairs at 3.15× median. COPY OUT passed
  all three fresh pairs. COMMIT had the largest excess over target,
  followed by UPDATE.
  [Integer sort partitions](BENCHMARKING-diagnostics.md#p02-integer-sort-partitions)
  brought all 15 P01 and P02 sort pairs below 3× CPU and 2× RSS growth.
  [Shared integer transitions](BENCHMARKING-diagnostics.md#p02-shared-integer-transitions)
  reduced instrumented scan CPU by 4–7%. Counter mode still missed
  all three pairs at 3.06× median. The other 12 scan pairs passed.
  [Session DML scratch](BENCHMARKING-writes.md#p01-session-dml-scratch)
  reduced mixed allocation by 18–19% across 20 pairs. Serial CPU
  was flat against the parent and still missed two of three C pairs.
  [Resource events](BENCHMARKING-diagnostics.md#p02-resource-events)
  reduced scan, join and sort counter CPU by 7–10%. All 18 counted
  and timed C pairs passed 3×. Two of nine rows-only pairs missed
  on scans, which skipped resource accounting in this run.
  [Fixed-prefix integer filters](BENCHMARKING-diagnostics.md#p03-fixed-prefix-integer-filters)
  reduced sequential composite CPU by 12.53% to 2.56–2.63× C.
  The indexed control was flat at 2.95× median with one miss.
  [Four-session diagnostics](BENCHMARKING-diagnostics.md#p01-four-session-diagnostics)
  passed all nine CPU pairs at 3×. Serial mixed transactions still
  missed all three pairs at 3.45× median.
  The [four-core comparison](BENCHMARKING-diagnostics.md#four-session-workloads-across-cores)
  passed 9/9 CPU pairs on each placement. Mixed transactions reached
  2.26× median on four cores, with both read workloads below 2×.
  [TOAST character counts](BENCHMARKING-writes.md#p01-toast-character-counts)
  brought all three TOAST pairs below 2× CPU and RSS growth.
  [Compact payload decoding](BENCHMARKING-writes.md#p01-compact-payload-decoding)
  reduced compressed text allocation by 58–67%. All 12 CPU pairs met
  3×. The largest Unicode case missed all three RSS growth comparisons.
  [Inline character counts](BENCHMARKING-writes.md#p01-inline-character-counts)
  brought all 12 pairs below 2× CPU and RSS growth, including the
  largest Unicode input. The [30-case refresh](BENCHMARKING-diagnostics.md#p01p03-single-session-refresh)
  passed 85/90 CPU pairs and all RSS growth pairs at 3×. Serial mixed
  and indexed composite range still missed on median CPU.
  [Ordered range planning](BENCHMARKING-diagnostics.md#p03-ordered-range-planning)
  reduced indexed composite CPU by 7.53% in paired trials. Fresh
  indexed comparisons reached 2.976× median with one miss at 3.020×.
  The [30-case follow-up](BENCHMARKING-diagnostics.md#p01p03-after-bounded-sort-changes)
  passed all 30 CPU medians, 88/90 CPU pairs and 90/90 RSS growth pairs
  at 3×. Serial mixed and the counters scan missed once each.
  [Batched literal lookups](BENCHMARKING-diagnostics.md#p01-transaction-boundaries-and-batched-lookups)
  reduced CPU 10.77% for single-message mixed transactions and 43.52%
  for four reads per message. The standard serial workload was flat
  in paired tests. Backend WAL commit took about a quarter of batch CPU.

- [ ] Close the [P03 million-row range gaps](BENCHMARKING-diagnostics.md#p03-million-row-range-comparison).
  [Binding integer comparisons](BENCHMARKING-diagnostics.md#p03-bound-integer-conjunctions)
  raised CPU passes from 6/135 to 29/135 at 3×. All RSS growth pairs
  passed. [Heap rejection](BENCHMARKING-diagnostics.md#p03-heap-rejection)
  brought sequential scans from 0/45 to 28/45 CPU pairs and the full
  matrix to 65/135 with 135/135 RSS growth pairs passing.
  [Reuse of planner relation sizes](BENCHMARKING-diagnostics.md#p03-planner-relation-sizes)
  reduced extent requests from seven to two per bounded probe. The
  refresh passed 69/135 CPU and 135/135 RSS growth pairs.
  [Terminal top-N projections](BENCHMARKING-diagnostics.md#p03-terminal-top-n-projections)
  kept the 10,000-row heap resident and brought the two broadest
  sorted scans below 2× median CPU. The refresh passed 78/135 CPU
  and 135/135 RSS growth pairs. [Single-column LIMIT output](BENCHMARKING-diagnostics.md#p03-single-column-limit-output)
  reduced allocation 91% for 10,000-row ordered probes. The refresh
  passed 81/135 CPU and 135/135 RSS growth pairs.
  [Integer text batches](BENCHMARKING-joins.md#p03-and-p05-integer-text-batches)
  later saved 6.77% CPU on bounded probes returning 10,000 rows.
  Monitor smaller results (+1.39% across 96 pairs) and the four
  isolated spill misses in the fresh window controls.
  [Bounded leaf intervals](BENCHMARKING-diagnostics.md#p03-bounded-leaf-intervals)
  reduced broad ordered CPU 21.53% in paired trials. The supplemental
  refresh passed 77/135 CPU and 135/135 RSS growth pairs. Ordered
  scans still miss 35/45 CPU pairs. Account for sampler sensitivity
  when investigating per-query overhead. C avoided all heap fetches
  for 12/15 probes in a separate replay. A [Lisp visibility trace](BENCHMARKING-diagnostics.md#visibility-of-the-pages-actually-read)
  found zero all-visible hits across 31,650 bounded candidates.
  [Fixed column demand](BENCHMARKING-diagnostics.md#p03-fixed-column-demand)
  reduced broad ordered CPU 8.61% in paired trials. The supplemental
  comparison passed 78/135 CPU and 135/135 RSS growth pairs, including
  16/45 bounded CPU pairs. [Branch downlinks](BENCHMARKING-diagnostics.md#p03-branch-downlinks)
  reduced allocation 39–42% on the three ordered probes. The supplemental
  refresh passed 74/135 CPU and 135/135 RSS growth pairs, including
  11/45 bounded CPU pairs. [Resetting drained WAL page maps](BENCHMARKING-diagnostics.md#p03-wal-page-map-cleanup)
  saved 25.69% and 16.51% CPU on short ordered probes after bulk builds.
  The supplemental comparison passed 105/135 CPU and 135/135 RSS growth
  pairs. Eight of 15 bounded CPU medians still exceed 3×.
  [Sharing scan path inputs](BENCHMARKING-diagnostics.md#p03-scan-path-inputs)
  reduced allocation in all 84 short-query pairs with little change in
  end-to-end CPU. [Physical portal roots](BENCHMARKING-diagnostics.md#p03-portal-root-planning)
  reduced CPU 4.42% and 2.86% at LIMIT 10 and 100 across five selectivities.
  The supplemental comparison passed 88/135 CPU and 135/135 RSS growth
  pairs, with 11/15 bounded CPU medians above 3×.
  [Reusing a private leaf image](BENCHMARKING-diagnostics.md#p03-range-scan-leaf-storage)
  reduced allocation 26.07% across 90 pairs. A separate repeated-query
  diagnostic passed 15/15 bounded CPU medians and 40/45 pairs at 3×.
  Keep the single-query gap open. [Short probe profiles](BENCHMARKING-diagnostics.md#p03-short-probe-startup)
  put about 40% of CPU samples in parsing, analysis and planning.
  [Ordered literal plan reuse](BENCHMARKING-diagnostics.md#p03-ordered-literal-plan-reuse)
  saved 16–19% CPU for repeated short probes. Changing bounds still
  replan. The supplemental refresh passed 78/135 CPU and 135/135 RSS
  growth comparisons, with only 5/30 short bounded CPU passes.
  [Isolated short probes](BENCHMARKING-diagnostics.md#p03-isolated-short-probes)
  passed 58/60 CPU pairs, all 20 CPU medians and 60/60 RSS growth pairs.
  Starting an unrelated SBCL client before each query roughly doubled
  server CPU on both engines. Separate allocation collection from CPU
  runs in supplemental diagnostics. Changing bounds still cost about
  30 µs more than repeated bounds on Lisp.
  [Reusable top-N projection slots](BENCHMARKING-diagnostics.md#p03-reusable-top-n-projection-slots)
  cut allocation 79–95% on broad sorted scans. The 30 sorted cases
  passed 76/90 CPU pairs and 90/90 RSS pairs at 3×. Six CPU medians
  still missed, including the broad sequential LIMIT 10 at 3.49×.
  [Index residual prefiltering](BENCHMARKING-diagnostics.md#p03-index-residual-prefilter)
  brought the equality-index cases to 44/45 CPU pairs and 15/15 medians
  at 3×. [Scalar input for bounded sorts](BENCHMARKING-diagnostics.md#p03-scalar-input-for-bounded-sorts)
  brought the broad sequential LIMIT 10 case to 1.806× median CPU.
  All 45 sequential CPU and RSS growth pairs passed 3× in a separate run.
  [Partial index fallback](t/portal-snapshot.py) restores the original
  WHERE when admission rejects an index that proved a routine predicate.
  Ordered literal reuse still excludes partial indexes.
  The [full matrix with direct counters](BENCHMARKING-diagnostics.md#p03-range-matrix-with-direct-counters)
  passed 45/45 CPU medians, 129/135 CPU pairs and 135/135 RSS growth
  pairs at 3×. All bounded RSS ratios exceeded 2× before the timed
  query. Separate build and warmup peaks when investigating memory.
  [Grouping B-tree build batches](BENCHMARKING-diagnostics.md#p03-and-p04-grouped-index-builds)
  reduced composite build allocation 90% and CPU 37%. All 135 RSS
  growth pairs passed 2×. CPU passed 132/135 pairs and 45/45 medians
  at 3×. Construction was still much slower than C at this stage.
  [Direct composite key encoding](BENCHMARKING-diagnostics.md#p03-fixed-width-composite-builds)
  reduced build allocation another 23% and paired CPU 7.72%.
  [Refreshing scattered suffixes](BENCHMARKING-diagnostics.md#p03-refreshing-sorted-build-routes)
  cut individual insertions from 663,501 to 70,913 per million TIDs,
  saving another 45% CPU and 18% allocation.
  [Adaptive posting batches](BENCHMARKING-diagnostics.md#p03-adaptive-posting-batches)
  saved 82% CPU and 87% allocation on the tenant index. All 135
  query pairs passed 3× CPU and 2× RSS growth.
  [Bottom-up CREATE INDEX](BENCHMARKING-diagnostics.md#p03-bottom-up-create-index)
  reduced the composite build from 11.56× to 2.08× C CPU and dirty
  spill writes from 279,835 to 3,312. All 45 query medians and
  131/135 CPU pairs passed 3×. All 135 RSS growth pairs passed 2×.
  [Bottom-up postings](BENCHMARKING-diagnostics.md#p03-bottom-up-posting-lists)
  brought tenant construction from 3.31× to 1.18× C CPU. Composite
  construction measured 2.16×. All six builds passed 3× CPU and
  2× RSS growth. Queries passed 44/45 CPU medians and 130/135 pairs
  at 3×, 104/135 pairs at 2× and 135/135 RSS growth pairs at 2×.
  [Packed equality cursors](BENCHMARKING-diagnostics.md#p03-packed-equality-cursors)
  cut duplicate probe allocation 97.6%. All 45 CPU medians passed
  3×, with 131/135 CPU pairs at 3× and all RSS growth pairs at 2×.
  [Exact ordered scan templates](BENCHMARKING-diagnostics.md#p03-exact-ordered-scan-templates)
  reduced repeated short-probe CPU by 20.34% and allocation by 38.74%.
  All 45 fresh medians and 132/135 pairs met 3× CPU. Changing lower
  bounds still required analysis and planning in that run.
  [Changing ordered bounds](BENCHMARKING-diagnostics.md#p03-changing-ordered-bounds)
  now reuse a validated parameterized range. Changing probes saved
  31.96% CPU and 53.59% allocation. All 180 short pairs passed 2× CPU
  and growth. The million-row matrix passed 45/45 CPU medians and
  134/135 pairs at 3×. [Insert-triggered vacuum](BENCHMARKING-diagnostics.md#p03-insert-triggered-vacuum)
  accounted for most CPU in a reproduced broad LIMIT spike. Reusing
  committed inserter checks saved 63.67% CPU on fresh loads.
  [Skipping visible pages](BENCHMARKING-diagnostics.md#p03-skipping-visible-pages)
  brought repeat vacuum from 9.31× to 1.03× C.
  [Freezing during compaction](BENCHMARKING-diagnostics.md#p03-freezing-during-compaction)
  brought the following forced freeze from 3.989× to 0.145× C and
  saved 32.28% CPU across cleanup and freeze. The 10% deletion pass
  still missed 54/54 pairs (6.166× median).
  [Transaction status read-ahead](BENCHMARKING-diagnostics.md#p03-transaction-status-read-ahead)
  brought single-row load aggregate scans from 4.121× to 1.404× and
  indexed int4 initial vacuum from 4.811× to 1.514×. Bulk deletion
  cleanup still missed 54/54 at 5.811×. Maintenance commits took
  39–57% of cleanup CPU in the instrumented runs.
  [One visibility decision per committed insert](BENCHMARKING-diagnostics.md#p03-vacuum-of-single-row-inserts)
  reduced first vacuum CPU by 23.77% after single-row inserts.
  Shuffled int8 reached 2.318× but heap varchar still measured
  4.508×. The four groups passed 28/38 CPU medians and 296/396
  pairs at 3×, with all growth pairs within 2×. Deletion cleanup
  still missed 93/96 CPU pairs.
  [Compact replay](BENCHMARKING-diagnostics.md#compact-replay-during-indexed-cleanup)
  raised indexed cleanup CPU 20.50% with deferred compaction and
  29.24% with first-pass compaction. Keep full images by default.
  The [reproducible cleanup comparison](BENCHMARKING-diagnostics.md#p03-vacuum-cleanup-reference)
  isolates 95/104 CPU misses to deletion cleanup. The forced checkpoint
  experiment shows substantial deferred C writes. Target foreground
  publication cost while preserving durable LP_DEAD, index removal
  and slot reuse ordering. Keep checkpoint work separate in reports.
  [Foreground cleanup timing](BENCHMARKING-diagnostics.md#foreground-cleanup-costs-after-reader-changes)
  found 96/96 deletion misses. Page append took 22–40% of elapsed ticks,
  flush 1–2%. Retaining exact-size buffers saved no allocation when
  deletion density varied. Keep this holdout for record storage changes.
  [Variable-length buffer reuse](BENCHMARKING-diagnostics.md#varying-the-size-of-maintenance-records)
  cut varying-density cleanup allocation 23.70% but lost 24/36 CPU
  comparisons in the instrumented toggle. Skip further pool tuning.
  Keep [first-pass heap compaction](BENCHMARKING-diagnostics.md#first-pass-compaction-during-indexed-cleanup).
  Deferring it prevented storage from retaining pruned images and raised
  indexed cleanup CPU 9.74% across varying deletion densities.
  [Checksum traffic across all nine cleanup cases](BENCHMARKING-diagnostics.md#p03-foreground-writes-and-checksum-traffic)
  shows that spool overflow adds three checksum passes for the bulk
  varchar DELETE. The smaller varchar misses do not overflow. Focus
  on foreground page movement shared across sizes.
  [Avoiding overflow and batching home reads](BENCHMARKING-diagnostics.md#p03-wide-delete-overflow-and-home-reads)
  did not help across layouts. Row claims made no duplicate home
  reads. Keep the 8 MiB limit and target bytes moved per dirty page.
  [P27](BENCHMARKING.md#native-index-only-scans) measures index-only
  projection and heap fallback across four levels of visibility coverage.
- [ ] Close the [P04 index gaps](BENCHMARKING-diagnostics.md#p04-paired-index-diagnostics).
  [Unary integer predicates](BENCHMARKING-diagnostics.md#p04-unary-integer-predicates)
  brought sequential lookup medians from 15.54–19.07× to 2.32–2.78×
  with all 12 CPU pairs below 3×. Inserts still missed 10/12 pairs.
  [Batched construction](BENCHMARKING-diagnostics.md#p04-batched-index-construction)
  brought full expression builds to 4.53–4.87× and concurrent builds
  to 4.28–7.68×. Indexed inserts missed all 24 CPU pairs at 6.37–8.20×
  on median. [Batched indexed writes](BENCHMARKING-diagnostics.md#p04-indexed-writes)
  brought 20/24 indexed insert pairs under 3×. The 1% and 10% cases
  still missed twice each, and unindexed inserts missed 11/12.
  [Concurrent index scans](BENCHMARKING-diagnostics.md#p04-concurrent-index-scans)
  brought unique and external creation below 3× CPU in all six pairs.
  [Duplicate posting builds](BENCHMARKING-diagnostics.md#p04-duplicate-posting-builds)
  brought repeated keys from 6.22× to 2.83× median CPU with one
  miss at 3.95×. [Fixed-width builds](BENCHMARKING-diagnostics.md#p04-fixed-width-index-builds)
  brought expression builds to 23/24 CPU pairs with all eight medians
  under 3×. [Signed VALUES parsing](BENCHMARKING-diagnostics.md#p04-signed-values-parsing)
  brought unindexed and sparse inserts from 4/18 to 11/18 CPU pairs.
  [Integer expression index plans](BENCHMARKING-diagnostics.md#p04-integer-expression-index-plans)
  now use the partial index across integer widths.
  [Expression plan reuse](BENCHMARKING-diagnostics.md#p04-expression-plan-reuse)
  brought the separate probe diagnostic from 5/18 to 18/18 CPU pairs.
  [Literal heap batches](BENCHMARKING-diagnostics.md#p04-literal-heap-batches)
  brought unindexed and sparse inserts to 15/18 CPU pairs.
  [VALUES analysis](BENCHMARKING-diagnostics.md#p04-values-analysis)
  reduced allocation in all 160 paired trials. All 12 insert medians
  passed 3×. P04 passes 100/114 CPU and 110/114 RSS growth pairs.
  Concurrent creation with four equal key groups missed on median.
  [Posting prefixes](BENCHMARKING-diagnostics.md#p04-posting-prefixes-at-leaf-boundaries)
  brought this build to 1.85× median in a separate six-phase check.
  All six CPU medians and 16/18 pairs passed 3×. RSS growth passed
  18/18 at 2×.
  The [38-phase follow-up](BENCHMARKING-diagnostics.md#p04-follow-up-after-posting-and-scan-changes)
  passed 109/114 CPU pairs and 114/114 RSS growth pairs at 3×.
  Only the full expression-index lookup with a 10% bucket filter
  exceeded 3× on median. All 72 lookup plans matched the intended scans.
  [Reusing expression analysis](BENCHMARKING-diagnostics.md#p04-expression-lookup-analysis)
  saved 22–24% CPU across six probe shapes. All 24 indexed lookup
  pairs met 3× and 17 met 2×. The full comparison passed 112/114 CPU
  pairs and all RSS growth pairs. Only unindexed insertion at 90%
  missed, at 3.154× median.
  [Scanning integer lists](BENCHMARKING-diagnostics.md#p04-scanning-integer-lists)
  brought this median to 2.237×. All 38 CPU medians passed, with
  110/114 CPU and 111/114 RSS growth pairs at 3×. Three builds and
  one sparse insert missed once each on CPU. The three RSS misses
  shared a pre-build peak on one server.
  The [P04 comparison during UPDATE work](BENCHMARKING-diagnostics.md#p01-retaining-leaf-hints-across-posting-rebuilds)
  reproduced five sustained lookup misses on both revisions. All 15
  samples with a full expression index or a 100% partial index incurred
  GC. [Private expression builds and VALUES allocation](BENCHMARKING-diagnostics.md#p04-private-expression-builds-and-values-allocation)
  brought dense CPU from 12.15 to 8.17 ms across build, lookup and
  INSERT. All 38 CPU medians and 113/114 pairs passed 3×. All 114
  RSS growth pairs passed 2×. One partial INSERT missed once at
  3.20× with a 1.74× median.
  Keep benchmark compilation caches separate from concurrent test builds.
  [Integer expression scans](BENCHMARKING-diagnostics.md#p04-integer-expression-scans)
  cut paired ABS CPU by 16.3% across three widths. Sequential lookup
  medians now span 1.84–2.42×. All 38 P04 CPU medians passed 3×.
  [Partial builds on variable rows](BENCHMARKING-diagnostics.md#p04-partial-index-builds-on-variable-rows)
  brought ordinary and concurrent external builds to 1.869× and 1.681×.
  All 114 P04 CPU pairs passed 3× and all 114 growth pairs passed 2×.
  [Concurrent fixed-width builds](BENCHMARKING-diagnostics.md#p04-concurrent-fixed-width-index-builds)
  reduced CPU in 53/56 comparisons. Unique and four-group creation
  reached 1.973× and 1.609× C. All 38 CPU medians passed 3×, with
  111/114 pairs passing after three partial expression misses.
  All 114 growth pairs passed 2×.
  Keep these diagnostics and the
  30 P01–P03 cases separate from the frozen score.

## Shared page cache for pg-lisp workers

SQL workers run as SBCL threads in one process and can share immutable page
vectors. The owned buffer API copies visible WAL pages and reads clean pages
from storage. Use a bounded cache of page versions so read-only workers can
reuse those vectors. Keep owned reads for callers that edit pages.

### 1. Borrow resident WAL pages in heap scans

- Add scoped read-only access in [bufmgr.lisp](backend/storage/bufmgr.lisp)
  and an explicit handle for cursors that suspend mid-page. Keep the same
  page version across cursor pulls and keep returned tuple data and TOAST
  state independent of the handle. Register and release handles without an
  interrupt window. Release on exhaustion, close, cancellation, and error.
  Make release idempotent and effectively infallible, or give it an owner
  that can retry independently of iterator close.
- Preserve exact-fork lookup precedence. A transaction-private replacement
  shadows the whole fork, including missing blocks. Otherwise look in the
  current WAL batch, shared dirty map, and newest pending publication before
  falling back to storage. Borrow only resident WAL dirty references whose
  keys match. Keep the owned read path for scratch, compatibility entries,
  and other ineligible reads. Preserve layout and checksum checks, scratch
  validation, and WAL fail-stop behavior.
- Bound borrowed memory separately from WAL dirty-store ownership. Account
  for each distinct version still held after WAL retires it and fall back to
  an owned read under pressure. Reader handles must allow WAL to retire its
  references and close scratch normally. Capture the handle under the WAL
  page-state lock and release the lock before tuple visibility checks, TOAST
  reads, or scan callbacks.
- Existing handles keep their page and release against their original
  accounting owner through online promotion. New lookups use the current
  storage domain. Use the suspended cursor in
  [promotion-readers.py](t/interop/promotion-readers.py) to exercise this.

### 2. Cache validated clean pages

- Key entries by storage incarnation, relfilenode, fork, and block. Admit
  complete pages after layout and checksum validation. Use bounded eviction
  that accounts for versions held by readers and allow uncached reads when
  the cache is full of borrowed pages. Follow the existing WAL-before-smgr
  lock order.
- Serialize clean fills and invalidation at the physical mutation boundary.
  Cover direct and WAL page-image writes, extension, fork reset, relation
  drop, stream close or reopen, and storage domain changes. Invalidate before
  a write that could fail partway. A reader holding a retired version can
  finish with it, and later lookups must resolve the current version. Keep
  physical verification reads independent of the cache.
- Audit read-only B-tree, visibility-map, and maintenance callers for page
  mutation and escaping references before migrating them.

### 3. Transfer write ownership where callers permit it

Let audited writers edit a private version and give up its vector when they
call WAL staging. Keep the copy-taking API for callers that reuse their
input. Audit LSN and checksum stamping and page-image construction for
in-place writes to published vectors. Preserve atomic batch publication,
contributor tracking, dirty spill ownership, and WAL-before-data ordering.

### Verification

- For the first patch, hold a page in a suspended cursor while a writer
  publishes its replacement. Verify the cursor keeps its version, a later
  acquisition gets the new version, and close or cancellation releases the
  handle. Cover borrow-budget exhaustion, dirty spill, and online promotion.
- For the clean cache, exercise concurrent scans, tiny-cache eviction,
  partial write failure, TRUNCATE and DROP, checkpoint, and replay. Compare
  heap scan pinning and invalidation with
  [heapam.c](../backend/access/heap/heapam.c) and
  [bufmgr.c](../backend/storage/buffer/bufmgr.c).
- Qualify page-copy and writer-latency behavior with the
  [shared-page benchmarks](BENCHMARKING-diagnostics.md#shared-page-cache). Require zero
  full-page copies on eligible resident dirty hits and warm clean-cache hits.

## Performance and coverage follow-ups

- [x] Measure and reduce autovacuum interference with foreground queries.
  The [paired overlap diagnostic](BENCHMARKING-diagnostics.md#foreground-queries-during-automatic-vacuum)
  separates backend, worker and cluster CPU. Sharing the final visibility
  and catalog WAL flush cut median overlap p99 from 12.58 to 9.49 ms on
  the P03 range and from 11.67 to 7.59 ms on point lookups. Synchronous
  publication still blocks new snapshots. Sustained writes and mandatory
  freeze passed. Simulated pacing gave mixed results. Suite v1 is unchanged.
- [x] Reach 3× CPU for the P01 indexed UPDATE diagnostic. [Reusing retired pages](BENCHMARKING-writes.md#reusing-retired-pages-during-indexed-updates)
  cut allocation by 76% in the P01 diagnostic. [Preparing the visibility
  path](BENCHMARKING-writes.md#preparing-the-visibility-fork-path-for-dml)
  reduced the 512-row UPDATE median from 9.67× to 7.53× C CPU in separate
  comparisons. [Batching by heap page](BENCHMARKING-writes.md#batching-indexed-update-by-heap-page)
  reached 3.02×. [Reusing checked leaves](BENCHMARKING-writes.md#reusing-checked-b-tree-leaves)
  brought all three fresh comparisons within 2.75–2.94× C CPU.
- [x] Investigate packed B-tree leaf rebuilds on updates to unchanged keys.
  Five updates caused 26 packed rebuilds. [Reusing terminal transaction
  statuses](BENCHMARKING-writes.md#p01-terminal-status-reuse-during-writes)
  reduced raw CLOG reads from 24,866 to 100 and paired CPU by 14.85%.
  [Header-only unique checks](BENCHMARKING-writes.md#p01-unique-checks-on-historical-versions)
  reduced CPU by 7–18% across repeated updates, including wide rows
  and rollback. Serial mixed transactions stayed flat against the parent.
- [x] Profile P01 serial mixed transactions across statement boundaries.
  WAL commit took 22.5% of CPU samples, visibility fork absence checks
  under 1%. [Control field reuse](BENCHMARKING-writes.md#reusing-control-fields-between-flushes)
  saved 3–5% CPU and 6% allocation on mixed writes.
- [x] Close the remaining serial mixed gap. [Statement cleanup](BENCHMARKING-writes.md#p01-statement-analysis-cleanup)
  reduced allocation on repeated reads and mixed transactions. Serial
  mixed CPU reached 2.76× median and 3.44× worst after a previous 3.33×
  median. The [command breakdown](BENCHMARKING-diagnostics.md#p01-serial-transaction-breakdown)
  puts COMMIT at 5.64× C and the other commands below 3× on median.
  Whole batches reached 2.952× and 2.989× median in separate runs.
  [Literal key analysis](BENCHMARKING-diagnostics.md#p01-and-p08-literal-key-analysis)
  reduced point-read allocation by 40% and brought all three P01
  point-read pairs below 2× CPU. All 30 P08 simple pairs met 3×.
  Serial mixed remained at the boundary with a 3.001× CPU median.
  For more headroom, investigate WAL admission and publication together.
  Preserve crash recovery guarantees and retain the bulk UPDATE control.
  [Transaction WAL measurements](BENCHMARKING-diagnostics.md#wal-volume-and-transaction-compression)
  found 576 images of 19 pages. The existing LZ4 path reduced WAL volume
  but cost 30% more serial CPU and 19% more bulk UPDATE CPU. Keep local
  publication independent of any proposed compact log representation.
  The [commit stage profile](BENCHMARKING-diagnostics.md#p01-commit-stages-and-p01p03-verification)
  put page image append at 1.75 ms of 88.60 ms. Three fresh serial
  samples passed at 2.58–2.83× C and all nine concurrent CPU pairs
  passed. This run alone cannot establish consistent headroom.
  [Fresh message comparisons](BENCHMARKING-diagnostics.md#p01-mixed-transaction-message-boundaries)
  passed all three serial pairs at 2.801× median. The same transactions
  reached 3.054× pipelined and 3.983× batched with zero measured GC CPU.
  Keep both as supplemental controls for changes to shared transaction costs.
  [Buffering small batch replies](BENCHMARKING-diagnostics.md#p01-buffering-batched-replies)
  reduced socket writes from seven to one per transaction and saved
  4.43% CPU in paired batches. Serial passed 3/3 at 2.786× median.
  Pipeline and batch remain above target at 3.135× and 3.463×.
  [Reuse of simple mutation analysis](BENCHMARKING-diagnostics.md#p01-reuse-of-simple-mutation-analysis)
  reduced allocation by 9.7–10.3% across the three modes and improved
  CPU in 22/24 paired trials. Fresh median CPU ratios were 2.610×
  serial, 3.052× pipelined and 3.773× batched. The latter two remain open.
  [Simple query syntax reuse](BENCHMARKING-diagnostics.md#p01-and-p03-simple-query-syntax-reuse)
  reduced CPU in 39/40 pairs covering mixed transactions, point reads
  and composite ranges. Serial and pipeline passed all three fresh pairs
  each at 2.528× and 2.869× median. Batch remains open at 3.576×.
  [Heap placement](BENCHMARKING-diagnostics.md#p01-heap-placement-during-mixed-updates)
  differs in all three modes. C made 180/192 heap-only updates. Lisp
  moved all 192 rows across pages and inserted 192 index entries.
  [Same-page placement alone](BENCHMARKING-diagnostics.md#p01-same-page-replacement-trial)
  reduced batch WAL by 31% with no consistent CPU benefit. The trial
  was discarded. Pipeline and batch reached 3.122× and 3.387× on the
  unchanged engine. Any heap-only design must also preserve indexed
  traversal under old snapshots and handle standby replay conflicts.
  [Immediate literal reads](BENCHMARKING-diagnostics.md#p01-and-p08-immediate-literal-reads)
  saved 32% of P01 point-read allocation and 5–8% in mixed transactions.
  Before the final callback changes, warm serial, pipeline and batch
  CPU medians against C were 2.334×, 2.959× and
  2.971×. Pipeline and batch each missed one of three pairs.
    [Mixed transaction recovery](BENCHMARKING-diagnostics.md#p01-mixed-transaction-recovery)
    now checks explicit COMMIT before its terminal record and after
    durable flush, plus acknowledgment in each wire mode. All nine
    recovery probes passed.
    Batch still missed 3× at 3.163× median and pipeline missed one pair.
    WAL admission took 8.05 ms per 192 transactions and atomic control
    replacement 4.10 ms. Retain the recovery checks for both paths.
    [Single-probe updates](BENCHMARKING-diagnostics.md#p01-single-probe-updates)
    cut paired batch CPU by 12.7% and allocation by 15.0%. Serial and
    pipeline passed 6/6 against C. Batch measured 3.012× median,
    3.363× worst and 0/3 passing. All nine crash checks passed with
    unchanged WAL volume. The [post-build refresh](BENCHMARKING-diagnostics.md#p01-mixed-transactions-after-bottom-up-builds)
    passed all nine CPU and recovery checks on CPU 11. Batch reached
    2.832× median and 2.888× worst. Keep the CPU 6 misses visible
    when assessing consistency across runs.
  The [two-core check](BENCHMARKING-diagnostics.md#p01-mixed-transactions-on-cpus-6-and-11)
  passed all six manifest serial pairs, six bulk UPDATE pairs and
  six serial message pairs at 3× CPU and 2× RSS growth.
- [ ] Improve P01 batch headroom while retaining the serial, pipeline
  and bulk controls. The [fresh repeated UPDATE check](BENCHMARKING-diagnostics.md#p01-repeated-updates-on-fresh-servers)
  passed 54/54 CPU pairs at 3× and zero at 2×. Batch had the least
  headroom at 2.783× on repeat passes. All RSS growth pairs met 2×.
  [Repeated indexed updates](BENCHMARKING-diagnostics.md#p01-repeated-indexed-updates)
  saved 6.40% CPU and 13.72% allocation in matched comparisons with C.
  Repeat pipeline reached 2.93× on CPU 8. Batch and serial remained at
  3.81× and 3.33×. The original single-pass recovery run passed 16/18,
  with two batch misses on CPU 6.
  [Point reads after updates](BENCHMARKING-diagnostics.md#p01-point-reads-after-updates)
  then saved 8.73% CPU and 17.16% allocation on repeats. All three
  repeat medians met 3× on CPU 8. Serial still missed 5/30 pairs.
  One-pass batch missed once per core. The 19 P08 control jobs had
  five missed pipeline medians including three absent-key cases.
  [Portal binding reuse](BENCHMARKING-diagnostics.md#p08-portal-binding-reuse)
  saved 4.01% CPU on pipeline hits and 5.76% on misses, with 13.53%
  less allocation overall. The standalone P08 rerun passed 37/38
  CPU medians at 3×. UUID pipeline hits remained at 3.10×.
  The [durable control check](BENCHMARKING-diagnostics.md#p01-batch-cpu-and-the-durable-control-boundary)
  passed 5/6 batch pairs at 3× with higher absolute CPU on both engines.
  All three wire modes recovered a complete WAL tail after a crash
  between sync and control replacement. Retain these three extra probes.
  [Serial CPU by statement](BENCHMARKING-diagnostics.md#p01-serial-cpu-by-statement)
  put 22 ms of the 39–40 ms excess in COMMIT on both CPUs. WAL admission
  was the largest measured WAL substage across all three wire modes.
  [Queued WAL admission](BENCHMARKING-diagnostics.md#p01-queued-wal-admission)
  reduced asynchronous allocation 9.72% with no clear CPU improvement.
  [Queued commit validation](BENCHMARKING-diagnostics.md#p01-queued-commit-validation)
  now scales linearly. Asynchronous batch CPU still measured 3.30× C.
  Deferring snapshot settlement raised allocation 169%. With
  [bounded queues](BENCHMARKING-diagnostics.md#p01-bounded-asynchronous-snapshot-experiment)
  the warmed event pool had no misses in the second untimed batch at
  the eight-owner threshold. [Recycling superseded pages](BENCHMARKING-diagnostics.md#p01-recycling-superseded-pages)
  reduced four-session allocation by 39.62% with normal snapshots.
  [Validating PID ownership once per authority check](BENCHMARKING-diagnostics.md#p01-writer-authority-and-pid-ownership)
  reduced CPU in 29/30 asynchronous pairs. Batch and pipeline still
  measured 3.063× and 3.147× C. Bounded snapshot deferral with writer
  authority checks added 24–35% allocation. Keep settlement unchanged.
  The [wire-mode recovery run](BENCHMARKING-diagnostics.md#p01-mixed-transaction-recovery)
  passed 30/30 crash checks and 12/12 control CPU pairs. Batch passed
  3/6 at 3× CPU, pipeline 5/6 and serial 6/6. Preserve both the
  standalone COMMIT and measured-mode probes when changing WAL publication.
  The [relation write profile](BENCHMARKING-diagnostics.md#p01-relation-writes-per-commit)
  measured just 1.12 ms writing 576 spans in a 46.85 ms batch.
  Prioritize shared work in WAL admission and publication over deferring
  relation writes alone.
  The [post-UPDATE comparison](BENCHMARKING-diagnostics.md#p01-mixed-transaction-recovery-after-update-changes)
  passed 3/6 batch CPU pairs at 3× with zero GC. Serial, pipeline and
  separate controls passed 24/24. All 18 recovery checks passed.
  The largest batch miss exceeded the CPU target by 6.79 ms.
  Earlier, five of six single-message pairs passed 3× CPU.
  CPU 11 peaked at 3.054×. All 18 recovery checks passed.
  The [UPDATE prefix comparison](BENCHMARKING-diagnostics.md#p01-filtering-update-before-decoding-payloads)
  measured 2.52× and 3.18× batch medians on CPU 6 in separate runs.
  [Retired WAL maps](BENCHMARKING-diagnostics.md#p01-reusing-retired-wal-publication-maps)
  reduced median allocation by 6.6–6.9% across the three transaction
  modes. Batch was still at 3.09× in the shared-cache recovery run.
  With an isolated warm cache it reached 2.80× median and 3.002×
  worst. All 12 bulk UPDATE and serial controls across two cores passed.
  The [post-reader comparison](BENCHMARKING-diagnostics.md#p01-snapshot-settlement-after-reader-changes)
  passed all 18 default CPU pairs and 30 recovery probes. Asynchronous
  pipeline and batch still missed at 3.107× and 3.042×. Settlement took
  13.08 ms per asynchronous batch against 0.61 ms by default. Keep the
  pending publication and recovery checks in any scheduling changes.
  The [mixed commit comparison](BENCHMARKING-diagnostics.md#p01-mixed-commit-policies)
  passed 17/18 default pairs and all 30 recovery probes. With synchronous
  setup and asynchronous transactions, batch missed all three pairs
  at 3.280× median. Serial and pipeline passed 6/6. Use
  `mixed-reference.py --async-commit` for both capture and reporting.
  [Temporary resource counts](BENCHMARKING-diagnostics.md#p01-resource-counts-at-commit)
  reduced asynchronous allocation in 24/24 sustained pairs by a median
  7.69% with flat CPU. Default mixed reached 18/18 at 3×. Async pipeline
  and batch each passed 1/3 at 3.010× and 3.277× median. Direct
  B-tree insertion accounted for only 1.65 ms per asynchronous batch.
  [Short transaction setup](BENCHMARKING-diagnostics.md#p01-short-transaction-setup)
  reduced CPU in 81/96 same-server pairs. Fresh default runs passed
  17/18 at 3×. Async stayed at 12/18 with higher absolute Lisp CPU in
  all six medians. [Deferring temporary quota tables](BENCHMARKING-diagnostics.md#p01-allocation-during-wal-admission)
  and simplifying record length checks reduced allocations in all
  12 fresh medians. CPU passed 17/18 default and 15/18 async pairs
  with all medians under 3×. Absolute CPU rose in nine cells, and a
  separate serial comparison was flat. Batch and pipeline still need work.
  [Counting async flushes](BENCHMARKING-diagnostics.md#p01-asynchronous-flushes-at-snapshot-boundaries)
  found 191 flushes by the last reply in 192 transactions and 192
  after final verification. Default passed 18/18 and async 16/18 CPU
  pairs at 3×. Preserve writer authority and WAL-before-data ordering
  when separating snapshot visibility from foreground flushes.
  Keep the [four-session Repeatable Read control](BENCHMARKING-diagnostics.md#p01-interleaved-repeatable-read)
  for changes to queued publication. All 12 CPU pairs met 3× and
  eight met 2×. Retaining additional map pairs gave no consistent win.
  [Same-session commit policy comparisons](BENCHMARKING-diagnostics.md#p01-commit-policy-on-the-same-connections)
  put async batch CPU 7.93% above default on Lisp and 6.40% below
  default on C. Async passed 7/12 batch pairs at 3×. Reusing the PID
  pathname saved only 1.34% in longer runs. Keep authority checks live.
- [x] Close the [bulk UPDATE varchar holdouts](BENCHMARKING-diagnostics.md#p01-retaining-leaf-hints-across-posting-rebuilds).
  Retaining checked leaf hints reduced individual B-tree insertions from
  158 to 27. The original bulk workload passed 6/6. With varchar(127)
  payloads, int2 and int4 keys still took 3.13× and 3.22× median C CPU.
  [Leaf packing and direct probes](BENCHMARKING-diagnostics.md#p01-wide-update-leaf-packing-and-unique-probes)
  brought int2, int4 and int8 medians to 2.76×, 2.64× and 2.62×.
  All 12 fresh bulk and serial controls passed.
- [x] Reduce the cost of moving indexed keys into an empty range.
  The same varchar(127) batches with `SET id=id+4096` still took
  3.20×, 3.29× and 3.11× median C CPU.
  [Filtering before decoding payloads](BENCHMARKING-diagnostics.md#p01-filtering-update-before-decoding-payloads)
  reduced allocation 18–23% on key moves and 12–13% on unchanged
  keys. Move medians reached 2.999×, 2.970× and 2.897× with 14/24
  pairs at 3×. Keep both paths as controls for shared write costs.
  [Reusing successor storage](BENCHMARKING-diagnostics.md#p01-reusing-update-successor-storage)
  reduced allocation 26–27% on moves and 16–17% on retained keys.
  Move CPU passes rose from 16 to 21 of 24 while retained keys fell
  from 22 to 19. Fresh moves passed 8/9 at 3× CPU and 9/9 at 2× RSS.
  Keep the dense control, which allocated 18% less with 17/24 CPU
  passes against 18/24 previously.
  [Batching sparse updates across pages](BENCHMARKING-diagnostics.md#p01-sparse-updates-across-heap-pages)
  reduced paired CPU 11.71% on moves and 7.28% on retained keys.
  All nine fresh moves met 3× CPU and 2× RSS growth. The shared-server
  comparisons still had three CPU misses on moves and two on retained keys.
- [x] Estimate P02/P06 WindowAgg startup and total cost for simple aggregate
  and distribution windows. Use analyzed group counts for partition and
  peer buffering. [Window tests](t/interop/windows.py) compare EXPLAIN with C.
- [x] Estimate P02/P06 composite equality joins from per-column statistics.
  Count each key pair once and preserve the outer row floor after ON filters.
  [Join tests](t/hash-join.py) compare independent keys and unmatched left
  rows with C. Correlated keys can still skew the independence estimate.
- [x] Use compatible integer widths and TEXT/VARCHAR as hash keys in
  P02/P05/P06. Include those equalities in composite estimates. Check
  [cross-type joins](t/hash-join.py) against C in memory and after spill.
- [x] Charge P02/P06 WindowAgg for arithmetic and comparison operators in
  arguments and FILTER predicates. [Window tests](t/interop/windows.py)
  compare combined, partitioned and peer frames with C.
- [x] Estimate P02/P06 lazy WindowAgg lookups for constant offsets and
  ordinary frames. [Window tests](t/interop/windows.py) check total cost
  against C and first-row demand against native scan counts under LIMIT.
- [x] Apply inverse transitions and estimate total cost for
  [moving integer AVG](BENCHMARKING-joins.md#moving-integer-averages)
  alongside COUNT and integer SUM.
- [x] Bring moving integer AVG medians under 3× across widths. With
  [direct numeric output](BENCHMARKING-joins.md#numeric-text-output-for-window-results)
  all five medians met 3×. Fourteen of 15 pairs passed, with one int4
  observation at 3.095×. Keep the existing spill and resident controls.
- [x] Estimate [window scalar calls and casts](BENCHMARKING-joins.md#window-function-and-cast-estimates)
  with catalog costs, including CASE, COALESCE and FILTER inputs.
- [ ] Reduce window expression CPU. [Reusing scalar SQL evaluators](BENCHMARKING-joins.md#reusing-scalar-sql-evaluators)
  brought the stored SQL call from 13.28× to 5.72× C with GC and 2.26×
  when run first. The partitioned MOD and FILTER case still took 5.00×.
  [Window group replay](BENCHMARKING-joins.md#window-group-replay)
  reduced allocation in all 56 buffered pairs. [Reusing group boundaries](BENCHMARKING-joins.md#window-group-transitions)
  saved another 14.5–19.8% allocation. [Binding window arguments](BENCHMARKING-joins.md#window-argument-binding)
  brought FILTER to 2.77× C and cast to 2.70×. CASE, min/max and LEAD
  still took 3.61–4.01× even without GC in the four-case diagnostic.
  [Conditional readers](BENCHMARKING-joins.md#window-conditional-expressions)
  cut CPU by 19–30%. With the four queries alone, both CASE medians
  passed 3×. Min/max took 3.09× and LEAD 4.15×. [Lazy partition replay](BENCHMARKING-joins.md#lazy-window-partition-replay)
  reduced LEAD CPU by 22.7% and allocation by 32.4%. LEAD reached
  2.67× in the full order and 3.36× in isolation. [Projected sort keys](BENCHMARKING-joins.md#projected-sort-keys-with-metadata)
  saved six initial runs across six spill controls. FILTER and LEAD
  still took 3.27× and 3.11× C in the full order.
  [Window value lookups](BENCHMARKING-joins.md#window-value-lookups)
  reduced LEAD CPU by 6.2% and allocation by 7.7%. LEAD reached 2.81× C.
  [Resident window group replay](BENCHMARKING-joins.md#resident-window-group-replay)
  reduced FILTER CPU by 14% in paired trials. A separate comparison
  measured 2.56× C. [Shared whole-frame results](BENCHMARKING-joins.md#shared-results-for-unpartitioned-windows)
  brought min/max to 2.42× and simple CASE to 1.95×. All 18 affected
  pairs passed 3×. The 13-query run passed 35/39 CPU and 39/39 RSS
  pairs. LEAD incurred GC on all three fresh servers. A later run passed
  36/39 with all CPU medians under 3× and no GC during LEAD.
- [ ] Reduce window spill costs at 64 kB. [Sequential reads](BENCHMARKING-joins.md#sequential-reads-in-indexed-window-spills)
  cut CPU by 28–34% on spilling LAG and LEAD partitions. Reusing
  [recent frames](BENCHMARKING-joins.md#recent-indexed-spill-frames)
  saved another 16–24% CPU. [Reusing window order](BENCHMARKING-joins.md#reusing-window-order-for-the-final-projection)
  saved 9–16% CPU and 18–20% allocation on three matching orders at
  64 kB. [Reserving result slots](BENCHMARKING-joins.md#reserving-window-result-slots-during-key-projection)
  reduced allocation by 3.90% at 64 kB and 6.15% at 4 MB. The 13-expression
  run passed 39/39 CPU and RSS pairs. [Accounting for retained sort rows](BENCHMARKING-joins.md#retained-memory-for-sorts-with-row-metadata)
  reduced the six queries' initial sort runs from 75 to 36 and saved
  6.07% CPU. [Trimming fixed offset partitions](BENCHMARKING-joins.md#trimming-fixed-offset-window-partitions)
  eliminated partition spills for bigint and varchar LAG, saving 23–25%
  CPU. [Forward IGNORE NULLS](BENCHMARKING-joins.md#forward-ignore-nulls-replay)
  also avoided partition spill and saved 22% CPU. [Writing blocks of
  sorted records](BENCHMARKING-joins.md#writing-blocks-of-sorted-records)
  saved 2.03% CPU and reduced accounting calls from 9,000 to 290.
  [Keeping the last run in memory](BENCHMARKING-joins.md#keeping-the-final-sort-run-in-memory)
  reduced spill bytes 10.59% and CPU 3.77%. [Buffered prefix transitions](BENCHMARKING-joins.md#buffered-window-prefix-transitions)
  saved 8.13% CPU and 13.45% allocation on mixed at 64 kB.
  [Reusing sort envelopes](BENCHMARKING-joins.md#reusing-external-sort-envelopes)
  reduced allocation 6.49% across all six queries.
  [Packed integer runs](BENCHMARKING-joins.md#packed-integer-window-runs)
  reduced CPU 12–26% across five cases and improved all 40 paired blocks.
  The final 64 kB comparison passed 3/18 CPU pairs and 18/18 RSS pairs.
  Only bigint lag met the 3× median CPU target.
  [Packing the final projection](BENCHMARKING-joins.md#packed-projected-results-with-separate-sort-keys)
  kept three final sorts resident and saved 12–26% paired CPU.
  All nine affected comparisons met 3×, with 12/18 CPU pairs and
  18/18 RSS pairs passing overall.
  [Bounded backward history](BENCHMARKING-joins.md#bounded-backward-window-history)
  reduced bigint and varchar lag CPU by 35% and 41%. Fresh comparisons
  passed 14/18 CPU pairs and 18/18 RSS pairs. Nullable lead measured
  3.21× median CPU in that run.
  [Streaming forward targets](BENCHMARKING-joins.md#streaming-forward-window-targets)
  reduced nullable LEAD CPU by 15.71% and allocation by 45.04%.
  Its fresh median fell from 2.592× to 1.945× C. All 18 original
  and 12 scale pairs met 3× CPU and 2× RSS growth. Keep the
  row-dependent default and final sort controls on replay.
  [Bounded extrema queues](BENCHMARKING-joins.md#bounded-queues-for-moving-extrema)
  brought the 5,000-row single partition from 7.06×/7.09× to
  1.50×/1.67× at 64 KiB. [Flat partition replay](BENCHMARKING-joins.md#flat-partition-replay)
  brought ten partitions from 3.74×/3.89× to 2.77×/2.73× in a fresh
  comparison. All eight medians met 3×. One descending sample
  reached 3.07×. Both ten-partition directions remain above 2×.
  [Direct RANGE projection](BENCHMARKING-joins.md#projecting-sorted-range-results)
  reduced ten-partition spill medians to 2.33× and 2.53×. The eight
  shapes passed 24/24 CPU pairs at 3× and 24/24 RSS growth pairs at
  2×. The two spill directions still exceed the CPU stretch goal.
  [Mixed window projection](BENCHMARKING-joins.md#sorting-mixed-window-results)
  cut affected allocation by 29%. All 24 sustained CPU medians met
  3×. Fresh 64 KiB sequences still passed 11/12. GC shifted from
  skewed LAG to small partitions. Track allocation and total GC time
  across the full sequence when evaluating further changes.
- [x] Estimate computed scalar inequalities in P02/P06 joins. The
  [comparison tests](BENCHMARKING-joins.md#computed-join-comparisons)
  check row estimates and incremental costs against C. All 40 affected
  execution pairs used less CPU and allocated fewer bytes.
- [x] Compare [hash and nested-loop costs for small analyzed inputs](BENCHMARKING-joins.md#choosing-hash-joins-for-small-inputs).
  At 240 × 60 rows the keyed residual cases reached 2.50× and 2.69×
  median C CPU. Tests cover local LIMIT, wide builds and dense keys.
- [x] [Count independent integer inequalities](BENCHMARKING-joins.md#counting-integer-ranges-in-nested-loops)
  over resident nested-loop inputs. Unkeyed CPU medians fell from
  3.10× and 3.09× to 0.23× and 0.85× C. All six comparison cases
  passed 18/18 CPU pairs and the fixed P05.join controls passed 45/45.
- [x] [Summarize resident Cartesian inner rows](BENCHMARKING-joins.md#integer-sums-over-cartesian-products)
  for checked integer sums. P05 nested_cross fell from 2.424× to
  0.200× C CPU. All 45 P05.join CPU pairs passed 3× and 30 passed 2×.
- [x] [Aggregate directly from hash join pairs](BENCHMARKING-joins.md#aggregating-hash-join-pairs-directly).
  Right, full and projected joins won 30/30 CPU comparisons. P05.join
  passed 45/45 at 3× CPU and 24/45 at 2×. Full join remains at 2.040×.
- [x] [Count hash pairs with integer comparisons](BENCHMARKING-joins.md#counting-hash-pairs-with-integer-comparisons).
  Residual int4 and int8 CPU fell 11.13% and 14.48% in 20/20 wins.
  Median ratios reached 1.748× and 1.903×. The P05.join subset passed
  43/45 CPU pairs at 3× and 45/45 RSS growth pairs at 2×. Watch the
  first residual and parameterized samples in the next qualification.
- [x] [Project native lengths before hashing wide rows](BENCHMARKING-joins.md#projecting-lengths-before-the-hash-build).
  All 15 low-memory spills disappeared across skewed and single-key
  probes. CPU improved in 30/30 comparisons across both budgets.
  All 45 P05.join control pairs passed 3× CPU and 2× RSS growth.
- [x] Close the hash gaps in the [P05 paired diagnostics](BENCHMARKING-joins.md#p05-paired-hash-and-loop-diagnostics).
  [Resident fixed-width counts](BENCHMARKING-joins.md#resident-fixed-width-hash-counts)
  brought million-row probe CPU to 1.673× and 1.760×. All 27 hash
  pairs passed 3× CPU, including the small builds at both budgets.
- [x] [Count repeated integer matches in plain loops](BENCHMARKING-joins.md#counting-integer-matches-across-nested-loop-replays).
  At 64kB CPU fell from 4.713× to 0.298× and allocation from 205.5 MB
  to 2.36 MB. All 45 frozen P05.join control pairs passed 3× CPU and RSS.
- [x] [Reuse index scans for reordered joins](BENCHMARKING-joins.md#private-index-rescans-after-join-reordering).
  The 256-probe controls fell from 3.619× and 4.248× to 2.147× and
  2.615× C CPU. All 39 supplemental pairs and all 45 frozen P05.join
  controls passed 3× CPU and 2× RSS growth.
- [x] Reduce P06 ANALYZE CPU for a 300-row sample target. The
  [paired diagnostics](BENCHMARKING-storage.md#p06-paired-planner-diagnostics)
  met 3× on all eight default CPU medians and 24/24 RSS pairs.
  At C statistics target 1, all nine CPU pairs exceeded 3× while
  all nine RSS growth pairs met 2×.
  [Shared visibility and reservoir selection](BENCHMARKING-storage.md#shared-visibility-and-reservoir-selection)
  reduced CPU 46–53% and allocation 6–11%. All 24 default CPU pairs
  passed 3×. The 300-row control passed 5/9 CPU and 9/9 RSS pairs.
  Numeric missed on median at 3.208× with GC in all three runs.
  [Row buffer reuse](BENCHMARKING-storage.md#reusing-the-analyze-row-buffer)
  reduced allocation 38–45%. All nine control pairs and 24 default
  pairs passed 3× CPU and 2× RSS growth. Numeric reached 2.393× median
  with no GC during the measured control batches.
- [x] Estimate [disjunctions in join filters](BENCHMARKING-joins.md#disjunctions-in-join-filters)
  across both inputs. Integer OR filters now execute at the join,
  saving 66–76% CPU on the differential fixture. Both keyed cases
  passed 3×. [Sharing scan identity during replay](BENCHMARKING-joins.md#sharing-scan-identity-across-nested-loop-replays)
  brought the unkeyed loop from 4.740× to 2.596× C at 64kB and
  eliminated the spill. All nine CPU and RSS growth pairs passed 3×.
- [x] Estimate [window cast costs and partition demand](BENCHMARKING-joins.md#window-cast-costs-and-partition-demand)
  for supported scalar I/O, varchar and numeric type modifiers, and
  dynamic lookups sharing a whole partition. All 12 added estimates
  matched C within 0.02. Four execution medians initially exceeded 3×.
- [x] Reduce [whole-frame window endpoints](BENCHMARKING-joins.md#whole-frame-window-endpoints)
  once for repeated terminal output. FIRST_VALUE with COUNT(*) and
  LAST_VALUE reached 1.230× and 1.363× C in batches. Single queries
  still show GC pauses. The 25-case batch comparison improved from
  67 to 70 of 75 CPU pairs at 3× and kept 75/75 RSS growth within 2×.
- [x] [Share sealed partition rows](BENCHMARKING-joins.md#sealed-partitions-for-relative-window-lookups)
  for dynamic LEAD with SUM. All three batches and three single
  queries met 3× CPU, with medians of 2.381× and 2.608×. The 25
  supplemental cases passed 75/75 batch and 72/75 single CPU pairs.
- [x] Remove repeated counting in [fixed forward IGNORE NULLS searches](BENCHMARKING-joins.md#forward-ignore-nulls-searches).
  Sparse values, large offsets and long NULL tails used 66–70% less CPU.
  The six existing 64 kB cases still miss on short nullable LEAD and
  varchar LAG. Keep those separate from the four scale checks.
- [x] Estimate [fixed IGNORE NULLS lookups](BENCHMARKING-joins.md#estimating-ignore-nulls-startup)
  from analyzed column density and frame boundaries. Check first-row
  demand under LIMIT against actual scan counts and total cost against C.
- [x] Estimate [LEAD and LAG offsets from integer columns](BENCHMARKING-joins.md#estimating-column-offsets-in-lead-and-lag)
  using analyzed frequencies and histogram bounds. Startup estimates
  now include signed lookahead and cap each distance before averaging.
  The first execution checks at 64 kB measured 4.84× and 5.06× C CPU.
- [x] [Reuse resident compact sorts for window lookups](BENCHMARKING-joins.md#reusing-a-resident-sort-for-window-lookups).
  Dynamic LEAD and LAG reached 2.34× and 2.08× C CPU. All six
  dynamic pairs passed 3× and all 24 RSS growth pairs passed 2×.
  The original six controls passed 13/18 CPU pairs. The frame and
  varchar LAG cases still missed on median.
- [x] [Reuse sorted partitions for window lookups](BENCHMARKING-joins.md#partition-slices-over-resident-window-sorts).
  The original controls passed 18/18 CPU pairs and dynamic offsets
  passed 6/6 in the follow-up. Separate partition checks improved from
  3/12 to 10/12. All 36 RSS growth pairs passed 2×.
- [x] [Reuse readers across window partitions](BENCHMARKING-joins.md#reusing-readers-across-window-partitions).
  The 334-partition check now constructs two readers instead of 668.
  CPU medians reached 2.47× for 334 partitions and 2.28× for 101.
  All 12 medians and 35/36 pairs met 3× CPU. All 36 RSS growth pairs
  passed 2×. Keep nullable LEAD and the two history LAG controls.
- [x] [Estimate arithmetic window lookups](BENCHMARKING-joins.md#estimating-arithmetic-window-lookups)
  for integer column offsets with one literal and strict expressions
  with one nullable input column. All eight supplemental P06 CPU
  medians passed 3×. The first narrow-range sample missed on both
  revisions without measured GC CPU.
- [x] [Reuse indexed integer range plans](BENCHMARKING-diagnostics.md#reusing-indexed-integer-range-plans)
  for identical simple queries. Narrow and residual counts won all 16
  paired comparisons with 27–29% less CPU and 50–52% less allocation.
  Keep the changing-bound and interleaved point controls.
- [x] [Count duplicate and unequal integer keys](BENCHMARKING-joins.md#counting-duplicate-and-unequal-integer-keys)
  over resident replay and estimate bare column `<>` filters. Computed
  equality fell from 13.24× to 1.02× C. Both unequal counts used
  90–92% less CPU. All 45 P05.join and 39 supplemental pairs met 3×.
- [x] [Reuse computed inputs in moving aggregates](BENCHMARKING-joins.md#computed-inputs-in-moving-window-aggregates).
  All five computed CPU medians fell from 10.76–16.68× C to 2.02–2.20×.
  Keep the original five controls. In reverse order, plain SUM/COUNT
  incurred GC on all three fresh servers and reached 4.17× median.
- [x] [Reuse resident sorts for buffered windows](BENCHMARKING-joins.md#reusing-ordinary-resident-sorts-for-window-frames).
  All ten warm CPU medians met 2× C. Allocation fell 6–11%. Fresh
  servers still passed 27/30 at 3× as GC moved to the mixed case.
- [x] Estimate [two-column integer offsets](BENCHMARKING-joins.md#estimating-two-column-offsets-in-lead-and-lag)
  for LEAD and LAG with addition, subtraction and multiplication.
  Distinct columns use independent statistics. Repeated columns share a draw.
- [x] Estimate [constant-divisor remainder offsets](BENCHMARKING-joins.md#window-offsets-with-a-constant-divisor)
  over integer histograms, including partition caps and IGNORE NULLS.
  The P06 controls passed 24/24 at 3× CPU and 2× RSS growth.
- [x] Maintain [moving integer MIN/MAX](BENCHMARKING-joins.md#moving-integer-minima-and-maxima)
  within the partition budget. All 15 fresh extrema pairs passed 2× CPU and RSS growth.
  [Tracking retained candidates](BENCHMARKING-joins.md#moving-extrema-with-wide-peer-groups)
  kept a 4,200-row peer group within two 4,080-slot queues. Wide-peer
  CPU fell 17.02% and allocation 12.49%. All 27 fresh CPU pairs met 3×.
- [x] Investigate conditional SUM after moving extrema in the fresh window
  sequence. [Direct RANGE projection](BENCHMARKING-joins.md#direct-projection-of-range-aggregates)
  reduced allocation in all 180 pairs. Conditional SUM fell from 3.980×
  to 1.705× median CPU versus C in fresh comparisons.
- [ ] Reduce overall GC cost in the 15-query sequence. All three bigint
  SUM batches incurred GC at 3.212× median CPU despite a 10.57% paired
  CPU improvement at default work memory.
  [Narrower terminal inputs](BENCHMARKING-joins.md#terminal-range-input-rows)
  reduced measured allocation from 18.65 to 15.45 MB per sequence.
  GC moved to SUM/COUNT at 3.094× median. The separate 64 KiB nullable
  LEAD control missed twice without GC at 3.495× median.
  [Already ordered inputs](BENCHMARKING-joins.md#already-ordered-window-inputs)
  reduced median RANGE allocation to 12.73 MB. All 90 default paired
  CPU comparisons passed, but fresh int2 AVG incurred GC on all
  three servers and exceeded 3× at 3.085× median.
  [Chunked decimal division](BENCHMARKING-joins.md#decimal-division-in-moving-averages)
  reduced sustained allocation by 7.91% and GC CPU from 27.96 to
  23.12 ms. All 45 fresh pairs met 2× CPU and RSS growth. Keep the
  low-memory cases in the checks as three paired samples still missed 3×.
  [Scalar RANGE keys](BENCHMARKING-joins.md#scalar-keys-for-ordered-range-windows)
  reduced sustained allocation by 14.59% and CPU by 4.55% in 12/12
  wins. Fresh GC moved to int4 AVG, leaving 42/45 CPU pairs at 3×.
  [Reusing RANGE boundary positions](BENCHMARKING-joins.md#reusing-range-boundary-positions)
  reduced sustained allocation 7.76% and GC CPU from 23.75 to
  18.39 ms. All 45 fresh CPU pairs passed 3×. Two of 90 alternating
  64 KiB pairs still missed with GC.
- [x] Profile the independent ordered numeric divisions from the same
  comparison. [Typed arithmetic](BENCHMARKING-joins.md#typed-arithmetic-in-ordered-projections)
  reduced median paired CPU by 16.92%. All four CPU medians met 3×,
  with 31/40 paired and 11/12 fresh observations passing.
- [x] Reduce floating-point conversion and output costs for both widths.
  The ordered float4 and float8 controls started at 5.123× and 5.625×
  C CPU. Preserve overflow, underflow, special values and text precision.
  [Exact integer casts](BENCHMARKING-joins.md#exact-integer-casts-in-ordered-arithmetic)
  reduced paired CPU by 15.36% and 20.97% respectively, with medians
  still at 5.034× and 5.280×. [Direct fixed-point output](BENCHMARKING-joins.md#floating-point-text-in-datarow-buffers)
  reduced allocation about 30% for both widths and CPU by 13.91%
  and 12.57%. Fresh medians remain at 3.905× and 4.182×. Keep the
  full sequence as a control since GC moved to decimal multiplication.
  [Already ordered projections](BENCHMARKING-joins.md#already-ordered-projections)
  reduced allocation in all 100 ordered pairs. Fresh float4 and float8
  medians remain above target at 3.657× and 3.246×. Keep DESC as a
  fallback control since it lost five observations at 3×.
  [Bounded arithmetic](BENCHMARKING-joins.md#floating-point-arithmetic-and-exception-modes)
  reduced CPU in 37/40 float pairs across both directions. Final fresh
  float4 and float8 medians were 3.133× and 3.311×. Both still need work.
  [Binding arithmetic projections](BENCHMARKING-joins.md#binding-arithmetic-projections)
  brought both paired ASC medians below 3×. DESC and fresh ASC medians
  still exceeded 3×. Float text encoding accounted for 48/229 CPU samples.
  [Fixed-point coefficients](BENCHMARKING-joins.md#fixed-point-float-coefficients)
  brought fresh ASC medians to 2.544× and 2.737×. Float8 DESC remained
  at 3.034×. [Reverse-ordered projections](BENCHMARKING-joins.md#reverse-ordered-projections)
  brought the paired float4/float8 DESC medians to 2.430×/2.404× and
  fresh DESC medians to 2.671×/2.876×. Keep both directions as controls.
- [x] Follow up on [resident LEAD and LAG](BENCHMARKING-joins.md#terminal-lead-and-lag).
  Direct projection cut allocation in all 54 affected pairs. All 12
  fresh 64 KiB CPU medians met 3×. At 4 MiB nullable LEAD and the
  skewed and small partition controls still exceeded 3× in both runs.
  [Sharing resident sort rows](BENCHMARKING-joins.md#reusing-resident-rows-for-window-lookups)
  brought all 12 paired 4 MiB medians under 3×. Fresh comparisons
  passed 11/12 medians and 32/36 pairs. GC moved to skewed partitions
  on all three servers, with total GC CPU unchanged at about 7.2 ms.
  [Direct projection into the final sort](BENCHMARKING-joins.md#sorting-projected-lead-and-lag-results)
  reduced allocation in all 48 affected pairs. All 12 fresh 4 MiB
  medians passed with zero measured GC CPU. At 64 KiB wide partitions
  incurred GC on all three servers, leaving 11/12 medians under 3×.
  The [ordered input check](BENCHMARKING-joins.md#already-ordered-window-inputs)
  saved 20.49% allocation on four cases at 4 MiB. Fresh small
  partitions missed with GC at 4 MiB and wide partitions at 64 KiB.
  [Sorting on scan rows](BENCHMARKING-joins.md#sorting-relative-windows-on-scan-rows)
  brought all 72 fresh pairs within 3× CPU and 2× RSS growth across
  both settings. All 64 longer low-memory pairs passed 3× CPU.
- [x] Estimate [integer RANGE offsets with row lookups](BENCHMARKING-joins.md#p06-startup-for-integer-range-lookups)
  for constant bounds. All 12 total costs matched C and all 24 P06
  reference pairs passed 3× CPU and 2× RSS growth.
- [x] Price [dynamic and noninteger RANGE bounds](BENCHMARKING-joins.md#p06-startup-for-dynamic-and-noninteger-range-bounds)
  for lazy window lookups with estimable peer sizes. All 12 previously
  missing total costs matched C. All 24 P06 pairs passed 3× CPU and
  2× RSS growth. Unknown distances use C's default selectivity.
- [x] Price P02/P06 cross-input inequalities with casts and resolved scalar
  calls. [Integer calls in join comparisons](BENCHMARKING-joins.md#integer-calls-in-join-comparisons)
  also reduced CPU in 24/24 comparisons. All six CPU medians met 3×.
- [x] Normalize [negated join comparisons](BENCHMARKING-joins.md#negated-join-comparisons)
  before choosing paths. Six estimated row counts matched C, all 24
  supplemental CPU pairs passed 3× and all 45 P05.join controls passed.
- [x] Estimate [computed join filters](BENCHMARKING-joins.md#computed-join-filters)
  in P02/P06. All 18 computed `<>` row estimates and incremental costs
  matched C across keyed and unkeyed joins.
- [x] Use [computed integer hash keys](BENCHMARKING-joins.md#computed-integer-hash-keys)
  for eligible P02/P05/P06 inner joins. Arithmetic and ABS projection
  fell from 8.31× and 6.63× C CPU to 2.34× and 2.40×. All 32 equality
  pairs and 32 inequality controls met 3× CPU and 2× RSS growth.
  Keep the guarded arithmetic and spill checks. Compound ABS projection
  allocated 12.44% more, and inequality controls lost one 2× CPU pair.
- [x] Apply [implied equality filters](BENCHMARKING-joins.md#implied-equality-filters)
  before hashing repeated integer keys. Compound ABS now matches C's
  estimate of 30 joined rows. COUNT fell from 3.02× to 2.48× C CPU,
  projection from 2.44× to 2.17×. All 64 supplemental comparisons and
  45 frozen P05.join pairs passed 3× CPU and 2× RSS growth.
- [x] [Count filtered integer joins](BENCHMARKING-joins.md#counting-joins-after-implied-equality-filters)
  with the resident frequency table when physical pages bound the build.
  ABS COUNT fell from 2.24× to 1.30× C CPU. All 45 P05.join pairs
  met 3× CPU and 2× RSS growth. Supplemental CPU passes rose from
  61 to 63/64 at 3× with all 16 medians passing.
- [ ] Extend P02/P06 estimates to more join shapes, selectivity and row
  widths. The implied ABS filter still estimates one scan row for 40.
  [Computed window keys](BENCHMARKING-joins.md#p02-and-p06-computed-window-keys)
  now have startup and total costs for priced scalar expressions.
  [Stacked windows](BENCHMARKING-joins.md#p02-and-p06-stacked-window-ordering)
  now reuse compatible input order. CPU fell 11.73% across 64 affected
  pairs. [Single-row groups](BENCHMARKING-joins.md#p02-and-p06-single-row-window-groups)
  now skip replay storage, cutting CPU 10.49% and allocation 31% across
  32 affected pairs. [Packed group sorts](BENCHMARKING-joins.md#p02-and-p06-packed-sorts-for-window-groups)
  eliminated three spilled runs per affected query and raised CPU passes
  from 26 to 40 of 48. Integer frames now cost 2.621× C. Reverse order
  and NULLS FIRST still require two sorts at 64 KiB (3.051× and 3.263×).
  The shorter prefix at 4 MiB remains at 3.344×.
  [Peer tracking and private rows](BENCHMARKING-joins.md#p02-and-p06-peer-tracking-and-private-window-rows)
  brought all three medians within 3×, raising passes from 13 to
  15/16 medians and 40 to 43/48 pairs. GC moved to 64 KiB LAG,
  which missed all three pairs at 3.544× median despite winning
  seven of eight alternating CPU comparisons.
  [Stacked sort estimates](BENCHMARKING-joins.md#p06-costs-across-stacked-window-sorts)
  now cover all ten previously unpriced cases. Nine totals match C.
  [Incremental sorting under LIMIT](BENCHMARKING-joins.md#p06-incremental-window-sorting-under-limit)
  brought first-row CPU from 3.770× to 2.200× at 4 MiB and 4.979×
  to 2.285× at 64 KiB. Unrestricted stacks still use a full sort
  where C can use an incremental sort.
  [Scalar window state reuse](BENCHMARKING-joins.md#p02-and-p06-scalar-window-state-reuse)
  brought singleton partitions from 3.558× to 2.208× at 4 MiB and
  3.366× to 2.608× at 64 KiB. All 24 fresh partition pairs met 3×.
  Earlier controls passed 45/48 pairs, with GC moving to 64 KiB
  NULLS FIRST at 3.876×. Watch low-memory LIMIT (+12.44% paired
  CPU, 2.427× fresh).
  [Window key projection](BENCHMARKING-joins.md#p02-and-p06-window-key-projection)
  subsequently saved 8.73% CPU on LIMIT across both settings and
  brought 64 KiB LIMIT to 2.331×. Fresh controls passed 29/30 CPU
  medians and 85/90 pairs at 3×. The 64 KiB NULLS FIRST median
  remains at 3.975× with GC in all three samples.
  [Packed integer sort accounting](BENCHMARKING-joins.md#p06-accounting-for-packed-integer-sorts)
  won 81/96 low-memory CPU comparisons. Fresh CPU pairs at 2× rose
  from 49 to 57/90 and at 3× fell from 87 to 85/90. Watch LIMIT at
  4 MiB and singleton partitions at 64 KiB. NULLS FIRST still took
  3.893× C with GC. Profile row reconstruction across stacked sorts.
  [Packed singleton groups](BENCHMARKING-joins.md#p06-singletons-in-packed-window-sorts)
  cut CPU 13.01% and allocation 14.26% across seven eligible queries.
  All 30 fresh CPU medians passed 3×, including NULLS FIRST at 2.867×.
  CPU pairs at 2× rose from 53 to 60/90 and at 3× fell from 87 to 85/90.
  Keep LAG and duplicate-heavy keys as controls.
  [Resident singleton groups](BENCHMARKING-joins.md#p06-streaming-singletons-from-resident-window-sorts)
  saved 10.21% allocation on seven 4 MiB cases. Separate builds took
  1.91% more CPU while the live comparison saved 0.98%. Fresh CPU
  medians held at 29/30 and pairs at 86/90 within 3×. The duplicate-heavy
  computed key at 64 KiB missed with GC at 3.657× C.
  [Aggregate peer output and scan row reuse](BENCHMARKING-joins.md#p06-aggregate-peer-output-and-scan-row-reuse)
  brought all 90 window CPU and RSS growth pairs within 3×. Watch the
  varchar(127) LAG tail on future runs.
  Window costs still need correlated offsets,
  joint NULL densities, computed key widths, remaining casts, subplans,
  non-invertible moving frame replay and spill I/O.
- [x] Bring Suite v1 P08 indexed scalar probes within 3× C CPU and
  ready-relative RSS growth. All 114 point pairs passed at `0c67efd907a`.
  [Immediate literal reads](BENCHMARKING-diagnostics.md#p01-and-p08-immediate-literal-reads)
  cut median CPU 12.56% and allocation 26.03% across 30 paired comparisons.
  Before the final callback changes, all 30 fresh simple read pairs
  passed 3× CPU and RSS growth against C.
  Keep tracking absolute peaks separately. All 18 additional
  [array and rewrite pairs](BENCHMARKING-storage.md#storage-regression-after-the-sync-and-iterator-changes)
  met both limits after the iterator changes.
- [ ] Isolate the [serial prepared-read slowdown](BENCHMARKING.md#p08-serial-prepared-reads-across-revisions)
  between `9e7930012ba` and `c8c099787e5`. Median CPU rose 13.62% across
  fresh servers. Warm alternating batches showed about 1% with the
  client sharing the server CPU and 13.21% with a separate client CPU.
  Keep both placements as controls when isolating the responsible path.
  [Paired duplicate servers](BENCHMARKING-portals.md#serial-reads-with-duplicate-servers)
  narrowed the historical differences to +2.79% and +0.15%. Switching
  only the packed equality cursor changed CPU +1.56% and +2.37%.
  The original size remains unexplained. At `fd00180976f`, all 32
  medians and 127/128 batches met 3× CPU. All eight RSS growth checks
  met 2×. Revisit only if a sustained regression returns.
- [x] [Reduce filtered arrays directly](BENCHMARKING-storage.md#scalar-reductions-over-array-predicates)
  for P08 counts and shared integer aggregates. Counts passed 9/9 CPU
  pairs at 3× and 8/9 at 2×. Overlap aggregates used 76–86% less CPU
  in paired tests. All 18 RSS growth pairs passed 2×.
- [x] [Append formed tuples in page batches](BENCHMARKING-storage.md#p09-heap-batch-append).
  P09 passed all nine fresh CPU and RSS comparisons at 3×, including
  eight CPU and all nine RSS pairs at 2×. The shared P10 control passed
  all 66 CPU medians with seven individual misses.
- [x] Reduce P10 memory growth across repeated connections. The
  [standard runtime sweep](BENCHMARKING-storage.md#foreign-key-checks-after-relation-admission-changes)
  passed all 66 CPU comparisons. Eight of 22 cases exceeded 3× C RSS
  growth, including all three holdouts. With a
  [32 MiB interval](BENCHMARKING-storage.md#foreign-keys-with-a-32-mib-collection-interval)
  all 66 growth ratios in three sweeps stayed below 0.72×.
- [x] Recheck P10 plain inserts for float4 and nullable composite keys.
  The first sweep with the shorter interval exceeded 3× CPU for both.
  Two further sweeps passed all 132 CPU comparisons. Three more
  [nine-connection sweeps](BENCHMARKING-joins.md#storage-view-and-foreign-key-regression-sweeps)
  passed 198/198 CPU medians and 66/66 growth comparisons. Float4
  and nullable composite plain insert medians peaked at 2.277× and
  1.667× respectively.
- [x] Reduce [P10 scanner allocation](BENCHMARKING-writes.md#compact-sql-tokens-for-multi-row-inserts).
  All 132 supplemental INSERT pairs allocated less, median −10.6%.
  The shared-server comparison passed 193/198 CPU pairs and all RSS pairs.
- [ ] Monitor individual P10 CPU spikes in longer connection sweeps.
  Suite v1 passed 198/198 CPU pairs at 3×. Across three earlier sweeps
  81/1,782 samples exceeded 3×. All eight misses in a separate
  six-case instrumented repeat coincided with GC.
- [x] Confirm P07 autocommit consistently meets the Suite v1 CPU target.
  The last three qualifications passed all nine pairs at 2×, peaking at 1.705×.
  The latest [regression checks](BENCHMARKING-portals.md#regression-checks-with-a-32-mib-interval)
  passed 29 of 30 CPU pairs and all RSS comparisons. One autocommit
  pair reached 3.008×. With
  [synchronous staging writes](BENCHMARKING-storage.md#synchronous-staging-writes),
  all 30 pairs across two isolated sweeps passed. CPU reached 2.922× C
  and RSS growth reached 0.202× C. Earlier measurements after
  [reserving index OIDs in batches](BENCHMARKING-storage.md#detached-index-reservations-and-compact-catalog-images)
  showed five of six autocommit pairs exceeded 3×, reaching 4.138×. Three implicit
  pairs and one explicit pair also missed. All 30 RSS comparisons passed.
  The [WAL codec follow-up](BENCHMARKING-storage.md#wal-commit-timestamps-and-word-access)
  passed 12 of 15 CPU pairs and all RSS comparisons. Autocommit reached
  3.105× and implicit commit reached 3.014×.
  [Direct staging](BENCHMARKING-storage.md#direct-staging-for-wal-and-catalog-images)
  passed 25 of 30 CPU pairs and all RSS comparisons. Autocommit reached
  3.330× and implicit commit reached 3.068×.
  [Deferring DDL encoding](BENCHMARKING-storage.md#encoding-ddl-only-when-a-reader-needs-it)
  reduced autocommit allocation by 21% in alternating trials. Fresh servers
  passed 26 of 30 CPU pairs and all RSS comparisons. Autocommit reached
  3.236× and implicit commit reached 3.260×.
  Two [RAM disk storage sweeps](BENCHMARKING-writes.md#storage-regression)
  passed 30/30 catalog comparisons at 2×, including all six
  autocommit pairs (maximum 1.712× CPU). Keep backing-filesystem
  measurements separate when judging consistency.
  The latest RAM disk check passed all 15 catalog pairs at 2×,
  with autocommit CPU reaching 1.797×.
- [x] Meet the P07 2× CPU stretch goal across Suite v1 catalog workloads.
  All 60 pairs passed across the [join](performance-v1-joins.csv),
  [index and wire](performance-v1-admission.csv),
  [December 19](performance-v1-dec19.csv) and
  [pre-build](performance-v1-prebuild.csv) qualifications. All 15
  also passed in the [post-build](performance-v1-postbuild.csv) run.
  Preserve crash safety, replay and shutdown behavior. Keep explicit commit,
  rollback and constraints as independent checks.
- [x] [Reject integer keys before full row decoding](BENCHMARKING-storage.md#p11-integer-keys-in-bounded-sorts)
  in bounded P11 sorts. Shuffled int4 and int8 medians reached
  1.189× and 1.291× C. All 28 CPU medians and 868 RSS growth pairs
  met 2×. Eight CPU samples still exceeded 3×.
- [x] [Reuse scanner storage](BENCHMARKING-storage.md#p11-scanner-storage)
  across literal INSERT batches. Setup plus reads allocated 14.31% less
  in the median, with savings in all 24 pairs. Total GC CPU fell from
  40.56 to 23.26 ms. The [UUID collections](BENCHMARKING-storage.md#p11-uuid-collections)
  disappeared in the new trace, while varchar collected during reads.
- [x] [Reuse private VALUES rows](BENCHMARKING-storage.md#p11-private-values-rows)
  for uncached simple INSERT batches. P11 setup CPU fell 14.76% and
  setup plus reads allocated 25.14% less. P08 indexed setups saved
  6.03% CPU and 13.70% allocation. Monitor varchar total CPU separately.
- [ ] Monitor P11 primary, ordered and shuffled holdouts in full qualifications.
  [Direct INSERT walks](BENCHMARKING-writes.md#walking-insert-assignments-directly)
  saved about 1.7 MB per setup. GC traces showed collections moving
  into measured int8 reads as setup shrank. Track this across full runs.
  All 868 Suite v1 pairs passed at 3× on both December 19 and 20.
  Investigate repeatable regressions across matched runs. Across three
  [paired sweeps](BENCHMARKING-storage.md#bounded-sort-and-ascii-validation),
  83 of 84 CPU comparisons passed. One nested varchar count reached
  3.053× C. A second set of three passed 83 of 84 again, with one ordered
  varchar join at 3.078×. All 72 RSS growth ratios were below 2×.
  A [further sweep](BENCHMARKING-portals.md#regression-checks-with-a-32-mib-interval)
  passed all 28 CPU and 12 RSS growth comparisons.
  Three [31-sample sweeps](BENCHMARKING-joins.md#storage-view-and-foreign-key-regression-sweeps)
  passed 84/84 CPU medians and 36/36 growth comparisons. Individual
  samples still exceeded 3× in 101/2,604 pairs. Isolate varchar
  comparison costs and view join allocations from GC time.
  [Reading fixed columns after inline text](BENCHMARKING-storage.md#p11-fixed-columns-after-inline-text)
  brought ordered bounded varchar from 1.91× to 1.35× C. All 28
  supplemental medians passed 2×, with 859/868 CPU pairs at 3×.
  Track slower int8 counts separately. Tracing showed the primary
  counts bypassing the changed decoder.
  [Planning through derived tables and set operations](BENCHMARKING-storage.md#p11-planning-through-derived-tables-and-set-operations)
  reduced nested count allocation 12.57% and set-operation allocation
  17.87%. All 28 supplemental CPU medians passed 2×. Count CPU
  changes varied across interleaved and separate runs.
  [Sequential page reader reuse](BENCHMARKING-storage.md#p11-sequential-page-readers)
  cut bounded sort allocation 21.17% across all four types. All 28
  medians passed 2× without counters but 18/868 pairs missed 3×.
  Sixteen were primary counts. GC time increased with counters, and
  only three of nine misses in that run coincided with collection.

### Prioritized performance investigation

The measurements below are historical observations. Suspected causes are
hypotheses until profiles and controlled comparisons establish them. Use the
[benchmarking guide](BENCHMARKING.md) and its workload-specific commands to
reproduce and compare results.

1. [ ] Investigate shared indexed reads first. P08 scalar probes historically
   used 3.5–4× C CPU. In [varchar point reads](t/varchar-point-read.py),
   prepared hits and misses used 6.50× and 7.46× C CPU while elapsed time was
   about 2.16× C, with roughly 40 kB allocated per miss. Profile setup,
   binding, cursor creation, visibility checks and result handling. Compare
   prepared and unprepared hits and misses across key lengths and validate
   results and plans before selecting changes.
   [Primary-key setup](BENCHMARKING-writes.md#p08-primary-key-setup)
   missed 15/15 shuffled CPU pairs at 3× across five key types.
   Sorted controls passed 12/12 at 2×. WAL advanced 13.0–18.5× as
   much as C on shuffled loads. [Compact leaf screening](BENCHMARKING-writes.md#compact-leaf-record-screening)
   saved 55.7% of shadow page-record bytes but only 10–17 ms of shadow
   stream CPU against gaps of 245–554 ms. Defer durable emission.
   [Grouped unique INSERT](BENCHMARKING-writes.md#grouped-unique-insert)
   won 13/15 shuffled setup comparisons. CPU still runs 3.14–3.78× C
   and text RSS growth rose 10.4% in A/B.
   [Hashing encoded keys](BENCHMARKING-writes.md#hashing-prepared-unique-keys)
   saved 5.5% varchar and 7.3% text setup CPU. The five shuffled
   medians still cost 3.03–3.78× C.
   [Transaction publication](BENCHMARKING-writes.md#transaction-publication-cost)
   took 29–42% of setup CPU. Retain the page checks and eager writes.
   The 512-page writeback prototype lost all 15 shuffled CPU pairs
   including the final checkpoint. Any future design must preserve
   contiguous writes and account for displaced read-cache entries.
   [Reusing unique probe positions](BENCHMARKING-writes.md#reusing-unique-probe-positions)
   won 14/15 shuffled comparisons and cut total setup CPU 7.1%.
   All five shuffled medians still cost 3.07–3.67× C. Int8 has the
   largest gap and its median RSS growth rose 8.1% in A/B.
   [Split and validation measurements](BENCHMARKING-writes.md#shuffled-insert-cost-after-probe-reuse)
   put int8 split packing and staging at 44 ms, leaf validation near
   50 ms and WAL publication at 462 ms. Keep full transaction images
   until a compact design can preserve buffer reuse and batched writes.
   Gap encoding raised shuffled CPU 5.6% and allocation 91%.
   [Transaction page spill thresholds](BENCHMARKING-writes.md#transaction-page-spill-thresholds)
   cut shuffled setup CPU 7.88% and allocation 9.05% in 15 fresh
   comparisons. Int4, UUID and varchar medians reached 3×. Int8
   still costs 3.135× and text 3.052×. Text barely spills. Profile
   the common work left in those two loads before changing buffers
   again. Watch ordered varchar growth, up 28.12% to 0.625× C.
   The [direct downlink trial](BENCHMARKING-writes.md#direct-b-tree-downlink-insertion-trial)
   saved allocation in 27/27 setup pairs but raised median depth-32
   read CPU 7.39% across 20 matched comparisons. Keep parent rebuilds.
   In the text profile, WAL append, seal and relation apply together
   consumed 582 of 1,324 ms. Relation apply alone took 250 ms.
   [Sharing the lock across scattered runs](BENCHMARKING-writes.md#scattered-transaction-writes)
   barely changed write traffic and lost all eight ordered int4 and
   UUID comparisons. Keep the existing writer.
   [Compact WAL with reusable buffers](BENCHMARKING-writes.md#compact-wal-in-reusable-transaction-buffers)
   cut shuffled WAL from 11.22 to 8.25 GB while preserving write
   batching. Restoring images consumed most of the append savings.
   Keep full images and investigate costs outside publication.
   [VALUES allocation](BENCHMARKING-writes.md#p08-values-allocation)
   fell in 27/27 setup pairs. All ordered pairs passed 2× CPU.
   Shuffled int8, UUID and text remain above 3× on the same C
   comparisons. Avoid further parser tuning for these loads given
   the small shuffled CPU change.
   [Buffering SELECT output](BENCHMARKING-probes.md#extended-select-output) cut
   prepared int4 CPU by about 9% in alternating trials. Compact
   [portal bindings](BENCHMARKING-probes.md#portal-binding-storage) saved about
   773 bytes per lookup with little CPU change.
   [Direct plan traversal and XID admission](BENCHMARKING-probes.md#plan-traversal-and-xid-wraparound)
   saved another 500 bytes per prepared lookup and cut unprepared int4
   CPU by 7–11% in alternating trials.
   [Reusing probe buffers for multirow VALUES](BENCHMARKING-probes.md#multirow-values-and-unique-indexes)
   brought RSS growth within 3× in ten pairs. Keep UUID under observation
   with just 16 KiB of margin in one pair. Repeated text reads still cost
   up to 4.62× C CPU in that sweep.
   [Direct catalog comparisons at Bind](BENCHMARKING-probes.md#prepared-relation-checks-at-bind)
   saved about 1,300 bytes per prepared int4 lookup. CPU still reached
   5.13× C on int8 misses. UUID growth exceeded 3× in two of three fresh
   pairs. The first 3,000 warmup reads added 4.1–4.6 MiB to the UUID
   peak and 3.4 MiB to int4. Cache occupancy leveled off before the
   UUID peak rose during GC. Track allocation and page lifetime through
   setup and warmup.
   [Skipping unnecessary reload notifications](BENCHMARKING-probes.md#reload-and-shutdown-notifications)
   removed 11 futex calls per lookup. Int4 CPU fell 2–5% in alternating
   trials. UUID hits improved 2% and misses slowed 1%.
   [Deferring settings snapshots and capturing portal values directly](BENCHMARKING-probes.md#session-settings-and-portal-creation)
   saved about 820 bytes per int4 lookup and 8.5 kB with 32 extra
   settings on UUID. [Skipping the subquery walk on a reused scan](BENCHMARKING-probes.md#rebinding-a-single-table-scan)
   and simplifying format handling saved 120–140 bytes per lookup.
   All eight pairs met the RSS target, but only int4 met both CPU targets.
   [Exact equality probes](BENCHMARKING-probes.md#exact-equality-probes) now
   skip the redundant filter iterator and sequential scan setup, saving
   445–515 bytes per prepared lookup. In the next sweep all eight pairs
   missed at least one CPU target. UUID growth reached 3.02× and 2.89×
   on repeat. [Reader cleanup and wakeups](BENCHMARKING-probes.md#reader-cleanup-and-wakeups)
   saved about 64 bytes per int4 and UUID lookup. Neither serial sweep
   qualified all keys, and UUID growth was just over 3× both times.
   [Storing execution state on the portal](BENCHMARKING-probes.md#portal-execution-state)
   removed two shared tables. Serial growth passed all six keys, but
   UUID reached 3.08× at depth 32. No serial pair passed both CPU limits.
   [Admission and sender callbacks](BENCHMARKING-probes.md#admission-and-sender-callbacks)
   now save about 768 bytes per int4 and UUID lookup. All serial growth
   ratios passed again. UUID reached 3.18× at depth 32. Every key still
   missed at least one CPU limit.
   [Empty temporary file scopes](BENCHMARKING-probes.md#empty-temporary-file-scopes)
   now skip cleanup publication. Median int4 hit and miss CPU fell by
   3.4% and 5.2% in alternating trials. No serial key passed both CPU
   limits. UUID growth reached 3.08× and 2.94× on repeat.
   [Sync and resumable plans](BENCHMARKING-probes.md#sync-and-resumable-plans)
   now avoid two cleanup scans, a catalog list walk and one registered
   iterator. Alternating trials saved 4–7% CPU and about 80 bytes per
   prepared lookup. All six serial cases passed RSS, but hit CPU ranged
   from 3.04× to 4.07×. [Index metapage probes](BENCHMARKING-portals.md#index-metapage-probes)
   saved 1.7–5.3% CPU in a clean-cache prototype. The
   [implemented reader](BENCHMARKING-portals.md#reading-cached-index-metadata)
   saved 175–187 bytes per probe in alternating trials. Serial RSS passed
   for all six cases. Serial CPU reached 4.36× C for varchar hits and
   depth 32 UUID growth reached 3.01×.
   [Immediate relation grants](BENCHMARKING-portals.md#granting-relation-access-without-a-wait)
   saved about 320 bytes per probe. Prepared serial CPU still reached
   4.76× and UUID growth reached 3.36×. After
   [bounding transient allocations](BENCHMARKING-portals.md#bounding-transient-server-allocations),
   UUID growth fell to 1.94× and 1.95×. All six serial cases passed RSS.
   Varchar hit CPU still reached 4.71×.
   [Cursor descent](BENCHMARKING-portals.md#equality-cursor-descent) saved
   62–260 bytes per probe in alternating trials. Serial text hits
   reached 4.90× C.
   [Positional transaction status reads](BENCHMARKING-portals.md#positional-transaction-status-reads)
   halved raw lookup CPU but had mixed effects on SQL hits.
   Serial CPU still ranged from 3.19× to 4.66× C across hits and misses.
   RSS growth reached 2.70×.
   [Portal bindings and query caches](BENCHMARKING-portals.md#portal-bindings-and-query-caches)
   saved 250–262 bytes per probe. All 36 serial pairs passed RSS growth
   with a maximum of 2.70×. Only three met the CPU limit. Serial CPU
   ratios of medians ranged from 2.95× to 3.88×.
   [Positional reads and temporary page handles](BENCHMARKING-portals.md#positional-relation-reads-and-temporary-page-handles)
   saved 283–517 bytes per probe across five key types. All 72 point-read
   pairs met the RSS limit. Eleven of 36 serial pairs met the CPU limit,
   including all six prepared varchar pairs. The worst serial pair used
   4.56× C CPU.
   [Extended query dispatch and admission](BENCHMARKING-portals.md#extended-query-dispatch-and-admission)
   saved 364–372 bytes per lookup and 2.4–16.1% CPU in alternating
   trials. All 72 samples passed RSS growth. Only two of 36 serial
   samples met the CPU limit and none at depth 32 did. Worst CPU was
   4.05× serial and 5.39× pipelined.
   [Open iterator tracking](BENCHMARKING-portals.md#open-iterator-tracking)
   saved 183–192 bytes per lookup. CPU effects varied by key. Eight
   of 36 serial pairs and no pipelined pairs met the CPU target.
   All 72 met the RSS target.
   [B-tree bounds](BENCHMARKING-portals.md#index-page-search-bounds)
   cut isolated search CPU by 27–34%. SQL results varied by startup
   order. All 72 pairs met the RSS target, 12 of 36 serial pairs
   and no pipelined pairs met the CPU target. Bind accounted for
   21–28% of CPU samples.
   [Prepared scan result metadata](BENCHMARKING-portals.md#prepared-scan-result-metadata)
   reuse saved 174–179 bytes per single-column lookup and about 1.23 kB
   for eight columns. All 78 pairs met the RSS target. Only four serial
   pairs met the CPU target.
   [Execution owner callbacks](BENCHMARKING-portals.md#execution-owner-callbacks)
   saved 316–323 bytes per lookup. All 78 pairs met the RSS target.
   Ten of 36 serial pairs and no pipelined or wide pairs met the CPU
   target.
   [Mapping on the producer](BENCHMARKING-portals.md#mapping-rows-on-the-producer-iterator)
   saved 77–83 bytes per point probe. All 81 pairs met the RSS target
   and none met CPU. The duplicate-key holdout with a residual filter
   took 9.42× C CPU. All 3,000 warm Binds repeated planning.
   [Reusing plans with integer filters](BENCHMARKING-portals.md#prepared-index-scans-with-integer-filters)
   eliminated those repeated planning calls. Filtered lookup CPU fell
   46–56% across four key types, still 4.06–4.66× C by median.
   All 84 pairs met RSS. Only 11 ordinary serial pairs met CPU.
   [Exact equality rechecks and mixed integer widths](BENCHMARKING-portals.md#index-equality-rechecks-and-mixed-integer-widths)
   cut mixed-width CPU from 384–503 to 5.75–6.53 ms per 300 probes.
   The existing page reader already reused neighboring tuples' pages.
   Omitting the exact equality saved 9.4% CPU for dense duplicates and
   was flat for scattered ones. All 108 pairs passed RSS. Only 13
    ordinary serial pairs passed CPU.
    [Snapshot drain notifications](BENCHMARKING-portals.md#snapshot-drain-notifications)
    removed one unused broadcast per probe. SQL CPU changed by −0.9%
    to +1.1%. All 72 fresh pairs passed RSS and only the six serial
    int4 pairs passed CPU.
    [Compact Bind decoding](BENCHMARKING-portals.md#compact-bind-text-decoding)
    cut CPU 1.0–8.6% and saved 224–1,632 bytes per prepared probe,
    including multibyte varchar. All 84 pairs passed RSS. Only 11
    serial pairs passed CPU. Portal initialization accounted for
    13–19% of samples.
    [Read-only cached relation validation](BENCHMARKING-portals.md#read-only-cached-relation-validation)
    saved 399–481 bytes per probe and reduced CPU in 13 of 14 cases.
    All 96 pairs passed RSS. Only 15 serial pairs passed CPU. Serial
    int4 miss CPU varied substantially on C.
    [Clean pages for demand reads](BENCHMARKING-cache.md#clean-pages-for-demand-reads)
    cut wide-key CPU by 5–13% at 50,000 rows but only 0.6–3.2% in
    alternating million-row trials. All 106 fresh pairs passed RSS.
    CPU passed in 23 of 48 small serial pairs, none at depth 32 and
    two of ten million-row pairs.
    [Million-row index working sets](BENCHMARKING-cache.md#million-row-index-working-sets)
    showed 24–27% of CPU samples in B-tree node loading and 17–18% in
    Bind. With 16,384 demand slots all 116 saved-build pairs passed RSS.
    Million-row int8 and varchar hits met CPU. All five varchar misses
    exceeded it. Only 14 small serial pairs met CPU and none at depth 32.
    [Frontend frame allocation](BENCHMARKING-cache.md#frontend-frame-allocation)
    fell by 236–242 bytes per prepared lookup. CPU varied by startup
    order. All 106 pairs passed RSS. Only 21 small serial pairs, one
    pipelined pair and seven million-row pairs passed CPU.
    [Prepared query activity text](BENCHMARKING-cache.md#prepared-query-activity-text)
    sharing saved 446–450 bytes per ordinary lookup. All 106 pairs
    passed RSS growth. CPU passed in 13 small serial pairs, none
    at depth 32 and four million-row pairs. Iterator construction
    accounted for 15.5% of hit and 22.8% of miss allocation samples
    but only 1.6% and 1.7% of CPU samples.
    [B-tree branch and leaf search bounds](BENCHMARKING-cache.md#b-tree-branch-and-leaf-search-bounds)
    reduced CPU for nine of ten alternating read cases. All 106 pairs
    met RSS growth. CPU passed in 23 of 48 small serial pairs, none
    at depth 32 and all ten million-row pairs.
    [Query owner reload wakeups](BENCHMARKING-cache.md#query-owner-reload-wakeups)
    shed one wake per lookup. All 96 small pairs met RSS. Only
    22 serial pairs and none at depth 32 met CPU. Moving the client
    to a separate core did not improve the overall pass rate.
    All 20 million-row pairs met CPU, but the second run reached
    3.26× RSS growth during setup.
    [Bounded ANALYZE scans](BENCHMARKING-cache.md#bounded-analyze-scans)
    brought all 40 million-row pairs within the RSS limit, including
    two varchar runs. CPU passed in 29 pairs, including only two of
    ten int4 pairs. All 96 small pairs met RSS growth. CPU passed in
    27 serial pairs and one at depth 32.
    [Counting visible heap tuples](BENCHMARKING-cache.md#counting-visible-heap-tuples)
    cut the million-row varchar count from 150 to 7 MiB allocated.
    On 100,000 rows, 31 of 35 count pairs met CPU. All three UUID
    runs exceeded RSS growth during setup.
    [Reusing WAL pages and transaction records](BENCHMARKING-cache.md#reusing-wal-pages-and-transaction-records)
    cut shuffled insert allocation by 43–60%. Both UUID runs met
    the growth target through reads. On 100,000 rows, 48 of 54
    read pairs met growth and 27 met CPU. Shuffled int8 went from
    2.71× growth at setup to 3.86× during reads.
    [Smaller transaction WAL records](BENCHMARKING-cache.md#smaller-transaction-wal-records)
    brought that read peak to 2.63× with the same cache occupancy.
    All 54 pairs passed growth and 26 passed CPU. Trace repeated
    index page reads, validation and home writes on shuffled loads.
    Setup CPU still reached 8.55× C. Both million-row varchar runs
    passed growth, but growth rose from 1.39× to 2.11–2.23×.
    Separate setup and read peaks at this scale. Three of twenty
    CPU pairs missed the target, all on absent keys.
    [Backend transaction state and decimal wire output](BENCHMARKING-cache.md#backend-transaction-state-and-decimal-wire-output)
    brought the 100,000-row CPU pass count to 42 of 54. Ordered
    int8 and multibyte varchar each missed four pairs. Nine of
    ten million-row CPU pairs passed. Signed payload holdouts
    passed CPU in 11 of 18 pairs. Growth passed throughout, but
    million-row Lisp RSS peaked at 489 MiB. Keep setup separate
    when profiling the remaining 3.30–8.45× insert CPU ratios.
    [Batch uniqueness checks for unordered inserts](BENCHMARKING-cache.md#batch-uniqueness-checks-for-unordered-inserts)
    cut shuffled insert allocation by 27–31%. Setup still took
    3.36–6.44× C CPU. All 82 read pairs met RSS growth. CPU passed
    in 42/54 small pairs, 10/10 million-row pairs and 15/18 signed
    holdouts. Repeat shuffled integer reads and UUID hits returning
    int2. Profile commit and page I/O separately on large inserts,
    where a 13% allocation reduction saved only 2% CPU.
    [Transaction WAL page maps and XID lists](BENCHMARKING-cache.md#transaction-wal-page-maps-and-xid-lists)
    reduced shuffled allocation by 1.9–2.6% without a consistent
    CPU improvement. Setup took 3.43–5.76× C and the new eight-table
    write holdouts took 4.45×. Keep those holdouts for commit work.
    The read sweep passed CPU in 42/54 small, 10/10 million-row
    and 15/18 signed pairs. All 82 passed growth. Compare repeated
    UUID and text probes against integer controls. The failing key
    types changed between runs.
    [Terminal projection on indexed reads](BENCHMARKING-cache.md#terminal-projection-on-indexed-reads)
    saved 60–267 bytes per hit and 144–232 per miss in pipelined
    reads. Serial CPU passed 37/54 small and 10/10 million-row pairs.
    Signed holdouts passed 7/18, then 17/18 on repeat. All passed
    RSS growth. Profile depth-one protocol and executor CPU separately
    and alternate baseline and candidate runs to control for drift.
    [Small protocol frames and normalized setting text](BENCHMARKING-cache.md#small-protocol-frames-and-normalized-setting-text)
    saved 154–167 bytes per serial read. CPU passed 29/54 small
    and 10/10 million-row pairs. Alternating signed holdouts passed
    25/36 on the baseline and 21/36 with the change. All passed
    growth. Inspect cached plan dependency checks at Bind and
    transaction-end portal cleanup, which remain visible on misses.
    [Backend protocol state and empty owner cleanup](BENCHMARKING-cache.md#backend-protocol-state-and-empty-owner-cleanup)
    cut 50,000 empty cleanups from 69 to 2.9 ms with a peer holding
    1,024 portals. CPU passed 48/54 small, 10/10 million-row and
    28/36 signed pairs. All passed growth. UUID, text and shuffled
    int8 still missed individual CPU pairs. Profile Bind registration
    and catalog revalidation separately before changing either.
    [Catalog expression comparison at Bind](BENCHMARKING-cache.md#catalog-expression-comparison-at-bind)
    saved 6.5 KiB per read with 16 expression defaults. Serial CPU
    passed 38/54 small, 10/10 million-row, 31/36 signed and 13/36
    wide or constrained pairs. All passed growth. The
    [same-server comparison](BENCHMARKING-cache.md#same-server-comparison-of-expression-defaults)
    isolated a 5.8–10.7% CPU saving with defaults despite the loss
    of paired passes across fresh servers.
    [Byte searches](BENCHMARKING-cache.md#simple-query-terminators-and-index-octet-scans)
    cut ordered varchar setup CPU 25% and shuffled varchar 9.4%.
    CPU passed 41/54 small, 10/10 million-row and 19/36 signed
    pairs. All passed growth. Isolate the signed int8 slowdown and
    trace shuffled relation and WAL traffic separately. Shuffled
    setup still took 4.09–5.54× C CPU.
    [Reusing unique probe leaves](BENCHMARKING-writes.md#reusing-leaves-from-batch-uniqueness-checks)
    cut shuffled setup CPU 2–5% on int8, UUID and varchar. Shuffled
    int4 was flat. The three-index holdout improved 4.5% and still
    took 5.07–5.35× C CPU. Reads passed 44/54 small, 10/10 million-row
    and 36/36 signed CPU pairs. All passed growth. Investigate how
    to reduce repeated index page writes and full WAL images across
    commits while preserving crash recovery and physical replay.
    [Reusing clean pages](BENCHMARKING-writes.md#reusing-clean-pages-for-owned-reads)
    cut shuffled setup CPU 3.3–7.3% across four key types. The mixed
    holdout stayed near 5.4× C. Setup passed 5/18 CPU pairs, serial
    reads 30/54 small, 12/20 million-row and 19/36 signed pairs.
    All passed growth. Isolate signed int8 read cost with comparable
    cache occupancy, and track the million-row peak (466–502 MiB).
    WAL and home write volume barely changed. Measure those writes
    independently of cache misses before changing publication.
    [Signed integer Bind](BENCHMARKING-writes.md#signed-integer-bind-fields)
    saved 47–48 bytes per int8 read at matched cache occupancy.
    CPU passed 35/36 signed, 53/54 small and 3/10 million-row pairs.
    All passed growth. Only 1/9 small setups met the CPU target.
    Profile million-row hits and misses separately from setup and
    track WAL volume during loading. Allow 12 GiB of RAM disk space
    for this fixture (8.19 GiB observed across the mount).
    [Clean cache tags](BENCHMARKING-writes.md#clean-cache-tags-and-repeated-index-writes)
    saved 52 bytes per million-row hit and 14 per miss. The final
    revision passed 10/10 million-row, 43/54 small and 32/36 signed
    CPU pairs and all growth pairs. Setup still took 4.84× C at 1M.
    Investigate bounded WAL records for repeated B-tree leaf changes.
    The loader logged 978,754 full index images for 20,311 blocks.
    Check split handling, torn-page recovery, replay, shutdown and
    RSS on unordered keys. Recheck 127-byte text reads (0/6 CPU).
    [Retaining transaction pages](BENCHMARKING-writes.md#retaining-transaction-pages-during-spills)
    cut million-row varchar setup CPU 9% and allocation 44%. All 20
    reads met both targets, but setup still took 4.02–4.22× C CPU
    and WAL occupied 8.20 GB. Only 2/10 million-row int8 reads met
    CPU. Shuffled reads passed 29/40 CPU and 24/40 growth pairs.
    Profile integer cache growth and repeated leaf images separately.
    [Index iterator state](BENCHMARKING-writes.md#index-iterator-state-and-lease-coverage)
    saved 158–163 bytes per lookup across five types. Both million-row
    runs passed all 20 read pairs. Shuffled reads passed 22/30 CPU and
    18/30 growth pairs. Retest int4 and 127-byte text CPU. Int4 and
    int8 had already grown 84 and 75 MiB by the end of loading, with
    only about 17 MiB of clean pages each after warmup. Profile the
    temporary allocations of large shuffled inserts before changing
    cache capacity again. All seven setup CPU ratios exceeded 3×.
    [Shuffled insert page reuse](BENCHMARKING-writes.md#shuffled-insert-page-reuse)
    cut int4 and int8 setup allocation by 19–20%. All 110 read pairs
    passed growth (worst 2.964×), up from 81. All 17 setups passed
    2× growth. CPU passed 84/110 reads, down from 90, and no setups
    (3.28–5.67×).
    [Increasing inserts](BENCHMARKING-writes.md#increasing-inserts-on-the-rightmost-leaf)
    passed both targets on all ten sorted setups. Shuffled loads
    repeated the same leaf consecutively under 1% of the time and
    still took 3.75–6.23× C CPU. Profile validation and page copies
    across nonconsecutive visits under the writer lock. Recheck
    serial lookup CPU separately (86/120 passed versus 94 before,
    all 120 passed growth).
    [Borrowing the cached index root](BENCHMARKING-writes.md#borrowing-the-cached-index-root)
    saved 5–11% cursor CPU and 2.6% prepared SQL CPU in alternating
    trials. Literal CPU was flat. At 1M rows int8 passed 3/10 read
    CPU pairs and varchar 10/10. Across all fresh servers 81/110
    passed CPU versus 94/110 before. All passed growth. Separate
    Bind, Execute and client wait costs on one connection across
    key lengths, including multibyte varchar. Retest int8 misses,
    literal SQL and shuffled setup on the same CPUs.
    [CPU placement and shuffled writes](BENCHMARKING-writes.md#prepared-lookup-placement-and-shuffled-writes)
    showed UUID exceeding 3× on both client placements and at depths
    1 and 32. Faster UUID decoding alone did not help SQL consistently.
    Within each index batch 87–94% of writes already targeted distinct
    blocks. Tripling the dirty-page budget raised allocation in all
    five cases. That trial retained 512 pages. The later
    [paired buffer change](BENCHMARKING-writes.md#transaction-page-spill-thresholds)
    also sized the recycling pools and transaction spool.
    [Grouped transaction writes](BENCHMARKING-writes.md#grouped-transaction-writes)
    cut shuffled write calls 31–62%. Setup still took 3.82–5.28× C CPU
    on average by key. Shuffled reads passed 48/60 CPU and 60/60 growth
    pairs. All 30 million-row reads passed both. At 1M varchar, setup
    wrote 16.74 GB and took 4.13–6.10× C CPU. Profile the read phase
    separately to explain why peak growth rose from 326 to 414–416 MiB
    despite similar setup growth. Measure bytes saved by bounded leaf
    records against the cost of restoring a damaged home page.
    [Vectored write allocation and cache warmup](BENCHMARKING-writes.md#vectored-write-allocation-and-cache-warmup)
    traced the varchar peak to warmup. Keep 112 MiB while investigating
    collection timing. Removing temporary vector entries cut setup
    allocation across seven cases. Shuffled setup still took 3.90–5.25×
    C CPU and million-row varchar took 4.18×. Reads passed 44/50 CPU
    and 50/50 growth. Repeat shuffled int8 and text hits and misses
    separately before attributing changes to the writer.
    [Repeated leaf images](BENCHMARKING-writes.md#repeated-leaf-images-and-write-destinations)
    accounted for most of the modeled WAL savings. With 32 MiB of
    references, the million-row varchar estimate fell from 69% to 39%.
    Test carrying the last full image address and tuple boundary through
    ordinary inserts. Discard that evidence on splits, rewrites and
    checkpoint changes. Check replay with a damaged home page and no
    warm cache before measuring setup and restart costs against C.
    [WAL address probes](BENCHMARKING-writes.md#locating-leaf-references-in-wal)
    reconstructed 919,450 of 959,270 million-row leaf images using
    2 MiB of metadata. Preserve the old LSN before dirty staging clears
    it and invalidate on every other write to that block. Bind evidence
    to the dirty version so rollback restores it. The offline decoder
    passed across a checkpoint. Production recovery still uses full
    WAL. Keep primary publication independent of WAL rereads and test
    loss of the reference segment before enabling compact records.
    [Dirty leaf history](BENCHMARKING-writes.md#preserving-the-leaf-insertion-history)
    now survives private batch rollback and spills on a 64-byte dirty
    reference. The saved code supplied 313,084 exact reconstructions
    across five shuffled setups. Next resolve candidate LSNs only
    against completed full images for the same key and WAL lineage.
    Keep the stamped image available for publication while testing
    compact output and fallback on expired evidence. Shuffled setup
    still costs 3.97–5.31× C and only 3/12 int8 reads passed CPU.
    The [leaf codec](BENCHMARKING-writes.md#reconstructing-leaf-inserts-from-completed-wal)
    matched 313,137 pages from completed full-image batches. Buffer
    reuse reduced reconstruction allocation from 35.23 to 14.27 GB,
    but sparse lookups still allocated 2.91 MB each. A
    [forward index](BENCHMARKING-writes.md#when-to-retain-a-full-leaf-image)
    removed sparse rescans. Only collect addresses during existing
    replay. A separate indexing pass lost time. A 16 MiB page cache
    raised text RSS growth by 25.9 MiB. Check the replay budget first.
    Trial a full batch every fourth batch containing leaf writes,
    using only completed full batches as bases. This preserved 55.7%
    projected WAL savings and 56.1% on the million-row holdout.
    Keep the primary spool independent of the compact payload and
    verify both against the exact append. Recheck actual bytes,
    startup, physical replay and C ratios after enabling emission.
    [Packed B-tree searches](BENCHMARKING-writes.md#packed-b-tree-page-searches)
    cut integer search CPU 21–33%. Shuffled reads passed 42/60 CPU
    and 60/60 growth, up from 34 and 54. Int4 and UUID lost CPU
    passes. Sorted holdouts passed 13/24 CPU and all 24 at 2× growth.
    Trace backend wakeup, frame reads and wait-state publication at
    depth one. Separate the extra read on hits from shared costs
    on misses. Recheck UUID hits and sorted int4 across run orders.
    [Frontend frame reuse](BENCHMARKING-writes.md#frontend-frame-buffers-and-wait-state)
    saved 126–259 bytes per read at depth 32. Shuffled serial CPU
    passed 48 → 47 of 60 and growth 60 → 54. Int8 growth passed on
    repeat. Sorted holdouts passed 16/24 CPU and all growth pairs.
    Bind, Execute and Sync all cost more at depth one. Isolate
    prepared portal initialization and execution-owner binding costs
    on hits and misses. Keep serial samples and separate wakeup time
    from SQL work. Check UUID, int8 and multibyte varchar on repeat.
    [Owner controls](BENCHMARKING-writes.md#prepared-reader-registration-and-execution-owners)
    measured under 0.1 µs per empty resume. Retaining reader nodes
    saved allocations but slowed shuffled int4 hits and text misses
    in the serial trial. Keep fresh reader registration. Next measure
    snapshot acquisition and transaction cleanup separately from the
    time spent waiting for client input.
    [Deferred cleanup callbacks](BENCHMARKING-writes.md#deferring-cleanup-callbacks-until-a-failure)
    saved 58–71 bytes per lookup. Shuffled CPU passed 47 → 52 of 60,
    including an int8 drop from 10 → 7 of 12. Ordered CPU passed
    20/24 with all misses of the target on UUID. All 84 growth pairs
    passed. Measured statement start and transaction cleanup were
    both slower at depth one. Compare absolute CPU at equal scheduling
    conditions across engines before attributing changes to SQL code.
    [Quota and scheduling controls](BENCHMARKING-writes.md#quota-lookup-and-client-placement)
    measured 0.07–0.13 µs for all five lookups combined. Both client
    placements passed 19/20 CPU pairs. Preserve the existing checks.
    Keep the six integer width pairs, multibyte
    keys, external TOAST projection and many-index fixture as holdouts.
   Use the driver's
   `--pipeline-depth 32` for diagnosis and its serial default for
   qualification. Run the pairs separately from compilation and reload.
2. [x] Investigate P08 integer array containment. Inline comparisons avoided
   decoding each array. All nine [paired scans](BENCHMARKING-storage.md#paired-storage-workloads)
   across int4, int8 and nullable int2 met both 3× targets. The worst CPU
   ratio was 2.97×. Keep this case in the regression sweep.
3. [x] Qualify P09 ALTER TYPE. Batching, private index builds and reuse of
   WAL publication buffers brought both conversions and the shuffled holdout
   within both limits in [24 fresh pairs](BENCHMARKING-storage.md#rewrite-results-after-wal-publication-changes).
   Worst CPU was 2.93× and worst RSS growth was 2.97×. Keep plan, replay
   and rollback checks in the regression sweep.
4. [x] Measure [page copies in scans and the wide join](BENCHMARKING-diagnostics.md#page-ownership-in-p05-scans-and-joins).
   All 3,356 normal acquisitions borrowed pages. The zero-budget control
   copied all 3,356. Neither mode retained pins. The matched `wide_left`
   comparison measured 2.94 ms per query in Lisp and 5.10 ms in C.
   Replay, crash recovery and shutdown checks passed.
   [Compact replay](BENCHMARKING-joins.md#nested-loop-replay-and-spill-formats)
   cut cross join CPU from 330.61 to 83.77 ms for five queries, still
   11.12× C. All 120 original join pairs met the RSS growth target.
   [Wider frames](BENCHMARKING-joins.md#wider-sequential-replay-frames)
   fixed the short-first CPU regression, but five of 180 pairs exceeded
   the growth limit. Check repeated wide-row allocations, late wide rows
   and text fallback. Keep both row orders as holdouts.
   [Compact window replay](BENCHMARKING-joins.md#compact-replay-for-window-aggregates)
   cut integer window sum CPU from 55.14 to 12.05 ms for three queries,
   still 6.29× C. All 120 window pairs met the RSS growth target.
   Profile transition, key and projection costs on the resident and
   spilling variants. Profile row binding and aggregation on the
   memory-resident cross join (9.65× C). Check why
   C preferred a hash right join on the indexed left join.
    [Scalar aggregate input binding](BENCHMARKING-joins.md#binding-scalar-aggregate-arguments)
    cut cross join CPU 31–34% across int4, int8 and nullable int2.
    All 48 join pairs passed 2× growth, none passed 3× CPU. The wide
    left join still allocates 17.33 MB per query and cost 1.2% more
    CPU. Isolate join qualification and replay copying next. Preserve
    row ownership, origin tracking, interrupt checks and spill bounds.
    Track the pre-existing planning-time overflow difference for a
    constant FILTER input and SQL PREPARE syntax separately.
    [Join qualification and replay](BENCHMARKING-joins.md#nested-loop-qualification-and-replay-ownership)
    reduced int4 cross join CPU by 35–43% and the larger spilling
    int8 holdout by 20%. All 63 pairs passed 3× RSS growth. Only
    the six Unicode pairs passed 3× CPU. The resident int4 case
    still takes 4.41× C CPU and the spilling holdout takes 6.07×.
    Profile aggregate transition dispatch and joined row construction.
    Investigate wide hash join allocation separately (17.33 MB/query).
    [Binding scalar transitions](BENCHMARKING-joins.md#binding-scalar-aggregate-transitions)
    cut another 22–28% from int4, int8 and nullable int2 cross join CPU.
    All 63 growth pairs passed 3×. Only 10 CPU pairs passed, including
    four of six inequality joins. The int4 cases still cost 3.23–3.34×
    C and the larger spilling int8 case costs 5.51×. Check consecutive
    interrupt polls and joined row construction before changing either.
    [Reusing nested-loop rows](BENCHMARKING-joins.md#reusing-nested-loop-rows-for-scalar-aggregates)
    cut cross join allocation about 93%. All 96 RSS pairs passed 3×,
    as did 18 CPU pairs. The inequality left join now passed all six
    CPU pairs. Filtered int4, int8 and varchar aggregate workloads
    saved 28–35% CPU but still cost 4.91–6.50× C and allocate over
    3 MB/query. Profile replay decoding and retained text. Check the
    int8 and nullable int2 CPU increases of 1% and 3.5% and the 7.1%
    Unicode-first increase on independent repeats.
    [Replay borrowing and compact frame sizing](BENCHMARKING-joins.md#borrowing-replay-values-and-sizing-compact-frames)
    cut filtered allocation from 3.13 to 0.16–0.18 MB/query. The
    wide-first Unicode holdout used 62% less CPU. Both wide orders
    still exceed 6× C. All 126 RSS pairs passed 3×. CPU passes rose
    from 17 to 38. Both int4 cross joins are still near 3.09× and
    filtered integer joins near 4×. Profile LATERAL, parameterized
    index probes and the Unicode IS NOT NULL filter after CPU rose
    8.1%, 4.9% and 9.7% respectively.
    [Reusing B-tree pages](BENCHMARKING-joins.md#reusing-b-tree-pages-during-equality-rescans)
    saved 24% on parameterized joins and 17% on LATERAL. All seven
    indexed cases improved but remain at 3.64–5.43× C. All 114 RSS
    pairs passed 3× and 30 CPU pairs passed. Investigate repeated
    iterator construction, key comparisons and heap reads. The new
    86-row LATERAL holdout costs 36.24× C. Compare PostgreSQL Memoize
    for repeated parameters, including incomplete and oversized results.
    Prepared point CPU passes at depth 32 fell from 33 to 17 of 60,
    especially UUID and text, despite small same-server changes.
    Repeat with separate CPU placement. All 60 RSS pairs passed 2×.
    [Separate client and server CPUs](BENCHMARKING-joins.md#sharing-one-iterator-for-tid-and-heap-reads)
    gave 25 → 29 CPU passes with page reuse. Sharing one iterator
    then saved 70–91 bytes per prepared read and 63–70 kB per indexed
    join. All 168 growth pairs passed 2×. CPU passed 48/60 serial,
    20/60 pipelined and 0/48 join pairs. Both lookup pass counts fell.
    Profile serial int4 and text and count mutex acquisitions across
    portal setup, snapshot handling and cleanup. The same-server swaps
    show a small serial CPU increase even with lower allocation.
    [Backend-local replacements](BENCHMARKING-joins.md#backend-local-relation-replacements)
    removed six mutex acquisitions per int4 hit. Serial CPU passes rose
    from 50 to 55 of 60 and pipelined passes fell from 31 to 30. Check
    pipelined int4 and serial text regressions. All 168 growth pairs met
    2× and all 48 join CPU pairs still missed 3×. C Memoize estimated
    107 keys for 864 outer rows on the 38.76× LATERAL case. Measure
    repeated and distinct keys, volatile expressions and eviction under
    work_mem before enabling reuse of completed inner results.
    [Reusing completed parameterized scans](BENCHMARKING-joins.md#reusing-completed-parameterized-scans)
    cut tiny LATERAL CPU from 13.308 to 0.945 ms (2.73× C, four of
    six pairs passing). Repeated indexed probes saved 56–63% across
    int4, bigint, UUID and varchar. All 144 growth pairs met 2× and
    only 27 CPU pairs met 3×. Investigate the 25.36× Unicode text
    case, including UTF-8 comparison and retained key sizes. Reduce
    cache setup and probe overhead for mostly distinct indexed keys.
    Six of seven original indexed controls regressed by up to 7.2%.
    [Validated UTF-8 heap spans](BENCHMARKING-joins.md#comparing-validated-utf-8-heap-spans)
    cut repeated Unicode text from 13.167 to 4.476 ms (8.11× C)
    and repeated varchar from 2.121 to 1.488 ms (3.51×). All 12
    standalone scans improved, but none met 3×. Across 28 controls
    CPU passed 23/168 pairs, down from 25, and all growth pairs met
    2×. Investigate long shared prefixes, retained multibyte keys and
    the 5.4% slowdown on indexed UUID repeats.
    [Packed join keys and longer text comparisons](BENCHMARKING-joins.md#packed-join-keys-and-longer-text-comparisons)
    brought CJK repeats to 2.281 ms (4.29× C) with 756/864 cache
    hits. Latin and mixed repeats improved on both access paths.
    All 240 growth ratios met 2×. CPU passed 29/240, down from 32.
    Reduce outer text decoding and indexed probe overhead. Include
    supplementary characters (7.61× indexed), early differences and
    mostly distinct keys when checking the next change.
    [Scalar LATERAL replay and indexed admission](BENCHMARKING-joins.md#scalar-lateral-replay-and-indexed-admission)
    cut indexed repeat CPU by 27–39% for int4, bigint, UUID and
    varchar. Median ratios are still 3.07–3.47×. Of 216 join pairs,
    31 met 3× CPU and all met 2× growth. Keep the late hot-key
    holdouts to catch premature cache exhaustion. Check clustered
    varchar (+5.1%) and LATERAL index (+3.1%) alongside repeated
    keys, short UTF-8 decoding and aggregate costs.
    [Binding index rescans](BENCHMARKING-joins.md#binding-index-rescans-for-parameterized-joins)
    raised join CPU passes from 23 to 66 of 132. Indexed repeats
    passed 22/24. LATERAL fell to 3.40× and direct parameterized
    scans to 4.26× C. Profile B-tree lower bounds and heap reads.
    Pipelined point CPU passes fell from 69 to 41 of 120. Check
    text and UUID hits in fresh servers and isolate client scheduling
    from backend work. All 252 growth pairs met 2×.
    Reusing B-tree match offsets and transferring TID ownership saved
    14–17 bytes per prepared hit and 32.6 kB per duplicate join.
    Same-server swaps showed mixed CPU changes. Fresh-server CPU passes
    stayed at 56/96 for joins and fell from 38 to 14/60 for point reads.
    All 156 growth pairs met 2×. Trace the repeated page header reads
    and execution owner setup before changing further scan state.
    Prepared terminal index projections now reuse their validated layout.
    Direct toggles saved 1.16–5.71% CPU. Pipeline CPU passes improved
    from 18 to 33/60, serial controls fell from 47 to 43/60, and joins
    fell from 55 to 46/96. All 216 growth pairs met 2×. Focus next on
    int4 and UUID serial hits, pipeline misses and nonrepeating join
    probes. Track both engines' CPU alongside pass counts.
    Backend query generations saved 44–51 bytes per prepared lookup.
    Pipeline CPU passes stayed at 33/60, serial fell from 55 to 49/60
    and joins rose from 53 to 55/96. All 216 growth pairs met 2×.
    Profile nonrepeating parameterized probes (4.54×) and LATERAL
    probes (3.45×) alongside pipelined integer misses.
    Reusing B-tree page counts and declaring the comparison range
    raised pipeline passes from 30 to 43/60 and serial from 49 to
    56/60. Joins fell from 53 to 47/96 despite same-server gains of
    2.13–6.93% across seven indexed joins. All 216 growth pairs met
    2×. Check the per-page visibility reader allocation on scattered
    probes and retain clustered and duplicate runs as controls.
    Lazy heap visibility state saved 60–68 bytes per hit and about
    35 kB per direct or LATERAL join. CPU passes stayed at 133/216
    and all growth pairs met 2×. All nine fixed-width spill types
    used 7.4–14.2% less CPU. All 54 met 2× CPU and 3× growth, with
    51 meeting 2× growth. Investigate the 18–36 kB per-join allocation
    increase in fixed-width batches and the remaining TID iterator
    setup cost on direct (4.43×) and LATERAL (3.44×) probes.
    [Inlining the visibility constructor](BENCHMARKING-joins.md#stack-allocation-for-fixed-width-visibility-state)
    removed 32 bytes per page and saved 19–42 kB per fixed-width
    spill join. All 54 pairs met 2× CPU and 3× growth. Pipelined
    points passed 41/60 CPU pairs and the eight original join cases
    passed 20/48. Direct and LATERAL probes remain at 4.25× and 3.28×.
    [Reusing closed index probes](BENCHMARKING-joins.md#reusing-closed-index-probes-within-a-join)
    cut direct and LATERAL allocation by 53% and 56%. CPU still measured
    3.92× and 3.10×. Across joins and point reads, 171/216 pairs met 3×
    CPU and all met 2× growth. Profile parameter evaluation and key
    encoding on each rescan. Recover the extra 30–36 bytes per ordinary
    point lookup and recheck repeated text and UUID joins.
    [Binding keys and sharing terminal transaction statuses](BENCHMARKING-joins.md#runtime-keys-and-transaction-status-across-index-probes)
    brought LATERAL to 2.55× (6/6) and direct to 3.43× (0/6).
    Indexed smallint, bigint, clustered and scattered varchar and duplicate
    holdouts passed 30/30. All 216 growth pairs met 2×. CPU passed 147/216,
    including only 69/120 point reads. Investigate B-tree lower-bound
    search (9.5–16.8% of indexed samples), int4 misses and text reads.
    Repeated text remains at 4.31× and UUID at 2.98× with three misses.
    [Reusing the inner row](BENCHMARKING-joins.md#reusing-the-inner-row-across-index-probes)
    saved 18–100 kB per indexed join and 22–97 kB on irregular keys.
    Discarded search hints after independent tests. Direct joins remain
    at 3.26×, LATERAL at 2.62×. CPU passed 132/216 and RSS growth met
    2× on all pairs. Isolate point-read overhead, especially the serial
    pass-count drop from 56 to 32/60 and pipelined UUID hits at 3.55×.
    [Binding prepared equality keys](BENCHMARKING-joins.md#prepared-equality-keys-across-portal-executions)
    saved 11–22 bytes per read. CPU passed 158/216 pairs, including
    29/60 pipelined and 51/60 serial. All met 2× growth. Pipelined UUID
    passed 12/12 but bigint passed 0/12 and text 1/12. Profile shared
    Bind and Execute costs on misses, which still take 3.31× for bigint
    and 3.71× for text without a heap fetch. Direct joins remain at 3.31×
    and repeated text joins at 4.16×.
    [Direct B-tree text encoding](BENCHMARKING-joins.md#encoding-text-directly-into-single-column-b-tree-keys)
    saved 102–145 bytes per lookup. CPU passed 171/216, including all
    60 serial pairs but only 37/60 pipelined. All growth pairs met 2×.
    Direct joins still take 3.56×. Repeated text takes 4.31× with one
    memo miss per distinct key. Investigate short UTF-8 decoding (19.8%
    inclusive) with mixed scripts, ASCII and UUID controls. Recheck
    pipelined varchar, which passed 6/12 despite medians below 3×.
    [Reusing validated prefixes](BENCHMARKING-joins.md#reusing-validated-utf-8-prefixes-in-sequential-scans)
    cut shared-prefix CPU by 6–14% in one process. Early differences
    cost 2.3% more. CPU held at 170/216 in the regular set, and the
    extra text and UUID set passed 10/48. All met 2× RSS growth.
    Supplementary text is still at 6.79×. Measure memo admission under
    pressure and the cost of retaining wide keys. Direct joins remain
    at 3.34× and serial text misses at 3.63×.
    [Shared memo prefixes](BENCHMARKING-joins.md#sharing-long-text-prefixes-in-join-memo-keys)
    reduced supplementary misses from 282 to 108 and halved CPU in
    the same server. Fresh CPU pairs passed 171/216 regular, 11/48
    text and UUID, and 6/48 wide. All met 3× RSS growth. Profile
    early differences (9.94×), unrelated keys and multiple prefixes
    before extending the encoding. Recheck pipelined int4 and int8
    misses (3.34× and 3.43×) independently of join memoization.
    [Sharing both ends](BENCHMARKING-joins.md#sharing-both-ends-of-join-memo-keys)
    cut early and interior edit CPU by 47–50%. Early edits still took
    5.09× and random repeats 10.10×. Join CPU passes fell from 104 to
    102/240 with all 240 meeting 3× growth. Profile wide-key decoding
    and capacity for unrelated values. For pipelined points, measure
    mutex trips by frame and preserve the ReadyForQuery flush.
    [Publishing on first admission](BENCHMARKING-portals.md#publishing-a-query-on-the-first-admission-attempt)
    removed three lock acquisitions per prepared read. Isolated Sync
    fell from 293 to 274 ns. Warm CPU pairs rose from 162 to 166/216
    overall but pipeline passes fell from 43 to 32/60. All 216 met 2×
    growth. Profile Bind and Execute separately for fixed-width keys.
    Pipelined int4 and int8 misses passed 0/12. Compare against UUID,
    varchar and text, including the serial mixed-script holdout.
    [Reusing the reader list at Bind](BENCHMARKING-probes.md#reusing-the-reader-list-at-bind)
    saved 62–65 bytes per fixed-width or varchar read and 272–273
    for text. CPU passes fell from 178 to 171/216, all seven losses
    on serial reads. All 216 met 2× growth. Serial int8 hits reached
    3.08× despite a small same-server improvement. Measure per-row
    Execute overhead on hits, including heap fetch, projection and
    wire encoding. Preserve UUID and mixed-script controls.
    [Reusing the first portal row buffer](BENCHMARKING-probes.md#reusing-the-first-portal-row-buffer)
    saved 239–242 bytes per hit. CPU passes rose from 163 to 169/216
    and from 18 to 22/60 on the two-column holdout. All met 2× RSS
    growth. Profile work shared by hits and misses before projection.
    Two-column int4 and int8 misses still take 3.18× and 3.32× CPU.
    Retain the small composite batch and large single-row render probes.
    [Dispatching validated extended frames](BENCHMARKING-probes.md#dispatching-validated-extended-frames)
    saved 143–146 bytes per hit or miss. CPU passes rose from 168 to
    183/216 but fell from 26 to 20/60 on the two-column holdout.
    All 276 met 2× growth. Compare statement snapshot acquisition and
    owner cleanup on both projections. Preserve reader registration,
    dependency checks, cancellation and reload admission.
    [Checking wraparound once at snapshot capture](BENCHMARKING-probes.md#checking-wraparound-once-at-snapshot-capture)
    cut isolated snapshot CPU from 465 to 375 ns and saved 63–66 bytes
    per read. Warm CPU passes rose from 162 to 163/216 and from 19 to
    31/60 on the two-column holdout. All 276 met 2× growth. All 33
    array, rewrite and catalog pairs passed both 3× limits on tmpfs.
    Profile repeated text joins (3.62×) and parameterized index joins
    (3.39×) alongside two-column int8 hits and misses (3.31× / 3.35×).
    [Repeated LATERAL equality probes](BENCHMARKING-probes.md#repeated-lateral-equality-probes)
    raised CPU passes from 108 to 169/192 across four join suites.
    All 192 met 3× growth. Profile unique emoji keys (4.33×), the
    direct parameterized join (3.33×) and remaining UUID outliers.
    Recheck two-column int8 hits and misses (3.46× / 3.59×) with
    unchanged point plans. Only 20/60 two-column pairs met 3× CPU.
    [Reusing a prepared reader for multiple columns](BENCHMARKING-probes.md#reusing-a-prepared-reader-for-multiple-columns)
    saved 143–146 bytes per miss and 175–256 per hit. CPU passes
    rose from 32 to 36/60 on two columns and 56 to 58/60 on the
    reordered three-column holdout. All 336 pairs met 2× growth.
    Trace shared Bind and Execute costs for int8 and UUID, including
    GETF calls and mutex acquisition. Keep Sync flush boundaries.
    Two-column int8 hits and misses reached 3.26× and 3.32×.
    The direct parameterized join still takes 3.40×.
    [Reporting settings after changes](BENCHMARKING-probes.md#reporting-settings-after-changes)
    cut same-server CPU by 0.9–3.6%. CPU passes rose from 274 to
    293/336. All met 2× growth. Serial and three-column controls lost
    two and one passes respectively. Trace B-tree metadata and page
    acquisition on int8 misses (3.15× payload, 3.08× two columns)
    and the direct parameterized join (3.38×). Preserve page identity,
    writer ordering and cancellation across suspension.
    [Closed equality probes](BENCHMARKING-probes.md#reuse-closed-equality-probes)
    saved 128–134 kB per full indexed join. The direct join reached
    3.24× and missed all six pairs. CPU passes rose from 288 to
    296/336 with all growth ratios within 2×. Depth-32 payload reads
    lost six passes. Separate int8 process variation from probe cost
    by interleaving fresh servers in both orders and profiling slow
    and fast runs separately.
    [Private root validation](BENCHMARKING-probes.md#checking-a-private-b-tree-root-once-per-lease)
    cut same-server join CPU by 3.1–6.8%. Direct joins reached 3.08×
    with one of six CPU passes. C's hash right join beat its indexed
    loop for one match per key and lost with three. Compare Lisp
    alternatives across both distributions before changing costs.
    Interleaved warm int8 misses still failed three of eight CPU pairs.
    Track per-connection segments and kernel CPU alongside the next
    profile of Bind, Execute and Sync. Keep the two- and three-column
    controls, which lost eight and five passes respectively.
    [Packed equality TIDs](BENCHMARKING-probes.md#packed-tids-for-equality-scans)
    saved 30–33 bytes per point hit and 17–33 kB per full indexed
    join. The Lisp hash alternative lost with both one and three
    matches per key, even at 4 MiB. Keep the current indexed plan.
    CPU passes fell from 308 to 302/336 with all growth within 2×.
    All 33 storage pairs passed both limits. Profile heap page
    acquisition on direct joins (3.21×) and the per-frame cost of
    pipelined int8 misses (3.25× payload and 3.05× two columns).
    [Indexed join memo admission](BENCHMARKING-probes.md#indexed-join-memo-admission)
    saved 18 kB per direct join and 5.8–6.6% CPU on strided integer
    holdouts. Only 88/96 established and 19/48 additional join pairs
    met 3× CPU. All met 2× growth. Compare a bounded ordered scan
    with C's merge right join on dense keys (4.71×). Profile repeated
    varchar (3.17×) separately. Keep the strided, dense, mixed and
    repeated probes in subsequent join measurements.
    [Private runtime keys](BENCHMARKING-probes.md#private-runtime-keys-for-index-rescans)
    saved 25–28 kB on direct and strided joins and 133 kB on long
    varchar scans. 335/384 CPU pairs and all RSS growth pairs passed.
    Direct probes passed 6/6, dense and strided joins 0/24. Investigate
    ordered scans for dense keys, repeated varchar hashing and the
    two-column int8 protocol path. Storage passed 33/33 on both metrics.
    [String hashing for join memoization](BENCHMARKING-probes.md#string-hashing-for-join-memoization)
    cut repeated ASCII join CPU by 5–8% for contiguous varying digits.
    138/192 warmed join pairs passed CPU and all passed growth. Keep
    the eight extra string holdouts. Greek padding still costs 6.51×
    C with 331/864 hits at 64 KiB versus 651 at 128 KiB.
    [Sharing wide text in memoized join rows](BENCHMARKING-probes.md#sharing-wide-text-in-memoized-join-rows)
    raised 64 KiB hits to 610/864 and cut Greek CPU by 30% to 4.35× C.
    Fresh join pairs passed 133/192 CPU and 192/192 growth.
    [Sharing both ends of a wide memo key](BENCHMARKING-probes.md#sharing-both-ends-of-a-wide-memo-key)
    closed the cache hit gap (652 at 64 KiB, 651 at 128 KiB). Six new
    Unicode cases improved 6–9.5% in alternating trials. All eight new
    cases still missed CPU. Original CPU passes fell from 135 to 119/192
    in fresh pairs. All 240 passed growth.
    [Borrowed text for scalar index joins](BENCHMARKING-probes.md#borrowed-text-for-scalar-index-joins)
    cut Greek allocation 42% and CPU from 4.19× to 3.92× C. All eight
    wide controls improved in alternating trials. Overall 132/240 CPU
    and 240/240 growth pairs passed. Investigate sharing encoded input
    across hashing and index probes. Keep both Unicode sets and check
    dense integers (4.53×), ASCII end digits and distinct varchar probes.
    [Predicting the first equal leaf slot](BENCHMARKING-probes.md#predicting-the-first-equal-leaf-slot)
    cut dense int4 CPU 8.4% and parameterized and LATERAL CPU 6% each.
    The original eight cases passed 48/48 CPU. Overall 132/288 passed
    CPU and 288/288 passed growth. Keep the eight new ordered and
    shuffled controls. Profile page acquisition and visibility on random
    int2 (6.18×) and ordered UUID (5.69×) alongside dense int4 (4.61×).
    [Reusing a heap page across index probes](BENCHMARKING-probes.md#reusing-a-heap-page-across-index-probes)
    cut dense int4 CPU 18.5% and ordered UUID CPU 14.7%. CPU passes
    rose from 136 to 140 of 288 in the paired rerun. All 288 passed
    growth. Address scattered reads (random int2 5.94×, zigzag int4
    5.65×) and wide text (+0.5–3.3% CPU and about 8 KiB per query).
    [Sharing fixed heap readers](BENCHMARKING-probes.md#sharing-fixed-heap-readers)
    cut int2 CPU 9.9–12.3%. Later page admission saved about 8 KiB on
    seven wide-text cases. With eight new scalar holdouts, 156/336 CPU
    and 336/336 growth pairs passed. Keep the payload checks (2/48 CPU)
    and profile scattered page acquisition and lower bounds on random
    int2 (5.38×) and zigzag int4 (5.24×).
    [Checking a predicted leaf before descent](BENCHMARKING-probes.md#checking-a-predicted-leaf-before-descent)
    cut ordered varchar CPU 27%, UUID 12.7% and scalar payloads 7.5–10.8%.
    CPU passes rose from 149 to 168 of 336. All growth pairs passed.
    Target missed probes next. The eight ASCII cases regressed 1–3.1%
    and scattered int2 still spent 18.5% of samples acquiring pages and
    9.2% finding the lower bound. Keep the scalar holdouts (1/48 CPU).
    [Admitting repeated probes and replaying UUIDs](BENCHMARKING-probes.md#admitting-repeated-probes-and-replaying-uuids)
    cut shuffled UUID CPU 56% and wide-text CPU 6.8–10.6%. With 16
    additional distribution and UUID controls, CPU passes rose from
    192 to 213 of 432. All 432 passed growth. Focus on scattered
    misses and unused fills. Twice-only UUID keys still cost 6.59×
    C CPU and added 8,316 bytes/query. Keep the hot and late repeats.
    [Ordered merge inputs](BENCHMARKING-probes.md#indexed-loops-versus-ordered-merge-inputs)
    accounted for 19 of 36 missed medians in the 72-case refresh.
    [Ordered index merge](BENCHMARKING-probes.md#ordered-index-merge-for-left-joins)
    cut median paired CPU 17.4% on the 14 retained switches. The first
    comparison moved from 36 to 47 of 72 passing medians. Charging
    repeated row copies restored the loop on smallint cycles. Keep
    stride and varchar churn as controls.
    [Compact hash builds for scattered probes](BENCHMARKING-probes.md#scattered-probes-and-compact-hash-builds)
    moved 49 to 52 of 72 medians under 3×. Eight switches won 64/64
    alternating CPU comparisons. UUID pairs, prefix, burst and churn
    still cost 3.22–3.63× C in that comparison.
    [Ordered UUIDs and monotone merge inputs](BENCHMARKING-probes.md#ordered-uuids-and-monotone-merge-inputs)
    closed the ordered UUID walk (3.85× → 2.17×) and all 90 merge
    CPU pairs passed. Of 19 remaining missed medians, 11 are varchar,
    seven UUID and one smallint cycles. Prioritize wide text, keeping
    churn and distinct probes separate. Check B-tree and sort semantics
    before extending merge eligibility, and account for duplicate spill.
    [Reusing UTF-8 across indexed join probes](BENCHMARKING-probes.md#reusing-utf-8-across-indexed-join-probes)
    won 68/72 multibyte CPU comparisons and cut allocation 14.6%.
    Varchar medians under 3× moved from 12 to 13 of 24. The whole
    supplemental run moved from 52 to 50 of 72. Keep short ASCII and
    integer controls. Seven multibyte cases still miss, as do distinct
    ASCII probes (3.75×) and churn (3.018×). Profile the remaining
    allocations across repeated keys and the cost of random page
    acquisition on distinct probes separately.
    [Borrowing rows for column equality](BENCHMARKING-probes.md#borrowing-rows-for-column-equality)
    moved 49 to 62 of 72 CPU medians under 3× in a fresh paired run.
    Eight of nine multibyte cases and 21 of 24 varchar cases passed.
    Ten misses remain. Profile the four resident UUID hash builds
    (pairs, prefix, burst and churn) together. Keep the four UUID
    indexed loops as controls. The other six misses were UUID late,
    smallint cycles, parameterized index, and variable-length, distinct
    and churn varchar. Check variable-width scratch allocation and
    random page costs independently.
    [Checking resident hash buckets before heap decoding](BENCHMARKING-probes.md#checking-resident-hash-buckets-before-heap-decoding)
    closed all four UUID hash gaps (24/24 CPU pairs) and raised the
    supplemental run from 59 to 64 of 72 passing CPU medians. The
    eight remaining misses all used nested loops.
    [Pricing cached index descents](BENCHMARKING-probes.md#pricing-cached-index-descents)
    moved five cases to resident hash plans (17 to 30/30 CPU pairs).
    The paired comparison held at 67/72 passing medians and raised
    2× medians from 19 to 25.
    [Reusing repeated index probes](BENCHMARKING-probes.md#reusing-repeated-index-probes)
    closed smallint cycles (468 to 150 lookups) and raised passing
    medians from 67 to 69/72. Two varchar gaps persisted.
    Distinct keys (3.57×) made 864 lookups for 864 probes and churn
    (3.24×) still made 718 for 900. Accented varchar (3.25×) also
    missed in the matrix despite winning
    all twelve separate alternating comparisons.
    [Reusing buffer pins during multilevel index rescans](BENCHMARKING-probes.md#reusing-buffer-pins-during-multilevel-index-rescans)
    closed the remaining supplemental join medians. Distinct varchar
    reached 2.63× and churn 2.57× C CPU. The paired run passed 72/72
    CPU medians and 423/432 CPU pairs at 3×. All 432 RSS growth pairs
    passed 2×.
    Keep the ordered walk, scattered probes and lease cleanup checks
    as controls. The 3× CPU target still has nine individual misses.
5. [ ] Extend P02 and P06 estimates as listed above. P11 ordered top-N
   now reuses evicted payloads and bounds memory for constrained varchar.
   Profile nested varchar counts, including filter evaluation and view
   planning. Profile the ordered varchar join alongside its shuffled
   holdout and repeat all three suites together.

### Common performance acceptance and regression coverage

- [ ] Compare paired runs against C PostgreSQL with CPU at most 3× C and
  record elapsed time. Track ready RSS, peak RSS and growth from ready to peak,
  with growth at most 3× C and a stretch goal of 2× C. Retain the explicit
  legacy peak RSS targets above. Report allocation per row or operation
  separately, along with GC CPU and spill behavior.
- [ ] Validate results and plans. Pin CPUs, use fresh servers and include
  holdouts. Use the ready-memory readings now available in the
  [view](t/view-performance.py) and [foreign key](t/foreign-key-performance.py)
  harnesses alongside routine, client and vacuum workloads.
- [ ] Run [workload memory](t/workload-memory.py) including concurrent and
  composite cases, P01 diagnostics, P03 ranges, P04 external expression
  indexes, P05 wide and skewed joins and spill, P07 catalogs with a C baseline,
  P08 and P09 workloads, P10 foreign key work and holdouts, and P11 primary,
  ordered and shuffled sweeps. See the [benchmarking guide](BENCHMARKING.md)
  for workload details and commands.
