[Development TODO](TODO.md) · [Benchmarking](BENCHMARKING.md)

## Open development tasks

- [x] Preserve foreground table descriptors across maintenance option changes.
  At `7a3b6b5704f`, an indexed lookup queued behind `ALTER TABLE … RESET
  (autovacuum_enabled)` could fail with `42P01`. The catalog now installs
  the options and definition revision on the original descriptor at durable
  commit. A structural change or heap replacement still invalidates the plan.
  [Queued lookups and writes](t/concurrent-index-ddl.py) cover SET, RESET,
  rollback, a skipped column addition, a warmed Bind and DROP/recreate.
  [Automatic maintenance](t/autoanalyze.py) checks the selected revision
  after admission so a new policy cannot use a previous density estimate.
  PostgreSQL [takes ShareUpdateExclusiveLock](../backend/access/common/reloptions.c#L164)
  for this option. Lisp retains its exclusive DDL gate, so readers can wait
  for commit.

- [ ] Complete Common Lisp ARE coverage for patterns that still use the
  optional C fallback. Extend the paired tests against C PostgreSQL and
  remove the adapter build and `PG_LISP_REGEX_LIBRARY` once the fallback
  is unnecessary.

- [ ] Enforce acyclic dependencies between Lisp modules in CI.
  Build from a clean ASDF cache to catch load-order problems. ASDF already
  rejects cycles in declared build dependencies. Add a source-level check
  that maps symbols to their defining modules and checks cross-module
  function calls, macro uses, and references to types and special variables
  against explicit dependency directions. Package imports alone miss edges
  because many modules share the `pg` package. Report cycles with their
  dependency paths and source locations. Define how dynamic calls and
  registration hooks declare dependencies that static analysis cannot infer.
  Keep mutual recursion within a module valid.

- [ ] Qualify native CRC32C on physical ARM hardware.
  Native WAL and storage checksums now use Castagnoli CRC32C, without an IEEE
  legacy reader. Existing development data with IEEE checksums is incompatible;
  the native WAL layout version remains 8. Physical Graviton/Mac performance
  and the macOS runtime feature probe still need hardware qualification. Swap
  validation evidence is recorded in
  `../pg-ha-artifacts/crc32c-swap-20261111/summary.json`.
  Earlier benchmark and emulated portability evidence:
  `../pg-ha-artifacts/crc32c-comparison-20261111-111649/summary.json`
  and `../pg-ha-artifacts/crc32-arm64-portability-20261111/summary.json`.

- [ ] Finish target reseed follow handoff and startup reconciliation.
  Persist the target's follow intent and inert configuration before source
  settlement. Reconcile the source outcome and activate follow only after the
  required durable checks; retire installation fences during startup reconciliation.

- [ ] Activate settled target follow and retire startup fences. The pure active
  configuration derivation and optional activation/retirement codecs are
  implemented. They preserve historical predecessors, reject inode aliases and
  advance only exact prefixes. Retirement uses the actual attempt identity order
  (device, inode, mode, uid, nlink, size, mtime, ctime). A producer-backed
  regression covers that boundary. Validation passed 53 selected tests with
  611 assertions, strict cold compilation of 226 production files, and a normal
  formatter check of all nine changed Lisp/ASDF files. Luna checkpoint and Sol
  full-diff reviews passed; the Sol refactoring review found no worthwhile
  extraction. Source documentation was reviewed separately.
  The pure activation overlay now checks the exact captured active image and
  describes the two configuration moves and all three inventory prefixes,
  preserving every historical receive/history/recovery object and unused
  image. A shared position-move helper centralizes unique-source and
  empty-destination checks. Validation passed 19 selected tests with 206
  assertions, strict cold compilation of 228 production files and formatting
  of five Lisp/ASDF files. The property passed 100 trials each at seeds 131
  and 654776489432024191, digest `fnv1a64-v1:ea8ff940de7008c7`; input
  coverage and rejection counts were not measured. Static prefix descriptions
  grant no filesystem or startup authority. Evidence: `plan-contract-check.json`,
  `plan-refactor-regression-check.json`, `plan-refactor-cold-check.json` and
  `plan-refactor-format-check.json` in the activation artifact directory.
  Read-only filesystem proofs now check the active image and exact mapped
  names, identities and bytes at all three move prefixes. Building output
  admits only absence or a complete canonical private image; partial and
  conflicting entries stay fenced. Both layout wrappers share the filesystem
  proof while keeping their separate plans and owner checks. Validation passed 10
  selected tests with 270 assertions, including all five fixture geometries,
  strict cold compilation of 229 production files and five-file formatting.
  The tests construct proposed layouts without publishing activation intent.
  Evidence: `layout-refactor-regression-check.json`,
  `layout-refactor-cold-check.json` and `layout-format-check.json` in the
  activation artifact directory.
  The activation context now binds the actual journal, install and attempt
  snapshots to held directories. It checks the observed move prefix, the
  original base and receive state, and the pending or active control at its
  prescribed location. Publication requires the exact original PREMANIFEST
  attempt. Beginning activation checks future journal capacity and publishes
  Building intent before creating active output. Repeating Building preserves
  the journal inode.
  Recovery promotes the exact next complete Building temporary and
  preserves partial or conflicting state. Installation and activation share
  predecessor acquisition while keeping their own context and admission rules.
  Fresh verification passed 30 selected tests with 641 assertions, strict cold
  compilation of 231 production files and eight-file formatting. This includes
  Building publication across all five geometries, semantic checks at all three
  actual move prefixes, attempt and snapshot changes, frozen-candidate checks,
  journal cuts and preservation of unrelated namespace entries. See
  `context-final-check.json` in the activation artifact directory.
  Local Staged publication now holds and rechecks the active file descriptor
  across file, staged-directory, workspace and ancestor syncs. A scoped witness
  binds the captured entry and statx row through publication. Complete Staged
  temporary recovery checks the proposed entry before syncing, resyncs that
  same file and rechecks the proof before promotion. Partial and conflicting
  files stay fenced. Staged describes durable local output.
  Fresh verification passed 42 selected tests with 878 assertions, strict cold
  compilation of 231 production files and five-file formatting. Coverage
  includes all five geometries, nine output/directory sync cuts, five journal
  cuts, partial and invalid output, replacement and same-byte mutation, abort,
  three injected fsync failures and the earlier regressions. The transition
  property passed 100 trials each at seeds 134 and 135 with definition digest
  `fnv1a64-v1:0d476da5846170de`. Input coverage and rejection counts were not
  measured. See `staging-final-check.json` in the activation artifact directory.
  A read-only Staged/0 source probe now reconnects through the frozen route,
  repeats writer/history/flush checks and retries the exact selected allocation.
  It compares the full canonical anchor and detached local journal, attempt,
  install, plan and active-file observations around network work and client
  close. The owner stays busy through cleanup and keeps its certainty on failure.
  Fresh verification passed 12 selected regressions with 236 assertions,
  including exact retry across all five geometries, lost replies, source changes,
  local same-byte writes and admission fencing. Strict cold compilation passed
  231 production files and three-file formatting preserved reader forms.
  A 13-action native matrix verified exact selected READY retry after a real
  CLOSED handoff and source restart, wrong generation/name rejection and
  rejection of unready, replaced, canceled and absent pins. Those pin faults
  were controlled runtime injections. See `source-probe-final-check.json`.
  Initial Activating/0 publication now consumes the fresh source observation
  in a private owner/context/thread-bound authority. It freezes the original
  snapshot, full anchor and exact candidate, then adopts one post-rename journal
  snapshot while continuing to check the same local facts. Complete initial
  intent temporaries are checked before network work and require a fresh source
  probe before promotion. Partial or conflicting temporaries stay fenced.
  Committed Activating/0 intent retries offline and preserves its journal inode.
  A shared read-only observation helper keeps the owner busy through client
  cleanup. Failed public recovery retains the earlier owner uncertainty fence.
  Verification passed 15 selected regressions with 333 assertions. The affected
  paths passed nine fresh-process reruns with 260 assertions after the helper
  extraction. Strict cold compilation passed 231 production files, and four-file
  formatting preserved reader forms. The pure transition property passed 100
  trials each at seeds 136 and 137 with digest `fnv1a64-v1:72f99318105004ca`.
  Its generator selects two fixture variants. Input coverage and rejection
  counts were not measured. A ten-action native run verified an actual SIGKILL
  after temporary fsync, source-offline recovery refusal with preserved files,
  fresh-source recovery through the selected CLOSED pin, and offline committed
  intent retry. See `intent-final-check.json` in the activation artifact directory.
  The two local control moves and Active/2 publication are complete. Each move
  holds the captured file through canonical byte and metadata checks, a
  no-replace rename, and file and parent-directory synchronization. A layout
  one move ahead of its journal is rechecked and resynced before progress is
  published. After durable Activating/0, local completion and recovery work
  offline. A private progress witness freezes the exact next transition and
  synced facts and permits one published snapshot adoption. It starts after
  the initial source authority scope ends. Complete progress temporaries stay
  open and are checked before and around resync and promotion.
  Verification passed 22 selected regressions with 992 assertions, including
  all five move geometries, every file and parent sync cut, all three progress
  journal transitions, late destination collisions, temporary substitution,
  same-byte writes, witness misuse and earlier recovery paths. Strict cold
  compilation passed 231 production files without warnings. Property seeds
  138 and 139 passed 100 trials each under `fnv1a64-v1:5528779e6984029d`.
  The generator selects two fixture variants and checks all three transitions
  per trial. Input coverage and rejection counts remain unmeasured.
  Fourteen native actions passed with three expected target SIGKILLs and
  source-offline local completion. They preserved the original quarantined
  bytes and unrelated file facts across the target, workspace and auxiliary trees.
  See `progress-final-check.json` and `progress-native-v3/acceptance-check.json`.
  The follow-up recovery audit now resyncs a one-ahead move before final
  journal stabilization, rejects an aborted attempt before syncing, and
  excludes nested moves during publication or another move. Fresh acceptance
  passed 27 selected heads with 1,046 assertions, a 231-file warning-free cold
  compile and a fresh rerun of the 14-action native crash sequence. Evidence is
  `stable-recovery-check.json`. Process crashes and injected sync failures
  leave filesystem power-loss qualification and writeback-error policy open.
  A read-only archived install reader now checks a separate container while
  retaining the PGDATA root binding and existing root-reader behavior. It
  requires a canonical terminal image and rejects a root/container alias.
  Five focused heads passed 54 assertions, including same-byte name replacement;
  strict cold compilation passed 231 files. The retirement scope must still
  prove the actual saved-directory role before acting on this observation.
  Pure retirement plans now derive the fixed install-then-attempt archive
  layouts from Active/2. Static layout descriptions remain separate from the
  recorded-progress check. For Retiring, that check permits the recorded prefix
  or one move ahead.
  Verification passed 17 selected heads with 298 assertions, 232-file cold
  compilation, and 100 property trials each at seeds 140 and 141. Input coverage
  was not collected. Actual archive observation and startup authority remain open.
  Attempt-file observation now binds the decoded record, byte digest and
  identity from one held descriptor. It checks the exact original PREMANIFEST record, mount,
  nanosecond file facts and observed prefix. Frozen root references remain exact;
  an archived reference permits only ctime to change. Verification passed 17
  selected heads with 332 assertions, including legacy real SIGKILL recovery,
  233-file cold compilation, and a separate cross-mount refusal experiment.
  The actual saved-directory role and complete namespace proof remain open.
  A borrowed-descriptor layout observer now binds the final follow snapshot,
  derives the unique archive prefix from all ten directory inventories, and
  checks saved-directory identity, frozen journals and reconstructed base/config
  images around the proof. It rejects follow temporaries and PID entries.
  Verification passed 14 unique heads with 357 assertions, 234-file cold
  compilation and live reload. Fixtures manually construct activation and archive
  layouts. Acquisition, guard ownership, active receive-store semantics and startup
  authorization remain open.
  Archive retirement and startup admission remain open. START must check
  current source state and retention floors again.

- [ ] Retain source WAL across remote reseed capture and follow handoff.
  Save the original request identity before creating its private bootstrap pin;
  bind the actual verified base and manifest, and support STATUS and checked
  ABORT even when the client never received a manifest. Persist cancellation
  before releasing retention so delayed requests cannot recreate a canceled
  attempt. Keep the source pin until a matching ready follow pin and durable
  target follow configuration own retention. Interrupted attempts must not
  silently recapture a different base under the same identity.

- [ ] Add explicit reconciliation for a partial cancellation attempt temporary.
  A valid final attempt can identify the original source, but existing recovery
  keeps a partial or malformed `physical-reseed.attempt.tmp` fenced before RPC.
  Design and review a cancellation-only recovery under the root lock, with exact
  private temporary inode checks and parent sync, followed by durable ABORTING
  before ABORT. Complete canonical forward temporaries keep existing recovery.
  A partial temporary without a valid final attempt lacks a trusted source route.
  Cover publication cuts under both initial-install cleanup and future moved-PID
  install ownership, preserving startup fences and the original request.

- [ ] Install a full reseed image while preserving the opaque old data tree.
  Introduce a separate `physical-reseed.install` plan and install owner. Select
  that owner whenever a valid install journal exists, including before the first
  move; do not grant clean-adoption authority or require clean control/WAL facts
  from the divergent target. Reverify the external stage and source READY, clone
  a separate incoming image, and verify its exact inventory before publishing
  the immutable move plan. Bind the original attempt, request, frozen source,
  root/lock identities and all workspace identities.
  Preserve the root lock and attempt fence in place. Move the other original
  top-level entries, including the original PID inode, into a private external
  quarantine on the same mount. Treat dirty contents and symlinks as opaque;
  do not parse or follow them. Use checked no-replace renames and sync both
  parents before recording each completed step. Recovery may accept the recorded
  namespace or exactly one proven planned rename ahead; both/neither locations,
  changed identity or ambiguous progress must fail closed.
  The install owner must check the original PID bytes, inode and stopped-process
  evidence at the location derived from the journal, with absence at the other
  location. An actual rename probe preserved bytes and identity fields 1–7 but
  changed field 8, ctime. After a journal-proven PID move, permit only that saved
  ctime difference; still stabilize the current complete lstat/descriptor/lstat
  identity and retain the attempt's original local facts unchanged. The ordinary
  stopped owner must keep its exact original root-PID check.
  STATUS/checked ABORT must remain usable under this owner even if the
  stage or incoming image is damaged. Advancing installation requires healthy
  image evidence; remote cleanup does not. Keep the attempt/install startup
  fences after installation or cancellation, retain the old tree, and do not
  roll back or permit writable startup automatically. Real follow-successor
  handoff and terminal startup reconciliation follow separately.
  Reuse adoption's no-replace rename, mount/sync and one-step-ahead mechanics,
  not its old-tree snapshot, clean proof, codec or ownership validator. Cover
  every move/publication cut, fresh-image reopening and cleanup after the PID
  moves. Sol xhigh design notes are in the reseed-remote evidence file above.
  Bind immutable attempt fields rather than the attempt file's inode: checked
  cancellation republishes that file. A partial initial install temporary must
  still permit cleanup-only ownership after proving the original attempt and
  root PID; it must never grant capture, preparation, moves or startup authority.
  Preserve old hardlinked names independently rather than rejecting shared
  inodes. A rename can change their shared ctime even through an unmoved alias.
  Use stable membership identities across steps and stabilize complete current
  stat observations within each read. Parent directory timestamps, size and link
  count also change during moves; check identity and the expected namespace.
  Keep the PID's stronger byte and identity rule described above.

- [ ] Extend former-primary rejoin beyond the verified native paths. A clean
  former primary has already passed prefix-proved offline adoption, real
  startup fence retirement, catch-up and cold restart (adoption startup evidence
  above). A divergent former primary now also passes journaled reseed after
  deliberate source SIGKILL and manual promotion (`1d19cf6a2d5`). That path
  preserves the old tree and rejoins through pinned Patroni's follow method.
  The clean-adoption interop test starts the installed former primary with
  pinned Patroni 4.1.5, switches it to Patroni-managed follow, and verifies a
  restart with the source offline and replay after reconnect. The fixture uses
  a separate Patroni config directory and explicit HBA and ident file paths.
  Pinned Patroni's policy check also detects a clean former primary past the
  fork when directory removal is enabled, despite native rewind being
  unavailable. The probe preserves the stopped target, then the test rejoins
  through journaled reseed (`e6c2000d8dd`).
  Native rewind now verifies common retained WAL and the fork against an exact
  READY source checkpoint. It reuses complete matching relation files and
  fetches changed files, then verifies the entire image before publication.
  The fixture reopens the persisted capture in a fresh process, installs the
  image, and rejoins through pinned Patroni follow and restart (`c7fc921a907`).
  It covers a clean stopped former primary and its immediate child timeline,
  with writes on both branches and local reuse of an unchanged large relation.
   Native `pg_rewind` now discovers this case over replication and completes
   installation and standby handoff. Direct tests cover config repair with
   `--finish`. Pinned Patroni 4.1.5 invokes the executable through an explicit
   `Rewind.execute` call and follows and restarts the installed standby.
   Stock eligibility and divergence detection now work on a clean stopped
   former primary when all catalog relation pages have verified native CRCs.
   The check scans those pages under the data directory lock. Patroni can
   arm its divergence check before demoting a running primary, so a
   stopped-only scan cannot qualify that path. Stock Patroni's
   `Rewind.ensure_clean_shutdown` can now recover a dirty former primary
   offline, publish a shutdown checkpoint, and preserve the common WAL for
   rewind. The native `pg_checksums --enable` command verifies a stopped
   primary and records its checksum format in durable control. The pinned
   Patroni test arms divergence checking on the running primary and schedules
   offline recovery after a crash with a leader present, then rewinds and
   rejoins. A copied recovery base drops the source's local qualification.
   Native `pg_rewind --resume` passes process crashes before capture, during
   receipt and repair of a READY image, and during journaled install, follow
   configuration, and retirement. The interrupted-receive test retains the
   original stage and file inodes across both kills. A killed repair can leave
   a private replay workspace. Stock Patroni selects `--restore-target-wal`
   from the stopped target's configuration. The live test retrieves missing
   native WAL into a private cache, rejects a truncated archive, and rejoins.
   Stock Patroni also passes its source checkpoint query with no leader hint
   and reads the disabled archive settings through `postgres -C`.
   C pg_rewind builds a changed-page map from target WAL. Native rewind
   reuses whole matching relation files.
  Coordination stays outside this backend work.

- [x] Support schema-qualified INSERT targets such as `INSERT INTO public.t`.
  P13 verifies prepared INSERT into an explicit `public` table with only
  `pg_catalog` on the search path.

- [ ] Match C background WAL write and flush timing and page-rounding policy;
  native eligible cycles currently sync the complete tail under WAL exclusion.

- [ ] Complete the broader synchronous-replication backend contract.
  Persist missing checkpoint policy, freeze, MultiXact, commit-timestamp and
  checksum facts before claiming the complete C checkpoint contract.
  Complete remaining bootstrap and rejoin work, and finish the cold-load audit
  and broader C-style documentation. No coordination is added.

- [ ] Complete native bootstrap and rejoin for the pinned Patroni path. Real
  `Postgresql.follow` and promotion now cover a descendant handoff, ancestry
  rejection and explicit local reseeding (`53b16b79f49`); the oracle has no DCS
  or coordination. Authenticated native export and installation now support the
  default remote Patroni bootstrap clone, with staged publication and cancellation
  cleanup. Prefix-proved offline adoption supplies recovery provenance for
   the clean former primary covered above. The native rewind executable passes
   Patroni eligibility, divergence detection and rejoin on a clean stopped
   former primary. Native `pg_waldump` handles Patroni's two-record checkpoint
   probe on that state. The offline primary recovery command supports
   Patroni's single-user invocation with empty input. The stock crash-recovery
   scheduler is exercised with a supplied leader and no DCS. Other Patroni
   WAL dump queries remain open.
   C physical tooling is incompatible with the native format.
  The complete unchanged Patroni writer oracle now passes, including `hba_file`
  and `ident_file`. These settings accept only disabled or unset values:
  `max_prepared_transactions`,
  `track_commit_timestamp`, `recovery_target`, `recovery_target_lsn`,
  `recovery_target_name`, `recovery_target_time` and `recovery_target_xid`.
  Positive prepared-transaction capacity, commit timestamp tracking and targeted
  recovery remain unimplemented. Keep the complete writer oracle unchanged.
  Ordered trust/reject HBA rules are enforced at startup, with validated reloads
  and active-policy preservation in physical backups. SQL role authorization,
  other methods and selectors, raw-byte names split at 63 UTF-8 bytes, and scoped
  IPv6 addresses remain unsupported. Numeric IPv4 includes C's legacy forms.
  `wal_level` accepts replica and logical; minimal WAL generation remains
  unsupported. Replica uses dynamic logical capture for live or arming slots,
  while logical captures even without slots. Each XID keeps its capture choice.
  `wal_log_hints` accepts on and off; supported native paths have no persistent
   hint-bit writers. Full C hint full-page-image behavior remains open.
  Source effective WAL level and activation status, including WAL/checkpoint
  propagation, remain unimplemented; logical decoding on a standby is unsupported.
  Internal checks now derive shared
  relation-object and owner counts from published registrations and waiting
  requests. Cold startup installs a finite shared object/owner pool together with
  the local resource tuple. `max_locks_per_transaction` now controls sizing and
  reporting, with default 128 and changes pending until restart.
  `max_worker_processes` installs and reports the managed-worker slot capacity;
  changes are pending until restart. The validated prepared-transaction setting
  supplies zero to the installed capacity; implementing two-phase commit remains
  open.
  C sizes a shared pool, not a per-transaction limit.
  Preserve atomic multi-relation admission, repeated
  acquisition, abort/cancellation/disconnect and virtual-reader cleanup.
  Persisted source resource requirements and standby validation now follow
  C's `XLogReportParameters` and `CheckRequiredParameterValues`.
  The shared five-field value, strict native codec, floor comparison, capacity
  arithmetic and optional positioned control metadata are implemented. Native
  utilities and independent control readers accept the extension. The explicit
  primary reporter now flushes an empty-batch parameter-change terminal before
  publishing and reading back control metadata. Primary redo repairs an interrupted
  publication from durable WAL. Logical/history readers and slot resume checks
  validate the terminal without publishing applied resource facts. Owned-server
  SIGKILL tests cover both publication boundaries. Ordinary primary startup and
  child-primary completion report installed capacity before production readiness.
  Ordinary checkpoints now carry an optional positioned tuple, and verified base
  images require exact agreement with copied control and a valid ancestor origin.
  Their manifest hashes bind the checkpoint facts without extra manifest fields.
  Exact facts now follow applied/required positions, restartpoint seeds, private
  follow scans and durable follow witnesses. Pending promotion freezes the parent
  fact, and its child checkpoint and primary control preserve it across restart.
  Legacy seeds reconstruct facts from available durable WAL before restoring
  storage when a known durable requirement needs proof. Missing legacy
  facts stay unknown; do not substitute current defaults or newer received facts
  for an older replay seed. Cold hot-standby admission now requires positive
  proof after reconstruction; OFF recovery permits unknown facts. Online
  insufficiency persists the report, pauses before later WAL, preserves readers,
  refuses promotion and shuts down on resume. Owned tests cover direct pauses,
  insufficiency discovered during promotion backlog replay, and adequate restart.

- [ ] After implementation, tests and code reviews are complete, document modules,
  functions and structures in the style of the original C source. Use simple,
  straightforward language; explain purpose, assumptions, invariants, ownership
  and failure behavior where they matter. A gpt-6.1-terra subagent should write
  this pass; the primary agent reviews its documentation separately.
  The child checkpoint/primary, online promotion and reader-safe row replay
  modules, source running-transaction metadata helpers, covered standby snapshots,
  virtual reader lifecycle helpers, private child adoption and the private
  promotion reader-enrollment prerequisite, native online reader-preserving
  promotion, relation reader identity selection, statement snapshot scope bookkeeping,
  temporary stream ownership, executor parking, client application-name settings,
  supported implicit query blocks, SQL promotion, fresh child backup/follow and
  durable receive-history selection, source-side follow anchors, the read-only
  extent layer, immutable inventory publication, local retained-root ownership and
  receive-control inventory validation, receive-compaction sealing and configured
  native follow, and managed-worker lifecycle and shutdown have completed this
  pass and its review. Keep the same order for the remaining HA work.

- [ ] Audit cold-image compilation and ASDF load-order dependencies across `pg`
  and its test systems. A warm REPL must not conceal missing declarations or
  compile-time dependencies.
  The physical-slot range validator exposed another instance: calling a timeline
  structure accessor before its `DEFSTRUCT` caused an inlining warning only in a
  cold compile. Moving the slot module after its dependencies fixed that case;
  the wider audit remains open.
  Include output-cache isolation and reuse across different initial images.
  Retirement crash tests exposed flattened `packages.fasl` paths when an ASDF
  output target was a pathname instead of a directory string. A later clean
  process could not load a reused Rove FASL referencing `QUICKLISP-CLIENT`.
  Exercise separate source directories with identical filenames and two fresh
  images sharing a cache, including images with and without Quicklisp loaded.
  A new two-image audit reproduced that failure with the current Rove dependency.
  Its `core/suite.lisp` and `reporter.lisp` select direct `ql:quickload` calls with
  `#+quicklisp`, leaving package references in the resulting FASLs. Production
  loading passed in both images, while the plain consumer failed during test
  loading. Keep cache reuse within one read-time feature context while the wider
  audit remains open.
  Ownership proof handlers now need `elog` before the port files; verify that
  dependency in fresh compilation rather than relying on a loaded macro.
    Fresh compilation of `pg` passed the strict compiler, and all 1,600
    unit heads passed in RAM. Both ASDF test systems loaded from an empty
    cache without Quicklisp, then loaded in reverse order from the same
    cache in a second fresh image without compiling. The cold test load
    still emitted style and dependency warnings. The shell runner now
    defaults an unset `TMPDIR` to its explicit run workspace. The 17
    heads that had failed while accidentally using `/tmp` passed with
    that fallback.
  Campaign test FASL paths now include the checkout's absolute directory
  components and their count under the compilation policy namespace. The
  ASDF translation regression covers two checkout roots with test paths that
  would otherwise collide after stripping their respective `t/` prefixes.
  The campaign cache also separates dependency and test FASLs by the
  Quicklisp reader feature. A fallback that initializes Quicklisp reselects
  the mapping before retrying ASDF. Four fresh images alternated between
  both feature contexts against one cache. The second Rove load in each
  context reused its FASLs without compilation. Production FASL paths are
  shared. Noncampaign ASDF cache configuration and the cold test style and
  dependency warnings remain open.
  The combined unit runner and its inventory now compile into per-process
  caches. An overlapping live portal run passed startup and reload, and
  the inventory listed 1,633 Rove heads and 166 legacy cases. A REPL
  fault check confirmed that the private cache is removed and the
  original ASDF cache binding is restored when execution unwinds.
  The current combined unit compile isolated five source-level style warnings
  to two test declarations. The staging observer's file binding and the
  continuation contract's loop index are ignorable in the source body and
  used by the macro expansions. Recompiling both files removed those warnings.
  Both test heads passed, including the 200-trial property. Dependency
  warnings still appear from the test toolchain.
  The cold physical load exposed the same macro declaration issue in six
  fixture files and one unused restartpoint parameter. Correcting those
  declarations removed the fixture warnings. All eight affected physical
  heads passed after recompilation.

- [ ] Audit destructive sequence operations on quoted or shared lists, including
  `SORT`, `NREVERSE`, `NCONC` and the final argument to `APPEND`. Installation
  verification once changed a quoted `APPEND` tail, breaking the next clone in
  the same image. A handoff negative test also changed a quoted fixture plist
  reused by later checks. Those cases now use fresh lists; check for other cases
  and exercise repeated operations in the same Lisp image.

- [ ] Reproduce and report Dissect's SBCL frame-local inspection fault. While Rove
  reported a missing installed configuration in a retention fixture, Dissect's
  `FRAME-LOCALS` called `SB-DI::SUB-ACCESS-DEBUG-VAR-SLOT` on a mutex frame and
  raised a memory fault. A direct handler reported the original `SIMPLE-ERROR`
  correctly. Preserve the original condition before collecting locals; do not
  infer storage corruption from this secondary reporting failure. Observed on
  2026-10-31 in SBCL process 1984912 during the retention-reader milestone.
  Background test logs must catch errors inside `with-open-file` so abort cleanup
  keeps the log. A direct REPL reproduction without Rove later exposed an ordinary
  promotion error hidden by the same frame-local fault.

- [ ] Extend implicit simple-query transactions to the remaining statement and
  transaction-control cases. Paired simple-protocol checks verify rollback of
  CREATE TABLE and TRUNCATE after a later division error. The supported
  multi-statement subset now starts a new implicit block after COMMIT or
  ROLLBACK, promotes prior work on BEGIN, and rejects VACUUM inside the block
  with SQLSTATE 25001. The client matrix checks persisted rows and ready status
  for those boundaries, plus savepoints, rollback across EXPLAIN and CHECKPOINT,
  rollback on a rejected SET TRANSACTION SNAPSHOT, and SET TRANSACTION READ ONLY
  within an implicit block. The supported READ COMMITTED session-characteristics
  statement also participates in the block. The notice checks require WARNING
  25P01 when COMMIT or ROLLBACK ends an implicit block without BEGIN, and when
  standalone SET TRANSACTION has no block to affect. Rejected VACUUM in an
  explicit block uses ordinary error cleanup. A paired check verifies that a
  peer can update the affected row before the failed session issues ROLLBACK.
  A paired
  psql probe verified `COPY TO STDOUT` sees prior writes in the message and a
  subsequent division error rolls those writes back. Statement types outside
  the current eligibility list still use the per-statement path. Non-stageable
  catalog operations need transaction-aware execution before adding them.

- [x] Support server-file and command-line defaults for `application_name`.
  The paired client matrix verifies that an existing connection observes a
  reloaded file default on its next command, that client startup fields and
  startup `options` take precedence, and that ParameterStatus and `pg_settings`
  follow SET and RESET. New connections publish their effective value in
  `pg_stat_activity`. A separate startup check verifies that server `-c` takes
  precedence over the file and survives RESET ALL.
  In a paired probe, a peer continued to see the old `pg_stat_activity` value
  while the target backend was idle. On both engines the new value became
  visible to the peer after the target issued `SHOW application_name`.

- [x] Implement and verify C-style pre-authentication connection pooling,
  dead-end handling and authentication timeout. The independent session
  quotas continue to apply after startup packet parsing.
  `authentication_timeout` now bounds startup packet reads through SSL/GSS
  negotiation requests. A paired loopback probe at 1s observed silent EOF on
  both engines after about one second, for an empty socket and a partial header.
  The SCRAM exchange has its own configured deadline. Both engines close a
  stalled SCRAM connection without a wire error and accept a subsequent
  authenticated login. The accept loop now reserves a regular worker before
  starting a thread. It uses C's `2 * (max_connections + max_wal_senders)`
  slots with a bounded 16-worker dead-end reserve for 53300 responses and
  CancelRequests. A loopback probe filled both pools and verified overload
  rejection, silent closure past the reserve, and reuse of a regular slot
  while the dead-end pool remained full. The owned admission fixture verifies
  that a CancelRequest reaches a blocked query with all regular workers
  occupied, and that fast shutdown closes stalled sockets in both pools.
  Incomplete startup packets and invalid length headers now log and close
  silently. The paired fixture checks half-closed sockets with partial
  length, request code, or body, and both out-of-range length cases. A
  complete startup with unsupported protocol major version still returns
  SQLSTATE 0A000. CancelRequests require a free slot in either pool.

- [ ] Fix cl-mcp character-name alias acceptance and custom-reader handling of
  unknown packages across server and worker images; add regressions for parinfer
  repairs that alter balanced but misindented forms. Keep reader evaluation disabled.

- [ ] Investigate cl-spec declaration digests changing between source loading and
  compiled loading. The replacement contract and property metadata compare equal
  except for their digests. Compiling and loading the same saved test file restores
  the earlier digests. Preserve both observations and use compiled loading for
  replay until the difference is understood. The reproduction is retained in
  `replacement-spec-compile-probe.fasl` and `replacement-specs-final.json` under
  the reseed-target-follow verification artifacts.

- [ ] Fix cold test declarations in `t/promotion-intent-tests.lisp`.
  `call-with-promotion-fixture` binds `pg::*shutdown-mode*` and
  `pg::*shutdown-requested*` lexically before their declarations, producing four
  style warnings. Production strict compilation passes; this remains part of the
  open cold-load audit.

- [ ] Audit callers of `atomic-replace-file` for target and staging paths
  that can name the same file. The WAL byte writer now rejects a target
  that aliases its derived `.tmp` file and has regression coverage. Check
  whether the generic helper also needs to enforce this invariant.

- [ ] Add a real process-kill and restart oracle at the durable slot-loss save
  and WAL unlink boundary. Current injected cuts exercise this in process, but
  do not establish crash recovery across an actual process death.

The cold-image audit should cover:

- Cross-file constants and specials referenced before their definitions or
  proclamations, especially `LET` bindings compiled before `DECLAIM SPECIAL`.
- Macros, compiler macros, symbol macros, classes and structures whose definitions
  must exist during compilation; check `EVAL-WHEN` and ASDF dependency ordering.
  The active-follow tests exposed fixture macros used before their test module
  loads. Those calls now use the fixture function directly; audit other test
  modules for the same dependency hidden by a warm image.
  Include forward calls to structure predicates: the follow-anchor work needed
  local `NOTINLINE` declarations in the earlier source-pin module. A warm image
  compiled it without exposing the missing subtype definition.
- Entry points that work only after another system or optional feature has
  populated the image, and stale FASLs or inlined constants that conceal defects.
- Each supported system built and loaded in a fresh SBCL process with an empty
  output cache. Check diagnostics as well as exit status, including warnings
  deferred until compilation-unit completion.

For each finding, preserve a small cold-image regression and fix the declaration
or dependency at its owning layer. Keep expected SBCL reload/redefinition notices
distinct from actual compiler warnings. Live reload remains the iteration model;
cold builds are an independent verification path.

The child-base work exposed another warm-image dependency: bootstrap history
inventory used `timeline-history-entry` accessors before that `DEFSTRUCT` was
compiled. Warm tests passed, but a fresh strict compile and the formatter's
fresh SLIME image failed. The ASDF order now loads timeline definitions before
bootstrap/recovery. Preserve this cold-build check when extending those modules;
the broader audit remains open.

This remains an **open audit**. It was prompted by the receive-store lock opener
using the close-on-exec constant before its defining file loaded: the live image
already knew the constant, while fresh compilation warned. The compile harness
also returned success for that deferred warning. It now rejects deferred
compilation-unit warnings; the broader dependency audit remains open.

The active HA/backend implementation roadmap is [PHYSICAL-HA.md](PHYSICAL-HA.md).

- [ ] Replace lock reacquisition in the two older startup ownership proofs.
  `call-with-physical-adoption-startup-owner` and
  `physical-reseed-follow-retirement-check-startup-owner` still call flock with
  `LOCK_EX | LOCK_NB` while checking an already borrowed lock. That can reacquire
  a released lock and conceal a gap in ownership. Give each role passive flock
  checks and permanent loss tests without changing its startup or journal
  authority. Include actual competing-descriptor acquisition after release,
  interruption identity, rearming, and the existing role-specific native tests.
  The new primary postmaster capability uses the passive checker independently;
  these older paths remain a separate safety fix.
