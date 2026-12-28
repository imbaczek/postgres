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
