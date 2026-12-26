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
of servers. Each starts with 8,192 rows in eight slots. A writer issues 32
transactions. Each transaction updates two original rows, deletes two others
and inserts two new keys. Check every command tag, final ID and update
value, and compare the payloads with C. Each read request is one indexed
lookup. The direct [arbitration checks](t/concurrency-ownership.py) force a
transaction ID wait before letting a third client write to the same heap
and index. The [range probe](t/btree-range-memory.py) holds a real scan open
while a writer queues behind the lease.

| Workload | What the clients share |
|---|---|
| separate | Each client writes to a different heap and primary index. |
| shared | Disjoint original ranges of one indexed heap. Inserts and new tuple versions can share tail pages. |
| heap | The same DML without a primary index, including the cost of scanning for each target. |
| read | One primary index per client, with no writes. |
| scan | Each client sums IDs in its own heap without an index. A full count before CHECKPOINT warms visibility hints on both servers. |
| delete | Each client deletes short ranges inside its own region of one frozen indexed heap. |
| neighbors | Clients alternate neighboring ranges in the same frozen heap. The rows are disjoint but can start on the same page. |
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
- [ ] Convert ordinary INSERT, UPDATE and DELETE. Give unlocked appends a
  separate extension owner. Audit uniqueness, conflict waits, TOAST,
  visibility, contributors, checkpoint and replay.
- [ ] Measure long B-tree reads against writers. Retain the lease unless
  a separately verified traversal can handle splits, duplicates and removal.
- [ ] Audit remaining guards, retire obsolete ones and exercise the final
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
