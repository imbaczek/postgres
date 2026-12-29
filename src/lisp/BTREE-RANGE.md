# Restarting a bounded B-tree read

This is the P16.5 traversal contract for the P03 range iterator.
The baseline is P16.4. No page, posting, WAL or key format changes.

## Admission

Narrow the measured simple-query wire SELECT, at a registered MVCC
snapshot on a primary with normal table admission. Select the execution
explicitly in `exec-select`. A portal with a zero fetch count is
insufficient evidence. At execution time confirm a single top-level
index domain and exactly one ordinary physical range scan. Pass the
admitted scan identity to the iterator constructor. Require a single direct
column projection, optionally a plain constant LIMIT,
and only a simple, fully enforced integer filter on that scan. Confirm
that the admitted range still supplies the requested order and direction.
Inspect the actual tree down to the base scan. A sort, top-N, rescan or
other operator outside this pattern disqualifies the whole path.
In particular, `select-scan-order-request` retains a sort for OFFSET.
Use `index-range-enforces-integer-filter-p` for the filter proof and check
the remaining plan shape separately. Require plain integer key columns
and no expressions or partial predicate. Reject nested consumers, CTEs,
routines, writer reentry and any other active leases, scans or groups. Hold
table admission and the same registered snapshot throughout.

Both directions use P03's original encoded endpoints. The ordered
workload reads a composite (tenant, id) index with a tenant equality
and a descending id interval. Keep the existing implementation for
other plans, including equality, DML, extended execution and suspension.
Keep the existing LIMIT accounting, live heap slot, visibility and
residual tests. In particular a candidate is never proof of a visible row.

## One owner

A sole outer lease group lends the first one-shot read lease. Install
cleanup around this execution before any lease can be replaced. Only
this scope can refresh the single node's token. During traversal the
normal group, current thread lease list and scan registration all refer
to the same held token. While draining a private slice, remove the
scan from the registered list and release the lease. The group now
contains a released token. There is no branch path to traverse and no
stale cursor for detachment to clone. A detached active scan continues
from its existing sealed spool in preference to any restart. Keep the
generic ownership checks.

To refill, create a fresh token for the same lock state under local
cleanup before acquisition. The existing acquire operation honors
queued writers. Keep a new or waiting token private. Transfer the
held token to the scope's sole group pair and local thread list with
interrupts masked. Local cleanup releases the token unless ownership
transferred. Restore scan registration after opening or validating the path.
Allow cancellation while waiting and release the current token on
every scope exit, including an interrupted acquisition. Close the
scan before releasing the replacement. Restore the original released
pair before unwinding the local thread list. The outer finalizer can
release its original token idempotently. Never reacquire a released
lease, overwrite an outer scope's list or retain an unregistered
reader credit across an exit.

## A provable cut in scan order

1. While holding a read lease, the ordinary cursor descends to a
   qualifying leaf and copies it into private storage. Use the same
   bounded leaf reader, including its posting position. No shared or
   borrowed page is writable. Check each new frame that yields a TID at
   most once, using frame identity. Reuse scratch bytes between leaves.
   The first scalar pull consumes one TID. Allow packed lookahead
   only after the cut decision, on the clipped prefix or a leaf
   retained under its lease. The buffer drains before advancing to
   the next frame, which the ordinary scalar cursor enters.
2. On a checked interval containing at least two eligible slots, read
   the complete logical key K of the final slot in traversal order.
   Check the extent and key shape of that slot and its immediate
   predecessor using the existing leaf probes. Require both keys to
   be plain and their comparison strictly ordered in the scan direction.
   Preserve the full encoded K, including all key columns. Require K
   to be an untouched slot at or beyond the next unread slot in scan
   order. There can be no posting in progress for K. If the first TID
   entered a posting, its remaining bytes precede the next slot even
   though the frame has advanced. Drain the entire posting before a
   later K. If there is no such later slot, keep the lease. A hole at
   either probe, an undecidable comparison, a single key or an equal
   pair also keeps the lease for this leaf. Continue the original
   traversal and try again at a later leaf.
3. Given a strict cut, the last slot is the first occurrence of K in
   this traversal. Detach ancestors and limit the private frame to
   the slots before K, ending at slot(K) minus the scan step. Drain
   those slots with no read credit, using ordinary scalar or packed
   decoding. All TIDs of a posting in that prefix belong to the same
   slice. Draining and termination follow physical candidates, even
   when the heap rejects every TID.
   LIMIT, cancellation and errors discard the unread slice without
   fetching a suffix, materializing a duplicate run or opening a new
   path. The slice never aliases the next leaf scratch owner.
