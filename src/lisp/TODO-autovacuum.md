[Development TODO](TODO.md) · [Benchmarking](BENCHMARKING.md)

## P14 — Autovacuum

P14 is qualified. All 20 primary groups passed both 3× targets
in 140 fresh C/Lisp pairs. Median CPU was 1.61–2.93× C and median
ready-relative RSS growth was 0.45–2.62×. Three CPU and thirteen
RSS medians met the 2× stretch target. All 140 Lisp repeat FREEZE
passes emitted zero WAL. The table gives median paired CPU ratios.

| Workload | Disk alternating | Disk middle | tmpfs alternating | tmpfs middle |
| --- | ---: | ---: | ---: | ---: |
| Multi-index int4 | 2.37 | 2.29 | 1.69 | 1.88 |
| Multi-index int8 | 2.67 | 2.15 | 2.16 | 1.61 |
| Indexed ASCII127 | 2.48 | 2.54 | 2.19 | 2.31 |
| External text | 2.93 | 2.30 | 2.69 | 2.13 |
| Random external bytea | 2.38 | 2.32 | 2.17 | 2.18 |

The shared lazy vacuum follows the two-pass order in
`src/backend/access/heap/vacuumlazy.c`. Pruning makes LP_DEAD durable,
all indexes finish deletion, then reaping permits heap slot reuse.
On Linux, an indexed heap or TOAST scan can now retain complete,
validated resident maintenance WAL records for mixed pages instead
of writing and rereading their intermediate images. A scan can admit
64 MiB of backing vectors in total and hold at most 16,384 images.
Excess records write through. The previous prefix path remains bounded
at 256 KiB and 4,096 entries. Checkpoint, reset and unwind materialize
outstanding images. A newer durable write retires its own block.

The visibility map can publish a single byte with the heap edit under
the WAL lock when the resident map has no borrowers and the contributors
are unchanged. Borrowed, nested and spilled versions keep copy-on-write.
The scan reuses batch maps, caches a successful freeze on a page by
full XID and skips redundant normalization of frozen survivors without
deleting transactions. The scheduler, vacuum horizons and WAL format
are unchanged.

To reproduce the paired matrix with `t/vacuum-performance.py`, use
`--freeze --repeat-freeze --measure-setup --checkpoint-before-vacuum
--measure-checkpoint --measure-cluster --measure-io --measure-wal
--no-allocations --samples 7`. Run each deletion layout on disk and tmpfs
for 40,000 rows of `int4_multi_index`, `int8_multi_index` and
`ascii127_index`, 24,000 of `external_text` and 12,000 of
`external_bytea_random`. Measure Lisp allocation separately by replacing
`--no-allocations` with `--measure-gc`. Allocation probes use the
control connection and perturb short CPU samples. CPU includes the
first FREEZE and following CHECKPOINT across the cluster. RSS growth
is the peak through repeat FREEZE less ready RSS, including setup.

The qualification uses C at `4425a0fb36c`, pinned SBCL
`2.6.10.334-ab0880140` and `t/build-performance-core.py` with
`--server-image --defer-simd --gc-threshold-kib 12288` for all cases.
The GC interval is a saved-image build setting. It does not change
the default server or SBCL. Local logs and scripts are under
`/var/tmp/pg-p12-p14.XuwS0w/`. The matrix driver calls the indexed
ASCII case `ascii127_heap` with `indexed_ascii=true`. The CLI now
exposes the same payload index and leaf count check as `ascii127_index`.
See `final14/summary.txt`, `ratios.txt` and `validate14.sh`. A disk
bytea run timed out during the third sample. The first 42 complete
pairs were retained. Both engines reran the interrupted pair with
a longer client timeout, followed by the remaining pairs. Validation
checks each arm and phase once per sample.

In 36 alternating-order pairs against `a1932260300` on tmpfs with
the same build settings, median first FREEZE CPU fell 15.9–32.2%
across all twelve groups, including the network holdout. Allocation
fell 1.7–44.0% in eleven. On alternating external text, retaining
intermediate images avoided 94.95 MiB each of reads and writes.
Allocation rose 17.1% to 71.9 MiB there, with CPU down
26.7%. All 36 first FREEZE WAL advances matched and all 72 repeats
wrote zero WAL. See `abmemory/vacuum.jsonl` and `absummary.py`.

Three additional 40,000-row holdouts use shuffled int4 and int8
primary keys and multiple inet and inet[] indexes. In seven pairs
per layout on tmpfs, CPU was 1.51–1.88× C and RSS growth was
1.51–2.999×. Shuffled int8 has little margin. The initial three pairs
measured 3.03× on alternating deletes, versus 3.05× before the change.
Most of that peak occurred during INSERT. A 9.5 MiB GC interval cut
shuffled int8 RSS growth to 2.92× but slowed the disk CPU cases.
See `hold7/`, `holdout/`, `holdbase/`, `holdsmall/` and `qsmall/`.

The combined revision passed strict compilation, 2,240 Rove tests
and 1,177 checks in 163 legacy cases. The native autovacuum fixture
compared full recovered pages across both crash cuts for empty TOAST,
mixed TOAST and ordinary indexed heap pages. It also passed scheduler
shutdown, cancellation, mandatory freeze, restart and promotion checks.
The paired relation options and reload fixture, spill LZ4 promotion,
WAL crash recovery and the segmented and unsigned index smoke passed.
See `suite14/` and `unit14review.log`.

The P12 upstream comparison matched on 131 statements. On the same
12 MiB image, 81 routine pairs across 27 groups measured 1.63–2.86×
C CPU and 1.69–2.63× RSS growth, with median Lisp allocations of
0.31–112.43 MiB. Both P13 client matrices and portal lifecycle passed.
The 20devel client matched on 190 successes and the 16 client matched
on 183 successes plus seven expected diagnostics. See `combined12/`
and `suite14/`.

The earlier full disk and tmpfs qualification was at `3234294a6bc`.
All 20 groups met the 3× C RSS-growth target (0.42–2.16×), and all
140 Lisp repeats wrote zero WAL. Thirteen groups met the CPU target.
On disk, alternating external text, indexed int4, indexed int8 and
indexed ASCII127 missed the target, as did middle-delete indexed int8.
On tmpfs, alternating external text and indexed ASCII127 missed it.
Alternating external text used
3.42× C CPU on disk and 3.28× on tmpfs.
See `/var/tmp/pg-lisp-p14-hex-device-recheck.nJy6b9/summary.txt`.

An earlier tmpfs matrix at `fc4ad08b7ad` passed 42 C/Lisp pairs
across seven workloads and two delete layouts. Every repeat Lisp
FREEZE wrote zero WAL. Median FREEZE plus CHECKPOINT CPU was
1.86–3.55× C and median peak RSS was 0.88–3.90× C. Four of
fourteen groups met both targets under the historical absolute peak RSS
metric. The CPU misses were alternating
indexed ASCII127 (3.55×), external text (3.40×), and indexed int8
(3.17×). The middle-delete variants of those workloads met the
CPU target. See
`/var/tmp/pg-lisp-p14-current-after-reap-wal-qualification.xl254N/`.

A single-walk reap trial used the compacting pass to detect whether
it had reclaimed a requested slot. It retained the existing rewrite
when no slot matched and the existing derived-action path. The
proposal test matched the expected page bytes even with stale offsets.
All 20 tmpfs trios passed survivor and index checks, with matching
Lisp first-pass WAL and zero WAL on repeat FREEZE. External workloads
allocated 0.40–0.85 MiB less, but median CPU moved in both directions.
Indexed ASCII127 alternating used 4.9% more CPU, so the trial stayed
out of production. See
`/var/tmp/pg-lisp-p14-reap-single-walk-ab.l0ir9f/`.

The alternating phase census measured 62 ms in WAL page apply and
53 ms in page-record append on external text. The separate reapability
check accounted for 3.2 ms across 12,153 calls. On indexed ASCII127,
the initial scan took 24 ms and indexed reap took 32 ms, while the
reapability check accounted for 0.5 ms. The measurements include
wrapper overhead and nested phases. See
`/var/tmp/pg-lisp-p14-current-vacuum-outlier-phase-census.6Anuvy/`.

The indexed int8 comparison spent 11.5 ms in B-tree cleanup for
alternating deletes versus 8.4 ms for middle deletes. Indexed
heap reap took 5.1 versus 1.8 ms, and the reapability check took
less than 0.2 ms in both. The initial scan stayed near 6.7 ms.
See `/var/tmp/pg-lisp-p14-current-vacuum-int8-phase-census.WwlIjm/`.

A WAL subphase census at `8b42acdf281` covered both delete layouts
for external text, random bytea, indexed ASCII127, int4 and int8.
Alternating external-text append took 47.29 ms, including 23.53 ms
of image encoding and 21.61 ms appending records. Home-page apply
took 58.64 ms, including 35.74 ms in contiguous writes. Alternating
int8 spent 11.26 ms in B-tree cleanup and 6.64 ms in WAL append and
apply combined. Indexed ASCII127 spent 16.19 ms in append and apply
combined, versus 3.44 ms in B-tree cleanup. These inclusive timings
are from one instrumented run per layout. All ten survivor checks
passed and the repeat freezes wrote zero WAL. See
`/var/tmp/pg-lisp-p14-wal-subphase-census.aJtSSb/`.

A fresh alternating FREEZE profile at `7e224a6391c` covered
external text, random external bytea and three indexed controls.
All ten result checks passed and repeat FREEZE wrote zero WAL.
Read and write accounted for 20 of 62 external-text CPU samples
and 28 of 118 random-bytea samples. WAL control encoding appeared
in six external-text samples and two random-bytea samples, counting
callers. Each indexed CPU profile collected only 6–12 samples.
Logs are under `/var/tmp/pg-lisp-p14-freeze-sampling-census.ALUBGg/`.

A control-image formatting trial wrote the PGWAL6 prefix in one
pass and reused its encoded bytes for both the CRC and final
image. Seventy-eight generated checks and retained-reference
fixtures matched the existing bytes. Eight focused Rove checks
passed, including failure before control publication. All 25
same-image pairs passed survivor and index checks, matched the
first-pass Lisp FREEZE WAL volume, and wrote zero WAL on repeat
FREEZE. Median first-FREEZE allocation fell 0.05–0.79 MiB.
Combined FREEZE and CHECKPOINT CPU fell 1.7% on external text
and 22.4% on indexed int4, and rose 3.6–5.8% on the other
three workloads. The trial stayed out of production. Logs and
the reversible patch are under
`/var/tmp/pg-lisp-p14-wal-control-format-ab.oLzz1T/`.

At `6d71fc386d8`, 30 fresh tmpfs pairs passed against C across
five workloads and both delete layouts. Every Lisp repeat FREEZE
wrote zero WAL. First FREEZE CPU was 3.78–5.89× C. Including the
following CHECKPOINT, cluster CPU was 2.09–3.30× C, with seven
of ten workload and layout combinations within the 3× target.
The three above target were alternating external text, int4 and
int8. Peak RSS was 1.09–1.10× C for external values and 3.66–4.09×
for the indexed inline workloads. First FREEZE added at most
2.93 MiB to the inline cases' prior setup peak. Lisp first-pass
WAL volume ranged from 0.52–1.27× C. Replay and results are under
`/var/tmp/pg-lisp-p14-current-c.dc5RJu/`.

During fixture setup, the retired WAL page pool could supply a
replacement for 26 of 1,119 packed leaf rebuilds on int4, 52 of
1,609 on int8, and none of 1,814 on indexed ASCII127. This bounds
the allocation savings from drawing on the existing pool at
0.20 MiB for int4 and 0.41 MiB for int8. External text did not
rebuild a packed leaf. All four runs passed their result checks
and wrote zero WAL on repeat FREEZE.
See `/var/tmp/pg-lisp-p14-rebuild-pool-census.oMcyON/`.

Rotating the obsolete private leaf into statement scratch saved
8.41–13.59 MiB of setup allocation on the indexed fixtures.
Setup peak RSS changed by −1.32 to +0.28 MiB. Combined FREEZE
and CHECKPOINT CPU fell 14.0–18.6% for int4 and 3.2–13.3%
for indexed ASCII127, and rose 20.1–20.5% for int8. First
FREEZE collected for 1.26–1.60 ms in all six int8 trial runs.
No collection occurred in their baseline freezes. All 30 pairs
passed survivor and index checks where applicable, matched WAL
volume and wrote zero WAL on repeat FREEZE. REPL probes covered
byte parity, ownership rotation and partial-rebuild failure. Three
focused Rove checks passed. The prototype was reverted.
See `/var/tmp/pg-lisp-p14-rebuild-page-ab.kKFQ4F/`.

The 36-pair follow-up compared normal scheduling with a nursery
collection immediately before FREEZE. With normal scheduling, the
int4 speedup was 19.6–20.0% and the int8 slowdown was 12.2–19.7%.
The explicit collection eliminated automatic GC during all timed
freezes. With its CPU charged to each arm, the int4 difference
stayed within 1.0% and the int8 slowdown narrowed to 2.2–4.5%.
The ASCII127 results were 5.6% lower for alternating deletes
and 0.9% higher for middle deletes. All pairs matched WAL volume
and repeat FREEZE wrote no WAL. Replay and results are under
`/var/tmp/pg-lisp-p14-rebuild-gc-control.SOLMyQ/`.

Reusing one posting-item buffer per index VACUUM scan preserved
the rebuilt page bytes in 128 generated cases and passed three
focused Rove checks. Across 30 tmpfs pairs, alternating deletes
saved 0.29–0.38 MiB of FREEZE allocation for int4, int8 and ASCII127.
Middle and external-value cases changed allocation by at most
0.013 MiB. Combined FREEZE and CHECKPOINT CPU fell 3.8% for
alternating int8 and rose 3.4–5.5% for both int4 layouts and middle
int8. Every pair matched FREEZE and CHECKPOINT WAL volume, and
repeat FREEZE wrote no WAL. The prototype was reverted. Replay and
results are under `/var/tmp/pg-lisp-p14-posting-item-ab.aUnmBF/`.

The first-FREEZE allocation call graphs attribute 26–40% of samples
to insertion through `PUTHASH/EQUAL`. All those samples descend
through hash table growth. The shared dirty-page install and WAL
contributor update each account for 9–16% of samples across int4,
int8, ASCII127, external text and random bytea. The remaining
insertions come from heap and B-tree VACUUM publication. The existing
presizing and map reuse trials below measured mixed CPU and RSS.
Profiles are under `/var/tmp/pg-lisp-p14-freeze-sampling-census.ALUBGg/`.

The shared-reference trial stored contributors on the dirty reference
through pending publication while keeping private staging unchanged.
Four focused publication checks, three physical replay checks and
a pressure-accounting probe passed with the feature enabled. Across
30 tmpfs pairs, external workloads used 1.87–2.49 MiB less first-FREEZE
allocation. CPU fell 3.4–13.1% for external text and changed −2.7% to
+0.4% for random bytea. Indexed int4, int8 and ASCII127 changed
allocation by at most 0.20 MiB, and ASCII127 used 1.6–1.9% more CPU
for both layouts. Peak RSS changed −5.14 to +1.58 MiB across all
cases. Survivor and index checks passed, paired FREEZE and CHECKPOINT
WAL volumes matched, and repeat FREEZE wrote no WAL. The test image
added the reference slot to both arms. The experiment set the mode
once per server before workload writes. Checkpoint review found that
changing it with dirty pages present or binding it in one backend
would leave other readers with incomplete contributor maps.
The prototype was reverted
because the gains concentrated in external values. Replay and patches
are under `/var/tmp/pg-lisp-p14-wal-contributors-ref-ab.9gDYTK/`.

The setup-memory trial used an 8 MiB GC interval during INSERT and
DELETE and restored 32 MiB before the pre-VACUUM checkpoint. All
20 C and two-Lisp trios passed. Peak RSS through DELETE fell
11.77–30.95 MiB in every group. The indexed cases still peaked at
3.15–3.52× C through first FREEZE, despite saving 13.78–17.30 MiB.
Middle external text rose 11.23 MiB through FREEZE. Combined FREEZE
and CHECKPOINT CPU fell 15.2–16.9% for int4 and rose 10.1–16.2% for
int8 and 6.9–21.1% for ASCII127. Timed GC accounted for 1.42–1.84 ms
of the int4 decrease and 1.25–1.44 ms of the int8 increase. WAL
volumes matched between the Lisp arms, and all 40 Lisp repeats wrote
zero WAL. Defaults stayed in place. Replay and results are under
`/var/tmp/pg-lisp-p14-setup-gc-ab.JKM3Ih/`.

The indexed FREEZE profile passed twelve 240,000-row runs across
int4, int8 and ASCII127. Every repeat wrote zero WAL. The two
alternating int4 profiles attributed six of 34 samples to posting
survivor packing. The other five workload and layout combinations
had one or two such samples each. An isolated REPL loop copying
six million TIDs took 29.6–29.7 ms with slice copies and 4.7 ms
with pinned x86-64 word copies. The destination bytes matched.
The profile is under `/var/tmp/pg-lisp-p14-indexed-freeze-profile.MIjKZl/`.

The word-copy trial matched 128 complete rebuilt pages and 120 short
copy cases, including unaligned TIDs and a TID ending at the source
boundary. Three focused Rove checks passed. In 30 tmpfs pairs,
combined FREEZE and CHECKPOINT CPU fell 3.8% for alternating int4
and rose 3.3–4.9% across int8 layouts. The remaining workloads
varied in both directions. Peak RSS changed by at most 0.61 MiB
and allocation by at most 0.016 MiB. All WAL volumes matched and
repeat FREEZE wrote no WAL. The prototype was reverted. Replay is
under `/var/tmp/pg-lisp-p14-posting-words-ab.GMxX9d/`.

The indexed reap visibility walk reused the bounded line-pointer
iterator. Three focused Rove checks and 240 direct page and status
comparisons passed. Across 30 tmpfs pairs, combined FREEZE and
CHECKPOINT CPU rose 2.9–3.1% for int4 and 4.2–8.1% for int8.
ASCII127 changed −2.3% for alternating deletes and +8.9% for
middle deletes. Survivor and index checks passed, paired WAL
volumes matched, and repeat FREEZE wrote no WAL. The prototype was
reverted. Replay is under `/var/tmp/pg-lisp-p14-visibility-walk-ab.pXoCya/`.

The packed tuple-XID trial read adjacent xmin and xmax fields in one
bounded x86-64 load. It matched 1,080 XID comparisons through epoch
wraparound and on displaced pages, and four focused Rove checks
passed. Across 30 tmpfs pairs, combined FREEZE and CHECKPOINT CPU
fell 4.2% for alternating int4, 8.8% for middle int8, and 2.6–10.5%
for ASCII127. Middle int4 rose 2.4% and alternating int8 rose 0.9%.
Peak RSS changed by at most 1.98 MiB. All survivor and index checks
passed, paired WAL volumes matched, and repeat FREEZE wrote no WAL.
The prototype was reverted. Replay is under
`/var/tmp/pg-lisp-p14-packed-xids-ab.5U9fzq/`.

Standalone CREATE TABLE now marks the recovery survey complete for
the new main and TOAST heaps after the catalog save. Transactional
CREATE already registered those identities. The marker is in memory,
so restart still surveys recovered heaps. In the live check, fresh
VACUUM made no recovery estimator calls, while the same workload
after immediate restart surveyed six pages and kept all 500 expected
rows. The TOAST fixture also checked fresh counters before startup
survey can run, then verified detection and cleanup after restart.
All 2,229 Rove checks passed. The native scheduler, restart,
promotion, and mandatory freeze fixture passed, along with paired C
relation options and spill LZ4 standby restart and promotion. Logs
are under `/var/tmp/pg-lisp-p14-fresh-heap-indexed.5DIRzs/` and
`/var/tmp/pg-lisp-p14-fresh-heap-interop.ZfLuHa/`.

All 60 same-image pairs passed survivor and index checks, matched WAL
volume, and wrote no WAL on repeat FREEZE. The isolated 30-pair
indexed repeat lowered combined FREEZE and CHECKPOINT CPU across
all six groups by 1.6–5.7% and peak RSS by 0.58–1.23 MiB. The
middle-delete int4 CPU spike from the first matrix did not recur.
In the first matrix, external workloads changed −4.5% to +4.6%
in combined CPU and −5.54 to −0.01 MiB in peak RSS. See
`/var/tmp/pg-lisp-p14-fresh-heap-ab.5GkmRz/` and
`/var/tmp/pg-lisp-p14-fresh-heap-indexed.5DIRzs/`.

The exact commit `f0b4bd464a2` passed 30 fresh C/Lisp pairs on
tmpfs. First-FREEZE CPU ranged from 3.87× to 5.24× C. Combined
FREEZE and CHECKPOINT cluster CPU ranged from 2.24× to 3.23× C,
with nine of ten groups within 3×. Alternating external text missed
by 18.7 ms. Peak RSS was 1.08–1.10× C for external values and
3.64–4.05× C for the indexed cases. The indexed cases were already
15.82–26.31 MiB above their peak RSS ceilings before first FREEZE.
All repeat FREEZE passes wrote zero WAL. See
`/var/tmp/pg-lisp-p14-fresh-heap-current-c.nSo4LM/`.
The strict commit hook and the native scheduler, restart, promotion,
mandatory freeze, paired reloptions and compressed standby checks
also passed on that exact revision.

At `a7f9aad6a81`, 30 fresh C/Lisp/Lisp trios compared the
ordinary and deferred-SIMD images at a fixed 12 MiB GC interval.
The deferred image lowered peak RSS by 1.59–5.10 MiB across all
ten groups. The four external-value groups peaked at 0.91–0.96× C.
The six indexed groups peaked at 3.23–3.47× C and had already
exceeded their RSS ceilings by 2.20–13.73 MiB before first
FREEZE. Combined FREEZE and CHECKPOINT CPU was 1.95–3.30× C,
with seven groups within 3×. The Lisp images wrote identical
first FREEZE WAL volumes and zero repeat FREEZE WAL. See
`/var/tmp/pg-lisp-p12-simd-routines.IEBVdU/summary.txt`.

The file and offset traces found no spool writes during alternating
external-text FREEZE. WAL used 87.5 MiB and relation writes used
192.1 MiB. All 12,000 TOAST heap blocks were written twice,
accounting for 93.75 MiB of repeat writes. Middle-delete text rewrote
1,096 of the 12,000 blocks, and alternating random bytea rewrote
none. The indexed int4 heap also showed both writes on 177 blocks
for alternating deletes and 89 for middle deletes. All traced
workloads passed survivor verification and wrote zero WAL on repeat
FREEZE. Compressed traces, parsers and summaries are under
`/var/tmp/pg-lisp-p14-write-attribution.96Qhex/` and
`/var/tmp/pg-lisp-p14-write-offsets.0ZXzhp/`.

The alternating text census found mixed LP_NORMAL and LP_DEAD images
for all 12,000 TOAST blocks in resident WAL events. Those events used
42.53 MiB in total. A trial held the validated event bytes until the
reaper replaced them, with storage reads restoring the exact stamped
page into private scratch. Both crash cuts, after dead-TID publication
and after index cleanup before reuse, recovered the sampled image
byte for byte and verified all 600 surviving rows.

On tmpfs, the 16 MiB trial avoided 63.75 MiB of relation writes on both
repeated and distinct alternating text. Three fresh C/Lisp pairs per
workload showed combined FREEZE and CHECKPOINT CPU reductions of
18.5 and 17.9 ms, with 5.3 and 6.9 MiB more peak RSS and roughly
24 MiB more allocated. Combined CPU was still 3.11× and 3.07× C.
The 32 MiB trial avoided another 30 MiB of writes and increased both
CPU and peak RSS relative to 16 MiB. The distinct text middle-delete
case and the int4, int8, indexed ASCII and random bytea holdouts
showed no consistent gain. On the backing device, the 16 MiB trial
had the same write savings, with combined CPU down 31.8 ms for
distinct text and up 7.0 ms for repeated text. Both remained above
3× C. The 12 MiB trial avoided 49 MiB of writes per workload.

A separate reaping trial verified 102 packed page cases byte for byte
against the existing rebuild, including partial reaping, dirty free
gaps and source immutability. It checked the surviving tuple extents
and frozen XIDs before preserving their packed layout. The direct
path alone did not yield a consistent CPU gain. With 16 MiB retention,
combined CPU still measured 3.07–3.20× C on the two text workloads.
The experiments preserved first-FREEZE WAL volumes between Lisp
arms and wrote zero WAL on repeat FREEZE.

Exact-size vector reuse after the last deferred span retired saved
about 10.9 MiB of allocation versus retention alone on both
alternating text workloads. It left 13 MiB of excess allocation
versus baseline, with combined CPU at 3.42× and 3.26× C. The
production storage and reaping paths are unchanged.

Replay scripts, diffs and reports are under
`/var/tmp/pg-lisp-p14-toast-event-census.57w7SC/`,
`/var/tmp/pg-lisp-p14-retained-toast-recheck.fzHJpy/`,
`/var/tmp/pg-lisp-p14-retained-toast-budget.pH0ykZ/`,
`/var/tmp/pg-lisp-p14-retained-toast-holdout.tFXnCN/`,
`/var/tmp/pg-lisp-p14-retained-toast-frontier.ohq6L7/`,
`/var/tmp/pg-lisp-p14-retained-packed-frozen.EL5Roa/` and
`/var/tmp/pg-lisp-p14-retired-event-ab.7e5lIt/`.

The medium-gap CRC candidate computes the checksum over the encoded
prefix and suffix using two composed zero-byte transitions. The
Linux writer also uses it after confirming that the omitted gap is
zero. The canonical-table guard, reconstructed checksum for custom
tables, and compact record bytes are preserved. Direct checks covered
2,042 aligned zero lengths, 39 valid and corrupt medium-gap records,
and 78 exact writer comparisons with clean and bad gap certificates.
The Rove fixture checks that the Linux writer leaves its scratch
untouched and that the reader validates without allocating scratch.
All 2,230 Rove tests passed.

The refactored image finished nine fresh tmpfs trios. Combined
FREEZE and CHECKPOINT CPU fell by 12.8 ms for repeated alternating
text, 4.7 ms for distinct alternating text, and 13.4 ms for distinct
middle-delete text. The alternating cases still measured 3.14× and
3.18× C CPU. First-FREEZE allocation fell about 0.5 MiB for both
alternating cases, and paired peak RSS changed by +3.07 and −0.26 MiB.
All runs passed survivor and payload checks, matched first-pass
Lisp WAL volumes, and emitted zero WAL on repeat FREEZE.

The pre-refactor holdouts found up to 4.9 ms lower combined CPU on
random bytea. A six-sample exact-image repeat showed 1.85 and 1.53 ms
more combined CPU on alternating int4 and int8. Indexed ASCII127
was within 0.21 ms in both layouts. The alternating integer
regressions prompted a native CRC trial for retained header spans
of at least 32 bytes. The isolated checks matched checksums across
nine header widths. At 1,024 retained header bytes, 15,000 operations
took about 28 ms with the scalar prefix and 2.4 ms with the native
prefix. Replay scripts, diffs and reports are under
`/var/tmp/pg-lisp-p14-split-gap-crc.1sGXRw/`,
`/var/tmp/pg-lisp-p14-split-gap-roundtrip.hriMH7/`,
`/var/tmp/pg-lisp-p14-split-gap-holdout.ebWmlo/`,
`/var/tmp/pg-lisp-p14-split-gap-qualification.14lno7/` and
`/var/tmp/pg-lisp-p14-split-gap-indexed-recheck.4BcFWj/`.

The native-prefix image passed all 2,230 Rove tests and 36 fresh
indexed trios. In the six paired layout groups, combined CPU fell
by 0.04–1.27 ms. The alternating int4 and int8 regressions no longer
reproduced. Indexed peak RSS still measured 3.65–4.08× C. The first
Lisp FREEZE matched its paired WAL volume and every Lisp repeat
wrote zero WAL. See `/var/tmp/pg-lisp-p14-native-prefix.hx1MWG/`.

The runtime slab experiment reused already-zero ranges while writing
dense medium-gap images. It saved 15.9–19.2 ms of combined CPU on
alternating text and added 10.3 ms on distinct middle-delete text.
Direct slab reconstruction without reuse had mixed results. All
Lisp arms matched WAL volume and wrote zero WAL on repeat FREEZE.
The experimental slab writer stayed outside the tracked sources.
See `/var/tmp/pg-lisp-p14-direct-slab.gZcDpf/`.

The dense slab variant decoded 24,000 pages directly and skipped
23,952 zero fills on alternating external text. It decoded 112
pages directly on each alternating large-bytea fixture. It was
inactive on middle-delete text, segmented text, and the indexed
int4, int8 and ASCII127 controls. All 14 census runs passed survivor
checks and wrote zero WAL on repeat FREEZE. See
`/var/tmp/pg-lisp-p14-dense-slab-census.wYWogu/`.

The integrated slab reused zero ranges based on each slot's byte
offsets. The 24,000-row alternating census skipped 23,952 zero fills
for both 3,584-byte text and bytea, and 7,320 for 4,096-byte bytea.
It skipped none for 4,608-byte bytea and five for mixed widths.
In 18 fresh C/Lisp/Lisp trios, 3,584-byte alternating bytea saved
13.11–17.97 ms in every combined FREEZE and CHECKPOINT pair,
bringing the median to 2.98× C. The 4,096-byte case saved 5.26 ms
at the median with one slower pair. Alternating text and middle-delete
bytea medians changed by +1.33 and +0.34 ms. The two controls with
little or no reuse showed 8–9 ms of timing variation. The two
Lisp arms matched first FREEZE WAL volume and wrote zero WAL on
every repeat. See `/var/tmp/pg-lisp-p14-slab-shapes-corrected.0buaNF/`
and `/var/tmp/pg-lisp-p14-slab-shapes-paired.swRyTT/summary.txt`.
Commit `1e62ba56b76` enabled this path. All 2,231 Rove tests
passed, along with scheduler, restart, promotion, mandatory freeze,
paired relation options and spill-backed LZ4 standby recovery.
Thirty fresh C/Lisp pairs on the ordinary server image passed
survivor and applicable index checks. Every repeat Lisp FREEZE wrote
zero WAL. Nine of ten groups met 3× combined FREEZE and CHECKPOINT
CPU. Alternating external text reached 2.98× C. Alternating indexed
ASCII127 took 3.045× C, or 0.37 ms above its budget. The six indexed
groups peaked at 3.66–4.10× C, and setup alone exceeded those peak
budgets by 14.21–25.90 MiB. The four external-value groups met both
targets. See `/var/tmp/pg-lisp-p14-slabs-default.oPGtOs/summary.txt`.

A visibility trial cleared the page's all-visible state as soon as
an indexed dead slot was recorded. All 50 fresh C/Lisp/Lisp trios
passed survivor and index checks and matched Lisp first-pass WAL.
Repeat Lisp FREEZE wrote zero WAL. Combined CPU fell 5.3% on
alternating indexed ASCII127 and rose 6.9% on middle-delete ASCII127
and 9.7% on alternating external text. The trial was reverted.
See `/var/tmp/pg-lisp-p14-visibility-cutoff.saVeiD/summary.txt`.

Commit `29f2bc12597` cached the indexed-insert route's metapage
root block and level under the writer lock. For 12,000 rows,
metapage reads from routed inserts fell from 20,331 and 19,882
to 576 for the int4
and int8 multi-index cases, and from 12,000 to 192 for indexed
ASCII127. In 30 fresh C/Lisp/Lisp trios, setup allocation fell
12.46–12.47 MiB for int4 and int8 and 6.52 MiB for indexed
ASCII127. Setup CPU fell 8.4–12.1% and setup peak RSS fell
0.04–0.99 MiB across those six indexed groups. Both int8 layouts
collected during the trial's FREEZE instead of during setup DELETE.
Their combined CPU rose 17.7% and 18.5%. Survivor, index,
first-pass WAL parity and zero-WAL repeat checks passed.
The physical TOAST fixtures, paired DML restart, and unique-index
and UPDATE concurrency checks also passed. See
`/var/tmp/pg-lisp-p14-btree-batch-root-counts.EvIqVp/`,
`/var/tmp/pg-lisp-p14-btree-batch-root-retry.keOCYi/summary.txt`
and `/var/tmp/pg-lisp-p14-btree-batch-root-functional.DD7Y70/`.
In 36 client holdout trios using the 12 MiB deferred-SIMD images,
setup allocation changed by less than 0.05 MiB across all groups.
All client CPU medians stayed below 3× C. The baseline and trial
missed the RSS target in two and three groups respectively. The
trial misses were 0.11–0.66 MiB. See
`/var/tmp/pg-lisp-p13-btree-batch-root.fr2P1U/summary.txt`.
A further 30 VACUUM trios kept the deferred-SIMD images at
a fixed 12 MiB GC interval. Across the six indexed groups,
setup allocation fell 6.46–12.43 MiB and setup CPU fell
8.4–11.9%. Combined CPU fell 14.0% on alternating int8 and
rose 0.3% on middle-delete int8. Both were within 3× C.
Alternating external text and indexed ASCII127 exceeded
the combined CPU target at 3.06× and 3.22×. The indexed
RSS ratios were 3.09–3.62× C. All correctness and repeat
WAL checks passed. See
`/var/tmp/pg-lisp-p14-btree-batch-root-steady.3QzFQB/summary.txt`.

A shared 14 MiB deferred-SIMD image from `29f2bc12597` met the
CPU target in all 27 routine groups and all 12 client groups. All
routine groups exceeded the RSS target (3.42–4.23× C) and six
client groups met both targets. In 30 VACUUM pairs, four external
groups met the RSS target and all six indexed groups exceeded it
(3.04–3.40× C). Combined CPU exceeded 3× C for alternating
indexed ASCII127, indexed int8, and external text (3.25–3.33×).
Repeat Lisp FREEZE wrote no WAL. See
`/var/tmp/pg-lisp-common-gc14.HZaE4D/routine-client-summary.txt` and
`/var/tmp/pg-lisp-common-gc14.HZaE4D/vacuum-summary.txt`.

The same deferred-SIMD images used for the 10 and 11 MiB
client comparison completed 30 VACUUM trios. All six indexed
layouts exceeded the peak RSS target at both intervals. Median
overruns ranged from 0.19 to 10.77 MiB and started before
FREEZE. At 10 MiB, alternating indexed int4, int8 and ASCII127,
and alternating external text exceeded the combined CPU target
(3.10–3.34× C). At 11 MiB, only alternating external text
exceeded the combined CPU target (3.09× C). Survivor and index
checks passed, first-pass WAL matched, and repeat Lisp FREEZE
wrote no WAL. See
`/var/tmp/pg-lisp-p14-steady-gc10-11.D9Kmua/summary.txt`.

A bounded per-slot tuple buffer trial reused exact-size encoded tuples
across literal INSERT chunks. In 30 fresh tmpfs trios, setup allocation
fell 5.77–5.78 MiB for indexed ASCII127 and 1.54–1.57 MiB for indexed
int4 and int8. Combined FREEZE and checkpoint CPU rose 5.5–14.2%
across the ASCII127 layouts and 11.0–15.5% across the int4 layouts.
External-value setup allocation grew 0.19–0.73 MiB. Survivor, index,
first-pass WAL parity and zero-WAL repeat checks passed. The trial was
reverted. See `/var/tmp/pg-lisp-p14-literal-buffers.emuY6i/summary.txt`.
Paired medians recorded 0.87–1.09 ms more FREEZE and checkpoint GC
CPU for int4 and 0.23–2.14 ms more for ASCII127. The ASCII127
middle-delete case added 2.35 ms of total combined CPU and only
0.23 ms of GC CPU. External-value setup added 5.15–7.16 ms of
GC CPU. See `/var/tmp/pg-lisp-p14-literal-buffers.emuY6i/gc-summary.txt`.

On the current 12 MiB deferred-SIMD build, dirty WAL page installation
accounted for 46–52% of first-FREEZE allocation samples across indexed
int4, int8, ASCII127, external text and external bytea. Contributor
tracking accounted for 9.8–17.4% within those totals. Read and write
accounted for 28–35% of the external CPU samples. The three indexed CPU
profiles captured only 6–10 first-FREEZE samples each. All five shapes
passed survivor checks and wrote no WAL on repeat FREEZE. See
`/var/tmp/pg-lisp-p14-current-phase-profile.LmGYYQ/`.

Sharing the two immutable WAL marker lists for writes with no prior
contributors and no XID saved 0.52–0.83 MiB of first-FREEZE allocation
across the external-value layouts. It saved less than 0.07 MiB in each
indexed layout. Across 30 tmpfs trios, combined FREEZE and checkpoint
CPU changed by −6.3% to +6.5% and indexed peak RSS was 3.13–3.46× C.
The alternating external-text case still used 3.22× C CPU. Survivor,
index, first-pass WAL parity, zero-WAL repeat, contributor, and standby
restart and promotion checks passed. The trial was reverted. See
`/var/tmp/pg-lisp-p14-maintenance-markers.Ps4UE0/summary.txt`.

A read-only census grouped adjacent single-page index writes by
writer route and leaf block. At 12,000 rows, 26,458 int4, 25,841
int8 and 10,718 ASCII127 insertions repeated a successful plain
insertion on the same leaf. That bounds the avoidable full-page
copies at about 207, 202 and 84 MiB, respectively, before allowing
for routing and durability constraints. At 6,000 external rows,
the same upper bounds were 47 MiB for text and 140 MiB for random
bytea. The instrumentation preserved all writes and verified the
inserted row counts. See
`/var/tmp/pg-lisp-p14-private-leaf-census.eC1iK2/report.jsonl`.

The first private-leaf trial batched increasing keys only. At
12,000 rows, leaf stages fell from 36,066 to 21,209 for int4 and
from 36,079 to 21,334 for int8. Indexed ASCII127 stages held at
12,021. The 30 tmpfs VACUUM trios measured about 154–157 MiB more
setup allocation and 8.4–9.3 MiB more setup peak RSS in the
integer cases. In a separate client matrix, setup allocation fell
about 7 MiB per workload but several peak RSS and client CPU
ratios crossed 3× C. The trial stayed out of production. See
`/var/tmp/pg-lisp-p14-leaf-stage-counts.XxY0bG/report.jsonl`,
`/var/tmp/pg-lisp-p14-private-leaf-runs.zgXnqL/summary.txt` and
`/var/tmp/pg-lisp-p13-private-leaf-runs.CaooEN/summary.txt`.

The normal-descent variant reduced leaf stages by 72–74% for
int4 and int8 and 94% for indexed ASCII127. In 30 tmpfs trios,
ASCII127 setup CPU fell 10.7–11.6% and allocation fell 5.60–5.61
MiB. Integer setup CPU fell 3.0–4.9%, but allocation rose
148.2–151.3 MiB and setup peak RSS rose 6.1–9.2 MiB.
Survivor and index checks, first-pass WAL parity, zero-WAL
repeat, DML restart, unique-index concurrency, and LZ4 standby
promotion passed. The trial retained one WAL batch across the
entire index loop. See
`/var/tmp/pg-lisp-p14-descent-leaf-runs.riKGNa/summary.txt` and
`/var/tmp/pg-lisp-p14-descent-leaf-runs.riKGNa/count.jsonl`.

The same normal-descent image saved 8.30–8.52 MiB of setup
allocation and 41–91 ms of setup CPU in every client group
across 36 fresh trios. Peak RSS changed by −2.37 to +4.38 MiB.
Three groups exceeded the RSS target and the 4 MiB mixed UTF-8
cursor exceeded the CPU target at 3.14× C. Exact client results
passed. See
`/var/tmp/pg-lisp-p13-descent-leaf-runs.pZNZSc/summary.txt`.

Restoring per-insert WAL batches removed the integer allocation
regression. Across 30 tmpfs trios, setup CPU fell 5.5–10.1%
for indexed int4, int8 and ASCII127. Setup allocation fell
0.96–1.63 MiB for the integers and 6.25–6.41 MiB for
ASCII127. All six indexed groups still exceeded the peak RSS
target (3.21–3.40× C), and alternating ASCII127 used 3.31× C
combined FREEZE and checkpoint CPU. The page parity, savepoint
rollback, concurrency, restart and standby checks passed.
Review found a contributor-lineage risk when an unrelated
transaction drains the dirty-page map before a private leaf is
staged. The trial retained the leaf bytes without their earlier
XID contributors, potentially weakening the replay horizon check.
The prototype was reverted. See
`/var/tmp/pg-lisp-p14-short-wal-leaf-runs.AfdE3U/summary.txt`.
In 36 client trios, setup allocation fell 8.36–8.52 MiB and
setup CPU fell 37–86 ms across all twelve groups. Client CPU
met the target throughout. The 64 KiB int4, int8 and interleaved
bytea cases still exceeded the RSS target (3.02–3.11× C).
Exact client results passed. See
`/var/tmp/pg-lisp-p13-short-wal-leaf-runs.0lMPTD/summary.txt`.

A read-only primary WAL receipt probe reconstructed 12,000 mixed
TOAST pages for alternating external text. Each matched the home
page byte for byte. Across the complete maintenance run, receipt
reads and validation used 56.4 ms CPU for 86.0 MiB of records,
and span restoration took 11.0 ms. That total includes records
outside the mixed-page pass. Middle-delete text and alternating
random bytea found no mixed pages. The probe preserved all home
writes and is separate from the performance gate. See
`/var/tmp/pg-lisp-p14-receipt-shadow.MnitQN/report.jsonl`.

Two scoped repeats identified 32 records containing the 12,000
mixed pages, totaling 42.53 MiB. Receipt reads and validation took
22.29–23.15 ms CPU, and restoring those pages took another
5.72–6.41 ms. Both runs matched the existing home image for
every mixed page. The CPU cost of the I/O it would displace is
measured separately from this shadow. See
`/var/tmp/pg-lisp-p14-receipt-mixed-cost.jpxYXN/report.jsonl`.

The paired instrumentation attributed 39.14–42.31 ms CPU to the
12,000 intermediate writes and the 12,000 matching reap reads.
Receipt replay and restoration took 30.80–31.99 ms in the same
runs. The gross difference was 7.15–11.51 ms before retaining
WAL, handing off storage ownership, or settling a partially
written successor. Omitting location validation altogether would
raise that upper bound to 17.55–21.83 ms. The two holdout cases
had no mixed pages. This does not cover the 27.26 ms outlier on
the shared 14 MiB run. The probe preserved all home writes and
all repeats wrote zero WAL. See
`/var/tmp/pg-lisp-p14-receipt-displaced-io.9VrJu8/report.jsonl`.

A read-window REPL probe timed 12,000 copies of 8 KiB pages
from the existing eight-page slab into a reusable destination.
All eight runs matched the destination bytes and took
1.09–1.18 ms CPU. Removing that copy alone offers little
headroom for alternating external text, even before accounting
for direct-read vector ownership and syscall setup.

An owned home-page read census found an existing recycle buffer
available for 6,064 of 6,993 reads during indexed int4 setup and
6,137 of 7,076 reads during indexed int8 setup. The indexed ASCII127
holdout had 318 home reads and no available buffer. None of these
three alternating workloads used this read entry point during
FREEZE. Exact survivor, index and repeat checks passed. See
`/var/tmp/pg-lisp-p14-home-page-pool-census.o4YdDl/report.jsonl`.
The reuse trial returned the scratch buffer after a missing or
unstamped page and read both on-disk and deferred images into
the same owned buffer. The 30-trio matrix left all six indexed
RSS cases over budget. At 40,000 rows the median INSERT
allocation changed by less than 0.06 MiB in each indexed
group, and the 80,000-row follow-up changed it by less than
0.09 MiB across int4, int8 and ASCII127. Exact survivors,
indexes, first-pass WAL parity and zero-WAL repeat checks
passed. The trial was reverted. See
`/var/tmp/pg-lisp-p14-home-page-reuse.g0tcQM/summary.txt` and
`/var/tmp/pg-lisp-p14-home-page-reuse-80k.S8cpyj/summary.txt`.
A follow-up checked DELETE in those 40,000-row runs. Despite
the earlier indexed ASCII127 profile placing 65.6% of DELETE
allocation samples in the physical page-read path, DELETE
allocation stayed within 0.03 MiB of baseline across the six
indexed layouts. External text and random bytea saved
0.32–1.16 MiB. The profile and paired records are under
`/var/tmp/pg-lisp-p14-delete-current-profile.tm8S3j/` and
`/var/tmp/pg-lisp-p14-home-page-reuse.g0tcQM/vacuum.jsonl`.

A five-case alternating-delete census held the nursery at 11 MiB
and lowered the generation-1 interval from 10.24 MiB to 4 MiB
before setup. Indexed int4 and int8 peak RSS dropped 5.83 and
5.48 MiB, reaching 3.18× and 3.16× C. Indexed ASCII127 added
5.88 MiB and external text added 6.78 MiB. Random bytea changed
by 0.08 MiB. All survivor checks passed and both Lisp arms wrote
identical first FREEZE WAL and zero repeat FREEZE WAL. These
single trios do not establish timing or a general memory gain.
See `/var/tmp/pg-lisp-p14-generation-one.WsdSnf/summary.txt`.
Restoring the default interval before DELETE kept the indexed
integer peak savings of 5.76 and 4.65 MiB across three trios per
case. Peak RSS still reached 3.11× and 3.13× C. Indexed ASCII127
added 10.54 MiB and reached 3.57× C. External text and random
bytea added 5.85 and 2.11 MiB. All 15 pairs of Lisp runs matched
first FREEZE WAL and produced zero repeat FREEZE WAL. The trial
leaves the default collection settings in place. See
`/var/tmp/pg-lisp-p14-generation-one-setup-only.swBVKt/summary.txt`.
Across all 18 indexed samples in the deferred-SIMD run with
allocation probes disabled, both integer widths first exceeded
3× the corresponding C run's final peak RSS during INSERT.
Their median excess at that point was 3.20–4.55 MiB. Indexed
ASCII127 first crossed the same threshold during DELETE in both
layouts, with a median excess of 3.38 MiB on alternating deletes
and 6.54 MiB on middle deletes. All 12 external-value samples
stayed within the RSS threshold. See
`/var/tmp/pg-lisp-p14-measurement-overhead.vU31GC/vacuum.jsonl`.
Ten pairs on `b2b6e4b2d06` sampled resident mappings outside the
timed phases. Indexed ready RSS was about 62 MiB, with about
28 MiB in saved-core mappings and 31 MiB in anonymous mappings.
After INSERT, the indexed cases had 47–49 MiB anonymous and
79–81 MiB total resident. The indexed ASCII127 middle DELETE
reached 93.32 MiB at its high-water mark, then measured 72.06 MiB
at the phase boundary. Alternating DELETE reached 90.21 MiB
and retained 87.03 MiB at the boundary. All ten Lisp runs passed
survivor checks and wrote zero repeat FREEZE WAL. See
`/var/tmp/pg-lisp-p14-resident-maps.7F0gTo/summary.txt`.
An instrumented repeat sampled process RSS every 2 ms and logged
GC hook completions. Indexed ASCII127 middle DELETE's sampled
peak was 91.0 MiB and its last sample was 75.2 MiB. A GC hook
completed 2.4 ms after the peak sample. The alternating run
stayed near its 97.4 MiB peak through the phase, with the closest
hook 39.6 ms before the peak. These runs show different lifetimes
in the two layouts. Sampling and hooks can change GC timing;
the instrumented RSS figures are diagnostic. All ten runs passed
survivor checks and wrote zero repeat FREEZE WAL. See
`/var/tmp/pg-lisp-p14-gc-rss-timeline.tuaHcG/summary.txt`.
An offset-only DELETE trial reused a qualification row and a
64-offset array. The writer collected external pointers from the
current page and rejected batches used scalar requalification.
All 2,234 Rove tests passed. A live probe forced rejection and
verified savepoint rollback and indexed survivors.

The allocation diagnostic saved 5.44–5.51 MiB on the six indexed
layouts and 1.61–3.36 MiB on the four external-value layouts.
Across 30 trios with allocation probes disabled, indexed ASCII127
peak RSS fell 4.55 MiB on middle deletes but rose 5.14 MiB on
alternating deletes. Those cases reached 3.05× and 3.41× C.
Int8 saved 1.55–2.56 MiB of peak RSS and int4 added 0.55–0.61 MiB.
Both widths still missed the RSS target. The two Lisp arms
matched first FREEZE WAL and produced zero repeat FREEZE WAL.
The source trial was reverted after the alternating regression.
See `/var/tmp/pg-lisp-p14-compact-delete-ab.GTAeCr/summary.txt`
and `/var/tmp/pg-lisp-p14-compact-delete-alloc.VXCDqW/summary.txt`.

A scanner and parser census used the VACUUM fixture's 80 INSERT
statements of 500 rows in a warm REPL. Scanning allocated 9.80 MiB
for the integer inputs in the indexed fixture, 11.62 MiB for
full-width int8, and 34.86 MiB for ASCII127. Parsing, including
scanning, allocated 18.39–20.24 MiB for the integer inputs and
47.08 MiB for ASCII127. Allocating the 160,320 integer tokens
without token lists took 7.34 MiB. This isolates parser allocation
from the previously tested page reuse paths. It does not measure
server peak RSS or the cost of retaining a reusable token buffer.
An in-REPL trial reused up to 4,096 token objects and cleared their
values on unwind. It rendered normalized text before releasing the
tokens. All 320 large statements produced equal ASTs and normalized
text, and seven small cases matched, including lexical and syntax
errors. Warm savings were 7.31–7.38 MiB on the integer inputs and
10.98 MiB on ASCII127. Parsing took an additional 0.62–1.30 ms
for the integer inputs and 6.05 ms for ASCII127 per 40,000 rows.
This trial did not change production code or measure server peak RSS.

An insertion trial recycled the owned old leaf after a successful
packed rebuild and made the replacement eligible for later recycling.
Across 30 trios, setup INSERT allocated 10.56 MiB less for indexed
int4, 14.93–14.97 MiB less for int8, and 18.70–18.75 MiB less for
ASCII127. The 80,000-row holdouts saved 22.77, 31.61 and 37.29 MiB
respectively. Five of six indexed peak RSS groups still missed the
target in the shared matrix. Survivor and index checks, paired
first-pass WAL sizes and zero-WAL repeat checks passed. See
`/var/tmp/pg-lisp-p14-rebuilt-leaf-reuse.gnqlnf/summary.txt` and
`/var/tmp/pg-lisp-p14-rebuilt-leaf-80k.LiAhjj/summary.txt`.
All twelve integer failures in the 40,000-row matrix crossed
the RSS limit during INSERT. All three alternating ASCII127
failures first crossed it during DELETE. Before FREEZE, the
median indexed integer peaks were 82.09–84.54 MiB against
76.82–77.59 MiB budgets. The alternating ASCII127 group was
already at 94.60 MiB against an 88.01 MiB budget.

Recycling the old leaf alone, with the replacement's existing
WAL ownership mode, saved 5.89 MiB of INSERT allocations for
int4, 8.26–8.31 MiB for int8 and 14.26–14.27 MiB for ASCII127
in 30 trios. The 80,000-row holdouts saved 12.28, 16.48 and
28.30 MiB respectively. All six indexed RSS groups still missed
in the shared matrix and five peaked higher than the baseline.
Survivors, index entries, first-pass WAL parity and zero-WAL
repeat checks passed. See
`/var/tmp/pg-lisp-p14-old-leaf-reuse.Kryz0w/summary.txt` and
`/var/tmp/pg-lisp-p14-old-leaf-80k.FAhki4/summary.txt`.
A same-image comparison with allocation and GC probes off
reduced the collection interval from 11 to 9.5 MiB. Across
15 alternating-layout trios, int4 and int8 peak RSS fell
2.68 and 2.59 MiB respectively, while both still exceeded
their budgets by 7.33–7.98 MiB. ASCII127 exceeded its
budget by 10.69 MiB, and ASCII127 and external text still
missed combined CPU. Exact survivors, index checks and WAL
checks passed. The old-leaf trial was reverted. See
`/var/tmp/pg-lisp-p14-old-leaf-gc9p5-11.BJDAFw/summary.txt`.
A production-image comparison used a 6 MiB interval only during
fixture setup and restored 9.5 MiB before FREEZE. Across 15
alternating-layout trios, int4 and int8 peak RSS fell 5.79 and
2.45 MiB. They still missed by 2.90 and 6.55 MiB, and ASCII127
peaked 3.14 MiB higher. Combined CPU missed on int8, ASCII127
and external text. Exact survivor, index and WAL checks passed.
See `/var/tmp/pg-lisp-p14-setup-gc6-9p5.1YRwXa/summary.txt`.
A REPL trial reused a one-value workspace during index-key
preparation, following C's caller-owned datum workspace in
`FormIndexDatum`. About 20,000 rows with int4, int8 and
varchar indexes matched packed keys and uniqueness flags,
including NULL and multibyte values. The trial saved 0.88 MiB
of transient allocation with flat CPU, well below the observed
RSS gap. The source remains unchanged.

The archived syscall trace attributes 215 WAL writes and 217
WAL seeks to alternating external-text FREEZE while writing
87.50 MiB of WAL. Only 81 writes were at most 32 bytes. Middle
text had 96 WAL writes, and alternating random bytea had 133.
Combining existing split record-header and payload writes would
remove some small calls while leaving the WAL byte volume in
place. The trace is split by phase in
`/var/tmp/pg-lisp-p14-wal-append-syscalls.rz2eSP/result.txt`.

Reusing the installer’s dirty-page map lookup preserved all
216 private, shared, pending and taint cases in the REPL. The
five focused Rove checks, paired DML restart and LZ4 standby
promotion passed. In 30 trios at 11 MiB, combined CPU improved
7.5% for alternating random bytea and 2.4% for its middle layout,
but rose 1.5% on alternating text and 1.2–2.5% on the three
middle indexed layouts. All six indexed RSS groups still missed.
Survivor and index checks passed, first-pass WAL matched, and
repeat FREEZE wrote no WAL. The trial was reverted. See
`/var/tmp/pg-lisp-p14-single-page-map-probe.ax8Wfd/summary.txt`.

A same-image 11 MiB comparison kept the workloads and process
sampling identical and disabled only the allocation and GC
control-REPL probes in one arm. Across 30 tmpfs trios, all six
indexed groups still exceeded peak RSS with the probes off
(3.23–3.39× C). Probe-off combined CPU missed 3× C on all four
alternating text and indexed layouts, while the probe-on arm
missed on alternating text and ASCII127. Exact survivors,
indexes, first-pass WAL parity and zero-WAL repeat checks
passed. The probes affect the observed profile, and neither
mode qualifies the whole matrix. See
`/var/tmp/pg-lisp-p14-measurement-overhead.vU31GC/summary.txt`.
The 3× C peak budgets were 77.18–77.58 MiB for the indexed
integers and 87.95–88.38 MiB for indexed ASCII127. With probes
off, Lisp had already peaked at 82.30–85.21 MiB and
91.52–94.41 MiB respectively before FREEZE. See
`/var/tmp/pg-lisp-p14-measurement-overhead.vU31GC/absolute-budgets.txt`.

Checking the relation checksum mode once per page run removed the
extent lookup and no-op calls on unqualified writes. Qualified
runs still validate the complete run before cache invalidation or
I/O. The paired trial saved 0.65 and 5.17 ms of combined CPU on
repeated and distinct alternating text. Distinct middle-delete
text changed by +0.31 ms. Exact results, first-pass WAL parity
and zero-WAL repeat FREEZE passed for all Lisp arms. See
`/var/tmp/pg-lisp-p14-write-qualification-hoist.CHexQL/`.

The indexed int4 and int8 FREEZE benchmark now counts the surviving
TIDs in all three pg-lisp indexes after the timed phases. Four
paired smoke runs on 501 rows covered both delete layouts. Each
physical index contained 251 TIDs, counting every TID in a posting
list. All Lisp repeat freezes wrote zero WAL.
See `/var/tmp/pg-lisp-p14-multi-index-verifier.DwQfZY/`.

A multiplicative hash for WAL page keys sped up synthetic successful
lookups by about 56% for ordered keys and 27% for shuffled keys.
Six focused Rove checks passed with the trial enabled. In 25 paired
server runs, first-pass FREEZE WAL volume matched and repeat FREEZE
wrote zero WAL. Median combined FREEZE and CHECKPOINT CPU fell 0.7%
for random bytea, was flat for indexed int4, and rose 1.4–2.2% for
external text, indexed int8 and indexed ASCII127. First-FREEZE
allocation increased by 1.7 MiB for random bytea and 2.2 MiB for
external text. Peak RSS changes ranged from −0.2 to +2.3 MiB. The
trial was reverted. Results, replay and patch are under
`/var/tmp/pg-lisp-p14-wal-mixed-key-hash-ab.Vj0nqc/`.

Four fresh CPU profiles per workload on tmpfs passed the normal
survivor and index checks. All 20 repeat freezes wrote zero WAL.
External text had 45 read and 51 write self samples out of 306,
with 76 inclusive samples in WAL append and 26 in batched relation
writes. Random bytea had 52 read and 60 write self samples out of
436, with 79 inclusive samples in WAL append and 49 in scalar
relation writes. The median first FREEZE made 1,863 write calls
for text and 24,513 for bytea. Indexed int4, int8 and ASCII127
collected 24, 26 and 51 samples across the four runs respectively.
Profiles, replay and the summary are under
`/var/tmp/pg-lisp-p14-freeze-io-attribution.02UWMN/`.

The write-run census identified the TOAST deferral check as the
reason batching differs between the two external workloads. With
24,000 rows and alternating deletes, the check accepted all
24,000 TOAST page spans in runs of at least four on external text
and vetoed all 24,000 on random bytea. It also vetoed 24,000
TOAST spans on middle-delete random bytea and accepted a separate
12,000. The eight census runs passed the survivor and index checks
and repeat FREEZE wrote no WAL. Replay and results are under
`/var/tmp/pg-lisp-p14-freeze-write-gates.tvoOfE/`.

A narrower deferral guard checked for dead line pointers before
vetoing a run with a candidate TOAST prefix. The REPL matched 64
line-pointer combinations for raw and compact images, and three
focused Rove checks passed. Across 21 same-image pairs, every
first-pass WAL volume matched and every repeat wrote zero WAL.
Both middle-delete external workloads saved 5,624 write calls and
0.38–0.43 MiB of first-FREEZE allocation. Combined FREEZE plus
CHECKPOINT CPU fell 6.1% for text and rose 4.8% for random bytea.
Neither alternating layout saved write calls. The indexed controls
also showed substantial CPU variation with identical write counts.
The prototype was reverted. Replay, results and patch are under
`/var/tmp/pg-lisp-p14-toast-dead-slot-guard-ab.yXvCvV/`.

A local 256-bit VPCLMULQDQ CRC32C prototype matched 199,416 seeded
slices, including unaligned starts and lengths through 1 MiB. It used
about 28–32% less CPU for 1 KiB through 1 MiB slices, with zero observed
allocation. A ten-run census found that slices of at least 256 bytes
covered more than 99.9% of the bytes entering the existing native fold
on both external layouts and the indexed controls. Across 30 matched
tmpfs pairs, median FREEZE plus CHECKPOINT CPU fell 2.4–4.2% on external
text and 6.8% on middle-delete random bytea, and rose 0.5% on alternating
random bytea. Indexed int4, int8 and ASCII127 medians ranged from 6.0%
lower to 1.1% higher. All pairs matched survivor and index checks and
first-pass WAL volume. Every repeat freeze wrote zero WAL. See
`/var/tmp/pg-lisp-p14-wide-crc-ab.TsOPzg/` and
`/var/tmp/pg-lisp-p14-wide-crc-slice-census.djAwjQ/`.

At 24,000 external rows and 80,000 indexed rows, a 40-pair rerun
reduced FREEZE plus CHECKPOINT CPU by 1.6–6.0% on both external
types and layouts. Indexed control medians ranged from 7.9% lower
to 2.3% higher. Alternating external-text measurements taken on a
physical core shared with another trial were replaced by four pairs
on a separate core. All 44 measured pairs matched first-pass WAL
volume and wrote zero WAL on repeat FREEZE. See
`/var/tmp/pg-lisp-p14-wide-crc-large-ab.nu3cIJ/` and
`/var/tmp/pg-lisp-p14-wide-crc-large-alt-text-rerun.9JjHX8/`.

Native x86 CRC32C now uses the wide fold for canonical tables and
slices of at least 256 bytes when both the CPU and OS support it.
The shared tail expands in each kernel to preserve instruction
selection on the pinned SBCL build. All 58,082 pinned portability
checks and 2,218 Rove tests passed, including the hot allocation probes.
Saved-image startup passed with wide, narrow and scalar dispatch.
WAL crash recovery, vacuum scheduler and freeze, and LZ4 standby
restart and promotion passed. See
`/var/tmp/pg-lisp-p14-wide-crc-macro-startup.93nCFY/` and
`/var/tmp/pg-lisp-p14-wide-crc-macro-functional.9UUyKS/`.

All 42 paired C/Lisp runs with the production kernel passed survivor,
payload, and applicable index checks. Every Lisp repeat freeze wrote
zero WAL. Median FREEZE plus CHECKPOINT cluster CPU ranged from
1.78× to 3.69× C and cumulative peak RSS from 0.85× to 3.81× C.
Alternating-delete external text and indexed int4, int8 and ASCII127
still exceeded the CPU target. The two random-bytea layouts used
2.10× and 2.32× C CPU. See `/var/tmp/pg-lisp-p14-wide-crc-c-final.VTiyyc/`.
Another 12 same-image pairs toggled wide dispatch before FREEZE on
the three alternating indexed workloads. Median FREEZE plus CHECKPOINT
CPU fell 0.7% on int8 and 5.2% on ASCII127 and rose 2.4% on int4.
WAL volume matched and every repeat freeze wrote zero WAL. See
`/var/tmp/pg-lisp-p14-wide-crc-final-indexed-ab.ZEcj30/`.

A full GC between the fixture checkpoint and FREEZE was tested in
24 same-image tmpfs pairs across external text and indexed int4, int8
and ASCII127. All pairs passed survivor and index checks, matched WAL
and wrote zero WAL on repeat FREEZE. Paired peak RSS fell by
0.07–13.22 MiB, but including the collection raised median total
CPU by 2.76–15.00 ms in every case and layout. Alternating indexed
ASCII127 was faster during FREEZE plus CHECKPOINT, but the preceding
collection cost more than it saved. The GC was a diagnostic only.
See `/var/tmp/pg-lisp-p14-current-before-freeze-gc.WNN8LG/`.

A same-image comparison at `f5d547623eb` tested 32 and 16 MiB GC
intervals from setup through repeat FREEZE. All 42 tmpfs pairs matched
survivors and first-pass WAL, and all repeat freezes wrote zero WAL.
The 16 MiB interval lowered cumulative peak RSS by 14.6–17.2 MiB on
external text and 7.5–10.4 MiB on random bytea. FREEZE plus CHECKPOINT
CPU rose 2.2–4.3% on text and 1.4–11.0% on bytea. Indexed int4 and int8
lowered peak RSS by 11.7–17.5 MiB, while middle-delete vacuum plus
checkpoint CPU rose 19.9% and 19.0% respectively. The server default
stays at 32 MiB. See `/var/tmp/pg-lisp-p14-gc-interval-ab.i7Um16/`.

Restoring 32 MiB before the first FREEZE was tested in 30 matched
pairs. The smaller interval lowered setup peak RSS by 8.0–15.3 MiB
on external text and 5.4–7.9 MiB on random bytea. Cumulative peak RSS
improved by at most 3.5 MiB in these groups. FREEZE plus CHECKPOINT
CPU still rose 1.8–4.3%, and the two middle-delete integer groups
rose 19.4–20.2%. Exact results and WAL checks passed. See
`/var/tmp/pg-lisp-p14-gc-interval-setup-only-ab.djp0Yf/`.

A TOAST chunk trial passed a displaced octet vector to the existing
tuple encoder. It matched 11,976 tuple encodings covering every chunk
length. In 36 live pairs, population allocated about 40 MiB less
for external text and 80 MiB less for both bytea workloads. Setup peak
RSS rose 7.0–22.3 MiB in all six external groups, and cumulative peak
RSS rose in five. The trials matched first-pass WAL volume and wrote
zero WAL on repeat FREEZE. See
`/var/tmp/pg-lisp-p14-toast-chunk-view-ab.xAVzn7/`.

A separate census tried giving single-row TOAST heap extensions first
use of retired WAL buffers. At 6,000 input rows it reused 2,796 buffers
for external text and 5,231 for random bytea in each layout. WAL page
copies incurred exactly as many additional fresh allocations as heap
extensions saved. All eight pairs passed data and index checks and
matched first-pass WAL. See
`/var/tmp/pg-lisp-p14-toast-extension-census.wDjrTt/`.

Reusing the existing B-tree insertion route within one TOAST value
reduced meta-page reads from 16,000 to 8,060 for external text and
from 32,000 to 8,181 for each bytea case. Across 36 pairs, population
allocated 2.0–2.1 MiB less for text and 6.3–6.6 MiB less for bytea.
Population CPU fell 0.7–2.0% across the external groups. Cumulative
peak RSS and timed vacuum CPU varied by case. Survivor and index
checks passed, with matching first-pass WAL and zero WAL on repeat
FREEZE. See `/var/tmp/pg-lisp-p14-toast-insert-route-ab.yJkqDc/`.

TOAST now uses the route only for multi-chunk values. In 27 matched
pairs on the same Lisp image, population CPU fell 1.0–2.3% across
external text, random bytea, and repeated bytea. Population allocation
fell 6.4–6.5 MiB for text and 18.9–19.9 MiB for bytea. FREEZE plus
CHECKPOINT CPU fell 1.4–4.2% in five of six external groups and rose
0.8% for alternating random bytea. Indexed int4, int8, and ASCII127
controls varied by at most 1.6% in the timed phase. Survivor and payload
checks passed, first-pass WAL matched, and repeat FREEZE emitted zero
WAL. See `/var/tmp/pg-lisp-p14-toast-insert-route-source-ab.eapmz5/`.

A same-image maintenance trial extended eligible contiguous WAL home
write runs from 16 to 32 pages. It kept the 16-entry positional vector
limit and checked the additional pages against the existing deferral
rules. The external cases made 27–768 fewer write calls per FREEZE,
with identical first-pass WAL and zero repeat WAL across all 27 pairs.
Timed FREEZE plus CHECKPOINT CPU fell 2.1% for alternating text and
10.8% for alternating repeated bytea. It rose 4.5–10.6% for the other
four external groups. Indexed int4, int8 and ASCII127 changed by
−2.1% to +0.5%. The default stays at 16 pages. See
`/var/tmp/pg-lisp-p14-maintenance-wide-slab-ab.edLvB1/`.

A direct compact-image encoder skipped the scratch page copy for
resident pages. It matched 1,152 complete payload comparisons,
including nonzero bytes in the omitted gap. All 18 live pairs
matched survivor checks and first-pass WAL volume, with zero repeat
WAL. Alternating external text used the new encoder 24,556 times
and its median FREEZE plus CHECKPOINT CPU rose 6.8%. Other layouts
ranged from 4.3% lower to 12.6% higher. The encoder stays experimental.
See `/var/tmp/pg-lisp-p14-direct-gap-parity-ab.RCfi5Z/`.

A read-only TOAST prune shadow tested whether prior heap blocks and
the existing vacuum action codec could reconstruct intermediate mixed
pages. Alternating deletes had 12,000 eligible pages with repeated
text and 12,462 with distinct high-entropy text. At an estimated
1 MiB owner budget, every descriptor fit and reached a successor,
with modeled peak charges of 576 and 604 KiB. At 256 KiB, 7,280
and 6,938 fit. The codec reconstructed every candidate exactly
before stamping. Another 765 sampled successors matched full
reconstructions after adding the actual LSN and checksum. Only
four high-entropy middle-delete pages qualified. The other middle
case, random bytea and the inline controls did not use this path.
All eight runs preserved ordinary physical writes, passed survivor
checks, and emitted zero WAL on repeat FREEZE. The modeled savings
are about 94–97 MiB of intermediate writes for alternating text.
A real owner still needs predecessor authentication, settlement before
checkpoint, and an independent image before a possibly partial overwrite.
See `/var/tmp/pg-lisp-p14-toast-stamped-successor-checked.7Jykyv/`.
Reconstructing and stamping the sampled successors took about
3.0–3.6 microseconds per page through the current action codec,
excluding the comparison with the observed page. A direct
compaction shadow matched all 765 stamped samples again and
took about 1.2 microseconds per page. This only measures replay;
predecessor reads, action capture, admission and settlement still
need an end-to-end comparison. See
`/var/tmp/pg-lisp-p14-toast-stamped-successor-cost.WdFYeV/` and
`/var/tmp/pg-lisp-p14-toast-compacted-replay-shadow.AXN57o/`.
Recording prune and freeze actions during the existing scan matched
the independent encoder byte for byte on all 24,462 alternating
candidates. Both runs still made the original physical writes, so
the result establishes that action capture can share the scan and
leaves the live overlay's CPU cost open. See
`/var/tmp/pg-lisp-p14-toast-derived-action-shadow.3VCHAs/`.

The clean-source check accepted all 24,462 alternating candidates.
Under the storage lock, 375 repeated-text and 390 high-entropy
samples were identical to the page read directly from the relation
file. Their replayed successors also matched after stamping. A
separate capture-only A/B matched WAL volumes in all 12 pairs and
produced zero repeat WAL. Median FREEZE plus CHECKPOINT CPU moved
−0.44% for repeated text, −4.81% for high-entropy text, −5.48% for
random bytea and +4.65% for the indexed int4 control. These small
samples leave the capture cost uncertain. The trial kept all home
writes. See `/var/tmp/pg-lisp-p14-toast-physical-predecessor-shadow.cFHxRY/`
and `/var/tmp/pg-lisp-p14-toast-derived-action-cost-ab.R8FI3J/`.

An intermediate write can be skipped only when applying a durable
WAL spool and the relation file still contains the authenticated
predecessor. Keep a complete, independently owned page before any
scalar write, vector write, or checkpoint settlement can overwrite
that predecessor. For a successor from a verified durable spool,
retain a copy of the successor. For a direct write without that
durability guarantee, keep the reconstructed current page until
the write succeeds. A failed write must leave the owned image
available for retry even if it partially overwrote the file.

Three opt-in live trials each ran eight same-image pairs. With
full replay at admission, alternating repeated and high-entropy
text skipped 93.75 and 97.36 MiB of writes but read the same amount
again. Median FREEZE plus CHECKPOINT CPU rose 43.15% and 41.04%.
Certifying the clean source and invalidating the candidate before
any overwrite removed the extra reads. CPU still rose 49.21% and
36.63%. Capturing actions during the scan and replaying through one
compaction pass brought those increases to 28.12% and 23.88%.
That version still allocated 191 and 199 MiB more during FREEZE and
raised peak RSS by 7.27 and 5.32 MiB. All 24 pairs matched WAL
volumes and emitted zero WAL on repeat FREEZE. Random bytea and
indexed int4 had no admissions. The prototype remains opt-in.
See `/var/tmp/pg-lisp-p14-live-toast-delta-ab.Rg9TqJ/`,
`/var/tmp/pg-lisp-p14-certified-toast-delta-ab.bq5vnR/` and
`/var/tmp/pg-lisp-p14-fast-toast-delta-ab.PFN2Dj/`.

The next live trial used the encoder's dirty reference for admission,
kept a full successor copy only on write failure, and let predecessor
reads use the reaper's existing read-ahead buffer. Both text cases kept
their write savings with identical read bytes and syscall counts.
Median FREEZE plus CHECKPOINT CPU rose 7.47% for repeated text and
3.72% for high-entropy text. Extra FREEZE allocation fell to 3.91
and 4.21 MiB. Peak RSS moved by −4.23 and +4.51 MiB. Random bytea
and indexed int4 admitted no pages. All eight pairs matched WAL
volumes, and repeat FREEZE emitted zero WAL. See
`/var/tmp/pg-lisp-p14-bounded-toast-delta-ab.XFcoSh/`.

The shared proposal/replay compactor and admission from validated
WAL spans reduced median FREEZE plus CHECKPOINT CPU by 4.11% for
repeated text and 8.71% for high-entropy text in alternating
deletes. Reads and write savings matched the preceding trial.
Extra FREEZE allocation was 3.56 and 3.79 MiB, and peak RSS rose
1.00 and 0.78 MiB. All 14 same-image pairs matched WAL volumes
and emitted zero WAL on repeat FREEZE. Random bytea, indexed
int4 and int8, and indexed ASCII127 admitted no pages. The
high-entropy middle-delete fixture admitted four pages per trial.
The low-admission controls had CPU changes from −3.43% to +5.52%.
In 14 paired C runs the two alternating text cases were 3.51× and
3.14× C cluster CPU across FREEZE plus CHECKPOINT and 1.09× and
0.92× peak backend RSS. Inline indexed controls reached 2.54–3.19×
cluster CPU and 3.39–3.97× peak RSS. The remaining CPU or RSS
targets are still open. See
`/var/tmp/pg-lisp-p14-span-toast-delta-ab.nUiuYd/` and
`/var/tmp/pg-lisp-p14-span-toast-delta-c-pair.Y8a2rg/`.

Two immediate-stop tests killed an owned server after the first
durable mixed-page admission and after a successor home write
before retirement. Each restart recovered all 1,200 survivors,
matched sampled external payloads and primary index contents, and
emitted zero WAL on repeat FREEZE after completing maintenance.
See `/var/tmp/pg-lisp-p14-mixed-toast-crash.PZIg7Y/`.

The replay now charges the predecessor read and checks its full
page checksum. The regression fixture rejects a changed predecessor
even when its stored checksum field is intact. With the proposal
and replay sharing the compactor, replay can reuse the stamp of the
exact validated WAL reference. An instrumented live run compared
every reconstructed byte with its independently decoded WAL span.
All 24,466 pages matched, including repeated text, distinct text,
and the four high-entropy middle-delete pages. The oracle reads
each page at admission, so it is kept out of the performance runs.
See `/var/tmp/pg-lisp-p14-stamped-toast-replay-oracle.w7umBc/`.

The final checksum-validating prototype did not meet the CPU gate.
On tmpfs, median FREEZE plus CHECKPOINT CPU rose 4.23% and 4.30%
for repeated and distinct text across two pairs each. In three
disk pairs per text case it rose 3.95% and 5.89%. The 93.75 and
97.36 MiB application write reductions did not lower median
Linux process writeback bytes. Disk wall time moved by −5.23%
for repeated text and +45.50% for distinct text, with high
run-to-run variance. All 20 pairs matched WAL volumes and
emitted zero WAL on repeat FREEZE. The production tree keeps
prefix deferral. The tested mixed-page changes and Rove cases
are archived in `/var/tmp/pg-lisp-p14-toast-deferral-prototype.yJ5Xio/prototype.patch`.
See `/var/tmp/pg-lisp-p14-stamped-toast-delta-ab.abKqoy/` and
`/var/tmp/pg-lisp-p14-stamped-toast-delta-disk-ab.B70RvR/`.

In the preceding paired C run, fixture setup accounted for
95.96% of the Lisp peak RSS increase on indexed int4, 95.72%
on indexed int8 and 92.98% on indexed ASCII127. Peak RSS before
inserts was about 68 MiB, was 112–119 MiB after deletion, and
was 114–122 MiB after FREEZE and CHECKPOINT. These measurements
attribute most of the excess to setup, so tuning the timed VACUUM
alone cannot bring the indexed fixtures under 3× C peak RSS.

An 18-pair setup experiment used SBCL's existing 8 MiB collection
interval during fixture insertion and deletion and restored the
32 MiB interval before FREEZE. Indexed int4, int8 and ASCII127
cut peak RSS after CHECKPOINT by 16.31, 17.54 and 19.37 MiB,
with setup CPU increases of 5.30%, 5.73% and 7.90%.
The three external holdouts lowered setup peak by 15.58–26.68 MiB.
Their peak after CHECKPOINT changed by −6.29 MiB for repeated
text, +1.59 MiB for distinct text and −10.49 MiB for random bytea.
All pairs matched first-pass WAL and emitted zero WAL on repeat
FREEZE. The default collection interval was not changed.
See `/var/tmp/pg-lisp-p14-setup-gc-interval-ab.Ms5Omw/`.

Reusing retired WAL vectors for privately owned home-page reads
was effective at supplying buffers, including about 4,100 reads
per indexed integer run. Setup allocation stayed within 0.03 MiB
of baseline for int4, int8 and ASCII127. Distinct external text
saved 80.80 MiB of setup allocation, increased setup CPU by
1.71% and lowered post-CHECKPOINT peak RSS by 3.32 MiB. The
other two external cases saved less than 2 MiB of setup
allocation. All 12 pairs matched first-pass WAL and had zero
repeat FREEZE WAL. The trial stays out of the default read path.
See `/var/tmp/pg-lisp-p14-recycled-home-read-ab.ZXwKFX/`.
The reversible source patch is archived in
`/var/tmp/pg-lisp-p14-recycled-home-read-prototype.Ada41O/prototype.patch`.

A read-only packed-leaf rebuild census measured 40.87 MiB allocated
over 2,563 int4 attempts, 55.03 MiB over 3,461 int8 attempts, and
62.09 MiB over 3,632 ASCII127 attempts. Rebuilds returned a new leaf
in 2,481, 3,461 and 3,632 attempts respectively. A retired WAL page
was available after only 84 int4, 137 int8 and zero ASCII127 rebuilds,
so drawing more temporary buffers from that pool would have limited
reach. The three external controls never called this builder.
See `/var/tmp/pg-lisp-p14-packed-leaf-setup-census.1SlHSe/`.

In 12 same-image trios, retaining one temporary posting buffer
per indexed literal INSERT cut setup allocation by 18.77 MiB for
int4, 25.86 MiB for int8 and 27.29 MiB for ASCII127. Median
setup CPU changed by −0.61%, −0.03% and +0.01%, respectively.
Peak RSS after CHECKPOINT changed by −4.19, +1.19 and −10.57 MiB.
The external controls did not use this path. Also recycling
the superseded leaf saved more allocated bytes but produced
slightly higher setup CPU and weaker peak RSS for all three
indexed workloads. All 24 comparisons matched first-pass WAL
and wrote zero WAL on repeat FREEZE. Keep the temporary buffer
and archive the leaf-recycling experiment in
`/var/tmp/pg-lisp-p14-packed-leaf-recycling-prototype.HcUDer/prototype.patch`.
See `/var/tmp/pg-lisp-p14-packed-leaf-statement-scratch-ab.ZWsnur/`.

The final lazy posting scratch cell passed 12 fresh paired C
runs. Indexed int4, int8 and ASCII127 used 5.90×, 5.02× and
3.58× C cluster CPU during fixture setup, and 3.39×, 3.94× and
3.21× during FREEZE plus CHECKPOINT. They peaked at about
111–113 MiB, or 3.85×, 3.89× and 3.11× C backend RSS. Fixture
setup contributed 95%, 86% and 99% of each Lisp RSS increase
respectively. All Lisp repeats emitted zero WAL. Both targets
still need work on the indexed fixtures.
See `/var/tmp/pg-lisp-p14-posting-cell-c-pair.e5gLBJ/`.

Two paired samples per indexed workload at the final posting
scratch commit compared the default setup collection interval
with 8 MiB and 4 MiB, restoring 32 MiB before FREEZE in both
trials. The 8 MiB arm peaked at 92.01, 94.52 and 101.04 MiB,
or 3.20×, 3.27× and 2.80× C for int4, int8 and ASCII127.
The 4 MiB arm reached 89.88, 90.55 and 100.82 MiB, or 3.13×,
3.13× and 2.79× C. Setup CPU rose by 1.61–5.60% at 8 MiB and
8.52–14.11% at 4 MiB. All Lisp arms matched first-pass WAL
and wrote zero WAL on repeat FREEZE. The default stays at
32 MiB. See `/var/tmp/pg-lisp-p14-posting-cell-setup-gc-floor.Z17RCe/`.

In the updated setup allocation profiles, B-tree insertion
accounted for 8,097 of 12,000 samples on int4, 7,992 on int8
and 4,610 on ASCII127. Packed leaf rebuilding accounted for
726, 914 and 1,276 of those samples. The indexed FREEZE CPU
profiles collected only 4–10 samples within the vacuum workspace,
so those profiles cannot reliably apportion costs between phases.
See `/var/tmp/pg-lisp-p14-posting-cell-residual-profile.CEzkMU/`.

Two instrumented FREEZE runs per layout located the remaining
indexed CPU differences. B-tree cleanup took 9.70 ms on int4
and 18.19 ms on int8, while total leaf-rebuild time for those
two fixtures was 5.03 and 5.46 ms. Total FREEZE GC CPU was
about 2.00 and 6.16 ms, respectively. Indexed ASCII127 spent
30.39 ms in the initial heap scan and 26.00 ms in indexed reap.
External text and random bytea spent 53.04 and 104.92 ms in
WAL home apply. These are inclusive timings and nested phases
overlap. All ten runs passed survivor and payload checks and
emitted zero WAL on repeat FREEZE.
See `/var/tmp/pg-lisp-p14-posting-cell-phase-census.oaaKBk/`.

The allocation and GC census located int8's additional CPU
outside the leaf scan. Int8 B-tree cleanup used 19.69 ms total,
including 7.00 ms of GC and 8.33 ms in the scan. Int4 used
9.84 ms total and 7.06 ms in the scan, with no B-tree GC.
Most of the remaining difference therefore occurred during
publication between the scan and return. Int8 posting leaf
copies accounted for 2.43 MiB of allocation. All eight
instrumented runs passed their survivor and repeat-WAL checks.
See `/var/tmp/pg-lisp-p14-btree-gc-phase-census.XlWcNU/`.

Recycling the replacement page for VACUUM posting leaves saved
1.79 MiB of allocation on int4, 1.88 MiB on int8 and 1.05 MiB
on ASCII127. FREEZE plus CHECKPOINT CPU moved by −2.28%,
−0.67% and +8.86%, respectively. All 12 pairs matched WAL
and emitted zero WAL on repeat FREEZE. The default allocator
remains in use. The trial is archived in
`/var/tmp/pg-lisp-p14-vacuum-posting-page-recycle-prototype.iptGwY/prototype.patch`.
See `/var/tmp/pg-lisp-p14-vacuum-posting-page-recycle-ab.45nvt1/`.

Reusing one private buffer for shortened VACUUM posting items
matched the ordinary page bytes in 144 direct checks, including
nonzero-offset displaced sources. The checks overwrote the workspace
after each rebuild and verified that the sources and rebuilt pages
retained their bytes. The live comparison passed 22 tmpfs pairs
with matching first-pass FREEZE and CHECKPOINT WAL volume and zero
repeat FREEZE WAL. For alternating int4, int8 and indexed ASCII127,
allocation fell 0.55, 0.59 and 0.71 MiB. Middle-delete allocation
stayed within 0.04 MiB, and indexed CPU changed by −0.81% to +1.36%.
Peak RSS changed by at most 0.21 MiB on the indexed cases. The
ordinary item builder remains in use. See the report and patch in
`/var/tmp/pg-lisp-p14-vacuum-posting-item-scratch-ab.unb4HO/`.

Reusing the existing WAL staging maps only during B-tree cleanup
passed five focused Rove tests with reuse enabled, including
publication between page locks and cooperative stop. All 36
same-image pairs matched first-pass FREEZE and CHECKPOINT WAL volume
and wrote zero WAL on repeat FREEZE. Indexed allocation fell
0.04–0.49 MiB across both delete layouts. Median indexed CPU changed
by −2.33% to +2.80%, with alternating int8 slower, and indexed peak
RSS changed by at most 0.80 MiB. The two external holdouts used
0.89–1.45% less CPU. The narrower reuse therefore also stayed out
of production. See the report and patch in
`/var/tmp/pg-lisp-p14-vacuum-index-batch-map-scratch-ab.NS3f2S/`.

A ten-run WAL phase census separately measured record decoding,
retained-record checks, image restoration, and scalar and run storage
writes. After subtracting those phases from spool seal plus apply,
the remaining inclusive CPU was about 0.54 ms for int4, 0.61 ms for
int8, 1.49 ms for indexed ASCII127, 10.42 ms for external text and
24.30 ms for random bytea. These are differences between instrumented
phase totals, including wrapper overhead and any uncategorized work.
The first four leave less than 5% of FREEZE plus CHECKPOINT CPU
for a dispatch-only change. A shared improvement would need to
reduce decoding, restoration, or storage work as well. All ten
runs passed their result checks and wrote zero WAL on repeat FREEZE.
See `/var/tmp/pg-lisp-p14-wal-exclusive-dispatch-census.EDuJKy/`.

A gap-size census on the current indexed workloads counted restores
done by WAL spool sealing separately from restores needed during
home-page apply. Alternating external text reconstructed 24,251
half-page gaps during seal. Alternating int4, int8 and indexed
ASCII127 reconstructed 438, 529 and 1,634, respectively. Middle
deletes mostly used the existing near-empty-page checksum path for
external data. All ten runs passed the survivor and index checks and
emitted zero repeat FREEZE WAL.
See `/var/tmp/pg-lisp-p14-wal-compact-gap-current-census.4G4hPe/`.

The half-page encoded checksum trial composed two zero-advance
tables. It matched 7,133 bit-state transitions, 6,114 complete page
checksums, and 128 full WAL encodings. Both paths rejected the 128
corresponding records with falsely certified gaps. A separate trial
reused decoder scratch across consecutive records. A direct probe
verified that three records reused the same scratch without
aliasing visitor bytes in either a resident or a file-backed spool.
Six focused Rove tests passed with both trial paths enabled.
Across 20 same-image trios, both variants matched first-pass
FREEZE and CHECKPOINT WAL volume and emitted zero repeat FREEZE WAL.
The half-page checksum changed alternating external-text CPU by
−0.05% and increased middle-delete int4 and int8 CPU by 4.79% and
9.01%. Decoder scratch changed allocation by at most 0.06 MiB
and its CPU changes also went in both directions. The original
checksum threshold and decoder allocation remain in production.
See the report and patch in
`/var/tmp/pg-lisp-p14-wal-half-gap-and-scratch-ab.MGyIgS/`.

A fused initial prune trial copied survivors directly from a
borrowed source into a compact proposal and froze them at their
final offsets. An instrumented run matched all bytes and all
returned accounting values for 24,058 eligible proposals against
the existing builder. Across 12 live pairs, first-pass WAL
matched and all repeats emitted zero WAL. Median FREEZE plus
CHECKPOINT CPU fell 7.34% for int4, 3.71% for int8, 5.24% for
indexed ASCII127, 2.00% for repeated text and 4.75% for random
bytea. Distinct external text rose 5.37%. The trial is opt-in
while a cheaper eligibility check and middle-delete controls are
measured. See `/var/tmp/pg-lisp-p14-fused-initial-compaction-ab.4R6kOK/`
and `/var/tmp/pg-lisp-p14-fused-initial-compaction-oracle.yhJ91k/`.

The cheaper eligibility check passed 24 additional pairs with
matching first-pass WAL and zero WAL on repeat FREEZE. CPU
changes for indexed int4, int8 and ASCII127 were +5.63%,
−3.45% and −2.47%. Distinct external text moved +0.50% on
alternating deletes and +4.60% on middle deletes. Repeated
text, random bytea and the unindexed ASCII127 control improved
5.42–6.66%. The production code keeps the established prune
path. See `/var/tmp/pg-lisp-p14-gated-initial-compaction-ab.ywbUXM/`.
The tested source patch is archived in
`/var/tmp/pg-lisp-p14-fused-initial-compaction-prototype.VGj7b1/prototype.patch`.

The maintenance event buffer census found no exact-size reuse
on alternating int4, int8 or distinct external text. Larger
buffers were available for individual allocation requests
totaling 1.32, 1.67 and 70.64 MiB respectively. The census
kept the pool unchanged, so these totals count opportunities
independently and can include the same buffer more than once.
See `/var/tmp/pg-lisp-p14-maintenance-event-pool-census.k1LUXE/`.

The bounded WAL event view preserves the record's logical length
and lets CRC and page restore use the backing octet vector.
Tests check matching encoded bytes, rejection of a truncated
view, full-record preflight and pool accounting. In 12 live
pairs, every first-pass WAL volume matched and repeat FREEZE
emitted zero WAL. Indexed int4, int8 and ASCII127 used about
1% less FREEZE plus CHECKPOINT CPU and allocated 1.34–1.63 MiB
less. Distinct text allocated 96.24 MiB less, used 6.89% less
CPU and reduced peak RSS by 1.66 MiB. Random bytea used 3.14%
less CPU. Repeated text used 4.60% more CPU despite allocating
6.99 MiB less.
See `/var/tmp/pg-lisp-p14-bounded-wal-event-reuse-ab.o7gbUi/`.

Two immediate-stop tests paused before applying a durable spool
record held in a shorter view of a recycled WAL buffer. The
unrestricted int4 case recovered 40,000 survivors and 40,000
entries in each of its three indexes. The slack-capped distinct
text case recovered 12,000 survivors, matched sampled external
payloads, and recovered 12,000 primary-index entries. After
maintenance finished, both cases emitted zero repeat FREEZE WAL.
See `/var/tmp/pg-lisp-p14-bounded-wal-event-crash.NdKx3W/`
and `/var/tmp/pg-lisp-p14-slack-capped-wal-event-crash.MfVJnj/`.

The 12-trio slack screen compared exact-size reuse, unrestricted
larger-buffer reuse and a 12.5% cap on unused backing bytes.
Both larger-buffer arms saved about 94–96 MiB of allocation
on distinct text. The cap reduced random-bytea reuse from 39
records to two and raised median FREEZE plus CHECKPOINT CPU
9.09%, versus +3.13% without the cap. Indexed and repeated-text
CPU changes were mixed. Every first-pass WAL volume matched
and every repeat FREEZE emitted zero WAL.
See `/var/tmp/pg-lisp-p14-wal-event-slack-ab.8P9RGT/`.

The unrestricted phase probe attributed distinct text's CPU
savings to WAL append (63.09 to 47.83 ms) and spool sealing
(27.35 to 13.99 ms). Repeated text moved from 47.21 to
50.14 ms in append, with relatively steady sealing and apply.
These are inclusive timings from two pairs per text case.
The trial also writes only the logical event span when spilling
a bounded view, using the underlying octet vector for its CRC.
See `/var/tmp/pg-lisp-p14-wal-event-reuse-phase-census.gdPl7K/`.

The final same-image comparison ran 22 pairs after the spill change.
Median FREEZE plus CHECKPOINT CPU changed by +1.08% for repeated text,
−7.83% for distinct text, −0.88% for random bytea, −4.74% for indexed
int4, +2.30% for indexed int8 and −0.86% for indexed ASCII127.
Distinct text allocated 96.25 MiB less and its peak RSS fell 4.81 MiB.
All first-pass WAL volumes matched and all repeat FREEZE passes wrote
zero WAL. Three focused Rove tests passed, including a forced spill that
preserved the event bytes after overwriting the caller's backing buffer.
Production keeps exact-size reuse because the CPU improvement did not
hold across the text and narrow integer comparisons. The report and
replayable patch are in
`/var/tmp/pg-lisp-p14-wal-event-spill-qualified-ab.bL6vty/`.

Allowing the statement's branch scratch to bypass ordinary clean
cache admission caused about 136,000 int4, 127,000 int8 and
90,000 ASCII127 scratch reads during setup. In two pairs per
indexed case, setup CPU rose 13.49%, 10.05% and 8.37%, and
allocation rose 14.07, 13.52 and 8.25 MiB. The production path
retains clean cache admission. The rejected experiment is
archived in
`/var/tmp/pg-lisp-p14-clean-branch-scratch-prototype.xXDAQb/prototype.patch`.
See `/var/tmp/pg-lisp-p14-clean-branch-scratch-ab.XDQ8s1/`.

A current CPU and allocation profile separated fixture population
from first FREEZE. TOAST insertion accounted for 6,357 of 12,000
population allocation samples on alternating external text and
4,502 of 12,000 on random bytea. The alternating text FREEZE had
11 write, six read and five wide CRC32C self samples out of 71.
The middle text FREEZE had five write and six read self samples
out of 49. All 14 profiled runs matched survivor and payload checks
and emitted zero WAL on repeat FREEZE. See
`/var/tmp/pg-lisp-p14-current-setup-freeze-profile.f5C2sm/`.

The plain B-tree entry buffer trial also checked 18 fresh VACUUM
pairs. Population allocation fell 2.5–2.6 MiB for external text,
3.8–5.2 MiB for external bytea and 7.2–11.5 MiB for indexed int4,
int8 and ASCII127. Setup peak RSS changed by −1.72 to +0.63 MiB.
Survivor and index checks passed, first-pass WAL matched, and
repeat FREEZE emitted zero WAL. The separate P13 client holdouts
showed mixed CPU results, so the trial stays experimental. See
`/var/tmp/pg-lisp-p14-leaf-entry-scratch-ab.X6iA1I/`.

Reducing the dirty resident limit from 512 to 128 pages during
fixture setup lowered setup peak RSS by 3.8–7.3 MiB on random bytea,
by 1.1–3.3 MiB on indexed ASCII127 and by 1.3–3.6 MiB on network.
Int4 and int8 stayed within 0.2 MiB. External text peaked
14.7–14.9 MiB higher. Both arms restored 512 pages before FREEZE.
All 24 pairs passed survivor and index checks, matched first-pass
WAL and wrote zero WAL on repeat FREEZE. The default stays at
512 pages. See `/var/tmp/pg-lisp-p14-setup-dirty-window-ab.Rk9mOg/`.

A ten-layout allocation census charged the whole WAL page-record
reader in location-collecting mode. That mode accounted for at
most 3.52 MiB and 4.84% of first-FREEZE allocation per layout.
The indexed int4, int8 and ASCII127 layouts used 0.18–0.64 MiB in
that mode. These numbers include validation and scratch allocation,
so they bound the savings from changing the location representation.
All ten runs passed survivor and index checks and wrote zero WAL
on repeat FREEZE. See
`/var/tmp/pg-lisp-p14-wal-locations-allocation.NMf20H/`.

A B-tree cleanup trial probed the block-keyed dead-TID store using
the decoded block and offset directly. The flat-store path retained
its packed key. Four focused leaf tests passed. Rebuilt leaf bytes
matched across int4, int8 and 16- and 127-byte keys for alternating,
middle and no-delete layouts. The alternating isolated leaf medians
were 1.9–3.3% slower. All 20 tmpfs trios passed survivor and index
checks, with matching Lisp first-pass WAL and zero WAL on repeat
FREEZE. Combined CPU rose 4.0% and 4.8% on alternating int4 and
int8, respectively. Allocation was effectively flat. The trial
stayed out of production. See
`/var/tmp/pg-lisp-p14-btree-direct-tid-probe-ab.ocFpiC/`.

A follow-up decoded the six-byte heap TID under one pin. The REPL
matched 240 reads across aligned and unaligned locations and
three vector representations. Isolated rebuilt pages matched.
All 24 live tmpfs pairs passed survivor and index checks, matched
first-pass WAL and wrote zero WAL on repeat FREEZE. Alternating
int4 used 7.4% more CPU, and the two alternating int8 samples
moved in opposite directions. Allocation was effectively flat.
The trial stayed experimental. See
`/var/tmp/pg-lisp-p14-pin-once-leaf-tid-ab.emMUAr/`.

A further trial indexed dead-TID offsets by heap block in a bounded
array for dense batches. The REPL matched 104,720 probes across
30 admitted and 30 sparse batches. Five existing membership and leaf
Rove checks passed. In isolation, array lookup used about 64% less
CPU for shuffled probes and 5% less for heap-ordered probes.
All 12 C/Lisp trios and 30 additional same-image Lisp pairs passed
survivor and index checks, matched first-pass Lisp FREEZE WAL, and
wrote zero WAL on repeat FREEZE. In the confirmation pairs, combined
FREEZE and CHECKPOINT CPU fell 5.8% for shuffled indexed ASCII127,
with 3.1 MiB lower peak RSS. The other five workload medians fell
0.2–2.7% CPU, with negligible allocation changes and mixed peaks.
Both shuffled integer workloads gained at most 1.1% CPU. The trial
stayed out of production because the larger gain did not generalize
across the holdouts. Logs, replay and the reversible patch are under
`/var/tmp/pg-lisp-p14-dense-tid-lookup-ab.CYlrTA/` and
`/var/tmp/pg-lisp-p14-dense-tid-lookup-confirm.XdT5zO/`.

The existing positional relation I/O option passed 24 tmpfs and 12 disk
trios with survivor and index checks, matching first-pass Lisp WAL and
zero WAL on repeat FREEZE. External-text CPU changed by less than 0.3%
on tmpfs and fell 3.2–3.5% in the single-sample disk layouts.
The alternating text layout still took 3.51× C CPU on tmpfs and 3.24×
on disk. Indexed int4 and int8 showed mixed results across layouts and
devices. Peak RSS still exceeded 3× C on several indexed layouts.
The scheduler, restart, relation options, crash recovery and spill LZ4
promotion checks passed with the option enabled. The default stays off.
See `/var/tmp/pg-lisp-p14-current-positional-io-ab.RRHJho/`,
`/var/tmp/pg-lisp-p14-current-positional-io-disk-ab.1gQ824/` and
`/var/tmp/pg-lisp-p14-current-positional-io-functional.K4cHf6/`.

An isolated C write probe compared contiguous 16-page assembly with
gathering prefix, zero-fill and suffix spans via pwritev. Exact readback
passed. Median disk CPU fell by 8–19% across the four gap sizes, with
single-digit millisecond savings per 256 MiB in most cases. See
`/var/tmp/pg-lisp-p14-compact-write-syscall-screen.Zt8kd6/`.

The live Lisp prototype completed 12 same-image tmpfs pairs with
positional I/O enabled in both arms. The trial gathered writes in
every layout, from 19 batches on middle-delete external text to
1,536 on alternating external text. All pairs passed survivor and
index checks, matched first-pass WAL volume and wrote zero WAL on
repeat FREEZE. Combined FREEZE and CHECKPOINT CPU fell 4.6% on
alternating external text, rose 11.3% on middle external text and
rose 0.6–4.7% on random bytea. Indexed holdouts moved in both
directions. Alternating external text allocated 3.38 MiB more.
The prototype stayed out of production. See
`/var/tmp/pg-lisp-p14-compact-gather-live-ab.ZllSZs/`.

The retired-buffer heap extension build passed all 14 paired VACUUM
layouts with survivor and index checks. Every Lisp repeat FREEZE wrote
zero WAL. This single-sample check measured 2.01–4.43× C cluster CPU
and 0.85–3.89× C peak RSS for FREEZE plus CHECKPOINT. Three layouts
met both 3× targets. See
`/var/tmp/pg-lisp-p14-recycled-heap-extension-qualification.j5cchZ/`.

The heap reap pass batches reads within consecutive affected blocks.
A relation I/O census at 24,000 rows counted 12,031 alternating-text
TOAST reap reads before and 1,531 after, each totaling 93.99 MiB.
Sparse alternating bytea TOAST reap still read 32 pages individually.
All 30 tmpfs trios passed survivor and index checks, with matching
first-pass Lisp WAL volume and zero WAL on all 60 Lisp repeat freezes.
Paired cluster CPU medians changed by −5.3% to +7.4% for FREEZE plus
CHECKPOINT. Alternating text used 3.84× C cluster CPU on tmpfs.
Two regular-filesystem trios per text layout measured paired CPU
reductions of 37.9% for alternating and 19.3% for middle deletes.
The alternating trial still used 3.98× C. The large random-bytea
regular-filesystem run timed out during VACUUM. Six smaller
regular-filesystem pairs passed, all with zero WAL on repeat FREEZE.
The Rove fixture checks two contiguous runs and an isolated block
against the physical read spans. All 2,211 Rove tests and the
scheduler, reloptions, standby and WAL crash checks passed. See
`/var/tmp/pg-lisp-p14-vacuum-relation-io-census.WjkpCj/`,
`/var/tmp/pg-lisp-p14-vacuum-bounded-reap-io-census.9WMFeC/`,
`/var/tmp/pg-lisp-p14-bounded-reap-reads-ab.Wr0kCm/`,
`/var/tmp/pg-lisp-p14-bounded-reap-reads-disk-ab.fZ9fLp/`,
`/var/tmp/pg-lisp-p14-bounded-reap-reads-disk-final.TWDVuq/` and
`/var/tmp/pg-lisp-p14-bounded-reap-reads-functional.Gsr5OV/`.

A follow-up shared the reap read buffer across batches of one relation.
The alternating text census counted three 64 KiB buffers before and
two after. The indexed int4 control used one in both variants. All 20
tmpfs trios passed survivor and index checks, with matching Lisp
first-pass WAL and zero WAL on repeat FREEZE. Median allocation changes
across the ten workload and layout groups stayed within 0.04 MiB.
Paired CPU changes varied, so the trial stayed out of production.
See `/var/tmp/pg-lisp-p14-reap-buffer-reuse-ab.rlwRkR/` and
`/var/tmp/pg-lisp-p14-reap-buffer-reuse-census.qulBrf/`.

The post-read-ahead phase census still counted 24,589 scalar relation
writes on alternating text. The timed wrappers measured 85 ms in
applying the WAL page spool, including 40 ms in its writes, and
50 ms in appending WAL page records. These measurements include
instrumentation and nested timings. The alternating random bytea,
indexed int4 and indexed ASCII127 controls also passed. See
`/var/tmp/pg-lisp-p14-reap-current-phase-cpu-census.YPU1A6/`.

The WAL run census found up to 22,746 avoidable write calls on
alternating external text in runs of four or more adjacent page images.
Nearly every page in those runs used the compact gap encoding. A
prototype that reconstructed gap images directly into the run buffer
had no consistent CPU benefit over the existing run writer. A second
prototype skipped every spool with a deferred TOAST owner and saved
only 346 write calls on that workload. The accepted path reuses one
lazy slab per heap scan, scopes default batching to its exact
maintenance spool, and retains per-page processing when any page in
the run might qualify for TOAST deferral. It shares the header
requirements with the scalar deferral path. See
`/var/tmp/pg-lisp-p14-wal-apply-run-census.qGmDSQ/`,
`/var/tmp/pg-lisp-p14-wal-apply-direct-gap-ab.GO1tCo/`, and
`/var/tmp/pg-lisp-p14-wal-apply-owner-guarded-ab.9Knh2h/`.

The saved image used 1,863 write calls for alternating text on tmpfs,
down from 24,879, with unchanged read calls and WAL volume. First
FREEZE allocated 1.48 MiB less, and combined FREEZE and CHECKPOINT
cluster CPU fell 2.8% in the paired median to 3.77× C. The smaller
regular-filesystem alternating-text case saved 17,255 write calls
and 1.05 MiB of allocation. Its single paired CPU result was 0.6%
lower and 3.57× C. All 20 tmpfs and 10 regular-filesystem trios
passed survivor and index checks. Read counts and Lisp first-pass
WAL matched in all cases. Every Lisp repeat FREEZE wrote zero WAL.
Write calls fell across both layouts of text, random bytea, indexed
int4, indexed int8 and indexed ASCII127 on both devices. Paired CPU
medians changed by −12.4% to +2.6% on tmpfs, and the single disk
samples changed by −8.0% to +11.9%.
The Rove fixture checks a mixed four-page run with both physically
written and deferred pages, then checks reuse of the slab across
two physical runs. All 2,212 Rove tests passed. Scheduler, deferred
TOAST crash recovery, standby promotion, WAL crash recovery and
reloptions reload passed. See
`/var/tmp/pg-lisp-p14-wal-apply-exact-ab.fg0HlI/`,
`/var/tmp/pg-lisp-p14-wal-apply-exact-disk-ab.BGeu44/`, and
`/var/tmp/pg-lisp-p14-wal-apply-defer-aware-functional.Sfuds8/`.

The batched write path still restored 73,668 compact gap images
during alternating-text FREEZE, once during preflight, once when
reading the staged record for apply, and once to build the write.
Admitting eligible compact records to the existing resident preflight
cache reduced this to 49,112 restorations. Apply used 69 cached span
lists, each guarded by the existing complete-record CRC and LSN
checks. Alternating random bytea restored 25,626 images instead of
26,439, indexed int4 restored 2,316 instead of 3,474, and indexed
ASCII127 restored 6,802 instead of 10,203. See
`/var/tmp/pg-lisp-p14-wal-batched-apply-phase-census.LtXoVK/` and
`/var/tmp/pg-lisp-p14-gap-resident-preflight-restore-census.3tlBoI/`.

All 20 tmpfs and 10 regular-filesystem comparison trios passed
survivor and index checks, with matching Lisp first-pass WAL and
zero WAL on repeat FREEZE. On alternating text, the tmpfs median
for FREEZE plus CHECKPOINT fell 7.5% to 3.47× C, and FREEZE
allocated 0.49 MiB less. The smaller regular-filesystem sample
used 4.2% less CPU and came in at 3.01× C. The other CPU results
varied. See `/var/tmp/pg-lisp-p14-gap-resident-preflight-current-ab.Kdwfds/`
and `/var/tmp/pg-lisp-p14-gap-resident-preflight-current-disk-ab.n5G50x/`.

The 20-pair tmpfs repeat used alternating deletes on all five
datatypes. It matched first-pass WAL and wrote zero WAL on repeat
FREEZE. Median allocation fell on every datatype, by 0.04–0.52 MiB.
Paired CPU changed by −6.2% on text, +1.3% on random bytea, +0.1%
on int4, +3.3% on int8, and −2.8% on indexed ASCII127. Peak RSS
rose 4.7 MiB on text and moved by −2.1 to +0.1 MiB across the
other four. See
`/var/tmp/pg-lisp-p14-gap-resident-preflight-holdouts-repeat.RuMStK/`.

The real maintenance append and drain used one validated gap proof
when a nine-page record stayed resident and none when the same
record spilled. Both modes wrote all nine expected pages. All 2,212
Rove tests passed, including rejection of a changed mixed record
before its first home write. The saved image passed the scheduler,
mandatory freeze, deferred TOAST and WAL crash recovery, standby
promotion, and paired reloptions reload checks. See
`/var/tmp/pg-lisp-p14-gap-resident-preflight-current-functional.ZPq64f/`.

The WAL clean-page admission candidate passed 42 paired RAM-disk cases
against C PostgreSQL with exact survivor and index checks. All 42 Lisp
repeat FREEZE runs wrote zero WAL. Combined FREEZE and CHECKPOINT
medians ranged from 1.92–4.01× C cluster CPU and 0.87–4.10× C peak RSS. Five
of fourteen workload and layout combinations met both 3× targets.
Alternating external text remained the CPU outlier at 4.01× C.
Alternating indexed int4 remained the peak RSS outlier at 4.10× C.
The benchmark preceded the final guard that keeps unsupported page
layouts out of the clean cache. The guarded image passed the scheduler,
mandatory freeze, paired reloptions and threshold reload, and spill/LZ4
standby restart and promotion checks. Logs are under
`/var/tmp/pg-lisp-p14-written-clean-admission-qualification.vj2yg8/`
and `/var/tmp/pg-lisp-p14-written-clean-admission-functional.yA0AbP/`.

The current-tree RAM-disk rerun passed strict compilation, the scheduler
and mandatory-freeze suite, paired relation options and threshold reload
against C PostgreSQL, and spill/LZ4 standby restart and promotion.
The saved image at `f4bdd32bede` passed the same functional checks
again after the indexed INSERT changes. See
`/var/tmp/pg-lisp-p14-current-scheduler.CNnaKb/`.
The same build passed 42 cold pairs against C with exact survivor and
index checks and zero WAL on all 42 Lisp repeat FREEZE runs. Combined
VACUUM FREEZE and CHECKPOINT medians ranged from 2.03–3.95× C CPU and
0.89–3.95× C peak RSS. Four of fourteen workload and layout combinations
met both 3× targets. Indexed alternating ASCII127 used 3.84× C CPU and
3.35× C peak RSS, and alternating external text used 3.95× C CPU and
1.14× C peak RSS. See
`/var/tmp/pg-lisp-p14-current-after-insert-c.9DbnxI/`.
Phase medians from the same runs place most of the indexed ASCII127
peak in DELETE. Peak RSS moved from 108.4 to 121.8 MiB for alternating
deletes and from 108.3 to 125.9 MiB for middle deletes, then held
through FREEZE and CHECKPOINT. Network rows showed the same pattern,
with setup peaks of 112.0 and 111.7 MiB and DELETE peaks of 126.9 and
122.0 MiB. For indexed int4 and int8, setup already reached 106.9–109.3
MiB. DELETE and FREEZE added at most about 6 MiB to those peaks.

DELETE CPU and allocation profiles covered seven workloads and two
delete layouts. The TOAST index existence guard's exact WAL extent
walk accounted for 4.2–12.2% of DELETE CPU samples for external text
and random bytea. TOAST DELETE now uses the existing two-block
lower-bound check. It retains sparse dirty-page and replacement
semantics, and the invalid-pointer diagnostic still precedes the
missing-index diagnostic. See
`/var/tmp/pg-lisp-p14-delete-phase-profile.tzxECZ/`.
Across 24 paired runs, median DELETE CPU fell 8.3–17.6% for external
text and 12.1–14.4% for random bytea. Peak RSS through DELETE fell
about 7 MiB in alternating text and middle bytea and changed less
than 0.3 MiB in the other external cases. Allocation stayed within
0.05 MiB. Network and indexed ASCII127 controls changed by −3.9% to
+3.9% in CPU. All pairs matched survivor checks and first FREEZE WAL
volume. Every repeat FREEZE wrote zero WAL. All 2,184 Rove tests
passed. See `/var/tmp/pg-lisp-p14-toast-delete-extent-ab.blf1A6/`.
The saved image passed the scheduler, mandatory freeze, C reloptions
and threshold reload, and spill/LZ4 standby restart and promotion.
Both external workloads also passed the fresh C FREEZE comparison.
See `/var/tmp/pg-lisp-p14-toast-extent-qualification.l6Cist/`.

A same-image DELETE trial reused two retired WAL page vectors and
small publication maps for each eligible statement. Across 28 pairs,
allocation fell 11.5–58.3 MiB for external values and 0.6–5.1 MiB
for the inline holdouts. Alternating int4 used 16% more CPU, and
alternating unindexed ASCII127 peaked 6.6 MiB higher. A three-arm
screen attributed 48.2 MiB of the middle external-text allocation
savings to page recycling and 10.1 MiB to publication-map reuse.
Map reuse changed median DELETE CPU by −3% to +1% in that screen.
Page recycling alone saved 2.8 MiB in both integer cases but raised
int8 CPU 5%. All 28 pairs and all 12 three-arm groups matched first
FREEZE WAL volume and wrote zero WAL on repeat FREEZE. A forced-spill
fixture passed savepoint rollback, an older snapshot, and immediate
restart. A concurrent update forced scalar requalification and kept
the nonmatching TOAST successor through immediate restart. See
`/var/tmp/pg-lisp-p14-delete-reuse-ab.wlJRaz/`,
`/var/tmp/pg-lisp-p14-delete-reuse-components.wouttc/`,
`/var/tmp/pg-lisp-p14-delete-reuse-live.TfsMAr/`, and
`/var/tmp/pg-lisp-p14-delete-reuse-recheck.QQrKuX/`.
The follow-up prototype reused small publication maps for all admitted
statements and initialized the page pool on the first batch with actual
external pointers. It passed the same forced-spill and concurrent recheck
fixtures, including a mixed table with 128 inline rows before the first
external row. See `/var/tmp/pg-lisp-p14-delete-reuse-lazy-live.QpsrhL/`
and `/var/tmp/pg-lisp-p14-delete-reuse-lazy-recheck.Kq4sLp/`.
All 42 broad A/B pairs matched first FREEZE WAL volume and wrote
zero WAL on repeat FREEZE. DELETE allocation fell 11.5–58.3 MiB in
the external workloads and 0.5–1.4 MiB across the inline holdouts.
All 2,184 Rove tests passed on the same source. The saved image
passed the scheduler, reloptions, spill recovery, promotion and paired
external FREEZE checks. It also passed the mixed forced-spill and
concurrent recheck fixtures without REPL overrides. See
`/var/tmp/pg-lisp-p14-delete-reuse-lazy-ab.7NV3NN/`,
`/var/tmp/pg-lisp-p14-delete-reuse-qualification.RPdnJs/`,
`/var/tmp/pg-lisp-p14-delete-reuse-saved-live.iZK4Eb/`, and
`/var/tmp/pg-lisp-p14-delete-reuse-saved-recheck.u5gpxq/`.
The initial REPL A/B had a 4 MiB starting RSS difference from compiling
one variant per server. A 21-pair repeat compiled both variants before
selecting one. Another 21 pairs ran separate saved images without
REPL overrides. Both retained the allocation gains. In the direct
saved-image run, DELETE allocated 11.5–58.3 MiB less for external
values and 0.6–1.4 MiB less for the three inline holdouts. Median CPU
changed by −2.3% to +3.7% across the seven workload and layout groups.
Peak RSS through DELETE changed by −4.1 to +4.1 MiB. All 42 pairs
matched first FREEZE WAL volume and wrote zero WAL on repeat FREEZE.
See `/var/tmp/pg-lisp-p14-delete-reuse-balanced-ab.UgUcRs/` and
`/var/tmp/pg-lisp-p14-delete-reuse-saved-ab.omXVIS/`.

Batched DELETE now prepares admitted integer predicates as scan
qualifications, including on TOAST-capable tables. The ordinary
comparison preparation still takes precedence, with the existing
integer expression evaluator supplying other admitted comparisons.
Rows that qualify still use normal TOAST handling, and scalar
rechecks evaluate the original WHERE against the current row.
A first prototype matched the normal evaluator on 10,336 cases and
matched C in nine live cases, including signed limits, NULLs and
zero-divisor fallback. It also passed the concurrent TOAST successor
fixture. Across 28 pairs, alternating DELETE median CPU fell 38% for
int4, 45% for int8, and 23% for both ASCII127 variants. Network CPU
fell 42–57%, allocation fell 14.6–14.7 MiB, and alternating integer
and ASCII127 allocation fell 9.7–9.8 MiB. External cases saved
4.4 MiB each with CPU changes between −3% and +1%. Peak RSS changed
in both directions. See
`/var/tmp/pg-lisp-p14-delete-compiled-qual-ab.UY2FD3/`,
`/var/tmp/pg-lisp-p14-delete-compiled-qual-coverage.9Ub8Rj/`, and
`/var/tmp/pg-lisp-p14-delete-compiled-qual-recheck.Rlt54N/`.
The final preparation shares the existing Boolean walker. In 14
paired runs it cut alternating DELETE CPU by 41% for int4, 45% for
int8, and 25% for indexed ASCII127. Network CPU fell 43–56%.
External CPU changed −2.1% to +0.9%, with 4.4 MiB less allocation
in both cases. Peak RSS through DELETE changed −3.4 to +3.9 MiB.
All pairs matched first FREEZE WAL and wrote zero WAL on repeat
FREEZE. All 2,184 Rove tests passed. The saved image repeated the
nine C comparisons and passed forced scalar recheck under row lock
with the surviving external value intact after immediate restart.
See `/var/tmp/pg-lisp-p14-delete-prepared-qual-ab.ZRhOxE/`,
`/var/tmp/pg-lisp-p14-delete-prepared-qual-saved-c.Q8qJAO/`, and
`/var/tmp/pg-lisp-p14-delete-prepared-qual-recheck.X5PBKc/`.
The subsequent 42 cold pairs against C passed all survivor and
index checks and wrote zero WAL on Lisp repeat FREEZE. Combined
FREEZE and CHECKPOINT medians ranged from 1.93–3.73× C CPU and
0.89–3.99× C peak RSS. Four of fourteen workload and layout groups
met both 3× targets. Measured separately, external-value DELETE
still used 22.6–27.9× C CPU for text and 8.8–9.7× for random bytea.
See `/var/tmp/pg-lisp-p14-current-after-compiled-delete-c.5crhZn/`.

A TOAST DELETE trial exploited the index writer lock to avoid
scanning every leaf and separator on repeated searches in one
chunk group. Short lexical keys are lower bounds for the prefix.
The ordered version fully visits a new page before certifying plain
key order and caching that result. Unordered or segmented pages
stay on the linear path, as does a binary probe that encounters a
hole. A 20,000-case page sweep matched bounded and linear results.
In a 16-pair REPL screen, external DELETE CPU fell 17–25% with
roughly flat allocation. CPU rose in two inline controls in the
REPL screen. See
`/var/tmp/pg-lisp-p14-toast-prefix-bound-ab.SeEtEj/` and
`/var/tmp/pg-lisp-p14-toast-prefix-ordered-ab.sIOthW/`.
The 24 pairs from separate saved images, with no REPL overrides,
reduced external DELETE CPU by 24–27% and peak RSS through DELETE
by 2.1–9.5 MiB. Allocation rose by at most 0.19 MiB. Inline
int4, int8, network, and indexed ASCII127 controls changed by
−3.0% to +1.6% CPU. All pairs matched first FREEZE WAL volume and
wrote zero WAL on repeat FREEZE. After this change, external DELETE
profiles point to page and WAL read/write calls as the largest
remaining CPU samples. See
`/var/tmp/pg-lisp-p14-toast-prefix-saved-ab.htIH01/` and
`/var/tmp/pg-lisp-p14-delete-post-prefix-profile.nxZcTe/`.

TOAST DELETE now holds one read-only chunk page while validating a
value. After validating the complete chunk sequence, it can reuse a
private copy of the last page for the first publication. Later page
runs read the current image so an older snapshot of a page cannot
overwrite an earlier change. The forced-spill fixture reused the
validated page in all 1,536 publications for 3,500-byte values. A
separate 70,000-byte fixture reused the first page in 134 of 1,389
publications and exercised the reread path. Both passed rollback,
older-snapshot visibility and immediate restart. The 16-pair REPL
trial reduced external DELETE CPU by 9–13% and allocation by
86.8–94.9 MiB. Peak RSS changed in both directions. See
`/var/tmp/pg-lisp-p14-toast-verified-heap-reuse-ab.oaWDJc/`,
`/var/tmp/pg-lisp-p14-toast-verified-heap-reuse-hits.SCUrhu/`, and
`/var/tmp/pg-lisp-p14-toast-verified-heap-reuse-jumbo.se3rto/`.
An injected rejection before publication returned the private page
to the recycle pool. Rolling back the failed DELETE preserved the
parent rows and their external values, and retry and restart passed.
See `/var/tmp/pg-lisp-p14-toast-verified-heap-reuse-fault.fkIO3G/`.
In 24 pairs from separate saved images, external DELETE CPU fell
1.6–9.6% and allocation fell 86.8–94.9 MiB. Peak RSS through DELETE
changed by −5.2 to +3.3 MiB. Inline int4, int8, network and indexed
ASCII127 CPU changed by +0.7% to +1.7% with flat allocation.
All pairs matched first FREEZE WAL and wrote zero WAL on repeat
FREEZE. All 2,184 Rove tests passed before the final cleanup polish,
and the focused Rove checks and injected failure test passed after it.
Scheduler, mandatory freeze, reloptions reload, spill restart and
promotion, and paired external FREEZE also passed. See
`/var/tmp/pg-lisp-p14-toast-verified-heap-reuse-saved-ab.5EeHYF/` and
`/var/tmp/pg-lisp-p14-toast-verified-heap-reuse-qualification.014Bh4/`.
Another 42 cold pairs against C passed the survivor and index checks
and wrote zero WAL on Lisp repeat FREEZE. Combined FREEZE and
CHECKPOINT medians used 1.94–3.99× C CPU and 0.88–3.93× C peak RSS.
Four of fourteen groups met both 3× targets. Measured separately,
external DELETE used 14.7–18.9× C CPU for text and 6.1–6.9× for
random bytea. See
`/var/tmp/pg-lisp-p14-current-after-toast-heap-reuse-c.SPtynP/`.

A follow-up uses the existing locked prefix workspace to retain
the index root and level after the first successful metadata read.
In a live DELETE of 1,536 external values, metadata reads fell
from 1,536 to 59 and index extent checks fell from 3,072 to 118.
Both runs recorded 2,943 certified page hits. The forced-spill
test passed rollback, an older snapshot, immediate restart and
FREEZE. All 2,184 Rove tests passed, and a fresh workspace kept
the existing missing-index and invalid-pointer diagnostics.
See `/var/tmp/pg-lisp-p14-toast-prefix-meta-baseline-counts.eFkwgX/`
and `/var/tmp/pg-lisp-p14-toast-prefix-meta-counts.EwUMaE/`.
The 24 saved-image pairs confirmed about 2.2–2.3 MiB less
external DELETE allocation. External CPU changed by −9.7% to
+4.5% and peak RSS by −6.2 to +2.5 MiB. The cache stayed out of
production because the CPU and RSS gains did not hold across
layouts. See `/var/tmp/pg-lisp-p14-toast-prefix-meta-saved-ab.OUGj1k/`.

A current INSERT profile attributed 67% of sampled allocation to
B-tree insertion for both multi-index integer cases, 42% for
indexed ASCII127 and 23% for network rows. Reusing an owned buffer
for home-page reads passed direct success, EOF and validation-error
checks, but changed INSERT allocation by under 0.4 MiB across the
16-pair workload screen. It stayed experimental. Caching one
validated leaf per index inside an uninterrupted literal-batch
writer scope gave small mixed CPU changes in ten pairs. A second
ten-pair trial retained every verified leaf touched by the batch.
It saved about 6% and 4% INSERT CPU for int4 and int8 but added
about 4.6 MiB of allocation to each, with mixed peak RSS. The trials
matched all first FREEZE WAL counts and wrote zero WAL on repeat
FREEZE. An independent 18,000-case page check matched the original
insert bytes. A forced-spill fixture reused 32,957 of 37,891 leaf
shape checks, with all three indexes exact after immediate restart.
The validation caches stayed out of production. See
`/var/tmp/pg-lisp-p14-current-insert-phase-profile.x6Vu5W/`,
`/var/tmp/pg-lisp-p14-home-owned-read-reuse-ab.mu13Ck/`,
`/var/tmp/pg-lisp-p14-index-leaf-validation-cache-ab.UiOirp/`,
`/var/tmp/pg-lisp-p14-index-leaf-validation-set-ab.ivN0Lh/`, and
`/var/tmp/pg-lisp-p14-index-leaf-validation-set-live.2aTKml/`.

Literal VALUES batches now use the same physical inline tuple
check as generated INSERT on relations with TOAST. Fixed-width
and INET arrays have a conservative bound before speculative
encoding. Rejected indexed chunks replay in source order. The
12-pair prototype screen cut indexed network INSERT CPU by 32%
and allocation by about 210 MiB with flat peak RSS. Integer,
ASCII127, external text and random bytea controls were within
roughly 1% in CPU. See
`/var/tmp/pg-lisp-p14-literal-inline-toast-insert-ab.rjnS4n/`.
The committed build passed 42 cold pairs against C with exact
survivor and index checks and zero WAL on all Lisp repeat FREEZE
runs. Indexed network INSERT used 4.96× C CPU in both layouts,
down from 7.24× alternating and 7.02× middle in the preceding run.
Combined FREEZE and CHECKPOINT used 1.95–3.95× C CPU and
0.89–3.90× C peak RSS. Five of fourteen workload and layout
groups met both 3× targets. See
`/var/tmp/pg-lisp-p14-current-after-literal-inline-c.dN58WJ/`.

TOAST DELETE validates the stored length of an uncompressed
inline chunk without copying its payload. Compressed chunks still
undergo full PGLZ validation and external descriptors still fail
chunk validation. The selected unit and physical tests cover short
and four-byte headers, length mismatches and invalid PGLZ streams.
A forced-spill test passed savepoint rollback, old-snapshot reads,
immediate restart and FREEZE. The saved image passed the scheduler,
mandatory freeze, paired reloptions and threshold reload, spill/LZ4
restart and promotion, and the paired external workloads against C.
See `/var/tmp/pg-lisp-p14-toast-delete-inline-length-live.EvulgR/`
and `/var/tmp/pg-lisp-p14-toast-delete-inline-length-qualification.MyUv2u/`.
The 20 final cold external pairs saved approximately 41 MiB of
allocation for text and 82 MiB for random bytea per DELETE run.
CPU fell by up to 3%. Median paired peak RSS fell 1.5–4.9 MiB in
three workload and layout combinations and rose 1.4 MiB for middle
random bytea. First FREEZE WAL volume matched and both arms wrote
zero WAL on repeat FREEZE. Twelve inline holdout pairs kept CPU
within 4% and peak RSS within 0.3 MiB. See
`/var/tmp/pg-lisp-p14-toast-delete-inline-length-final-ab.ewCaFx/`.

Sharing a branch-read buffer with indexed literal INSERT regressed
INSERT CPU by 6–14% across the indexed int4, int8, network and
ASCII127 holdouts in ten paired runs. One buffer per index cut
physical branch spill reads from 9,824 to 23 in a forced-spill
6,000-row test, with both indexes exact after immediate restart.
That trial still used 7–15% more CPU in the default-cache holdouts.
Both versions stayed experimental. Their buffers also bypassed
clean-cache admission on a clean miss. See
`/var/tmp/pg-lisp-p14-index-literal-branch-scratch-ab.tQmyuX/`,
`/var/tmp/pg-lisp-p14-index-literal-per-index-scratch-ab.IF1MPo/`,
`/var/tmp/pg-lisp-p14-index-literal-branch-read-count.2NlaNh/`, and
`/var/tmp/pg-lisp-p14-index-literal-branch-read-count.MKEysG/`.

The shipped literal INSERT path keeps one lazy spill buffer per index.
Clean misses still use ordinary cache admission, even after a spill
buffer has been allocated. A spill buffer is reused only while its
validated page still matches the current WAL reference and page key.
In 30 cold pairs, the four indexed forced-spill workloads used 11–15%
less INSERT CPU, allocated 36–273 MiB less and peaked 1.8–10.4 MiB
lower. Default-cache allocation changed by less than 0.1 MiB. First
FREEZE WAL matched in every pair and repeat FREEZE wrote zero WAL.
A live 6,000-row run used 23 physical branch spill reads and verified
both indexes before and after immediate restart. See
`/var/tmp/pg-lisp-p14-index-literal-spill-saved-ab.KawHj1/` and
`/var/tmp/pg-lisp-p14-index-literal-spill-production-live.nXkEDC/`.
The same build passed 42 cold pairs against C with exact survivors
and indexes and zero WAL on repeat FREEZE. Combined FREEZE and
CHECKPOINT used 1.97–3.85× C CPU and 0.91–3.95× C peak RSS.
Five of fourteen workload and layout combinations met both 3×
targets. See
`/var/tmp/pg-lisp-p14-current-after-index-spill-c.0hlYwM/`.

Indexed batches now reuse a rightmost-leaf route for strictly
increasing keys while holding the same index writer lock. Only
encoded last-child descents followed by a plain insert certify a
route. A rejected plain insert resumes regular descent, and splits
invalidate the hint. A two-index test with root growth, equal and
descending keys matched page bytes and mutation generations while
using fewer metadata reads. The saved 6,000-row fixture reduced
spilled branch visits from 10,502 to 3,894 and verified both indexes
after immediate restart. See
`/var/tmp/pg-lisp-p14-index-rightmost-production-live.wazuEX/`.

Across 30 saved-image pairs, INSERT CPU fell 9–18% for int4, int8
and network workloads under the default and forced-spill budgets.
The indexed and unindexed ASCII127 controls changed by about 1%
in CPU. Allocation fell 6.8–57.8 MiB in the three improved cases.
Peak RSS through INSERT rose by up to 4.1 MiB. All survivor,
index and repeat FREEZE checks passed. The P13 generated setup
used 17–27% less CPU on the five indexed workloads and
about 9.3 MiB less allocation. Peak RSS through client execution
rose by up to 11.4 MiB on the ordered ASCII127 workload at 4 MiB
work_mem. See `/var/tmp/pg-lisp-p14-index-rightmost-saved-ab.FiDymf/`
and `/var/tmp/pg-lisp-p13-indexed-rightmost-cold.eSMoZV/`.
The analyzed P13 rerun passed 36 fresh pairs against C. Client
CPU ranged from 1.70–3.10× C and peak RSS from 2.07–3.97× C.
Three of twelve workload and budget groups met both 3× targets.
The integer cursor groups reached roughly 101 MiB during setup
and 105–106 MiB through client execution. Ordered ASCII127 at
4 MiB work_mem added about 9.9 MiB after setup, for a 122.3 MiB
peak. See `/var/tmp/pg-lisp-p13-indexed-rightmost-analyzed.uveme8/`.
Allocation profiles for the 4 MiB ordered ASCII127 and bytea
cases attributed about 22% and 44% of sampled client allocation
to compact spill decoding. At that budget, the ASCII127 peak
grew during client execution, after ANALYZE. See
`/var/tmp/pg-lisp-p13-rightmost-client-profile.LOvWxg/`.

Ordered non-DISTINCT STRING_AGG now reuses owned text and bytea
payloads from consumed compact spill items. The transition copies
each value and delimiter before the reader advances. Ordinary
replay retains its own payloads, and malformed UTF-8 still raises
an error. A saved-image test with changing and NULL delimiters
matched C exactly for ASCII127, UTF-8, bytea, and DISTINCT at
64 KiB and 4 MiB. All 2,189 Rove checks passed.

Across 36 cold pairs, ordered ASCII127 allocated about 8.4 MiB
less and used 1–8% less client CPU. Peak RSS fell 4.3 MiB at
64 KiB and rose 1.8 MiB at 4 MiB. Ordered UTF-8 and bytea each
allocated 3.1 MiB less at 64 KiB, with about 1.1 MiB lower peak
RSS. The cursor controls kept allocation flat and peaked about
0.9–1.1 MiB lower. See
`/var/tmp/pg-lisp-p13-ordered-spill-payload-final-ab.1jeBQQ/`
and `/var/tmp/pg-lisp-p13-ordered-spill-payload-live.o2TGUi/`.
The local client matrix also passed. With psql 20, both engines
passed all 189 scenarios. With psql 16, both passed 182 scenarios
and produced the same seven expected diagnostics. See
`/var/tmp/pg-lisp-p13-ordered-spill-payload-client-parity.s1Sf43/`.

Indexed INSERT can prove an applicable unique range empty by
checking the right edge of the index while holding the writer
lock. Every later separator must be strictly below the inclusive
lower bound, and the final leaf must contain no qualifying
physical TID. Inconclusive pages use the existing bounded
cursor and preserve scalar conflict checks. The new fixture
covers empty and multilevel indexes and inclusive composite
prefixes. Interior int4 and int8 inserts matched C, including
duplicate rejection and rollback. See
`/var/tmp/pg-lisp-p13-unique-append-edge-interior.6zAqqL/`.

The 36 P13 cold trios saved about 11.6 MiB of indexed setup
allocation per workload and budget. Setup CPU changed by
−8% to +3%. Four of twelve groups met both 3× client targets.
The 30 P14 cold pairs saved 24–30 MiB in default-cache indexed
int4, int8 and network INSERT, with CPU within 1%. Peak RSS
changed by −1.3 to +4.1 MiB across those three cases. Both arms
matched survivor and index checks and wrote zero WAL on repeat
FREEZE. See `/var/tmp/pg-lisp-p13-unique-append-edge-cold.jdHxmF/`
and `/var/tmp/pg-lisp-p14-unique-append-edge-cold.wEuvoC/`.
The final P13 rerun with the conservative page guards passed
36 pairs against C. Client CPU used 1.69–2.76× C, and peak RSS
used 1.95–3.84× C. Four of twelve workload and budget groups
met the peak RSS target. See
`/var/tmp/pg-lisp-p13-unique-append-edge-final-c.Xs3SFq/`.

The setup profiles attributed 13% of sampled int4 and int8
allocation to index storage-key encoding. Single-column
uncompressed keys now return the existing encoded vector.
For text, varchar and bytea whose encoded lengths bound the
heap payload below the index compression target, key formation
skips the heap layout calculation. Inherited compression and
values above the target still follow the existing checks. See
`/var/tmp/pg-lisp-p13-unique-append-edge-setup-profile.eDTbuO/`.

The 36 P13 cold trios saved about 6.9 MiB of indexed setup
allocation per workload and budget. Setup CPU changed by
−10% to +5%. The largest client peak increase was 8.0 MiB in
ordered ASCII127 at 64 KiB, where peak RSS still met the 3×
target. The 30 P14 cold pairs saved 11–16 MiB in default-cache
indexed int4, int8 and network INSERT, and 41.5 MiB for indexed
ASCII127. The latter used 9% less CPU and peaked 3.1 MiB lower.
All repeat FREEZE runs wrote zero WAL. Live checks matched C
for short, multibyte, compressed, escaped and NULL keys before
and after an immediate restart. See
`/var/tmp/pg-lisp-p13-index-key-encoding-cold.JEEB5B/`,
`/var/tmp/pg-lisp-p14-index-key-encoding-cold.T3e4Vj/`, and
`/var/tmp/pg-lisp-p13-index-key-encoding-live.aaH4P3/`.

The build with the index encoding change passed 42 fresh P14 pairs
against C with exact survivors and index contents and zero WAL on
repeat FREEZE. Combined FREEZE and CHECKPOINT used 1.94–3.93× C CPU
and 0.92–4.05× C peak RSS. Five of fourteen groups met both 3× targets.
Alternating external text had the highest CPU ratio. Indexed int4
and int8 in the alternating layout met the CPU target and peaked at
4.05× and 3.93× C RSS respectively. See
`/var/tmp/pg-lisp-p14-current-after-index-key-encoding-c.9XTUq7/`.

The repeat qualification at `3cb26ef6e70` passed 42 fresh C/Lisp
pairs, including survivor, freeze-horizon and visibility checks.
The indexed ASCII127 fixture used a payload-only index and also
verified the physical Lisp leaf-entry count after vacuum. All 42
Lisp repeat FREEZE runs wrote zero WAL. Combined FREEZE and
CHECKPOINT cluster CPU was 1.73–4.15× C and peak RSS was
0.91–4.10× C. Four of fourteen workload and layout combinations
met both 3× targets. Alternating external text was the highest
CPU case. Its DELETE phase used 21.55× C CPU for alternating IDs
and 15.08× for a middle range. See
`/var/tmp/pg-lisp-p14-current-projectset-qualification.GxUbUW/`.

In the alternating FREEZE profiles, copying B-tree leaves with
posting lists accounted for 14–16% of sampled allocation for indexed
int4 and int8 and 12% for indexed ASCII127. A private scratch vector
for partial posting items preserved exact page bytes. Twelve balanced
workload pairs matched results and first-run WAL, and all repeats
wrote zero WAL. The scratch vector saved 0.56–0.74 MiB of allocation
in the three posting workloads. Median FREEZE CPU rose 5% for both
integer widths and fell 4% for indexed ASCII127. The scratch vector
stayed experimental. WAL application accounted for 23 of 66 sampled
FREEZE CPU stacks on alternating external text. See
`/var/tmp/pg-lisp-p14-current-vacuum-checkpoint-profile.9EWqd2/`
and `/var/tmp/pg-lisp-p14-vacuum-posting-item-buffer-ab.4KDBit/`.

A primary WAL application trial cleared only the portion of a compact
heap image gap outside the preceding zero gap in its private restore
buffer. Full and compressed images reset the remembered bounds.
The prototype matched 10,000 randomized restores byte for byte.
Twelve alternating workload pairs matched results and first-run WAL
and wrote zero WAL on repeat FREEZE. External text FREEZE used 4%
less median CPU with a 1.1 MiB higher peak. Median CPU rose 2% in
indexed ASCII127 and external random bytea, with effectively flat
allocation across the matrix. The trial stayed experimental.
See `/var/tmp/pg-lisp-p14-vacuum-gap-overlap-ab.x6l5MQ/`.

The existing opt-in contiguous WAL apply writer was retested on
the current image with 80,000 inline or 24,000 external rows and
alternating deletes. All twelve pairs matched survivor and index
checks and first-run WAL, and all repeat FREEZE runs wrote zero WAL.
External text used 7% less median FREEZE CPU and reduced cluster
write syscalls from 24,879 to 1,861. Indexed ASCII127 used 13% more
CPU despite reducing write syscalls from 3,456 to 272. Random bytea
used 6% more CPU, and both external cases allocated about 7 MiB more.
Both integer widths used 3% less CPU with 0.9–2.5 MiB higher peaks.
The writer remains opt-in. See
`/var/tmp/pg-lisp-p14-vacuum-contiguous-writes-ab.uQa6ex/`.

A follow-up restored compact images directly into the contiguous
write buffer, skipping the intermediate page copy. A randomized
comparison matched 10,000 restores across buffer slots and checked
that a rejected destination left the buffer intact. Twelve pairs
with batching enabled matched results, write syscall counts and
first-run WAL, and all repeat FREEZE runs wrote zero WAL. Median
FREEZE CPU fell 6% for int4 and 4% for random bytea, rose 1% for
external text and 2% for network, and allocation stayed flat.
The direct restore stayed experimental. See
`/var/tmp/pg-lisp-p14-vacuum-direct-slab-ab.jymRjk/`.

The rightmost build passed 42 cold P14 pairs against C with exact
survivors and indexes and zero WAL on repeat FREEZE. Combined FREEZE
and CHECKPOINT used 1.83–4.13× C CPU and 0.90–4.10× C peak RSS.
Four of fourteen groups met both 3× targets. Indexed network INSERT
used 3.93–4.02× C CPU, down from 4.85–5.01× in the preceding rerun.
See `/var/tmp/pg-lisp-p14-current-after-rightmost-c.gzhfbU/`.

A REPL trial reused a private vector for plain B-tree leaf items in
indexed INSERT batches. Variable-width items preserved exact page
bytes, and ten workload pairs passed the data and WAL checks.
Indexed cases allocated 7.2–13.2 MiB less, but median INSERT CPU
varied from 3% lower to 2% higher and peak RSS rose about 2 MiB in
the int8 and indexed ASCII127 holdouts. The buffer stayed
experimental. See `/var/tmp/pg-lisp-p14-index-plain-entry-item-ab.83NmNN/`.

The saved image recorded 2,943 certified page hits in a mixed
inline and external DELETE before savepoint rollback. The fixture
confirmed WAL spill, visibility to an older snapshot, index and
payload contents after immediate restart, and FREEZE. Scheduler,
standby restart and promotion, reloptions reload, and the paired
external C checks also passed. All 2,184 Rove tests passed before
the final walker polish, and the expanded focused test passed
after it. See `/var/tmp/pg-lisp-p14-toast-prefix-cache-live.bPVmLr/`
and `/var/tmp/pg-lisp-p14-toast-prefix-production-qualification.0lQnCb/`.

A same-image VACUUM trial used pinned x86-64 reads for validated
singleton leaf items. Rebuilt leaf bytes or SQLSTATE matched in 3,248
plain, posting, adjustable-vector and malformed-page comparisons.
Another 130 key widths matched with maximum-width encoded TIDs.
Isolated leaf-scan CPU fell by about 55% for 4-, 8-, 16- and 127-byte
keys. All 28 end-to-end pairs passed, with zero repeat FREEZE WAL.
Combined VACUUM FREEZE and CHECKPOINT CPU changed by −6% and +3%
for the two int4 layouts, −2% and −1% for int8, and +17% and +2%
for indexed ASCII127. Peak RSS for indexed ASCII127 rose by about
10 and 15 MiB. The native scan stayed out of production. A separate
REPL-only survivor-copy trial produced equal leaf bytes and lowered
isolated copy CPU by roughly 12–15% in the narrow cases. See
`/var/tmp/pg-lisp-p14-vacuum-pinned-leaf-ab.uBC8Bm/`.

After index WAL batching, twelve single-pair ordinary VACUUM profiles
passed survivor checks on tmpfs. The indexed and ASCII127 cases used
240,000 rows and captured 13–87 Lisp CPU samples per run. External text
and random bytea used 80,000 rows and captured 111–259 samples per run.
Indexed int4 and int8 used 6.16–11.82× C backend CPU, and network used
9.54–23.57×. The alternating-delete network and external text runs
generated 44.78× and 53.08× C WAL respectively. Random bytea used
2.13–2.45× C backend CPU and generated 2–6% as much WAL. Reads, writes
and WAL checksumming ranked among the largest sampled costs for external
text and network. These runs used the profiler on Lisp only and did
not include CHECKPOINT. See
`/var/tmp/pg-lisp-p14-post-watermark-sprof.SXsajC/`.

A follow-up instrumented all twelve workload and deletion-layout
combinations at 80,000 rows. Every batch with page images already
allowed the certified zero-gap encoding. Of 299,611 appended page
images, 299,064 qualified, for a cumulative 1,994 MiB reduction
in page-image payload across the twelve runs. Batches that disabled
the encoding carried no full page images. All survivor checks passed.
Relaxing the gap eligibility gates would leave the measured WAL
volume unchanged. See `/var/tmp/pg-lisp-p14-certified-gap-census.dhgf3S/`.

An unprofiled 80,000-row tmpfs comparison passed all 36 paired
ordinary VACUUM and subsequent CHECKPOINT result checks. With alternating
deletes, combined cluster CPU was 3.41–4.39× C for int4, int8, network,
ASCII127 and external text, and 1.44× for random bytea. With contiguous
deletes it was 3.21× for int4 and 1.81–2.87× for the other five cases.
Across both phases, peak RSS was 3.90–3.98× for the integer indexes,
3.21–3.61× for ASCII127, 2.72–2.75× for network, and 0.92–0.96×
for the external workloads. RSS compares the Lisp server process with
the C VACUUM backend. The CPU measurement also includes the C checkpointer.
See `/var/tmp/pg-lisp-p14-vacuum-checkpoint-pair.PxcH9M/`.

A REPL trial wrote existing LZ4 WAL records and reused the encoder's
stamped raw images for local apply. It validated the packed record before
append and kept the raw spool under its existing owner. The 48 measured
8,000-row runs passed survivor and freeze checks, with zero WAL on all
repeats. Packed-WAL volume matched the existing LZ4 path and was 66–95%
lower than default for network, ASCII127 and external text, and 8–12%
lower for random bytea. Raw apply lowered network CPU relative to
ordinary LZ4, but still used 18–94% more CPU than the default across the
eight workload/layout combinations. Peak RSS rose up to 14.1 MiB and
the external workloads allocated 87–219 MiB more than default. The
trial stayed out of production. See
`/var/tmp/pg-lisp-p14-packed-wal-raw-apply-validated.pdgpsh/`.

The indexed heap TID limit trial compared 32,768, 65,536, and 131,072
in a shared image. At 240,000 rows, the median paired result per
deletion layout at 131,072 reduced first-FREEZE CPU by 22.3–40.9% in
int4 and int8 and by 44.9–47.9% for network keys. Peak RSS changed
by −4.47 to +3.79 MiB for the integers and rose 5.33–8.79 MiB for
network keys. Network allocation fell 21.88–65.76 MiB. A separate
300,000-row indexed int8 check deleted alternating rows and verified
five passes over each of the three indexes at 32,768 and two at 131,072.
The surviving heap rows matched after both runs. These
are REPL comparisons. See `/var/tmp/pg-lisp-p14-index-cutoff-scale.9EoP3R/`
and `/var/tmp/pg-lisp-p14-index-cutoff-boundaries.KBGLf6/`.
The 131,072 build passed strict compilation, the scheduler suite with
the second-batch crash probe, paired relation options and threshold
reload, and spill/LZ4 standby restart and promotion. All 2,174 Rove
checks passed, including the resized indexed and unindexed batch test. See
`/var/tmp/pg-lisp-p14-cutoff-production-qualification.uXmIyE/`.

The two cold-built Lisp versions and C completed 108 result-checked
ordinary VACUUM and CHECKPOINT runs. In paired medians across the six
indexed workload and deletion-layout combinations at 240,000 rows,
the higher cutoff used 17.0–47.0% less VACUUM CPU and generated 6.9–51.3% less WAL,
with peak RSS changes of −0.88 to +3.93 MiB. Including CHECKPOINT,
cluster CPU remained 2.81–5.49× C and Lisp server peak RSS was
1.42–3.45× the C VACUUM backend peak. The smaller ASCII127 and
external-data controls generated identical WAL, with VACUUM CPU
changing by −0.1% to +6.5% and peak RSS by −0.53 to +4.70 MiB.
See `/var/tmp/pg-lisp-p14-cutoff-production-paired.eMHeqw/`.

The current image passed 24 profiled ordinary VACUUM and CHECKPOINT
runs. Primary WAL apply accounted for 96 of 448 inclusive CPU samples
on alternating external text and 17 of 82 on alternating network keys.
Posting rebuilds accounted for 13 of 84 alternating int4 and int8
samples. See `/var/tmp/pg-lisp-p14-current-ordinary-profile.wb5an1/`.

Reusing one temporary posting buffer matched 100 rebuilt leaf pages.
Across 36 live VACUUM pairs, first-pass WAL matched and all survivor
checks passed. Alternating int4 and int8 vacuum allocated 1.70 and
1.74 MiB less, with CPU changes of −4.14% and +1.50%. The int8 peak
rose 5.46 MiB. The scratch-only trial was dropped. See
`/var/tmp/pg-lisp-p14-posting-scratch-ab.s9VfUk/`.

Specializing the posting scanner for simple byte vectors and its
existing unsigned-16 scratch roughly halved isolated rebuild CPU
for 4-, 8-, 16-, and 127-byte keys. In 30 same-image VACUUM pairs,
alternating-delete CPU fell 3.6–6.4% on int4, int8, indexed inet,
and indexed ASCII127. Middle-delete results were mixed. WAL volume
matched and the indexed holdouts retained the expected entries.
The source change guards the simple-vector specialization and
shares the packer with the general path. It matched 600 rebuilds
across six vector representations and passed eight live FREEZE
checks with zero repeat WAL. See
`/var/tmp/pg-lisp-p14-posting-types-ab.VGKLtx/` and
`/var/tmp/pg-lisp-p14-guarded-posting-qualification.AANZ2L/`.

The cold production image passed 90 VACUUM and CHECKPOINT runs
against the prior Lisp image and C. Alternating-delete combined CPU
fell 6.8% for int4, 7.6% for int8, 3.3% for indexed inet, and 0.9%
for indexed ASCII127 versus the prior Lisp image. Combined CPU was
3.28–3.84× C on those four alternating cases and 2.05–2.40× on
their middle-delete counterparts. Peak RSS ranged from 2.59× to
3.55× C across all cases, with the highest ratios on the unindexed
ASCII control. First-pass WAL matched across Lisp images.
See `/var/tmp/pg-lisp-p14-guarded-posting-cold.1S2QAJ/`.

Separating setup from VACUUM showed that INSERT and DELETE had
already raised the process peak to 117.9–126.7 MiB in the two
240,000-row indexed integer cases. DELETE alone allocated about
1.80 GiB in each case, compared with about 28 MiB in VACUUM.
At 40,000 rows, copies in WAL buffer reads accounted for about
57% of DELETE allocation samples, and hash-table growth for
another 37%. The 80,000-row unindexed ASCII127 workload reached
117.8 MiB after DELETE and 118.3 MiB after VACUUM. See
`/var/tmp/pg-lisp-p14-setup-peak.SyQecs/` and
`/var/tmp/pg-lisp-p14-setup-alloc-graph.dsmoRG/`.

The ordinary DELETE trial reused the same-page publication path
for safe single-table predicates. At 240,000 rows, three pairs per
integer workload and layout reduced DELETE CPU by 86.4–90.8% and
allocation by 1.22–1.69 GiB. Integer peak RSS changed by −7.4 to
+1.9 MiB. At 80,000 rows, unindexed ASCII127 DELETE CPU fell
80.3–86.3% and allocation fell 534–620 MiB, with peak RSS up
2.3–2.9 MiB. The external text and network controls stayed on
the scalar path. All 90 runs checked survivors and freeze
results. The guarded executor preserved savepoint rollback,
RETURNING, immediate restart, READ COMMITTED row rechecks and
REPEATABLE READ serialization errors. A later division error
stayed behind an earlier row conflict. See
`/var/tmp/pg-lisp-p14-ordinary-delete-scale.hqLAZc/` and
`/var/tmp/pg-lisp-p14-delete-production.KDfQsM/`.

The cold production image passed 90 runs against the prior Lisp
image and C. At 120,000 rows, indexed int4 and int8 DELETE CPU
fell 83.7–91.2% and allocation fell 611–633 MiB. Integer peak
RSS changed by −3.45 to +2.86 MiB. At 80,000 rows, ASCII127
DELETE CPU fell 79.5–85.6% and allocation fell 533–620 MiB.
The ASCII127 peak rose 3.60 MiB for alternating deletes and
9.65 MiB for middle deletes. The increase accrued during DELETE,
where collection CPU fell from 23–28 ms to 8–9 ms. Network and
external-text control DELETE CPU changed by 0.7–2.2% with
effectively flat allocation. All 60 Lisp repeat freezes wrote
zero WAL. See
`/var/tmp/pg-lisp-p14-ordinary-delete-cold.dtT7DI/`.

The ordinary DELETE batch scan can stop deformation after the last column its
predicate uses. Batch validation still uses the full tuple version key, and a
rejected batch reads the full current row before requalification. The 48-run
trial saved 11 MiB of allocation and 7.1–14.9% of DELETE CPU on 80,000
ASCII127 rows. Peak RSS changed by −0.29 to +0.47 MiB. In 36 additional runs
with ASCII16, UUID and int8 suffixes, omitting the suffix saved 4.0–6.8% CPU
and 1.2–3.7 MiB allocation. Moving the predicate after the payload produced
flat allocation. The 48-run cold production comparison saved about 11 MiB of
allocation on ASCII127 and reduced median DELETE CPU by 1.8% with alternating
deletes and 16.6% with middle deletes. Peak RSS changed by +2.22 MiB and
−3.84 MiB, respectively. Single-column integer controls allocated the same
amount, with CPU medians ranging from −2.0% to +4.8%. External text likewise
allocated the same amount, with CPU medians ranging from −3.2% to +0.5%.
All 48 runs checked surviving rows and indexes where applicable, paired WAL
positions matched, and repeated FREEZE wrote zero WAL. The saved production
image passed a forced concurrent batch rejection under READ COMMITTED and
REPEATABLE READ, savepoint rollback, and immediate restart. Reports are in
`/var/tmp/pg-lisp-p14-delete-projection-ab.T67QhE/`,
`/var/tmp/pg-lisp-p14-delete-projection-holdouts.ytgicu/`, and
`/var/tmp/pg-lisp-p14-delete-projection-final.DceLI8/`.

The packed B-tree leaf rebuild reduces INSERT setup cost when adjacent
singletons can be compacted onto one page. It copies existing posting spans
and uses the same physical size limit as decoded compaction. The decoded
insertion path handles overlapping postings and pages that still need a split.
The 90 cold runs checked alternating and middle deletions after 40,000-row
inserts, including survivor rows, physical Lisp index entries, and matching
before/after Lisp WAL. All 60 Lisp repeat freezes wrote zero WAL. Duplicate-key
int4 INSERT CPU fell 5.9–6.0%, allocation fell 114 MiB,
and setup peak RSS fell 2.9–3.0 MiB. Int8 CPU fell 6.5–6.8%, allocation fell
158 MiB, and peak RSS fell 4.3–4.4 MiB. Indexed ASCII127 CPU fell 3.7–5.1%,
allocation fell 112 MiB, and peak RSS fell 3.0–3.3 MiB. Network and unindexed
ASCII127 control CPU changed by −1.3% to +0.7%, with flat allocation.
C-relative setup INSERT
remains above target on those duplicate-key cases at 6.2–11.1× cluster CPU and
3.5–4.1× peak RSS. The same-image trial and cold comparison are in
`/var/tmp/pg-lisp-p14-packed-leaf-insert-ab.aZTRjX/` and
`/var/tmp/pg-lisp-p14-packed-leaf-insert-cold.NGXnh2/`.

Indexed literal INSERT now batches heap publication when the ready indexes can
be prepared without SQL side effects. Under the normal writer locks, strictly
increasing keys and an empty physical range prove there is no conflict in each
unique index. An occupied range, duplicate, or rejected preparation replays
the unpublished rows through scalar INSERT in input order. The 108-run cold
comparison included C and the indexed batch before layout reuse. The final
72-run comparison reduced INSERT CPU by 35.6–36.0% for int4, 35.0–36.0% for
int8, and 39.8–41.0% for indexed ASCII127. Allocation fell about 91 MiB for
the integers and 77 MiB for indexed ASCII127. Setup peak RSS rose up to
0.5 MiB for int4 and 0.4 MiB for indexed ASCII127 and fell 1.7–1.9 MiB for
int8. Shuffled keys took the scalar path after their first rejected chunk,
with allocation up 1.9 MiB and CPU changes of −2.2% to +2.9%. The network
and unindexed ASCII127 controls had flat allocation. All 72 runs checked
survivors and applicable index entries, matched paired WAL volume, and
wrote no WAL on repeat FREEZE. Unique conflict order, both NULL uniqueness
policies, concurrent commit and abort, savepoint rollback, and immediate
restart passed. See
`/var/tmp/pg-lisp-p14-indexed-heap-insert-production.KU6q6c/` and
`/var/tmp/pg-lisp-p14-indexed-heap-insert-cold.isQsda/` and
`/var/tmp/pg-lisp-p14-indexed-heap-insert-final.i9y9V8/`.

The 48-run resident-memory census separated saved-image mappings and
anonymous mappings through setup, FREEZE and CHECKPOINT. Ready servers
used about 51 MiB in core mappings and 13 MiB in anonymous mappings.
Alternating ASCII127 added about 16 MiB of anonymous RSS during DELETE;
its core mapping stayed near 57 MiB. A 192-page setup dirty window,
restored to the default 512 pages before VACUUM, reduced indexed and
unindexed alternating ASCII127 peak RSS by 6.9 and 2.9 MiB. Network
DELETE CPU rose 12.9–21.3% with 48–95 MiB more allocation, ruling out
the 192-page window as a general change. See
`/var/tmp/pg-lisp-p14-rss-census.Ce1mZB/`.

The TOAST chunk metadata trial read inline chunk lengths without copying
their payloads. Its 84 runs matched survivors, WAL and repeat FREEZE.
At 24,000 rows, external DELETE allocation fell 45–90 MiB; CPU changed
by −4.2% to +1.3%, and peak RSS changed by −8.1 to +9.4 MiB. The trial
stayed experimental. In a separate 8,000-row publication census, grouping
across DELETE parents would reduce middle external-text chunk writes from
4,000 to 2,039, with no savings for alternating text or either bytea
layout. The network rows sent no work to TOAST; their table's storage
capability alone had been keeping them on scalar DELETE. See
`/var/tmp/pg-lisp-p14-toast-chunk-metadata-ab.Ac4zlK/` and
`/var/tmp/pg-lisp-p14-toast-parent-overlap.UQXtZd/`.

The 40-run stock SBCL trial reduced the GC interval to 24 MiB only during
DELETE, then restored 32 MiB for VACUUM and CHECKPOINT. Network DELETE
peak RSS fell 10.8 MiB for alternating rows and 1.2 MiB for middle rows,
while CPU rose 9.7–10.3%. Alternating ASCII127 peak RSS fell 5.7 MiB.
Middle int8 DELETE CPU rose 11.0% for a 0.8 MiB peak reduction. The trial
isolates a GC contribution to the peak, and the CPU cost rules out a
general default change. See `/var/tmp/pg-lisp-p14-delete-gc-window.e4kJGj/`.

The inline-only DELETE milestone batched inline rows in a TOAST-capable
relation. Its writer checked the physical external-value flag before
publishing, including on tuples with a dropped attribute. At 40,000 network rows,
the final cold run reduced DELETE CPU by 79.7–80.7% and allocation by 232–240
MiB. DELETE peak RSS rose 7.4 MiB for alternating rows and 0.9 MiB for
middle rows. The final external text and random-bytea controls changed
DELETE CPU by +0.4% to +1.4% and allocated about 1 MiB less each.
The live checks covered mixed inline and external values,
dropped columns, an older snapshot, savepoint rollback, and immediate restart.
A concurrent update from inline to external forced scalar requalification:
the matching successor was deleted with its chunks, the nonmatching successor
survived, and REPEATABLE READ raised 40001. Reports are in
`/var/tmp/pg-lisp-p14-inline-toast-delete-final.R8if2U/` and
`/var/tmp/pg-lisp-p14-inline-toast-epq.HB54aZ/`.

The external DELETE path now claims parent tuples by heap page and reads
TOAST pointers from the validated physical rows. It retains cleanup of
physically present dropped attributes and replays a rejected parent group
in scalar scan order. TOAST index lock acquisitions cover an estimated
64 chunks, with oversized values handled individually. In the 108-run cold
comparison, DELETE CPU fell 20.8–22.7% on external text, 15.2–18.3% on
random bytea, and 17.8–18.3% on repeated bytea. Allocation fell 103–106 MiB.
DELETE peak RSS fell 8.5–9.1 MiB for random bytea and 3.2–12.4 MiB for
repeated bytea, and rose 0.9–6.6 MiB for text. Live checks covered older
snapshots, dropped-column pointers, savepoint rollback, restart, and
READ COMMITTED and REPEATABLE READ successor rechecks. Network and inline
controls kept the same allocation, with DELETE CPU changes from −1.1% to
+5.5%. All 108 runs checked survivors, matched paired Lisp WAL volume,
and wrote zero WAL on repeat FREEZE. See
`/var/tmp/pg-lisp-p14-accepted-parent-toast-cold.KPSuS7/` and
`/var/tmp/pg-lisp-p14-accepted-parent-toast-budget.98Upua/`.

The current alternating external-text VACUUM profile attributed seven of
76 CPU samples to visibility-fork existence checks. A 48-run trial elided
the second visibility clear on pages already observed clear, with mixed
CPU results. A 72-run trial also used the visibility-map extent measured
at scan start to omit lookups for heap blocks beyond that extent. Its
first-FREEZE CPU fell 12.9% on alternating external text, 8.1% on
alternating random bytea, and 5.2% on middle random bytea. Alternating
int4, int8 and network fell 6.1–8.0%. The pairs matched survivors and
WAL and wrote zero WAL on repeat FREEZE. Logs are in
`/var/tmp/pg-lisp-p14-vacuum-current-profile.WFlJsE/`,
`/var/tmp/pg-lisp-p14-vacuum-vm-zero-ab.yylba9/`, and
`/var/tmp/pg-lisp-p14-vacuum-vm-boundary-ab.jaFdXo/`.

The production scan uses the extent only for future heap blocks within
the current maintenance lease. Per-page hooks use full VM lookups, and
the scan refreshes the extent after a batch hook. The saved image passed
absent and existing map cases, repeat FREEZE, immediate restart, scheduler
and mandatory freeze, compressed-WAL standby restart and promotion, and
paired C relation options and threshold reload. The 108-run cold comparison
reduced combined FREEZE and CHECKPOINT CPU across the six alternating
workloads by 2.4–7.0%. The external cases allocated 2.3–4.7 MiB less during
FREEZE. External-text middle deletes used 1.5% more combined CPU and
5.1 MiB more peak RSS. The compared Lisp runs matched WAL and wrote zero
WAL on repeat FREEZE. See
`/var/tmp/pg-lisp-p14-vacuum-vm-extent-cold.WZHvI2/`.

A 48-run ramdisk trial staged each bounded multi-pointer TOAST DELETE
cleanup group in one WAL page batch. Each of the 24 pairs matched DELETE
WAL bytes, and all 48 repeat FREEZE runs wrote zero WAL. External DELETE
CPU ranged from 6.5% lower to 0.2% higher, allocation fell 3.3–3.6 MiB,
and peak RSS moved between 5.0 MiB lower and 2.9 MiB higher. The int8,
network and inline ASCII controls used the existing cleanup path. The
prototype was dropped. It would have required restoring savepoint undo,
maintenance and dirty-relation state on a discarded group and retaining
per-page publication on private replacement forks, which write outside
the WAL batch. See `/var/tmp/pg-lisp-p14-toast-wal-group-ab.YAnP9o/`.

The post-change VACUUM profile covered seven workloads in both deletion
layouts. All 14 repeat FREEZE runs wrote zero WAL. On alternating
external text, writes accounted for 11 of 76 CPU samples, and restoring
the omitted heap-page gap accounted for eight inclusive samples. The
primary page spool could therefore still spend CPU reconstructing pages
before relation writes. The narrower cases collected only 3–14 CPU
samples per FREEZE, so the profile does not rank their costs reliably.
See `/var/tmp/pg-lisp-p14-vacuum-post-extent-profile.iYGDrJ/`.

A warm REPL comparison reconstructed the same heap pages from the
same compact payloads, either filling the omitted gap or copying from a
zero page. In 300,000 calls per arm and size, copying added 14–20 ns at
32–128 bytes, saved about 5 ns at 1 KiB, and saved 46–114 ns at 4,096
and 8,000 bytes. This isolates the reconstruction call and excludes I/O.
An independent REPL comparison with nonuniform payloads and differently
prefilled destinations matched all 4,728 valid span shapes tested.
The unguarded 56-run paired trial matched WAL volume in all 28 pairs and
wrote no WAL on repeat FREEZE. Combined FREEZE and CHECKPOINT CPU fell
9.1% for alternating random bytea and 1.9% for alternating external
text, with peak RSS up 4.0 MiB and 1.9 MiB respectively. It rose
1.9–2.8% for int8 and 3.1–5.8% for alternating ASCII127. FREEZE
allocation stayed within 0.05 MiB across all workloads. See
`/var/tmp/pg-lisp-p14-vacuum-zero-copy-ab.mWe7OI/`.
The 2 KiB cutoff trial also matched all 28 pairs and wrote zero WAL on
every repeat FREEZE. Combined CPU rose 1.6–2.7% on random bytea and
peak RSS rose 1.5–4.1 MiB. Alternating external text was flat on
both measures. Int4, int8, network and ASCII controls had mixed
results. The original gap fill remains in use. See
`/var/tmp/pg-lisp-p14-vacuum-large-gap-copy-ab.cwg5h7/`.

A second REPL trial checksummed retained WAL bytes directly, using
two small CRC32C transform tables to advance over arbitrary zero gaps.
The transforms matched the scalar recurrence at all 8,192 lengths,
and reconstructed-page checksums matched at all 8,168 valid gap widths.
The reader returned the same spans and decoded pages and rejected
changed prefix bytes, suffix bytes and LSNs across seven tested widths.
The isolated comparison saved about 45 ns at 4 KiB and 130 ns at
6 KiB, with smaller gaps slower. The paired reader trial uses a 4 KiB
cutoff and retains the current fast path for nearly empty pages.
An x86 carry-less multiply alternative used a 32 KiB factor table in
place of the 96 KiB portable transforms. It matched both exhaustive
width checks. In a million-call REPL comparison each transition used
6–7 ns with zero allocation, and complete checksum timings were
effectively the same. The native transition does not move the measured
crossover.
All 28 pairs in the 4 KiB cutoff trial matched WAL volume and wrote
zero WAL on repeat FREEZE. Alternating external text allocated 1.03 MiB
less during FREEZE and used 1.0% less combined FREEZE and CHECKPOINT CPU,
with peak RSS up 3.9 MiB. Random bytea used 4.4–7.2% more combined CPU,
and int8 used 2.7–7.3% more. The reader keeps its current checksum
paths. See `/var/tmp/pg-lisp-p14-vacuum-nibble-crc-ab.9DSF9Q/`.

The WSL2 host supports io_uring. A C probe wrote 49,152 buffered 8 KiB
pages per arm in a noncontiguous block order, verified every completion
and read back every block. On tmpfs the median CPU was 54 ms for pwrite,
59 ms for seek plus write, and 94–100 ms for io_uring batches of 32.
On the regular filesystem the corresponding medians were 52 ms, 54 ms
and 94–96 ms. Linked and unlinked submissions were both slower. The
probe excludes WAL, Lisp and explicit disk flushes, and gives no reason
to add this submission path for the measured buffered writes.
See `/var/tmp/pg-lisp-p14-sparse-io-seek.NyFXy5/`.

A read-only census at 6,000 rows with alternating deletions counted 262
network gap images and 254 adjacent writes within a record.
Alternating external text produced 6,046 gap images under the TOAST
owner. None could be retained as a header prefix because their
upper boundary left live bytes after the gap. A direct positional
write trial used the validated prefix, zero span and suffix for
6,000 of those TOAST pages. WAL volume and survivor checks matched,
and process write calls fell from 6,240 to 616 in the paired smoke
test. Killing the server after a 16-page direct write recovered all
3,000 survivors and the checked TOAST payload using the original
saved image. A subsequent FREEZE passed. See
`/var/tmp/pg-lisp-p14-vectored-census.PBTHlf/`,
`/var/tmp/pg-lisp-p14-deferred-prefix-census.kr8Vzg/`,
`/var/tmp/pg-lisp-p14-direct-toast-smoke.dLev3T/`, and
`/var/tmp/pg-lisp-p14-direct-toast-crash.bIQvaK/`.

The wider resident-spool trial passed 108 VACUUM and CHECKPOINT
runs against the production defaults and the existing positional
batch writer. Direct span writes kept pairwise WAL volume and
write-call counts. Combined CPU changed from 6.9% lower to 9.0%
higher versus the positional writer across the six cases and two
deletion layouts. The trial stayed experimental.
The TOAST-only trial completed 54 tmpfs runs and 18 runs on the
regular filesystem. At 24,000 alternating external text rows it
sent 24,000 pages through direct writes and removed 22,500 write
calls. Median combined CPU fell 5.4% on tmpfs and 3.1% on the
regular filesystem versus production defaults. Median disk elapsed
time fell 2.3%. Middle deletes and the random-bytea and ASCII
controls used the existing writer. WAL matched and all result
checks passed. The gain stayed specific to alternating text,
so both direct write trials were dropped. See
`/var/tmp/pg-lisp-p14-direct-apply-ab.NOl4um/`,
`/var/tmp/pg-lisp-p14-direct-toast-ab.g8W8rG/` and
`/var/tmp/pg-lisp-p14-direct-toast-disk.AUB9sJ/`.

The external-text scope visited 17 records containing 22.53 MB
of events at 6,000 alternating-delete rows. The compact gap records
had no exact resident preflight receipts. Retaining event buffers
would exceed the existing 256 KiB deferred-owner budget. See
`/var/tmp/pg-lisp-p14-deferred-receipt-census.HLUO76/`.

The cooperative-stop fixture requested cancellation after the fifth
heap page on a 12,000-row indexed table. Both the scan and reap stopped
before processing page 65. After immediate restart, the scan cut retained
the dead index entries and reserved heap slots. The reap cut retained
the completed index deletion and freed only the published heap slots.
A subsequent FREEZE reclaimed the remainder and returned the exact
survivor set. All 2,175 Rove checks and the cold scheduler, restart,
promotion, and mandatory-freeze suite passed. See
`/var/tmp/pg-lisp-p14-cooperative-stop-live.cjOjXQ/` and
`/var/tmp/pg-lisp-p14-cooperative-stop-qualification.UqC2Xo/`.

The first polling comparison ran 18 ordinary VACUUM pairs. All result
checks passed and first-pass WAL was identical. Median paired CPU changed
by −3.2% to +0.3% in int4, int8, network, ASCII127 and random bytea,
and by +6.9% in external text. Median peak RSS changed by −1.47 to
+0.12 MiB across the six cases. A follow-up isolates call overhead before
attributing the external-text result. See
`/var/tmp/pg-lisp-p14-cooperative-stop-overhead.J3R8Hw/`.
The 90-run follow-up compared no call, the production call, and an
inlined check in one build. All result checks passed and WAL was
identical within each triple. Relative to no call, the production
call changed median paired external-text CPU by −2.75% at 10,000
rows and +0.22% at 24,000. Inlining changed it by −3.13% and +0.91%.
The six groups gave mixed differences between the two polling paths
and did not reproduce the larger external-text increase. The production
call stayed in place. See `/var/tmp/pg-lisp-p14-cooperative-stop-inline.M7sULZ/`.

An isolated startup REPL probe tested validating a predecessor batch
once and reading only its verified record addresses for later lookups.
A 64-record maintenance batch restored identical pages while rejecting
an interior record address and a bound before the terminal. In one run,
CPU fell from 190 to 5 ms. A second fixture restored row-DML pages from
a 36-record batch across two segments in reverse order. It rejected a
bound before the commit, matched every page, and used 21 ms of CPU versus
333 ms for repeated validation. These probes made no production WAL or
standby replay changes.
The receive-store REPL prototype used the existing mutex-held prefix
traversal to validate the batch and retain each real record's start,
end and wire checksum. With a 36-record row-DML batch that rotated
segments, the receipt reader reopened only the selected store file.
Every restored page matched standby's existing reader and both
interior addresses and pre-commit limits were rejected. One synthetic
run used 4 ms of CPU versus 121 ms for repeated prefix validation.
In a follow-up, an actual receive-store compaction advanced the retained
floor and invalidated the earlier lookup scope. A replay timeline change
also invalidated that scope. A separate selected-history fixture forked
inside one segment. The certified reader matched the existing child-page
reader, rejected the parent segment file for that child page, and rejected
an ancestor batch under the child replay timeline.
The startup and standby readers now retain up to 1,024 exact record
addresses from one validated predecessor batch. Larger batches fall
back to complete scans. Each exact read checks the recorded checksum,
and each lookup checks the replay limit against the completing terminal.
On the 36-record row-DML rotation fixture, the wired startup reader took
10.1–11.9 ms of CPU versus 239.9–586.7 ms for the full-scan path over
three runs. All 2,176 unit checks and the selected-child tests passed.

The DELETE-predecessor writer trial completed 72 first and repeat
FREEZE runs. All checks passed and repeats emitted zero WAL. On indexed
workloads it moved compact records from reaping to the initial prune
and raised first-pass WAL by 9.8–190.2% compared with the default writer.
The ASCII127 control gained compact records and cut alternating-delete
WAL by 95.7%. Median paired CPU rose 23.3–75.1% across the matrix.
The 15-run phase census confirmed the predecessor addresses. See
`/var/tmp/pg-lisp-p14-delete-anchor-writer.GaG7H6/` and
`/var/tmp/pg-lisp-p14-delete-anchor-phase.W6a1GZ/`.

Keeping normal compaction and certified gaps available in a follow-up
reduced alternating-delete WAL by 27.4–30.5% for integer and network
indexes, 95.7% for ASCII127, and 50.8% for external text. Random bytea
WAL was effectively unchanged. The six single-sample comparisons used
10.4–67.3% more CPU, and external-text peak RSS rose 31.9 MiB. All 18
survivor and repeat-FREEZE runs passed. An independent receive-store
fixture restored a DELETE predecessor before compaction of the receive
store. After the floor advanced to the DELETE terminal, compact VACUUM
redo could no longer read it, even though its bytes were in the same
segment. The trial stayed out of production. See
`/var/tmp/pg-lisp-p14-delete-anchor-preserve-gaps.tFLNIK/`.

- [x] Deliver the shared scheduler for P15 and P18. Start with one worker,
  bounded dispatch, cooperative cancellation, owned database/backend contexts
  and one active job per relation incarnation. Track transaction-outcome
  changes and verify rescheduling, drop/recreate, shutdown and cleanup.
  Startup runs one maintenance worker independently of the extension worker
  budget. It dispatches one mandatory-freeze relation per pass, leaves recovery
  idle, and checks for cooperative shutdown after completed vacuum batches.
  The batch callback runs only when a batch contains pages. A Rove
  regression covers empty, exact-size, and partial final batches.
    P15 and P18 can register bounded relation-job selectors on the same worker.
    Mandatory freeze has priority, then ready sources rotate alongside ordinary
    autovacuum. Each dispatched job gets its own database backend and a stop
    predicate. The live fixture checks source rotation and cleanup of a job's
    open transaction. Source-specific relation gates remain the job's responsibility.
    The live fixture drops and recreates a relation under the same name,
    then verifies that the shared worker discards the retired job and runs
    the next job against the current relation.
    Committed TRUNCATE advances a durable heap generation even when the table
    descriptor and relfilenode stay the same. Automatic vacuum retry keys
    and registered job admission carry the generation. The live fixture
    verifies stale-job rejection, rollback, and crash replay.
    Selector and job errors are isolated from other sources. The fixture
    verifies that the next source targeting the same relation starts
    after the failed callback's transaction has aborted and obtains its
    own XID.
    An unexpected dispatch-pass error returns to the scheduler loop.
    The live fixture injects one such error and verifies that registered
    jobs still run on the existing worker.
    The common nonfatal-error handler keeps fatal callback failures out
    of the retry loop. A Rove regression checks that a plain Lisp error
    propagates once the job backend has latched a WAL failure.
    Ending a maintenance backend releases its virtual reader and
    relation registrations even if the job stayed idle. A live check
    covers both a successful callback and a failed one, then drops the table.
  The owned-server test verifies dispatch with `max_worker_processes = 0` and
  clean shutdown. A separate test holds reload admission closed and verifies
  that the scheduler stops while the gate remains closed.
  Autovacuum checks for a stop while queued for a B-tree writer lock.
  The fast-shutdown fixture keeps a B-tree read lease held, verifies a
  queued writer, and checks clean shutdown, restart, and manual cleanup.
  Completed INSERT, UPDATE, DELETE, UPSERT and COPY statements
  record per-incarnation changes. Commit publishes live and dead deltas.
  Abort and savepoint rollback account for discarded new tuple versions.
  The TRUNCATE fixture verifies both savepoint orders. A rolled-back
  insert into the replacement contributes one dead tuple on commit.
  An insert rolled back before TRUNCATE contributes nothing to the
  surviving replacement. In the corresponding C probe, the public
  statistics reported zero dead tuples immediately after both commits;
  pg-lisp's internal scheduler counter follows surviving physical versions.
    Failed INSERT, UPDATE, and COPY statements count the heap versions already
    published before the error. A per-statement tally tracks the storage
    incarnation and avoids double-counting completed statement statistics.
    The live fixture covers implicit abort, rollback to a savepoint, and a
    failed INSERT after one full heap batch. It also checks that failed writes
    are counted on the heap that survives commit, including a table created
    in the same transaction, and that aborting TRUNCATE preserves the old count.
- [x] Select vacuum work using base and scale thresholds, insert activity,
  supported table overrides, retry backoff and XID age. Preserve mandatory
  freeze scheduling even when ordinary autovacuum is disabled.
  Mandatory candidates compare heap and owned TOAST deadlines separately.
  Each target has its own five-second retry delay, allowing another overdue
  target on the same table to run. The live test verifies that TOAST freeze
  advances without scanning the parent heap, both with its index busy and
  with that index available.
    Ready overdue heaps each get one attempt per round,
    even when a retry expires before the round finishes. Ordinary sources get
    a dispatch pass between rounds. Ordinary selection uses PostgreSQL's default dead
  and insert base thresholds, scale factors, and dead-tuple cap. It uses the
  latest ANALYZE row estimate and prunes counters for retired storage.
  The integer dead-tuple, insert and maximum thresholds can be configured
  at server level. The live fixture verifies dispatch at a server threshold
  of two and retention of dead tuples under a higher table override.
  Server dead-tuple and insert scale factors accept finite values from
  zero through 100. The live fixture checks SHOW and verifies that the
  dead-tuple scale factor applies to the latest ANALYZE row estimate.
  Exactly five dead tuples stay below the dispatch condition, and a
  sixth triggers vacuum. The paired reload fixture isolates the
  dead-tuple scale factor with a fixed table base and disabled cap.
  A live insert test combines the server scale factor with a table's base
  override. It verifies that exactly three inserts do not schedule vacuum
  and a fourth triggers it without changing the table's live row count.
  Each score reads one installed configuration snapshot. A SIGHUP test
  lowers the server base and maximum thresholds. Separate tables with
  overrides isolate the two settings, and both pg-lisp and C workers
  vacuum tuples that become eligible after reload.
  `autovacuum_freeze_max_age` is a startup setting. The normal freeze
  cutoff clamps its minimum age to half that value, subject to the
  snapshot horizon. The live fixture verifies mandatory dispatch at a
  configured age of 100,000 with ordinary autovacuum disabled.
  On both engines, reloading a different freeze maximum keeps the active
  value and sets `pending_restart`. Restart applies the pending value.
  A Rove regression checks the minimum-age clamp, the oldest-snapshot
  bound for normal and forced cutoffs, and the first-normal-XID floor.
  Per-table freeze maximums can tighten the server limit. The catalog
  caches the earliest explicit table deadline alongside the oldest XID.
  Explicit TOAST freeze ages override inherited parent ages. The scheduler
  checks each horizon against its own deadline and caps its automatic freeze
  cutoff's minimum age at half the effective limit so a tight override can
  advance the recorded horizon. The live fixture verifies mandatory TOAST
  freeze under the default server age with ordinary autovacuum disabled and
  reads back an external value afterward. The fixture also checks that
  rollback preserves the explicit age, crash restart reconstructs its
  deadline, and committing RESET restores the inherited age.
  The logical CREATE TABLE event accepts and round-trips a validated
  TOAST freeze age.
  The live fixture checks that an ALTER publishes its deadline on commit,
  preserves it on rollback, and schedules mandatory vacuum before the
  server age limit with ordinary vacuum disabled.
  The live fixture checks deadline refresh on a durable catalog save,
  reconstruction after a crash restart, and removal on committed RESET.
  An injected catalog save failure checks that an error after WAL flush
  retains both precomputed horizons and rethrows the original condition.
  A pre-flush failure preserves the previous horizons.
  The paired reloption test accepts both freeze-age endpoints, quoted
  integers, leading plus signs, quoted hexadecimal, and numeric
  literals rounded to integers. It checks SQLSTATE 22023 for
  out-of-range values and malformed quoted integers.
  On both engines, table scale factors accept signed numeric literals and
  quoted decimals. Negative values, malformed text, and nonfinite values
  raise SQLSTATE 22023.
  Both engines accept a bare enable flag and duplicate RESET keys.
  Invalid Boolean text, missing numeric values, and duplicate SET
  keys raise SQLSTATE 22023.
  The paired fixture also checks C worker dispatch after threshold reload
  and activation of the new freeze age after restarting C PostgreSQL.
  That invocation exercises both engines with the same workload. It
  isolates insert-only dispatch from dead-tuple dispatch and verifies
  that both workers pick up the reloaded insert threshold. A second
  insert-only relation fixes the base threshold with a table override
  and has a nonzero analyzed row estimate, so its dispatch depends on
  the reloaded scale factor.
  Rerun the paired checks with
  `python3 src/lisp/t/autovacuum-freeze.py --check-reloptions-with <postgres-bin>`.
  This mode runs the paired relation-option and reload checks. Run the
  same script without the flag to exercise the live scheduler, freeze,
  recovery and shutdown paths. Both modes passed again after the P12
  routine catalog and P13 prepared configuration call changes.
  Manual `VACUUM FREEZE` and `VACUUM (FREEZE)` request an immediate
  snapshot-bounded cutoff for heap and owned TOAST. The live fixture
  now freezes through SQL before verifying the restored page estimate.
  A paired test holds a repeatable-read snapshot across deletion and
  FREEZE. Both engines preserve the external payload for that snapshot
  and leave the heap page unmarked. After the reader commits, a second
  FREEZE marks the surviving page all-visible and all-frozen.
  The paired fixture uses opposite heap and TOAST enable flags. It
  observes both directions of independent ordinary dispatch through
  C's `pg_stat_all_tables` and pg-lisp's maintenance counters.
  The maintenance executor can now run a heap-only or TOAST-only job
  under the same incarnation checks and locking as the combined job.
  The live fixture advances each freeze horizon independently and reads
  the external payload afterward. TOAST chunk writes now use the same
  transaction journal and vacuum counter feedback as the heap. The live
  test covers committed inserts and deletes, rollback, savepoints, and
  TRUNCATE followed by new writes. A failed multi-row INSERT adds only its
  published chunks to the dead count, both for implicit abort and for
  rollback to a savepoint. FREEZE clears the dead count and preserves the
  original payload.
  TOAST can override the enable flag, dead and insert thresholds, the
  dead-tuple threshold cap, and both scale
  factors, and inherits the heap values for omitted options. The paired
  fixture verifies a zero TOAST dead-tuple threshold alongside a higher
  heap threshold, including RESET and rollback. A separate cap-only
  fixture keeps the heap enabled with a high threshold and verifies that
  a zero TOAST cap triggers only the TOAST job through the inherited
  enable flag. TOAST scoring uses the process-local committed chunk count
  and the last vacuum's durable page and all-frozen estimates. The paired
  fixture verifies the estimates through `pg_class` after FREEZE and an
  immediate restart. The native fixture checks that TRUNCATE clears them.
  The restart fixture also holds three new TOAST chunks at the insert
  threshold and verifies that the next value triggers a TOAST-only job.
  A score check with identical activity and the estimate removed verifies
  that the persisted frozen fraction makes the workload eligible.
  TOAST vacuum also records a durable live-chunk estimate. It counts
  live tuples in scanned pages and estimates skipped frozen pages using
  prior density when available. Uninitialized pages count toward scan
  coverage but are excluded from the density sample. `pg_class.reltuples`
  and ordinary TOAST scoring use the estimate. Paired checks verify three live chunks after
  FREEZE and immediate restart. A native check repeats FREEZE after the
  map becomes all-frozen. Ordinary dispatch scores and runs heap and
  TOAST jobs independently, including when TOAST inherits every option.
  A paired test leaves one dead heap tuple at the inherited threshold
  and verifies that the dead TOAST chunks alone trigger a job.
  The bounded startup survey also reconstructs dead TOAST chunk counts.
  It validates the parent generation and TOAST identity while holding both
  maintenance locks. A live test recovers three dead chunks with ordinary
  vacuum disabled, then enables TOAST vacuum and verifies that the worker
  reclaims them without a new write or a parent vacuum.
  VACUUM FULL clears the old TOAST estimates when it assigns a replacement
  relfilenode. Both engines expose an unknown tuple count and zero page
  counts after the rewrite and immediate restart. A subsequent FREEZE
  records fresh statistics for the surviving external value.
  Mandatory TOAST freeze has its own age check and cutoff.
  `VACUUM ANALYZE` and `VACUUM (FULL, FREEZE, ANALYZE)` share the
  standalone ANALYZE sampler after vacuum completes. The paired fixture
  checks statistics on the rewritten table through `pg_class.reltuples`
  and uses the combined lazy
  command to prepare an insert-scale workload.
  The catalog column is `real` and reports the stored ANALYZE row
  estimate or -1 before an estimate is available. Both engines retain
  the estimate and the surviving rows across an immediate restart.
  The prepared binary client probe verifies OID 700, attribute number
  11, and both unknown and analyzed estimates.
  Pg-lisp carries the relation OID between vacuum and analyze. A
  controlled drop and recreate at that boundary verifies that the
  replacement table receives no statistics from the in-flight command.
  The ANALYZE phase uses the shared register-before-validate macro and
  retries the OID lookup if validation finds a newer descriptor. The
  paired relation-option suite passes the drop and metadata-change races
  at both boundaries.
  A concurrent ADD COLUMN verifies that ANALYZE uses the current
  descriptor for the same OID. Both races are tested before lookup and
  between lookup and reader registration. The command releases its reader
  registration before returning, allowing another session to drop the
  table while the vacuum connection is still open.
  The catalog rollup and mandatory selector now share the heap/TOAST
  horizon calculation. A Rove regression covers the older TOAST horizon
  and the selector's conservative fallback for missing metadata.
  `autovacuum = off` suppresses ordinary jobs while mandatory freeze remains
  active. CREATE TABLE storage options persist per-table enablement, dead and
  insert base and scale thresholds, and the dead-tuple cap. The live fixture
  checks standalone and transactional CREATE, crash restart, and mandatory
  freeze when the table disables ordinary vacuum. ALTER TABLE SET and RESET
  publish changes on commit without replacing storage, including mixed SET
  and RESET actions. The last completed lazy vacuum measures the unfrozen page
  fraction for the insert threshold and saves it with the relation's catalog
  entry. The scheduler uses it only for the matching storage incarnation. The
  same estimate now carries the observed all-frozen heap page count for
  `pg_class.relallfrozen`. Catalogs with the older fraction-only estimate
  report zero until lazy vacuum records a count. The paired test observes
  the count before and after VACUUM FREEZE and after immediate restart.
  The same visibility-map pass supplies `pg_class.relallvisible`.
  The paired fixture distinguishes all-visible pages from all-frozen
  pages and verifies both estimates after restart.
  `pg_class.relpages` records the heap page count from that same scan,
  including heaps that have no all-visible pages. An older estimate
  without a page count reports zero. VACUUM FULL publishes the size of
  the rebuilt heap and resets the catalog visibility counts, matching C.
  ANALYZE publishes the page count it sampled under the same catalog
  publication as its row estimate and refreshes the visible and frozen
  counts from the visibility map. Two injected catalog failures verify that row
  and page estimates roll back together before WAL durability and are
  retained together after it through the shared catalog rollback helper.
  A paired regression verifies that an insert into a frozen heap page
  clears both catalog counts when ANALYZE next samples the table. VACUUM
  FULL leaves the replacement visibility map empty, including with FREEZE.
  The paired test holds an older snapshot and observes one heap page
  with zero all-visible pages before releasing the reader.
  `pg_class.relfrozenxid` exposes the low 32 bits of the stored heap
  and TOAST horizons as `xid`. The paired test verifies that both
  horizons advance after VACUUM FREEZE and survive immediate restart
  along with an externally stored payload. The C fixture checkpoints
  its in-place catalog estimates before shutdown.
   New and rewritten heaps and their TOAST relations start from the
   oldest protected XID, since older active writers can still add tuples.
   Paired checks cover a creator that already has an XID and an older
   writer that inserts after another backend rewrites the table.
  The live fixture checks that an all-frozen heap triggers above the insert base
  threshold after a crash restart and that vacuum refreshes the estimate once
  the page is written again. TRUNCATE clears the durable vacuum and ANALYZE
  estimates in the WAL commit that resets the heap. Rollback preserves both
  estimates. The activity counters retain changes only for the heap that
  survives the transaction, including when it is truncated more than once.
  Native transactional logical replication captures supported ALTER TABLE
  autovacuum SET and RESET actions. It replays them in catalog-pass order
  before subsequent row changes. The live subscriber fixture verifies
  heap and TOAST policy updates, a mixed SET/RESET, and rollback isolation.
  The mixed case modifies overlapping keys to check both SET-then-RESET
  and RESET-then-SET ordering.
  After an immediate subscriber restart, it verifies the replayed policy
  and observes autovacuum reclaiming tuples below the default threshold.
  Rove checks typed event decoding and rejects unknown keys and invalid ages.
  `pg_class.reloptions` exposes explicit heap options and TOAST-specific
  options on their respective rows as `text[]`, using canonical values.
  The paired fixture checks option visibility inside a transaction and
  restoration after rollback.
- [x] Run the existing lazy vacuum operation in the owned scheduler context.
  Compare manual and automatic heap, index, visibility and freeze results
  under the same snapshot and standby feedback horizons.
  A database-owned lazy vacuum entry point validates the captured relation
  incarnation and reuses heap and TOAST vacuum. Synchronous wraparound
  maintenance uses it for its forced horizon. A streaming standby fixture
  verifies that manual and automatic vacuum retain the same indexed row
  version under hot standby feedback. The fixture compares the original
  heap slot, index entry, visibility-map bits, and `relfrozenxid` after
  each vacuum. After the reader ends, it verifies removal of both the
  heap slot and index entry and confirms the block becomes all-visible.
  The local repeatable-read fixture makes the same comparison using a
  controlled invocation of the worker's owned job path. Both vacuum
  paths preserve the row version until the reader commits.
- [x] Bound work at safe page or batch boundaries, retry busy relations, and
  expose progress, reclaimed tuples, blocking horizons and the last outcome.
  Verify unrelated writers make progress and canceled jobs release ownership.
  The lazy vacuum entry point can return busy without waiting for or retaining
  relation gates. The worker retries busy jobs and checks for cancellation
  at completed scan and visibility-map batches and between B-tree pages.
  An interrupted index pass publishes its staged removals and leaves heap
  slots unreusable until a retry completes every index. The live fixture
  cancels between two indexes and verifies heap-slot state through crash and
  retry. A separate fast-shutdown test signals the postmaster during an
  automatic index scan after a leaf deletion with pages still to scan.
  It verifies clean process exit, confirms the deletion and protected
  heap slot after restart, and reclaims that slot with VACUUM.
  A rejected heap page proposal is also a cancellation boundary.
  A focused fixture injects a rejection, stops before retry, and verifies
  that the unaccepted proposal has not freed the slot. A successful scan
  counts reclaimed tuples and estimates dead tuples still held by the visibility
  horizon. Counter updates preserve changes published during the scan and leave
  the previous estimate in place if the scan is interrupted. The control REPL
  exposes the active and last jobs through `pg::autovacuum-status`, including
  the current phase, block progress, removal horizon, freeze cutoff, reclaimed
  tuples, and terminal outcome. The live fixture checks retained-dead accounting
  across a restart with an active snapshot and checks completion and cancellation
  reports. It also holds an index gate to verify that a busy attempt leaves the
  heap unowned, unrelated writes proceed, and the scheduler later retries.
  The cancellation probe checks the active phase, heap identity, block
  progress and both horizons at the batch boundary, then verifies the
  maintenance gate is released.
  Indexed batches report index cleanup after LP_DEAD publication and
  heap reap after index deletions become durable. The progress count
  advances only after heap reap commits. The live fixture checks both
  transitions and verifies that a job blocked on a B-tree writer lock
  reports index cleanup.
  The ordinary scheduler measures dead-tuple pressure after restart in
  bounded, read-only heap slices. Live changes are merged conservatively,
  and VACUUM and TRUNCATE invalidate superseded cursors. Insert-since-vacuum
  counts remain process-local.
  Post-restart aborted inserts contribute through the live counters. The
  survey excludes them using the recovery XID floor. The fixture combines
  a recovered committed delete with a later aborted insert on the same table.
    Startup survey targets capture the durable
    heap generation at inventory time. The live fixture verifies that a
    target captured before TRUNCATE is discarded before it can install
    counters on the replacement heap.
    Startup scans borrow each visibility-map page once per slice and skip
    heap reads for all-visible pages, including all-frozen pages. The
    restart fixture freezes the heap first and then verifies
    discovery of a deleted tuple on a page beyond the first survey slice.
    The range fixture also checks a visibility-map page boundary and an
      absent map page.
      An update to a later map block extends the intervening blocks with
      clear bits. The fixture verifies the fork length and the clear and
      updated bits before and after an immediate restart, including two
      neighboring entries in the same byte on the newly created page.
      Extension checks for interrupts between map pages and stages
      explicit block addresses under one WAL batch. The fixture unwinds
      that batch before publication and verifies that the fork stays empty.
      The first writable FullXID separates recovered dead
    tuples from live transaction counters. The survey and vacuum share a
    per-heap cursor. Before vacuum erases XIDs from an unvisited page, it
    records that page's recovered count for use if the vacuum is interrupted.
    The live fixture verifies deletes on both sides of the cursor and an
    interrupted vacuum on a page containing both recovered and live deaths.
- [x] Qualify near-wraparound freeze, long snapshots, standby feedback, TOAST,
  restart and promotion. Recover from interrupted jobs, start scheduling once
  on promotion and reserve primary heap cleanup for primaries.
  The pg-lisp compatibility workflow runs the live scheduler and freeze
  fixture and the paired C relation-option fixture. It retains their logs.
  Both invocations passed locally on the current worktree, including the
  paired relation-option and threshold reload checks.
    A repeat after the P13 bit-string storage changes passed the native
    scheduler, restart, promotion and mandatory freeze fixture. The paired
    C relation-option and threshold reload fixture passed in the same repeat.
    The full live fixture and paired check passed again after the P13
    extended settings and session spill-limit changes.
    The network-key recovery fixture crashes VACUUM FREEZE after both
    index cleanups and before heap slot reuse. It checks physical removal
    of the deleted inet and inet[] index entries after restart, then
    finishes freeze, verifies the live row, and reinserts both keys.
  The strict ASDF build passes in a fresh SBCL process. Forward
  declarations cover the startup settings used by transaction waits
  and vacuum, and the parser option table used by logical replay.
  All 104 WAL Rove tests passed.
  Rove checks age-based and forced cutoffs across a 32-bit XID epoch
  boundary while a snapshot remains in the previous epoch.
  A scheduler regression checks the first overdue XID after rollover,
  including a TOAST-driven deadline, a disabled ordinary scheduler, and
  eligibility when retry backoff expires.
  The allocation stop reserves the same three-million-XID emergency
  margin below the half-range limit as C PostgreSQL. The live suite
  crosses the default freeze age with an ordinary write and observes
  mandatory vacuum while ordinary autovacuum is disabled. Rove also
  checks eligibility at the maximum supported age and rejection at
  the allocation stop.
  Heap vacuum restores its prior freeze horizon and page estimate
  if the catalog save fails before durability. Rove injects both
  pre-durable and durable errors and checks both fields.
  The live rollover fixture seeds a disposable server just before the
  epoch boundary, then commits normal SQL writes on both sides. With
  ordinary autovacuum disabled, it verifies that old tuples freeze,
  new tuples receive the next epoch's XIDs, and rows and writes survive
  immediate restart.
  The streaming fixture supplies an eligible relation with a physically dead
  tuple, verifies the standby leaves it alone, and verifies the same scheduler
  instance discovers and processes it after online promotion, without an
  injected activity count. A crash-restart fixture checks discovery of a
  dead tuple beyond the first heap slice.
  The startup survey also counts recovered tuples on disabled tables,
  while normal vacuum selection still honors their policy. The live
  fixture reenables a table after restart and verifies that the count
  triggers vacuum. Survey identity follows database and table OIDs,
  relfilenode and heap generation across metadata changes. Rove checks
  replacement descriptors, rename and generation invalidation.
  Ordinary vacuum threshold arithmetic uses C's single-precision
  counts, factors and frozen-page fraction. A paired fixture verifies
  that a scale of 0.7 with 90 estimated rows waits at 63 dead tuples
  and vacuums at 64. Rove checks the insert threshold at the same boundary.
  The owned-TOAST fixture verifies that an old snapshot can still fetch the
  external value after autovacuum, then checks that a later job reclaims both
  the heap tuple and its TOAST chunks once the reader commits.
   Heap and TOAST vacuum snapshot their activity counters before obtaining
   the accounting XID horizon. A deterministic Rove test publishes a death
   between freeze cutoff selection and the counter snapshot and verifies
   that the estimate retains it. The scheduler fixture passed with this fix,
   including restart, promotion and mandatory freeze. Targeted integration
   checks also passed independent heap and TOAST job selection and TOAST
   freeze deadlines with and without a busy parent index.
   Freeze-age selection and ordinary scoring share effective reloption
   lookup. The paired C fixture passed the relation-option and threshold
   reload cases after this change.
    Scheduled dispatch and heap or TOAST vacuum revalidation now share
    the strict database, relation descriptor and heap generation check
    under the catalog write lock. The full scheduler, restart, promotion
    and mandatory freeze fixture passed after the extraction.
    Lazy vacuum now shares the heap tuple header check across estimation,
    scanning and reap. Scan and reap also share raw and epoch-expanded
    XID decoding. Estimation still skips reading xmax when xmin is above
    the accounting horizon. Four focused Rove tests and the full native
    scheduler, restart, promotion and mandatory freeze fixture passed.
    Page retry now uses the proposal result after releasing the read
    handle, and an omitted visibility status clears the map. The focused
    retry and atomic publication tests and the full native fixture passed.
  The full native fixture passed again on the rebased Lisp regex revision,
  including both compact WAL terminal boundaries, standby restart and
  promotion, logical replay, and mandatory freeze with autovacuum disabled.
  The paired relation-option and threshold-reload fixture also passed
  against C PostgreSQL.
  The maintenance workflow keeps runtime paths under a short private
  temporary directory after a long artifact root exceeded the Unix
  control socket path limit. Its exit handler copies nested server logs
  to the artifact root. The workflow shell block preserved those logs
  and the failing command's status during a simulated fixture failure.
  The three maintenance commands passed on the current worktree with
  the short runtime root, including paired C relation options and spill
  LZ4 replay through standby restart and promotion.
  The workflow commands passed again from the clean pinned-SBCL cache.
  The paired three-case smoke checked segmented text, segmented bytea
  and unsigned scalar indexes. All second FREEZE operations emitted
  zero WAL.
- [x] Tune the shared lazy-vacuum path against C CPU, RSS growth and allocation.
     The final seven-pair matrix and holdouts are recorded at the start
     of P14. Earlier measurements follow for comparison.
     All ten groups in the 30-pair deferred-SIMD matrix met 3× RSS
     growth and six met 2×. At the median, alternating external
     text exceeded 3× combined FREEZE and CHECKPOINT CPU by 15.58 ms.
     Alternating int4, int8 and indexed ASCII127 exceeded it by 2.12,
     2.23 and 0.21 ms. The other six groups met the CPU target. See
     `/var/tmp/pg-lisp-p14-measurement-overhead.vU31GC/vacuum.jsonl`
     and `/var/tmp/pg-lisp-rss-baseline-assessment.fNnCpS/summary.txt`.
     Setting Lisp CHECKPOINT CPU to zero in those pairs would still
     leave median excess of 11.26 ms for alternating text, 1.76 ms
     for int4 and 0.97 ms for int8. Separate displacement probes
     timed the 12,000 intermediate text writes at 13.47–14.84 ms
     and their reap reads at 25.67–27.47 ms. Closing the text gap
     through that read path alone would require a replacement under
     roughly 0.84–0.99 microseconds per page, including validation.
     The existing trace already shows 2,999 successful 64 KiB reads.
     An isolated warm-memory probe widened them to 256 KiB and saved
     a median 0.99 ms per 12,000-page pass, so transfer width alone
     provides little headroom. See
     `/var/tmp/pg-lisp-p14-receipt-displaced-io.9VrJu8/report.jsonl`
     and `/var/tmp/pg-lisp-p14-write-offsets.0ZXzhp/summary.txt`.
     Thirty fresh trios held setup at an 11 MiB nursery interval
     and compared 11 with 24 MiB during FREEZE and CHECKPOINT.
     Both arms met 3× RSS growth in every group. The larger
     interval met 3× CPU in all four indexed integer groups, but
     alternating text used 3.79× C CPU and alternating ASCII127
     used 3.69×. Their paired median CPU rose 12.83 and 4.45 ms.
     All survivor and index checks passed, first FREEZE WAL matched
     between Lisp arms, and every Lisp repeat wrote zero WAL.
     The collection settings stay unchanged. See
     `/var/tmp/pg-lisp-p14-freeze-gc24-ready-ab.NOBKFb/summary.txt`.
     An owned-page release trial skipped deadline setup when there
     was no shared borrow. Four focused Rove tests passed. The
     isolated release saved less than 1 ms per 400,000 calls with
     no allocation change. Across 30 trios, alternating external
     text saved 2.89 ms but still used 3.33× C CPU. Middle text and
     alternating random bytea used 4.86 and 3.68 ms more CPU, and
     alternating ASCII127 used 5.45 ms more. All paired Lisp runs
     matched first FREEZE WAL and emitted zero repeat FREEZE WAL.
     The trial was reverted. See
     `/var/tmp/pg-lisp-p14-owned-page-release-ab.TsyhN9/summary.txt`.
     A maintenance WAL trial reused the image size from preflight when
     a batch had no real XID contributors. It skipped the registration
     walk for those batches and preserved the ordinary path for mixed
     contributors. Four focused Rove tests and a 1,027-key chunking
     probe passed. Thirty fresh trios matched first-FREEZE WAL and
     wrote zero repeat WAL. Alternating text used 3.56× C CPU,
     9.41 ms more than the paired baseline. Middle text improved
     by 22.75 ms, while middle bytea regressed by 29.34 ms. All
     groups stayed within 3× RSS growth. The trial was reverted.
     See `/var/tmp/pg-lisp-p14-no-real-xid-sizing-ab.Zhx6Gf/summary.txt`.
     A 140-pair exact-source recheck used seven pairs per workload
     and device. All 20 groups met the RSS growth target at
     0.42–2.20× C, and all 140 Lisp repeat FREEZE passes wrote
     zero WAL. Alternating external text used 3.47× C CPU on the
     backing filesystem and 3.37× on tmpfs, leaving median gaps
     of 39.88 and 26.24 ms. Indexed integer and ASCII127 medians
     varied by device. See
     `/var/tmp/pg-lisp-p14-storage-device-qualification.wWAA60/summary.txt`.
     An offline mapping shadow checked 12,000 intermediate TOAST
     pages from 32 real WAL records byte for byte. Mapping the
     records, recomputing record CRCs, reconstructing the pages
     and verifying their checksums took about 14 ms in the warmed
     probe. A write-through live shadow found the same 12,000
     pages. A disposable deferral prototype kept the mappings
     through reap. CHECKPOINT, early WAL recycling and cancellation
     materialized any outstanding page, and both crash cuts recovered
     the sampled mapped page byte for byte. Across 60 same-image
     trios, alternating text was 3.35× C CPU on disk and 3.11×
     on tmpfs. Paired CPU saved 0.97 and 11.18 ms respectively
     and RSS growth increased by 26.88 and 14.73 MiB. All Lisp
     pairs matched first FREEZE WAL and emitted zero repeat WAL.
     See `/var/tmp/pg-lisp-p14-mapped-wal-shadow.m3JQj8/defer-bench-summary.txt`.
     A follow-up used the validated mapping for the ordinary
     buffer verifier, with the read still checking the stored layout
     and LSN. In 24 trios, repeated and distinct alternating text
     used 2.95× and 2.89× C CPU on tmpfs, and 3.36× and 3.41× on
     disk. The proof did not improve both text variants on disk.
     See `/var/tmp/pg-lisp-p14-mapped-wal-shadow.m3JQj8/defer-proof-bench-summary.txt`.
     A thread CPU census on the backing filesystem measured
     1.71 ms for int4, 1.45 ms for int8, 2.05 ms for indexed
     ASCII127, and 17.83 ms for alternating text inside atomic
     durable-position control replacement during FREEZE. These
     bounds exclude the following CHECKPOINT and overlap the
     surrounding save timings. A 72-update fixed-slot probe
     reduced disk CPU from a median 16.33 to 1.93 ms, excluding
     real control serialization and WAL sync. The probe verified
     both slot generations and rejected a corrupt newer checksum.
     See `/var/tmp/pg-lisp-p14-mapped-wal-shadow.m3JQj8/control-census-summary.txt`.
     A disposable two-slot writer ran the existing serialization,
     synced WAL before syncing its slot, and left checkpoint
     publication unchanged. Across 24 trios, disk alternating text
     moved from 3.62× to 2.95× C CPU. Disk int4, int8 and indexed
     ASCII127 saved 2.11, 2.67 and 1.77 ms paired at 3.04×,
     3.34× and 3.08× C. Tmpfs alternating text still used 3.23×.
     The prototype reader selected the latest valid slot on immediate
     restart, recovered with a torn newer slot, and rejected corrupt
     WAL below the recorded durable frontier. Cold backup, copy and
     promotion consumers still require a persistent-format design.
     See `/var/tmp/pg-lisp-p14-mapped-wal-shadow.m3JQj8/control-frontier-bench-summary.txt`
     and `/var/tmp/pg-lisp-p14-mapped-wal-shadow.m3JQj8/control-frontier-startup.jsonl`.
     A second injected crash after startup rewrote canonical
     control preserved the recovered frontier. A subsequent
     startup rejected corruption below it. A hot physical base
     backup checkpointed beyond the frontier, restored and
     streamed in standby, and promoted with the expected rows.
     Its inventory contained only canonical control. See
     `/var/tmp/pg-lisp-p14-mapped-wal-shadow.m3JQj8/control-frontier-second-crash.jsonl`
     and `/var/tmp/pg-lisp-p14-mapped-wal-shadow.m3JQj8/control-frontier-backup.jsonl`.
     Thirty further trios combined mapping, checked-page reuse and
     the two-slot writer. Repeated and distinct alternating text
     saved 46.39 and 37.32 ms paired on disk and 15.13 and
     17.77 ms on tmpfs. The CPU ratios were 3.05× and 2.92×
     on disk, and 3.09× and 3.03× on tmpfs. All groups met
     3× RSS growth. The indexed controls still exceeded the
     CPU target in several groups. See
     `/var/tmp/pg-lisp-p14-mapped-wal-shadow.m3JQj8/defer-combined-bench-summary.txt`.
     Fifty fresh trios loaded the same combined code in a saved
     image before startup. Repeated and distinct alternating text
     saved 41.68 and 26.53 ms paired on disk and 24.18 and
     21.73 ms on tmpfs. The CPU ratios were 2.98× and 3.13×
     on disk, and 3.01× and 2.91× on tmpfs. Every group met
     3× RSS growth. On disk, indexed int4, int8 and ASCII127
     still used 3.14×, 3.46× and 3.34× C CPU. See
     `/var/tmp/pg-lisp-p14-mapped-wal-shadow.m3JQj8/defer-compiled-bench-summary.txt`.
     An eight-run clean-cache census used 512 and 2,048 slots on
     alternating external text, int4, int8 and indexed ASCII127.
     Every observed clean read supplied a private scratch page,
     hit no cached page and admitted no page at either capacity.
     See `/var/tmp/pg-lisp-p14-mapped-wal-shadow.m3JQj8/cache-census.jsonl`.
     Checkpoint snapshots, WAL resource parameters and logical
     base anchors now share one fixed-width uppercase hex encoder.
     The reviewed control images, including all eight checkpoint
     sizes and CRCs, matched the previous bytes. All 2,234 Rove
     tests passed. A 5,000-image isolated control serialization
     comparison used about 34.6 ms and 90.5 MB with the new
     encoder, compared with about 88 ms and 134.5 MB previously.
     Ten live allocation pairs saved 58–607 KiB in first FREEZE
     across external text, random bytea, indexed int4, int8 and
     ASCII127. Across 50 same-image CPU pairs on disk and tmpfs,
     group medians changed by −4.0% to +1.6%. All paired Lisp
     runs matched first-pass WAL and emitted zero repeat WAL.
     See `/var/tmp/pg-lisp-p14-uppercase-wal-hex-ab.ykxM9K/same-image-summary.txt`
     and `/var/tmp/pg-lisp-p14-uppercase-wal-hex-ab.ykxM9K/allocation-summary.txt`.
      The exact encoder revision `3234294a6bc` passed the local client
      and maintenance workflow, including segmented repeat FREEZE
      with zero WAL, and the dedicated resource-parameter crash test.
      The checkpoint snapshot fixture passed after committing its
      inserts before issuing CHECKPOINT. See
      `/var/tmp/pg-lisp-p14-uppercase-hex-local-workflow.oIL2Z5/`
      and `/var/tmp/pg-lisp-p14-hex-recovery-targeted.l53Eao/`.
      The separate follow-anchor suite reached a wire assertion
      that also failed on the parent revision.
      A 140-pair recheck of `3234294a6bc` measured 20 workload
      groups on disk and tmpfs. All groups met the RSS growth
      target at 0.42–2.16× C, and all 140 Lisp repeat freezes
      emitted zero WAL. Thirteen groups met the CPU target.
      Alternating external text used 3.42× C CPU on disk and
      3.28× on tmpfs, leaving gaps of 35.00 and 18.84 ms.
      The alternating indexed int4, int8 and ASCII127 disk
      cases missed by 5.09, 3.73 and 3.94 ms, respectively.
      See `/var/tmp/pg-lisp-p14-hex-device-recheck.nJy6b9/summary.txt`.
      A row-count sweep ran 108 more C/Lisp pairs on both devices
      with indexed int4, int8 and ASCII127 at 20,000, 80,000 and
      160,000 rows. All 36 groups met the RSS growth target at
      1.10–2.21× C. At 160,000 rows, alternating disk gaps were
      4.38 ms for int4, 10.74 ms for int8 and 4.02 ms for ASCII127.
      The matching middle-delete cases met the CPU target.
      At those six disk medians Lisp used less CHECKPOINT CPU
      than C. The remaining gap was in first FREEZE. All 108
      Lisp repeat freezes emitted zero WAL. See
      `/var/tmp/pg-lisp-p14-narrow-cpu-scaling.2PxwBE/summary.txt`.
      Inlining the line-pointer store in an isolated reap trial
      matched page bytes, visibility status and source immutability.
      The microbenchmark took 3–15% less CPU on int4, int8 and
      two varchar widths. In 60 same-image pairs across both delete
      layouts and devices, the combined FREEZE and CHECKPOINT
      change ranged from 10.9% lower to 8.6% higher. Alternating
      disk int4 and int8 moved in opposite directions, and disk
      random bytea used more CPU in both layouts. All pairs matched
      first-pass WAL and emitted zero repeat WAL. The trial stayed
      out of production. See
      `/var/tmp/pg-lisp-p14-reap-inline-ab.ssniMA/summary.txt`.
      A diagnostic census ran 40 instrumented and uninstrumented
      pairs. On disk, alternating 160,000-row indexed int4, int8
      and ASCII127 spent 3.60, 3.52 and 4.85 ms building compact
      reap pages. The respective inclusive B-tree cleanup times
      were 22.59, 28.41 and 6.80 ms. Maintenance WAL commit took
      22.23, 20.12 and 47.16 ms, and 163.61 ms for alternating
      external text. Inclusive timings overlap their callers.
      All pairs matched first-pass WAL and emitted zero repeat
      WAL. See
      `/var/tmp/pg-lisp-p14-narrow-freeze-census.4WkDLI/summary.txt`.
    In the current alternating external-value profiles, maintenance WAL
    commit accounted for 34 of 62 backend CPU samples for text and
    54 of 104 for random bytea during first FREEZE. WAL home apply
    accounted for 13 and 23 of those samples, respectively. During
    the preceding DELETE, repeated B-tree metapage reads accounted
    for 3 of 110 samples for text and 4 of 124 for random bytea.
    The measurements are inclusive and overlap their callers.
    All 28 profiled runs passed survivor and payload checks and emitted
    zero WAL on repeat FREEZE.
    See `/var/tmp/pg-lisp-p14-current-savepoint-freeze-profile-separated-load.d7GYr5/`.
    Reusing validated B-tree root metadata under the TOAST index
    writer lease cut DELETE allocation by 1.87–1.90 MiB on the four
    external text and bytea workload and layout combinations in a
    42-trio run. DELETE CPU for separate Lisp images moved in opposite
    directions on the two text layouts. All 84 Lisp repeats wrote zero
    WAL, and first-pass FREEZE and CHECKPOINT WAL volume matched
    between both Lisp images. The same-image toggle was added to
    distinguish the metadata effect from saved-image variation.
    See `/var/tmp/pg-lisp-p14-toast-prefix-workspace-root.mWL25I/`.
    In five same-image pairs per external layout, metadata reuse reduced
    DELETE allocation by 1.86–1.97 MiB and paired peak RSS by 1.04–3.48
    MiB. DELETE CPU changed from 5.3% lower to 1.0% higher. A separate
    same-image trial built fixed TOAST keys in their final buffer,
    sharing component encoding with singleton B-tree keys. DELETE
    allocation fell by 3.25 MiB on text and 6.54–6.56 MiB on bytea.
    DELETE CPU fell 1.2–6.5% and peak RSS changed by −3.37 to +3.18
    MiB. Int4, int8 and indexed ASCII127 holdouts had unchanged DELETE
    allocation to within 0.03 MiB. Both experiments matched first-pass
    WAL volume across all pairs, and all 200 repeat freezes wrote zero
    WAL. Rove checks cache reuse and relation mismatch, and compares
    packed keys with generic encoding at OID and int4 boundaries.
    See `/var/tmp/pg-lisp-p14-toast-prefix-workspace-same-image.dMPz79/`
    and `/var/tmp/pg-lisp-p14-toast-packed-chunk-keys.lYYSS0/`.
    Both changes together passed all 2,204 Rove tests, the TOAST DML
    script, scheduler and mandatory freeze, paired reloptions and
    threshold reload, and spill/LZ4 standby restart and promotion.
    See `/var/tmp/pg-lisp-p14-toast-prefix-key-final-functional.dc2MUX/`.
    The joint build passed 30 baseline, trial and C trios. DELETE
    allocation fell 5.18–5.21 MiB on external text and 8.40–8.43 MiB
    on random bytea. First FREEZE and CHECKPOINT WAL volume matched
    between both Lisp builds and all 60 Lisp repeats wrote zero WAL.
    Combined FREEZE and CHECKPOINT ranged from 1.89–5.52× C cluster
    CPU and 0.90–4.07× C peak RSS. The alternating indexed ASCII127
    case was a CPU outlier in this run, with unusually variable
    population CPU on both engines. Five fresh exact-commit pairs
    on each ASCII127 layout gave alternating DELETE CPU +4.2% and
    FREEZE CPU −11.0%, with the middle layout at +1.6% and +3.3%.
    The alternating CPU spike did not recur. See
    `/var/tmp/pg-lisp-p14-toast-prefix-key-combined.MJ05Ne/` and
    `/var/tmp/pg-lisp-p14-toast-final-ascii-recheck.qUjCVY/`.
    A fresh exact-commit qualification at `4bb8e9704b2` passed all 42
    cold C pairs over 14 groups. The runner verified live rows and
    indexed ASCII payloads. All 42 Lisp repeat FREEZE passes wrote
    zero WAL. Median combined FREEZE and CHECKPOINT cluster CPU was
    1.96–3.90× C and median peak RSS was 0.88–3.99× C. Nine groups
    met the CPU target, six met the RSS target, and five met both.
    In the narrow integer and unindexed ASCII groups, median peak
    RSS was already 106.6–107.3 MiB after INSERT and 110.3–117.4 MiB
    after DELETE. Later maintenance raised those medians by at most
    4.3 MiB, so reducing the maintenance peak alone cannot meet the
    narrow workload RSS target. See
    `/var/tmp/pg-lisp-p14-show-all-commit-current-qualification.ZoKgyS/`.
    A same-image screen moved conflict row-lock lookup keys off the heap
    and skipped key construction when the lock map was empty. Across
    15 alternating pairs, DELETE allocated 1.83–1.85 MiB less in every
    int4, int8, network and indexed or unindexed ASCII127 group. DELETE
    CPU ranged from −8.4% to +5.8%, with peak RSS changes from
    −7.18 to +1.57 MiB. All survivor checks passed and all 30 Lisp
    repeat FREEZE passes wrote zero WAL. CPU and RSS did not improve
    uniformly. See
    `/var/tmp/pg-lisp-p14-delete-row-lock-allocation-ab.DC4OLb/`.
    A second same-image run used five pairs for each of four middle
    layouts. DELETE saved 1.80–1.85 MiB on int4, int8 and indexed
    ASCII127 and 0.56 MiB on external text. Median DELETE CPU changed
    by −8.2%, −1.6%, −1.8% and +2.8% respectively. The three
    narrow workloads also reduced peak RSS through CHECKPOINT by
    0.17–7.27 MiB, while external text rose 0.24 MiB. All 40
    repeat FREEZE passes wrote zero WAL. See
    `/var/tmp/pg-lisp-p14-delete-row-lock-middle-ab.bbO82F/`.
    At `c9a7363d733`, the full 42-pair tmpfs comparison against C
    passed survivor, payload and index checks, and all 42 Lisp repeat
    FREEZE operations emitted zero WAL. Five of fourteen workload
    groups met both targets. Median cluster CPU for first FREEZE plus
    CHECKPOINT ranged from 1.61× to 3.83× C. Median peak RSS through
    CHECKPOINT, including INSERT and DELETE, ranged from 0.87× to
    4.04× C. Alternating external text had the highest CPU ratio.
    Alternating int8 had the highest RSS ratio. See
    `/var/tmp/pg-lisp-p14-row-lock-commit-qualification.C4hgeU/`.
   A REPL comparison of WAL page-cache lookups matched the current
   key results with zero allocation for packed integer keys on
   typical relation numbers. Preserving the existing key shape and
   keeping only read-side lookup keys on the stack also removed
   temporary allocation. The reloaded REPL made 500,000 calls
   through the current-page lookup with zero allocation. Across 36 pinned
   tmpfs pairs, external workloads allocated 0.54–1.13 MiB less
   during first FREEZE. CPU ranged from 7.3% lower to 26.1% higher,
   with opposing results for int4 and int8 across delete layouts.
   The largest relative CPU increase was 0.81 ms on middle-layout int4.
   Paired first-pass WAL matched, survivor checks passed, and all
   72 Lisp repeats wrote zero WAL. That trial left the reader
   unchanged. Logs are under
   `/var/tmp/pg-lisp-p14-stack-wal-lookup.59SKDr/`.
   The full-scale same-image rerun completed 42 pairs with identical
   measured WAL and zero WAL on all 84 repeat freezes. The read-key
   change saved 3.81–11.07 MiB of INSERT allocation in each indexed
   workload and changed unindexed ASCII127 by less than 0.05 MiB.
   DELETE and first FREEZE allocation changed by at most 0.10 MiB.
   Peak RSS fell in eleven groups and rose in three, with median
   paired changes from −11.66 to +9.76 MiB. First FREEZE plus
   CHECKPOINT CPU ranged from −23.4% to +10.0%. The largest CPU
   increases were 2.7 ms on alternating int8 and 5.3 ms on
   alternating network keys. See
   `/var/tmp/pg-lisp-p14-wal-read-key-ab.2gueMQ/`.
   In 40 follow-up pairs, both variants used the same INSERT and
   DELETE implementation before switching the reader just before
   FREEZE. Combined FREEZE and CHECKPOINT CPU changed by −3.5%
   to +6.1%, or −1.1 to +2.3 ms. Alternating int8 and network
   increased by 0.7 and 2.3 ms respectively. Measured WAL matched
   within every pair, and all 80 repeat freezes emitted zero WAL.
   The production change retains the stack key for its consistent
   savings in indexed population and its P13 peak RSS reduction.
   See `/var/tmp/pg-lisp-p14-wal-read-key-freeze-isolation.UA1h5C/`.
   Compact index keys in INSERT at `445e54137a2` saved
   2.93–2.98 MiB of setup allocation on indexed ASCII127 and
   6.49–6.59 MiB on the multi-index integer and network loads.
   The external bytea holdout allocated 0.65–0.69 MiB more.
   Measured WAL matched across 42 same-image pairs, and all 84
   repeat freezes emitted zero WAL. Paired peak RSS through
   CHECKPOINT ranged from 10.32 MiB lower to 3.11 MiB higher.
   Unindexed ASCII127 also showed lower peak RSS despite nearly
   identical allocation, so these peak differences include effects
   from the benchmark environment. Combined FREEZE and CHECKPOINT
   CPU ranged from 35.9 ms lower to 3.5 ms higher. See
   `/var/tmp/pg-lisp-p14-compact-index-keys-ab.U46LCL/`.
   The exact `445e54137a2` comparison against C passed all 42
   pairs, with zero WAL on all 42 Lisp repeat freezes. Five of
   fourteen groups met both targets. Median first FREEZE plus
   CHECKPOINT CPU ranged from 1.81× to 3.99× C. Median peak
   RSS through CHECKPOINT ranged from 0.86× to 3.83× C.
   Alternating external text and indexed ASCII127 exceeded the
   CPU target. The int4 and int8 groups met the CPU target in
   both layouts. See
   `/var/tmp/pg-lisp-p14-compact-key-commit-c.hQWFer/`.
   The seal census covered both delete layouts on 24,000-row
   external text and bytea and 80,000-row indexed ASCII127, int4,
   and int8. All ten survivor checks passed and all ten repeat
   freezes wrote zero WAL. All 368 measured seals used in-memory
   event spools, with no dirty-page spill or WAL-backed receipts.
   The largest individual spool was 3.01 MiB and the largest
   concurrent dirty set was 385 pages. Alternating external
   text accumulated 87.49 MiB across 69 spools and indexed
   ASCII127 accumulated 13.71 MiB across 11. Spool file writes
   cannot account for the extra write traffic in these runs.
   See `/var/tmp/pg-lisp-p14-wal-seal-owner-census-fixed.Rds5tP/`.
   A current-image phase profile matched 24 controlled tmpfs pairs
   at 6,000 rows. First-pass WAL was identical, every survivor check
   passed, and all 48 repeat freezes wrote zero WAL. For int4,
   int8 and network indexes, index cleanup accounted for 31–45%
   of first-FREEZE CPU, with 0.71–1.06 ms in the leaf scan itself.
   On external text and random bytea, maintenance WAL publication
   accounted for 46–51% of first-FREEZE CPU and its append and
   physical apply phases together accounted for 35–41%. The
   inclusive phase measurements overlap their callers. Logs are
   under `/var/tmp/pg-lisp-p14-current-freeze-phases.NQ5anJ/`.
   A plain leaf-entry shortcut matched the original classifier in
   768 mixed-page and 594 malformed-span checks across six vector
   representations. It also matched 128 complete rebuilt pages.
   At 6,000 rows, 48 pairs on the regular filesystem passed survivor
   checks and emitted identical first-pass WAL volumes. All 96 Lisp
   repeat freezes wrote zero WAL. First-FREEZE CPU ranged from
   10.6% lower to 6.2% higher, with opposing results for int4 and int8
   across deletion layouts. Peak RSS changed by −0.62 to +0.39 MiB.
   Logs are under `/var/tmp/pg-lisp-p14-leaf-validation.l8ThTu/`.
   At 80,000 rows, 36 more pairs covered repeated index cleanup
   on multi-index integers and network keys, shuffled integer
   indexes, and an unindexed ASCII127 control. Seven of the ten
   indexed medians improved by 2.5–8.8%, with the other three
   within 0.8%. Indexed peak RSS fell 0.45–5.44 MiB. The
   unindexed control's CPU moved in both directions. All survivor
   checks passed, first-pass WAL byte counts matched, and all 72
   Lisp repeat freezes wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-leaf-validation-scale.S0I13I/`.
   A census of main-heap write proposals found no eligible
   dead-slot-only pages in any alternating-delete case. In the
   80,000-row middle-delete cases it found 176 proposals on each
   integer width and 533 on network keys. Their page prefixes
   reached 928 and 324 bytes, respectively, above the current
   128-byte TOAST limit. Retaining those prefixes would use
   160–169 KiB in each workload before map overhead. The 6,000-row
   external cases had 18 and 21 eligible main-heap proposals.
   The census changes no publication behavior. Logs are under
   `/var/tmp/pg-lisp-p14-main-defer-census.VnIwZr/`.
   The main-heap deferral trial raises the per-page limit to
   1,024 bytes under the indexed heap's maintenance gate and keeps
   the existing shared 256 KiB and page-count bounds. In two live
   restart probes, readers saw a deferred 928-byte prefix before
   its home write. Crashes before and after index cleanup replayed
   the same page bytes. The heap returned exactly the expected
   2,000 rows and the index had 2,000 leaf entries. Each second
   FREEZE wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-deferred-main-recovery.vpSiAt/`.
   The 36 matched regular-filesystem benchmark groups showed
   that the trial saved 176 reads and 176 writes for each of int4
   and int8, and 533 of each for network middle deletions. The
   external text and bytea cases saved 18 and 21 of each. First
   FREEZE WAL bytes matched across the baseline and trial. Median
   CPU fell 2.9% for int4 and rose 2.5% for int8 and 4.7% for
   network, with about 1 MiB higher peak RSS in all three cases.
   Dropped the trial because the I/O savings did not yield a
   general CPU or RSS improvement. Reports are under
   `/var/tmp/pg-lisp-p14-deferred-main-heap.QMBK7B/`.
   A CPU profile of the restored image on tmpfs captured 65
   samples across the six 80,000-row indexed case/layout pairs.
   Index cleanup appeared in 36 samples across all three key
   families. The 6,000-row external cases still showed a large
   maintenance WAL share, including 9 of 21 and 11 of 23 random
   bytea samples. Each of the twelve fixture runs passed survivor
   and freeze checks, and all repeat freezes wrote zero WAL.
   The profiles had only 5–23 samples per run and the inclusive
   counts overlap. Logs are under
   `/var/tmp/pg-lisp-p14-scale-sprof.d9QdSA/`.
   A trial collected up to 32,768 dead TIDs before index cleanup
   and optionally published accepted index edits every 384 writes.
   At 80,000 rows, int4 and network used six index scans per
   deletion layout with the higher limit, down from twelve.
   The write limit triggered only on alternating network in that
   census. A forced four-write restart probe recovered 7,264 of
   8,000 leaf entries in the partially cleaned index and all
   8,000 in the second. The heap slot was still reserved and the
   survivor set was exact. A subsequent FREEZE left exactly
   4,000 entries in each index, and its repeat wrote zero WAL.
   Census and recovery logs are under
   `/var/tmp/pg-lisp-p14-index-watermark-counts.gbXtGP/` and
   `/var/tmp/pg-lisp-p14-index-watermark-recovery.B0tY6N/`.
   The initial regular-filesystem comparison completed 72 first
   freezes and 72 zero-WAL repeats. In the middle-delete layout,
   raising the limit alone reduced median CPU by 26.2% for int4,
   31.6% for int8, and 25.6% for network; their peak RSS medians
   rose 0.14–0.54 MiB. The two-sample alternating medians swung
   in different directions even on cases where the index write
   limit was never reached. The unchanged-code external text
   control varied by as much as 29.3%, so the initial timings
   need the independent repeat. Logs are under
   `/var/tmp/pg-lisp-p14-index-wal-bound.fBKhow/`.
   In five independently pinned alternating samples per index
   case, the higher cutoff alone reduced paired median CPU by
   18.4% for int4, 17.8% for int8, and 11.5% for network.
   The version with intermediate commits reduced it by 19.6%,
   20.6%, and 17.6%, respectively. Its paired peak RSS changed by
   −0.65, +0.80, and +0.23 MiB. Across all eight indexed groups,
   including shuffled bigint and both delete layouts, the version
   with intermediate commits reduced paired median CPU by
   17.6–41.9% and changed peak RSS by −0.65 to +1.27 MiB.
   Indexed medians remained at 4.42–8.03× C CPU and 2.76–4.71× C
   peak RSS. The ASCII and bytea CPU controls varied −1.9 to +3.9%.
   All 240 runs passed and all 180 Lisp repeat freezes wrote zero WAL.
   Reports are under
   `/var/tmp/pg-lisp-p14-index-watermark-recheck.otJxei/`.
   At 240,000 rows, intermediate commits with the larger batch
   reduced median network CPU by 40.5% for alternating deletes
   and 53.0% for middle deletes in two samples each. Peak RSS
   fell 7.87 and 7.28 MiB, and allocation fell 101.29 and 52.76
   MiB respectively. Raising the cutoff alone increased peak RSS
   9.47 MiB for alternating network. The alternating multi-index
   int4 holdout used 28.2% less CPU with a 2.50 MiB peak increase;
   its middle-delete layout used 38.5% less CPU with a 2.16 MiB
   peak increase. All 24 runs passed and all repeat freezes wrote
   zero WAL.
   Logs are under `/var/tmp/pg-lisp-p14-index-watermark-pressure.fDf1pq/`.
   The production defaults use 32,768 dead TIDs and publish
   accepted index writes at the heap's dirty-page watermark
   during the retryable scan. Publication runs after the per-page
   index writer gate is released. The exclusive retry keeps its final
   commit. The 35,000-delete fixture crosses the higher batch
   threshold. The combined unit suite and the live scheduler,
   crash, relation-option and LZ4 promotion fixtures passed.
   Logs are under
   `/var/tmp/pg-lisp-p14-index-watermark-qualification.H9RRGQ/`.
   A separate comparison of production builds against C covered
   20 case/layout/sample groups. First-FREEZE CPU fell 10.1–31.1%
   on all six indexed medians, with changes from −3.0% to +0.7%
   in the ASCII and random bytea controls. Indexed peak RSS
   changed by −2.21 to +1.23 MiB. The indexed workload medians
   remained at 5.07–7.79× C CPU and 2.74–3.98× peak RSS. First
   FREEZE generated less WAL in five indexed groups and 424,964
   more bytes in the alternating network group. All 60 fixture
   runs passed and all 40 Lisp repeat freezes wrote zero WAL.
   Logs are under
   `/var/tmp/pg-lisp-p14-index-watermark-exact.flLiNi/`.
   The production image with fused tuple flags and bounded refill cursors
   passed 36 pairs at 6,000 rows on the regular filesystem. First-FREEZE
   process CPU was 3.419–7.585× C. Including the following CHECKPOINT,
   cluster CPU was 1.419–3.683× C. Peak RSS was 1.770–4.875× C.
   External cases allocated 22.95–35.76 MiB on the first FREEZE,
   while other cases allocated 1.72–3.26 MiB. All 36 repeats wrote
   zero Lisp WAL. Logs are under
   `/var/tmp/pg-lisp-p12-heap-flags-milestone-recheck.zO8W8U/`.
   External bytea had the largest absolute first-pass gap, about
   86 ms of additional process CPU in both layouts. The Lisp process
   made 4,582–5,368 reads and 9,233–9,336 writes. C made two or
   three reads and 5,109–5,111 writes. The largest relative misses
   were the narrow multi-index cases, which used 4.64–5.18 ms of
   Lisp CPU versus 0.68–0.69 ms in C.
   The same run's phase peaks put pg-lisp at 66.5–66.6 MiB
   before fixture insertion. Insertion and deletion had already
   raised the int4 and int8 process peaks to 99.8–100.5 MiB
   before first FREEZE, which added no median peak for those
   cases. C's through-FREEZE integer peaks were 21.0–21.1 MiB,
   putting their 3× thresholds below the Lisp pre-insert peak.
   Lowering VACUUM allocation alone cannot close those RSS gaps.
   The current-image RAM-disk allocation profile verified all
   twelve setup fixtures. B-tree insertion accounted for
   48.9–55.5% of integer INSERT samples and 26.6–26.7% of
   network INSERT samples. External DELETE had a different
   hot path: decoding B-tree pages during TOAST prefix scans
   accounted for 40.7–42.1% of its allocation samples in both
   layouts. The prefix walker decodes whole internal pages
   before selecting child links. Logs are under
   `/var/tmp/pg-lisp-p14-current-setup-allocation-graph.h39q1Y/`.
   A REPL prefix-walker trial used packed key comparisons,
   retaining only selected downlinks and detached leaf results.
   All 1,900 comparisons matched the decoded walker, including
   empty and all-255 prefixes, unused slots, and a segmented
   posting. The posting check caught an initial attempt to
   decode the slot's raw flags. The revised trial uses the key
   field returned by the existing leaf-shape decoder. On a
   144-entry branch and leaf with four matches, three 4,000-call
   pairs put median CPU at 84.65 versus 70.94 ms and allocation
   at about 124 versus 2.3 MiB. PostgreSQL's external-value
   delete similarly uses an ordered index scan with the value
   ID as its only scan key. The initial prototype passed
   36 live pairs without exercising the segmented-posting
   decode path. External DELETE CPU fell 7.5–11.6%, and
   allocation fell 108–122 MiB. Peak RSS through first
   FREEZE was mixed. The corrected two-comparison prototype
   passed the same 36 pairs and reproduced the 108–122 MiB
   allocation reduction. External DELETE CPU fell 0.4–10.8%,
   with mixed peak RSS. The production candidate compares
   once per live slot and reuses the already decoded key
   for segmented leaf matches. The final implementation passed
   3,410 differential comparisons against the decoded walker,
   strict compilation, and focused Rove checks covering equal
   branch separators, short and all-255 prefixes, nonmatching
   corrupt slots, and detached segmented posting keys.
   Initial logs are under
   `/var/tmp/pg-lisp-p14-packed-prefix-walker-ab.xaZLfX/`.
   The corrected prototype logs are under
   `/var/tmp/pg-lisp-p14-packed-prefix-walker-corrected-ab.ES9Klw/`.
   The production walker passed all 36 same-image pairs.
   Median external DELETE CPU fell 20.6–27.2% and allocation
   fell 109–122 MiB. Peak RSS through first FREEZE was
   3.2–5.9 MiB lower for text, 1.0 MiB lower for middle-delete
   bytea, and 5.3 MiB higher for alternating bytea. First-pass
   WAL matched in every pair, and all 72 repeats wrote zero
   WAL. Logs are under
   `/var/tmp/pg-lisp-p14-packed-prefix-production-ab.43RQxb/`.
   The production prefix image also passed 36 pairs against C
   on the regular filesystem. First-FREEZE process CPU was
   3.406–7.467× C. Including the next CHECKPOINT, cluster CPU
   was 1.385–3.612×. Peak RSS was 1.817–4.891×, with both
   layouts of the two external cases within 3×. All 36 Lisp
   repeats wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-packed-prefix-c-matrix.w6u1qq/`.
   A standalone TOAST DML fixture exposed an indexed expression
   UPDATE that accepts a computed wide value. The same-image
   reproduction returned `UPDATE 1` with both the original and
   packed walkers. C rejected the update with SQLSTATE 54000.
   The isolation logs are under
   `/var/tmp/pg-lisp-p14-toast-inline-provenance-isolation.LCxcCs/`.
   The insertion trace showed a 20,003-byte uncompressed key
   absorbed into a posting under an older 245-byte compressed
   representation. The leaf rebuild now checks that the
   incoming key fits an empty page before merging or building
   postings. Existing compressed inputs are checked using their
   packed length. The trace is under
   `/var/tmp/pg-lisp-p14-toast-inline-provenance-key-trace.1Xm1vY/`.
   The guard passed strict compilation and the full TOAST DML
   fixture. The computed update now reports SQLSTATE 54000.
   The direct self-assignment and compressed-key cases still
   pass. Logs are under
   `/var/tmp/pg-lisp-p14-btree-oversized-key-qualified.u28TV0/`.
   A B-tree insertion census verified all twelve fixtures.
   The plain leaf path succeeded in 17,798–17,939 calls per
   indexed integer, network and text case, and in 29,887
   per random-bytea case. All 77–224 fallbacks per case
   came from insufficient contiguous space. None came from
   overlapping postings or segmented keys. Logs are under
   `/var/tmp/pg-lisp-p14-btree-insert-fallback-census.XxhbVo/`.
   The full-leaf census found compaction on 114 of 140 int4
   rebuilds and 166 of 202 int8 rebuilds per layout. Existing
   postings were present on 122 and 178 source pages. Network,
   external text, and external bytea compacted none of their
   99, 61, and 113 rebuilds per layout. A packed split would
   also cover those workloads. Logs are under
   `/var/tmp/pg-lisp-p14-btree-full-leaf-census.Qn8DlO/`.
   A REPL packed split trial handled full leaves with distinct
   plain singleton keys. It copied encoded items into both
   output pages, using the existing balancing and rightmost
   fill rules. All 54 page-pair and separator comparisons
   matched byte for byte, and source pages stayed unchanged.
   Across widths of 4, 8, 16, 127, 512 and 1,024 bytes, the
   isolated split took 49–67% less median CPU and allocated
   72–87% less. The live split trial exercises the existing
   WAL staging path and retains the decoded route for postings
   and duplicate-key compaction.
   The singleton trial passed 36 RAM-backed pairs. The packed
   path split 16–22 leaves per integer case, 99 for network,
   61 for external text, and 113 for external bytea. Median
   INSERT allocation fell 1.78–2.03 MiB for integers, 7.73–7.74
   MiB for network and 5.84–10.21 MiB for external values.
   INSERT CPU was within 1.8% in every case and peak RSS was
   mixed. All first-pass WAL volumes matched and all 72
   repeat vacuums wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-packed-singleton-split-ab.SLDQhp/`.
   A follow-up REPL variant copies existing postings intact when
   the new TID is outside their spans and no singleton group
   needs compaction. All 32 mixed-page split comparisons matched
   the decoded pages and separators. An insertion inside a
   posting's TID span still takes the existing path.
   The same split logic matched another 300 variable-width
   page comparisons. A separate fragmented-page check
   demonstrated that insufficient contiguous space can still
   allow a compacted single page. The candidate must require
   the complete packed size to exceed page capacity.
   The mixed-posting trial passed all 36 regular-filesystem
   pairs. Median INSERT allocation fell 2.96 MiB for int4,
   3.63 MiB for int8, 7.73–7.74 MiB for network, 5.91–5.92
   MiB for external text, and 10.28–10.29 MiB for random bytea.
   INSERT CPU on those cases changed by −2.77% to +0.42%.
   Peak RSS was mixed. The integrated path shares split-point
   selection and WAL staging with the decoded path. Logs are
   under `/var/tmp/pg-lisp-p14-packed-span-split-ab.Im9yUE/`.
   The integrated path passed strict compilation, four focused
   Rove tests, the paired 1,659-case SQL and binary-wire suite,
   and five live vacuum and recovery fixtures. An independent
   review compared 18 TIDs around adjacent postings and found
   matching pages and separators, decoded fallback on overlaps,
   and unchanged source pages. Logs are under
   `/var/tmp/pg-lisp-p14-packed-split-qualification.B24jon/`.
   The integrated path passed all 36 same-image pairs. It
   handled 26 int4, 36 int8, 99 network, 61 external-text,
   and 113 external-bytea splits per fixture. Median INSERT
   allocation fell 2.61–3.28 MiB on the integers, 7.09–7.11
   MiB on network, and 5.19–9.56 MiB on the external cases.
   INSERT CPU on those cases changed by −4.85% to +3.35%.
   Peak RSS was mixed. First-pass WAL matched in every pair,
   and all 72 repeats wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-packed-split-production-ab.goMQjO/`.
   The integrated path passed all 36 pairs against C on the
   regular filesystem. First-FREEZE process CPU was
   3.490–7.774× C, cluster CPU through CHECKPOINT was
   1.836–3.957×, and peak RSS was 1.799–4.931×. Both delete
   layouts of both external-value cases met 3× peak RSS.
   All 36 Lisp repeats wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-packed-split-c-matrix.Ynuhyf/`.
   A 36-pair RAM-disk holdout added indexed ASCII
   varchar(127) with distinct keys and with seventeen repeated
   keys. Instrumentation counted 316 packed splits on wide
   keys in each distinct run and 49 in each duplicate run.
   The distinct layout saved about 20.5 MiB of insertion
   allocation and 4.4–4.6 MiB of peak RSS, with 1.6–4.7%
   lower insertion CPU. Duplicate keys allocated 6.6 MiB less,
   with 4.7–5.2% higher insertion CPU and 20–29% higher first
   FREEZE CPU. Int4, int8, network and segmented text saved
   3.0–14.3 MiB allocation with insertion CPU between −4.3%
   and +1.0%. All survivor and payload checks passed, paired
   first FREEZE WAL matched, and all repeats wrote zero WAL.
   An 84-pair repeat on a second CPU reproduced the duplicate
   regression. Its insertion CPU rose 2.5–4.5% and first
   FREEZE CPU rose 28.8–29.2%. About 1.9–2.1 ms of the
   additional first FREEZE CPU was GC, and setup DELETE GC
   fell about 2.2 ms. Logs are under
   `/var/tmp/pg-lisp-p14-packed-split-wide-key-holdouts.SboX9K/`
   and `/var/tmp/pg-lisp-p14-packed-split-wide-key-repeat.lJynVQ/`.
   A 60-pair diagnostic with full GC before the timed FREEZE
   reduced the duplicate case's FREEZE difference to +5.6%
   for alternating deletes and −5.1% for middle deletes.
   The test also validated all 6,000 surviving TIDs in the
   physical varchar index. Logs are under
   `/var/tmp/pg-lisp-p14-packed-split-wide-key-pre-freeze-gc-index.FcZQjp/`.
   A typed byte comparator matched 204,800 comparisons
   of packed spans, including equal keys, unequal lengths
   and nonzero offsets. The matched-compilation trial passed
   60 pairs. Insertion CPU fell 3.6–5.9% for duplicate ASCII,
   1.0–2.2% for int4 and 1.7–1.9% for int8. Distinct ASCII
   rose 1.0–2.6%, and network and segmented text stayed
   within 0.9%. Allocation stayed within 0.09 MiB and peak
   RSS within 0.50 MiB. Paired first FREEZE WAL matched and
   repeats wrote zero WAL. The split now uses the typed
   comparator. Logs are under
   `/var/tmp/pg-lisp-p14-packed-split-packed-span-matched-ab.m668J9/`.
   The production comparator passed strict compilation,
   three focused Rove tests, 1,659 C comparisons, binary
   Bind and DataRow, and five live vacuum and crash-replay
   fixtures. In 60 same-image split-on/off pairs it saved
   about 20.5 MiB of insertion allocation and 4.4–4.6 MiB
   of peak RSS for distinct ASCII. Duplicate ASCII saved
   6.6 MiB allocation and changed insertion CPU by +2.4%
   and −2.5% across the two layouts. Duplicate first FREEZE
   still used 25.7–30.6% more CPU with ordinary GC. Survivor
   checks and WAL results matched. Logs are under
   `/var/tmp/pg-lisp-p14-packed-span-typed-qualification.rTdkB9/`
   and `/var/tmp/pg-lisp-p14-packed-split-packed-span-production-ab.XbgCdh/`.
   A trial that required strictly increasing keys fell back
   for adjacent postings with the same key. All 60 paired
   results and WAL checks passed. Duplicate ASCII first
   FREEZE CPU fell 12.6–18.6%, with insertion CPU within
   0.5%, but insertion allocation rose by 3.2 MiB.
   Int4 and int8 allocated 2.3 and 3.3 MiB more, and the
   int8 FREEZE changed by −22.8% and +30.9% across layouts.
   The production path keeps its existing posting checks.
   Logs are under
   `/var/tmp/pg-lisp-p14-packed-split-packed-split-strict-order-ab.pV1OPj/`.
   The production comparator passed 60 pairs against C on
   the regular filesystem. First FREEZE process CPU was
   3.535–9.238× C. Cluster CPU through CHECKPOINT was
   1.265–3.931× and met 3× in six of twelve groups. Peak
   RSS was 1.797–4.875×, with four external-value groups
   meeting 3×. Every Lisp repeat emitted zero WAL. Logs are
   under `/var/tmp/pg-lisp-p14-packed-span-typed-c-core7.dkbU40/`.
   A REPL-only encoder trial copied the retained certified
   gap spans directly for resident pages. It seeded the
   existing location checksum with the output LSN and
   hashed the original page tail, including the actual
   gap bytes. It matched 384 encoded pages at each of
   three gap sizes. The helper used 23–26% less CPU, or
   about 0.9 ms per 6,000 large-gap pages. The trial did
   not measure end-to-end publication and stays experimental.
   The live resident-gap encoder trial matched 320 direct
   cases, including nonzero bytes inside a certified gap.
   It passed 36 tmpfs benchmark pairs across indexed int4,
   int8 and network, unindexed ASCII127, and external text
   and bytea. First FREEZE WAL matched and all repeat passes
   wrote zero WAL. Bytea CPU fell 0.9–2.8% with 2.7–2.9 MiB
   lower peak RSS, while external text CPU changed by +5.2%
   and −1.6%. Indexed holdouts moved in both directions
   and allocation was flat. The production encoder stays
   on the existing path. Logs are under
   `/var/tmp/pg-lisp-p14-resident-gap-direct-ab.JJBHR1/`.
   A current-image first-FREEZE profile verified three
   samples per delete layout on six workloads. The
   external cases logged 110–224 samples per group.
   Read and write calls together accounted for 20.6–28.1%
   of their CPU samples. CRC32C accounted for 6.2–10.9%,
   and recursive EQUAL hashing accounted for 2.4–5.5%
   directly. Logs are under
   `/var/tmp/pg-lisp-p14-checkpoint-freeze-profile-refresh.oOLw0K/`.
   A location-checksum trial folded each 32-bit identity
   word into the CRC before its four table steps. All
   48,000 direct comparisons matched across main and
   visibility forks and legacy inputs wider than 32 bits.
   The helper ran about 32% faster in isolation. All 36
   tmpfs pairs matched results and first-FREEZE WAL, with
   zero repeat WAL. External text first-FREEZE CPU fell
   3.6–9.2%, while external bytea rose 1.5–6.5%. Allocation
   and peak RSS were flat. The existing checksum path stays
   in place. Logs are under
   `/var/tmp/pg-lisp-p14-wal-crc-word-prefix-ab.thJHrX/`.
   A custom hash for relation, fork and block reduced
   isolated EQUAL-table insert and lookup CPU by roughly
   half at 16–24,000 keys. The live trial used it for the
   shared dirty-page and contributor maps. All 42 tmpfs
   pairs matched survivors and first-FREEZE WAL, and all
   repeats wrote zero WAL. Alternating ASCII first-FREEZE
   CPU fell 8.9%, but int4 rose 2.4–5.2%, and other cases
   changed in both directions. The shared maps retain
   their existing hash tables. Logs are under
   `/var/tmp/pg-lisp-p14-wal-page-key-hash-ab.ptGAfW/`.
   A RAM-backed setup trial used a 24 MiB GC interval during
   INSERT and DELETE, then restored 32 MiB before VACUUM.
   All 36 pairs passed and peak RSS through first FREEZE
   fell 5.07–10.75 MiB. Middle-delete ASCII127 moved a
   1.44–1.48 ms collection into every measured first FREEZE;
   none of its baseline samples collected during FREEZE.
   The server defaults stayed as they were. Logs are under
   `/var/tmp/pg-lisp-p14-packed-split-populate-gc24-ab.CMLVvD/`.
   A page-local trial cached only successful prune decisions
   for a matching pair of full transaction IDs. All 36 pairs
   passed. First-FREEZE CPU fell 5.7% for alternating bytea,
   rose 2.3% for middle-delete bytea, and rose 26.4% for
   alternating int8. Allocation was flat. The trial stayed out
   of production. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-prunable-pair-locked-reader-ab.zxHFUq/`.
   A RAM-backed timing pass separated the current publication
   stages for all twelve case/layout combinations. On external
   bytea, first FREEZE used 111–116 ms of process CPU, with
   56–57 ms inside maintenance publication. Applying page
   spools accounted for 23–24 ms, appending page records for
   18–19 ms, and sealing for 6–7 ms. Page-image encoding was
   10–11 ms within append. External text showed the same order
   of costs, with 12–14 ms in apply and 10–12 ms in append.
   The timers are inclusive and include measurement overhead.
   Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-publication-phase-census.NHjKHJ/`.
   A read-only census measured contiguous writes of up to 16 pages
   using the actual first-FREEZE WAL spans. Reordering within a
   record by relation, fork and block reduced no run counts in
   the twelve case/layout combinations. Alternating external
   bytea had 9,230 spans and 3,416 runs, while middle-delete
   bytea had 9,147 spans and 591 runs. External text had 6,150
   spans and 397 runs, and 4,603 spans and 301 runs respectively.
   There were no duplicate locations within a record. Logs are
   under `/var/tmp/pg-lisp-p14-record-reorder-write-validated-census.sMm41L/`.
   A posting-rebuild census found 847 and 1,041 partially surviving
   postings for alternating-delete int4 and int8. Middle-delete
   int4 and int8 had 88 and 77. The full posting-leaf rebuild, including
   the probe, took 0.44–0.72 ms in the four runs. The ASCII127,
   network, segmented text, and external bytea holdouts made no
   posting-leaf rebuilds. The measurements do not support adding
   a second direct posting writer for this workload. Logs are under
   `/var/tmp/pg-lisp-p14-partial-posting-validated-census.PKpALq/`.
   A follow-up checked whether the relation writer repeats the
   checksum already verified by the primary WAL record reader.
   The default benchmark cluster has no qualified page-checksum
   version, and the probe saw zero qualifying writes in all six
   instrumented runs. The 42-pair timing trial therefore did not
   exercise the proposed change. First-pass WAL matched and all
   84 repeats wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-primary-proven-apply-check-ab.n6wsap/`
   and `/var/tmp/pg-lisp-p14-primary-proven-apply-qualification.Kb62ml/`.
   A shadow trial kept the encoder's stamped, private page through
   apply for compact images with at most 1,024 retained bytes.
   The WAL preflight and record validation stayed active. The
   retained pages matched the reconstructed pages byte for byte
   on all fourteen workload and layout combinations. This covered
   6,003 and 6,100 writes in the two bytea layouts, 3,066 in
   middle-delete text, and 783 in middle-delete segmented text.
   At most 384 page buffers were retained. Logs are under
   `/var/tmp/pg-lisp-p14-retained-stamped-gap-shadow.Z0ZjvA/`.
   In 42 alternating same-image pairs, using the retained pages
   for primary apply changed first-FREEZE CPU by +2.8% and
   −1.4% on the bytea layouts and +4.7% on middle-delete text.
   The bytea cases allocated about 3.5 MiB more during FREEZE.
   First-pass WAL matched and all 84 repeats wrote zero WAL.
   The retained-page path stays experimental. Logs are under
   `/var/tmp/pg-lisp-p14-retained-stamped-gap-ab.b1t0XQ/`.
   The compact-record checksum trial advanced the CRC across the
   omitted zeros using precomputed state transitions. The reader
   trial matched 1,200 constructed records and their corrupted
   variants. Its large-gap branch avoided reconstructing 12,006 and
   12,200 images on the two external bytea layouts, and 6,132 on
   middle-delete text. Across 42 tmpfs pairs, bytea first-FREEZE
   CPU fell 2.5–5.0% and middle-delete text fell 4.8%.
   Logs are under `/var/tmp/pg-lisp-p14-encoded-large-gap-crc-ab.9b11iu/`
   and `/var/tmp/pg-lisp-p14-encoded-large-gap-crc-coverage.pxPZN5/`.
   The corresponding writer verified the resident zero gap, copied
   the stored spans, and stamped the encoded image. A separate
   1,200-case comparison matched the original encoder byte for byte,
   including its fallback when a certified gap contained a nonzero
   byte. In the 42-pair native tmpfs roundtrip, bytea CPU fell
   5.0–9.6%, middle-delete text fell 3.9%, and middle-delete
   segmented text fell 6.1%. In another 42 pairs on the regular
   filesystem, bytea fell 1.8–5.5% and middle-delete text fell 7.6%.
   Middle-delete int4 rose 7.3% and segmented text rose 4.6% there.
   First-pass WAL matched and all 168 repeat freezes wrote zero WAL.
   Logs are under
   `/var/tmp/pg-lisp-p14-encoded-large-gap-native-roundtrip-ab.3tkIrS/`
   and `/var/tmp/pg-lisp-p14-encoded-large-gap-native-disk-ab.5Uifdj/`.
   The gap histogram showed that images retaining at most 128 bytes
   accounted for 18,000 of 18,009 compact checksum calls in alternating
   external bytea and 18,168 of 18,300 in middle-delete bytea. They
   accounted for 9,087 of 9,198 in middle-delete external text and
   2,346 of 2,349 in middle-delete segmented text. The implementation
   uses one transform per aligned gap in that range and retains
   the full-page checksum for other gaps, custom CRC tables, and
   decoded images. An independent scalar differential comparison
   passed all 1,431 valid gap and lower-offset combinations.
   The histogram is under
   `/var/tmp/pg-lisp-p14-encoded-large-gap-size-histogram.zVvC2e/`.
   Strict compilation, 54 WAL and CRC Rove tests, 1,659 C comparisons,
   paired relation options and reload, scheduler recovery, and LZ4
   standby restart and promotion passed on the production image.
   The production C comparison completed 60 fresh pairs and all
   60 Lisp repeats wrote zero WAL. First-FREEZE CPU ranged from
   3.735× to 8.695× C. Including CHECKPOINT, cluster CPU ranged
   from 1.742× to 3.616× and six of twelve medians met 3×.
   Four peak RSS medians met 3× and ratios ranged from 1.815×
   to 4.911×. Logs are under
   `/var/tmp/pg-lisp-p14-compact-gap-crc-final-qualification.dfTuRB/`
   and `/var/tmp/pg-lisp-p14-compact-gap-crc-final-c.5zDjju/`.
   In 42 regular-filesystem pairs on the production image, external
   bytea first-FREEZE CPU fell 8.3% on alternating deletes and rose
   0.8% on middle deletes. Middle-delete external and segmented text
   fell 7.4% and 3.1%, respectively. The bytea cases allocated
   0.27–0.35 MiB less. First-pass WAL matched and all 84 repeats
   wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-compact-gap-crc-final-disk-ab.xwYIcp/`.
   A seven-pair recheck on one saved image did not reproduce the
   middle-delete ASCII regression. Its CPU median fell 1.7% and
   it never used the compact checksum. Middle-delete int4 and int8
   changed +0.4% and +1.5%, respectively, with 21 and 33 compact
   checksums per run. Allocation and peak RSS were effectively
   flat in all three groups. Logs are under
   `/var/tmp/pg-lisp-p14-compact-gap-crc-inline-controls.YomgWy/`.
   A final 42-pair tmpfs comparison selected the CRC path at server
   startup in both arms. External bytea first-FREEZE CPU fell
   6.2–6.8%, with 0.30–0.37 MiB less allocation. Middle-delete
   external text fell 2.0% and middle-delete segmented text fell
   24.4%. Alternating external text rose 4.7%, and the inline
   controls moved in both directions. First-pass WAL matched
   and all 84 repeats wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-compact-gap-crc-fair-ab.bwe9JI/`.
   A read-window shadow checked whether unrelated storage writes
   discard usable read-ahead pages during first FREEZE. Across
   fourteen workload and deletion-layout runs it found 46 reads
   within a window invalidated by the shared generation. Each
   cached page matched the actual reread byte for byte. External
   bytea accounted for 15 such reads per layout, external text
   seven, and segmented text one. The integer, network and
   ASCII127 runs had none. Finer invalidation offers little
   headroom on this matrix. Logs are under
   `/var/tmp/pg-lisp-p14-window-stale-read-census.ZNImOC/`.
   A TOAST-only deferred-write pilot used the validated primary
   apply page and checked its zero tail in bulk. It bounded the
   prefix map at 256 KiB and only admitted blocks inside the
   known existing extent of each disposable relation. It avoided
   3,000 intermediate writes and rereads per bytea layout and
   1,500 on middle-delete external text. All twelve pairs passed.
   Every retained prefix had a successor before CHECKPOINT.
   Logs are under
   `/var/tmp/pg-lisp-p14-toast-deferred-bounded-proof.bBvJBm/`.
   A 42-triplet tmpfs comparison measured the original path,
   write-through with prefix reads, and deferred writes with
   prefix reads. First-FREEZE CPU with write-through prefix reads
   fell 4.6–4.9% on bytea and 2.3% on middle-delete text.
   Deferring writes then saved a further 2.8–8.5% on bytea and
   4.1% on middle-delete text. The three groups saved 3,000,
   3,000 and 1,500 reads and the same number of writes. Other
   groups had no I/O savings and varied in CPU. Bytea allocation
   and peak RSS changed by at most 0.05 and 0.70 MiB, respectively.
   First-pass WAL matched and all 126 repeat freezes wrote zero WAL.
   Logs are under
   `/var/tmp/pg-lisp-p14-toast-deferred-three-arm-tmpfs.fQ3Y7D/`.
   A one-block prototype checked both the handle and compatibility
   readers against the same stamped LP_DEAD page, while a physical
   read still returned the pre-prune image. A forced checkpoint
   materialized the prefix without changing the held read buffer.
   Two other runs kept the prefix through the index terminal and
   verified both logical readers before heap reuse. In separate
   immediate-stop fixtures, recovery restored the exact prefix
   and zero-filled tail at both the prune and post-index boundaries.
   Surviving bytea rows matched before and after the retry. Logs are
   under `/var/tmp/pg-lisp-p14-toast-one-block-checkpoint-proof.JXWvkj/`
   and `/var/tmp/pg-lisp-p14-toast-one-block-redo-final.vtior3/`.
   In 24 regular-filesystem triplets the deferred prototype
   reduced first-FREEZE CPU by 8.7% and 7.0% on the bytea
   layouts and 8.6% on middle-delete text. Relative to the
   write-through prefix arm, the reductions were 5.5%, 4.3%
   and 5.4%, respectively. The same 3,000, 3,000 and 1,500
   reads and writes were avoided. Those three groups changed
   allocation by at most 0.04 MiB and peak RSS by at most
   0.14 MiB. All 72 repeat freezes wrote zero WAL and first-pass
   WAL volumes matched. Logs are under
   `/var/tmp/pg-lisp-p14-toast-deferred-three-arm-disk.vP62GU/`.
   At the successor write, an injected eight-byte write left the
   deferred prefix owned while the primary reported an error.
   Restart replay restored the exact full successor page and
   surviving rows. A separate autovacuum job stopped at the
   prune/index boundary, materialized the page during unwind,
   and released relation maintenance ownership. A held pre-prune
   read preserved its original bytes through the successor while
   its clean-read witness became stale. Logs are under
   `/var/tmp/pg-lisp-p14-toast-one-block-partial-successor-proof.oN5FI0/`,
   `/var/tmp/pg-lisp-p14-toast-one-block-cancellation-proof.CkoTIy/`
   and `/var/tmp/pg-lisp-p14-toast-retained-reader-final.8yGJ52/`.
   The production path owns stamped prefixes only during the locked
   TOAST maintenance pass and only for the durable maintenance spool.
   It caps retained entries and bytes, and logical buffer reads see
   the retained image. Checkpoint (including the backup checkpoint),
   reset, forget, storage-incarnation change, and cancellation settle
   retained pages while the matching storage identity is still active.
   An incomplete successor write leaves the durable record for redo.
   The production lifecycle probe covered a held reader through
   checkpoint, scheduler cancellation, both crash boundaries, and a
   partial successor write followed by restart. Logs are under
   `/var/tmp/pg-lisp-p14-deferred-toast-production-lifecycle.QpaeeE/`.
   The Linux autovacuum qualification also exercises both crash
   boundaries and compares the recovered home page byte for byte.
   Across 42 regular-filesystem A/B pairs, deferral reduced median
   first-FREEZE CPU by 8.1% and 10.4% on the bytea layouts and 6.0%
   on middle-delete external text. Each group avoided the same
   3,000, 3,000 and 1,500 reads and writes as the prototype.
   In 42 tmpfs pairs the corresponding CPU reductions were 6.1%,
   11.7% and 11.9%. Noneligible controls had no I/O savings and CPU
   results varied. Logs are under
   `/var/tmp/pg-lisp-p14-deferred-toast-production-disk-ab.N6GTwv/`
   and `/var/tmp/pg-lisp-p14-deferred-toast-production-checked-ram-ab.oaWNOR/`.
   The 60 paired C runs gave median foreground CPU of 3.33–8.22×
   across the 12 workload/layout groups. Total cluster CPU through
   the following CHECKPOINT was 1.37–3.83× (7/12 within 3×), and
   peak RSS was 1.76–4.88× (4/12 within 3×). Logs are under
   `/var/tmp/pg-lisp-p14-deferred-toast-production-c.foRqur/`.
   A production-image tmpfs profile checked three runs per layout
   for each of the six cases. In the 18,000-row external cases,
   each group yielded 99–200 CPU samples. Reads and writes together
   took 21–29% of those samples, checksum work took 7–11%, and
   EQUAL hash lookup and hashing took 2–7%. The indexed inline and
   network profiles used 80,000 rows and yielded 23–63 samples per
   group. Index vacuum was the largest sampled phase in all six
   groups. The ASCII127 profiles yielded 16–22 samples per group.
   All 36 first and repeat freezes passed the benchmark's result
   checks, and all repeats wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-production-post-deferral-profile.e1vGOl/`.
   A same-image trial shared immutable WAL contributor-list tails.
   The production consumers only read the values and the trial
   avoided 32 MB of copying per 500,000 repeated synthetic updates.
   In 60 regular-filesystem pairs, INSERT allocated 2.37–2.45 MiB
   less on the three indexed inline cases, 1.08–1.56 MiB less on
   external cases, and changed little on unindexed ASCII127. Across
   all twelve groups, median first-FREEZE CPU ranged from 4.8% lower
   to 5.2% higher, with up to 3.55 MiB higher peak RSS. Alternating
   bytea DELETE used 8.0% more CPU. Survivor checks and paired WAL
   matched, and all 120 repeats wrote zero WAL. The current writer
   still copies contributor lists. Logs are under
   `/var/tmp/pg-lisp-p14-contributor-sharing-ab.Pe8vjh/`.
   A bounded vector trial projected the sealed dead-TID block map
   for dense index cleanup batches. It retained the original map
   and preserved inline and bitmap offset tests. All 200,000 REPL
   membership checks matched, including holes, misses, and near-limit
   block numbers. In 60 regular-filesystem pairs with all inlined
   membership callers recompiled on both arms, the trial reached
   every indexed case and left the unindexed ASCII control out.
   Median first-FREEZE CPU ranged from 3.6% lower to 8.1% higher,
   with alternating int4 the largest increase. All result checks
   passed, WAL volumes matched, and all 120 repeat freezes wrote
   zero WAL. The current index cleanup keeps its block map. Logs are
   under `/var/tmp/pg-lisp-p14-dense-dead-blocks-checked-ab.Agl6Fs/`.
   C's visibility-map setter marks its buffer dirty only on a flag
   change. A twelve-run Lisp census found no unchanged flag sets in
   this FREEZE matrix. It observed 88–6,043 existing-map updates per
   workload and layout. All survivors matched and every repeat wrote
   zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-visibilitymap-equal-status-census.bW697u/`.
   A visibility-map trial edited a private recycled page and handed
   it to WAL, saving a copy when the previous image was borrowed.
   The REPL verified that a held reader kept its old bytes and
   that a read failure returned the private buffer to the pool.
   Across 60 regular-filesystem pairs, both int4 and int8 layouts
   used 1.6–6.7% less first-FREEZE CPU while alternating ASCII127
   used 4.3% more. A 36-pair tmpfs repeat compared directly with
   the original writer. Integer CPU fell 0.8–2.9% across both
   widths and layouts. Other groups moved in both directions and
   peak RSS rose as much as 4.3 MiB. All 96 pairs verified survivors
   and paired WAL volumes, and all 192 repeat freezes wrote zero WAL.
   Logs are under
   `/var/tmp/pg-lisp-p14-visibilitymap-recycle-ab.9v8wmp/`
   and `/var/tmp/pg-lisp-p14-visibilitymap-recycle-original-ab.5lMJRp/`.
   A follow-up reserved a recycled page only after borrowing a
   source other than the caller's workspace. The REPL again
   preserved the held version. Across 36 tmpfs pairs it did
   not reproduce the improvement on both integer widths and
   layouts. Peak RSS rose up to 4.2 MiB. All result checks and
   paired WAL volumes matched, and all 72 repeats wrote zero
   WAL. The current visibility writer keeps the workspace path.
   Logs are under
   `/var/tmp/pg-lisp-p14-visibilitymap-recycle-borrowed-ab.2kasjg/`.
   The legacy restart fixture now clears the failed process's WAL
   state before modeling cold storage rotation. The fault cases
   still assert that the live process stays poisoned. The targeted
   legacy run passed 155 checks across restart, relation-wait
   cleanup and chunked-catalog recovery.
   The full legacy suite now passes all 163 cases and 1,177 checks.
   The repaired fixtures force a sort spill, accept the current
   ANALYZE reader arguments, use catalog entries for planner and
   transaction tests, and exercise duplicate-index LIMIT against a
   real heap page. VACUUM checks index deletion at the dead-TID store
   boundary and resets process-local state in simulated restarts.
   A C probe with an explicit UTC baseline verified why the
   session-setting fixture sends its initial SET separately.
   Logs are under `/var/tmp/pg-lisp-legacy-c-transaction-probe.jYBWa5/`.
   The combined-unit Rove worker exit reproduced in the two-waiter
   referenced-key upgrade test. Its first waiter can detect the cycle
   and get 40P01, as in C's first-detector rule. The fixture now
   releases the victim's grant as transaction abort would and checks
   that exactly one waiter gets 40P01 and the survivor acquires the
   exclusive lock. Both focused key-lock tests passed.
   The OID8 heap-width assertion now matches C's eight-byte width
   and alignment, and the focused layout and deformation checks pass.
   With the Rove reporter's output suppressed and its result tree
   inspected separately, the broad Rove run reached its summary
   and reported 17 failing tests. After repairing those fixtures, a
   standalone Rove run passed all 2,170 tests. The repaired assertions
   cover declared type OIDs and emitted bytes on the wire, written WAL
   position, stored routine bindings, and maintenance admission with a
   registered catalog. The combined ASDF gate also passed after giving
   the heap-deformation and hash-partition assertions string descriptions
   accepted by the default Rove reporter. Its legacy stage repeated
   163 cases and 1,177 checks with zero failures.
   The failure names are under
   `/var/tmp/pg-lisp-p12-p14-rove-failure-inventory.dQOqlk/`.
   A read-only census checked the zero gap of every compacted proposal
   and recorded the first successful publication per page. In both
   deletion layouts, 3,000 random-bytea TOAST pages had only dead
   or unused slots and retained 120,000 image bytes in total, versus
   24,576,000 bytes for full pages. Middle-delete external text had
   1,500 such pages and retained 60,000 bytes. Alternating external
   text retained live chunks on every compacted page. All eight
   fixtures passed freeze, survivor and repeat checks. Logs are under
   `/var/tmp/pg-lisp-p14-packed-first-prune-census.3CcPiL/`.
   A REPL codec reconstructed the complete pages into nonzero scratch.
   In seven runs over 3,000 synthetic 40-byte images, copying into
   provisioned full-page vectors and reading back took 2.84 ms
   median CPU. Packing and restoring took 0.84 ms and allocated
   about 192 KiB. At 3,696 retained bytes, packing and restoring
   took 5.13 ms versus 2.75 ms with the provisioned vectors.
   These timings exclude publication, checksums and filesystem I/O.
   A follow-up tracked references with at most 1,024 retained bytes
   through the existing WAL publication lifecycle. Random bytea
   created 6,003–6,100 eligible references across prune and reap.
   No eligible reference spilled, and at most 384 lived at once,
   or 3 MiB as full pages versus 15 KiB of packed image bytes.
   Middle-delete text reached the same peak. All eight fixtures
   passed, and no tracked reference remained at completion.
   Logs are under
   `/var/tmp/pg-lisp-p14-packed-dirty-lifetime-census.UHBugL/`.
   The existing vacuum WAL address establishes that the record is
   durable in the current incarnation and timeline. It still needs
   the source page's LSN and checksum to establish page identity,
   so the address alone cannot replace reading the current page.
   A REPL checksum trial advanced CRC32C over certified zero gaps
   using a 132 KiB lookup table. It matched 124 page/address cases.
   Median CPU for 10,000 checks fell from 2.62 to 0.74 ms for
   an 8,152-byte gap and from 2.59 to 1.66 ms for a 4,496-byte gap.
   Smaller gaps were slower. Even the largest isolated saving
   accounts for only about 1.1 ms across 6,000 checks.
   A shadow read probe retained the already-stamped prefix after
   each eligible single-page write and invalidated it on later
   writes to that block. It reconstructed the full 8 KiB page
   and checked it against actual clean reads. It found 3,000
   and 3,021 matches for the two bytea layouts, 1,518 for
   middle-delete text, and 12 for middle-delete indexed int4.
   There were no mismatches. Bytea retained at most 120,000
   prefix bytes, and middle-delete text at most 60,000.
   All eight fixtures passed with the real storage reads in place.
   Logs are under `/var/tmp/pg-lisp-p14-packed-prune-read-shadow.7DRaNG/`.
   An isolated timing trial reused those prefixes for reads while
   keeping the existing write-through and checksum verification.
   All 36 pairs passed. It avoided 3,000–3,021 reads for external
   bytea and 1,518 for middle-delete external text. First-pass
   bytea CPU fell 5.63–5.82% and middle-delete text fell 3.06%.
   Alternating bytea peak RSS was 3.79 MiB higher, with the
   same difference already present before VACUUM. Both arms
   grew by 2,020 KiB during VACUUM. Inline controls
   were mixed. First-pass WAL matched and all 72 repeats wrote
   zero WAL. This trial did not cover concurrent writers or
   relation replacement. Logs are under
   `/var/tmp/pg-lisp-p14-packed-prune-read-shadow-timing.uqVLSz/`.
   The roughly 6 ms bytea saving covers about 14% of the CPU
   gap to 3× C. A production scan cache would require insertion
   and invalidation under the storage lock. Deferring the first
   home write would also require WAL publication to hold the
   durable predecessor readable until writeback or durable
   supersession, including across cancellation and checkpoints.
   C marks the shared buffer dirty in both
   `heap_page_prune_and_freeze` and `lazy_vacuum_heap_page`.
   Both phases can update the same buffered page before it
   reaches disk. Pg-lisp applies and retires each durable
   publication in FIFO order. Delaying a write therefore
   requires a visible, bounded page owner that can outlive
   the original publication and still be drained at a
   checkpoint or storage-identity boundary.
   A regular-filesystem observer ran all twelve case/layout
   combinations with write-through intact. Every captured
   prune prefix was subsequently replaced by a single write
   of an empty page on the same block, with no prefixes
   outstanding at the end. There were 3,000 and 3,021 such
   chains in the external bytea layouts, 1,518 in middle-delete
   external text, 12 each in middle-delete int4 and int8,
   and 40 in middle-delete network. ASCII127 and the other
   alternating workloads produced none. The observer saw
   one clean read per chain.
   Logs are under
   `/var/tmp/pg-lisp-p14-packed-prune-successor-census.ZofbpA/`.
   Timing the existing locked write path in three fresh runs
   per external case and layout gave clock-adjusted medians
   of 4.85 and 4.92 ms for eligible bytea writes and 2.48 ms
   for middle-delete text. The bytea write cost plus the
   earlier read saving is about 11 ms before the cost of
   maintaining a deferred owner, against a 42 ms CPU gap.
   The test kept all writes and passed all twelve runs.
   Logs are under
   `/var/tmp/pg-lisp-p14-packed-prune-write-cost.NZeR4w/`.
   A disposable one-pair-per-case pilot deferred the
   intermediate writes and served reads from the stamped
   prefixes. All twelve pairs verified survivors and freeze
   state, matched first-pass WAL, and all 24 repeats wrote
   zero WAL. The bytea layouts each saved about 3,000 reads
   and 3,000 writes. Middle-delete text saved 1,518 of each.
   No deferred image remained at checkpoint. Measured
   first-pass CPU fell 1.2% and 6.4% on the bytea layouts
   and 2.7% on middle-delete text. The ASCII127 controls
   changed by 13–39% despite identical read and write counts,
   so these single pairs establish the I/O savings and leave
   CPU gains unverified. Logs are under
   `/var/tmp/pg-lisp-p14-packed-prune-deferred-trial.60uZfr/`.
   A REPL restore trial cleared only the portions of a new WAL
   image gap that were outside the previous scratch gap. All
   ten full-page comparisons matched, including disjoint gaps
   and nonzero initial scratch. In five 100,000-restore pairs,
   median CPU fell from 19.73 to 1.87 ms for a repeated near-full
   gap and from 17.91 to 5.97 ms for varying large gaps. Disjoint
   small gaps stayed at about 8.15 ms. The best isolated saving
   amounts to about 1.1 ms over 6,000 restores. The trial stayed
   out of the WAL scratch path.
   A same-image GC comparison used 16 MiB during insert and delete,
   then restored 32 MiB before first FREEZE. All 36 regular-filesystem
   pairs passed. Peak RSS through first FREEZE fell 8.13–19.24 MiB.
   First-pass CPU fell in the six int4, int8 and ASCII127 groups
   and rose 1.68–19.70% in the external and network groups.
   First-pass WAL matched and all 72 repeat operations wrote zero WAL.
   The production runtime interval is unchanged. Logs are under
   `/var/tmp/pg-lisp-p14-populate-gc-phase-ab.GoUtNB/`.
   In-place compaction of private pages whose line pointers were all
   dead matched the ordinary compactor byte-for-byte in 12 REPL
   fixtures. The 36 regular-filesystem pairs passed with matching
   first-pass WAL and zero WAL in all 72 repeats. Alternating
   external bytea CPU rose 4.08% and middle-delete bytea fell 2.25%.
   External text and the inline and indexed controls were mixed.
   Median peak RSS moved by at most 0.36 MiB. The existing compactor
   remains in production. Logs are under
   `/var/tmp/pg-lisp-p14-compact-all-dead-vacuum-ab.tmHmDH/`.
   The production build with the heap refill and header changes
   passed 36 pairs at 6,000 rows on the regular filesystem.
   First-FREEZE process CPU was 3.50–7.90× C. Including the
   following CHECKPOINT, cluster CPU was 1.41–3.94× C. Median
   peak RSS was 1.76–4.84× C. External cases allocated
   23.0–35.8 MiB during first FREEZE, and the other cases
   allocated 1.7–3.3 MiB. All 36 repeats wrote zero Lisp WAL.
   Logs are under
   `/var/tmp/pg-lisp-p14-heap-layout-vacuum-production-recheck.yCpj9F/`.
   A current-worktree recheck passed strict compilation, all 360 measured
   phases, five VACUUM and recovery fixtures, and paired binary checks.
   All 36 repeat freezes wrote zero Lisp WAL. First-FREEZE CPU ranged
   from 2.99–7.35× C and peak RSS from 1.78–4.83×. Including CHECKPOINT,
   cluster CPU ranged from 1.15–3.71×. Logs are under
   `/var/tmp/pg-lisp-p14-current-milestone-recheck.QXgqR4/`.
   A fresh profiler run passed the first and repeat FREEZE checks for
   24 workloads across both deletion layouts. All repeats wrote zero
   WAL. The profiler captured only 0–5 CPU samples per inline or indexed
   run, so those results cannot resolve the scan and WAL publication
   costs. External bytea yielded 112 samples across four runs. Logs are
   under `/var/tmp/pg-lisp-p14-current-freeze-cpu-profile.C3x07X/`.
   Scoped CPU timers passed the same 24 first and repeat FREEZE checks.
   In the 20,000-row three-index int4, int8 and network cases, index
   cleanup used 3.61–7.68 ms of 6.90–16.46 ms total first-pass CPU.
   The three index WAL publications used 1.28–3.23 ms, about 18–21%
   of first-pass CPU. That includes page encoding and writes. The two
   index publications on the external cases accounted for about 1%
   of first-pass CPU. Every repeat wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-freeze-phase-timing-checked.KLY6ME/`.
   A trial grouped the second and third index terminals after a stable
   optimistic scan. It retained the first index terminal and used the
   existing final index publication before reaping heap line pointers.
   All 36 pairs passed survivor and freeze checks, and all 72 repeats
   wrote zero WAL. All 18 three-index trials deferred a terminal and
   wrote 100 fewer WAL bytes on the first pass. Their median paired
   first-pass CPU changed from 1.9% lower to 22.7% higher, with peak RSS
   0.8–2.8 MiB higher. The grouping remains experimental. Logs are under
   `/var/tmp/pg-lisp-p14-index-suffix-terminal-ab.aOVq3t/`.
   A read-only posting-list census checked all 72 index snapshots before
   and after FREEZE. The two modulo indexes were 4.63–4.65× C's size
   for int4 and 6.30–7.16× for int8. Shadow packing adjacent byte-identical
   keys into groups of at most 200 TIDs preserved every ordered entry and
   reduced estimated leaf-entry bytes by 69.0–77.9%. Primary and network
   indexes had no equal-key groups. Eighty-four additional shadow checks
   verified ordering under partial and complete posting deletion. Logs
   are under `/var/tmp/pg-lisp-p14-shadow-posting-index-census.c6uDpH/`.
   The Lisp primary and network indexes were still 1.59–2.42× C's size.
   Lisp balances split pages by occupied bytes. C aims for its fillfactor
   on the left page of a rightmost split. This gives a separate way to
   improve ascending inserts while keeping the existing page format.
   A rightmost append split trial used a 90% left-page target and kept
   byte-balanced splits for other inserts. Eight direct cases with
   integer, text and bytea keys preserved all entries and produced fitting
   pages. All 36 first/repeat FREEZE pairs passed. Setup CPU fell 2.6–8.8%
   and setup allocation fell 8.5–41.4 MiB across the indexed cases.
   Network first-FREEZE CPU fell 12.2–21.2%, while int4 middle deletion
   rose 20.2%. Every repeat wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-rightmost-split-ab.rcKc06/`.
   A 24-pair holdout passed survivor checks, including unsigned index
   reaping and segmented-key validation. Shuffled integer indexes never
   entered the biased path. Setup CPU fell 4.7–5.2% on the unsigned
   case and 9.3–12.5% on the segmented cases. Segmented setup allocated
   about 108 MiB less. Segmented bytea first-FREEZE CPU rose despite
   fewer reads and writes. In one middle-delete sample, resident size
   fell from 118.7 to 81.5 MiB during the command. The direct GC
   comparison follows below. Logs are under
   `/var/tmp/pg-lisp-p14-rightmost-split-holdouts.DXRLah/`.
   A 30-pair diagnostic reproduced natural first-FREEZE slowdowns on
   int4 and segmented bytea. Median paired GC CPU increased by 1.39 ms
   and 5.06 ms, respectively. After matching full collections before
   FREEZE, their CPU fell 5.3% and 4.5%. Network CPU fell on both paths.
   The production implementation carries the rightmost decision down the
   existing insertion descent and only biases an appended leaf entry.
   The natural-run GC timing remains part of the performance result.
   Logs are under `/var/tmp/pg-lisp-p14-rightmost-split-gc-recheck.6QrrCx/`.
   Six focused Rove tests passed. The insertion test filled and split both
   global rightmost and interior leaves through the normal insertion path,
   verified balanced splits for inserts below the rightmost leaf's maximum
   key, and checked all 2,500 TIDs in scan order. A two-level fixture kept
   a split balanced when appending to the last leaf of an interior subtree.
   The production WAL crash-recovery suite passed with the new split
   policy and again after leaf and internal split staging were consolidated.
   The latter log is
   under `/var/tmp/pg-lisp-p14-split-stage-wal-qualified.c6gWfe/`.
   The production regular-filesystem comparison passed all 36 paired
   cases at 6,000 rows. Median first-FREEZE cluster CPU was 6.60–19.08×
   C and peak RSS was 1.80–5.14×. Every repeat wrote zero Lisp WAL.
   Both runs omit the checkpoint before the first FREEZE. A matched RAM
   run also passed all 36 pairs with zero repeat WAL.
   First-FREEZE cluster CPU was 4.04–17.52× C and peak RSS was 1.80–5.11×.
   Logs are under
   `/var/tmp/pg-lisp-p14-production-rightmost-split-ram-qualified.bngMSV/`
   and
   `/var/tmp/pg-lisp-p14-production-rightmost-split-disk-qualified.Gn32Ie/`.
   With a checkpoint before the first FREEZE, the current tree passed
   all 36 regular-filesystem pairs. Median Lisp-to-C ratios were
   2.89–6.85× for first-FREEZE cluster CPU, 1.41–3.57× including the
   subsequent checkpoint, 1.77–4.91× for first-FREEZE peak RSS, and
   0.35–1.33× for first-pass WAL bytes. All repeats wrote zero Lisp WAL.
   Logs are under
   `/var/tmp/pg-lisp-p14-production-rightmost-split-disk-checkpoint-qualified.3QN30U/`.
   The same checkpointed campaign passed all 36 tmpfs pairs. Median
   first-FREEZE cluster CPU was 1.20–4.82× C, or 1.02–3.43× with the
   subsequent checkpoint. Peak RSS was 1.80–4.87× C. First-pass WAL
   bytes matched the regular-filesystem run for both engines in every
   sample, and all 36 repeats wrote zero Lisp WAL. Logs are under
   `/var/tmp/pg-lisp-p14-production-rightmost-split-ram-checkpoint-qualified.gDVTV6/`.
   A production census repeated all 72 index snapshots with 20,000
   starting rows and verified 10,000 survivors after each FREEZE. Relative
   to the earlier census, Lisp's primary and network indexes used
   43.0–43.9% fewer bytes and reached 0.89–1.37× C size. The four modulo
   indexes shrank by 0.0–3.4% and remained at 4.47–7.05× C size.
   C's sizes matched the earlier census. Logs are under
   `/var/tmp/pg-lisp-p14-production-rightmost-split-index-census.jfFEGO/`.
   A REPL format probe stored one encoded key followed by a run of
   six-byte TIDs, with the posting flag in a bit unused by existing
   leaf items at the current block size. The item length determines
   the count. Integer and ASCII127 items with 2, 17 or 200 TIDs
   round-tripped and rejected a truncated TID. A page containing two
   legacy singletons and a segmented-key posting yielded all 202
   TIDs in order. Filtering alternate TIDs preserved the remaining
   order. This probe exercised the page layout without changing the
   on-disk format used by the server.
   A cursor probe kept only a byte position and remaining TID count
   for the active posting. Forward and backward scans returned all
   202 TIDs in order. A clone taken after 85 results in either
   direction independently returned the same unread suffix as the
   original. The production range cursor already copies frame state
   for detachment and uses a separate scratch page for later leaves.
   A mixed-page insertion probe found slots by key and the last TID
   of each item. It distinguished inserts before, between and after
   postings from inserts inside a posting's TID range. All 17 probes
   passed, including adjacent equal-key postings and lower and higher
   keys. An insertion inside a range needs a local merge before the
   item can be written back in order.
   The production candidate compacts singletons when the leaf would
   overflow. It preserves unaffected posting boundaries
   on insertion, retains the six-byte legacy singleton layout, and
   expands TIDs for equality, range and prefix scans. VACUUM shortens
   a posting in TID order and restores singleton encoding when one
   member survives. Current binaries read existing singleton pages.
   Posting pages require a binary with posting support. Ten focused Rove
   tests passed, including a full
   leaf with mixed key representations and duplicate inserts before
   and after an index split. Crash recovery restored a deliberately
   damaged leaf known to contain postings and verified all 1,800 TIDs
   after restart and the 900 survivors after VACUUM. Logs are under
   `/var/tmp/pg-lisp-p14-posting-verified-page-wal-qualified.LWxF3u/`.
   A screening matrix passed 36 case/layout/sample combinations in
   each of three modes: Lisp postings, Lisp with packing suppressed
   in the same image, and C. Repeat FREEZE wrote zero Lisp WAL.
   Posting-mode cluster CPU for the first FREEZE was 1.70–6.96× C,
   or 1.39–4.02× including the following checkpoint. Peak RSS was
   4.29–5.07× C. Compared with singleton mode, setup CPU fell 0.8–9.0%
   for int4 and int8 multi-index cases and rose 5.2–9.8% for duplicate
   ASCII127. The latter's middle-delete first FREEZE rose 32.8%.
   The segmented control wrote the same WAL in both modes and its
   middle-delete first FREEZE rose 22.5%. The modes ran in separate
   groups. Logs are under `/var/tmp/pg-lisp-p14-posting-matrix-qualified.7SIPMD/`.
   A balanced follow-up interleaved all three modes for 60 matched
   combinations. It used 20,000 rows for duplicate int4, int8 and
   ASCII127 and 6,000 for the shuffled integer, network and segmented
   controls. All result checks passed and repeat Lisp WAL was zero.
   Compared with singleton mode, first-FREEZE CPU fell 10.4–11.7% on
   int4 and 19.4–20.7% on ASCII127. Int8 fell 13.7% for middle
   deletion and rose 6.5% for alternating deletion. The segmented
   middle-delete control again had higher CPU with identical WAL.
   Logs are under `/var/tmp/pg-lisp-p14-posting-balanced-matrix-qualified.O3L41h/`.
   The production posting census passed 84 index snapshots. Compared
   with singleton storage, modulo index sizes fell 68.8–83.6% and
   reached 1.00–1.65× C's size. Duplicate ASCII127 fell 91.3% and
   reached 1.57× C's size. Primary and network sizes were unchanged.
   Logs are under `/var/tmp/pg-lisp-p14-production-posting-index-census.PGsBHU/`.
   The follow-up removed temporary list allocation when no groups
   compact and kept each overlapping insert in its existing posting
   when it fit. At the aligned byte limit it spilled only the largest
   TID. A nearly full 127-byte fixture kept the same free space after
   an overlap insert and retained its neighboring posting. All ten
   focused Rove tests, strict compilation, posting recovery and
   segmented index replay passed. Logs are under
   `/var/tmp/pg-lisp-p14-posting-overlap-qualified.37t4uZ/`.
   The final balanced 60-combination run passed all three modes.
   Relative to singleton storage, first-FREEZE CPU fell 4.6–13.5% for
   int4, 11.1–11.4% for int8, and 19.1–21.5% for duplicate ASCII127.
   Shuffled integer, network and segmented controls stayed within 4.6%.
   The segmented middle-delete CPU difference fell from 22.9% to 1.2%.
   All Lisp repeats wrote zero WAL. First-FREEZE cluster CPU ranged
   from 1.61–7.78× C, or 1.22–4.26× with the following checkpoint.
   Peak RSS ranged from 3.77–5.04× C. Logs are under
   `/var/tmp/pg-lisp-p14-posting-overlap-matrix-qualified.O8o4SA/`.
  A page-local trial reuses normalization and visibility decisions for
  a repeated, terminally committed XMIN with zero XMAX. It keys the
  decision by raw and full XID and uses the ordinary predicates for
  other tuples. Compiling the candidate only on trial runs disturbed
  baseline RSS and timing, so the balanced comparison compiled it in
  both modes and installed it only on the trial. All 216 balanced
  measurements passed the freeze and survivor checks. First-pass WAL
  volume matched all twelve case/layout groups and all 72 repeats wrote zero
  WAL. Median first-FREEZE CPU ranged from 9.2% lower to 0.6% higher.
  The external cases were within 1.7% CPU and allocations were effectively
  flat.
  Logs are under `/var/tmp/pg-lisp-p14-vacuum-committed-pair-cache-balanced-ab.CD0Esq/`.
  The 20,000-row follow-up passed all 180 measurements, matched the
  first-pass WAL volume and wrote zero WAL on all 60 repeats. CPU fell
  3.4–8.9% on int4 and int8. Network alternation increased 5.5%, and a
  40-transaction ASCII127 update holdout increased 0.2–1.4%. Peak RSS
  increased 0.8–5.0 MiB. The result remains experimental. Logs are under
  `/var/tmp/pg-lisp-p14-vacuum-larger-committed-cache-ab.8lfW25/`.
   A REPL prototype combines CRC32C states so page stamping and WAL
   record encoding can share the scan of the same uncompressed page
   tail. It matched every page byte and both checksums across 256
   seeded page cases and emitted 15 byte-identical complete WAL
   records across both forks and variable XID contributor lists.
   In an isolated loop over 50,000 8 KiB pages, median CPU fell from
   26.17 to 15.74 ms. This compares only the two checksum calculations.
   Full-image append and recovery still require live qualification.
   A reused-buffer REPL comparison produced byte-identical headers
   and payloads and used 25.8–27.3% less CPU for 1, 8 and 64 images.
   It used 1.4% less at 256 images, where the existing bulk checksum
   is already effective. A disposable live trial limits the shared
   CRC to uncompressed, gap-free VACUUM records using the split
   writer. It consumes a private, record-bound header before the
   event is published or recycled and leaves replay checks in place.
   Across 36 paired runs, the live full-image trial passed all result
   checks, matched first-pass WAL bytes, and left repeat WAL at zero.
   It reached only middle-deletion external text and random bytea.
   Text processed 1,083 pages and used 5.12% less CPU. Bytea processed
   2,551 pages and used 1.60% more CPU. A mixed-record prototype then
   kept the existing gap encoder while sharing the full-page tails.
   Thirty REPL cases matched bytes and record headers with the gap
   first, middle or last, reused event buffers, and checked a proof
   rejection for the wrong record start. Logs from the full-image
   live trial are under `/var/tmp/pg-lisp-p14-wal-shared-page-crc-ab.6Y21MJ/`.
   The mixed-record trial verifies that every prepared header is
   consumed exactly once, and only at its matching record address.
   The address mismatch and repeated-consumption checks passed in all
   30 byte-for-byte REPL cases. The live comparison is running.
   The mixed-record comparison completed all 36 pairs and consumed
   every prepared header exactly once. First-pass WAL volumes matched
   and all 72 repeats wrote zero WAL. Random bytea CPU fell 4.0% and
   1.5% for alternating and middle deletion. Alternating external
   text rose 4.9%, and indexed network middle deletion rose 9.1%.
   Allocation was almost unchanged. The shared CRC stays experimental.
   Logs are under `/var/tmp/pg-lisp-p14-wal-mixed-page-crc-ab.8QlQ0z/`.
   After enabling caller scratch for spilled WAL reads, the paired
   six-case VACUUM matrix passed both deletion layouts and recorded
   360 phase measurements. All 36 first-pass Lisp WAL volumes matched
   the preceding baseline, and all 36 repeats wrote zero WAL. Median
   first-FREEZE CPU ranged from 3.04–7.43× C and peak RSS from
   1.79–4.86× C. Including the follow-up CHECKPOINT, cluster CPU ranged
   from 1.15–3.81× C, with five of twelve workloads within 3×. In the
   6,000-row external bytea cases, the timed Lisp process made
   4,592–5,378 read calls and 9,277–9,426 writes. C made three reads
   and roughly 5,110 writes. The ordinary, clean-page retry, pressure publication,
   multi-batch restart, and segmented-index replay fixtures passed.
   This run preceded the same-probe reentry fix in the INSERT reader.
   Logs are under `/var/tmp/pg-lisp-p13-p14-spill-read-qualified.7AEP6z/`.
   A fresh profile checked 24 first-FREEZE runs across both deletion
   layouts, using separate CPU and allocation samples. In alternating
   external bytea, read, write, and seek accounted for 17 of 43 CPU
   samples, and heap scanning accounted for 25 inclusive samples.
   In middle external text, CRC32C and write each accounted for four
   of 20 CPU samples. Logs are under
   `/var/tmp/pg-lisp-p14-spill-read-freeze-profile.2TROKy/`.
   The alternating bytea call graph places sampled writes under
   `smgr-write-page-locked` and sampled reads under fd-stream reads.
   Alternating text's four `access` samples came from the existing
   visibility-fork absence probe in `visibilitymap-clear`. The
   prior positional-I/O and missing-fork memo comparisons below
   explain why these paths still use the current general mechanisms.
   A storage call trace passed all twelve case/layout checks at 6,000
   rows. Alternating external text read and wrote 3,000 distinct TOAST
   heap pages 6,000 times in each direction. Middle text issued 4,500
   reads and writes for those 3,000 pages. Both external bytea layouts
   issued 9,000 reads and writes across 6,000 TOAST heap pages. The
   traced relation writes used single-page calls in all twelve cases.
   Logs are under `/var/tmp/pg-lisp-p14-vacuum-storage-attribution.JYP8eM/`.
   A follow-up recorded the order of those single-page storage calls.
   Of 6,000 alternating and 4,500 middle external-text TOAST heap
   writes, 5,984 and 4,488 immediately followed a write to the preceding
   block of the same fork. The corresponding random-bytea counts were
   5,984 and 8,976 out of 9,000. The maintenance drain currently batches
   only within one WAL record. These counts bound opportunities before
   accounting for durable publication boundaries and the write-run limit.
   All twelve fixtures passed with zero repeat WAL. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-io-sequence.VPBFOn/`.
   Review of both implementations attributes the first write on freshly
   deleted TOAST pages to marking indexed tuples LP_DEAD and compacting
   their storage before the index terminals. The later write marks the
   storage reusable. Delaying survivor freezing cannot remove the
   first write on those pages. Only an already-LP_DEAD page changed
   solely by normalization could skip that early image. The first
   scan's existing compaction scratch could instead be passed directly
   to full-page publication, saving its final 8 KiB copy while retaining
   both publication boundaries. Twelve REPL fixtures with 8-, 16-,
   127- and 900-byte items and mixed live, dead and unused slots
   produced a byte-identical result in the private scratch and left
   the source unchanged. The scan prototype assigns its former edit
   buffer as distinct redo scratch. All 36 same-image pairs passed,
   with equal first-pass WAL bytes and zero repeat WAL. External
   first-FREEZE CPU ranged from 1.5% lower to 0.7% higher, while
   its peak RSS rose by 0.1–3.8 MiB. Middle-delete network CPU rose
   7.7%. The prototype remains outside production. Logs are under
   `/var/tmp/pg-lisp-p14-compaction-direct-qualified-ab.h6ZvZv/`.
   A separate review ruled out keeping fresh indexed tuples LP_NORMAL
   until reap under the current P14 contract. Crash tests require
   LP_DEAD after each index terminal. The stop fixture also requires
   the tuple storage reclaimed and the visibility map clear before
   index cleanup completes. TOAST reap must retain the original TIDs
   because a value ID can be reused after its final old index entry
   disappears.
   A twelve-run read-only probe compared the staged indexed reap
   proposal with its current source page. Every changed byte was
   within the first 4 KiB on all tested pages. The int4 and int8
   cases needed that range, while all 40–80 network pages needed
   only the first 512 bytes. In the external cases, 1,501–3,001
   pages needed only the first 512 bytes and 19–44 pages needed
   the first 4 KiB. No unindexed ASCII page entered indexed reap.
   This counts changed bytes before WAL stamping. A shorter
   primary write still needs a durable predecessor and extent
   proof under publication, and must account for the existing
   contiguous full-page writes. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-reap-write-span-probe.vvgcwm/`.
   A twelve-run apply probe found one existing write per reaped
   main-fork page and no batched calls in the default configuration.
   The unchanged suffix therefore offers a write-size opportunity
   without splitting existing writes on the default path. The
   experimental batched configuration has a separate apply path.
   Logs are under `/var/tmp/pg-lisp-p14-vacuum-reap-apply-probe.jeczs1/`.
   A REPL physical-write trial checks the present relation bytes
   under the existing storage lock before using a 4 KiB write.
   The durable WAL image remains complete. The fixture read back
   the expected bytes after one short write, and after two full
   writes covering a changed suffix and a block extension.
   The first regular-filesystem comparison attributed a large
   CPU increase to verification, including the generic byte
   comparison. In the REPL, 5,000 equal 4 KiB suffix comparisons
   took about 143 ms with the generic comparison and 1.7–1.8 ms
   with the existing packed octet comparator. A second trial
   reads just the suffix and uses that comparator. The physical
   fixture reproduced the short write and both fallbacks.
   The first 72 regular-filesystem runs preserved WAL volumes,
   survivors and zero repeat WAL. The generic read-and-compare
   check raised external first-FREEZE CPU 62–117%. The 72-run
   packed-suffix repeat reduced external CPU changes to between
   6.2% lower and 1.8% higher for short writes. It still added
   1,520–3,045 read calls to save 5.9–11.9 MiB of writes in
   the external cases. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-prefix-proof-disk-ab.XQgRP2/` and
   `/var/tmp/pg-lisp-p14-vacuum-prefix-suffix-proof-disk-ab.4xIPTX/`.
   A no-reread trial records the verified clean generation and
   a weak reference to the exact staged image after checking
   the full omitted suffix. At durable FIFO-head apply it checks
   the detached owner, relation extent and storage domain. It
   advances its expected generation only for writes made by
   that owner under the storage lock. The REPL applied two
   qualified pages in one owner. A direct physical write, a
   prior FIFO write and a fork reset each forced both pages
   through full writes. Replacing one staged reference forced
   only that page through a full write.
   The existing clean-source check accepted all indexed reap
   pages in a separate twelve-run probe. This covered 14–80
   pages per indexed inline or network case and 1,520–3,045
   pages per external case. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-reap-clean-source-probe.QS6ayt/`.
   All 72 regular-filesystem runs preserved survivors and paired
   WAL volumes, and repeat FREEZE wrote no WAL. In every
   indexed workload, all staged candidates qualified and
   required no extra reads. External cases wrote 5.9–11.9 MiB
   fewer bytes through relation writes. Linux write_bytes
   through the next checkpoint showed no median reduction.
   External first-FREEZE CPU ranged from 2.0% lower to 2.4%
   higher, with up to 4.1 MiB higher peak RSS. The alternating
   int8 and network controls used 20.9% and 22.6% more CPU.
   The no-reread trial remains outside production. Logs are
   under `/var/tmp/pg-lisp-p14-vacuum-prefix-generation-disk-ab.OE8s6d/`.
   A torn-write fixture stopped the server after the first 128
   bytes reached the relation. It verified that the raw page
   differed from the stamped target, restarted the unmodified
   server against the same cluster, and compared all 8,192
   reconstituted bytes. Recovery and repeat FREEZE preserved
   all 3,000 indexed survivors. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-prefix-torn-recovery.SRqdbB/`.
   A paired trial doubled the dirty resident limit from 512 to 1,024
   pages just before first FREEZE, after identical setup and CHECKPOINT.
   All 36 pairs passed and repeats wrote zero WAL. External first-pass
   cluster CPU rose 21.4–28.8%, with 26.7–71.4 MiB more allocation.
   External peak RSS rose 0.2–16.7 MiB. The external cases changed WAL
   volume, while the four inline and network controls matched it.
   Logs are under `/var/tmp/pg-lisp-p14-vacuum-resident-window-ab.9phH2J/`.
   A four-setting repeat kept setup identical and compared the
   512-page baseline with 640 pages and with 1,024 pages at two spool
   limits. All 144 runs passed and repeats wrote zero WAL. At 1,024
   pages and a 4 MiB spool limit, external setup-independent FREEZE
   allocation rose 26.7–71.5 MiB. An 8 MiB spool limit reduced that
   increase to 2.7–14.4 MiB. Even with the larger spool, external
   first-FREEZE CPU ranged from 5.2% lower to 5.0% higher than
   baseline. Neither window improved the holdouts together.
   Logs are under `/var/tmp/pg-lisp-p14-vacuum-spool-pressure-ab.pvDEhI/`.
   A 24-run counter probe observed 6–12 receipt publications per
   external first FREEZE at 1,024 pages with a 4 MiB spool limit.
   The same window with an 8 MiB limit, the smaller windows and the
   int4 control used no receipts. None spilled its event spool.
   Receipt publication switches to rereading page images from local
   WAL. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-receipt-threshold-probe.jnL3h6/`.
   A REPL trial reused the largest exact-size WAL read buffer between
   receipt preflight and durable apply. The 513-page fixture applied
   both records after an ordinary queued transaction and reused the
   large buffer once. All 144 benchmark runs preserved WAL byte
   counts within each pair and wrote zero repeat WAL. At 1,024 pages,
   the four external cases allocated 8.5–17.0 MiB less and used
   0.1–11.9 MiB less peak RSS. Their median CPU ranged from 7.0%
   lower to 0.5% higher. No case at 6,000 rows reused a buffer under
   the default 512-page window. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-receipt-buffer-ab.TXQID1/`.
   Eight 18,000-row runs at the default window also observed zero
   reuses across the two deletion layouts and four external or
   segmented workloads. The scan publishes early at three quarters
   of the resident-page limit, below the receipt threshold in these
   workloads. The trial remains outside production. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-receipt-default-probe.4KTW4t/`.
   A twelve-run default-window probe measured exact-size lookups in
   the full-image event pool. External cases reused 0.1–21.5 MiB
   and missed 3.3–12.1 MiB. The two middle-delete external cases
   each missed the same 3.0 MiB size twice and several large sizes
   once. Indexed inline and network cases missed up to 1.0 MiB.
   The ASCII127 heap case did no pool lookups. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-event-reuse-probe.JDuVxY/`.
   A REPL pool trial kept one largest exact-size vector within the
   existing 4 MiB and eight-entry limits. Six hundred transitions
   checked byte accounting, limits, and retained-buffer identity.
   In 36 tmpfs pairs at 6,000 rows, both middle-delete external
   cases allocated about 3 MiB less, had 2.6–4.1 MiB lower peak
   RSS, and used 1.4–7.3% less first-FREEZE CPU. Allocation was
   effectively flat in the other cases. All survivor checks passed,
   paired WAL volumes matched, and repeats wrote zero WAL. Logs are
   under `/var/tmp/pg-lisp-p14-vacuum-event-pool-largest-ab.hRSTDK/`.
   The 36-pair regular-filesystem repeat at 12,000 rows reproduced
   the roughly 3 MiB allocation saving in both middle-delete
   external cases. Their peak RSS fell 2.2–4.3 MiB. Middle bytea
   CPU fell 3.2% and middle external text CPU changed by 0.4%.
   Alternating external text peak RSS rose 3.5 MiB. Alternating
   int4 and middle network CPU rose 4.1% and 3.4%, respectively.
   The trial remains experimental. Paired WAL matched, survivor
   checks passed, and repeats wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-event-pool-largest-disk-ab.MbeLJ2/`.
   A separate REPL trial followed C's heap-reap rule for shortening
   the contiguous suffix of unused line pointers while retaining
   at least one slot. It checked 175 mixed patterns with live,
   requested-dead, unrequested-dead and unused pointers. The
   trimmed page matched the original proposal after accounting for
   its shorter line-pointer array, preserved live slot numbers
   and reused the same first available slot on the next insert.
   All 36 first/repeat-FREEZE and refill pairs passed their result
   checks. External cases saved 8,640–36,000 WAL bytes in first
   FREEZE and wrote the same extra bytes during refill. All
   repeat freezes wrote zero WAL. Alternating external-text
   refill CPU rose 31.4%, with only 2.5–7.9 ms more collection
   CPU across the three pairs. First-FREEZE allocation changed by
   less than 0.1 MiB throughout. The trimming stayed experimental.
   Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-line-pointer-trim-checked-ab.YKwHDC/`.
   A follow-up attributes first-FREEZE CPU to the final storage-page
   check, initial image-record validation, and image span lookup.
   The production path checks destination LSN, address checksum and
   extent again after image reconstruction. The observation run is
   under `/var/tmp/pg-lisp-p14-vacuum-checksum-attribution.Y9K1yn/`.
   All twelve observation fixtures passed. The final destination-page
   check consumed 0.65–1.24% of measured first-FREEZE CPU on inline
   cases and 2.17–2.46% on external cases. Initial record validation
   consumed 2.23–4.84% and location lookup with validation consumed
   2.41–8.75%. These inclusive timings include the instrumentation
   clocks. The destination check is too small to justify a separate
   durability path on this evidence.
   A REPL prototype carries a bounded run of consecutive page images
   across records within a single publication. It owns the decoded
   bytes before a visitor returns, flushes before a repeated block or
   change in relation or fork, and leaves split publications on the
   existing writer. A REPL check reused and overwrote the visitor's
   source vector across records and verified every output byte marker
   and write address. A second check compared every byte of 19 full
   and gap-encoded images with the existing decoder, including the
   boundary between the 16-page run and its three-page tail. Across
   36 pairs, the first-FREEZE median lost 4,326–8,596 write calls on
   external workloads and 181–634 on narrow and network workloads.
   External CPU changed by −9.7% to +0.7%, and external allocation
   rose 1.71–2.85 MiB. Alternating int4 CPU rose 7.4%. Survivor checks
   passed, paired first-pass WAL volumes matched, and all 72 repeat
   freezes wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-cross-record-write-ab.FRoJUE/`.
   The follow-up binds one lazily allocated page and run buffer to the
   vacuum scan and reuses them across synchronous publications. A REPL
   check verified identical run-buffer ownership across two drains and
   the correct new bytes on each write. A second REPL check verified all
   output bytes for three adjacent LZ4-compressed images using the same
   reusable event buffer. In 36 RAM-backed pairs the trial kept the
   write-call savings. External CPU fell 2.6–4.8% and allocations
   fell 0.23–0.61 MiB, while peak RSS changed by −0.16 to +3.94 MiB.
   Int4 CPU rose 1.2–1.3%. The other inline and network cases used
   0.6–7.2% less CPU. Paired first-pass WAL volumes matched, survivor
   checks passed, and all 72 repeats wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-cross-record-reuse-ab.OIybfB/`.
   The regular-filesystem comparison used a short disposable cluster
   path on a space-checked device. In 36 pairs it reproduced the write
   count savings. External first-FREEZE CPU ranged from 3.7% lower to
   1.0% higher, with up to 7.72 MiB more peak RSS. Combined first-FREEZE
   and CHECKPOINT CPU varied from 2.6% lower to 2.3% higher across the
   matrix. Survivor checks passed, paired first-pass WAL matched, and
   all 72 repeats wrote zero WAL. The write batching stayed experimental.
   Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-cross-record-disk-ab.UZNSKN/`.
   An injected visitor error left a buffered short run unwritten. The
   next drain reused the buffer and wrote only its own page. Production
   eligibility must use the exact maintenance publication identity:
   a vacuum can drain earlier user publications in the same FIFO call.
   An owner-scoped REPL check routed an earlier user owner through its
   ordinary drain and made the workspace available only to the target
   maintenance owner. The final short run must flush only after the
   mapper returns normally, including its trailer or receipt checks.
   A separate REPL trial read both adjacent tuple XIDs under one page
   pin. It matched 4,557 value combinations including wrapped epochs
   and unaligned tuple offsets. Across seven alternating batches of
   one million reads, median CPU fell about 50% before wrap and 13.5%
   after wrap, with zero allocation. The VACUUM trial recompiles the
   inlining callers in both benchmark variants.
   The first live trial stopped before timing because the control
   reader disables `#.` in the copied caller forms. The retry uses
   the verified line-pointer constants and preserves the original
   order of reading both XIDs before sampling the current epoch.
   Its logs are under `/var/tmp/pg-lisp-p14-vacuum-pinned-xids-checked-ab.NaliZ3/`.
   All 72 runs in the corrected trial checked results and matched
   first-pass WAL volume. All repeats wrote zero WAL. Median first-FREEZE
   CPU varied from 8.7% lower to 3.8% higher, with allocation within
   0.05 MiB. Alternating int8 improved, but int4 and network keys
   regressed in that layout. The existing tuple reader stays in place.
   A separate trial offers the exact stamped pages scheduled for heap
   reaping to the bounded clean cache after their physical writes
   succeed. It keeps all current durability terminals and the normal
   invalidation and borrow checks. A REPL check confirmed that a cached
   page owns its bytes after its source buffer changes, supplies a
   scratch-read witness during reap, and is invalidated by an overwrite.
   The paired comparison counts both admissions and reap hits.
   A REPL trial expanded the four byte steps in the WAL page identity
   CRC seed. It matched 288 inputs covering both supported forks,
   optional fork prefixes, and integer boundary values. Across seven
   alternating batches of 500,000 seeds, it used 37–50% less CPU for
   the four prefix shapes. Across 72 full VACUUM runs, first-FREEZE CPU
   moved between 4.6% lower and 3.4% higher. Allocation changed by at
   most 0.07 MiB. Peak RSS increased in eleven of twelve cases, and
   WAL volumes matched in every case. All 72 repeats wrote zero WAL.
   The existing CRC seed stays in place. Logs are under
   `/var/tmp/pg-lisp-p14-wal-crc-seed-ab.Ocp7aj/`.
   At 12,000 rows on the regular filesystem, all six workloads and
   both deletion layouts passed three fresh pairs each. First-FREEZE
   CPU was 4.72–7.63× C. Adding cluster checkpoint CPU gave ratios
   of 2.11–4.33×, with four of the twelve combinations within 3×.
   Peak RSS was 1.10–4.39× C. External cases allocated 36.4–55.8 MiB
   during first FREEZE, compared with 2.2–6.1 MiB for inline cases.
   First-pass WAL was 0.33–1.38× C. All 36 repeat freezes wrote zero
   Lisp WAL. The data device was space-checked before the runs and
   the saved image was on tmpfs. Logs are under
   `/var/tmp/pg-lisp-p14-freeze-regular-12000.dMXHoN/`.
   A same-image trial sized the next maintenance page and contributor
   maps from the preceding publication, capped at 2,048 entries.
   Across 36 pairs, first-FREEZE allocation changed by less than
   0.04 MiB in inline cases and fell 0.42–1.18 MiB in the external
   cases. First-FREEZE CPU ranged from 5.4% lower to 10.4% higher.
   Peak RSS rose as much as 7.21 MiB. All survivor checks passed,
   paired first-pass WAL volumes matched, and all 72 repeats wrote
   zero WAL. The sizing hint stayed experimental. Logs are under
   `/var/tmp/pg-lisp-p14-wal-map-size-ab.IlMHGf/`.
   A maintenance-map handoff detached the two empty maps from the
   exact drained owner and reused them within the current heap scan.
   Across 36 pairs, external allocations fell 0.79–1.77 MiB and
   external first-FREEZE CPU fell 0.2–5.5%. Peak RSS rose 4.02 MiB
   for alternating external text. Inline allocations changed by at
   most 0.09 MiB and inline CPU changed by −4.0% to +25.0%. All paired
   WAL volumes matched, survivor checks passed and all 72 repeats
   wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-wal-map-reuse-ab.gP1VBq/`.
   A second 36-pair trial permitted reuse only between publications
   triggered by the dirty-page watermark. External allocations fell
   0.69–1.64 MiB. Alternating bytea CPU fell 7.1%, middle external
   text CPU rose 6.8%, and alternating external text peak RSS rose
   11.66 MiB. WAL and result checks again matched. Neither map reuse
   trial was adopted. Logs are under
   `/var/tmp/pg-lisp-p14-wal-map-watermark-reuse-ab.lzID9G/`.
   A 36-pair same-image trial admitted successfully written pages to
   the clean cache for the upcoming heap reap. Median hits ranged
   from 20 to 351 pages in cases that used the cache. Each hit
   eliminated exactly one read call and 8 KiB of read traffic in
   every sample. External text and bytea still issued 2,104–5,213
   reads per first FREEZE. First-FREEZE
   CPU changed by −4.9% to +9.2%, and allocations rose by up to
   2.82 MiB. All survivor checks passed, paired first-pass WAL
   volumes matched, and all 72 repeats wrote zero WAL. The admission
   policy stayed experimental. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-reap-clean-admission-ab.moGe9d/`.
   A REPL comparison for 100,000 dirty-page lookups, with one hit,
   allocated 4,812,208 bytes for heap keys and zero after inlining
   the existing key constructor and declaring the read-only key's
   dynamic extent. A VM read handle did not show a corresponding
   reduction from a dynamic-extent declaration.
   The first 36-pair comparison of stack keys used independently
   built images. External allocations fell 0.60–1.14 MiB. Both
   external-bytea layouts used 6.6–6.7% less first-FREEZE CPU.
   The two external-text layouts used 0.5–2.8% less CPU, while
   alternating text peak RSS rose 7.07 MiB. Inline CPU changes
   ranged from 10.0% lower to 12.9% higher. All WAL and survivor
   checks matched, repeat WAL was zero, and twelve focused storage
   Rove tests passed. Logs are under
   `/var/tmp/pg-lisp-p14-lookup-key-built-ab.wJywwQ/`.
   A same-image comparison confirmed external allocation savings
   of 0.56–1.14 MiB and a 6.5–7.1% CPU improvement in external
   bytea. Alternating int4 first-FREEZE CPU rose 29.5%, with a
   collection in all three trial runs and none in the baseline.
   The ownership review confirmed stack construction in both
   compiled readers and found no escaping lookup key. The change
   was reverted because the inline CPU regression reproduced.
   WAL volumes matched and all 72 repeats wrote zero WAL. Logs are
   under `/var/tmp/pg-lisp-p14-lookup-key-same-image.71n530/`.
   Passing VACUUM's existing, released comparison handle to the
   visibility-map read saved 0.11–0.29 MiB in external cases.
   First-FREEZE CPU ranged from 0.6% lower to 4.0% higher there,
   with no consistent CPU benefit in the inline controls. Peak
   RSS changed by at most 1.09 MiB across the matrix. All 36 pairs
   passed their result checks with matching WAL volumes, and all
   72 repeats wrote zero WAL. This remained a disposable trial.
   Logs are under `/var/tmp/pg-lisp-p14-vm-read-handle-ab.dqjEV8/`.
   A current-tree run without an intervening checkpoint measured both
   deletion layouts across six 6,000-row workloads, with three fresh
   samples per engine. First FREEZE process CPU was 5.26–23.53× C.
   Cluster CPU for FREEZE plus CHECKPOINT was 1.88–4.39× C for inline
   cases and 5.35–8.57× C for external cases. Peak RSS was 1.81–5.05× C.
   Without the pre-vacuum checkpoint, C wrote fewer full-page images,
   yielding first-pass WAL ratios of 5.08–73.00×. All 36 Lisp repeat
   freezes wrote zero WAL and all result checks passed. Logs are under
   `/var/tmp/pg-lisp-p14-current-freeze-matrix.DdGpyF/`.
   Restoring the pre-vacuum checkpoint gave 360 comparable phase
   measurements. First FREEZE process CPU was 3.19–8.36× C, and
   cluster CPU including the next CHECKPOINT was 2.03–4.47× C.
   Peak RSS was 1.82–4.89× C. First-pass WAL was 0.49–1.68× C,
   and all 36 Lisp repeat freezes wrote zero WAL. Median Lisp
   first-FREEZE CPU ranged from 5.1% lower to 3.4% higher than the
   previous checkpointed run across workload and layout combinations.
   Logs are under `/var/tmp/pg-lisp-p14-current-checkpointed-freeze.qa1AxZ/`.
   The P13 clean page cache reuse was also compared during checkpointed
   FREEZE across the six workloads and both delete layouts. First-pass
   CPU ranged from 9.3% lower to 2.0% higher, with allocation within 0.2%.
   Alternating ASCII127 fell 9.3% and middle-delete external text fell
   5.6%. All 48 result checks passed and all repeat freezes wrote zero
   WAL. Logs are under
   `/var/tmp/pg-lisp-p14-clean-cache-reuse-ab.kMtNCZ/`.
   The sampled page checksum already uses four parallel hardware CRC
   folds for the long suffix. An isolated hot-page checksum benchmark
   measured 336 ns with the existing table comparison, 331 ns with
   a typed scalar comparison, and 270 ns with pinned `memcmp`.
   All variants caught a mutation at every table position. The
   typed scalar comparison changed first-FREEZE CPU by −3.1% to
   +12.9% across the twelve workload/layout combinations. WAL volume
   matched in the comparison and all 48 repeat freezes wrote zero WAL.
   The typed comparison stayed out of production. Logs are under
   `/var/tmp/pg-lisp-p14-typed-crc-table-ab.SRPLhf/`.
   The first pinned `memcmp` matrix had uneven GC timing. The
   follow-up recompiled both dispatch variants and collected before
   each timed first FREEZE. Across 72 measurements in that follow-up,
   first-pass CPU changed from 5.3% lower to 0.3% higher. External
   text fell 2.7% in both layouts and random bytea fell 0.9–1.7%.
   Allocation was effectively unchanged and first-pass WAL volume
   matched across modes. All result checks passed and all repeat
   freezes wrote zero WAL. Logs
   are under `/var/tmp/pg-lisp-p14-memcmp-crc-table-ab.o75piB/`
   and `/var/tmp/pg-lisp-p14-memcmp-crc-table-clean-ab.sbZApP/`.
   Linux x86-64 now uses the pinned comparison for the native CRC
   decision when the reference has the expected packed shape.
   Other reference layouts keep the general comparison. Ten focused
   Rove checks passed, including all 256 mutable table entries, checksum
   corruption diagnostics, and allocation checks. Ordinary vacuum,
   clean-page retry, multi-batch recovery and segmented index replay
   passed with the updated core. Logs are under
   `/var/tmp/pg-lisp-p14-crc-dispatch-qualification.cy3VPX/`.
   A call-graph pass sampled first FREEZE after the checkpoint on
   60,000 inline or 10,000 external rows per case. Clean-page reads
   accounted for 13 of 45 and 13 of 47 inclusive samples on the two
   random bytea layouts. Both WAL page stamping and verification called
   the sampled CRC32C kernel. On alternating external text, clean-page
   reads accounted for 19 of 43 inclusive samples, and five self
   samples entered fstatat through SBCL pathname resolution. All
   workloads checked surviving rows and frozen pages. Logs are under
   `/var/tmp/pg-lisp-p14-freeze-callgraph.78F68Q/`.
   A counter probe on the same checkpointed 60,000/10,000-row matrix
   observed zero dirty-page spill fills during first FREEZE, including
   zero fills from read handles with caller scratch. All twelve cases
   checked their results. The pathname samples from alternating text
   trace to the existing visibility-fork PROBE-FILE in SMGR-READ-LOCKED.
   The earlier missing-fork cache trial below found inconsistent gains.
   Logs are under `/var/tmp/pg-lisp-p14-spilled-scratch-counts.r9enqA/`.
   A fresh attribution pass after the prepared-path change confirmed
   that the alternating workloads used the native probe for all 220
   integer, 658 network, 3 ASCII, 10,132 external-text and 153
   external-bytea misses per case. The corrected middle-layout runs
   used the prepared probe for every miss, with three per inline case
   and six per external case. All result checks passed. The first
   harness left its middle-labeled runs on the default alternating
   deletion layout. Use the separate middle archive for that layout.
   In four alternating REPL pairs of 25,000 misses, the native path
   used 5.75 ms median CPU and allocated zero bytes. The pathname
   path used 53.51 ms and allocated about 21.4 MiB. On this evidence,
   even removing all native misses would save roughly 2.3 ms of
   the alternating external-text case's 133–141 ms timed CPU.
   Logs are under `/var/tmp/pg-lisp-p14-vm-probe-fresh-attribution.lks6oO/`
   and `/var/tmp/pg-lisp-p14-vm-probe-middle-attribution.6XStwT/`.
   Fresh CPU profiles used two servers per workload and deletion
   layout at 90,000 inline or 10,000 external rows. All 24 runs
   checked survivors and complete freezing and wrote zero repeat
   WAL. B-tree leaf validation and copying accounted for 17 of 59
   int8 self samples. Read and write calls accounted for 27 of 109
   external-text samples and 43 of 172 random-bytea samples.
   The bytea CRC32C kernel accounted for 14 more. Page-field stores
   also appeared in the narrow indexed profiles. A bounded native
   32-bit store matched the current writer at all 8,189 valid byte
   offsets in a page. In four alternating REPL pairs of 500,000
   writes, median CPU fell from 5.55 ms to 1.19 ms in isolation.
   Profiles are under
   `/var/tmp/pg-lisp-p14-current-freeze-post-checkpoint-profile.ZGhtOr/`.
   A REPL trial compared typed REPLACE with pinned native word copies
   for independent source and destination pages. All 4,112 checks of
   widths 0–256 at unaligned and terminal offsets matched the complete
   destination page. The 8–24 byte variant saved 8–25% CPU at widths
   12, 16, and 24, but only 1.7% across the mixed set that also included
   widths 31, 50, and 127. The 8–64 byte variant regressed widths 31
   and 50. Vacuum retains its existing general copy.
   The native store also matched the byte writer in 196 unaligned,
   terminal, out-of-range and non-simple-vector cases, including
   values wider than 32 bits. In 36 alternating pairs with both
   delete layouts checked, first-FREEZE median CPU fell in ten of
   twelve combinations. Int4 fell 7.3–12.2%, network keys 2.1–8.0%,
   ASCII 1.6–2.6%, and external text 4.8–9.4%. Int8 fell 7.0% on
   alternating deletes and rose 5.5% on middle deletes. Random bytea
   moved +1.5% and −8.1% respectively. Allocation was effectively
   flat. No case's median peak rose during first FREEZE, but peak RSS
   entering the operation rose 3.87–7.09 MiB on random bytea.
   First-pass WAL volumes matched and all 72 repeats wrote zero WAL.
   Logs are under `/var/tmp/pg-lisp-p14-packed-page-write-ab.w0S6EG/`.
   The page writer uses the packed store on x86-64 when the whole
   span is in a simple octet vector and the value fits in 32 bits.
   The paired C run completed 360 phase measurements on the
   production implementation. First-FREEZE CPU ranged from
   3.01× to 7.40× C and cluster CPU through CHECKPOINT ranged from
   1.18× to 3.65×. Peak RSS ranged from 1.76× to 4.80× C. All 36 Lisp
   repeats wrote zero WAL. Strict compilation, six focused Rove
   tests, five live vacuum and recovery fixtures, and paired binary
   Bind and DataRow checks passed.
   Logs are under `/var/tmp/pg-lisp-p14-packed-page-write-qualified.Bof8kY/`.
   Separate 16-bit native load and store trials matched the existing
   accessors at all 8,191 valid byte offsets. In four alternating
   REPL pairs of 500,000 operations, the load changed from 1.32 ms to
   1.26 ms and the store from 2.97 ms to 1.08 ms. The 108-run vacuum
   comparison used both deletion layouts and three fresh servers per
   variant and case. The load variant ranged from 12.6% lower to
   35.4% higher first-FREEZE CPU. The store ranged from 15.0% lower to
   10.6% higher. Allocation was flat. First-pass WAL volumes matched
   within each case and layout, and all 108 repeats wrote zero WAL.
   Both variants stayed experimental. Logs are under
   `/var/tmp/pg-lisp-p14-packed-page-u16-ab.QEWibr/`.
   A call-count pass observed 10,132 missing visibility-fork reads for
   alternating external text, versus 6 for its middle-delete layout.
   All other combinations ranged from 3 to 658 missing reads. The
   alternating random-bytea case made 15,714 clean main-page reads,
   36,620 main-page verification checksums, and 15,490 main-page
   stamping checksums. These are counts from instrumentation, which
   adds work to the timed phase. Logs are under
   `/var/tmp/pg-lisp-p14-freeze-page-counts.BoloJj/`.
   A same-image trial opened visibility forks without creating them on
   a miss, replacing the separate filesystem probe. The missing-file
   microbenchmark improved by about 25%, but first-FREEZE CPU did not
   improve across the end-to-end holdouts. Alternating external text
   fell 5.5%, its middle layout rose 0.9%, and the two network layouts
   rose 22% and 72% in two samples per mode. All result checks passed,
   first-pass WAL matched, and repeats wrote zero WAL. The trial was
   reverted. Logs are under `/var/tmp/pg-lisp-p14-vm-open-ab.oD3nF6/`.
   A separate trial reused the existing native pathname probe for one
   heap vacuum. Every miss still checks for a visibility fork, with
   buffer and WAL lookup taking precedence. In two pinned samples
   per mode across the six workloads and both delete layouts,
   alternating external text fell 16.5% in first-FREEZE CPU and
   allocated 10.37 MiB less. Network keys fell 4.5% and 5.9% in
   the two layouts. Other CPU medians changed −5.0% to +3.0% and
   their allocations fell by at most 0.23 MiB. Whole-process peak
   RSS changed −1.62 to +3.70 MiB. All 48 result checks passed,
   first-pass WAL matched and all repeat freezes wrote zero WAL.
   Logs are under `/var/tmp/pg-lisp-p14-vm-native-access-ab.yGJtDQ/`.
   The production vacuum workspace uses the probe when a data directory
   is configured. The workspace owns the recycle-pool cleanup across
   callbacks, retry and nonlocal exit. Three samples per mode on the
   final image reduced alternating external-text CPU by 22.6% and
   allocation by 10.37 MiB. Alternating network CPU fell 7.1% and
   allocation fell 0.63 MiB. The middle-layout random bytea median rose
   10.4% with almost identical allocation and read counts. Across all
   cases peak RSS changed −0.46 to +3.19 MiB. All 72 results matched,
   first-pass WAL matched and all repeat freezes wrote zero WAL.
   Strict compilation, seven Rove tests and live ordinary vacuum,
   clean-page retry, pressure publication, multi-batch recovery and
   segmented-index replay passed. Logs are under
   `/var/tmp/pg-lisp-p14-vm-native-access-verified.mPQJuk/`.
   A five-pair recheck did not reproduce the middle-layout random bytea
   slowdown. Median CPU was 172.1 ms with the general lookup and
   172.0 ms with the prepared path. Alternating int4 fell 4.3% and
   alternating external text fell 15.7% and allocated 10.37 MiB less.
   A separate probe counted 6, 220 and 10,132 missing-fork lookups,
   respectively, with zero present-fork calls in the three workloads.
   All 30 repeat freezes wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-vm-native-access-noise-recheck.1GGkwi/`.
   A fresh pinned C comparison completed 360 phase measurements at
   6,000 rows, three samples per engine, six workloads and both delete
   layouts. First-FREEZE process CPU ranged from 3.15× to 7.73× C.
   Cluster CPU for FREEZE plus CHECKPOINT ranged from 1.19× to 4.04× C,
   and peak RSS from 1.73× to 4.85× C. First-pass WAL was 0.49× to 1.68× C.
   All 36 Lisp repeat freezes wrote zero WAL. The comparison is in the
   same archive's `alternating.log` and `middle.log`.
   A disposable indexed-reap prototype built the full-image proposal
   directly from the borrowed source. The packed line-pointer walk
   copied and normalized each surviving tuple once, reclaimed requested
   LP_DEAD slots, and retained unrequested LP_DEAD slots. It kept the
   existing source revalidation and the compact-redo path. A REPL
   comparison matched exact page bytes and visibility flags on 240
   generated cases with XID normalization and preserved all source
   bytes. Isolated proposal CPU fell about 49–50% on integer and ASCII
   pages and 34% on wide pages. In the first end-to-end trial, both
   deletion layouts and six workloads passed all 48 samples, with
   matching first-pass WAL and zero repeat WAL. First-FREEZE CPU moved
   in both directions. Logs are under
   `/var/tmp/pg-lisp-p14-direct-reap-ab.IMAFq6/`.
   An instrumented three-pair repeat timed indexed reap separately.
   Median reap CPU fell 35–54% on int4 and int8, 22–27% on network
   keys, and 2–19% on the external workloads. The unindexed ASCII
   control did not enter indexed reap. Whole first-FREEZE CPU ranged
   from 12.3% lower to 0.6% higher. All 72 samples passed with matched
   first-pass WAL and zero repeat WAL. The production implementation
   shares page layout with ordinary compaction and survivor
   normalization with the existing reap path. Logs are under
   `/var/tmp/pg-lisp-p14-direct-reap-phase-ab.IL4dpS/`.
   In 120 measurements on the production image, indexed-reap CPU
   fell 31–53% for int4 and int8, 25–27% for network keys, and
   up to 6.3% for the external cases. Whole first-FREEZE CPU ranged
   from 6.4% lower to 1.6% higher. Peak RSS changed by −4.19 to
   +3.59 MiB. All samples passed, first-pass WAL volume matched, and
   every repeat freeze wrote zero WAL. Strict compilation, eight
   focused Rove tests and six live checks passed, including pressure
   publication, multi-batch restart, segmented-index replay and
   compact-WAL standby promotion. Logs are under
   `/var/tmp/pg-lisp-p14-direct-reap-verified.RmKle1/`.
   A trial moved physical tuple-space reclamation to the initial indexed
   prune, as C does. The first maintenance terminal still writes
   LP_DEAD, and the slot stays reserved until the index phase finishes.
   The earlier zero gap lets the full-image writer omit reclaimed bytes.
   Across 48 samples, indexed first-FREEZE WAL fell 15.7–51.8%, with
   0.80–2.92 MiB less allocation. CPU varied by case and the unindexed
   ASCII control varied despite matching WAL and allocations. All rows
   and freeze checks passed, and all repeat freezes wrote zero WAL.
   Logs are under `/var/tmp/pg-lisp-p14-early-index-prune-ab.TzAtzy/`.
   A 72-sample saved-image repeat reproduced the WAL and allocation
   savings. First-FREEZE CPU ranged from 6.2% lower to 6.8% higher.
   Median peak RSS moved from 4.40 MiB lower to 0.12 MiB higher.
   Strict compilation, focused Rove checks and six live vacuum and
   recovery checks passed. Three indexed recovery modes also verified
   that tuple space is reclaimed while LP_DEAD is reserved and remains
   reclaimed across a crash before reuse. Logs are under
   `/var/tmp/pg-lisp-p14-early-index-prune-qualified.93vuOY/`.
   A fresh checkpointed C comparison covered the six 6,000-row workloads
   and both deletion layouts with three samples per engine. First-pass
   WAL was 0.34–1.33× C, down from 0.49–1.68× in the preceding matrix.
   First-FREEZE process CPU was 3.13–7.60× C, cluster CPU including
   CHECKPOINT was 1.19–4.13× C, and peak RSS was 1.76–4.81× C.
   All result checks passed and all 36 Lisp repeat freezes wrote zero
   WAL. Logs are under `/var/tmp/pg-lisp-p14-early-prune-c-matrix.mO04tU/`.
    A fresh pinned first-FREEZE profile checked int4, int8 and ASCII at
    30,000 rows, external text at 8,000 and random external bytea at
    6,000. The separate CPU and allocation runs all checked surviving
    rows, freezing and zero repeat WAL. The narrow CPU profiles had
    four samples each, of which three were in index cleanup. External
    text had 25 samples, including six writes, three reads and three
    CRC32C calls. Random bytea had 30 samples, including five reads
    and three CRC32C calls. Logs are under
    `/var/tmp/pg-lisp-p14-current-freeze-profile.TU5UWS/`.
    A harness audit found that the disposable page-zero, index-pool,
    clean-read witness and heap-reap-window comparisons below relied on
    the helper's default deletion layout. Their middle-labeled samples
    repeated alternating deletes. The reported samples still measure
    alternating workloads. The paired C runs passed the layout through
    the CLI and cover both layouts. The benchmark helper now requires
    direct callers to supply the layout explicitly.
    A disposable leaf-rebuild trial validated and checked membership
    in one walk, copying survivors after the first deletion. It
    matched 288 byte-for-byte leaf cases, kept the source unchanged,
    and returned the private buffer after corruption following the
    first deletion. Across 48 fresh runs, first-FREEZE CPU ranged
    from 3.8% lower to 15.1% higher, with flat allocation and equal
    first-pass WAL. All repeats wrote zero WAL. An isolated leaf
    benchmark was slower for several narrow and medium key widths.
    A split-loop variant stayed close to baseline on narrow keys but
    still regressed alternating 127-byte keys. Both stayed out of
    production. Logs are under
    `/var/tmp/pg-lisp-p14-one-pass-leaf-ab.H25FPA/`.
    A separate REPL trial kept validation as a first pass and passed the
    first dead slot to the copy pass, avoiding repeated membership checks
    up to and including that slot. Rebuilt and source pages matched
    across widths 4, 8, 16, and 127 and four deletion layouts. In seven
    alternating batches of 1,500 rebuilds per layout, middle deletions
    saved 3.0–5.5% CPU and single last-slot deletions saved 14.7–17.0%.
    Alternating deletes cost 2.1–3.5% more across all widths. These are
    isolated leaf measurements. The two-pass rebuild stays unchanged.
    Fresh heap, B-tree and visibility-map pages now write their headers
    on already-zero storage. Supplied pages still clear all bytes before
    writing the same headers, with a specialized clear for simple octet
    vectors. The REPL matched both paths byte for byte with the original
    function. In alternating batches of 40,000 fresh pages, median CPU
    fell from about 104 to 42 ms. In batches of 400,000 supplied pages,
    median CPU fell from about 99 to 84 ms with zero allocation.
    A first 48-run FREEZE trial skipped duplicate clears for fresh pages.
    First-pass WAL matched and all repeat passes wrote zero WAL. CPU
    changes ranged from 5.5% lower to 5.4% higher. Logs are under
    `/var/tmp/pg-lisp-p14-page-zero-ab.mR53WQ/`.
    On the final source, a 96-run comparison restored the second clear
    in the baseline through the same page-initialization entry point.
    First-FREEZE CPU ranged from 4.9% lower to 5.7% higher, allocation
    was flat, and peak RSS changed by −1.65 to +3.24 MiB. Alternating
    random bytea had the largest CPU increase. First-pass WAL was
    identical in each case and all 96 repeats wrote zero WAL. Logs are
    under `/var/tmp/pg-lisp-p14-page-zero-final-ab.TEj7sd/`.
    A fresh paired run completed 360 phases across six workloads,
    two deletion layouts and three samples per engine. First-FREEZE
    process CPU was 3.10–7.45× C, or 1.19–4.16× C in cluster CPU
    through the following CHECKPOINT. Peak RSS was 1.78–4.86× C.
    First-pass WAL was 0.34–1.33× C and all 36 Lisp repeats wrote
    zero WAL. Strict compilation, seven focused Rove checks, four live
    VACUUM and recovery checks, and the paired binary wire suite passed.
    Logs are under
    `/var/tmp/pg-lisp-p14-page-zero-qualified.JTfu6T/`.
    Allocation profiles attributed 33–38% of samples for multi-index
    int4 and int8 to allocating replacement B-tree leaf pages. Indexed
    VACUUM now claims its existing bounded recycle pool at the first
    heap maintenance terminal, so index cleanup can reuse retired
    buffers. The WAL publication watermark is unchanged. An initial
    48-run trial with a smaller pool saved 0.65–1.77 MiB per indexed
    int4, int8 and network case. The unindexed control's allocation
    stayed flat. All first-pass WAL byte counts matched and every
    repeat wrote zero WAL. Logs are under
    `/var/tmp/pg-lisp-p14-index-pool-ab.rYUL0z/`.
    With the full existing capacity, 96 runs saved 0.65–1.77 MiB
    and 5.2–13.1% CPU for indexed int4, int8 and network cases.
    External text and random bytea saved 0.49–0.64 MiB with CPU
    changes from −3.3% to +6.2%. The unindexed control's allocation
    stayed flat. Peak RSS changed by −0.61 to +2.39 MiB. All
    first-pass WAL byte counts matched and every repeat wrote zero
    WAL. Logs are under
    `/var/tmp/pg-lisp-p14-index-pool-final-ab.ixG0lv/`.
    A fresh 72-run A/B supplied both layouts explicitly. The existing
    pool saved 0.26–1.77 MiB in each indexed workload and layout.
    ASCII allocation stayed flat. Int4 first-FREEZE CPU fell
    0.4–3.3%, int8 fell 2.9–10.8%, and middle-layout network fell
    10.3%. Alternating network rose 58.4% in a noisy cell with
    elapsed times spanning 7.5–34.0 ms across six samples. The
    unchanged ASCII control moved −5.5% and +5.3%. All first-pass
    WAL volumes matched within case and layout, and all 72 repeats
    wrote zero WAL. Both CLI layout smoke runs passed against C.
    Logs are under `/var/tmp/pg-lisp-p14-index-pool-layout-recheck.FI5fDt/`.
    A fresh paired comparison covered 360 phases and all 36 Lisp
    repeats wrote zero WAL. First-FREEZE CPU was 3.13–7.06× C and
    cluster CPU through CHECKPOINT was 1.19–3.66× C. Peak RSS
    was 1.74–4.86× C. Strict compilation, five focused Rove checks,
    five live VACUUM and recovery checks, and the paired binary wire
    suite passed. Logs are under
    `/var/tmp/pg-lisp-p14-index-pool-qualified.R51VUt/`.
    A physical-read probe counted publication checks in two runs
    of each of the six checkpointed alternating cases. The existing clean-read
    witness succeeded for every check, from 54 per indexed integer
    run to 9,090 per random-bytea run. No compare handle was acquired
    and no physical compare read was issued. All result checks passed
    and repeat WAL stayed at zero. Logs are under
    `/var/tmp/pg-lisp-p14-vacuum-compare-counts.7yqKYx/`.
    A disposable heap-reap read window looked ahead at most eight
    blocks and stopped at the first gap in the ordered reap list.
    In 48 tmpfs runs, median first-FREEZE read calls fell by 23 for
    indexed integers, 70 for network keys, 2,659 for external text,
    and 39 for random bytea. Read byte counts and first-pass WAL
    matched, and all repeat passes wrote zero WAL. CPU changes ran
    from 3.9% lower to 5.0% higher, with up to 0.063 MiB more
    allocation. The unindexed control did not use the window.
    Logs are under `/var/tmp/pg-lisp-p14-index-reap-window-ab.SCX6Sz/`.
    Across 72 regular-filesystem runs at 12,000 rows, read byte counts
    and first-pass WAL matched, and all repeats wrote zero WAL.
    In one alternating random-bytea group first-FREEZE issued 77 fewer
    reads, but median CPU rose 7.0% and elapsed time rose from 1.07
    to 4.74 seconds across three samples per arm. In the other alternating
    group, CPU rose 8.6% and elapsed time rose 13.8%.
    The prototype stayed
    out of production because the read-call savings did not give a
    consistent end-to-end gain. Logs are under
    `/var/tmp/pg-lisp-p14-index-reap-window-disk.wwd9a4qf/`.
    The saved experimental image passed strict compilation, three
    sparse-deletion workloads, five live VACUUM and recovery checks,
    and the paired binary wire suite. Those checks establish
    correctness without qualifying the disk latency regression.
    Logs are under
    `/var/tmp/pg-lisp-p14-index-reap-window-qualified.jObXCj/`.
   A further trial proved slot-order packing before reaping in place
   on the private proposal. It matched the compaction result exactly
   on 240 generated packed pages. Across 48 end-to-end samples with
   early prune enabled, first-FREEZE CPU ranged from 5.2% lower to
   8.3% higher than the original path, with the same WAL savings as
   early prune alone. All result checks passed and repeat WAL stayed
   at zero. The packed-page shortcut stayed experimental because
   the CPU results did not establish a general gain. Logs are under
   `/var/tmp/pg-lisp-p14-early-prune-packed-ab.lDwgzj/`.
   A compact-image counter on the checkpointed 60,000/10,000-row
   matrix observed the same images in validation, location collection,
   and apply. Per pass, alternating loads restored 1,225 to 5,416
   images and filled 4.97 to 43.13 MB of omitted zeros. Middle-delete
   loads restored 613 to 5,212 images and filled 4.88 to 42.45 MB.
   All twelve result and freeze checks passed. Logs are under
   `/var/tmp/pg-lisp-p14-wal-gap-read-counts.jLm67T/`.
   A same-image trial validated compact checksums over the encoded spans
   and a shared zero buffer during validation and location collection.
   Six focused Rove tests and 48 constructed span checks passed.
   With two fresh samples per mode and identical first-pass WAL, the
   twelve case/layout medians ranged from 22.9% lower to 8.6% higher
   first-FREEZE CPU. Middle-delete int4 and int8 rose 7.6% and 3.6%,
   while external text rose 8.6%. Allocation fell by at most 0.27 MiB
   per case. All result checks passed and all 48 repeat freezes wrote
   zero WAL. The trial was reverted. Logs are under
   `/var/tmp/pg-lisp-p14-wal-gap-direct-ab.WicHvh/`.
   A same-image trial compared buffered I/O, positional reads, and
   positional reads plus writes across the same twelve cases. Each
   mode had two fresh samples per case. Full positional I/O reduced
   the alternating external-text and bytea medians by 7.0% and 4.6%,
   while middle-delete bytea rose 1.2%. Middle-delete int4 had one
   50.1 ms sample and one 28.7 ms sample, against a 30.0 ms buffered
   median. The trial did not establish a general gain, so the existing
   experimental setting stays opt-in. First-pass WAL matched across
   modes, all result checks passed, and all 72 repeats wrote zero WAL.
   Logs are under `/var/tmp/pg-lisp-p14-positional-relation-io-ab.d8omnq/`.
   A probe counted extent lookups inside primary page apply and found
   zero in all twelve first-FREEZE runs. A follow-up confirmed that the
   write checks ran 975 to 15,532 times per case, but the default
   qualification fixture had no relation checksum version in its
   control metadata, so those checks did not query the relation length.
   The existing WAL image checksum path was exercised separately.
   Logs are under `/var/tmp/pg-lisp-p14-wal-apply-extent-counts.xqHIja/`
   and `/var/tmp/pg-lisp-p14-wal-apply-extent-check-mode.CqKact/`.
   A warm LZ4 `:spill` comparison across six workloads and both delete
   layouts left first-pass WAL volume identical in all twelve cases.
   Both modes preloaded the codec before measurement. All 48 result
   checks passed and all 48 repeat freezes wrote zero WAL. Identical
   WAL volume gives no evidence that the option compressed these
   batches. Logs are under
   `/var/tmp/pg-lisp-p14-warm-receipt-compression-ab.xYR2gw/`.
   A follow-up verified that LZ4 loaded and counted primary page
   appends for alternating deletes of external text and random bytea.
   The 34 text and 50 bytea appends used no receipt source, so
   `:spill` never entered the encoder. A single positive-control
   `:all` run per workload entered the encoder for 32 text and 48
   bytea appends. WAL fell from 63.7 to 2.3 MB for text and from
   91.1 to 87.4 MB for random bytea, while CPU rose from 150 to
   209 ms and 174 to 295 ms, respectively. All six repeat freezes
   wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-receipt-compression-coverage.mPKgQb/`.
  A current-tree checkpointed baseline completed 120 phase
  measurements at 6,000 rows, with two fresh samples per engine.
  First FREEZE process CPU was 3.15× C for ASCII varchar(127),
  6.03× and 7.95× for multi-index int4 and int8, 7.79× for network
  keys, and 6.43× and 5.83× for external text and random bytea.
  Including the follow-up CHECKPOINT, cluster CPU was 1.98× for
  ASCII and 3.08–4.49× for the other five cases. Peak RSS was
  4.17–4.70× C for narrow and network cases and 1.86–2.86× for
  external values. First FREEZE added at most 0.07 MiB to the
  narrow and network peak and added 3.49 and 1.05 MiB for text
  and bytea. All twelve Lisp repeat FREEZE runs wrote zero WAL.
  Logs are under `/var/tmp/pg-lisp-p14-current-freeze-matrix.CoZS6I/`.
   A fresh first-FREEZE profile used three servers per workload, at
   60,000 rows for inline data and 10,000 rows for external values.
   The B-tree deletion path appeared in 23 of 36 int4 samples, 25 of
   39 int8 samples and 34 of 58 network samples. External text showed
   20 write and 19 fstatat self samples out of 125, while external
   bytea showed 29 write and 17 CRC32C self samples out of 142.
   ASCII yielded 20 total samples, too few for a firm ranking.
   All 18 runs checked surviving rows and complete freezing.
   Reports are under `/var/tmp/pg-lisp-p14-freeze-profile-refresh.LRzVFc/`.
   A B-tree read-window trial required two adjacent clean reads before
   starting read-ahead, using the existing heap policy. Median read
   calls rose by one to three in the indexed cases and byte counts
   moved by at most 0.01 MiB. CPU was mixed across 36 alternating pairs,
   including a 19.5% change in the untouched ASCII control. All
   first-pass WAL volumes matched and all 72 repeats wrote zero WAL.
   The trial stayed out of production. Logs are under
   `/var/tmp/pg-lisp-p14-btree-sequential-window-ab.mEqYo6/`.
   A REPL probe using one bounded eight-byte load for the leaf TID
   matched both fields at 512 offsets, including maximum offsets.
   In five pairs of about one million decodes, median CPU fell from
   7.12 ms to 5.13 ms. End-to-end, 36 alternating pairs gave a
   5.5–15.7% CPU reduction on int8, a 1.6–2.2% increase on int4, and
   changes in both directions on network keys and random bytea.
   Allocation and read counts were essentially flat, first-pass WAL
   matched, and all 72 repeats wrote zero WAL. The decoder stayed out
   of production. Logs are under `/var/tmp/pg-lisp-p14-btree-packed-tid-ab.ZkyBP4/`.
   A pinned line-pointer reader amortizes bounds checks over the page.
   The REPL prototype matched the existing live-slot walk on simple and
   displaced pages at nine slot counts. In a synthetic reduction over
   25 million line pointers, median CPU fell from 198.40 ms to 22.53 ms
   with the same compiler optimization settings. That reduction excludes
   tuple inspection and WAL publication.
   The first end-to-end trial changed B-tree and heap scans together.
   Across 36 alternating pairs, int8 CPU fell 21.9–25.0% and network
   CPU fell 7.7–11.3%, while int4 rose 7.6–8.2%. Subtracting measured
   GC CPU reversed the int4 result to a 1.7–2.8% reduction. ASCII and
   external cases remained mixed. WAL matched and all 72 repeats wrote
   zero WAL. Only the candidate was compiled through the control REPL,
   which confounds cumulative RSS and GC comparisons. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-packed-lp-ab.GBfUXJ/`.
   With matching control-REPL compilation and full GC before the timed
   pass, 36 alternating pairs reduced int4 CPU by 8.5–14.4%, int8 by
   9.1–9.2%, and network by 4.3–4.9%. ASCII and external values
   changed by −2.0% to +2.5%. Allocation and I/O counts were flat.
   Peak RSS changed by −1.1% to +3.9%, first-pass WAL matched,
   and all 72 repeats wrote zero WAL. The reader now pins a bounded
   simple page once on x86-64 in the heap freeze scan and B-tree
   leaf cleanup. Logs are under
   `/var/tmp/pg-lisp-p14-vacuum-packed-lp-matched-ab.ISgaan/`.
   Strict compilation, five focused Rove tests, the native vacuum
   and recovery fixture, paired relation options and 1,659 paired SQL
   comparisons passed. See `/var/tmp/pg-lisp-p14-packed-lp-verified.9Zz88R/`.
   The production build completed 360 paired phase measurements at
   6,000 rows, three samples per engine, six workloads and both deletion
   layouts. First FREEZE process CPU was 3.12–7.78× C. Including the
   checkpoint, cluster CPU met 3× on ASCII in both layouts and on int4
   and external text in the middle layout. All other combinations used
   3.25–4.68× C. Peak RSS was 4.18–4.74× C on inline workloads and
   1.79–2.95× C on external values. The inline Lisp processes had
   already reached 97–101 MiB before the first FREEZE. Every repeat
   wrote zero Lisp WAL and used 0.50–2.19× C process CPU.
   Logs are under `/var/tmp/pg-lisp-p14-packed-lp-c-matrix.WMXQJn/`.
   WAL insert-position advance was 50–54% of median process write
   bytes during first FREEZE. Indexed workloads advanced WAL by
   1.55–3.45× C across the two layouts. The unindexed ASCII control
   advanced WAL by 0.97–0.98× C.
   The existing vacuum crash fixture requires heap slots to remain
   `LP_DEAD` after the first heap terminal, after the first index
   terminal, and after the last index terminal before heap reuse.
   Deferring the `LP_DEAD` transition until the reap would change
   those recovery outcomes. Any change to WAL representation must
   reconstruct the same page state at each terminal.
   An untimed probe checked that every rebuilt B-tree leaf had a
   zero-filled gap, with at least 1 KiB per rebuilt leaf. Those gaps
   represented 35.0–50.2% of first-pass WAL bytes on the three inline
   indexed workloads and 1.1–1.5% on external values before encoding
   overhead. The ASCII heap rebuilt no leaves. The existing gap decoder
   reconstructs a full page without a predecessor. The probe did not
   change the writer or measure CPU savings. The original harness ran
   alternating deletions under both labels. Use its alternating results
   and the corrected middle run under
   `/var/tmp/pg-lisp-p14-btree-vacuum-gap-attribution.YoeS32/` and
   `/var/tmp/pg-lisp-p14-btree-vacuum-gap-middle.NWz4lv/`.
   A cl-mcp record probe omitted the gap from 12 stamped B-tree
   rebuilds spanning six key widths, partial deletion and empty
   leaves. The existing decoder recovered byte-identical pages,
   maintenance provenance and the expected encoded span locations.
   A mixed-record encoder prototype preserved contributors and
   provenance in 12 records containing a gap leaf, a full main-fork
   page and a full visibility page. Both decode and primary apply
   restored byte-identical images, and corrupt payloads failed
   validation. Repacking an already-built raw record cost 1.7× the
   full-image encoder CPU and added about 6.1 MiB per 80 records.
   Direct encoding with reused page scratch and output buffers
   increased median isolated encoder CPU by about 11% and added
   zero measured allocation. This compares 32 rebuilt leaves per
   record and excludes append, preflight and home writes.
   The end-to-end writer trial carries a read-only gap count on the
   exact dirty reference, including spilled references. It sizes the
   record before assigning its LSN and stamps a private copy. In 36
   alternating pairs, first-pass WAL fell 40.5–56.9% and allocation fell
   16.0–21.5% across both layouts of int4, int8 and network. CPU fell
   4.0–20.0% in those six combinations. The unchanged ASCII control
   moved −4.0% to +5.0% in CPU, and external values moved −2.6% to +2.7%.
   All 72 repeat freezes wrote zero WAL. Logs are under
   `/var/tmp/pg-lisp-p14-btree-gap-writer-ab.aOBEVf/`.
   Certified gaps are enabled by default for ordinary maintenance
   page images after strict compilation, four focused Rove tests
   including a forced spill, the native vacuum and relation-options
   fixtures, the WAL crash suite, and 1,659 paired SQL comparisons
   passed with the writer enabled. Batches requiring the LZ4 writer,
   an anchor observer, a split fault boundary or compact heap redo
   still use the existing paths. Raw sizes conservatively bound
   receipt selection and record chunking. Verification logs are under
   `/var/tmp/pg-lisp-p14-certified-gap-verified.YtAeA9/`.
   A fresh default-writer comparison against C completed 360 phase
   measurements at 6,000 rows. First-pass WAL was 0.89–1.85× C on
   int4, int8 and network. First-FREEZE process CPU remained
   3.16–7.84× C across all cases. With checkpoint, ASCII used
   1.87–1.99× C cluster CPU and the other cases used 3.12–4.78×.
   Peak RSS was 4.24–4.86× C on inline workloads and 1.77–3.03×
   on external values. All 36 repeats wrote zero Lisp WAL.
   Logs are under `/var/tmp/pg-lisp-p14-certified-gap-c-matrix.yOGagm/`.
   Extending the same proof to compacted heap proposals reduced
   first-pass WAL by 14.0–49.2% and allocation by 3.4–20.0%
   in every case of 36 alternating pairs with the B-tree writer
   already enabled. CPU fell in nine of twelve workload and layout
   combinations, with changes from −14.0% to +1.5%. Peak RSS
   changed −1.3% to +1.5%. All 72 repeats wrote zero WAL.
   The indexed first pass still publishes `LP_DEAD` before index
   cleanup. The indexed heap reap certifies the gap after compaction.
   Unindexed pruning certifies it when compaction creates reusable slots.
   Logs are under `/var/tmp/pg-lisp-p14-heap-certified-gap-ab.PhPtJG/`.
   Strict compilation, four focused Rove tests, the native vacuum and
   WAL crash fixtures, paired relation options, LZ4 spill restart and
   promotion, and 1,659 paired SQL comparisons passed with heap gap
   certification enabled. See
   `/var/tmp/pg-lisp-p14-heap-certified-gap-verified.EkC4j9/`.
   A fresh comparison against C with both gap writers enabled covered
   360 phase measurements at 6,000 rows. First-pass WAL was 0.62–1.59×
   C on the inline indexed workloads, 0.49–0.51× on the ASCII heap,
   and 1.15–1.68× on external values. First-FREEZE process CPU was
   3.08–8.27× C. With checkpoint, cluster CPU was 1.88–1.98× C for
   ASCII, 2.83–4.42× for the inline indexed cases, and 2.92–4.36× for
   external values. Peak RSS was 4.25–4.81× C for inline workloads
   and 1.81–2.98× for external values. All 36 repeats wrote zero Lisp
   WAL. Logs are under
   `/var/tmp/pg-lisp-p14-heap-certified-gap-c-matrix.vqZNE8/`.
   A 36-pair trial allowed mixed full and gap images to use the existing
   resident preflight. It cached two to ten records per sample in nine
   workload and layout combinations and cached none in the other three.
   CPU changes ranged from −10.5% to +1.9%, with the largest reduction
   on the middle-delete ASCII heap. Allocation changed −1.0% to +1.0%.
   First-pass WAL matched in every pair and all 72 repeats wrote zero
   WAL. The current gate stays in place because CPU gains varied across
   eligible workloads. The Rove test now also checks that a corrupted
   mixed record fails before primary apply writes any page.
   See `/var/tmp/pg-lisp-p14-gap-resident-preflight-ab.lAW1OJ/`.
   A fresh CPU profile with both gap writers enabled covered two samples
   per workload and layout at 60,000 inline or 10,000 external rows.
   Across the external bytea runs, 22 of 177 self samples were in the
   CRC32C kernel and 47 were in read or write calls. Alternating external
   text had 10 of 78 self samples in `fstatat`. Individual inline workload
   and layout totals ranged from 9 to 34 samples. The profile includes
   server threads and the measurement calls around first FREEZE. All 24
   runs verified surviving rows and frozen pages, and every repeat wrote
   zero WAL. Reports are under
   `/var/tmp/pg-lisp-p14-post-gap-freeze-profile.oYYEWY/`.
  A same-image trial enabled the existing INSERT batch-map reuse for
  the duration of a vacuum. Five alternating pairs per workload and
  layout covered 20,000 inline rows or 6,000 external rows. On both
  deletion layouts, first-FREEZE allocation fell about 4% for the
  inline and network cases and 12–21% for external values. CPU
  varied by workload and peak RSS rose in the narrow cases. First
  FREEZE WAL matched each pair and repeat freezes wrote zero WAL.
  The trial stayed out of production because the CPU and RSS
  improvements did not generalize. Logs are under
  `/var/tmp/pg-lisp-p14-vacuum-map-reuse-ab.hwFNYE/`.
  An instrumented first FREEZE counted 89 visibility-map writes on
  each integer case, 409 on ASCII, 267 on network keys, and 3,039
  and 6,045 on external text and random bytea. Counts include the
  TOAST heap. Every set call wrote a map page. Timed set calls
  accounted for about 1–2% of vacuum CPU on the integers and
  network, 9.5% on ASCII, and 4.7–8.0% on external values.
  Logs are under `/var/tmp/pg-lisp-p14-vm-write-attribution.iOSHQr/`.
  The first visibility-snapshot comparison left sampling disabled
  whenever the maintenance survey callback was active. Fresh
  tables run that survey, so these first-FREEZE measurements did
  not exercise the proposed lookup bypass. The unchanged read
  counts and byte-identical WAL confirmed equivalent work on
  that path. The exploratory results are in `snapshot.log` in
  the visibility-map attribution archive above.
  The corrected trial kept the read-only survey active and
  counted the skipped point lookups. Each candidate bypassed
  89–6,045 lookups, depending on workload. Across 36 alternating
  pairs, ASCII and the indexed cases moved in both directions
  between deletion layouts. External text CPU fell 15.6% on
  alternating deletions and was flat on middle deletions.
  First-pass WAL matched and all repeat freezes wrote zero WAL.
  The trial stayed out of production. Logs are under
  `/var/tmp/pg-lisp-p14-vm-snapshot-active-ab.3pEQyo/`.
  Skipping a second clear of a visibility slot already observed
  clear reduced alternating-layout first-FREEZE CPU by 8.0–15.6%
  on external values in three alternating pairs. A five-pair
  recheck with both paths compiled through the same REPL reduced
  external-text CPU by 20.3% on alternating deletions and 4.7%
  on middle deletions. The inline cases were mixed in both runs,
  including a 4.4% rise on alternating int8 in the recheck.
  ASCII changed direction between the runs. First-pass WAL
  volume matched pairwise and repeat FREEZE wrote zero WAL.
  The change stayed out of production pending a general gain.
  Logs are under `/var/tmp/pg-lisp-p14-vm-stable-clear-ab.DIudZ6/`
  and `/var/tmp/pg-lisp-p14-vacuum-follow-up.2NJXa4/`.
  An isolated B-tree rebuild trial allocated the replacement only
  after finding the first dead TID and copied the validated survivor
  prefix without repeating membership tests. It matched the current
  encoded pages in 448 comparisons and still rejected a malformed
  segmented item after the first deletion. End-to-end CPU was mixed,
  including a 7.9% rise on alternating int8 and a 5.8% fall on
  middle-layout network keys. The trial stayed out of production.
  Logs are in `btree.log` in the vacuum follow-up archive above.
  A same-image trial prepared groups of four B-tree leaves outside
  the writer gate and checked the mutation generation before
  staging each group in one WAL page batch. Across 36 alternating
  pairs, allocation fell 1.8–2.7% in the multi-index integer and
  network workloads. Median CPU rose 4.5% and 2.7% on alternating
  int4 and int8, and fell 2.8% and 0.8% on their middle layouts.
  All pairs matched first-pass WAL volume and all repeat freezes
  wrote zero WAL. The trial stayed out of production. Logs are
  under `/var/tmp/pg-lisp-p14-btree-grouped-vacuum-ab.UnTds0/`.
  A second same-image trial prepared up to four indexed heap reaping
  proposals outside the writer lock, revalidated every source page,
  and staged the heap edits and one merged visibility page together.
  Stale groups fell back to the existing single-page path. Across 36
  alternating pairs, external text and bytea allocated 3.5–6.5% less.
  External-text CPU fell 8.9% and 3.3% on the two deletion layouts.
  Inline CPU was mixed, and the unchanged ASCII control varied
  substantially. WAL volume matched every pair and repeat freezes
  wrote zero WAL. The trial stayed out of production. Logs are
  under `/var/tmp/pg-lisp-p14-heap-reap-group-ab.IyFsAK/`.
  A saved-image comparison alternated C and Lisp execution within each
  of two deletion layouts. Both removed 10,000 rows from 20,000, and the
  middle ID range retained a live tail on every heap. All 144 first FREEZE,
  checkpoint and repeat FREEZE measurements passed across int4, int8,
  ASCII, network, external text and segmented bytea. Every repeat
  emitted zero WAL. Compared with alternating IDs, the middle range
  reduced Lisp's combined FREEZE and checkpoint cluster CPU by
  28.3–39.7% in the five indexed cases and by 7.8% in the ASCII heap.
  First-pass WAL fell 25.6–52.4% on the indexed cases and was unchanged
  on ASCII. C first-pass WAL changed by −1.0% to +1.3%. Five middle-range
  cases came in at or below 3× C combined cluster CPU, but all six
  stayed above 3× C first-FREEZE process CPU. The measurement combines
  effects on the initial scan, index cleanup and the second heap pass.
  Evidence is under `/var/tmp/pg-lisp-p14-delete-layout.pQQoYg/`.
  An untimed WAL-receipt probe separated main and visibility fork images
  for those layouts. The middle range reduced main-fork blocks imaged
  more than once from 89 to 45 on both integer cases, 267 to 134 on
  network keys, 10,129 to 5,066 on external text, and 2,500 to 1,250 on
  segmented bytea. External text TOAST heap images fell from 20,000
  to 15,000. Index images fell in all five cases, so the timings cannot
  isolate the heap pass alone. ASCII main-fork images stayed at 409
  with none repeated. All 12 probes verified the same survivor counts
  and complete heap freezing. Raw counts by relation and fork are under
  `/var/tmp/pg-lisp-p14-layout-page-attribution.3jtxdl/`.
  The publication FIFO currently drains each maintenance terminal before
  returning. Its pending lookup reads the original dirty page, while
  the encoded image carries the stamped LSN and checksum. Deferring a
  drain would therefore require preserving that page identity for
  reaping and checkpoint. Combining home writes would still leave the
  earlier WAL records in place. The earlier optimistic estimate for this
  approach was a 0.2–3.5% CPU saving.
  A same-image trial transferred private heap proposals to the existing
  WAL retirement pool. Eighteen alternating pairs on the six 20,000-row
  alternating-ID workloads changed median first-FREEZE CPU by −3.5%
  to +0.2%. A second set of 18 pairs used middle-range deletion and
  included random external bytea. Median first-FREEZE CPU changed by
  −5.2% on int4, −4.7% on network keys, and −0.9% to +0.5% on the other
  four cases. Allocations changed by at most 1.1% across both runs.
  WAL matched within each pair, and every repeat wrote zero WAL.
  The candidate passed the clean-page retry, unindexed slot reuse,
  indexed reap and compact-WAL crash recovery fixtures. The changes
  did not yield consistent gains across deletion layouts and payloads,
  so the trial was reverted. Evidence is under
  `/var/tmp/pg-lisp-p14-owned-heap-proposal.SS8uTi/` and
  `/var/tmp/pg-lisp-p14-owned-heap-proposal-recheck.snzraf/`.
  An in-place compaction prototype for slot-ordered heap pages matched
  the existing compactor byte for byte on 24 pages covering six tuple
  widths and four deletion strides. It left a page with reused,
  out-of-order slots untouched. Five alternating REPL pairs per width
  at 50,000 compactions found that the prototype was about 1.7–2.1×
  slower for 19–239-byte tuples. It saved CPU on 997 and 1,997-byte
  tuples. The result did not generalize to narrow pages, and the
  prototype stayed in the REPL.
  A same-image compact-WAL trial supplied reaped slot actions from the
  heap pass and retained the complete reconstruction comparison.
  Across 18 alternating pairs at 20,000 rows, first-FREEZE CPU fell
  4.3–4.5% for int4 and int8. The four holdouts moved −1.1% to +1.0%,
  allocation moved less than 0.3%, and random external bytea peak RSS
  rose 3.5%. All WAL volumes matched, repeats wrote no WAL, and the
  compact torn-page fixture passed. The trial was reverted. Evidence
  is under `/var/tmp/pg-lisp-p14-record-reaped-actions.g22Nz3/`.
  A separate REPL construction test used the recovery apply routine to
  build the primary proposal, avoiding the second reconstruction.
  It matched the inferred path byte for byte across six tuple widths.
  In five alternating pairs of 20,000 constructions per width,
  CPU in that isolated loop fell 43–56%.
  The opt-in compact writer now builds a primary reaping proposal with
  the replay routine when the dead-slot bitmap supplies ordered actions,
  no surviving tuple was normalized, and a predecessor is eligible.
  Publication still rechecks the predecessor and the exact dirty
  reference. Across 24 same-image pairs at 20,000 rows, first-FREEZE
  CPU fell 4.3–11.3% on int4 and int8 and 1.2–3.2% on network keys.
  External text fell 0.8–8.4%. Random bytea changed +1.4% on the
  alternating layout and −4.4% on the middle layout. Main WAL volume
  matched in every pair and repeat freezes wrote zero WAL. The ASCII
  heap control did not enter indexed heap reaping. The full-image
  writer remains the default. Logs are under
  `/var/tmp/pg-lisp-p14-primary-redo-ordered.cBRUrY/`.
  Two focused Rove checks verified the bitmap's visit order and
  byte equality between the derived and inferred WAL payloads.
  A dense indexed reaping test confirmed that primary construction
  emitted a compact candidate, then recovered a torn heap page and
  its visibility bits after an immediate restart. The compact crash
  fixture passed on both sides of the maintenance terminal.
  Evidence is under `/var/tmp/pg-lisp-p14-primary-redo-final.B7PFTP/`.
  The resulting image completed 108 phase measurements with the
  full-image and compact Lisp writers and C PostgreSQL. First-FREEZE
  process CPU was 3.59–8.56× C with full images and 3.77–8.66× C
  with compact redo. Compact redo wrote 17.7–37.9% less first-pass
  WAL on the five indexed cases and used 1.2–10.8% more first-pass CPU
  than the full-image writer. Peak RSS was 0.92–4.28× C with compact
  redo. Both Lisp writers produced zero repeat-FREEZE WAL. Evidence
  is under `/var/tmp/pg-lisp-p14-primary-redo-qualification.SYwKfZ/`.
  Separate full-image CPU and allocation profiles verified six
  20,000-row workloads in alternating and middle deletion layouts.
  In alternating external text, 11 of 96 CPU samples were in
  visibility-fork existence probes reached through `smgr-read-locked`.
  The inline cases yielded too few CPU samples to rank. Reports are
  under `/var/tmp/pg-lisp-p14-vacuum-current-profile.S698uq/`.
  A one-entry cache for absent visibility forks tried the same
  missing-fork shortcut as C's cached VM fork length. The closed and
  reopened fork fixture verified miss reuse, creation, and deletion.
  In 24 same-image pairs the first FREEZE used 11.4% less CPU and
  allocated 16.1% less on alternating external text. WAL advance
  matched in every fresh-server pair. A 32-pair same-process recheck
  reproduced CPU increases on ASCII varchar(127), with paired medians
  of 22.1% and 19.1% for the two layouts. Most WAL differences on that
  recheck followed execution order. The trial was reverted because the
  CPU gains did not generalize across holdouts. Logs are under
  `/var/tmp/pg-lisp-p14-vm-absence-trial.X2YY9t/` and
  `/var/tmp/pg-lisp-p14-vm-absence-recheck.5HyEyF/`.
  Full-image maintenance publication now retains preflight page
  locations for up to eight resident records with at least 64 KiB of
  payload.
  Before applying each saved span list it checks the exact appended
  record CRC and the staged version and LSN. A full record must pass
  before any of its pages can be written. Spilled spools, receipts,
  compressed records and compact edits use the existing validation.
  In a REPL loop the bulk CRC check used 42–50% less CPU than
  reparsing valid records of 8–256 pages. It cost more for one page.
  The thresholded run at 20,000 rows used three pairs per narrow case
  and one pair per external case in each deletion layout. First
  FREEZE median CPU fell 0–2.8% for int4, 1.3–9.7% for int8 and
  0.4–8.3% for ASCII. Network changed +2.5% alternating and −8.1%
  middle. External cases changed −3.7% to −11.2% in the single-pair
  recheck. Allocation medians were within 1.1%. Peak RSS varied,
  including a 7.4% increase on middle-layout random bytea. WAL
  advance matched in every pair. Logs are under
  `/var/tmp/pg-lisp-p14-resident-preflight-trial.uN4bMt/` and
  `/var/tmp/pg-lisp-p14-resident-preflight-recheck.pWLWhX/`.
  The enabled build passed strict compilation, five focused Rove tests,
  indexed reaping and compact maintenance crash recovery, and paired
  relation-options and reload checks. In the alternating-layout probes
  all six cases reused resident validation, with two records on ASCII,
  five on each inline indexed case, 59 on external text and 87 on random
  bytea. Probe logs are under
  `/var/tmp/pg-lisp-p14-resident-preflight-final.rwTLZb/`.
  The current saved image completed 60 checkpointed measurements on
  bounded tmpfs, with three samples per engine and case at 6,000 rows.
  First FREEZE process CPU was 6.80× and 7.33× C on int4 and int8,
  3.51× on the ASCII heap, 8.27× on network keys, and 6.79× on external text.
  Counting persistent cluster processes gave 6.13×, 6.61×, 1.55×, 4.23×,
  and 6.49× respectively. Peak RSS was 2.99–4.81× C. Repeat FREEZE wrote
  zero WAL in every run and used 1.24–2.06× C process CPU. The ASCII first
  pass wrote 0.97× C WAL. Indexed and external cases wrote 2.28–3.45× C
  WAL and remain above the CPU target even with cluster accounting.
  Evidence is under `/var/tmp/pg-lisp-p14-current-holdouts.Lch5JL/`.
  A live REPL trial cleared the old checksum before stamping so CRC32C
  could scan the page in one span. The stamped buffers matched byte
  for byte at 65 offsets on main and visibility forks. In eight
  alternating pairs of 200,000 stamps, median CPU fell from 73.2 to
  71.1 ms, with zero measured allocation in both paths. This saves
  about 11 ns per page and leaves larger first-pass costs to address.
  The trial stayed out of production code.
  A same-image control-REPL trial also wrote singleton full-page images
  directly from the validated WAL event through the existing vectored
  storage write. It retained the reconstruction path for compact pages
  and split fault points. All 120 measurements passed the survivor
  checks, pairwise WAL volume matched, and repeat FREEZE wrote zero
  WAL. Median paired first-pass CPU changed by +2.1%, +0.1%, −0.8%,
  +1.7%, −3.7%, and +1.5% for int4, int8, ASCII, network, external text,
  and segmented bytea respectively. Allocation moved by at most 0.8%
  and peak RSS by at most 0.2%. The trial stayed out of production code.
  Logs are under `/var/tmp/pg-lisp-p14-direct-singleton.K7S7ha/`.
  Replacing the singleton vectored write with scalar positional I/O
  also passed 120 alternating measurements on those six holdouts.
  A live fault probe checked EINTR, a partial transfer, the source
  offset, and preservation of the file position. With scalar I/O,
  median paired first-pass CPU changed −2.9%, +0.7%, +3.0%, −9.2%,
  −0.3%, and −4.5% in the same order. Allocation moved by at most
  2.1%. External text peak RSS fell 2.3%, while the other cases
  stayed within 0.6%. Pairwise WAL bytes matched and repeat FREEZE
  wrote zero WAL. The trial stayed out of production code because
  the CPU improvements varied across the holdouts. Logs are under
  `/var/tmp/pg-lisp-p14-scalar-singleton.Aenhxq/`.
  A same-image trial grouped sparse writes for the same relation and
  fork under one storage lock, preserving the existing per-page
  validation and write path. Five alternating pairs per case gave
  median first-freeze CPU changes of −28.3%, −2.5%, +0.2%, +16.0%,
  −0.2%, and −10.6% for int4, int8, ASCII, network, external text,
  and segmented bytea. Allocation stayed within 1.0%. All 120
  measurements passed the survivor checks, pairwise WAL volume
  matched, and repeat FREEZE wrote no WAL. The network regression
  kept the trial out of production. Logs are under
  `/var/tmp/pg-lisp-p14-sparse-group.dLeiwL/`.
  A passive probe of the existing scan-local WAL pool checked whether
  the smallest larger retained buffer could satisfy each exact-size
  miss. External text, repetitive bytea, and random bytea had 5.53,
  5.62, and 2.33 MiB of requests with a larger buffer available.
  Corresponding spare capacity totaled 2.93, 2.29, and 4.08 MiB.
  The probe never removed a larger buffer, so the counts bound the
  opportunity and can count the same buffer more than once. The int4,
  int8, ASCII, network, and segmented bytea runs never consulted the
  pressure-owned pool. All eight workloads passed survivor checks.
  Logs are under `/var/tmp/pg-lisp-p14-pool-coverage.2qtLfo/`.
  A same-image trial skipped redundant fork-ID comparisons for
  same-fork keys and omitted copied key chunks from sizing-only walks.
  A live check verified identical sorted keys, chunk boundaries, and
  contributor-adjusted sizes across 1,200 keys. The synthetic sizing
  loop allocated 46% less and ran about 3% slower. Across 120
  first/repeat FREEZE measurements on six holdouts, median paired
  first-pass CPU changed −5.0%, +2.8%, +3.0%, +17.8%, +0.6%, and
  +5.5% for int4, int8, ASCII, network, external text, and segmented
  bytea respectively. Every pair had equal WAL volume and every repeat
  wrote zero WAL. The trial stayed out of production. Logs are under
  `/var/tmp/pg-lisp-p14-keywalk.skRWYf/`.
  The current 20,000-row run recorded the process high-water mark before
  and after each phase. The connected idle Lisp server began at
  66.62–66.68 MiB across the six cases, compared with 14.19–14.42 MiB
  for the connected C backend. The two integer cases and the ASCII heap
  reached 98.58–100.96 MiB by the end of INSERT. Lisp had already
  reached 103.82–105.97 MiB before
  FREEZE on the two integer cases and the ASCII heap. The first pass raised
  those medians by at most 0.10 MiB. The network case entered at 112.68 MiB
  and added 2.86 MiB. The external text and random bytea cases allocated
  79.19 and 90.97 MiB during FREEZE, while raising peak RSS by 0.97 and
  0.00 MiB. This puts the narrow-case peak RSS gap in the image and setup
  phases. First-pass allocation remains a separate tuning target for the
  external cases. Raw phase data is archived under
  `/var/tmp/pg-lisp-p13-current-freeze.iQcHv8/ramdisk-logs.TojgKo/run.fZJbTw/`.
  Live allocation profiles of the 20,000-row INSERT phase captured
  1,745–15,481 samples per case. B-tree insertion accounted for 58–61%
  on the integer cases and 46% on the network holdout. Dirty WAL page
  installation accounted for 29–30% on the integers and 25% on network
  keys, including contributor tracking at 12–15%. The unindexed ASCII
  case used the batched heap path and spent 17.5% of its samples in
  tokenization and 16.8% in row analysis. These call-tree percentages can
  overlap. All four profiled cases verified their inserted row counts.
  Profiles are under `/var/tmp/pg-lisp-p14-setup-attribution.C4SfMb/`.
  An isolated trial shared the prior WAL contributor list tail instead
  of copying it before adding markers or the current XID. In 24 alternating
  runs on the same saved image, median paired INSERT allocation fell
  0.60–0.94% for the indexed cases and was flat on the ASCII control.
  INSERT CPU changed by −1.21% to +0.83%, and peak RSS by −0.33% to
  +1.34%. First FREEZE WAL volume matched each pair, the survivor and
  freeze checks passed, and all repeated freezes wrote zero WAL. The
  result isolates list copying as a small part of contributor-tracking
  allocation. The trial stayed out of production code. Logs are under
  `/var/tmp/pg-lisp-p14-contributor-sharing.MYJAtf/`.
  A follow-up allocation call graph attributes 28.8%, 29.0%, and 23.1%
  of INSERT samples on int4, int8, and network keys to SBCL hash table
  growth. Writes updating the page references and the separate XID maps
  each account for roughly half of these samples. On unindexed ASCII
  the corresponding total is 4.7%. All four cases verified inserted
  row counts. Asking SBCL for fewer than seven initial slots still
  gives seven. The two-table reuse trial below also failed to improve
  CPU and peak RSS together. The call graph is under
  `/var/tmp/pg-lisp-p14-wal-alloc-graph.AyNW55/`.
  A trial put private batch contributors on staged page references and
  removed the second private hash table. The shared and pending maps
  retained their existing representation. Four focused Rove checks
  passed, including rollback, publication failure and concurrent
  contributors. Across five samples per build and case at 20,000 rows,
  median INSERT allocation fell 12.6% for int4, 11.6% for int8, 7.9%
  for network keys, and 0.5% for ASCII. First FREEZE allocated 1.7–2.3%
  less, with identical WAL bytes and zero WAL on repeats. Median
  INSERT CPU rose 1.6–5.1% and median first-FREEZE CPU rose 1.9–13.1%.
  Peak RSS changes were mixed. This was a separate-build screen, with
  no alternating same-image CPU comparison. The trial was reverted.
  Logs are under `/var/tmp/pg-lisp-p14-private-map-base.SSHbAw/` and
  `/var/tmp/pg-lisp-p14-private-map-candidate.rTj699/`.
  A live counter measured the number of WAL page stages per B-tree
  insertion over 60,000 insertions per indexed case. Exactly one
  stage occurred on 59,728 int4, 59,609 int8, and 59,399 network
  insertions. Most of those single-stage inserts had no leaf hint
  from a uniqueness check. Multi-stage inserts wrote up to six
  references. The ASCII heap issued no B-tree insertions, and all
  four cases verified their row counts. The existing stage hook
  runs before the batch publishes the page and its contributors.
  The single-stage frequency supports an inline first entry in the
  private batch, with promotion to a multi-entry representation.
  Counts are archived under `/var/tmp/pg-lisp-p14-btree-batch-shape.ZTaxQF/`.
  The inline-page candidate creates a private table only on the second
  distinct page. It keeps staged contributors on private references and
  moves them to the shared map at publication. The stage hook, rollback,
  and fail-stop work within the existing WAL lock scope. Six focused
  Rove tests passed, including overwrite, promotion, relation discard,
  rollback, and concurrent contributors. The legacy VACUUM publication
  test passed its 11 checks. The saved image passed the live scheduler,
  restart, mandatory freeze, and spill/LZ4 standby promotion fixtures.
  At 20,000 rows over five samples per separate build, indexed INSERT
  median allocation fell 15.7–25.1%, CPU moved −0.3% to +0.5%, and
  peak RSS fell 1.4–2.3%. First FREEZE allocated 3.0–3.7% less and
  emitted identical WAL in every case. Median first-FREEZE CPU ranged
  from −6.6% on network keys to +32.0% on the ASCII control, and every
  repeat wrote zero WAL.
  Logs are under `/var/tmp/pg-lisp-p14-inline-batch-final.ACM7TU/`.
  A live counter found that all 409 ASCII heap publications staged a
  heap page and its visibility-map page together. Two-page writes
  accounted for half of publications on int4, int8, network keys and
  external text, and 6,045 of 9,090 on random external bytea. The six
  cases checked survivor counts and all-frozen heap status. This makes
  two inline entries relevant to both indexed insertion and heap vacuum.
  Logs are under `/var/tmp/pg-lisp-p14-vacuum-batch-shape.YnHf7g/`.
  The two-entry candidate retained the indexed INSERT allocation savings
  and reduced first-FREEZE allocation by 3.8–4.6% against the two-table
  baseline. The same six focused Rove tests passed, with promotion now
  checked at the third distinct page and removal checked in the promoted
  table. First-FREEZE WAL matched and all repeat freezes emitted zero WAL.
  At five 20,000-row samples per case, ASCII first-FREEZE CPU improved
  2.4% from the single-entry candidate but remained 28.9% above the
  two-table baseline. Avoiding the small-batch table allocation is
  insufficient to explain the measured regression. Logs are under
  `/var/tmp/pg-lisp-p14-two-slot-batch.LtXAmo/`.
  Two saved images built from the same source snapshot then ran in
  alternating order. Across 240 phase measurements, the two-entry
  candidate lowered indexed INSERT CPU by 3.4–3.9% and allocation by
  15.7–25.1%. First-FREEZE CPU rose 29.9% on ASCII, 9.5% on int4,
  5.9% on int8, and 1.7% on network keys. On external text and random
  bytea it fell 6.4% and 6.3%, with 14.1% and 21.0% less allocation.
  First-FREEZE peak RSS changes ranged from −4.8% to +4.9%. Each pair
  matched WAL bytes, and all repeated freezes wrote zero WAL. The
  candidate was reverted because the CPU and RSS gains did not
  generalize across the holdouts. The temporary source snapshot and
  both cores were removed. Reports are under
  `/var/tmp/pg-lisp-p14-alternating-batch.flHWqu/`.
  A fresh disk-backed baseline completed 120 phase measurements at 6,000
  rows, with two samples per engine. First FREEZE used 3.80–11.13× C
  process CPU and ordinary VACUUM used 4.31–11.75×. Including the
  follow-up CHECKPOINT, cluster CPU was 1.38–5.09× for FREEZE and
  1.66–5.59× for ordinary VACUUM. ASCII varchar(127) met the combined
  CPU target in both runs. Random external bytea met the peak RSS target
  at 1.83× and 1.85×, respectively. All Lisp repeat freezes wrote zero WAL.
  At 18,000 rows, separate first-FREEZE profiles verified ASCII, multi-index
  int4, segmented text, and segmented bytea. CPU traces had only 1–21
  samples per case. The segmented allocation traces had 696 and 704
  samples. Dirty WAL page installation accounted for 44.1% and 43.6%,
  with roughly 21% in the new dirty-reference copy. On multi-index int4,
  B-tree TID cleanup accounted for 51.4% of 259 samples. These call-tree
  percentages overlap.
  Specializing the reusable WAL page copy for simple octet vectors
  did not improve the workloads together. In 15 alternating same-image
  pairs, median first-FREEZE CPU ranged from −3.0% on segmented bytea
  to +4.8% on multi-index int8, and allocation ranged from −0.2% to
  +2.6%. WAL advance matched every pair. The trial was removed.
  Reusing a validated clean scratch page's checksum proof when building
  compact redo was also tried in 15 alternating same-image pairs. CPU
  changed by less than 0.4% on the segmented cases and ranged from
  −3.7% to +11.1% across the integer and ASCII cases. WAL advance matched
  every pair. The extra proof path was removed.
  A 3,000-row wide `xid8[]` build spent 72% of its CPU samples inside
  segmented B-tree key unpacking. The decoder now reuses a single
  decoded segment or joins multiple validated segments with bulk copies.
  In three paired runs, unique-index build CPU fell 55–58% and allocation
  fell 31% for wide `xid8[]` and `pg_lsn[]`. Compressible text and bytea
  holdouts improved 62–63% in CPU and 47% in allocation. CPU moved at
  most 2.3% on int4, int8 and short varchar, with flat allocation.
  These are index-build improvements. The paired first FREEZE tests
  on segmented text, segmented bytea and scalar unsigned indexes passed
  their result checks. At 6,000 rows, first FREEZE used 24.49×, 27.49×
  and 13.36× C CPU respectively, with 4.33–4.98× peak RSS and
  5.53–34.31 MiB of Lisp allocation. All repeated freezes wrote zero WAL.
  Another 108 phase measurements at 6,000 rows checkpointed after
  deletion and measured the first FREEZE and its follow-up CHECKPOINT
  separately. Median Lisp/C process CPU for first FREEZE alone was
  8.62×, 10.42×, 4.67×, 13.76×, 13.59× and 10.02× for multi-index
  int4, multi-index int8, ASCII varchar(127), segmented text, segmented
  bytea and the unsigned scalar indexes, respectively. Using the sum of
  cluster CPU for FREEZE and its follow-up checkpoint, the corresponding
  ratios were 4.08×, 4.58×, 2.26×, 6.50×, 6.32× and 4.58×. Combined
  Linux wchar was 0.96× C in the ASCII case and 2.06–3.00× in the
  indexed cases. Peak RSS was 4.33–5.03× C. Every repeat wrote zero WAL.
  The segmented text and bytea freezes allocated 34.51 MiB apiece.
  In a separate allocation graph for segmented text, visibility-map
  reads copied a full staged page in 23.6% of sampled allocation
  regions. New WAL dirty references accounted for another 12.2% through
  page-vector copies. The timed CPU profiles at this size had too few
  samples to rank individual Lisp functions.
  VACUUM now reuses a private visibility-map workspace and uses the
  existing WAL copy pool for resident versions. Each heap and map
  edit still publishes in the same WAL batch. The previous map version
  remains unchanged for existing borrowers, as covered by a Rove test.
  The scheduler, restart, promotion and mandatory freeze fixture passed.
  Across 152 alternating same-image phase measurements at 6,000 rows,
  first-freeze allocation fell 16.9% on both segmented-key cases and
  27.1–31.4% on the external text and bytea holdouts. External holdout
  CPU fell 4.4–8.1% and peak RSS moved −3.2% to +1.6%.
  Segmented CPU moved within 1.2% and peak RSS fell 0.7% in each case.
  The integer, short ASCII, unsigned and network controls stayed within
  0.5% allocation and 5.3% CPU, with unchanged median WAL advance across
  all nine cases and zero WAL on every repeat.
  The unsigned 64-bit index holdout uses unique B-trees over `pg_lsn`,
  `xid8`, and `oid8`, with surviving and deleted keys on both sides
  of the signed boundary. The fixture checks ordered ranges, leaf
  entry counts on pg-lisp, and reinsertion of deleted keys. At 16,000
  rows and three samples per engine, first freeze used 8.90× C CPU,
  4.55× peak RSS and 14.09 MiB of Lisp allocation. The signed int8 and
  network multi-index controls used 11.42× and 8.46× C CPU respectively.
  The unsigned repeat used 0.41× C CPU, and every Lisp repeat in the
  three workloads emitted zero WAL.
  The image with packed B-tree insertion descent passed 96 phase
  measurements at 6,000 rows over the same four workloads, including
  setup insertion and deletion. First FREEZE used 4.38–9.19× C CPU
  and 3.19–8.14 MiB of allocation. Peak RSS was 4.53–5.04× C.
  Median Lisp peak RSS was already 99.8–106.0 MiB after deletion
  and rose by less than 0.8 MiB through the first and repeated FREEZE.
  Repeat FREEZE used 0.83–1.64× C CPU and wrote zero WAL in every
  sample on both engines.
  At 24,000 rows, another 96 phase measurements put first FREEZE at
  12.13×, 14.92×, 10.56× and 9.10× C CPU for multi-index int4,
  multi-index int8, ASCII varchar(127) heap, and composite network keys.
  It allocated 13.51–30.91 MiB and reached 4.18–4.62× C peak RSS. The
  two integer cases reached their peak RSS during insertion. The ASCII
  and network cases added 5.0 and 4.6 MiB respectively after deletion.
  ASCII WAL remained close to C at 0.98× while indexed cases wrote
  2.75–4.44× C WAL. Repeat FREEZE again wrote zero WAL on both engines.
  A separate 48-phase run at 24,000 rows sampled CPU and I/O across
  the postmaster and its persistent children during first FREEZE and
  during an immediate follow-up CHECKPOINT. Across the two phases,
  median Lisp/C CPU was 5.22× for int4, 6.10× for int8, 3.02× for the
  ASCII heap, and 4.88× for the network keys. C issued 250–770 median
  write calls during the follow-up checkpoint. Lisp issued five after
  publishing its heap and index pages during FREEZE. Combined writes
  reported by Linux wchar were 7.70 MiB for Lisp and 7.81 MiB for C
  on the ASCII heap. Lisp used 565 read calls during FREEZE, compared
  with eight for C across the server process family. Indexed cases
  retained 2.10–3.70× C write volume across the two phases.
  The vacuum harness can reproduce this comparison with
  `--checkpoint-before-vacuum --measure-checkpoint --measure-cluster
  --measure-io --freeze`. It retains the existing process fields and
  reports cluster CPU and I/O separately. RSS still measures the Lisp
  server and the C query backend. The cluster deltas cover processes
  and threads present at both phase boundaries.
  File-descriptor traces on the same image attributed the ASCII heap's
  565 calls to 490 distinct heap blocks, two visibility-map reads,
  72 pg_xact reads, and one socket read. The integer cases each read
  107 heap blocks three times and their index blocks twice each.
  The network case made 960 heap reads and 1,470 index reads. None
  of these four runs read WAL segments during FREEZE. This reproduces
  the earlier repeated-read finding on the current image and rules
  out WAL receipt rereads as the source of these calls.
  A same-build trial reused the sequential read window during indexed
  heap reaping. Across 20 RAM-backed and 12 disk-backed alternating
  pairs it removed 92 read calls from each integer case, 139 from the
  network case, and 2,650 from the external-text case. It read the same
  byte counts on the integer and network cases and 56 KiB more on
  external text. Median paired disk CPU changed by −4.7%, +1.7%,
  +15.6%, and −0.4%, respectively. Disk elapsed time rose 0.6–6.2%
  and peak RSS rose 4.25 MiB on external text. The RAM results also
  showed uneven CPU gains. First-pass WAL matched in every pair,
  survivor and all-frozen checks passed, and repeat FREEZE wrote no
  WAL. The trial was reverted because the syscall reduction did not
  improve CPU or elapsed time across the holdouts.
  The 72 transaction-status reads were common to all four cases. On the
  ASCII heap they covered 13 byte offsets, with 27 reads at the final
  offset. A control-REPL caller probe attributed all 72 reads to
  tuple-prunable-p in the initial heap scan. The insertion abort
  checks accounted for 48 reads and the delete commit checks for 24.
  Relation reads dominate the call count. The original two-entry
  terminal-status cache already serves the intervening tuple checks.
  The vacuum cache now keeps its two hot entries and remembers
  terminal statuses in 128 additional buckets keyed by full XID.
  In 72 alternating first-and-repeat FREEZE measurements at 24,000
  rows, first FREEZE removed 23 read calls in each of the four core
  cases, 24 on shuffled int4, and 738 on the external-text holdout.
  Median CPU fell 1.4–4.9% in four cases and 17.9% on shuffled
  int4. The initial network median rose 47%. Five more alternating
  samples per build put the network medians at 43.30 and 43.94 ms
  with similar GC CPU, and repeat FREEZE was 0.227 ms in both.
  Allocation changed by less than 0.4%, peak RSS by −2.6 to +1.5 MiB,
  and every repeated FREEZE wrote zero WAL.
  The fresh C reference placed first-pass CPU at 12.47×, 14.47×,
  and 8.59× C for multi-index int4, multi-index int8, and the ASCII
  heap. Network CPU was 15.54× in the first run and about 10.37×
  using the repeat median against that C reference. Peak RSS was
  4.21–4.65× C in the four core cases. Focused Rove checks covered
  full-XID collisions, rereading in-progress states, and accepted
  commits. The scheduler, restart, promotion, mandatory freeze, and
  paired relation options and threshold reload fixtures passed.
  Inlining the existing tuple normalization and visibility helpers
  alone gave mixed results over 44 alternating first-pass FREEZE
  measurements at 24,000 rows. Median CPU changed by −7.2%, −0.3%,
  −13.0%, +6.4%, and −2.1% for multi-index int4, multi-index int8,
  the ASCII heap, network keys, and shuffled int4. The external
  bytea screen stopped after two completed pairs because fixture
  I/O was expensive. Its median CPU was flat. Peak RSS increased
  by 1.0–3.7 MiB across the six cases.
  A second trial certified and froze an undeleted committed tuple
  with one XID check, skipping the prune and visibility checks for
  that tuple. Across 48 alternating first-pass measurements, median
  CPU changed by −2.4% to +1.1%, allocation by less than 0.2%, and
  peak RSS by −0.7 to +3.0 MiB. The external text holdout used
  6,000 rows and the five other cases used 24,000. Both builds
  matched survivor and all-frozen counts and produced identical
  first-pass WAL volume. Every repeated FREEZE wrote zero WAL.
  Both tuple-processing trials were reverted because the CPU
  gains did not generalize and peak RSS usually increased.
  The earlier native pg-are image passed 48 checkpointed measurements at
  6,000 rows, with three samples per engine, case and phase. First FREEZE
  median CPU was 8.12× C for multi-index int4, 11.11× for multi-index int8,
  4.39× for the ASCII varchar(127) heap, and 8.85× for composite network
  keys. Peak RSS was 4.61–4.98× C, and Lisp allocated 3.17–8.17 MiB per
  first pass. The ASCII heap wrote 0.97× C WAL with zero median GC CPU,
  so WAL volume and GC do not account for that CPU gap. Repeat FREEZE
  ran at 1.23–1.45× C CPU and wrote zero WAL in every sample on both engines.
  The same image passed the full live scheduler, restart, promotion and
  mandatory-freeze fixture, the C-paired relation option and threshold
  reload checks, and spill LZ4 standby restart and promotion.

  Instrumented first-FREEZE runs at 24,000 rows verified survivors and
  all-frozen page counts for the same four workloads. SBCL's function
  profiler attributed 4–11 ms and 3.9–11.1 MiB to WAL maintenance
  commit, plus 4–5 ms to WAL flush. In the indexed cases, leaf rebuild
  allocated 3.2–6.0 MiB and took about 3 ms, while leaf validation took
  about 2 ms and allocated zero bytes. Profiling added about 20 ms per
  run. The profiles identify maintenance WAL as a cost shared with the
  unindexed ASCII heap. Leaf rebuild affects only the indexed cases.

  A same-image trial started the existing vacuum recycling pool at normal
  maintenance publication instead of waiting for dirty-page pressure. In
  48 alternating measurements with both variants loaded through the same
  REPL path, first-pass allocations fell 6.7% for int4, 6.0% for int8,
  7.7% for network keys, and 13.1% for segmented bytea. ASCII and external
  text allocations stayed within 0.3%. Median CPU moved −1.9%, +1.2%,
  +0.2%, +1.3%, +5.2%, and +1.8% for ASCII, int4, int8, network keys,
  external text, and segmented bytea respectively. Median peak RSS
  changed by less than 1%, WAL advance matched within every pair, and
  repeat FREEZE wrote zero WAL. The trial was reverted because extending
  the pool's lifetime did not improve CPU or peak RSS across the workloads.

  A same-image B-tree trial saved removal decisions in a reusable leaf
  bitmap, following C's separation of TID selection from physical item
  deletion. It validated every live entry before rebuilding a leaf and
  avoided a second TID lookup during the copy. In 48 alternating
  measurements the int4 median CPU fell 7.1%, int8 fell 0.3%, and
  network keys, external text and segmented bytea rose 1.4%, 6.1% and
  5.6%. The ASCII heap control moved −0.6%. Allocation changed by at
  most 1.2% and peak RSS by at most 0.6%. WAL advance matched within
  every pair, and all repeat FREEZE runs wrote zero WAL. The trial was
  reverted after failing to improve the indexed holdouts together.

  The saved image after the P12 native length change passed 90
  checkpointed measurements against C, with three 6,000-row samples
  per engine and phase. The workloads were multi-index int4 and int8,
  ASCII varchar(127), composite network keys and external text.
  Median CPU was 4.60×–10.81× C for ordinary VACUUM, 4.44×–12.02×
  for the first FREEZE and 0.97×–1.40× for repeat FREEZE. All repeat
  samples wrote zero WAL. Median Lisp peak RSS was 100.9–136.5 MiB
  and first-pass allocation was 3.17–85.81 MiB. Only external text
  met the 3× peak RSS target, at 2.84×–2.88×. The ASCII heap wrote
  about 995 KiB of WAL in each first-pass phase versus 1,027 KiB
  for C, while CPU was still at least 4.44×. The same image passed
  the live scheduler, restart, promotion and mandatory freeze fixture.

  Page compaction now specializes copies of short tuples in simple
  octet buffers and retains bulk copying for wide tuples and whole
  pages. Five Rove checks passed, including generated compaction
  properties and byte-for-byte comparison with adjustable buffers
  at tuple lengths from 24 to 2,000 bytes. In 72 alternating
  saved-image measurements, int4 and int8 first-FREEZE CPU medians
  rose 5.3% and 6.2%. A follow-up loaded only the two page modules
  into the same server image and ran 120 alternating measurements.
  First-FREEZE CPU changed by +1.6% for int4, −1.8% for int8,
  −7.1% for ASCII, −3.7% for network keys, −2.9% for external text,
  and −0.2% for random bytea. Peak RSS changed by at most 0.23 MiB
  and allocation by at most 0.03 MiB in that run. WAL advance matched
  pairwise in both comparisons and repeat FREEZE still wrote zero WAL.
  The candidate passed the unindexed slot reuse, indexed crash recovery,
  and compact WAL standby promotion fixtures.

  Plain B-tree leaf rebuilds also specialize short copies when both
  pages are simple octet buffers. Wide entries keep bulk copying, and
  segmented entries keep their existing validation and decode path.
  At 6,000 rows the same-image first-FREEZE medians changed −5.1%
  for int4, +0.4% for int8, and −4.6% for network keys. At 24,000
  rows the int4 and int8 medians fell 6.4% and 4.2%, with the ASCII
  heap holdout within 0.1%. The 12,000-row network case fell 2.6%.
  Across both sweeps (200 measurements), WAL advance matched pairwise,
  repeat FREEZE wrote no WAL, peak RSS moved by at most 0.16 MiB,
  and first-pass allocation changed by at most 0.05 MiB. Rove compared
  buffers across the short-copy limit, and the live slot-reuse,
  indexed recovery, network replay and standby promotion tests passed.
  A fresh 48-measurement comparison against C at 6,000 rows put
  first-FREEZE CPU at 8.65× for int4, 11.70× for int8, 9.63× for
  network keys and 4.80× for ASCII. Peak RSS was 4.46–4.82× C,
  and every repeat FREEZE sample wrote zero WAL.

  B-tree vacuum now validates segmented entry framing and compressed
  tokens in place, then copies the encoded survivors. Normal index
  decoding shares the segment framing checks. Rove verifies mixed
  compressed and raw segments, corruption in a targeted entry, and
  byte-for-byte reconstruction. A crash at the index-cleanup boundary
  recovered the surviving segmented key and removed the deleted key,
  and the network recovery and compact standby promotion checks passed.
  In 100 alternating same-image measurements, the two 1,600-row
  workloads verified segmented storage on every text or bytea key
  before vacuum. First-FREEZE CPU fell 39.3% for text and 25.8% for
  bytea; each saved about 5.5 MiB of allocation. Peak RSS changed by
  at most 0.22 MiB. The int4, int8 and network holdouts moved within
  1.9% CPU. WAL bytes matched across every pair and repeat FREEZE
  wrote zero WAL.
  Segmented leaf validation now shares the PGLZ token parser with
  decompression and skips the decoded buffer. In a REPL probe,
  1,024 validations of a 4 KiB stream allocated zero bytes while
  decoding allocated 4,205,168 bytes. The bounded-stream Rove
  checks compare validation and decoding for truncated tokens,
  backreference bounds and trailing bytes. The full paired wire
  suite, segmented crash replay and compact standby promotion passed.
  In 120 same-image measurements, segmented text and bytea CPU
  fell 9.2% and 37.3% with 1.42 and 1.44 MiB less allocation.
  The external-text holdout fell 7.5% and int4 and int8 stayed
  within 1.8%. An initial 4.8% increase on network keys did not
  recur in seven alternating pairs (11.00 versus 10.71 ms).
  WAL bytes matched across every pair and repeat FREEZE wrote no WAL.
  The vacuum harness now exposes `segmented_text` and
  `segmented_bytea` as opt-in cases. It verifies all Lisp secondary
  index entries use segmented storage before deletion, then checks
  every surviving row and point lookups for surviving and deleted
  keys after vacuum. In 36 paired measurements at 1,600 rows,
  ordinary VACUUM used 10.48× and 11.10× C CPU for text and
  bytea; first FREEZE used 10.73× and 9.68×. Peak RSS was
  4.77–4.96× C in the first passes. Lisp generated about
  3.57 million WAL bytes versus 1.67 million for C. Both engines
  wrote zero WAL on repeat FREEZE.
  Durable WAL attribution for both segmented cases found 3,283,200
  bytes of Lisp main-heap images, 270,864 bytes across both indexes,
  and 8,208 visibility-map bytes. The text run wrote two batches of
  200 heap images. Verified zero gaps in those images could omit
  987,200 bytes after gap metadata, without changing page contents.
  C's `pg_waldump` attributed 1,556,123 bytes to hint full-page
  images and 59,779 bytes to B-tree vacuum in each case. Its two
  heap prune phases together wrote 38,597 bytes of records. Even
  omitting every verified zero gap would leave about 2.58 million
  Lisp WAL bytes (1.55× C) on the text case. The earlier gap-only
  writer trial also raised CPU across several holdouts. To reduce
  both costs, the existing anchored redo-action mode was compared
  against full images on the same saved image in 32 alternating pairs
  of 1,600-row FREEZE runs. It cut WAL by 45.7% in both segmented cases
  (3.57 to 1.94 million bytes), with CPU within 0.1% and allocation up
  1.5–1.6%. Indexed int4, int8 and network WAL fell 17.9–23.7% while
  CPU rose 3.2–4.0%. The unindexed ASCII case had unchanged WAL and
  6.4% higher CPU. External text and bytea WAL fell 43.3% and 30.2%,
  with CPU changes of −4.3% and +3.9%. Across all cases peak RSS moved
  by at most 1.9%, and every repeat FREEZE wrote zero WAL. Keep the
  mode opt-in pending a general CPU gain. The harness now also verifies
  physical segmented leaf-entry counts before deletion and after
  vacuum. Paired C and Lisp runs at 501 rows passed both cases.

  The saved image built after rebasing onto `cea017a2638` passed 72
  checkpointed measurements against C PostgreSQL 20devel. Each case used
  6,000 rows and three samples per engine and phase. Ratios compare
  medians. All 18 Lisp repeat samples wrote zero WAL.

  | Case | First CPU / C | Peak RSS / C | Lisp allocations (MiB) | Repeat CPU / C |
  | --- | ---: | ---: | ---: | ---: |
  | Multi-index int4 | 8.13× | 4.94× | 3.16 | 1.35× |
  | Multi-index int8 | 10.32× | 4.99× | 3.85 | 1.15× |
  | ASCII varchar(127) heap | 4.56× | 4.95× | 4.43 | 1.69× |
  | External text | 8.29× | 2.85× | 121.88 | 1.19× |
  | External bytea | 8.94× | 2.07× | 194.89 | 0.30× |
  | Composite network keys | 7.87× | 4.62× | 8.15 | 1.37× |

  Two instrumented first-pass sweeps on that saved image added the
  independent random-bytea holdout. The integer and ASCII cases used
  30,000 rows, network keys 12,000, external text and bytea 6,000,
  and random bytea 1,200. Each sweep checked the exact survivor count.
  Maintenance WAL commit accounted for 31–50% of measured process CPU
  across the seven cases. Page encoding accounted for over 99% of
  allocation inside page append in every case. The encoder allocated
  48.5 MiB for external text, 73.0 MiB for repetitive bytea, and
  14.4 MiB for random bytea. Appending the encoded WAL records cost
  11.9, 23.3, and 5.5 ms CPU on those cases, including record headers
  and terminals. These are inclusive timings with probe overhead, one
  run per case in each sweep. The in-memory spool takes ownership of
  the encoded page event. A reuse trial must return its buffer after
  the publication drains and preserve ownership on failures and retries.

  A disposable control-REPL trial kept up to eight exact-size resident
  event buffers, capped at 4 MiB per test server, after the maintenance
  publication closed their spool. Across 84 alternating measurements,
  first-pass and repeat WAL advance matched for all seven workloads.
  External text reused six buffers per run and saved 17.97 MiB of
  allocation. Random bytea reused three and saved 9.06 MiB. Their
  median first-pass CPU changed +1.0% and −6.4%, with peak RSS up
  4.45 and 2.41 MiB. The four inline workloads and repetitive bytea
  had zero reuse hits. The trial stayed in the disposable servers
  because the exact-size policy missed five workloads and retained
  memory even where no buffers were reused.

  A second 84-measurement control-REPL trial evicted the oldest buffers
  when admitting a retired buffer would exceed the same 4 MiB or
  eight-buffer cap. WAL advance matched sample for sample in both
  phases. External text, repetitive bytea, and random bytea reused 12,
  17, and 3 buffers per run. First-pass allocation fell 36.04, 51.30,
  and 9.04 MiB, and CPU fell 13.7%, 3.2%, and 3.3%. Peak RSS changed
  −0.23, −4.75, and +2.83 MiB. The four inline workloads still had no
  hits and retained 1.9–2.7 MiB per test server until shutdown. A live
  implementation needs a pool scoped to the owning vacuum scan and
  limited to scans that publish under dirty-page pressure. It must
  retire payloads only after successful FIFO apply and spool closure,
  and release the pool on normal completion, interruption, or error.

  The WAL writer now uses that bounded pool for raw in-memory page
  records once a vacuum scan owns the dirty-page pressure pool.
  Receipt-backed, compact and compressed publications keep their
  existing buffer paths. The focused Rove tests covered both limits,
  checkout without aliases, and fail-stop publication ownership.
  The live scheduler, restart, promotion and mandatory freeze fixture
  passed, including a pressure scan that observed retired events and
  a cooperative stop that released its scan-local pool.
  In 84 alternating measurements against the preceding image, WAL
  advance matched sample for sample in both phases. First-pass allocation
  fell 36.09, 51.26 and 9.05 MiB for external text, repetitive bytea and
  random bytea. Their CPU changed −2.0%, −0.5%, and −3.3%, with peak RSS
  changing +1.23, −0.29, and −1.02 MiB. Inline allocation stayed within
  0.02 MiB. The inline CPU changes varied between images even though
  those workloads did not reach the recycling path.

  The pool image also passed 84 paired measurements against C
  PostgreSQL 20devel. Each workload used three samples per engine and
  phase, with a checkpoint before the first FREEZE. All 21 Lisp repeat
  samples wrote zero WAL.

  | Case | Rows | First CPU / C | Peak RSS / C | Lisp allocations (MiB) | Repeat CPU / C |
  | --- | ---: | ---: | ---: | ---: | ---: |
  | Multi-index int4 | 12,000 | 8.04× | 4.72× | 6.09 | 1.26× |
  | Multi-index int8 | 12,000 | 9.71× | 4.77× | 7.32 | 1.25× |
  | ASCII varchar(127) heap | 12,000 | 4.99× | 4.48× | 8.49 | 1.79× |
  | Composite network keys | 6,000 | 7.84× | 4.53× | 8.15 | 1.21× |
  | External text | 6,000 | 7.84× | 2.85× | 85.79 | 1.64× |
  | External bytea | 6,000 | 8.63× | 2.09× | 143.62 | 0.39× |
  | Random external bytea | 1,200 | 9.37× | 3.66× | 32.81 | 0.35× |

  CPU profiles of six checkpointed first FREEZE runs on the current
  image passed the survivor and freeze-horizon checks. The external
  text and random-bytea runs collected 35 and 8 samples, of which
  4 and 3 were in the hardware CRC32C routine. The inline cases
  collected only 2–7 samples each. These short profiles supplement
  the instrumented WAL timings but cannot rank the inline costs.
  A REPL trial changed the page-location CRC prefix loop to consume
  each word by shifts. It reproduced the existing seeds at boundary
  values but showed no repeatable timing improvement across one
  million calls per pass, so the existing loop remains in use.
  Compact vacuum WAL now uses the existing word-at-a-time octet
  comparator to require byte-for-byte equality with its replayed
  proposal. Three REPL passes over equal pages measured roughly 5.2×
  faster comparisons and detected a changed final byte. Across three
  fresh 6,000-row samples per image, median first FREEZE CPU went
  from 6.78 to 6.08 ms for multi-index int4, 8.33 to 8.25 ms for
  int8, 3.92 to 3.89 ms for ASCII varchar(127), and 148.22 to
  145.69 ms for external text. WAL advance matched on every sample.
  All 12 repeat samples wrote zero WAL on both images. Median
  first-pass allocation changed by at most 13 KiB and candidate
  peak RSS was 0.8–1.1 MiB higher across the four cases.
  The scheduler, restart, promotion and mandatory freeze fixture
  passed on the updated saved image.
  Four focused Rove tests passed, including full-image fallback
  when the compact replay differs in a tuple byte.
  The updated image also passed paired C relation-option and reload
  checks, and LZ4 spill replay through standby restart and promotion.

  On a fresh image after the regex rebase, 90 paired measurements at
  6,000 rows compared ordinary VACUUM, first FREEZE, and repeat FREEZE.
  The ordinary CPU range was 4.40×–11.48× C and first FREEZE was
  4.66×–12.37× C. Both passes allocated 3.17–85.83 MiB and their
  Lisp WAL advance differed by at most eight bytes per workload median.
  Multi-index int4 and int8 generated 2.55× and 3.45× C's ordinary
  WAL volume. ASCII generated 0.97× C's volume and still used 4.40×
  C CPU. The first-pass cost therefore persists without forced freeze,
  and WAL volume alone does not explain the ASCII gap. All 15 Lisp
  repeat samples wrote zero WAL and median repeat CPU was 1.12×–1.47× C.
  The ASCII workload checks every surviving payload after vacuum.

  A retained-WAL scan attributed 443,232 bytes on each multi-index
  integer workload to Lisp heap images. The index images added
  525,312 bytes for int4 and 870,048 bytes for int8. C's complete
  WAL record stream was about 373 KiB in each case, including about
  104 KiB of B-tree vacuum records. The Lisp ASCII heap wrote about
  986 KiB of main-fork images. That case has no index images.
  In 30 alternating ordinary-vacuum samples, enabling the existing
  predecessor tracking reduced median WAL by 22% on int4, 16% on int8,
  23% on network keys, and 48% on external text. ASCII WAL stayed
  flat. Median CPU rose 7.6%–14.8% across all five cases, and external
  text allocated about 44 MiB more despite writing about 24 MiB less
  WAL. Keep predecessor tracking disabled by default while targeting
  the CPU and allocation cost of generating the compact records.
  The compact encoder now reuses an action buffer owned by the vacuum
  scan and copies only its used bytes into each independently owned
  record. WAL advance matched on all 30 alternating samples with
  tracking enabled on both images. Median allocation fell by 0.22 MiB
  for external text and by at most 0.03 MiB for each inline workload.
  Median CPU changed −18.5% for int4, −5.5% for int8, −1.0% for ASCII,
  +3.4% for network keys, and −0.7% for external text. Peak RSS changed
  by at most 1.1%. Compact WAL replay passed the crash-boundary and
  standby promotion checks. The option remains disabled by default.
  Writer-side replay verification also reuses the scan's compaction
  page after the proposed edit is complete. Across 30 alternating
  samples, WAL advance stayed identical. Median external text
  allocation fell another 23.73 MiB and CPU fell 6.4%, with peak RSS
  up 4.6%. The int4, int8 and network cases saved 0.20–0.66 MiB and
  used 1.9–3.9% less CPU. The ASCII holdout allocated the same amount
  and used 1.2% more CPU. Four focused Rove cases and the crash and
  standby promotion checks passed.
  A same-image comparison after both workspace changes measured 72
  samples with tracking enabled and disabled. First FREEZE still used
  2.5%–13.1% more CPU with tracking, despite reducing WAL by
  16.1%–47.7% across indexed workloads. ASCII WAL was unchanged.
  External text and random bytea allocated 19.82 and 3.45 MiB more.
  All 36 repeat samples wrote zero WAL. Mixed compact publications
  were excluded from the existing primary image pool even though they
  stage full images for application on the primary.
  Mixed compact publications now share the pressure scan's pool for
  their resident primary images. Receipt-backed and compressed events
  remain excluded. All 72 alternating samples preserved WAL advance
  with tracking enabled on both images. External text first FREEZE
  allocated 18.04 MiB less, used 7.4% less CPU, and had 2.1% lower peak
  RSS. An instrumented run observed six compact-path and 13 full-path
  checkouts. Allocation was flat on the other five workloads. Their
  CPU medians ranged from −17.1% to +63.5%, including the int8 sample
  set with flat allocation and WAL volume. Four Rove checks and live
  pressure, crash, and standby promotion checks passed.

  Primary page WAL encoding now writes contributors in one pass,
  consuming internal provenance markers without allocating a filtered
  list. A REPL comparison with interleaved markers and four contributors
  eliminated about 6.1 MiB per 200,000 encodes. In 72 alternating
  default-path measurements, WAL advance stayed identical and all
  36 repeats wrote zero WAL. Median first FREEZE CPU changed +2.1%
  on int4, +0.7% on int8, −7.4% on ASCII, −3.8% on network keys,
  −5.6% on external text, and −0.5% on random bytea. Peak RSS changed
  by at most 1.0%. Four focused Rove checks and the live crash,
  pressure, and standby promotion checks passed.

  Compact publication now reuses the most recent full-image apply buffer
  after a successful disk-spool append. An 8,000-row external-text
  probe observed two spilled compact batches and five buffer reuses.
  At a 4,096-page dirty limit, 24 alternating measurements over external
  text and random bytea preserved WAL advance. First FREEZE allocated
  20.02 and 4.07 MiB less, and CPU fell 2.0% and 0.1%. Peak RSS rose
  0.2% and 3.6%. At the default dirty limit, 72 further measurements
  had essentially flat allocation and matched WAL. Live pressure,
  crash, and standby promotion checks passed.

  The preceding saved-image baseline passed 72 paired measurements with
  6,000 rows and a checkpoint before FREEZE. First-pass median CPU was
  7.38×, 11.45×, 4.31×, 7.97×, 9.28×, and 7.92× C for multi-index
  int4, multi-index int8, ASCII varchar(127), external text, external
  bytea, and composite network keys. Lisp allocated 3.17–194.83 MiB
  and peak RSS was 100.9–146.3 MiB (2.05×–4.96× C).
  Repeat FREEZE used 0.35×–1.66× C CPU and wrote no Lisp WAL.
  The P13 TID-reuse image passed 60 paired measurements with 6,000
  rows and a checkpoint before FREEZE. The default integer workloads
  use one index each.

  | Case | First CPU / C | Peak RSS / C | Lisp allocations (MiB) | Repeat CPU / C |
  | --- | ---: | ---: | ---: | ---: |
  | Indexed int4 | 7.25× | 5.12× | 2.41 | 1.38× |
  | Indexed int8 | 7.47× | 5.10× | 2.66 | 1.30× |
  | ASCII varchar(127) heap | 4.41× | 4.87× | 4.42 | 1.52× |
  | External text | 8.16× | 2.82× | 121.89 | 1.43× |
  | External bytea | 9.48× | 2.04× | 194.88 | 0.32× |

  Repeat FREEZE generated no Lisp WAL. First FREEZE GC CPU medians
  were 10.35 of 162.77 ms on external text and 13.80 of 216.07 ms
  on external bytea. The three inline cases reported zero median GC CPU.

  A fresh image with the current scalar evaluator passed another 36
  measurements using the same sample count, row count and checkpoint.
  Multi-index int4, int8 and network keys used 10.23×, 12.76× and
  10.03× C CPU on first FREEZE. Peak RSS was 4.92×, 4.94× and 4.59×,
  and Lisp allocated 3.16, 3.85 and 8.15 MiB. Repeat FREEZE used
  1.30×, 1.22× and 1.27× C CPU and generated no Lisp WAL. The same
  image passed the scheduler, restart, promotion and mandatory freeze
  fixture, paired C relation options and threshold reload, and compressed
  spill WAL replay through standby restart and promotion.

  Manual VACUUM and ANALYZE retain explicit public qualification through
  lookup. The paired client fixture runs ANALYZE and VACUUM FULL with
  FREEZE and ANALYZE enabled, with `public` absent from the search path.
  It checks the analyzed row estimate and the rewrite's OID and new
  filenode. The vacuum benchmark uses qualified targets and passed
  60 paired FREEZE, repeat FREEZE and ANALYZE measurements at 6,000
  rows. First-pass CPU was 4.23–9.08× C and peak RSS was 2.02–5.07×.
  Repeat FREEZE advanced no Lisp WAL in any sample.
  Manual VACUUM and ANALYZE also accept explicit relation lists. VACUUM
  performs wraparound admission and takes a fresh statement snapshot
  for each target. The paired fixture checks that FULL rewrites both
  qualified relations and ANALYZE records each row estimate. The lazy
  FREEZE fixture checks both heap and TOAST effects on the first target
  and advancement of the second target's frozen XID and page count.
  The full scheduler, restart, promotion and mandatory freeze fixture
  passed on the same image as the 161-scenario-per-engine client matrix.
  The relation list is resolved under the write lock before either
  command starts work. The paired fixture confirms that a missing later
  target returns SQLSTATE 42P01 without rewriting or updating statistics
  on the first target. Execution checks each resolved OID again so a
  repeated target can use its descriptor after VACUUM FULL replaces it.
  The repeated-target probe passed on both engines. The psql 20devel
  matrix and full scheduler, restart, promotion and mandatory freeze
  suite passed on the preflight image.
  The scheduler fixture also passed a concurrent DDL probe that pauses
  VACUUM on its first target. VACUUM emits a 42P01 warning for the
  dropped second target, leaves its same-name replacement untouched,
  and freezes and analyzes the truncated third target under its original
  OID. The full fixture passed again on a fresh image built after the
  rebase onto `cea017a2638`.

  A B-tree leaf rebuild trial validated and copied surviving plain entries
  in one traversal after the first deletion. C's `btvacuumpage` collects
  deletable offsets during its tuple scan. Two focused Rove tests passed,
  including malformed and segmented keys. At 6,000 rows, 36 alternating
  runs measured CPU changes of −5.5%, −2.0% and −7.5% for multi-index
  int4, int8 and network keys. Unindexed ASCII, external text and external
  bytea changed −3.6%, −0.6% and −2.3%. At 30,000 rows, 24 alternating
  runs changed the multi-index cases by −2.9%, +2.5% and −1.6%, with
  unindexed ASCII at −5.3%. WAL advance matched throughout and median
  allocation moved by at most 0.2%. The trial was reverted after the
  larger run failed to reproduce the indexed gains.

  The vacuum harness now accepts `--measure-io` for Linux process I/O
  counters. In 72 alternating same-image measurements, positional
  relation I/O reduced median first-pass CPU by 0.8%–11.8% across
  the six cases. WAL advance and median read/write call counts matched
  in every case. The largest peak RSS increase was 2.85 MiB on external
  text. The switch remains opt-in.
  External text issued 9,789 read and 6,289 write calls, and external
  bytea 14,746 and 9,456. One C sample per case recorded 3 reads in each
  backend, with 2,352 and 5,109 writes. The Lisp counters cover the whole
  server and the C counters cover the query backend. The counts point to
  repeated page and WAL traffic in pg-lisp beyond the choice of syscall.
  A 72-measurement A/B with and without the explicit checkpoint kept
  median read and write counts identical in all six cases. WAL was
  identical for inline values and differed by only 208 bytes for each
  external case. External CPU medians changed by less than 0.5%.
  A separate instrumented pass counted 9,224 relation page reads for
  external text and 12,495 for external bytea. The TOAST heap accounted
  for 9,000 reads across 3,000 blocks on text and 12,000 across 6,000
  blocks on bytea. Indexed int4, int8 and network heap blocks were read
  three times each, while the unindexed ASCII blocks were read once.
  Neither the dirty spill fill nor the WAL receipt reader ran in
  these probes. Linux reported no device read bytes, so this repeated
  traffic was served from the OS cache.
  A phase probe attributed 3,039 and 3,045 relation-page reads to
  external text and bytea reaping before publication, and another
  3,046 and 3,054 to the comparison and publication calls within
  reaping. The indexed int4, int8 and network cases each had one read
  in each reaping stage per affected heap block. The C path iterates
  the reaping blocks through a read stream and edits under buffer
  locks. Pg-lisp releases the proposal read before revalidation, so
  replacing the second read requires a mechanism that detects writes
  between proposal and publication.
  An opt-in reaping path holds the existing writer lock from the
  source read through heap and visibility-map staging for one page.
  Pressure commits and FSM updates run outside that scope. Compact
  redo and the initial scan retain byte revalidation. In 72
  measurements the path saved 27, 27, 3,039, 3,045, and 80 read calls
  for indexed int4, int8, external text, external bytea and network
  keys respectively. ASCII was unchanged. WAL and write counts
  matched. First-pass CPU fell 5.2%, 4.5% and 9.6% for int4, int8
  and external text, and rose 1.7% for external bytea.
  In a 60-measurement repeat, CPU fell 4.1% for external bytea and
  5.8% for external text and was flat for network keys. External
  peak RSS increased by about 0.5 MiB.
  A concurrent writer on a separate table repeatedly updated an
  indexed row in one transaction during each first-pass FREEZE.
  Across five runs per mode, the median per-run UPDATE p99 rose from
  13.2 to 31.1 ms for external text and from 13.1 to 24.6 ms for
  bytea. UPDATE throughput fell 36% and 32%, while median UPDATE
  latency stayed near 0.8 ms. The network-key holdout completed only
  about a dozen updates per run and showed 11% lower throughput.
  The writer committed after FREEZE, and every run verified the final
  value. These measurements exclude the writer's commit latency.
  The locked-reaping trial was reverted after this comparison.
  A same-image trial borrowed reaping pages from the existing clean-page
  cache to reuse each read during validation under the original lock
  scope. Across 72 alternating first-pass and repeat measurements it
  removed 27 reads each for indexed int4 and int8, 80 for network keys,
  and 3,039 and 3,045 for external text and bytea. Write counts and WAL
  advance matched. First-pass CPU improved by 0.8% for int4 and 2.5%
  for network keys, and increased by 14.1% for int8, 0.6% for external
  text, and 1.3% for external bytea. Each external case allocated about
  24.8 MB more for cache-owned pages. The unindexed ASCII control used
  the same read count. The trial was reverted because the read savings
  did not improve CPU across the holdouts.
  A second same-image trial validated scratch-backed reaping reads
  under the WAL lock using a storage mutation serial. It avoided the
  same 27, 27, 80, 3,039 and 3,045 read calls for indexed int4, int8,
  network keys, external text and external bytea respectively, with
  unchanged write counts and WAL advance. The 72 measurements showed
  no allocation increase, but first-pass CPU changed by +2.3%, +0.5%,
  −0.4%, +3.2% and −1.0% respectively. The ASCII control had unchanged
  read and write counts. Bypassing the reread without allocating cache
  pages therefore showed no consistent CPU gain. The storage serial
  and new validation path were reverted.
  A current saved-image profile timed first-pass FREEZE across seven
  cases. Maintenance commit accounted for 75.7 and 119.4 ms of process
  CPU on external text and bytea, including 28.7 and 47.7 ms traversing
  the primary page spool. Location-bound page checksums took 18.2 and
  28.3 ms across all phases. These inclusive timings overlap and
  include probe overhead. No receipt-backed apply ran in this profile.
  An isolated control-REPL trial routed eligible maintenance batches
  of at least 256 pages and over 1 MiB to the uncompressed local WAL
  receipt path, leaving the actual spool budget unchanged. Across 84
  alternating measurements, this selected 16, 23 and 4 batches per
  first pass for external text, bytea, and random external bytea. WAL
  advance and write counts matched, but CPU rose 17.4%, 23.4% and
  15.8%, with allocation up 98.6, 142.9 and 25.3 MB. The four inline
  holdouts selected no receipts and stayed within 3.1% of control CPU.
  The existing receipt threshold remains in place.
  A same-image trial wrote full pages directly from their validated
  WAL record spans. It retained the storage checksum and address checks,
  and compact or compressed pages still reconstructed into scratch.
  Across 84 measurements, median first-pass CPU changed −0.8%, −0.3%,
  −2.4%, +0.8%, +1.4%, −3.2%, and −1.7% for int4, int8, ASCII,
  external text, external bytea, network keys, and random external bytea.
  Read and write counts, WAL advance, and allocations were effectively
  unchanged. Peak RSS increased 2.6% for external text. The trial was
  reverted after failing to improve CPU on both large external cases.
  A saved-image feasibility probe reconstructed full images from the
  dirty references already transferred to the publication FIFO. It
  compared each reconstructed page byte-for-byte with the encoded WAL
  span, then verified the same reference was still owned by the FIFO
  head and reproduced the bytes and destination presented to SMGR after
  WAL flush. For the seven workloads in the same order, all 119, 161,
  124, 6,198, 9,322, 342 and 1,865 images matched. All references were
  resident at the default budget. Forcing a zero-page resident budget
  in separate 600-row int4, network and random bytea runs exercised
  spill reads for 13, 34 and 933 images, all of which matched. The
  probe retained the production apply path. A manifest-based apply
  still needs a bounded ownership design, a whole-record validation
  check before writes, and a crash oracle that independently decodes
  durable WAL and compares it with actual writes.
  A disposable same-image prototype applied eligible resident,
  uncompressed maintenance pages from their FIFO-owned references.
  It validated every encoded record before the terminal, then restored
  its recorded stamp into scratch and used checked SMGR writes after
  WAL flush. The original path handled other publications. In 84
  alternating measurements, first-pass CPU changed +2.6%, −21.5%,
  +0.3%, +1.4%, −2.5%, −3.5%, and −5.3% in the same seven-case order.
  Peak RSS rose 3.9% and 6.9% for external text and bytea. Allocation
  changed by less than 1%, read and write counts and WAL advance
  matched, and repeat FREEZE wrote no WAL. This prototype was confined
  to synchronous disposable runs. The uneven CPU gains and external
  peak RSS increases do not justify promoting it to the shared path.
  The heap page scan returns its seven results directly, avoiding a result
  list per accepted page. The source borrow is released before the advisory
  FSM update. The full scheduler, restart, promotion and mandatory freeze
  fixture passed. A 32-measurement source-launcher run at 6,000 rows covered
  indexed int4, int8 and network keys plus external bytea. First-pass
  CPU was 11.21×–39.09× C, peak RSS was 2.82×–7.09× C, and Lisp
  allocation was 2.98–204.71 MiB. Repeat FREEZE used 0.40×–1.60× C CPU
  and wrote no Lisp WAL. This run measures the current path against C.
  An inlining trial for the two tuple XID normalization functions passed
  32 baseline and 32 trial measurements across the same four workloads.
  Median first-pass Lisp CPU changed by +28.2%, +5.6%, −1.2%, and
  −11.2% in case order, with identical WAL medians. The first int4
  trial included a cold compile, so its elevated peak RSS is unsuitable
  for comparing deployments. The second int4 sample also ran slower.
  Allocation stayed within 15 KiB. The trial was reverted because the
  external bytea improvement did not extend to both integer holdouts.
  A fresh 32 MiB GC-interval saved image passed 72 checkpointed paired
  samples at 6,000 rows. First-pass CPU was 11.50×, 13.79×, 4.57×,
  9.70×, 11.53×, and 10.47× C for multi-index int4, multi-index int8,
  ASCII varchar(127), external text, external bytea, and network keys.
  Peak RSS was 99.2–156.9 MiB on Lisp, or 2.19×–4.87× C, and
  first-pass allocation was 3.21–205.00 MiB. All six repeat medians
  took 0.36×–1.78× C CPU and wrote no Lisp WAL. A separate 12-sample
  holdout with 1,200 independent random external bytea values took
  13.66× C CPU initially and 5.73× on repeat. Its Lisp repeat samples
  took 0.25, 5.54, and 5.25 ms with zero WAL in all three. Peak RSS
  was 145.5 MiB, or 4.47× C, on its first pass.
  The random-bytea repeat outliers reproduced in six fresh saved-image
  runs using the original benchmark sequence. Sampling SBCL GC CPU
  through the existing allocation probe measured 4.63–5.66 ms of GC and
  5.47–6.63 ms of process CPU during the repeat, with zero WAL in every
  sample. GC accounted for 83–86% of measured CPU. Three more runs moved
  an explicit collection before the timer and measured 0.23–0.44 ms
  during repeat with zero additional GC. This diagnostic moves the cost
  outside the timer. Production GC settings and timing remain unchanged.
  The vacuum harness accepts `--measure-gc` to report GC CPU in nanoseconds.
  It reads the counter through the existing allocation probe and leaves
  total CPU intact. The C rows report null because the counter is Lisp-only.
  Five first-pass allocation profiles found that page-vector copies account
  for 21–44% of sampled allocation regions. Two common callers are dirty
  WAL-page staging and visibility-map updates. A trial borrowed the map
  page and staged a replacement only when its requested bits differed.
  A focused Rove test and the live restart, promotion and mandatory freeze
  suite passed. In 72 alternating saved-image measurements, first-pass
  CPU changed −1.2%, −2.3%, +0.2%, −1.0%, +1.6%, and −1.1% across
  int4, int8, ASCII, external text, external bytea and network keys.
  WAL medians matched. External bytea allocated 0.33 MiB more, and peak
  RSS rose 1.9–5.4 MiB across the six cases. The trial was reverted.
  Owned WAL reads now keep the private page from a disk or spilled-page
  read and copy shared resident pages. An isolated REPL comparison of
  1,024 reads saved 8.4 MB of allocation on each owned path with identical
  bytes. Resident reads retained their independent copy. Three focused
  Rove tests and the live restart, promotion and mandatory freeze suite
  passed. Across 84 alternating saved-image measurements, first-pass CPU
  changes varied from −16.2% to +7.1%, allocation moved by at most
  0.04 MiB, and WAL medians matched. The comparison spans other source
  changes and does not isolate a workload-level CPU or RSS gain.
  A saved-image trace of the two active WAL maps at maintenance handoff
  found equal page and contributor counts throughout seven workloads.
  Indexed integer publications ranged from 17 to 41 pages, ASCII used
  124, and network keys ranged from 29 to 111. External text jumped
  from 40 to 3,000 pages, and external bytea jumped from 46 to 4,097.
  Random bytea jumped from 10 to 1,201. Previous publication size is
  therefore a poor estimate for the next TOAST phase. In a separate
  REPL probe using the observed counts and the same three-part keys,
  exact presizing cut allocation per 4,097-entry map from 485 to 131 kB,
  and per 27-entry map from 2.94 to 0.98 kB. The probe excludes the cost
  of inaccurate estimates and changes no production code.
  A bounded scan-size hint then reserved both empty active maps under
  the WAL lock before the first accepted heap write. The live scheduler,
  restart, promotion and mandatory freeze suite passed, and all 84
  alternating measurements had matching WAL medians. External text,
  external bytea and random bytea allocated 485, 776 and 131 KiB less,
  while their first-pass CPU rose 1.8%, 3.0% and 3.1%, respectively.
  Int4, int8, ASCII and network CPU changed +1.4%, −2.7%, −1.7% and
  +5.3%. The trial was reverted because the allocation savings were
  accompanied by higher CPU on the external and network holdouts.
  A Linux `memcmp` trial compared wide page and key spans. In an isolated
  run of 100,000 equal 8 KiB comparisons, inlining the foreign-call
  wrapper took 11 ms versus 93 ms for the Lisp loop and eliminated
  3.2 MB of pointer boxing. All 84 alternating saved-image measurements
  of the inlined version and control passed with matching WAL medians.
  First-pass CPU changed −3.0%, +3.2%, −2.5%, −0.6%, +1.4%, +2.2%,
  and −0.8% for int4, int8, ASCII, external text, external bytea,
  network keys, and random external bytea. Allocation changed by less
  than 5 KiB and peak RSS rose 0.3–0.9 MiB. The trial was reverted
  because the isolated comparison gain did not generalize to VACUUM.
  A saved-image probe then counted physical storage reads during one
  first-pass FREEZE per workload. It matched clean-page revalidation by
  main fork, relfilenode and block, excluding visibility-map reads.
  Indexed int4, int8 and network revalidated 27, 27 and 80 pages from
  storage, taking 0.03–0.08 ms inside the read routine. Unindexed ASCII
  made no physical revalidation reads. External text, external bytea
  and random bytea reread 3,039, 3,045 and 609 pages, taking 3.08, 3.12
  and 0.62 ms. All physical storage reads in those three workloads took
  56.47, 43.36 and 5.35 ms, respectively. The probe includes its own
  per-read timing overhead. Revalidation rereads account for a small
  share of first-pass CPU, so the exact compare-and-publish check stays.
  A second probe timed dirty staging and WAL publication on the same
  image. Maintenance commit took 3.10, 3.25, 1.55, 79.80, 136.52,
  3.72 and 26.11 ms in case order, including 1.30, 1.15, 0.63, 33.51,
  66.58, 1.14 and 9.51 ms appending page records. Staging spilled main
  pages cost 17.41 ms for text, 23.42 ms for bytea and 2.93 ms for random
  bytea. Every visibility-map staging reference stayed resident in this
  probe. These are inclusive timings from one run per case.
  The existing batched page-write switch passed 84 alternating
  same-image measurements across the seven workloads with matching WAL
  medians. First-pass CPU changed −9.7%, +17.0%, −3.2%, −10.0%, −3.1%,
  −1.2% and +18.9% in case order. It added 89–617 KiB of allocation
  and raised peak RSS by 12.8 MiB on random bytea. It remains opt-in.
  A disposable REPL prototype published accepted heap edits after every
  384 heap-page writes, including the reaping phase. It kept the
  existing dead-TID batches and index-cleanup boundaries. All 56
  alternating measurements passed. It added 14, 21 and 4 maintenance
  commits for external text, bytea and random bytea. Their first-pass
  CPU fell 12.1%, 18.0% and 10.8%, with peak RSS down 9.9, 7.7 and
  2.4 MiB. Allocation rose 40.6 and 57.0 MiB for text and bytea and
  fell 10.0 MiB for random bytea. Other workloads never crossed the
  prototype threshold and their CPU moved within 2%. WAL advance fell
  20.4% and 6.9% for text and bytea and rose 0.05% for random bytea.
  Repeat FREEZE wrote no WAL. Lowering the spool budget to 2 MiB only
  for the early commits increased allocations and regressed random
  bytea 11.1%, so the default spool budget remains the control.
  The prototype used an accepted-page count. A production trial needs
  to recheck shared dirty-page pressure under the publication fence
  and exercise interruption, concurrent writes and crash recovery.
  The guarded implementation rechecks active dirty pages under the WAL
  lock after accepted heap writes reach three quarters of the resident
  budget. It does this during scanning and reaping, without changing
  logical dead-TID batches or heap/VM atomicity. A forced eight-page
  budget test crashes before and after the first early terminal, checks
  that both indexes retain their entries until the normal index phase,
  and replays a torn page from an early reaping terminal. A same-page
  concurrent UPDATE forces one rejected VACUUM proposal and survives
  the rescan. The full scheduler, restart, promotion and mandatory
  freeze suite passed, including receipt-backed LZ4 replay.
  A Rove test checks that a predecessor taking the active pages makes
  the pressure check a no-op, that an insufficient count preserves
  the staged replacement, and that crossing the threshold drains the
  predecessor before applying its replacement.
  All 84 alternating saved-image measurements passed. First-pass CPU
  changed −3.5%, −4.2%, +5.6%, −13.5%, −14.3%, +5.3% and −14.9%
  in case order. No early publication was needed for the four inline
  workloads. External text and bytea allocated 40.6 and 57.0 MiB more,
  while random bytea allocated 10.0 MiB less. Peak RSS changed by
  +0.6, −16.5 and −1.7 MiB on those three workloads. Against the
  separate C control, their first-pass CPU ratios were 6.69×, 7.02×
  and 9.69×, and peak RSS ratios were 2.93×, 2.04× and 3.58×.
  The overall CPU and peak RSS goals remain open.
  Early heap publication now recycles retired copies of the private
  proposal workspace. One scan at a time may retain a pool, capped by
  the watermark at 3 MiB by default. Retirement skips registered
  readers, and unregistered readers finish copying while WAL still
  owns the source. A Rove test forces reuse with a borrowed version,
  an owned read and a borrow-limit fallback still live. The forced
  pressure fixture checks ownership release after a successful scan
  and after a cooperative stop while the pool is held.
  All 84 same-image measurements passed with matching WAL medians.
  External text, bytea and random bytea allocated 43.9, 67.4 and
  11.0 MiB less, and first-pass CPU fell 5.1%, 2.8% and 3.5%.
  Peak RSS changed −2.7, +5.8 and −6.4 MiB. The four inline workloads
  never acquired the pool and their first-pass CPU varied between
  −2.7% and +3.3%.
  The vacuum harness now includes a network-key holdout with an integer
  primary key and two composite indexes on inet and inet[] values. The
  arrays include IPv4, IPv6, a NULL element, and a negative lower bound.
  A saved-image run passed 48 measurements at 6,000 rows, with three
  alternating samples per engine, case, and freeze phase. Initial
  network freeze used 9.30× C CPU, 107.1 versus 23.7 MiB peak RSS,
  and 8.15 MiB of Lisp allocation. Initial CPU ratios for the int4,
  int8, and external bytea controls were 8.17×, 11.67×, and 12.59×.
  Repeat CPU was 1.45× for network keys, and both engines wrote zero
  repeat WAL for all three multi-index cases.
  The same saved image passed 48 more measurements with the opt-in
  LZ4 spill writer. Initial external bytea WAL fell 52.0% and Lisp
  allocation fell 11.0%, with median CPU 16.9% lower and peak RSS
  1.0% higher. WAL was byte-for-byte unchanged in size for the three
  multi-index cases. Network median CPU moved 17.5% between runs with
  flat allocation and RSS, which does not establish a compression gain
  on that workload. The shared first-pass CPU target remains open.
  Plain B-tree leaf rebuilds now pack survivors with local page offsets
  and publish the replacement header once. A 48-measurement paired run
  and a 48-measurement alternating saved-image comparison passed. In
  the alternating comparison, initial Lisp CPU fell 6.7% for int4,
  11.8% for int8, and 12.8% for the composite network keys. External
  bytea rose 2.9%. WAL size was unchanged, and allocation and peak
  RSS changed by at most 0.9% across the four cases.
  The full live freeze suite passed, including network-index crash recovery.
  A follow-up cached the source leaf's upper offset during validation.
  All 48 alternating measurements passed with unchanged WAL. Initial
  CPU changed −4.0% for int4, −1.7% for int8, −1.1% for network keys,
  and +3.5% for external bytea. The trial was reverted because the
  modest gains did not generalize to the external holdout.
  A first-pass FREEZE CPU profile excluded population and DELETE and
  sampled one interval per case at 1 ms. The two indexed integer cases
  used 120,000 rows and spent 12 of 31 and 8 of 34 inclusive samples
  in B-tree leaf cleanup. At 12,000 external rows, read, write and
  syscall frames accounted for 26 of 80 samples for text and 52 of 124
  for bytea. WAL CRC accounted for another 10 and 6 respectively.
  The ASCII heap profile had 14 samples, too few for a firm ranking.
  Recovery validates staged page records and the sealed spool without
  constructing discarded page images. The apply pass decodes directly
  from the spool event instead of copying its raw payload first. A
  focused 22,400-page REPL comparison of the three decoder passes
  reduced median allocation from 925 MB to 186 MB and CPU from
  123 ms to 44 ms. It excludes spool I/O and page application and
  does not measure first-pass FREEZE. Six Rove recovery tests passed,
  including late corruption, ordering, and cleanup.
  Recovery also reuses the bounded spool event buffer. In a separate
  400-record, 12,800-page spilled-spool preflight, allocation fell
  from 105.1 MB to 0.26 MB and median CPU from 23.3 ms to 16.2 ms.
  The six recovery tests passed with buffer reuse enabled.
  Each recovery spool pass also reuses one scratch page across compressed
  records. A 16,000-image LZ4 validation-only REPL run reduced median
  CPU from 51.7 ms to 11.8 ms and allocation from 131.3 MB to below
  25 kB in every reuse run. The ownership test overwrites the scratch
  page and verifies that decoded page images and contributors survive.
  The strict build from an empty compiler cache caught four issues
  across portal invalidation, WAL receipt declarations, scan range
  definition order, and the optional LZ4 loader's error handler.
  After fixing them, the strict build and full physical-reader suite
  with the LZ4 writer enabled passed.
  The full WAL crash-recovery suite passes with the default SBCL heap,
  including the catalog fixture that spans WAL segments. Catalog DDL
  now prints UTF-8 directly into the WAL envelope in bounded chunks
  and backfills both byte counts. A Rove test checks exact compatibility
  with the previous encoding across a chunk boundary, with Unicode and
  printer escapes.
  Reusing the decompression scratch in primary publication was also
  tried with the optional LZ4 writer. The control and trial each passed
  60 paired samples with identical WAL advance. First-pass Lisp CPU
  changed by 0.0%, +2.0%, −0.9%, +1.1%, and +0.2% in case order.
  Allocation savings were at most 0.24 MiB. The primary trial was
  reverted, while recovery retains its measured scratch reuse.
  The one-pass B-tree leaf trial builds a replacement only after finding
  the first dead TID and copies subsequent survivors as it validates
  them. Segmented keys retain full validation and decoding. Two focused
  Rove tests and all 60 paired 6,000-row FREEZE samples passed. Median
  initial CPU was 10.50×–52.07× C and repeat CPU 0.45×–2.22×. Repeat
  wrote zero Lisp WAL. Against a fresh 60-sample control, initial CPU
  changed by −1.1%, −2.7%, −9.4%, −2.3%, and +0.4% in case order.
  The largest change was in the unindexed ASCII control. WAL advance
  was identical, and allocation differences stayed within 0.08 MiB.
  The trial was reverted because the measured indexed gains were small
  relative to the variation in the unaffected case.
  A second trial skipped compaction when indexed VACUUM reaped storage-less
  LP_DEAD line pointers. Two 60-sample runs showed 9.5% and 5.2% lower
  first-pass CPU on indexed int4 and int8 with identical WAL advance.
  Checkpoint review found that the first Lisp prune clears the indexed
  line pointer but leaves its old tuple bytes. C PostgreSQL reclaims
  those bytes during the earlier prune. The trial was reverted to
  preserve heap space reclamation, which the indexed reaping and
  torn-page recovery fixture now checks explicitly.
  Page compaction now carries the destination upper offset locally and
  writes it once. It leaves already-cleared LP_UNUSED words untouched.
  A same-process comparison reproduced the previous bytes with dirty
  scratch and mixed live, dead, and unused items. Median CPU fell
  about 3%–21% across five tuple widths from 32 to 2,040 bytes.
  In a separate 60-sample paired FREEZE run, first-pass Lisp CPU changed
  by −4.0%, −2.2%, +3.4%, +0.1%, and −1.7% in case order, with
  identical WAL advance. The end-to-end gain is small and varied by
  workload. Both generated compaction properties passed.
  A focused compaction regression also checks that the recovered space
  becomes available, surviving tuple bytes stay intact, and insertion
  reuses LP_UNUSED while the indexed LP_DEAD slot stays reserved.
  A follow-up handed the compacted workspace directly to vacuum
  publication, saving one 8 KiB copy per compacted page. In a separate
  60-sample paired run, CPU changed by −1.3%, −0.9%, −10.1%, +0.3%,
  and +10.4% in case order with identical WAL advance. This trial was
  reverted after the gains failed to generalize to external values.
  VACUUM reuses independent source and comparison page-borrow handles
  for each relation scan. A dynamic-extent trial produced no allocation
  savings with this compiler. Reusing the handles saved 1.6 MB per
  50,000 resident page reads in a same-process probe. Across 60 paired
  FREEZE samples, first-pass allocation fell by 65, 27, 19, 345 and
  612 KiB in case order, with identical WAL advance. CPU changes ranged
  from −5.1% to +1.1% and peak RSS changes from −0.17 to +0.44 MiB.
  A Rove test verifies handle cleanup and reuse after a nonlocal exit.
  Reentrant acquisition of the same handle fails without releasing the
  outer borrow or changing its reader count.
  A trial put VACUUM's cold source reads in the existing shared clean
  cache so the comparison could use the same validated page. Across
  two 60-sample paired runs, first-pass CPU changed by +0.2%, +1.7%,
  −4.0%, +2.3%, and +2.3% in case order, with identical WAL advance.
  External text and bytea each allocated about 24 MiB more, and peak
  RSS increased by 3.52 and 5.25 MiB. The trial was reverted.
  A single-read design can use an opaque, temporary clean-cache entry
  tied to the exact page key. The entry must never expose the scratch
  bytes to ordinary readers. Existing write, reset and cache eviction
  paths invalidate it. Publication must check the entry and the absence
  of a newer WAL or private page under the same locks used to stage the
  edit. If any check fails, reread and compare the page bytes. Verify
  same-LSN physical rewrites, concurrent staging, checkpoint and fork
  reset, cache eviction and cleanup on unwind before enabling it.
  An experimental implementation of the opaque entry passed indexed
  reaping and torn-page recovery. The 60-sample paired FREEZE trial
  changed first-pass CPU by +8.3%, +1.8%, +1.7%, −3.9%, and +0.4%
  in case order, with identical WAL advance. Allocation stayed within
  265 KiB of the control, and peak RSS rose 3.02 MiB for external
  bytea. The prototype was reverted after the CPU gain failed to
  generalize.
  Run `python3 src/lisp/t/vacuum-performance.py --postgres-bin <bin>`.
  Two fresh runs compared the default and optional LZ4 writers across
  120 measurements at 6,000 rows, with first-pass and repeat FREEZE.
  The default writer used 10.95×–49.26× C CPU and 2.67×–7.09× C
  peak RSS on the first pass. All five repeat cases met the CPU target
  at 0.43×–2.03× C and generated zero Lisp WAL.
  LZ4 cut first-pass WAL by 76.2%, 77.9%, 94.7%, 98.0%, and 98.1%
  in case order. Lisp CPU rose 47.8%, 60.7%, and 48.6% on the three
  narrow workloads and fell 3.3% and 11.8% on external text and
  bytea. Allocation rose by 0.97–1.12 MiB in the narrow cases and
  fell by 15.87 and 21.44 MiB in the external cases. Peak RSS changed
  by −0.15 to +2.57 MiB. Keep the optional writer outside the default
  path while qualifying a redo representation across all five cases.
  A 6,000-row process-I/O screen placed the counters around the
  first-pass operation. Pg-lisp issued 146–188 read calls and
  129–159 write calls in the three narrow cases. External text and
  bytea issued 14,925 and 22,174 reads and 11,260 and 16,398 writes.
  The counters cover the whole Lisp server and just the C connection
  backend. C's background writer and WAL writer are outside that
  measurement, so these counts do not measure an engine-wide ratio.
  Reusing the two private WAL page-batch hash tables passed all 60
  samples with identical median WAL advance. CPU changed by −3.2%,
  +5.6%, −10.3%, −1.5%, and +0.4% in case order. Allocation fell
  5.06 and 7.65 MiB on external values, with smaller savings on the
  other cases. External bytea peak RSS rose 7.08 MiB. The trial
  was reverted because the CPU and RSS changes did not generalize.
  Add `--measure-wal` to record the cluster WAL insert-position advance for
  each vacuum phase. The LSN probes run outside CPU and allocation capture.
  Three paired 6,000-row samples measured median Lisp/C WAL advance of
  12.37×, 14.14×, 26.14×, 131.98×, and 81.80× for ordinary vacuum in
  the case order below. Initial FREEZE measured 11.07×, 12.65×, 21.75×,
  124.53×, and 116.01×. Repeat FREEZE advanced the Lisp WAL by 909–2,774
  bytes per case. C advanced 17,008 bytes for external bytea and zero for
  the other cases. These measurements include record framing and segment
  padding. The next measurement is the share of heap and TOAST images
  eligible for zero-gap omission, as in C's full-page image assembly.
  The full scheduler, restart, promotion and mandatory-freeze fixture
  passed again on the Common Lisp regex base after selective catalog
  acceptance. A fresh 6,000-row FREEZE and repeat run passed all 60
  samples. Initial median Lisp/C CPU in case order was 11.97×, 12.05×,
  11.70×, 48.98×, and 41.42×. Peak RSS was 7.13×, 7.10×, 6.80×,
  3.59×, and 2.75×. Repeat FREEZE wrote no Lisp WAL in any case and
  reached median CPU ratios of 1.74×, 2.00×, 2.35×, 5.92×, and 2.76×.
  Lisp allocation ranged from 2.42 to 206.11 MiB initially and from
  0.12 to 0.95 MiB on repeat.
   The post-B-tree-change 20,000-row run passed all 60 samples with
   the default WAL writer. Initial median Lisp/C CPU in case order
   was 17.98×, 15.91×, 11.43×, 41.59×, and 12.02×. Peak RSS ratios
   were 6.51×, 6.40×, 5.69×, 1.87×, and 1.34×. Initial allocation
   ranged from 7.47 to 577.60 MiB. Repeat FREEZE wrote no Lisp WAL
   and allocated 0.15–2.68 MiB, but CPU was still 12.69× C for
   external text and 7.66× for external bytea. The three narrow
   repeats came in at 1.62×–2.33×.
   Repeating FREEZE 80 times after a 6,000-row load put 32 of 40
   external-bytea CPU samples and all 21 external-text samples in
   visibility-map status lookups. VACUUM now tests a complete
   all-frozen batch using borrowed visibility pages when no per-page
   callbacks are needed. It preserves batch progress and the original
   scan for mixed or missing map pages. In the 60-sample paired run,
   repeat CPU was 1.44×, 1.74×, 2.05×, 1.37×, and 0.48× C in case
   order. Repeat allocations were 0.15–0.20 MiB and Lisp wrote no WAL.
   Initial FREEZE still used 11.14×–51.50× C CPU. Rove covered map
   boundaries, missing pages, batched notifications, and late deaths.
   The full scheduler, restart, promotion and mandatory-freeze fixture
   passed with the batch check enabled.
   At 20,000 rows, all 60 paired samples also passed. Repeat FREEZE
   took 1.93×, 2.06×, 2.00×, 1.42×, and 0.51× C CPU in case order.
   External text and bytea repeat CPU fell 89.2% and 93.4% from the
   same-size baseline, with allocations down from 1.45 and 2.68 MiB
   to 0.23 and 0.20 MiB. Initial WAL advance matched the baseline in
   all five workloads. Initial CPU still exceeded the 3× target.
   A direct-span apply trial wrote validated raw images from their
   containing WAL record. At 6,000 rows all 60 samples passed and
   WAL advance was identical. Initial Lisp CPU rose 13.8%–17.7% in
   the narrow cases, fell 2.0% for external text, and stayed within
   0.1% for external bytea. Repeat cases also moved across builds
   despite writing no Lisp WAL. The trial was reverted.
   An offline redo screen read the completed FREEZE page-image
   batches and compared heap and TOAST images to physical
   post-DELETE predecessors. Each eligible byte-range patch
   reconstructed the stamped output exactly. Counting only
   predecessors stamped after the sampled checkpoint and leaving
   index and visibility images intact, the estimated image-byte
   savings were 38.3%, 33.5%, 45.7%, 75.6%, and 36.0%.
   A 1,200-row external bytea holdout with deterministic random
   payloads saved 36.0%. Repeating after an explicit checkpoint
   between DELETE and FREEZE reduced savings to 11.4%, 9.9%, 0%,
   26.8%, 3.5%, and 3.5%, respectively. The estimates exclude WAL
   framing and segment padding, use literal byte ranges rather than
   redo operations, and measure no replay cost or torn-page safety.
   A follow-up reconstructed the same stamped images with recorded
   line-pointer changes, xmin freezes, xmax clears and optional page
   compaction. All eligible heap and TOAST images matched byte for
   byte, including the independent random-bytea holdout. With a
   two-byte slot number per action and full images for index, VM,
   and unanchored pages, estimated image savings were 61.4%, 53.8%,
   97.7%, 97.7%, and 65.2%. Random external bytea saved 65.1%;
   checkpointing immediately before FREEZE reduced that to 32.6%.
   These estimates price the predecessor and result metadata and
   action lists. They exclude WAL framing and replay cost.
   The anchor check then independently walked complete WAL batches
   starting just after the sampled checkpoint. All 12,399 eligible
   predecessors in the five standard cases were byte-identical to
   their latest images in those batches. Both random-bytea runs also
   matched, with 1,218 anchors before an extra checkpoint and 609
   anchors from within FREEZE after it. Repeating the exact-predecessor
   check with a checkpoint immediately before FREEZE across the five
   standard cases found 27, 27, 0, 3,039, and 3,045 anchors in case order.
   Estimated image savings fell to 31.2%, 27.3%, 0%, 48.9%, and 32.6%.
   The ASCII heap received no second heap image in this freeze run.
   At that checkpoint boundary, removing one full image per repeated
   page would save at most 32.0%, 28.0%, 0%, 37.3%, and 27.1% of
   measured WAL advance. Deferring the first heap write would violate
   the crash fixture's requirement that the original slots recover as
   LP_DEAD before index cleanup and after partial index cleanup.
   Preserve that durable first transition in any redo encoding.
   The indexed crash fixture passed all three transitions with both
   default WAL and the optional LZ4 writer. The full crash suite also
   passed after updating its catalog lookups to accept the current
   serialization and running its large-catalog fixture with a 2 GiB
   SBCL heap. The standard test launch exhausted its heap on that
   large input before reaching the indexed cases.
   These fixtures qualify predecessor availability only. A live redo
   reader, partial application, and retention across a later checkpoint
   still need verification.
   A live SBCL REPL probe applied two-byte slot operations to copies of
   predecessor pages. The low 12 bits identify the slot and the high four
   describe LP_DEAD, LP_UNUSED, xmin freeze and xmax clear. It reproduced
   the direct page edits byte for byte with and without compaction at
   tuple widths of 32, 88, 159 and 2,030 bytes. Repeated slots were
   rejected. After stamping the result, the location-qualified checksum
   detected a changed block ID and a one-bit payload mutation.
   C's heap prune redo likewise operates on slot numbers. Pg-lisp's
   reader needs a full-image anchor, identified by WAL record address
   and page key, so a partially written relation page cannot serve as
   its only predecessor. The publication must verify the anchor and
   result before the terminal record and preserve the heap/VM provenance.
   The existing WAL receipt reader recovered an exact predecessor from
   a multipage record after the relation-page copy was torn. A focused
   Rove test covers the page key and restored bytes, and a REPL probe
   also rejected wrong forks, missing blocks and a corrupted record.
   Retrieving 768 pages in groups of 64 from a warm local WAL file
   took 0.74 ms CPU and allocated 65 KiB when each record was validated
   once per group. Validation per page took 41.58 ms and allocated
   3.74 MiB with the same reusable record buffer and identical output.
   The live reader should retain a bounded validated span table per
   active anchor record and check commit and timeline ownership before
   making those spans available.
   The production WAL module now has a slot-action decoder that
   reconstructs into private scratch. Rove verified both indexed
   prune phases byte for byte, including space reclamation, source
   preservation and rejection of duplicate slots, partial words and
   truncated tuple headers. The live record reader and writer still
   use full or compressed page images.
   The writer-side candidate encoder now derives those actions from
   the original and proposed pages. It takes the compact representation
   only when replay into separate scratch reproduces every byte.
   Rove verifies both prune phases and the fallback for an unrelated
   tuple payload change.
   A live qualification probe ran the compiled encoder on each accepted
   heap-page write during 6,000-row FREEZE. All 54, 54, 123, 6,078 and
   9,090 writes in case order had an exact encoding. The action
   payloads totaled 18,000, 18,000, 12,000, 54,000 and 90,000 bytes
   before anchor metadata and framing. An explicit checkpoint before
   FREEZE left 27, 27, 0, 3,039 and 3,045 candidate predecessors with
   a page LSN newer than that checkpoint. The probe did not replace
   any WAL image or measure uninstrumented CPU. A newer page LSN only
   identifies candidates for the later committed-anchor check.
   The anchor reader now reuses the native recovery batch grammar.
   It selects the exact record and page key and exposes the page only
   after a valid terminal closes its batch. The caller supplies the
   authorized timeline and durable scan bounds. The focused WAL test
   exercises a completed batch, an unclosed batch and a wrong fork.
   The redo payload now combines the exact predecessor record bounds,
   CRCs of the predecessor and stamped result, the compaction flag and
   the slot actions. The round-trip test uses a retained completed
   batch, reconstructs the page without reading its torn relation copy,
   and rejects an unclosed batch, a different block, and a damaged
   result CRC. Live WAL still uses the established page-image records.
   The anchor reader validates every image in the selected record
   and only copies the matching page and contributors. In a REPL
   comparison of 512 lookups in a 64-page record, median CPU fell
   from 42.24 to 14.45 ms and allocations from 260.0 to 4.05 MiB
   over three repetitions. The returned bytes matched. Five focused
   Rove checks passed, including rejection of corruption after the
   requested image and the existing compact and LZ4 formats.
   The reusable anchor reader owns one validated record and its
   page spans per authorized scan. Further lookups in that record
   restore only the selected page from the retained bytes. The
   redo round-trip test verifies two different blocks and a wrong
   fork with one scan, while a reader bounded to the incomplete
   batch still rejects the same redo payload.
   The reusable reader now indexes those spans by relation, fork and
   block. Duplicate identities invalidate a candidate record even
   when the requested block itself occurs only once. Four focused
   Rove tests passed. In a REPL span-only comparison with 512 entries
   and 102,400 lookups, median CPU fell from 100.23 to 3.05 ms with
   identical offsets. This excludes validation and page copying.
   The compact record codec now frames a bounded list of main-fork
   page edits, rejects duplicate identities and validates every entry
   before staging any image. Both recovery staging modes accept the
   reconstructed maintenance image. A truncated entry leaves both
   staging stores empty. The new record type reaches the native replay
   dispatcher only with an authorized predecessor reader and can be
   published only by a maintenance terminal. Startup binds the reader
   to the current storage incarnation, timeline, namespace, checkpoint
   and durable replay prefix. The payload identifies the exact
   predecessor batch start, and lookup stops at its terminal or at an
   intervening batch marker.
   Maintenance publication can hand an owner the batch and record
   addresses of its full images after WAL flush and page application.
   In a live 6,000-row indexed int4 FREEZE after CHECKPOINT, the
   startup-qualified reader resolved all 84 pages from the three
   completed records and matched their stamped WAL addresses.
   The vacuum scan can now retain a bounded set of those addresses
   for its own main fork. It rejects addresses from another storage
   incarnation, timeline, namespace or checkpoint interval, or with
   an LSN different from the source page. After CHECKPOINT, a live
   five-case probe found 27, 27, 0, 3,039 and 3,045 qualified
   candidates, matching the earlier predecessor counts exactly.
   The opt-in control-REPL trial now emits compact WAL for qualified
   maintenance pages. It matches the staged page against its recorded
   proposal, reads the committed predecessor, verifies exact action
   replay, and stages the full image for primary apply. Ordinary
   images cover pages with row contributors or unqualified addresses.
   A 6,000-row indexed int4 FREEZE emitted one compact record for
   27 pages. An immediate restart after corrupting an affected
   relation page recovered all 3,000 surviving rows with their
   expected sum. Physical and logical replay qualification remains open.
   The indexed visibility fixture also kills the server after the
   compact maintenance terminal is flushed and before page apply,
   corrupts a heap sector, and verifies the recovered rows, reusable
   slot and all-frozen visibility bits. Its full-image case still
   covers the interleaved insert and checkpoint fallback.
   Killing before the compact terminal leaves the appended record
   visible in the retained WAL tail but does not publish it. Recovery
   repairs the torn sector from the completed predecessor batch,
   preserves LP_DEAD and leaves the visibility bits clear until a
   subsequent VACUUM completes.
   A checkpointed 90-measurement comparison covered C, full-image
   Lisp and compact Lisp with three samples per engine, case and
   phase. Compact emission covered 27, 27, 0, 3,039 and 3,045 pages
   per first pass. Median WAL fell by 31.0%, 27.2%, 0%, 49.0% and
   32.1% against the full-image writer. Median Lisp CPU rose by 17.0%,
   18.7%, 7.0%, 83.4% and 138.8%. External text and bytea allocated
   459 and 847 MiB more and increased peak RSS by 64 and 54 MiB.
   All repeat runs wrote zero Lisp WAL. Keep the compact path opt-in.
   The writer now retains a fingerprint of each stamped full image
   and checks it against the borrowed predecessor while deriving
   actions. Primary planning no longer rereads the predecessor WAL.
   The torn-page restart case still passed. In a second 90-measurement
   run, WAL volume and compact coverage matched all five prior medians.
   Relative to the rereading trial, external text and bytea CPU fell
   22.9% and 47.2%, allocations fell 374 and 769 MiB, and peak RSS
   fell 39 and 58 MiB. Relative to the fresh full-image control,
   compact CPU rose by 7.5%, 16.5%, 12.9%, 24.3% and 25.9% in case
   order. External text and bytea still allocated 85 and 78 MiB more.
   The compact writer now encodes the primary apply image directly
   from the dirty-page store and derives the result CRC from those
   exact stamped bytes. The torn-page restart and all 90 measurements
   passed with identical WAL medians and compact coverage. External
   text and bytea each saved about 23.7 MiB of allocation compared
   with the previous compact writer. Their CPU fell 1.6% and 2.0%,
   while peak RSS changed −18.2 and +1.8 MiB. Relative to the fresh
   full-image control, compact CPU remains 7.7%–23.0% higher across
   the five workloads.
   The writer now qualifies a candidate against the exact dirty-store
   reference it captured while staging the page. A weak pointer
   avoids keeping replaced pages resident. Qualification reads no
   spilled page bytes, and the apply encoder still verifies or reads
   the reference normally. The torn-page restart and all 90 paired
   measurements passed with unchanged WAL and compact coverage.
   Against the previous compact writer, allocation fell 19.49 and
   15.51 MiB for external text and bytea. Their CPU changed −6.7% and
   +10.4%, with peak RSS changing +6.84 and −0.99 MiB. The path
   strengthens proposal identity, while the CPU result remains mixed.
   Compact planning now omits provisional result stamping and CRC.
   Publication computes the result CRC from the final primary apply
   image. The combined standby, promotion and logical slot fixture
   passed, and a 30-measurement smoke run matched all five WAL volumes
   and compact-page counts. It used one sample per setting.
   The following 90-measurement run included both checksum changes.
   Compact first-pass CPU was 9.89×, 9.59×, 5.97×, 12.86× and
   14.40× C in case order, with peak RSS at 7.02×, 6.97×, 6.54×,
   3.76× and 2.73×. Relative to the prior compact run, external
   text and bytea CPU fell 12.2% and 13.0%. Against the fresh
   full-image controls, they still took 11.8% and 20.2% more CPU
   and allocated 41.8 and 38.3 MiB more. WAL volume and coverage
   matched all five cases. Repeat runs wrote zero Lisp WAL.
   Repeat ASCII CPU was 17.25× C, with two samples near 2 ms and
   one near 0.18 ms. The other repeat medians were within 3×.
   Physical replay now resolves compact predecessors from the durable
   receive store while holding its existing mutex. It uses the selected
   timeline policy, replay timeline and retained floor, and bounds the
   nested read to the replay prefix. The focused store test covers a
   completed predecessor, the same prefix before its terminal and a
   timeline change. A live standby replayed 27 compact pages,
   restarted immediately and promoted with the expected rows.
   Startup resource and drop-history scans now validate compact
   payloads without applying pages. The integrated fixture also
   decodes the delete and insert around compact VACUUM through a
   pgoutput slot before and after primary restart. The wire fixture
   verifies 3,000 DELETE messages and the subsequent INSERT in two
   commits, including the inserted key. The DELETE acknowledgement
   survives immediate restart, and a wire reconnect from the original
   start position delivers only the unacknowledged INSERT. Broader physical follow
   qualification remains open. Vacuum also clears unused compact
   proposals after each maintenance publication so stale candidates
   cannot accumulate across batches.
   The staging path now requires an active page batch. A storage
   fixture verifies that the relation retains its predecessor after
   staging and receives the exact reconstructed page when the
   maintenance terminal completes.
  The scheduler, restart, promotion and mandatory-freeze fixture
  passed again after virtual relation read tracking. The paired C
  fixture also passed relation options and threshold reload checks.
  The current 6,000-row ordinary VACUUM baseline passed 30 samples.
  Median Lisp/C CPU in case order was 9.80×, 11.69×, 11.05×,
  53.02×, and 31.79×. Peak RSS ratios were 7.35×, 7.30×, 7.04×,
  3.65×, and 2.82×. Lisp allocated 2.43, 2.66, 4.40, 125.59,
  and 205.41 MiB. All five median WAL ratios matched the earlier
  ordinary run.
  VACUUM already caches two terminal CLOG statuses per scan. A
  separate trial bypassed tuple XID reconstruction in the first
  epoch. All 30 ordinary VACUUM samples passed with identical median
  WAL advance. Median Lisp CPU increased 13.2%, 16.1%, 7.6%, 3.8%,
  and 3.6% in case order, with peak RSS within 0.4 MiB and allocation
  within 11 KiB. The trial was reverted.
  A second 30-sample control after the revert matched all five WAL
  medians again. Against this control the XID trial changed median
  CPU by +6.6%, +10.4%, −1.6%, +4.6%, and +2.7%. The indexed integer
  and external cases still showed no gain.
  Separate 12,000-row SBCL samples on ordinary VACUUM attributed
  36.2% of 94 external-text samples and 27.9% of 111 external-bytea
  samples to read/write calls. The hardware CRC32C routine accounted
  for another 9.6% and 9.9%. These are flat profiles of disposable
  servers. They measure the cost of I/O and checksumming together
  and leave attribution to individual WAL and heap callers open.
  A caller-graph run at the same row count attributed 15 of 100
  external-text samples and 19 of 103 external-bytea samples to the
  WAL page receipt traversal. The seal pass accounted for four and
  five samples, respectively, and durable apply for eleven and
  fourteen. Thus both receipt passes contribute, with the larger
  share in apply. CRC32C was sampled below receipt validation, WAL
  header encoding, and the page checksum routine in both cases.
  An exact-size two-buffer receipt reader trial passed all 30
  samples with identical median WAL advance. CPU changed by
  −7.6%, +7.6%, −10.3%, −0.4%, and −0.5%, respectively, and the
  external bytea allocated 31 KiB more. The trial was reverted.
  An off-timer screen decoded the exact durable VACUUM intervals
  for all five 6,000-row cases and for external bytea with a distinct
  random payload per row. Each tested page encoding kept its first
  ten bytes verbatim, charged four framing bytes, and retained the
  raw image whenever compression grew it. LZ4 reduced image bytes
  by 75.2%, 77.3%, 95.0%, 97.5%, 97.9%, and 56.3%; Zstandard level 1
  reduced them by 90.5%, 91.5%, 97.2%, 98.2%, 98.7%, and 57.1%.
  These estimates exclude record framing and segment rotation and
  do not measure writer or recovery CPU. Within validated page records
  the external text's 6,191 pages formed 20 consecutive same-fork
  runs. The external bytea's 6,301 pages formed 6,012 runs. A
  contiguous apply optimization therefore has very different
  coverage in those two holdouts.
  Counting runs capped at 16 images and ending at record boundaries
  predicted 8, 9, 9, 393, and 6,027 writes in place of 84, 96, 124,
  6,191, and 6,301 individual page writes. This is coverage from
  validated records, before splitting at any injected crash boundary.
  A batched implementation needs to check each page's location
  checksum, check the batch against the current file extent, and
  invalidate every covered clean-cache entry before the write.
  The opt-in `PG_LISP_EXPERIMENTAL_WAL_BATCH_WRITES=1` path
  batches up to 16 contiguous pages from one validated record.
  It prepares one reusable slab per apply, preserves per-page
  qualified checksum checks and uses the individual write path
  for split fault points. All 30 ordinary VACUUM samples passed
  with identical WAL medians. CPU changed −2.7%, −1.0%, −12.7%,
  −20.6% and −5.6% against the uncompressed control. External
  text peak RSS rose 15.9 MiB and external bytea fell 8.9 MiB.
   A 6,000-row FREEZE run with batching alone and a fresh uncompressed
   default control passed all 90 measurements. Initial Lisp CPU
   changed +3.3%, −0.2%, +11.5%, −4.2%, and −6.7% in case order,
   with identical WAL medians. External text peak RSS was 3.94× C
   and external bytea was 2.65×. Gains on the two external cases
   did not extend to the narrow heap, so batching stays opt-in.
   A separate LZ4 trial compressed only receipt-backed publications.
   All 90 FREEZE and control measurements passed. It left narrow WAL
   volumes unchanged but raised initial narrow CPU by 9.8%–13.9%.
   External text and bytea CPU fell 8.2% and 7.4%, with WAL dropping
   from 66.8 to 2.6 MB and from 91.9 to 44.1 MB. The narrow runs
   still included the first library load. The trial was reverted.
  A compressed FREEZE and immediate restart with the encoder
  disabled also passed while batching was enabled.
  The qualified storage regression checks both cached pages are
  replaced, a second-page checksum failure writes neither page, and
  a run can append at EOF but cannot leave a gap. Three focused Rove
  tests passed. The two maintenance crash fixtures also passed with
  both LZ4 and batched writes enabled.
  Running both experiments together and then rerunning the default
  settings on the same checkout passed 60 ordinary VACUUM samples.
  Compared with that fresh control, combined median CPU changed
  +34.4%, +33.4%, +43.9%, −38.5% and −16.0%. External peak RSS
  changed +2.5 and −1.0 MiB and allocation fell 15.6 and 23.2 MiB.
  Combined WAL medians matched LZ4 alone. The batching checkpoint
  found no actionable correctness issue.
  Reusing one slab across publications saved 127–773 KiB across the
  five batched-only workloads. All 30 samples passed with identical
  WAL advance, but CPU rose in every case, including 26.4% on
  external text. External peak RSS changed −15.6 and +8.9 MiB.
  The cross-publication reuse trial was reverted.
  A 90-measurement comparison evaluated experimental positional
  relation I/O after an explicit checkpoint. The process-start switch
  selects positional reads and writes together for relation pages.
  Against buffered full-image controls, first-pass median CPU changed
  +2.45%, −2.29%, −1.49%, −2.54%, and −3.38% for indexed int4, indexed
  int8, ASCII varchar(127), external text, and external bytea respectively.
  Allocation changed by at most 0.33 MiB, peak RSS by at most 0.60 MiB,
  and WAL advance matched for all five. First-pass CPU remained
  6.08–11.67× C. The experiment remains opt-in while the storage hot
  path is investigated. Two focused Rove tests passed, including
  offset preservation, short reads, and validation before writing.
  The compact WAL standby restart, promotion, and logical replay
  fixture passed with positional I/O and batched writes enabled.
  A separate opt-in extent trial follows the overwrite and extension
  split in C's `mdwritev` and `mdextend`. The Lisp writer still checks
  checksums and rejects gaps. It reuses one observed lower bound for
  overwrites on the same open stream, queries the file at the append
  boundary, and clears the entry before reset or close. It never
  infers a new extent after a write. Across 90 measurements, first-pass
  median CPU changed −5.71%, +3.54%, −11.89%, −0.41%, and −0.19% in
  case order. Allocation changed by at most 0.06 MiB, peak RSS by at
  most 0.40 MiB, and WAL advance matched for all five. The trial was
  reverted because the indexed integer cases moved in opposite
  directions and the external cases barely changed. The Rove
  regression for gap rejection after resetting a fork was retained.
  The stock-SBCL saved core with a 32 MiB GC interval passed a separate
  90-measurement comparison against the ordinary launcher and C. It
  reduced first-pass peak RSS by 38.8–46.5 MiB. The three narrow cases
  peaked at 95.5–97.1 MiB (4.71–4.91× C), external text at 129.7 MiB
  (2.72× C) and external bytea at 157.9 MiB (2.20× C). CPU changes
  against the ordinary launcher were +3.0%, +1.7%, −47.0%, −19.2%,
  and −7.6%. CPU still ranged from 4.47× to 11.29× C. WAL volumes
  matched and allocation moved by at most 0.08 MiB. This comparison
  combines saved-image loading with the smaller GC interval.
  At 36 MiB on the same saved image, 60 paired FREEZE measurements
  showed first-pass CPU changes of +17.0%, +12.7%, −4.1%, +3.4%,
  and −4.2% against 32 MiB. Peak RSS increased by 3.4–5.4 MiB on
  four workloads and 15.6 MiB on external text. WAL volumes matched,
  and allocation moved by at most 0.08 MiB. The larger interval
  helps the P12 set cases and remains an explicit builder setting.
  Two saved-image CPU profiles per case sampled first-pass FREEZE
  after a checkpoint. B-tree leaf rebuild appeared in 17 of 38
  indexed int4 samples and 10 of 44 indexed int8 samples. Read,
  write and CRC32C accounted for 75 of 173 external-text self
  samples and 122 of 267 external-bytea self samples. Receipt
  traversal appeared in 22 text and 28 bytea stacks. The ASCII
  case yielded 26 samples, too few for a firm ranking. The profiles
  ran 90,000 narrow rows and 12,000 external rows. They locate CPU
  inside the first FREEZE operation and are not benchmark timings.
  A REPL comparison of canonical CRC table checks found no material
  improvement from a specialized scalar loop. Three 500,000-call
  samples took 33.7–34.0 ms with EQUALP and 33.5–33.7 ms with the loop.
  The existing table comparison remains.
  A separate opt-in primary apply trial writes raw WAL spans directly
  after record validation. For an unchanged span, the record reader
  has already checked its location-bound checksum. The synchronous
  storage write retains bounds, extent checks, LSN and cache invalidation.
  Compressed records and split instrumentation use the existing path.
  Four WAL and storage regressions passed before the paired run.
  Across 90 measurements, first-pass CPU changed +9.2%, +12.9%,
  −4.5%, +3.7% and −2.6%, with identical WAL advance. Peak RSS
  changed by at most 0.45 MiB and allocation by at most 0.02 MiB.
  The trial was reverted after the indexed regressions and mixed
  external results.
  An opt-in B-tree vacuum trial groups dead TID membership by heap
  block and caches the most recently queried block bitmap. Three
  focused Rove tests covered membership, plain keys and segmented
  leaf validation. The 90-measurement comparison used 30,000 narrow
  rows and 6,000 external rows. Indexed int4 and int8 first-pass CPU
  fell 9.2% and 9.7%, and allocation fell 0.34 and 0.36 MiB. ASCII,
  external text and external bytea CPU changed +2.3%, −1.1% and
  +1.1%. External allocation rose 0.91 and 0.76 MiB, consistent
  with allocating one fixed-size bitmap for each touched block.
  WAL advance matched and peak RSS moved by at most 0.76 MiB.
  The trial remains opt-in pending evaluation of sparse offsets.
  Storing the first three offsets inline cut external-text allocation
  by 0.85 MiB versus the fixed bitmap. External bytea still allocated
  0.75 MiB more than the flat hash. Across 90 same-build measurements,
  inline first-pass CPU changed −4.5%, −5.8%, −0.4%, −2.0% and
  +0.3% versus the flat hash, with identical WAL advance. Three
  focused tests and a read-only checkpoint covered promotion, duplicate
  offsets, boundary probes, segmented validation and cache lifetime.
  Sizing bitmaps to actual offsets reduced external bytea allocation
  to within 0.01 MiB of the flat hash. Across 126 measurements,
  first-pass CPU fell 7.9% and 4.3% on ordered indexed int4 and int8,
  and 8.4% and 5.0% on their shuffled-insertion holdouts. External
  CPU moved within 1.0%. The unindexed ASCII control varied 5.5%
  despite bypassing this code. WAL advance matched. Sized bitmaps
  and inline offsets are now the default, with exact flat membership
  retained for input offsets outside the supported heap range.
  The benchmark exposes `int4_index_shuffled` and
  `int8_index_shuffled` as explicit cases and can checkpoint before
  timing. Reproduce the locality holdouts with `--rows 12000
  --case int4_index_shuffled --case int8_index_shuffled --freeze
  --repeat-freeze --measure-wal --checkpoint-before-vacuum`.
  The checked-in command passed 24 measurements across both engines.
  The full autovacuum integration fixture also passed with the sized
  bitmap default, including restart, promotion and mandatory freeze.
  The heap vacuum batch now builds one dead TID membership store
  for all of its indexes, as C shares its TidStore between index
  passes. The two-index crash fixture passed with full and compact
  WAL, including durable index cleanup before heap slot reuse.
  A 48-measurement comparison restored per-index construction on
  disposable control servers. On 24,000 rows with one primary and
  two expression indexes, sharing cut first-pass CPU by 1.8% and
  2.4% on int4 and int8 and saved 0.03 and 0.01 MiB of allocation.
  Single-index holdouts changed +1.1% and −4.0% CPU. WAL volumes
  matched. Index cleanup now accepts the store directly so the batch
  cannot pass conflicting raw TIDs and membership data.
  The three-index cases can now be run with `--rows 12000
  --case int4_multi_index --case int8_multi_index --freeze
  --repeat-freeze --measure-wal --checkpoint-before-vacuum`.
  Two paired samples per case completed with the ordinary launcher.
  First-pass Lisp CPU was 11.6× and 14.3× C, with 149–151 MiB
  peak RSS against 23 MiB and 6.2–7.5 MiB allocated in Lisp.
  Three paired samples per case with a fresh 32 MiB-threshold saved image
  added the `ascii127_heap` holdout. Median first-pass Lisp CPU was
  14.1×, 13.7× and 5.3× C respectively. Peak RSS was 110–111 MiB on
  the indexed cases and 103 MiB on the heap case, against 23–24 MiB on C.
  First-pass Lisp allocation was 6.2, 7.5 and 8.5 MiB respectively.
  Second-pass FREEZE advanced no WAL in either engine on any sample.
  Separate saved-image probes timed the index deletion calls inside real
  FREEZE without changing the cleanup policy. Across three 12,000-row
  samples per case, the three index passes used median 11.05 ms CPU and
  2.79 MiB allocation for int4, and 10.56 ms and 4.06 MiB for int8.
  Total vacuum CPU in those instrumented runs was 17.15 and 18.19 ms.
  The ASCII heap holdout invoked no index deletion and took 6.38 ms
  total. The index-pass totals include index WAL publication and exclude
  heap slot reuse. The probes used process CPU and allocation deltas
  around the calls, so small amounts of background work can be included.
  A second instrumented pass separated scanning from the surrounding
  index deletion call. Median scan CPU was 4.57 of 10.62 ms for int4
  and 6.11 of 11.32 ms for int8 with three indexes. Shuffled
  single-index holdouts spent 1.51 of 2.62 ms and 1.61 of 2.95 ms
  in scanning. Leaf rebuild accounted for most of the scan CPU.
  The remaining time includes the maintenance WAL commit after each
  scan, so tuning leaf rebuild alone cannot remove the indexed gap.
  Every index was scanned twice even in the isolated runs. The leaf
  write bumps the same mutation generation the retry loop uses for
  concurrent changes. A retry can discount the scan's own writes if
  it still detects every generation advance from another writer.
  The optimistic scan now counts each successful leaf write and checks
  for generation advances beyond that count. The focused real-index
  regression passed seven checks, including one pass on an idle index
  and bounded retries with interleaved splits. Separate probes confirmed
  three scans across three indexes where the earlier image ran six.
  The full scheduler, restart, promotion and mandatory freeze fixture
  passed with this change.
  In a three-sample saved-image comparison, median first-pass CPU
  fell from 17.13 to 14.82 ms for int4 and 15.45 to 13.75 ms for int8.
  Lisp allocation decreased 0.15–0.16 MiB and WAL decreased 192 bytes
  in each case. The unindexed control moved from 7.70 to 7.19 ms,
  illustrating run-to-run CPU variation. Both indexed cases remain
  above 11× C CPU and 4× C peak RSS.
  Scoped probes on the one-pass image isolated WAL commit CPU from
  page publication elsewhere in the server. Across three samples per
  case, median commit CPU was 6.82 of 14.98 ms for three-index int4,
  6.37 of 15.09 ms for three-index int8, and 2.76 of 7.42 ms for the
  unindexed ASCII control. Encoding and appending page events allocated
  2.00, 2.54 and 1.93 MiB, accounting for 86–97% of allocation inside
  those commits. The remaining commit CPU includes publication preflight,
  WAL flush and applying the pages. The measurements use process CPU and
  allocation deltas inside the scoped calls.
  A same-image screen forced WAL-backed receipts for nonempty maintenance
  batches of at most 256 pages. It alternated the existing path and this
  experiment on fresh disposable servers. Across 30 measurements, median
  CPU rose 12.3% and 9.6% on three-index int4 and int8, and 5.2%, 4.4%,
  and 1.7% on ASCII, external text, and external bytea respectively.
  Allocation rose 45–69% on the three inline cases and about 2.6%
  on both external cases. WAL byte counts matched. Keep the existing
  receipt policy for small batches.
  The WAL chunk walker now shares its final read-only key-list suffix
  and copies list cells only at intermediate boundaries. In alternating
  REPL runs of 1,500 walks, measured allocation for 64 and 256 keys
  fell from 1.47 and 5.87 MiB to zero. A 513-key boundary case measured
  11.74 MiB on either path at the allocation counter's granularity.
  The 1,200-key case fell from 27.49 to 23.49 MiB. These are isolated
  walker results, excluding page encoding and I/O. Three focused Rove
  WAL pressure tests passed, including the dual-record spool and the
  chunk and segment boundaries. The full and compact two-index crash
  fixtures also passed.
  A 36-measurement comparison alternated saved images from before and
  after the walker change. For 12,000 rows, first-pass median CPU moved
  −1.7% and −2.1% for the three-index int4 and int8 cases and +0.9%
  for the ASCII heap control. Median first-pass allocation and peak
  RSS changed by less than 0.3% in all three. WAL byte counts matched
  in every case, and repeat FREEZE generated no WAL. This comparison
  does not establish a material end-to-end speedup.
  A second offline screen round-tripped every encoded image byte for
  byte. LZ4 compression and one decompression together used 0.50–0.82
  ms per narrow workload and 23.42–30.27 ms per external workload,
  including the distinct random holdout. Zstandard level 1 used
  1.55–2.12 ms and 52.89–84.28 ms, respectively. These process CPU
  measurements include the Python timer and FFI overhead and exclude
  the two WAL reader validations. The existing Lisp PGLZ encoder
  allocates a 65,536-entry match table per call, so using it directly
  for page images would require a separate workspace reuse change.
  The experimental read path can reconstruct a length-prefixed LZ4
  image with the stamped page prefix stored verbatim. It validates
  reconstructed page length, LSN, page checksum and contributor bounds
  alongside existing full and zero-gap images. Three focused Rove
  tests passed, including mixed encoding, invalid match distance,
  checksum corruption, and exact receipt validation.
  Review added the writer's 512-page limit to LZ4 records and enforced
  the block format's final-literal and final-match bounds. Oversized
  expanded records are rejected before decoding an LZ4 image.
  The opt-in maintenance writer uses `PG_LISP_EXPERIMENTAL_WAL_LZ4=1`
  with liblz4.so.1. It sizes the compressed blocks before stamping
  the final LSN and checksum. The ordinary writer remains the default.
  A 1,200-row external-text FREEZE smoke verified 1,239 compressed
  images in the exact WAL interval and recovered the surviving keys
  and payload after immediate restart with the encoder disabled.
  The first integrated 30-sample ordinary VACUUM run passed.
  Median WAL advance fell from 691 to 173 kB, 789 to 184 kB,
  1,019 to 54 kB, 66.8 to 1.38 MB, and 58.3 to 1.22 MB.
  Median CPU rose 65%, 86%, 66%,
  80%, and 71%, with external bytea peak RSS up 11.1 MiB.
  The writer stays opt-in. The loader checks the library and symbol
  before entering WAL publication. Older format-8 peers cannot
  replay the new page tag and must be excluded from this trial.
  At 12,000 rows, the original Lisp decoder accounted for 101 of
  188 external-text samples and 107 of 200 external-bytea samples.
  Bulk fills and overlap-safe copies replaced the per-byte match walk.
  The second 30-sample run preserved all five compressed WAL medians.
  Relative to the uncompressed control, CPU was +51.6%, +60.9%,
  +5.8%, −3.7%, and −11.8%. External peak RSS still grew by 8.4
  and 10.7 MiB. The writer remains opt-in while the narrow CPU
  regressions and full-size work buffers are investigated.
  Reusing the raw and encoding work buffers within each publication
  passed another 30 samples and a FREEZE restart with the encoder
  disabled. The spool still receives an owned, exact-size copy.
  Compared with the bulk-copy run, median CPU fell 2.2%–5.7%
  across all five cases, with unchanged WAL medians. External
  allocation fell by 71.0 and 55.0 MiB and peak RSS by 8.4 and
  17.2 MiB. Against the ordinary uncompressed control, external CPU
  was 8.3% and 14.4% lower, while indexed integer CPU was 48.4% and
  51.8% higher. The writer remains opt-in.
  A fresh same-image FREEZE comparison alternated LZ4 on and off for
  30 measurements. With 12,000 rows, three-index int4 and int8 CPU
  rose 35.0% and 57.4%, and unindexed ASCII CPU rose 19.5%.
  The 3,000-row external text and bytea holdouts improved 12.8% and
  9.2% CPU, with peak RSS down 5.1% and 1.6% and allocation down
  21.6% and 15.6%. WAL fell 78.5–98.2% across the five cases. The
  global compression switch remains opt-in.
  A 36-measurement same-image trial compressed only maintenance batches
  for which the uncompressed spool would exceed its memory budget and
  use WAL receipts. External text and bytea CPU fell 15.1% and 20.5%,
  allocation fell 22.9% and 17.0%, and WAL fell 96.1% in both. The
  three-index integer cases and the ASCII heap at 12,000 and 120,000
  rows emitted identical WAL with the trial enabled. That policy is
  available as `PG_LISP_EXPERIMENTAL_WAL_LZ4=spill`. The `1` setting
  still compresses all eligible maintenance batches.
  The full scheduler, restart, promotion and mandatory freeze fixture
  passed in spill mode. Separate immediate restarts with the writer
  disabled recovered the retained rows and payloads from both external
  holdouts.
  Three paired C/Lisp samples at 3,000 rows put spill-mode first-pass
  CPU at 14.8× C for external text, 7.1× for external bytea and 5.5×
  for unindexed ASCII. Peak RSS was 4.0×, 2.9× and 5.1× respectively.
  Bytea met the 3× RSS target in this run. Repeat FREEZE wrote no Lisp
  WAL. C advanced 17,008 bytes for repeat bytea FREEZE in all three
  samples. A separate C `pg_waldump` attributed the repeat WAL to
  relation truncation, including FSM/VM page images and catalog update.
  At 12,000 rows, three more paired samples put spill-mode CPU at
  13.5× C for external text, 10.1× for external bytea and 5.6× for
  unindexed ASCII. Peak RSS was 2.0×, 1.3× and 4.4× respectively.
  The external RSS ratio improved as C's backend grew with the workload.
  `--case external_bytea_random` adds a distinct holdout with deterministic
  7 KiB payloads that vary independently by row. At 1,200 rows the
  three-sample spill median reduced WAL from 15.93 to 8.91 MiB,
  but CPU rose from 61.8 to 80.7 ms, allocation from 63.0 to
  76.6 MiB, and peak RSS from 149.6 to 152.3 MiB. C used 4.6 ms and
  32.5 MiB peak RSS. The spill threshold alone does not predict
  a CPU win for external data.
  A 27-measurement screen compared uncompressed WAL, spill mode, and
  spill mode with the encoder destination capped at one quarter of a
  page. At 1,200 rows the cap brought random bytea CPU from 77.7 to
  70.5 ms, still above the 59.6 ms uncompressed control. It increased
  random bytea WAL from 8.91 to 9.90 MiB. Repetitive bytea CPU rose from
  49.4 to 51.5 ms and external text stayed near 35 ms with the cap.
  The narrower output budget did not generalize and was not adopted.
  Receipt-backed compressed batches now append only the filled span
  from the reusable encoder buffer. A spool that owns its event bytes
  still receives an exact-size copy. In 18 alternating saved-image
  measurements at 1,200 rows, CPU fell 4.1% for external text, 1.3%
  for repetitive bytea, and 3.3% for random bytea. Allocation fell
  0.20, 0.25, and 8.49 MiB respectively. WAL byte counts matched.
  Three focused Rove tests covered sliced WAL encoding, LZ4 decoding,
  and two-record spool parity. Separate immediate restarts with the
  writer disabled recovered random bytea and external text payloads.
  The full autovacuum suite passed on the updated saved image in spill
  mode. Two-index crash recovery also passed with global LZ4 and with
  compression disabled. A separate physical-replication run verified
  five page records beginning with a compressed image after random
  bytea FREEZE. A standby launched with the writer disabled replayed
  them, preserved row count and endpoint payloads across immediate
  restart, and retained them after promotion.
  The spill-mode run of `t/autovacuum-freeze.py` now exercises that
  scenario. It checks for actual compressed WAL before waiting for
  replay and starts the standby with compression disabled. The full
  spill-mode suite and the targeted ordinary-launcher regression passed.
  Only borrowed appends pass a separate end offset. Four focused WAL
  tests passed, including legacy chunk parity and spool corruption.
  The client workflow runs the compressed promotion regression via
  `t/autovacuum-freeze.py --check-spill-lz4-promotion` and captures a
  separate log. The complete maintenance workflow block passed locally
  with the ordinary launcher, including the paired reloptions check.
  At 60,000 rows, the preloaded LZ4 decoder appeared in 7 of 20
  indexed int4 samples and 5 of 24 indexed int8 samples. These small
  profiles implicate decoding but are too sparse for a precise cost
  estimate. Preloading the encoder before timing all 15 Lisp samples
  at 6,000 rows preserved all five WAL medians. Indexed CPU was
  9.61 and 10.24 ms versus 9.43 and 9.54 ms in the ordinary opt-in
  run. Shared-library loading did not explain the indexed gap.
  Inlining the two decoder cursor helpers preserved all five WAL
  medians in 30 samples. CPU fell 1.9%–3.3% on the three narrow cases
  and rose 2.4% on both external cases. The trial was reverted.
  An isolated liblz4 decoder trial passed all 30 workload samples
  with identical WAL medians. CPU fell 26.5%, 25.7%, and 8.4% on
  the narrow cases and rose 2.2% and 4.7% on external text and
  bytea. A malformed-block probe found that liblz4 accepted a
  zero-distance match rejected by the Lisp reader. The alternative
  cannot replace WAL validation and was reverted.
  With the experiment enabled, the unindexed slot-reuse crash tests
  passed before the maintenance terminal and after WAL flush. The
  indexed test passed a restart between index cleanup and heap
  slot reuse. The full scheduler, restart, promotion and mandatory
  freeze fixture also passed with compression enabled.
  At 6,000 rows, the opt-in writer passed all 60 paired initial and
  repeat FREEZE measurements. Initial CPU versus the uncompressed
  control was +41.5%, +45.4%, +3.4%, −7.1%, and −20.3% in case order.
  Initial WAL fell to 164, 175, and 54 kB for the narrow cases and
  1.36 and 1.73 MB for external text and bytea. Repeat FREEZE wrote
  zero Lisp WAL throughout. Initial CPU remained 11.34×–49.06× C
  and peak RSS 2.62×–7.14×.
  A receipt-only append trial used an explicit payload end to append
  from the reused compression buffer. It recovered with the encoder
  disabled and passed 30 ordinary VACUUM samples with unchanged WAL.
  It saved about 1.05 and 0.71 MiB of allocation on the external cases.
  CPU changed −7.4%, +2.5%, −0.2%, −4.8% and +4.0% in case order.
  The trial was reverted after the gains failed to generalize.
  The harness now disables ordinary autovacuum on both disposable
  servers and verifies the setting before setup. All 60 isolated
  samples passed and every median WAL advance matched the preceding
  run. External text still exceeded the repeat CPU target at 5.08×,
  and initial CPU ranged from 11.82× to 49.32× C. Background ordinary
  autovacuum did not account for the measured WAL gap.
  A trial returned accepted heap-page scan results as multiple values
  without constructing a result list. All 60 paired samples passed
  with identical WAL advance. Initial external text and bytea allocation
  fell by 375 and 640 KiB. Median initial CPU changed by +12.8%, −4.4%,
  −2.5%, −0.5%, and −5.1% in case order, and peak RSS stayed within
  0.4 MiB. The trial was reverted after CPU failed to improve across
  both indexed integer holdouts.
  An off-timer probe decoded the durable ordinary VACUUM interval at 6,000
  rows and limited eligibility to verified all-zero gaps of at least 64 bytes
  in the target heap and TOAST main forks. In case order, eligible images
  were 28/54, 28/54, 123/123, 6,040/6,078 and 6,046/6,090. Their gaps totaled
  104,240, 104,240, 500,664, 16,164,952 and 27,158,768 bytes, or about
  15%, 13%, 49%, 24% and 47% of WAL advance before encoding overhead.
  Index and visibility-map images were excluded. Initial FREEZE matched
  the first four cases. External bytea had 9,046/9,090 eligible images with
  29,678,768 gap bytes, about 32% of WAL advance. Both probes verified that
  the read-only scanner reached the sampled durable end.
  The compact-image decoder reconstructs the stamped page byte for byte
  from the remaining spans.
  The shared decoder accepts mixed full and compact images and verifies
  each reconstructed page's gap bounds, LSN, checksum, and contributors.
  The primary apply path can restore a compact span into its scratch page.
  The experimental writer only
  compacts the identified lazy-vacuum heap main fork. It computes the final
  record length before stamping the pages and leaves the default writer
  unchanged. A five-case 501-row FREEZE/repeat smoke passed. An immediate
  restart with the writer disabled recovered mixed full and compact WAL and
  preserved the surviving external text. Older binaries reject the
  experimental format. Physical replication with compact images was not
  qualified.
  The first 6,000-row A/B measured WAL reductions of 15.1%, 13.2%, 49.1%,
  37.8%, and 56.2%. Median CPU rose 11.5%–39.1%, and allocation rose on
  four workloads. Compact writing stays off by default. A follow-up uses
  the existing bounded word comparison for the zero-gap scan.
  With the word scan, median CPU changes versus full images were +18.4%,
  +2.5%, +12.0%, +1.9%, and −12.6% in case order. Allocation rose on the
  first four cases and fell 10.4% on external bytea. The existing pre-terminal
  and post-flush crash fixtures passed for indexed and unindexed vacuum
  with compact writing enabled. Direct resident encoding yielded median
  CPU changes of +66.3%, +40.7%, −1.7%, −2.5%, and −1.5% and allocation
  changes of −2.3%, −1.6%, −10.1%, +0.8%, and −10.6%, respectively.
  The CPU gain did not generalize. The experimental writer and its switch
  were removed. The decoder remains to recover WAL already written by the
  trial. Four focused WAL tests passed after writer removal, including
  mixed-record decoding and legacy writer equivalence.
  The ordinary VACUUM qualification used `--rows 6000 --samples 3
  --measure-setup`. The table gives medians. Lisp peak RSS is cumulative
  across insert, delete, and vacuum. The C peak measures the query backend.

  | Case | Lisp/C vacuum CPU | Lisp vacuum allocation MiB | Lisp peak RSS MiB after insert / delete / vacuum | C peak RSS MiB after vacuum |
  | --- | ---: | ---: | ---: | ---: |
  | Indexed int4 | 11.19× | 3.4 | 181.3 / 181.3 / 181.4 | 18.6 |
  | Indexed int8 | 12.53× | 3.8 | 181.4 / 181.4 / 181.4 | 18.5 |
  | ASCII varchar(127) heap | 9.36× | 5.4 | 142.8 / 179.3 / 179.3 | 19.0 |
  | External text | 51.63× | 247.4 | 184.0 / 254.4 / 266.2 | 46.8 |
  | External bytea | 30.34× | 284.3 | 191.9 / 268.8 / 269.0 | 71.2 |

  A fresh run at the same scale measured 10.13×, 11.07×, 8.68×,
  46.96× and 32.64× C CPU in case order. Lisp VACUUM allocated
  2.68, 2.98, 4.46, 225.41 and 283.26 MiB. Peak RSS was
  177.5, 177.5, 179.1, 261.9 and 269.4 MiB on Lisp, versus
  18.8, 18.8, 19.3, 47.0 and 71.2 MiB on C. The first three Lisp
  cases reached their peak during setup. External text and bytea
  gained 4.2 and 1.1 MiB during VACUUM. The scheduler qualification ran
  concurrently, so this run measures the current ratios without
  isolating changes from older builds.

  All five ordinary cases exceed both 3× targets. External text gained
  about 12 MiB of peak RSS during vacuum, while the other four cases
  reached nearly all of their peak during setup.
  An ordinary VACUUM CPU profile at 100,000 narrow rows and 6,000 external
  rows collected 13–52 samples per case. Read, write, and syscall frames
  accounted for 29 of 52 external-text samples and 22 of 50 external-bytea
  samples. The indexed cases also sampled B-tree leaf rebuilding, and line
  pointer reads appeared in the narrow and external cases. The line
  pointer codec now preserves C's full 15-bit length field, including the
  high bit on invalid item lengths, so callers can validate the actual span.
  An unsigned-word declaration and bitfield extraction shortened the x86-64
  decoder in SBCL disassembly. In three fresh samples per workload, median
  vacuum CPU changed by +11.0%, −9.3%, −3.2%, +0.4%, and −0.1% against the
  ordinary baseline above. Allocation was effectively flat, and the external
  workloads reached higher peak RSS. The decoder trial was reverted.
  After the TOAST dispatch and estimate changes, a fresh ordinary
  6,000-row run with three paired samples measured 11.09×, 10.64×,
  8.67×, 45.02×, and 30.10× C CPU in the table's case order.
  Lisp vacuum allocated 3.4, 3.7, 5.4, 273.7, and 332.4 MiB. Peak RSS
  was 177.5, 177.6, 179.5, 258.3, and 279.0 MiB on Lisp, versus
  18.5, 18.8, 19.0, 47.0, and 71.0 MiB on C. This sweep includes
  changes to both accounting and estimate collection.
  A trial returned accepted page-scan results through multiple values
  without constructing a result list. In a separate three-sample sweep,
  median CPU rose 1.8%, 5.1%, and 17.5% on the three narrow cases and
  fell 0.5% on both external cases. Allocation fell by 0.22 MiB for
  external text and 0.54 MiB for bytea. The trial was reverted.

  The current forced-freeze qualification used `--rows 6000 --samples 3
  --freeze` with fresh processes and alternating engine order. All five
  cases exceeded both 3× targets. Peak RSS includes setup and allocation
  is available only for Lisp. Values are medians.

  | Case | Lisp/C CPU | Lisp allocation MiB | Peak RSS MiB, Lisp / C |
  | --- | ---: | ---: | ---: |
  | Indexed int4 | 9.52× | 3.3 | 176.8 / 19.4 |
  | Indexed int8 | 11.15× | 3.8 | 176.9 / 19.2 |
  | ASCII varchar(127) heap | 8.87× | 5.5 | 178.5 / 19.7 |
  | External text | 43.56× | 247.4 | 271.5 / 47.6 |
  | External bytea | 42.57× | 380.8 | 275.0 / 71.7 |

  A repeat with the workflow's pinned SBCL and a clean C PostgreSQL 20devel
  build used three paired 6,000-row samples per case for ordinary VACUUM and
  VACUUM FREEZE. Peak RSS uses the larger of the readings before and after
  the measured command. Each cell gives ordinary / forced-freeze medians.

  | Case | Lisp/C CPU | Lisp allocation MiB | Lisp peak RSS MiB | C peak RSS MiB |
  | --- | ---: | ---: | ---: | ---: |
  | Indexed int4 | 10.28× / 10.69× | 2.72 / 2.67 | 145.8 / 145.8 | 19.4 / 19.8 |
  | Indexed int8 | 13.88× / 12.63× | 2.97 / 3.02 | 146.1 / 145.8 | 19.3 / 19.8 |
  | ASCII varchar(127) heap | 11.21× / 9.61× | 4.45 / 4.48 | 147.1 / 147.1 | 19.6 / 20.3 |
  | External text | 54.19× / 53.16× | 225.31 / 225.32 | 216.6 / 222.9 | 47.6 / 48.1 |
  | External bytea | 39.28× / 48.43× | 283.22 / 356.15 | 205.1 / 211.1 | 71.8 / 72.2 |

  Only external bytea met 3× peak RSS in both modes. All cases exceeded
  3× CPU. External text and bytea remain the largest allocation costs.

   A fresh three-sample comparison at 6,000 rows included both initial and
   repeated FREEZE. Every run passed the freeze-horizon, visibility-map,
   surviving-row and external-payload checks. Values are medians, with
   initial / repeat results.

   | Case | Lisp/C CPU | Lisp allocation MiB | Peak RSS MiB, Lisp / C |
   | --- | ---: | ---: | ---: |
   | Indexed int4 | 14.78× / 1.66× | 2.44 / 0.18 | 147.1 / 19.9 |
   | Indexed int8 | 10.62× / 1.41× | 2.70 / 0.18 | 147.1 / 19.9 |
   | ASCII varchar(127) heap | 10.92× / 2.33× | 4.42 / 0.14 | 148.1 / 20.4 |
   | External text | 50.65× / 5.39× | 128.38 / 0.57 | 173.5 / 48.1 |
   | External bytea | 43.36× / 2.70× | 210.25 / 0.95 | 190.1 / 72.3–72.8 |

   Peak RSS includes setup and the initial pass. All initial CPU ratios
   exceeded 3×. Four repeat CPU ratios met 3×, and only external bytea met
   the peak RSS target.

   A trial declared the scoped buffer read handle to be stack-local.
   The same paired matrix passed its correctness checks. Initial FREEZE
   allocation stayed within 0.5%, and CPU improved only for int4.
   Repeat results varied by workload, and peak RSS changed by at most
   0.5%. The declaration was reverted. Page publication still creates
   fresh WAL staging and contributor tables per batch.
   Reusing the three WAL batch tables cut initial FREEZE allocation
   by 2.3%, 4.3%, 2.8%, 6.0%, and 5.5% in case order. Median Lisp
   CPU rose in every initial case, between 3.0% and 42.8%. Repeat
   results varied. Median WAL bytes matched across all ten phases
   and all correctness checks passed. The table reuse was reverted.
   The batch publisher now transfers the contributor lists assembled
   during staging. Staging copies the latest shared or pending list
   under the same WAL lock, and later private writes extend that list.
   Four Rove checks passed, covering contributor identity across seeded
   commit and rollback, failure after staging, partial publication,
   and concurrent contributors.
   The paired 6,000-row FREEZE run passed across all five workloads,
   with equal median WAL bytes in every phase. Initial Lisp CPU changed
   by −22.4%, +49.3%, +1.1%, −13.6%, and −3.5%, respectively, and
   allocation changed by +0.2%, −3.6%, −1.3%, −2.3%, and −2.0%.
   External-text peak RSS rose 7.6%. The run does not establish a
   general performance gain.
   Staging now obtains a pending page's presence and contributors
   from one FIFO lookup. Four Rove checks passed, including captured
   prefix replay with overlapping pending versions and a later
   private batch rollback.
   Inlining the two-entry terminal CLOG lookup passed all paired
   FREEZE and repeat checks. Initial CPU changed by +1.5%, −27.7%,
   −5.6%, −3.6% and −2.7% in case order, with essentially flat
   allocation and RSS. The int8 result returned near the earlier
   baseline, and its repeat CPU rose 16.1%. The trial was reverted
   because it did not establish a general gain.
   CPU profiles of initial FREEZE collected 28, 30 and 15 samples
   for the three 100,000-row cases and 54 and 81 samples for the
   6,000-row external cases. B-tree leaf classification accounted
   for 6 and 8 inclusive samples on int4 and int8. The external
   cases spent 26 and 27 samples in read/write calls and 5 and 14
   in CRC32C. All five runs verified the surviving row counts.
   A leaf bitmap trial reused the TID membership decisions during
   page rebuild. Plain and segmented validation tests passed, and
   paired FREEZE runs matched median WAL bytes and survivor checks.
   Initial CPU moved +2.5% for int4 and −30.4% for int8 against
   the direct-contributor run, with mixed holdout results. The
   bitmap was reverted because the indexed gains did not generalize.
   The leaf regression now also checks deletion of a segmented entry,
   byte-for-byte rebuilding of the plain and segmented survivors, and
   rejection of malformed key data even for a TID marked for removal.
   The full autovacuum fixture passed after these WAL and index checks,
   including scheduler shutdown, restart, promotion and mandatory freeze.

  The all-frozen holdout uses `--rows 2000 --samples 3 --freeze --repeat-freeze`.
  The harness checks that the second pass preserves or advances the freeze
  horizon. After measurement it verifies every surviving row ID, confirms
  that external cases retain a nonempty TOAST heap, and checks a surviving
  payload. These checks passed on both engines for all five ordinary and
  repeated-freeze cases in a 2,001-row verification run.
  The second FREEZE used less CPU and allocated less on every Lisp workload.
  Peak RSS carries forward setup and first-pass peaks.

  The current repeat also verifies that the first pass marks every main
  heap page frozen, the second preserves those counts, and the external
  cases finish with every TOAST heap page frozen. Three paired 2,000-row
  samples passed for each case. In the table's case order, median repeat
  CPU was 5.95×, 7.16×, 6.19×, 11.40×, and 4.30× C. Lisp repeat
  allocation was 0.21, 0.21, 0.18, 0.44, and 0.57 MiB. Peak RSS was
  146.8/19.0, 146.9/19.1, 126.1/18.8, 184.8/31.9, and 192.9/40.6 MiB
  on Lisp/C. The two external cases also passed ordinary VACUUM with the
  same TOAST catalog and payload checks.
  After the executor module split, another three paired 2,000-row samples
  with `--freeze --repeat-freeze --measure-wal` passed the same checks.
  In case order, median repeat CPU was 8.15×, 7.10×, 9.41×, 11.93× and
  4.52× C. Lisp repeat allocation was 0.20, 0.20, 0.21, 0.45 and 0.57 MiB.
  Lisp repeat WAL advance was 1,030, 1,030, 905, 2,766 and 2,772 bytes.
  C advanced 17,008 bytes for external bytea and zero for the other cases.
  All five cases still exceed both CPU and peak RSS targets in both passes.
  Skipping publication when the main-heap freeze horizon and page estimate
  are unchanged reduced median repeat CPU by 76%, 61%, 78%, 19%, and 35%
  in a second three-sample sweep. Repeat WAL dropped to zero on the narrow
  cases and fell by half on both external cases. First-pass WAL was
  identical and the surviving rows, freeze counts, and TOAST payload checks
  passed. Applying the same guard to the TOAST horizon and page estimate
  eliminated the remaining repeat WAL on both external workloads. In
  another three paired samples, median repeat CPU fell a further 71% for
  external text and 57% for external bytea, and allocation fell 22% and
  16% respectively. All five workloads passed the same correctness checks.
  Focused restart and mandatory TOAST freeze deadline checks also passed.
  The ordinary 6,000-row run after both catalog guards still measured
  15.14×, 18.42×, 9.76×, 55.44× and 23.32× C CPU in case order.
  Lisp vacuum allocated 2.48, 2.66, 4.42, 224.49 and 281.68 MiB.
  Setup-inclusive peak RSS, in MiB on Lisp/C, was 147.2/19.3, 146.7/19.5,
  147.8/19.7, 203.4/47.6 and 204.2/71.7. WAL ratios stayed at 12.37×,
  14.14×, 26.14×, 131.98× and 81.80×. All surviving-row and payload checks
  passed.
  Primary WAL preflight and apply now each reuse one buffer for successive
  same-size spilled frames. Both passes still read and validate every frame.
  In a separate three-sample sweep against the ordinary baseline above,
  allocation fell 28.5% for external text and 17.1% for external bytea.
  Median CPU fell 36.0% and 10.3% on those cases. The three narrow cases
  showed no allocation benefit and CPU changes of +11.5%, +0.2%, and
  +10.2%. Peak RSS changed −8.6% for text and +1.7% for bytea. WAL advance
  was identical across all cases. Three focused Rove checks passed,
  including borrowed and retained buffers and corruption on both sides
  of terminal WAL publication.
  The live indexed and unindexed vacuum crash-and-restart fixtures also
  passed with a one-byte spool memory limit, forcing page frames to disk.
  The unindexed fixture verifies no heap-slot or visibility change before
  terminal WAL and successful replay after durable flush. The indexed
  fixture verifies the dead slot survives a crash between index cleanup
  and heap-slot reuse, then checks the slot and visibility after retry.
  The append path also reuses an exact-size encoding buffer after a
  successful disk-spool write. Resident frames retain independent
  storage. A Rove check verifies identical bytes when encoding into a
  prefilled vector. Three paired ordinary VACUUM samples per workload
  passed with identical WAL advance. Relative to the read-reuse run,
  allocation fell another 20.0% for external text and 10.3% for bytea.
  Median CPU rose 3.0%–22.2% on the narrow cases and 30.1%–54.0% on
  the external cases in this separate run. A same-image comparison
  alternated reuse with a control that discarded the buffer argument in
  the encoder. In three fresh samples per workload, median CPU changes
  were −7.6%, +34.7%, −5.1%, −15.9%, and +18.6%. CPU did not improve
  consistently. The external workloads repeated the allocation reductions
  (19.9% and 10.3%) and had 4.8% and 9.4% lower peak RSS, respectively.
  The narrow workloads stayed within 1% in allocation and peak RSS.
  WAL advance matched for all cases. The chunked WAL Rove fixture now
  verifies actual reuse across two full frames followed by a short frame
  and checks the encoded WAL records against the legacy writer.
  Five focused primary WAL Rove checks passed, including one split pause
  across multiple frames, whole-record validation before page apply,
  empty batches, and corruption before and after terminal publication.
  The full live scheduler, restart, promotion and mandatory freeze
  fixture passed on the same worktree.

  ANALYZE counts sampled visibility-map pages by byte with separate masks
  for visible and frozen flags. It clips the final byte to the sampled heap.
  A Rove check covers zero pages, partial bytes, a map-page boundary and
  a heap extending beyond the map. A same-image count microbenchmark with
  borrowed page fixtures at 1, 32, 1,024 and 32,673 heap pages measured
  1.7×, 10.7×, 16.3× and 16.3× lower CPU time than per-block iteration,
  with less allocation in each case. This measures the catalog visibility
  count used by ANALYZE, excluding sampling and catalog publication.
  A same-build whole-command comparison ran three 6,000-row samples per
  variant after VACUUM FREEZE, with the old count restored in control
  sessions for the baseline. For indexed int4, indexed int8, ASCII varchar,
  external text and external bytea, median ANALYZE CPU changed by +0.6%,
  −2.4%, −4.8%, +0.9%, and +0.3%. Allocation was flat or up by at most
  33 KiB. Median Lisp/C CPU was 2.66×, 2.73×, 3.21×, 2.08×, and 2.44×.
  Peak RSS, including setup, was 146.9/19.7, 146.9/19.6, 148.1/20.9,
  203.2/48.1, and 207.9/72.0 MiB on Lisp/C. The run did not establish a
  general whole-command speedup at this scale.
  The paired harness now exposes the post-vacuum measurement with
  `--rows 6000 --samples 3 --freeze --measure-analyze`. It checks that
  ANALYZE publishes nonempty relation statistics and preserves the
  frozen page counts. In case order, median Lisp/C ANALYZE CPU was
  2.97×, 8.25×, 3.21×, 2.39×, and 2.65×. Lisp allocation was 0.53,
  0.50, 1.93, 0.75, and 0.78 MiB. Peak RSS on Lisp/C was 146.8/20.0,
  147.1/19.9, 148.3/21.1, 214.6/48.4, and 208.3/72.6 MiB. Indexed
  int8 used 3.02–3.12 ms of Lisp CPU in this run and needs a controlled
  repeat to explain the difference from the preceding comparison.
  Five-sample repeats on the same build measured 3.08× and 3.28× C CPU
  for indexed int4 and int8 with affinity to two distinct cores, and
  3.10× and 7.65× without affinity. The unpinned int8 samples separated
  into two groups at 1.14–1.22 ms and 3.16–3.33 ms. Per-thread CPU
  placed the extra work on the query backend. In ten further unpinned
  int8 diagnostics, every slow sample coincided with 1.25–1.36 ms of
  SBCL GC runtime, while the 1.22 ms sample recorded no collection.
  GC timing accounts for much of the variation in this short phase.
  After adding integer heap-order statistics, the paired 6,000-row
  ANALYZE sweep passed all five workloads. Median Lisp/C CPU in case
  order was 2.45×, 2.40×, 3.38×, 2.64×, and 2.31×. Lisp allocation
  was 0.53, 0.53, 1.94, 0.71, and 0.84 MiB. Peak RSS was
  147.0/19.9, 146.8/19.9, 147.8/21.3, 175.7/48.5, and 192.7/72.5 MiB
  on Lisp/C. A same-image diagnostic alternated seven ANALYZE runs per
  variant with the integer rank calculation enabled or replaced by a
  nil result. Median CPU changes ranged from −9.3% to +2.3%, with
  no peak RSS change. The three narrow workloads allocated 24–80 KiB
  more. Both variants tracked physical sample order, so this measures
  rank calculation and catalog publication, excluding ordinal tracking.
  Replacing the rank pairs with parallel vectors did not reduce
  whole-command allocation consistently in seven alternating samples.
  CPU changed +2.0%, +0.8%, +2.8%, +7.4%, and −15.1% in case order,
  with flat peak RSS. The trial was reverted.
  ANALYZE frequency buckets now use the value hash directly. The existing
  equality checks resolve collisions, including forced collisions between
  byte vectors and case-sensitive strings. Five focused Rove tests passed.
  In a same-process alternating diagnostic at 6,000 rows, excluding the
  first sample of each variant, median CPU fell 6.1%, 4.0%, 0.4%, 0.8%,
  and 5.8% in case order. Allocation fell about 16, 16, and 31 KiB on the
  first three workloads and rose about 1 and 27 KiB on external text and
  bytea. A separate three-sample paired run measured 3.29×, 3.63×, 3.29×,
  1.99×, and 2.65× C CPU. The paired run did not isolate the effect of
  the bucket change on GC or peak RSS.
  The scalar histogram now uses the accepted MCV entries directly and
  sizes its sort vector to the remaining frequency total. A new Rove
  check verifies weighted bounds and the single-value cutoff. In an
  alternating same-image diagnostic, the dense 300-value case was flat,
  the 16-value case allocated about 83% less, and the 20-value case with
  ten MCVs allocated about 40% less. An all-MCV case allocated no histogram
  storage. Three paired 6,000-row samples passed for each workload. The
  whole-command CPU results varied across builds, including the previously
  observed slow indexed int8 samples.
  Visibility-map address calculation now takes the remainder from each
  quotient operation. A same-image comparison verified the three returned
  coordinates on 100,000 block numbers and used about 13% less CPU for
  address calculation. The three-sample paired repeat-freeze runs changed
  median Lisp CPU by +27.1%, +9.4%, +5.9%, −13.2%, and −5.1% across the
  five cases. Those separate runs did not establish a general VACUUM gain.
  The startup dead-tuple survey now derives visibility addresses from the
  slot within each borrowed map page. A boundary regression covers a scan
  starting near the end of one map page and finishing in the next. In an
  alternating same-image comparison, median scan CPU fell about 13%, 57%,
  58%, and 7% over ranges of 1, 32, 1,024 and 32,673 entries. The largest
  range crosses an absent map page. Allocation was effectively flat.
  An alternating same-image trial on 1,024 entries skipped all-visible
  bytes and polled interrupts once per skipped byte. Callback totals
  matched. Median CPU fell 68% for an all-visible map and 5% for an
  absent map, but rose 13% for mixed flags and 31% for all-clear flags.
  Allocation was effectively flat. The trial was reverted because the CPU
  improvement did not generalize.

  | Case | Lisp CPU ms, first / repeat | Lisp allocation MiB, first / repeat | Repeat Lisp/C CPU | Peak RSS MiB, Lisp / C |
  | --- | ---: | ---: | ---: | ---: |
  | Indexed int4 | 3.45 / 0.86 | 1.29 / 0.18 | 8.68× | 177.0 / 18.5 |
  | Indexed int8 | 3.32 / 0.72 | 1.44 / 0.18 | 6.87× | 177.0 / 18.6 |
  | ASCII varchar(127) heap | 2.22 / 0.80 | 1.97 / 0.18 | 8.50× | 142.8 / 18.2 |
  | External text | 67.23 / 1.65 | 88.02 / 0.40 | 12.25× | 209.6 / 31.2 |
  | External bytea | 99.49 / 1.91 | 129.74 / 0.57 | 4.27× | 244.5 / 40.1 |

  A trial reused the end of each run of all-frozen bits from one visibility
  map page during the main heap scan. At the same scale, the two external
  workloads used 18% and 25% less repeat CPU, and allocated 24% and 45%
  less. The three narrow holdouts used 1%, 12%, and 15% more repeat CPU.
  First-pass CPU and allocation showed no consistent improvement.
  The trial was reverted because the gains did not generalize to the
  narrow holdouts.

  The initial 20,000-row baseline uses three fresh-process samples per engine.
  Median Lisp/C CPU was 58.5× for indexed int4 and 54.5× for indexed int8.
  The unindexed ASCII varchar(127) and external-text holdouts were 151.9× and
  132.9×. Median Lisp allocation was 49.5, 55.8, 116.8 and 3,426.6 MiB,
  respectively. Lisp peak RSS was 414–487 MiB versus 22–104 MiB in the C query
  backend. The high-water marks include workload setup. This baseline measures
  the engine shared with manual VACUUM, excluding the scheduler's poll interval.
  Reusing the word-at-a-time octet comparison for page publication reduced
  median CPU by 2.4%, 2.6%, 3.5%, and 6.7% on those same four cases.
  Allocation was unchanged. The external-text CPU profile also attributed
  about 15% of samples to scanning free-space bucket lists during page updates.
  Linking bucket entries in both directions removed that scan. In the next
  three-sample run, median external-text CPU fell another 15.0%, the indexed
  cases were within 1%, and the ASCII heap took 5.8% more CPU. Peak RSS and
  allocation were nearly unchanged. The ASCII result leaves this tuning
  pass short of the holdout requirement.
  Retaining the tail of the dead-TID batch removed repeated scans of the
  accumulated list. Compared with the preceding run, median CPU changed by
  +0.9% on indexed int4, −1.6% on indexed int8, −1.5% on the ASCII heap and
  −6.5% on external text, with nearly unchanged allocation and peak RSS.
  Borrowing read-only buffer images and reusing one private proposal page
  reduced median CPU by another 4.6%, 3.1%, 20.9%, and 10.7%, respectively.
  Allocation fell by 16.8%, 14.9%, 32.8%, and 27.7%. Peak RSS was unchanged
  on the first three cases and fell 3.3% on external text. All four cases
  improved on CPU and allocation, with the 3× targets still open.
    The current three-sample, 20,000-row rerun measured median Lisp/C CPU
    ratios of 53.5×, 53.0×, 129.2× and 83.4× on the same four cases. Median
    Lisp/C peak RSS was 415/22, 415/22, 415/25 and 469/104 MiB. Median Lisp
    allocation was 41.1, 47.5, 78.5 and 2,478.0 MiB. Both targets remain open.
    A reusable compaction page reduced allocation by 1.6%, 1.4%, 4.1% and
    3.2%, with nearly unchanged peak RSS. Median CPU changed by +1.1%, +2.6%,
    −0.8% and −0.8%. The experiment was reverted because CPU did not improve
    across the workloads.
    After the startup-counter changes, a three-sample rerun measured median
    Lisp/C CPU of 83.5×, 88.4×, 149.5× and 91.8×, respectively. Median Lisp/C
    peak RSS was 415/22, 415/22, 415/25 and 474/104 MiB. Median Lisp allocation
    was 41.2, 47.6, 79.0 and 2,478.1 MiB. The harness uses freshly created
    heaps and therefore leaves startup survey cost outside this comparison.
    The runs did not alternate builds, so the CPU change needs a controlled
    comparison before it can be attributed to the patch.
    A fresh 20,000-row run alternating C-first and Lisp-first samples
    measured median CPU ratios of 84.7×, 88.4×, 120.1× and 84.6×.
    Peak RSS was 416/22, 415/22, 415/25 and 477/104 MiB. Median Lisp
    allocation was 41.2, 47.6, 78.9 and 2,478.2 MiB. This run establishes
    the current baseline for future tuning. The full autovacuum and
    freeze fixture also passed on the current tree.
    Checking the removal horizon before consulting transaction status
    avoids status lookups for XIDs that cannot be removed. An alternating
    rerun measured median Lisp CPU changes of −33.0%, −32.6%, −24.1%
    and −1.5% from that baseline. Allocation was effectively unchanged.
    Peak RSS was about 415 MiB on the first three cases and 461 MiB on
    external text. The autovacuum and freeze integration fixture passed.
    Skipping later visibility checks once a page was known non-visible
    passed the freeze fixture but changed median CPU by +0.9%, −1.8%,
    −0.7% and −0.9%, with unchanged allocation and 1.7% higher external
    text peak RSS. The experiment was reverted.
    A two-entry terminal CLOG cache scoped to a heap vacuum reduced
    median CPU by 61.1%, 60.3%, 39.5% and 10.1% from the horizon-first
    run. Allocation was unchanged. Peak RSS was about 415 MiB on the
    first three cases and 469 MiB on external text. The full autovacuum
    and freeze fixture passed.
    Restricting the cache to visibility predicates keeps direct CLOG
    reads uncached. The final scoped version reduced median CPU by
    60.6%, 59.8%, 38.7% and 9.8% from the horizon-first run, with similar
    peak RSS and allocation. The full fixture passed again.
    The abort predicate now reads terminal status once and rechecks an
    initially in-progress XID after observing it leave the active set.
    This preserves a concurrent commit that became visible before XID
    release. The freeze fixture passed. Median CPU changed by +0.1%,
    −1.2%, −2.2% and −1.7% from the scoped-cache run, with effectively
    unchanged allocation and external-text peak RSS rising to 478 MiB.
    A focused Rove regression verifies terminal reads, active XIDs,
    commit publication before release, and the crash-left status. The
    recheck accepts only the recognized aborted and in-progress statuses.
    A separate Rove regression covers CLOG cache keys across XID epochs,
    including an in-progress read followed by a committed read and reuse
    of both terminal cache entries.
    A fresh three-sample baseline before the WAL spool change measured
    Lisp/C median CPU ratios of 22.0×, 23.3×, 54.9× and 82.7×.
    Median peak RSS was 416/22, 416/22, 416/25 and 474/104 MiB.
    Median Lisp allocation was 41.2, 47.6, 78.9 and 2,478.2 MiB.
    Decoding staged WAL page records from their payload offset removed a
    record copy during preflight and apply. In the next three-sample run,
    median Lisp CPU fell 5.7%, 2.5%, 34.3% and 1.6%, and allocation fell
    10.6%, 10.4%, 16.2% and 13.0%. Median peak RSS changed by at most 0.3%
    on the first three cases and rose 1.9% on external text. The CPU and
    peak RSS targets remain open.
    Scratch-page validation reduced median allocation by another 5.5%,
    5.6%, 9.8% and 7.6%. CPU changed by +2.9%, +3.3%, −3.3% and −5.3%.
    Peak RSS was essentially flat on the first three cases and fell 2.7%
    on external text. CPU did not improve across all four workloads.
    Direct checksum validation in the spool buffer replaced the scratch
    copy. Relative to the offset-only run, median allocation fell 5.9%,
    5.8%, 9.9% and 7.6%. CPU changed by +2.3%, +0.4%, −2.1% and −5.3%.
    Peak RSS was flat on the first three cases and rose 1.8% on external
    text. CPU improvement across all four workloads remains unverified.
    Primary WAL assembly now borrows dirty pages under the WAL lock and
    stamps the payload directly. In a same-build A/B with three 8,000-row
    samples per case, alternating copied and borrowed modes after a full
    GC before each VACUUM, median Lisp allocation fell by 7.5%, 7.6%,
    10.8%, and 8.2%. CPU changed by +0.5%, −1.7%, −10.1%, and −3.6%,
    with essentially unchanged peak RSS. The separate 20,000-row C
    comparison measured 21.8×, 23.5×, 79.1×, and 69.7× CPU, with median
    Lisp/C peak RSS of 416/23, 416/22, 416/25, and 514/104 MiB. The
    unforced-GC ASCII result varied across samples and both targets remain
    open. Rove verifies byte-identical records for heap and visibility
    pages and confirms that the borrowed buffers remain unchanged. The
    chunked WAL tests and full autovacuum and freeze fixture passed.
    Encoding page images directly into the staged replay record avoids
    copying the payload into that record after WAL append. The 20,000-row
    comparison across the same cases reduced median Lisp allocation by
    another 6.8%, 6.6%, 12.2%, and 8.8%. Median Lisp CPU changed by +3.0%,
    +2.4%, −1.1%, and +2.5%. Median peak RSS was flat for the first three
    cases and fell from 514 to 475 MiB for external text. The runs used
    separate builds with unforced GC, so they do not isolate these CPU and
    RSS differences. The chunked Rove test compares complete WAL records,
    including their CRCs, with the unprefixed path. All six targeted WAL
    tests and the full autovacuum and freeze fixture passed. The 3× targets
    remain open.
      Heap slot cleanup now walks the block runs already collected by the heap
      scan. This removes a hash table and per-TID grouping cells from each
      vacuum batch. A three-sample 20,000-row comparison against the preceding
      build measured median allocation down 0.5%, 0.4%, 0.3%, and 0.1% across
      the same four cases. CPU varied in both directions across builds.
      Median Lisp/C CPU was 21.5×, 22.5×, 66.5×, and 68.2×. Median Lisp peak
      RSS was approximately 416 MiB for the first three cases and 479 MiB
      for external text. Both targeted Rove checks and the full live
      autovacuum and freeze fixture passed.
      After the vacuum catalog and combined ANALYZE changes, a fresh
      three-sample baseline measured median Lisp/C CPU of 19.1×, 20.3×,
      74.4×, and 58.2× across the same four cases. Peak RSS was 416/22,
      416/22, 416/25, and 473/104 MiB. Lisp allocation was 24.2, 28.6,
      46.7, and 1,639.1 MiB. The run used separate builds and does not
      isolate the cost of publishing the new catalog counters.
      Index vacuum now borrows leaf pages for read-only probes and releases
      the borrow before publishing a detached replacement. Against the
      preceding three-sample baseline, median allocation fell 19.2% and
      22.6% for indexed int4 and int8, and 1.3% for external text.
      The unindexed ASCII control was unchanged. Median CPU changed by
      −4.9%, −5.7%, +3.6%, and +0.2%, respectively. The separate builds
      and shifted control leave cross-workload CPU improvement unverified.
      Each index scan now reuses its page handle and a scratch page for
      clean-cache misses. A matching three-sample run measured allocation
      reductions of 7.8% for indexed int4, 9.6% for indexed int8 and 0.6%
      for external text, with unchanged allocation on the unindexed heap.
      Median CPU changed by +1.1%, −0.7%, −8.1% and +1.9% in case order.
      The separate builds and movement in the unindexed control leave
      the CPU effect unisolated. Peak RSS was flat except for external
      text, which was 1.5% higher.
      Updating a visibility-map page now checks the fork size only when
      the page is missing. The next three-sample run measured 0.3–0.7%
      lower allocation across all four workloads and essentially unchanged
      peak RSS. Median Lisp CPU changed by −3.0%, −1.8%, +0.9%, and −5.4%
      in case order. The separate builds do not isolate those CPU changes.
      Index cleanup packs each TID into an integer key, removing conses
      from both the dead-TID set and leaf probes. The next three-sample
      run measured 6.1% and 5.3% less allocation for indexed int4 and int8,
      0.4% less for external text, and effectively unchanged allocation
      for the unindexed ASCII heap. Median Lisp CPU was lower on the three
      indexed workloads and higher on the unindexed control. The runs
      used separate builds, so the CPU delta is not isolated. Peak RSS
      remained approximately 416 MiB for the first three cases and
      478 MiB for external text. Two targeted Rove checks and the full
      live autovacuum and freeze fixture passed.
      Index vacuum probes plain leaf TIDs in place and decodes a leaf
      only on a match or when validating a segmented key. The next
      three-sample run measured 14.4% and 13.9% less allocation for
      indexed int4 and int8, 1.3% less for external text, and unchanged
      allocation for the unindexed ASCII heap. Median Lisp/C CPU was
      20.4×, 20.1×, 71.1×, and 59.4×. The unindexed control's CPU also
      shifted between builds, so the run does not isolate CPU savings.
      Lisp peak RSS was 416–472 MiB. Focused Rove checks cover TID
      key widths, plain leaf-probe hits and misses, and validation of
      segmented keys even when the TID set is empty. The full live
      autovacuum and freeze fixture passed.
      B-tree vacuum now transfers its detached replacement leaf to WAL
      staging under the existing relation writer lock. Three alternating
      6,000-row samples per variant in the same build reduced median
      allocation by 8.5% and 10.7% for indexed int4 and int8. Allocation
      was flat for the unindexed ASCII control and fell by 0.4% and 0.6%
      for external text and bytea. Median CPU changed by +1.7%, +4.7%,
      −3.5%, −6.6%, and +1.2% in case order, so the trial established an
      allocation gain on indexed integers without a general CPU gain.
      Median peak RSS changed by at most 3.2%. Three focused Rove tests,
      the native scheduler and freeze fixture, and paired relation-option
      and threshold-reload checks passed.
      Returning the TID run's tail and count directly from the heap scan
      removed two list walks per changed page. Three 20,000-row samples
      per case showed median Lisp CPU changes of +4.8%, +2.8%, +0.2%,
      and +3.1% in case order, and allocation changes below 0.2%.
      Separate builds limit attribution. The experiment was reverted
      after it showed no cross-workload gain. Sampling external-text
      VACUUM attributed about half of the samples to file operations
      and about 9% to WAL CRC32C.
      Vacuum now reclaims reusable slots in the first pass on unindexed
      heaps, following C's lazy_scan_prune. A same-build A/B with three
      alternating 20,000-row samples reduced median Lisp CPU by 22.9%,
      19.6%, and 73.3% on unindexed int4, int8, and ASCII varchar(127).
      Allocation fell 38.0–39.0%, with peak RSS essentially flat. In the
      separate C comparison, median Lisp/C CPU was 18.3×, 19.6×, 19.1×,
      and 64.5× for indexed int4, indexed int8, ASCII heap, and external
      text. Peak RSS was 416–474 MiB in Lisp and 22–104 MiB in C.
      The dedicated regression verifies that an old snapshot protects
      the slot. A crash after syncing the page images but before the
      maintenance record leaves the slot occupied. A crash after the
      record is flushed and before the heap write replays the cleanup
      and makes the slot reusable. The full live fixture passed. The retry and
      concurrent-writer unit tests now intercept the borrowed page
      acquisition path and both passed.
      Storage block counts now skip path resolution when the relation
      stream is already open. An alternating A/B of 100,000 calls per
      sample measured 70–73% less CPU and 89–90% less allocation for
      cached main and visibility forks. Three 20,000-row vacuum samples
      per case showed no consistent whole-operation improvement.
      Three storage and WAL regressions passed.
      The launcher-only GC change lowered median vacuum peak RSS from
      about 417 MiB to 243–249 MiB on indexed int4, indexed int8, and
      the ASCII heap. External text still peaked at about 487 MiB.
      The RSS measurements include workload setup. CPU varied across
      the separate builds, and both 3× targets remain open.
      At the 64 MiB server interval, median vacuum peak RSS fell to
      181–185 MiB on indexed int4, indexed int8, and the ASCII heap.
      The external-text holdout fell from 487 MiB to 386 MiB.
      CPU changes across the four workloads ranged from −5.7% to
      +3.5%. All cases remain above the 3× targets.
      After the local workflow qualification, a fresh alternating run
      confirmed median Lisp/C CPU ratios of 19.7×, 19.3×, 19.3×, and
      63.0×. Median peak RSS was 181/22, 182/22, 184/25, and 385/104 MiB.
      Lisp allocation was 18.0, 20.0, 28.7, and 1,600.3 MiB, respectively.
      An allocation profile of that external-text vacuum attributed 25.2%
      of samples to clean-page reads, 16.2% to copying decoded staged WAL
      page images during apply, 13.3% to reading transient dirty pages,
      and 12.2% to copying pages into the dirty store. Read and write
      syscalls were the largest named CPU samples. C's lazy scan uses a
      maintenance read stream and pins buffer pages directly.
      A same-build A/B recycled unpinned clean-cache buffers on misses.
      The indexed int4, indexed int8 and ASCII cases showed no allocation
      gain, with median CPU up 11.6%, 5.9%, and 1.3%. External text
      allocated 4.6% less and took 0.6% less CPU, while peak RSS rose 3.8%.
      The experiment was reverted.
      Primary apply now validates each complete staged WAL record, then
      copies its page spans into one reusable buffer for synchronous writes.
      Recovery retains its owned page images. In a same-build A/B with
      three alternating 20,000-row samples per variant and case, median
      CPU fell 1.8%, 1.5%, 5.0%, and 4.1% across the four workloads.
      Allocation fell 11.6%, 11.9%, 11.2%, and 10.1%. Peak RSS was
      essentially flat on the first three cases and fell 2.7% on
      external text. A fresh paired run measured Lisp/C CPU of 19.6×,
      20.8×, 18.8×, and 59.1× and peak RSS of 181/22, 182/22, 185/25,
      and 403/104 MiB. Six focused WAL tests and the live autovacuum
      and freeze suite passed. The 3× targets remain open.
      An append-side experiment reused a reader buffer for spilled dirty
      pages. External-text allocation fell 9.2%, but CPU rose 3.7% and
      peak RSS rose 5.8%. Allocation was flat on the three smaller cases.
      The experiment was reverted. The WAL equivalence test now checks
      distinct page bytes across chunk boundaries.
      A fresh paired 20,000-row run measured median Lisp/C CPU of 20.3×,
      18.5×, 17.5×, and 62.0×. Lisp allocated 15.8, 17.6, 25.5, and
      1,439.0 MiB, respectively. Median peak RSS was 181/22, 184/22,
      185/25, and 403/104 MiB. In all four cases the median high-water
      mark before VACUUM was within 1 MiB of the final value on Lisp.
      Lowering the workload's peak RSS therefore also requires work
      before VACUUM begins.
      Isolating the external-text VACUUM in SBCL's CPU profiler attributed
      37.6% of 205 samples to read, write and generic syscall frames, and
      7.8% to WAL CRC32C. Skipping redundant owner entry for an already
      open dirty scratch stream passed four focused WAL tests. In the
      paired benchmark external-text median CPU fell 1.0% and allocation
      was flat. Median CPU on the three smaller cases varied from 2.9%
      lower to 3.9% higher across builds. The experiment was reverted.
      A Linux positioned page I/O experiment used three alternating
      20,000-row samples per mode. Median CPU changed by −15.8%, −2.9%,
      +2.5%, and +0.2%, in case order, with essentially flat allocation.
      Peak RSS on external text rose 5.4%. Some int4 setup samples also
      included cold compilation, so the apparent int4 improvement is
      unisolated. The experiment was reverted. The preceding paired C
      baseline measured CPU ratios of 20.5×, 19.4×, 18.2× and 56.2× at
      183/22, 182/22, 185/25 and 403/104 MiB peak RSS, respectively.
      Lazy vacuum now derives visibility while pruning unindexed heap
      pages and publishes the heap and map edits in the same WAL batch.
      This first change covered unindexed heaps. Three alternating
      20,000-row samples per variant measured
      median CPU reductions of 22.8%, 19.2% and 28.2% on unindexed int4,
      int8 and varchar(127). Median allocation fell by 18.4%, 18.4% and
      19.2%. Peak RSS was flat on int4 and varchar and rose 2.3% on int8.
      The crash regression verifies that slot and visibility edits replay
      together after WAL flush. The full autovacuum and freeze fixture
      passed. The paired C run measured CPU ratios of 20.9×, 19.0×,
      12.5× and 59.9× in the standard case order. Median peak RSS was
      184/22, 182/22, 185/25 and 404/104 MiB. Both 3× targets remain open.
        The current 20,000-row, three-sample paired rerun measured median
        Lisp/C CPU of 19.3×, 18.5×, 12.7× and 53.7×. Median peak RSS was
        181/22, 182/22, 185/25 and 403/104 MiB. Lisp allocated 14.9, 16.6,
        20.7 and 1,393.1 MiB respectively. The Lisp process was within
        1 MiB of its final high-water mark before VACUUM in each case.
        The optional `--measure-setup` phase breakdown identifies where
        the high-water mark rises. In one paired 20,000-row diagnostic
        run, pg-lisp reached 180–182 MiB during inserts on indexed integers.
        ASCII reached 178 MiB after inserts and 184 MiB after deletion.
        External text rose from 219 MiB after inserts to 382 MiB after
        deletion, with no further high-water increase during VACUUM.
        Removing the duplicate index-maintenance flush yielded 17.8× and
        16.4× C CPU on indexed int4 and int8 in the next three-sample run.
        Median Lisp allocation and peak RSS were effectively unchanged.
        The builds were measured separately. The trailing-batch refactor
        landed during the external-text samples, so the run cannot isolate
        the CPU effect across all four cases.
        A fresh three-sample run with both changes measured median Lisp/C
        CPU of 17.8×, 16.7×, 12.7× and 57.0×. Median peak RSS was
        181/23, 182/23, 185/25 and 403/104 MiB. Lisp allocated 14.9,
        16.6, 20.7 and 1,393.0 MiB, respectively.
        Simple DELETE now uses the existing column-demand walker to leave
        unneeded external values in their physical representation. Logical
        capture still materializes the old row when the transaction needs it.
        DELETE rechecks and foreign-key checks materialize a separate row,
        preserving the claimed tuple's physical pointers for chunk deletion.
        A live foreign-key fixture verifies that old snapshots retain access
        and that vacuum reclaims the chunks after the reader commits.
        A paired concurrent UPDATE/DELETE checks that DELETE re-evaluates
        a toasted predicate on the replacement row. The native fixture
        also verifies that no occupied TOAST slots remain after VACUUM.
        In a single 20,000-row diagnostic comparison, external-text DELETE
        allocated 1,627 MiB versus 3,814 MiB and took 1.81 s versus 3.06 s
        of CPU. The three smaller workloads had essentially flat allocation.
        This separate-build comparison does not isolate CPU or peak RSS effects.
        The TOAST DML suite passed. The logical replication fixture also
        verified that deleting a 40 MiB external value by primary key
        removes the matching row on the subscriber.
        A three-sample run confirmed 1,627 MiB median allocation and
        1.21 s median CPU for the external-text DELETE. Median peak RSS
        was 219 MiB after insertion, 353 MiB after DELETE and 390 MiB
        after VACUUM. During VACUUM, the four CPU ratios were 17.8×,
        15.6×, 12.4× and 58.2× C. The CPU and RSS targets remain open.
        TOAST validation skips the byte scan for typed octet vectors.
        The paired relation-option checks and the full native scheduler,
        restart, promotion and mandatory freeze fixture passed afterward.
        The three-sample rerun measured 1.18 s median external-text DELETE
        CPU versus 1.21 s, with essentially flat allocation and peak RSS.
        The smaller DELETE controls changed by 0.0–3.0% in median CPU.
        These separate builds do not establish a general CPU gain.
      Indexed lazy vacuum now classifies pages without dead slots during
      its scan and classifies the current page again during heap reap
      after durable index cleanup. VACUUM FULL still uses the standalone
      visibility pass. The crash fixture confirms an interim dead slot
      and clear visibility bits after restart, followed by reuse and
      correct catalog counts after VACUUM FREEZE. Autovacuum and physical
      reader replay fixtures passed. A concurrent insert between durable
      index cleanup and heap reap keeps that page non-visible at the
      original vacuum horizon. In a three-sample comparison across
      builds, median Lisp allocation changed by −6.2%, −5.3%, 0% and −3.2%
      in standard case order. CPU changed by −6.2%, +3.8%, +5.8% and
      −6.5%, with the unindexed control also shifting across builds.
      Median CPU was 18.9×, 18.2×, 13.1× and 57.3× C. Median peak RSS
      was 181/22, 182/22, 185/25 and 403/104 MiB. The 3× targets remain open.
      Vacuum treats confirmed aborted insert XIDs as removable even when
      they are newer than the removal horizon, once they leave the active
      set. A Rove test covers an abort published before XID release.
      Committed deletes still
      have to precede that horizon. The indexed fixture keeps a repeatable
      read snapshot open across an insert and rollback and verifies that
      VACUUM reclaims the aborted slot while preserving the snapshot.
      The full autovacuum suite passed. Physical reader replay passed
      on a third run after two replay-position timeouts at different
      barriers.
      A fresh benchmark measured CPU ratios of 18.5×, 18.7×, 12.8× and
      52.4× C, at peak RSS of 184/22, 182/22, 185/25 and 403/104 MiB.
      Allocation was essentially unchanged across the two builds.
        Lazy vacuum now reuses a private compaction page for both immediate
        heap pruning and the reap after index cleanup. The cl-spec property
        compares the entire output page with fresh-buffer compaction, including
        repeated reuse of dirty scratch and an empty page. In a same-process
        compaction probe, 3,000 calls used about 24.6 MB with a fresh buffer
        and allocated no bytes with scratch; median CPU fell 17.6%.
        In separate builds with three 10,000-row samples per case, VACUUM
        allocation fell 4.3%, 3.8%, 15.3% and 5.7% in standard case order.
        CPU changed by +1.2%, +10.7%, +0.9% and +0.1%; peak RSS changed by
        at most 1.4%. The paired C run measured 9.1×–56.0× CPU and 5.2×–9.4×
        peak RSS. Both 3× targets remain open.
        B-tree vacuum copies surviving plain leaf entries from their encoded
        spans. Leaves with segmented keys still use the validating decoder.
        A same-process comparison confirmed identical output pages. Across
        2,000 rebuilds with half the entries removed, median CPU fell 27.7%
        and allocation fell 76.3%. In separate three-sample runs of the
        10,000-row VACUUM workloads, allocation fell 20.0% for indexed int4
        and 21.4% for indexed int8, was flat on the ASCII heap and fell
        0.7% on external text. CPU changes were +5.8%, −7.5%, +3.4%, and
        +2.5%, respectively. Paired CPU was 8.8×–54.8× C and peak RSS
        was 5.0×–9.5× C. The 3× targets remain open.
        The final run with explicit span validation confirmed allocation
        reductions of 20.6% and 21.1% for the two indexed integer cases.
        CPU changes from the compaction-only build were −1.6%, −12.9%,
        +0.7%, and −3.6%. Paired CPU was 9.0×–55.7× C and peak RSS was
        5.0×–9.4× C.
        Vacuum validates every live item span before choosing a rebuild path.
        A regression with a segmented key followed by a bad line pointer
        verifies that the decoding fallback cannot bypass span validation.
          The vacuum harness accepts `--freeze` and checks that the relation's
          frozen XID advances. Three paired 6,000-row samples per mode and
          case measured Lisp/C CPU of 10.0×, 16.6×, 9.5× and 52.2× with
          FREEZE, versus 11.8×, 15.7×, 7.3× and 59.5× for ordinary VACUUM.
          Lisp median CPU changed by −1.9%, +2.6%, +3.1% and −1.2% across
          the separate runs, with essentially unchanged allocation. Forced
          freeze peak RSS was 184/19, 184/19, 179/20 and 301/47 MiB for
          Lisp/C. The gap also appears on ordinary VACUUM. Both 3×
          targets remain open.
          A 6,000-row repeat with `--freeze --measure-setup` measured
          insert, delete and vacuum separately. Median Lisp peak RSS
          reached 184 MiB during insertion for both indexed integer cases
          and 179 MiB during deletion for the unindexed ASCII case. Vacuum
          added less than 1 MiB in those cases. External text reached
          187 MiB after inserts, 254 MiB after deletion and 299 MiB after
          vacuum. Its Lisp allocation was 1,337, 423 and 393 MiB by phase.
          Unlike the earlier 20,000-row run, external-text vacuum itself
          increased peak RSS at this scale.
          The phase harness also samples current RSS alongside peak RSS.
          In a further three-sample repeat, median external-text Lisp RSS
          rose from 254 to 299 MiB across vacuum and was still at the
          high-water mark when the command returned. C remained near
          48 MiB. Vacuum changed median current RSS by less than 1 MiB
          on each of the three smaller workloads.
          Three fresh-process diagnostics per workload ran a full GC after
          VACUUM FREEZE, outside the timed command. Median current RSS fell
          from 184, 181, 179 and 300 MiB to about 102 MiB in all four cases.
          The historical high-water marks remained unchanged. This confirms
          that most post-vacuum resident memory is reclaimable by a full GC.
          Three alternating 6,000-row samples per workload compared 32 MiB
          and 64 MiB GC intervals in the same build, set after startup.
          The smaller interval reduced median peak RSS from 179–184 MiB
          to 146–147 MiB on the smaller workloads, and from 307 to 295 MiB
          on external text. Median vacuum CPU changed by +2.4%, −6.3%,
          +0.9% and +10.2%. The external-text CPU cost and modest memory
          gain leave the 64 MiB runtime default in place.
          A same-build repeat at 48 MiB lowered median peak RSS to
          162–167 MiB on the three smaller workloads and from 299 to
          283 MiB on external text. Median vacuum CPU changed by +6.0%,
          −21.8%, +6.3% and +3.9%, with allocation essentially flat.
          CPU improvement did not generalize across the two indexed
          integer cases. The runtime default remains 64 MiB.
          Returning heap-scan page results through lexical values removed
          one list allocation per accepted proposal. Three 6,000-row
          forced-freeze samples per case showed allocation changes under
          0.3%, flat peak RSS, and median CPU changes of −0.6%, +5.7%,
          +5.4% and +0.9% across builds. The experiment was reverted.
           A page-local cache for committed insert and delete XIDs was tested
           on top of the existing vacuum CLOG cache. In separate three-sample
           6,000-row runs, median Lisp vacuum CPU changed by −22.2%, +25.6%,
           −0.9% and +0.5% in standard case order. Allocation rose 2.5% on
           int4 and changed by at most 1.0% elsewhere. Median peak RSS
           changed by at most 2.2%. The experiment was reverted because the
           gain did not generalize across indexed int4, int8 and text.
           The baseline CPU ratios were 15.3×, 12.4×, 9.0× and 55.2× C.
           A fresh external-text call graph isolated VACUUM after a
           20,000-row load and deletion. Read, write, seek and generic
           syscall frames accounted for 81 of 195 CPU samples, and WAL
           CRC32C for 17. In the 3,000-sample allocation trace, clean
           heap-page acquisition accounted for 1,002 samples and the WAL
           dirty-page copy for 1,090. The indexed integer and unindexed
           ASCII profiles had only 5–14 CPU samples each at 60,000 rows,
           too few to attribute their costs reliably.
           Vacuum now stages its reusable proposal directly to a WAL
           scratch slot when the dirty store spills. Resident references
           retain a detached copy. In a same-build alternating comparison
           with three 10,000-row samples per variant, external text used
           3.9% less CPU and allocated 9.6% less. The three smaller cases
           allocated within 0.4%, with CPU changes of −1.5%, −6.9%, and
           +3.1%. Peak RSS changed by at most 0.8% across all four.
           Forcing spill after setup at 6,000 rows reduced allocation by
           8.9%, 8.5%, 10.3% and 11.7%, with CPU changes of −13.2%,
           −1.5%, +10.8% and −7.1%. A five-sample alternating ASCII repeat
           at 20,000 rows measured 9.6% lower CPU and 10.4% lower
           allocation, with effectively flat peak RSS.
           Four Rove checks and the native autovacuum, restart, promotion,
           and mandatory freeze fixture passed, including paired relation
           options. The final paired 6,000-row run measured median
           Lisp/C CPU of 11.4×, 14.7×, 8.8× and 55.7×. Median peak RSS
           was 184/19, 184/19, 179/19 and 272/47 MiB. Lisp allocated
           3.6, 3.9, 5.4 and 353.8 MiB. Both 3× targets remain open.
           Lazy vacuum uses separate caller-owned clean-read workspaces
           for scanning and publication comparison. Cache hits still borrow
           the resident page. The comparison retains the original byte check
           under the write lock, including after any concurrent page change.
           Three alternating 10,000-row samples per variant reduced median
           allocation by 5.8%, 5.1%, and 13.3% on indexed int4, indexed int8,
           and external text. External-text CPU fell 6.4% and peak RSS fell
           3.9%. In a 30,000-row repeat, the indexed cases allocated 6.2%
           and 5.6% less, with CPU changes of +1.6% and −5.7%. The ASCII
           holdout was effectively flat on CPU, allocation, and peak RSS.
           The retry probe passed 19 checks including a concurrent page
           change simulated between scan and comparison reads. The live
           autovacuum and mandatory freeze fixture passed. The paired
           6,000-row run measured median Lisp/C CPU of 11.1×, 15.4×, 9.2×
           and 52.6×, and peak RSS of 184/19, 184/19, 179/19 and 277/47 MiB.
           Lisp allocation was 3.4, 3.8, 5.4 and 306.9 MiB. Both 3×
           targets remain open.
           Passing the vacuum read workspace to spilled dirty-page reads
           was reverted. Even with the resident dirty-page limit forced
           to zero after setup, none of 110, 122, 490 and 9,228 spilled
           reads received a caller workspace. Under the normal limit,
           the smaller cases did no spilled reads and external text did
           7,466, all without a workspace. Three alternating samples per
           variant changed allocation by at most 0.7% in either mode.
           Instrumenting the original path attributed 4,977 of the 7,466
           normal external-text reads and 6,191 of the 9,228 forced reads
           to primary WAL page-image assembly.
           Primary WAL assembly now reads spilled pages into the final
           record payload. It verifies the spill checksum before stamping
           the image and shares the legacy encoding of identity and
           contributors. In a three-sample alternating 10,000-row run,
           external-text allocation fell 12.4% and CPU fell 5.4%, with
           peak RSS 1.7% higher. Allocation changed by under 1% in the
           three smaller cases. Forcing spill at 6,000 rows lowered
           allocation 11.7–17.8% across all four cases. In a five-sample
           30,000-row indexed int4 repeat with spill forced, allocation
           fell 18.4%, CPU rose 3.8%, and peak RSS rose 0.7%. Forced
           external-text peak RSS rose 4.6% in the smaller run.
           Seven focused Rove checks passed, including byte comparison
           with mixed resident and spilled pages. The live autovacuum and
           mandatory freeze suite passed, and physical reader replay
           passed on retry after a replay-barrier timeout.
           A paired 6,000-row FREEZE run with three samples per case
           measured median Lisp/C vacuum CPU of 14.0×, 11.9×, 8.4×
           and 45.5×. Vacuum allocated 3.3, 3.8, 5.5 and 267.6 MiB.
           Median peak RSS was 181/19, 180/19, 178/20 and 285/48 MiB.
           The indexed cases reached those peaks during insertion and
           the ASCII holdout during deletion. External text rose from
           187 MiB after insertion to 266 MiB after deletion and 285 MiB
           after FREEZE. Both 3× targets remain open.
           Allocation profiles attributed about 62% of indexed insertion
           samples to buffer reads. B-tree descent now decodes internal
           entries under a borrowed page handle and releases it before
           descending, while leaf edits use a private page. In alternating
           three-sample A/B runs at 10,000 rows, median insert allocations
           fell 25.4% for int4, 23.8% for int8 and 17.9% for external text.
           Insert CPU fell 5.5%, 4.3% and 4.1%, and peak RSS during insertion
           fell about 2% in all three. Unindexed ASCII insert allocation and
           peak RSS were unchanged. External text still reached a slightly
           higher median peak during FREEZE (+1.2%).
           TOAST deletion validates the full chunk sequence before grouping
           adjacent chunks on the same heap block into one page publication.
           The normal heap DELETE and TOAST paths share the publication and
           savepoint undo logic. In a warm, three-sample A/B at 10,000 rows,
           external-text DELETE CPU fell from 490 to 452 ms, allocation from
           707 to 622 MiB, and peak RSS during DELETE from 294 to 288 MiB.
           A live check verified that savepoint rollback restored the
           payloads and that committed deletion survived restart and FREEZE.
           A distinct TOAST holdout uses 7 KiB binary values with a bigint
           primary key. At 2,000 rows, three alternating A/B samples put
           median DELETE CPU at 102 → 83 ms, allocation at 150 → 116 MiB,
           and peak RSS during DELETE at 213 → 205 MiB. The benchmark checks
           the exact surviving payload after VACUUM for both external
           cases. In a separate three-sample paired C comparison at the
           same row count, FREEZE CPU was 42× C for text and 46× for bytea.
           Median peak RSS was 203/31 MiB for text and 233/39 MiB for bytea.
           At 6,000 rows, SB-SPROF sampled the TOAST vacuum path in
           44 of 50 text samples and 70 of 80 bytea samples. Maintenance
           WAL commit appeared in about half of all samples in both
           runs. Reads, writes, and the CRC32C kernel were the largest
           self-time entries. The indexed int8 run was too short to
           collect a CPU sample. Unlike C's prune/freeze records, this
           path publishes page images, so the profile measures both
           whole-page WAL work and temporary spill I/O.
           A three-sample A/B at 4,000 rows raised dirty-WAL residency
           from 512 to 8,192 pages only for FREEZE. Median text CPU fell
           from 138 to 121 ms, allocation rose from 180 to 190 MiB, and
           peak RSS rose from 245 to 249 MiB. Bytea CPU fell from 206
           to 179 ms, allocation fell from 319 to 289 MiB, and peak RSS
           rose from 269 to 302 MiB. Indexed int8 stayed near 4 ms,
           2.6 MiB allocated, and 177 MiB peak RSS. Keep the 512-page
           limit while improving the spill and publication paths.
           At 4,000 rows, text FREEZE read 4,466 distinct dirty spill
           references, with 4,462 reads following the preceding slot.
           Bytea read 8,211 distinct references 13,445 times, with 2,975
           forward-adjacent reads. Indexed int8 had no spill reads.
           Skipping seeks for adjacent slots during primary WAL assembly
           was reverted. In the two warm text pairs, median CPU changed
           from 136 to 134 ms, while the three bytea pairs went from 208
           to 213 ms. Allocation was effectively unchanged in both.
           Tracing by fork attributed 1,490 text and 8,469 bytea spill
           reads to visibility-map pages. Dirty WAL now reserves up to
           four slots within its existing resident limit for visibility
           pages and replacement versions. At 4,000 rows, median FREEZE
           CPU fell from 137 to 130 ms for text and from 211 to 190 ms
           for bytea. Allocation fell from 180 to 168 MiB and from 319
           to 251 MiB. Peak RSS fell from 247 to 243 MiB and from 273 to
           266 MiB. The text medians exclude the first pair because the
           baseline compiled at server startup. Bytea used three pairs.
           The indexed int8 control used three pairs and stayed near
           4.4 ms, 2.6 MiB allocated, and 177 MiB peak RSS.
           The subsequent paired 6,000-row FREEZE run completed all
           three samples per engine for indexed int4, indexed int8,
           unindexed varchar(127), external text and external bytea.
           Median Lisp/C vacuum CPU was 11.4×, 12.3×, 7.8×, 48.8×
           and 40.5×. Median peak RSS was 177/19, 177/19, 178/20,
           271/48 and 291/72 MiB. Lisp vacuum allocation was 3.4, 3.8,
           5.5, 247.4 and 380.7 MiB. Indexed integer peak RSS had
           already been reached at insertion and varchar(127) peak RSS
           at deletion. External text and bytea both reached peak RSS
           during vacuum. Neither 3× target is met in any of the five
           workloads.
            The next 6,000-row run completed three paired samples per
            workload after the scheduler and vacuum accounting fixes.
            Median FREEZE CPU was 10.80×, 12.25×, 8.83×, 47.74× and
            40.52× C in the same case order. Lisp allocated 3.4, 3.8,
            5.4, 273.9 and 429.0 MiB. Peak RSS was 177.3/19.3,
            181.4/19.4, 179.0/19.7, 251.2/47.6 and 286.8/71.5 MiB.
            Both 3× targets remain open across all five workloads.
            An experiment reused caller-owned buffer scratch for spilled
            WAL reads. The focused WAL tests passed, including scratch
            identity and corruption handling. A three-sample sweep found
            effectively identical allocation for all five workloads. Text
            and bytea CPU increased from 194 to 202 ms and 266 to 280 ms
            in sequential runs, with roughly unchanged peak RSS. The
            experiment was reverted.
              Page-image WAL records of at least 64 KiB now write the
              checksummed header and the existing payload separately,
              avoiding a full record-sized copy. The WAL layout and
              publication boundary are unchanged. In a sequential
              three-sample comparison at 6,000 rows, median Lisp FREEZE
              allocation fell from 3.35, 3.78, 5.41, 273.8 and 429.0 MiB
              to 2.66, 3.00, 4.46, 225.3 and 356.2 MiB in the same case
              order. CPU changed by +8.1%, +2.4%, −12.1%, +1.2% and
              −5.2%. Peak RSS changed most for external text, from
              254.2 to 268.6 MiB, and stayed within 1.0 MiB otherwise.
              The final paired C ratios were 8.5–41.7× for CPU and
              4.0–9.4× for peak RSS. The allocation gain generalized
              across the narrow and external-value workloads. CPU and
              peak RSS remain above target in every case.
              A REPL microbenchmark compared split writes with copying
              into one reusable contiguous buffer. Over three runs of
              60 four-MiB records to /dev/null, split writes used
              7.0–7.3 ms of CPU versus 16.5–18.8 ms for the reusable
              buffer. This isolates copy and checksum work without
              measuring durable I/O. The split path remains in use.
              A page-local next-XID snapshot let the first epoch use
              the raw tuple XIDs directly. In sequential three-sample
              FREEZE runs at 60,000 narrow rows and 6,000 external rows,
              median Lisp CPU changed by −1.0%, −2.6%, +0.1%, +1.0%
              and +3.0% in the same case order. Allocation changed by
              at most 0.02 MiB. The first candidate process compiled
              at startup, which contaminated its peak RSS sample.
              No consistent CPU gain justified the change, so the
              experiment was reverted.
              A fresh worktree sweep with `--rows 6000 --samples 3
              --measure-setup --freeze` passed all five workloads on
              both engines. In the same case order, median Lisp/C
              FREEZE CPU was 9.37×, 10.03×, 7.92×, 48.64×, and 43.33×.
              Peak RSS ratios were 9.13×, 9.13×, 8.98×, 5.64×, and
              4.05×. Lisp allocated 2.70, 3.00, 4.43, 225.30, and
              356.15 MiB in the measured phase. Both 3× targets remain open.
              A follow-up removed the temporary list used to return accepted
              page-scan statistics. Three Lisp samples per case completed the
              same FREEZE sweep. Median allocation changed by less than
              0.7 MiB per workload, and CPU did not improve in any case.
              External peak RSS fell about 7 MiB while narrow workloads
              stayed within 0.1 MiB. The experiment was reverted.
              A separate ordinary VACUUM sweep used the same 6,000-row
              workloads and three paired samples after restoring the page
              scan. Median CPU ratios were 10.76×, 11.13×, 8.69×, 51.00×,
              and 30.82×. Median peak RSS ratios were 9.64×, 9.67×, 9.25×,
              5.71×, and 3.81×. Lisp allocated 2.70, 2.97, 4.43, 225.32,
              and 283.30 MiB during VACUUM. Peak RSS had already been
              reached during setup for the narrow workloads. The vacuum
              phase increased the median peak by 15.6 MiB for external
              text and 1.3 MiB for external bytea.
              Inlining the tuple XID normalization helpers removed both
              calls from the compiled page loop. In three Lisp samples per
              workload, ordinary VACUUM CPU changed by +4.8%, −2.0%,
              −4.6%, −8.0%, and +3.3% in the same case order. Allocation
              changed by less than 0.1 MiB in each case. The inlining was
              reverted because the CPU improvement did not generalize to
              indexed int4 or external bytea.
              A fresh 6,000-row paired repeat-FREEZE sweep passed the
              nondecreasing-horizon and surviving-data checks. Second-pass
              Lisp median CPU was 0.752, 0.826, 0.801, 2.112, and 3.309 ms
              in the same case order, or 5.30×, 7.08×, 8.10×, 12.06×,
              and 5.55× C. Lisp allocation was 0.185, 0.185, 0.210,
              0.633, and 1.070 MiB. C rereads the visibility byte in a
              pinned live buffer. Lisp can replace the visibility page
              on each write, so reusing a prior page image could miss
              a visibility-bit clear between heap blocks.
              A scalar VM byte-read experiment kept a fresh lock-protected
              lookup and skipped borrowing the page vector. Three samples
              per workload passed both freeze phases. Median repeat CPU
              changed by +13.1%, +10.2%, −3.3%, −10.9%, and −22.7% in
              the same case order. Repeat allocations fell 0.048 MiB for
              external text and 0.193 MiB for external bytea and changed by
              at most 0.002 MiB elsewhere. The experiment was reverted
              because the CPU improvement did not generalize to indexed
              int4 and int8.
              A bounded frozen-prefix experiment reused one visibility
              map image across consecutive all-frozen blocks. It stopped
              at the current batch boundary and used the original probes
              when per-page callbacks were present. In the 6,000-row
              sweep, repeat CPU changed by +8.5%, −4.5%, −2.6%, −31.6%,
              and −55.9%, with text and bytea repeat allocation down
              0.329 and 0.755 MiB. Initial FREEZE CPU rose 5.4–8.8%
              in the narrow cases and 33.7% for external text.
              The experiment was reverted.

              A follow-up only looked ahead after the original probe
              found an all-frozen page. Three samples per workload passed.
              Repeat CPU changed by +16.5%, −11.5%, −5.4%, −28.6%, and
              −54.0%. Initial CPU changed by +4.3%, −3.4%, +9.3%, −3.5%,
              and −1.9%. Repeat allocation fell by 0.329 and 0.756 MiB
              for external text and bytea. The first Lisp startup compiled
              the changed files, so its peak RSS sample includes compilation.
              The experiment was reverted because the CPU improvement did
              not generalize to indexed int4.

              After restoring the vacuum scan, the full owned-server
              scheduler, restart, promotion, and mandatory-freeze fixture
              passed. Its paired C relation-option and threshold-reload
              run also passed, including visibility catalogs and TOAST
              checks across immediate restart.

              A fresh ordinary VACUUM sweep with pinned SBCL, 6,000
              rows, three paired samples, and setup measurement recorded
              11.13×, 13.84×, 11.39×, 53.15× and 38.45× median Lisp/C
              CPU in the five-case order above. Median peak RSS in MiB
              was 147.3/19.3, 147.1/19.5, 148.2/19.8, 204.7/47.7 and
              201.3/71.1. Lisp VACUUM allocated 2.50, 2.71, 4.45,
              224.48 and 281.67 MiB. Only external bytea met 3× peak RSS.
              External-value allocation and whole-page maintenance WAL
              remain priorities given the earlier isolated profiles.
              A spill-read trial passed caller-owned scratch through the
              read-handle path. Three focused Rove checks passed, including
              reuse on spilled pages and existing checksum failure handling.
              The same ordinary workload sweep showed CPU changes of +2.2%,
              +18.2%, +2.5%, +1.8%, and +2.9%. Allocation fell by at most
              1.8% in the narrow cases and was essentially flat for external
              values. External peak RSS rose about 4%. The separate-build
              measurements did not establish a general gain, so the trial
              was reverted.
              The restored build passed the paired C relation-option and
              threshold-reload checks. That invocation selected the paired
              branch of the fixture.

               A fresh ordinary VACUUM sweep with WAL insert-position
               measurement passed all 30 runs at 6,000 rows. Median Lisp/C
               CPU in the five-case order above was 12.50×, 12.27×,
               12.19×, 43.48× and 32.49×. Lisp allocated 2.42, 2.63, 4.39,
               125.50 and 205.30 MiB. Peak RSS was 148.76/19.32,
               148.27/19.39, 148.61/19.60, 181.71/47.68 and 187.86/71.88
               MiB. WAL advance was 0.659/0.053, 0.753/0.053, 0.972/0.037,
               63.692/0.483 and 55.626/0.680 MiB. Only external bytea met
               the 3× peak RSS target. The WAL gap spans narrow heaps and
               both external-value cases, with the largest absolute gaps
               on the external-value cases.

               The compact page-image reader already restores one
               main-fork gap and checks its bounds, page LSN, location-bound
               checksum, and contributor metadata. A primary-writer trial
               needs the packed record length before assigning the record
               end LSN. Use one layout for chunk sizing, WAL insertion and
               the primary publication spool. Preserve VM images and the
               existing maintenance terminal. Measure eligible gap bytes
               separately from total WAL because this format still carries
               the retained tuple bytes.

               A direct-write trial passes validated full-page spans from
               the primary publication spool to storage without an 8 KiB
               copy. Compact images still reconstruct a scratch page.
               Six WAL Rove checks passed, and the qualified storage check
               verifies exact offset writes and rejects writes to the
               wrong block. All 30 paired VACUUM runs passed. Compared
               with the preceding separate build, median Lisp CPU changed
               by −15.5%, −12.5%, −8.1%, −1.6%, and +4.8% in case order.
               WAL advance was identical. Narrow-case allocations fell by
               at most 0.06 MiB and external allocations were flat.
               A warmed same-build A/B with three alternating pairs per
               case changed median CPU by −14.4%, −5.0%, +1.4%, −2.9%,
               and +1.1%. All three varchar pairs regressed, and two of
               three external-bytea pairs regressed. Maximum allocation
               savings were 0.082 MiB and WAL advance was identical.
               The trial and benchmark switch were reverted.

               An offline scan of the WAL range generated by one restored
               6,000-row VACUUM per case measured zero-gap savings before
               record repacking and segment padding. In case order, the
               eligible bytes were 281,612, 355,580, 500,172, 16,818,996,
               and 28,392,904, or about 41%, 45%, 49%, 25%, and 49% of
               the WAL interval. Repeated main-fork images numbered 27,
               27, 0, 3,039, and 3,046, respectively. Repeated identity
               alone does not establish a safe redo base. These counts
               bound the candidate set for the indexed second pass and
               show why that path needs the unindexed heap as a holdout.

               A REPL prototype replayed sorted, unique LP_DEAD slot
               numbers into a private copy of a location- and LSN-checked
               page, compacted it, and stamped the new LSN. All 20 cases
               across narrow, varchar-sized and external-chunk-sized
               tuples matched the full-page result byte for byte. The
               prototype preserved its input and rejected live or repeated
               slot numbers. The indexed second pass can also normalize
               surviving tuple headers after compaction. A slot-only
               record cannot represent such mixed changes and requires a
               full-image fallback until header edits are encoded.

               Reconstructing successive images from one real WAL run
               per workload matched all 27 repeated int4 images, all 27
               int8 images, all 3,039 external-text images, and 3,045 of
               3,046 external-bytea images, apart from the derived LSN
               and checksum fields. Encoding two bytes per reclaimed
               slot would save about 0.21, 0.21, 0, 23.73 and 23.76 MiB
               before record metadata and segment effects. The unindexed
               heap had no repeated images. This measures byte coverage
               and does not qualify the earlier image as a recovery base.

               The indexed reaping fixture now checkpoints after both
               index cleanups and a concurrent insert while the heap
               slot is still LP_DEAD. It resumes VACUUM and stops the
               server after the second-pass WAL flush, before its page
               writes. The fixture corrupts a sector in the stopped
               disposable server's heap file before restarting. WAL
               replay restored the reaped slot, VM status and surviving
               rows. Recovery starts after the published checkpoint, so
               neither of the earlier full images can serve as the sole
               redo base for a page
               that can be torn by the second-pass write.

               A trial built the compacted heap page directly in the
               reusable VACUUM workspace. All 30 paired runs passed.
               A warmed same-build A/B with three alternating pairs
               per case changed CPU by −0.7%, +9.4%, +2.8%, −3.4%,
               and −2.1%. WAL advance was identical and allocation
               shifted at most 0.025 MiB. All three int8 pairs regressed,
               and the trial and its benchmark switch were reverted.

               Keep the exact baseline comparison when the current
               page has the same positive LSN as the page VACUUM read.
               The primary emits one image per locator per record, but
               the recovery reader permits repeated locators in one
               record and assigns all those images the same end LSN.
               Each image can independently pass the location-bound
               checksum. The existing identity check already covers
               shared clean cache hits. A cold read into VACUUM's
               scratch buffer bypasses that cache. To avoid comparing
               the bytes in that case, the storage layer would need to
               prove that both reads observed the same immutable
               version across publication, checkpoint and fork reset.

               A CPU profile sampled ordinary VACUUM after the deletes
               and verified the surviving row counts. At 6,000 rows,
               external text and bytea yielded 47 and 62 samples. Writes,
               WAL CRC32C and reads accounted for 26 and 30 self samples,
               respectively. The bytea profile attributed 30 cumulative
               samples to the primary page-spool path. The indexed integer
               and ASCII heap runs at 12,000 rows yielded only one or two
               samples each, too few to rank their costs. Keep them as
               timed holdouts for changes to page I/O and checksumming.
               A control-REPL probe counted full-page comparisons during
               ordinary 6,000-row VACUUM. The indexed integer cases each
               compared 27 of 54 publication attempts, the ASCII heap
               compared none of 123, and external text and bytea compared
               3,039 of 6,078 and 3,045 of 9,090, respectively. All compared
               pages were equal, and libc memcmp agreed with the Lisp
               comparator on every comparison. The REPL microbenchmark
               timed 200,000 equal 8 KiB comparisons at 141 versus 18 ms
               of CPU. The observed comparison counts bound the expected
               saving to about 0.02 ms per integer case and 1.9 ms per
               external case. Keep the existing comparator until a
               timed end-to-end result warrants changing this path.
               A control-REPL probe counted ordinary VACUUM's maintenance
               page spool traffic at 6,000 rows. The int4, int8 and ASCII
               spools retained 689,520, 788,016 and 1,017,808 bytes without
               spilling. External text and bytea wrote 49,256,496 and
               49,281,168 framed spool bytes, respectively. Pre-terminal
               validation and post-flush publication each traversed the
               same spilled bytes again, for about 141 MiB of private
               spool traffic per external case before accounting for WAL
               and heap I/O. All five runs verified the surviving row counts.
               A WAL-backed publication experiment would need to preserve
               pre-terminal validation and bounded spool ownership.
               A read-only control-REPL trial captured WAL record addresses
               for spilled maintenance batches. It reread the local
               segments before terminal append, after finishing buffered
               output, and again after flush. Both passes decoded 12 text
               and 14 bytea records and matched every payload byte to the
               corresponding private spool event. The largest batch held
               six text receipts or five bytea receipts. The narrow cases
               did not spill and all five verified surviving row counts.
               The two validation reads would move to WAL. The projected
               I/O savings are the eliminated private writes, about 47 MiB
               per external case. The trial retained the existing spool
               and did not measure replacement CPU or allocation.
               A control-REPL substitution then carried only 20-byte
               start, end and CRC receipts for maintenance batches that
               would spill and fit eight records. Both passes read into
               one reusable record buffer and validated the original
               record and page checksums. The existing terminal, FIFO,
               page apply, and narrow-case spool paths stayed in use.
               All 30 ordinary VACUUM runs verified the surviving rows.
               In three alternating pairs in one live server, median
               CPU went from 221.4 to 200.0 ms for text and 250.3 to
               237.9 ms for bytea. Allocation rose about 0.1 MiB in
               each case. The three narrow workloads used no receipts.
               Starting WAL offsets differed, so segment padding and
               process RSS high-water marks confound the comparison.
               This trial changed no production code.
               A fresh-process repeat restored the same post-delete image
               for each pair. All 30 cases passed, with identical WAL
               advance in every pair. Median CPU changed by −0.1%, +13.6%,
               −6.8%, −19.5%, and −11.6% in case order. The external
               medians were 263.8 to 212.4 ms and 272.9 to 241.2 ms.
               Allocation changed by at most 0.08 MiB across the five
               workloads. External peak RSS changed from 182.8 to 182.9
               MiB for text and 181.8 to 188.2 MiB for bytea. The int8
               median rose by 0.94 ms without selecting the receipt path.
               The holdout needs a larger paired run before deciding
               whether the dispatch cost or run-to-run variance explains it.
               A six-block int8 repeat ran all orders of two identical
               controls and the enabled prototype from the same image.
               All 18 runs had the same WAL advance and selected no
               receipts. Median CPU was 6.89 and 7.62 ms for the controls
               and 6.95 ms for the enabled prototype. The prototype was
               faster than the mean control in five blocks. The earlier
               int8 regression did not reproduce outside control variance.
               Two fault-injection runs substituted read-buffer bytes and
               recomputed a valid record CRC, leaving the WAL file intact.
               The captured CRC rejected the substitution before any page
               write, both before terminal append and after durable flush.
               Both disposable stores restarted, retained all 3,000 rows,
               and completed another ordinary VACUUM.
               The production maintenance publisher now uses bounded
               receipts when it would spill and the batch fits eight
               records. The FIFO owner retains the receipt source and
               validates its incarnation, timeline and segment namespace
               on both reads. Five focused receipt and FIFO tests passed.
               A five-case paired smoke passed, and a receipt-selected
               external-text batch restarted successfully after immediate
               termination before terminal append and after durable flush.
               Both restarts verified row count, ID sum and payload lengths,
               then completed another VACUUM. The ordinary fallback is
               still covered by the smaller workloads.
               A focused FIFO test queued a transaction with an ordinary
               spilled spool, then published a 513-page maintenance batch
               that selected receipts. Both publishers touched the first
               page. The stored page kept the maintenance version, the
               second WAL page record reached storage, and the FIFO was
               empty after both publishers retired.
               The full scheduler, restart, promotion and mandatory
               freeze fixture passed with the integrated publisher.
               Receipt-reader tests distinguish short reads from encoded
               length mismatches and reject a valid-CRC substitute.
               The production A/B restored one common image per pair,
               disabled selection only in the control arm, and asserted
               that only external workloads selected receipts. All 30
               Lisp runs and 15 C runs passed, and the Lisp pairs had
               identical WAL advance. Median CPU changed by −1.7%,
               +1.3%, −2.8%, −5.9%, and −7.9% in case order. Allocation
               stayed within 0.06 MiB per workload. External peak RSS
               rose by 0.5 and 2.4 MiB. Receipt-enabled CPU was 41.3× C
               for external text and 30.0× for bytea. Peak RSS was 3.9×
               and 2.5× C. Both restored ASCII arms were unusually slow
               in absolute terms and selected no receipts. Three fresh
               live ASCII pairs passed with median CPU of 6.02 ms for
               Lisp and 0.59 ms for C. That run did not reproduce the
               restored-image slowdown.
               A fresh 20,000-row trial on the Common Lisp regex base
               skipped seeks between contiguous receipts in one WAL
               segment. Three focused Rove tests and all 45 benchmark
               samples passed, with identical WAL advance in each Lisp
               pair. Median CPU changed by +5.6%, −0.9%, +2.8%, +7.1%,
               and −6.3% in case order. Allocation stayed within
               0.02 MiB. Peak RSS fell 2.8 and 5.9 MiB in external text
               and bytea. The trial was reverted because the CPU
               improvement did not carry over to external text.

               Fresh 60,000-row FREEZE profiles on shuffled int4,
               unindexed ASCII and multi-index network tables verified
               surviving rows and full VM coverage. They yielded 13,
               8 and 26 CPU samples respectively, with time dispersed
               across page I/O, checksums and index cleanup.
               Skipping full-XID expansion for both tuple IDs before
               the first wrap was tested in the same server image. Across
               36 processes covering six workloads, median first-freeze
               CPU rose 11.4% on multi-index int4 and fell 0.2–3.8% in
               the other cases. Allocation changed by at most 0.15%.
               Each pair emitted the same WAL, and all 36 repeat freezes
               emitted zero WAL. The XID trial was reverted.

               Page stamping now writes the checksum field once. The
               checksum calculation already treats the prior value as
               zero without changing the source bytes. Five focused
               Rove tests covered both forks, an offset page, compact
               images, and checksum corruption detection. Eight
               alternating 120,000-stamp batches produced identical
               final checksums and reduced median stamp CPU by 4.6%.
               The full scheduler, restart, promotion and mandatory
               freeze fixture passed on the updated server image.
               A fresh six-workload comparison at 6,000 rows, with
               two samples per engine, measured 4.30–11.52× C CPU
               and 1.91–5.06× peak RSS on first freeze. The external
               text and bytea cases met the peak RSS target at 2.93×
               and 1.91×. Every Lisp repeat freeze emitted zero WAL.
               A trial routed the pre-scan recovered-death estimate
               through the vacuum scan's reusable page and borrow handle.
               Across 54 runs at 12,000 rows, first-freeze allocation
               fell 5.7–50.9%, but CPU rose 3.5–5.1% in all six cases
               and peak RSS rose 0.1–1.9%. Scratch reads bypass the
               clean-page cache, so the subsequent scan can reread
               and revalidate the page. The trial was reverted.
               Both Lisp variants had identical first-freeze WAL per
               sample and emitted zero WAL on repeat. The retained
               build used 4.93–10.50× C CPU for first freeze and
               2.15–5.96× cluster CPU including the next CHECKPOINT.
               Peak RSS was 1.26–4.71× C. Both external cases met
               the peak RSS target and only the unindexed ASCII
               case met the combined cluster CPU target.
               The recovered-death callback now consumes the visibility
               status that the vacuum loop already samples. It keeps
               the cached heap read and advances the recovered count and
               survey watermark together before any heap modification.
               The startup heap, disabled-table, and TOAST survey
               checks passed. In an alternating 54-run test at 12,000
               rows on the same six workloads, first-freeze CPU fell
               1.0–9.8% and Lisp allocation fell 0.4–3.6%. Both Lisp
               variants wrote identical first-freeze WAL per sample
               and zero repeat-freeze WAL. The external bytea peak
               RSS median was 9.3% higher, with the candidate's peak
               already reached before the measured phase. Other peak
               RSS medians rose 0.4–2.5%. The candidate measured
               4.87–10.37× C CPU for first freeze, 2.05–6.23× cluster
               CPU including CHECKPOINT, and 1.26–4.85× peak RSS.
               In sample two, first-freeze WAL was 106 versus 44 MiB
               for external text and 158 versus 88 MiB for external
               bytea. The unindexed ASCII case wrote about 2 MiB on
               both engines.
               The subsequent strict compilation and full native
               scheduler, restart, promotion and mandatory freeze
               fixture passed with the redo callback extracted.
               The all-frozen shortcut checks whole visibility bytes
               directly and masks the partial bytes at each end. It
               retains per-map-page borrowing, missing-page fallback,
               and the existing vacuum batch and callback boundaries.
               The focused Rove checks cover all alignments, each
               non-frozen bit pattern, and cross-page and missing-page
               cases. Across 54 runs at 12,000 rows, first-freeze CPU
               changed by −10.3% to +5.5%, with identical paired Lisp
               WAL. Single repeat timings were noisy. A same-server
               recheck alternated six pairs of 1,200 repeat freezes per
               arm on each frozen 60,000-row table. Median CPU fell
               2.9% for int4, 1.2% for int8, 12.7% for ASCII, and 6.2%
               for network values. Allocation moved within 0.16% and
               peak RSS within 0.03%. Every Lisp repeat wrote zero WAL.
               Strict compilation and the full native scheduler,
               restart, promotion and mandatory freeze fixture passed.
               The recovered-death callback now accepts half-open
               ranges. Vacuum can skip a proved all-frozen batch and
               advance a survey watermark inside that batch without
               scanning heap pages. It still samples unfrozen pages
               individually and keeps the existing after-page and
               after-batch behavior. Rove pauses after a skipped range
               and again after a nonzero estimate, then checks that
               both progress and the count survive without duplication.
               In 80 measurements on already frozen 60,000-row tables,
               each timed arm performed 40 vacuums with either a reset
               or a completed survey watermark. With a reset watermark,
               process CPU fell 86–98% and allocation fell 32–69%
               across int4, int8, ASCII and network tables. Peak RSS
               moved by at most 2.2% and every arm wrote zero WAL.
               Completed-survey CPU changed by at most 0.05 ms across
               all 40 vacuums in each batch.
               In 54 alternating first-FREEZE runs across six workloads
               at 6,000 rows, CPU changed by −8.5% to +4.8% with flat
               allocation and identical paired Lisp WAL. The candidate
               used 2.12–4.89× C cluster CPU including CHECKPOINT and
               1.83–4.98× C peak RSS. Lisp repeat freezes wrote zero WAL.
               Strict compilation, four focused Rove tests and the full
               native scheduler, restart, promotion and mandatory freeze
               fixture passed with the range callback.

               A fresh saved-image baseline used 60,000 rows for
               shuffled int4 and int8 indexes, ASCII and network, and
               6,000 for external text and bytea. Across 36 first
               FREEZE runs, Lisp/C median CPU was 6.30–14.34× for
               VACUUM and 3.60–7.59× for cluster CPU including the
               following CHECKPOINT. Peak RSS was 2.04–4.82× C.
               Lisp issued 1,350–13,993 cluster read calls per
               median first-FREEZE phase versus 8–154 for C.
               Lisp repeat FREEZE emitted zero WAL in all six cases.
               Four independent profiles per case collected 33–183
               samples. Read, write, sync, seek, generic syscall
               and CRC routines accounted for 31–56% of self samples
               across the cases.
               The recovered-death survey now borrows the same
               read-only source as pruning. It runs once on the
               first attempt, before the proposal can publish.
               Retries reread the page for pruning but do not count
               the survey again. Frozen ranges still advance without
               a heap read. The separate scheduler survey retains its
               own page reads when no vacuum scan is in progress.
               Across 72 alternating first-FREEZE runs restored
               from checkpointed images, pending startup surveys
               allocated 5.9–32.5% less. CPU moved −2.0% to +2.4%
               and peak RSS −5.2% to +1.5%. The earlier survey warmed
               the shared clean cache before the publication
               comparison. Without that warmup, process read calls
               rose by 266–6,045 per case. All pairs wrote identical
               WAL and issued the same number of write calls.
               With both heap and TOAST surveys marked complete,
               read calls and allocation matched the control and
               CPU moved −5.7% to +5.6%.
               Strict compilation and five focused Rove tests
               passed. The full scheduler, restart, promotion and
               mandatory freeze fixture, paired relation options and
               threshold reload, and spill-LZ4 standby restart and
               promotion also passed.
               A repeat of the adjacent-receipt seek trial used
               18 restored-image pairs across six 6,000-row cases.
               WAL advance and read and write counts matched across
               pairs. The external text and bytea CPU medians moved
               +1.1% and +0.1%. Allocation moved by at most 0.02%
               across all cases. A separate diagnostic pass observed
               zero receipt-reader calls on both external workloads
               under current defaults. The scheduler and dedicated
               spill-LZ4 promotion fixtures passed with the trial.
               The trial was reverted.
               Six first-FREEZE syscall traces isolated the phase
               after CHECKPOINT. Relation reads were 2,047, 2,139,
               2,453, 10,563, 12,263 and 18,525 for shuffled int4,
               shuffled int8, ASCII, network, external text and
               external bytea respectively. Relation seeks ranged
               from 3,559 to 27,847. No private page-spool file was
               opened. In separate diagnostic runs, publication
               comparison accounted for 532, 532, 1,225, 1,600,
               6,078 and 9,090 main-fork reads in case order.
               All twelve runs passed their freeze horizon, row
               and payload checks. Trace timings include tracer
               overhead. The comparison reads are the largest
               measured opportunity shared by the external cases
               and ASCII. PostgreSQL C protects the source from
               concurrent changes with a buffer cleanup lock
               through pruning. A Lisp shortcut needs equivalent
               protection or a proof that the page has stayed
               current since acquisition.
               In all six traces the heap scan and its comparison
               repeatedly read the same 8 KiB offset back to back.
               The external text and bytea TOAST heaps had 6,000
               and 9,000 such pairs. One design to evaluate is a
               physical mutation epoch captured with a validated
               scratch read under the storage lock. A comparison
               could reuse that source only after checking the
               epoch, storage identity and absence of a private
               or WAL-visible replacement under the existing lock
               order. Otherwise it would reread and compare bytes.
               A control-REPL A/B let the existing clean cache
               own vacuum's source page on a miss. Across 18
               restored pairs, read calls fell 32–39%, and WAL
               advance and write counts matched in every pair.
               Allocations rose 16–78% and peak RSS rose 0.7–11.1%.
               CPU changed +11.6%, −0.7%, +52.7%, −4.0%, −0.6%,
               and +3.6% in the same workload order. The source
               workspace stays in place. A separate live probe
               paused vacuum after acquisition, committed an
               UPDATE to its source block, and resumed vacuum.
               The first proposal was rejected and the second
               attempt succeeded. The committed payload survived
               an immediate restart without a new checkpoint.
               The live scheduler fixture now repeats this race
               from a validated scratch read. It checkpoints the
               writer's update while vacuum is paused and verifies
               that no WAL-visible page reference remains for the
               block. Vacuum must reject the first proposal and
               accept a retry against the changed physical page.
               The test restarts immediately after vacuum and
               verifies the committed payload again.
               Vacuum now records the storage generation and
               address in the read handle when a validated clean
               read fills its scratch page. The handle clears that
               proof when released. Publication checks it under
               the write and WAL locks, rechecks the storage
               identity and generation under the storage lock,
               and rejects it if a WAL or private page supersedes
               the read. The existing byte comparison handles an
               invalid proof. The storage generation advances
               before writes, resets and cache domain changes.
               Across 18 checkpointed, restored pairs, each
               candidate eliminated exactly the comparison read
               count from the diagnostic pass. CPU changed +1.9%,
               +1.2%, −6.6%, −4.6%, −5.8%, and −9.0% in workload
               order. Allocation fell 0.1–1.5% and peak RSS moved
               −0.4% to +2.3%. WAL advance and write counts matched
               in every pair. Strict compilation, four focused
               Rove tests and the full scheduler, restart,
               promotion and mandatory freeze fixture passed.
               A fresh paired run against C PostgreSQL covered
               the same six workloads with 108 phase measurements.
               Median first-FREEZE CPU was 5.74–13.74× C. Total
               cluster CPU including CHECKPOINT was 3.11–7.57× C,
               and peak RSS was 1.83–4.74× C. Lisp allocated
               30.28–69.96 MiB across the median first passes and
               emitted no WAL on any repeat FREEZE.
               Indexed heaps now start index cleanup at 12,288
               pending TIDs, checked after each complete heap page.
               The unindexed threshold and page-count cap remain
               8,192. PostgreSQL C similarly finishes a batch
               before repeating full index scans and uses allocated
               TidStore bytes to decide when to do so. The Lisp
               change retains the durable LP_DEAD, index, then slot
               reuse sequence and uses the existing bounded list.
               Same-image trials at 16,384 and 32,768 improved
               indexed CPU further in some cases but increased
               multi-index network peak RSS by 18.3% and 15.9%.
               The 12,288 trial improved CPU on both shuffled
               integer cases and the multi-index network case with
               a smaller network peak RSS increase. The Rove
               regression checks both TID thresholds and their
               trailing batches. The scheduler fixture deletes
               15,000 tuples across multiple batches and checks
               physical key cleanup in both indexes.
               Across 18 restored pairs with production cores,
               median CPU changed −13.7%, −13.1%, −3.2%, −6.4%,
               −5.1%, and +3.7% in workload order. Peak RSS moved
               −8.1% to +0.01%. The two integer cases, network,
               and external bytea allocated 13.2%, 13.9%, 0.7%,
               and 9.5% less and emitted 19.9%, 18.3%, 2.2%,
               and 3.6% less WAL. The ASCII and external text
               holdouts had unchanged WAL advance and read counts.
               Strict compilation, four focused Rove tests and
               the full scheduler, restart, promotion and mandatory
               freeze fixture passed.
               A shutdown regression then interrupted index vacuum
               midway through a scan after deleting 13,000 tuples.
               Three runs stopped cleanly, restarted with unreaped
               heap slots, and completed cleanup on a later vacuum.
               Across 108 paired phases against C, median CPU for
               first FREEZE was 5.85–13.10× C. Median cluster CPU
               including CHECKPOINT was 3.27–7.08× C. Peak RSS was
               1.83–4.75× C. Repeat FREEZE wrote no Lisp WAL.
               Heap pruning now builds one packed offset entry
               for each page and installs it into the batch only
               after the page proposal succeeds. Index cleanup
               and heap reaping share those entries. A block list
               preserves heap visit order and replaces the list
               of individual TIDs. This follows C's shared use of
               TidStore for index membership and heap offset
               iteration. The existing Lisp entry format keeps
               up to three offsets inline and promotes to a bitmap.
               Across 18 restored pairs, all read and write counts
               and WAL advance matched. Median allocation fell
               3.3%, 3.0%, 1.2%, and 0.3% on shuffled int4,
               shuffled int8, network keys, and external bytea.
               The two other cases were effectively unchanged.
               Median CPU changed −2.5%, +1.6%, −1.7%, −1.9%,
               −8.1%, and −0.3% in workload order. Peak RSS moved
               −1.4% to +0.6%. The focused Rove tests cover both
               offset representations and discarding a rejected
               attempt's offsets. The full scheduler, restart,
               promotion and mandatory freeze fixture passed.
               The final strict build also passed the dedicated
               spill-LZ4 standby restart and promotion check.
               A live multi-batch crash regression pauses after
               the first index cleanup of the second batch on a
               15,000-delete workload. After recovery the first
               batch's sampled heap slot is unused and absent in
               both indexes. The second sample stays LP_DEAD with
               one index entry still present. A subsequent vacuum
               clears that slot and entry, and reinsertion produces
               one entry per index pointing to the same tuple.
               The full scheduler fixture and three focused
               repetitions passed.
               A physical page census after CHECKPOINT found only
               two non-leaf pages in each shuffled integer index
               out of 246 and 269 pages. The three network indexes
               had 28 non-leaf pages out of 1,843. Even a complete
               non-leaf skip would save only 0.7–1.5% of page
               reads per scan in these cases. C's B-tree vacuum
               consumes a sequential ReadStream, so batching
               leaf reads is the larger I/O opportunity.
               B-tree vacuum now reads clean pages through a
               scan-owned window of up to eight disk pages.
               Buffer acquisition still prefers private and
               WAL-visible pages and checks each consumed page.
               The storage generation invalidates a window after
               a physical change. A refill clears its valid range
               before I/O, exposes only complete pages, and fails
               if the buffered seek fails. Window hits copy into
               the existing page scratch buffer.
               Across 18 restored pairs, read calls fell from
               1,660 to 1,015 for shuffled int4, 1,729 to 1,024
               for shuffled int8, and 8,053 to 3,217 for network
               keys. The external workloads saved 100 and 182
               reads. ASCII read counts, bytes read, WAL advance
               and write counts matched their controls. Median
               CPU changed −3.8%, −5.4%, +0.1%, −4.2%, −7.9%,
               and +0.03% in workload order. Peak RSS increased
               by at most 0.73%, and allocation by at most 0.57%.
               The full scheduler fixture and positional I/O
               multi-batch restart and compressed-WAL promotion
               passed. Focused Rove checks cover window hits,
               invalidation, interrupted refills, incomplete
               trailing pages, and the final failed-seek guard.
               The successful-read benchmarks preceded that guard.
               An eager extension to the heap scan cut read calls
               but increased bytes read by 16–37% in mostly
               frozen integer, ASCII, and network tables. C's
               heap read-stream callback selects blocks with the
               visibility map before admitting them to its stream.
               The Lisp heap path now allocates read-ahead space
               on the first adjacent clean read pair in one
               storage generation, and uses single-page reads in
               the separate heap-reaping pass. The B-tree window
               retains eager sequential refills.
               Across 18 dense restored pairs, read calls fell
               22–41% across the six cases. Read bytes grew at
               most 0.46%, and WAL advance and write counts
               matched every pair. Median within-pair CPU changed
               −1.8%, −1.0%, +3.3%, +1.0%, +0.5%, and −14.9%
               in workload order. Peak RSS changed −1.1% to
               +1.3%, and allocation changed −0.1% to +0.2%.
               In 18 mostly frozen pairs, four cases had unchanged
               read-call counts. The two integer cases saved five
               reads per median, while bytes grew at most 4.0%.
               Median within-pair CPU changed −0.01% to +3.9%.
               Focused Rove checks verified lazy allocation,
               invalidation, short reads, interrupted refills,
               frozen survey batches and proposal retries.
               Strict compilation and the full scheduler fixture
               passed. Positional I/O also passed the multi-batch
               crash restart and spill-LZ4 standby promotion checks.
                 A fresh serial baseline on the image qualified by
                 the 178-scenario client matrix used 72 phases at
                 6,000 rows. First FREEZE used 6.13×, 6.16×, 4.23×,
                 10.04×, 5.57× and 7.24× C CPU for shuffled int4,
                 shuffled int8, ASCII varchar(127), composite network,
                 external text and random external bytea respectively.
                 Including the follow-up CHECKPOINT, cluster CPU
                 ratios were 3.13×, 2.87×, 1.60×, 3.79×, 3.89× and
                 4.23×. Peak RSS was 102.3–137.0 MiB (1.84–5.28× C)
                 and rose by at most 1.52 MiB during the first FREEZE.
                 First-pass allocation ranged from 2.05 to 39.28 MiB.
                 All 12 Lisp repeat FREEZE phases emitted zero WAL.
                 Separate syscall traces of first FREEZE counted 13,185
                 relation seeks, 3,865 relation reads, 9,320 relation
                 writes and 1,512 transaction-status reads for random
                 external bytea. One relation file accounted for 9,000
                 of those writes. The network control had 458 relation
                 seeks, 116 reads, 342 writes and 13 transaction-status
                 reads. These traces isolate relation page I/O and CLOG
                 reads for follow-up measurements. They were excluded
                 from the CPU baseline.
                 The separate 36-phase positional I/O repeat used
                 the same image and workloads. First-pass median CPU
                 changed −6.5%, −0.1%, −6.1%, −6.0%, −3.4% and −5.7%
                 in the same order. Allocation moved at most 0.5%
                 and peak RSS moved −3.0% to +4.6%. First-pass WAL
                 and read and write counts matched, and all repeated
                 passes emitted zero WAL. This comparison used two
                 samples per case in successive runs. Positional
                 relation I/O remains opt-in.
                 The transaction-status reads in those traces revisited
                 189 byte offsets for random external bytea and four
                 for network keys. PostgreSQL's CLOG reads statuses
                 from an SLRU page and packs four transactions into
                 each byte. The Lisp scan caches terminal statuses by
                 full XID, while a miss seeks and reads one packed byte.
                 The repeated offsets identify room to reuse packed
                 reads. Any scan-local reuse must preserve pending
                 commit visibility and avoid caching unresolved statuses.
                 A scan-local packed-byte prototype checked stream identity
                 and the write generation under the CLOG lock. Pending
                 commits still took precedence and unresolved statuses
                 triggered fresh reads. Four focused Rove checks passed.
                 In 18 alternating same-image pairs, the first pass made
                 eight fewer reads in each integer, ASCII, and network
                 case, 280 fewer for external text, and 1,112 fewer for
                 random external bytea. Median within-pair CPU changed
                 +0.2%, −1.5%, −1.4%, +6.2%, −14.0%, and +3.7% in
                 workload order. Peak RSS changed −3.5% to +2.2% and
                 allocation changed −1.1% to +2.2%. WAL advance matched
                 every pair and repeat freezes wrote no WAL. The
                 prototype was reverted because the CPU improvement did
                 not carry over to the network and random bytea holdouts.
                 A fresh 18-pair comparison of fixed-size WAL write
                 batching cut write calls by 65, 79, 115, 315, 5,798,
                 and 5,898 in workload order. First-pass allocation
                 rose 4.0–19.2%, with median within-pair CPU moving
                 −6.4% to +2.0% and peak RSS −0.3% to +9.3%.
                 WAL advance matched in every pair and repeats
                 wrote no WAL. The batching switch remains opt-in.
                 A growing write buffer started at the next power of
                 two above the first run size and stopped at 16 pages.
                 Strict compilation, four focused Rove checks and 54
                 batched benchmark phases passed. Against the preceding
                 fixed-buffer run, I/O counts and WAL advance matched,
                 but median allocation was flat or up by at most 0.6%.
                 CPU changed +6.5%, +12.6%, +6.5%, +9.9%, +1.1%, and
                 −0.1% in workload order. These were successive runs.
                 The growing buffer was reverted.
                 The page-address trace separates batching from duplicate
                 persistence. The busiest external-bytea relation wrote
                 6,000 distinct blocks, with 3,000 written once and 3,000
                 written twice. Another relation wrote 45 blocks twice.
                 In the network control, one relation wrote 80 blocks
                 twice while the three other busy relations wrote their
                 blocks only once. C's second heap pass locks and updates
                 shared buffers. Reducing the duplicate physical writes
                 needs to preserve the LP_DEAD, index removal and heap
                 slot reuse order through recovery.
                 With both experimental relation-I/O and WAL-batching
                 switches enabled, consecutive raw page images now use
                 bounded positional vectored writes directly from the
                 validated WAL record. Encoded runs use the existing
                 copy buffer, and split fault points keep scalar writes.
                 Storage validates every destination before the call
                 and preserves page-level accounting. Focused Rove
                 cases check noncontiguous source spans, a corrupt
                 second page, EINTR, a partial write and stream position.
                 Across 18 alternating same-image pairs against slab
                 batching with positional I/O, allocation fell
                 15.8%, 14.5%, 3.2%, 7.3%, 5.0%, and 4.4% in workload
                 order. CPU changed −5.1%, +2.0%, +5.0%, −6.8%, −4.5%,
                 and −5.7%. Peak RSS fell 1.1–6.0%. The control function
                 was recompiled at startup, which can affect peak RSS.
                 Read and write counts and WAL advance matched every
                 pair. All repeat freezes wrote zero WAL.
                 Strict compilation, five focused Rove tests, the full
                 scheduler and mandatory freeze fixture, and spill-LZ4
                 standby restart and promotion passed on Linux x86-64.
                 The storage entry point now rejects a non-simple
                 source, oversized run or out-of-range span before
                 opening the file or changing the page generation,
                 including when checksums are disabled. The port
                 derives the run bound from the actual iovec capacity.
                 The ordered trace showed that all 3,000 second writes
                 on the busiest external-bytea relation were at
                 nonadjacent blocks. The corresponding 45-block main
                 heap run and the network case's 80-block heap run
                 were contiguous. Bounded sequential reaping can
                 combine reads on those heaps but cannot cover the
                 largest TOAST reaping workload without reading gaps.

                 At 24,000 rows, first-FREEZE CPU and allocation
                 profiles passed their surviving-row checks for
                 multi-index int4, ASCII varchar(127), segmented
                 text and external bytea. The external bytea CPU
                 profile collected 158 samples. Write, fsync and
                 WAL CRC32C accounted for 38.6% of self samples
                 together, and indexed heap reaping accounted
                 for 34.2% inclusively. The other CPU profiles
                 collected 1–29 samples. The allocation profiles
                 were larger. B-tree cleanup accounted for 51.4%
                 of allocation samples in the int4 case, mostly
                 through WAL buffer writes. WAL buffer writes
                 also accounted for 89.0%, 41.9% and 47.8% in the
                 ASCII, segmented text and external bytea cases.

                 A B-tree cleanup trial reused a private leaf page
                 and used the WAL staging pool for resident copies.
                 Across 18 alternating same-image pairs, multi-index
                 int4 and int8 allocated 20.4% and 21.7% fewer bytes
                 at a 64-page resident limit. CPU rose 1.5% and 3.2%.
                 With forced spill, int4 allocated 15.6% fewer bytes
                 and used 1.4% less CPU. At the default resident limit,
                 segmented text and external bytea allocation fell
                 4.5% and 3.2%. Segmented text CPU rose 13.9% and
                 external bytea peak RSS rose 5.2%. WAL advance
                 matched every pair and all 36 repeat freezes wrote
                 zero WAL. The trial was reverted after the wider
                 workload regressions.

                 B-tree cleanup now builds its replacement directly
                 in a retired WAL buffer when one is available and
                 transfers ownership to WAL. Resident references
                 can return the buffer to the existing pool after
                 retirement. A focused Rove test checks vector
                 identity and verifies that a live reader prevents
                 a retired page from entering the pool.
                 Across 38 same-image pairs, multi-index int4 and
                 int8 at a 64-page resident limit allocated 20.0%
                 and 17.1% fewer bytes and used 4.4% and 6.9% less
                 CPU. Forced-spill int4 used 6.8% less CPU and
                 allocated 2.2% fewer bytes. At the default resident
                 limit, external bytea allocated 3.3% fewer bytes,
                 used 2.8% less CPU and rose 1.3% in peak RSS.
                 Segmented text at 6,000 rows allocated 4.6% fewer
                 bytes and used 6.0% more CPU. At 12,000 rows it
                 allocated 7.2% fewer bytes and used 5.1% less CPU,
                 with peak RSS up 6.5%. The ASCII heap control
                 moved +4.0% CPU and +0.2% peak RSS. WAL advance
                 matched every pair and repeat freezes wrote zero WAL.
                 Strict compilation, five focused Rove tests and
                 the scheduler, restart, promotion and mandatory
                 freeze suite passed, including a separate spill
                 LZ4 standby restart and promotion run. In a C comparison
                 at 6,000 rows, first-FREEZE CPU ranged from 4.51×
                 to 11.45× C across five cases. Peak RSS was 1.84×
                 C for external bytea and 4.88–5.07× for the other
                 four cases. All repeat freezes wrote zero WAL.

                 Owned replacement pages now return to the same
                 bounded pool after their checksummed spill bytes
                 have been written. The spill reference retains
                 its slot, and private pages do not need a borrow
                 lookup before recycling. A forced-spill Rove test
                 reuses and overwrites the returned vector and
                 verifies the stored bytes. It also checks that a
                 caller-owned workspace is never returned.
                 Across 18 same-image pairs with the final code,
                 multi-index int4 and int8 at a 16-page resident
                 limit allocated 18.9% and 24.3% fewer bytes and
                 used 1.0% and 2.6% less CPU. At 64 pages, int8
                 allocated 5.5% fewer bytes and CPU rose 2.3%.
                 Int4 allocation rose 0.4% and CPU fell 0.8%.
                 Default-budget segmented text and external bytea
                 allocation was effectively flat, with CPU up
                 5.1% and down 2.9%, respectively. Peak RSS moved
                 at most 0.5%, WAL advance matched in every pair,
                 and all 36 repeat freezes wrote zero WAL.
                 Strict compilation, three focused Rove tests,
                 scheduler and mandatory freeze, and spill/LZ4
                 standby restart and promotion passed.

                 A B-tree cleanup trial packed survivor offsets and
                 lengths during leaf validation to avoid reading the
                 line pointers and checking dead TIDs again. Across
                 five alternating pairs per case on the same image,
                 first-FREEZE CPU fell 3.4% for multi-index int4,
                 24.1% for multi-index int8, and 6.4% for external
                 bytea. Segmented text CPU rose 17.4% and peak RSS
                 rose 4.4%. Both algorithms advanced WAL by the same
                 amount in every pair, and all 40 repeat freezes wrote
                 zero WAL. Focused Rove checks passed, including
                 reuse across differently sized leaves. The trial
                 was reverted because the segmented-text cost
                 outweighed the gains for the integer cases.
                 PGLZ validation and full decode now specialize the
                 shared token loop for simple octet vectors. Source
                 bounds, match offsets, output lengths and complete
                 input consumption are still checked, and other
                 vector representations use the same token rules.
                 Seven alternating REPL pairs per payload measured
                 66.4–75.4% less validation CPU and 54.1–56.3% less
                 full decode CPU on segmented-key, TOAST bytea and
                 TOAST text inputs. Focused Rove checks covered
                 malformed tokens, overlapping backreferences, and
                 bounded simple, adjustable and displaced vectors.
                 A fresh 256 MiB Lisp image ran 84 paired phase
                 measurements on a 4 GiB RAM disk at 1,600 rows.
                 Median first FREEZE CPU was 8.67–9.11× C on segmented
                 bytea and text, 7.63–11.06× on external bytea and text,
                 and 5.44–6.30× on indexed int8 and int4. The unindexed
                 ASCII varchar(127) holdout used 2.91× C CPU. Peak RSS
                 was 2.72–3.72× C and Lisp allocations ranged from
                 1.23 to 16.27 MiB across the seven cases. All 21 Lisp
                 repeat runs generated zero WAL. This comparison
                 measures the complete current image against C. The
                 isolated parser speedup does not establish an
                 end-to-end vacuum improvement.
                 A separate 140-measurement A/B at 3,200 rows
                 alternated the generic and specialized PGLZ FASLs
                 in fresh servers from the same saved image. Median
                 first FREEZE CPU fell 3.0% on segmented text and
                 8.2% on segmented bytea. External text fell 3.1%
                 and external bytea rose 5.9%. The int4, int8 and
                 short ASCII controls changed by at most 2.0% in CPU.
                 Peak RSS changed by at most 2.2% and WAL advance
                 matched in every pair. All 70 repeat freezes wrote
                 zero WAL. Retain the specialization for its measured
                 segmented-key gains and investigate the external
                 bytea change before claiming a general vacuum
                 improvement. The full scheduler, restart, promotion
                 and mandatory freeze fixture passed.
                 A fresh 176-measurement comparison repeated the
                 specialization A/B with nine pairs for external bytea
                 and five for each of seven other cases. External bytea
                 median first FREEZE CPU fell 3.2%, reversing the earlier
                 5.9% increase. Segmented text and bytea fell 12.8% and
                 10.3%, respectively. External text and random external
                 bytea rose 6.2% and 5.3%. WAL matched in every pair and
                 all 88 repeat freezes wrote zero WAL.
                 Function-entry counters on a separate 1,600-row
                 probe attributed exactly 1,600 PGLZ validations to
                 the first freeze of each segmented index. Neither
                 external-text nor external-bytea freeze called the
                 validator, full decoder, or slice decoder. The
                 external-bytea timing change therefore has no direct
                 PGLZ-path attribution in this fixture.
                 The token loop now consumes control bits by shifting
                 as in C. Full decompression also expands long matches
                 by copying a growing nonoverlapping prefix. The
                 focused Rove checks cover match lengths on either
                 side of the bulk-copy threshold and offsets through
                 4,095 on simple and adjustable vectors.
                 A 208-measurement run compared the prior and new
                 codec in the same Lisp image and included a C
                 reference for each of eight cases. Median first
                 FREEZE CPU fell 4.1% for segmented text and 22.3%
                 for segmented bytea. Allocation changed by less
                 than 0.1% for both. Peak RSS changed +4.5% for
                 segmented text and -2.2% for segmented bytea.
                 The other cases changed -3.9% to +6.0% in CPU,
                 with the increase on the unindexed ASCII control.
                 WAL advance matched in every Lisp pair and all
                 repeated freezes were WAL-free. The candidate's
                 first FREEZE used 3.66–13.57× C CPU and
                 2.11–3.64× peak RSS across the eight cases.
                 Three SQL read workloads each verified 2,000 full
                 decodes. Across seven alternating pairs per case,
                 CPU fell 25.2% for periodic text, 33.0% for periodic
                 bytea, and 13.5% for mixed text. Allocations were
                 flat and peak RSS changed by at most 0.5%.
                 Strict compilation and all 19 codec and TOAST
                 Rove tests passed. The scheduler, mandatory
                 freeze, paired reloptions and threshold reload,
                 and compressed-spill restart and promotion checks
                 passed on the updated code.

                  A trial used the slot reclaimed by VACUUM as proof
                  of reusable line-pointer space, avoiding a second slot
                  search after compaction. Across 30 alternating same-image
                  pairs, median within-pair first-FREEZE CPU changed by
                  +3.0% for shuffled int4, −2.6% for shuffled int8, +0.2%
                  for ASCII varchar(127), +1.4% for network keys, −6.6%
                  for external text, and −3.7% for random external bytea.
                  Median allocation and peak RSS changed by at most 0.12%.
                  WAL advance matched every pair and all 60 repeat freezes
                  emitted zero WAL. Three focused Rove checks passed.
                  The trial was reverted after CPU gains failed to carry
                  over to both integer widths and the network holdout.

                  VACUUM now decodes both tuple XIDs directly when the
                  allocation reference fits in 32 bits. After wrap it
                  passes one captured reference to both expansions.
                  Compiled REPL loops measured a 35.5% median CPU
                  reduction with the width test. An earlier range-check
                  variant lowered CPU on both integer cases but raised
                  it 3.1% on ASCII and 2.5% on network keys.
                  The final width test was compared in 30 alternating
                  saved-image pairs. Median paired first-FREEZE CPU
                  changed −1.6%, −2.1%, −1.7%, +1.3%, +0.6%, and
                  +0.04% for shuffled int4, shuffled int8, ASCII varchar(127),
                  network keys, external text, and random external bytea.
                  Median allocation moved at most 0.3% and peak RSS fell
                  by 0.5–2.3%. WAL advance matched every pair and all 60
                  repeated freezes wrote zero WAL. Four focused Rove
                  tests passed, including special XIDs and a tuple whose
                  XIDs span an epoch boundary. Strict compilation and
                  the scheduler, restart, promotion and mandatory freeze
                  suite passed.

                  A trial specialized the terminal CLOG cache's vector
                  shape and skipped bucket writeback when promoting a
                  hit. Across 30 alternating same-image pairs, median
                  paired first-FREEZE CPU ranged from −0.4% to +1.3%.
                  WAL matched in every pair and all 60 repeat freezes
                  wrote zero WAL. Four focused Rove checks passed.
                  The trial was reverted after showing no consistent gain.
                  Separate counters measured 99.8% hot-pair hits on
                  shuffled int4, shuffled int8, ASCII varchar(127), and
                  network keys. External text and random external bytea
                  used the hot pairs for 98.3% and 96.1% of accesses.
                  Bucket hits represented 0.06–1.29% of accesses across
                  the six cases. The counter runs were excluded from
                  the timing comparison.

                  A read-only simulation tested whether a bounded cache of
                  durable page images could avoid repeated relation-file
                  writes. It replayed the six first-FREEZE I/O traces plus
                  the separate 6,000-row network and random bytea traces.
                  Every rewritten page was read between writes, so a
                  publisher that delays the home-file write must serve the
                  earlier stamped image to readers.
                  At 256 pages (2 MiB of page bytes), write-order LRU
                  suppressed no writes on either integer case or the
                  network case, and 39–45 on the external cases. An
                  optimistic model with advance knowledge of each next
                  write suppressed 815 of 1,508 int4 writes, 815 of 1,600
                  int8 writes, and 808 of 3,423 network writes. Its savings
                  were 295 of 6,189 for external text, 557 of 9,296 for
                  external bytea, and 301 of 9,295 for random external bytea.
                  The ASCII heap made no repeat writes. Retaining enough
                  full images to cover every rewrite in the larger external
                  traces required 2,049–3,000 pages (16–23.4 MiB) before
                  metadata. These are write-count bounds from fixed
                  traces, with no CPU or peak RSS measurement.
                  The results rule out the small unfiltered resident LRU
                  as a general optimization. A WAL-span approach would
                  need to provide exact stamped reads, keep the relevant
                  WAL in scope, and preserve the existing index-cleanup
                  and slot-reuse durability order. Simulator and counts:
                  `/var/tmp/pg-lisp-p14-write-model.jvcx2C/`.
                  A disposable server probe read the first full-image WAL
                  span for each page key published twice during FREEZE.
                  Every direct 8 KiB read matched the original append
                  fingerprint, record-end page LSN, and location checksum.
                  The two 20,000-row integer cases each verified 89 pages,
                  the ASCII heap verified one, the 10,000-row network case
                  verified 134, and the 2,000-row random external bytea
                  case verified 1,016. On the bytea case, independent
                  page lookups read 8.3 MB of page spans versus a modeled
                  3.07 GB if each lookup reread its whole WAL record.
                  The probe runs after publication on uncompressed
                  full-image records. Live read selection, WAL retention,
                  and checkpoint coordination still need verification.
                  Probe and archived logs are under
                  `/var/tmp/pg-lisp-p14-span.kJrAkq/`.
                  Classifying repeated WAL page keys by relation and fork
                  put all 89 int4, 89 int8, and 134 network keys in the
                  user heap's main fork. The ASCII heap's single repeat
                  was in its visibility fork. With 2,000 rows, external
                  text repeated 13 user-heap pages and 1,000 TOAST heap
                  pages, and random external bytea repeated 15 user-heap
                  pages and 1,000 TOAST heap pages. Each also repeated one
                  TOAST visibility page. Neither external workload
                  repeated an index page. A main-fork experiment therefore
                  needs to cover both the user heap and its TOAST heap to
                  exercise the dominant repeat-write path on holdouts.
                  Probe and logs are under
                  `/var/tmp/pg-lisp-p14-span-kind.f0DzNI/`.
                  The publication FIFO drains through each index
                  maintenance terminal, so retaining the initial heap
                  publication in that queue would write it during index
                  cleanup. A bounded WAL-backed page map would have to
                  outlive that queue entry, sit below newer dirty pages
                  and above clean storage, and retire a page only after
                  a newer home write or explicit materialization. A
                  checkpoint would have to materialize outstanding pages
                  before advancing its redo boundary or recycling WAL.
                  The existing pressure-crash fixture checks LP_DEAD
                  at the index barrier through the buffer manager. It
                  opens the raw heap after stopping the server. An
                  experiment would need a separate raw home-file probe
                  at the barrier to establish that writes were deferred,
                  and a recovery check for the durable page versions.
                  The pending FIFO owns the original dirty buffers.
                  Deferring the drain alone would not give readers the
                  stamped image with its terminal LSN and checksum.
                  Before considering a stamped overlay, measure the
                  first eligible pages in each indexed reap batch and
                  count the physical reads and whole writes they could
                  replace within a fixed resident budget.
                  A read-only trace captured twelve current first-FREEZE
                  cases at 6,000 rows, with survivor checks. Keeping the
                  first 256 eligible pages per indexed reap batch would
                  cover 14–27 reads and preceding whole writes for the
                  integer cases, 40–80 for network keys, and 276–301 for
                  the external cases, at up to 2 MiB of page bytes before
                  metadata. That covers at most 6.0% of observed main-fork
                  writes on any external case. The unindexed ASCII control
                  had no candidates. These counts assume the retained
                  pages survive until reap and exclude net runtime costs.
                  The trace changed no storage behavior. Logs are under
                  `/var/tmp/pg-lisp-p14-selective-reap-trace-checked.tsjHM9/`.
                  An isolated CPU probe used the existing positional
                  transfer helper, one scratch page, and one descriptor
                  per WAL segment. It replayed 24 warm passes over the
                  pages identified by their second publication and
                  checked the page LSN, location checksum, and append
                  fingerprint. It compared those reads plus append-time
                  CRC computation with checked home reads and measured
                  first-write calls. With every touching write call
                  counted as fully removable, estimated CPU savings
                  were 1.0–2.7% on tmpfs with default I/O, 1.2–3.5%
                  on disk with default I/O, and 0.2–2.4% on tmpfs with
                  batched positional writes. The largest batched
                  estimate included writes to unrelated pages in the
                  same vectors. The ASCII heap had no repeated
                  main-fork pages. These estimates omit shared map
                  and retention costs and do not reduce preterminal
                  resident dirty pages or WAL buffers. The WAL-backed
                  map was shelved. Probe, logs, and per-case estimates
                  are under `/var/tmp/pg-lisp-p14-span-cost.fH7Thi/`.
                  Starting the existing full recycle pool before the
                  first vacuum edit reduced allocation by 31.9–34.7%
                  on int4, int8, ASCII and network in 18 alternating
                  same-image pairs. External text allocation fell
                  1.1%, and random external bytea allocation fell
                  8.3% while its CPU and peak RSS rose 12.6% and 2.1%.
                  WAL advance matched every pair and repeat FREEZE
                  wrote zero WAL. The full early pool remains a
                  diagnostic experiment. Probe and logs are under
                  `/var/tmp/pg-lisp-p14-early-recycle.3EtHKn/`.
                  A follow-up used two private recycle slots until the
                  existing pressure threshold. Across 30 alternating
                  same-image pairs, median allocation fell 12.7% on
                  int4, 10.4% on int8, 29.2% on ASCII, 9.2% on network,
                  0.8% on external text and 6.1% on random external
                  bytea. Median CPU fell 0.6–4.2% in five cases and rose
                  3.4% on int8. Peak RSS moved between -2.3% and +0.7%.
                  WAL advance was identical within every pair and
                  repeat FREEZE wrote zero WAL. The two-slot policy
                  now starts with the scan and yields to the existing
                  global owner claim at the pressure threshold. It keeps
                  its private slots when another vacuum owns the larger
                  pool. The four focused Rove checks and the system
                  scheduler, restart, promotion and mandatory FREEZE
                  suite passed. A REPL check on the final handoff verified
                  both a competing owner and a successful upgrade.
                  An int8 follow-up toggled the private pool on the
                  saved production image for six pairs each at 20,000
                  and 60,000 rows. Median CPU fell 1.3% and 2.0%,
                  allocation fell 10.7% and 8.1%, and peak RSS rose
                  0.1% and 0.2%. WAL advance matched within each pair
                  with zero repeat-FREEZE WAL.
                    The current saved image completed 180 phase
                    measurements at 20,000 rows with three samples per
                    engine on tmpfs. For multi-index int4, int8, ASCII127,
                    network, external text and random external bytea,
                    median first-FREEZE process CPU was 8.55×, 9.34×,
                    5.21×, 7.08×, 8.21× and 3.53× C. Including the
                    follow-up checkpoint, cluster CPU was 3.82×, 5.47×,
                    1.27×, 3.78×, 5.35× and 2.40×. Peak RSS ratios were
                    4.47×, 4.51×, 4.12×, 4.32×, 1.38× and 0.89×.
                    Only the network case added more than 0.1 MiB to
                    the median peak during FREEZE (112.17 to 121.11 MiB).
                    The four narrow and network cases reported zero
                    median GC CPU during FREEZE. External text and bytea
                    reported 1.6% and 1.0%. All surviving-row, payload,
                    freeze-state checks passed. All Lisp repeat freezes
                    wrote zero WAL.
                    Phase records are under
                    `/var/tmp/pg-lisp-p14-current-baseline.kGC7fn/`.
                    An 18-pair timing probe on the same six 20,000-row
                    fixtures separated actual survivor reclassification
                    from the full indexed heap-reaping pass. Reaping used
                    11.3–13.6% of first-FREEZE CPU on indexed integer and
                    network cases and 34.5–42.5% on external data. The
                    classification and normalization call accounted for
                    0.9–3.0% of first-FREEZE CPU. The ASCII heap did no
                    indexed reaping. Timing changed observed process CPU
                    by −4.9% to +3.8% in five cases and +13.9% on network,
                    so these are approximate shares. WAL advance matched
                    all pairs, results and freeze state were verified, and
                    every repeated FREEZE wrote zero WAL. Retain the
                    existing classification while isolating compaction,
                    page transfer, and publication costs. Probe and phase
                    records are under `/var/tmp/pg-lisp-p14-reap-cost.KCQmUX/`.
                    A second 18-pair probe separated reaping calls by
                    scope. Publication, including its pressure-triggered
                    WAL work, accounted for 29.2% and 24.0% of first-FREEZE
                    process CPU on external text and random bytea. Page
                    acquisition outside publication accounted for 8.6%
                    and 6.7%, and direct compaction for 2.2% and 1.4%.
                    On multi-index int4, int8 and network, publication
                    accounted for 2.1–3.1%, acquisition for 1.7–2.7%,
                    and compaction for 2.3–3.7%. Instrumentation raised
                    measured CPU by 1.0–6.9%, so these are approximate
                    shares. WAL advance matched all pairs, results and
                    freeze state were verified, and repeat FREEZE wrote
                    zero WAL. Logs are under
                    `/var/tmp/pg-lisp-p14-reap-breakdown.kPrQ30/`.
                    A direct-compaction prototype used the compacted
                    destination as the publication proposal and skipped
                    the final full-page copy back. Sixteen REPL cases
                    matched the existing compactor byte for byte and
                    preserved the input page. In 18 same-image pairs at
                    20,000 rows, CPU changed +0.8%, +3.9%, +11.2%, −3.2%,
                    −0.6% and −0.6% for int4, int8, ASCII127, network,
                    external text and random bytea, respectively. All
                    WAL advances matched and repeats wrote zero WAL.
                    Allocation changed by at most 1.0%. The trial
                    stayed out of production because the gains did
                    not generalize. The comparison shares the probe's
                    evidence directory.
                    An 18-pair probe then split reaping publication on
                    the same fixtures. External text and random bytea
                    each triggered 26 maintenance commits inside the
                    page publication call. Those commits used 19.5%
                    and 16.1% of first-FREEZE process CPU, respectively.
                    Visibility-map setting used 5.7% and 4.6%; that
                    timing overlaps the write timing. The four narrow
                    and network controls triggered no pressure commits
                    during reaping, and no workload used compact redo
                    during the measured publication calls. Probe
                    overhead ranged from +0.6% to +15.2%, with the
                    largest change on network. Results and freeze state
                    passed, WAL advance matched all pairs, and repeats
                    wrote zero WAL. Logs are under
                    `/var/tmp/pg-lisp-p14-publication-cost.wOFf7Z/`.
                    A visibility-map trial copied directly into an owned
                    retired WAL page when the recycle pool supplied one.
                    A REPL check verified the transferred vector identity,
                    an unchanged borrowed predecessor and independence
                    from the private workspace. Across 18 same-image
                    pairs, median CPU changed +0.5%, −1.4%, −4.3%,
                    +16.6%, −0.2% and −2.6% for int4, int8, ASCII127,
                    network, external text and random bytea. Allocation
                    changes stayed within 0.2%. WAL advance matched every
                    pair and repeats wrote zero WAL. The network result
                    and flat allocation ruled out adopting the trial.
                    Logs are under `/var/tmp/pg-lisp-p14-vm-reuse.sH5Vb3/`.
                    A separate REPL check composed the record CRC32C
                    contribution of the fixed 8,182-byte page tail from
                    the page checksum and the difference in prefix states.
                    Across 128 stamped heap and VM pages with varying
                    locations, offsets, LSNs and record seeds, stamped
                    bytes and record CRC matched the current independent
                    calculations. This establishes arithmetic equivalence
                    for the tested cases. An 18-pair timing probe then
                    measured split-record header encoding, including
                    the payload CRC, at 0.88% and 0.78% of first-FREEZE
                    process CPU on external text and random bytea,
                    respectively, during reaping pressure commits.
                    Appending pages, including encoding, used 9.50% and
                    7.84%. Draining published pages used 7.54% and
                    5.91%. The narrow controls had no pressure commits
                    in that scope. Instrumentation changed measured
                    CPU by −1.6% to +5.1%, so the shares are approximate.
                    All results, freeze state and repeat-WAL checks
                    passed, and WAL advance matched every pair. The
                    small upper bound does not justify a separate CRC
                    path in pressure publication. Logs are under
                    `/var/tmp/pg-lisp-p14-crc-cost.Hr5Fzt/`.
                     A same-image trial wrote singleton full-page images
                     directly from their staged WAL record, without restoring
                     them into a scratch page first. It kept the address,
                     extent, checksum, cache invalidation and write checks.
                     In 18 alternating first-FREEZE pairs at 20,000 rows,
                     median paired CPU changed +14.8%, +1.0%, +2.7%, −12.9%,
                     −5.0% and +1.5% for int4, int8, ASCII127, network,
                     external text and random bytea. Allocation changed by
                     at most 0.5%, and peak RSS moved −0.4% to +2.4%.
                     Survivor and freeze checks passed, first-pass WAL
                     matched across pairs, and repeats wrote zero WAL.
                     The trial stayed out of production because the gains
                     did not extend across the holdouts. Logs are under
                     `/var/tmp/pg-lisp-p14-direct-single-span.E6ccN6/`.
                     The saved image with B-tree leaf retirement completed
                     120 measurements on int4, int8, ASCII127, network,
                     external text, and random external bytea at 20,000
                     rows. All Lisp repeat freezes wrote zero WAL.
                     First-FREEZE process CPU was 3.55–9.79× C.
                     Including checkpoint, cluster CPU was 1.22× for
                     ASCII127, 2.45× for external bytea, and 3.94–6.35×
                     for the other four. Peak RSS was 0.91–1.33× C on
                     the external cases and 4.04–4.32× on the narrower
                     cases. First FREEZE added at most 0.16 MiB to the
                     median Lisp peak across the six cases. Population
                     of external text and random bytea allocated 2.75
                     and 4.96 GiB cumulatively, respectively. Logs are
                     under `/var/tmp/pg-lisp-p14-post-index-recycle.o3QHpF/`.
                     Automatic TOAST writes now reuse the absence check
                     performed by the ID allocator under the same writer
                     locks. Explicit IDs still check for duplicates.
                     In 18 same-image pairs at 6,000 rows, external text
                     and random bytea population used 13.4% and 5.4%
                     less median paired CPU and allocated 27.7% and
                     16.6% less. The four narrow and network setup
                     controls were within 1.7% CPU and 0.1% allocation.
                     All cases verified survivors and frozen pages.
                     Total CPU across population, deletion and both
                     FREEZE phases fell 9.0% and 5.1% on the external
                     cases, with equal first-pass WAL volume and zero
                     repeat WAL. Timed first-FREEZE CPU rose 10.2% and
                     7.6%. Logs are under
                     `/var/tmp/pg-lisp-p14-toast-allocation.Rx2dM8/`.
                     TOAST ID occupancy now uses an inclusive prefix
                     cursor and stops at its first TID. It avoids decoding
                     a full leaf into an entry list and still considers
                     aborted or noninitial chunks. Across 18 additional
                     same-image pairs at 6,000 rows, external text and
                     random bytea population used 3.1% and 1.5% less
                     CPU, allocated 24.1% and 11.2% less, and had 1.8%
                     and 0.9% lower peak RSS. The four setup controls
                     varied from −0.1% to +2.4% CPU and stayed within
                     0.1% allocation. First-pass WAL volume matched
                     every pair and repeat freezes wrote zero WAL.
                     Paired DML and recovery passed. Logs are under
                     `/var/tmp/pg-lisp-p14-toast-prefix-probe.TFVhjw/`.
                     A same-image trial let owned WAL reads fill a
                     retired buffer directly from a checksummed spill
                     slot. Borrowed reads stayed on their usual path.
                     In 18 alternating pairs at 6,000 rows, population
                     allocation changed by less than 0.1% across all
                     six workloads. Population CPU moved −0.5% to +1.6%.
                     External-text FREEZE CPU was flat and random bytea
                     fell 1.9%, with mixed results on the narrower
                     holdouts. First-pass WAL matched every pair and
                     repeats wrote zero WAL. The trial stayed out of
                     production. Logs are under
                     `/var/tmp/pg-lisp-p14-spill-read-reuse.eNFbDL/`.
                    A current-tree run verified 120 phase measurements
                    at 20,000 rows across two samples per engine and
                    six workloads. First FREEZE used 3.58–8.47× C process
                    CPU. With the subsequent CHECKPOINT, cluster CPU
                    used 1.19× C for ASCII127, 2.47× for random external
                    bytea, and 3.97–5.56× for the other four cases.
                    Cumulative peak RSS was 0.92–1.34× C for external
                    values and 4.12–4.30× for the narrow and network cases.
                    Compared with the earlier saved image, population
                    allocation fell from 2,815 to 1,537 MiB for external
                    text and from 5,079 to 3,655 MiB for random bytea.
                    All 12 Lisp repeat freezes wrote zero WAL. Logs are
                    under `/var/tmp/pg-lisp-p13-current-freeze.iQcHv8/`.
                    A same-image heap-scan trial reused one committed
                    transaction status for pruning, counting and freezing
                    tuples with no deleting XID. In 18 alternating pairs
                    at 6,000 rows, first-FREEZE CPU ranged from −2.1% to
                    +3.1%, with int4 up 2.8% and int8 down 2.1%.
                    Allocation changed by less than 1% in every case.
                    First-pass WAL matched in every pair and all 36 repeat
                    freezes wrote zero WAL. The candidate stayed out of
                    production. Logs are under
                    `/var/tmp/pg-lisp-p14-terminal-xid-trial.rljWb6/`.
