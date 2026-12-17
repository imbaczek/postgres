[Development TODO](TODO.md) · [Benchmarking](BENCHMARKING.md)

## Native macOS and Windows portability

Put platform operations under `src/lisp/port` and select their implementations
through ASDF. Share POSIX code across Linux and Darwin where their semantics
match. Use native Windows handles where Windows has different semantics.
Reuse SBCL operations when they provide the required guarantees. Use a small
C binding compiled against native headers where constants, macros, or
structure layouts need one.

### Platform interfaces

- **Process identity and control.** Capture OS process creation time and keep
  `postmaster.pid` compatible. Retain Linux pidfds. Prototype process birth
  lookup and a private local endpoint on Darwin. On Windows, use a process
  handle and `GetProcessTimes` for identity and waiting, and evaluate an
  ACL-protected named pipe. Deliver shutdown, reload, and promotion as narrow
  requests bound to the verified owner so PID reuse or a rapid restart cannot
  redirect them. Keep these requests separate from the Lisp evaluator.
  See [C signal delivery](../port/kill.c) and the
  [Windows signal receiver](../backend/port/win32/signal.c).
- **Data-directory ownership.** Put lock acquisition, lifetime, filesystem
  identity, and revalidation behind an opaque owner. Keep stale PID
  reconciliation and startup ordering in the postmaster. Preserve Linux's
  descriptor proof. Prototype Darwin `flock` and Windows `LockFileEx` against
  lock loss and replacement. If revalidation cannot be reproduced, audit
  borrowing sites and make the lock handle private before changing the
  ownership contract. C PostgreSQL uses atomic PID-file creation and checks
  for a live process and surviving shared memory before removing stale
  evidence. See [C lock acquisition](../backend/utils/init/miscinit.c#L1231).
- **Files and publication.** Centralize binary opens, close-on-exec or
  noninheritance, private temporary creation, handle-relative lookup, and
  file and volume identity. Replace procfs-derived paths in physical images,
  WAL, and spill with operations anchored to the owned directory. Expose
  replacement, no-replace publication, and exchange as distinct operations.
  Preserve the caller's sync ordering and fail before mutation when a required
  filesystem guarantee is unavailable. A recoverable publication protocol
  needs its own crash tests. See [Windows open](../port/open.c),
  [Windows rename](../port/dirmod.c), and
  [C write-through and durable rename](../backend/storage/file/fd.c).
- **Libraries and data.** Centralize OpenSSL and libpq loading for SCRAM and
  password encryption. Preserve numeric settings parsing without a glibc
  symbol dependency. Resolve timezone data from the installation or a
  configured directory. See [C SCRAM primitives](../common/scram-common.c),
  [GUC parsing](../backend/utils/misc/guc.c), and
  [timezone lookup](../timezone/pgtz.c).

### Milestones

- [ ] Bring up native macOS with `initdb`, TCP/SCRAM, clean shutdown and restart
  against the same PGDATA. Reject a competing startup. Prototype Windows
  locking, file sharing, and process control early enough to inform the
  interfaces.
- [ ] Bring native Windows through the same checks. Exercise paths with spaces
  and non-ASCII characters, open-file rename, stale ownership after forced
  exit, and control across rapid restart. Prove local control before
  integrating service management.
- [ ] Verify spill recovery, WAL archival, physical replication, and slot and
  image publication on each supported filesystem. Inject faults around rename
  and sync, including a successful rename followed by a failed sync. Record
  which platform and filesystem combinations satisfy each feature's contract.
