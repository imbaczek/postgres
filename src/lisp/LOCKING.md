# Relation, page and publication ownership

[Concurrency work](TODO-concurrency.md) · [Storage notes](TODO-performance.md)

## Starting invariants

The tables below describe `62fc2f9ec22`, including automatic maintenance
and the catalog and visibility changes since the original proposal.
The table labels retain the file names at the time of the audit. Links
lead into the current tree. Some rows now span several modules. For
example, the former scalar evaluator's catalog checks live in
[SQL system functions](backend/utils/adt/sql-system.lisp) and its routine
cache in [call execution](backend/executor/exec_expr_calls.lisp).
Changes to each boundary belong in the [milestone record](TODO-concurrency.md).

| Resource | What ownership guarantees | Acquisition and handoff |
|---|---|---|
| Relation lifetime | Registration blocks incompatible DDL and prevents a file being replaced under a scan. | Resolve the complete set, register, then recheck descriptor identity under write exclusion. Maintenance also checks the definition revision. On a stale identity the caller can retry admission, skip maintenance or report a stale relation. |
| Index traversal | The shared read lease keeps a search path valid across pulls. A writer can change the root, split or recycle a page. | Order distinct index nodes by increasing relfilenode. Obtain leases before the write mutex. Never wait for one under that mutex or upgrade a read lease. A stopped waiter removes its credit. |
| Write exclusion | Serializes legacy read/modify/write, catalog validation, conflict ownership and publication membership. Also participates in checkpoint and snapshot barriers. | Take before catalog, WAL or storage. Drop before retrying relation admission, acquiring a new index lease or waiting for a conflicting XID. A read-only catalog scope preserves the weak token. |
| Catalog | Protects edits, reservations and the durable install or rollback of the current definition. | Take after write exclusion. A startup lookup alone drops catalog before entering its create path. Publication can enter WAL and storage. |
| WAL | Serializes visible page choices, logical extent, spill, dirty and queued maps, contributor sets, terminal records and CLOG completion. | Enter after any required write and catalog locks. An outer page batch already holds WAL. Snapshot capture settles the queue under WAL before acquiring the XID mutex. WAL can enter storage. |
| Shared streams | A stream's position, read window and length belong to a single file. | Initially one storage mutex protects all files, cache state and I/O. Never call back into WAL while holding a storage mutex. |
| Cache membership | A clean hit must still name the same page. Replacing a slot invalidates cached metadata and scratch readers. | The storage mutex orders cache edits and registered borrows. `buf-shared-clean-hit` reads immutable directory entries without it after validating the WAL token, directory and incarnation. Borrow accounting permits readers to retain immutable bytes past eviction. Release the handle on all exits, before recycling its vector. |
| Page content | A borrowed vector stays immutable. No caller may publish a mutable alias of another transaction's queued image. | Initially write exclusion or an index lease spans the edit. The WAL batch publishes complete replacements and merges contributor sets, including marker zero. Physical file length alone cannot choose the next block. |

These are partial orders. Primary snapshots can enter WAL without the write
or catalog mutex, settle queued writes through storage and then take XID.
The masks around WAL publication must cover cleanup through
mutex release. A nonlocal exit after irreversible publication has begun
poisons the store. A preflight error can still be retried.

