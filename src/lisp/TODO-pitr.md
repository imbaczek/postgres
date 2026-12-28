# P20. Native point-in-time recovery

Start from an independently retained physical backup. The unit of visibility
is a **complete native WAL batch**. A record can describe the stopping point
even when the last visible terminal is earlier. An unfinished batch never
publishes part of a transaction or catalog image.

## P20.1. Target contract

| Selector | Inclusive | Exclusive |
| --- | --- | --- |
| `recovery_target_lsn` | After the record at that exact start | Before that record |
| `recovery_target_xid` | After the first matching commit or abort | Before that outcome |
| `recovery_target_time` | Before the first strictly later commit or abort | Before the first equal or later outcome |
| `recovery_target_name` | After the first exact marker | Same |
| `recovery_target = immediate` | At base consistency | Same |

Use one selector. Inclusion defaults to on. Match in WAL order even when
clocks move backward, XIDs finish out of order or a name repeats. As in
`recoveryStopsBefore` and `recoveryStopsAfter` in
`src/backend/access/transam/xlogrecovery.c`, transaction identity compares
the 32-bit XID. Native positions must identify an exact record start after
the base. Reject addresses in record bodies or segment padding and fail
startup if the archive ends before the target. An inclusive time therefore
needs a later outcome to prove the stop. Use an explicit UTC offset for
times. The native startup parser assumes UTC when the offset is omitted.
An end-of-recovery transition record is excluded from exact LSN selection.
Choose a record on one side of the fork instead.

The default action pauses recovery for inspection. With hot standby off,
pause becomes shutdown. The other actions are shutdown and promote.

## Outcome inventory and ownership

- Row and transactional catalog commits already carry a full transaction
  identity and signed microseconds since the PostgreSQL epoch. Decode both
  from the terminal that publishes the batch.
- A standalone SQL catalog publication can survive a later backend abort.
  Give that publication its own identity and time. Distinguish housekeeping
  images from SQL outcomes. Preserve standalone logical catalog events.
- A CLOG status has no WAL position or timestamp. Record assigned transaction
  aborts at cleanup, after resolving any pending commit. Savepoints and
  PL/pgSQL exception blocks share the parent's heap undo. Give child attempts
  separate identities and record an abort once per failed or rolled-back
  attempt. Release contributes to the parent and has no independent commit.
- Establish coverage at the base checkpoint and check the version throughout
  replay. A span without abort records cannot by itself establish coverage.
  Two-phase transactions remain outside this contract.

## P20.2. Cold archive receipt and replay

Start with `recovery.signal` and an independent physical backup. The
archive receiver pins the requested ancestry, including the resolved tip
for `latest`, before accepting WAL. An immediate restore with the default
timeline uses the consistent backup without invoking `restore_command`.
An explicit numeric timeline requires an ancestry proof.

The receiver clips its durable spool at the included record end or before
the excluded record. It validates an excluded terminal against the staged
batch without installing that batch. The control file binds the target,
action, selected ancestry, matched record and receipt to the applied
frontier under one CRC. A restart can finish a receipt interrupted before
publication, but cannot extend a stopped receipt or silently change its
selector. `pg_last_wal_replay_lsn()` reports the last visible terminal.

## P20.3. Native WAL9 provenance

- Types 2 and 19 carry row and mixed catalog commit time. Types 3 and 8
  prefix standalone SQL catalog payloads with the same signed timestamp
  and carry their own full XID. Housekeeping uses XID zero. Logical DDL
  messages retain their reserved logical XID.
- Type 21 contains the abort time and the full parent XID, zero for a
  top-level abort. The header carries the aborted XID. Children acquire
  identities outermost first on demand. Rollback closes them innermost
  first, once per attempt. A released child has no independent commit.
- Type 22 contains the timestamp and 1–63 UTF-8 bytes of restore name.
  A superuser can call `pg_create_restore_point(text)` on a primary with
  replica or logical WAL. The returned LSN is the durable **end**. Select
  the bookmark by name, or use its record **start** for an LSN target.
