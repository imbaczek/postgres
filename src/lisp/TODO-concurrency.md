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
runtime storage mutex. Counter collection is off by default. Each completed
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
- [ ] Separate file-position ownership by relation and fork. Verify overlap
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
