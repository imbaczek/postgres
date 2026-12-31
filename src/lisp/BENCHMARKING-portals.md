# Index descent, portals and query ownership

[Benchmarking guide](BENCHMARKING.md) · [Performance TODO](TODO-performance.md)

## Serial prepared read controls

The [P08 revision comparison](BENCHMARKING.md#p08-serial-prepared-reads-across-revisions)
showed a fresh-server CPU increase. To locate it, repeat the four warm
cases with thread CPU timers around frame reads and dispatch. Compare
`9e7930012ba` with `c8c099787e5`, then repeat with two instances of
`c8c099787e5`. Each placement has 32 matched batches of 3,000 requests
on four connection pairs shared across placements within each experiment.

| Builds | Client CPU | Median paired CPU change | Median absolute change | Absolute change over 10% |
|---|---:|---:|---:|---:|
| Old and new | 6 | −4.97% | 13.43% | 25/32 |
| Both new | 6 | −3.17% | 6.90% | 12/32 |
| Old and new | 10 | +8.41% | 16.12% | 24/32 |
| Both new | 10 | −1.15% | 11.58% | 17/32 |

On the newer server with a separate client CPU, reading frames took
14.74% of server CPU, Bind 34.38%, Execute 27.82% and Sync 19.27%
(median shares including timer overhead). Opening the equality cursor
accounted for 5.04% within the overall budget, included in Execute.
Its median paired change was −0.54%. The timings do not establish
which change caused the fresh-server slowdown. Retain the frozen
results and use same-build controls when assessing future changes.
The [original comparison](BENCHMARKING.md#p08-serial-prepared-reads-across-revisions)
ran without hooks. The instrumented records and checks are archived
at `../pg-ha-artifacts/pg-p08-path.yWA6IY`.

### Serial reads with duplicate servers

The [historical comparison](BENCHMARKING.md#p08-serial-prepared-reads-across-revisions)
spans ten commits. Compare `9e7930012ba` (A), `c8c099787e5` (B) and
`fd00180976f` (H) using two independent Lisp servers per revision and
one C backend per key type. All seven run on CPU 6. Reuse the four
warm cases above, with 50,000 keys and 3,000 serial prepared requests
per batch. Check rows, completion tags and prepared index use. Rotate
the measurement order and reverse it within each client placement.

Each placement has 32 matched batches across four key types, hits
and misses and four repetitions. Compare the sum of the two server
CPU samples per revision within a batch, then take the median paired
change. Each individual Lisp process also has its own ratio against
the shared C measurement. These are supplemental checks.

| Client CPU | B vs A CPU | B slower | H vs B CPU | H faster | H vs B allocation | Median absolute difference between H servers |
|---|---:|---:|---:|---:|---:|---:|
| 6 | +2.79% | 22/32 | −12.56% | 31/32 | −14.99% | 6.58% |
| 10 | +0.15% | 17/32 | −13.87% | 31/32 | −14.85% | 6.60% |

The earlier +13.21% between A and B on separate cores did not recur.
Key type still mattered. With clients on CPU 6 and 10 respectively,
int8 changed −6.43% and −3.00%, UUID +2.79% and −0.65%, varchar
+5.13% and +2.99%, and multibyte varchar +7.26% and +4.53%.
Two instances of B differed by more than 10% in 13/32 and 9/32
comparisons. The data do not identify a single cause of the historical
slowdown. H beat A in 61/64 comparisons across placements.

| Client CPU | Revision | CPU pairs ≤3× | CPU pairs ≤2× | Median CPU / C | Worst CPU / C |
|---|---|---:|---:|---:|---:|
| 6 | A | 64/64 | 39/64 | 1.960 | 2.477 |
| 6 | B | 63/64 | 37/64 | 1.964 | 3.772 |
| 6 | H | 63/64 | 60/64 | 1.751 | 3.040 |
| 10 | A | 64/64 | 27/64 | 2.045 | 2.615 |
| 10 | B | 64/64 | 28/64 | 2.054 | 2.627 |
| 10 | H | 64/64 | 55/64 | 1.787 | 2.251 |

On H, 32/32 per-server key, outcome and placement medians met 3×,
30/32 met 2×. The one UUID miss batch above 3× recorded zero GC
milliseconds. Each server's footprint includes setup and both placements.
Use the final observed VmHWM from the separate observer in `rss.jsonl`
minus that process's ready RSS. The raw `contrast.jsonl` field called
`peak` sampled current RSS. All eight H growth comparisons passed 2×,
worst 1.161×. Maximum absolute peaks for H / C were 200,388 / 49,440
KiB and growth was 40,340 / 34,740 KiB.

#### Isolating packed equality cursors

The B-tree change at `14534f73b11` is the only change to that file
between A and B. On one B server per key type, alternate its five
changed cursor functions with the earlier bodies recompiled in that
server. Switch between batches on the same connection. In an untimed
check of 100 int8 hits and 100 misses per implementation, each batch
recorded 100 leaf loads and 100 calls to the expected TID or span visitor.
The packed path appended a span only on hits. The first call-count
probe stacked two wrappers. Restore all observed functions between
arms to count each invocation once.

| Server / client CPU | Packed slower | Median CPU change | Median absolute change | Allocation change |
|---|---:|---:|---:|---:|
| 12 / 12 | 21/32 | +1.56% | 4.45% | +0.01% |
| 12 / 16 | 21/32 | +2.37% | 3.88% | +0.04% |

CPU 16 also ran the lightweight RSS observer for the separate
revision comparison. These unique keys exercise singleton lookups
and misses. They cannot establish the cost for duplicate postings.
The switch did not reproduce the earlier +13.62% on fresh servers.
Keep the packed cursor and retain the original
qualification results.

The [point read driver](t/varchar-point-read.py) supplied the queries
and checks. The archived drivers, raw observations and validation scripts
are in `../pg-ha-artifacts/pg-serial-contrast.Bd8VRn`. Run
`python3 -B detail.py` and `python3 -B confirm.py` there to verify the
pairing, source revisions, placement order and reported ratios.

## Index metapage probes

PostgreSQL's [_bt_getroot](../backend/access/nbtree/nbtpage.c) caches
metapage fields and checks the named root. Two read-only experiments used
50,000 rows, prepared equality scans and depth 32. Each trial checked
12,288 keys, command tags and results. The driver also checked that the
prepared statement opened an equality cursor. Each version ran eight
alternating trials for hits and eight for misses.

Holding the root and level fixed for one unchanging tree saved 4–6% CPU
and about 178 bytes per probe. That experiment checked the fields between
trials. It supplied an estimate of potential savings, with no provisions
for concurrent mutation.

A second prototype took the WAL and storage locks, excluded replacements,
dirty metadata and deferred storage, and read the header only if the clean
cache held both the metapage and its named root. A miss used the existing
[metapage reader](backend/access/btree/btree.lisp). Median CPU in ms per
trial and bytes allocated per probe were as follows.

| Key | Hit CPU before / after | Miss CPU before / after | Hit bytes before / after | Miss bytes before / after |
|---|---|---|---|---|
| int4 | 336.96 / 324.59 | 274.17 / 259.52 | 8,702 / 8,619 | 8,087 / 8,007 |
| UUID | 369.48 / 363.13 | 295.10 / 280.36 | 9,732 / 9,654 | 9,031 / 8,951 |

Both prototypes ran in disposable servers. These measurements include
concurrent verification on other cores.

### Reading cached index metadata

The [buffer manager](backend/storage/bufmgr.lisp) checks for private
replacements and visible WAL pages before taking the storage lock.
[SMGR](backend/storage/smgr.lisp) checks the storage domain and deferred
owner. The cached metapage provides two scalar fields and the resident
nonzero root proves the file had at least two blocks. The reader retains
no page references. The subsequent root read still observes the newest
version. Shortening a relation through SMGR invalidates the cache. External
truncation of an open file can go unnoticed until invalidation or eviction.

Four alternating trials per version repeated the depth 32 experiment
with the implemented reader and temporary lookup keys allocated on the
stack. CPU is median ms per 12,288 probes. Allocation is bytes per probe.

| Key | Hit CPU before / after | Miss CPU before / after | Hit bytes before / after | Miss bytes before / after |
|---|---|---|---|---|
| int4 | 298.52 / 287.40 | 252.51 / 243.25 | 8,699 / 8,521 | 8,087 / 7,912 |
| UUID | 358.37 / 329.61 | 277.40 / 269.61 | 9,743 / 9,556 | 9,032 / 8,855 |

A separate REPL trial timed just the metadata read, six runs of 20,000
calls per version. With both pages resident, median CPU fell from 654 to
202 ns per call and allocation fell from 175 bytes to zero. A one-page
cache that could hold only the metapage exposed the cost of the extra
lookup on fallback, from 653 to 869 ns. With a raw page vector shadowing
the metapage, CPU rose from 1,367 to 1,484 ns in the shared map and from
1,266 to 1,430 ns in a batch. Those vectors exercise the copying branch.

The [regression test](t/rove/wal-dirty-page-tests.lisp) makes the extent
lookup fail if called on a clean hit. It checks SQLSTATE and message for
unstamped pages, corrupt metadata and incomplete storage. The split stress,
reader/DDL handoff, storage integrity, index build, physical replay and
shutdown checks also passed.

After the tests stopped, fresh server pairs used 50,000 rows, three samples
of 3,000 lookups, CPU 6 and `--skip-allocation`. Each CPU column gives the
ratio of median server times for hits / misses. Serial RSS values are
maxima in MiB for C / Lisp. The last column gives the ratio of peak growth
over ready at depths 1 / 32. The text holdout used 127 bytes throughout.
Both varchar cases used lengths from 60 through 127.

| Key | Serial CPU | Depth 32 CPU | Ready | Peak | Growth | Growth ratio 1 / 32 |
|---|---|---|---|---|---|---|
| int4 | 3.54 / 3.80 | 6.24 / 5.45 | 14.1 / 155.5 | 27.4 / 194.3 | 13.4 / 38.8 | 2.90 / 2.91 |
| UUID | 3.32 / 2.74 | 4.39 / 4.75 | 14.2 / 155.3 | 31.5 / 203.9 | 17.3 / 48.6 | 2.81 / 3.01 |
| int8 | 3.65 / 3.58 | 4.90 / 5.39 | 14.2 / 155.4 | 27.9 / 194.4 | 13.7 / 39.0 | 2.85 / 2.85 |
| varchar(127) | 4.36 / 3.95 | 5.31 / 5.09 | 14.2 / 155.2 | 47.4 / 229.0 | 33.2 / 73.8 | 2.23 / 2.25 |
| text | 4.04 / 3.91 | 5.44 / 5.67 | 14.2 / 155.3 | 49.3 / 227.0 | 35.1 / 71.6 | 2.04 / 2.09 |
| unprepared varchar(127) | 2.93 / 3.14 | 5.01 / 4.64 | 14.2 / 155.3 | 47.6 / 229.1 | 33.4 / 73.8 | 2.21 / 2.25 |

All six serial RSS comparisons passed. No case passed both serial CPU
comparisons. At depth 32, UUID narrowly missed the RSS target. A separate
int8 CPU profile attributed 2.8% of hit samples and 3.7% of miss samples to
relation registration, including the code that reserves pending requests.
The metapage read accounted for 1.7% and 2.4%, respectively.

An experiment in disposable servers granted uncontended reads while
holding the relation mutex for the initial ownership check. It checked the
quota for the complete set and retained the pending request for waits.
Eight alternating trials per version at depth 32 saved 220–223 bytes per
lookup. Median CPU per 12,288 probes fell from 296.97 to 295.31 ms for
int4 hits and 250.75 to 242.86 ms for misses. UUID hits fell from 334.43
to 331.51 ms and misses from 270.98 to 263.70 ms. Both hit improvements
were below 1%. A larger gain will require work beyond reader registration.

## Granting relation access without a wait

PostgreSQL's [LockAcquireExtended](../backend/storage/lmgr/lock.c) grants
a lock immediately when neither holders nor waiters conflict. The Lisp
[relation lock manager](backend/access/transam/xact-relation-locks.lisp)
now checks the whole request under the same mutex used to look for existing
ownership. If the gates allow access, it checks the quota and records all
read and write modes before releasing the mutex. A blocked request still
reserves capacity before sleeping. An overlapping write covers admission
for a read, and both modes remain registered. Catalog revalidation follows
the grant outside the mutex.

The [executor](backend/executor/exec_relation_access.lisp) removes duplicates
in its private list and skips empty TOAST fields on a fresh relation
specification. Recapturing a relation after TOAST storage is dropped
clears the previously recorded identities.

Eight alternating trials per version used the same prepared scans, one
server per type, 50,000 rows and depth 32. Each trial checked 12,288 probes,
including rows and completion tags. The harness also checked the prepared
index cursor. Two preliminary runs overlapped verification
on other cores. All eight CPU medians fell in the first run and four fell
in the second after refactoring. The table shows the isolated rerun.
CPU is median server ms per trial and allocation is bytes per probe.

| Key | Hit CPU before / after | Miss CPU before / after | Hit bytes before / after | Miss bytes before / after |
|---|---:|---:|---:|---:|
| int4 | 282.14 / 282.36 | 238.71 / 237.81 | 8,523 / 8,202 | 7,911 / 7,592 |
| int8 | 294.22 / 292.09 | 244.03 / 242.17 | 8,918 / 8,601 | 8,278 / 7,959 |
| UUID | 322.47 / 315.03 | 263.33 / 253.16 | 9,557 / 9,237 | 8,852 / 8,535 |
| varchar(127) | 396.41 / 388.49 | 300.01 / 297.17 | 10,623 / 10,308 | 9,745 / 9,426 |

Allocations fell by 315–321 bytes per probe. CPU varied from a 0.08%
increase for int4 hits to a 3.86% decrease for UUID misses.

The [point read driver](t/varchar-point-read.py) then ran paired comparisons
against C on CPU 6 with fresh servers, 50,000 rows, three samples of 3,000
probes and allocation tracking disabled. Serial runs determine qualification.
Depth 32 helps separate processing time from round trips. Both CPU columns
show Lisp / C median ratios for hits followed by misses. The serial memory
columns show maxima in MiB for C / Lisp. The last column compares growth
above each engine's ready RSS at the two depths. Text uses 127 bytes and
varchar varies from 60 to 127 bytes. All but the last case are prepared.

| Key | Serial CPU | Depth 32 CPU | Ready | Peak | Growth | Growth ratio 1 / 32 |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 3.79 / 3.65 | 5.10 / 5.05 | 14.5 / 155.3 | 27.7 / 193.5 | 13.3 / 38.2 | 2.88 / 2.88 |
| UUID | 4.54 / 4.76 | 4.78 / 5.26 | 14.2 / 155.5 | 31.2 / 212.5 | 17.0 / 57.0 | 3.36 / 3.31 |
| int8 | 3.48 / 3.46 | 4.64 / 5.22 | 14.3 / 155.3 | 28.1 / 194.4 | 13.8 / 39.1 | 2.84 / 2.86 |
| varchar(127) | 4.12 / 3.66 | 4.78 / 4.84 | 14.2 / 155.5 | 47.6 / 229.1 | 33.4 / 73.6 | 2.20 / 2.21 |
| text | 4.58 / 4.32 | 7.27 / 6.36 | 14.2 / 155.3 | 49.3 / 232.9 | 35.1 / 77.6 | 2.21 / 2.18 |
| unprepared varchar(127) | 2.99 / 2.91 | 5.40 / 5.16 | 14.4 / 155.4 | 47.8 / 229.9 | 33.4 / 74.5 | 2.23 / 2.20 |

Only unprepared varchar passed both serial CPU comparisons. Every serial
case except UUID met the RSS target. Serial peaks reached 49.3 MiB for C
and 232.9 MiB for Lisp.

Four more fresh serial UUID pairs ran in the order before, after, after,
before. Lisp grew by 47.7, 52.5, 57.0 and 55.7 MiB, or 2.76×, 3.05×,
3.33× and 3.24× C. Both revisions missed at least once. Both new runs
missed, so a regression remains possible. All four had already reached
their high-water mark by the end of the first timed hit batch and stayed
there through the misses. Measure seeding, validation and warmup separately
to locate the peak.

## Bounding transient server allocations

The [launcher](boot.lisp) used to limit collections to a 32 MiB allocation
interval during loading and restore an interval up to 64 MiB afterward.
It now keeps the 32 MiB ceiling. [Server startup](backend/tcop/postgres.lisp)
applies the same bound when called directly for normal server startup.
Both respect smaller intervals.
C [resets MessageContext](../backend/tcop/postgres.c) at each query cycle.
The Lisp server uses automatic collection for temporary objects, so the
interval affects how much transient data can accumulate across commands.

The ordinary launcher reported 32 MiB at runtime. A saved server image
built with `--gc-threshold-kib 16384` kept its 16 MiB setting. A benchmark
launcher calling `pg:main` directly with a 64 MiB request reported 32 MiB.
Each configuration exited cleanly and reopened an indexed table on restart.

### Separating setup from indexed reads

An instrumented UUID trial sampled the high-water mark every 5,000 rows
during insertion. Allocation and collection CPU cover the whole workload,
including setup, validation, warmup and the control probes. Intervals were
set through the control connection on fresh processes running the baseline
source. Each interval had one trial.

| Interval MiB | Ready MiB | After 50,000 inserts MiB | Peak MiB | Allocated MiB | Collection CPU ms |
|---|---:|---:|---:|---:|---:|
| 64 | 155.4 | 200.3 | 201.5 | 710.6 | 31.0 |
| 32 | 155.6 | 182.0 | 183.6 | 711.0 | 52.0 |
| 16 | 155.4 | 188.4 | 188.5 | 709.5 | 90.7 |

The 32 MiB trial had the lowest peak. Collection CPU increased and total
allocation barely changed. Most growth occurred while loading rows. The
64 MiB run had already grown by 44.9 MiB before ANALYZE.

The updated source then ran the serial point read comparison through the
ordinary launcher without control probes during timing. CPU ratios show
hits / misses. Memory columns show C / Lisp maxima in MiB. The two repeats
used fresh processes.

| Key | CPU | Ready | Peak | Growth | Growth ratio |
|---|---:|---:|---:|---:|---:|
| int4 | 3.68 / 3.77 | 14.4 / 155.1 | 27.5 / 160.4 | 13.1 / 5.2 | 0.40 |
| UUID | 4.34 / 4.33 | 14.4 / 155.1 | 31.7 / 188.7 | 17.3 / 33.6 | 1.94 |
| int8 | 2.78 / 2.68 | 14.1 / 155.1 | 27.8 / 160.4 | 13.7 / 5.2 | 0.38 |
| varchar(127) | 4.71 / 4.17 | 14.1 / 155.2 | 47.6 / 240.1 | 33.6 / 84.9 | 2.53 |
| text | 3.11 / 3.09 | 14.2 / 155.2 | 49.5 / 226.4 | 35.2 / 71.2 | 2.02 |
| unprepared varchar(127) | 3.30 / 3.10 | 14.3 / 155.2 | 47.6 / 245.7 | 33.3 / 90.5 | 2.72 |
| int4 repeat | 4.16 / 4.29 | 14.4 / 155.2 | 27.7 / 160.4 | 13.4 / 5.2 | 0.39 |
| UUID repeat | 3.62 / 3.83 | 14.4 / 155.3 | 31.6 / 188.7 | 17.1 / 33.4 | 1.95 |

UUID growth stayed below 2× C twice. Varchar growth increased versus the
previous sweep, particularly the unprepared case at 90.5 MiB versus 74.5.
Both varchar runs stayed within 3×. Only int8 passed both CPU comparisons
in the main sweep. Keep measuring CPU and long string memory separately.

### Regression checks with a 32 MiB interval

Both engines ran on CPU 6 in separate processes. P11 compared median CPU
over 31 samples on 12,000 rows for each type and query shape. Storage
compared each of three fresh pairs separately for each case. Each scan
workload ran 400 scans, rewrites used 36,000 rows and each P07 workload
ran 100 cycles. Memory columns are independent maxima in MiB for C / Lisp.
Maximum ratios are computed within matching workloads.

| Suite | CPU passes | Max CPU | Ready | Peak | Growth | Max growth ratio |
|---|---:|---:|---:|---:|---:|---:|
| P11 primary | 12 / 12 | 2.597 | 14.2 / 155.3 | 24.8 / 158.3 | 11.0 / 3.1 | 0.286 |
| P11 holdout | 8 / 8 | 2.489 | 14.2 / 155.2 | 25.2 / 158.9 | 11.0 / 3.7 | 0.335 |
| P11 shuffled | 8 / 8 | 2.516 | 14.1 / 155.2 | 25.2 / 158.8 | 11.0 / 3.8 | 0.342 |
| P08 arrays | 9 / 9 | 2.587 | 14.4 / 155.2 | 18.9 / 156.0 | 4.6 / 0.8 | 0.175 |
| P09 rewrites | 9 / 9 | 2.762 | 14.4 / 155.2 | 30.0 / 171.9 | 15.6 / 17.3 | 1.114 |
| P07 sweep 1 | 14 / 15 | 3.008 | 14.4 / 155.1 | 25.5 / 157.0 | 11.1 / 2.0 | 0.208 |
| P07 sweep 2 | 15 / 15 | 2.821 | 14.4 / 155.3 | 25.2 / 157.1 | 11.0 / 1.9 | 0.192 |

The only miss was autocommit in sweep 1. Its three pairs measured 2.871×,
2.745× and 3.008× C CPU. Every growth ratio stayed below the 2× stretch
target. The separate [P10 sweeps](BENCHMARKING-storage.md#foreign-keys-with-a-32-mib-collection-interval)
include repeated connections and three additional holdouts.

## Equality cursor descent

PostgreSQL's [_bt_returnitem](../backend/access/nbtree/nbtsearch.c)
copies the next heap TID from the current page position into the scan
descriptor. The [Lisp cursor](backend/access/btree/btequal.lisp) now consumes
the list of decoded TIDs directly. It shares the unread suffix with clones
and returns a fresh pair so callers cannot change another cursor's results.
A single child needs only a pending block and level. A vector of candidate
blocks still needs a frame to remember the next sibling. The linear search
for pages with unused slots keeps the vector result even for a single child,
which prevents the insertion code from treating it as a definite target.

A control-session prototype extended the original cursor structure and
alternated the two implementations on one server per type. Eight trials
per version and outcome each checked 12,288 prepared probes at depth 32
against 50,000 rows. CPU is median server ms per trial and allocation is
median bytes per probe.

| Key | Hit CPU before / after | Miss CPU before / after | Hit bytes before / after | Miss bytes before / after |
|---|---:|---:|---:|---:|
| int4 | 284.95 / 282.39 | 238.48 / 236.18 | 8,197 / 8,039 | 7,588 / 7,526 |
| int8 | 315.02 / 312.36 | 240.89 / 239.63 | 8,591 / 8,437 | 7,956 / 7,889 |
| UUID | 331.93 / 327.54 | 264.73 / 265.57 | 9,233 / 8,973 | 8,527 / 8,368 |
| varchar(127) | 375.20 / 375.42 | 297.89 / 303.19 | 10,302 / 10,050 | 9,423 / 9,256 |

Allocation fell in every comparison. CPU fell in five of eight comparisons.
The largest improvement was 1.3% for UUID hits and the largest increase
was 1.8% for varchar misses.

The final cursor implementation removed the optional vector-only path.
Fresh paired servers used CPU 6, 50,000 rows, three samples of 3,000 probes
and no allocation sampling. CPU ratios show hits / misses. Serial memory
columns show C / Lisp maxima in MiB. The last column gives the growth
ratios for serial reads and depth 32.

| Key | Serial CPU | Depth 32 CPU | Ready | Peak | Growth | Growth ratio 1 / 32 |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 3.46 / 3.68 | 4.57 / 4.86 | 14.3 / 155.1 | 27.6 / 161.7 | 13.3 / 6.5 | 0.49 / 0.43 |
| UUID | 3.80 / 4.01 | 5.03 / 4.66 | 14.3 / 155.3 | 31.5 / 188.5 | 17.2 / 33.2 | 1.93 / 1.94 |
| int8 | 3.82 / 3.75 | 4.95 / 5.15 | 14.2 / 155.3 | 27.9 / 160.4 | 13.7 / 5.0 | 0.37 / 0.41 |
| varchar(127) | 4.01 / 3.67 | 5.47 / 5.05 | 14.2 / 155.4 | 47.4 / 244.3 | 33.2 / 88.9 | 2.68 / 2.68 |
| text | 4.90 / 4.36 | 5.69 / 5.46 | 14.5 / 155.3 | 49.7 / 226.2 | 35.2 / 70.9 | 2.02 / 2.00 |
| unprepared varchar(127) | 2.63 / 2.48 | 5.62 / 5.19 | 14.2 / 155.4 | 47.6 / 239.2 | 33.4 / 83.7 | 2.51 / 2.72 |

Every growth ratio passed. Only unprepared varchar passed the serial
CPU target for both outcomes. Prepared serial CPU reached 4.90× C for
text hits. The alternating trials provide a better estimate of the
cursor change than differences between independent qualification runs.

A separate depth 32 CPU profile sampled 120,000 prepared varchar hits
and 120,000 misses. Of 899 hit and 763 miss samples,
`smgr-read-clean-page-locked` appeared in 13.9% and 8.4% respectively.
Its physical read path accounted for 9.5% and 4.6%. These inclusive
percentages overlap.

### Relation pages and transaction status reads

A second alternating experiment compared 512 and 2,048 clean relation
pages on the updated code. Each trial reset the cache and replayed the
same 4,096 probes once before timing three passes. As above, each
column compares medians across eight trials per setting. CPU is in ms.
Read counts come from the server process's `syscr` counter, which includes
socket reads and cached file reads. They do not measure physical device I/O.

| Key | Hit CPU | Miss CPU | Hit reads | Miss reads |
|---|---:|---:|---:|---:|
| int4 | 300.42 / 294.61 | 251.55 / 273.47 | 12,672 / 12,672 | 384 / 384 |
| int8 | 296.90 / 291.73 | 252.63 / 267.33 | 12,672 / 12,672 | 384 / 384 |
| UUID | 337.48 / 315.94 | 267.72 / 272.44 | 16,484 / 12,672 | 384 / 384 |
| varchar(127) | 399.12 / 341.24 | 309.84 / 285.11 | 31,326 / 12,672 | 6,619 / 384 |

Varchar hit CPU fell 14.5%. The integer miss counts stayed the same and
CPU rose for both widths. The production limit remains 512 pages.

A separate run counted calls inside the server. On a warmed int4 index,
4,096 hits made 4,096 transaction status byte reads and zero relation
page reads in the backend thread. An equal number of misses made neither.
For varchar, process-wide counters recorded 4,096 status reads and 6,218
relation reads on hits, then zero and 2,081 on misses. Process-wide
counts can include other workers.

[PostgreSQL](../backend/access/transam/clog.c) reads status bits from an
SLRU page. [The Lisp implementation](backend/access/transam/clog.lisp)
used a seek and a byte read for each uncached status in that run.
A cache experiment must
preserve pending commit visibility, transaction ID reuse, stream replacement,
truncation checks and replay.

## Positional transaction status reads

[Transaction status lookup](backend/access/transam/clog.lisp) now uses the
same positional I/O as [relation storage](port/sbcl/files.lisp).
It reads one byte at the required offset without moving the stream position.
Writers hold the status lock while replacing the two bits for one transaction.
They read the stored byte directly so they cannot publish a pending commit
from another slot. A write completes before the pending entry is removed.
The existing WAL and fsync rules still govern durability.

PostgreSQL caches a finished transaction in
[TransactionLogFetch](../backend/access/transam/transam.c) and uses
[SLRU pages](../backend/access/transam/slru.c) for misses.
The Lisp server still checks the file on uncached lookups. A standby must
[detect truncation](t/storage-integrity.py) even after a successful read.
The statement-local visibility cache retains its existing lifetime.

In a warm SBCL session, 50,000 reads of one byte took 19.84 ms of CPU with
seek and read, and 10.23 ms with positional I/O. Both measured zero heap
allocation. The first positional prototype allocated about 16 bytes per
call until the foreign function wrappers were inlined.

### Indexed reads

For the alternating trials, only the read function changed in the running
server. Each arm ran eight trials on 50,000 rows. Each trial warmed 4,096
probes and timed three passes at depth 32. Columns show median buffered /
positional results. Read volume uses process-wide `rchar` bytes per probe,
including socket traffic.

| Key | Hit CPU ms | Miss CPU ms | Hit bytes read | Miss bytes read | Hit bytes allocated | Miss bytes allocated |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 304.73 / 300.60 | 259.27 / 255.79 | 60 / 48 | 47 / 47 | 8,038 / 8,038 | 7,524 / 7,524 |
| int8 | 307.64 / 306.70 | 240.29 / 239.26 | 74 / 62 | 61 / 61 | 8,437 / 8,437 | 7,887 / 7,886 |
| UUID | 339.29 / 353.66 | 287.54 / 289.40 | 2,584 / 2,573 | 78 / 78 | 8,974 / 8,976 | 8,369 / 8,369 |
| varchar(127) | 382.78 / 376.90 | 303.73 / 306.32 | 12,578 / 12,566 | 4,286 / 4,286 | 10,054 / 10,054 | 9,259 / 9,257 |

The alternating runs overlapped physical tests on different cores.
The read volume fell by about 12 bytes per hit. CPU moved in both
directions, including a 4.2% increase for UUID hits. Allocation differences
were within two bytes per probe. Misses bypass the status read.

The final paired runs followed verification, with no concurrent build.
Each engine ran three samples of 3,000 probes per outcome on 50,000 rows.
CPU entries are Lisp / C ratios of median server CPU for hits and misses,
respectively. Memory columns show serial maxima in MiB for C / Lisp.
The final column compares maximum growth above each server's own ready
baseline for serial and depth 32. The text case uses 127-byte keys.
The unprepared case uses varchar(127).

| Key | Serial CPU | Depth 32 CPU | Ready | Absolute peak | Growth | Growth ratio 1 / 32 |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 4.66 / 4.65 | 4.78 / 5.44 | 14.3 / 155.3 | 27.6 / 160.8 | 13.3 / 5.4 | 0.41 / 0.39 |
| UUID | 4.46 / 4.32 | 4.01 / 3.85 | 14.3 / 155.3 | 31.6 / 182.0 | 17.2 / 26.7 | 1.55 / 1.80 |
| int8 | 3.58 / 3.46 | 5.14 / 5.40 | 14.4 / 155.4 | 27.9 / 160.3 | 13.6 / 4.9 | 0.36 / 0.35 |
| varchar(127) | 3.51 / 3.19 | 4.71 / 4.67 | 14.3 / 155.3 | 47.8 / 244.3 | 33.5 / 89.0 | 2.66 / 2.46 |
| text | 3.73 / 3.51 | 5.71 / 5.57 | 14.5 / 155.3 | 49.7 / 226.0 | 35.2 / 70.7 | 2.01 / 2.01 |
| unprepared | 3.31 / 3.21 | 4.91 / 4.29 | 14.1 / 155.3 | 47.6 / 246.0 | 33.5 / 90.7 | 2.70 / 2.71 |

All 36 serial RSS pairs passed. Only two of 36 serial CPU pairs passed,
and all twelve serial CPU medians exceeded 3×.
The earlier sweep overlapped compilation on other cores and gave different
ratios, including 2.77× for prepared varchar hits. Use the isolated sweep
for qualification. Next measure the cost of Bind, Execute and Sync
separately. The status read cannot explain the miss results.

### Storage regression checks

The same build ran three pairs per case. Catalog tests ran 100 cycles,
containment ran 400 scans of 2,048 rows, and rewrites used 36,000 rows.
CPU passes count individual pairs within 3×. Memory columns show the
maximum MiB per engine (C / Lisp) and the largest paired growth ratio.

| Workload | CPU passes | Worst CPU | Ready | Absolute peak | Growth | Worst growth ratio |
|---|---:|---:|---:|---:|---:|---:|
| P08 arrays | 9 / 9 | 2.520 | 14.4 / 155.1 | 18.8 / 156.0 | 4.6 / 0.9 | 0.209 |
| P09 rewrites | 9 / 9 | 2.678 | 14.4 / 155.1 | 29.8 / 172.0 | 15.5 / 16.9 | 1.100 |
| P07 catalog | 15 / 15 | 2.921 | 14.4 / 155.1 | 25.5 / 157.1 | 11.1 / 2.0 | 0.205 |

Separate catalog allocation probes measured 99,735 bytes per rollback
cycle and 420,754 bytes per constraint cycle. Autocommit used 251,840
bytes per cycle and 8.47 ms of GC CPU across 100 cycles. Its slowest
paired CPU ratio was 2.921×.

A failure test previously closed the descriptor after a successful write
and expected the buffered flush to fail. The positional writer has no
such flush. The revised test injects a closed stream during the write
and verifies the pending status, retry and independently read byte.
The final selection passed 654 unit and 75 physical cases, 1,177 existing
checks, index scans, storage integrity, pending commit failures, replay
and shutdown.

The archive at `~/proj/pg-ha-artifacts/pg-clog.7mVVIB` contains commands,
source diffs, full samples, allocation measurements, and verification logs.

## Portal bindings and query caches

[Query execution owners](backend/executor/exec_owner.lisp) use one vector
layout for saved bindings. The binding declaration generates lookup,
capture and resume together. Live materialized cursors can retain their
own binding order across a reload. The association-list conversion is gone.

The executor now creates the subquery cache and CTE producer registry on
first use. As in [PostgreSQL's initplan evaluation](../backend/executor/nodeSubplan.c),
an independent result belongs to the whole query. A nested consumer that
first evaluates a scalar subquery must populate that same cache. An early
prototype lost that cache on return. A correlated query then returned
11 and 22 with two sequence advances. The correction returns 11 and 21
with one advance. The [wire tests](t/interop/subqueries.py) also check
statement-local caching for UPDATE.

### Frame measurements

A wrapper around `handle-extended-query-frame` measured process CPU
and bytes consed on the baseline. Each row averages two instrumented and
two ordinary runs per outcome, with 12,288 probes per run at depth 32.
All times are microseconds per probe. Total CPU includes work outside
the handler. Per-frame values include instrumentation overhead, and
allocation counters can charge a whole allocation region to one frame.

| Key | Outcome | Plain CPU | Timed CPU | Bind | Execute | Sync | Bind B | Execute B | Sync B |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| int4 | hit | 21.76 | 24.97 | 6.96 | 10.24 | 5.47 | 3,193 | 3,973 | 667 |
| int4 | miss | 19.70 | 21.30 | 6.84 | 7.12 | 5.07 | 2,948 | 3,387 | 645 |
| varchar(127) | hit | 33.88 | 36.53 | 9.41 | 17.95 | 6.52 | 4,856 | 4,319 | 536 |
| varchar(127) | miss | 26.70 | 29.13 | 8.70 | 12.01 | 5.89 | 4,728 | 3,688 | 512 |

### Alternating server measurements

A loop creating, resuming and closing 50,000 owners reduced allocation
from 1,536 to 1,280 bytes per cycle and CPU from 64.05 to 49.49 ms.
The SQL test alternated two separate Lisp servers on one core with the
same prepared statements, data, and probes. Each arm ran eight trials
per outcome, warming 4,096 probes before timing three passes.
Cells show baseline / revised medians on the first revision that passed
the window and CTE comparisons.

| Key | Hit CPU ms | Miss CPU ms | Hit bytes allocated | Miss bytes allocated |
|---|---:|---:|---:|---:|
| int4 | 280.31 / 273.15 | 241.42 / 231.91 | 8,038 / 7,783 | 7,523 / 7,261 |
| int8 | 323.66 / 293.49 | 264.76 / 241.71 | 8,437 / 8,179 | 7,885 / 7,632 |
| UUID | 324.26 / 322.16 | 266.94 / 259.11 | 8,975 / 8,721 | 8,369 / 8,112 |
| varchar(127) | 388.22 / 376.55 | 300.35 / 311.03 | 10,052 / 9,794 | 9,256 / 9,006 |

All four hit medians improved. Varchar misses rose 3.6% despite the
allocation reduction. Execute remained the largest measured component
on varchar misses before the change.

A [CTE comparison](t/interop/ctes.py) also failed on the unchanged
baseline. An unused window declaration forced a selected sequence call
ahead of an active sort. As in [make_window_input_target](../backend/optimizer/plan/planner.c),
only active window keys require input slots for selected expressions.
The regression cases cover grouping, independent hidden expressions,
a shared ORDER BY key and set-returning projections. Three input rows
expanding into two values each distinguish three evaluation points.
An independent sort runs the hidden expression three times. A bare
set-returning target runs it nine times including exhaustion attempts.
A scalar wrapper runs it six times, once per emitted row, even when
the wrapper appears only in ORDER BY.

A second regression involved a selected window key followed by an
unrelated sort and LIMIT 1. Deferring the selected sequence call until
after the sort returned (1, 3) instead of (3, 3). The parser now marks
the matching target so both sort paths preserve it in the sort input,
following [make_sort_input_target](../backend/optimizer/plan/planner.c).

### Point reads after deferring query caches

Each key has three fresh C/Lisp pairs per outcome at each depth, with
3,000 probes and 50,000 rows. CPU cells give Lisp/C ratios of median
server CPU for hits / misses. Ready, absolute peak and growth give
serial C / Lisp maxima in MiB. Growth uses each server's own ready
measurement. The last column compares growth at depth 1 / depth 32.
Text values are 127 bytes. The unprepared case uses varchar(127).

| Key | Serial CPU | Depth 32 CPU | Ready | Absolute peak | Growth | Growth ratio 1 / 32 |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 3.88 / 3.57 | 4.85 / 4.86 | 14.4 / 155.4 | 27.8 / 160.0 | 13.3 / 4.6 | 0.35 / 0.35 |
| UUID | 3.54 / 3.27 | 3.87 / 3.15 | 14.4 / 154.9 | 31.6 / 186.3 | 17.2 / 31.5 | 1.83 / 1.85 |
| int8 | 3.54 / 3.35 | 4.56 / 5.24 | 14.4 / 155.5 | 28.1 / 162.1 | 13.7 / 6.7 | 0.49 / 0.47 |
| varchar(127) | 3.42 / 3.29 | 5.10 / 5.28 | 14.2 / 154.9 | 47.4 / 244.8 | 33.3 / 90.0 | 2.70 / 2.50 |
| text | 3.32 / 2.95 | 6.05 / 5.51 | 14.4 / 155.4 | 49.6 / 225.9 | 35.2 / 70.5 | 2.01 / 1.98 |
| unprepared | 3.17 / 3.35 | 4.82 / 4.98 | 14.2 / 155.3 | 47.6 / 238.3 | 33.4 / 83.0 | 2.48 / 2.67 |

Every literal plan used an index scan. All 36 serial pairs and all 36
pipelined pairs passed the growth limit. Only three serial pairs and
one pipelined pair met the CPU limit. Even serial text misses, with a
2.95× median ratio, reached 3.21× in one pair. The previous sweep
before the LIMIT fix measured varchar hits at 4.72×. C CPU rose from
62.81 to 81.52 ms between sweeps while Lisp fell from 296.54 to
279.09 ms. The LIMIT fix does not affect that query. Use alternating
trials to attribute improvements and keep indexed reads open.

The final build passed strict compilation, 1,177 existing checks,
729 selected unit tests and 75 physical tests. The C comparisons covered
153 CTE, 325 window and 118 subquery cases. The separate concurrent
update test reproduced the known difference between C semijoin rechecks
and the Lisp SubPlan. Projection order, recursive CTEs, portal reload,
index scans, physical replay and shutdown also passed.

The archive at `~/proj/pg-ha-artifacts/pg-bind.KTTdZp` contains commands,
source diffs, full samples, and verification logs.

## Positional relation reads and temporary page handles

The [storage port](port/sbcl/files.lisp) now uses the existing positional
transfer loop for every relation read. Like [mdreadv](../backend/storage/smgr/md.c),
it requests data at a byte offset and retries short transfers until EOF.
The default writer flushes each span before releasing the storage lock.
A [regression test](t/rove/wal-dirty-page-tests.lisp) interleaves buffered
writes with full and partial page reads and checks the writer's position.

### Where the time went

CPU profiles of 120,000 prepared probes per outcome at depth 32 showed
that page acquisition accounted for 2.8% of int4 hit samples and 3.0%
of misses. For varchar(127), the corresponding shares were 16.4% and
8.9%, including 10.7% and 3.8% in the physical read path. The profiles
contained 707 and 595 samples for int4, 992 and 731 for varchar.

A live experiment changed only the read function. Median server CPU
fell 1.6% / 1.3% on varchar hits / misses and 3.3% / 1.5% on 127-byte
text. The integer and UUID results were mixed. Read volume was nearly
unchanged. This experiment used eight alternating trials per version
and outcome with the same warmup and timed probes as below.

### Cached pages

The [buffer manager](backend/storage/bufmgr.lisp) now keeps the WAL
lookup key and implicit read handle within a single page borrow. The
[clean cache](backend/storage/smgr.lisp) gives retained entries and
scratch handles their own keys. Caller-supplied handles can still span
multiple reads. The first implementation saved 96 bytes from the two
temporary keys. Disassembly showed a separate constructor call for the
48-byte handle. Local inlining allowed SBCL to allocate it on the stack.

For each build, two fresh processes each measured eight loops of 200,000
cached reads after one warmup loop. The processes ran in baseline,
revised, revised, baseline order. Median CPU fell from 57.89 to 48.18 ms
and the revised loops reported zero allocation. Each loop also checked
that the borrow registry was empty on return.

### Alternating SQL trials

Two servers on the same core used separate builds and identical tables
of 50,000 rows. Each trial warmed 4,096 probes and timed three passes
with a pipeline depth of 32. Each cell compares baseline / revised
medians over eight trials per version, with CPU in ms for 12,288 probes
and allocation in bytes per probe. Each trial checked rows and command
tags. The driver verified the prepared index path on both servers.

| Key | Hit CPU | Miss CPU | Hit allocation | Miss allocation |
|---|---:|---:|---:|---:|
| int4 | 329.08 / 274.19 | 273.77 / 237.04 | 7,785 / 7,401 | 7,262 / 6,977 |
| int8 | 302.86 / 272.00 | 235.93 / 229.08 | 8,180 / 7,790 | 7,631 / 7,348 |
| UUID | 317.82 / 367.78 | 263.60 / 300.10 | 8,721 / 8,204 | 8,112 / 7,686 |
| varchar(127) | 383.16 / 373.89 | 307.19 / 284.83 | 9,793 / 9,331 | 9,008 / 8,604 |
| text | 402.96 / 400.71 | 341.91 / 327.56 | 10,752 / 10,303 | 9,934 / 9,540 |

All five key types allocated less, saving 283–517 bytes per probe.
The first UUID trial group was slower and the int4 improvement large
enough to warrant repeats. Three more fresh server pairs for each type
balanced launch and trial order. The medians of the four server medians
were 338.74 / 311.01 ms for UUID hits and 274.97 / 259.30 ms for misses.
For int4 the corresponding times were 292.24 / 286.29 and 236.36 / 235.13.
The revised build won three of four UUID comparisons on both outcomes.
It won two of four int4 hit comparisons and three of four misses.
Allocation savings held across all repeats. CPU effects varied by process.

### Qualification against C

Three pairs per key and outcome used 3,000 probes each at each depth.
CPU is the ratio of Lisp and C medians for hits / misses. Ready, peak
and growth are serial C / Lisp maxima in MiB. Growth uses each process's
own ready value. The last column gives ratios of maximum growth for
serial and pipelined runs. Text is 127 bytes and unprepared uses
varchar(127).

| Key | Serial CPU | Depth 32 CPU | Ready | Absolute peak | Growth | Growth ratio 1 / 32 |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 3.57 / 4.55 | 4.31 / 4.80 | 14.2 / 155.5 | 27.4 / 161.7 | 13.2 / 6.1 | 0.47 / 0.45 |
| UUID | 3.82 / 3.73 | 5.29 / 4.94 | 14.4 / 155.4 | 31.6 / 183.6 | 17.2 / 28.3 | 1.64 / 1.55 |
| int8 | 3.22 / 3.53 | 4.77 / 5.26 | 14.3 / 155.4 | 27.9 / 161.1 | 13.6 / 5.8 | 0.42 / 0.43 |
| varchar(127) | 2.95 / 2.71 | 4.84 / 4.08 | 14.2 / 155.3 | 47.6 / 225.1 | 33.4 / 69.8 | 2.09 / 1.94 |
| text | 3.65 / 3.33 | 3.92 / 3.52 | 14.2 / 155.2 | 49.3 / 234.6 | 35.1 / 79.5 | 2.26 / 2.26 |
| unprepared | 2.79 / 2.65 | 5.55 / 5.61 | 14.3 / 155.3 | 47.8 / 224.5 | 33.5 / 69.1 | 2.06 / 2.01 |

Both engines used index scans in all 72 literal plan comparisons. All pairs
passed RSS growth. Eleven of 36 serial pairs met the CPU limit,
including all six prepared varchar pairs. No depth 32 pair met it.

The independent [array containment scans](t/storage-performance.py)
checked sequential plans and exact results over 400 scans of 2,048
rows per sample. All nine pairs passed both limits. Worst CPU was
2.63× and worst RSS growth was 0.22×. C / Lisp ready, peak and growth
maxima were 14.4 / 155.3, 18.9 / 156.3 and 4.6 / 1.0 MiB.

Strict compilation, 1,177 existing checks, 729 unit tests and 75
physical tests passed. The wire tests covered recursive CTEs, index
scans, suspension and reload, VACUUM FULL, replay and shutdown.

The evidence at `~/proj/pg-ha-artifacts/pg-execute.MsDWxX`
includes both revisions, commands, profiles, raw samples and test logs.

## Extended query dispatch and admission

[PostgresMain](../backend/tcop/postgres.c) processes the messages of an
extended query separately. The [Lisp frontend](backend/tcop/postgres.lisp)
also needs to let reload and shutdown stop new work between messages.
Each frame now tries to enter once under the admission mutex. On a
refusal, the wait path checks the gate again under the mutex before
sleeping. A successful dispatch clears its query token before returning
its admission credit. The separate cleanup path remains available if
admission fails or cleanup exits early. [Lifecycle tests](t/rove/backend-lifecycle-tests.lisp)
exercise cancellation, termination, multiple values and nonlocal exits.

The connection holds its registered extended-query state across frames.
This avoids repeated registry lookups and creates two empty hash tables
even for authenticated clients that send no queries. As in
[dest.c](../backend/tcop/dest.c), ReadyForQuery needs a single status byte
and CommandComplete needs a terminated tag. Both now build the final
payload directly.

### Publishing a query on the first admission attempt

The first attempt for an extended frame now publishes the generation
under the same lock used to check cancellation and admit the frame.
A retry keeps that generation. Repeating publication could erase a
cancel received while waiting for reload. Nested operations already
have admission and still publish separately. Cleanup runs before
returning the credit. Simple queries can cross a reload boundary
between commands and retain their original publication path.

A live trace of 8,192 prepared reads counted 24,576 starts and 24,576
admissions across Bind, Execute and Sync. Combining these removes three
mutex acquisitions per read. An isolated Sync probe replaced the SQL
operation with a kind check, verified generation and credit cleanup,
and alternated the old and new implementations in two processes with
opposite starting orders. Over eight batches of 400,000 frames per
version, median CPU fell from 293 to 274 ns per frame with 48 bytes
allocated in both. The median of ten same-server CPU changes for full
reads was −0.86%, spanning −8.33% to +7.25%. Allocations changed by at
most one byte per read after rounding.

The first pipeline comparison passed 51/60 CPU pairs before and 31/60
after. The first baseline int4 process compiled sources and started at
236.85 MiB, peaked at 341.70 MiB and missed six RSS targets. Repeating
both orders with warmed compilation caches gave the following 3× CPU
pass counts. The serial and join runs also used warmed caches.

| Prepared reads and controls | Before | After |
| --- | ---: | ---: |
| Depth 32 | 43/60 | 32/60 |
| Serial | 42/60 | 58/60 |
| Original and additional joins | 77/96 | 76/96 |
| Total | 162/216 | 166/216 |

All 216 warm pairs met 2× growth. Independent maximum ready, peak and
growth values were 14.50 / 49.68 / 35.37 MiB for C and
154.17 / 204.67 / 50.59 MiB for Lisp after the change. Pipelined int4
misses took 3.90 µs C and 12.63 µs Lisp (3.24×), and int8 misses took
3.91 µs and 12.34 µs (3.16×). Neither passed any of six CPU pairs.
Direct parameterized joins measured 3.20× and LATERAL 2.62×.
The isolated gain did not produce a consistent pipeline improvement.

The DN1 archive `pg-dispatch.WkJfRT` contains both comparisons, timings
and plans. Plans matched across revisions. Strict compilation, 1,003
unit tests including cancellation on retry, 1,177 legacy checks, 96
physical tests, 6,206-row crash replay and all 21 integration jobs
passed.

### Cost per frame

A Sync probe replaced the transaction operation with a kind check and
verified that each batch left no token or admission credit. Two processes
per build ran in ABBA order. Medians use five timed batches of 100,000
calls per process after warmup. With the connection state already bound,
handling a frame took 0.346 µs of CPU and 96 bytes, down from 0.606 µs
and 144 bytes. Standalone dispatch including a registry lookup fell from
0.728 to 0.467 µs and from 160 to 112 bytes. These probes exclude SQL
execution and socket I/O.

### Prepared SQL comparisons

Each build served the same 50,000 rows. The driver alternated builds
for eight trials per outcome and repeated with fresh servers and the
launch and trial orders reversed. Each trial verified 4,096 reads before
timing three passes at depth 32. The table shows median CPU in ms per
12,288 probes and bytes allocated per probe across 16 trials per build.
Each cell lists the previous build followed by the new build.

| Key | CPU hits | CPU misses | Bytes hits | Bytes misses |
|---|---:|---:|---:|---:|
| int4 | 283.1 / 253.9 | 237.1 / 207.8 | 7401 / 7030 | 6978 / 6614 |
| UUID | 331.6 / 278.2 | 263.5 / 232.2 | 8204 / 7838 | 7686 / 7318 |
| int8 | 288.1 / 265.6 | 237.5 / 214.8 | 7792 / 7427 | 7349 / 6979 |
| varchar(127) | 352.4 / 344.1 | 290.4 / 273.8 | 9330 / 8965 | 8604 / 8233 |
| text | 386.3 / 357.1 | 323.0 / 292.0 | 10302 / 9938 | 9541 / 9169 |

CPU improved for all ten combinations in both orders. Pooled median CPU
fell 2.4–16.1%, with 364–372 fewer bytes per probe. The effect size varied
with order. For int4 misses, CPU fell 4.7% in the first run and 22.6% in
the reverse run. These figures measure the whole dispatch and response
change together.

### Comparison with C PostgreSQL

The final build also removes the offline control inspector's catalog
identity fallback. The [point-read driver](t/varchar-point-read.py)
started fresh servers for each key and depth, with three paired samples
per outcome on those servers, 50,000 rows and 3,000 probes per sample
on CPU 6. CPU columns show Lisp / C ratios of medians for hits
then misses. Ready, peak and growth are serial maxima in MiB for C
then Lisp. Growth is measured from each server's own ready value.
The last column compares maximum growth at depths 1 and 32. Text
uses 127-byte keys and the unprepared case uses varchar(127).

| Key | Serial CPU | Depth 32 CPU | Ready | Absolute peak | Growth | Growth ratio 1 / 32 |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 3.69 / 3.53 | 4.44 / 4.40 | 14.3 / 178.6 | 27.6 / 186.7 | 13.3 / 8.1 | 0.61 / 0.45 |
| UUID | 3.33 / 3.16 | 4.25 / 4.40 | 14.4 / 155.5 | 31.6 / 180.2 | 17.2 / 24.7 | 1.44 / 1.57 |
| int8 | 3.05 / 3.10 | 4.37 / 4.80 | 14.3 / 155.2 | 28.0 / 161.0 | 13.7 / 5.8 | 0.43 / 0.42 |
| varchar(127) | 3.92 / 3.86 | 5.09 / 4.61 | 14.4 / 155.3 | 47.8 / 225.4 | 33.4 / 70.1 | 2.10 / 2.07 |
| text | 3.85 / 3.61 | 5.05 / 4.94 | 14.2 / 155.0 | 49.5 / 224.4 | 35.3 / 69.4 | 1.97 / 2.47 |
| unprepared | 3.36 / 2.99 | 4.67 / 4.40 | 14.3 / 155.1 | 47.6 / 224.8 | 33.3 / 69.7 | 2.09 / 2.07 |

Both engines used index scans. The driver also checked warmed prepared
execution. All 72 paired samples stayed within 3× RSS growth. At depth
32 the C / Lisp maxima were 14.3 / 155.2 MiB ready, 49.3 / 241.9 MiB
peak and 35.1 / 86.8 MiB growth. The highest individual growth ratio
was 2.47× on text. Only two serial samples, both unprepared misses,
met the CPU target. No pipelined sample did. The worst individual CPU
ratios were 4.05× serial and 5.39× pipelined. The alternating trials
isolate the improvement better than comparisons between separate C
qualification runs.

Strict compilation, 1,177 existing checks, 796 unit cases, 127 physical
cases and a separate 18-case control run passed. Wire checks covered
command completion, transaction snapshots, binary results, admission,
portal suspension, reload, replay and shutdown. Two admission harness
attempts failed before exercising admission because Python lacked a
recent psutil. The suite passed with private psutil 7.2.2.

The evidence at `~/proj/pg-ha-artifacts/pg-frames.r9Ztnr` includes
the changes, commands, raw samples, test logs and timing summary.

## Open iterator tracking

CPU profiles of 120,000 prepared reads per outcome at depth 32 put
Bind at 22–27%, Execute at 30–49% and commit at 8–14% of samples
across int4 and varchar(127) hits and misses. Initializing a SELECT
portal accounted for 15–20%, included in Bind. The [execution owner](backend/executor/exec_owner.lisp)
allocated a hash table at Bind to track iterators opened during Execute.

The [iterator registry](backend/executor/exec_iterator.lisp) starts with
eight slots and doubles when full. Each iterator stores its original
registry and slot. Close moves the final live entry into the vacated slot,
as [ResourceOwnerForget](../backend/utils/resowner/resowner.c) does for
the C resource owner's array. A callback can close another iterator,
so teardown takes a snapshot before invoking callbacks. Restart the
server when installing this change to replace the in-memory layouts.

A prototype with four direct slots and a hash table for overflow slowed
larger sets. The first vector version added 16 bytes to each iterator.
On seven lateral joins, allocation rose from 15.65 to 16.09 MB. Clearing
the pull function before close callbacks replaces a separate closed flag
and restores the original iterator size. The same seven joins then used
15.65 MB on both builds. A [regression test](t/rove/backend-lifecycle-tests.lisp)
closes a child during its parent's failing close and checks that recursive
pull and close do nothing and release runs exactly once.

The final probe created a fresh registry, opened all
iterators, closed them in creation order and checked that none remained.
Each build ran twice in ABBA order. Medians use five measured batches
after warmup in each process, about 400,000 iterators per batch.
Each cell lists the previous build followed by the new build.

| Iterators | CPU ns per registry lifetime | Bytes per lifetime |
|---:|---:|---:|
| 1 | 90 / 47 | 352 / 160 |
| 3 | 168 / 116 | 448 / 256 |
| 4 | 207 / 154 | 496 / 304 |
| 5 | 247 / 188 | 544 / 352 |
| 16 | 768 / 626 | 1,376 / 1,024 |
| 80 | 4,597 / 3,083 | 10,607 / 5,936 |

### Prepared point reads

Using the [dispatch comparison](#extended-query-dispatch-and-admission)
method, each build ran 16 trials per outcome over two launch orders.
Values are medians, previous / current. Each trial timed 12,288 probes
at depth 32. Allocation fell by 183–192 bytes per probe. CPU changes
were mixed. UUID hit and miss CPU fell 11.2% and 10.4%. Varchar used
about 3% more CPU on both outcomes and int8 misses used 1.8% more.
These runs support an allocation saving across key types. They do
not establish a general CPU improvement.

| Key | CPU ms hits | CPU ms misses | Bytes per hit | Bytes per miss |
|---|---:|---:|---:|---:|
| int4 | 245.9 / 246.8 | 208.7 / 206.5 | 7030 / 6843 | 6613 / 6423 |
| UUID | 316.0 / 280.4 | 257.7 / 231.0 | 7837 / 7654 | 7318 / 7126 |
| int8 | 256.7 / 251.2 | 209.3 / 213.1 | 7428 / 7238 | 6981 / 6791 |
| varchar(127) | 332.9 / 342.6 | 267.0 / 274.9 | 8964 / 8779 | 8233 / 8044 |
| text | 367.7 / 374.6 | 310.6 / 301.7 | 9939 / 9747 | 9169 / 8981 |

The [point-read qualification](t/varchar-point-read.py) used 50,000 rows
and three samples of 3,000 probes per outcome on each fresh engine pair.
CPU columns show Lisp / C ratios of medians for hits then misses.
Memory columns give serial maxima for C then Lisp in MiB, with growth
measured from each engine's own ready value. The last column compares
maximum growth at each depth. Text uses 127-byte keys. Unprepared uses
varchar(127).

| Key | Serial CPU | Depth 32 CPU | Ready | Absolute peak | Growth | Growth ratio 1 / 32 |
|---|---:|---:|---:|---:|---:|---:|
| int4 | 3.99 / 3.90 | 4.68 / 4.86 | 14.1 / 155.3 | 27.4 / 161.7 | 13.3 / 6.4 | 0.48 / 0.42 |
| UUID | 3.36 / 3.26 | 4.61 / 4.35 | 14.0 / 155.1 | 31.3 / 182.8 | 17.2 / 27.6 | 1.60 / 1.59 |
| int8 | 3.21 / 3.25 | 4.22 / 4.75 | 14.4 / 155.3 | 28.1 / 162.3 | 13.6 / 7.1 | 0.52 / 0.40 |
| varchar(127) | 3.73 / 3.58 | 4.49 / 4.28 | 14.4 / 155.3 | 47.8 / 225.6 | 33.4 / 70.2 | 2.10 / 2.08 |
| text | 4.00 / 3.91 | 5.08 / 5.08 | 14.2 / 155.4 | 49.5 / 241.9 | 35.3 / 86.5 | 2.45 / 2.24 |
| unprepared | 2.75 / 2.66 | 5.19 / 4.40 | 14.3 / 155.3 | 47.9 / 224.6 | 33.6 / 69.3 | 2.06 / 2.06 |

All 72 sample pairs used index scans and passed RSS growth. Eight of
36 serial samples met the CPU target, including all six unprepared
samples. No depth 32 sample met it. The worst individual CPU ratios
were 4.14× serial and 5.56× pipelined. At depth 32, C / Lisp
maxima were 14.4 / 155.5 MiB ready, 49.5 / 234.6 MiB peak and
35.4 / 79.3 MiB growth.

### Join holdouts

The [join fixtures](t/hash-join-holdout.py) ran on four sets of fresh
servers with launch order reversed twice. Each server ran three measured
samples after warmup. The cross join used five queries per sample and
the indexed joins used 35. These runs excluded allocation probes.
CPU is the ratio of medians. Memory columns report C / Lisp maxima in
MiB with growth computed from each server's own ready value.

| Case | CPU vs C | CPU vs previous Lisp | Ready | Absolute peak | Growth |
|---|---:|---:|---:|---:|---:|
| Cross join | 44.10× | +1.7% | 14.4 / 155.3 | 17.3 / 155.8 | 3.0 / 0.5 |
| Lateral index | 8.82× | +0.8% | 14.4 / 155.4 | 19.7 / 156.6 | 5.3 / 1.2 |
| Parameterized index | 9.07× | +0.7% | 14.4 / 155.6 | 19.6 / 156.7 | 5.2 / 1.2 |

The cross join used more CPU in all four repeats. Both engines chose
nested loops for the cross join and indexed nested loops for LATERAL.
For the ordinary left join C chose a hash right join while Lisp probed
the inner index 800 times. Keep all three cases open for CPU work.

The final revision passed strict compilation, 1,177 existing checks,
798 unit cases, 127 physical cases, 88 differential joins, streaming
joins, portal lifecycle, index scans, replay, parking, admission and
shutdown. The streaming test's Top-N instrumentation failed on both
initial builds because it omitted the scratch argument. Forwarding it
restored the checks on both builds. The archive
at `~/proj/pg-ha-artifacts/pg-bind.PkUCzQ` contains the three revisions,
failed runs, profiles, commands and raw results.

## Index page search bounds

Profiles of the previous build used 50,000 rows and 240,000 checked
prepared lookups per key type and outcome at depth 32. Percentages
are inclusive counts of CPU samples, so nested calls overlap.
Iterator setup here counts construction of the resumable plan iterator.
Row output includes field encoding. Projection was not isolated from
the iterator and output paths.

| Key and outcome | Samples | Bind | Execute | Iterator setup | B-tree node load | Binary search | Page acquisition | Heap visibility | Row output |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| int4 hit | 1,305 | 21.7% | 39.3% | 4.7% | 9.8% | 4.9% | 3.9% | 3.5% | 2.0% |
| int4 miss | 1,124 | 27.5% | 29.3% | 6.0% | 8.5% | 3.1% | 3.0% | — | — |
| varchar hit | 1,694 | 20.6% | 48.6% | 4.3% | 17.2% | 4.3% | 16.6% | 2.2% | 1.9% |
| varchar miss | 1,573 | 23.3% | 36.6% | 4.4% | 17.2% | 4.3% | 10.2% | — | — |

A disposable server repeated the 512 versus 2,048 page cache experiment
on varchar. Hit CPU fell from 29.96 to 25.72 µs per lookup and miss CPU
from 24.36 to 21.80 µs. Process read calls per hit fell from 2.54 to
1.03. Earlier integer misses slowed with the larger cache. The production
limit remains 512 pages.

Like [_bt_binsrch](../backend/access/nbtree/nbtsearch.c), the
[Lisp binary search](backend/access/btree/btsearch.lisp) reads the line
pointer count once from the page it holds. It inlines the comparator
and slot accessors in this loop. Each comparison still checks whether
the slot is live and validates the key and item boundaries. A non-live
slot sends the caller to its existing linear scan.

Four fresh processes alternated builds in ABBA order on CPU 6. Each
process checked all empty search intervals on a 40-key leaf and then
ran five batches of 480,000 lookups per type. Alternating exact keys
and gaps exercised both hits and misses. Excluding the first batch,
the median CPU in ns per search fell from 228 to 151 for int2, 237 to
156 for int4, 251 to 171 for int8 and 314 to 230 for a 127-character
varchar with a long common prefix. No run allocated during the loop.

### Alternating prepared probes

Two 50,000-row servers on CPU 6 checked the same 4,096 probes at depth
32 before each trial, then timed three passes. Each outcome ran eight
trials per build in each server startup order. The table gives median
server CPU in ms before and after the change. The two columns per
outcome reverse server startup order. Each trial checked all returned
rows and command tags. Both servers verified the prepared index path.

| Key | Hits, old first | Hits, new first | Misses, old first | Misses, new first |
| --- | ---: | ---: | ---: | ---: |
| int4 | 269.02 / 261.53 | 238.27 / 254.95 | 217.46 / 231.19 | 199.97 / 200.95 |
| int8 | 258.99 / 249.58 | 257.74 / 272.93 | 213.96 / 212.69 | 218.48 / 236.65 |
| UUID | 279.00 / 285.77 | 297.79 / 278.48 | 230.17 / 228.50 | 240.79 / 224.16 |
| varchar(127) | 352.53 / 321.73 | 325.14 / 341.01 | 289.65 / 256.70 | 260.24 / 272.66 |
| 127-byte text | 371.25 / 369.47 | 432.16 / 356.30 | 301.12 / 307.58 | 356.04 / 285.56 |

The isolated gain did not consistently carry through to SQL. For
example, varchar hit CPU fell 8.7% in one order and rose 4.9% in
the other. Allocation changed by at most 2.1 bytes per lookup.
On the join holdouts, median CPU fell from 84.52 to 82.33 ms for
the cross join, 27.12 to 25.56 ms for LATERAL and 21.95 to 20.31 ms
for the indexed left join. These were single runs of three samples.
The resulting CPU ratios were 10.95×, 7.83× and 8.48× respectively.
C used a hash right join on the last case.

### Fresh point-read comparisons

The [point-read driver](t/varchar-point-read.py) used 50,000 rows,
3,000 probes per sample and three samples per outcome. Each run checked
its plan and SQL results. CPU ratios compare medians for hits and misses.
Memory columns show maxima in MiB across outcomes. Each growth reading
subtracts that engine's own ready RSS. The unprepared case uses varchar.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 2.96× / 2.67× | 14.17 / 155.10 | 27.36 / 160.96 | 13.20 / 5.86 |
| uuid | 3.52× / 3.34× | 14.30 / 155.12 | 31.48 / 182.22 | 17.18 / 27.09 |
| int8 | 3.42× / 3.68× | 14.18 / 155.15 | 27.79 / 160.80 | 13.61 / 5.65 |
| varchar(127) | 3.38× / 2.75× | 14.38 / 155.52 | 47.82 / 225.08 | 33.44 / 69.57 |
| text | 3.26× / 3.00× | 14.19 / 155.16 | 49.51 / 242.11 | 35.32 / 86.95 |
| unprepared | 3.06× / 2.85× | 14.30 / 155.40 | 47.61 / 225.02 | 33.32 / 69.62 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 4.33× / 4.82× | 14.31 / 155.17 | 27.60 / 160.92 | 13.29 / 5.75 |
| uuid | 5.14× / 4.50× | 14.25 / 155.36 | 31.38 / 182.19 | 17.13 / 26.83 |
| int8 | 4.47× / 5.11× | 14.31 / 155.05 | 28.07 / 160.61 | 13.76 / 5.55 |
| varchar(127) | 4.32× / 3.97× | 14.17 / 155.05 | 47.43 / 224.46 | 33.26 / 69.41 |
| text | 4.32× / 4.06× | 14.25 / 155.12 | 49.31 / 232.04 | 35.07 / 76.92 |
| unprepared | 4.78× / 4.56× | 14.19 / 155.12 | 47.81 / 223.71 | 33.62 / 68.58 |

All 72 pairs met the RSS growth target. The worst ratio was 2.46×.
Twelve of 36 serial pairs and zero of 36 pipelined pairs met the
CPU target. Worst CPU was 3.80× for serial int8 misses and 5.70×
for pipelined UUID hits. All three serial int4 misses met the limit.
One of the three int4 hits exceeded it.

### Allocation and verification

A disposable server counted allocation across 36,000 prepared int4
hits and 36,000 misses at depth 32. The totals were 6,839 and 6,415
bytes per request. Inclusive Bind counters averaged about 3.3 and
3.6 kB, and Execute about 2.6 kB for both. SBCL accounts for allocation
in chunks. Short nested calls sometimes registered zero even across
thousands of calls, so use these counters only to prioritize broader
phases. Measure portal initialization and iterator construction together
when testing changes to Bind.

The generated test compares both lower bounds against a linear search
over duplicate integer keys and varying slot ranges. Verification passed
866 unit and 127 physical test cases, 1,177 legacy checks, strict
compilation and six focused cases after expanding the range coverage.
The integration runs covered index scans, joins, portal lifetime,
parking, replay, admission and shutdown. The local evidence directory
`pg-execute.m1jCPd` contains the commands, patches, profiles and samples.

## Prepared scan result metadata

The [SELECT Bind path](backend/tcop/extended-query.lisp) now retains
the first successful row description with its parameterized index scan.
The first Bind still compares the planned result signature with Parse.
Reuse requires the same routine bindings, catalog generation and index
path after reader registration. Every portal still acquires its own
execution owner, parameters and snapshot.

C's [PortalSetResultFormat](../backend/tcop/pquery.c) stores output
formats separately from the tuple descriptor. The Lisp setter also writes
the column format. Default text output can share the validated columns
and format vector when the first Bind selected text. Explicit codes or
a binary first binding require private column copies on reuse. Restart
the server after updating because the in-memory `extended-parameter-scan`
structure changed.

The [wire regression](t/portal-snapshot.py) checks shared object identity
for default text, separate descriptions in both text-first and binary-first
order, and the actual Describe and Execute responses. It varies snapshots,
parameters, index availability and table identity. Both runs passed, along
with strict compilation, 866 unit cases, 1,177 older checks, portal
lifecycle and reload, index-scan regression, physical replay and shutdown.

### Allocation and CPU by projection width

Two pinned servers alternated the same prepared probes on CPU 6 at depth
32. Each trial checked 4,096 warm-up probes and timed three passes with
row and completion checks. Each cell compares medians before and after
the change across eight trials per build. Reversing startup order tests
sensitivity to process placement. The wider int8 holdout projects the key
and payload four times each under distinct aliases.

| Projection | First server | Hit CPU ms | Miss CPU ms | Bytes per hit | Bytes per miss |
| --- | --- | ---: | ---: | ---: | ---: |
| int4 | before | 245.17 / 236.79 | 208.75 / 198.45 | 6842.3 / 6665.6 | 6421.3 / 6247.0 |
| varchar(127) | before | 355.85 / 319.88 | 287.37 / 251.89 | 8778.1 / 8602.5 | 8044.2 / 7867.2 |
| int8, eight columns | before | 294.31 / 277.40 | 221.46 / 208.07 | 10374.3 / 9139.5 | 8451.7 / 7221.8 |
| int4 | after | 237.85 / 239.97 | 199.18 / 202.27 | 6844.2 / 6665.4 | 6422.1 / 6246.4 |
| varchar(127) | after | 387.21 / 323.69 | 304.57 / 255.89 | 8778.9 / 8602.3 | 8044.0 / 7868.6 |
| int8, eight columns | after | 282.72 / 290.68 | 223.99 / 227.47 | 10373.8 / 9140.0 | 8451.8 / 7221.8 |

Single-column probes saved 174–179 bytes per lookup and the wider
projection saved 1,230–1,235 bytes. Varchar CPU fell 10–16% across
both orders. The sign of the integer CPU change depended on order.

### Qualification after result metadata reuse

Fresh [point-read runs](t/varchar-point-read.py) used 50,000 rows,
3,000 lookups per sample and three samples per outcome. CPU ratios
compare the two medians. Memory columns report independent maxima
in MiB. Growth subtracts each process's own ready RSS per sample.
The unprepared control used varchar. The wide holdout used depth 32.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 4.26× / 3.81× | 14.31 / 155.22 | 27.57 / 160.98 | 13.26 / 5.76 |
| uuid | 3.26× / 3.02× | 14.44 / 155.09 | 31.56 / 180.97 | 17.12 / 25.88 |
| int8 | 3.86× / 4.05× | 14.38 / 155.05 | 28.13 / 160.68 | 13.76 / 5.63 |
| varchar(127) | 3.39× / 3.08× | 14.31 / 155.12 | 47.82 / 224.09 | 33.50 / 68.97 |
| text | 4.11× / 2.94× | 14.18 / 155.06 | 49.50 / 224.77 | 35.32 / 69.70 |
| unprepared | 3.54× / 3.38× | 14.31 / 155.10 | 47.82 / 221.46 | 33.51 / 66.36 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.62× / 3.88× | 14.04 / 155.12 | 27.36 / 160.70 | 13.32 / 5.58 |
| uuid | 4.87× / 4.59× | 14.17 / 155.21 | 31.48 / 182.33 | 17.30 / 27.12 |
| int8 | 4.59× / 5.03× | 14.23 / 155.27 | 27.91 / 160.90 | 13.68 / 5.63 |
| varchar(127) | 4.26× / 4.01× | 14.25 / 155.12 | 47.43 / 221.29 | 33.18 / 66.17 |
| text | 5.38× / 5.04× | 14.31 / 155.26 | 49.38 / 241.95 | 35.07 / 86.68 |
| unprepared | 4.83× / 4.15× | 14.31 / 155.05 | 47.63 / 221.58 | 33.32 / 66.53 |
| int8, eight columns | 4.30× / 4.08× | 14.25 / 155.10 | 27.76 / 160.55 | 13.51 / 5.45 |

All 78 pairs met the RSS growth target and 66 met the 2× stretch goal.
The worst growth ratio was 2.47×. Four of 36 serial pairs, none of 36
pipelined pairs and none of six wide pairs met the CPU target. Peak CPU
ratios were 4.36×, 5.78× and 4.70× respectively. The serial int4 hit
ratio rose from 2.96× to 4.26× across runs even though Lisp median CPU
fell from 223.1 to 216.6 ms. C fell from 75.4 to 50.8 ms. Use the
alternating tests to assess the change and retain the full gap to C
for qualification. Commands, patches, timings and raw samples are in
the local evidence directory `pg-bind.gEqfJF`.

## Execution owner callbacks

A disposable server counted calls across 36,000 prepared int4 hits and
36,000 misses. Each lookup entered the execution owner's dynamic context
three times, once each for Bind, Execute and Close. The temporary file
owner ran four times, including its own close. The limit lookup ran five
times. Earlier CPU profiles attributed 1.1–1.4% of int4 samples directly
to the generated binding function. Its inclusive share includes the query
itself and greatly overstates the cost of restoring the bindings.

Like [PortalRun](../backend/tcop/pquery.c) and
[PortalDrop](../backend/utils/mmgr/portalmem.c), the
[Lisp owner](backend/executor/exec_owner.lisp) brackets each synchronous
call and retains the resources that can outlive it. Marking the callback
parameter alone with `dynamic-extent` did not reduce allocation in a
live probe. Declaring the local entry functions at their definitions lets
SBCL stack-allocate them. The [portal code](backend/tcop/extended-query.lisp)
uses this for SELECT and DML initialization and SELECT execution. Cleanup
functions that can be saved for retry still have indefinite extent.

Four fresh processes alternated builds in ABBA order on CPU 6. Each ran
five batches of 250,000 iterations per case. The table excludes the first
batch and compares medians. The captured callback adds each loop index
to a checked total. The lifecycle tests use an empty callback.

| Case | CPU ns before / after | Bytes before / after |
| --- | ---: | ---: |
| Resume | 128 / 118 | 48 / 16 |
| Resume with captured callback | 140 / 118 | 80 / 16 |
| Create and close | 901 / 798 | 880 / 784 |
| Create, resume twice and close | 1,157 / 1,231 | 976 / 816 |

All cases allocated less. The combined lifecycle took 6.4% more CPU
at the median. Individual batches varied from 1,141 to 1,552 ns before
and 1,120 to 1,440 ns after the change.

### Prepared lookups after callback changes

The same [alternating projection workloads](#allocation-and-cpu-by-projection-width)
measured eight trials per build in each startup order. Each trial timed
12,288 probes. The table shows medians before and after the change.

| Projection | First server | Hit CPU ms | Miss CPU ms | Bytes per hit | Bytes per miss |
| --- | --- | ---: | ---: | ---: | ---: |
| int4 | before | 274.33 / 233.06 | 247.42 / 195.96 | 6667.0 / 6349.9 | 6248.8 / 5927.5 |
| varchar(127) | before | 329.31 / 330.10 | 266.56 / 266.32 | 8602.1 / 8282.9 | 7867.0 / 7549.5 |
| int8, eight columns | before | 264.27 / 272.45 | 201.28 / 201.12 | 9139.7 / 8824.0 | 7222.0 / 6902.6 |
| int4 | after | 237.88 / 234.15 | 204.94 / 196.87 | 6666.0 / 6348.6 | 6249.3 / 5926.5 |
| varchar(127) | after | 331.17 / 340.52 | 261.59 / 253.97 | 8602.3 / 8282.9 | 7868.0 / 7550.7 |
| int8, eight columns | after | 278.39 / 268.92 | 219.05 / 201.66 | 9139.4 / 8823.3 | 7223.2 / 6904.4 |

Allocation fell by 316–323 bytes per probe. Int4 CPU fell in both
orders. Varchar hit CPU rose 0.2–2.8% and miss CPU fell 0.1–2.9%.
Wide hit CPU changed direction with startup order. Median GC CPU per
trial fell from 5.21–5.39 to 4.13–4.33 ms on varchar and from 3.14–3.83
to 3.02–3.40 ms on int4. The wide projection showed no consistent GC gain.

Fresh C and Lisp servers checked 50,000 rows and three samples of 3,000
probes per outcome. The [point-read driver](t/varchar-point-read.py)
checked the results and plans. CPU ratios compare medians. Ready RSS,
absolute peak and growth are independent maxima in MiB. Growth uses
each server's own ready reading. Unprepared requests use varchar.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.28× / 3.57× | 14.25 / 155.35 | 27.38 / 161.40 | 13.14 / 6.05 |
| uuid | 3.66× / 3.48× | 14.30 / 155.12 | 31.42 / 179.94 | 17.11 / 24.82 |
| int8 | 3.14× / 2.90× | 14.38 / 155.05 | 27.91 / 160.63 | 13.54 / 5.58 |
| varchar(127) | 3.76× / 3.28× | 14.44 / 155.06 | 47.80 / 224.14 | 33.36 / 69.09 |
| text | 2.92× / 2.65× | 14.37 / 155.36 | 49.48 / 242.90 | 35.11 / 87.55 |
| unprepared | 3.56× / 2.83× | 14.38 / 155.33 | 47.63 / 224.72 | 33.26 / 69.39 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 4.23× / 4.32× | 14.44 / 155.26 | 27.58 / 161.26 | 13.14 / 6.00 |
| uuid | 4.60× / 4.03× | 14.31 / 155.23 | 31.43 / 180.24 | 17.12 / 25.01 |
| int8 | 4.18× / 4.20× | 14.19 / 155.12 | 27.92 / 161.39 | 13.73 / 6.27 |
| varchar(127) | 4.71× / 4.19× | 14.32 / 155.05 | 47.74 / 227.43 | 33.42 / 72.38 |
| text | 4.94× / 4.68× | 14.32 / 155.12 | 49.63 / 242.03 | 35.32 / 86.91 |
| unprepared | 5.03× / 4.70× | 14.38 / 155.32 | 47.82 / 224.90 | 33.45 / 69.58 |
| int8, eight columns | 3.94× / 4.18× | 14.33 / 155.11 | 28.02 / 160.50 | 13.70 / 5.39 |

All 78 pairs met the RSS growth target and 42 met the 2× stretch goal.
The largest growth ratio was 2.49×. Ten of 36 serial pairs, none of 36
pipelined pairs and none of six wide pairs met the CPU target.
Worst CPU was 3.87× serial, 5.12× pipelined and 4.21× wide.

The [new owner test](t/rove/backend-lifecycle-tests.lisp) checks nested
entry, multiple values and a cleanup closure that uses saved state after
its first attempt fails. Strict compilation, 867 unit cases, 1,177 older
checks and the integration tests passed. These exercised portal lifetime
and snapshots, reload, index scans, physical replay, admission, parking
and shutdown. Local evidence in `pg-owner.apLW2B` includes the builds'
diff, commands, GC and wall timings, per-sample data and test logs.

## Mapping rows on the producer iterator

A disposable server counted iterator operations across 36,000 prepared
int4 hits and 36,000 misses. The index already enforced the equality
filter. The TID reader, heap reader and terminal projection still created
three registered iterators per request. A hit made six calls to
`sql-iterator-next`, including the final probe for exhaustion. A miss
made three.

As in [ExecScanExtended](../include/executor/execScan.h), a scan can
filter and project on the way to its consumer. The
[Lisp mapper](backend/executor/exec_cursor_rows.lisp) takes exclusive ownership
of its input and replaces only the pull function. Its original close
and release callbacks remain registered. The caller checks interrupts
on entry and the mapper checks again before pulling after a rejected
row. Each mapped row still binds its origins, source presence and TOAST
context.

The same probe after the change registered two iterators, made four
pulls per hit and two per miss. Four fresh processes alternated builds
in ABBA order. Each ran six batches of 300,000 three-row scans that
kept odd inputs, doubled them and checked a total of 2,400,000 per
batch. Excluding the first batch, median CPU per scan fell from 304 to
170 ns. Allocation fell from 352 to 192 bytes.

### Duplicate keys with a residual filter

A second workload used 50,000 rows, four adjacent payloads per integer
key and a nonunique index. Both literal plans used the index with a
filter. Prepared requests ran at depth 32 with a Sync per request.
The client checked every result as an unordered pair of the expected
even payloads and checked completion tags.

```sql
SELECT v FROM probes WHERE k = $1 AND v % 2 = 0
```

The first batch warmed the servers. The table shows medians across
three batches of 3,000 probes and maximum memory in MiB. The servers
ran once each in the order shown.

| Server | CPU ms | Bytes per lookup | GC CPU ms | Ready | Peak | Growth |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| C | 15.01 | — | — | 14.16 | 27.07 | 12.91 |
| Lisp before | 152.74 | 16,106 | 3.08 | 155.23 | 160.77 | 5.54 |
| Lisp after | 141.34 | 15,942 | 3.07 | 155.35 | 159.88 | 4.53 |

The new median was 9.42× C. A separate trace after warm-up found
3,000 index cursor opens and 3,000 calls to prepare the SELECT result.
None entered the cached parameter scan. The extra predicate puts this
query outside the current cache's single-equality rule.

### Alternating lookups after iterator reuse

The [projection workloads](#allocation-and-cpu-by-projection-width)
used the same eight trials per build and startup order, each timing
12,288 probes. Cells show medians before and after the change.

| Projection | First server | Hit CPU ms | Miss CPU ms | Bytes per hit | Bytes per miss |
| --- | --- | ---: | ---: | ---: | ---: |
| int4 | before | 235.68 / 235.18 | 195.66 / 200.93 | 6348.7 / 6266.3 | 5926.5 / 5848.2 |
| varchar(127) | before | 345.65 / 358.62 | 265.56 / 284.89 | 8281.2 / 8202.7 | 7550.2 / 7467.3 |
| int8, eight columns | before | 286.66 / 282.11 | 233.46 / 218.48 | 8824.1 / 8746.7 | 6902.7 / 6821.4 |
| int4 | after | 235.18 / 233.52 | 198.87 / 200.51 | 6350.7 / 6268.0 | 5926.5 / 5847.7 |
| varchar(127) | after | 326.17 / 409.84 | 259.86 / 321.00 | 8282.2 / 8201.9 | 7549.6 / 7467.7 |
| int8, eight columns | after | 270.76 / 284.84 | 203.13 / 216.43 | 8822.9 / 8744.8 | 6904.4 / 6822.7 |

Allocation fell by 77–83 bytes per probe. GC CPU ranged from 2.97 to
5.22 ms per trial before and 2.95 to 5.39 ms after across the medians.
Varchar CPU rose 3.8–25.7% in separate servers. To isolate the mapper,
two more runs alternated implementations inside one process, first
with the old build and then with the new one. Varchar hit CPU fell
0.9% and 1.4%, while miss CPU changed +0.8% and −0.1%. Both saved
80–83 bytes per probe. The separate-server slowdown needs further
investigation. The isolated speedup does not establish a SQL CPU gain.

### Fresh comparisons after iterator reuse

The [point-read driver](t/varchar-point-read.py) checked results and
plans over 50,000 rows, three samples of 3,000 requests per outcome.
Ratios compare CPU medians. Memory readings are independent maxima
in MiB. Growth subtracts each process's own ready RSS per sample.
Unprepared probes use varchar.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.51× / 3.07× | 14.30 / 155.20 | 27.57 / 161.03 | 13.26 / 5.83 |
| uuid | 3.30× / 3.05× | 14.38 / 155.11 | 31.68 / 181.70 | 17.30 / 26.59 |
| int8 | 3.44× / 3.51× | 14.05 / 155.04 | 27.94 / 160.64 | 13.88 / 5.59 |
| varchar(127) | 3.55× / 3.29× | 14.32 / 155.10 | 47.57 / 224.58 | 33.25 / 69.48 |
| text | 3.89× / 3.59× | 14.25 / 155.10 | 49.48 / 224.59 | 35.23 / 69.49 |
| unprepared | 3.51× / 3.38× | 14.28 / 155.05 | 47.66 / 224.07 | 33.38 / 69.02 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.80× / 4.18× | 14.36 / 155.12 | 27.56 / 160.66 | 13.20 / 5.54 |
| uuid | 3.79× / 3.93× | 14.30 / 155.29 | 31.43 / 181.52 | 17.12 / 26.24 |
| int8 | 4.94× / 5.36× | 14.43 / 155.14 | 27.94 / 162.16 | 13.50 / 7.02 |
| varchar(127) | 4.24× / 4.19× | 14.25 / 155.21 | 47.63 / 224.43 | 33.38 / 69.22 |
| text | 4.88× / 4.84× | 14.50 / 155.29 | 49.69 / 242.88 | 35.20 / 87.59 |
| unprepared | 5.77× / 4.46× | 14.25 / 155.31 | 47.42 / 224.54 | 33.17 / 69.23 |
| int8, eight columns | 3.67× / 3.99× | 14.25 / 155.12 | 27.95 / 160.56 | 13.70 / 5.43 |

All 78 pairs met the RSS growth target and 48 met the 2× stretch goal.
The largest growth ratio was 2.49×. None met the CPU target. The worst
CPU ratios were 3.92× serial, 5.79× pipelined and 4.30× wide. The
three additional duplicate-key pairs also met only the RSS target.

The [generated and focused tests](t/rove/spill-tests.lisp) cover early
stop, cancellation on a rejected row, self-close, owned values and row
metadata. Verification passed 870 unit cases, four focused cases after
expanding coverage, 1,177 older checks, strict compilation and 88 join
comparisons with C. Integration covered projection order, ProjectSet,
windows, portal suspension, reload, parking, admission, physical replay
and shutdown. To stay within eight Lisp images, the replay, admission
and shutdown batches used lightweight socket clients for control and
stalled startup where needed. Server code and test assertions were
unchanged. The local evidence directory `pg-iterator.ieDLW8` holds
commands, patches, test logs, timings, GC and per-sample measurements.

## Prepared index scans with integer filters

[Bind](backend/tcop/extended-query.lisp) can reuse a parameterized index
scan with additional integer comparisons joined by AND. The cache checks
both SQL syntax and the analyzed expression. This allows implicit integer
promotions while excluding explicit casts, routines and subqueries even
if the planner could fold them away. Only the exact index equality may
have noninteger operands. As in C's
[CheckCachedPlan](../backend/utils/cache/plancache.c), registration still
requires a validity check after acquiring readers. The executor evaluates
the full filter with the portal's own parameters and snapshot.

For the [duplicate-key workload](#duplicate-keys-with-a-residual-filter)
the warmed server opened 3,000 index cursors, reused 3,000 plans and
prepared zero new SELECT results. The first implementation missed both
mixed-width cases because analysis had promoted a smallint column or
an integer literal. The final check follows those integer conversions.
A separate nullable holdout uses the same parameter twice and includes
no remainder operator.

| Key / payload | WHERE clause |
| --- | --- |
| int4 / int4 | `k = $1 AND v % 2 = 0` |
| int8 / int2 | `v >= 0 AND $1 = k AND v % 4 < 2` |
| varchar(127) / int8 | `k = $1 AND v % 4 >= 2` |
| int2 / nullable int8 | `v + 1 > $1 * 4 + 2 AND k = $1` |

Each nonunique index covered 50,000 rows with four payloads per key.
For row number *i* starting at zero, the key was floor(*i* / 4), padded
with leading zeros for varchar. The payload was *i*, reduced modulo 100
for int2 or set to NULL on the first row per key for the nullable case.
Both engines showed the index in the literal plan. The wire client
checked both rows without assuming order and verified the completion
tag. Each server ran one warm-up and three timed batches of 3,000
lookups at depth 32. CPU, allocation and GC are medians. Ready, peak
and growth are independent maxima in MiB.

| Key | CPU ms C / before / after | After / C | Bytes per probe before / after | GC ms before / after | Ready C / after | Peak C / after | Growth C / after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| int4 | 16.17 / 133.29 / 71.32 | 4.41× | 15,952 / 6,540 | 3.43 / 0.00 | 14.17 / 155.28 | 27.02 / 160.12 | 12.85 / 4.84 |
| int8 | 18.01 / 151.77 / 73.14 | 4.06× | 17,375 / 6,723 | 2.96 / 1.12 | 14.44 / 155.26 | 28.03 / 161.93 | 13.59 / 6.67 |
| varchar(127) | 20.37 / 196.76 / 95.02 | 4.66× | 19,021 / 9,296 | 3.27 / 1.06 | 14.24 / 155.19 | 41.78 / 167.59 | 27.54 / 12.40 |
| int2 | 15.49 / 156.03 / 69.12 | 4.46× | 16,642 / 6,645 | 2.62 / 1.34 | 14.32 / 155.16 | 27.66 / 161.24 | 13.34 / 6.08 |

All 12 pairs met the 2× RSS goal and none met 3× CPU. The int8 case ran
Lisp after, Lisp before, then C. The others ran in reverse order.
An earlier int8 trial appeared to pass at 1.67× because C took 43.41 ms.
Reversing the order gave 16.24 ms for C and a ratio of 4.76×. The
qualification above uses fresh runs after removing a redundant HAVING
check. The SQL syntax rules already exclude HAVING.

The [portal test](t/portal-snapshot.py) suspends an index scan, rebinds
both the key and the residual parameter and checks both result sets.
It also checks that a routine in the filter prevents reuse.

### Ordinary point reads after filtered plan reuse

The same [driver](t/varchar-point-read.py) measured ordinary hits and
misses against 50,000 rows. Ratios compare CPU medians across three
batches of 3,000 probes. Memory values are maxima in MiB.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.15× / 3.08× | 14.38 / 155.32 | 27.75 / 161.13 | 13.38 / 5.81 |
| uuid | 3.10× / 2.68× | 14.37 / 155.23 | 31.62 / 186.24 | 17.25 / 31.02 |
| int8 | 3.06× / 3.38× | 14.38 / 155.33 | 27.94 / 161.16 | 13.56 / 5.84 |
| varchar(127) | 3.01× / 2.73× | 14.38 / 155.05 | 47.82 / 221.84 | 33.44 / 66.79 |
| text | 3.52× / 3.32× | 14.38 / 155.04 | 49.32 / 232.00 | 34.95 / 76.95 |
| unprepared | 3.49× / 3.37× | 14.50 / 155.34 | 48.02 / 224.17 | 33.51 / 68.82 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 4.69× / 4.35× | 14.25 / 155.06 | 27.44 / 160.70 | 13.19 / 5.64 |
| uuid | 4.25× / 3.87× | 14.44 / 154.82 | 31.68 / 184.20 | 17.24 / 29.38 |
| int8 | 3.21× / 3.80× | 14.31 / 155.28 | 27.94 / 160.97 | 13.63 / 5.69 |
| varchar(127) | 4.59× / 4.12× | 14.43 / 155.49 | 47.75 / 218.09 | 33.32 / 62.60 |
| text | 4.81× / 4.68× | 14.25 / 155.31 | 49.22 / 234.65 | 34.97 / 79.34 |
| unprepared | 5.10× / 4.52× | 14.38 / 155.25 | 47.43 / 224.73 | 33.05 / 69.47 |

All 72 pairs met the RSS target. Growth reached 2.27× C. Eleven serial
pairs met the CPU target and none did at depth 32. The worst ratios
were 3.84× serial and 5.38× pipelined. These ordinary reads already
qualified for reuse when prepared. The results measure the remaining
gap and cannot establish a CPU gain from the new filter rule.

Separate CPU profiles ran 144,000 checked duplicate-key probes each.
Of 846 int4 and 1,195 varchar samples, 8.2% and 11.2% respectively
included `eval-expr`. Grabbing and releasing mutexes together accounted
for 5.5% and 3.9% of self samples. Time inside a lock includes useful
work and does not measure contention.

Strict compilation, 870 unit cases, 1,177 older checks, portal snapshots
and index regression passed. The wire runs used a socket client for
control requests to limit Lisp processes. The evidence directory
`pg-quals.v09eSq` contains the patches, commands, test timings, raw
profiles and per-sample results.

## Index equality rechecks and mixed integer widths

The [heap reader](backend/executor/exec_index_iterator.lisp) already retains its
last page. In the [four-candidate int4 workload](#prepared-index-scans-with-integer-filters),
3,000 lookups constructed 3,031 heap visibility readers and acquired
9,048 pages including index pages. These counts stayed fixed across the
change. Calls to `eval-binop-expression` fell from 36,000 to 24,000.

Like C's [create_indexscan_plan](../backend/optimizer/plan/createplan.c),
the executor can omit a comparison that the index enforces exactly.
It does so after checking the admitted path and this execution's key.
It follows only AND branches and leaves the original tree intact for
suspended portals, fallback plans and specialized filter selection.

A separate [planner change](backend/executor/exec_index_paths.lisp)
allows all six mixed integer widths for parameterized equality, matching
the [integer_ops family](../include/catalog/pg_amop.dat). The
[key encoder's caller](backend/executor/exec_index_scan.lisp) rules out
values that cannot fit the indexed column before opening the cursor.
The [portal test](t/portal-snapshot.py) first exposed the missed plan.
With a smallint key and a bigint parameter, both literal plans showed an
index scan, yet 300 warmed Binds originally prepared the query 300 times
and opened no equality cursor. After the change these counts were zero
and 300. The test suspends a scan at key 1, binds other values including
65537, then resumes the first portal. [Direct tests](t/rove/sql-tests.lisp)
check both int2 boundaries and empty probes for overflow and NULL.
A generated test checks residual identity and order across 64 AND trees.

### Recheck cost in one process

One disposable server per workload alternated the original and new
filter rules over eight measured batches each, with one warm-up before
each batch. Each batch ran 3,000 checked lookups at depth 32. The dense
case selected eight even payloads from 16 consecutive rows per key.
The scattered case assigned row *i* to key *i* modulo 12,500 and kept
the two payloads below 25,000. The table shows medians before and after.

| Case | CPU ms | Bytes per lookup | GC CPU ms |
| --- | ---: | ---: | ---: |
| int4 | 82.60 / 79.75 | 6,534 / 6,535 | 1.12 / 0.00 |
| varchar(127) | 92.72 / 90.38 | 9,296 / 9,293 | 0.50 / 1.10 |
| Dense | 88.35 / 80.04 | 7,487 / 7,496 | 1.64 / 0.00 |
| Scattered | 74.61 / 74.66 | 6,874 / 6,875 | 1.08 / 1.66 |

The dense case saved 9.4% CPU and the scattered case was flat.
Allocation barely changed. Rebuilding the path to a removed equality
inside a nested AND can allocate new list cells per probe.

### Paired probes after recheck removal

Mixed-width batches used 5,000 rows and 300 probes. Each key had four
consecutive payloads and the filter kept the two even ones. For a wider
parameter the equality was `$1 = k` and servers ran C, before, after.
For a narrower parameter it was `k = $1` with reverse server order.
The remaining cases used 50,000 rows and 3,000 probes with the same
[filters and nullable holdout](#prepared-index-scans-with-integer-filters)
as before, plus dense and scattered keys. All used depth 32. The client
checked both row contents and completion tags. Times and allocation are
medians over three measured batches, following one warm-up. Memory
readings are independent maxima in MiB, with growth computed per server.

| Key / parameter | CPU ms C / before / after | After / C | Bytes per lookup before / after | GC ms before / after | Ready C / after | Peak C / after | Growth C / after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| int2 / int4 | 1.43 / 499.17 / 6.33 | 4.42× | 182,956 / 6,985 | 3.16 / 0.00 | 14.18 / 155.05 | 18.45 / 156.27 | 4.27 / 1.22 |
| int2 / int8 | 1.52 / 503.07 / 6.45 | 4.24× | 182,953 / 6,985 | 3.22 / 0.00 | 14.12 / 155.48 | 18.49 / 156.51 | 4.37 / 1.03 |
| int4 / int2 | 1.64 / 383.81 / 5.75 | 3.49× | 183,094 / 6,877 | 3.00 / 0.00 | 14.44 / 155.32 | 18.67 / 156.54 | 4.23 / 1.23 |
| int4 / int8 | 1.44 / 393.20 / 6.15 | 4.28× | 182,978 / 6,876 | 3.00 / 0.00 | 14.36 / 155.12 | 18.54 / 156.38 | 4.18 / 1.26 |
| int8 / int2 | 1.40 / 389.52 / 6.36 | 4.54× | 184,723 / 6,986 | 3.24 / 0.00 | 14.30 / 155.11 | 18.95 / 156.67 | 4.65 / 1.56 |
| int8 / int4 | 1.56 / 395.83 / 6.53 | 4.20× | 184,699 / 6,986 | 3.21 / 0.00 | 14.31 / 155.16 | 18.80 / 156.43 | 4.49 / 1.27 |

| Case | CPU ms C / before / after | After / C | Bytes per lookup before / after | GC ms before / after | Ready C / after | Peak C / after | Growth C / after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| int4 | 15.39 / 71.66 / 63.50 | 4.13× | 6,536 / 6,540 | 0.00 / 0.00 | 14.12 / 155.26 | 27.09 / 161.37 | 12.97 / 6.11 |
| int2, nullable int8 payload | 19.80 / 88.83 / 68.57 | 3.46× | 6,655 / 6,645 | 1.48 / 1.12 | 14.31 / 155.04 | 27.71 / 161.25 | 13.40 / 6.21 |
| int8 | 16.46 / 72.50 / 70.08 | 4.26× | 6,733 / 6,777 | 1.36 / 1.19 | 14.32 / 155.12 | 27.97 / 161.29 | 13.65 / 6.16 |
| varchar(127) | 17.27 / 98.63 / 89.44 | 5.18× | 9,287 / 9,298 | 1.03 / 1.23 | 14.24 / 155.30 | 42.20 / 170.82 | 27.96 / 15.52 |
| Dense | 18.35 / 89.15 / 81.43 | 4.44× | 7,497 / 7,489 | 1.17 / 1.11 | 14.11 / 155.34 | 26.77 / 159.59 | 12.65 / 4.25 |
| Scattered | 20.49 / 82.93 / 77.62 | 3.79× | 6,875 / 6,867 | 1.54 / 1.48 | 14.31 / 155.11 | 27.27 / 163.00 | 12.96 / 7.88 |

All 36 filtered pairs met the RSS stretch goal, with growth at most
0.61× C. None met 3× CPU. The mixed-width medians dropped from
384–503 ms to 5.75–6.53 ms, still 3.49–4.54× C. The C batches lasted
only 1.4–1.6 ms of server CPU, so use larger batches for fine comparisons.
The other six cases ran in separate servers, where timing varied more
than in the alternating trials. For example, an earlier varchar run was
7.8% slower with the change, while the final one was 9.3% faster.

### Ordinary point reads after recheck removal

The [point-read driver](t/varchar-point-read.py) measured three batches
of 3,000 hits and misses per case with 50,000 rows. Ratios compare CPU
medians. Ready, peak and growth are independent maxima in MiB.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.00× / 3.12× | 14.50 / 155.44 | 27.75 / 160.96 | 13.25 / 5.52 |
| uuid | 3.28× / 3.06× | 14.44 / 155.36 | 31.63 / 185.52 | 17.19 / 30.17 |
| int8 | 3.67× / 3.67× | 14.18 / 155.34 | 27.75 / 162.05 | 13.56 / 6.70 |
| varchar(127) | 2.74× / 2.95× | 14.32 / 155.32 | 47.57 / 224.53 | 33.26 / 69.20 |
| text | 4.08× / 3.78× | 14.37 / 155.16 | 49.47 / 232.32 | 35.11 / 77.16 |
| unprepared | 2.89× / 2.72× | 14.06 / 155.11 | 47.63 / 221.06 | 33.57 / 65.95 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.96× / 4.23× | 14.37 / 155.34 | 27.74 / 160.40 | 13.37 / 5.05 |
| uuid | 4.41× / 4.06× | 14.38 / 155.11 | 31.66 / 180.27 | 17.28 / 25.16 |
| int8 | 3.67× / 4.55× | 14.44 / 155.38 | 27.98 / 161.03 | 13.54 / 5.64 |
| varchar(127) | 4.79× / 4.62× | 14.32 / 155.11 | 47.76 / 224.39 | 33.45 / 69.28 |
| text | 5.25× / 5.01× | 14.24 / 155.05 | 49.50 / 232.49 | 35.25 / 77.44 |
| unprepared | 4.70× / 4.32× | 14.19 / 155.25 | 47.63 / 223.90 | 33.44 / 68.65 |

All 72 ordinary pairs met the RSS target, with growth at most 2.20× C.
Thirteen of 36 serial pairs met 3× CPU, and none at depth 32 did.
The worst CPU ratios were 4.25× serial and 5.58× pipelined. Passing a
median does not establish a pass for every sample.

Strict compilation, 870 unit cases, three focused index cases, 1,177
older checks, portal suspension and the indexed versus sequential result
comparison passed on the final source. The verification batches used
a Unix socket client for control requests. The evidence directory
`pg-recheck.ssTJAT` holds the commands, patches, plan and cursor traces,
timings, failed mixed-width portal assertion and passing reruns.

## Snapshot drain notifications

For 50,000 indexed rows at pipeline depth 32, profile 156,000 prepared
probes per cell with SB-SPROF at 1 ms. The CPU column is total server
CPU per probe. Percentages are inclusive samples across threads and can
overlap. Registration means `register-relation-accesses`, acquisition
means `query-execution-owner-acquire-snapshot` and output means
`force-output`.

| Probe | Samples | CPU µs | Bind | Execute | Registration | Acquisition | Commit | Snapshot release | Output |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| int4 hit | 868 | 22.42 | 22.1% | 38.5% | 0.7% | 2.9% | 12.3% | 2.1% | 6.5% |
| int4 miss | 729 | 19.04 | 27.6% | 24.8% | 1.5% | 4.3% | 14.7% | 2.9% | 5.1% |
| varchar(127) hit | 1,078 | 29.09 | 21.5% | 44.1% | 1.1% | 3.2% | 9.9% | 1.2% | 4.7% |
| varchar(127) miss | 846 | 22.96 | 20.4% | 38.8% | 0.2% | 3.1% | 12.1% | 2.4% | 4.5% |

[PostgreSQL's broadcast](../backend/storage/lmgr/condition_variable.c)
checks the wait queue before waking sleepers. In pg-lisp the
[waiter](backend/access/transam/xact-xid.lisp) requests notification
under the count lock while holding the queue mutex. The
[last release](backend/access/transam/snapshot.lisp) consumes the
request under the count lock, drops that lock and then takes the queue
mutex to broadcast. Cancellation can leave one redundant broadcast.

Without waiters, broadcasts fell from 30,000 to zero for each of 30,000
int4 hits and 30,000 misses. Registering and releasing a reused token
fell from 324 to 178 ns of CPU with zero bytes consed in both versions.
These are medians of eight 500,000-cycle batches per version after one
warmup each, including the XID lock.

Alternate the release functions on the same server in ABBA order,
warming with 4,096 probes before each measured 12,288 probes. Medians
of eight batches per version show mixed CPU changes from −0.9% to
+1.1%. Allocation changed by less than 3 bytes per probe. The isolated
saving did not translate into a consistent SQL speedup.

| Key | Hit CPU ms before / after | Miss CPU ms before / after | Bytes per hit / miss after |
| --- | ---: | ---: | ---: |
| int4 | 255.73 / 255.48 | 203.53 / 205.75 | 6,267 / 5,847 |
| int8 | 244.52 / 243.29 | 200.63 / 198.89 | 6,665 / 6,216 |
| varchar(127) | 351.24 / 349.21 | 271.03 / 270.61 | 8,201 / 7,468 |

Fresh paired runs against pinned C used 3,000 probes per sample and
three samples per outcome. CPU ratios use medians. RSS columns give
maxima in MiB across hits and misses, with growth computed within each
sample. Unprepared uses varchar(127).

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 2.78× / 2.62× | 14.30 / 155.39 | 27.55 / 161.01 | 13.25 / 5.63 |
| uuid | 4.18× / 4.14× | 14.25 / 155.33 | 31.49 / 180.84 | 17.24 / 25.51 |
| int8 | 3.17× / 3.23× | 14.06 / 155.39 | 27.72 / 160.56 | 13.66 / 5.18 |
| varchar(127) | 3.55× / 3.51× | 14.19 / 155.23 | 47.42 / 224.60 | 33.23 / 69.37 |
| text | 3.75× / 3.49× | 14.44 / 155.43 | 49.70 / 232.86 | 35.26 / 77.43 |
| unprepared | 3.36× / 3.14× | 14.25 / 155.38 | 47.61 / 225.04 | 33.36 / 69.66 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 4.58× / 4.97× | 14.44 / 155.26 | 27.57 / 160.53 | 13.13 / 5.27 |
| uuid | 4.77× / 4.23× | 14.24 / 155.20 | 31.24 / 185.96 | 17.00 / 30.77 |
| int8 | 5.28× / 5.34× | 14.23 / 155.19 | 27.79 / 161.41 | 13.55 / 6.22 |
| varchar(127) | 5.31× / 4.86× | 14.44 / 155.21 | 47.57 / 224.57 | 33.13 / 69.36 |
| text | 5.09× / 4.35× | 14.18 / 155.19 | 49.50 / 234.55 | 35.32 / 79.37 |
| unprepared | 4.34× / 4.57× | 14.05 / 155.23 | 47.63 / 221.67 | 33.57 / 66.44 |

All 72 pairs met the 3× RSS growth target. Only the six serial int4
pairs met the CPU target. Prioritize Bind and Execute, which accounted
for much larger shares of CPU than reader registration or snapshot
release.

The [Rove case](t/rove/snapshot-tests.lisp) checks an unrequested
drain, a partial release and two sleepers that must wake before timeout.
A separate stress run exercised the production wait loop with three
waiters across 100 drains. The strict build, 870 Rove cases, 1,177
legacy checks, portal snapshot, index regression, portal lifecycle,
physical replay and shutdown passed. Portal snapshot, index regression
and benchmark control requests used a socket client to
stay within the Lisp process limit. The benchmark driver sent the
measured SQL directly. The remaining integration checks used native
clients. Local evidence is in `pg-ha-artifacts/pg-bindcpu.m2YyE1`.

## Compact Bind text decoding

The [snapshot profiles](#snapshot-drain-notifications) separate Bind
parameter decoding from portal setup and the cost of constructing and
running an iterator. Entries are inclusive percentages of server samples.
Page acquisition includes heap and index reads. Row output covers
`send-select-data-row`, and flush covers SBCL's output buffer.

| Probe | Decode parameters | Initialize portal | Build iterator | Acquire page | Send row | Flush |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| int4 hit | 1.5% | 16.6% | 5.3% | 4.7% | 2.5% | 6.2% |
| int4 miss | 2.3% | 19.3% | 5.3% | 2.1% | — | 4.9% |
| varchar(127) hit | 3.9% | 14.7% | 3.5% | 16.0% | 1.3% | 4.7% |
| varchar(127) miss | 5.1% | 13.2% | 4.5% | 9.6% | — | 4.3% |

Like [exec_bind_message](../backend/tcop/postgres.c), the
[Bind decoder](backend/tcop/extended-query.lisp) checks each field
within the supplied byte length. It now calls the existing
[wire decoder](backend/libpq/pqcomm.lisp), which copies ASCII into
an owned base string and decodes bounded UTF-8 directly. Bind still
rejects embedded NULs and reports the first offending byte sequence.

On one live server, switching among the original decoder, the shared
decoder with wide strings and the shared decoder with compact ASCII
gave median hit CPU of 322.42, 314.57 and 308.94 ms per 12,288 probes
for varchar(127). Miss CPU was 262.95, 253.68 and 255.97 ms. Both
shared variants saved about 1,210 bytes per probe. Compact ASCII saved
another 278 bytes. Each variant ran six times in forward and reverse order.

For the saved change, alternate the original and new decoders in ABBA
order on a fresh server per key type. Warm each batch with 4,096 probes
and measure the next 12,288 at depth 32. The table shows medians of
eight batches per decoder per outcome. The
[driver](t/varchar-point-read.py) option `--multibyte` replaces three
ASCII characters with `é€😀`, keeping the character count and unique
suffix unchanged. Here multibyte uses varchar(127) with lengths 60–127
and text uses exactly 127 ASCII characters.

| Key | Hit CPU ms before / after | Miss CPU ms before / after | Fewer bytes per hit / miss |
| --- | ---: | ---: | ---: |
| varchar(127) | 332.40 / 316.92 | 264.40 / 251.78 | 1,485 / 1,488 |
| multibyte | 334.54 / 316.61 | 262.67 / 241.38 | 1,211 / 1,211 |
| text | 352.19 / 332.62 | 284.20 / 259.69 | 1,631 / 1,632 |
| int4 | 246.90 / 243.22 | 205.67 / 203.51 | 224 / 239 |
| int8 | 238.86 / 233.20 | 201.73 / 197.08 | 496 / 492 |
| uuid | 265.35 / 256.76 | 215.72 / 206.51 | 818 / 815 |

CPU fell 1.0–8.6% across the twelve medians. To qualify against pinned
C, use 50,000 rows, three samples of 3,000 probes per outcome, and
`--skip-allocation`. Check the literal plan and the prepared index path.
Unprepared uses ASCII varchar(127). Ratios compare median CPU. RSS
columns report maxima in MiB across hits and misses. Compute each
sample's growth from its own ready reading before taking the maximum.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 2.49× / 2.60× | 14.17 / 155.63 | 27.54 / 161.74 | 13.37 / 6.11 |
| uuid | 3.34× / 3.03× | 14.23 / 155.13 | 31.41 / 186.71 | 17.18 / 31.59 |
| int8 | 3.42× / 3.17× | 14.43 / 155.19 | 27.94 / 161.31 | 13.51 / 6.12 |
| varchar(127) | 3.10× / 2.73× | 14.18 / 155.26 | 47.63 / 224.35 | 33.45 / 69.09 |
| text | 3.45× / 3.17× | 14.31 / 155.18 | 49.70 / 229.75 | 35.39 / 74.56 |
| multibyte | 3.49× / 3.35× | 14.20 / 155.19 | 48.53 / 214.56 | 34.33 / 59.37 |
| unprepared | 3.17× / 3.09× | 14.44 / 155.25 | 47.83 / 225.14 | 33.39 / 69.89 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.88× / 4.33× | 14.43 / 155.42 | 27.68 / 161.71 | 13.25 / 6.29 |
| uuid | 3.58× / 3.44× | 14.37 / 155.19 | 31.56 / 188.72 | 17.19 / 33.54 |
| int8 | 4.26× / 4.14× | 14.38 / 155.48 | 27.92 / 161.01 | 13.54 / 5.53 |
| varchar(127) | 4.27× / 4.01× | 14.24 / 155.25 | 47.43 / 221.27 | 33.19 / 66.02 |
| text | 4.74× / 4.62× | 14.25 / 155.17 | 49.31 / 242.18 | 35.07 / 87.01 |
| multibyte | 4.53× / 3.77× | 14.37 / 155.07 | 48.70 / 214.03 | 34.32 / 58.96 |
| unprepared | 4.46× / 3.89× | 14.30 / 155.38 | 47.81 / 214.98 | 33.50 / 59.60 |

All 84 pairs met the RSS growth target. The worst ratio was 2.48×.
Lisp peaked at 242.18 MiB and C peaked at 49.70 MiB across these
tests. Eleven of 42 serial pairs met the CPU target, including all
six int4 pairs, one ASCII varchar hit, three ASCII varchar misses and
one multibyte miss. None at depth 32 passed CPU. The mixed outcomes
on varchar and the independent holdout leave CPU qualification open.

The strict build, 870 Rove cases (22,268 assertions), 1,177 legacy
checks and three focused Bind tests (18 final assertions) passed.
The [field test](t/rove/logical-extended-protocol-tests.lisp) checks
storage, ownership and the exact diagnostic for a split multibyte
character. Paired C wire tests passed for Bind and DataRow, defaults,
constraints, aggregates and restart. Portal snapshot and index scan
regressions passed. The wire harness and benchmark control requests
used a Unix socket client where needed to limit concurrent Lisp images.

Verification occupied 187.94 s of a 200.08 s span, with 276.65 s
summed across batches. Strict compilation overlapped the focused tests.
The longest batch was the 97.31 s paired defaults and binary suite.
The cold test system load took 33.16 s and dropped to 0.55 s for the
unit batch using cached outputs. Keep that cache and overlap independent
wire tests with the 15.38 s unit batch. The slowest unit case was
`queued-clog-and-pages-prefix-contract` at 1.87 s. Local logs and
timings are in `pg-ha-artifacts/pg-bindutf8.F7mJ7t` and the adjacent
`test-timings.jsonl`.

## Read-only cached relation validation

[PostgreSQL's CheckCachedPlan](../backend/utils/cache/plancache.c)
takes executor locks and rechecks validity. pg-lisp likewise registers
readers on every [cached Bind](backend/tcop/extended-query.lisp). It
previously copied the whole relation description to allow a fallback
to a sequential scan. A cached Bind replans on a stale index, so it
can share the planner's description. Only the captured TOAST descriptor
and heap and index numbers need a private prefix for Execute.

[Reader admission](backend/executor/exec_relation_access.lisp) checks
the committed index descriptor by its catalog name and confirms that
its OID still belongs to the table. A transaction with staged catalog
changes still enumerates visible indexes because its new indexes can
be absent from the committed table's OID list. A cold plan still owns
its private description and can downgrade a stale scan.

Measure with the same [driver](t/varchar-point-read.py) on 50,000 rows.
Alternate the prior and current cached Bind functions on one server
per key type in ABBA order. Warm each batch with 4,096 probes and
measure the next 12,288 at depth 32. Report medians of eight batches
per version per outcome. The additional int4 holdout has 48 indexes
on an unrelated table and four more on the probed table's payload.
Multibyte uses varchar(127) with `--multibyte`. Text uses 127 ASCII
characters.

| Key | Hit CPU ms before / after | Miss CPU ms before / after | Fewer bytes per hit / miss |
| --- | ---: | ---: | ---: |
| int4 | 248.10 / 240.75 | 207.45 / 202.72 | 416 / 415 |
| int8 | 258.80 / 247.22 | 233.18 / 236.22 | 417 / 418 |
| uuid | 278.51 / 274.15 | 234.75 / 230.72 | 416 / 418 |
| varchar(127) | 318.80 / 315.16 | 259.39 / 254.18 | 415 / 416 |
| text | 349.30 / 344.24 | 276.88 / 274.35 | 399 / 400 |
| multibyte | 308.37 / 305.89 | 245.68 / 239.00 | 415 / 416 |
| many indexes | 241.59 / 229.40 | 203.44 / 192.72 | 481 / 478 |

The many-index holdout saved 5.0–5.3% CPU. Other medians fell
0.8–4.5% except for int8 misses, which rose 1.3%. All cases saved
allocation. These are small CPU changes relative to the remaining gap.

Fresh qualification against pinned C uses three samples of 3,000
probes per outcome with allocation measurement off. Unprepared uses
ASCII varchar(127). Check both the literal plan and the prepared index
path when applicable. Compare median server CPU. RSS maxima across
hits and misses are in MiB, computing growth within each sample.

| Serial | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 3.04× / 3.71× | 14.32 / 155.32 | 27.57 / 161.37 | 13.25 / 6.04 |
| uuid | 3.23× / 2.84× | 14.44 / 155.34 | 31.68 / 185.54 | 17.24 / 30.20 |
| int8 | 3.25× / 2.94× | 14.25 / 155.35 | 27.75 / 161.55 | 13.50 / 6.20 |
| varchar(127) | 2.99× / 2.89× | 14.25 / 155.27 | 47.64 / 224.43 | 33.38 / 69.16 |
| text | 3.24× / 3.22× | 14.17 / 155.29 | 49.28 / 224.83 | 35.11 / 69.54 |
| multibyte | 3.91× / 3.74× | 14.38 / 155.27 | 48.68 / 213.19 | 34.30 / 57.92 |
| unprepared | 3.04× / 3.54× | 14.38 / 155.36 | 47.64 / 222.09 | 33.26 / 66.73 |
| many indexes | 3.16× / 2.99× | 14.18 / 155.52 | 28.19 / 162.57 | 14.00 / 7.05 |

| Depth 32 | CPU hit / miss | Ready C / Lisp | Peak C / Lisp | Growth C / Lisp |
| --- | ---: | ---: | ---: | ---: |
| int4 | 4.56× / 4.41× | 14.05 / 155.30 | 27.37 / 161.25 | 13.31 / 5.95 |
| uuid | 4.04× / 3.84× | 14.37 / 155.14 | 31.62 / 184.95 | 17.25 / 29.80 |
| int8 | 4.05× / 4.09× | 14.31 / 155.46 | 27.95 / 161.12 | 13.63 / 5.66 |
| varchar(127) | 4.13× / 3.57× | 14.31 / 155.36 | 47.80 / 222.00 | 33.48 / 66.64 |
| text | 4.85× / 4.43× | 14.06 / 155.25 | 49.48 / 230.46 | 35.43 / 75.21 |
| multibyte | 5.08× / 4.58× | 14.18 / 155.34 | 48.70 / 216.12 | 34.52 / 60.78 |
| unprepared | 5.09× / 4.53× | 14.50 / 155.25 | 47.98 / 224.74 | 33.48 / 69.49 |
| many indexes | 3.86× / 4.68× | 14.32 / 155.07 | 28.48 / 161.90 | 14.16 / 6.84 |

All 96 pairs met the RSS growth target, with a worst ratio of 2.12×.
Fifteen of 48 serial pairs met CPU and none at depth 32 did. No key
type met CPU in all six serial pairs. For serial int4 hits, median
C / Lisp CPU was 74.86 / 227.92 ms, compared with 89.01 / 222.05 ms
in the [previous run](#compact-bind-text-decoding). For misses it was
51.01 / 189.03 ms versus 74.42 / 193.27 ms. The miss ratio rose from
2.60× to 3.71× even though Lisp CPU fell. Use interleaved runs to
separate changes to Lisp from variation in the C denominator.

The [portal regression](t/portal-snapshot.py) binds two portals to
one plan and fetches 11,000 characters from a column with external
storage. Without the private TOAST prefix, Execute failed with
`XX000` because the cursor's index was outside the lease domain.
With it, both portals return their expected values. In a separate
filtered scan, background VACUUM advanced the catalog generation from
16 to 17 between Binds, legitimately invalidating the plan. Disable
autovacuum on that fixture only. An injected two-second delay and
three ordinary repeats then passed with the plan-sharing checks intact.

Strict compilation, 870 Rove cases (22,276 checks), 1,177 legacy
checks, paired binary and defaults tests including restart, and index
regression passed. Verification took 395.92 s across overlapping runs
summing to 550.58 s, including 50.30 s of failed checks and negative
controls. An earlier live function trial took another 4.29 s before
an inferred return type mismatch. The revised predicate preserves a
list result. The second focused test load took 46.35 s and the cached
unit load took 0.56 s. Keep the cache and overlap independent strict
compilation with verification. The longest final wire batch was the
68.52 s defaults suite. The slowest final unit case was
`queued-clog-and-pages-prefix-contract` at 1.09 s. Socket clients
handled control requests to limit Lisp processes. Local evidence is
in `pg-ha-artifacts/pg-bindplan.jLBiF9` and the adjacent
`test-timings.jsonl`.