- PGCKPT02 flag bit 8 marks version 1 outcome coverage. Its signed maximum
  follows the optional commit-timestamp XID pair and precedes any logical
  ON interval. The empty maximum is −2⁶³. Abort and commit advance it,
  restore points do not. Unknown coverage stays unknown. Recovery folds
  the ordered tail and checks later checkpoints. Restartpoints carry the
  maximum at the applied boundary into child checkpoint planning.

Use a fresh native cluster. WAL9 requires matching physical peers.
`python3 t/pitr.py` independently decodes archived records and checks
catalog and heap visibility, invalid addresses and repeated restarts.
It also kills the primary after bookmarking an asynchronous commit and
verifies the recovered row and checkpoint coverage.

## P20.4. Selecting outcomes

Transaction and time recovery require the outcome marker on the base
checkpoint. A time stop that the backup has already passed fails even if
a later clock adjustment moves timestamps backward. The named and LSN
selectors do not need this marker. A released child has no independent
target. Its effects appear with the parent commit.

Run `python3 t/pitr.py` and `python3 t/pitr-c.py --bin /path/to/bin` on
RAM storage. Install `contrib/pg_walinspect` with the C server. Each runner
uses its own backup and archive, then checks the same SQL rows, schema
and transaction outcomes at independently decoded positions. The clock
cases use an isolated native source and a private copy of the C archive
with controlled transaction times and recomputed WAL checksums. The
original archive remains intact.

## P20.5. Stop actions and promotion

A reached target pauses by default. Shutdown saves clean recovery control before
the first listener opens. With `hot_standby=off`, pause follows the same
shutdown path. On a subsequent start, the operator can change only the action,
for example to pause for inspection and then resume into a new primary. Resume
promotes through the ordinary online promotion worker. The promote action
forks during cold startup and then opens a writable listener. Both paths
reserve any higher archived timeline ID before selecting the child.

Run `python3 t/pitr-actions.py` on RAM storage. It checks shutdown and
pause restarts, writes and restarts on a promoted child, and exact before-batch
promotion. Its crash lane kills the server during restore, receipt and target
control publication, shutdown control, and each promotion publication step.
The compact VACUUM lane targets the first compact page record exclusively and
verifies the restored rows and clipped receipt. The fatal PL/pgSQL regression
checks that nested child abort identities survive termination.

## P20.6. Complete restore drills

Run the two-backup fork drills `python3 t/pitr-drills.py --root /ram/pitr-fork`
and `python3 t/pitr-drills-c.py --bin /pinned/c/bin --root /ram/pitr-fork-c`.
The native lane proves parent and child restores from two independent backups,
numeric and latest timeline selection, a rejected parent-only target, archive
gap failure and repair, and reservation of a higher unrelated timeline ID.
Both lanes reject a higher sibling history for `latest` while an explicit
`current` restore stays on the backup's branch. The C lane verifies the same
four backed-up child outcomes. All restored
targets are checked by SQL rows and `pg_last_wal_replay_lsn()`.

Run `python3 t/pitr-large.py --root /ram/pitr-large` and
`python3 t/pitr-large-c.py --bin /pinned/c/bin --root /ram/pitr-large-c`.
Each uses an independently retained base backup and archived WAL at 4,000,
20,000 and 60,000 rows. The native WAL batches span about 4, 21 and 63 MiB.
Both sides prove zero rows before the target transaction and all rows after
it. Native restores also verify the exact receipt/applied frontier and kill
the server after a multi-segment receive spool write, then restart twice.
The runners report usable-target elapsed time, successful archive fetches and
peak process RSS. Native also reports spool bytes. The two formats produce
different WAL sizes and process layouts, so raw fetch count and postmaster
VmHWM are diagnostic rather than cross-engine equivalence metrics.

See [PITR-RUNBOOK.md](PITR-RUNBOOK.md) for a reproducible recovery procedure
and the qualification measurements.
