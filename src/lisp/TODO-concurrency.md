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
points. `page-reuse` counts copies into existing vectors there. WAL record
bytes exclude address gaps.

## Milestones

- [x] Inventory and measure existing ownership. Identify the first source
  of contention with controlled holds and a multi-client baseline.
- [x] Separate file-position ownership by relation and fork. Verify overlap
  and close, reopen, reset and synchronization races.
- [ ] Validate private heap edits against a page generation. Include storage
  identity, separate extension ownership and cancellation tests.
- [ ] Convert ordinary INSERT, UPDATE and DELETE. Audit uniqueness,
  conflict waits, TOAST, visibility, contributors, checkpoint and replay.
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
