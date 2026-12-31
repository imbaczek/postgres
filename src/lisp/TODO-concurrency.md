# P16 — Concurrent relation and page access

[Ownership audit](LOCKING.md) · [Development TODO](TODO.md)

## Qualification

Use the same pinned runtime, filesystem and dataset on each side of a
change. Measure single-client costs and run 2, 4 and 8 clients. Separate
unrelated tables, disjoint rows on the same table, a duplicate-key wait,
a long index scan and maintenance with checkpoint. Check SQL results
against C where the same operations are supported. Record throughput,
latency percentiles, CPU, RSS growth, allocation, GC, cache traffic, WAL
and lock wait and hold distributions. Trace a deterministic overlap in
addition to measuring throughput.

Dependencies between the stages are intentional. Move one boundary at a
time. Keep a working fallback for any caller still relying on a broader
guard. Preserve the format of pages and WAL.

## Measurement method

The [concurrency diagnostic](t/concurrency-performance.py) starts fresh pairs
of servers. The default mix starts with 8,192 rows in eight slots.
A writer issues 32 transactions. Each transaction updates two original rows, deletes two others
and inserts two new keys. Check every command tag, final ID and update
value, and compare the payloads with C. Each read request is one indexed
lookup. The direct [arbitration checks](t/concurrency-ownership.py) force a
transaction ID wait before letting a third client write to the same heap
and index. The [range probe](t/btree-range-memory.py) pauses a real scan
and distinguishes a queued writer from one that commits during the pause.

| Workload | What the clients share |
|---|---|
| separate | Each client writes to a different heap and primary index. |
| shared | Disjoint original ranges of one indexed heap. Inserts and new tuple versions can share tail pages. |
| heap | The same DML without a primary index, including the cost of scanning for each target. |
| read | One primary index per client, with no writes. |
| scan | Each client sums IDs in its own heap without an index. A full count before CHECKPOINT warms visibility hints on both servers. |
| delete | Each client deletes short ranges inside its own region of one frozen indexed heap. |
| neighbors | Clients alternate neighboring ranges in the same frozen heap. The rows are disjoint but can start on the same page. |
| range | One client reads an ordered half of an indexed heap. Other clients change versions inside that half and insert above it. |
| maintenance | The shared workload with an additional session issuing VACUUM and CHECKPOINT after the first commit. The trace counts actual overlaps for each command. |

Use the same pinned C build, SBCL and storage. Compile each revision before
measuring so that compiler RSS stays out of the server high-water mark.
For example, run the following in a private workspace with the desired CPU
affinity and `PG_C_BINDIR` pointing at the C binaries.

```sh
t/compile.sh
python3 t/concurrency-performance.py --postgres-bin "$PG_C_BINDIR" --samples 3
python3 t/concurrency-performance.py --postgres-bin "$PG_C_BINDIR" --observe
python3 t/concurrency-performance.py --postgres-bin "$PG_C_BINDIR" --case separate \
  --type int8 --type uuid --type ascii127 --type int2 --type date --type float8 --clients 4 --samples 3
python3 t/concurrency-performance.py --postgres-bin "$PG_C_BINDIR" --case scan \
  --type ascii127 --rows 262144 --transactions 6 --samples 3
python3 t/concurrency-performance.py --postgres-bin "$PG_C_BINDIR" --case delete --case neighbors \
  --batch 32 --transactions 16 --samples 3
python3 t/concurrency-ownership.py --postgres-bin "$PG_C_BINDIR"
python3 t/concurrency-ownership.py --postgres-bin "$PG_C_BINDIR" --kind range
python3 t/concurrency-performance.py --postgres-bin "$PG_C_BINDIR" --case range \
  --type int4 --type int8 --rows 16384 --transactions 32 --batch 2 --samples 3
python3 t/btree-range-memory.py --writer-only --rows 50000
python3 t/btree-range-memory.py --writer-only --rows 50000 --mid-scan
```

CPU covers persistent server threads on Lisp and the client backends on C.
The cluster field includes the persistent C auxiliary processes as well.
RSS growth subtracts the same processes' ready readings before setup from
the sum of their peaks through execution. Shared pages in C can count more
than once. Allocated bytes and GC CPU cover all Lisp threads. WAL position
differences include padding and address gaps. Compare client throughput
from first send to last reply, and p50/p95/p99 per request. With multiple
clients the driver also spends time decoding replies on one Python process.
The asynchronous variant measures acceptance. A later snapshot can settle
the pending WAL after the last reply.

### Reading lock measurements

