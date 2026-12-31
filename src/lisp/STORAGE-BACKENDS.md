# P31 — Storage beyond local files

**Decision for the first experiment.** Put an immutable native base backup and
a bounded run of native WAL in a separate store. Restore to a new private
directory and let pg-lisp verify and replay it. Keep the primary on its current
file path. Only after a second implementation can reproduce the same state at
each recovery boundary should we consider serving page misses from it.

This tests a useful capability on its own, portable recovery images. It also
gives a future page service an independent oracle. A remote block write inside
`smgr` would put network latency under server locks while leaving most of the
durability protocol on local files.

**What worked here.** Two chunked base backups survived native recovery,
including promotion. An ordered SQLite store served archived WAL through
`restore_command`. Both cross-pairings of valid but incompatible bases and
archives were rejected. For the next step, test FoundationDB as a store for
immutable extents and a small transactional root. Keep page reconstruction
read-only until it agrees with native replay. Leave row-level KV translation
out of the storage adapter.

**One existing interface is already useful.** A [detached retained WAL reader](#a-reader-for-retained-wal)
verified the same 85 records as the file reader. Fetch those objects once
per verified copy. In two promotion workloads the server read each retained
extent 21 times. [P32](#p32--promotion-validation) reduced that to seven
independent checks and halved the time for the larger promotion.

This is a design review of the server at `9efb3f9d3fd` on Linux/SBCL. The experiments used
disposable helpers outside the server. There is no backend switch, new storage
format or change to the default execution path.

[Evidence](#experiments-on-the-current-server) · [Current contract](#current-storage-contract) ·
[Alternatives](#design-options) · [Interface](#proposed-interface) ·
[Roadmap](#experiments-and-exit-criteria)

## Experiments on the current server

### One page, two transactions

A physical page can contain changes from several transactions. Persisting the
bytes cannot decide which rows to show. The following two process crashes
illustrate the difference. Positions are exclusive byte ends on timeline 1.

| Pause during B's COMMIT | Saved durable end | End adopted on restart | Rows recovered |
| --- | ---: | ---: | --- |
| `after-page-images` | 35,929 | 52,549 | None |
| `after-wal-bytes-flush` | 35,929 | 52,589 | B only |

To reproduce with [the crash fixture](t/command-complete.py#L33), create
`probe(id int, payload text)` with a unique B-tree on `id` and checkpoint it.
Open A and B, `BEGIN` and insert `(1,'aaaa_remains_open')` and
`(2,'bbbb_can_commit')` respectively. Each session sees just its row. Keep A
open. Use `crash_during_statement(server, b, point, "COMMIT")` once per fresh
cluster. Inspect the stopped files before restarting. No commit reply was
required in either case.

* In both runs the heap file was empty. From the saved end, the checked WAL
  records were batch start, running transactions, batch start, then a 16,484-byte
  pages record. Heap block 0 contained **both** payloads and contributor XIDs
  6 and 5. Only the second run had the extra 40-byte commit for XID 6.
  [Record framing](backend/storage/wal-record.lisp#L172) and
  [image decoding](backend/storage/wal-page-image.lisp#L428) give the layout.
* Restarting the original and a copy reconstructed from 8 KiB chunks gave
  the same results. Both accepted a fresh key 1, checkpointed and survived a
  second immediate stop and restart. The longer valid record prefix in the
  first run was adopted even though its final batch lacked a terminal.

A store that exposes each page as soon as its record arrives gets the first
case wrong. A store that commits every contributor with the page gets the
second wrong. Cutting the log mechanically at the old control end also loses
the second outcome.

### Round trip at the existing backup boundary

A separate exercise used [the partition replay test](t/partition-recovery.py#L168).
Interpose **after** `physical-base-backup` returns and **before** the standby's
first start. Do this for both the original backup and the new backup after
promotion. The adapter was a private in-memory map with one trusted manifest
per copy. Its entire transport rule fits in five steps.

```text
for each directory or regular file in the unopened, completed target
    record relative name, kind and permissions
    for files record exact length and SHA-256, including empty files
    store consecutive bytes under (copy ID, name, 8 KiB chunk number)
verify every declared file by exact lookup, length and digest
only then recreate the tree in an empty private location
compare the inventories and bytes, then run the ordinary standby test
```

| Native image | Files | Empty files | Sample bytes | Chunks | Rejected inputs |
| --- | ---: | ---: | ---: | ---: | ---: |
| Initial base | 35 | 11 | 432,241 | 63 | 126 |
| After promotion | 48 | 18 | 808,198 | 109 | 218 |

Removing each chunk in turn, then separately flipping one bit of each, produced
344 rejections by the **copy verifier** before install. The intact copies passed
the native checks for incomplete catalog replay, reader exclusion, a crash
during redo, restartpoint, promotion and a new backup. The test moves a
12,000-character value between partitions and changes indexes and relation
membership. WAL after the first base traveled through the test's existing
native replay path. The map only carried the two base trees.

### Point-in-time recovery through an ordered store

The existing [archive restore interface](backend/replication/physical-store.lisp#L161)
let a second helper serve WAL without changing pg-lisp. I ran the
[native PITR fixtures](t/pitr.py#L613) with a replacement `restore_command`.
After each source closed its archive, I imported it into a private SQLite
database and renamed the original archive out of the way. Each fixture had
its own immutable database. To repeat the experiment, use the normal backup
and change only the command supplied by [`options`](t/pitr.py#L288).

1. Store a length and SHA-256 per archive name. Key 64 KiB blobs by
   `(name, byte_offset)`. Commit and close the database before exposing it.
2. On each invocation, open read-only, look up the exact `%f`, read its range
   in offset order and verify contiguous offsets, lengths and digest before
   exclusively creating `%p`. Return 0 on success, 1 for an absent name and
   126 for a hard failure. A proof is a separate request. The server checks
   that it belongs to those bytes, system, timeline and segment.
3. Keep the fixture's SQL, replay-position, restart and refusal assertions.
   The command still hands off a local file through the server's private
   directory. Only the archive transport changed.

Four histories yielded 43 successful segment fetches and 43 proof fetches.
The first segment held 16,736,065 bytes in 256 chunks. Its proof was 52 bytes.
For one inclusive LSN target, the base ended at 69,470 and replay stopped
at 104,396. Serving the entire closed segment for that 34,926-byte advance
cost about **479 times** the LSN distance in payload alone. Whole-segment
restore is a useful first interface, a poor unit for a point page read.
The LSN, name, XID and time cases passed, including repeated and decreasing
clocks, along with [sparse DELETE and two-pass VACUUM](t/pitr.py#L332).
The ordinary file-based run agreed on all 32 reported target results and
replay positions, allowing for different wall-clock inputs.
[C PostgreSQL 20devel](t/pitr-c.py#L186) separately passed its 31 target cases
and action checks using its own archive. Positions were checked within each
engine, with shared expected SQL results.

In three extra trials, removing an interior chunk and changing a chunk each
stopped the helper. Changing the proof and updating its transport digest
passed the helper and failed native verification. Keep both checks.

**Even two valid objects can disagree.** I made two private copies of a
stopped seed, ran them separately and inserted different values of the same
length before each backup. Both produced valid closed segments and proofs
with the same system ID, timeline and segment number. Both bases ended at
69,542. Each matching pair restored the right rows. Both crossed pairs
stopped at the [native prefix comparison](backend/replication/physical-retained-seal.lisp#L60).
Check every byte of overlap between a base or durable receive prefix and
an archive segment before accepting the suffix.

These are tmpfs process-crash and byte-transfer results. They establish neither
power-loss durability nor a network, quorum, concurrent publication or hostile
input test. The first experiment copied a stopped test fixture for comparison.
Use the second boundary for an actual exporter.

### A reader for retained WAL

Promotion illustrates the cost of translating every local read into a remote
request. I traced the target from sending `pg_promote` until its reply after
the standby had restarted and verified its rows. Sum positive read results
under its data directory with `strace -f -ttt -y` and compare with the sum of
regular file lengths just before the request. These are bytes returned to
the process on tmpfs. The kernel can serve repeated reads from cache.

| Promotion fixture | Initial files, MiB | Read, MiB | Of which retained extents and overlap, MiB |
| --- | ---: | ---: | ---: |
| [Compressed spill and VACUUM FULL](t/autovacuum-freeze.py#L1652) | 45.10 | 1,046.34 | 764.79 |
| [Compact VACUUM with a logical slot](t/autovacuum-freeze.py#L1565) | 2.04 | 54.49 | 32.79 |

Both runs of the first case read two retained extents 21 times each and
the base overlap 15 times. The smaller case had one extent and the same
counts. These reads span several checks and changes of ownership. A
[full inventory check](backend/replication/physical-retained-inventory.lisp#L238)
validates every extent even if a caller only needs a prefix. A cache of bytes
alone still incurs the costs of decoding, digest checks and history checks.

There is a narrow experiment available today. The
[promotion verifier](backend/replication/physical-promotion-retained.lisp#L69)
accepts a `:reader` function of `(directory kind id maximum)`. On a private
stopped child, I checked the [child checkpoint](backend/replication/physical-promotion-primary.lisp#L66)
and derived the parent history and selected reference. I wrapped the ordinary
reader to save the four objects it opened, then ran the same verifier with
`*pgdata*` bound to `nil` and a map scoped to this copy.
The map looked up `(kind, id)`, enforced the byte limit, checked the
[content ID](backend/replication/physical-retained-inventory.lisp#L25) and
returned an owned copy. The verifier read the inventory twice, the overlap
once and each of two extents once. It produced the same 85 ordered records
(14,185,518 bytes). It rejected all eight cases of missing or changed objects
and a foreign system ID. The intact map passed again.

This replaces a verifier's input only. [Root registration](backend/replication/physical-retained-roots.lisp#L104)
still checks a held directory under a local mutex. Stage immutable objects
outside that lock. Never cache a successful promotion by object ID.

### P32 — Promotion validation

The duplicate work was inside ownership transitions. For example, a pending
child could verify the archive, open it again for slot coverage, check the
same reference again, then reconcile the root by reading the same files.
Reopening per slot also made the cost depend on the reservation count.

* [Registration](backend/replication/physical-promotion-retained.lisp#L130)
  now binds control and directory identity to one inventory walk. It checks
  the endpoint and history, validates each object's identity, bytes, framing
  and record lineage, and checks overlap before installing the owner.
  [Slot checks](backend/replication/physical-promotion-primary.lisp#L286)
  validate each position against the same parent history. One ordered pass
  covers their union from the earliest reservation, including rotation
  gaps and the committed fork prefix.
* [Projection](backend/replication/physical-retained-project.lisp#L97)
  can retain an unchanged entry under the source hold when the carrier,
  exact history text and digest, and endpoint permit it. A cut or relabelled
  extent still needs its whole source checked, including the discarded tail.
  The published candidate always gets a fresh read from disk.

The seven remaining extent reads check the receive seal, source selection,
projected inventory, pending prefix installation, child publication, primary
adoption and recovery retirement. The last five also read the overlap.
An earlier success cannot prove the bytes still match after a durable state
change or retry. [Tests](t/promotion-retained-tests.lisp) cover an in-place
change with the original mtime restored, swapped parent histories, multiple
slots, and failures before registration. [Projection tests](t/retained-project-tests.lisp)
compare reuse with an independent re-encoding and exercise mismatched overlap.

The counts describe an uninterrupted promotion. [Cold resume](backend/replication/physical-promotion-resume.lisp)
checks the selected pending archive before opening the receive store.
It validates the held pending root again with the slot and child checks
before restoring the catalog. A failed attempt leaves no reusable proof.

I repeated the P31 trace from `5200c3aeeb2` and changed only promotion
(tree `371048899d2276e5841215e6ee5526ba31ebc80f`). The promotion commit
`e86017e5b90` also rejects an earlier slot segment when no archive is
present. Both measured fixtures have an archive.
Times below are medians of seven separately timed pairs with alternating
launch order, pinned to the same CPUs. Each run promoted a freshly restarted
standby on tmpfs. The faster version won all seven pairs for each fixture.

| Fixture | All reads, MiB | Extents + overlap, MiB | Wall, s | Server CPU, s |
| --- | ---: | ---: | ---: | ---: |
| 45.10 MiB spill | 1,046.34 → 536.45 | 764.79 → 254.93 | 6.728 → 3.259 | 6.62 → 3.12 |
| 2.04 MiB slot | 54.49 → 32.61 | 32.79 → 10.93 | 0.619 → 0.413 | 0.36 → 0.21 |

The large traces returned 1,097,165,608 and 562,506,085 bytes under the
data directory. Each was within 78 bytes of the process read counter.
Receive files (189.40 MiB), restartpoints (54.49 MiB) and live WAL (37.60 MiB)
account for almost all remaining reads outside the archive. A future remote
reader should first stage a verified immutable copy locally and measure
network transfers separately from these process reads.

I ran seven more pairs after enabling [compact INSERTs](BENCHMARKING-writes.md#p32-indexed-insert-publication).
The same spill workload now starts promotion with **40.74 MiB** of files.
The combined build read **516,866,065 bytes** (492.92 MiB), including
228.82 MiB from retained extents and overlap. Extent and overlap counts
stayed at seven and five. The smaller fixture still started with 2.04 MiB
and read 34,194,345 bytes (32.61 MiB). Each build used a freshly generated
standby, and the combined build finished first in all seven pairs for
each workload.

| Workload, both changes | Wall, s | Server CPU, s |
| --- | ---: | ---: |
| Spill | 6.639 → 2.956 | 6.53 → 2.78 |
| Slot | 0.521 → 0.414 | 0.36 → 0.21 |

Use the first table to isolate the validation change. The second includes
the effect of writing less WAL before promotion. Timings exclude tracing,
initial standby startup and workload generation.

## Current storage contract

### Where a page comes from

The SQL reader needs a page version **and** a visibility decision. In order of
precedence, the page comes from a transaction's whole-fork replacement,
[WAL state](backend/storage/wal-buffer.lisp#L97) (private batch, shared dirty
references, then pending publications), or storage. Storage
can itself have a durable image deferred by heap VACUUM ahead of the home
file. Clean cache hits and scan windows must describe that same view. A direct
`smgr-read` reads the home page. [Length](backend/storage/wal-buffer.lisp#L246)
has similar overlays, so a filesystem `stat` cannot answer `buf-nblocks`.

* [bufmgr](backend/storage/bufmgr.lisp#L181) pins a shared page for read-only
  use or returns owned scratch, including for spill. A borrow ends at handle
  release. [Writes and extensions](backend/storage/bufmgr.lisp#L336) stage or
  transfer private vectors. A reference can be recycled. Never hand a pending
  network request a live vector or keep a pointer across unpin.
* The [clean cache](backend/storage/smgr.lisp#L21) admits up to 14,336 pages
  (112 MiB of payload) on demand. Storage incarnation, directory and stream
  registry delimit its lifetime. Borrowed pages can outlive removal from
  lookup. Eviction can skip them and a read can bypass admission.
* [Fork registration](backend/storage/smgr-forks.lisp#L31) pins an entry before
  taking its I/O mutex. A lifecycle drain excludes new pins for close or sync.
  The registry protects identity and version. [Invalidation](backend/storage/smgr.lisp#L97)
  advances the fork version and store generation and invalidates page locks
  before physical change. [The write path](backend/storage/smgr.lisp#L727)
  invalidates clean hits before possible partial writes and retires a deferred
  image only on success. A stale optimistic read, even an apparent checksum
  error, needs revalidation before use.
* [Page stamps](backend/storage/wal-page-image.lisp#L201) bind the checksum to
  the page, node, fork and block. Page LSN describes an image. It proves
  neither transaction commit nor that a cache holds the newest eligible image.
  [Index-only reads](LOCKING.md#index-only-visibility) also need a current
  visibility-map proof or a heap recheck. The free-space map is a volatile hint.

### File and namespace dependencies

| Surface | Operation that a substitute must account for |
| --- | --- |
| [Relation forks](backend/storage/smgr.lisp#L74) | `base/<relfilenode>` and optional `.vm`. A missing VM reads as zero blocks. Empty main, absent main and a short page inside a known extent have different meanings. Creation syncs file and directory. [Extend, reset and forget](backend/storage/smgr.lisp#L801) use a serialized length decision, deferred-write settlement, truncate/reopen and unlink. Dropping or reusing an address must invalidate old hits. |
| [SBCL file port](port/sbcl/files.lisp#L360) | Unsigned-byte streams. Block count is file length divided by 8,192 rounded down. Reads use positional `pread` on pinned octets, with partial-transfer and interrupt handling. A short scalar page read can return `nil`. Default scalar writes seek, write and finish the stream. [`PG_LISP_EXPERIMENTAL_POSITIONAL_RELATION_IO=1`](backend/tcop/main.lisp#L62) selects `pwrite`. [Multi-page transaction apply](backend/storage/wal-page-apply.lisp#L241) selects positional I/O even by default and can gather up to 16 full spans with `pwritev`. |
| [Small durable objects](port/sbcl/files.lisp#L695) | Create an exclusive, no-follow temporary inode. Sync contents, close, rename over target and sync its parent. Eligible 1–8,192 byte vectors can use `O_SYNC` instead of a separate file sync. Slot files and explicit sync hooks keep a separate boundary. A reader seeing the new name does not yet prove the rename survived a crash. |
| [Ownership](backend/postmaster/pidfile.lisp#L202) | `postmaster.pid`, `.pg_lisp.lock`, nonblocking exclusive `flock`, descriptor/path identity and [Linux lock evidence](port/sbcl/files.lisp#L286) protect a local root. [Physical images](port/sbcl/physical-image.lisp#L167) also rely on rooted descriptor operations, regular-file and directory identity checks. Copying names cannot transfer ownership. |
| [Local scratch](backend/storage/temp-file.lisp#L90) | Query spills under `pgsql_tmp`, WAL dirty spill and [recovery spools](backend/storage/wal-recovery.lisp#L17) have bounded lifetimes and different cleanup obligations. Keep scratch, sockets, process locks and local configuration outside a portable page namespace. Recreate required directories with private permissions. |

The Lisp relation path uses the kernel page cache. I found no `O_DIRECT` open
or `fdatasync` substitute there. Linux distinguishes
[positional transfer](https://man7.org/linux/man-pages/man2/pread.2.html),
[synchronous writes and direct I/O](https://man7.org/linux/man-pages/man2/open.2.html),
[atomic name replacement](https://man7.org/linux/man-pages/man2/rename.2.html)
and [file versus directory persistence](https://man7.org/linux/man-pages/man2/fsync.2.html).
Treat a failed final sync as an uncertain publication.

A Linux `strace -f -yy` check with default settings used a fresh integer key,
`varchar(127)` and a unique B-tree. One insert into the empty table wrote WAL,
synced it, wrote `pg_wal_control.tmp` with `O_SYNC`, renamed it, synced
`global/`, wrote one `pg_xact` byte and issued two 8 KiB relation writes.
The next 1,023 rows in one INSERT produced three `pwritev` calls gathering
15, 5 and 5 pages. After VACUUM, CHECKPOINT published control twice, with
heap, index, VM, CLOG and directory syncs between publications. This sample describes ordering on tmpfs. Counts depend on the workload.

### What makes a commit durable

[Native WAL v9](backend/storage/wal-record.lisp#L4) uses a 32-byte `PGWL`
header with length, start, XID and CRC32C. Records stay within 16 MiB
timeline-qualified `pg_wal/*.wal` segments. [Placement and rotation](backend/storage/wal-output.lisp#L5)
can leave an unused suffix when the next record will not fit. Rotation syncs
the old segment and any new name before moving on, even mid-batch. An LSN is
only meaningful with its source and history.

| Boundary | Evidence and consequence |
| --- | --- |
| Inserted / written | Append advances `*wal-end-lsn*`. [Finishing output](backend/storage/wal-output.lisp#L139) hands bytes to the OS. Neither operation guarantees persistence. |
| Locally durable | `wal-flush-core` syncs WAL and new segment names, then [atomically saves control](backend/storage/wal-control.lisp#L74) retaining the old checkpoint. Only then does `*wal-durable-lsn*` advance. A flush can cover more than one request. |
| Complete batch | [Admission](backend/storage/wal-transaction-publication.lisp#L64) records page contributors, resets, images or edits and any logical or catalog chunks. It reserves a CLOG completion against the planned terminal end, then appends the terminal and transfers page ownership. Other terminals include maintenance and XID reservations. Validate their different grammars. |
| Locally accepted | With [eligible asynchronous commit](backend/storage/wal-transaction-publication.lisp#L130), a live writer can take flush responsibility. A logical overlay can show commit while raw status is still in progress. This reply can precede durability and the change can be lost. Pressure, catalog work or resets can force a flush. |
| Home effects | [Ordered publications](backend/storage/wal-page-publication.lisp#L53) bind work to the storage incarnation and terminal. For a synchronous row commit, flush, drain predecessors, complete the raw status and apply the pages. A combined catalog transaction creates provisional files after flush and applies pages before catalog replacement or deletion. [VACUUM](backend/storage/wal-page-apply.lisp#L177) can defer home writes within one owned heap scan. |
| Remote acknowledgment | [Synchronous replication](backend/access/transam/xact-lifecycle.lisp#L297) has its own source, end and wait policy. Losing the connection or timing out after local commit cannot undo it. A storage quorum would not establish standby replay. |

These facts can become true in different orders. A valid terminal may be
written before it is durable. A durable prefix can end inside a batch. A
[publication failure](backend/storage/wal-guards.lisp#L20) can poison the
writer and force shutdown. A caller cannot safely replay the SQL on a guessed
rollback.

### Metadata that has to agree with the pages

* [The catalog](backend/catalog/catalog-storage.lisp#L291) is a serialized
  image, `global/pg_catalog.dat`, read as data with reader evaluation disabled.
  [Catalog publication](backend/storage/wal-catalog-publication.lisp#L133)
  can use a single record or chunks plus a terminal. Flush precedes applying
  staged pages, replacing the image and deleting obsolete forks. Separate DDL
  can have its own outcome, and internal sequence, OID reservation and
  maintenance saves need no user commit. Including only user transaction WAL
  would lose state.
* [CLOG](backend/access/transam/clog.lisp#L350) is **one file**, `pg_xact`.
  Four low-32-bit XIDs share a byte. A locked positional read/modify/write
  preserves adjacent statuses. Logical acceptance lives separately. An
  ordinary committed byte need not be synced individually. Raw status,
  snapshots (including in-flight full XIDs and command IDs) and tuple headers
  jointly determine visibility.
* [Allocation](backend/access/transam/xid-reservation.lisp#L41) flushes a WAL
  reservation and atomically saves the exclusive batch end in
  [`global/pg_control`](backend/access/transam/xact.lisp#L275) before issuing
  new IDs. [Epoch changes](backend/access/transam/xact-xid.lisp#L20) require
  a drain, freeze and CLOG reset before reuse. This file differs from
  `global/pg_wal_control`, which carries the recovery positions, independent
  checkpoint facts, identities and policy. A KV revision cannot replace either.
* Keep [replay visibility](backend/replication/physical-replay-facts.lisp#L76)
  separate from reserved capacity. In one [reservation test](t/xid-reservation.sh)
  run, 1,005 rollbacks wrote [abort records](backend/access/transam/subxact.lisp#L98)
  for XIDs 3003–4007 without row changes. The standby advanced its next XID
  to 4008. Skipping one unused ID on the primary and checkpointing advanced
  it to 4009. The same reservation covered IDs through 5002 in both cases.
  On C PostgreSQL, `pg_waldump` also showed one [abort](../backend/access/transam/xact.c#L1832)
  per assigned XID. [Redo](../backend/access/transam/xlogrecovery.c#L1916)
  advances the counter past each record's XID.

### Checkpoint, crash and reclamation

1. [Primary checkpoint](backend/storage/wal-recycling.lisp#L7) takes the
   write lock then WAL lock, settles pending page and CLOG work and seals
   staged pages into a batch. It [samples](backend/storage/wal-checkpoint.lisp#L351)
   XID counters and reservation, oldest active XID, next OID, timeline,
   resource and policy facts. Redo points at the checkpoint record **start**.
   Flush that record while retaining the previous checkpoint in control.
2. Apply the spool, clear staged state, drain and sync forks and CLOG, then
   sync `PGDATA`, `base/` and `global/`. Publish the checkpoint **end**, copied
   snapshot and CLOG extent atomically. The home files remain mutable. Reading
   them one by one after CHECKPOINT does not produce a consistent backup.
3. [Recycle](backend/storage/wal-recycling.lisp#L75) only a removable contiguous
   prefix. Keep the segment containing the checkpoint's last byte, including
   at an exact segment end. [Slot policy](backend/replication/logical-retention.lisp#L217),
   source pins, WAL keep settings, active XID and snapshot floors, archive
   readiness, logical continuation and shutdown can all constrain removal.
   Policy can also invalidate lagging owners. A lost pin requires revalidation
   or reseeding. Deletion changes directory state too.
4. [Cold primary startup](backend/tcop/primary-startup.lisp#L55) first owns the
   directory and closes admission. For existing data it loads the pre-redo
   catalog, checks identity and CLOG presence, initializes WAL and transaction
   state, then recovers with knowledge of existing forks. It rechecks state,
   loads slots and the resulting catalog, restores leases and pins, and
   [removes orphan forks](backend/catalog/catalog-storage.lisp#L198) using an
   inventory that includes TOAST. Listing a remote prefix is unsafe for this.
5. [Scanning](backend/storage/wal-scan.lisp#L11) checks segment continuity,
   placement, framing, checksums and the checkpoint against control. Only a
   repairable tail in the last segment whose record **starts at or after** the
   saved durable end can be truncated and synced. Earlier damage or a missing
   required segment is fatal. [Initialization](backend/storage/wal-startup.lisp#L59)
   syncs and adopts complete records beyond that end on the selected history.
6. [Redo](backend/storage/wal-recovery.lisp#L160) applies batches after the
   checkpoint. Prepare the terminal and validate spooled pages **before**
   destructive resets, then apply resets, images and terminal effects in
   order. Discard incomplete work. [Check CLOG extent](backend/storage/wal-recovery.lisp#L625)
   with the later reset exception, restore reservation floors and sync CLOG
   before publishing recovered policy state.

**Nonlocal redo dependency.** A full image can encode a zero gap or compressed
bytes. [Heap claims](backend/storage/wal-heap-claims.lisp) for sparse UPDATE
and DELETE and [compact VACUUM edits](backend/storage/wal-page-image.lisp#L699)
can instead require an exact earlier full image in a completed batch. The
[anchor reader](backend/storage/wal-recovery.lisp#L409) needs a proven scan
boundary, identity, record and batch bounds, integrity and intervening history.
A claim requires its writer's ordinary commit. Compact vacuum needs a
maintenance terminal. Keeping only the latest record per block can leave a
perfectly checksummed log that cannot reconstruct the page.

### Other owners of durable state

* [Base capture](backend/replication/physical-backup-copy.lisp#L31) gates
  mutation, rejects active XIDs or pending wrap, checkpoints, checks resources
  and establishes retention. It copies [selected files](backend/replication/physical-bootstrap.lisp#L59),
  bounds the last segment at the durable end and can derive control without
  source-local metadata. The v3 manifest names checkpoint start/end, identity,
  timeline, file inventory, pin and checksum intent. Preserve required auth
  adjuncts, recovery markers and history, including material outside the
  immutable file list. Local pins, leased copies and temporary export slots
  have different cleanup owners. Release or renew them explicitly.
* A standby [persists complete received records and receive control](backend/replication/physical-store.lisp#L661)
  independently of [terminal apply](backend/replication/physical-replay.lisp#L304).
  Apply syncs state before publishing progress. A
  [restartpoint](backend/replication/physical-restartpoint.lisp#L433)
  seals metadata, catalog and WAL prefix into a generation, then replaces a
  checked pointer as part of receive-store compaction. The generation still
  relies on separately synced relation and CLOG files.
* [Archive recovery](backend/replication/archive-recovery.lisp#L95) selects
  history and bounds replay at a target. [Promotion](backend/replication/physical-promotion-commit.lisp#L486)
  publishes child control with checkpoint and history obligations. Slots,
  retained ranges, rewind stages, reseed journals and archive proofs have
  independent owners. A replacement of `smgr` alone would miss all of these
  paths. See [physical HA](PHYSICAL-HA.md) for the operational boundaries.

### What the C implementation suggests

PostgreSQL's [storage switch](../backend/storage/smgr/smgr.c#L88) dispatches
relation operations to [md.c](../backend/storage/smgr/md.c), including
vectored I/O and optional direct I/O. [FlushBuffer](../backend/storage/buffer/bufmgr.c#L4573)
flushes WAL through the page LSN before writing a permanent buffer.
[Commit](../backend/access/transam/xact.c#L1346),
[checkpoint sync requests](../backend/access/transam/xlog.c#L8401),
[record redo](../backend/access/transam/xlogrecovery.c#L1905) and
[durable rename](../backend/storage/file/fd.c#L786) have their own protocols.
Borrow the separation of concerns and write-ahead rule. Keep pg-lisp's
native batch grammar, packed status file and image catalog. C's storage switch
alone would not cover them.

Useful differential tests are [crash restart](../test/recovery/t/013_crash_restart.pl),
[truncation and free space](../test/recovery/t/008_fsm_truncation.pl),
[recovery targets](../test/recovery/t/003_recovery_targets.pl) and
[slot retention](../test/recovery/t/019_replslot_limit.pl). Compare SQL
outcomes and safety boundaries. Native bytes and checkpoint timing differ.

## Design options

| Candidate | What travels | Who owns the database outcome | First useful result |
| --- | --- | --- | --- |
| Immutable copies on ordered KV or object storage | Backup chunks, WAL, proofs, history and manifest | Existing pg-lisp | Portable restore and independent replay oracle |
| Copy-on-write generations | Changed extents and paths to a new root | pg-lisp plus one checked root publication | Cheap snapshots if churn and retention allow sharing |
| Disaggregated log and page service | Ordered native WAL in, page versions out | One fenced pg-lisp writer, with a durable log service | Read-only historical pages, eventually remote durability |
| Native rows and secondary keys | Logical rows, intent and index mutations | A redesigned transaction and access layer | New database implementation effort |

### Log first, pages on demand

The [2017 Aurora paper, sections 2–4](https://cdn.amazon.science/dc/2b/4ef2b89649f9a393d37d3e042f4e/amazon-aurora-design-considerations-for-high-throughput-cloud-native-relational-databases.pdf) describes a multi-tenant
service that distributes redo by protection group. Its example uses six copies
across three availability zones and four write votes. Storage fills gaps and
coalesces records into pages. It distinguishes a complete volume prefix from a
recoverable consistency point within that prefix. Choose redundancy from our own
failure model. [Neon's separation of WAL quorum, pageserver and
object storage](https://neon.com/docs/introduction/architecture-overview) offers a useful alternative for native
records spanning several objects.

For pg-lisp, **replicate the ordered log before splitting it by page**. A
single batch can contain a B-tree split, heap and VM updates, several XIDs,
catalog chunks and a relation reset. Independent page shards cannot infer
which missing input is still in flight. One sequencer per writable history
also makes gap repair and failure recovery tractable.

```text
fenced compute   ->   replicated native log   ->   validated batch index
   local hits               |                           |
   private writes      durable prefix             page materializers
   snapshots                |                           |
   cache miss   ->   read at eligible cut   <-   immutable bases + edits
```

1. **Append.** Frame by tenant, cluster, writer epoch, history and exact LSN
   range. Detect contradictory duplicates. Advance replicated progress only
   over an unbroken, verified prefix, including explicit record-placement
   gaps. A higher acknowledgment on one shard proves nothing about a hole.
   In a future authoritative service a synchronous commit would require a
   durable prefix through its validated terminal and every required control
   fact. A separate mirror today has no vote.
2. **Index.** Validate complete batches in order. Distribute references by
   fork lifetime and block range with the terminal end, resets, contributors
   and dependency locations. Publish a common read cut only when all shards
   can account for their input through it, including shards with no change.
   Keep the metadata stream ordered with the pages. A slow shard can delay
   serving a cut without invalidating the durable log.
3. **Read.** Choose a completed cut on the requested branch. Start from an
   eligible base, follow the last reset and all applicable images and edits
   through the cut. Check anchor history and native page integrity. A page may
   be older than the cut only with evidence that no later applicable record
   was skipped. Combine it with CLOG, catalog and source transaction state
   for that cut. Apply normal SQL visibility and any local overlays. A
   snapshot is not an LSN.
4. **Checkpoint and collect.** Periodically materialize a new verified base
   with lengths and a complete metadata root. Bound replay depth and rebuild
   time. Retain the old base, required WAL, anchors, history and proofs until
   the new root is durable, recoverable and safe for every reader. A remote
   checkpoint changes which objects must survive. It cannot simply suppress
   pg-lisp's current home-file syncs.
5. **Recover.** Fence the previous writer, establish the common prefix and
   last recoverable boundary under the log protocol, restore control and
   resume from the pinned base. Rebuild disposable indexes from the log.
   Never combine divergent tails by maximum LSN. Changing quorum membership,
   replacing a lost replica and proving the surviving prefix require a real
   replicated-log protocol before this can own commits.

The upside is less duplicate transfer of WAL and home writes and faster compute
replacement. The risk is that much of today's WAL already carries page
images. [P29's 256 integer inserts](OBSERVABILITY.md#following-an-expensive-write)
advanced WAL by 4,258,816 bytes in autocommit and 24,852 in a single transaction.
Replicating the first stream more efficiently cannot give it the second
stream's size. A new log tier pays network replication, materialization, repair and
history storage even for a sparse change. Moving redo off compute only helps
if measured savings cover that work. Partition throughput, cache space,
reconstruction depth, retained bytes and repair bandwidth by tenant. A stalled
experimental consumer has a hard lag limit and must reseed without delaying
commits. A stalled **authoritative** tier has to backpressure or stop writes.

### What djos actually persists

I reviewed the public [djos tree at `fdfccf7fae1b`](https://github.com/jrm-code-project/djos/tree/fdfccf7fae1b268d5a3f1bc8788d2ca2818dbd88)
and its implementation. I did not boot the OS. Several designs coexist.

* **Named segments.** [D137](https://github.com/jrm-code-project/djos/blob/fdfccf7fae1b268d5a3f1bc8788d2ca2818dbd88/docs/SINGLE-LEVEL-STORE.md?plain=1#L158)
  maps persistent bytes at stable addresses outside the moving Lisp heap.
  Directory publication and page persistence differ. FIFO eviction can write
  dirty pages in place. There is no payload journal or payload checksum here.
  An old root alone cannot restore overwritten bytes. Borrow explicit object
  identities and bounded residency. Encode references as IDs and offsets,
  never SBCL addresses, streams or locks.
* **Journaled arena.** The [separate arena](https://github.com/jrm-code-project/djos/blob/fdfccf7fae1b268d5a3f1bc8788d2ca2818dbd88/docs/ORTHOGONAL-PERSISTENCE.md?plain=1#L243)
  tracks writes by faults, stages 4 KiB pages and admits up to 65,536 changed
  pages per generation. [The runtime](https://github.com/jrm-code-project/djos/blob/fdfccf7fae1b268d5a3f1bc8788d2ca2818dbd88/clc-runtime/store.lisp#L283)
  flushes redo, publishes and flushes a pending alternate anchor, then validates
  records during replay, flushes home writes and persists clean anchors before
  reuse. Recovery finishes an interrupted commit before exposing mappings.
  Borrow the explicit pending/clean distinction and space reservation. Preserve
  native 8 KiB page identity and pg-lisp batch boundaries. A second redo log
  below WAL would add another failure and write boundary.
* **LFS.** [Copy-on-write objects and directories](https://github.com/jrm-code-project/djos/blob/fdfccf7fae1b268d5a3f1bc8788d2ca2818dbd88/docs/LFS.md?plain=1#L88)
  lead up to a new root. [The single writer](https://github.com/jrm-code-project/djos/blob/fdfccf7fae1b268d5a3f1bc8788d2ca2818dbd88/clc-runtime/lfs.lisp#L393)
  flushes data, alternates the superblock by sequence, flushes again and only
  then frees replaced extents. This is the closest fit for immutable manifests.
  Our reuse point must also wait for old readers, backups and branches.

A [listener checkpoint](https://github.com/jrm-code-project/djos/blob/fdfccf7fae1b268d5a3f1bc8788d2ca2818dbd88/docs/ORTHOGONAL-PERSISTENCE.md?plain=1#L126)
can resume a saved computation independently of the page commit. Re-running a
continuation can repeat effects. A pg-lisp process must reconstruct caches,
connections, owners and locks under fresh admission from durable data.

The [persistent-object proposal](https://github.com/jrm-code-project/djos/blob/fdfccf7fae1b268d5a3f1bc8788d2ca2818dbd88/docs/SINGLE-LEVEL-STORE-ONE.md?plain=1#L152)
is a draft. It describes card tracking, a nonmoving generation and a ban on
durable references to transient objects. The last rule transfers well to
pg-lisp. Persist an index's owner ID, layout version and extent references,
then rebuild the live catalog indexes and leases. A GC card does not say
which WAL batch owns a change or whether a tuple is visible.

### Ordered KV

Use KV transactions for **storage publication**. Keep the SQL transaction,
tuple identities, lock manager, snapshots, WAL and replication in pg-lisp.
A KV read version selects a consistent manifest or guards a small update.
It cannot tell whether an XID on a shared page committed, whether a savepoint
aborted, or which command is visible to an existing cursor. A long SQL
transaction can pin a generation across many short KV reads without holding a
provider transaction open.

| Store | Useful primitive | Design consequence |
| --- | --- | --- |
| FoundationDB | [Ordered ranges, conflict checking and unknown commit outcomes](https://apple.github.io/foundationdb/developer-guide.html) | Good first distributed experiment. Use ordinary conflict-tracked reads for the head and fence. [Limits](https://apple.github.io/foundationdb/known-limitations.html) include 100,000 bytes per value, 10,000,000 bytes affected per transaction and a roughly five-second transaction window after the first read. A 64 KiB chunk fits with room for framing. A 16 MiB WAL segment needs many values and multiple transactions. |
| TiKV | [Regions replicated by Raft, PD timestamps, Raw and Transactional APIs](https://tikv.org/docs/7.1/reference/architecture/overview/) | Immutable extents fit ordered ranges. Use TxnKV for related keys. Under snapshot isolation, force conflicting publishers and fence rotations to write a shared guard key. Avoid relying on disjoint writes after a predicate read. Batch by region, handle splits and retries. Preserve explicit generations through [MVCC garbage collection](https://docs.pingcap.com/tidb/dev/garbage-collection-overview/). |
| etcd | [Revisioned range reads, conditional transactions and watches](https://etcd.io/docs/v3.6/learning/api/) | Use for small coordination records if already available. [Defaults](https://etcd.io/docs/v3.6/dev-guide/limit/) of 1.5 MiB per request and 2 GiB backend quota argue against data traffic. A [watch](https://etcd.io/docs/v3.6/learning/api_guarantees/) is a hint. Re-read authoritative state after loss or compaction. A lease in etcd cannot atomically fence writes to another service. |

**Physical mapping.** Keep little-endian page bytes intact. Use unambiguous,
length-delimited namespace components and sortable fixed-width big-endian
numeric key fields. Group immutable extents by generation, relation lifetime,
fork and first block. Put lengths, resets and tombstones in the manifest.
Use a start-inclusive, end-exclusive range for scans. Resume strictly after
the last returned key on the same pinned generation. A missing chunk inside
the declared range is an error. For WAL, include ancestry, exact start/end and
proof identity. Keep large payloads away from a single hot publication key.

**Why a row mapping costs so much more.**

| Structure | What a physical mapping preserves | What a logical KV mapping has to solve |
| --- | --- | --- |
| Heap and MVCC | Tuple headers, block/offset TIDs and version chains | Stable row/version references through updates, lock waits, visibility, vacuum, freeze, reuse and partition moves |
| [B-tree](backend/access/btree/btinsert.lisp#L273) | Split order, siblings, duplicate TIDs, [covering tuples](backend/access/btree/btreturn.lisp) and VM fallback | Operator-class ordering including nulls, collation and direction, uniqueness conflicts, reverse cursors and atomic INCLUDE changes |
| [GIN](backend/access/gin/ginget.lisp#L17) | Posting pages, token lookup and candidate rechecks | Avoid a hot key for frequent JSONB keys or trigrams, chunk and merge postings, preserve pending changes, vacuum and lossy rechecks |
| [BRIN](backend/access/brin/brin.lisp#L116) | Summaries over consecutive heap blocks | Define physical locality under key reordering. Desummarization, concurrent growth and missing summaries must never exclude matching rows |
| [TOAST](backend/executor/exec_toast.lisp) | External pointer, separate heap and index, ordered chunks | Reassemble large values across provider transactions, keep old chunks for visible versions and retire them with their owner |

Treating one provider transaction as one SQL transaction would also create
two commit decisions if native WAL remains authoritative. Dropping WAL instead
would require replacing PITR, replication, logical decoding and failover
semantics. A row-based engine deserves its own project.

**Latency budget.** At an illustrative 0.5 ms round trip, 1,024 serialized
8 KiB misses cost 512 ms in network waits alone. Sixty-four requests for
16 adjacent pages each cost 32 ms if serialized, or four waves and 2 ms at
16-way concurrency in the ideal case. That still transfers 8 MiB, about
6.7 ms at 10 Gbit/s before overhead. The 128 KiB range here can contain
multiple KV values. Independent scans can prefetch. A dependent three-page
tree walk still owes three round trips with cold upper levels. Cache roots,
batch heap probes and posting reads, cap outstanding bytes and measure hot
and cold paths separately.

## Proposed interface

### A recovery image store first

Start with a separate program. Pass it the **completed target** from the
existing backup machinery and closed archive objects. Keep the current
checkpoint pause local. No upload, user callback or network retry belongs in
the quiesced copy. Return exact files via the existing verifier and
`restore_command` before trying to share any running server state.

Use CLOS for a few coarse operations in the helper. Represent immutable
descriptions and receipts with typed `defstruct` slots, read-only accessors
and private copies of mutable byte vectors. Define conditions for failures
where the next safe action differs. The following is an API sketch. It has
no generic `open`, seekable stream, mutable block write or SQL transaction.

```text
pin-root(store, scope, selector, deadline)             -> pin, manifest
read-chunks(store, pin, ordered-ranges, budget)        -> verified owned bytes
stage-chunks(store, attempt, immutable-parts, budget)  -> durable part receipts
publish-root(store, attempt, expected-head, manifest)  -> publication receipt
resolve-publication(store, scope, operation-id)        -> receipt or status
release-pin(store, pin)                               -> released
```

* **Identity.** Scope binds tenant, cluster/system identity, format, branch
  and ancestry. A head carries writer epoch, nonreused generation and root
  digest. An attempt binds scope, epoch, parent generation, unique operation
  ID and intended content. Store immutable chunks under unique staging IDs.
  Duplicate puts must be byte-identical. Use a distinct durable fence, never
  the address of `*wal-storage-incarnation*` or a connection's current lease.
* **Manifest.** Preserve exact native bytes including empty files, lengths,
  types, integrity, fork inventory and required adjuncts. Bind the base to its
  checkpoint start/end, control, catalog, CLOG extent, XID reservation, timeline
  history and policy. Describe each available WAL interval, proof, permissible
  rotation gap and last complete batch. Keep the base's original control
  unchanged when adding archived WAL. Verify overlaps and derive these
  facts from native encodings. Reject disagreement. Large inventories can form a
  tree of immutable, checked nodes under one small root.
* **Publish.** Authorize a writer by advancing a persistent epoch at the
  authority that tests publication. Protect staging against collection.
  Verify the complete manifest and receipts, including availability within
  the declared failure model. Atomically compare scope, current fence,
  expected head and operation identity, then install the root pointer **and**
  outcome record. The small transaction is the publication point. Irreversible
  writes to shared mutable files before this check would defeat fencing.
* **Read and retire.** Select the root and register its pin atomically against
  retirement. One pin covers every range, including retries. Renew with a
  bound or fail closed before expiry. Order results by requested range.
  Release idempotently on every exit. Mark
  retired roots unreachable to new pins, drain old pins and in-flight reads,
  and collect only objects unreachable from *all* live roots, staging attempts,
  branch ancestors, backups and recovery dependencies. Revalidate eligibility
  against concurrent publication before deletion. Age or a bucket listing
  alone is insufficient.

**Local install has its own commit point.** Start with a new, private,
disposable staging tree. On interruption discard it and rebuild from the
pinned manifest. Never start from a partial tree. For a durable restore,
verify all files, permissions, native proofs and recovery markers. Sync the
files and directories bottom up, publish the complete directory under a
fresh name on the same filesystem with no replacement, and sync its parent
before reporting installation. After an uncertain rename or sync, inspect
the exact generation under ownership before retrying. Keep the remote pin
until the handoff is settled. Native recovery and its admission checks still
have to succeed before the new server can serve SQL.

| Condition or crash | Safe behavior |
| --- | --- |
| Partial upload, retryable read, cancelled transfer | No published change. Bound retries, time and bytes. Reuse an attempt only for the same content and valid epoch. |
| Stale fence, changed head, lost source pin or expired reader | Reject the stale operation. Reopen an authorized cut or reseed. Reject a late completion even if it carries valid bytes. |
| Timeout after sending publication | Signal `publication-unknown`. Resolve the same operation at the authority, even after later heads. Matching receipt means success. Absence can mean in flight. Retry only the identical conditional operation or fence it before declaring failure. Retain receipts through the retry horizon. |
| Wrong lineage, missing declared object, conflicting duplicate, short page, invalid proof or checksum | Signal `invalid-storage-image`. Refuse publication or startup. Do not invent zeroes, fall back to another generation or roll back an acknowledged head. |
| Loss of required durability | A copy worker reports failure and preserves its last verified cut. An authoritative writer stops acknowledgment and fences service until recovery establishes a safe prefix. |

An object bucket plus a transactional metadata store can implement this only
if referenced bytes are durable, immutable, readable by the required consumers
and protected from premature deletion. The head and fence need one atomic
authority. Do not infer publication by listing a prefix. Keep authentication
adjuncts and catalogs private, scope credentials and quotas by tenant, and
validate names, lengths and object kinds before allocating or creating files.
Use an authenticated manifest and trusted restore source. Native corruption
checks alone do not authenticate a publisher.

### A later page and log interface

Allow a separate **read-only** `read-pages-at(pin, cut, requests, budget)`
only after proving reconstruction. Each request includes relation lifetime,
fork generation and block. Each reply includes the validated cut, page
identity, length and evidence of coverage through that cut. Distinguish an
absent optional fork, a block beyond EOF and missing required data. Replay
truncate, replacement and drop as versioned events. An old block 0 must never
resurface after a reset even under the same relfilenode.

A live miss would have to copy identity and version under local protection,
release short-lived locks, fetch into owned scratch, then recheck incarnation,
entry, version, dirty overlay, length and visibility before cache admission.
Drop stale responses. Preserve the [lock order](LOCKING.md). If a caller must
hold a writer, WAL, catalog, CLOG or fork mutex, prefetch outside it or leave
that path local. Budget cancellation and lease hold time too. Never insert an
RPC inside `smgr-write` or the existing WAL publication fence.

An authoritative log would additionally need idempotent `append-range`,
`flush-through` and `recover-prefix` with epoch fencing and proof of
contiguity. Plan a separate admission and completion queue before attempting
this. Resolve failures under the same writer identity and validate completion
before releasing CLOG or page debt. There must be **one** definition of
durability across restart, standby, PITR, archive and promotion. An asynchronous
dual write leaves two possible answers after loss of compute.

**Default cost.** The helper design adds no call, branch, allocation or
thread to the default path. Running an export still costs the normal backup
pause, retention and shared resource use. If a later experiment needs live
hooks, build a separate opt-in system. Keep ordinary definitions direct and
select the implementation at build time. Check generated code and allocations
on hot paths and require paired end-to-end measurements before merging.

## Experiments and exit criteria

| Step | Deliverable | Proceed only when |
| --- | --- | --- |
| 1. Immutable restore | External packer for a **finished** base and closed WAL. Reference directory store, then ordered KV. Recover a local standby with native verification. | Match SQL, indexes, TOAST, status, catalog, lengths, timeline and target across restart and promotion. Reject missing or mixed inputs and wrong proofs. Crash on each side of local sync, rename and parent sync. |
| 2. Publishing generations | Two competing helpers, a transactional head and pins. Stage immutable extents, deduplicate within a tenant only if useful. | Crash before and after each durability step, drop replies and delay older writers through failover. Exactly one winner. A pinned old image restores throughout collection. Unreferenced data can be reclaimed after reconciliation. |
| 3. Shadow WAL | Consume a retained native stream into a bounded side store. Validate at batch ends. Keep the primary authoritative and exclude the shadow from synchronous acknowledgment. | Reordering, duplicates, holes, a partial final batch and a lost pin never advance the promised cut incorrectly. A stalled tenant cannot fill primary storage or starve a second tenant. Compare with PITR from the same base. |
| 4. Historical page service | Read-only reconstruction for heap and VM first, then B-tree, GIN, BRIN and TOAST. Include compact edits, reset/recreate and timeline forks. | Match a fresh native replay at sampled boundaries, including unchanged pages and lengths. Bound bytes, replay depth and tail latency. Demonstrate rebuild after losing every derived index. |
| 5. Separate writer experiment | Only if the above buys enough, prototype a single fenced writer with quorum WAL, a remote recovery root and a disposable local cache. | Lose compute after acknowledgment, partition the old writer and fail a storage member during repair. Prove acknowledged durability, single-writer exclusion, PITR, failover and safe reclamation on real persistent media before considering adoption. |

Start the fault matrix with [WAL cuts](t/wal-crash-recovery.sh),
[checkpoint copies](t/checkpoint-snapshot.sh), [idle flush failures](t/wal-writer-idle.py),
[base backup](t/physical-bootstrap.sh), [standby replay](t/physical-replay.sh)
and [PITR](t/pitr.py). Add stale generations, cross-tenant address collisions,
pin expiry during a range read, delayed replies after truncate and a crash
between publishing a root and recording local progress. Use the existing
C tests as SQL references. Include native-only expectations explicitly.

For every phase, report backup pause, recovery time and recoverable lag,
bytes per committed transaction at **each** hop, retained bytes per pinned
root, cache hit rate, replay depth, requests per miss, queue depth and
p50/p95/p99 commit and cold-read latency. Compare paired runs against untouched
POSIX and C PostgreSQL with the same durability policy, workload and cache
temperature. Track CPU, allocations, ready and peak RSS and growth from ready.
Use autocommit and grouped inserts, sparse changes, scans larger than the clean
cache, index lookups, TOAST and skewed multi-tenant load. Keep independent
data types and distributions as holdouts. Reject default-path regressions.

**Next decision.** Build step 1 with a bounded local staging area and
FoundationDB if a distributed trial is warranted. If a standalone restore
service solves the deployment problem, stop there. Pursue remote page reads
only where cold-start or storage sharing pays for them. Revisit write
authority only with a measured advantage and a specified failure model.
