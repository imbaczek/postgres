# Indexed writes, WAL and prepared execution

[Benchmarking guide](BENCHMARKING.md) · [Performance TODO](TODO-performance.md)

## P32 indexed INSERT publication

### What used the bytes

[The recorder](OBSERVABILITY.md#following-an-expensive-write) put the
extra WAL inside commit. Counting records between the first and last
insert positions on a fresh integer primary key explains the entire
4,258,816 bytes. Each of 256 ordinary commits wrote the following.

| Record | Bytes per transaction | Bytes for 256 |
| --- | ---: | ---: |
| Two batch starts | 64 | 16,384 |
| [Running XIDs](backend/access/transam/running-xacts.lisp#L223) | 64 | 16,384 |
| Heap and B-tree leaf in one full page record | 16,468 | 4,215,808 |
| Commit with timestamp | 40 | 10,240 |

One batch start frames the running-XID snapshot. The other starts the
[transaction](backend/storage/wal-transaction-publication.lisp).
The page record contained a 32-byte header, a four-byte count and two
8,192-byte images with 24 bytes each for identity and contributors.
That one record type accounted for 99% of WAL. No checkpoint, reservation
or segment padding occurred inside this sample. Grouping the statements
published two heap blocks and one leaf just once, costing 24,684 bytes
plus 168 bytes of framing and commit. Earlier transactions could not
share the final dirty pages without changing their durability boundaries.

C PostgreSQL logs the [heap insertion](../backend/access/heap/heapam.c#L2118)
and [index insertion](../backend/access/nbtree/nbtinsert.c#L1384) separately.
With full page writes enabled, its [ordinary image decision](../backend/access/transam/xloginsert.c#L682)
compares the page LSN to the redo pointer. The native engine must also
be able to reconstruct the result after losing a home page. It already
[proves completed full images](backend/storage/wal-recovery.lisp#L409)
for sparse DELETE and VACUUM.

### What changed

* [The writer](backend/storage/wal-insert-publication.lisp) can publish
  a single ordinary batch of up to 16 resident main-fork pages with the
  same row writer. The first full image omits a free interval only after
  checking every byte is zero. A 512-slot table keeps bounds, fingerprints
  and WAL addresses. A collision, eviction, new checkpoint, change of
  timeline, namespace or storage lifetime can only cost a reuse opportunity.
* Reuse requires the exact preceding page stamp, a durable terminal for
  that version and a retained full image from a durable batch. Record
  type 24 carries the writer's full XID, each full image's batch and
  record addresses, source and result CRCs, the new header, changed line
  pointers and tuple bytes. A leaf with shuffled keys can replace its
  entire pointer array. The unchanged tuple suffix is always verified.
  Each edit is cumulative from the full image. Redo never follows a chain
  of edits or relies on a surviving home page.
* Each page can grow by at most 2,048 bytes from its base in one such
  edit. To avoid repeatedly logging the same growth, the writer estimates
  the bytes repeated so far as half the current growth times the number
  of previous edits. If the total across all pages exceeds their original
  occupied bytes, it writes a fresh full record. This estimate affects
  size only. Splits, spills, mixed writes, catalog changes and resets
  retain the existing publication paths.
* A borrowed wire buffer lives under the WAL lock. The writer compares
  the sealed record CRC to the planned bytes, including contributors,
  and validates packed full images with the recovery decoder. The
  separate local spool still preflights and applies full stamped pages.
  It retains the same queue charges, visibility and flush ordering.
  INSERT hints advance only after publication.
* [Redo](backend/storage/wal-heap-claims.lisp) checks both page
  fingerprints and the committing writer. Rewind gets every changed
  block. Logical readers starting beyond the full record can validate
  framing and the writer without fetching page data. Physical redo
  requires the authorized full record. A reader must understand type 24
  before it consumes a stream containing compact INSERTs.

### Matched results

The integer run now uses 16 complete records (102,304 bytes) and 240
edits (145,248 bytes), plus the same 43,008 bytes for running XIDs,
batch starts and commits. The grouped record shrank to 16,320 bytes
plus its original 168. A separate [crash test](t/index_only_recovery.py)
checkpoints **after** the seed and therefore starts with a fresh full
record. It saw 17 full records and 239 edits. Fifteen of those full
records refreshed both bases before the hard limit, and later edits
replayed from each of them.

WAL position changes in bytes, median of seven [recorder](t/observability-performance.py)
trials in ascending order. The C columns use the same SQL.

| Key | Autocommit, before → after | C | Grouped, before → after | C |
| --- | ---: | ---: | ---: | ---: |
| int4 | 4,258,816 → 290,560 | 43,152 | 24,852 → 16,488 | 32,904 |
| int8 | 4,258,816 → 325,152 | 43,128 | 24,852 → 18,792 | 32,904 |
| UUID | 4,283,464 → 384,580 | 47,248 | 49,500 → 49,500 | 37,024 |
| ASCII varchar(127) | 4,352,148 → 779,476 | 123,328 | 115,228 → 115,228 | 113,104 |

For int4 the autocommit premium over one grouped transaction fell from
171.4× to 17.6×. Autocommit still emits 6.73× the WAL of C. The native
framing alone (43,008 bytes) almost equals C's entire sample. Further
savings would require smaller repeated edits or fewer full images, and
eventually a review of the fixed cost of publishing each transaction.

The unprobed runs used seven pairs of fresh processes, alternating
before/after launch order and the order of the two key distributions.
Each process ran four samples, reversing transaction order on alternate
samples. Values below are medians of those process medians. Each cell
covers **all 256 statements**, including BEGIN and COMMIT when grouped.
CPU covers the Lisp server process or the C client backend. Wall time
also includes loopback client round trips. Neither includes setup, LSN
queries or final row counting.

| int4 ascending, ms | CPU before | CPU after | C CPU | Wall before | Wall after | C wall |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Autocommit | 51.29 | 49.73 | 12.03 | 108.29 | 103.53 | 55.32 |
| Grouped | 26.15 | 26.64 | 10.57 | 76.35 | 74.31 | 53.84 |

The large gain is in bytes. Across the four types and both orders the
median paired CPU ratio was 0.968 for autocommit and 1.007 for grouped
work. Wall ratios were 0.988 and 0.995. Individual pairs varied enough
that these measurements do not establish a general latency win. Shuffled
autocommit still cut WAL by 4.35–9.75×. The grouped UUID and varchar
cases retained full records. A second heap block alone does not force
fallback, as the grouped int4 case demonstrates. Autocommit CPU
remains 3.76–4.58× C. The recorder still attributed about 45% of integer
frame time to commit. Each commit still publishes a durable outcome
and writes complete home pages.

A separate Linux syscall trace of the ascending integer run checked that
last point with `synchronous_commit = on`. Every autocommit on both builds
issued two WAL writes, synced WAL, wrote and renamed the control file,
synced its directory, wrote one transaction-status byte and wrote two
8 KiB relation pages before replying. The grouped run had one such
sequence and wrote three pages in two calls. WAL write sizes summed to
the exact LSN deltas. Including replies, the write counts and bytes
matched the server's `/proc/PID/io` counters.

| Bytes written under the data directory | Before | After |
| --- | ---: | ---: |
| Autocommit, all files | 8,491,203 | 4,522,669 |
| Of which heap and index | 4,194,304 | 4,194,304 |
| Grouped, all files | 49,577 | 41,212 |
| Of which heap and index | 24,576 | 24,576 |

This measured bytes accepted by the kernel on tmpfs. The 93.2% reduction
in autocommit WAL saved 46.7% across all files. Heap and index writes now
account for 92.7% of the total. Any attempt to defer those writes needs
to preserve [page visibility and checkpoint ordering](STORAGE-BACKENDS.md#where-a-page-comes-from).

| int4, MiB | Ready RSS | Peak RSS | Growth | Allocated per batch |
| --- | ---: | ---: | ---: | ---: |
| Autocommit before | 160.71 | 161.41 | 0.70 | 2.77 |
| Autocommit after | 161.14 | 161.47 | 0.33 | 2.71 |
| C autocommit | 12.42 | 21.88 | 9.63 | — |
| Grouped before | 160.71 | 161.41 | 0.70 | 1.74 |
| Grouped after | 161.14 | 161.70 | 0.55 | 1.74 |
| C grouped | 12.42 | 21.85 | 9.60 | — |

The peak is the process high-water mark, including earlier work in that
process. Growth is computed before taking medians. GC CPU had a zero
median in each integer batch. Sub-MiB growth differences are noisy.

### Sparse writes

I repeated the [covering-index matrix](t/index-only-performance.py) on
100,000 rows with three samples per cell and 60 queries per read batch.
Each type ran on the same core before and after the change, alternating
revision order between types. An earlier run was discarded for timing
after the unchanged C control slowed by 7× on int4. In the repeat, C's
median CPU ratio per type ranged from 0.96 to 1.08.

All 150 write cells produced the same median WAL byte counts, including
all 70 sparse DELETE, UPDATE and second VACUUM cells. The four remaining
cases above 3× C are unchanged. The two updates change an included column
and the two VACUUMs reclaim earlier versions. Neither operation qualifies
as plain INSERT growth.

| Churn workload | Native WAL, bytes | WAL / C | CPU / C before → after |
| --- | ---: | ---: | ---: |
| int4, plain, second VACUUM | 2,029,474 | 3.05 | 3.45 → 2.92 |
| numeric, plain, second VACUUM | 2,028,157 | 3.05 | 3.79 → 3.34 |
| int8, covering, UPDATE to 75% visibility | 4,289,796 | 4.79 | 6.50 → 6.12 |
| UUID, covering, UPDATE to 75% visibility | 4,289,796 | 4.66 | 5.57 → 5.06 |

Across all 450 cells the median after/before CPU ratio was 1.000,
allocation 1.000 and peak RSS growth 0.996. On the 70 sparse writes,
CPU was 0.967 and wall time 0.968, with 66 → 68 CPU medians above 3× C.
That mix provides little evidence of a general CPU improvement.

### Reproduction and failure boundaries

The comparison used `5200c3aeeb2` and the engine in `caecd090f7e`.
The measured tree `31bce5f352014fab98391c437b3aacbf4b9682ee` differs
from that commit only in test fixtures. Run the new benchmark driver
on both revisions with assertions enabled. The runs used SBCL 2.6.11.441
at `225bd19bd`, C PostgreSQL 20devel (`2b303f726d2`) and fresh tmpfs
data directories. From `src/lisp`,
with `PG_C_BINDIR` pointing to the C installation and psycopg available,
repeat the following on each revision. Select a free local CPU.

```sh
./t/test-ramdisk.sh run taskset --cpu-list 6 python3 t/observability-performance.py \
  --postgres-bin "$PG_C_BINDIR" --suite commits --samples 7
for order in ascending shuffled; do
  ./t/test-ramdisk.sh run taskset --cpu-list 6 python3 t/observability-performance.py \
    --postgres-bin "$PG_C_BINDIR" --suite publication --order "$order" --samples 4
done
for type in int4 int8 uuid numeric ascii; do
  ./t/test-ramdisk.sh run taskset --cpu-list 6 python3 t/index-only-performance.py \
    --postgres-bin "$PG_C_BINDIR" --rows 100000 --samples 3 --queries 60 --cases "$type"
done
```

[Generated tests](t/rove/wal-insert-tests.lisp) compare reconstructed
bytes, cover moved pointers, mixed packed images, retained ranges and
lineage changes, and reject malformed edits. The live cases below
exercise the same SQL paths with storage and replication enabled.

```sh
./t/test-ramdisk.sh run python3 t/index_only_recovery.py insert-wal insert-batch insert-fault insert-slot
./t/test-ramdisk.sh run python3 t/async-commit.py
./t/test-ramdisk.sh run python3 t/pitr.py --only inserts
./t/test-ramdisk.sh run ./t/wal-crash-recovery.sh
```

The tests corrupt the packed gap descriptor, contributor XID or edit
fingerprint before sealing, force process death before and after commit
and erase the home heap and leaf before restart. Other checks cover an
asynchronous acknowledgement, a restartpoint between full and compact
records, and a logical slot starting after the base. [Archive recovery](t/pitr.py#L394)
checks both sides of a commit whose edits depend on a full image in an
earlier archive segment. [Patroni rewind](t/interop/patroni-reseed.py)
has a `--case rewind-inserts` fixture for divergent updates to the same
heap and leaf on two timelines.

The smaller records also exposed fixtures that inferred segment rotation
from a row count. [Archive and retention tests](t/interop/wal_filler.py)
now add wide rows until the measured flush position is **past** the
requested boundary. A commit can end exactly at the boundary before
the next append opens a new segment. The pin tests still write and check
the original narrow rows separately. In the [lost pin test](t/physical-retention.sh),
the witness now commits before the checkpoint crash. Sending both statements
in a single simple Query left the witness uncommitted at the crash on
both revisions. The test checks its exact value after primary restart
and its absence on the disconnected standby.

In the [three-server logical test](t/logical-replication.sh), a killed
subscriber's slot still showed `active = true` with 147,758 bytes retained.
The [sender](backend/replication/logical-sender.lisp#L139) can be between keepalives
when the client exits. The test now waits for publisher-side release before
creating the backlog. It still requires a positive retained range, unchanged
subscriber progress, and identical rows after reconnect.

A separate stress run interleaved 3,072 shuffled autocommitted inserts
per key type with rollbacks and deletes after a checkpoint. An independent
[WAL scan](t/pitr.py#L36) checked record CRCs across three segments.
10,765 compact records included 854 page references into earlier segments.
After killing the server, I erased all 245 changed blocks in the eight
heap and index files. Two successive crash restarts reproduced every
file byte for byte. Ordered scans of 12,392 rows and 116 point lookups
also matched C after each restart.

These are process crashes and ordering checks on tmpfs. They cannot
establish persistence across host power loss.

## P08 VALUES allocation

The nine [primary-key setup cases](t/point-setup-reference.py) insert
quoted keys and integer payloads. On shuffled int8, instrumented INSERT
parsing and VALUES analysis used 57 and 60 ms of 1,325 ms CPU and
allocated 60 and 81 MB of 427 MB. The parser now reuses punctuation
strings and constructs complete integer and string items through the
same helper as ordinary expressions. Assignment coerces bare unknown
literals directly when no view needs a source mapping. Casts, operators and
subscripts still go through expression parsing.

Three fresh triplets per case on CPUs 6, 8 and 10 put C between
`b1be5c8d5e9` and the candidate, alternating order. CPU columns
show median ratios to C. Allocation is the median paired change.

| Load | Key | Parent | Candidate | Allocation |
|---|---|---:|---:|---:|
| Shuffled | int4 | 2.847 | 2.810 | −15.27% |
| Shuffled | int8 | 3.171 | 3.093 | −12.00% |
| Shuffled | UUID | 3.090 | 3.208 | −11.08% |
| Shuffled | varchar(127) | 2.608 | 2.629 | −6.41% |
| Shuffled | text | 3.452 | 3.311 | −5.62% |
| Ordered | int4 | 1.468 | 1.443 | −17.50% |
| Ordered | int8 | 1.563 | 1.518 | −14.75% |
| Ordered | UUID | 1.561 | 1.506 | −13.56% |
| Ordered | varchar(127) | 1.215 | 1.157 | −6.53% |

Allocation fell in 27/27 pairs from 10.50 to 9.33 GB total. GC CPU
fell from 998 to 918 ms. Ordered CPU improved in 12/12 pairs, down
3.03% in total with elapsed down 2.59%. Shuffled CPU improved in
11/15, down 1.36% with elapsed down 1.23%. Treat shuffled CPU as
largely unchanged. UUID and varchar ratios rose despite small median
paired CPU reductions. The main gain is allocation.

CPU passed 19/27 at 3× against 18/27 before. All 12 ordered pairs
passed 2× on both builds. RSS growth passed 2× in 27/27 for both.
Maximum absolute peak and growth in KiB were 231,960 and 71,912
before, 220,916 and 60,788 after, 70,584 and 55,880 for C.

The 19 frozen P08 point-read jobs passed 37/38 CPU medians,
34/38 full phases and 109/114 pairs at 3×. At 2×, CPU passed
76/114 pairs and RSS growth passed 114/114. The int8 depth-32 hit
median was 3.023×. Separate parent/candidate/candidate/parent
controls on all five pipeline types showed 37/60 paired CPU wins
and a median change of −3.29%. Int8 split 6/12 at +0.70%.
There is no clear pipeline regression. One unit process briefly
shared CPU 4 during the subset run. Controls ran separately.

Archive `pg-values.bJRFUG` retains the initial records. During
concurrent compilation the candidate started at 188,996–297,508
KiB in five setup observations, and one shard failed on its second
triplet. We repeated that shard and the four affected int4 triplets
on warm caches. Final Lisp ready RSS ranged from 159,500 to 160,184
KiB. A separate DML run passed restart checks after the concurrent
run timed out waiting for the server. These supplemental measurements
and read controls leave the Suite v1 scoreboard unchanged.

## P05 heap projection setup

The [fixed-width join](t/hash-join-fixed-width.py) loads one million
bigints and projects them twice into separate heaps on Lisp. The frozen
score times the join. A separate diagnostic measures setup through both
ANALYZE and row-count checks, using the same source table and SQL on C
in place of its normal generate_series. Preserve the two denominators.

### Where the extra memory went

One fresh server per type and revision on CPUs 6, 8 and 10 compared
`9567b235f24`, the [larger transaction pools](#transaction-page-spill-thresholds)
in `c698a6c3fb0` and `9ea5ba879f5`. Order rotated across cores.
Across the nine types the buffer change raised peak growth by a median
4,504 KiB after the source load and 25,796 KiB at the end of setup.
After the warm query the median difference was 25,052 KiB. A full GC
after all measurements left 8,225 KiB more live heap. A separate int4
profile observed 1,024 retired pages and 8,325,112 bytes of record
buffers. The extra retained capacity accounts for about 8 MiB. The
larger transient peak arose during loading, before hash join execution.

### Publishing heap projections in batches

On int4, 145 of 1,560 CPU samples included the free-space lookup's
locked section. Reuse the existing 64-row publisher for independent
fixed-width scans. Like [heap_multi_insert](../backend/access/heap/heapam.c),
it shares page work across consecutive rows. Self-inserts, indexed
destinations, user calls and checks keep their previous paths.

One setup per type against `9ea5ba879f5` reduced CPU and allocation
in all nine cases. Median paired changes were −75.08% CPU, −72.65%
elapsed, −69.74% allocated and −60.43% GC CPU. Across types the
median allocation per inserted row fell from 1,060 to 330 bytes
including the source load. Peak growth fell in seven cases, rising
1,820 KiB on date and 3,264 KiB on timestamptz. Live heap after GC
was essentially unchanged. The transaction budgets are unchanged.

Three fresh candidate/C pairs per type used the same cores. C ran
first on the initial sweep. Two additional pairs reversed order each
time. Lisp setup includes control snapshots between stages. The parent
column uses only the first C sweep. Ratios are server CPU.

| Key | Parent × C | Candidate median × C | Worst × C |
|---|---:|---:|---:|
| int4 | 6.521 | 1.272 | 1.380 |
| int8 | 7.082 | 1.328 | 1.360 |
| float4 | 7.038 | 1.904 | 1.990 |
| float8 | 7.372 | 1.603 | 1.630 |
| date | 7.300 | 1.628 | 1.655 |
| time | 6.920 | 2.091 | 2.177 |
| timestamp | 7.813 | 2.214 | 2.216 |
| timestamptz | 8.881 | 2.817 | 2.817 |
| interval | 8.061 | 2.063 | 2.109 |

Setup passed 27/27 CPU pairs at 3×, 16/27 at 2× and 27/27 RSS
growth pairs at 2×. Maximum absolute peaks were 248,040/149,116 KiB
and maximum growth was 88,432/134,348 KiB (Lisp/C). The subsequent
queries in the first diagnostic had a median paired CPU increase of
2.43%. The unmodified P05.spill subset passed 27/27 at 2× CPU and
RSS growth. Absolute peaks reached 245,300/111,880 KiB and growth
85,168/97,220 KiB. Full Suite v1 qualification remains unchanged.

See `../pg-ha-artifacts/pg-spill-setup.SXgVo4` for the stage traces,
profiles, scripts and tests. Strict compilation, portal lifecycle,
2,583 Rove tests and 1,178 legacy checks passed. The DML comparison
passed 158 cases, 26 concurrency checks and restart verification,
including projected values after a late division error and rollback.

## P08 primary-key setup

Run [the supplemental setup diagnostic](t/point-setup-reference.py) on
one CPU with a warm compilation cache. The existing read workload times
probes after seeding. This diagnostic times table creation, INSERT
batches, ANALYZE and the row count. The client generates and orders keys
before measurement. Each pair uses fresh servers and alternates engine
order across samples. Duplicate and length errors, prepared hits and
misses, and literal and prepared index checks follow the measured work.

```sh
src/lisp/t/test-ramdisk.sh run taskset -c 7 sh -ec '
  python3 -B src/lisp/t/portal-snapshot.py >&2
  python3 -B src/lisp/t/point-setup-reference.py --postgres-bin "$PG_C_BINDIR"
' >setup.jsonl
python3 -B src/lisp/t/point-setup-reference.py --report setup.jsonl >setup.json
```

Archive `pg-shuffle-profile.RNYjHc` measured revision `26526df941a`.
Each row shows medians of three paired ratios, WAL insert position
advances in decimal MB (Lisp/C) and Lisp allocation per row.
Shuffles use seed 4404. The sorted varchar holdout also changes the
keys to multibyte text. Text keys have 127 characters.

| Input | Rows / batch size | CPU/C | RSS growth/C | WAL MB | B/row |
|---|---:|---:|---:|---:|---:|
| Shuffled int4 | 260,000 / 1,536 | 3.83 | 1.40 | 602.0 / 37.1 | 2,046 |
| Shuffled int8 | 200,000 / 1,408 | 4.20 | 1.53 | 524.0 / 29.7 | 2,394 |
| Shuffled UUID | 150,000 / 1,024 | 4.11 | 1.29 | 477.6 / 25.8 | 2,557 |
| Shuffled varchar | 100,000 / 768 | 3.58 | 0.85 | 538.1 / 40.3 | 4,411 |
| Shuffled text | 100,000 / 500 | 3.83 | 1.12 | 664.6 / 51.2 | 4,498 |
| Sorted int4 | 260,000 / 1,536 | 1.49 | 0.71 | 19.6 / 34.2 | 1,465 |
| Sorted int8 | 200,000 / 1,408 | 1.57 | 0.88 | 18.8 / 28.0 | 1,741 |
| Sorted UUID | 150,000 / 1,024 | 1.58 | 0.69 | 17.7 / 23.6 | 1,882 |
| Sorted multibyte varchar | 100,000 / 768 | 1.21 | 0.48 | 32.2 / 34.8 | 3,905 |

Shuffled CPU passed 0/15 at 3×. Sorted CPU passed 12/12 at 2×.
All 27 RSS growth pairs passed 2×. Maximum growth was 72,000/55,920
KiB and absolute peaks were 232,500/70,768 KiB (Lisp/C). The earlier
pilot left UUID and varchar in generator order. Only the corrected
`fixed.jsonl` contributes to this table.

On shuffled loads, WAL grew 13.0–18.5× as much as C. Linux `wchar`
reached 1.03–1.40 GB in Lisp. It includes socket writes and counts
all Lisp server threads versus the C session backend. Separate CPU
profiles attributed 86/506 int4, 83/429 int8 and 76/370 text samples
to write, pwritev and CRC32C combined. This warrants testing repeated
leaf image volume. Those samples alone do not explain the entire gap.

The original serial controls passed 29/30 shuffled and 24/24 sorted
CPU pairs at 3×. All 54 growth pairs passed 3×. The 19 frozen point
jobs separately passed 113/114 CPU pairs at 3× and all RSS pairs at
2×. One pipelined varchar hit missed. The full Suite v1 score is unchanged.

### Compact leaf record screening

Archive `pg-leafpack.XOL8g1` tested revision `cd54292222d` on RAM.
After the real append, two extra streams alternated order per record.
One sealed and wrote full transaction page-image records. The other retained full
images every fourth transaction batch containing leaves and tried leaf
redo against completed full batches in between. Timings cover encoding,
checksums and buffered writes. They exclude WAL sync, segment handling,
publication and replay. Both streams used warm pages and shared GC.
Their virtual record positions cannot serve as a recovery log.

Each row gives median stream sizes and the median paired CPU saving
over three shuffled loads. The last column uses the earlier independent
setup medians (Lisp CPU minus three times C CPU).

| Key | Full MB | Compact MB | Saved ms | Gap ms |
|---|---:|---:|---:|---:|
| int4 | 598.3 | 253.8 | 14.8 | 554 |
| int8 | 520.2 | 213.1 | 17.1 | 553 |
| UUID | 476.1 | 191.6 | 16.7 | 391 |
| varchar | 533.8 | 251.2 | 10.6 | 245 |
| text | 662.2 | 321.8 | 10.1 | 300 |

Across 15 loads, bytes fell 55.7%. The time saved corresponds to
0.6–1.2% of prior setup CPU. The four sorted controls encoded no
deltas and cost an extra 1.0–1.8 ms. A separate nine-load check
reconstructed all 216,086 encoded pages byte for byte using the real
full WAL for anchors. Early probes counted unrelated batches or
included maintenance records and were discarded. Only `timed.jsonl`
and `verify.jsonl` contribute here. Keep durable emission unchanged.

### Grouped unique INSERT

Archive `pg-scattered.sNpYLM` compares the change with `582c35bbe75`.
Literal INSERT starts with 64 rows. Only a complete set of individual
leaf probes for one full unique index enables larger chunks of up to
1,024 rows. Increasing keys with empty ranges keep the existing
rightmost append path. Each new chunk checks uniqueness afresh under
the writer lock. It links rows by leaf only with complete new probes.

Each leaf accepts a prefix of plain insertions. Failed offers and the
rest of that leaf's rows descend from the root in input order after
all groups finish. This keeps split decisions in the scalar writer,
as in `_bt_insertonpg` in PostgreSQL's `nbtinsert.c`. Heap order, index
entry order within a leaf and WAL record formats stay unchanged.

The earlier trial in `pg-groupcheck.04r396` widened batches even for
ordered keys. It won all 27 setup CPU pairs but pipelined int8 misses
used 9.6% more median CPU across four alternating server pairs.
The revised A/B used separate warm builds, alternating fresh servers
on one CPU. CPU and allocation changes are medians of three paired
percentage changes. C ratios come from a separate run of the 27-pair
setup diagnostic above.

| Input | CPU change | Allocation change | CPU/C | Growth/C |
|---|---:|---:|---:|---:|
| Shuffled int4 | −17.5% | −1.5% | 3.37 | 1.34 |
| Shuffled int8 | −6.9% | −3.3% | 3.78 | 1.43 |
| Shuffled UUID | −8.6% | −0.8% | 3.65 | 1.24 |
| Shuffled varchar | −10.8% | −1.4% | 3.14 | 0.86 |
| Shuffled text | −5.9% | +2.5% | 3.43 | 1.24 |
| Sorted int4 | +8.5% | 0.0% | 1.52 | 0.70 |
| Sorted int8 | −3.9% | 0.0% | 1.56 | 0.87 |
| Sorted UUID | −6.3% | 0.0% | 1.58 | 0.69 |
| Sorted multibyte varchar | −11.7% | 0.0% | 1.19 | 0.48 |

Shuffled CPU fell 8.6% across 15 pairs, with 13 wins. Text used
10.4% more paired RSS growth. Sorted CPU fell 4.8% across 12 pairs
with nine wins. Sorted int4 lost all three despite taking the
ordinary append path. All sorted CPU pairs and all 27 growth pairs
passed 2× C. Maximum growth was 69,584/55,832 KiB and absolute peaks
were 229,980/70,568 KiB (Lisp/C). Shuffled CPU passed 1/15 at 3×,
up from 0/15. All five shuffled medians still miss.

The same 19 frozen read jobs ran in four parallel shards per build.
CPU passed 110 → 101 of 114 pairs at 3× and 70 → 67 at 2×.
Growth stayed at 114/114 at 2×. CPU medians passed 36 → 33 of 38
at 3×. Across phases, the median change in CPU was +3.1% for Lisp
and +4.6% for C. The pipelined subset moved +14.0% and +14.4%.
Separate alternating fresh-server checks on one core measured
int8 and UUID pipeline miss CPU changes of −12.1% and −11.5%
across four pairs each. Individual int8 changes ranged from −19.5%
to +13.9%. These comparisons leave the 19-job figures intact.

A separate four-pair Lisp-only check on one core measured +0.4%
for sorted int4 setup. Pipelined int4 hit/miss CPU moved +6.0%/−2.3%
and prepared serial int8 moved −0.5%/+2.5%. Both signs occurred
in every comparison. Treat the read impact as unresolved. The
full Suite v1 score is unchanged.

A property test matched each B-tree page against scalar insertion
after the LSN and checksum fields. A live probe saw 1,024 and 960
grouped rows after the initial 64 on a shuffled 2,048-row input.
Ordered, partial, multi-index and duplicate batches bypassed grouping.
An 8,192-row SQL check verified rollback, duplicate rejection, exact
rows and indexed reads after immediate and clean restarts. The WAL
crash suite passed.

### Hashing prepared unique keys

On `4cd759d7137`, the uniqueness probe accounted for 83/450 int4,
83/386 int8 and 74/333 text CPU samples. Reading spilled dirty pages
accounted for 13 int4 and 11 int8 samples. On text, 24 samples included
SBCL's general vector hash. Batch preparation has already encoded each
key into plain octets. Use the existing CRC32C implementation for bucket
selection and retain the full EQUALP comparison for collisions.

Archive `pg-leafread.xU2mvn` compared both checks on the same live
index before each write, alternating which ran first. All 12,987
calls agreed on the uniqueness result and leaf hints across nine
loads. This instrumented run measured probe CPU separately. The
ordered controls normally bypass the hash table. A second experiment
used three fresh server pairs per shuffled case, alternating a live
replacement of the probe with the original build.

| Key | Probe CPU ms before → after | Median setup CPU change |
|---|---:|---:|
| int4 | 354.0 → 353.6 | −1.1% |
| varchar | 244.7 → 198.8 | −5.5% |
| text | 237.0 → 160.1 | −7.3% |

All six wide-key pairs used less CPU. Allocation changed by less
than 0.1% at the median for each type. Median paired RSS growth
moved +7.3% on int4, −1.9% on varchar and −3.5% on text.

The compiled 27-pair setup diagnostic measured shuffled CPU medians
of 3.25×, 3.78×, 3.70×, 3.03× and 3.38× C for int4, int8, UUID,
varchar and text. Shuffled CPU stayed at 1/15 passing 3×. Sorted CPU
passed 12/12 at 2× and growth passed 27/27 at 2×. Maximum growth
was 69,644/55,852 KiB and absolute peaks were 230,264/70,376 KiB
(Lisp/C).

The 19 frozen read jobs passed 109/114 CPU pairs at 3× and all
114 growth pairs at 2×. Pipelined UUID misses were the only median
above 3× (3.12×). This subset leaves the full Suite v1 score unchanged.
The WAL crash suite passed, as did rollback, duplicate rejection and
indexed reads after forced and clean restart.

### Transaction publication cost

Archive `pg-pagecost.O4hd6B` measured `27d83b9af60` on the nine setup
cases. Each probe used one fresh server per case. The first three
columns are server CPU milliseconds inside publication. Append
includes image encoding and writes to WAL and the spool. Seal includes
preflight. Apply includes validation, relation writes and cache admission.
Instrumentation overhead and concurrent work count. The share uses
the same instrumented load. Ordered shares were 3.2–6.8%.

| Shuffled key | Append | Seal | Apply | Share | Recheck saving ms | Modeled share superseded |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 295.1 | 63.2 | 162.8 | 28.9% | 9.3 | 66.9% |
| int8 | 255.5 | 53.2 | 139.9 | 29.5% | 9.4 | 61.9% |
| UUID | 222.2 | 42.6 | 124.2 | 32.9% | 9.1 | 68.5% |
| varchar | 270.3 | 55.2 | 144.8 | 37.9% | 6.2 | 40.1% |
| text | 257.6 | 45.5 | 214.7 | 42.2% | 13.6 | 32.9% |

A separate probe read each sealed spool three extra times in rotating
order. It timed ordinary span validation, the maintenance check against
the appended record CRC, and frame traversal alone. The recheck column
subtracts the second from the first. Even before retaining spans or
accounting for their memory, this saved under 1% of prior setup CPU.
Keep both validation passes. All real publication and recovery rules
remained in force.

The last column models the fraction of all transaction page images
that a later write could replace. It uses a separate trace of plain
leaf inserts with a stamped ancestor and an unborrowed recyclable
resident vector at append time. The model holds 512 pages (4 MiB
before metadata), evicts the least recently updated page, drains on
nontransaction appends and at end, and retires a page before an
ineligible write to that block. Flushing everything on every split
reduced the opportunity to 0–2.6%. Sorted controls showed no reuse.
Eligibility can change before apply.

The [setup workloads](t/point-setup-reference.py) at `ace62e06572`
then ran with a final checkpoint in both arms. Archive
`pg-leafdebt.0or6uB` holds the isolated 512-slot prototype. At durable
apply it copied eligible stamped leaves into private reusable pages.
It served both read paths and split contiguous writes around these
pages. **Discarded after 0/15 shuffled CPU wins.** Median process
write bytes fell 16–32%, but write calls rose 27–30% on shuffled int4 and int8.
Shuffled CPU rose 1.1–10.0%. Text read bytes rose 408%. Sorted controls
won 9/12 CPU pairs without replacing a single page. Absolute peak /
maximum growth in KiB was 230,608 / 70,120 before and 217,100 / 55,180
with deferral. Before SIGKILL, 28 pages were pending. Recovery restored
all 8,192 rows. A separate native backup matched all 126 pending images
and 32,768 rows. Neither check establishes concurrency safety.

## Reusing unique probe positions

In a shuffled int8 load at `a6329c7dd3b`, uniqueness checks took 313 ms
and grouped index insertion including split retries took 381 ms
of 1,551 ms server CPU.
Those times exclude nested WAL append, seal and apply. PostgreSQL's
[`_bt_check_unique` and `_bt_findinsertloc`](../backend/access/nbtree/nbtinsert.c)
reuse search bounds under the insertion lock. For large literal batches
on a single full unique index, group rows by downlink at each level.
Keep the insertion gap from the absence check. Each earlier plain
insert into the same leaf shifts that gap if its key sorts before the
new key. After 16 entries, search the current page to bound that work.
Keep all splits until after the grouped pass. Discard positions before
descending again. A prototype that held private leaves until heap
insertion raised int4 peak growth from 37 to 112 MiB and was discarded.

Archive `pg-readmission.3bhu8A` includes the patch, compiled A/B runs
and separate C comparisons using the [setup diagnostic](#p08-primary-key-setup).
Each row shows three fresh pairs per comparison on CPU 7. Changes are
medians of paired differences in percent. Read calls use process
`syscr`. The two CPU/C columns use independent C runs.

| Shuffled key | CPU wins | CPU | Read calls | Allocated | RSS growth | Before CPU/C | After CPU/C | After growth/C |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| int4 | 3/3 | −9.89 | −27.48 | −0.09 | +2.82 | 3.48 | 3.27 | 1.35 |
| int8 | 2/3 | −6.40 | −26.21 | −0.20 | +8.10 | 4.15 | 3.67 | 1.57 |
| UUID | 3/3 | −10.12 | −20.94 | +0.05 | +1.86 | 3.68 | 3.34 | 1.27 |
| varchar | 3/3 | −4.99 | −10.38 | −0.03 | +2.42 | 3.22 | 3.07 | 0.88 |
| text | 3/3 | −4.18 | −3.61 | +0.36 | −2.99 | 3.42 | 3.37 | 1.24 |

Total shuffled CPU fell 7.08% in A/B. Allocation fell 0.12% and summed
RSS growth rose 0.98%. Ordered controls won 9/12 pairs with a 0.74%
CPU reduction overall. In both C comparisons 1/15 shuffled pairs met
3× CPU, 12/12 ordered pairs met 2× CPU and 27/27 met 2× RSS growth.
Maximum absolute peak / growth in KiB changed from 234,112 / 74,196
to 229,832 / 69,932 for Lisp and from 70,768 / 55,928 to 70,608 / 55,868
for C. All five shuffled medians still need work.

The split property compared page contents against scalar insertion
after excluding LSN and checksum. After rollback and duplicate rejection,
immediate and clean restarts preserved 8,192 rows and indexed lookups.

The 19 frozen P08 point jobs on four cores passed 37/38 CPU medians
and 108/114 pairs at 3×, 84/114 at 2× and 114/114 RSS pairs at 2×.
Depth-32 varchar hits missed three times (3.76× median). A separate
isolated check on the same core gave median server hit CPU of 40.1,
41.7, 41.7 and 51.5 ms in baseline, candidate, candidate, baseline
order against 84.7 ms in the concurrent run. The slowdown did not
reproduce consistently. Keep the original result. These controls
leave the full Suite v1 qualification unchanged.

## Shuffled insert cost after probe reuse

Archive `pg-leafcost.tOgIPN` starts at `b4797a1bf69`. Each screen used
the nine [setup cases](#p08-primary-key-setup) once on CPU 7 with
fresh servers and a warm compilation cache. These are diagnostic
measurements outside Suite v1. The first three numeric columns show
server CPU milliseconds with nested calls charged only once. Split
includes packing the leaves and staging split pages. It excludes
descent, ordinary retries and parent work outside those functions.
Publication covers WAL append, spool sealing and relation apply.

| Shuffled key | Setup | Split | Publication | Validation estimate | WAL bytes change | Write calls change | CPU change |
|---|---:|---:|---:|---:|---:|---:|---:|
| int4 | 1,671.3 | 46.8 | 538.2 | 93.0 | −29.3% | +192.1% | +3.3% |
| int8 | 1,440.9 | 43.7 | 461.5 | 50.2 | −29.1% | +167.8% | +4.7% |
| UUID | 1,125.6 | 33.6 | 392.4 | 23.4 | −29.0% | +174.0% | +7.6% |
| varchar | 1,270.7 | 43.3 | 504.1 | 6.8 | −25.0% | +62.5% | −0.3% |
| text | 1,273.2 | 27.7 | 564.3 | 13.0 | −24.2% | +43.6% | +14.0% |

Validation estimates divide the paired CPU increase from seven extra
plain leaf checks per call by seven. Repeated checks use warm data.
Server variance and dispatch overhead also affect these estimates.
The four ordered controls gave 0.9–2.4 ms. Keep the checks.

A separate int8 profile charged 86.1 ms to encoding images, 120.4 ms
to appending records excluding 12.6 ms for sealing their headers and
payloads, and 46.7 ms to appending spool events. The two visits to
the spool spent 57.8 ms decoding records and 148.5 ms on traversal
and callbacks including relation writes. This profile includes all
record types in the append timing. Avoid adding it to the first run.

The final three columns compare ordinary builds with a live trial of
the existing zero-gap WAL encoding on transaction leaf inserts. Both
paired screens ran the baseline first. The trial checked gap bytes
before certifying them. Variable image sizes interfere with exact-size
event reuse, and restored images cannot use the direct full-page run
writer. Shuffled totals rose 5.57% for CPU and 91.26% for allocation.
Maximum absolute peak / growth rose from 228,752 / 68,868 KiB to
284,768 / 124,564 KiB. All four ordered CPU comparisons also lost.
Discard the trial. A smaller record needs a way to preserve reusable
staging buffers and contiguous relation writes.

## Transaction page spill thresholds

Starting from `9567b235f24`, compare the nine existing
[setup cases](#p08-primary-key-setup) in `pg-spoolbound.lBL2MH`.
The original 512-page dirty limit and 4 MiB transaction spool can
spill the same changes twice. A dirty page can go to scratch before
encoding. Later its encoded record can go to the transaction spool
file and be read back for both validation and apply.

In a single exploratory pass, 12 MiB for transaction events and their
recycled buffers saved 3.91% summed shuffled CPU. Including 1,536 dirty
pages and matching recycling capacity saved 9.67% in a second pass in
reverse build order. The latter saved 171 MB of writes and 270 MB of
reads on int8. Text writes barely changed. These screens used disposable
servers. In all 27 intermediate 8 MiB live-load trials, ready RSS was
24 KiB above the reported pre-setup high-water mark. The report
rejected that screen.

Keep 1,024 dirty slots shared across the primary and up to 8 MiB of
whole transaction records per owner. The two recycling pools can
retain up to 8 MiB each after retirement. These are separate limits.
The asynchronous queue still budgets 32 MiB for record bytes and 512
records. The VACUUM watermark remains 384 pages. The 4 MiB logical,
recovery and maintenance limits are independent. PostgreSQL's
[XLogWrite](../backend/access/transam/xlog.c) batches contiguous pages
up to a segment boundary. The record format, relation writes,
validation passes and durability rules are unchanged.

### Paired primary-key setup results

Use `drive.py` via the archive's `iso0.sh`, `iso1.sh` and
`iso2.sh` on separate physical cores (CPUs 6, 8 and 10). Alternate
baseline/C/candidate and candidate/C/baseline over three fresh sets
per case. Both Lisp arms use the same setup driver. Each set shares
one C measurement. Validate plans, constraint failures, prepared hits
and misses on each server. Both ASDF cache inventories were unchanged
across the run. The table gives median paired changes and median
server CPU ratios. Read and write savings are median differences in
Linux process rchar and wchar, in decimal MB.

| Shuffled key | CPU | Allocation | Read MB saved | Write MB saved | Before / C | After / C | Growth / C |
|---|---:|---:|---:|---:|---:|---:|---:|
| int4 | −9.14% | −8.37% | 284.65 | 180.75 | 3.215 | 2.904 | 1.458 |
| int8 | −9.30% | −12.50% | 275.50 | 173.07 | 3.457 | 3.135 | 1.501 |
| UUID | −4.64% | −8.71% | 117.25 | 75.24 | 3.136 | 2.996 | 1.278 |
| varchar | −11.16% | −12.93% | 232.89 | 149.84 | 3.081 | 2.738 | 0.843 |
| text | −2.67% | −1.76% | −0.40 | 0.00 | 3.136 | 3.052 | 1.263 |

Shuffled CPU improved in 15/15 pairs. Summed CPU fell 7.88%,
allocation fell 9.05% and growth fell 3.48%. At 3×, CPU pairs rose
from 3 to 9 and medians from zero to three. None passed 2× CPU.
Text barely spills and needs a different approach. Ordered CPU rose
0.35% overall with 5/12 wins. All 12 ordered pairs passed 2× CPU
in both builds. Ordered growth rose 8.46% overall and 28.12% on
median for varchar (0.487× to 0.625× C). All 27 RSS growth pairs
passed 2× in each build. Maximum absolute peak / growth in KiB was
228,672 / 69,160 before, 231,404 / 71,372 after and 70,572 / 55,980
for C.

Keep the earlier screens separate. The first compiled prototype
(`compiled/`) won 12/15 shuffled comparisons but summed CPU rose
0.21%, including one 69.7% text loss. In `final/`, concurrent server
starts recompiled shared files, and CPUs 6 and 7 shared a physical
core. Summed shuffled CPU rose 2.38%. Two trial high-water marks
already reached 347,140 and 342,908 KiB before the first timed query
and did not increase during setup. These failed 3× growth. All
observations are archived. The isolated comparison kept the same
source, cases and pair counts.

### Read and recovery controls

All 19 frozen P08.point jobs ran once, yielding 37/38 CPU medians
and 110/114 CPU pairs within 3×. At 2×, 77 CPU and 114 RSS pairs
passed. Absolute peak / growth reached 204,808 / 45,280 KiB for
Lisp and 50,664 / 36,152 for C. Depth-32 int4 misses and UUID hits
and misses had individual overruns. Only UUID hits missed on median
(3.053×). The full Suite v1 qualification remains unchanged.

For that UUID job on CPU 10 alone, hit CPU in baseline, candidate,
candidate, baseline order was 37.39, 38.47, 41.31 and 38.90 ms.
Miss CPU was 31.12, 32.47, 35.05 and 33.33 ms. All eight isolated
medians passed 3×. Candidate times skewed higher. Two server pairs
cannot rule out a small slowdown. Keep monitoring the original control.

The strict build, 2,577 unit tests and 1,178 legacy checks passed.
Pending page and CLOG failures, asynchronous WAL writer pressure,
logical spill, checkpoint crashes, retired-format rejection and
restartpoint replay passed. The first logical spill startup missed
its readiness deadline. The retired WAL test logged the expected
rejection but hung past its timeout during concurrent compilation.
Both scripts passed on a warm cache.

## Direct B-tree downlink insertion trial

Archive `pg-firstprobe.E5MBbL` starts at `c698a6c3fb0`. Shuffled
int8 and text still exceeded 3× CPU on the
[primary-key setup diagnostic](#p08-primary-key-setup). Trying grouped
uniqueness checks on the first 64 rows as well as later chunks cut
recursive visits from 32,135 to 13,221 for text. It moved work into
grouping. A separate single-pass screen raised summed shuffled CPU
1.13% and allocation 0.32%. Discard that change.

The baseline profile attributed 106.1 MB of text setup allocation to
recursive insertion outside separately timed operations such as
packing leaf splits. Each child split decoded its parent into a list,
searched for the child again and built a new page. PostgreSQL's
[_bt_insertonpg](../backend/access/nbtree/nbtinsert.c) inserts a
downlink into an existing parent when space permits.

The archived trial in `tested.patch` carries the
one-based slot after the selected child across recursion under the
index writer lock. The search skips the first separator, which may be
stale, and goes past equal separators. After a split it checks the
owned parent page, including every item, the selected child block and
aligned free space. On a dense plain branch only the line pointers
shift. A full, sparse or compressed parent takes the general rebuild or
split path, which obtained an owned page in this trial.

An instrumented pass counted 7,348 interior insertions, 184 appends
and 104 fallbacks on shuffled loads. Ordered controls had 3,796
appends and 52 fallbacks. A live check compared 3,440 combinations of
branch width and probe key with the decoded insertion order. The
property test covers stale first keys and repeated separators. Rejected
insertions must preserve the page byte for byte.

The compiled comparison alternated baseline/C/candidate and
candidate/C/baseline for three fresh sets per case on CPUs 6, 8 and
10, one physical core per shard. Both Lisp arms use the same C sample.
Each setup checks constraints, index plans, prepared hits and misses.
The table reports median paired changes and median CPU ratios.

| Key | CPU wins | CPU | Allocation | Growth | Before / C | After / C |
|---|---:|---:|---:|---:|---:|---:|
| Shuffled int4 | 2/3 | −2.84% | −8.32% | −3.91% | 2.958 | 3.012 |
| Shuffled int8 | 1/3 | +1.72% | −9.26% | +14.18% | 3.272 | 3.347 |
| Shuffled UUID | 3/3 | −2.70% | −10.74% | −0.24% | 3.139 | 3.055 |
| Shuffled varchar | 2/3 | −1.15% | −14.01% | +9.40% | 2.756 | 2.688 |
| Shuffled text | 3/3 | −2.40% | −15.77% | −18.15% | 3.251 | 3.164 |
| Ordered int4 | 2/3 | −3.84% | −7.42% | +7.94% | 1.430 | 1.416 |
| Ordered int8 | 3/3 | −5.94% | −8.87% | −14.80% | 1.591 | 1.497 |
| Ordered UUID | 3/3 | −4.89% | −10.61% | +1.81% | 1.609 | 1.557 |
| Ordered varchar | 3/3 | −6.53% | −9.66% | −8.73% | 1.234 | 1.135 |

Allocation fell in 27/27 pairs, by 12.08% overall on shuffled loads
and 9.04% on ordered controls. Summed CPU fell 1.54% and 4.36%
respectively. Shuffled pairs within 3× fell from seven to six of 15,
losing one int4 pass. All 12 ordered CPU and 27 RSS growth pairs
met 2× in both builds. Maximum absolute peak / growth in KiB was
229,576 / 69,900 before, 217,460 / 57,956 after and 70,552 / 55,864
for C. The live-load screen had mixed CPU results including a 28.64%
UUID loss. Keep it separate from the compiled comparison.

The frozen P08.point subset passed 100/114 CPU pairs and 33/38
medians at 3×, 76 CPU pairs at 2× and all 114 RSS growth pairs at
2×. Absolute peak / growth in KiB reached 204,548 / 44,980 for Lisp
and 50,848 / 36,100 for C. All 14 CPU overruns were depth-32 reads.
The full Suite v1 score is unchanged.

The earlier P08.point control passed 110/114 CPU pairs. To check the
drop, repeat all five depth-32 jobs in baseline, candidate, candidate,
baseline order on CPUs 6, 8 and 10. The original measurements above
stay in the report. Compare adjacent builds by median Lisp server
CPU over three batches per job and hit or miss phase. The candidate
won 7/20 comparisons with a median increase of 7.39%. At 3× CPU the
baseline passed 57/60 pairs and the candidate 49/60. At 2× CPU the
counts were 10 and 5. All 60 RSS growth pairs in both builds passed
2×. Summing the phase medians gives 804.1 vs 860.0 ms for Lisp and
361.8 vs 331.8 ms for C. Faster C samples contributed to the ratio
change. The Lisp-only comparison also regressed.

The compiled trial passed strict compilation, 2,578 unit tests, 1,178
legacy checks, all three P04 diagnostics, index lock contention,
physical replay and WAL crash recovery including an internal split.
Keep the existing writer. The allocation savings did not translate
to a consistent CPU improvement across setup and subsequent reads.
The cause of the read difference remains open. Depth-32 int4 reads
after ordered setup also slowed, so out-of-order separator placement
alone cannot explain it.

## Scattered transaction writes

Archive `pg-runs.qVSOTI` starts at `3a3078995b2`. PostgreSQL's
[mdwritev](../backend/storage/smgr/md.c) writes consecutive blocks.
The Lisp writer already combines consecutive images. A live trial
shared the storage manager lock and I/O accounting across disjoint
runs of full images in one transaction record for one relation and
fork. Each run still needed a separate positional write.

On shuffled text, an instrumented pair counted 51,789 versus 5,967
write wait calls during apply. Neither arm called relation-nblocks
there. The workload had checksums off. The wrappers add overhead and
the number of staged images can vary between servers. Use these
counts only to explain the mechanism.

The initial baseline-first screen won 4/5 shuffled and 1/4 ordered
CPU comparisons. Separately, `check0.sh` through `check2.sh` ran all
nine [setup cases](#p08-primary-key-setup) four times each, alternating
build order on fresh Lisp servers. The trial loaded before timing.
All plans matched and the driver's lookup and constraint checks passed.

| Setup | CPU wins | Median paired CPU change | Summed CPU change | Summed allocation change | Max peak / growth KiB before | Max peak / growth KiB after |
|---|---:|---:|---:|---:|---:|---:|
| Shuffled | 14/20 | −1.44% | −5.71% | +0.33% | 230,868 / 71,260 | 226,104 / 65,456 |
| Ordered | 6/16 | +1.79% | +3.74% | +0.01% | 188,672 / 28,992 | 189,164 / 28,572 |

Three pairs with slow int4, int8 and text baselines saved 1.65
seconds together, exceeding the net 1.64 seconds saved across all
20 shuffled pairs. Median paired CPU rose 0.41% on shuffled int8
and fell 2.70% on shuffled text.
Shuffled process write calls totaled 590,450 versus 590,560 and
process `wchar` totaled 22.32 GB in each arm. Ordered int4 and UUID lost all eight
comparisons. Discard the prototype. These diagnostics have no C
arm and leave Suite v1 unchanged.

## Compact WAL in reusable transaction buffers

Archive `pg-gapbatch.KtYDCz` starts at `e5c798f15a6`. Following
[XLogRecordAssemble](../backend/access/transam/xloginsert.c), omit
verified zero gaps from leaf images. The live trial kept full-size
recyclable staging vectors, wrote the used prefix to WAL and stored
the unused length in the spool header. After validation it restored
the pages in reverse order in the same vector. The existing contiguous
writer and cache admission could then use full images. The separate
`roundtrip.lisp` check compared 4,352 restored pages and offsets in
mixed records of one to sixteen pages.

The first baseline-first screen allowed all zero gaps larger than
the four-byte encoding overhead. Across the five shuffled setups
it saved 768 MB of WAL but raised summed allocation 10.42% and CPU
0.16%. The four ordered controls used 2.97% more CPU.

The second trial limited new gaps to those eligible for direct
checksum validation. Run `aligned0.sh` through `aligned2.sh` on
CPUs 6, 8 and 10. Alternate fresh baseline and live-loaded servers
over four pairs per [setup case](#p08-primary-key-setup). Plans
matched and constraint and prepared lookup checks passed. Changes
below are medians of paired differences as percentages of baseline.

| Setup | CPU wins | CPU | WAL bytes | Allocation | RSS growth |
|---|---:|---:|---:|---:|---:|
| Shuffled int4 | 2/4 | −0.27% | −28.86% | +0.81% | −3.99% |
| Shuffled int8 | 1/4 | +0.59% | −28.39% | +0.79% | +5.66% |
| Shuffled UUID | 4/4 | −7.86% | −28.08% | +0.90% | −4.51% |
| Shuffled varchar | 1/4 | +1.18% | −24.47% | +0.84% | +6.02% |
| Shuffled text | 2/4 | +2.01% | −23.28% | +0.90% | −10.36% |
| All ordered controls | 8/16 | +0.26% | −2.88% | +0.32% | −5.57% |

Shuffled WAL fell from 11.22 to 8.25 GB and process write calls
from 590,634 to 590,492. Summed CPU fell 0.70% on shuffled loads
and rose 2.65% on ordered controls. Maximum absolute peak / growth
in KiB was 230,532 / 70,908 before and 225,500 / 63,652 after.

In a separate instrumented pass over the five shuffled cases, the
reader returned new scratch pages on 24,082 of 43,238 calls with
all gaps and zero with eligible gaps. Relative to the baseline,
the latter saved 163 ms in record append including sealing, while
restoring images took 120 ms inside apply. Timings include wrapper
overhead. One profiling shard failed parsing counters and was
repeated with a signed parser. The archive retains the partial run.

Discard both prototypes. Smaller records alone did not consistently
reduce CPU on the two outstanding keys. These Lisp-only screens
do not establish recovery safety or change Suite v1.

## Walking INSERT assignments directly

The 12,000-row P11 int4 setup allocated 16.47 MB. Of that, 7.13 MB
was inside VALUES analysis. Each expression had a second reference
in a two-element target property list and an outer list cell. Removing
three conses per value saves about 1.73 MB across 36,003 values.
As in PostgreSQL's `transformInsertStmt` in `parser/analyze.c` and
the VALUES walk in `nodes/nodeFuncs.c`, the walkers can use the rows.
One macro visits indirect input cells in source order and then the
assignment rows. Rewriting changes the cells execution reads.
INSERT SELECT, conflict and RETURNING targets retain their own walks.

Against `af9a7c202a0`, profiled setup allocation fell from 16.47 to
14.75 MB for int4, 16.81 to 15.16 for int8, 20.52 to 18.75 for UUID
and 24.97 to 23.23 for varchar(127). The ten P04 controls covered plain heaps,
sparse and full expression indexes, several scalar widths and mixed
strings. After 10,000 warmup rows per case, each build inserted two
500-row batches per block, alternating first build for eight blocks.
Reversing startup and query order gave 160 paired blocks altogether.
Allocation fell in 159 (median −7.98%), CPU in 95 (−3.11%) and wall
time in 94 (−5.05%). Boolean CPU was about 2% higher in both orders.

The following are supplemental C comparisons. Suite v1 is unchanged.
CPU columns count passes at 3× and 2× respectively. Peak and maximum
growth above ready are in KiB. All RSS growth pairs passed 2×.

| Workload | Build | CPU medians | CPU pairs | C peak / growth | Lisp peak / growth |
|---|---|---|---|---|---|
| P10 | Parent | 64, 54 of 66 | 180, 151 of 198 | 27972 / 15188 | 165072 / 5420 |
| P10 | Direct | 66, 50 of 66 | 187, 141 of 198 | 28160 / 15192 | 165556 / 6460 |
| P11 | Parent | 28, 26 of 28 | 848, 807 of 868 | 25832 / 11372 | 163952 / 4328 |
| P11 | Direct | 28, 27 of 28 | 846, 751 of 868 | 25896 / 11372 | 164076 / 4888 |

P10 ran primary, width, work and holdout with allocation probes and
three samples each. Median paired allocation fell 3.95% for plain and
2.34% for FK inserts. CPU rose 3.5% and 3.7% respectively, with a 7.3%
increase on the unchanged cascade control. These runs show less 2×
headroom and do not establish a P10 CPU improvement.

P11 ran the 12 original jobs with 31 samples and no probes. Across
separate sweeps Lisp CPU rose 12.74% and C CPU rose 9.84% on median.
Interleaving parent and candidate on CPU 6 with identical query order
and alternating the first server did not reproduce that slowdown.
The candidate won 440/868 pairs with a median change of −0.44%.
Total server CPU rose from 970 to 979 ms including tails.

Separate diagnostic servers enabled SBCL GC logging before startup
collection. Checking log offsets around each query found collections
in three int4 queries on the parent. With smaller setups the int4
collections moved later and three int8 collections moved into measured
reads. RSS rose 1,436–1,756 KiB during these nine queries. Logging adds
substantial CPU cost. These traces show why setup allocation can move
spikes between phases, without identifying individual Suite v1 outliers.

Scripts, raw measurements, GC logs and checks are in
`../pg-ha-artifacts/pg-view-attribution.ZuAjJe`.

## Compact SQL tokens for multi-row inserts

The allocation profile of the 1,000-row varchar setup attributed 28.7%
of allocation samples to tokenization and 22.8% to token construction.
Like C's `process_integer_literal` in `src/backend/parser/scan.l`, the
scanner can represent nonnegative int4 literals directly. Here a fixnum
also holds the source character position. Punctuation uses a negative
payload. Larger positions and values keep their ordinary token objects.

On the 22 P10 child INSERT statements, five batches of 40 parses per
statement in each live SBCL server showed median CPU down 12.5% and
allocation down 26.4% against `2621ed8df5a`. Both decreased for all 22
cases. Integer parse allocation fell about 40%. Point, grouped expression
and join parse controls changed +2.6%, −3.4% and −0.6% in CPU, with
allocation down 2.5%, 5.5% and 8.2%.

The separate end-to-end comparison used foreign-key-performance.py
on core 9, three samples in each of primary, width, work and holdout.
Each group shared a server across cases. These are supplemental numbers.
Frozen Suite v1 still uses its own process isolation and scoreboard.

| Phase | CPU pairs within 3× C, parent → new | Median paired Lisp CPU change | Allocation change |
|---|---:|---:|---:|
| Plain INSERT | 63 → 65 of 66 | −4.6% | −12.2% |
| FK INSERT | 63 → 65 of 66 | −1.0% | −7.6% |
| Cascade | 63 → 63 of 66 | −3.3% | +0.6% |

Allocation fell in 132/132 inserts, median −10.6%. CPU fell in 85/132,
median −2.7%. Overall CPU pairs within 3× rose from 189 to 193 of 198,
and within 2× from 122 to 130. Both passed 65/66 phase medians at 3×.
The miss moved from interval_mixed_reverse insert (3.09×) to float8
cascade (3.15×). The largest individual miss was oid cascade at 14.80×.
All 198 RSS growth pairs passed 2× on both builds. Absolute Lisp/C peaks
in KiB were 165,144/28,036 before and 165,012/27,964 after.

The six 64 kB window checks that prompted profiling still passed 4/6
CPU medians. Individual CPU passes moved from 12 to 11 of 18, with
18/18 RSS growth pairs inside 2×. Absolute Lisp/C peaks in KiB moved
from 161,380/20,220 to 161,288/20,380. Nullable LEAD and varchar LAG
remained over budget. All three varchar samples on each build included
GC. The isolated parent query averaged 1.54 ms across 450 executions.

Archive `../pg-ha-artifacts/pg-text-path.fKXPB8` contains raw logs and
scripts. Use `report.py clean-parent clean-new` and `parse-report.py`.
The earlier `fixed-new` trial shared a compiler cache with a forced
reload in statement-statistics.py and recompiled during server startup.
The clean comparison ran both builds sequentially with warmed caches.

## P01 session DML scratch

The mixed serial allocation profile at `bfdff102cf6` included
`heapam-set-ctid-unlocked` in 3,285 of 15,700 samples. A traced
UPDATE moved the row between heap pages, ruling out PostgreSQL's
same-page [heap-only update](../backend/access/heap/heapam.c).
An in-memory trial routing singleton updates through the bulk publisher
increased allocation by 8.5% serially and 18.7% concurrently. It also
cost 1.4% and 3.8% CPU, so the scalar update path stays in place.

The [frontend loop](backend/tcop/postgres.lisp) now owns a small
[DML workspace](backend/access/transam/xact-relation-locks.lisp).
It can keep two unborrowed, retired 8 KiB pages and two empty WAL batch
maps of at most 64 slots each. Read-only sessions allocate the holder
and empty containers. Pages enter on retirement, including during abort.
Maps return only after successful cleanup.
INSERT, UPDATE, MERGE and COPY FROM bind the workspace to WAL
recycling. Nested overrides win. Plain DELETE serves as a control.
The maintenance journal remains local to each statement.

On CPU 9 five rounds switched functions in one server in new, parent,
parent, new order. Each batch loaded a fresh 2,048-row table and timed
768 transactions. CPU includes GC and all workers. Percent changes are
medians of individual paired changes. All 20 pairs allocated less.

| Clients | CPU ms before → after | CPU change | Faster pairs | Allocated MB before → after | Allocation change |
|---|---:|---:|---:|---:|---:|
| 1 | 368.09 → 372.92 | +0.47% | 4/10 | 37.15 → 30.00 | −19.22% |
| 4 | 298.05 → 290.69 | −2.50% | 6/10 | 37.26 → 30.70 | −17.89% |

Short holdouts showed a 10.78% CPU increase on indexed INSERT. GC ran
in six new batches and zero parent batches. Longer comparisons summed
eight fresh tables per batch, excluding setup. All eight indexed INSERT
pairs saw GC on both sides. Indexed INSERT changed +0.38% CPU with 4/8
wins, heap INSERT +2.89% with 3/8, UPDATE −1.56% with 6/8 and DELETE
+1.57% with 2/8. The shorter heap INSERT comparison measured −0.36%.
The repeatable gain is lower allocation on mixed writes.

Fresh C comparisons passed 6/9 CPU pairs at 3× and 9/9 RSS growth pairs at 2×.
UPDATE measured 2.47× median and 3.21× worst, DELETE 2.35× and 2.55×.
Serial mixed measured 2.99×, 3.93× and 4.21×. Before the final slot
rename and read-only declarations it measured 3.12×, 3.16× and 3.48×.
Maximum paired growth stayed below 0.18× with absolute peaks of
159,272 KiB Lisp and 19,676 KiB C. Suite v1 is unchanged.

The regression test models separate sessions, a borrowed predecessor,
abandoned publication and later reuse. Its first fixture forced all
pages to spill. The revised fixture admits four resident pages.
Local archive `pg-ha-artifacts/pg-commit-io.lkxg2W`.

## P01 unique checks on historical versions

An UPDATE that keeps a unique key can encounter older physical versions
of that key. Like [HeapTupleSatisfiesDirty](../backend/access/heap/heapam_visibility.c),
the [unique check](backend/executor/exec_insert.lisp) can classify these
from their headers. It reads both full XIDs from one page version,
skips invalid insertions and releases the page before checking transaction
status. It rechecks a deletion that may have committed between probes.
The caller still waits outside the write locks and retries the lookup.

Five updates to the same 512 of 2,048 rows produced 5,120 header probes.
Full tuple decodes fell from 17,408 to 12,288 and raw transaction status
reads from 40,226 to 24,866. On CPU 10 four blocks alternated new,
parent (`edb8ec45285`), parent, new on fresh tables. Times are medians
per arm. Changes are medians of eight paired differences per case.

| Five indexed updates | CPU ms before → after | CPU change | Allocation change |
|---|---:|---:|---:|
| 80-byte payload | 61.13 → 57.83 | −7.46% | −8.40% |
| After widening payload to 400 bytes | 96.66 → 82.02 | −17.91% | −12.27% |
| After rolling back an update | 72.75 → 65.43 | −10.38% | −7.69% |

CPU fell in 20/24 update pairs and allocation in 23/24. The 2,048-row
indexed insert control split 5/8 on CPU and allocated 0.64% more.
On CPU 9 mixed transaction CPU changed by −1.04% over 192 fresh serial
transactions, −0.97% over four passes and −0.80% over four passes with
four clients. The fresh case has no old versions to skip.

Three fresh C pairs per case on CPU 10 passed 11/12 CPU comparisons
at 3× and all 12 RSS growth comparisons at 2×. Indexed insert, UPDATE
and DELETE had median CPU ratios of 2.57×, 2.55× and 2.40×. Serial mixed
measured 2.94×, 3.35× and 2.95×. Absolute peaks reached 159,252 KiB
on Lisp and 19,484 KiB on C. Suite v1 is unchanged. Local archive
`../pg-ha-artifacts/pg-mixed-tx.3EkalX` includes the trace and raw pairs.

## P01 terminal status reuse during writes

Five updates of the same 512 keys on `a7ccd0be482` reached 2,243 plain
leaf slot searches and 26 packed rebuilds. In a separate profile including
setup, rebuilds accounted for 9 of 642 samples inclusive and CLOG reads
for 70. Like [TransactionLogFetch](../backend/access/transam/transam.c),
the [DML executor](backend/executor/exec_subplan_dml.lisp) can reuse
terminal transaction statuses. UPDATE, DELETE and MERGE share the existing
bounded full-XID cache across target scans and uniqueness probes. A wait
still requires fresh checks of any in-progress XID. Allocating a vector on
the heap cost 11% extra allocation on fresh mixed transactions, so the
statement uses a dynamic-extent vector when no enclosing cache exists.

Same workload and pairing as above. The trace counts raw CLOG status reads
separately. CPU and allocation changes are medians of paired changes.

| Five updates | Raw reads before → after | CPU change | Allocation change | Faster pairs |
|---|---:|---:|---:|---:|
| Standard | 24,866 → 100 | −14.85% | +0.20% | 8/8 |
| After rollback | 35,570 → 105 | −14.85% | +0.12% | 8/8 |
| Wide | 51,664 → 105 | +3.88% | +3.12% | 4/8 |
| Wide, alternating block order | Same trace | −17.68% | +0.15% | 15/16 |

On wide rows the parent alternated between 83–96 and 59–65 ms within
each block. A separate sensitivity check alternated new-first and
parent-first blocks. The indexed insert control changed by +0.53% CPU
and by −1.37% over 24 additional pairs. Mixed transaction CPU changed
by +0.20% serially, −5.50% with four clients and −3.12% on fresh serial
transactions. Allocation changed by −0.32%, −2.52% and −0.28%.

The supplemental C comparison passed 8/12 CPU pairs at 3× and 12/12
RSS growth pairs at 2×. Median CPU ratios were 2.99× for indexed insert,
2.91× for UPDATE, 2.32× for DELETE and 3.18× for serial mixed. All three
serial mixed samples missed and indexed insert reached 3.53× once.
Absolute peaks were 159,092 KiB for Lisp and 19,612 KiB for C.
Local archive `../pg-ha-artifacts/pg-packed-maintenance.QxjpvT` contains
the profiles, raw comparisons and checks. Suite v1 is unchanged.

## P01 statement analysis cleanup

The serial mixed profile in `../pg-ha-artifacts/pg-mixed-wal.YCJs7v`
attributed 432 of 8,074 allocation samples to clearing analysis frames.
The [analyzer](backend/parser/analyze.lisp) used separate identity tables
for queries and scopes, even on single-level statements. It now allocates
one shared table on the first child query or parent link. A parentless
scope only needs its frame cleared. A regression test follows cyclic
query and scope links and checks the other arm of a set operation.

Four blocks of four batches alternated which arm ran first and last.
Mixed and bulk writes used a fresh 2,048-row table per batch. Reads reused
one table per workload and the view queries shared a single fixture.
The same server switched cleanup functions against
`1958c71ea46`. Each change is the median of eight paired differences.
Mixed transactions ran on CPU 9 and the read controls on CPU 10.

| Batch | CPU change | Allocation change | Lower allocation |
|---|---:|---:|---:|
| 192 serial transactions | −2.83% | −1.33% | 5/8 |
| 768 serial transactions | +0.62% | −3.01% | 8/8 |
| 768 transactions, four clients | −1.72% | −4.23% | 6/8 |
| 384 point reads | −5.11% | −4.39% | 8/8 |
| 192 composite ranges | +1.43% | −2.78% | 8/8 |
| 192 aggregate scans | −0.87% | −1.91% | 7/8 |

Across the five int4 view controls, allocation fell in 31/40 pairs and
median CPU changes ranged from −5.62% to +4.01%. The four bulk write
controls all had lower median paired CPU and allocation within 0.3%.
The most consistent improvement was allocation on repeated reads.

Supplemental C comparisons passed 10/12 CPU at 3× and 12/12 RSS growth
at 2×. Median CPU ratios were 2.46× indexed insert, 2.51× DELETE,
2.84× UPDATE and 2.76× serial mixed. UPDATE reached 3.08× once and
serial mixed reached 3.44× once. Absolute RSS peaked at 159,508 KiB
on Lisp and 19,548 KiB on C. Suite v1 is unchanged. Local archive
`../pg-ha-artifacts/pg-analysis-cleanup.YAPeaG` includes the comparisons.

## P01 simple query response buffering

The [C destination](../backend/tcop/dest.c) flushes at ReadyForQuery.
The [normal query handler](backend/tcop/postgres.lisp) can now leave
RowDescription, small SELECT rows and CommandComplete in the socket
buffer until that boundary. A blocking SELECT can therefore delay the
first visible frame. Errors, notices and COPY handshakes still flush.
This first change retained earlier delivery for multi-statement queries.
[Batched replies](BENCHMARKING-diagnostics.md#p01-buffering-batched-replies)
later extended buffering to those queries. Reload drain prefixes still
flush separately. A trace of ten serial transactions showed 100 → 40
socket writes, one per command after the change.

On CPU 9 each pair switched between the parent (`8738517e106`) and new
functions on one server with fresh 2,048-row tables. Four rounds ran
new, parent, parent, new. Changes are median paired differences relative
to the parent. Each mixed batch executed four passes of 192 transactions.
Each read batch executed 1,536 queries.

| Workload | Clients | CPU | Lower CPU | Allocated bytes |
|---|---:|---:|---:|---:|
| Mixed | 1 | −1.41% | 6/8 | +0.04% |
| Mixed | 4 | −3.00% | 7/8 | +0.07% |
| Indexed reads | 1 | −6.98% | 8/8 | −0.02% |
| Indexed reads | 4 | −2.79% | 5/8 | −0.92% |

An earlier trial enabled buffering in the executor. Over 192 transactions
CPU fell 3.11% serially and 5.43% with four clients. Short holdouts had
mixed results. Serial point reads improved 8.34%, four-client reads cost
4.53% more, scan improved 2.47% and COPY OUT improved 6.41%. The final
binding lives in the wire handler so standalone executor callers keep
their flush behavior.

Fresh C comparisons passed 16/18 CPU and 18/18 RSS growth checks at 3×.
Scan, point reads, COPY OUT, UPDATE and DELETE passed all three pairs
each. Serial mixed CPU measured 3.15×, 3.54× and 2.89×. Absolute peaks
were 189,944 KiB Lisp and 19,488 KiB C. The largest paired growth ratio
was 0.19×. C CPU varied from 24.41 to 29.65 ms on mixed transactions,
so use the paired parent comparison to estimate the change. These
supplemental checks leave Suite v1 unchanged.

The first wire script expected no second RowDescription for
`select 1; select 1/0`. Both versions sent it before the error.
All eight parent and candidate traces matched, including a partial
result followed by division by zero, transaction status and subsequent
queries. See `pg-ha-artifacts/pg-mixed-profile.ajG2Kj`.

## P01 WAL control image

On top of `01dfda2218f`, the control encoder uses the existing decimal
byte writer and computes CRC32C over the output prefix in place. Metadata
checks walk the property list directly. Atomic replacement, sync and
publication order are unchanged. All 480 comparisons against the parent
encoder matched byte for byte and decoded successfully. They cover
checkpoint copies, combinations of optional fields and integer boundaries.

The same server alternated new, parent, parent, new on 2,048-row tables.
Changes below are medians of paired differences relative to the parent.
The short trial preceded the explicit count check for duplicate resource
fields. The longer trial used the final validator. Every long pair saved
allocation, and seven of ten pairs per mode used less CPU.

| Clients | Transactions | Pairs | CPU | Allocated bytes |
|---:|---:|---:|---:|---:|
| 1 | 192 | 12 | −0.27% | −7.42% |
| 4 | 192 | 12 | +0.26% | −7.44% |
| 1 | 768 | 10 | −2.02% | −6.35% |
| 4 | 768 | 10 | −1.66% | −7.35% |

Fresh C comparisons passed 6/9 CPU and 9/9 RSS growth checks at 3×.
UPDATE and DELETE passed all three each, with median CPU ratios of
2.83× and 2.30×. Serial mixed CPU still missed at 3.61×, 4.00× and
3.93×. Peak RSS was 160,348 KiB for Lisp and 19,536 KiB for C. The
largest paired growth ratio above ready was 0.38×. These supplemental
measurements leave Suite v1 unchanged. See `pg-ha-artifacts/pg-control-image.T1CQfo`.

A separate statement-local transaction status cache trial recorded one
read per terminal XID on the indexed UPDATE trace, down from five or
seven in `pg-ha-artifacts/pg-command-cpu.IdMxv0/hxcount.log`. Over
768 transactions, serial CPU fell 0.91% and four-client CPU rose 1.03%.
Allocation was flat. The trial remains outside the tree in
`pg-ha-artifacts/pg-dml-visibility.7TuQCM`.

### Reusing control fields between flushes

On `196e0ae2bd6`, WAL commit accounted for 151 of 672 mixed serial CPU
samples and saving control fields for 683 of 8,074 allocation samples.
The [control writer](backend/storage/wal-control.lisp) can reuse validated
fields after the LSNs and the names for atomic replacement. Reuse requires
the primary WAL lock, same data directory, checkpoint, snapshot, timelines,
metadata and timestamp. The new durable position must cover the validated
one. Each flush still packs both current LSNs, recomputes the CRC, writes
and syncs a fresh file, renames it and syncs the directory. Physical image
contexts resolve paths on every write. **Restart the Lisp image** for the
new transaction buffer slot. Disk bytes are unchanged. All 480 encoder
comparisons against the parent matched and decoded.

On CPU 9 the same server switched control-save functions on fresh
2,048-row tables. The parent arm used the parent encoder and the running
server's generic atomic writer. In `kcfab` four blocks ran new, parent,
parent, new.
The final run (`kcverify`) alternated block order after inlining writer
preparation to avoid a one-use closure on other atomic writes. Cells show
median paired changes in process CPU and allocation. Each run improved CPU
in 22/24 pairs. The earlier `kcab` trial reused fields alone and saved
under 1% CPU across the three workloads.

| Mixed workload | First CPU | First allocation | Final CPU | Final allocation |
|---|---:|---:|---:|---:|
| 192 serial transactions | −3.38% | −5.43% | −3.21% | −6.53% |
| 768 serial transactions | −3.36% | −6.20% | −5.13% | −6.00% |
| 768 transactions, four clients | −2.67% | −5.42% | −3.24% | −5.67% |

Bulk controls on CPU 10 were less consistent. Indexed insert and rollback
changed +0.15% and −1.65% CPU in the final run. Standard and wide updates
rose 10.48% and 7.84% over eight pairs. Standard updates also rose 4.35%
initially and 2.33% over 16 more pairs. A timed check over 16 pairs per
case measured −2.21% and −0.73% overall. Median CPU inside control saves
fell from 353 to 277 µs and 423 to 298 µs per five updates respectively.
The highest observed total in control saves was 590 µs. The several-ms
variation in bulk updates remains unexplained.

Before inlining, fresh supplemental C pairs passed 9/12 CPU at 3× and
12/12 RSS growth at 2×. Median CPU ratios were 2.68× indexed insert,
2.78× UPDATE, 2.15× DELETE and 3.33× serial mixed. All three serial
mixed pairs exceeded 3×. Absolute peaks reached 159,344 KiB Lisp and
19,420 KiB C. Suite v1 is unchanged. The local archive
`../pg-ha-artifacts/pg-mixed-wal.YCJs7v` includes the trace and checks.

## P01 synchronous WAL admission

On `ab480eaee4c`, six serial batches of 192 transactions on fresh
2,048-row tables gave the following median CPU totals in ms. The client
sampled the C backend and Lisp server process clocks around each command.

| Command | C | Lisp |
|---|---:|---:|
| BEGIN | 2.26 | 6.03 |
| SELECT | 8.49 | 19.22 |
| UPDATE | 8.97 | 31.49 |
| COMMIT | 3.95 | 30.56 |

[C commit](../backend/access/transam/xact.c) decides whether it must
flush before reporting success. The [Lisp publisher](backend/storage/wal-transaction-publication.lisp)
now skips estimating retained resources when a synchronous transaction
has no predecessors. With queued work, the estimate still determines
whether older publications must drain before insertion. Every owner
retains its actual resource counts. Only asynchronous requests need to
compare them against the estimate after preparation.

BAAB blocks in one server switched admission functions while keeping the
same commit caller and fresh tables. Each longer batch repeated the same
workload four times on its table. CPU includes GC and all worker threads.

| Transactions | Clients | Median CPU ms | Faster pairs | Allocated MB |
|---:|---:|---:|---:|---:|
| 192 | 1 | 93.70 → 92.18 | 10/14 | 10.65 → 9.79 |
| 192 | 4 | 79.46 → 78.34 | 9/14 | 10.93 → 10.07 |
| 768 | 1 | 374.90 → 363.35 | 7/10 | 43.61 → 40.22 |
| 768 | 4 | 337.67 → 326.96 | 7/10 | 44.15 → 40.65 |

The earlier empty-queue change alone raised short four-client median CPU
3.1%. The final version also skips the pressure check after preparation for every
explicitly synchronous commit. Its allocation reduction was about 8%.
Across ten pairs per bulk holdout, UPDATE rose 4.74 → 4.82 ms, DELETE
1.272 → 1.275 ms and heap INSERT 8.45 → 8.48 ms. Indexed INSERT fell
17.39 → 16.02 ms, with median GC CPU falling from 0.66 ms to zero.

Fresh C comparisons passed 5/9 CPU pairs. UPDATE and DELETE median paired ratios
were 2.91× and 2.35×. Serial mixed CPU still missed at 3.59×, 3.73×
and 4.19×. Median Lisp CPU fell from 96.20 to 92.37 ms across runs while
C fell from 28.27 to 24.25 ms. All nine RSS growth ratios stayed below
0.32×. Absolute peaks reached 160,108 KiB Lisp and 19,360 KiB C.
The local archive `../pg-ha-artifacts/pg-command-cpu.IdMxv0` contains
scripts, raw observations, profiles and checks. Suite v1 is unchanged.
An additional writer flush fault test failed on both `eef411fde17` and
`ab480eaee4c`. The shutdown callback ran before the writer stored its failure.

### Background writer failure ordering

The [writer](backend/postmaster/walwriter.lisp) runs each background
cycle under reload exclusion. An append, flush or publication failure
poisons WAL immediately. The writer propagates the original condition
out of the cycle, releases the WAL and reload locks, records its failed
state and then requests shutdown. Foreground publishers keep their
existing failure handling.

The [lifecycle test](t/rove/wal-writer-lifecycle-tests.lisp) injects a
policy flush error and checks that shutdown sees the same condition
exactly once with neither lock held. [Live writer checks](t/wal-writer.py)
inject errors before and after the flush and verify which rows survive
restart. Evidence is in `../pg-ha-artifacts/pg-writer-fence.Q4LcCx`.

## P01 WAL page buffers

On `7a339349ec3`, 79 of 261 mixed transaction CPU samples included WAL
commit. Allocation profiles identified both the contiguous record copy
and an 8 KiB apply workspace. Like [C WAL insertion](../backend/access/transam/xlog.c),
the [primary writer](backend/storage/wal-output.lisp) can assemble one
contiguous record. It reserves 32 bytes before the payload, fills the
header and checksum in place, then reuses that space for spool metadata.
The publication pressure estimate includes that reservation. Scalar apply
borrows a private page from the bounded retirement pool through the last
write. **Restart the Lisp image for this change.** A live image may still
own queued spools with the previous layout. WAL bytes on disk are unchanged.

An initial split write reduced allocation but raised median CPU by 3–4%.
The single-write implementation kept the allocation savings. One-process
comparisons and separate builds disagreed on serial timing. In particular,
serial wall time rose 9–13% in two comparisons and fell 12% in another.
The slowdown also affected BEGIN and SELECT. To account for variation
across launches, both revisions were compiled the same way, with servers
on CPU 9 and the client on CPU 11. Six fresh server pairs alternated
launch and execution order. Each ran one ABBA or BAAB block per workload
on fresh 2,048-row tables, checking count and sum after every batch.

| Median over 12 pairs | Server CPU ms | Wall ms | Allocated MB |
|---|---:|---:|---:|
| 192 serial transactions | 90.42 → 91.08 | 224.91 → 218.36 | 16.86 → 10.54 |
| 192 transactions, four clients | 75.57 → 76.06 | 98.57 → 95.70 | 14.13 → 10.94 |
| UPDATE | 4.78 → 4.78 | 5.28 → 5.24 | 2.52 → 2.55 |
| DELETE | 1.19 → 1.22 | 1.62 → 1.60 | 0.46 → 0.43 |
| Indexed INSERT | 16.91 → 18.70 | 21.62 → 23.98 | 9.28 → 8.68 |
| Heap INSERT | 8.62 → 8.43 | 12.81 → 12.63 | 6.57 → 6.22 |

The short indexed INSERT regression occurred after other workloads, with
GC in five of six first candidate batches. Running indexed INSERT alone
for eight blocks per server pair gave 58/96 faster pairs, median CPU
16.21 → 15.87 ms and total CPU 1,718 → 1,684 ms including GC. The
repeatable gain is mixed allocation, down 37% serially and 23% concurrently.
There is no clear mixed CPU win.

Fresh C comparisons gave serial ratios of 3.57×, 3.40× and 2.84×.
UPDATE and DELETE medians were 3.04× and 2.45×. Five of nine CPU pairs
met 3×. All nine RSS growth ratios were below 0.34×. Absolute peaks
reached 160,300 KiB on Lisp and 19,356 KiB on C. The local archive
`../pg-ha-artifacts/pg-mixed-tx.963NDe` includes the trials, failures
before the pressure and fixture fixes, and recovery logs. These P01
diagnostics leave Suite v1 unchanged.

## P01 inline character counts

Following PostgreSQL's [text_length](../backend/utils/adt/varlena.c),
the [heap reader](backend/access/heap/heap_varlena.lisp) can count UTF-8
characters directly in plain or decompressed bytes. The
[planner](backend/executor/exec_plan_access.lisp) requires exclusive
use of the column by native character counts. A filter that reads the
text, a substring or a simultaneous byte count keeps full decoding.
External values continue to stream through TOAST.

Four alternating blocks on CPU 9 disabled and enabled character-count
admission in one server. Each batch ran six sums of payload length over
32 rows. Changes are medians of eight paired percentages per input.
Allocation fell in all 32 pairs.

| Input | CPU ms before → after | CPU change | Faster pairs | Allocation change | Fresh CPU / C |
|---|---:|---:|---:|---:|---:|
| Mixed Unicode | 16.11 → 7.50 | −57.49% | 8/8 | −56.16% | 1.19–1.23× |
| Accented Latin | 12.46 → 5.56 | −57.26% | 8/8 | −74.52% | 1.02–1.16× |
| ASCII | 4.03 → 3.31 | −17.65% | 6/8 | −48.71% | 0.47–0.54× |
| 81,000-byte Unicode | 26.29 → 9.70 | −61.09% | 8/8 | −56.40% | 0.76–0.81× |

All 12 fresh C pairs met 2× CPU and RSS growth. The largest Unicode
input grew 3,692–4,028 KiB above ready on Lisp against 3,324–3,580
KiB on C. Across the four inputs absolute peaks reached 163,304 KiB
on Lisp and 18,104 KiB on C. All 36 text and varchar SQL comparisons
matched C. These diagnostics are separate from Suite v1.

Controls passed 11/12 CPU and 12/12 RSS growth comparisons at 3×.
Median CPU ratios were 2.00× for P01 TOAST, 2.85× for P02 rows-only
scan and 2.76× indexed or 2.65× sequential for P03 composite range.
The indexed pair at 3.14× had the lowest CPU time on both engines.
Control peaks reached 164,568 KiB on Lisp and 29,808 KiB on C.

## P01 compact payload decoding

The [heap reader](backend/access/heap/heap_varlena.lisp) uses the existing
[compact decoder](backend/libpq/pqcomm.lisp) for decompressed and
detoasted text, varchar and JSON. ASCII values occupy base strings.
Larger multibyte spans now use the same exact-size allocation as short
ones. Above 65,535 bytes the decoder validates the span before allocating
or touching a reusable string. SBCL still reports decoding errors.

On CPU 9 with `7e03e276748` as parent, four alternating blocks measured
six character-count queries over 32 rows per batch. These supplemental
checks use repeated strings that compress to inline values. Each row
below won all eight CPU and allocation pairs. Changes are medians of
individual paired percentages.

| Input | CPU change | Allocation change | Median MB before → after | CPU / C |
|---|---:|---:|---:|---:|
| Mixed Unicode | −70.69% | −66.65% | 75.34 → 25.13 | 2.15–2.45× |
| Accented Latin | −76.19% | −63.23% | 79.72 → 29.32 | 1.42–1.52× |
| ASCII | −53.36% | −58.96% | 28.99 → 11.89 | 1.05–1.41× |
| 81,000-byte Unicode | −65.38% | −57.92% | 86.99 → 36.62 | 2.40–2.55× |

Fresh C comparisons used three samples per input and checked the full
values after timing. All 12 CPU pairs met 3×. Nine RSS growth pairs met
3×. The 81,000-byte case grew 11,116–11,364 KiB above ready on Lisp,
3.16–3.42× C. The timed scans added 7,076–7,132 KiB to the setup peak.
Absolute peaks reached 170,112 KiB on Lisp and 17,896 KiB on C.

Insert and full-value projection reduced median paired CPU by 25% on
repeated Unicode and 4.34% on partially compressible text. The random
bytea control fell 4.97%. The original P01 TOAST diagnostic cost 3.92%
more CPU (two wins in ten pairs) and passed all three fresh C comparisons at
1.69–1.93×. A separate trace found zero heap text payload decodes and
zero multibyte span decodes in that diagnostic. The same probes recorded
188 and 177 calls during the SQL controls, respectively. All 36 values
matched C and Python for both lengths, two substrings and full output.
Four large JSON and varchar pairs also matched. Local archive
`../pg-ha-artifacts/pg-inline-count.zJUaem` contains `ilabfinal`,
`ilabhold`, `ilabtoast`, `ilcomp`, `ilref` and `ilprobe`.

## P01 TOAST character counts

The [C text length function](../backend/utils/adt/varlena.c) counts
characters for multibyte encodings. The [Lisp reader](backend/catalog/catalog-toast.lisp)
streams the value under the parent snapshot. A specialized octet vector
already guarantees the element type. For counts, a complete ASCII chunk
contributes its byte length if the previous chunk ended on a character
boundary. The existing UTF-8 decoder still handles other chunks,
compressed bytes and slices. The reader keeps checking index identity,
sequence, size, interrupts and the final character boundary.

On CPU 9 with `b83e7f346cd` as parent, five alternating blocks switched
the old and new readers in one server. Each batch inserted 32 deterministic
hexadecimal strings on a fresh table and counted characters three times.
Median CPU fell from 20.45 to 14.76 ms. The median paired change was
−29.74%, with nine wins in ten pairs. Allocation stayed near 4.69 MB.
Three fresh C pairs measured 1.82–1.86× CPU and 0.103–0.109× RSS growth.
Lisp grew 404 KiB above ready in every pair. Absolute peaks reached
159,232 KiB for Lisp and 18,376 KiB for C.

Six pairs per holdout measured six counts over 32 rows per batch.

| Input | Median paired CPU change | CPU wins |
|---|---:|---:|
| Random hexadecimal text | −83.91% | 6/6 |
| Multibyte characters among ASCII chunks | −59.62% | 6/6 |
| Random CJK characters | −23.62% | 6/6 |
| Repetitive compressed Unicode | +2.09% | 2/6 |

Compressed Unicode still allocated 75.44 MB per batch. The allocation
profile in `ikalloc.log` traced 82.6% of samples to UTF-8 string creation
and 16.5% to decompressing inline data. This control uses the ordinary
heap decoder. Insert and full-value projection controls
changed by −11.95% for repeated Unicode, +0.05% for random bytea and
−10.69% for partially compressible text. The earlier compressor trials
had mixed results across holdouts and stayed outside the tree.

Local archive `../pg-ha-artifacts/pg-toast-history.5KBbbR` contains
`ikabtoast`, `ikablength`, `ikabhold` and `ikref`. SQL checks against C
and Python covered 32 values each for length, byte count, two substrings
and full projection. The physical regression places a full ASCII chunk
between a UTF-8 lead byte and a continuation and requires a decoding error.

## P01 TOAST compression

On `fa647049524`, PGLZ accounted for 27.5% of CPU samples. In the
40-batch profile, median CPU was 28.02 ms including 2.60 ms for the
length query after 32 inserts. Each compression attempt allocated a
65,536-entry history table. [C PGLZ](../common/pg_lzcompress.c) reuses
process-local history. The [Lisp encoder](backend/utils/adt/pglz.lisp)
keeps at most one idle table across SQL workers, about 512 KiB on a
64-bit build. A concurrent caller can allocate a private table. The
encoder resets history before use and grows a separate octet buffer
only as needed. The match choices and rejection thresholds are unchanged.

Five ABBA blocks on CPU 9 switched compressors in one server and used
fresh tables. Each P01 batch inserted 32 deterministic hexadecimal text
values and ran the length query three times. Holdouts used three ABBA
blocks each and compared all 32 returned payloads with the inputs.

| Workload | Median CPU ms before → after | Allocated MB before → after | CPU wins |
|---|---:|---:|---:|
| P01 TOAST | 29.33 → 21.19 | 23.80 → 6.72 | 10/10 |
| Repeated Unicode text | 18.78 → 12.93 | 25.95 → 9.40 | 6/6 |
| Random bytea | 25.32 → 21.86 | 26.02 → 9.35 | 6/6 |
| Partially compressible text | 43.65 → 22.27 | 46.68 → 13.10 | 6/6 |

With fresh servers the median CPU ratio fell from 4.28× to 2.88× C.
The three new pairs were 2.72×, 2.88× and 3.13×. Median RSS growth fell
from 12,280 KiB to 404 KiB, with new ratios of 0.105×, 0.109× and
0.239× C. Absolute peaks were 171,064 → 159,792 KiB on Lisp and
18,308 → 18,292 KiB on C. Suite v1 is unchanged.

The old and new encoders agreed on 528 streams and 656 rejections.
The check used both ordinary vectors and displaced inputs with fill
pointers. Eight synchronized threads also matched 800 reference streams.
Local archive `../pg-ha-artifacts/pg-toast.c0N2LP` contains the profiles,
measurements, codec comparisons and test logs.

## P01 unique key updates and deletes

The [mixed serial diagnostic](workload-reference.csv) used 7.46× C CPU.
Across ten consecutive batches on one table, 436 of 682 CPU samples
included heap page scans. Each transaction selected one row by key and
then scanned the table to update it.

The [DML executor](backend/executor/exec_joined_dml.lisp) can probe a
valid, ready, live unique index for a single column equality after write
admission. It releases the B-tree lease before mutation, checks visibility
and rechecks the predicate on the fetched row. Multiple visible candidates
send the statement through the ordinary heap scan before any row changes.
The [C executor](../backend/executor/nodeModifyTable.c) likewise separates
finding the target from rechecking a concurrently replaced row.

Four BAAB rounds on CPU 9 compared the previous and current candidate
selection functions in one server. Each batch loaded a fresh 2,048-row
table before timing 192 transactions. All eight CPU pairs improved in
each workload. The Linux process CPU clock includes short-lived workers.
The earlier trial's per-thread CPU sums missed exiting workers and are
unsuitable for the concurrent comparison.

| Median per batch | Serial before | Serial after | Four clients before | Four clients after |
| --- | ---: | ---: | ---: | ---: |
| CPU ms | 189.92 | 90.81 | 181.95 | 79.47 |
| Wall ms | 344.02 | 237.74 | 222.18 | 119.47 |
| Allocation MB | 37.43 | 16.96 | 34.86 | 14.44 |
| GC CPU ms | 3.55 | 1.63 | 3.79 | 3.47 |

Fresh serial CPU ratios were 3.70×, 4.07× and 3.78× C. The separate
multirow UPDATE and DELETE controls had medians of 2.85× and 2.53×.
One UPDATE reached 3.10×. All nine RSS growth ratios were below 0.32×.
Absolute peaks were 160,072 KiB Lisp and 19,416 KiB C. These diagnostics
leave Suite v1 unchanged.

The [concurrency test](t/update-concurrency.sh) checks a waiting DELETE
with RETURNING after a concurrent key change. The joined DML resource
test now checks the nested loop and named inner index on separate plan
lines. Its previous assertion required both on one line. The strict
build, 2,412 Rove tests and 1,177 legacy checks passed, along with DML,
TOAST, vacuum, index DDL and foreign key concurrency checks. Local archive
`../pg-ha-artifacts/pg-mixed-tx.DMSgUI` includes the profile, paired
measurements, C comparisons and immediate restart check for prepared
key changes, stale entries, partial indexes, savepoints and TOAST.

## Reusing checked B-tree leaves

Batch uniqueness probes can identify several consecutive keys on one
leaf. While holding the same writer lock, validate its items once and
insert into the private page in input order. Search each slot again
because earlier keys can move line pointers. Stop before a posting
overlap or a full page and let scalar insertion handle it. Record every
mutation even though the run writes one page.

The local archive `../pg-ha-artifacts/pg-leaf-run.N8ILBn` compares the
batch loop from `3415f1d25fe` with this change. Separate instrumented
runs of the P01 indexed UPDATE showed 532 then 220 leaf validations.
Both made 20 packed rebuild attempts. In four ABBA rounds on CPU 6,
all eight UPDATE pairs improved. Median CPU fell from 5.23 to 4.69 ms
and wall time from 5.72 to 5.14 ms. Median allocation increased from
2.39 to 2.43 MB. Median GC CPU was zero for both. Concurrent and serial
mixed CPU medians changed by less than 0.4%.

The three fresh UPDATE pairs on CPU 9 used 2.94×, 2.92× and 2.75× C CPU.
Peak growth above ready was 40–304 KiB for Lisp and 3,788–3,852 KiB for
C. Absolute peaks were 159,036 KiB and 18,188 KiB respectively. This
diagnostic does not change the Suite v1 score.

The P10 control covered all 66 phases including holdouts. All 198
observations met 3× CPU and 2× RSS growth. At 2× CPU, 187 observations
and 63 phase medians passed. Absolute peaks were 159,176 KiB for Lisp
and 21,180 KiB for C. The storage test compares scalar and batched page
contents and mutation counts through splits, repeats and reversed keys.

## Batching indexed UPDATE by heap page

Simple integer updates can group up to 64 rows from one page. Under
the index and heap writer locks, validate the original versions and
unique keys before inserting successors. As in PostgreSQL's
[`heap_update`](../backend/access/heap/heapam.c), link each old tuple to
its replacement when setting xmax. Refresh the page first if insertion
could have moved its tuples. Conflicts before publication return to
scalar execution in scan order. Failures after publication starts abort.
Compressed and external rows bypass the queue.

The local archive `../pg-ha-artifacts/pg-update-batch.ZbL7kF` compares
the old executor from `0cb2504f3a5` with batching in four ABBA rounds on
the same server. Each UPDATE changed 512 of 2,048 freshly loaded rows.
An early version more than doubled mixed-workload allocation by losing
the equality prefilter. Preserving that path restored the mixed controls.
In `hdtrial.log`, CPU improved in all eight pairs. Median CPU fell from
12.67 to 5.18 ms, allocation from 4.10 to 2.37 MB and wall time from 13.28 to
5.66 ms. Median GC CPU was zero for both. Concurrent and serial mixed CPU
medians changed by less than 0.2%.

After adding the compressed-row guard, `hdverified.log` showed eight
UPDATE wins again. Median CPU fell from 12.03 to 5.23 ms and allocation
from 4.11 to 2.36 MB. The separate three-server memory diagnostic recorded
2.58 MB median UPDATE allocation. Serial mixed CPU fell 0.4%, but concurrent
mixed CPU rose from 183.48 to 187.60 ms with all eight pairs slower.
Reversing the order on CPU 9 in `hdmixed.log` gave 180.13 to 181.93 ms
with seven of 16 pairs faster. Allow for a small concurrent CPU cost.
Mixed allocation stayed within 1% in both runs.

The three fresh Lisp/C CPU ratios in `hdref.log` were 3.02×, 3.03× and
3.01×. All missed the target. Growth above ready was 40 KiB for Lisp
and 3,728–4,112 KiB for C. Absolute peaks were 158,740 and 18,364 KiB.
The P10 control had 66/66 CPU medians within 3× and 63 within 2×.
Of 198 observations, 197 met 3× CPU, 184 met 2× CPU and all met 2×
RSS growth. The int4 insert reached 3.08× once with a 1.33× median.
These diagnostics precede the compressed-row guard and leave Suite v1
unchanged.

The live observer in `hdvalidatewire.log` counted all 512 replacements
with a primary and secondary index. Results matched C after savepoint
rollback and immediate restart. The fixture uses a literal because the
first attempt called an unsupported SQL `repeat` overload.

## Preparing the visibility fork path for DML

After target admission, DML on Linux can reuse the native pathname that
INSERT SELECT already prepared. Each lookup still checks WAL and tests for
a missing file on a storage miss. A different relation or data directory
uses normal storage lookup. A live observer in `hcwire.log` verified that
the P01 UPDATE used one matching probe for all its visibility clears.
The storage test checks a different target with a persisted visibility map
as well as same-target creation after a miss.

The local archive `../pg-ha-artifacts/pg-visibility-path.E7rRmG` uses the
same workloads and ABBA method as the retired-page trials below. Against
`5a2a600adcd`, the indexed UPDATE improved in all eight CPU pairs. Median
CPU fell from 16.84 to 12.32 ms, wall time from 17.46 to 12.91 ms and
allocation from 5.72 to 4.07 MB. Median GC CPU was zero for both. In the
80-table profile, visibility clears fell from 37% to 15% of CPU samples.

Mixed serial CPU went from 204.73 to 202.69 ms. Concurrent CPU rose from
180 to 190 ms at 10 ms resolution. A separate eight-round ABBA check on
CPU 9 used the server process CPU clock to include short-lived workers
at higher resolution. The medians were 196.78 and 191.40 ms, with eight
of 16 pairs faster. Neither mixed workload showed a consistent CPU change.

The three fresh UPDATE comparisons in `hcref.log` used 7.19–11.17× C CPU
with a median of 7.53×. Growth above ready stayed below 0.011× C. Absolute
peaks were 158,840 KiB Lisp and 18,528 KiB C.
The complete P01 memory diagnostic recorded 4.28 MB median UPDATE
allocation over three fresh servers. All 198 P10 observations met 3× CPU
and 186 met 2×. All met 2× RSS growth, with a maximum ratio of 0.026×
and absolute peaks of 159,040 KiB Lisp and 20,988 KiB C. These are
targeted comparisons outside the full Suite v1 score.

## Reusing retired pages during indexed updates

PostgreSQL's [heap_update](../backend/access/heap/heapam.c) sets xmax
and the successor TID on the locked old buffer. Here each edit publishes
a private page. The shared DML statement scope now keeps INSERT's two
retired buffers and empty WAL batch maps available to UPDATE, MERGE and
COPY FROM. Both header edits surrender their private copy after saving
scalar undo fields. The WAL retirement check excludes pages still borrowed
by scans. The change leaves publication and visibility-map ordering intact.

The local archive `../pg-ha-artifacts/pg-probe-cost.su0gfW` contains the
profiles, scripts and raw logs. Buffer reads accounted for 56% of the
allocation samples in the P01 indexed UPDATE. For `hbtrial.log`, compare
the functions from `972f9014d11` with the new ones on CPU 6 in four ABBA
rounds per workload. Each trial starts with a freshly populated table and
checks every ID and group after timing. Medians include GC. Concurrent
mixed CPU uses process ticks because workers exit before the final
per-thread sample. The earlier exploration in `hbab.log` missed those
workers and its concurrent CPU readings are invalid.

| P01 workload | CPU ms | Wall ms | Allocated MB | GC CPU ms |
|---|---|---|---|---|
| UPDATE 512 of 2,048 rows | 20.15 → 16.45 | 20.89 → 17.08 | 23.90 → 5.71 | 2.02 → 0.00 |
| Mixed concurrent | 190 → 190 | 226.49 → 224.36 | 38.19 → 34.74 | 3.22 → 2.67 |
| Mixed serial | 202.88 → 202.42 | 340.41 → 335.95 | 39.92 → 37.85 | 2.61 → 2.53 |

UPDATE improved in all eight CPU pairs. The full P01 memory diagnostic
reported median UPDATE allocation of 5.92 MB across three fresh servers.
A separate comparison of that same UPDATE on CPU 9 (`hbref.log`) measured
8.86–10.08× C CPU, median 9.67×. Growth above ready stayed below 0.011× C.
Absolute peaks were 158,908 KiB Lisp and 18,252 KiB C. In a follow-up
profile of 80 prepared tables, clearing visibility bits accounted for
37% of CPU samples, including repeated filesystem checks.

All 198 P10 pairs met 3× CPU and 179 met 2×. The highest median across
66 phases was 2.321× on plain boolean inserts. All pairs met 2× RSS
growth, with a maximum ratio of 0.026× and absolute peaks of 159,044 KiB
Lisp and 21,180 KiB C. These diagnostics leave Suite v1 unchanged.

## Reusing leaves from batch uniqueness checks

PostgreSQL's [B-tree insertion](../backend/access/nbtree/nbtinsert.c)
carries search state from `_bt_check_unique` to `_bt_findinsertloc`
under the writer lock. The Lisp [batch proof](backend/executor/exec_insert.lisp)
can now pass unambiguous leaf block numbers to insertion in input
order. It keeps a separate route per index. A successful plain insert
preserves the hints. Any full descent discards the remaining hints
for that index because a leaf split can leave the root unchanged.
The empty-range shortcut needs no vector. Conflicts still cause scalar
replay before any row in the chunk is written.

A separate syscall trace on 100k shuffled keys found 74,409 index
page reads and 39,115 writes for int8. Varchar had 142,284 reads and
72,289 writes. Index reads, index writes and WAL writes were 581,
306 and 312 MiB for int8 and 1,112, 565 and 582 MiB for varchar.
A live experiment passing clean buffers from preflight to insertion
reduced read traffic but gave little CPU benefit. The saved version
passes block numbers only and reads the current page through WAL.

Use the [same setup and run order](BENCHMARKING-cache.md#simple-query-terminators-and-index-octet-scans).
The separate 50k mixed holdout shuffles int8 primary keys, nullable
127-byte varchar unique keys and a composite unique index on an integer
and the primary key. Check every row and sampled index plans after
timing. CPU ms are two-run means. Ratios compare each candidate with
its own C reference. Memory columns show candidate maxima in MiB.

| Key and order | Lisp CPU ms before → after | CPU ratios | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
|---|---:|---:|---:|---:|---:|
| int4 ordered | 544 → 565 | 3.07 / 3.13 | 14 / 155 | 30 / 162 | 16 / 7 |
| int4 shuffled | 1,018 → 1,017 | 4.79 / 5.26 | 14 / 155 | 31 / 179 | 17 / 24 |
| int8 ordered | 550 → 552 | 3.02 / 3.09 | 14 / 155 | 31 / 165 | 17 / 10 |
| int8 shuffled | 1,172 → 1,117 | 5.47 / 5.19 | 14 / 155 | 32 / 187 | 17 / 32 |
| UUID ordered | 565 → 588 | 2.91 / 3.0014 | 14 / 155 | 35 / 164 | 21 / 9 |
| UUID shuffled | 1,262 → 1,233 | 5.43 / 4.88 | 14 / 155 | 36 / 180 | 22 / 24 |
| varchar(127) ordered | 595 → 619 | 1.90 / 1.93 | 14 / 155 | 58 / 168 | 44 / 13 |
| varchar(127) shuffled | 1,756 → 1,707 | 4.09 / 3.94 | 14 / 155 | 62 / 194 | 48 / 39 |
| Three indexes | 1,963 → 1,875 | 5.35 / 5.07 | 14 / 155 | 53 / 248 | 39 / 93 |

Three of 18 candidate setup pairs passed CPU. All passed growth.
In a separate ordered test, alternate the old and new batch proof and
publisher on the same candidate server, keeping its B-tree implementation.
After 10k warmup rows, insert 16 successive groups of 20k rows in
ABBA BAAB BAAB ABBA order. Median CPU ms per group changed from
119 to 116 for int4, 122 to 119 for int8, 125 to 122 for UUID and
121 to 125 for varchar. The ordered slowdown across fresh servers
did not consistently reproduce.

On 200k shuffled inserts, inclusive samples in `btree-insert-branch-child`
fell from 4.7%, 5.1% and 5.4% to 0.4%, 1.2% and 1.1% for int8,
UUID and varchar. Total allocation rose from 674, 663 and 954 MiB
to 682, 671 and 968 MiB respectively. The extra vectors cost memory
even if a split invalidates most hints.

The standard 100k sweep passed 44/54 serial read CPU pairs and
54/54 growth pairs. Setup took 2.74–6.43× C CPU. Peak RSS reached
68 MiB for C and 250 MiB for Lisp. All ten million-row varchar pairs
passed both targets. Median hit and miss CPU were 2.54× and 2.23×.
C grew from 14 to 162 MiB and Lisp from 155 to 420 MiB (1.80× growth).
The signed holdouts passed CPU in 21/36 baseline and 36/36 candidate
pairs. All passed growth. These are read regressions to monitor across
runs. The new route only applies during insertion.

Strict compilation, 902 selected cases (22,731 checks), 1,177 existing
harness checks and nine integration suites passed on the final build.
A forced stop and restart preserved 6,206 shuffled rows including
conflict and rollback cases, 6,000 three-index rows with NULLs, indexed
probes and external text projections. Serial verification took 761 s
including warmups and both revisions. See `pg-ha-artifacts/pg-insert-io.lfV5yF`
for commands, traces and raw results.

## Reusing clean pages for owned reads

PostgreSQL [pins shared buffers](../backend/storage/buffer/bufmgr.c)
and locks their contents for modification. Lisp callers of `buf-read`
expect private mutable bytes. After checking transaction replacements,
WAL and deferred writes, [SMGR](backend/storage/smgr.lisp) can now
detach a clean vector while holding the storage lock. A registered
reader prevents the transfer. The writer then reads a separate copy
from disk. The [WAL reader](backend/storage/wal-page-apply.lisp) returns
unused scratch to the transaction pool.

[Publication](backend/storage/wal-page-publication.lisp) still waits
for durable WAL and a complete home write. Eligible recyclable pages
can enter the clean cache even if another page split in the same
transaction. New split images retain their existing ownership rules.
Each publication is limited to 512 pages for admission. Ordinary writes
stop at 512 occupied slots, while B-tree leaves can fill up to 4,096
slots (32 MiB). Neither evicts demand pages. The 128 MiB capacity and
4 MiB scan threshold are unchanged.

### Choosing a write admission limit

On 100k shuffled inserts, positional writes gave inconsistent CPU
results. Omitting zero gaps from transaction leaf WAL cut write
volume but raised varchar RSS growth from about 40 to 107–125 MiB.
Caching writes without transferring ownership cut reads at the cost
of additional copies. Varchar growth reached 190–192 MiB.

A first version allowed all eligible writes to fill the larger cache.
In two unprofiled runs of 200k shuffled varchar inserts, the original
server averaged 3,768 ms CPU, 966 MiB allocated and 2,633 MiB read.
The larger cache with ownership transfer used 3,692 ms, 991 MiB and
718 MiB. Restricting the extra slots to leaves in a live trial used
3,592 ms, 965 MiB and 208 MiB. This keeps sequential heap appends
from competing with frequently modified leaves. The native page
kind is only an admission hint.

### Paired insertion results

Repeat the [batch insert comparison](#reusing-leaves-from-batch-uniqueness-checks).
CPU and process read volume are means of two runs. Ratios use the
matching C run for each candidate. RSS columns are maxima in MiB.

| Key and order | Lisp CPU ms before → after | Read MiB before → after | CPU ratios | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
|---|---:|---:|---:|---:|---:|---:|
| int4 ordered | 534 → 534 | 14 → 3 | 3.07 / 3.08 | 14 / 155 | 31 / 163 | 17 / 8 |
| int4 shuffled | 988 → 916 | 455 → 8 | 4.63 / 4.52 | 14 / 155 | 31 / 172 | 17 / 17 |
| int8 ordered | 543 → 549 | 20 → 5 | 3.03 / 2.98 | 14 / 155 | 31 / 164 | 17 / 9 |
| int8 shuffled | 1,086 → 1,048 | 595 → 15 | 5.05 / 5.14 | 14 / 155 | 31 / 176 | 17 / 22 |
| UUID ordered | 562 → 558 | 24 → 8 | 2.92 / 2.90 | 14 / 155 | 35 / 165 | 21 / 10 |
| UUID shuffled | 1,197 → 1,136 | 731 → 24 | 4.79 / 4.97 | 14 / 155 | 37 / 181 | 22 / 26 |
| varchar(127) ordered | 596 → 608 | 50 → 35 | 1.90 / 2.00 | 14 / 155 | 58 / 175 | 44 / 20 |
| varchar(127) shuffled | 1,685 → 1,629 | 1,160 → 98 | 3.73 / 4.00 | 14 / 155 | 62 / 212 | 48 / 57 |
| Three indexes | 1,915 → 1,907 | 1,858 → 1,671 | 5.41 / 5.39 | 14 / 155 | 52 / 247 | 38 / 93 |

Five of 18 setup pairs passed CPU. All passed growth. Shuffled
single-index setup used 3.3–7.3% less CPU. The mixed holdout was
nearly flat. Write volume changed by less than 1% in each shuffled
case. The extra reads avoided are only part of the cost.

In the 200k shuffled profiles, allocation fell from 686 to 585 MiB
for int8 and 669 to 620 MiB for UUID. Varchar went from 970 to
972 MiB and its absolute peak rose from 237 to 272 MiB. Inclusive
samples in `port-transfer-file-bytes` fell from 8.9–10.3% to
0.8–1.9%. Profiled varchar CPU rose 2%, so the wider case still
needs repeated measurements without sampling.

### Read qualification and verification

The 100k sweep passed 30/54 serial CPU pairs and all growth pairs.
Peak RSS reached 68 MiB for C and 248 MiB for Lisp. The signed
holdouts passed 31/36 CPU pairs on the baseline and 19/36 with
the change. All passed growth. The two candidate signed int8 runs
missed every CPU pair. The sums of the six hit and miss medians
were 3,678 → 3,732 ms for Lisp and 1,508 → 1,300 ms for C across
both orders. Recheck signed reads with the same cache state.

For million-row varchar, each row below used fresh servers and five
samples each of 20k hits and misses. All growth pairs passed. Both
candidate runs count towards qualification. C miss CPU varied enough
to change the pass count substantially.

| Revision | Median hit ms C / Lisp | Median miss ms C / Lisp | CPU passes | Ready MiB C / Lisp | Peak MiB C / Lisp | Growth MiB C / Lisp |
|---|---:|---:|---:|---:|---:|---:|
| Leaf admission | 462 / 1,555 | 356 / 1,197 | 2/10 | 14 / 155 | 162 / 466 | 148 / 311 |
| Baseline repeat | 678 / 1,700 | 471 / 1,462 | 6/10 | 14 / 155 | 162 / 406 | 147 / 251 |
| Leaf admission repeat | 700 / 1,637 | 435 / 1,210 | 10/10 | 14 / 155 | 162 / 502 | 147 / 347 |

Strict compilation, 904 selected tests, 1,177 existing harness checks
and nine integration suites passed, including physical replay and
shutdown. An immediate restart verified 6,206 shuffled rows, conflict
and rollback outcomes, the three-index table and external text probes.
The paired runs and initial verification used ext4. A separate 4 GiB
noswap tmpfs run passed 904 tests with 22,754 checks and repeated the
process crash test. This covers process recovery in RAM. The ext4
run supplies the backing filesystem evidence.

Verification took 865 s wall and summed across both revisions and
the RAM repeat, with serial jobs. Shutdown took 95 s per revision.
The RAM run spent 26 s loading production, 35 s loading tests and
2.8 s executing them. Reusing the focused cache on disk brought the
two load phases below one second combined. See
`pg-ha-artifacts/pg-page-writes.VpeEMw` for commands, patches,
individual samples, profiles, failed experiments and timings.

## Signed integer Bind fields

Like `exec_bind_message` in C, read each field within its declared
byte range. For text int2, int4 and int8, the SQL decimal reader can
consume that span directly. A minus sign and up to 19 ASCII digits
cover all signed limits. Other syntax, invalid bytes and overflow go
through the existing decoder and cast for PostgreSQL diagnostics.
The spooled path still verifies the checksum before publication.

At 50k rows, 65,536 pipelined probes per outcome (depth 32) gave the
following allocated bytes per read. Clean page counts matched before
and after for both hits and misses.

| Key / payload | Pages | Hit before → after | Miss before → after |
|---|---:|---:|---:|
| int8 / int4 | 464 | 4,815 → 4,767 | 4,192 → 4,145 |
| UUID / int2 | 620 | 4,788 → 4,788 | 4,206 → 4,207 |
| varchar(127) / int8 | 2,413 | 5,181 → 5,181 | 4,593 → 4,594 |

Serial prepared reads used fresh servers and checked index plans.
The signed holdouts ran in baseline, candidate, candidate, baseline
order with key order reversed for the last two runs. Summing hit and
miss medians across both orders gives 3,859 → 3,696 ms for Lisp and
1,484 → 1,393 ms for C. The baseline alone ranged from 17/18 to 2/18
CPU passes. The allocation saving is reproducible. CPU variation is
too large to attribute the change in pass counts to Bind.

| Candidate | CPU ≤3× | Growth ≤3× | Worst CPU | Worst growth | Peak MiB C / Lisp |
|---|---:|---:|---:|---:|---:|
| 50k signed, 5k reads | 35/36 | 36/36 | 3.16× | 1.43× | 50 / 206 |
| 100k sweep, 3k reads | 53/54 | 54/54 | 3.08× | 1.69× | 68 / 247 |
| Million varchar, 20k reads | 3/10 | 10/10 | 3.23× | 2.38× | 162 / 506 |

Only ordered int4 met the CPU target during 100k setup. Shuffled
int8 took 5.11× C CPU. All nine setups met the growth target.
Million-row hit and miss medians were 556 / 1,673 and 433 / 1,351 ms
(C / Lisp). Ready RSS was 14 / 155 MiB and growth was 148 / 351 MiB.

For the million-row fixture, provision a fresh RAM workspace with
`src/lisp/t/test-ramdisk.sh setup 12G` when memory permits. Setup
reuses an existing mount without resizing it. The first run lost the
connection during loading on a 4 GiB mount (≤69 s, server log lost).
The successful retry sampled 8.19 GiB used on the entire noswap
mount at one-second intervals. This includes database files and
caches and is separate from process RSS. Archive logs with the
wrapper's teardown command after the last job.

Strict compilation, 916 Rove tests (22,937 checks), 1,177 legacy
checks, 60 comparisons with C and nine integration suites passed.
Physical replay and shutdown ran on tmpfs. The two verification
batches took 294 s summed over a 726 s span including benchmarks
between them. Reusing the focused cache cut loading from 53.5 s
to 0.9 s. Execution took 3.0 s, including 1.0 s for the lock upgrade
deadlock test. Keep that cache and measure shutdown (93 s) separately.
See `pg-ha-artifacts/pg-signed.sRKH8d` for commands, source deltas,
profiles, timing.json and raw samples.

## Clean cache tags and repeated index writes

The clean cache now stores a main-fork relation number and block in a
single fixnum when they fit in 30 and 32 bits. The upper bits preserve
the relation and the lower bits mix the block with that relation by
XOR. Unlike a hash alone, this preserves identity. Other keys stay
lists. Slot eviction and owned reads reuse the known slot. Loading
the storage code clears derived entries under the storage lock and
advances the generation. Borrowed vectors and open streams survive.

In live ABBA/BAAB trials at 50k rows, substituting the WAL hash
function gave mixed results. A packed lookup prototype improved
six of eight hit/miss medians by 0.5–2.1%, with UUID hits 2.5% slower.
The implementation also avoids allocating a key list on common
admissions. At one million varchar rows with all 16,384 slots occupied,
65,536 pipelined probes per outcome allocated 5,149 → 5,097 bytes
per hit and 4,505 → 4,491 per miss. Baseline hit profiles attributed
11.4% of samples to pread and 6.1% to EQUAL table lookup (411 samples).

### Serial reads and setup

Fresh paired servers ran 20k prepared reads per sample, hits then
misses. Each row gives the median server CPU in ms, C then Lisp.
The first two runs used three samples per outcome before profiling.
The last two used five. The final candidate also resets the cache
on code load and tests removal of wide relation identifiers.

| Run | Hit ms | Miss ms | CPU passes | Ready MiB | Peak MiB | Growth MiB | Setup CPU C / Lisp, s |
|---|---:|---:|---:|---:|---:|---:|---:|
| Baseline | 552 / 1,598 | 428 / 1,327 | 4/6 | 14 / 180 | 161 / 470 | 147 / 290 | 4.82 / 22.95 |
| Packed | 592 / 1,501 | 460 / 1,214 | 6/6 | 14 / 176 | 162 / 435 | 147 / 259 | 4.84 / 24.23 |
| Final | 613 / 1,542 | 509 / 1,223 | 10/10 | 14 / 156 | 161 / 461 | 147 / 306 | 4.71 / 22.83 |
| Baseline repeat | 643 / 1,531 | 514 / 1,206 | 10/10 | 14 / 155 | 162 / 486 | 147 / 331 | 4.95 / 22.39 |

All growth pairs passed. Both candidate setup times were slower than
their respective baselines. Only the first comparison improved read
CPU. The second baseline also met every read target, so the timings
do not establish a consistent CPU gain.

The final 100k sweep passed 43/54 CPU pairs. All six fixed-length
127-byte text pairs exceeded 3×. The worst ratio across the sweep was
3.79×. Only ordered int4 met setup CPU (1/9). Signed holdouts in
both orders passed 32/36 CPU pairs. Growth passed every pair, with
worst ratios of 1.69× and 1.43× and absolute C / Lisp peaks of
68 / 246 and 50 / 206 MiB respectively. All runs checked index plans.

### Where the writes went

For the final million-row setup, process I/O counters reported 1.80 GB
written by the C backend and 21.58 GB by Lisp, including writes outside
the relation files. These are bytes passed to system calls on tmpfs.
The Lisp data directory occupied 8.50 GB, including 8.20 GB of WAL.
Separate disposable servers counted calls to `wal-put-page-image-fields`
and storage reads and writes while seeding batches of 500 rows.
Each index image was 8,192 bytes and matched one single-page write.
The table below counts the index only. Integer keys were ordered,
while UUID and varchar used the driver's deterministic digest keys.

| Key | Rows | Distinct blocks logged | Index images | Most images of one block | Owned cache transfers | Successful smgr-read-locked calls |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 100k | 274 | 674 | 200 | 201 | 202 |
| int8 | 100k | 383 | 783 | 200 | 201 | 203 |
| UUID | 100k | 617 | 45,089 | 174 | 43,615 | 1,712 |
| varchar | 100k | 2,018 | 72,529 | 114 | 66,177 | 8,143 |
| varchar | 1M | 20,311 | 978,754 | 239 | 359,312 | 1,191,886 |

At 1M rows the index contributed 8.02 GB of page images versus
0.16 GB for the heap relation including forks. The UUID case shows
why reducing read misses alone leaves substantial write cost. Compare
C `XLogRecordAssemble` in `src/backend/access/transam/xloginsert.c`,
which checks the page LSN against the redo pointer when deciding
whether to include a backup image. Measure a bounded change record
for repeated leaf updates with full images for splits and required
recovery points. Verify recovery from a torn page and replay before
counting any savings. The earlier zero-gap trial exceeded the
intended memory budget.

### Verification

The 12 GiB noswap workspace held live logs, test data and caches.
Strict compilation, 918 tests (22,951 checks), 1,177 legacy checks,
60 wire comparisons and nine integration suites passed, including
physical replay and shutdown. A live reload advanced the generation,
cleared three entries, then read and updated a row in the same server.
Final verification took 371 s summed over 882 s including benchmarks
between batches. Peak sampled concurrency was two Lisp images.
Loading production and tests took 26 and 29 s, execution 2.84 s,
including 1.00 s for the lock upgrade deadlock test. Reuse the warm
cache and time shutdown (93 s) separately. See
`pg-ha-artifacts/pg-volume.9y18Ds` for timing.json, scripts, source
deltas, profiles and raw counters.

## Retaining transaction pages during spills

A million rows of indexed ASCII varchar(127) generated 1,188 staging
spills. In one diagnostic run, doubling the dirty page limit saved
0.5 s of 22.0 s setup CPU. Doubling the spool limit saved 3.5 s and
roughly halved allocation. Both changes increased the memory budget.

Instead, keep up to the existing 4 MiB of transaction page events
resident and spill only subsequent frames. Check each resident CRC
on each ordered pass before visiting the frame. Only the file suffix
counts toward temporary bytes. The pressure preflight still budgets
for a whole spill and can force an early sync. File cursors and
savepoints require a single storage location. No WAL format changed.
Use a fresh image for the spool layout and the cache default.

At 128 MiB of clean pages, warming the index took absolute RSS to
608–611 MiB and all 20 read pairs exceeded 3× growth. At 96 MiB,
60k pipelined misses took 19% more CPU in a diagnostic run. The new
112 MiB default needed about 3,594 read syscalls versus 3,516 at 128 MiB
and 16,383 at 96 MiB. The bulk and write admission limits are unchanged.

### Fresh paired runs

Pin the driver and servers to CPU 6. Run `varchar-point-read.py`
with serial prepared reads and check index plans. Compare setup CPU
and bytes allocated before and after the change, averaging two runs
apiece with a fresh C reference each time. The shuffled cases use
seed 4404 and reverse case order on the second run. Each ratio uses
its own C run and growth subtracts each server's ready RSS.

| Key and batch | Rows | Lisp setup ms before → after | Allocation MB before → after | New setup CPU / C | New peak MiB C / Lisp |
| --- | ---: | ---: | ---: | ---: | ---: |
| varchar 500 | 1M | 22,550 → 20,438 | 11,042 → 6,199 | 4.02–4.22 | 162 / 569 |
| int4 1,536 | 260k | 2,667 → 2,556 | 1,135 → 884 | 5.08–5.11 | 43 / 254 |
| int8 1,408 | 200k | 2,237 → 2,124 | 1,017 → 771 | 5.22–5.47 | 39 / 255 |
| UUID 1,024 | 150k | 1,722 → 1,627 | 734 → 546 | 4.88–5.12 | 40 / 223 |
| varchar 768 | 100k | 1,774 → 1,621 | 915 → 597 | 4.07–4.18 | 62 / 249 |
| varchar 256 | 100k | 1,553 → 1,553 | 502 → 502 | 3.69–3.85 | 62 / 223 |

For 1M varchar rows (60–127 bytes), process read/write counters fell
from 20.75/21.58 GB to 11.08/16.74 GB on tmpfs. WAL still occupied
8.20 GB. Growth during setup passed 2× in both runs. Across five
20k hit and five 20k miss samples per run, all 20 passed 3× CPU
and growth, none passed 2×. Worst ratios were 2.834× and 2.807×.
Peak growth reached 414 MiB from 155 MiB ready versus 147 MiB from
14 MiB ready on C. Absolute peaks rose from 458–551 to 561–569 MiB.

A separate 1M int8 run took 5,121 ms versus 1,477 ms setup CPU.
Only 2/10 reads passed CPU and all passed 2× growth (peaks 291
versus 89 MiB). For shuffled keys, two 2k hit and two 2k miss
samples per run passed 29/40 CPU and 24/40 growth pairs, previously
32 and 20. None passed 2× CPU and 16 passed 2× growth. Both integer
widths missed growth throughout. Recheck CPU variance separately
from setup improvements and profile repeated leaf images next.

### Verification

Strict compilation, 953 tests (23,148 checks), 163 legacy cases
(1,177 checks), 60 wire comparisons and nine integration suites
including physical replay and shutdown passed. Forced overflow
produced 22 mixed spools before a hard kill. Shuffled and multi-index
data survived restart. Final verification took 357 s summed over
869 s including intervening benchmarks. Peak sampled concurrency
was two Lisp images. Production and test loading took 25 and 30 s,
execution 3.86 s including 1.00 s for the lock upgrade deadlock test.
Reuse the warm per-snapshot cache on the 12 GiB noswap RAM disk and
time shutdown (94 s) separately. See `pg-ha-artifacts/pg-gap-wal.ibnWBK`
for timing.json, source deltas, commands and raw results.

## Index iterator state and lease coverage

A profile of 280k warmed int8 hits on 1M rows found a read syscall
per hit beyond the socket reads. All 9,224 demanded pages fit the
cache. The call graph attributed the extra read to transaction status
(33 of 1,283 samples in pread). Preserve the truncation check described
under [positional status reads](BENCHMARKING-portals.md#positional-transaction-status-reads).
The index TID iterator constructor accounted for 8.4% of allocation
samples on 100k hits.

The iterator now shares one structure across pull, close and release.
The group search returns the actual group covering the plan so a pull
can borrow its lease without testing coverage again. A key expression
can park and release the group. In that case the iterator buffers TIDs
under temporary coverage, then releases the leases before reading the
heap. The buffered path reuses the key and finishes its cursor walk
before returning the first TID. Compare C's caller-owned lock in `index_beginscan`.

### Paired serial reads

Run the prepared point driver on CPU 6 against fresh servers. Take
five 20k samples each for hits and misses at 1M rows and three 3k
samples each for shuffled holdouts (seed 4404, reversed case order
on the second pass). Verify index plans, values, empty misses and
completion. The table shows median server CPU in ms, C / Lisp, and
the number of saved-revision pairs meeting 3×. RSS figures use MiB,
C / Lisp, with growth measured from each ready baseline.

| Key | Hit before | Hit after | Miss before | Miss after | CPU | Growth |
|---|---:|---:|---:|---:|---:|---:|
| int8 1M | 532 / 1346 | 494 / 1284 | 453 / 1126 | 430 / 1066 | 10/10 | 10/10 |
| varchar 1M | 572 / 1536 | 566 / 1431 | 412 / 1230 | 441 / 1065 | 10/10 | 10/10 |
| int4 260k | 71 / 191 | 63 / 237 | 61 / 156 | 58 / 199 | 0/6 | 0/6 |
| int8 200k | 69 / 215 | 82 / 213 | 60 / 192 | 69 / 182 | 5/6 | 0/6 |
| UUID 150k | 67 / 208 | 74 / 178 | 61 / 179 | 68 / 150 | 6/6 | 6/6 |
| varchar 100k | 75 / 217 | 97 / 217 | 73 / 184 | 85 / 185 | 6/6 | 6/6 |
| text 127 bytes 100k | 71 / 198 | 83 / 242 | 65 / 177 | 72 / 210 | 5/6 | 6/6 |

| Key | Ready | Absolute peak | Growth | Setup CPU / C |
|---|---:|---:|---:|---:|
| int8 1M | 14.4 / 155.5 | 89.5 / 297.5 | 75.1 / 142.0 | 3.39× |
| varchar 1M | 14.3 / 155.5 | 161.9 / 567.1 | 147.6 / 411.6 | 4.13× |
| int4 260k | 14.3 / 155.5 | 42.8 / 252.6 | 28.5 / 97.1 | 5.11× |
| int8 200k | 14.2 / 155.5 | 39.0 / 252.3 | 24.8 / 96.8 | 5.36× |
| UUID 150k | 14.2 / 155.4 | 39.7 / 222.2 | 25.5 / 66.9 | 5.13× |
| varchar 100k | 14.3 / 155.4 | 62.4 / 251.8 | 48.1 / 96.3 | 4.18× |
| text 100k | 14.4 / 155.4 | 68.8 / 248.7 | 54.5 / 93.3 | 4.45× |

Across the 50 pairs, CPU passes increased from 40 to 42 and growth
passes stayed at 38. No read passed 2× CPU and 18 passed 2× growth.
The unchanged 1M int8 baseline alone moved from 2/10 to 10/10 CPU
passes across runs. Recheck int4 and text separately. CPU variation
precludes a consistent speedup claim. Setup still misses CPU throughout.

### Allocation and memory checks

Alternate the old constructor and the compiled new one in a single
server per type (ABBA then BAAB, 50k rows, depth 32, warm 16,384
and measure 32,768 reads per arm). Median allocations fell 158–163
bytes per read for all ten combinations of key type and hit/miss.
Page occupancy matched. Median CPU fell 0.4–3.0% in this diagnostic.
The mixed serial results above remain the qualification evidence.

A separate instrumented run measured shuffled int4 and int8 at
155 MiB ready. Growth was already 84 and 75 MiB after loading,
rising to 100 and 98 MiB after reads. The warmed caches held 2,144
and 2,079 pages, about 17 MiB of payload each. UUID held 1,953 pages
and peaked at 68 MiB growth. A diagnostic full collection after the
reads lowered current RSS below ready but increased both integer
peaks to 274 MiB. Keep forced GC outside qualification. Profile
temporary allocations while loading and crossing the spill boundary.

### Verification

Strict compilation, 953 unit cases (23,148 checks), 163 legacy cases
(1,177 checks), 32 detachment cases (192 checks), 60 wire comparisons
and nine integration suites including physical replay and shutdown
passed. New fixtures exercise partial lease release and a park during
the first key evaluation. Verification took 393 s summed over 1,028 s
including benchmarks. Peak sampled concurrency was two Lisp images.
The detachment suite spent 25 s loading production and 42 s loading
tests for 0.06 s execution. Sharing the production cache reduced that
phase to 0.30 s for unit tests. Test loading took 32 s and execution
3.88 s, including 1.00 s for the lock upgrade deadlock test. Reuse
the test cache for subsequent selections and time shutdown (93 s)
separately. The 12 GiB noswap workspace was removed after archiving
commands, source deltas, profiles, timing.json and raw measurements
under `pg-ha-artifacts/pg-read.30TpZK`.

## Shuffled insert page reuse

In the second half of a 260k shuffled int4 load, 4,119 of 18,227
allocation samples came through the buffer manager's spilled-page
read and 3,017 through home-page reads. For int8, spilled dirty reads
accounted for 21% of samples. Equality probes were allocating pages
for internal nodes even with private root and leaf buffers.

As in C [_bt_search](../backend/access/nbtree/nbtsearch.c), extract
the downlink before releasing the parent. Under the existing index
lease, a probe can reuse one spill buffer at every intermediate level.
Equal separators yield a detached vector of block numbers and suppress
the insertion hint. Root and leaf lifetimes remain separate. Clean
branch reads still use ordinary cache admission.

For owned home reads, take retired vectors from the primary transaction
pool first, then the local pool. Return unused scratch to the pool it
came from. In live int4 trials the baseline allocated 893 MB, branch
reuse alone 794 MB and both changes 715 MB. Taking local pages first
used 800 MB with branch reuse and 906 MB alone. Admitting clean leaves
on probe misses cost 1,025 MB. Increasing write admission cost 762 MB
and left less RSS headroom. Keep the existing admission limits.

### Qualification

Repeat the [serial driver](#index-iterator-state-and-lease-coverage)
on CPU 6 in baseline, candidate, candidate, baseline order for the
five shuffled cases. Alternate forward and reverse case order. The table averages two setups
per revision and reports the largest growth seen through the read
phase per engine. C and Lisp ran in fresh processes per case. Read
pass counts use each sample's corresponding C value.

| Key, rows / batch | Allocated MB before → after | Lisp setup CPU ms before → after | Growth MiB Lisp before → after | New peak MiB C / Lisp | New read CPU ≤3× |
|---|---:|---:|---:|---:|---:|
| int4 260k / 1,536 | 884 → 718 | 2,463 → 2,440 | 98.5 → 65.8 | 42.7 / 221.3 | 10/12 |
| int8 200k / 1,408 | 776 → 622 | 2,045 → 2,092 | 99.0 → 73.6 | 39.3 / 228.9 | 7/12 |
| UUID 150k / 1,024 | 551 → 505 | 1,575 → 1,610 | 71.0 → 56.4 | 39.7 / 212.0 | 9/12 |
| varchar 100k / 768 | 597 → 537 | 1,570 → 1,638 | 97.9 → 87.2 | 62.2 / 242.7 | 7/12 |
| text 127 bytes 100k / 500 | 569 → 569 | 1,560 → 1,585 | 95.0 → 94.5 | 68.8 / 250.2 | 4/12 |

Ready RSS ranged from 14.0 to 14.5 MiB for C and 154.8 to 155.7 MiB
for Lisp. The 24 integer reads moved from zero to all 24 passing
growth. Worst growth was 2.964×. CPU passes fell from 47/60 to 37/60.
Summing the hit and miss medians across the ten setups, C moved from
1,495 to 1,362 ms and Lisp from 3,893 to 3,942 ms. The allocation
improvement is reproducible. Serial CPU remains variable.

Independent holdouts used seed 90832 with different batch sizes and
multibyte strings. Candidate growth passed 30/30 versus 25/30 and CPU
passed 27/30 versus 24/30. UUID (120k / 2,048) fell from 501 to 377 MB
allocated and multibyte varchar (90k / 1,024) from 741 to 645 MB.
Small-batch int4, int8 and multibyte varchar changed by less than
1 MB each. Largest absolute peaks were 60.4 / 252.7 MiB (growth
46.3 / 97.2 MiB) for the larger multibyte batch.

At 1M rows, int8 and varchar each passed 10/10 read pairs on both
metrics. Peaks were 89.4 / 299.5 MiB for int8 (growth 75.3 / 144.0)
and 161.8 / 571.4 MiB for varchar (147.4 / 415.9). Across the full
selection growth passed 110/110 versus 81/110 and CPU passed 84/110
versus 90/110. At 2×, 52 passed growth and one passed CPU. All 17
candidate setups passed 2× growth. None met the CPU goal (3.28–5.67×).

### CPU and verification

In separate full-load profiles (379–589 samples per case), writes
accounted for 10.0–14.8% of samples across all five key types.
Plain leaf item validation took 3.9–5.3% on int4, int8 and UUID.
Measure repeated full leaf writes and validation frequency together.
Any reduction must preserve page integrity and physical replay.

Strict compilation, 954 selected unit cases (23,160 checks), 163
legacy cases (1,177 checks), 60 comparisons with C and nine integration
suites including physical replay and shutdown passed. A four-page
dirty limit produced 4,698 reads of spilled internal pages and 22
mixed spools before a hard kill. After restart the checks recovered
6,206 shuffled rows, 6,000 three-index rows, conflict and rollback
outcomes and external text. This covers process failure on tmpfs.

Final verification took 349 s summed over 959 s including intervening
benchmarks. Peak sampled concurrency was two Lisp images. Production
and test loading took 24 and 29 s, execution 3.83 s including 1.00 s
for the lock upgrade deadlock test. Share the warmed cache within a
revision and time shutdown (94 s) separately. The 12 GiB noswap RAM
disk was removed after archiving source deltas, commands, profiles,
timing.json and raw samples in `pg-ha-artifacts/pg-insert.0S7cze`.

## Increasing inserts on the rightmost leaf

In a 100k ordered int4 load the writer validated 22.4 million items.
Of 99,729 plain writes, 99,457 targeted the same leaf as the previous
plain write. Int8 validated 16.0 million items with 99,239 consecutive
repeats. Shuffled int4, int8, UUID, varchar and text validated 76.1,
41.8, 24.3, 5.3 and 4.0 million items respectively, yet consecutive
writes to the same leaf accounted for less than 1% in every case.

C's [_bt_search_insert](../backend/access/nbtree/nbtinsert.c) reuses
a rightmost target under lock. Here all uniqueness checks precede
heap publication. Under the same writer locks, publish one index at
a time in input order. On the rightmost leaf, validate the first
insertion and verify its slot is last before extending the page.
Only strictly increasing plain keys that fit may follow. Write the
page once per run and advance the mutation generation by its length.
Splits and posting-list changes still use scalar insertion.

### Paired results

Sort 100k keys per type in index order and load 500 rows per statement.
Include creation, ANALYZE and the count check. Run C then Lisp on CPU 6
for each pair, reversing type order for the changed revision. Run
three serial samples each of 3,000 hits and misses per pair and check
the index plans. RSS includes the read phase. Memory columns show
C / Lisp for the changed revision in MiB.

| Key | Lisp setup CPU ms before → after | CPU vs C before → after | Allocated MB before → after | Ready | Peak | Growth |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 489 → 338 | 3.06 → 2.07 | 238 → 225 | 14.0 / 155.3 | 30.2 / 168.7 | 16.2 / 13.4 |
| int8 | 495 → 374 | 3.02 → 2.19 | 262 → 250 | 14.2 / 155.4 | 31.1 / 168.4 | 16.9 / 13.0 |
| UUID | 512 → 377 | 2.90 → 2.16 | 272 → 260 | 14.4 / 155.4 | 35.1 / 172.0 | 20.8 / 16.7 |
| varchar(127) | 538 → 454 | 1.84 → 1.50 | 423 → 411 | 14.3 / 155.5 | 58.1 / 215.3 | 43.9 / 59.8 |
| text, 127 bytes | 579 → 453 | 2.31 → 1.78 | 483 → 472 | 14.2 / 155.0 | 63.4 / 225.6 | 49.2 / 70.6 |

All five setups passed both targets. GC used 25–40 ms per load.
Process write volumes were unchanged to 0.01 MB. The savings come
from staging and validating fewer page versions within a batch.
Read growth passed 2× in all 30 cases on both revisions. CPU passed
3× in 15/30 versus 17/30 before.

With 256-row integer batches, 2,048-row UUID batches and 1,024-
and 192-row multibyte varchar batches, all five independent setups
also improved. CPU dropped from 520 to 373 ms for int4, 546 to 410
for int8, 580 to 444 for UUID and 584 to 497 and 543 to 453 for
varchar. Ratios were 1.72–2.26× CPU and 0.39–0.90× growth. Read
CPU passed 24/30 versus 29/30. The highest memory use was on the
larger multibyte batch at 14.3 / 155.3 ready, 57.3 / 207.9 peak
and 42.9 / 52.7 growth.

Repeat the [shuffled cases](#shuffled-insert-page-reuse) in candidate,
baseline, baseline, candidate order. No shuffled setup met 3× CPU
(3.75–6.23× on the candidate). UUID took 1,977 versus 1,643 ms on
the first pair and 1,570 versus 1,538 on repeat. All other shuffled
Lisp setup times were within 4% of baseline. Largest peaks were
68.8 / 251.3 MiB for text (14.3 / 155.1 ready, 54.5 / 96.2 growth).

Across these 20 setups, all candidate growth ratios stayed below 2×.
All 120 read pairs passed 3× growth, including 84 at 2×. CPU passed
86/120 versus 94/120, with no candidate sample at 2×. Recheck serial
lookup CPU independently of setup. The million-row cases from the
previous run were outside this comparison.

### Verification

Strict compilation, 955 selected cases (23,164 checks), 163 legacy
cases (1,177 checks) and 60 integer wire comparisons with C passed.
The page fixture compared all blocks after the checksum against
scalar insertion, including a run below an existing maximum, splits,
duplicates and descending keys. With four dirty pages, the wire test
observed 8,523 spilled branch reads and 24 mixed spools. Verified
3,000 ordered rows across three indexes, 6,206 shuffled rows, 6,000
mixed rows, conflict and rollback outcomes and external text before
and after a hard kill on tmpfs. All nine integration suites passed, including
physical replay and shutdown.

Verification took 358 s over 711 s including intervening benchmarks.
Peak sampled concurrency was two Lisp images. Production and test
loading took 24 and 32 s. Execution took 3.84 s including 1.00 s for
the lock upgrade deadlock case. Reuse the warmed cache within a
revision and time shutdown (95 s) separately. The 12 GiB noswap
tmpfs was removed after archiving commands, source deltas, raw pairs
and timing.json in `pg-ha-artifacts/pg-leaf.d1G3pO`.

## Borrowing the cached index root

C [_bt_getroot](../backend/access/nbtree/nbtpage.c) uses cached
metadata to save a buffer access. The Lisp metapage reader already
located the resident root to prove the minimum index size. The
equality scan then reacquired the WAL and storage locks to look up
that same root. On 50 int4 hits, instrumentation counted 50 WAL and
50 storage mutex entries for the metapage alone and 150 borrow and
release pairs for the root, leaf and heap. Misses used 100 pairs.

An equality cursor or callback probe now pins the root under the
original locks if neither page is shadowed. The root gets its own
WAL visibility check, page stamp check and cache hit. Dirty, pending,
deferred and replacement reads still use ordinary page acquisition.
Exhausting the borrow budget gives the reader a private copy. Shared
handle cleanup masks interrupts on every exit. A nested callback
probe gets its own leaf reader even without scratch. The new test
reproduced premature release of the outer leaf on the previous path
and now observes two, three, two and finally zero distinct pins.

### Cursor measurements

Capture 2,048 actual lookup keys per outcome on 50k rows. Under one
lease open the cursor and read the first TID, checking hit counts.
Alternate baseline and candidate functions in one server in four ABBA
cycles on CPU 6. Medians in ms per 32,768 probes include GC.

| Key | Hits before → after | Misses before → after |
|---|---:|---:|
| int4 | 35.98 → 32.95 | 29.03 → 25.96 |
| int8 | 38.08 → 35.08 | 27.61 → 24.57 |
| UUID | 46.37 → 43.49 | 43.64 → 39.82 |
| varchar(127), 127 bytes | 51.88 → 48.76 | 46.31 → 43.32 |
| text, 127 bytes | 59.34 → 56.01 | 53.80 → 51.00 |

Allocation stayed near 160–165 bytes per hit and 112 per miss.
Separate fresh-process runs in forward and reverse order saved 5–12%
for integers and UUID but cost 6–14% for long strings. The within-server
trial controls cache state and process variation. Neither measures
the full request.

### Serial SQL comparisons

Use the [point read driver](t/varchar-point-read.py) on CPU 6 at
depth one. Verify every result, literal index plans and prepared
statement access. Repeat the two 1M workloads and the five
[shuffled loads](#shuffled-insert-page-reuse) with fresh processes.
Each read count combines hits and misses. Memory columns report
C / Lisp in MiB through the last read.

| Key and rows | Setup CPU vs C | Setup growth vs C | Read CPU ≤3× before → after | Ready | Peak | Growth |
|---|---:|---:|---:|---:|---:|---:|
| int8 1M | 2.47 | 0.60 | 5 → 3 of 10 | 14.3 / 153.8 | 89.3 / 289.1 | 75.1 / 135.4 |
| varchar 1M | 4.43 | 1.91 | 10 → 10 of 10 | 14.3 / 153.9 | 161.4 / 565.9 | 147.1 / 412.0 |
| int4 260k | 4.40 | 1.78 | 0 → 6 of 6 | 14.2 / 154.1 | 42.7 / 217.4 | 28.5 / 63.4 |
| int8 200k | 5.30 | 2.03 | 5 → 6 of 6 | 14.3 / 154.1 | 39.3 / 227.2 | 25.1 / 73.1 |
| UUID 150k | 5.37 | 1.78 | 6 → 4 of 6 | 14.3 / 153.9 | 39.9 / 211.9 | 25.6 / 58.0 |
| varchar 100k | 4.14 | 1.01 | 6 → 6 of 6 | 14.3 / 153.8 | 62.3 / 246.3 | 48.0 / 92.6 |
| text 100k | 4.19 | 1.35 | 6 → 5 of 6 | 14.2 / 154.1 | 68.6 / 246.5 | 54.5 / 92.4 |

CPU passed 40/50 versus 38/50. Growth passed 50/50 on both,
22 at 2×. The two 1M setups allocated 2.54 / 6.18 GB with 160 /
769 ms of GC. Only int8 passed the setup CPU target.

On 50k rows with 127-character multibyte varchar and 127-byte text,
prepared CPU passed 21/30 versus 30/30 and literal CPU 20/30 versus
26/30. All 60 passed 2× growth. The largest peaks were 50.8 / 210.8
MiB (14.4 / 154.1 ready, 36.4 / 56.7 growth). A separate depth 32
pass recorded 3.9–5.6 kB per prepared lookup and 15.4–18.3 kB per
literal lookup, with 0–3.7 ms GC per 3,000 operations. Multibyte
prepared hits went from 100 / 213 ms to 66 / 230 ms for C / Lisp.

Two ABBA cycles alternating the cursor code on one warmed connection
per key type separated the effect from process changes. Sum the
per-type median CPU times for hits and misses, 3,000 operations each.
Prepared SQL fell from 2,083 to 2,030 ms (2.6%), with combined hit
and miss savings of 0.5–4.8% per type. Literal SQL moved from 4,086
to 4,091 ms. The change saves cursor work, with little effect on
literal SQL. Across both fresh-server selections only 81/110 pairs
passed CPU versus 94 previously. All 110 passed growth. The 2×
growth target passed in 82 cases.

In a separate diagnostic, alternate depths 1, 32, 32, 1 on 8,192
prepared requests per outcome. Multibyte hits used 21.5 / 77.5 µs
of C / Lisp CPU per serial lookup and 6.6 / 20.7 µs at depth 32.
ASCII hits used 24.9 / 65.8 and 6.2 / 20.1 respectively. Lisp wrote
once per reply even at depth 32. Misses required one input read per
serial lookup and one per 32 pipelined lookups. Each hit added a
transaction status byte read on a warm cache. Recheck Bind and
Execute time across message sizes with the same connection and
input ordering. Keep depth one for qualification.

### Storage regression

Run [the storage driver](BENCHMARKING-storage.md#paired-storage-workloads) on CPU 6 in both
workload orders, with three fresh pairs per order. Use the same
12 GiB noswap tmpfs for each engine. Measure allocation and GC
separately on one more pair. All 66 timed pairs met both 3× limits.
P07 also passed 2× throughout, including all six autocommit pairs.
The earlier CPU misses on other storage and runtime combinations
remain relevant when changing environments.

| Case | Max CPU ratio | Max growth ratio | Max ready MiB C / Lisp | Max peak MiB C / Lisp | Max growth MiB C / Lisp | Lisp allocation MB / GC ms |
|---|---:|---:|---:|---:|---:|---:|
| int4 containment | 2.294 | 0.042 | 14.4 / 153.9 | 19.0 / 154.1 | 4.5 / 0.2 | 11.03 / 0 |
| int8 containment | 2.261 | 0.483 | 14.4 / 154.0 | 19.0 / 155.8 | 4.6 / 2.1 | 12.11 / 1.47 |
| nullable int2 | 2.477 | 0.043 | 14.4 / 153.7 | 18.7 / 153.9 | 4.5 / 0.2 | 10.76 / 0 |
| int4 → int8 | 2.396 | 0.383 | 14.4 / 153.9 | 29.7 / 159.6 | 15.3 / 5.8 | 13.69 / 0 |
| text → int4 | 2.521 | 0.458 | 14.4 / 153.8 | 30.1 / 160.6 | 15.6 / 7.0 | 12.90 / 1.54 |
| shuffled int4 → int8 | 2.956 | 0.590 | 14.4 / 153.9 | 30.1 / 162.6 | 15.6 / 9.1 | 12.48 / 0 |
| implicit | 1.623 | 0.015 | 14.4 / 153.9 | 21.9 / 154.0 | 7.5 / 0.1 | 29.55 / 10.93 |
| explicit | 1.683 | 0.023 | 14.4 / 153.8 | 21.9 / 153.9 | 7.5 / 0.2 | 29.69 / 9.75 |
| autocommit | 1.712 | 0.014 | 14.4 / 153.9 | 21.8 / 154.0 | 7.5 / 0.1 | 24.74 / 9.43 |
| rollback | 1.064 | 0.015 | 14.4 / 153.9 | 20.2 / 154.0 | 5.9 / 0.1 | 9.83 / 9.34 |
| constraints | 1.455 | 0.726 | 14.4 / 153.9 | 25.6 / 161.8 | 11.1 / 7.9 | 39.24 / 12.22 |

Each memory column uses independent maxima. Ratios compare readings
within the same pair. Allocation covers 400 scans, one 36k-row
rewrite or 100 catalog cycles. Autocommit median wall times were
157 / 228 ms and 155 / 204 ms for C / Lisp.

### Verification and timing

Strict compilation, 957 selected cases (23,177 checks), 163 legacy
cases (1,177 checks), 60 wire comparisons with C and nine integration
suites including physical replay and shutdown passed. With four dirty
pages the SQL crash test observed 8,272 spilled branch reads and 23
mixed spools. Verified ordered and shuffled indexes, conflicts,
rollback and external text before and after a hard kill. This tests
process failure on tmpfs.

Verification took 369 s summed over 1,338 s including intervening
benchmarks. Jobs ran serially with up to two sampled SBCL images.
Production and test loading took 24 and 30 s. Execution took 3.88 s
including 1.00 s for the lock upgrade deadlock case. Reuse a warm
cache within each revision. Keep shutdown (99 s) separate and run
independent correctness checks together outside timed comparisons.
The initial reader instrumentation failed at about 5.6 s, the
pre-fix recursive probe test at 57.8 s, and a mistyped reverse run
command exited before testing within 0.26 s. Corrected runs passed.
The 12 GiB noswap workspace held source snapshots, compiler caches
and both databases. Only commands, source deltas, logs, results and
timing.json remain in `pg-ha-artifacts/pg-read.Cy25aT`.

## Prepared lookup placement and shuffled writes

On the cached-root revision, instrumenting each prepared message gave
the following median server CPU costs in µs per lookup. Each row covers
12 samples of 4,096 operations on 50k rows across int4, int8, UUID,
127-byte text, ASCII varchar and multibyte varchar. The remainder
includes input, timing overhead and other server threads.

| Depth and outcome | Bind | Execute | Sync | Remainder | Total |
|---|---:|---:|---:|---:|---:|
| 1 hit | 23.84 | 30.91 | 14.17 | 12.80 | 82.39 |
| 1 miss | 23.72 | 20.08 | 13.68 | 12.49 | 71.64 |
| 32 hit | 5.68 | 10.10 | 4.34 | 1.91 | 22.35 |
| 32 miss | 5.47 | 6.93 | 3.97 | 1.97 | 18.83 |

Both engines used CPU 6. Move just the Python client between CPUs
6, 8, 8, 6 on each connection. Each entry below divides the mean of
two Lisp server CPU measurements by the mean for C, hits / misses,
3,000 lookups per sample. Each lookup still has its own Sync.
Both engines used index scans. These diagnostics do not qualify RSS.

| Key | Serial shared | Serial separate | Depth 32 shared | Depth 32 separate |
|---|---:|---:|---:|---:|
| int8 | 2.39 / 2.50 | 2.36 / 2.16 | 3.39 / 2.72 | 3.08 / 3.11 |
| UUID | 3.18 / 3.03 | 3.16 / 3.18 | 3.97 / 3.16 | 3.45 / 3.14 |
| varchar, 127 bytes | 2.53 / 2.53 | 2.28 / 2.31 | 2.82 / 2.59 | 2.72 / 2.67 |
| varchar, 127 multibyte characters | 2.71 / 2.40 | 2.15 / 2.12 | 2.03 / 2.32 | 1.97 / 2.16 |

Keep the original CPU placement. UUID exceeded 3× in all four
configurations. An ASCII lookup table for UUID input saved 33 ns per
parse (24%) but serial hits took 4.8% more CPU and misses 2.1% less.
Sharing an admission token with cancellation saved about 48 bytes per
lookup and 5% on isolated outer Sync dispatch. Prepared CPU changes
ranged from −4.9% to +2.8%. Discarded both REPL trials.

### Shuffled write diagnostics

Using the [five shuffled cases](#shuffled-insert-page-reuse), count
writes and distinct block numbers per invocation of
`btree-insert-batch-unlocked`. The latter count includes branch and
metapage updates. Sum across calls. The executor typically publishes
64 rows at a time even with larger SQL batches. The final column
sums the self samples for write and the vectorized CRC routine in a
separate SB-SPROF run. These symbols also serve other paths.

| Key | Writes | Distinct blocks summed | Rows using a checked leaf hint | Write + CRC samples |
|---|---:|---:|---:|---:|
| int4 | 261,996 | 228,570 | 232,548 | 108/616 |
| int8 | 202,000 | 177,670 | 172,263 | 93/514 |
| UUID | 151,990 | 133,324 | 123,672 | 69/379 |
| varchar | 103,988 | 96,523 | 56,874 | 88/389 |
| text | 105,331 | 99,376 | 50,392 | 91/392 |

Even perfect coalescing inside a batch could remove only 6–13% of
these writes. The first full descent invalidates the remaining hints
because it can split a page. Measure the cost of spilling and writing
distinct pages before extending the route lifetime.

Increasing the resident dirty-page limit from 512 to 1,536 failed
to reduce setup CPU consistently. That trial kept 512. Each pair below shows
the default first. Fresh Lisp servers ran the same cases forward,
then in reverse at the larger limit. Each run checked row counts,
constraints, plans and one sample of 3,000 hits and misses each.
RSS covers setup through reads. CPU and allocation cover setup only.

| Key | CPU ms | Allocated MB | Ready MiB | Absolute peak MiB | Growth MiB |
|---|---:|---:|---:|---:|---:|
| int4 | 2,388 / 2,970 | 714 / 779 | 154.5 / 154.4 | 217.0 / 239.8 | 62.6 / 85.3 |
| int8 | 2,022 / 2,018 | 622 / 683 | 154.6 / 154.5 | 225.4 / 252.9 | 70.8 / 98.5 |
| UUID | 1,553 / 1,605 | 497 / 519 | 154.5 / 154.6 | 210.6 / 215.0 | 56.2 / 60.5 |
| varchar | 1,564 / 1,621 | 537 / 572 | 154.5 / 154.8 | 246.0 / 243.0 | 91.5 / 88.1 |
| text | 1,665 / 1,640 | 569 / 575 | 154.7 / 154.6 | 245.5 / 245.4 | 90.8 / 90.8 |

The phase and admission probes took 133 s summed over 355 s in
`pg-ha-artifacts/pg-frames.h2zsrI`. The placement, decoding and write
probes took 226 s over 350 s in `pg-ha-artifacts/pg-placement.xlQPaL`.
Both used serial jobs with one sampled SBCL image and a warm compiler
cache per private 12 GiB noswap tmpfs. The first placement warmup
drained only eight of 32 pending replies and failed after about 4.6 s.
The corrected 73 s run drained 256 replies at each depth. Exclude the
failed probe and the first isolated Sync probe, which inherited the
control session's admission credit. The outer probe checked that it
acquired and returned a credit. No production code changed.

## Grouped transaction writes

Trace successful writes by file descriptor target on the private
RAM disk with `strace -ff -y -s 0` for the whole Lisp server run,
including startup and shutdown. Timing comparisons exclude tracing.
Each cell gives write calls and decimal MB for the corresponding
directory. Temporary files include both scratch and publication spools.

| Shuffled key | Relations | WAL | Temporary files |
|---|---:|---:|---:|
| int4 | 72,822 / 597 | 9,380 / 599 | 15,836 / 203 |
| varchar | 65,295 / 535 | 8,368 / 537 | 10,064 / 149 |
| 127-byte text | 80,729 / 661 | 10,381 / 663 | 0 / 0 |

Relation writes averaged one page per call. Writing one
page directly from the validated record saved under 1% CPU for both
integer cases and text and increased allocation on all five cases.
In a second trial, grouping adjacent pages and using positional I/O
cut process write calls 31–62% and setup CPU 1.3–2.9%. Each trial
used two fresh servers per arm in opposite orders.

Like [mdwritev](../backend/storage/smgr/md.c), the transaction
[publication path](backend/storage/wal-page-publication.lisp)
writes contiguous blocks with a bounded vector. The
[WAL reader](backend/storage/wal-page-apply.lisp) stops the run before a
different relation, fork, nonadjacent block, gap or compressed image.
It allocates restoration scratch on demand. A selected split fault
point still observes one scalar write at a time through the selected
block. The regression test commits three WAL records and checks the
file lengths at the pause and the two following runs. Each run
completes before cache admission. The on-disk records are unchanged.
Only grouped transaction writes opt into positional I/O by default.
Scalar writes and maintenance keep their existing settings.

### Fresh server comparisons

Use the [shuffled cases](#shuffled-insert-page-reuse) on CPU 6 in
baseline, candidate, candidate, baseline order. Reverse the case order
on even passes. Each setup used a fresh C server and then a fresh Lisp
server. The table shows arithmetic means over two setups per revision.
Write calls include all process destinations. Allocation covers loading
and ANALYZE. The final column divides mean Lisp CPU by mean C CPU.

| Key | Write calls before → after | Lisp CPU ms before → after | Allocated MB before → after | New CPU / C |
|---|---:|---:|---:|---:|
| int4 | 98,848 → 37,746 | 2,384 → 2,388 | 717 → 720 | 4.76 |
| int8 | 86,458 → 34,969 | 1,989 → 1,990 | 625 → 628 | 5.28 |
| UUID | 71,450 → 27,969 | 1,576 → 1,535 | 501 → 503 | 4.88 |
| varchar | 84,210 → 50,952 | 1,543 → 1,514 | 537 → 551 | 3.82 |
| text | 91,773 → 63,046 | 1,546 → 1,540 | 569 → 579 | 4.15 |

The reduction in write calls held across keys. CPU gains were small
and allocation increased. All ten setups met the growth target.
Across three serial samples of 3,000 hits and three of 3,000 misses
per run, CPU passed 48/60 versus 36/60 previously. Both revisions
passed 60/60 growth comparisons. The new worst CPU ratio was 3.80×
and the worst growth ratio 2.89×. C int8 hit CPU ranged from about
21 to 31 µs across runs. This writer change does not establish a
read speedup.

For the final revision, each row shows C / Lisp in MiB for the run
with the higher Lisp growth through reads. Keep ready, absolute peak
and growth from the same run.

| Key | Ready | Absolute peak | Growth | Read CPU ≤3× |
|---|---:|---:|---:|---:|
| int4 | 14.4 / 153.8 | 42.8 / 221.3 | 28.4 / 67.5 | 11/12 |
| int8 | 14.3 / 154.1 | 39.1 / 225.8 | 24.8 / 71.7 | 10/12 |
| UUID | 14.1 / 153.8 | 39.7 / 209.9 | 25.6 / 56.1 | 12/12 |
| varchar | 14.3 / 153.8 | 62.1 / 248.4 | 47.8 / 94.6 | 8/12 |
| text | 14.2 / 154.1 | 68.5 / 249.0 | 54.3 / 95.0 | 7/12 |

### Million-row checks

Each run uses 500-row inserts and five samples of 20,000 serial
prepared reads per outcome. All 30 final read samples met both
targets. Worst CPU was 2.77× and worst growth 2.82×. Each memory
column gives C / Lisp in MiB through reads.

| Key and revision | Setup CPU s C / Lisp | CPU ratio | Ready | Absolute peak | Growth |
|---|---:|---:|---:|---:|---:|
| int8 before | 1.48 / 3.61 | 2.44 | 14.4 / 154.2 | 89.4 / 290.0 | 75.0 / 135.8 |
| int8 after | 1.49 / 3.71 | 2.50 | 14.4 / 154.0 | 89.6 / 295.2 | 75.2 / 141.2 |
| varchar before | 4.71 / 21.37 | 4.54 | 14.4 / 154.5 | 161.8 / 480.2 | 147.4 / 325.8 |
| varchar after | 4.82 / 29.39 | 6.10 | 14.2 / 154.1 | 161.6 / 568.5 | 147.4 / 414.4 |
| varchar repeat | 4.84 / 20.01 | 4.13 | 14.2 / 154.0 | 161.6 / 569.4 | 147.4 / 415.5 |

Varchar setup wrote 16.74 GB on all three runs. Grouping reduced
calls from 1.15M to 1.04M. Lisp allocation was 6.18 GB before and
6.23 / 6.21 GB after. GC took 0.84 s before and 1.65 / 0.73 s after.
The extra RSS appeared mainly during reads. Setup growth was 279 MiB
before and 284 / 281 MiB after. Investigate retained cache entries and
collection timing during reads before increasing the cache budget.

To isolate writer CPU, alternate the old and new apply functions in
25k-row slices on one connection. Repeat ABBA ten times, then use BAAB
on a fresh server. Both runs verified row counts, hits, misses and
prepared index use. Grouped CPU changed by +1.69% and −3.65%.
The large slowdown did not repeat. Keep the write-call savings and
track the higher peak. Reducing the bytes written for distinct dirty
leaves remains open.

### Verification and timing

Strict compilation, 958 selected cases (23,180 checks), 163 legacy
cases (1,177 checks), 60 wire comparisons and nine integration suites
passed. The crash-restart test observed 8,809 spilled branch reads
and 23 mixed spools. This tests process failure on tmpfs. Physical
replay took 38 s and shutdown 95 s. Verification took 354 s over
1,067 s with benchmarks between suites. The production and test loads
took 24 and 29 s, execution 3.96 s and the slowest lock upgrade test
1.00 s. Reuse the warm compiler cache per revision and time shutdown
separately. Jobs ran serially with up to two sampled SBCL images.

All jobs took 1,854 s over 1,989 s. The first alternating probe failed
after about 27 s because its last plan check looked up the SQL type
name. Excluded it and reran both orders with the generated key for
row zero. The private 12 GiB noswap workspace held live data, raw
traces, source copies and compiler caches. Commands, trace summaries,
source deltas, logs, paired results and timing.json remain in
`pg-ha-artifacts/pg-destinations.VtFqux`.

## Vectored write allocation and cache warmup

On a million varchar rows the 112 MiB cache reached 14,336 entries
during the first 20,000 reads, up from about 2,200 at the end of
setup. The first depth-32 diagnostic started at 182.5 MiB RSS, peaked
at 571.8 MiB during warmup, then settled near 297 MiB. Its startup
allocated 843 MB versus 377 MB on the repeat. With warm compiler
caches the depth-32 and serial runs peaked at 432 and 443 MiB through
reads. A separate full collection **after** measurement left 174 MiB
of live dynamic space in all three runs. This variation is consistent
with different collection timing. Cache occupancy alone cannot explain
the peak. The smaller 104 MiB trial retained 166 MiB and read 1,053 MB
for five hit samples versus 1,043 MB at 112 MiB, with no improvement
in peak RSS over the warm depth-32 baseline. Keep the 112 MiB limit.

The [vector writer](port/sbcl/files.lisp) used to bind each alien
structure to a loop variable twice per write. Keeping the array
dereference inside the slot access avoids a temporary object for
each binding. Like [mdwritev](../backend/storage/smgr/md.c), check
the remaining byte count before adjusting any vectors. The
[short-write test](t/rove/wal-dirty-page-tests.lisp) injects EINTR,
then two partial transfers. The second crosses a page boundary. Check
the retry offsets, unchanged stream position and complete bytes.

Alternate the original function and compiled revision in ABBA order
twice per vector size, 4,096 calls per sample against a private file
on tmpfs. The caller supplies the offsets and data. Median server CPU
and heap allocation per call were as follows.

| Pages | CPU ns before → after | Bytes before → after |
|---:|---:|---:|
| 2 | 570 → 537 | 208 → 16 |
| 4 | 1,211 → 1,133 | 400 → 16 |
| 8 | 2,218 → 2,107 | 784 → 16 |
| 16 | 4,375 → 4,026 | 1,552 → 16 |

During a million varchar inserts, alternating the original and revised
writer in BAAB order every 25,000 rows lowered total CPU in the revised
slices by 4.1%. Slices visit different parts of the index. Use the
fresh-server pairs below to assess whole workloads.

Run C then Lisp for each case on CPU 6, reversing the shuffled case
order for the revision. Use prepared serial index reads, five samples
of 20,000 each for hits and misses per million-row case and three of
3,000 each for the others. The shuffled batches in table order were
1,536, 1,408, 1,024, 768 and 500 rows. Arrows compare the original
and revised writer. CPU and allocation cover setup only. The last
column counts read samples within 3× C CPU.

| Rows and key | C ms | Lisp ms | CPU ratio | Lisp MB allocated | Reads passing |
|---|---:|---:|---:|---:|---:|
| 1M int8 | 1494 → 1494 | 3697 → 3769 | 2.48 → 2.52 | 2538 → 2537 | 10 → 10 |
| 260k int4 | 505 → 502 | 2457 → 2395 | 4.86 → 4.77 | 717 → 714 | 6 → 6 |
| 200k int8 | 387 → 384 | 2049 → 2013 | 5.30 → 5.25 | 625 → 619 | 5 → 2 |
| 150k UUID | 319 → 326 | 1549 → 1578 | 4.85 → 4.84 | 500 → 494 | 6 → 6 |
| 100k varchar | 395 → 395 | 1679 → 1541 | 4.26 → 3.90 | 557 → 535 | 3 → 6 |
| 100k text | 353 → 369 | 1622 → 1575 | 4.60 → 4.26 | 579 → 568 | 3 → 4 |
| 1M varchar | 4867 → 4974 | 21392 → 20812 | 4.39 → 4.18 | 6192 → 6181 | 10 → 10 |

RSS in MiB through reads, C/Lisp for each run, with each engine's
own ready value subtracted for growth.

| Rows and key | Ready | Absolute peak | Growth |
|---|---:|---:|---:|
| 1M int8 | 14.3/154.1 → 14.5/153.8 | 89.5/290.0 → 89.7/288.9 | 75.2/135.9 → 75.2/135.1 |
| 260k int4 | 14.2/154.2 → 14.2/153.9 | 42.5/220.3 → 42.7/221.7 | 28.2/66.1 → 28.5/67.8 |
| 200k int8 | 14.4/154.2 → 14.1/153.8 | 39.2/225.9 → 39.1/225.5 | 24.8/71.8 → 25.0/71.7 |
| 150k UUID | 14.4/154.3 → 14.2/153.8 | 40.1/210.7 → 39.7/211.8 | 25.7/56.4 → 25.4/58.1 |
| 100k varchar | 14.2/154.2 → 14.3/154.0 | 62.2/249.1 → 62.5/244.9 | 48.1/94.9 → 48.1/90.9 |
| 100k text | 14.2/154.2 → 14.2/154.0 | 68.4/251.5 → 68.4/249.4 | 54.2/97.3 → 54.3/95.5 |
| 1M varchar | 14.3/154.3 → 14.3/153.8 | 161.6/562.4 → 161.5/570.7 | 147.3/408.1 → 147.2/416.9 |

Setup allocated less in every case. CPU rose for million-row int8
and shuffled UUID. Only million-row int8 passed setup CPU. The
million-row varchar run still wrote 16.74 GB and growth increased
by 9 MiB. Read CPU passed 43 → 44 of 50 (worst 3.35× → 3.33×).
Four shuffled int8 and two text samples missed on the revision.
Growth passed all 50 both times (worst 2.89× → 2.87×). Neither
run reached 2× CPU on any read and both reached 2× growth on 22.
The allocation savings are repeatable within the writer. These
single fresh-server pairs cannot establish a read speedup.

The saved revision passed strict compilation, 958 selected Rove tests
(23,180 checks), 163 legacy tests (1,177 checks), 60 SQL comparisons
with C and all nine integration suites including physical replay and
shutdown. Crash and restart with a four-page dirty budget exercised
8,914 branch reads and 24 mixed spools. This tests process failure
on tmpfs only. The two verification jobs took 365.0 s over a span
of 1,025.7 s including intervening benchmarks. Shutdown took 94.5 s.
All 15 jobs ran serially for 1,288.5 s over 1,387.3 s with at most
two SBCL processes observed at 250 ms intervals. The local archive
`pg-ha-artifacts/pg-retention.qHFuh3` holds the source delta,
commands, logs, paired results and `timing.json`.

## Repeated leaf images and write destinations

On the million-row varchar setup, counters around the relation writers
recorded 6,725,787,648 bytes in 820,996 scalar writes and 1,447,575,552
bytes in 66,315 vectored writes. The WAL end advanced 8,230,688,148
bytes. Dirty scratch writes accounted for 125,108,224 bytes. These
are logical byte counts. WAL position includes framing and padding.
The three counts leave about 0.21 GB of the 16.74 GB process writes
unclassified. A separate SB-SPROF run collected 5,152 samples. The
largest self costs were write (14.7%), CRC32C (9.7%) and pread (7.1%).
The profile is directional because it sampled only part of server CPU.

Routing individual complete images through the vector writer to avoid
a scratch copy took 10.20 s CPU versus 9.92 s for the original in
alternating ABBA slices of 25,000 inserts. Allocation rose from 3,072
to 3,131 MB. The slices differ slightly in write volume. Drop that
prototype.

### How many bytes could a full image supply?

[PostgreSQL leaf inserts](../backend/access/nbtree/nbtinsert.c)
record an insertion offset and tuple. The [full-page decision](../backend/access/transam/xloginsert.c)
uses the redo point. To assess a design with a single dependency per
page, observe the full main-fork images during insertion. Keep the
first full leaf image for each relation and block as a reference.
Replace it when it predates the checkpoint, the old tuple area has
changed, the new upper boundary is higher or free space contains
nonzero bytes. Otherwise retain the new header and line pointers up
to lower, zero the gap, copy the new tuple bytes between the two upper
boundaries and take the suffix from the reference. Charge 16 bytes
per reuse for a reference and bounds. Each reference is a full image,
so reconstruction never follows a chain.

Use the five [shuffled setups](#vectored-write-allocation-and-cache-warmup)
and the million-row varchar setup on CPU 6. The observer sees the same
images as the encoder and leaves the WAL stream unchanged. The table
compares modeled savings against the observed WAL position advance.
MB are decimal. The last row uses a direct-mapped table indexed by
block modulo 4,096 with a full relation and block identity check.

| Key | Leaf images | Reused suffixes | WAL MB | Estimated MB saved | Share |
|---|---:|---:|---:|---:|---:|
| text | 76,322 | 71,134 | 664.6 | 444.9 | 67.0% |
| varchar(127) | 62,208 | 58,298 | 537.9 | 365.3 | 67.9% |
| uuid | 56,530 | 54,554 | 477.6 | 333.0 | 69.7% |
| int8 | 61,833 | 59,847 | 522.3 | 358.2 | 68.6% |
| int4 | 71,575 | 69,590 | 603.3 | 402.3 | 66.7% |
| 1M varchar | 959,290 | 919,575 | 8,230.7 | 5,689.0 | 69.1% |
| 1M varchar, 32 MiB | 959,285 | 467,071 | 8,232.3 | 3,233.8 | 39.3% |

For every shuffled reuse and every bounded million-row reuse, assemble
the page in a separate buffer and compare all 8,192 bytes to the actual
image. The unrestricted million-row diagnostic compared the suffix and
checked the gap only. Verify SQL counts, hit and miss payloads and prepared
index selection on the original server. Two preliminary shuffled probes
incorrectly used unshuffled keys in the read and plan checks. The final
probe used insertion order for both.

These are byte estimates. They exclude the work of retaining, locating
and validating the reference. The unrestricted million-row observer
held 19,862 reference pages, about 155 MiB of data, and reached 717 MiB
RSS. No observed reference was rejected by the checkpoint test. A
production design must enforce checkpoint, timeline, relation lifetime
and retention boundaries even when the previous image is unavailable.
Use a full record on the first write after a boundary. Validate the
base image independently of the home page and require byte-exact replay
after a torn write. Measure restart reads and CPU as well as foreground
cost before selecting a format.

The 32 MiB observer peaked at 466 MiB RSS. Its lower coverage favors
tracking the last full image address and the unchanged extent during
insertion over a second cache of complete pages. The local archive
`pg-ha-artifacts/pg-leaf.KUaABG` contains the exact diagnostic scripts,
source delta, results and timings. Serial jobs spanned 380.3 s with one
SBCL process observed at a time. Successful jobs took 262.1 s including
25.2 s of compilation and 60.8 s for the bounded probe. The two failed
oracle checks cost about 16.7 s combined, estimated to the last sample.

## Locating leaf references in WAL

A live probe kept 32,768 entries of eight 64-bit words (2 MiB).
Each slot recorded the relation and block, full image address and
tuple boundary, last published page LSN and upper boundary, a
diagnostic suffix checksum and the pending input LSN. A collision
loses reuse. Capture the old page LSN at plain insertion because
[dirty staging](backend/storage/wal-dirty-pages.lisp) clears it. An early
probe saw three changed suffixes after a plain insert in a batch.
Clear the pending evidence on any other main-fork write, including
splits and rebuilds. Require a matching previous LSN, decreasing
upper boundary, zero gap and reference within the checkpoint horizon.

For each reuse, read the full image and identity directly from the
original WAL segment. Check the relation, block, upper boundary and
page checksum. Reconstruct the entire page and compare every byte
against the stamped version. The shuffled cases also checked the
suffix CRC before selecting a reference. There were no CRC rejections
after invalidation. The million-row run omitted this early CRC test.

| Key | Full leaf images examined | Exact reconstructions | Estimated WAL MB saved |
|---|---:|---:|---:|
| text | 76,322 | 71,133 | 444.9 |
| varchar(127) | 62,208 | 58,298 | 365.3 |
| UUID | 56,530 | 54,552 | 333.0 |
| int8 | 61,833 | 59,846 | 358.2 |
| int4 | 71,236 | 69,251 | 400.2 |
| 1M varchar | 959,270 | 919,450 | 5,689.7 |

The million-row check reached 452 MiB RSS. Its extra verification
reads alone consumed about 7.54 GB. Keep those reads out of primary
publication by retaining the exact stamped image through commit.
The estimates still charge 16 bytes per reuse and exclude any
changes to record packing. All tests wrote ordinary full WAL.

Measure just the tracking hooks without reading references or emitting
compact pieces. Alternate 25k slices in ABBA order on one million-row
server and BAAB on a second. Tracking changed CPU by +3.17% and
−1.51% respectively. Summing matched slices across servers gives
20.39 s versus 20.23 s CPU and 6,190 versus 6,176 MB allocated.
Switching off the observer between slices reduces coverage. This
measures instrumentation cost only.

### Process crash and checkpoint boundary

On 100k varchar rows, save the compact pieces in a separate diagnostic
file, close it and kill the server. An independent Python decoder read
only the referenced full image and the pieces to construct each page.
It then fetched the full target from unchanged WAL for comparison.
Require each reference to point directly to the last full image
for that relation and block. Compare all final pages to the relation
before damaging the last 4 KiB of five pages selected from successful
reuses. Restart the unmodified server and compare all five repaired
pages byte for byte. Check the row count, 3,000 hits, 3,000 misses
and prepared index plan.

| Start of captured stream | Full references | Reconstructed pages | Final blocks | Decoder CPU s |
|---|---:|---:|---:|---:|
| Initial checkpoint | 3,959 | 67,149 | 1,984 | 0.50 |
| Checkpoint at 50k rows | 2,956 | 39,919 | 1,984 | 0.31 |

The second run rejected 997 older addresses. Every reference in the
second half pointed at or beyond the new checkpoint. The decoder
timings include the extra comparison read. Recovery itself used
existing full WAL. These tmpfs tests leave integrated compact replay,
power loss, timeline changes, concurrent writers, aborts, retention
and missing or corrupted references unverified.

The local archive `pg-ha-artifacts/pg-ref.BKM66n` includes the source
delta, scripts, logs and timings. Ten serial jobs took 211.1 s over
313.9 s with one SBCL process sampled at a time. Compilation took
25.4 s and the million-row reconstruction took 69.6 s. Keep the warm
compiler cache for paired runs and isolate the CPU measurements from
the verification reads.

## Preserving the leaf insertion history

[Plain inserts and rightmost runs](backend/access/btree/btinsert.lisp)
can add items without changing the existing tuple area. PostgreSQL's
[leaf redo](../backend/access/nbtree/nbtxlog.c) likewise distinguishes
plain inserts from posting-list changes. Capture the old page LSN
under the WAL batch lock before [dirty staging](backend/storage/wal-dirty-pages.lisp)
clears it. On further plain inserts, inherit it from the exact private
or shared dirty reference. A rewrite, split or pending publication
boundary clears the hint. A queued dirty page lacks the stamp already
assigned to its WAL image. Abandoning a private batch restores the
previous reference with its original hint.

The first version grew each dirty reference from 64 to 80 bytes on
the pinned SBCL. A single immutable field now stores either the resident
vector or the integer spill slot. This restores 64 bytes with a full
64-bit LSN and keeps slot zero distinct from a resident vector. The
[regression test](t/rove/wal-dirty-page-tests.lisp) checks both
resident and forced-spill runs, including ordered appends, interior
insertion, rewrite, batch abort and queued visibility.

### Saved revision checks

With the [WAL address probe](#locating-leaf-references-in-wal)
reading the saved references at stamping time, 313,084 of 328,129
shuffled leaf images qualified. All 313,084 reconstructed byte for
byte. The 100k varchar process-crash test with a checkpoint halfway
rejected 997 older addresses. After the kill, the independent decoder
matched 39,919 reconstructions and 2,956 full images, covering 1,984
blocks. The server repaired five damaged pages on restart using its
normal full WAL. The new field supplies only a candidate LSN. A future
encoder must still check completed publication, storage identity,
timeline, retention and redo boundaries before choosing a reference.

Repeat the five [shuffled setups](#vectored-write-allocation-and-cache-warmup)
twice each, alternating case order. Each setup used a fresh C then
Lisp server on CPU 6. Run the baseline, the larger layout twice,
the baseline again and the compact layout twice. No diagnostic hooks
were active. The table gives mean setup CPU in ms and mean Lisp MB
allocated. The last two columns give the final ratio of mean CPU
times and counts of serial read CPU samples within 3× C.

| Key | C before → final | Lisp before → final | MB before → larger → final | Final CPU / C | Reads before → final |
|---|---:|---:|---:|---:|---:|
| int4 | 499 → 510 | 2,340 → 2,376 | 710.4 → 714.7 → 710.5 | 4.66 | 6 → 12 |
| int8 | 383 → 379 | 2,158 → 2,012 | 621.7 → 625.4 → 619.1 | 5.31 | 6 → 3 |
| UUID | 320 → 324 | 1,538 → 1,551 | 494.4 → 497.1 → 496.4 | 4.79 | 9 → 9 |
| varchar | 472 → 393 | 2,266 → 1,561 | 535.1 → 537.2 → 543.8 | 3.97 | 9 → 9 |
| text | 371 → 357 | 1,708 → 1,536 | 567.9 → 569.6 → 568.9 | 4.30 | 11 → 11 |

Final RSS through reads in MiB, C/Lisp, from the run with greater
Lisp growth for each key.

| Key | Ready | Absolute peak | Growth |
|---|---:|---:|---:|
| int4 | 14.4/153.8 | 42.6/218.2 | 28.3/64.4 |
| int8 | 14.3/153.8 | 39.2/225.1 | 24.9/71.3 |
| UUID | 14.2/153.9 | 39.9/212.1 | 25.7/58.2 |
| varchar | 14.2/153.8 | 62.0/255.7 | 47.9/101.9 |
| text | 14.2/154.0 | 68.5/248.9 | 54.2/94.9 |

The larger layout added allocation on every key. The compact layout
removed the per-reference increase. Total varchar allocation still
ranged from 535 to 552 MB. Baseline varchar setup varied substantially
on both engines. No setup passed CPU. Read CPU passed 41 → 44 of 60,
with the final worst at 3.50× on int8. Growth passed all 60 both
times, final worst 2.87×. Two final CPU and 18 final growth samples
met 2×. These results establish no read speedup.

Strict compilation, 959 selected Rove tests (23,220 checks), 163
legacy cases (1,177 checks), 60 SQL comparisons with C, mixed crash
replay and all nine integration suites passed. The four final
verification jobs took 394.0 s over 551.6 s including intervening
benchmarks. Production and test loading took 24.5 and 29.6 s versus
3.9 s of Rove execution. Reuse the warm cache for iteration and time
shutdown separately (94.6 s). Across 15 serial jobs the sum was
1,075.6 s and elapsed span 1,240.6 s. At most two SBCL processes
were observed at 250 ms intervals. The local archive
`pg-ha-artifacts/pg-proof.GBOrXj` contains source deltas, commands,
logs, paired results and timings.

## Reconstructing leaf inserts from completed WAL

The [leaf codec](backend/storage/wal-page-image.lisp) preserves the
unchanged tuple suffix in a prior full image. Its 30-byte prefix
identifies the batch start and record bounds and stores the result
CRC32C and old tuple boundary. Copy the stamped header, line pointers
and new tuple area, then rebuild the zero gap and old suffix. The
caller must establish plain insertion and the exact predecessor.
Reject changed suffixes, invalid geometry and encodings that would
save no space. The reader checks the batch terminal, replay limit,
timeline, checkpoint, storage identity, page stamp and checksums.

Startup and physical replay share a directory of up to 8,192 record
addresses from completed batches. Keep at most 1,024 per batch and
clear the directory when the next batch would overflow it. Invalidate
the last record index before recycling its buffer, even if the next
read fails CRC validation. The [Rove cases](t/rove/wal-record-tests.lisp)
exercise interleaving, a shortened replay horizon, corruption on
disk and recovery after a failed read. A separate control probe
forced 8,193 distinct batches and observed scan 8,194 when revisiting
the first.

### Shadow reconstruction cost

Run the five shuffled setups above with seed 4404, one fresh Lisp
server per key on CPU 6. Observe stamped pages, retain full-image
metadata by block and reconstruct into a separate page against the
smaller of the current batch start and durable WAL position. Compare
all 8,192 bytes. Check row counts, prepared hits and misses and index
selection afterwards. Each revision ran once. CPU and allocation
cover only reconstruction. RSS covers the instrumented setup.

| Key | Exact / leaf images | Potential WAL reduction | µs/page before → reuse | Bytes allocated/page before → reuse | Ready / peak / growth MiB with reuse |
|---|---:|---:|---:|---:|---:|
| int4 | 69,251 / 71,236 | 66.5% | 45.54 → 33.30 | 101,298 → 40,948 | 154.8 / 313.2 / 158.3 |
| int8 | 59,847 / 61,833 | 68.4% | 54.23 → 33.77 | 126,724 → 41,841 | 154.6 / 311.7 / 157.1 |
| UUID | 54,554 / 56,530 | 69.6% | 44.27 → 32.85 | 104,668 → 42,633 | 155.0 / 284.8 / 129.8 |
| varchar | 58,298 / 62,208 | 67.8% | 45.41 → 36.04 | 110,013 → 46,208 | 154.6 / 314.6 / 160.0 |
| text | 71,187 / 76,375 | 66.8% | 49.61 → 41.10 | 118,740 → 54,909 | 154.7 / 330.9 / 176.2 |

Recycling the record buffer reduced reconstruction CPU from 15.02
to 11.15 seconds and allocation from 35.23 to 14.27 GB across
313,641 and 313,137 checks respectively. All selected pages matched.
Sparse probes (one in 251 candidates) lose locality. From the
single-batch reader to the final directory with buffer reuse,
cost fell from 2,453 to 1,022 µs and 7.10 to 2.91 MB per lookup
(1,247 and 1,245 checks). Most of that gain came from retaining
addresses across batches. The intermediate directory alone took
1,108 µs and 2.96 MB.

Production still emits full images. Subtracting the encoded byte
difference from the 2.804 GB of WAL would save 1.898 GB (67.7%)
under these assumptions. The probe observes completed full-image
batches. A mixed batch containing compact redo cannot currently
authorize a reference. Before enabling output, prove which full
images can serve as independent bases and avoid repeated scans of
whole records. Keep WAL reads off the publication path. The probe
gives no new end-to-end ratio against C.

The strict build, 961 selected tests (23,258 checks), 163 legacy
tests (1,177 checks), 60 SQL comparisons with C and the shuffled
6,206-row process-crash test passed on a private 12 GiB noswap
tmpfs. All nine integration suites passed, including physical replay
(37.8 s) and shutdown (95.0 s). These tests exercised production
full WAL. The final verification, eviction, exhaustive and integration
jobs took 389.7 s combined over 502.4 s with at most two sampled
SBCL processes. The local archive `pg-ha-artifacts/pg-refwal.1U8Ht2`
contains the source deltas, commands, measurements and timing ledger.
Three initial probe failures exposed an invalid replay limit ahead
of durable WAL. Only the probe changed its limit.

## When to retain a full leaf image

Use the [same shuffled workloads](#shadow-reconstruction-cost) on CPU 6.
Measure two independent choices in the control REPL. The first retains
up to 8,192 addresses as a forward scan validates page records and
decodes their batch terminal. The second keeps the last verified base
per direct-mapped slot, indexed by relation and block. Each hit needs
the same batch, record bounds and page identity within an unchanged
storage, checkpoint and timeline scope and a nondecreasing replay limit.
Only the reconstruction routine borrows the page. It checks the source
checksum. The probe compares the rebuilt page with the stamped bytes. The production reader still returns owned pages.

| Probe | Checks | Reconstruction µs/page | Allocated bytes/page | Extra scan CPU s | Extra scan GB allocated | Setup CPU s |
|---|---:|---:|---:|---:|---:|---:|
| Every 251st, on demand | 1,245 | 1,060 | 2,968,043 | 0 | 0 | 10.71 |
| Every 251st, forward | 1,248 | 103 | 80,985 | 1.88 | 5.54 | 11.39 |
| All, on demand | 313,202 | 36.04 | 46,429 | 0 | 0 | 21.66 |
| All, forward | 313,084 | 29.13 | 27,318 | 1.79 | 5.57 | 21.21 |
| All, 1,024 slots | 313,084 | 13.52 | 23,117 | 0 | 0 | 14.18 |
| All, 2,048 slots | 313,477 | 9.96 | 19,639 | 0 | 0 | 13.05 |
| All, 2,048 slots and forward | 313,084 | 4.06 | 1,917 | 1.87 | 5.54 | 13.03 |

Each row totals five fresh servers, one run per key. All comparisons
matched. Setup includes the observer, index maintenance and any extra
scan. Forward indexing removed all 491 sparse batch rescans, yet doing
its own validation pass cost more than it saved. Collect addresses
during existing replay only. No workload here exhausted 8,192 addresses
per server. A larger run must also test eviction.

The 2,048 slots hold up to 16 MiB of page data plus metadata. On demand
they served 296,742 of 313,477 lookups and cut process read volume
from 31.69 to 8.52 GB. RSS in MiB during instrumented setup follows.

| Key | On demand ready / peak / growth | With 2,048 slots ready / peak / growth |
|---|---:|---:|
| int4 | 154.9 / 311.9 / 157.0 | 156.7 / 288.6 / 131.9 |
| int8 | 154.9 / 310.0 / 155.2 | 154.9 / 286.4 / 131.5 |
| UUID | 154.9 / 287.6 / 132.7 | 155.0 / 259.1 / 104.2 |
| varchar | 155.0 / 317.1 / 162.2 | 155.1 / 299.6 / 144.6 |
| text | 154.9 / 330.6 / 175.6 | 155.0 / 356.4 / 201.5 |

Text growth rose 25.9 MiB. The observer retains pages while the writer
is active. Measure restart separately before assigning a replay budget.

### Periodic full batches

Can we avoid authorizing full images inside a mixed batch? Count batches
that actually stamp leaves. In the first and then every Nth such batch,
keep every full leaf as a base. In between, invalidate a base whenever
the encoder refuses a delta. Compare all periods against the same
stream of full WAL. Counting every batch instead gave just 0.31%
overall projected savings at N=2 because the selected batches often
had no leaves. The table gives projected reductions as a percentage of
WAL bytes. The unrestricted column allows bases from any batch.

| Key | Unrestricted | N=2 | N=4 | N=8 | N=16 | N=32 |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 66.5 | 39.9 | 57.4 | 61.5 | 56.2 | 40.9 |
| int8 | 68.4 | 41.4 | 58.8 | 62.5 | 56.3 | 42.9 |
| UUID | 69.2 | 41.5 | 59.3 | 62.0 | 54.4 | 42.0 |
| varchar | 67.8 | 40.5 | 53.8 | 50.4 | 37.0 | 21.7 |
| text | 66.8 | 39.1 | 50.7 | 45.9 | 32.7 | 19.9 |
| 1M varchar | 68.95 | 41.5 | 56.1 | 54.1 | 41.9 | 27.3 |

N=4 preserved 55.71% overall on the five smaller setups. N=8 reached
55.93% but lost ground on both string types. On a separate million-row
varchar run with batches of 768, N=4 saved a projected 4.50 GB of
8.02 GB. RSS was 154.9 MiB ready, 370.4 MiB peak and 215.5 MiB growth.
Start with N=4 for a writer trial. Keep references restricted to full
batches, and retain stamped pages separately for primary publication.
These estimates omit changes to record packing and segment boundaries.
The period probes ran the encoder only. No compact records were emitted.

All successful probes checked row counts, prepared hits, misses and
index plans. The first sparse smoke run still required the dense check
count and failed after 283 matching pages. The corrected assertion
uses the sampling interval. Commands, snapshot deltas and logs are in
`pg-ha-artifacts/pg-forward.VNcQ1U`. The 12 serial jobs on private noswap
tmpfs took 274.5 s over 315.0 s, including a 25.5 s warmup and about
5.3 s for the failed assertion. At most one SBCL was sampled at a time.

## Packed B-tree page searches

The int8 profile attributed 5.8% of hit samples and 1.6% of miss
samples directly to [binary search](backend/access/btree/btsearch.lisp).
These are small samples (484 and 364 respectively) at pipeline depth
32. As in PostgreSQL's [_bt_binsrch](../backend/access/nbtree/nbtsearch.c),
the comparator is on every step of the search. Tell SBCL once that
the page is the simple octet vector returned by storage or the page
builder. Inline the upper boundary and byte comparison locally. The
same code still checks line pointers, validates postings, decodes
segmented keys and falls back on holes.

On a page of 260 entries probe 521 present and absent
keys in permuted order. Check all returned values against the old
function before timing 500 repetitions. In reverse-order repeats,
mean search CPU fell 33%, 31% and 25% on int2, int4 and int8 leaves
and 30%, 29% and 21% on branches. Restricting the logical key type
gave no further saving.

### Paired shuffled reads

Use fresh C and Lisp servers on CPU 6, with the five shuffled setups
above. Run baseline, candidate in reverse order, polished candidate
in forward order, then baseline in reverse. The polish moved one
declaration and documented the page type. Each server runs three
3,000-read samples each of serial hits and misses. A separate live
test switched only the two B-tree functions on the same loaded server
at depth 32. Run 12,000 hits in ABBA order and misses in BAAB order
with A the original. Negative changes mean less CPU.

| Key | Serial CPU passes / 12 before → after | Same-server hit / miss CPU change | Setup CPU / C before → after | Setup MB allocated before → after |
|---|---:|---:|---:|---:|
| int4 | 10 → 7 | −1.7% / −3.7% | 4.87 → 4.67 | 710.4 → 710.6 |
| int8 | 0 → 7 | −1.0% / −2.2% | 5.21 → 4.99 | 625.9 → 619.1 |
| UUID | 10 → 6 | +7.2% / −1.9% | 4.77 → 4.87 | 497.8 → 497.7 |
| varchar | 5 → 12 | −8.5% / −3.4% | 3.97 → 3.91 | 542.7 → 544.0 |
| text | 9 → 10 | −3.1% / +1.9% | 4.31 → 4.23 | 569.4 → 567.9 |

Read CPU passed 34 → 42 of 60 and growth passed 54 → 60. The
polished candidate alone passed 19/30 CPU and 30/30 growth. Both
int4 and UUID lost CPU passes. UUID passed all six CPU comparisons
in the first candidate sweep and none in the second. The observed
same-server allocations differed by at most 8 bytes per read.
Keep the local search saving separate from the variable protocol
results. No shuffled setup met CPU.

Candidate RSS in MiB through reads, C/Lisp, selecting the run with
greater Lisp growth for each key.

| Key | Ready | Absolute peak | Growth |
|---|---:|---:|---:|
| int4 | 14.3/154.3 | 42.7/218.3 | 28.4/64.1 |
| int8 | 14.4/154.0 | 39.3/227.7 | 24.9/73.7 |
| UUID | 14.4/153.8 | 40.1/212.2 | 25.6/58.4 |
| varchar | 14.3/153.8 | 62.4/249.9 | 48.1/96.0 |
| text | 14.2/153.8 | 68.5/245.7 | 54.3/92.0 |

### Serial and pipelined int8

Alternate depths 1, 32, 32, 1 on each engine, with 6,000 prepared
reads per sample on the same connection. Keep Sync after every Execute.
The table reports mean server CPU in µs per lookup, plus Lisp allocation
and process read calls per lookup. Both depths used one Lisp write call
per lookup.

| Request | C CPU 1 → 32 | Lisp CPU 1 → 32 | Lisp bytes 1 → 32 | Lisp read calls 1 → 32 |
|---|---:|---:|---:|---:|
| Hit | 26.03 → 6.60 | 66.15 → 17.14 | 4,629 → 4,619 | 2 → 1.03 |
| Miss | 22.02 → 4.19 | 49.85 → 12.90 | 4,008 → 3,999 | 1 → 0.03 |

The backend thread accounted for over 99% of Lisp CPU in each
sample. Pipeline depth affected both engines strongly. Allocation
barely changed. Inspect the cost of waking the backend, reading a new
frame and publishing wait state. Separate those costs from the extra
read per hit. Retain depth one for qualification.

### Sorted holdouts and verification

Sort the inputs before loading and include multibyte varchar.
Use 5,000 lookups per serial sample. All four setups met both
targets. All 24 reads met 2× growth and 13 met 3× CPU, with the
worst CPU ratio 3.31×. RSS columns give C/Lisp MiB through reads.

| Key | Setup CPU / C | Read CPU passes / 6 | Ready | Absolute peak | Growth |
|---|---:|---:|---:|---:|---:|
| int4 | 2.16 | 0 | 14.4/153.8 | 40.3/203.5 | 25.9/49.6 |
| int8 | 2.17 | 3 | 14.4/154.2 | 38.5/202.2 | 24.1/48.0 |
| UUID | 2.15 | 6 | 14.2/153.9 | 38.7/186.0 | 24.5/32.1 |
| multibyte varchar | 1.82 | 4 | 14.4/154.0 | 59.8/230.3 | 45.4/76.3 |

Strict compilation passed, as did 961 selected tests (23,258 checks,
including the generated live-slot bounds property), 163 legacy tests
(1,177 checks), 60 C SQL comparisons, the 6,206-row process-crash
restart and nine integration suites. Physical replay took 37.7 s
and shutdown 94.3 s. Final verification and integration took 355.6 s
combined over 500.6 s. The local archive `pg-ha-artifacts/pg-bind.DRx1Ul`
holds source deltas, commands, measurements and logs. The 15 serial
jobs on 12 GiB noswap tmpfs took 954.0 s over 1,139.6 s with at most
two sampled SBCL processes. The first profiling attempt lost about
4.6 s to an unsupported reset option. The rerun reset the profiler
before starting it.

## Frontend frame buffers and wait state

Time the [previous int8 depth comparison](#serial-and-pipelined-int8)
with process CPU timers around each dispatch and selected callees.
The table gives mean µs per lookup. The remainder includes socket
input, frame assembly, loop checks and instrumentation. Timers add
overhead, especially for pipelined reads.

| Request | Depth | Bind | Execute | Sync | Remainder |
|---|---:|---:|---:|---:|---:|
| Hit | 1 | 23.48 | 27.71 | 14.47 | 10.52 |
| Hit | 32 | 7.52 | 11.41 | 6.31 | 1.67 |
| Miss | 1 | 21.76 | 18.02 | 13.57 | 8.92 |
| Miss | 32 | 7.21 | 7.61 | 6.13 | 1.60 |

The cost difference spans all three operations. A single input change
cannot account for it. PostgreSQL's [pq_getmessage](../backend/libpq/pqcomm.c)
reads into a reusable StringInfo. The [Lisp loop](backend/tcop/postgres.lisp)
can reuse the length word and exact-length body vectors through synchronous
dispatch. One ClientRead scope covers the type, length and in-memory
body. Spooling still marks each potentially blocking chunk separately.
The parser receives only complete vectors. Parse, Close, Describe and
Execute decode names or SQL. Bind decodes text and copies binary fields
before publication. A connection can retain 32,640 bytes of body data
plus vector overhead if all sizes up to 255 bytes occur. Other nonempty
messages keep owned storage.

The dispatch wrapper must preserve every return value across pending
slot recycling. Marking a MULTIPLE-VALUE-LIST result as dynamic extent
still allocated one cons for a single return value. A dynamic-extent
rest parameter to MULTIPLE-VALUE-CALL removed that allocation.

### Isolated frame processing

Read 60,000 sequences of Bind, Execute and Sync from a temporary
binary stream. Use body sizes 40, 5 and 0, replace SQL dispatch with
envelope validation and count 180,000 calls per pass. Reverse the order
for the second pass. Mean process CPU fell from 20.25 to 14.23 ms.
SBCL reported 8.64 MB allocated before and zero bytes in both final
timed loops. The initial candidate without typed header reads or
the rest parameter took 19.93 ms and allocated 2.88 MB. These are
control REPL measurements excluding socket waits and SQL.

The [short-read test](t/rove/logical-extended-protocol-tests.lisp)
overwrites a 255-byte Bind body, preserves a distinct CopyData
payload, checks the 256-byte path and truncates an Execute by one byte.
On real connections, bind two named portals to same-size distinct
values before executing either. All seven pairs matched C, including
binary bytea and int4, multibyte text, 255–257 byte bodies and a
1,048,593-byte Bind.

### Serial qualification

Use the [shuffled ABBA schedule](#paired-shuffled-reads). The first
candidate used separate termination checks. The final one shares
the check between memory and spool dispatch. Each row has twelve
serial pairs, including six on the final revision. RSS is C/Lisp MiB
from the candidate run with greater Lisp growth.

| Key | CPU passes before → after | Setup CPU / C after | Ready | Absolute peak | Growth |
|---|---:|---:|---:|---:|---:|
| int4 | 8 → 12 | 4.60 | 14.2/154.2 | 42.7/218.5 | 28.5/64.3 |
| int8 | 12 → 8 | 5.17 | 14.4/153.8 | 39.2/231.3 | 24.8/77.5 |
| UUID | 12 → 10 | 4.81 | 14.3/154.0 | 39.9/212.4 | 25.6/58.4 |
| varchar | 12 → 10 | 3.83 | 14.5/154.3 | 62.6/252.9 | 48.1/98.7 |
| text | 4 → 7 | 4.32 | 14.4/154.0 | 68.9/249.3 | 54.4/95.3 |

CPU passed 48 → 47 of 60 and growth passed 60 → 54. The final
revision passed 26/30 CPU and 24/30 growth. A single int8 run
accounted for all six growth failures at 3.13×. That server already
grew 53.5 MiB during setup. A full input cache would account for
less than 0.05 MiB. No shuffled setup met CPU.

Repeat the [sorted holdouts](#sorted-holdouts-and-verification)
on the final revision. All four setups passed CPU. Reads passed
16/24 CPU and 24/24 growth.

| Key | CPU passes / 6 | Setup CPU / C | Ready | Absolute peak | Growth |
|---|---:|---:|---:|---:|---:|
| int4 | 6 | 2.13 | 14.4/154.2 | 40.4/205.3 | 26.0/51.1 |
| int8 | 6 | 2.03 | 14.4/153.8 | 38.7/203.7 | 24.3/49.9 |
| UUID | 4 | 2.15 | 14.2/153.8 | 38.6/185.8 | 24.5/32.1 |
| multibyte varchar | 0 | 1.76 | 14.4/153.8 | 59.8/229.0 | 45.5/75.2 |

Repeat the two outliers on the final revision, then the baseline.
Shuffled int8 passed 4/6 CPU versus 6/6 on the baseline. Its C/Lisp
RSS in MiB was 14.3/154.0 ready, 39.3/225.3 peak and 25.0/71.3 growth.
Sorted multibyte varchar passed 6/6 versus 5/6. Its RSS was 14.3/154.2
ready, 59.5/230.5 peak and 45.2/76.2 growth. Both builds passed all
growth comparisons on repeat. The original failures remain in the
tables above.

### Allocation and regression checks

At depth 32, measure two warm samples of 6,000 hits and two of
6,000 misses per key on each revision. The saved code consistently
reduced allocation. CPU remained variable, including slower UUID
hits and misses. These samples exclude setup.

| Key | Bytes per hit before → after | Bytes per miss before → after | CPU µs per hit before → after | CPU µs per miss before → after |
|---|---:|---:|---:|---:|
| int4 | 4,511 → 4,381 | 3,906 → 3,780 | 18.40 → 15.95 | 15.02 → 12.52 |
| int8 | 4,619 → 4,474 | 4,004 → 3,859 | 17.84 → 18.05 | 14.68 → 13.07 |
| UUID | 4,715 → 4,553 | 4,068 → 3,911 | 17.45 → 18.50 | 14.05 → 15.20 |
| varchar | 4,839 → 4,615 | 4,317 → 4,102 | 17.74 → 17.54 | 14.09 → 13.85 |
| text | 5,588 → 5,334 | 5,076 → 4,817 | 19.14 → 18.45 | 16.05 → 15.34 |

Strict compilation, 964 selected tests (23,275 checks), 163 legacy
tests (1,177 checks), 60 integer SQL comparisons, the 6,206-row
process-crash restart and nine integration suites passed. Physical
replay took 37.7 s and shutdown 93.9 s. Final verification, portal
comparison and integration took 355.0 s over 573.3 s. The local
archive `pg-ha-artifacts/pg-frame.o8slxF` contains source deltas,
commands, measurements and logs. The 19 serial jobs took 1,022.3 s
over 1,230.8 s on private 12 GiB noswap tmpfs. At most two SBCL
processes were sampled. An early live comparison omitted the latency
list for the second client, costing about 3.6 s before rerun.

## Prepared reader registration and execution owners

The shuffled serial baseline passed 25/30 CPU and 30/30 RSS growth
comparisons at 3× C, and 0/30 and 12/30 at 2×. Worst ratios were
3.38× CPU and 2.96× growth. Each pair used 3,000 prepared reads.
RSS columns give ready, absolute peak and growth in MiB at the end
of the six samples. Setup CPU includes loading and ANALYZE.

| Key | Setup CPU / C | Read CPU passes at 3× | C RSS | Lisp RSS |
| --- | ---: | ---: | --- | --- |
| int4 | 4.42 | 6/6 | 14.4 / 42.8 / 28.4 | 182.1 / 249.5 / 67.4 |
| int8 | 5.27 | 4/6 | 14.5 / 39.4 / 24.9 | 154.0 / 227.6 / 73.6 |
| UUID | 4.31 | 4/6 | 14.4 / 40.1 / 25.7 | 154.4 / 210.0 / 55.6 |
| varchar(127) | 4.23 | 5/6 | 14.4 / 62.2 / 47.9 | 154.4 / 245.9 / 91.5 |
| text | 3.84 | 6/6 | 14.5 / 69.0 / 54.5 | 154.1 / 247.4 / 93.3 |

On int8 the owner wrapper ran three times per read. Its inclusive
timer includes SQL execution. An empty callback with the same binding
layout took 20.9–22.6 ms per 250,000 resumes, under 0.1 µs each.
The extra time with a separately compiled layout came from comparing
the layouts. Use the same layout for controls.

A control REPL trial retained the admitted relation and physical nodes
while acquiring fresh readers and validating storage before and after
registration. Both arms shared the revised TOAST check and cache
construction. At depth 32 the trial saved 62–69 bytes per read for
int4, int8, UUID and varchar, and 237–241 for text. CPU ranged from
4.5% faster to 1.8% slower. At depth one, shuffled int4 hits and text
misses cost 3.0% and 6.0% more CPU. Seven of eight ordered holdout
cases improved, including multibyte varchar hits and misses. These
are two samples per arm in ABBA order for hits and BAAB for misses,
12,000 reads per sample at depth 32 and 5,000 serial. The mixed
results don't justify sharing mutable plan metadata across portals.
No production changes from this trial.

The nine sequential jobs took 309.9 s in total. Scripts and logs are
in `pg-ha-artifacts/pg-owner.H9itM9`. Run `python3 live.py cklive2
ckserial cksorted` from the archived log directory to compare arms.

## Deferring cleanup callbacks until a failure

Six control REPL runs instrumented separate parts of prepared int8
lookups. At depth one, statement start took 3.03/2.81 µs per hit/miss,
including 1.67/1.83 µs for snapshot acquisition in a separate run.
Preparing portals for transaction end took 3.89/3.65 µs and finishing
the backend transaction took 2.80/2.58 µs. At depth 32 the corresponding
statement and two cleanup stages took 0.98/0.90, 1.80/1.68 and
0.91/0.81 µs. These inclusive CPU timers include instrumentation.
C checks the transaction completion count under ProcArrayLock in
`GetSnapshotDataReuse`. A fresh Lisp snapshot also settles pending WAL
publications and records a distinct concurrent index build origin.
This change preserves acquisition and release ordering.

Query owners now create a retry callback for an iterator, CTE state,
temporary owner or snapshot token only when its closer fails. The
callback keeps the resource and resolves the closer by name across
a live reload. A timeout test invokes the saved callback in isolation
before normal cleanup can release the token.

Shuffled serial runs used baseline, change, change, baseline, alternating
key order. Each run paired three hit and three miss samples of 3,000
reads per key with C. At 3×, CPU passed 47 → 52 of 60, RSS growth
60 → 60. At 2×, CPU passed 0 → 8 and growth 24 → 24. Ordered holdouts
used 5,000 reads per sample, including multibyte varchar. CPU passed
20/24 at 3× and 0/24 at 2×, growth 24/24 and 18/24 respectively.

| Keys | CPU passes before → after | Worst CPU / C | Worst growth / C | Setup CPU / C | C ready / peak / growth MiB | Lisp ready / peak / growth MiB |
| --- | ---: | ---: | ---: | ---: | --- | --- |
| int4 | 12 → 12 | 2.71 | 2.33 | 4.73 | 14.4 / 42.8 / 28.4 | 153.8 / 219.9 / 66.1 |
| int8 | 10 → 7 | 3.22 | 2.98 | 5.26 | 14.2 / 39.1 / 24.8 | 154.2 / 228.2 / 74.0 |
| UUID | 8 → 12 | 2.33 | 2.33 | 4.69 | 14.3 / 39.8 / 25.5 | 153.8 / 213.1 / 59.3 |
| varchar(127) | 7 → 10 | 3.19 | 1.91 | 3.94 | 14.2 / 62.2 / 48.0 | 153.8 / 245.3 / 91.6 |
| text | 10 → 11 | 3.02 | 1.71 | 4.10 | 14.4 / 68.8 / 54.5 | 153.8 / 246.7 / 93.0 |
| ordered int4 | 6/6 | 2.87 | 2.02 | 2.20 | 14.4 / 40.3 / 26.0 | 154.0 / 206.5 / 52.5 |
| ordered int8 | 6/6 | 2.89 | 1.97 | 2.22 | 14.4 / 38.6 / 24.2 | 153.9 / 201.6 / 47.6 |
| ordered UUID | 2/6 | 3.33 | 1.32 | 2.12 | 14.4 / 39.1 / 24.7 | 154.3 / 186.9 / 32.6 |
| ordered multibyte varchar(127) | 6/6 | 2.70 | 1.64 | 1.81 | 14.4 / 59.8 / 45.5 | 154.0 / 228.7 / 74.7 |

RSS shows the final sample of the changed run with largest Lisp growth
per key. The pass count alone overstates CPU improvement. Mean shuffled
varchar hits cost 69.19 → 73.31 µs in Lisp while C moved from 24.52
to 25.99 µs. Separate depth-32 runs with two samples of 6,000 hits
and misses saved 58–71 allocated bytes per lookup across all five keys.
Integer and UUID hits cost more CPU in those runs. Keep measuring
absolute CPU and the paired denominator across run orders.

The final strict compile, 965 selected test heads, 1,177 legacy
checks, 60 malformed SQL comparisons, 6,206-row crash replay and nine
integration suites passed in 367.1 s of job time. All 19 sequential
jobs took 1,140.1 s combined. The RAM disk was torn down after log
capture. Scripts, compressed build logs and results are in
`pg-ha-artifacts/pg-snapshot.u8cfKv`.

## Quota lookup and client placement

Five calls to `effective-query-temp-file-limit` took 0.07–0.13 µs
combined after subtracting the constant callback control. Each arm ran
two million calls twice in ABBA order with the default, 1024, -1
and 0 KiB. Preserve the checks on entry. C checks the quota on file
growth in [FileWriteV](../backend/storage/file/fd.c), while Lisp also
uses it for hash join partitioning and aggregate selection.

The shuffled indexed read baseline passed 28/30 CPU and 30/30 growth
comparisons. The worst CPU ratio was 4.70× on int4. A separate serial
control kept both servers on CPU 6 and moved the client between CPUs 6
and 10 on different cores, using ABBA for hits and BAAB for misses.
Each arm used 3,000 prepared reads with its own warmup. Both placements
passed 19/20 CPU comparisons. Mean ratios were 2.48× and 2.42×, worst
3.24× and 3.07×. Changing affinity alone did not resolve the variance.
Depth-32 profiles put writes, mutexes and B-tree searches among the top
costs. Writes and WAL checksumming together accounted for 18–21% of
int8 and text setup samples. Revisit full-page write volume.