4. Only on demand after the private frame and packed cache drain,
   reacquire the single index in order. Unless the entire saved path
   is provably current, discard it and descend from the current root
   at K inclusive. Forward
   replaces the lower bound and retains the original upper bound.
   Reverse replaces the upper bound and retains the original lower
   bound. A newly empty interval is EOF. Repeat.

A monotone leaf sequence and the strict cut exclude every consumed key
from a restarted scan. The first unconsumed key remains inclusive even
across equal separators and split posting runs. Neither tuple order
within an equal key nor the presence of the old delimiter after vacuum
is required. Each release consumes at least one key distinct from K.
Do not increment an encoded prefix, count equal keys, or trust an old
block number after a writer. A split can replace the root while paused.

[C B-tree scans](../backend/access/nbtree/README#L87) remember the old
sibling link while processing private TIDs. This tree has no sibling
links. The inclusive descent replaces that step. Following the
[MVCC interlock](../backend/access/nbtree/README#L443), VACUUM cannot
remove an entry for a snapshot-visible tuple. A dead, recycled TID
can be absent or reference an insertion invisible to this snapshot.
The heap live-slot and per-tuple MVCC tests still run on buffered TIDs.
An [index-only scan](LOCKING.md#index-only-visibility) can use a leaf
value only while the original descent still owns its position under
the same read lease. A later descent cannot certify a detached TID.

## Reusing an unchanged path

Rebuilding the frames and child lists at every leaf increased CPU
and allocation in the million-row workload. Under the original shared
lease, before the first descent, request one clean token from
`btree-new-branch-cache`. Only with that token can the puller retain
the private ancestor stack across a cut.
The active cursor can see only the clipped leaf. No shared cache
receives a cursor or a mutable page.

After acquiring a fresh lease, require `btree-branch-cache-current-p`.
It rechecks the shared lock state, WAL clean token, home page generation,
store and stream identities, data directory and checksum mode. It also
excludes private batches, pending publication, replacement, deferred
ownership and recovery. A split counter alone would miss ordinary
changes, rollback and publication after the writer exits. A writable
explicit transaction cannot get the token.

On success the saved frame must point to slot(K) with no posting left.
Add one scan step to the clipped end, restore the path, mark that
leaf already checked, then read K under the fresh lease. If the proof
was unavailable or fails even once, use root descent for every remaining
refill. Never issue a new token over frames that predate it. Even a
concurrent write to an unrelated table can invalidate the proof.

## Refills that queued behind writers

The first eligible cut always yields. Each refill makes a new request
in the [tree's admission queue](LOCKING.md#b-tree-lease-admission).
Writers already in line can delay each refill. When acquisition enters
the condition wait, hold the fresh lease for 15 new leaf frames that
deliver candidates.
Try the cut on the sixteenth such frame. Empty leaves do not count.
A restored leaf is already checked. A new descent counts its first
productive leaf even if it contains only the reserved slot. Each
uncontended refill returns to checking every new productive leaf.

This changes only the choice to cut. Continue to pull on demand,
including LIMIT and cancellation, through the ordinary held cursor.
Retain one private leaf and the current path. A release always uses
the same strict boundary check. Once a refill queues, it waits behind
earlier writers and takes its turn before later writers. Grouping
productive leaves limits the frequency of repeated waits. Neither
rule bounds elapsed time, the number of pages visited, a duplicate
run or a stalled client.

## Gates

- Differential ordered bags against sorted heap and C. Exercise
  both directions, open and closed bounds, NULLs, duplicates across
  children and postings, root growth, empty leaves, invisible tuples,
  rejection and LIMIT. Test early stop before an unused refill.
- Keep the original probe of the initial lease. Add a second pause
  after consuming real TIDs in a private slice, using the actual
  simple-query wire path. Count actual pulls and restarts separately
  from EXPLAIN ANALYZE. Check the complete ordered plan and inspect
  reader credits. Count path reuse on clean refills, an unrelated commit
  between leases and an explicit transaction with private writes.
  Finish a same-tree writer and commit a split before releasing the
  reader. Include changes on both sides of K, concurrent
  DELETE, UPDATE, VACUUM and reuse of a previously dead slot. Require the
  original snapshot's exact rows, then verify the new view. Exercise
  cancellation within a private slice, while queued behind an INSERT
  and on the first TID after a successful wait. Check ownership cleanup
  and subsequent reads and writes. Force a wait both with and without
  a tree change. Check the number of cuts skipped on each path and
  require another release before the scan completes.
  Let concurrent index removal mark the index invalid. Require the
  live reader to block physical removal until it finishes.
- Retain the old equality waiter and suspended portal tests. Run
  native contention, restart, DDL and recovery coverage. Measure the
  existing P03 workload, parent and child writer waits, memory,
  allocation, CPU and visibility work separately from lock tracing.
