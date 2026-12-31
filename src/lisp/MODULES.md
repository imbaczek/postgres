# Finding your way around the backend

Start with the change you want to make. A SQL operation can involve a
parser rule, a physical plan, a long-lived portal and a page visit. The
owner of a resource is usually the best place to put its invariant.

[Build order](pg.asd) · [Locking](LOCKING.md) · [Tests](README.md#testing) · [P33 measurements](BENCHMARKING-refactor.md)

## Follow a SELECT

| Question | Where to start | What belongs there |
| --- | --- | --- |
| Which expressions can supply an index bound? | [Scan keys](backend/executor/exec_scan_keys.lisp) and [index paths](backend/executor/exec_index_paths.lisp) | Compare key types, recognize usable comparisons and construct candidate paths. |
| Is the scan covering? | [Column demand](backend/executor/exec_scan_demand.lisp) | Account for the columns needed by the consumer and the residual filter. |
| Which path wins? | [Scan costs](backend/executor/exec_scan_cost.lisp) and [selection](backend/executor/exec_scan_paths.lisp) | Price the alternatives, consider required order and select a path. [Plan nodes](backend/executor/exec_plan_nodes.lisp) describe the result and how to walk it. |
| Who asks for the next row? | [Plan dispatch](backend/executor/exec_cursor.lisp) | Follow the constructor for the node in question, e.g. [join](backend/executor/exec_cursor_join.lisp), [sort](backend/executor/exec_cursor_sort.lisp) or [aggregation](backend/executor/exec_cursor_aggregate.lisp). |
| Who owns the page? | [Push scans](backend/executor/exec_scan.lisp), [pull scans](backend/executor/exec_scan_iterator.lisp) and [index iterators](backend/executor/exec_index_iterator.lisp) | A callback can borrow data for a visit. A suspended portal needs an owner that can resume or release it. |
| Where does a row become bytes? | [Destination](backend/tcop/dest.lisp) and [wire output](backend/libpq/pqcomm.lisp) | Encode the result for the selected format. The [portal](backend/tcop/portal-owner.lisp) manages execution state across frontend messages. |

For a wrong row from an index-only scan, follow both paths into
[index-only visibility](backend/executor/exec_index_only.lisp).
`with-visible-index-heap-item` shares heap pinning, bounds and visibility
checks on a miss. Each caller retains responsibility for its page handle.
A visibility proof is useful only while the underlying observation remains
current. See [the visibility rules](LOCKING.md#index-only-visibility).

For a failure on the second fetch, check the [index lease](backend/executor/exec_index_scan.lisp)
before the B-tree search. A parameter expression can run another query
and detach the current scan. `with-select-btree-cursor` evaluates the key
once, handles a null key and restores lease coverage before opening a
synchronous cursor. A suspended [TID iterator](backend/executor/exec_index_iterator.lisp)
can switch to private replay. Its cursor position and direction must
survive that switch.

A [shared CTE](backend/executor/exec_cte.lisp) has one producer and
independent reader positions. The producer restores the same execution
context at open and on each pull. Its cached input can outlive a reader's
lease group. A cache owner closes that input even if a reader stops early.

## Follow an index build

1. [CREATE INDEX](backend/executor/exec_table_index.lisp) resolves the
   target, reserves storage and publishes the finished index.
   [Definition analysis](backend/executor/exec_index_definition.lisp)
   checks expressions and attributes. A [concurrent build](backend/executor/exec_concurrent_index.lisp)
   has its own admission, validation and publication stages.
2. [Build dispatch](backend/executor/exec_index_build.lisp) chooses the
   access method. [Build scans](backend/executor/exec_index_build_scan.lisp)
   turn visible rows into keys and TIDs. [Sorting](backend/executor/exec_index_build_sort.lisp)
   accounts for work memory and owns temporary runs.
3. [B-tree construction](backend/access/btree/btbuild.lisp) packs the
   detached tree. Live writes use [insertion and splits](backend/access/btree/btinsert.lisp)
   or [batch insertion](backend/access/btree/btbatch.lisp). Page layout
   and metadata live in [btree.lisp](backend/access/btree/btree.lisp).
4. [Search](backend/access/btree/btsearch.lisp) compares bounds.
   [Equality](backend/access/btree/btequal.lisp) and [range](backend/access/btree/btscan.lisp)
   cursors save different traversal state. [Leases](backend/access/btree/btlease.lisp)
   regulate access to both.

[VACUUM](backend/access/btree/btvacuum.lisp) checks an index mutation
counter around each optimistic pass. It expects the counter to advance by its own writes.
An insert into an existing leaf can force another pass even when the file
has exactly the same number of blocks. After bounded retries VACUUM takes
the index write lock for the final scan. The [no-split test](t/rove/vacuum-tests.lisp)
and the [split test](t/unit-tests/vacuum-tests.lisp) exercise both cases.

## Cross a subsystem boundary

The PG system uses serial ASDF components. Several directories appear at
more than one point in the load order. Read the component path and its
neighbors in [pg.asd](pg.asd) before adding a dependency. A cold compile
detects dependencies that definitions left in a live image can hide.

* **Names and types.** [Native procedure metadata](backend/catalog/pg-proc-metadata.lisp)
  and [descriptions](backend/catalog/pg-description.lisp) can be consulted
  before SQL analysis. Reusable value operations live in
  [utils/adt](backend/utils/adt/). The [executor](backend/executor/exec_expr.lisp)
  supplies a row environment and [routine lookup](backend/executor/exec_expr_calls.lisp).
  A [live statistics view](backend/catalog/pg-stat-rows.lisp) needs the
  running backend, so it loads later than its [descriptor](backend/catalog/pg-system-relations.lisp).
* **Connection exit.** The [connection handler](backend/tcop/connection.lisp)
  owns the socket until the last flush and unregisters the backend before
  releasing its connection slot. The [reload gate](backend/tcop/live-operation.lisp)
  controls when state may be retired. During fast shutdown, the
  [postmaster](backend/postmaster/postmaster.lisp) can take over an
  abandoned transaction. See [shutdown during reload](LOCKING.md#shutdown-during-reload).
* **Transactions and maintenance.** [XID reservation](backend/access/transam/xid-reservation.lisp)
  and running transactions precede [identity assignment](backend/access/transam/xact-identity.lisp).
  [Statement snapshots](backend/access/transam/xact-snapshot.lisp)
  precede relation admission. [Change counts](backend/access/transam/xact-maintenance.lisp)
  belong to the transaction. [Maintenance policy](backend/postmaster/autovacuum.lisp)
  consumes published statistics. The [scheduler](backend/postmaster/maintenance-scheduler.lisp)
  dispatches work after the execution functions are available.
* **Heap and WAL.** [Tuple framing](backend/access/heap/heap_varlena.lisp)
  describes stored bytes. The [TOAST executor](backend/executor/exec_toast.lisp)
  coordinates external values with the main tuple. [Page geometry](backend/storage/bufpage.lisp)
  and [heap item walks](backend/access/heap/heapam.lisp) centralize bounds
  checks. A [page image](backend/storage/wal-page-image.lisp), a
  [publication](backend/storage/wal-page-publication.lisp) and a
  [durable commit](backend/storage/wal-transaction-publication.lisp)
  have different lifetimes. See [the storage map](STORAGE-BACKENDS.md)
  before changing any of them.
* **Temporary data.** Executor spill and WAL spools share
  [file ownership and quota](backend/storage/temp-owner.lisp) and
  [cleanup](backend/storage/temp-cleanup.lisp). A row's spill encoding
  belongs to the [row codec](backend/executor/exec_spill_values.lisp).
  WAL validates its own [event frames](backend/storage/event-spool-reader.lisp).
* **Replication.** The [frontend client](backend/libpq/client-core.lisp)
  owns protocol I/O. [Logical replication](LOGICAL-REPLICATION.md) supplies
  transaction and acknowledgment policy. The [WAL scanner](backend/storage/wal-scan.lisp)
  owns local framing and tail repair. [Recovery](backend/storage/wal-recovery.lisp)
  decides when to apply and sync a complete batch.

## Choose a function or a macro

Prefer a function for one data transformation.
[fill-project-set-attempt](backend/executor/exec_projection.lisp) advances
set-valued targets in order and also handles the last, empty attempt.
Sorted input supplies cached scalars and origins. Both callers can keep
their own row lifetimes. For bindings used only in one function, the
inline local function in `make-cte-producer-state` makes every captured
variable visible to the compiler and to source tools.

Use a macro when it defines the scope of a caller's code.

* [with-sql-iterator-row-context](backend/executor/exec_cursor_rows.lisp)
  binds row origins and presence and isolates nested TOAST requests.
* [with-aggregate-transition-states](backend/executor/exec_aggregate.lisp)
  closes transitions before releasing their temporary files, including
  on a nonlocal exit.
* [with-reseed-directories](backend/replication/physical-reseed-install-namespace.lisp)
  retains a private list of owned descriptors. Mutating a returned
  observation cannot change which descriptors cleanup will close.

Keep the hot loop small enough to test on its own. In
[radix-sort-index-byte](backend/executor/exec_index_build_sort.hot.lisp)
the caller supplies the bucket workspaces. In
[compact-window-prefix-end](backend/executor/exec_sort_index.hot.lisp)
the caller supplies a validated permutation and packed keys.
[Allocation tests](t/rove/hot-path-tests.lisp) discover every
`*.hot.lisp` definition. Add preallocated examples for each branch
and a boundary case. Measure the SQL operation too, including any
allocations moved into setup.

## Changing a boundary

1. Locate the corresponding behavior in the [C executor](../backend/executor/),
   [access methods](../backend/access/) or [transaction code](../backend/access/transam/).
   Test one ordinary case and one case that changes ownership, such as a
   rescan, a rejected catalog change, a cancellation or a restart.
2. Start a fresh SBCL process when switching across this refactor.
   Renamed specials, changed structure layouts and removed definitions
   can leave old and new state in a long-lived development image.
   Within a revision, use the live image to explore the change.
3. Build from a fresh cache, run the [relevant suites](README.md#testing)
   and compare the same work in alternating old and new processes.
   [The P33 report](BENCHMARKING-refactor.md) separates startup,
   execution and recovery costs.
