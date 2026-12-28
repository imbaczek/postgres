# Native point-in-time recovery

This procedure uses a physical backup and WAL archive retained outside the
source data directory. Keep both immutable until the restored SQL state and
replay position have been inspected. Native WAL9 is not C PostgreSQL WAL.

## Prepare a restore

1. Retain a completed native `bin/pg_basebackup` directory and the complete
   archive from that backup's start through the chosen target. Keep the
   archive's `*.history` files and each segment's `.wal.proof` sidecar with
   its WAL segments. Native receipt validates the sidecar before accepting a
   closed segment. Use a new directory for each restore attempt.
2. Copy the backup into the new directory, then create `recovery.signal` in
   it. Do not copy a running source data directory. Confirm the backup's
   `physical-backup.manifest` is present.
3. Configure `restore_command` to copy `%f` from the retained archive to
   `%p`. Select one of `recovery_target_lsn`, `recovery_target_xid`,
   `recovery_target_time`, `recovery_target_name`, or
   `recovery_target=immediate`. Choose `recovery_target_timeline=latest`,
   `current`, or a numeric timeline. For timestamps, include a UTC offset.
   `recovery_target_inclusive` defaults to `on`.
4. Start `pg-lisp.sh -D RESTORE -c restore_command=...` with the selected
   target and `recovery_target_action=pause` (the default), `shutdown`, or
   `promote`. Keep the target and timeline configuration for restarts.
   An archive gap, unknown ancestry, or unreachable target fails startup
   before the listener opens. Repair the retained archive and retry the same
   restore. Do not relax the selector to mask a missing segment.

At a paused target, verify `pg_is_in_recovery()`,
`pg_get_wal_replay_pause_state()`, `pg_last_wal_replay_lsn()`, the expected
schema, and both included and excluded rows. The last replay LSN is the
visible terminal; an excluded record's start can be later. Inspect
`physical-recovery.control` with the checked helper in `t/pitr.py` if an
operator needs the selected record, receipt and applied frontier.

To make the inspected copy a primary, use `bin/pg_ctl -D RESTORE promote` or
restart with the same selector and `recovery_target_action=promote`. Promotion
creates a child timeline. Keep its new history and WAL with the archive before
using it as a new backup source. A shutdown action can be restarted with
`pause` for inspection, then promoted. A paused or shutdown copy never
silently advances beyond its reached target on restart.

## Reproduce the qualification

Use the repository's owned RAM-disk test root. Set `TMPDIR` and
`PG_LISP_TEST_RUN_DIR` to directories inside it, and point `SBCL` at the
pinned image. Run these from `src/lisp`:

```sh
python3 t/pitr.py --root "$RAM/pitr-targets"
python3 t/pitr-c.py --bin "$C_BIN" --root "$RAM/pitr-targets-c"
python3 t/pitr-actions.py --root "$RAM/pitr-actions"
python3 t/pitr-drills.py --root "$RAM/pitr-fork"
python3 t/pitr-drills-c.py --bin "$C_BIN" --root "$RAM/pitr-fork-c"
python3 t/pitr-large.py --root "$RAM/pitr-large"
python3 t/pitr-large-c.py --bin "$C_BIN" --root "$RAM/pitr-large-c"
```

Use distinct empty roots. The fork test restores from the source backup and
a later child backup, verifies four branch targets against C, rejects a
parent-only target, rejects a higher sibling history for `latest`, removes
a required child segment, restores it, and reserves a higher unrelated
timeline ID. The large test decodes native
record positions independently, proves the transaction is wholly hidden
before its terminal and wholly visible after, and kills recovery once the
receive spool exceeds one WAL segment. Two restarts verify the durable cut.

The December 2026 RAM-disk qualification used 4,000, 20,000 and 60,000 rows
with a 900-byte inline text value. Native batch spans were 4.2, 21.0 and
63.2 MiB. Cold native time to a usable stop was about 1.3, 2.0 and 3.2
seconds; the pinned C server took about 0.12, 0.12 and 0.15 seconds for
the corresponding XID stops. Native peak process VmHWM rose from about 190
to 303 MiB, and the receive spool from about 4 to 60 MiB. The native times
include loading a fresh SBCL image. C uses separate postmaster and recovery
processes, so the C postmaster's roughly 25 MiB VmHWM is not a comparable
cluster peak. Archive fetch counts also differ because the WAL formats differ.
These are observed timings and sizes for this RAM workload, not RTO claims.