PostgreSQL distinguishes [pins and content locks](../backend/storage/buffer/README)
and [locks the next buffer during traversal](../backend/access/nbtree/nbtsearch.c#L213).
This tree lacks the sibling links needed to repair a cursor after a split.
The coarse lease therefore remains the traversal guarantee. C's
[GetSnapshotData](../backend/storage/ipc/procarray.c#L2178) inspects the process
array. Our [snapshot capture](backend/access/transam/xact-snapshot-export.lisp)
also settles pending WAL publications before inspecting active transactions.

## Write, catalog and storage callers

The starting tree has 272 explicit sites in 229 forms across 58 modules.
Each group gives the acquisition sequence in source order. Repetitions
can occur in different branches or phases of a function. They do not
imply simultaneous ownership. Names refer to the direct caller, including
macros binding ownership for their users.

| Key | Sites | Meaning |
|---|---:|---|
| W | 179 | Enter `with-write-lock` and revoke the catalog read token. |
| C | 50 | Enter `with-write-catalog-locks`, taking write then catalog. |
| I | 12 | Use `with-write-lock-if-needed`, reusing current ownership when held. |
| R | 8 | Inspect under `with-catalog-read-lock`, using the write mutex and preserving the token. |
| L | 1 | Acquire the catalog mutex alone at startup. |
| S | 22 | Take the storage mutex around shared streams or cache state. |

| Module | Protected state and ordering | Direct callers |
|---|---|---|
| [access/heap/heapam](backend/access/heap/heapam.lisp) | Heap rewrite ownership, page edits, CTID changes, tuple claims and savepoint restoration. Relation admission comes first. Release before waiting on a conflicting XID. | **W** `call-with-heap-rewrite-writer`, `heapam-delete-page-candidates`, `heapam-set-ctid`, `undo-heap-to-savepoint`, `heapam-delete-tid` |
| [access/transam/xact-snapshot-export](backend/access/transam/xact-snapshot-export.lisp) | Snapshot export, consistent slot creation and the live writer barrier. WAL precedes snapshot and XID state. | **W** `%create-standard-logical-slot`, `%create-exported-logical-snapshot-slot`, `%call-with-exported-snapshot` |
| [access/transam/xact](backend/access/transam/xact.lisp) | Relation invalidation as a backend accepts committed catalog changes. | **W** `accept-relation-catalog-changes` |
| [access/vacuum/vacuumlazy](backend/access/vacuum/vacuumlazy.lisp) | Recheck and install the heap proposal and map edits. The maintenance gate remains held. Index removal has separate WAL boundaries. | **W** `try-vacuum-page-publication` |
| [catalog/catalog-codec](backend/catalog/catalog-codec.lisp) | Role descriptors and membership edges at staging and publication. | **C** `stage-role-membership-change`, `stage-catalog-role-change`, `commit-catalog-role-changes` |
| [catalog/catalog-sequence-publication](backend/catalog/catalog-sequence-publication.lisp) | Sequence values and the matching WAL image. | **W** `sequence-nextval`, `sequence-setval` |
| [catalog/catalog-storage](backend/catalog/catalog-storage.lisp) | Catalog mutation rollback and the durable generation. | **C** `call-with-catalog-durability-rollback` |
| [catalog/catalog-toast](backend/catalog/catalog-toast.lisp) | Owned TOAST heap and index identity at creation. | **C** `create-table-toast-storage` |
| [catalog/namespace](backend/catalog/namespace.lisp) | Catalog projections, regclass and role lookups. Size queries can enter storage. Reused read scopes may run inside another writer. | **W** `publication-table-result-rows`, `sql-database-rows`, `sql-privilege-role-identity`, `sql-has-database-privilege`, `sql-shared-description-rows`, `sql-measure-relation-size`, `sql-relation-filenode`, `sql-filenode-relation`, `sql-database-size`, `sql-replication-slot-rows`, `sql-rewrite-rows`, `sql-get-rule-definition`, `sql-view-rows`, `sql-table-is-visible`, `sql-trigger-rows`, `sql-get-trigger-definition`, `sql-dependency-rows`, `sql-sequence-rows`, `sql-class-rows`, `sql-composite-type-rows`, `sql-procedure-rows`, `sql-attribute-default-rows`, `sql-get-catalog-expression`, `sql-attribute-rows`, `sql-table-constraint-rows`, `sql-get-constraint-definition`, `sql-index-rows`, `sql-get-index-definition`, `sql-replica-identity-index`, `sql-publication-sequence-rows`, `sql-publication-relation-rows`, `sql-publication-rows`<br>**I** `sql-get-view-definition`, `observe-numeric-regclass-oid`, `resolve-sql-regclass-input`, `sql-regclass-output`, `call-with-type-catalog-read-lock`<br>**R** `sql-table-analyze-rows` |
| [catalog/transaction](backend/catalog/transaction.lisp) | Terminal catalog installation, replacements, WAL and transaction outcome. | **C** `commit-backend-wal` |
| [commands/vacuum](backend/commands/vacuum.lisp) | Heap, index and TOAST identity checks around maintenance admission, scheduler inventory and freeze horizons. Catalog publication includes the final estimate. FULL uses a separate replacement. | **WW** `call-with-table-maintenance-locks`<br>**C** `vacuum-save-heap-estimate`, `with-current-table-index-set`<br>**WWC** `vacuum-toast-relation`<br>**W** `call-with-table-rewrite-locks`, `vacuum-full-rewrite-values`, `vacuum-full-table`, `mandatory-vacuum-candidate`, `ordinary-vacuum-candidate`, `maintenance-survey-inventory`, `maintenance-target-current-p`, `maintenance-survey-target-current-p`<br>**R** `automatic-maintenance-phases` |
| [executor/exec_analyze](backend/executor/exec_analyze.lisp) | Relation and definition checks, sampling eligibility and descriptor publication. The sampler releases the mutex before reading the heap. | **C** `publish-analyze-statistics`<br>**R** `autoanalyze-target-ready-p`, `next-autoanalyze-job`<br>**W** `resolve-maintenance-tables`, `current-maintenance-table` |
| [executor/exec_catalog_stage](backend/executor/exec_catalog_stage.lisp) | Transactional staging, FK identity and dependent DDL. Capture identities before opening relation gates and recheck them at installation. | **W** `foreign-key-rename-ddl-p`, `staged-table-alteration-p`, `foreign-key-validation-ddl-p`<br>**C** `begin-catalog-ddl`, `exec-stage-language-acl`, `exec-stage-create-view`<br>**CC** `stage-new-table-constraint-indexes`<br>**WWCC** `exec-stage-add-foreign-key`, `exec-stage-validate-foreign-key`<br>**WC** `stage-new-table-foreign-keys`<br>**WWC** `exec-stage-drop-view` |
| [executor/exec_concurrent_index](backend/executor/exec_concurrent_index.lisp) | Concurrent index reservation, flags, detach, publication and cleanup. Acquire index leases outside writer exclusion. | **W** `concurrent-index-identity-changes-p`, `exec-create-index-concurrently`, `exec-alter-index`<br>**C** `publish-concurrent-index-state`, `run-concurrent-index-drop`, `reserve-concurrent-index`, `publish-concurrent-index-definition`, `cleanup-unpublished-concurrent-index`<br>**WW** `exec-drop-index-concurrently` |
| [executor/exec_constraints](backend/executor/exec_constraints.lisp) | Constraint and expression descriptor changes. | **C** `exec-alter-stored-expression` |
| [executor/exec_copy](backend/executor/exec_copy.lisp) | COPY target identity and index metadata. | **W** `copy-from-target` |
| [executor/exec_foreign_keys](backend/executor/exec_foreign_keys.lisp) | Foreign-key metadata, parent and child probe selection and deferred targets. Waits occur outside metadata capture. | **W** `prepare-child-foreign-key-probes`, `check-deferred-foreign-key-event`, `foreign-key-mode-targets`, `referencing-foreign-keys`, `check-foreign-key-parent-changes` |
| [executor/exec_insert](backend/executor/exec_insert.lisp) | Ready indexes and TOAST ownership, then uniqueness, heap and index mutations and logical capture. Ordered tree writers enclose the mutation step. | **W** `capture-insert-indexes`, `insert-tuple-with-unique`, `publish-indexed-insert-batch` |
| [executor/exec_joined_dml](backend/executor/exec_joined_dml.lisp) | Join target unique-index metadata. | **W** `dml-unique-equality-index` |
| [executor/exec_plan](backend/executor/exec_plan.lisp) | Costing inputs, path candidates and join order. | **W** `choose-greedy-select-paths`, `choose-source-order-select-paths`, `select-plan-path-candidates`, `select-two-table-hash-input` |
| [executor/exec_plan_select](backend/executor/exec_plan_select.lisp) | Inline set function plan dependencies. | **W** `prepare-inline-from-sql-set` |
| [executor/exec_plpgsql](backend/executor/exec_plpgsql.lisp) | PL/pgSQL compilation dependencies and return-query settings. | **W** `prepare-plpgsql-return-query-setting-targets`, `with-shared-plpgsql-analysis-context` |
| [executor/exec_relation_access](backend/executor/exec_relation_access.lisp) | Recheck after registering the whole relation set. The query body runs after releasing the mutex. | **R** `with-registered-relation-access` |
| [executor/exec_routine_ddl](backend/executor/exec_routine_ddl.lisp) | Routine, language, dependency, ACL and sequence metadata, including validation for staged changes. | **W** `prepare-call-statement`<br>**C** `bind-sql-routine-body`, `stage-validated-sql-routine`, `exec-stage-create-function`, `exec-stage-alter-function`, `exec-stage-comment-function`<br>**CWWC** `exec-stage-drop-function`<br>**WWC** `exec-stage-drop-sequence` |
| [executor/exec_select_prepare](backend/executor/exec_select_prepare.lisp) | SELECT descriptor and path capture. | **W** `prepare-select` |
| [executor/exec_session_commands](backend/executor/exec_session_commands.lisp) | BEGIN admission against the current catalog. | **W** `command-begin` |
| [executor/exec_simple](backend/executor/exec_simple.lisp) | DDL staging and publication, TRUNCATE target set, logical apply. | **C** `with-table-ddl`<br>**WWCW** `exec-truncate`<br>**W** `exec-apply-logical-event` |
| [executor/exec_statement](backend/executor/exec_statement.lisp) | Implicit transaction admission and database identity. | **R** `begin-query-transaction` |
| [executor/exec_subplan_dml](backend/executor/exec_subplan_dml.lisp) | DML dependencies and foreign keys, inline heap batches, TOAST demand and indexed UPDATE. Writer leases precede the indexed mutation. | **W** `analyze-dml-subqueries`, `dml-foreign-key-readers`, `inline-heap-insert-target-p`, `publish-inline-heap-insert-batch`, `simple-update-toast-demand`, `try-inline-unique-update`<br>**WW** `register-dml-subquery-relations` |
| [executor/exec_table_alter](backend/executor/exec_table_alter.lisp) | Constraint and replacement-index DDL admission. | **W** `exec-alter-table-using-index`, `exec-alter-table-constraint`, `exec-alter-table-replace-primary`, `exec-alter-table` |
| [executor/exec_table_index](backend/executor/exec_table_index.lisp) | Table and index identity checks, staging and build state. Release the writer mutex before waiting on a tree. | **W** `validate-concurrent-index-tuple`, `exec-create-table`, `exec-drop-table`, `exec-drop-index`<br>**WCC** `exec-create-index` |
| [executor/exec_table_stage](backend/executor/exec_table_stage.lisp) | DDL staging and file reservation, detached copy, verification and catalog installation. | **CW** `exec-stage-create-table`<br>**W** `copy-column-type-rewrite-rows`<br>**WWCC** `exec-stage-column-type-rewrite`, `exec-stage-table-alteration`<br>**WWWC** `exec-stage-drop-table`, `exec-stage-drop-index`<br>**WCC** `exec-stage-create-index` |
| [executor/exec_toast](backend/executor/exec_toast.lisp) | Retire external heap values under the TOAST index writer. | **W** `delete-toast-pointers` |
| [executor/exec_vacuum](backend/executor/exec_vacuum.lisp) | Revalidate the ANALYZE target after manual VACUUM. | **WW** `analyze-relation-after-vacuum` |
| [parser/analyze-builtin-calls](backend/parser/analyze-builtin-calls.lisp) | Sequence target validation under a possibly nested read. | **I** `check-sequence-function-relation` |
| [parser/analyze-builtins](backend/catalog/pg-description.lisp) | Catalog description rows. | **W** `sql-description-rows` |
| [parser/analyze-expressions](backend/parser/analyze-expressions.lisp) | Routine and regproc lookup, visibility and function deparsing. | **I** `sql-stored-routine-by-oid`, `sql-regproc-input`, `sql-regproc-output`<br>**W** `sql-native-function-deparsed-body`, `sql-function-is-visible` |
| [parser/eval-scalar](backend/utils/adt/sql-system.lisp) | Logical schema and replica identity, sequence and routine lookup. | **W** `sql-logical-replica-identity-columns`, `sql-logical-publication-definition`, `sql-logical-table-definition`, `sql-logical-sequence-state`, `sql-logical-replication-bootstrap`<br>**I** `sql-currval`, `sequence-call-target`, `fill-select-stored-routine-cache` |
| [replication/logical-retention](backend/replication/logical-retention.lisp) | Finish slot recycling after any waits. | **W** `wal-finish-slot-recycling-work` |
| [replication/physical-backup-lease-allocation-authority](backend/replication/physical-backup-lease-allocation-authority.lisp) | Lease allocation and WAL retention authority. | **W** `physical-backup-lease-allocation-publish` |
| [replication/physical-backup-lease-allocation-operations](backend/replication/physical-backup-lease-allocation-operations.lisp) | Follow handoff reservation and cancellation. | **W** `physical-backup-lease-follow-prepare`, `physical-backup-lease-follow-cancel` |
| [replication/physical-backup-lease-allocation-pin-graph](backend/replication/physical-backup-lease-allocation-pin-graph.lisp) | Read allocation records against a stable pin graph. | **W** `physical-backup-lease-load-records-with-pin-preflight` |
| [replication/physical-backup-lease-allocation-startup](backend/replication/physical-backup-lease-allocation-startup.lisp) | Install startup retention pins. | **W** `physical-backup-lease-load-startup-pins` |
| [replication/physical-backup-lease-capture-owner](backend/replication/physical-backup-lease-capture-owner.lisp) | Capture ownership, observation and abort. WAL and retention state follow admission. | **W** `physical-backup-lease-status`, `physical-backup-lease-claim-capture`, `physical-backup-lease-start-capture`, `physical-backup-lease-abort`<br>**WW** `call-with-physical-backup-lease-capture` |
| [replication/physical-backup-lease-capture](backend/replication/physical-backup-lease-capture.lisp) | Acquire, copy and publish a physical backup view. | **W** `physical-backup-lease-capture-active`, `physical-backup-lease-copy-capture`, `physical-backup-lease-publish-capture` |
| [replication/physical-backup-lease-selected-cleanup](backend/replication/physical-backup-lease-selected-cleanup.lisp) | Select and verify lease cleanup. | **W** `physical-backup-lease-cleanup-selected` |
| [replication/physical-backup-lease-startup](backend/replication/physical-backup-lease-startup.lisp) | Reconcile startup, finish closing and hand off retention. | **W** `physical-backup-lease-finish-closing`, `physical-backup-lease-handoff`, `physical-backup-lease-reconcile-startup` |
| [replication/physical-backup-lease-store](backend/replication/physical-backup-lease-store.lisp) | Lease persistence under stable writer and WAL state. | **W** `physical-backup-lease-publish` |
| [replication/physical-backup-lease-wire](backend/replication/physical-backup-lease-wire.lisp) | Capture follow preparation for the wire. | **W** `physical-backup-lease-follow-prepare-snapshot` |
| [replication/physical-follow-anchor](backend/replication/physical-follow-anchor.lisp) | Follow anchor ownership and bootstrap release. | **W** `physical-source-follow-reserve`, `physical-source-follow-ready`, `physical-source-follow-release-checked`, `physical-source-bootstrap-release` |
| [replication/physical-origin-proof](backend/replication/physical-origin-proof.lisp) | Origin proofs and rewind discovery. | **W** `physical-rewind-origin-capture`, `physical-rewind-origin-discovery-row` |
| [replication/physical-source](backend/replication/physical-source.lisp) | Physical source, manifest and WAL pin ownership. | **W** `physical-source-pin-create`, `physical-source-pin-bind-manifest`, `physical-source-pin-release` |
| [replication/schema-contracts](backend/replication/schema-contracts.lisp) | Logical schema contracts around DDL. Acquire the catalog lock after writer admission. | **W** `logical-private-metadata-ddl-target-name`, `logical-current-schema-contract`, `logical-validate-schema-contract`<br>**C** `with-logical-ddl-publication` |
| [storage/bufmgr](backend/storage/bufmgr.lisp) | Lookup, pin and validate clean pages and cached index roots. The WAL path enters storage before borrow accounting. | **S** `buf-read-clean-page`, `buf-clean-source-current-p`, `buf-cached-index-meta` |
| [storage/smgr](backend/storage/smgr.lisp) | Stream positions, extent and clean slots, scratch generations, deferred images and lifecycle. Reload invalidates derived entries. | **S** `smgr-create`, `smgr-nblocks`, `smgr-read`, `smgr-read-wal-visible`, `eval-when (reload)`, `smgr-clean-room-p`, `smgr-admit-written-clean-page`, `smgr-begin-deferred-pages`, `smgr-defer-resident-record`, `smgr-write`, `smgr-write-page-run`, `smgr-extend`, `smgr-finish-deferred-pages`, `smgr-settle-deferred-pages`, `smgr-reset-fork`, `smgr-fsync`, `smgr-fsync-all`, `smgr-forget`, `smgr-close-all` |
| [storage/wal-core](backend/storage/wal-core.lisp) | Checkpoint barrier over committed pages, storage synchronization and WAL recycling. | **W** `wal-checkpoint-core` |
| [tcop/extended-query](backend/tcop/extended-query.lisp) | Extended-query plan, index and descriptor validation around Bind and execution. | **W** `simple-expression-scan-index`, `simple-scan-index`, `literal-scan-source-current-p`<br>**R** `parameter-scan-registration-check`, `registered-parameter-scan-current-p` |
| [tcop/postgres](backend/tcop/postgres.lisp) | Look up the startup database under catalog exclusion alone. Release it before the create fallback acquires write then catalog. | **LC** `startup-database` |

The table counts a wrapper at its definition. In particular,
`with-registered-relation-access` covers registered table and multi-table
scans. `with-current-table-index-set` covers FULL reservation and publication.
`with-table-ddl` and `with-logical-ddl-publication` cover ALTER and index
changes, transaction dispatch and logical rollback. Cached PL/pgSQL queries
use `with-shared-plpgsql-analysis-context`. The buffer mutex has no users.

Several paths inspect ownership directly. Checking only the last call to
write a buffer would leave earlier reads unprotected.

| Caller | Required ownership or decision |
|---|---|
| `heapam-update-page-candidates`, `heapam-set-ctid-unlocked` | Require writer exclusion across the edit. |
| `accept-relation-catalog-changes` | Choose whether the current thread already owns the writer barrier. |
| `allocate-detached-index-oid`, `call-with-logical-ddl-publication-under-lock` | Require write and catalog together. |
| `index-build-toast-reader` | Skip acquiring a new B-tree read lease under write exclusion. |
| `prepare-simple-sql-routine-expression` | Choose the preparation path according to writer ownership. |
| `logical-capture-publications` | Hold write exclusion, then take `*catalog-mutex*` while copying publication membership. This is a separate mutex from `*catalog-lock*`. |
| `physical-backup-lease-require-locks` | Assert write and WAL ownership for backup lease operations. |
| `wal-slot-recycling-can-wait-p` | Do not wait on a retention owner while holding write exclusion. |

TOAST value ID selection further depends on the index writer and the write
mutex. The snapshot boundary uses a writer barrier.

## WAL callers at the same revision

This index covers the WAL side of the ordering above. It includes direct
uses of the WAL mutex and each publication macro, including the three
logical continuation failure paths that save the mutex for later use.
For example, the transaction path hands off immutable images and their
contributing XIDs. Catalog publication orders the same pages before the
catalog record. Replication callers protect the named slot, retention
position or origin. A file can appear in both tables.

| Key | Protected operation |
|---|---|
| M | Enter the mutex directly, including the primitive inside the macros. |
| P | Access WAL-visible pages or extent, reusing an existing batch. |
| B | Prepare a batch and install it atomically under WAL. Nested edits reuse that batch. |
| K | Publish with interrupts masked after acquisition and fail-stop on damage. |
| F | Use K with a fence against incomplete publication after the first shared change. |

| Module | Direct callers |
|---|---|
| [access/btree/btree](backend/access/btree/btree.lisp) | **B** `btree-init-unlocked`, `btree-insert-unlocked`, `btree-append-rightmost-run`, `btree-fill-checked-leaf`, `btree-try-build-posting`, `btree-build-private-level`, `btree-build-private`, `btree-vacuum-delete-page-tids`<br>**P** `btree-new-branch-cache` |
| [access/heap/heapam](backend/access/heap/heapam.lisp) | **B** `publish-heap-page`, `acquire-delete-scan-page` |
| [access/heap/visibilitymap](backend/access/heap/visibilitymap.lisp) | **B** `visibilitymap-clear`, `visibilitymap-set-status`, `with-visibilitymap-page-batch` |
| [access/transam/clog](backend/access/transam/clog.lisp) | **F** `clog-reset` |
| [access/transam/snapshot](backend/access/transam/snapshot.lisp) | **M** `finish-snapshot-registration-release` |
| [access/transam/xact-lifecycle](backend/access/transam/xact-lifecycle.lisp) | **M** `finish-committed-transaction` |
| [access/transam/xact-snapshot-export](backend/access/transam/xact-snapshot-export.lisp) | **M** `call-with-settled-primary-snapshot`, `wal-publish-captured-replication-slot` |
| [access/transam/xid-reservation](backend/access/transam/xid-reservation.lisp) | **M** `xid-assign-with-wal-reservation` |
| [catalog/catalog-storage](backend/catalog/catalog-storage.lisp) | **M** `catalog-capture-mutation-snapshot`, `catalog-restore-mutation-snapshot` |
| [catalog/namespace](backend/catalog/namespace.lisp) | **M** `sql-replication-slot-rows` |
| [catalog/transaction](backend/catalog/transaction.lisp) | **M** `validate-index-build-logical-capture` |
| [commands/vacuum](backend/commands/vacuum.lisp) | **B** `vacuum-full-copy-tuple` |
| [executor/exec_catalog_stage](backend/executor/exec_catalog_stage.lisp) | **M** `admit-staged-catalog-change` |
| [executor/exec_constraints](backend/executor/exec_constraints.lisp) | **M** `check-stored-routine-expression-publication` |
| [parser/eval-scalar](backend/utils/adt/sql-system.lisp) | **M** `sql-current-wal-lsn` |
| [postmaster/postmaster](backend/postmaster/postmaster.lisp) | **M** `unregister-backend`, `prepare-postmaster-shutdown` |
| [postmaster/walwriter](backend/postmaster/walwriter.lisp) | **M** `require-primary-wal-writer-retired`, `settle-stopped-primary-wal-writer`, `primary-wal-writer-step`, `finish-primary-wal-writer`, `start-primary-wal-writer`, `stop-primary-wal-writer`<br>**F** `primary-wal-writer-background-step` |
| [replication/logical-retention](backend/replication/logical-retention.lisp) | **M** `wal-request-recycling-owner-termination`, `wal-finish-pending-slot-recycling`, `wal-lost-replication-slots`, `wal-drop-replication-slot`, `wal-release-replication-slot-owner`, `call-with-logical-replication-slot`, `register-exported-logical-snapshot`, `request-lost-slot-owner-termination`, `slot-cleanup-current-backend-p`<br>**K** `wal-finish-slot-recycling-work`, `wal-remove-checkpointed-segments` |
| [replication/logical-shutdown](backend/replication/logical-shutdown.lisp) | **M** `wal-sender-stream-logical-ready`, `wal-sender-capture-logical-shutdown-target`, `wal-sender-publish-shutdown-target`, `wal-sender-acknowledge-logical-shutdown`, `wal-sender-check-logical-shutdown-completion` |
| [replication/logical-slot-continuation-active-startup](backend/replication/logical-slot-continuation-active-startup.lisp) | **MMM** `call-with-logical-slot-continuation-local-tail-source` |
| [replication/logical-slot-continuation-cold-cleanup-scope](backend/replication/logical-slot-continuation-cold-cleanup-scope.lisp) | **M** `logical-slot-continuation-cold-cleanup-check-owner` |
| [replication/logical-slot-continuation-cold-commit](backend/replication/logical-slot-continuation-cold-commit.lisp) | **MMM** `call-with-logical-slot-continuation-cold-commit` |
| [replication/logical-slot-continuation-cold-completion](backend/replication/logical-slot-continuation-cold-completion.lisp) | **M** `logical-slot-continuation-cold-completion-check-data`, `call-with-logical-slot-continuation-cold-completion` |
| [replication/logical-slot-continuation-cold-empty-handoff](backend/replication/logical-slot-continuation-cold-empty-handoff.lisp) | **M** `call-with-logical-slot-continuation-cold-empty-handoff` |
| [replication/logical-slot-continuation-cold-empty-startup](backend/replication/logical-slot-continuation-cold-empty-startup.lisp) | **MMM** `logical-slot-continuation-restore-empty-publication` |
| [replication/logical-slot-continuation-cold-preparation](backend/replication/logical-slot-continuation-cold-preparation.lisp) | **M** `logical-slot-continuation-cold-preparation-fail`, `logical-slot-continuation-cold-preparation-check-data`<br>**MM** `logical-slot-continuation-cold-prepare-data` |
| [replication/logical-slot-continuation-cold-publication-files](backend/replication/logical-slot-continuation-cold-publication-files.lisp) | **MMM** `call-with-logical-slot-continuation-cold-publication-files` |
| [replication/logical-slot-continuation-cold-publication](backend/replication/logical-slot-continuation-cold-publication.lisp) | **M** `logical-slot-startup-publication-derive-cold`, `logical-slot-startup-publication-finish-cold`, `logical-slot-continuation-cold-publish-startup` |
| [replication/logical-slot-continuation-cold-reconciliation](backend/replication/logical-slot-continuation-cold-reconciliation.lisp) | **M** `logical-slot-continuation-cold-reconcile-prepared` |
| [replication/logical-slot-continuation-cold-reservation](backend/replication/logical-slot-continuation-cold-reservation.lisp) | **M** `logical-slot-continuation-ensure-cold-reservation` |
| [replication/logical-slot-continuation-cold-startup](backend/replication/logical-slot-continuation-cold-startup.lisp) | **M** `call-with-logical-slot-continuation-cold-observation`, `call-with-logical-slot-continuation-cold-context` |
| [replication/logical-slot-continuation-native-proof](backend/replication/logical-slot-continuation-native-proof.lisp) | **M** `logical-slot-continuation-read-native-proof`<br>**MMM** `call-with-logical-slot-continuation-native-proof` |
| [replication/logical-slot-continuation-native-writer](backend/replication/logical-slot-continuation-native-writer.lisp) | **MM** `logical-slot-continuation-native-acknowledge` |
| [replication/logical-slot-continuation-storage](backend/replication/logical-slot-continuation-storage.lisp) | **M** `logical-slot-continuation-storage-scan-limit`, `logical-slot-continuation-storage-startup-origin`, `logical-slot-continuation-storage-host`, `call-with-logical-slot-continuation-storage-context` |
| [replication/logical-slot-copy-capture](backend/replication/logical-slot-copy-capture.lisp) | **M** `logical-slot-copy-check-capture`, `call-with-logical-slot-copy-capture` |
| [replication/logical-slot-copy-operation](backend/replication/logical-slot-copy-operation.lisp) | **M** `logical-slot-copy-finalize`, `logical-slot-base-copy` |
| [replication/logical-slot-copy-source](backend/replication/logical-slot-copy-source.lisp) | **M** `logical-slot-copy-check-identity`, `logical-slot-copy-source-preflight`, `logical-slot-copy-check-paused-writer` |
| [replication/logical-slot-copy-startup](backend/replication/logical-slot-copy-startup.lisp) | **M** `logical-slot-copy-check-promotion` |
| [replication/logical-slot-copy-wal](backend/replication/logical-slot-copy-wal.lisp) | **M** `logical-slot-copy-archive-piece`, `logical-slot-copy-captured-start`, `logical-slot-copy-check-piece-source` |
| [replication/logical-slot-imported-host-origin](backend/replication/logical-slot-imported-host-origin.lisp) | **M** `logical-slot-imported-host-origin-lookup`, `logical-slot-imported-host-origin-record` |
| [replication/logical-slot-imported-host-startup-owner](backend/replication/logical-slot-imported-host-startup-owner.lisp) | **M** `physical-adoption-check-owner-role`, `call-with-logical-slot-imported-host-startup-owner` |
| [replication/logical-slot-imported-main-startup](backend/replication/logical-slot-imported-main-startup.lisp) | **M** `logical-slot-imported-check-startup-retained` |
| [replication/logical-slot-imported-origin-archive](backend/replication/logical-slot-imported-origin-archive.lisp) | **MMM** `call-with-logical-slot-imported-origin-archive`<br>**MM** `call-with-logical-slot-imported-host-origin` |
| [replication/logical-slot-imported-runtime-source](backend/replication/logical-slot-imported-runtime-source.lisp) | **M** `logical-slot-continuation-check-runtime-snapshot`, `call-with-logical-slot-continuation-runtime-tail-provider`, `call-with-logical-slot-imported-runtime-cursor`, `call-with-logical-slot-imported-runtime-scan`<br>**MM** `call-with-logical-slot-continuation-runtime-pin`, `call-with-logical-slot-continuation-runtime-segments`, `call-with-logical-slot-continuation-runtime-observation` |
| [replication/logical-slot-imported-source-files](backend/replication/logical-slot-imported-source-files.lisp) | **M** `logical-slot-imported-check-certificate-source` |
| [replication/logical-slot-imported-source-owner](backend/replication/logical-slot-imported-source-owner.lisp) | **M** `physical-adoption-check-owner-role`, `call-with-logical-slot-imported-scan-owner` |
| [replication/logical-slot-imported-startup-owner](backend/replication/logical-slot-imported-startup-owner.lisp) | **M** `physical-adoption-check-owner-role`, `call-with-logical-slot-imported-startup-owner` |
| [replication/logical-slot-imported-startup-principal](backend/replication/logical-slot-imported-startup-principal.lisp) | **MMM** `call-with-logical-slot-imported-startup-principal` |
| [replication/logical-slot-startup-progress](backend/replication/logical-slot-startup-progress.lisp) | **M** `logical-slot-startup-check-eligibility` |
| [replication/logical-slot-startup-publication-image](backend/replication/logical-slot-startup-publication-image.lisp) | **M** `logical-slot-publication-fence` |
| [replication/logical-slot-startup-publication-owner](backend/replication/logical-slot-startup-publication-owner.lisp) | **M** `logical-slot-startup-publication-make-state`, `call-with-logical-slot-startup-publication-owner` |
| [replication/logical-slot-startup-publication](backend/replication/logical-slot-startup-publication.lisp) | **M** `logical-slot-startup-publication-finish`, `logical-slot-startup-publication-notify` |
| [replication/logical-slot-startup-source](backend/replication/logical-slot-startup-source.lisp) | **MM** `%call-with-logical-slot-startup-source`<br>**M** `call-with-logical-slot-startup-archive` |
| [replication/logical-slot-startup](backend/replication/logical-slot-startup.lisp) | **M** `logical-slot-startup-publish`, `logical-slot-startup-restore`, `logical-slot-admit-replayed-standby-entries` |
| [replication/logical-slot-state](backend/replication/logical-slot-state.lisp) | **M** `logical-slot-check-startup-history` |
| [replication/logical-stream](backend/replication/logical-stream.lisp) | **M** `wal-acknowledge-standard-replication-slot`, `wal-logical-slot-validate-start-position`, `wal-retained-slot-scan-next`, `wal-logical-slot-read-transactions`<br>**MM** `call-with-wal-retained-slot-scan`, `wal-logical-slot-read-transactions-from-cursor` |
| [replication/logical-wal-archive](backend/replication/logical-wal-archive.lisp) | **M** `call-with-optional-logical-wal-archive`<br>**MM** `logical-wal-archive-read-object`, `logical-wal-archive-prepare`<br>**MMM** `call-with-logical-wal-archive-core` |
| [replication/logical-wal-cursor](backend/replication/logical-wal-cursor.lisp) | **M** `call-with-logical-wal-cursor`, `logical-wal-cursor-read-next`, `logical-wal-cursor-next-checked`, `logical-wal-cursor-next`, `call-with-logical-slot-wal-cursor-from-scan`, `call-with-logical-terminal-cursor`<br>**MMM** `logical-wal-cursor-read-provider`<br>**MM** `call-with-logical-slot-terminal-scan` |
| [replication/logical-wal-lane-provider](backend/replication/logical-wal-lane-provider.lisp) | **MMMMM** `call-with-logical-wal-lane-provider` |
| [replication/logical-wal-record-provider](backend/replication/logical-wal-record-provider.lisp) | **M** `call-with-logical-wal-record-provider` |
| [replication/physical-backup-lease-allocation-authority](backend/replication/physical-backup-lease-allocation-authority.lisp) | **F** `physical-backup-lease-allocation-publish` |
| [replication/physical-backup-lease-allocation-operations](backend/replication/physical-backup-lease-allocation-operations.lisp) | **F** `physical-backup-lease-follow-prepare`, `physical-backup-lease-follow-cancel` |
| [replication/physical-backup-lease-allocation-pin-graph](backend/replication/physical-backup-lease-allocation-pin-graph.lisp) | **F** `physical-backup-lease-load-records-with-pin-preflight` |
| [replication/physical-backup-lease-allocation-startup](backend/replication/physical-backup-lease-allocation-startup.lisp) | **F** `physical-backup-lease-load-startup-pins` |
| [replication/physical-backup-lease-capture-owner](backend/replication/physical-backup-lease-capture-owner.lisp) | **F** `physical-backup-lease-status`, `physical-backup-lease-claim-capture`, `physical-backup-lease-start-capture`, `physical-backup-lease-abort`<br>**FM** `call-with-physical-backup-lease-capture` |
| [replication/physical-backup-lease-capture](backend/replication/physical-backup-lease-capture.lisp) | **K** `physical-backup-lease-capture-active`, `physical-backup-lease-copy-capture`<br>**F** `physical-backup-lease-publish-capture` |
| [replication/physical-backup-lease-selected-cleanup](backend/replication/physical-backup-lease-selected-cleanup.lisp) | **F** `physical-backup-lease-cleanup-selected` |
| [replication/physical-backup-lease-startup](backend/replication/physical-backup-lease-startup.lisp) | **F** `physical-backup-lease-finish-closing`, `physical-backup-lease-handoff`, `physical-backup-lease-reconcile-startup` |
| [replication/physical-backup-lease-store](backend/replication/physical-backup-lease-store.lisp) | **F** `physical-backup-lease-publish` |
| [replication/physical-backup-lease-wire](backend/replication/physical-backup-lease-wire.lisp) | **KKK** `physical-backup-lease-wire-preflight`<br>**M** `physical-backup-lease-follow-prepare-snapshot` |
| [replication/physical-bootstrap](backend/replication/physical-backup-copy.lisp) | **M** `physical-bootstrap-check-export-slot`, `sql-read-logical-slot-state` |
| [replication/physical-export-origin](backend/replication/physical-export-origin.lisp) | **K** `physical-export-origin-load`, `physical-export-origin-reserve`, `physical-export-origin-note-image`<br>**M** `physical-export-origin-release-reservation`, `physical-export-origin-list`<br>**F** `physical-export-origin-initialize`, `physical-export-origin-forget` |
| [replication/physical-follow-anchor](backend/replication/physical-follow-anchor.lisp) | **K** `physical-source-follow-reserve`, `physical-source-follow-ready`, `physical-source-follow-release-checked`, `physical-source-bootstrap-release`<br>**M** `physical-follow-pin-proof-digest`, `physical-source-follow-no-eor-anchor`, `physical-source-follow-descendant-anchor`, `physical-source-follow-existing-anchor`<br>**MM** `physical-follow-pin-check-suffix` |
| [replication/physical-origin-proof](backend/replication/physical-origin-proof.lisp) | **M** `call-with-physical-origin-proof-claim`, `physical-origin-proof-recheck`, `physical-origin-proof-run`, `physical-rewind-origin-capture`, `physical-rewind-origin-discovery-row` |
| [replication/physical-promotion-online](backend/replication/physical-promotion-online.lisp) | **M** `physical-promotion-try-online` |
| [replication/physical-promotion-primary](backend/replication/physical-promotion-primary.lisp) | **M** `physical-promotion-adopt-live-child-runtime`, `physical-promotion-finish-child-primary`<br>**MM** `physical-promotion-rebuild-live-logical-slots` |
| [replication/physical-promotion](backend/replication/physical-promotion.lisp) | **M** `physical-promotion-publish-intent-core` |
| [replication/physical-row-replay](backend/replication/physical-row-replay.lisp) | **M** `physical-row-replay-prefix` |
| [replication/physical-slots](backend/replication/physical-slots.lisp) | **M** `physical-slot-check-primary-wal`, `physical-slot-create-standby`, `physical-slot-prepare-retained-catalog-evidence`, `wal-advance-physical-replication-slot`<br>**MM** `wal-create-physical-replication-slot`, `wal-cleanup-backend-physical-slots` |
| [replication/physical-source](backend/replication/physical-source.lisp) | **F** `physical-source-pin-create`, `physical-source-confirm-receipt`<br>**K** `physical-source-pin-bind-manifest`, `physical-source-pin-release` |
| [replication/physical-stream](backend/replication/physical-stream.lisp) | **M** `start-native-physical-backup`, `physical-follow-prepare-row`, `physical-source-acquire-sender`, `physical-source-release-sender`, `physical-source-sender-floor`, `physical-source-read-next`, `physical-source-prove-range`<br>**F** `physical-source-confirm-feedback`, `physical-source-confirm-xmin` |
| [replication/protocol](backend/replication/protocol.lisp) | **M** `identify-replication-system`, `validate-stream-status`, `start-logical-replication` |
| [replication/standard](backend/replication/standard-feedback.lisp) | **M** `standard-stream-check` |
| [replication/walsender-shutdown](backend/replication/walsender-shutdown.lisp) | **M** `wal-sender-check-shutdown-released` |
| [storage/bufmgr](backend/storage/bufmgr.lisp) | **P** `call-with-replacement-page-lock`, `buf-acquire-read-page`, `buf-cached-index-meta` |
| [storage/wal-archive](backend/storage/wal-archive.lisp) | **MM** `wal-archive-attempt`, `wal-archive-clean-retired-status`<br>**M** `wal-archive-refresh-primary-scan`, `wal-archive-next-primary-item` |
| [storage/wal-catalog-publication](backend/storage/wal-catalog-publication.lisp) | **M** `wal-defer-relation-delete`, `wal-catalog-flush-generation`, `wal-register-logical-catalog-event-interest-under-writer-lock`, `wal-release-logical-catalog-event-interest`, `wal-visibility-batch-p`<br>**KM** `wal-index-reservation-needs-save-p`<br>**F** `wal-publish-catalog`<br>**MM** `wal-commit-catalog` |
| [storage/wal-core](backend/storage/wal-core.lisp) | **M** `wal-physical-feedback-horizons`, `with-wal-page-state-lock`, `with-wal-page-batch`, `with-wal-critical`<br>**P** `wal-buffer-read`, `wal-buffer-write`, `wal-buffer-nblocks`, `wal-buffer-has-at-least-nblocks-p`, `wal-buffer-extend`, `wal-forget-relation`, `wal-discard-relation-pages`<br>**K** `with-wal-publication-fence`, `wal-checkpoint-core`, `wal-log-clog-reset`<br>**F** `wal-replace-storage-incarnation`<br>**MF** `call-with-wal-deferred-heap-pages`<br>**MK** `wal-init` |
| [storage/wal-full-page-writes](backend/storage/wal-full-page-writes.lisp) | **F** `wal-report-full-page-writes` |
| [storage/wal-logical-policy](backend/storage/wal-logical-policy.lisp) | **M** `call-with-logical-info-wal-lock`, `wal-request-logical-disable-after-arm`, `wal-reconcile-configured-logical-policy`<br>**F** `wal-report-logical-decoding-status` |
| [storage/wal-recovery](backend/storage/wal-recovery.lisp) | **KK** `wal-recover` |
| [storage/wal-resource-parameters](backend/storage/wal-resource-parameters.lisp) | **M** `wal-report-resource-parameters` |
| [storage/wal-slot-persistence](backend/storage/wal-slot-persistence.lisp) | **M** `wal-create-replication-slot-file`, `wal-save-replication-slot`, `wal-finalize-replication-slot-copy`, `wal-replication-slot-rows` |
| [storage/wal-transaction-publication](backend/storage/wal-transaction-publication.lisp) | **MKF** `wal-commit-transaction`<br>**F** `wal-commit-maintenance` |
| [tcop/postgres](backend/tcop/postgres.lisp) | **M** `startup-check-retired-storage`<br>**K** `initialize-primary-storage` |
| [utils/control-data](backend/utils/control-data.lisp) | **M** `wal-mark-primary-startup`, `prepare-primary-shutdown`<br>**K** `wal-set-primary-state`<br>**MK** `prepare-primary-shutdown-with-senders` |

## Current storage ownership after P16.2

The S entries in the starting audit now use three scopes in
[smgr-forks](backend/storage/smgr-forks.lisp). The backend keeps shared
streams and serializes each file position. C [reads at a specified
offset](../backend/storage/smgr/md.c#L858) and [closes each cached
fork](../backend/storage/smgr/smgr.c#L349) in the process that owns it.

| Scope | Rule |
|---|---|
| Registry | `with-smgr-lock` protects the mapping from node and fork to file, its users and version, drain state, scratch generation, deferred images and clean slots. Borrow accounting can nest inside. Leave before waiting for a file or doing I/O. |
| File position | `with-smgr-fork` pins the entry before queueing. It owns open, seek, transfer, length changes, sync and close for that fork. It can briefly take the registry. Release the mutex before dropping the pin on every exit. |
| Lifecycle | Take the lifecycle mutex before a paired forget or a whole-store drain. Forget owns main then visibility through unlink. Close and sync of all files stop admission and wait outside the registry for the last user. The drain then owns every stream until it reopens admission. |

A caller may enter storage with WAL held. Never take WAL with a fork pin
or the registry held. The pin counts cancelled waiters until cleanup. If
the last user leaves a closed entry, remove it. Reload invalidates derived
cache state. A server upgrading from the starting layout must restart
because the stream table now holds fork records and read windows refer
to those records.

[Physical writes](backend/storage/smgr.lisp) invalidate slots and advance
the version before transferring bytes, including on a failed transfer.
Only a successful transfer can retire a deferred image. A delayed cache
admission must still name the same file and version. Reset truncates
and reopens under one owner so stale stream buffers cannot survive.
This follows C's [invalidation before truncation](../backend/storage/smgr/smgr.c#L878).

[Buffer reads](backend/storage/bufmgr.lisp) honor private replacements,
active WAL and queued images before home storage. The clean WAL token
expires before dirty installation, map handoff or storage replacement.
On a cold main-fork miss a frontend can release WAL, read into a private
vector, release the pin and recheck WAL, incarnation, file and version.
Discard a stale result even if the read was short or the bytes appear
corrupt. Validate before cache admission. A borrowed or published vector
cannot serve as a fill buffer.

Large sequential scans reuse private read-ahead. For a buffered page the
registry checks the current file, scratch generation and clean interval.
A physical scratch read rechecks the interval under the fork mutex.
A later physical edit using that scratch page must revalidate the exact
tag, generation, storage domain and WAL visibility. A failed check
returns to the guarded path. Dirty reads, recovery and legacy callers
can still hold WAL through storage. Waiting for the same file under WAL
can consequently delay other relations.

## Stage 3 — Heap page edits

The [page registry](backend/storage/page-locks.lisp) retains one version
and content mutex for each page with a live proposal. The key includes
the WAL storage incarnation, stream table, relfilenode, fork and block.
The registry mutex covers lookup, pin counts and version changes. A pin
allows the writer to detect a stale edit. It grants no ownership of a
file position or of the page bytes. Interrupts stay masked between the
pin and its cleanup, and during unpin. The final unpin removes the entry.

1. For a qualified same-page [DELETE](backend/access/heap/heapam.lisp)
   keep the registered writer and statement snapshot. Pin and save the
   generation before reading the WAL-visible page into owned storage.
   Validate all items and prepare a local undo list. The proposal can
   run beside another edit, including another proposal on the same page.
2. Acquire the page content mutex, then the legacy write lock. Recheck
   ON CONFLICT owners here. A rejected update can hold a row lock
   without writing any bytes. No legacy writer may wait for a content
   mutex under the write lock.
3. Enter the WAL page batch and check the generation under the registry.
   Reject a superseded copy before staging anything. Build the map clear
   from the latest visible map page so that a different clear in the
   same byte survives. Publish both edits, preserving earlier contributors
   and marker zero. Install the undo list and mark the relation dirty
   before allowing interruption. A queued image remains immutable.
4. Release all these locks before returning a conflict for a scalar
   recheck or transaction wait. After two stale proposals, start over
   under the legacy write lock. A retired identity raises `40001`.
   Own inserts need combo command IDs, so they bypass speculative header
   edits. TOAST cleanup, private replacements and nested batches retain
   the existing paths.

WAL installation, discard and an in-place map clear advance outstanding
versions. A home or deferred write advances each covered page before
the transfer. Reset, forget and close retire identities. A change that
later fails may cause a retry. Moving the same reference into the WAL
queue preserves its visible bytes. New pins that race an empty registry
check must still acquire WAL before reading their source.

This follows the [C DELETE conflict recheck](../backend/access/heap/heapam.c#L2818)
and [release before waiting](../backend/access/heap/heapam.c#L2922).
C holds exclusive buffer content access during the edit. The private
Lisp edit here takes a single content mutex only for acceptance and
publication. A future operation needing two blocks must follow
[block order](../backend/access/heap/hio.c#L438) or restart. The
content mutex can still wait behind other work in the write or WAL
critical section.

A DELETE cannot reserve new heap blocks. The two ordinary heap
inserters still own the write lock from the choice of logical EOF
through publication. `wal-buffer-extend` makes that choice under WAL
and includes staged, active and queued pages. Physical append owns
the fork's I/O mutex. Moving heap append outside the write lock also
requires a separate logical extension owner through publication.
Physical file length and an advisory free-space map cannot provide it.

## Ordinary heap writers after stage 4

This replaces the stage 3 page → write lock handoff. No heap content
owner waits for the write lock. The following order applies to ordinary
DML on registered tables.

1. Acquire relation admission and decide if the transaction requires
   logical capture. Detach conflicting scans. Capture the target, TOAST
   heap and index identities and ready index set under short write
   exclusion. Prepare keys outside it. Acquire the sorted tree leases,
   then [recheck the set](backend/executor/exec_insert.lisp). If an
   index became ready, drop the leases and start over with fresh keys.
2. Keep the tree leases through the unique probe, TOAST work, heap
   mutation and index handoff. This preserves the exclusion that
   [C protects at the first matching leaf](../backend/access/nbtree/nbtinsert.c#L185).
   [Conflict arbitration](backend/executor/exec_on_conflict.lisp)
   rereads the candidate under the same heap content guard used for
   xmax. Claim the row before evaluating the action filter. A filtered
   row can have an owner without any changed bytes. Release the guards
   and leases before an XID wait. Run the search again after the wait.
3. For ordinary writes with no logical event, release write exclusion
   after checking identity. When the transaction requires capture, keep
   the final edit and publication selection in one write critical
   section. The earlier UPDATE claim has no event. Its final link
   and the capture of the new version share this section. The catalog
   mutex still protects historic publication selection. Private DDL
   replacements and catalog publication keep their existing exclusion.
4. [Heap edits](backend/access/heap/heapam.lisp) use the content or
   extension mutex, then the WAL page batch. Never acquire a page mutex
   under WAL. The registry protects pins, retirement and version tests.
   Reuse a held pin on nested edits. On reset, a new pin uses the same
   mutex until the last old user leaves. Old waiters fail their identity
   check with `40001`. A held page also precludes waiting for logical
   slot space.
5. Under WAL, publish private replacement bytes and clear the latest
   visibility map bits together. Preserve contributors to the page
   and leave queued images immutable. Install local undo entries and
   dirty bookkeeping after successful publication with interrupts
   masked through the handoff. A failed private edit must leave no
   undo entry that could overwrite another transaction's later edit.

[Heap target selection](backend/access/heap/heapam.lisp) checks actual
free space after locking a suggested page. For append, hold the relation's
extension mutex from selecting logical EOF through publication. Verify
EOF again under WAL. Active, queued and private pages can precede their
home writes. Standalone insertion releases a rejected page before
waiting for extension.

Batched UPDATE acquires extension first, then source pages in increasing
block order. It may reuse a held source or wait for a higher target.
Try an earlier target without waiting. If busy, restore its hint and
append instead. Revalidate compacted source pages and abort on failure
once any successor has been installed. This follows the ordering behind
[C heap buffer selection](../backend/access/heap/hio.c#L438).
Scalar UPDATE can claim the tuple and release the page before obtaining
a target, as in [C heap_update](../backend/access/heap/heapam.c#L3860).

A speculative DELETE takes the content mutex for the owner and
generation recheck through publication. After two failed attempts it
starts from fresh bytes under the same mutex. Scalar header changes,
savepoint undo, TOAST chunk deletion and the final lazy vacuum page
comparison also lock through installation. Vacuum releases the guard
before index work. TOAST ID allocation uses its index to exclude
collisions and a short mutex for the shared starting hint. Chunk
deletion rereads the last page even if validation just visited it.

The new extension observation class changes counter offsets. Restart
and recompile observers when upgrading from stage 3. No page or WAL
format changes.

## B-tree range readers after stage 5

The [cut and restart protocol](BTREE-RANGE.md) changes one simple-query
path. Table admission and the registered snapshot protect relation
lifetime and visibility until the query finishes. The shared B-tree
lease protects descent. Returning that credit never surrenders the
table to DROP, TRUNCATE or physical replacement.

Only the outer group with a single lease may replace it. A private
prefix is absent from the active scan list and cannot be detached.
Its group and thread list contain the same released token. There is
no reader credit to prevent a writer from splitting the tree. Each
restart waits for a new read lease without another index or heap
content lock held. On acquisition, move the fresh credit into the
existing cleanup scope with interrupts masked. Scope exit releases
the current token and restores the original released token for
idempotent outer cleanup.

A strict cut separates whole keys. An active posting remains on the
private side. Reuse ancestors only when the original clean proof is
still current under the new lease. Otherwise re-descend at the whole
first unconsumed key. A split, rollback or deletion can change the
path. MVCC still requires checking every fetched heap tuple. The
protocol follows
[C's protection against TID recycling](../backend/access/nbtree/README#L443)
with inclusive root descent in place of a saved right link.

On a busy tree, repeated releases can leave a reader queuing behind
successive groups of writers. Only a refill that actually waited can
defer the next cut. Hold the fresh lease for 15 new leaf frames that
deliver a TID, then try the next cut. Empty leaves do not count.
The rule changes no lock order or priority. A reader can still wait
through a long burst of writers. A writer can wait through a long
posting or a client stalled while a lease is held.

The page, posting, WAL, lock-state and portal structure layouts are
unchanged. Reload between requests to install the new iterator and
executor functions together. Existing suspended portals retain their
ordinary detached scans. Index updates, equality scans, extended
execution, unproven cuts and more complex plans keep their leases.

## Current order and retirement after stage 6

Read the original caller tables with the changes below. The stages
describe how individual edits and reads work. This section gives the
order across them. An arrow means that both resources may be held
while entering the second. Dropping and rechecking an earlier resource
starts a new interval. Never wait for transaction completion or retry
relation admission from inside a content, tree or WAL critical section.

| Path | Order and required release |
|---|---|
| Frontend and DDL | Register the live operation and acquire relation admission. Revalidate the descriptor under W. An eligible reader keeps admission, its snapshot and its executable state even while it has no tree credit. A replacement needs the existing exclusive gate or the concurrent index drop protocol. |
| Index operations | Acquire distinct public trees in increasing order. Drop W before waiting for a new public lease. Recheck the index set under W with leases held. Builders can enter unpublished constraint and TOAST indexes under W. Writers can reenter their own trees, including during TRUNCATE. A read lease cannot upgrade. The map mutex protects lookup, creation and retirement. Never wait for a lease under it. See the final unlink exception below. |
| DML | Sorted tree leases → optional W for historic capture → heap extension or content → WAL. A batch that needs both takes extension first and then ascending blocks. A newly discovered earlier block is try-only. Release content before index work or XID wait. Reuse an existing page guard for a nested update to that page. |
| Catalog and checkpoint | W → catalog when needed → WAL. C combines W with the catalog lock. Historic publication choice takes a separate catalog mutex under W. A checkpoint keeps the W → WAL barrier. Primary snapshot capture settles pending transactions under WAL before inspecting XIDs. |
| Storage | WAL → optional lifecycle barrier → fork → registry → borrow bookkeeping. Pin under the registry, release it before waiting for a fork, release the I/O mutex before the pin. A private cold miss drops WAL before I/O, drops the pin before returning to WAL and rechecks both versions. No registry wait spans I/O or a drain. |
| Close and reset | The lifecycle mutex excludes overlapping drains. A drain blocks admission of new fork pins and waits outside the registry for the last user. Forget holds main before visibility, through unlink. Reset retires version pins before writes. An outstanding editor sees a new generation or a retired file. |
| Code reload | Close admission under the reload run mutex. Adopt active frontend frames, drain them, then check parked and suspended executable owners. Reopen admission before waiting for a parked owner. Acquire definition exclusion only after the drain. Storage reset and code reload have different lifetimes. |

### Unlink and tree retirement

[PostgreSQL buffer invalidation](../backend/storage/buffer/bufmgr.c#L4775)
requires higher layers to stop new users before discarding blocks.
[File removal](../backend/storage/smgr/smgr.c#L548) closes forks and
invalidates other backends before unlink. Our address space shares
the registry. [Forget](backend/storage/smgr.lisp) invalidates the
cache and pins, closes both forks, unlinks them, then releases the
fork and lifecycle mutexes before discarding FSM and tree state.

The final call to `btree-forget` is an exception to the usual tree-first
order. [Durable catalog publication](backend/storage/wal-catalog-publication.lisp)
can still own WAL. There must be no conflicting user to wait for.
For a public relation the DDL gate drains earlier users. For
[concurrent index removal](../backend/catalog/index.c#L2298) the two
cohorts drain users of the old states and the dead index is ineligible
for new scans or writes. Private build failures clean up unpublished
nodes. Startup and full catalog replay exclude live operations.
Row-only standby replay cannot apply a catalog terminal.

A zero reader count alone is insufficient. A caller can retain a
reference between looking up the state and acquiring its lease, or
between two range refills. Keep the existing retirement protocol.
TRUNCATE resets the contents using the same physical node in Lisp.
It acquires sorted tree ownership before W and reenters it to initialize
the indexes. [C truncation](../backend/storage/smgr/smgr.c#L875)
also invalidates removed pages before changing the underlying files.

### Changes to the caller tables

There are now 283 explicit W/C/I/R/L/S sites in 234 forms across
59 modules. The counts in that order are 168, 50, 12, 13, 1 and 39.
S still includes one direct acquisition for storage initialization
on reload. In the following changes the letters show source order
within a form. Repetitions include separate branches. The original
tables still give the other direct callers. The WAL table gains
one P site in [buf-read-optimistic-miss](backend/storage/bufmgr.lisp).
That makes 317 sites in 266 forms, with 233 M, 12 P, 14 B, 27 K
and 31 F.

| Module | Guard sequence | Direct forms |
|---|---|---|
| [heapam](backend/access/heap/heapam.lisp) | remove W | `heapam-delete-page-candidates`, `heapam-delete-tid`, `heapam-set-ctid`, `undo-heap-to-savepoint` |
| [heapam](backend/access/heap/heapam.lisp) | add W | `with-dml-publication-lock` |
| [vacuumlazy](backend/access/vacuum/vacuumlazy.lisp) | remove W | `try-vacuum-page-publication` |
| [exec_insert](backend/executor/exec_insert.lisp) | W → R | `capture-insert-indexes` |
| [exec_insert](backend/executor/exec_insert.lisp) | remove W | `insert-tuple-with-unique`, `publish-indexed-insert-batch` |
| [exec_insert](backend/executor/exec_insert.lisp) | add R | `insert-indexes-current-p` |
| [exec_subplan_dml](backend/executor/exec_subplan_dml.lisp) | W → R | `inline-heap-insert-target-p` |
| [exec_subplan_dml](backend/executor/exec_subplan_dml.lisp) | remove W | `publish-inline-heap-insert-batch`, `try-inline-unique-update` |
| [exec_toast](backend/executor/exec_toast.lisp) | W → R | `delete-toast-pointers` |
| [bufmgr](backend/storage/bufmgr.lisp) | S → SSS | `buf-read-clean-page` |
| [bufmgr](backend/storage/bufmgr.lisp) | add S | `buf-read-clean-scratch`, `buf-read-optimistic-miss` |
| [smgr](backend/storage/smgr.lisp) | remove S | `smgr-extend`, `smgr-fsync-all`, `smgr-nblocks`, `smgr-read`, `smgr-write`, `smgr-write-page-run` |
| [smgr](backend/storage/smgr.lisp) | S → SS | `smgr-forget`, `smgr-reset-fork` |
| [smgr](backend/storage/smgr.lisp) | add S | `smgr-detach-deferred-pages-locked`, `smgr-finish-write`, `smgr-read-clean-home`, `smgr-read-window-page`, `smgr-start-write`, `smgr-take-read-buffer`, `smgr-write-page-locked` |
| [smgr](backend/storage/smgr.lisp) | add SS | `smgr-drain-deferred-pages` |
| [exec_joined_dml](backend/executor/exec_joined_dml.lisp) | add R | `delete-candidate-blocks` |
| [page-locks](backend/storage/page-locks.lisp) | add S | `call-with-page-lock-pin`, `current-page-generation`, `note-wal-page-change`, `pin-page-lock` |
| [smgr-forks](backend/storage/smgr-forks.lisp) | add S | `smgr-pin-fork`, `smgr-unpin-fork` |
| [smgr-forks](backend/storage/smgr-forks.lisp) | add SS | `call-with-drained-smgr` |

A separate pass traced calls to the fork, drain, page, publication,
invalidation and tree entry points in these modules. It found 95
direct sites in 80 forms. The count excludes indirect calls such as
the retirement callback in `smgr-forget`. Nested calls, assertions,
saved mutexes, and callers that already own the lock need separate
review. These counts describe the source. Use the wait and hold
measurements to assess contention.

Remove `*buffer-lock*` and `with-buffer-lock`. Neither had a caller.
The registry protects membership, borrowed pages stay immutable,
content guards protect edits and WAL protects the published version.
Keep the actual write mutex in `dml-unique-equality-index` and
`simple-update-toast-demand`. Changing W to R would retain the same
exclusion and change token invalidation. It would buy no overlap.

### Reload and restart

Use a fresh image when upgrading across the fork, read-window and
observation layout changes in stages 2 and 4. The on-disk format
did not change. From stage 5 the last removal can be loaded in place.
A live image may retain the old binding and macro until restart.
No execution path needs to call or unbind either one.

The [lifecycle test](t/concurrency-ownership.py) compares SQL effects
with a C cursor after the fourth fetched row. On Lisp the reader pauses
after looking up the state but before its first lease, or on its fourth
private TID between leases. In both gaps it has no credit. Require
registered blockers and an independent commit while DDL waits. Check
old state identity, generation and owners before and after the wait.
TRUNCATE advances the generation even after rollback. DROP rollback
preserves the original state. A committed removal or rewrite retires it.
After replacement or recreation, a fresh indexed read must match an
independent heap scan.

The reload case lets the same reader proceed only after the reload
owner closes admission and adopts its frontend credit. The reader
restores the original functions before that wait. Verify the reader's
result, the new function definition and the unchanged server PID, then
exercise a fresh writer and reader. PostgreSQL's configuration reload
does not replace executable code. This check is specific to Lisp.

## Cancelling a relation or transaction wait

[Statement cancellation](backend/postmaster/postmaster.lisp) sets the
pending flag while holding the live-operation mutex and then the
backend's frame mutex. Wake the reload gate there. Release both mutexes
before trying the [relation wait queue](backend/access/transam/xact-lock-state.lisp).
Try its raw mutex once so the sender neither waits for the target nor
transfers local reader slots. Broadcast only if the target has a
registered dependency. Each waiter still checks its own interrupts and
blockers under the usual protocol. Only the target consumes its flag.

[C sets a per-backend latch](../backend/tcop/postgres.c#L3159) that
[lock waits observe](../backend/storage/lmgr/proc.c#L1515). The Lisp
condition variable is shared. A cancel request can race with wait
registration or find the mutex busy. Keep the pending flag and the
bounded interrupt poll. A missed notification can still cost about
100 ms. Cancellation never grants a lock or removes a dependency on
behalf of another thread.

## Shutdown during reload

A backend can reach EOF while a reload has closed admission. Once the
[connection handler](backend/tcop/connection.lisp) starts teardown,
[administrative termination](backend/utils/backend-wait.lisp) can wake
it without unwinding its cleanup. Ordinary termination still waits for
admission. Fast shutdown wakes the entire gate, including connections
that have yet to register. Check for shutdown before admission and after
each wake. Leave the gate mutex before handing an open transaction to
[the main thread](backend/postmaster/postmaster.lisp). It retires those
transactions after clients drain and before the shutdown checkpoint.
A frozen physical sender keeps its designated shutdown lane.

[C defers interrupts during process exit](../backend/storage/ipc/ipc.c#L166)
and [checks for blocked client writes](../backend/tcop/postgres.c#L561).
The Lisp server gives a selected error one second to reach the socket,
including the final flush. Repeated termination requests cannot replace
that response. An ordinary final flush remains interruptible. Close the
stream without retrying an interrupted write, unregister the backend,
then release the connection slot.

## B-tree lease admission

The [tree](backend/access/btree/btree.lisp) has no sibling links.
Readers keep a stable path under a shared lease. Writers own the
whole tree. C can [continue across splits](../backend/access/nbtree/README#L63)
with a different page and traversal protocol.

Use a fresh image when upgrading to the queued lock state. Its structure
layout changed. A reload retains the old per-tree objects. The page and
WAL formats are unchanged. Reload within the new layout preserves the
registry and the usual admission rules.

Under the tree's state mutex, new callers enter directly if there is
no conflict or queue. Otherwise each adds a request with a private
condition variable. An active writer excludes every new request.
If the head is a writer, it can enter once all readers drain. If it
is a reader, all readers up to the first writer can enter together.
The same test selects whom to notify and who can enter. A wakeup
invites the waiter to retry.
Only the requesting thread can claim its lease. It keeps its place
until it holds the lease or withdraws. Later conflicting requests
cannot pass it. Progress still depends on earlier holders releasing
and runnable waiters getting CPU time.

Reentry bypasses the queue. A writer can reenter for either mode.
A reader can nest a read even with a writer waiting for its outer
lease. Forbid upgrades from reader to writer. Keep the existing
ascending relfilenode order when taking leases on multiple trees.

Mask interrupts while linking a request and while recording ownership
and unlinking it. On cancellation a condition wait may unwind without
the mutex. After leaving that scope, reacquire the mutex to withdraw
and notify the newly eligible group. Removing a writer between two
readers can admit the second while the first still holds its lease.
When releasing an owner, finish the release and wakeups before reporting
any deadline that interrupted mutex acquisition.

The targeted cancellation wake above applies to relation and transaction
waits. A tree waiter checks for interrupts on each wakeup. A statement
cancellation can wait for the next 100 ms poll plus scheduling time.

The ordering follows the [earlier-conflict rule](../backend/storage/lmgr/README#L383)
for C heavyweight locks. Those queues also allow deadlock reordering.
[Lightweight lock wakeup](../backend/storage/lmgr/lwlock.c#L903)
also lets woken callers retry. It can skip an exclusive waiter and
wake shared waiters farther back. The tree queue stops at the first
writer to bound overtaking in both directions.

## GIN and BRIN leases

GIN and BRIN use the same relation-scoped queue and lock order. The
executor registers heap and index lifetimes separately from the short
read leases. A parked portal can give up its leases while retaining its
snapshot. [Refill](backend/executor/exec_index_scan.lisp) can reuse a
cursor only under the same lease. After reacquisition GIN seeks past
the last buffered TID, and BRIN starts at the end of the last buffered
block interval. Neither trusts a page position from the old lease.

A GIN cleanup must remove every reference to an obsolete TID before the
heap slot can be reused. BRIN has no TIDs to remove. A summarizer holds
maintenance admission on the heap and index across its scan. It takes
the index writer lease to install placeholders and again to publish
the merged bounds. Heap writers can widen a placeholder in between.
Readers scan its full range until publication. SQL maintenance detaches
the caller's SELECT leases before admission and rechecks both physical
identities after waiting. An autovacuum stop withdraws a queued request
before committing earlier edits outside the queue mutex.

## Bitmap scans

Before a bitmap scan starts, register every selected index and the heap
under the same admission as an ordinary scan. Acquire lease groups in
relfilenode order. A stale input invalidates the combination. Use the
full heap predicate if a source can no longer be trusted. Each scan binds
its map to the heap descriptor, relfilenode, heap generation, storage
incarnation, initial block count and the registered MVCC snapshot.

An input cursor finishes and closes before heap output. Lease groups
follow normal query and portal rules. A parked portal retains snapshot
and relation ownership even after giving up read leases. VACUUM cannot
recycle a version visible to that snapshot. It can recycle an invisible
candidate after collection. A later all-visible bit says nothing about
the old index entry. Check line pointer, snapshot visibility and the
full predicate on every visit. Native UPDATE indexes each new version,
even if the key is unchanged. Heap-only updates would also need chain
traversal. The [paired schedules](t/bitmap.py) exercise both sides of
the DELETE snapshot boundary and observe reuse directly.

Each reader holds at most one borrowed heap page. Close on completion,
early termination, cancellation and error. The maps are private executor
state. Restart reconstructs only the underlying relations from WAL.

## Index-only visibility

Only a live, admitted primary B-tree descent can use an all-visible bit.
[exec_index_only.lisp](backend/executor/exec_index_only.lisp) binds the
observation to one registered snapshot, registration generation, heap
identity and generation, WAL storage incarnation and read lease. A lease
belongs to the current thread. Neither a writer's reentrant lease nor a
replacement token proves that a buffered TID still has its original owner.

* INSERT, COPY and the new versions of UPDATE clear both bits with the
  heap write in `publish-heap-page`. Heap claims, including DELETE and
  updates of the previous version, do the same in `install-heap-claims`.
  VACUUM FULL starts with fresh storage and clears the target page when
  restoring a surviving deleter. Rewrites invalidate the old identity.
* `with-wal-page-batch` publishes heap and VM changes under the WAL lock.
  A deferred byte edit is legal only for an unborrowed page and completes
  before releasing the lock. Other readers get immutable page images.
  A failed batch leaves the old image intact. The VM clear precedes the
  new index TID and release of the index writer lease.
* A DELETE need not insert an index tuple. Its VM clear precedes commit
  visibility and snapshot acquisition, including with asynchronous
  commit. A later delete cannot hide the tuple from a reader that already
  holds that snapshot. Saving WAL flush time does not change this ordering.
* VACUUM certifies committed survivors below the protected horizon.
  Uncommitted insertions, live deletions and dead offsets awaiting index
  cleanup block certification. It publishes dead line pointers, removes
  every index reference durably, then permits reuse. A detached ordinary
  build can certify a page of one old committed inserter without deleters
  while writers and maintenance are excluded. Both paths use the data
  removal horizon. Whole-relation rewrites and replay install new images.
* As in PostgreSQL's `heapam_indexscan.c`, the scan can reuse one VM
  buffer. Here the index lease excludes publication of new entries and
  removal of old ones for the entire observation. The page cache also
  preserves a borrowed VM image across copy-on-write. These mechanisms
  supply the ordering described in C's `visibilitymap_get_status`.
* A clear or missing bit, private replacement, uncertain registration,
  changed identity, lease loss or recovery requires ordinary heap MVCC.
  Closing drops the VM pin. Buffered tails and bitmaps cannot use an old
  proof. Storage errors still propagate. Physical standby reads stay on
  ordinary paths because replay does not take the primary's index leases.

A VM miss decides whether the heap must establish visibility. A live
cursor can still return the values of that exact entry if the heap
confirms the row. A detached TID carries no leaf position. Both the
visibility check and the values then come from the heap.

A DELETE collecting TIDs can copy a page from its private read window
after a WAL miss. Under the storage lock the window must still match the
storage domain, file and generation, with no deferred overwrite owner.
The copy goes through the normal page integrity checks. Dirty page reuse
is separate. A page must be free of borrowers before recycling. Only a
private page that never reached a reader, or an exclusive staging buffer
whose bytes have reached the spill file, may bypass the borrower check.
A new heap or B-tree page clears the entire recycled vector before use.

## Partition reader admission

A [parent scan](backend/executor/exec_partition.lisp) can have no matching
children. Register the parent OID as a reader even in that case. Its
catalog entry owns no heap. Child heaps and the other relations in the
query enter the same grant. A retained portal keeps those readers until
the owning transaction releases them.

1. Capture the catalog generation before expanding the query. Resolve
   leaf names against their bound OIDs under the catalog read lock.
   Release it before queuing any relation request.
2. [Check the captured generation](backend/access/transam/xact-relation-locks.lisp)
   while the relation registry still protects the grant, after conflicts
   drain and before installing any reader. This check can withdraw the
   request. It must never enter the catalog or take the write lock.
3. Revalidate physical identities under the catalog read lock after the
   grant. Keep output, snapshot changes and routine side effects outside
   the retry path. Repeated publication can exhaust the bounded retries
   and return `40001`.
4. Acquire the execution snapshot at the statement's normal boundary.
   A read-committed SELECT can see a leaf committed while it waited.
   COPY uses the utility statement's snapshot. A stable routine uses
   its caller's snapshot, while a volatile routine can take a new one
   for each SQL command.

An inline candidate with a single SQL query may need parent locks even
if the body proves too complex to inline. Obtain them with the caller's
readers. During execution the routine registers the leaves selected by
its actual parameters. Ignore arms discarded by constant folding before
probing the routine. Replanning one command inside a routine must never
repeat a previous command.

## Partition writer admission

A [routed write](backend/executor/exec_partition.lisp) registers the
logical parent, source readers, possible destination heaps and their
TOAST relations together. A simple INSERT with a known, already typed key
can restrict the destinations. A key-changing UPDATE may scan one leaf
and write any leaf. Resolve a bound portal's destinations again at Execute.
Its saved source set includes the case where Bind found no leaves.

Retry only a failed initial admission. Once admitted, a writer can call a
volatile routine, consume a COPY stream or emit RETURNING rows. Repeating
the statement would repeat those effects. A read-committed write takes its
execution snapshot after the grant. COPY keeps the utility snapshot.
An active routing operation blocks changes to its own hierarchy in the
same session. A dormant Bind can retain its scans across an added leaf.

* Recheck the old tuple under the source heap lock. Mark a successful move
  in the same page edit as the deleting XID, using PostgreSQL's reserved
  moved-partitions TID. Ordinary deletes restore the tuple's own TID.
  Check the marker only after establishing that its XID committed.
* Release the source page before inserting into the destination. A
  conflicting writer waits on the transaction. An error in the destination
  rolls back both changes. A page batch that has already claimed its source
  can fall back to individual destination inserts without another delete.
* Grouped probes of a single unique B-tree hold its writer lease through
  insertion. Slot hints expire at a split. Route any remaining keys from
  the new root before using leaf hints again.

## Partition DDL admission

[ATTACH](backend/executor/exec_partition_ddl.lisp) can add an interval
while readers use the old set. Take the parent's row type OID as a
metadata gate and the candidate heap's exclusive gate together. The
allocator gives storage, relation and row type OIDs distinct identities.
The parent OID stays open for existing scans. Blocking DETACH also takes
the parent OID exclusively. Neither parent identity is a storage target.

1. Recheck the OIDs and candidate storage after admission. Check bounds
   against the current parent. Hold the candidate through commit, including
   the scans that check rows and build missing indexes. Use a fresh
   snapshot so validation sees writes that committed during the wait.
2. [Expand a set of tables](backend/executor/exec_simple.lisp) under the
   write lock for TRUNCATE, DROP or a hierarchy index build. Capture
   membership and physical file identities there, then leave the lock
   before requesting the whole group. Include a surviving parent when
   removing or renaming its child. If the set changes during the wait,
   restore the transaction's earlier grants before trying again.
3. An ordinary DROP or ALTER can queue for a standalone table that has
   since become a leaf. Before any mutation, unwind the ordinary gates
   and enter transactional DDL with the original identities. A reused
   name cannot redirect the operation. VACUUM and ANALYZE likewise
   recheck the descriptor after admission. A rewrite needs the current
   set of indexes as well as the heap.
4. A retained portal can still name a leaf detached in its own session.
   Keep the source mapping captured at Bind. Reserve possible destinations
   through the original parent at Execute, even when pruning the current
   ranges would now find no source. A same-session rename preserves the
   OID. DROP and TRUNCATE must check for active use before removing or
   replacing storage.

## Partition and logical capture admission

The first logical slot activation checks the committed catalog and the current
session's staged tables while holding write exclusion. It publishes provisional
logical capture before releasing that lock. Partition DDL checks active
subscriber ownership at admission and again during catalog publication. A
transaction that staged a parent before a slot activated fails its commit. A
slot requested after the parent commits fails before capture or slot creation.

The native subscriber reads source identity and eligibility before creating
target progress. Standard mode probes a native source on a startup SQL connection,
then validates its effective publication before creating target intent. The
optional native probe runs outside the imported C copy snapshot. Later standard
stream Relation messages outside the validated table list stop the worker. The
slot lifecycle mutex spans guarded retirement of an
inactive, unconfirmed native copy slot and the replacement's success reply.
The snapshot registry and WAL mutex protect the exact slot and its importers
during retirement. The subscriber cannot hold a lock across the source and
target servers, so a later source change is checked again by slot activation.
