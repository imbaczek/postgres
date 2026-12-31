[Development TODO](TODO.md) · [Benchmarking](BENCHMARKING.md)

## Development and format notes

### Architecture decisions

- The [supported native formats](PHYSICAL-HA.md#supported-native-formats) table
  and [producer inventory](#milestone-0-producer-inventory) govern development
  upgrades. Retired formats need matching older code for export or migration.
  Native WAL and physical replication have their own on-disk and wire formats.
- Push and pull preserve their row lifetimes while sharing SQL operator
  semantics. Coercion follows the caller's SQL context, and expression
  traversal enters nested scopes only at their executable boundaries.
- Execution owners hold readers, snapshots and cursors through cleanup.
  Suspended portals retain their execution until retirement. Reload uses
  live-operation exclusion, and layout cutovers require a restart.
- WAL record framing, batch validation and replay fact derivation precede
  publication. Primary FIFO settlement and redo each retain their ordering,
  and selected EOR remains a separate validated transition.
- Shared metadata codecs preserve canonical bytes and checksums. Journal
  readers accept a proven complete prefix, while domain owners validate and
  publish the adoption or reseed steps.
- ASDF dependencies and package imports follow the verified interfaces.
  Fixture owners retain cleanup authority. The combined test runner reports
  both harnesses, and independent C and wire probes check protocol and SQL behavior.

Consult the corresponding PostgreSQL C implementation during planning and
implementation. Work REPL-first with SLIME or Sly and use cl-mcp for Lisp edits.
Use tilth or a code-search MCP for other code. Use cl-spec and Rove where useful
for new tests. Luna max reviews checkpoints and Sol high reviews major
milestones and full diffs. Consult Sol xhigh when uncertain and Astra high on
exceptionally difficult issues. After implementation, have Sol medium look for
macros that centralize invariants and reduce repetition. Refactor production
functions longer than 120 lines. In the polish pass, check naming, vacuous
assertions and error checks, unnecessary complexity, and duplication. Document
why existing code could not meet the need when a new implementation is required.

### Milestone 0 producer inventory

| Audit item | Current writer or owner | Compatibility and acceptance evidence |
|---|---|---|
| B1 | [Native WAL encoder](backend/storage/wal-record.lisp) | `wal-encode-record` stamps version 8. The maintenance replay, lineage byte preservation and receive byte preservation fixtures now use the current writer. |
| B2 | [Primary WAL control encoder](backend/storage/wal-checkpoint.lisp) | `wal-encode-control-image` writes PGWAL6, including variants for lifecycle metadata, retained references, resources, native checksums, and a local CLOG extent. |
| B3 | [Checkpoint codec](backend/storage/wal-checkpoint.lisp) | The current checkpoint payload is PGCKPT02. Its optional flags carry transaction and resource state used by current startup and recovery. |
| B4 | [B-tree page construction](backend/access/btree/btree.lisp) | New pages set their type via `+pd-flags-off+`. The current reader rejects the historical byte-8 layout. |
| B5 | [CREATE PUBLICATION](backend/executor/exec_sequence_publication.lisp) and the [catalog codec](backend/catalog/catalog-codec.lisp) | Creation allocates the OID before catalog publication. Startup requires stored OIDs. |
| B6 | [Catalog codec](backend/catalog/catalog-codec.lisp) | Fresh catalogs allocate a cluster identity. `catalog-to-sexp` persists it, and `catalog-from-sexp` requires it. |
| B7 | [Slot encoder](backend/storage/wal-slot-persistence.lisp) and [logical slot state codec](backend/replication/logical-slot-state.lisp) | The current producer can emit PGSLOT4 or PGSLOT5. Provenance and explicit loss causes use PGSLOT6, and child ownership uses PGSLOT7. |
| B8 | [Source pin encoder](backend/replication/physical-source.lisp) | Ordinary source pins use PGPHYSPIN2. Follow pins have a separate encoder. |
| B9 | [Receive control codec](backend/replication/physical-store.lisp) | The writer uses PGPHYS03 at 68, 80, or 96 bytes for base control, history selection, and retained-root identity. |
| B10 | [Recovery control codec](backend/replication/physical-recovery.lisp) | The writer uses version 3 for ordinary phases and version 4 for pending promotion. Current extensions, including retained identity, policy intents and source facts, stay within those versions. |
| B11 | [Physical backup writer](backend/replication/physical-bootstrap.lisp) | New backup manifests use version 3 with explicit checkpoint start, derived from the checkpoint record. |
| B12 | [Restartpoint generation codec](backend/replication/physical-restartpoint.lisp) | Standby publication and logical-copy source proof emit PGRPGEN2 with metadata version 4. The XID process fixture constructs retired generations independently to test startup rejection. |
| B13 | [Live-operation admission](backend/tcop/control.lisp) | In `87b987c4be0`, the gate closes and reopens with a quiescence owner token. Cold restart crosses the image layout boundary. Six strict checks covered borrowed admission, unwind, canceled drain, and terminal shutdown. |
| B14 | [Backend transaction spool](backend/access/transam/xact.lisp) | In `509bc1c6992`, the backend owns a spool for logical row changes. Cold restart crosses the layout boundary. Live capture verified rollback, disconnect, restart, and corrupt spool refusal. |
| B15 | [Owned CLOG completion](backend/access/transam/clog.lisp) | In `0dbafd57add`, legacy fixture calls moved to owned completion. Strict CLOG tests, live commit receipts, and asynchronous commit verified tag checks, failure cleanup, and restart. |
| B16 | [Physical SELECT plans](backend/executor/exec_plan.lisp) | In `05af2a42ac8c`, the uncalled collectors and streaming wrappers were removed. The former test-only caller executes a live plan. Live joins retain the scan and result-row helpers. |
| B17 | [Extended statements and portals](backend/tcop/extended-query.lisp) | In `0ebd131b2eb`, metadata moved to its statement or portal. Cold restart crosses the layout boundary. Live portal lifecycle and C protocol comparisons verified cleanup, suspension, and result-type checks. |
| B18 | [WAL initialization](backend/storage/wal-startup.lisp) | Fresh and existing serving clusters require qualified filenames. In `96d4aa5d8ba`, filename encoding, lineage scanning, and logical reading accept only that namespace. The startup guard still recognizes retired filenames for refusal. A physical base copy preserves the source control and copies qualified WAL entries. |


See the [format cutover notes](COMPLETED.md#native-format-cutovers-and-implementation-notes)
for implementation and verification history.