Use `--observe` separately. The [counters](backend/utils/lwlock.lisp) group
locks by purpose, as C [identifies LWLock waits by tranche](../backend/storage/lmgr/lwlock.c#L684).
They measure acquisition through ownership, including spins and OS scheduling,
then ownership until release. A nonlocal exit from the critical section
counts. A cancelled acquisition, a nested batch and a reentrant B-tree
writer do not add acquisitions. Each distribution has 32 buckets. Bucket
zero counts zero ticks. Bucket *i* starts at 2^(*i*−1) ticks, with the
last bucket open-ended. The trace includes clock frequency and exact tick
sums. Times can overlap, both across clients and inside a larger critical
section. Do not sum wait or hold times as elapsed time.

`write` includes the token-preserving catalog read path. `catalog` is the
catalog mutex in lwlock. `wal-page` covers the page inspection and batch
macros, `wal-publish` the WAL critical and fenced publication paths, and
`wal-snapshot` primary snapshot settlement. The [audit](LOCKING.md) also
lists direct WAL callers outside these three counters. `btree-write`
includes waiting for readers to release their leases. `smgr` covers the
registry, including the original serialized I/O on the baseline. From
stage 2, `smgr-io` covers per-fork ownership, including stream position.
Stage 3 records the publication portion of a private proposal under
`page-content`. A `page-retries` event counts a stale proposal, including
the last one before a guarded fallback.
Counter collection is off by default. Each completed
acquisition updates the original counter array after release. Stop recording
after foreground completion. Late background work can fall outside this
cut. The extra clock and control requests affect instrumented CPU and heap
usage. Use the plain pairs for comparisons.

`reads` counts pages returned through the storage read path, including
read-ahead window hits. Deferred and dirty hits take separate paths.
`writes` counts home pages. `clean-hits` includes immutable directory
lookups and `borrows` counts successful registered pins. `page-copies`
counts new full-page vectors at the measured buffer and WAL transfer
points and, from stage 3, at range cursor leaf copies. `page-reuse`
counts copies into existing vectors there. WAL record
bytes exclude address gaps.

## Milestones

- [x] Inventory and measure existing ownership. Identify the first source
  of contention with controlled holds and a multi-client baseline.
- [x] Separate file-position ownership by relation and fork. Verify overlap
  and close, reopen, reset and synchronization races.
- [x] Validate private heap edits against a page generation. Include storage
  identity, a concurrent extension under its existing owner and cancellation.
- [x] Convert ordinary INSERT, UPDATE and DELETE. Give unlocked appends a
  separate extension owner. Audit uniqueness, conflict waits, TOAST,
  visibility, contributors, checkpoint and replay.
- [x] Measure long B-tree reads against writers. Retain the lease unless
  a separately verified traversal can handle splits, duplicates and removal.
- [x] Audit remaining guards, retire obsolete ones and exercise the final
  lifecycle, crash and performance matrix.

## 1. Ownership baseline

On `62fc2f9ec22` and the instrumentation patch, three fresh pairs per
case alternated engine order and revision order. Each revision ran 78
pairs on CPUs 2–9 using the same SBCL build, PostgreSQL 20devel and
backing filesystem. All VACUUM and CHECKPOINT windows had foreground
overlap. The figures below use medians with collection disabled. CPU,
allocation and WAL volume are per request. The CPU ratio is the median
of paired ratios.

| Workload | Clients | Parent CPU µs | CPU µs | CPU / C | TPS | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| separate | 1 | 974.2 | 960.4 | 4.97× | 188 | 976 | 5.28/6.37/6.75 | 102.1 | 32.5 |
| separate | 8 | 1922.7 | 1920.0 | 7.03× | 193 | 896 | 40.36/60.43/73.46 | 94.5 | 79.9 |
| shared | 1 | 1476.3 | 1497.9 | 8.02× | 172 | 972 | 5.74/6.82/7.63 | 100.2 | 32.3 |
| shared | 8 | 2938.6 | 2959.0 | 10.97× | 186 | 883 | 42.20/59.97/67.11 | 112.0 | 59.9 |
| heap | 1 | 3969.7 | 4067.2 | 5.02× | 117 | 602 | 8.25/9.12/16.28 | 876.4 | 16.2 |
| heap | 8 | 5868.1 | 5844.7 | 6.42× | 179 | 921 | 43.50/53.90/59.34 | 868.6 | 35.5 |
| read | 1 | 68.6 | 76.3 | 1.37× | 3950 | 4096 | 0.24/0.40/0.77 | 7.9 | 0.0 |
| read | 8 | 100.6 | 97.5 | 0.95× | 1865 | 1858 | 4.24/5.66/6.28 | 3.8 | 0.0 |
| maintenance | 1 | 1484.1 | 1472.6 | 6.12× | 149 | 883 | 5.67/9.26/36.58 | 116.4 | 34.1 |
| maintenance | 8 | 3292.2 | 3374.7 | 11.88× | 180 | 879 | 42.91/63.69/81.23 | 114.7 | 60.9 |

Single-client lookups used 11% more CPU than the parent in these short runs.
At 2–8 clients the change ranged from −5% to +2%. Five longer pairs with
512 lookups per client gave 60.85 µs on the parent and 54.06 µs on the
change, reversing the small-sample result. Across write workloads,
including int8, UUID, 127-byte ASCII varchar, int2, date and float8 holdouts,
CPU and allocation medians were within 3% of the parent. The write CPU
goal remains open. On the shared index, CPU rose from 8.02× C at one
client to 10.97× at eight. Checkpoint and vacuum brought the eight-writer
cluster cost to 11.54× C. Single-client reads stayed below 1.4× C CPU.
The eight-client heap-only run used 25.98 ms of GC CPU.

| Eight clients | Lisp ready/peak/growth MiB | C ready/peak/growth MiB |
|---|---:|---:|
| separate | 152.74/154.73/1.99 | 107.40/145.29/37.75 |
| shared | 152.85/154.42/1.70 | 107.89/144.95/36.24 |
| heap | 152.94/159.45/6.51 | 108.24/141.75/33.41 |
| read | 152.86/154.64/1.96 | 107.30/128.72/21.42 |
| maintenance | 152.82/154.66/1.84 | 121.23/161.57/40.34 |

The [XID wait checks](t/concurrency-ownership.py) exercised uniqueness,
ON CONFLICT DO NOTHING and DO UPDATE, UPDATE and DELETE. Each ran through
commit, rollback and cancellation. The third client wrote a different
key through the same heap and index while the contender remained blocked.
Both engines agreed on command tags, errors and rows. The [50,000-row
range fixture](t/btree-range-memory.py) let a writer finish while the
sequential reader was paused. Equality and bounded index scans kept
the writer waiting 26.62 and 22.58 ms, including the deliberate pause.

### Contention at eight writers

The separate-table trace reported these cumulative times. The three
percentiles give the upper edge of each p50/p95/p99 bucket in µs.

| Class | Acquisitions | Wait ms | Hold ms | Wait µs | Hold µs |
|---|---:|---:|---:|---:|---:|
| write | 9988 | 7302.71 | 1339.23 | 0/8191/16383 | 1/127/8191 |
| smgr | 15951 | 1.33 | 46.80 | 0/1/1 | 1/15/31 |
| wal-page | 12480 | 1723.87 | 55.93 | 0/63/8191 | 3/15/31 |
| wal-publish | 263 | 16.74 | 1228.11 | 0/63/4095 | 8191/8191/8191 |
| wal-snapshot | 1536 | 344.13 | 3.59 | 0/127/8191 | 3/7/15 |
| btree-write | 1024 | 0.37 | 1620.08 | 0/1/1 | 127/8191/16383 |

The trace counted 495 storage reads, 2,503 home writes, 8,589 clean
hits, 6,328 borrows, 311 new page copies, 260 copies into existing
vectors and 20,630,088 WAL record bytes. Sharing an index added 519 ms
of B-tree writer waits. In the heap-only workload, page-state callers
waited 7,060 ms for WAL. With asynchronous acknowledgment on separate
tables the snapshot path spent 1,021 ms holding WAL to capture snapshots
and settle earlier commits.

The write mutex serializes independent clients, including time its
owner waits for WAL. Storage waiting is already hidden behind both.
Start with fork I/O so that a cold miss can release the registry and
WAL before reading from disk. Verify actual progress with a paused read.
Changing stream ownership alone leaves synchronous WAL publication in
the path of every durable commit. The comparison and per-client traces
are in `../pg-ha-artifacts/pg-lisp-p16-ownership.O5XJ2vGf/`.

## 2. Fork I/O

The [revised ownership rules](LOCKING.md#current-storage-ownership-after-p162)
separate the short registry, a pin covering the queue and transfer,
and the mutex for one file position. Fsync and close of the whole
store drain users. Forget holds both forks through unlink.

The [native fixture](t/join-ddl-concurrency.sh) stops a frontend at a cold
heap read with its own fork mutex held. While it is stopped a second
frontend reads a different heap from disk, commits two updates and reads
the changed rows. The test checks a completed home write, both sets of
results and the owners at the barrier. A failed transfer cannot leave the
old bytes cached. The [storage tests](t/rove/smgr-tests.lisp) also cover
two forks of the same node, stale reads and delayed admissions, borrowed
vectors, interrupt delivery during pin registration and I/O, and queued
waiters across reset, forget, fsync, reopen and shutdown.

The first version released WAL for every eligible cold miss but took it
again after each transfer. On eight wide scans it made 67,056 WAL page
acquisitions for 33,504 pages. Large sequential scans now use a private
eight-page window after adjacent misses. Each lookup still checks the
current clean WAL interval and home generation. A fresh lookup resolves
stale bytes. Scratch handles carry the cache tag until an edit needs the
full WAL key. The short registry waits use the existing bounded frontend
spin policy.

For the comparison with `92984245744`, both revisions used the same
driver. Scan pairs have 262,144 rows with 127-byte ASCII values or
1,048,576 rows with integer values across eight heaps. Each client
sums its heap six times. A count before the initial checkpoint avoids
charging first-time hint updates to timed C scans. The diagnostic
captures earlier cold experiments separately. Other workloads follow
the stage 1 schedule.

| Workload | Clients | Parent CPU µs | CPU µs | CPU / C | TPS | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| separate | 8 | 1920.3 | 1864.2 | 6.97× | 193 | 876 | 39.28/62.26/70.93 | 98.6 | 79.8 |
| shared | 8 | 2889.1 | 2903.9 | 11.03× | 188 | 874 | 41.37/57.19/62.85 | 118.9 | 59.8 |
| heap | 8 | 5839.4 | 5972.7 | 6.73× | 180 | 929 | 43.60/53.87/59.55 | 876.9 | 36.3 |
| read | 8 | 93.2 | 94.0 | 0.96× | 1872 | 1855 | 4.26/5.64/6.30 | 3.8 | 0.0 |
| maintenance | 8 | 3256.6 | 3392.8 | 12.34× | 180 | 879 | 42.41/62.71/77.49 | 114.7 | 58.8 |
| ascii127 scan | 1 | 2078.8 | 1999.7 | 2.28× | 435 | 879 | 2.23/2.56/2.56 | 112.1 | 0.0 |
| ascii127 scan | 2 | 2291.2 | 2122.3 | 2.13× | 793 | 1569 | 2.43/2.86/2.86 | 94.4 | 0.0 |
| ascii127 scan | 4 | 5255.7 | 2237.8 | 1.98× | 1264 | 2584 | 2.91/4.25/4.31 | 85.6 | 0.0 |
| ascii127 scan | 8 | 8949.8 | 2663.5 | 2.10× | 1947 | 2133 | 3.39/7.38/7.94 | 81.2 | 0.0 |
| int4 scan | 8 | 13920.7 | 5871.1 | 1.82× | 1070 | 1674 | 6.03/9.88/10.39 | 81.8 | 0.0 |
| int8 scan | 8 | 12966.6 | 5751.3 | 1.98× | 1033 | 1783 | 6.14/9.41/11.78 | 81.2 | 0.0 |

At eight clients the three paired scan medians used 30%, 42% and
44% of the parent CPU for ASCII, int4 and int8. Wide throughput rose
from 404 to 1,947 requests/s. All three are below the 3× CPU and RSS
growth goals. Wide ready/peak/growth in MiB was 152.83/202.21/49.45
on Lisp and 107.37/216.98/109.73 on C. The two integer scans used at
most 61 MiB above ready on Lisp. Median GC time was zero for every
scan.

Write throughput remains close to the parent. Shared writes at eight
clients allocated 8% more per transaction and cost 11.03× C CPU.
Four-client separate writes across int2, int8, float8, date, UUID and
ASCII cost 7.15–8.12× C CPU. All maintenance runs overlapped both
VACUUM and CHECKPOINT. With maintenance at eight clients the Lisp
process used 152.79/157.56/4.77 MiB and C sessions used
121.79/162.73/40.83 MiB. The Lisp GC median was 3.07 ms. The CPU
target for writes remains open.

An instrumented eight-client wide scan returned 33,504 pages on each
revision. WAL page acquisitions fell from 33,552 to 48 and their summed
wait fell from 667.00 to 0.11 ms. The child took 4,320 fork locks with
0.29 ms of wait and 46,416 registry locks with 39.61 ms of wait.
Eight independent writers still waited 6,806 ms for the write lock and
1,905 ms for WAL page state. WAL publication held the lock for 1,180 ms.
Registry and fork waits added up to 4.09 ms. The remaining serialization
includes synchronous WAL and legacy heap edits.

The full comparisons, per-client histograms and failed probes are in
`../pg-ha-artifacts/pg-lisp-p16-forks.z6IG1HAP/`.

## 3. Private edits of heap pages

The [page registry](backend/storage/page-locks.lisp) retains a generation
only while a proposal can use it. A qualifying DELETE edits a private
copy before taking a page content mutex. It can overlap both converted
and legacy edits. The [publication order](LOCKING.md#stage-3--heap-page-edits)
still includes the global writer lock, to avoid losing edits made by
callers that hold it from read through write. This first step changes
DELETE preparation only. Heap extension retains its existing writer
until the inserters move in stage 4. In-place upgrades require a restart
to load the new ASDF component and rebuild all observation offsets.

The [native checks](t/concurrency-ownership.py) stop the first writer
after editing its copy. Another backend commits on a different table,
clears a different heap block in the same visibility map page, or
appends 4,096 rows before the first writer resumes. These take no
retry. The map test checks the target flags and the number of untouched
visible and frozen blocks before either publication, between them and
after both. A different DELETE on the same page, a neighboring UPDATE,
a competing DELETE of the same row and an uncommitted neighboring
DELETE each require one retry. An ON CONFLICT claim with a false WHERE
clause changes no heap bytes. The DELETE must release the pin before
waiting for the owning transaction. A cancelled proposal leaves all
rows visible. Compare every command result and surviving row with C.
C executes the rival first and takes cancellation at a transaction wait.

[Page tests](t/rove/page-lock-tests.lisp) interrupt the backend just
after registration, at each mutex wait and in publication cleanup.
They cover savepoint undo, repeated supersession, node reuse, spilled
and resident images, borrowed bytes, and immutability and contributors
of a pending publication. A real [restart test](t/pending-pages.py)
forces two transactions to share both heap and index pages. It kills
the server before the terminal record, after WAL flush before CLOG
completion, and after the first home write. The first restart loses
both transactions. The others keep just the committed changes. Recovery
checks transaction status, empty dirty and pending maps, on-disk page
checksums, and results via sequential and indexed plans.

### Finding the pages to edit

The first version still scanned all 8,192 rows for a small indexed
range. At eight clients an int4 DELETE cost 10.57× C CPU and the
127-byte ASCII case cost 18.41×. In separate eight-writer CPU profiles
with shorter runs of four or eight rows per statement, `heapam-scan`
appeared in 169 of 301 int4 samples and 236 of 322 wide samples.
Transaction publication appeared in 76 and 57 samples. These are
inclusive sample shares. The profiler is disabled for timings.

The [executor](backend/executor/exec_joined_dml.lisp) can now collect
a sorted set of candidate blocks from a plain index for a proven
integer DELETE. As in a [lossy bitmap scan](../backend/executor/nodeBitmapHeapscan.c#L192)
it must check visibility and the full qualification on every candidate
page. It releases the read lease before using those pages. The 65th
index TID triggers an ordinary scan before any edit. This limits the
number of candidates held. A sparse index can still have many empty
leaves to visit. An existing lease or an unsuitable index also leaves
the scan unchanged. The non-detachable probe reserves the session's
spare leaf image until it discards the cursor, including early exit.
[Generated cases](t/rove/joined-dml-tests.lisp) cover open and closed
bounds, duplicate runs, disordered heap positions and the cutoff.

### Stage 3 measurements

Against `314e51e026b`, each revision ran three fresh pairs per cell,
alternating which revision went first. Each DELETE takes a 32-row
interval per transaction for 16 transactions per client. A companion
test marks three heap pages all-visible. It checks that the
restricted scan visits only blocks 0 and 2, and emits the same three
TIDs as a regular visibility check.

| Workload | Clients | Parent CPU µs | CPU µs | CPU / C | TPS | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| delete | 1 | 1116.0 | 656.3 | 4.57× | 200 | 1082 | 4.91/5.90/5.90 | 39.5 | 10.7 |
| delete | 2 | 1265.1 | 756.3 | 4.12× | 220 | 1413 | 9.00/10.24/10.25 | 38.6 | 11.0 |
| delete | 4 | 1503.3 | 843.3 | 4.91× | 218 | 2645 | 17.72/23.17/30.61 | 33.7 | 11.0 |
| delete | 8 | 1989.1 | 991.9 | 5.31× | 215 | 3101 | 34.59/53.62/63.20 | 30.5 | 11.0 |
| neighbors | 1 | 1414.2 | 624.9 | 4.23× | 208 | 1015 | 4.75/5.26/5.26 | 49.2 | 17.8 |
| neighbors | 2 | 1342.0 | 729.1 | 4.27× | 218 | 1388 | 9.12/11.05/11.20 | 42.9 | 14.2 |
| neighbors | 4 | 1584.9 | 903.0 | 4.71× | 217 | 2636 | 17.98/23.38/26.37 | 36.5 | 10.9 |
| neighbors | 8 | 2117.9 | 964.5 | 5.33× | 219 | 3086 | 34.30/54.53/61.11 | 34.5 | 10.3 |
| int8 delete | 8 | 2176.1 | 980.9 | 5.20× | 216 | 2926 | 35.55/52.14/58.10 | 31.1 | 11.1 |
| int8 neighbors | 8 | 2182.7 | 1012.6 | 5.69× | 215 | 3071 | 33.31/56.97/63.74 | 33.6 | 10.1 |
| ascii127 delete | 8 | 4213.3 | 977.1 | 5.10× | 214 | 3180 | 35.50/54.68/62.12 | 39.7 | 18.2 |
| ascii127 neighbors | 8 | 4051.4 | 1029.3 | 4.13× | 214 | 2553 | 33.46/58.62/64.75 | 37.9 | 17.0 |
| uuid delete | 8 | 2276.7 | 976.1 | 5.10× | 220 | 2925 | 33.81/55.68/69.53 | 31.3 | 11.5 |
| uuid neighbors | 8 | 2065.9 | 1067.3 | 5.56× | 210 | 3123 | 33.56/59.96/70.20 | 33.0 | 10.8 |

At eight clients the disjoint ranges used 50%, 45%, 23% and 43% of
the parent's CPU for int4, int8, ASCII and UUID. Reusing the session
leaf buffer cut the int4 allocation from the first indexed version's
38.7 KiB to 30.5 KiB per transaction. The other three fell from
39.0/47.2/39.8 KiB to 31.1/39.7/31.3 KiB. Neighboring ranges can
still take more space than the parent, up to 11% in the int4 run.
Eight-client Lisp ready/peak/growth for the disjoint int4 case was
153.47/154.98/1.52 MiB against 108.34/140.12/32.09 MiB on C. For
ASCII it was 153.41/155.60/2.19 MiB against 107.84/145.46/37.90 MiB.
Median GC time was zero. All these DELETE medians meet the RSS growth
goal. CPU still exceeds 3× C, and throughput stays near 215 TPS even
as more clients join.

### Mixed writes and contention

| Workload | Clients | Parent CPU µs | CPU µs | CPU / C | TPS | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| separate | 8 | 2031.0 | 1896.8 | 6.66× | 195 | 881 | 40.15/59.05/68.10 | 101.9 | 80.5 |
| shared | 8 | 2981.7 | 2346.9 | 7.11× | 179 | 839 | 43.43/65.71/78.24 | 114.7 | 56.2 |
| heap | 8 | 6090.9 | 6039.6 | 6.49× | 175 | 963 | 44.48/55.09/64.66 | 877.2 | 34.4 |
| read | 8 | 90.1 | 101.8 | 0.93× | 1791 | 1772 | 4.35/5.71/6.10 | 3.8 | 0.0 |
| maintenance | 8 | 3327.7 | 1981.3 | 7.01× | 195 | 854 | 39.59/59.66/75.72 | 116.8 | 57.8 |

At eight clients the shared case used 21% less CPU and completed
3% fewer transactions per second than the parent. Under maintenance
CPU fell by 40% and throughput rose by 11%. All 12 paired maintenance
runs per revision overlapped both VACUUM and CHECKPOINT. With
maintenance the Lisp ready/peak/growth in MiB was 153.54/158.16/4.63,
against 121.19/162.32/41.13 on C. Median Lisp GC time was 3.13 ms.
The unindexed heap still allocated 877 KiB per transaction and spent
26.46 ms on GC across the run. The separate four-client holdouts
across six other types used 94–103% of the parent's CPU and 6.74–8.46× C.

A separate eight-client trace of the disjoint int4 ranges reduced
registered borrows from 11,668 to 704 and WAL page acquisitions from
6,312 to 987. Their total wait fell from 4,058 to 1,813 ms while the
writer wait rose from 150 to 991 ms. There were 148 page content
acquisitions, no retries and only 0.012 ms waiting for page content.
All four disjoint payloads had zero retries. With neighboring ranges
there were 59 retries on int4, 76 on int8, 24 on UUID and 18 on ASCII.
The int4 page content mutex accumulated 151 ms of waiting. It can
remain held while the global writer waits behind WAL.

In the original mixed workload at eight clients, independent writers
still waited 7,607 ms for the writer lock and 1,844 ms for WAL page
state. WAL publication held the lock for 1,286 ms. Those waits sum
across sessions. Nested hold times overlap.

### Why a writer retried

A separate diagnostic copied the source before the private edit.
After a rejected installation it read the latest page and compared all
bytes except the leading LSN and checksum. Across 768 transactions on
independent tables it saw 182 retries. Each followed a single home
write and the remaining bytes matched in every case. A different
backend can flush a shared WAL batch with the writer's earlier edits.
The version check deliberately rejects that change too.

On neighboring eight-row ranges, 161 of 226 retries saw different
bytes. In 119 of these cases the last version change was a home write.
Skipping the check whenever the latest change came from storage could
lose a real update. Disjoint eight-row ranges had no retries across
512 transactions. These diagnostics add their own copies and timing
effects. They ran separately from the reported pairs.

### Read and scan holdouts

The short read-only samples at eight clients cost 13% more CPU
than the parent. With 512 lookups per client, the same workload
took 84.5 µs per request against 84.6 µs on the parent and cost
0.95× C CPU. One and two clients cost 1.28× and 1.15× C. The short
single- and two-client heap workloads also showed 7–8% more CPU.
At 128 transactions per client both were within 1% of the parent
and still cost 4.90× and 5.24× C.

Six large scans per client showed a 15% CPU increase on int4, 6%
on int8 and a 4% drop on ASCII. Repeating each three-pair comparison
with 60 scans per client narrowed the changes to +5%, −4% and +3%.
The int4 throughput median remained 4% lower. All three longer runs
at eight clients met the RSS and CPU targets. Their median GC times
were 3.19, 3.16 and 1.76 ms respectively.

| Workload | Clients | Parent CPU µs | CPU µs | CPU / C | TPS | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| ascii127 scan | 8 | 2702.3 | 2776.3 | 2.32× | 2150 | 2313 | 3.38/5.73/7.15 | 86.0 | 0.0 |
| int4 scan | 8 | 5459.0 | 5710.6 | 1.91× | 1233 | 2198 | 6.06/8.04/12.26 | 86.0 | 0.0 |
| int8 scan | 8 | 5845.1 | 5610.3 | 1.79× | 1248 | 2069 | 5.90/8.83/10.50 | 86.0 | 0.0 |

All 18 final batches passed. The strict unit suite ran 2,717 heads
and 61,302 checks. Eight physical lifecycle heads ran 394 checks.
The three lanes took 231.096 s together against 652.967 s summed,
with six SBCL processes at the sampled peak. The longest single load
was the physical test system at 49.630 s. Late recovery cleanup took
20.044 s. The final restart and fail-stop suites included 23 pending
page cases and eight transaction-status cases.

The full comparisons, lock histories, failed probes, server logs
and verification timings are in
`../pg-ha-artifacts/pg-lisp-p16-pages.kPjyuEc8/`.

## 4. Ordinary heap writes by page

[Current order and handoffs](LOCKING.md#ordinary-heap-writers-after-stage-4)
cover ordinary INSERT, UPDATE, DELETE and savepoint undo. Catalog
publication, private rewrites, historic logical selection and terminal
WAL publication retain their existing serialization. An append reserves
logical EOF. A new index becoming ready between capture and admission
forces another unique check using the complete set of arbiters.

The [ownership comparison](t/concurrency-ownership.py) has 34 cases.
Lisp barriers stop a private editor or an actual mutex owner. Separate
indexed and TOAST writers can finish while the owner is paused. Two
deletes on different blocks of one unindexed table do the same.
A contender on the same empty heap waits for extension. Vacuum blocks
a same-page writer while an independent delete clears a different
visibility bit. Commit and rollback exercise the transition from
waiting on a page to waiting on an XID. A cancelled edit followed by
a committed UPDATE and rollback to savepoint detects a stale undo
entry. These checks compare SQL outcomes with C. They do not require
C to use the same internal locks.

The [crash cases](t/pending-pages.py) mix committed and unfinished changes,
a rolled-back subtransaction and out-of-line data. Stop before terminal
append, after WAL flush or during home application. Check the heap,
primary index, TOAST, visibility, checksums and transaction status after
restart. The queued images still describe every contributor.

### Paired results

The parent is `31599753ac3`. Both versions use identical scripts and
a pinned runtime. The measured candidate precedes a one-line docstring
and a test-only fix. Each row gives medians of three fresh pairs. The report
includes each sample and both versions. All 12 maintenance pairs per
version overlapped both vacuum and checkpoint on both engines.

| Workload | Clients | Parent CPU µs | CPU µs | CPU / C | TPS | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| separate | 8 | 2223.6 | 2352.2 | 7.89× | 184 | 847 | 42.34/58.80/65.76 | 102.8 | 82.4 |
| shared | 8 | 2084.3 | 2189.3 | 8.09× | 195 | 872 | 39.99/56.28/64.10 | 116.2 | 53.0 |
| heap | 8 | 5849.1 | 4345.8 | 4.89× | 181 | 954 | 43.89/54.51/62.27 | 125.4 | 40.7 |
| read | 8 | 94.4 | 91.9 | 0.92× | 1878 | 1895 | 4.22/5.55/5.99 | 3.8 | 0.0 |
| maintenance | 8 | 1980.4 | 2094.3 | 7.59× | 192 | 899 | 39.49/63.06/77.58 | 116.0 | 53.1 |
| delete | 8 | 900.2 | 852.2 | 4.61× | 227 | 3145 | 31.55/51.18/65.44 | 31.4 | 11.1 |
| neighbors | 8 | 962.3 | 875.1 | 4.75× | 224 | 3002 | 32.86/55.71/67.97 | 32.5 | 10.4 |

| Case | Clients | Lisp ready/peak/growth MiB | C ready/peak/growth MiB | Growth / C | GC ms |
|---|---:|---:|---:|---:|---:|
| int4 separate | 8 | 153.07/154.70/1.57 | 108.34/145.79/38.03 | 0.04× | 2.13 |
| int4 shared | 8 | 153.01/157.30/4.29 | 108.24/144.41/37.29 | 0.12× | 3.16 |
| int4 heap | 8 | 153.18/154.65/1.47 | 107.89/141.04/33.21 | 0.04× | 7.86 |
| int4 read | 8 | 153.19/154.68/1.48 | 107.59/129.01/21.87 | 0.07× | 0.00 |
| int4 maintenance | 8 | 153.21/157.66/4.41 | 120.91/162.52/41.61 | 0.11× | 3.12 |
| int4 delete | 8 | 153.21/154.41/1.14 | 108.12/139.77/32.19 | 0.04× | 0.00 |
| int4 neighbors | 8 | 153.15/154.31/1.12 | 108.18/142.38/34.25 | 0.03× | 0.00 |

The unindexed integer predicate now uses the checked prefix filter
on scalar UPDATE and DELETE. Nonmatching rows avoid full deformation
while candidate rows still receive the complete SQL test. Across one
to eight clients, this mixed workload used 54–74% of the parent's
CPU and 13–14% of its allocation. It met the CPU goal at one and
two clients. At eight clients the two indexed mixes each gained 6%
in throughput while using 5–6% more CPU. Disjoint and neighboring
DELETEs used 5% and 9% less CPU respectively. All eight-client write
mixes missed the CPU goal. All the above RSS deltas met it.

### Holdouts

A second run with 128 transactions per client confirmed the single-
and two-client heap improvement at 2.57× and 2.94× C CPU. At four
or eight clients every tested payload used less CPU (62–76% of
the parent) and allocated less (3–14%). For ASCII the median fell
from 3,923 to 130 KiB per transaction. All seven still missed the
CPU goal. These scans filter an integer column independently of
the payload's representation.

| Workload | Clients | Parent CPU µs | CPU µs | CPU / C | TPS | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| heap | 8 | 5870.9 | 4209.2 | 4.74× | 187 | 989 | 41.84/53.70/58.42 | 125.9 | 38.9 |
| int8 heap | 8 | 5814.7 | 4413.0 | 4.91× | 183 | 929 | 43.61/54.11/62.71 | 126.4 | 40.0 |
| uuid heap | 8 | 6400.1 | 4362.6 | 4.74× | 189 | 995 | 42.03/53.02/60.72 | 128.9 | 38.6 |
| ascii127 heap | 8 | 10643.2 | 6894.5 | 6.52× | 170 | 987 | 46.58/57.42/66.05 | 130.4 | 38.5 |
| int2 heap | 4 | 4930.7 | 3560.7 | 4.13× | 188 | 1474 | 20.84/24.89/31.47 | 119.8 | 32.3 |
| date heap | 4 | 4591.5 | 2926.5 | 3.45× | 190 | 1676 | 20.54/25.84/28.99 | 117.3 | 31.8 |
| float8 heap | 4 | 4689.6 | 2929.5 | 3.35× | 190 | 1754 | 20.48/26.55/29.71 | 120.5 | 33.5 |

With 512 reads per client the one-client point lookup cost 59.4 µs
of CPU against 54.9 µs in the parent and throughput fell 12%. The
two- and eight-client cases stayed within 2% of the parent on CPU
and throughput. All three used at most 1.34× C CPU.

A larger one-client control used 4,096 lookups on 65,536 rows to
fit the driver's disjoint slots. Int4 still used 6% more CPU with
3% lower throughput. ASCII used 7% more CPU with 2% more throughput.
Int8 was within 1% on both. All three passed both targets with no
measured GC. The largest growth ratio was 1.04× C for ASCII, with
152.27/176.95/24.82 MiB on Lisp and 15.07/39.01/23.93 MiB on C.

With 60 full scans per client at eight clients the CPU ratios were
1.86× C for int4, 1.90× for int8 and 2.15× for ASCII. Median ready,
peak and growth RSS values for those runs follow. All three allocated
about 86 KiB per scan.

| Case | Clients | Lisp ready/peak/growth MiB | C ready/peak/growth MiB | Growth / C | GC ms |
|---|---:|---:|---:|---:|---:|
| ascii127 scan | 8 | 153.18/203.71/50.53 | 108.34/217.43/109.29 | 0.46× | 3.17 |
| int4 scan | 8 | 153.13/221.07/68.01 | 107.99/214.00/106.19 | 0.64× | 1.66 |
| int8 scan | 8 | 153.19/220.69/67.50 | 107.40/214.73/107.11 | 0.63× | 1.86 |

### Longer write comparisons

At four clients with 128 transactions each, date CPU moved from
a 19% increase in the short run to a 4% increase. The int4 and
float8 cells were within 2% of the parent. At two clients with
96 transactions each, the maintenance mix moved from 17% higher
CPU to 9% lower. All six longer maintenance pairs per revision
overlapped both competing operations on both engines.

Eight clients doing 96 transactions each confirmed a CPU cost to
narrower locking. Separate indexed writers took 12% more CPU,
shared writers 9% more and shared writers with maintenance 5% more.
Throughput improved by 4%, 1% and 2% respectively. The CPU gap with
C remains substantial. Allocation changed by at most 3%. The 3×
RSS growth goal held, with a maximum median of 0.21× C.

| Workload | Clients | Parent CPU µs | CPU µs | CPU / C | TPS | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| maintenance | 8 | 1953.0 | 2049.8 | 8.05× | 202 | 881 | 38.64/56.40/68.13 | 114.0 | 57.6 |
| shared | 8 | 1958.9 | 2128.7 | 8.71× | 199 | 891 | 39.19/56.99/67.51 | 113.7 | 56.7 |
| separate | 8 | 1827.9 | 2045.7 | 8.44× | 204 | 884 | 38.88/53.47/61.14 | 103.4 | 83.5 |

### Where the writers waited

These are separate instrumented runs. Times sum across threads and can
overlap. The percentile columns are inclusive histogram bucket ceilings.

With eight independent indexed writers, summed write mutex waits fell
from 6,571.83 to 57.18 ms. Waits for the WAL mutex from page operations
rose from 1,651.03 to 5,780.57 ms. Snapshot waits rose from 312.30
to 975.18 ms. Synchronous publication held WAL for 1,126.84 ms in
the parent and 1,132.51 ms in the candidate. A page or index owner
can now spend much of its hold waiting for WAL. The separate table
case had 0.20 ms of page wait and 0.06 ms of extension wait.
Independent page ownership permits overlap but cannot make durable
commits independent of the WAL stream.

| Class | Acquisitions | Wait ms | Hold ms | Wait µs p50/95/99 | Hold µs p50/95/99 |
|---|---:|---:|---:|---:|---:|
| write | 9988 | 57.18 | 28.93 | 0/63/127 | 1/31/31 |
| smgr | 47781 | 9.00 | 21.69 | 0/1/1 | 0/3/3 |
| wal-page | 10942 | 5780.57 | 69.63 | 1/8191/16383 | 7/31/31 |
| wal-publish | 262 | 277.25 | 1132.51 | 0/8191/16383 | 8191/8191/8191 |
| wal-snapshot | 1536 | 975.18 | 4.58 | 1/8191/16383 | 3/7/31 |
| btree-write | 1024 | 0.37 | 3901.50 | 0/1/1 | 4095/16383/32767 |
| smgr-io | 8272 | 0.68 | 33.02 | 0/1/1 | 3/15/31 |
| page-content | 2083 | 0.20 | 2335.09 | 0/1/1 | 63/8191/16383 |
| heap-extension | 512 | 0.06 | 983.04 | 0/1/1 | 255/16383/16383 |

With an index in common the bottleneck moved to the tree. Eight
writers spent 4,373.71 ms waiting for index write leases, up from
1,128.49 ms. With vacuum and checkpoint that wait was 4,284.11 ms.
Without indexes, WAL page waits reached 7,731.69 ms. The longest
holds include time blocked on a later lock. They cannot be added
to obtain wall time.

All four disjoint DELETE payloads had zero retries at eight clients.
Page waits for int4 took 0.04 ms on disjoint ranges and 46.96 ms
on neighboring ranges. The neighboring cases retried 42 times for
int4, 53 for int8, 43 for UUID and 17 for ASCII. The same content
guard still serializes the final check and installation.

### Final checks

The strict suite exposed a test that opened an outer WAL batch
before entering a page edit. Both production callers already acquire
the page first. The rollback test now follows that order and checks
both staged values before discarding them. The initial failed run
took 113.314 s. The corrected full unit run passed 2,725 heads and
61,399 checks, including all 18 in that test. Loading production and
unit tests took 32.618 and 42.529 s. Execution took 30.184 s.

Eight lifecycle heads passed 394 checks. Their longest setup was the
48.781 s test-system load. Late streaming cleanup took 19.807 s.
The 23 pending-page cases, eight transaction-status failures, physical
replay, logical spill and logical replication with C in both directions
passed. The 34 concurrency cases agreed with C after excluding timings.

All 25 acceptance commands passed. The first schedule and the
corrected lane overlapped by 47.775 s. Elapsed time including
correction was 479.373 s. Successful commands totaled 807.354 s
and sampled concurrency peaked at 6 SBCL processes.
The full comparisons, lock histories, failed runs, recovery logs
and verification timings are in
`../pg-ha-artifacts/pg-lisp-p16-dml.6zcvrmic/`.

## 5. B-tree readers and writers

The [traversal contract](BTREE-RANGE.md) restricts lease replacement to
a single ordered integer range in a simple wire SELECT at an admitted
MVCC snapshot. A strict boundary between distinct full keys lets the
reader give back its credit while it drains a clipped private leaf. On
demand it gets a fresh lease, honors queued writers and resumes at the
first untouched key. Equality, ambiguous boundaries, extended Execute
and ineligible plans retain their existing leases.

### Pausing an admitted reader

These are medians from three fresh servers per revision and pause.
Run the same [probe](t/btree-range-memory.py) on stage 4 with
`--expect-coarse-range`. The table has 50,000 rows. The query takes
10,000 rows in descending order from a half-table interval. The
writer inserts a key outside the interval on the same table. The first
pause is before the first index pull, with a rollback after the timed
statement. The second follows delivery of candidate 16 and uses
autocommit. The sequential control pauses on the first heap page.

| Pause | Access | Credits before → after | B-tree wait ms before → after | Statement ms before → after |
|---|---|---:|---:|---:|
| Initial | Sequential | 0 → 0 | 0 → 0 | 0.89 → 0.96 |
| Initial | Equality | 1 → 1 | 27.84 → 27.61 | 29.02 → 28.71 |
| Initial | Bounded | 1 → 1 | 23.69 → 22.14 | 24.88 → 24.03 |
| Mid-scan | Sequential | 0 → 0 | 0 → 0 | 5.71 → 5.49 |
| Mid-scan | Equality | 1 → 1 | 28.19 → 28.11 | 34.52 → 34.41 |
| Mid-scan | Bounded | 1 → 0 | 23.721 → 0.002 | 29.53 → 5.87 |

Check the waiting writer's `LWLock / BtreeRelation` event before
releasing a blocking gate. The measured wait includes coordination
with the test driver. At the second pause all three bounded writers
committed while the reader was stopped. The same three writers on
the parent waited. The resumed readers returned the exact old rows.

### Million-row P03 workload

Run [range-reference.py](t/range-reference.py) on one CPU. Each of
three fresh pairs per revision covers five selectivities, three LIMITs
and three paths. The selected index is forced in the paired diagnostic.
A separate run checks natural plans, candidates, heap work and actual
wire pulls. C uses a backward index-only scan on the wide interval.
Lisp still checks heap visibility.

| Access | Stage 4 CPU / C | Stage 5 CPU / C | Stage 5 RSS growth / C | Stage 5 CPU ≤2× | Stage 5 CPU and growth ≤3× |
|---|---:|---:|---:|---:|---:|
| Sequential | 1.46× | 1.49× | 0.45× | 42/45 | 45/45 |
| Equality | 1.52× | 1.59× | 1.11× | 45/45 | 45/45 |
| Bounded | 1.66× | 1.61× | 1.08× | 43/45 | 45/45 |

Ratios are medians across the 15 per-phase medians. All 135 growth
samples were below 2× C. The largest individual CPU and growth ratios
were 2.36× and 1.22×. Across the 15 bounded phases the median CPU change
against the parent was +5%. The wide half-table interval with LIMIT
10,000 took 1.81 → 1.92 ms CPU against 1.06 ms C and 32.31 → 31.89 ms
elapsed against 30.83 ms C. Allocation was 106,032 → 138,032 bytes
with zero median GC CPU. The ready / maximum peak / median growth
readings in MiB were 152.06 / 269.76 / 94.98 on stage 4,
152.06 / 247.65 / 88.45 on stage 5 and 15.01 / 98.07 / 82.81 on
the paired C backend. The maximum peak need not be from the median run.

Both revisions returned and examined 31,650 bounded candidates across
the 15 cases. The new reader delivered 31,527 without a credit and
validated 123 clean refills. The wide case used 89 heap pages, 9,962
credit-free deliveries and 38 refills. Its natural plan used the
ordered index. Sequential and forced equality paths touched 4,425
pages and examined 1,000,000 and 500,000 rows respectively.

An initial version always descended from the root, spending 13% more
CPU at the median than its parent. Sampling implicated scan frames
and child lists. In the warmed 50,000-row descending query, checking
the existing clean token reduced CPU from about 2.24 to 1.99 ms and
allocation from about 49 to 29 KiB per query. Interleaving the two
versions in one server also reduced clean CPU on all seven typed
probes, by 2–8%. Dirty transactions always used the original descent.
Their CPU changes ranged from −9% to +4%. The wide paired results above
include startup of the iterator and the cost of the new ownership checks.

### Mixed load

The range client reads 8,192 payloads in descending key order four
times. Each additional client runs 32 transactions of two UPDATEs to
the scanned half and two INSERTs above it. The updated version column
is outside the projection. Every snapshot must return the heap oracle's
ordered values. Compare the final keys, versions and payloads against C.
Time through the last wire reply and check each role separately.
A writer reply during a reader request can occur while the driver is
decoding rows. The stopped reader above supplies the ownership evidence.

Use `--case range --rows 16384 --transactions 32 --batch 2` and the
types and client counts below. The integer cases use that type for
both key and payload. The remaining cases vary the payload on int4
keys. These are medians across three fresh pairs per revision. Latency
columns give p50/p95/p99. The last two reader percentiles are the
maximum of just four requests in each run.

| Key / payload | Clients | Parent reader ms | Reader ms | C reader ms | Parent writer ms | Writer ms | C writer ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| int4 | 1 | 26.8/27.6/27.6 | 26.9/27.5/27.5 | 26.6/27.2/27.2 | – | – | – |
| int4 | 2 | 30.1/32.3/32.3 | 31.6/33.6/33.6 | 26.9/37.2/37.2 | 5.0/7.3/7.6 | 5.1/8.2/10.6 | 1.2/1.7/2.6 |
| int4 | 4 | 36.3/47.7/47.7 | 48.6/58.1/58.1 | 26.4/71.9/71.9 | 13.5/18.2/23.7 | 13.9/18.2/22.9 | 2.0/3.7/6.5 |
| int4 | 8 | 27.0/1056.2/1056.2 | 27.3/1110.1/1110.1 | 26.5/264.2/264.2 | 30.0/54.2/76.5 | 29.9/57.8/64.0 | 7.5/9.3/10.1 |
| int8 | 1 | 26.9/27.6/27.6 | 26.9/27.5/27.5 | 27.0/27.2/27.2 | – | – | – |
| int8 | 2 | 30.5/32.6/32.6 | 31.8/31.9/31.9 | 27.0/35.7/35.7 | 5.1/6.9/8.9 | 5.1/7.5/8.6 | 1.2/2.1/4.9 |
| int8 | 4 | 34.1/39.6/39.6 | 43.3/66.0/66.0 | 26.9/69.9/69.9 | 13.8/19.5/29.3 | 13.8/19.3/25.7 | 1.9/3.5/6.6 |
| int8 | 8 | 27.1/1044.8/1044.8 | 26.6/1085.2/1085.2 | 26.6/263.1/263.1 | 31.1/55.3/66.2 | 31.1/56.1/66.3 | 7.5/9.3/10.5 |
| int4 / uuid | 1 | 26.7/27.3/27.3 | 26.6/27.5/27.5 | 27.1/27.8/27.8 | – | – | – |
| int4 / uuid | 8 | 28.0/1057.3/1057.3 | 27.1/1070.8/1070.8 | 27.1/263.8/263.8 | 31.3/54.4/68.2 | 29.8/55.4/70.5 | 7.6/9.4/11.3 |
| int4 / ascii127 | 1 | 27.6/34.3/34.3 | 28.1/35.7/35.7 | 27.2/28.3/28.3 | – | – | – |
| int4 / ascii127 | 8 | 28.9/1034.6/1034.6 | 28.1/1062.6/1062.6 | 27.7/263.8/263.8 | 30.8/55.6/69.1 | 30.3/55.0/66.2 | 7.4/10.0/13.1 |
| int2 | 4 | 31.3/35.4/35.4 | 39.6/47.8/47.8 | 27.1/70.4/70.4 | 14.0/18.7/24.7 | 13.5/17.9/25.4 | 1.9/3.3/5.0 |
| int4 / date | 4 | 30.6/40.5/40.5 | 42.1/59.4/59.4 | 27.0/74.1/74.1 | 14.4/22.5/24.3 | 13.4/22.3/28.8 | 2.0/3.5/4.7 |
| int4 / float8 | 4 | 35.5/40.7/40.7 | 41.5/54.0/54.0 | 27.1/73.1/73.1 | 14.0/19.1/22.4 | 13.6/19.4/21.7 | 2.0/3.8/6.0 |

CPU, allocation, WAL and throughput below count the same mixed set
of requests. An individual request can be a whole scan or a writer
transaction. The combined percentiles at eight clients can hide a
long reader stall.

| Workload | Clients | Parent CPU µs | CPU µs | CPU / C | TPS | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| int4 range | 1 | 1506.3 | 1508.0 | 1.54× | 37 | 37 | 26.88/27.50/27.50 | 48.0 | 0.0 |
| int4 range | 2 | 857.0 | 903.5 | 3.14× | 202 | 292 | 5.13/32.36/33.56 | 39.8 | 29.2 |
| int4 range | 4 | 1073.6 | 1133.7 | 4.68× | 220 | 660 | 13.94/22.29/54.58 | 40.5 | 41.4 |
| int4 range | 8 | 1578.4 | 1596.4 | 5.99× | 191 | 663 | 29.43/58.26/65.11 | 49.4 | 43.3 |
| int8 range | 1 | 1630.4 | 1601.6 | 1.47× | 37 | 37 | 26.87/27.55/27.55 | 48.1 | 0.0 |
| int8 range | 2 | 904.9 | 929.0 | 3.05× | 207 | 287 | 5.20/31.83/31.95 | 47.2 | 29.2 |
| int8 range | 4 | 1140.1 | 1174.3 | 4.61× | 215 | 658 | 13.87/24.68/54.80 | 49.1 | 41.1 |
| int8 range | 8 | 1614.5 | 1616.6 | 6.23× | 196 | 663 | 30.64/56.86/69.74 | 62.4 | 44.8 |

| Case | Clients | Lisp ready/peak/growth MiB | C ready/peak/growth MiB | Growth / C | GC ms |
|---|---:|---:|---:|---:|---:|
| int4 range | 1 | 152.46/152.91/0.45 | 15.14/23.97/8.81 | 0.05× | 0.00 |
| int4 range | 8 | 153.15/154.96/1.89 | 107.71/147.92/40.21 | 0.05× | 2.10 |
| int8 range | 1 | 152.21/152.68/0.49 | 15.18/24.51/9.38 | 0.05× | 0.00 |
| int8 range | 8 | 153.09/154.54/1.53 | 107.80/149.54/41.20 | 0.04× | 0.00 |
| uuid range | 1 | 152.30/152.74/0.41 | 15.08/24.57/9.49 | 0.04× | 0.00 |
| uuid range | 8 | 153.09/154.68/1.61 | 107.99/151.00/43.46 | 0.04× | 0.00 |
| ascii127 range | 1 | 152.27/153.86/1.57 | 15.04/30.31/15.24 | 0.10× | 0.00 |
| ascii127 range | 8 | 153.21/156.27/3.11 | 108.02/159.35/51.70 | 0.06× | 0.00 |

### Repeated writer queues

Cutting on every eligible leaf raised the median four-client reader
maximum from 49 to 251 ms on int4 and from 41 to 168 ms on int8 in
the first comparison. One traced int4 read spent 235 ms in 21
refills. No individual refill took more than 33 ms. The same effect
appeared with int2, date and float8.

After a refill actually waits, keep the next 15 new candidate leaf
frames under the fresh lease. The sixteenth can release it again.
In single-run trials with four clients and seven payloads, the reader
maximum ranged from 109 to 207 ms with a four-frame interval, 60 to
105 ms with eight and 50 to 90 ms with sixteen. The table above uses
the last policy. At four clients the remaining reader cost against the
fresh int4 and int8 controls was 10 and 26 ms at the maximum. Writer
p99 fell by 0.8 and 3.6 ms. These short runs establish the size of the
regression and its reduction. They give little precision on small
differences in writer latency.

Each of four traced int4 reads at four clients blocked on two refills.
The longest request still took 130 ms, including one 70 ms wait.
The four int8 reads blocked on three refills each. At eight clients
one wait spanned practically the whole writer burst. The revised int4
reader waited 1,056 ms in one refill, with 1,027 ms total writer
ownership and 959 ms of summed WAL page waits over the run. A separate
trace on the coarse parent had a 1,002 ms initial wait. Moving writers
to another table removed the reader's tree wait. The revised reader's
maximum over four reads was then 37 ms at eight clients. Reacquisition
still honors the writer queue. A writer can wait for WAL publication
while holding the tree.

### Longer runs

The same data and SQL with `--transactions 256` for one client gives
32 reads. With four and eight clients use `--transactions 96` for
12 reads and 96 transactions per writer.

| Key / payload | Clients | Parent reader ms | Reader ms | C reader ms | Parent writer ms | Writer ms | C writer ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| int4 | 4 | 35.3/63.6/63.6 | 56.5/87.5/87.5 | 27.0/91.3/91.3 | 14.0/17.7/21.8 | 13.8/18.3/22.9 | 2.0/3.5/4.2 |
| int4 | 8 | 27.2/3197.7/3197.7 | 27.1/3219.8/3219.8 | 26.8/739.8/739.8 | 31.2/57.0/71.7 | 31.9/59.1/72.0 | 7.5/9.2/10.7 |
| int8 | 4 | 33.3/46.7/46.7 | 48.5/65.5/65.5 | 27.2/80.5/80.5 | 14.2/18.2/23.2 | 14.0/18.6/21.7 | 1.9/3.4/6.9 |
| int8 | 8 | 27.2/3185.9/3185.9 | 26.9/3261.6/3261.6 | 26.9/737.6/737.6 | 32.4/56.2/68.7 | 31.8/56.2/69.9 | 7.5/9.1/10.4 |

Independent readers meet the CPU and RSS growth goals with int4,
int8, UUID and 127-byte ASCII. The integer cases allocate 20.9 and
24.0 KiB per read, up from 14.9 and 16.0 KiB. Each cut owns a full key
and every refill requires a new token. UUID and ASCII already allocate
about 1.6 and 1.2 MiB per read. Their extra 7 KiB per read is under
1%. At four and eight clients, allocation per mixed request is within
2% of stage 4. The extra queueing is visible in the reader percentiles.
At eight clients the slowest read in a run can follow the writer
burst for over three seconds on either revision. CPU with writers
still exceeds 3× C, including these isolated comparisons.

| Workload | Clients | Parent CPU µs | CPU µs | CPU / C | TPS | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| int4 range | 1 | 1651.3 | 1550.8 | 1.54× | 36 | 37 | 27.12/32.64/33.12 | 20.9 | 0.0 |
| int8 range | 1 | 1574.1 | 1640.9 | 1.43× | 35 | 36 | 27.45/35.42/35.64 | 24.0 | 0.0 |
| uuid range | 1 | 2556.9 | 2660.7 | 2.16× | 36 | 36 | 26.90/35.51/36.13 | 1684.3 | 0.0 |
| ascii127 range | 1 | 2686.5 | 2789.2 | 2.20× | 35 | 36 | 27.25/35.99/36.05 | 1211.7 | 0.0 |
| int4 range | 4 | 1090.4 | 1155.2 | 5.05× | 220 | 635 | 13.84/21.14/62.23 | 45.0 | 43.4 |
| int4 range | 8 | 1619.4 | 1639.0 | 6.82× | 193 | 655 | 31.80/59.11/74.36 | 51.6 | 47.2 |
| int8 range | 4 | 1126.4 | 1152.1 | 4.86× | 218 | 644 | 14.02/21.22/52.86 | 48.1 | 44.4 |
| int8 range | 8 | 1691.5 | 1639.4 | 6.57× | 191 | 655 | 31.71/56.23/72.81 | 55.1 | 48.5 |

| Case | Clients | Lisp ready/peak/growth MiB | C ready/peak/growth MiB | Growth / C | GC ms |
|---|---:|---:|---:|---:|---:|
| int4 range | 1 | 151.93/152.44/0.52 | 15.09/23.88/8.79 | 0.06× | 0.00 |
| int8 range | 1 | 151.89/152.57/0.61 | 15.13/24.52/9.38 | 0.07× | 0.00 |
| uuid range | 1 | 151.95/153.29/1.34 | 15.14/24.54/9.40 | 0.14× | 3.22 |
| ascii127 range | 1 | 152.00/156.53/4.54 | 15.08/30.10/15.10 | 0.30× | 4.03 |
| int4 range | 8 | 152.85/161.76/8.91 | 108.80/156.33/48.32 | 0.18× | 7.76 |
| int8 range | 8 | 152.89/162.63/9.74 | 107.99/156.78/48.81 | 0.20× | 5.82 |

### Other controls

The standard 26 comparisons ran three times per revision. All 12
maintenance runs on each engine overlapped both VACUUM and CHECKPOINT.
At eight clients CPU per request changed by less than 4% from stage 4.
Unindexed heap mutation remains below 3× C with one or two clients.
At four clients the six additional disjoint writer payloads used
6.83–7.46× C CPU. All writer groups at eight clients still miss the
CPU goal. Median RSS growth stayed at or below 0.13× C across this set.

| Workload | Clients | Parent CPU µs | CPU µs | CPU / C | TPS | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| separate | 8 | 2028.5 | 2036.7 | 7.89× | 201 | 909 | 39.41/52.97/59.65 | 102.0 | 82.0 |
| shared | 8 | 2056.4 | 2073.9 | 7.56× | 204 | 877 | 38.38/56.16/63.95 | 116.7 | 52.0 |
| heap | 8 | 3984.9 | 4124.5 | 4.67× | 192 | 910 | 40.33/51.68/59.62 | 125.6 | 39.4 |
| read | 8 | 90.5 | 93.6 | 0.93× | 1873 | 1896 | 4.22/5.60/6.25 | 3.8 | 0.0 |
| maintenance | 8 | 2022.6 | 2065.8 | 7.43× | 198 | 868 | 39.11/59.45/71.17 | 114.0 | 52.3 |

| Case | Clients | Lisp ready/peak/growth MiB | C ready/peak/growth MiB | Growth / C | GC ms |
|---|---:|---:|---:|---:|---:|
| int4 separate | 8 | 152.85/154.71/1.82 | 107.37/146.12/38.75 | 0.05× | 2.05 |
| int4 shared | 8 | 152.89/157.31/4.45 | 107.87/145.10/37.25 | 0.12× | 3.23 |
| int4 heap | 8 | 152.83/154.61/1.82 | 108.05/141.57/33.63 | 0.05× | 7.77 |
| int4 read | 8 | 152.86/154.58/1.72 | 108.37/129.95/21.59 | 0.08× | 0.00 |
| int4 maintenance | 8 | 153.02/157.37/4.37 | 121.16/162.01/40.84 | 0.11× | 3.35 |

One observed pass per revision used separate servers. These are totals
across callers in ms, with counts for cache hits and private page
copies. The arrows go from stage 4 to stage 5. The tree columns cover
writers. The reader condition waits above were traced separately.

| Case | Clients | B-tree writer wait ms | Tree held ms | WAL page wait ms | WAL publish held ms | Write wait ms | Clean hits | Page copies |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| int4 separate | 8 | 0.4 → 0.4 | 3912.4 → 4034.6 | 5627.8 → 5627.6 | 1093.2 → 1130.1 | 62.8 → 58.5 | 7355 → 7466 | 349 → 332 |
| int4 shared | 8 | 4367.0 → 4164.8 | 1174.7 → 1146.7 | 1350.8 → 1343.9 | 1109.9 → 1082.4 | 18.7 → 17.1 | 6140 → 6232 | 408 → 393 |
| int4 range | 1 | 0.0 → 0.0 | 0.0 → 0.0 | 0.0 → 0.0 | 0.0 → 0.0 | 0.0 → 0.0 | 280 → 280 | 0 → 0 |
| int4 range | 4 | 139.5 → 174.7 | 389.2 → 401.5 | 364.3 → 390.5 | 400.8 → 398.2 | 1.3 → 1.4 | 2205 → 2591 | 14 → 11 |
| int8 range | 4 | 175.2 → 215.5 | 411.7 → 366.3 | 395.0 → 371.5 | 436.3 → 395.7 | 3.3 → 2.2 | 2356 → 2473 | 14 → 18 |
| int4 range | 8 | 4529.3 → 4393.8 | 1072.7 → 1027.7 | 1007.0 → 965.8 | 1004.8 → 959.5 | 2.3 → 2.1 | 7338 → 8175 | 43 → 38 |

The pause test establishes when a writer can pass a live reader.
Aggregate tree wait can move either way under load. Writers can
still queue behind one another for the entire tree. On independent
tables the long wait is for WAL page state while a preceding group
publishes. The change leaves both sources of serialization in place.

### Snapshot and lifecycle checks

In the [paired races](t/concurrency-ownership.py), the native reader
pauses inside the iterator and the C cursor after four rows. The
original heap has 76 visible rows and 124 pre-deleted rows in the
interval. Update and delete after the snapshot, vacuum the index,
reuse a known dead heap slot and insert 1,800 copies of the saved
boundary key. Confirm the root grew. In either direction the resumed
reader pulled 2,000 TIDs and returned exactly the old 76 rows. A new
snapshot saw 1,876. Repeat with 120-entry postings, split the next
posting, then separately remove the entire reserved key. The latter
scan must continue to its next key. Concurrent index removal can mark
the index invalid but cannot unlink it while the scan remains admitted.

With nullable trailing key fields a clean scan restored 27 paths.
One unrelated commit during the scan, or a dirty explicit transaction,
forced all 27 refills to descend again. Holding a writer through
one refill gave 12 restorations with an unchanged tree in DESC or
13 fresh descents after an INSERT in ASC. The first leaf of a fresh
descent uses one of the 15 retained frames. The restored frame was
already counted. Cancelling during a private slice, in the queue, or
just after a waited refill returned `57014`, cleared ownership and
allowed the connection to be used again.

The [mixed-page crashes](t/pending-pages.py) cut off the server before
the terminal append, after WAL flush and during page application.
After each restart read both projected columns separately in both
directions. Each scan exercised three real refills. Keep the existing
CLOG, checksum, heap and index checks.

### Qualification

The strict run passed 2,727 unit heads with 61,424 checks. A separate
46-head physical selection passed 298 checks. The combined run also
passed all 163 legacy cases and 1,180 legacy checks. The C comparisons
cover 144 composite ranges, seven shared reader scenarios and 34
arbitration and mutation cases. Native tests include 23 pending page
and eight CLOG crash cases, physical replay, VACUUM FULL, concurrent
index DDL and PID-preserving reload.

All 15 executor parking cases passed across replay and promotion.
SQL promotion also passed at aggregate output, sort output and nested
index scans. Corrected two iterator test doubles, a test port collision
with a standby and three outdated assumptions in the parking fixture.
Since 11803c76bfe small results may stay buffered until ReadyForQuery.
The test now widens only the first two projected rows to force a real
wire prefix before the fifth visit. Ungrouped ARRAY_AGG closes the
input spool before projection. The fixture checks its presence on the
last input and its removal at output. One control request took over
26 s behind the compiler, beyond the old 25 s barrier. Reload and its
probes now share a 60 s deadline. Other barriers keep their limits.

The qualification sequence took 1973.395 s wall time including overlap,
corrections and reruns. The 39 successful commands sum to
2268.732 s. Five failed commands cost 567.363 s,
including earlier cases in two partial parking matrices. The peak
was 7 sampled Lisp processes including a development server.
The repeated server and reload work dominates the parking matrix.
Compare independent groups on isolated caches with the same cases
and measure the compile, startup and cleanup phases separately.

Raw runs, server logs, timing records and the patch are in
`../pg-ha-artifacts/pg-lisp-p16-range.iO691cBM/`.

## 6. Retirement and lifecycle

[Current order and caller changes](LOCKING.md#current-order-and-retirement-after-stage-6)
extend the initial inventory. The only retired guard was a buffer
mutex with an unused macro. The guards that protect
write exclusion, catalog installation, tree retirement, visibility,
publication, cache membership and shared file state retain real callers.

Run the paired lifetime checks against the matching C build.

```sh
python3 t/concurrency-ownership.py --kind lifecycle --postgres-bin "$PG_C_BINDIR"
```

All eight DDL cases returned the 76 original rows on C and Lisp.
The reader blocked DROP INDEX, DROP TABLE, VACUUM FULL, TRUNCATE
and DROP INDEX CONCURRENTLY. The test repeats both ordinary drops and
TRUNCATE with rollback. It stops a C cursor after the fourth row.
[EXPLAIN DECLARE](../backend/commands/explain.c#L442) must show
an ordered scan on the named index. The test checks the reader's
PID in `pg_blocking_pids`. On Lisp the probe follows live dependency
edges to the specific paused reader.

A third connection committed to a separate table while DDL waited.
After each change the test populates a different tenant, runs ANALYZE
and compares the heap to an actual index read. Small or empty
replacements had chosen a sequential plan in the development probe.
C may choose a bitmap scan on the replacement index once the race
has finished.

A P16.5 server checkpointed 2,000 rows before a live reload to P16.6.
It kept its PID and drained an active range reader while it held no
tree credit. All original rows matched. The superseded binding and
macro remained reachable in that image. Restart from an empty compiler
cache found neither definition and retained all 2,000 rows with ten
updates made after reload. The restart checks exercised the indexed
range, uniqueness, a new update and DROP. A separate unique index
build against duplicate rows returned `23505`
on both systems. The native probe checked its real private file and
generation before failure and their removal along with the tree entry
after failure. Rebuilding with the same name enforced uniqueness.

### Cost of the final lock order

Repeat the [measurements](#measurement-method) on the stage 1 baseline
(`92984245744`), stage 5 parent (`417f6263e90`) and stage 6. Use the same
driver on every revision. Rotate all three through each execution
position and reverse the C/Lisp measurement order on the middle sample.
Each entry has three fresh server pairs. The timings exclude lock
observation. CPU, allocation and WAL are per request. GC CPU is per
run. The ratios use medians of paired measurements. Ready, peak and
growth each have their own median.

The following tables show the standard int4 mix at eight clients.
The 1 / 5 / 6 columns give the three stages. Other Lisp values and C
comparisons are for stage 6. Every standard maintenance run on each
engine overlapped both VACUUM and CHECKPOINT.

| Workload | CPU 1 / 5 / 6 µs | CPU / C | TPS 1 / 5 / 6 | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|
| separate | 1824.3/2056.8/2048.9 | 7.83× | 198/201/198 | 873 | 39.85/54.16/60.75 | 101.9 | 83.2 |
| shared | 2857.3/2074.3/2055.5 | 8.02× | 189/199/199 | 876 | 38.87/58.15/68.16 | 117.0 | 52.4 |
| heap | 5728.8/4056.7/4022.8 | 4.59× | 186/195/196 | 946 | 40.50/51.97/58.47 | 124.0 | 39.0 |
| read | 90.8/91.2/90.2 | 0.93× | 1864/1871/1898 | 1901 | 4.19/5.33/5.98 | 3.8 | 0.0 |
| maintenance | 3187.4/2024.4/2005.8 | 7.60× | 182/201/200 | 887 | 38.31/59.70/66.89 | 116.7 | 53.2 |

| Workload | Lisp ready/peak/growth MiB | C ready/peak/growth MiB | Growth / C | GC ms |
|---|---:|---:|---:|---:|
| separate | 153.09/154.78/1.66 | 108.37/146.54/38.37 | 0.04× | 1.89 |
| shared | 153.11/157.36/4.28 | 106.49/144.64/38.23 | 0.11× | 3.11 |
| heap | 153.13/154.64/1.50 | 107.18/139.84/33.88 | 0.05× | 7.85 |
| read | 153.14/154.81/1.59 | 107.46/129.14/21.96 | 0.07× | 0.00 |
| maintenance | 153.21/158.04/4.89 | 122.14/162.25/40.01 | 0.12× | 3.07 |

Shared indexed writes used 28% less CPU than stage 1. Unindexed
writes saved 30%, with allocation falling from 868 to 124 KiB per
transaction. The maintenance mix saved 37%. Independent indexed writes
cost 12% more CPU with essentially unchanged throughput. All five CPU
medians stayed within 1.1% of the parent at eight clients. Removing the
unused guard had no expected effect on execution.

Across the standard mix and its typed controls, the 3× CPU goal held
for six of 26 medians. These were the four point-read groups and the
unindexed mix at one and two clients. All 78 stage 6 pairs met the 2×
RSS growth goal. The Lisp ready image alone used about 153 MiB.

### Queueing during the indexed reads

The indexed DELETE workload covered 14 cases per revision. Eight
clients deleting disjoint or neighboring ranges used 47–49% of the stage 1
CPU for int4 and int8. UUID took 43–46% and ASCII took about 25%.
These eight cases still used 4.60–4.94× C CPU. The concurrent range
workload shows a different cost of removing write exclusion.

| Key / payload | Clients | Reader maximum 1 / 5 / 6 ms | C maximum ms | Writer p99 ms | CPU / C |
|---|---:|---:|---:|---:|---:|
| int4 | 4 | 38.3/90.8/83.4 | 72.6 | 23.5 | 4.48× |
| int8 | 4 | 39.8/56.2/57.9 | 69.5 | 26.0 | 4.46× |
| int4 | 8 | 47.9/1077.6/1073.6 | 262.1 | 73.0 | 6.25× |
| int8 | 8 | 42.1/1078.6/1060.8 | 261.0 | 68.9 | 6.09× |
| int4 / uuid | 8 | 45.6/1048.2/1057.0 | 260.6 | 67.1 | 5.84× |
| int4 / ascii127 | 8 | 40.6/1074.8/1064.8 | 261.5 | 64.5 | 5.83× |

The maximum is the median of three runs of four reads. At eight
clients, the new reader lets writers commit between leaves. On all
four payloads and in all three repetitions every one of the 224
writes completed during a read interval on stages 5 and 6. The cost
was visible in the slowest read. In those stages a reader had to
let every queued writer pass, including writers arriving after it.
An initial acquisition or a refill could wait for the whole burst.
At four clients, int2, date and float8 reader maxima were 47–60 ms
at stage 6.

Raising each writer from 32 to 96 transactions also lengthened the
slowest of 12 reads at eight clients. All 672 writes completed within
read intervals on stages 5 and 6 in all six runs. The median of
the int4 maxima was 49 ms at stage 1, 3,204 ms at stage 5 and
3,197 ms at stage 6. The corresponding int8 times were 52, 3,179
and 3,170 ms. C took 734 and 737 ms in the stage 6 pairs. Median
read latency remained near 27 ms on both systems. Writer p99 reached
70 and 73 ms on Lisp and 10 and 11 ms on C. The [later queue change](#b-tree-progress-under-sustained-writes)
gives the reader a turn even when writers keep arriving.

### Typed holdouts and full scans

The heap holdouts repeated the int4 control. Int4, int8, UUID and
127-byte ASCII ran at eight clients. Int2, date and float8 ran at four.
All seven reduced CPU by 24–41% and allocation by 85–97% from stage 1.
Their CPU medians remained at 3.35–6.51× C.

Eight clients each scanned an independent heap 60 times. The integer
tables had 1,048,576 rows each and the ASCII tables had 262,144 rows.
All nine stage 6 pairs met both 3× goals. Against stage 1, throughput
rose 4.7–5.6× and allocation fell about 20%. CPU per scan is within
2% of the parent. See [fork I/O](#2-fork-io) for the read window and
version checks.

| Workload | CPU 1 / 5 / 6 µs | CPU / C | TPS 1 / 5 / 6 | C TPS | p50/p95/p99 ms | KiB allocated | WAL KiB |
|---|---:|---:|---:|---:|---:|---:|---:|
| int4 | 13221.0/5530.7/5591.8 | 1.87× | 269/1273/1290 | 2248 | 5.81/7.52/9.89 | 86.1 | 0.0 |
| int8 | 13123.0/5500.2/5604.7 | 1.87× | 273/1294/1279 | 2262 | 5.81/7.73/10.80 | 86.0 | 0.0 |
| ascii127 | 8805.3/2680.2/2690.5 | 2.24× | 420/2199/2351 | 2572 | 3.17/5.10/7.07 | 86.2 | 0.0 |

| Workload | Lisp ready/peak/growth MiB | C ready/peak/growth MiB | Growth / C | GC ms |
|---|---:|---:|---:|---:|
| int4 | 153.29/221.46/68.11 | 107.84/214.36/106.21 | 0.64× | 1.92 |
| int8 | 153.09/220.42/67.33 | 107.52/214.45/106.93 | 0.63× | 1.81 |
| ascii127 | 153.11/203.79/50.59 | 108.34/217.64/109.20 | 0.46× | 3.34 |

### Longer runs and limits

The main comparison covered 747 fresh pairs. Each stage ran 83
workload groups three times, including the repeated heap control.
Stage 6 met the CPU goal on 21 group medians and the 2× stretch
goal on 13, the same counts as stage 5. Stage 1 met them on 17
and 12. All 249 stage 6 pairs met the 2× RSS growth goal. The
largest individual growth ratio was 1.041×. Relative to stage 5
the medians across the 83 groups moved +0.5% for CPU, −0.2% for
throughput and less than 0.1% for allocation.

At 96 transactions per writer and eight clients, independent,
shared and maintenance runs reached 202, 200 and 203 TPS against
875, 879 and 880 on C. CPU took 8.39×, 8.80× and 8.22× C. The
longer maintenance runs also overlapped both VACUUM and CHECKPOINT
on each engine. Across four independent writers and 128 transactions
each, int4, date and float8 used 7.79–7.94× C CPU. At one client
and 4,096 point reads, int4, int8 and ASCII used 1.09–1.36× C CPU
and allocated 2.5–2.6 KiB per read. ASCII had the largest growth
ratio. Lisp used 152.22/177.03/24.91 MiB ready/peak/growth and C
used 15.02/39.10/24.00 MiB.

On a 50,000-row table, a separate probe paused each index scan
after its first 16 TIDs.
On the bounded range, the stage 1 writer waited 23.778 ms for the
tree. Stages 5 and 6 waited 0.001 ms and committed in all three
repetitions before the reader resumed. The stage 6 equality scan
still held the tree, with a 27.932 ms writer wait. Pausing the
bounded scan before its first pull also held its lease, with a
21.872 ms wait.

The largest CPU shift from stage 5 was a 13.9% increase in the
16-transaction int4 DELETE run at one client. A separate 45 pairs
repeated five controls. With 128 transactions over 65,536 rows,
the increase was 4.4% on int4 and 0.05% on int8. Both used about
88% less CPU and 35% less allocation than stage 1. Single-client
shared writes on both types and two-client int4 point reads were
within 1.2% of stage 5 CPU. These samples do not establish a
speedup from the unused guard removal.

### Remaining serialization

One separate observation per workload counted waits and holds
across threads. These times overlap, including waits inside other
critical sections. Each cell below gives int4 totals in ms for
stages 1 / 5 / 6 at eight clients.

| Workload | Global write wait | WAL page wait | Tree write wait | WAL publication hold |
|---|---:|---:|---:|---:|
| separate | 6189.5/73.1/64.8 | 1565.7/5332.9/5704.9 | 0.4/0.4/0.4 | 1068.6/1117.4/1125.1 |
| shared | 4031.0/17.6/18.9 | 3687.8/1441.0/1316.5 | 484.1/4106.0/3966.1 | 1099.5/1096.1/1070.1 |
| heap | 1292.1/22.7/20.0 | 6614.8/7786.1/7405.8 | 0.0/0.0/0.0 | 1085.8/1116.1/1064.5 |
| maintenance | 2952.6/44.0/49.1 | 5281.5/1387.9/1554.3 | 311.6/4381.8/3990.6 | 1101.4/1132.6/1097.8 |

The independent writers entered the write lock 9,988 times on both
stages 1 and 6. Shorter ownership cut the wait p99 bucket ceiling
from 16,383 to 127 µs and total hold time from 1,171 to 29 ms.
The stage 6 WAL page wait p99 reached the 16,383 µs bucket. With
a shared index the corresponding tree writer wait p99 reached
32,767 µs. Independent page content and extension waits totaled
0.25 ms. The fork I/O mutex added 0.69 ms of waits.

Independent writers borrowed 4,617 pages at stage 6. There were
7,483 clean hits, 322 page copies, 701 reuses and 38 stale
proposals. A [home write](#why-a-writer-retried) can invalidate a
proposal even if the table has only one writer.

The disjoint DELETE cases at eight clients needed no retries for
any of the four payloads. Neighboring ranges retried 34, 37, 42
and 10 times for int4, int8, UUID and ASCII. Page wait time for
int4 went from 0.020 to 47.088 ms between these runs.

The instrumented scans did six passes per client. Both integers
read 34,032 pages and ASCII read 33,504. WAL page acquisitions
dropped from 34,080 and 33,552 at stage 1 to 48 in all three
stage 6 runs. The int4 wait fell from 1,038 ms to 0.008 ms.

For independent int4, int8 and ASCII writers, 259 of 1,353 CPU
samples landed in system calls from mutex release (216) and futex
wait (43). The brief spin helper itself accounted for 29 samples.
With a shared index, notification added another 34 of 380 samples
in system calls. The unindexed profile recorded 67 of 431 in
system calls from release and wait.

The int4 allocation profiles attributed 582 of 3,704 independent
writer samples and 443 of 2,613 unindexed samples to page creation.
Clean home reads accounted for 449 and 292 of those calls. Copying
a shared page for a WAL buffer read accounted for another 241 and
337 allocation samples. The storage manager already reuses eligible
victims and the WAL path tries retired buffers first. An evicted
published page can still have readers. A dirty page can belong to
a queued commit. Both need private storage for a new writer.

Synchronous publication limits throughput in the measured
write-heavy workloads. The C
[flush path](../backend/access/transam/xlog.c#L2934) can cover
records other backends already inserted. The Lisp
[publication lock](backend/storage/wal-transaction-publication.lisp#L130)
covers admission to publication, flush, CLOG, callbacks, home writes
and completion. A flush cannot include the commit record of a
writer still waiting to enter that section. Sharing more flushes
needs a separate design for ownership and failure across those
steps.

### Final qualification

The 41 acceptance commands used the same source hash on three
isolated copies. The strict unit suite passed 2,727 heads and 61,424
checks. The selected physical suite passed 92 heads and 1,006 checks.
The selection covers storage recovery, B-tree leases, reader detachment,
parking and cleanup. The legacy runner passed 163 cases and 1,180 checks.
A separate REPL run checked 200 unit heads. Seven properties passed
488 trials at seed `161606`, including page generations, extension,
typed predicates, ordered leaf cuts and lock counters.

| Selection | Commands | Wall s | Sum of command times s | Peak Lisp images |
|---|---:|---:|---:|---:|
| Unit, physical and SQL groups | 36 | 476.785 | 1177.701 | 6 |
| Additional DDL and logical interop | 4 | 67.755 | 116.932 | 5 |
| Cold four-group parking run | 1 | 188.106 | 187.997 | 8 |

Elapsed time was 732.700 s including 0.054 s between runs. The
commands totaled 1,482.630 s. Production and test loading took
33.535 and 43.560 s for unit tests, 33.407 and 48.252 s for physical
tests. Execution took 34.293 and 59.055 s. The longest unit head was
the continuation cleanup test at 2.179 s. Late recovery cleanup of
streaming resources took 20.127 s. The four parking groups started
from empty caches, ran each of the 15 cases once and matched C.
Each paired standby completed exactly one reload. A preliminary
36.360 s formatter check found one indentation error. The corrected
source passed both formatting checks. The first 41-command run
also passed in 728.499 s. Four documentation changes in the
backend followed that run. The table covers the repeat on the
final code.

The 34 write and conflict cases matched C after removing elapsed
times. Seven ordered scan races matched C, including both split
directions, posting runs and VACUUM. Three more cases checked native
admission and cancellation. The 144 composite range comparisons,
23 pending-page cases, eight CLOG cases and concurrent index crash
checks passed. Native standby replay, index DDL and unchanged
TOAST checks passed. Logical replication with C passed in both
directions.
Three SQL promotion scenarios and all nine native fault cases passed.

From the repository root, the raw logs, fixture checks, code
digests and timing and distribution tables for stage 6 are in
`../pg-ha-artifacts/pg-lisp-p16-audit.pLt4qU3K/`.
The summary links each group to its commands and server logs.

### Parking time and process budget

These are whole runs of the same 15 cases using the same pinned
runtime. Each group started with warm disk caches. Each case still
compiled 530 source components and loaded 539 during reload. The
serial run spent 424 s in forced compilation, 86% of case time.
One cold PG compile took 31 s separately. Four private caches took
37 s to prepare together, including loading Swank and Python checks.

| Client | Groups | Wall s | Sum of group times s | Command CPU s | Peak Lisp images |
|---|---:|---:|---:|---:|---:|
| Previous | 2 | 273.344 | 516.978 | 502.67 | 6 |
| Socket | 1 | 494.288 | 494.134 | 479.68 | 2 |
| Socket | 2 | 269.922 | 509.031 | 492.35 | 4 |
| Socket | 4 | 143.890 | 542.470 | 520.12 | 8 |

Reusing the range sampler's control protocol freed room for four
groups within the eight-image limit. Time fell by 71% against one
group and 47% against two. Each schedule ran once. Treat the small
difference at identical concurrency as noise. Overlapping compiles
cost more CPU and memory. Two groups used 1,076 MiB sampled total
RSS and four used 2,087 MiB, counting shared pages per process.
The largest individual peak was 398 MiB with four groups. Each
reload allocated about 12.1 GiB and spent 5.1–5.6 CPU seconds in GC.
Command CPU excludes detached C postmasters. Image counts include
transient verification children. The serial monitor also caught an
idle development worker during two cases.

An uninstrumented trial split the discovered cases by position.
It completed all 15 from empty private caches in 181.706 s. Four
parallel compilers peaked at 4.1 GiB sampled RSS. The table used a
fixed split, placing the slowest case (`nested_indexes`, 35.8 s
serial) in the group of three.

The separate SQL promotion timeout case exposed a stale test
barrier. It waited for the old reloader thread name after configuration
and code reloads acquired separate workers. Both parking fixtures now
identify the code worker directly. The nine promotion fault cases
passed with their original deadlines.

The [timing method](#measurement-method) and archived runs in
`../pg-ha-artifacts/pg-lisp-p16-test-time.MawSHohY/`
include the group assignments and phase costs.

### Parallel executor parking checks

Each [executor parking case](t/executor-parking.sh) starts a fresh
source and standby. It compares results to C and forces a full code
reload across promotion. [Control requests](t/interop/control_client.py)
use one socket per request and require the complete reply through
EOF. There are two Lisp processes per group, including during control
probes. The standalone live-operation and index-scan drivers share
that client and the 60 s deadline for the full reload. Other drivers
can start extra peers and Lisp clients.

Run from `src/lisp` with all eight test image slots free and
sufficient memory for simultaneous compilation.
Use a frozen tree, a pinned SBCL, the matching `PG_C_BINDIR`, and
`PATRONI_PYTHON` with a working psycopg2. Reserve
ports 29710–29712, 29715–29717, 29720–29722 and 29725–29727.
Keep ASDF output in each group's private cache. Clear any output
translation override before starting and use a short path for
`TMPDIR` so the Unix sockets fit. The compile step warms the cache
before the server readiness check.

```sh
(
    set -efu
    unset ASDF_OUTPUT_TRANSLATIONS
    BASE=$(pwd -P)
    . ./t/test-workspace.sh
    inventory=$(LD_LIBRARY_PATH="${PG_C_LIBDIR:-$PG_C_BINDIR/../lib}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        "$PATRONI_PYTHON" t/interop/executor-parking.py --list-cases)
    set -- $inventory
    test "$#" -ge 4
    root=$(mktemp -d "${TMPDIR:-/tmp}/p.XXXXXX")
    printf 'Parking logs and fixtures in %s\n' "$root"
    printf '%s\n' "$@" >"$root/cases"
    sort -u "$root/cases" >"$root/expected"
    test "$(wc -l <"$root/expected")" -eq "$#"
    run_executor_parking_group() (
        slot=$1
        shift
        test "$#" -gt 0
        export PORT=$((29710 + 5 * slot))
        export REFERENCE_PORT=$((PORT + 2))
        export TMPDIR="$root"
        test_create_workspace "$slot"
        ./t/compile.sh
        exec ./t/executor-parking.sh "$@"
    )
    jobs=
    for slot in 0 1 2 3
    do
        names=$(awk -v i="$slot" '(NR - 1) % 4 == i' "$root/cases")
        run_executor_parking_group "$slot" $names >"$root/$slot.log" 2>&1 &
        jobs="$jobs $!"
    done
    status=0
    for job in $jobs
    do
        wait "$job" || status=1
    done
    test "$status" -eq 0
    set +f
    awk '/^executor-parking: .* PASS$/ && $2 != "requested" {print $2}' "$root"/[0-3].log |
        sort >"$root/passed"
    diff -u "$root/expected" "$root/passed"
)
```

The round-robin split uses the live case list.
Every group reports its own results. The final check rejects missing,
duplicate or unrequested passes. Retain the logs and remove the
private caches and clusters after checking that all processes exited.

## Cancelling blocked statements after stage 6

The stage 6 conflict run timed five cancellations including detection
and an independent write. They took 110–137 ms in Lisp and about 3 ms in C.
Measure delivery separately. Confirm the lock wait first, start the clock
before sending the request and stop it when the cancelled client receives
`57014` and `ReadyForQuery`. Keep the blocker open. Split requests between
`pg_cancel_backend` and wire CancelRequest. The [wake protocol](LOCKING.md#cancelling-a-relation-or-transaction-wait)
retains the pending flag and the fallback poll.

| Sessions | Trials per revision | Parent p50/p99 ms | With wake p50/p99 ms | C p50/p99 ms | CPU / C | RSS growth / C |
|---|---:|---:|---:|---:|---:|---:|
| 3 | 450 | 101.92 / 103.12 | 2.20 / 3.10 | 0.52 / 1.16 | 2.30 | 0.037 |
| 8 | 200 | 100.55 / 102.46 | 1.20 / 3.30 | 0.49 / 1.16 | 2.35 | 0.034 |

Five fresh C/Lisp pairs per row and revision covered conflicting DML,
blocked DDL and requests behind TRUNCATE. With eight sessions cancel
one of six waiters. All five peers stayed blocked through an independent
commit and returned the expected rows or errors after commit or rollback.
Replies taking at least 50 ms fell from 640 of 650 to zero. A forced
busy mutex still exercised the 100 ms fallback in a separate live test.

CPU and RSS ratios are medians across timed batches. Include server work
for wait confirmation and cleanup in each trial. Exclude client CPU,
setup and final key reuse checks. All ten candidate pairs used at most 2.39 times
C CPU and 0.04 times C growth. The growth measure excludes the ready
image of about 153 MiB. Wait confirmation itself took a median 26–28 ms
in Lisp with the test driver's polling interval. The full batches still
took 7.45 and 4.50 times as long as C. Keep request, reply and batch
times separate.

The drivers, per-transport results, controls, test phases and raw logs
are in `../pg-ha-artifacts/pg-lisp-p16-cancel.2Pk4YqVZ/`.

## B-tree progress under sustained writes

The [admission queue](LOCKING.md#b-tree-lease-admission) changes who can
acquire a tree lease. Keep the [stage 5 refill policy](BTREE-RANGE.md#refills-that-queued-behind-writers).
**Restart the Lisp image when upgrading.** An existing lock object has
the old layout. Stored pages and WAL need no conversion.

Compare with `8a8ebb73be4` on identical data. In separate instrumented
runs, count writers that first request the same tree after a reader
begins its condition wait and acquire it before the reader. Each
build's 39 runs completed 17,760 write transactions, 71,040 outer
write grants and 372 reads. Later grants fell from 63,783 to zero.
The worst summed condition-wait time for one reader acquisition
fell from 3,276 to 24.26 ms. The reader waited on more acquisitions, 1,169
instead of 416. Calls to the condition wait fell from 62,183 to
1,169 for the reader and from 288,987 to 69,304 for writer sessions.
The control on an independent reader tree never waited.

Measure client times separately. One client reads 8,192 ordered rows
from a 16,384-row table 12 times. Seven writers each commit 96 batches
of two updates and two inserts. Times in ms are medians of the three
per-run statistics. With 12 reads, p95 and p99 both select the maximum.
The C measurements come from the pairs with the queue.

| Key / payload | Parent reader p50 / max | Queue reader p50 / max | C reader p50 / max | Writer p99 parent / queue / C | CPU / C |
|---|---:|---:|---:|---:|---:|
| int4 | 27.3 / 3322.5 | 38.3 / 49.7 | 26.8 / 732.6 | 74.9 / 39.2 / 10.2 | 5.30× |
| int8 | 26.9 / 3272.5 | 39.1 / 55.9 | 26.5 / 732.4 | 70.7 / 41.3 / 10.5 | 5.51× |
| int4 / uuid | 27.2 / 3315.6 | 38.8 / 51.6 | 26.8 / 730.8 | 71.7 / 40.7 / 10.1 | 5.20× |
| int4 / ascii127 | 28.1 / 3302.8 | 40.7 / 50.0 | 27.3 / 740.7 | 73.3 / 42.8 / 10.1 | 5.06× |
| int2 | 27.2 / 3256.1 | 40.2 / 54.7 | 26.6 / 742.0 | 69.0 / 41.6 / 9.9 | 5.39× |
| int4 / date | 28.4 / 3221.5 | 44.4 / 52.7 | 27.0 / 740.7 | 72.4 / 47.7 / 10.5 | 5.87× |
| int4 / float8 | 27.7 / 3244.2 | 40.9 / 53.9 | 26.8 / 744.2 | 70.3 / 41.4 / 11.2 | 5.31× |

All 672 writer replies fell inside read intervals in every parent run.
With the queue, 85–103 did. The parent delayed a read through nearly
the whole burst and then ran most reads without contention. The queue
raised median read time but improved the slowest read and writer p99
on every type. CPU fell 19–28%, allocation fell 6–10% and throughput
rose 5–12%. WAL per request rose 7–10%.

Separate instrumented runs counted 14,112 eight-client commits per
build. The queue wrote 3,119 more heap images and 4,198 more index
images. Together the images account for 99.9% of the extra 60,274,008
WAL bytes. Summed across runs, both builds touched the same number
of distinct pages and split 209 times. Pages appeared in more commits.
[WAL publication](backend/storage/wal-transaction-publication.lisp) can collect other
writers' dirty pages. Commits with no dirty images left to encode
fell from 1,335 to 16. In all 48 runs including the four-client
control, every committed XID appeared in the contributor tags before
image encoding. The durable LSN reached the last commit. Separate
crash tests checked the recovered rows and transaction status.

At the pause after 16 private TIDs on 50,000 rows, writers still
committed before the reader resumed. The median wait was 0.002 ms.
All 135 million-row comparisons met both 3× targets. The maximum CPU
ratio was 2.44× and the maximum growth ratio was 1.15×.

The wider matrix included a repeated heap control. Each of its 108
groups used three fresh C/Lisp pairs on each build.
All 324 candidate pairs met the 2× RSS growth goal. Only 23 of the
108 CPU medians met 3× C. At eight clients on separate tables, the
main write mutex accounted for 66 ms of summed wait and the WAL page
lock for 5,981 ms. Independent writers still serialize on WAL.

The [queue tests](t/rove/btree-admission-tests.lisp) use bounded barriers
and check registration, ownership and withdrawal. Real backend tests also
exercised SQL and wire cancel, timeout, termination and an interrupt
queued during a grant. Checks after restart and same-layout reload
covered index and heap results, uniqueness and rollback. The 42
qualification checks include pending WAL and CLOG crashes, DDL, standby
promotion and replication with C in both directions. The first logical
replication run timed out during a connection to C. Its unchanged repeat
passed. Retain the failed attempt in the timing record.

Commands, ratios, allocation profiles, per-role latencies, page counts,
the two replication attempts and test timings are in
`../pg-ha-artifacts/pg-lisp-p16-btree-queue.KFwmYits/`.
