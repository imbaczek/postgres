# Full Patroni HA qualification

## P21.1. Three-node controller harness

`t/patroni-ha.py` starts three unmodified Patroni 4.1.5 loops against three
database nodes and a real three-server Consul 1.22.1 quorum. The Python
dependencies are pinned in [patroni-requirements.txt](t/interop/patroni-requirements.txt).
The harness verifies those versions and Consul 1.22.1 before starting. It creates
independent data directories, ports, API endpoints, configuration files and
logs below an operator-supplied RAM-disk root. Each node's Patroni passfile
also stays in that root. It waits for one primary and
two running replicas, writes a row through the elected primary, verifies it
on all nodes, and shuts down the controller and DCS processes. The harness
records controller, database launcher and SBCL executable hashes, optional
native core hash, package and database versions, source commit and dirty diff
hash, process IDs, ports and Raft peers in `manifest.json`. `ready-roles.json`,
`events.jsonl` and `cleanup.json` retain the accepted DCS-backed role snapshot,
timestamped SQL and lifecycle observations, shutdown signals, held postmaster
pidfd results, and process cleanup results.

From `src/lisp`, with the pinned venv, Consul executable, C PostgreSQL bin
directory and a private RAM-disk root:

```sh
"$VENV/bin/python" -u t/patroni-ha.py --root "$RAM/native" \
  --consul "$CONSUL" --patroni "$VENV/bin/patroni" --c-bin "$C_BIN" \
  --base-port 22300
"$VENV/bin/python" -u t/patroni-ha.py --root "$RAM/c" \
  --consul "$CONSUL" --patroni "$VENV/bin/patroni" --c-bin "$C_BIN" \
  --engine c --base-port 22700
```

Use new roots and disjoint port ranges for each run. Create the private RAM
root with `t/test-ramdisk.sh run` and use its reported path for `RAM`. Set
`SBCL` to the pinned native executable. The harness holds a pidfd before
checking a database process's exact data directory and signaling it. Each
SQL probe has a five-second process deadline. Successful smoke runs require
all three Patroni processes to exit normally, no database process to outlive
them, and all three Consul agents to exit after SIGINT without escalation.

The December 2026 three-node runs passed bootstrap, leader discovery, a
primary write, reads on all replicas and clean shutdown on both engines.
This is same-host process and local-link evidence. It does not demonstrate
failure isolation between machines.

## P21.2. Configuration and monitoring integration

Native `pg_ctl reload` requests configuration reload through SIGVTALRM;
`pg_reload_conf()` queues it directly. SBCL reserves SIGUSR2 for its
stop-the-world GC protocol; sending it to a postmaster caused intermittent
frozen standbys. Neither pg-lisp nor the pinned SBCL runtime arms
`ITIMER_VIRTUAL`. Native `pg_ctl` checks the owned postmaster's caught-signal
mask before sending SIGVTALRM, since its default disposition is process
termination. Both reload requests are asynchronous. SIGHUP remains the
explicit native code-reload request (`pg_reload_code()`). PostgreSQL C uses
SIGHUP for configuration only.

`t/config-reload.sh` checks that both native requests apply successive
`checkpoint_timeout` changes; the same SQL and C `pg_ctl reload` requests
applied them on the pinned C server. Run the native check with `TMPDIR` under
the private RAM root and the pinned `SBCL`:

```sh
mkdir -p -m 700 "$RAM/tmp"
TMPDIR="$RAM/tmp" SBCL="$SBCL" PORT=27602 sh t/config-reload.sh
```

The native receiver status now includes the `passfile` path that Patroni
compares in its connection settings, while keeping passwords out of status
text. As in C, only superusers and roles with `pg_read_all_stats` see receiver
details; other roles see the PID alone. Two new Rove tests check the allowed
text and the role gate. In paired 10-second settled three-node runs, native
and C retained one primary, two replicas, and the same visible write on all
nodes; neither controller requested a further reload during that interval.

Post-ready M2 holdouts used plain 8-leaf bigint, timestamp and timestamptz
rows, then indexed 127-byte ASCII rows with those keys. Native CPU/C ratios
were 1.71/2.43/0.64 and 1.81/1.61/1.85 respectively. Native/C peak RSS
growth in KiB was 44/3980, 52/4600, 764/4924, then 164/5480, 2016/6208,
2148/6776. These compare steady-state work after readiness; process startup
and the 80–100 MiB SBCL floor are outside the delta.

## P21.3. Former-primary rejoin and publication cuts

`--scenario switchover` asks the actual Patroni API to promote one replica,
then verifies the former primary fences writes, the new leader accepts them,
and all three nodes see them. It cold restarts the former primary, requires
that node to return as a read-only replica, verifies another new write on all
three nodes and checks the leader's former-primary slot is active.

On native nodes, Patroni may ask a clean former primary to start with
`standby.signal` while it still lacks native recovery control. Before
publishing a postmaster PID, the native startup adapter now proves the
promoted leader is the immediate child timeline at the former primary's
exact end LSN. It stages the stopped former primary's image against the
leader's lineage proof and uses the existing journaled adoption, installation,
handoff and follow path. The endpoint and fork proof are persisted before
moving files. Patroni's authentication,
signal and configuration files remain available in PGDATA throughout every
rename and are checked against the immutable stage, including the admitted
source file modes. A published phase resumes from its journal; an unpublished
private workspace remains isolated, and a retry allocates a new exclusive
workspace on the same mount. This preserves quarantine from earlier
successful attempts. The workspace parent must be server-owned and free of
group or other write access. The adapter admits the pinned controller's
in-PGDATA configuration layout and rejects other
include targets or an external active configuration file.

A normal error before phase publication removes only this invocation's
identity-checked workspace while the original root remains owned. A process
crash before the first attempt journal can leave an unreferenced private stage
copy beside PGDATA. The adapter never guesses that a sibling workspace is safe
to delete: a prior successful
attempt's quarantine may have the same name shape. Inspect the active owner
and all adoption journals before manually removing a confirmed unpublished
workspace. Test roots are disposed of as a whole after their process cleanup
is verified.

The paired December 2026 matrix passed on the pinned controller and Consul
stack for the observed exact-fork rejoins. The recovery interval starts at
fault injection and ends when
the client records its first successful insert response from the newly elected
leader. Success requires INSERT CommandComplete and ReadyForQuery.
Ledger counts are acknowledged/durable rows after shutting down Patroni and
Consul and independently cold opening the surviving leader. Every run also
reconciled rejected and unknown outcomes by unique transaction ID against all
available nodes.

| Schedule | C interval | Native interval | C ledger | Native ledger |
| --- | ---: | ---: | ---: | ---: |
| Orderly switchover | 1.780 s | 7.468 s | 20/20 | 96/96 |
| Abrupt primary loss | 19.770 s | 19.994 s | 7/7 | 7/5 |
| Former leader loses DCS contact | 8.847 s | 17.765 s | 76/76 | 143/143 |

The ledger runs a client routed to the current leader and one pinned to the
former primary. Both acknowledge writes before the fault; the pinned client
records a post-fence refusal or, after the process crash, an unavailable or
unknown outcome. In the DCS schedule the local Consul server is stopped while
the other two retain quorum. The former primary's held pidfd is exited at the
first positive new-leader observation, before the candidate write. The
process-crash schedule kills the held old postmaster after stopping its
controller, so it remains unavailable while the two survivors elect and
write. Repeated native crash sampling observed two acknowledged writes absent
after failover (13/11 and 7/5); asynchronous replication permits that loss.
The paired runs do not imply a synchronous guarantee. These are same-host
process and local-link fault schedules, not independent-machine or
network-partition evidence.

Native process-crash runs also passed `cut-after-evacuation-rename`,
`cut-after-installation-rename`, and `cut-after-follow-journal-rename` on the
final source. Each uses a one-shot SIGKILL in the native database process
after the named publication point. Patroni restarted the node from its
journal; all three nodes then saw a post-restart write. Cold ledgers retained
106/106, 100/100 and 108/108 acknowledged rows respectively. The harness
holds pidfds for both the original and replacement postmaster and proves all
four exited during cleanup. These establish process-crash replay, not
power-loss durability.

For repeatable runs, set `TMPDIR` and `PG_LISP_HA_CACHE_HOME` to private
directories under `$RAM`, `SBCL` to the pinned runtime and `PG_CONFIG`
to `$C_BIN/pg_config`. Use a fresh `--root` and disjoint `--base-port`
per run. For example:

```sh
PG_LISP_HA_CACHE_HOME="$RAM/cache" "$VENV/bin/python" -u t/patroni-ha.py \
  --root "$RAM/native-switchover" --consul "$CONSUL" \
  --patroni "$VENV/bin/patroni" --c-bin "$C_BIN" \
  --engine native --scenario switchover --base-port 23300
```

An additional DCS-loss run on the guarded source promoted a new leader and
fenced the former primary, but its local end `0/001CF7D1` was beyond the new
leader's history fork `0/001A2CDD`. Exact-fork adoption refused that image;
the former primary stayed unavailable. Patroni did not launch `pg_rewind`: native
`pg_controldata` omitted the checksum mode for this stopped image after
`standby.signal` was installed, so the pinned controller judged rewind
unavailable. The harness timed out after 130 seconds of attempted rejoin and
cleaned up all owned processes. This divergent path is the P21.4 work item;
the DCS row above is an observed exact-fork run, not a universal rejoin claim.

P21.3 establishes the admitted single-writer failover and exact-fork rejoin
schedules. P21.4 onward adds divergent rewind/reseed paths, synchronous and
logical modes, and the disturbance soak.

Post-ready M3 holdouts on the RAM disk covered plain 8-leaf bigint,
timestamp and timestamptz partitions and the same keys with indexed 127-byte
ASCII payloads. Native CPU/C ratios were 1.75/1.82/2.27 for plain and
1.48/1.98/2.24 for indexed work. Native/C peak RSS growth ranged from
44/4156 to 2268/6568 KiB across the six cases; native measured allocations
ranged from 427632 to 614656 bytes. No case crossed the 3x CPU or RSS delta
goal, so M3 needed no query-path tuning.

Final M3 source passed 2,839 Rove unit tests and the seven selected physical
adoption tests, including controller file modes and SIGKILL replay boundaries.

## P21 M4: divergent former-primary rejoin

`--scenario dcs-divergent` makes an old primary commit a checkpointed row on a
branch with both replica postmasters paused and its WAL senders disconnected.
It then removes that primary's DCS contact, waits for its postmaster to stop,
and resumes the two replicas. A new leader commits a different row. After the
old Patroni loop resumes, the harness requires a successful `pg_rewind`, a new
read-only postmaster on that node, the new row on all three nodes, and the old
branch's row on none. It reconciles the client ledger and cold-opens the new
leader after every controller and DCS process has exited. This is a same-host
fault simulation; asynchronous acknowledgments on the discarded branch are
recorded as loss, not claimed durable.

Both engines use `bootstrap.initdb: [data-checksums]`. The native initdb wrapper
persists checksum version 1 before its first clean shutdown. Base manifests
carry the checksum intent to the promoted child control, and native promotion
checks all catalog-referenced main and visibility pages before publishing that
control. The harness reads `pg_controldata` on the initial and promoted leaders
and requires checksum version 1. Native rewind accepts a Patroni-owned
`standby.signal` on a clean former primary only when its controller adjuncts
and reseed ownership are validated. The pinned Patroni rewind connection uses
the `postgres` superuser because native physical source access requires
`REPLICATION` or superuser; an operator-supplied rewind role needs that grant.

On the RAM disk, paired successful divergent runs took 25.6 seconds for C
former-primary rejoin and 208.6–218.7 seconds for native rejoin. Native
failover itself took 16.4–18.4 seconds in these runs; C took 22.9 seconds from
fault to a new acknowledged write in its successful run. Native `pg_rewind`
peaked near 1.1 GiB RSS. Removing duplicate no-hook full-proof checks reduced
one native rejoin from about 250 to 209 seconds; returning the already computed
install-journal CRC removed a redundant encode/decode round trip but did not
produce another clear end-to-end gain. Rewind remains an offline CPU and memory
outlier against C. Its repeated full image proof reads are the next tuning
candidate; a future change must keep fresh checks across every receive,
publication and fault boundary.

The focused `rewind-cli-partial-capture` case passed SIGKILL capture and repair
cuts, journal resume, and target restart. `rewind-cli-target-archive` refused a
missing target WAL segment and a truncated restore, left the old tree intact,
then passed Patroni's `--restore-target-wal` path and restored the needed
segment once. Native and C checksum-enabled smoke and switchover runs also
passed, including checksum version 1 on each promoted leader and independent
cold recovery. A first C switchover attempt encountered a transient local port
bind collision during bootstrap; its fresh-port rerun passed.

Checksum intent is authenticated across the base manifest, recovery control,
selected child control and native `pg_controldata` readout. The child
publication scan runs after the final test hook and immediately before the
control rename. Cold logical-slot-copy publication rechecks the source file
witness after its final scan. A live C1 logical import with a deliberately
damaged relation page stopped before child-control publication; its source
control remained canonical. C1 committed-source copy and standby export also
passed, including a promoted child export with checksum version 1.

The short-lived native `pg_rewind` now uses the server's 32 MiB GC interval
while loading ASDF and collects loader garbage before work. In a concurrent
RAM-disk divergent run, rewind peak RSS was 346 MiB and its CPU time was
224.5 seconds, compared with about 1.1 GiB peak RSS before this change. The
run reached 3-node reconciliation and promoted leader control verification; its
only failure was teardown of the last Consul process after that process lost
quorum and needed the harness's bounded SIGKILL fallback. The harness now
accepts that explicit fallback after proving all owned processes exited.
CPU and rejoin time remain above the target and need a quiet, paired tuning
measurement before attributing any change to the GC interval.
The same GC interval and loader collection in native `pg_controldata` yielded
323 MiB peak RSS while reading a checksum-enabled stopped standby control.
That utility read still took 51.5 seconds under concurrent qualification.
An overloaded qualification run reached the 600-second rejoin observation
deadline while `pg_rewind` was still active; teardown stopped it and accounted
for all owned processes. A fresh run at the bounded ledger rate reached
divergent failover at 15.4 seconds and old-primary rewind/rejoin at 195.3
seconds, both measured from the scenario start. It recorded 629 client attempts
and 20 acknowledged writes on the
discarded branch, reconciled all three nodes, cold-opened the surviving
leader with exactly 521 retained ledger rows, and exited with complete owned
process cleanup. The ledger rate cap is 0.25 seconds between attempts per
client; both clients continue probing throughout failover and rejoin.

Final M4 source passed 2,839 Rove unit tests and the selected checksum,
manifest, promotion, standby-export and logical-import cases. The full
`t/physical-bootstrap.sh` shell test passed on the RAM disk, including the
rejected old-version manifest fixtures. The three
remaining selected physical-suite failures reproduce on the committed M3 tree
without any M4 changes: fast XID owner termination, idempotent owned XID
allocation and the hard-coded resource-checkpoint record position. They are
tracked separately from this milestone. An earlier full physical-suite run
loaded before the manifest fixture repairs; it was stopped after 1,920 test
heads and is not counted as a final full-suite pass.

## P21.5. Strict synchronous commits and logical consumer handoff

`--scenario sync-priority` and `sync-quorum` use Patroni's strict modes with
one required voter. The harness stops both replica controllers and database
processes, terminates the primary's two WAL senders, and proves an explicit
`synchronous_commit=on` transaction waits at `IPC/SyncRep` while no sender is
connected. It resumes the designated switchover candidate, requires the
waiting COMMIT response without a warning, verifies replay on that voter,
then returns the second replica. It waits for the candidate's SQL synchronous
state and its membership in Consul's sync key before requesting the ordinary
Patroni switchover. Both engines pass both modes with no missing acknowledged
ledger writes, exact cold-open reconciliation of the queued transaction and
following writes, and complete process cleanup. The priority case selects a
returning voter different from the one active before loss. The leader Patroni
process is held through COMMIT release so it cannot clear the strict voter
setting during that interval.

| Mode | C queued/released | Native queued/released | C cold rows | Native cold rows |
| --- | --- | --- | ---: | ---: |
| Priority | yes/yes | yes/yes | 30 | 55 |
| Quorum | yes/yes | yes/yes | 21 | 51 |

`--scenario logical-consumer` configures `wal_level=logical`, adds a
Patroni-managed pgoutput slot after the primary and two replicas are ready, and uses
the existing replication-protocol consumer to acknowledge row 1. It waits
for the candidate's copied slot position, commits row 2 without consumer
feedback, and verifies its replay before switchover. The promoted leader
then streams exactly row 2; consuming row 1 again or skipping row 2 fails
the case. A separate cold opening checks both committed rows, the
exact acknowledged slot position, and the ledger. C and native passed the
strengthened schedule, with 34 and 126 cold ledger rows respectively and no missing
acknowledged writes. Both standby postmasters are replaced during Patroni's
logical slot copy; the harness captures their replacement pidfds and checks
them during teardown. Probes retry through that bounded copy window.

These are same-host process and local-link runs. Recovery intervals include
controller scheduling and, for native, the cold native startup work; they
are not steady-state SQL CPU ratios. The M5 tests add no production hot-path
code. A fresh RAM-disk post-ready holdout used three samples of 5,000-row
int4 and int8 containment scans, then 500 prepared hits and misses on indexed
127-byte ASCII varchar keys. Median native/C server CPU ratios were 1.75,
1.50, 1.55 and 1.84 respectively. Int4 and int8 native allocations were
about 196 KiB per three scans; varchar hits and misses allocated about
1.0 MiB per 500 reads. Their native/C peak RSS growth from ready was
0.33/5.3 MiB, 1.9/5.6 MiB, and 14.2/8.9 MiB for the indexed varchar setup.
The latter includes seed growth, while the timed varchar probe itself grew
about 0.9–1.0 MiB. No M5 hot-path tuning change was indicated by these
holdouts.

## P21.6. Repeated disturbance soak

`--scenario soak` runs two fault rounds on the same three-node Patroni 4.1.5
and Consul 1.22.1 cluster. In each round it holds a standby's 16,384-row
SELECT at `ClientWrite`, requests a primary checkpoint, and requires that
checkpoint's flush LSN to replay while the SELECT is still blocked. It cuts
both replication sessions through a local TCP forwarder, checks that the
primary has zero WAL senders, writes one marker while disconnected, and
requires both standbys to recover that marker from the archived segment with
restore receipts. A second marker must wait for the healed live stream. The
query then drains its exact result. Bounded UPDATE, DELETE and VACUUM ANALYZE
work replays on both standbys. The harness kills a different standby database
process in each round through a held pidfd, observes its replacement, and
requires both receiver sessions and a fresh checkpoint replay on both replicas
before proceeding. A further blocked SELECT transfers 64 DataRows of at least
70,000 bytes each while a checkpoint replays, exercising the large-row socket
path. The ordinary Patroni API switchover, former-primary rejoin, client ledger,
independent cold open, and owned-process cleanup finish the scenario.

Native SELECT response writes park only the admitted, lease-free standby
SELECT's actual socket write. Row generation and encoding remain under
admission. A parked writer does not block checkpoint replay, and the admission
token is restored before the stack unwinds. An indexed SELECT with a live
B-tree cursor remains admitted while writing: parking it would spool its
unread index tail and could violate `temp_file_limit=0`. A sequential scan
can also hold a registered TOAST index lease and remains admitted. The soak
uses an integer-only table with `reltoastrelid=0` and typed SQL text literals
for its parked 1 KiB and 70 KiB output; separate indexed text probes require
`temp_file_limit=0`. A client that blocks leased output can delay replay.
Row replay admits zero-XID checkpoint
terminals after the same resource, page and outcome-time checks used by full
replay. A direct positive checkpoint replay and a mismatched outcome-time
rejection are covered in Rove. The C run uses its normal hot-standby machinery;
both engines use the same fault and SQL checks.

The remote rewind path can encounter a READY child image that omits WAL before
its checkpoint and a stopped former primary that has pruned part of the shared
interval beginning at its original export base. The stopped target's durable
physical export-origin receipt contains an independently advanced prefix
digest through its proven LSN. Under the stopped owner, rewind
extends that digest over the target's remaining WAL to the exact fork and asks
the source's retained root to prove the same base-to-fork digest under its
READY lease and capture. It rechecks the target control, history, origin
receipt and staged image around the source proof. The offline supplied-image
comparator still requires literal shared WAL equality. The remote digest is
FNV-1a-64 for cooperative integrity and accidental damage detection; it is
not authentication against crafted WAL. An origin receipt beyond the fork or
an unavailable local suffix fails closed. The separate multi-segment CLI case
crosses a WAL segment boundary, verifies the old shared segment is absent from
both the READY stage and the stopped target's quarantine, and requires
successful rewind, rejoin and process cleanup. Its final RAM-disk run had
export base 1,816,738, receipt proven LSN and fork 19,958,372, and 4,000
padding rows. This run exercises a pruned prefix; its receipt reaches the fork,
so the local remaining-suffix scan is empty.

Follow activation originally ran the same full image and journal checks twice
around each inactive test fault hook. The production path now keeps one check
at every move, fsync and publication boundary and repeats it after a callback
when a hook is installed, including one that clears itself. A multi-segment
CLI run before this change timed out at 900 seconds after more than 80 GiB of
repeated reads. With the guarded checks and held source descriptor restored,
the final CLI completed in 224 seconds (263 seconds including setup and
rejoin), with 2.93 million read calls, about 88 GiB read through the process
and 350 MiB peak RSS. The remaining
read amplification is in full image revalidation during follow activation.
A smaller CLI rewind completed in 126 seconds (193 seconds overall), and the
offline shared-history comparator completed in 85 seconds. Both had clean
owned-process accounting.

Use a fresh private RAM-disk root and unused port range for every run, with
the pinned C build, SBCL, venv and Consul from P21.1:

```sh
TMPDIR="$RAM/tmp" PG_LISP_HA_CACHE_HOME="$RAM/cache" \
  "$VENV/bin/python" -u t/patroni-ha.py --root "$RAM/native-soak" \
  --consul "$CONSUL" --patroni "$VENV/bin/patroni" --c-bin "$C_BIN" \
  --engine native --scenario soak --base-port 25300 --settle-seconds 60
```

Replace `native` with `c` and use a disjoint root and base port for the C
comparison. `events.jsonl` records each checkpoint, link cut and heal,
archived segment, standby restart, switchover, ledger and cold open;
`cleanup.json` records database pidfd exit checks, controller and DCS exits,
and aggregate forwarder thread exit checks. A 503 REST response is accepted
as pending only when its body is Patroni's exact `Switchover status unknown`
response. The harness still requires the candidate's actual primary role, the
former primary's replica role, successful SQL on all nodes and cold
reconciliation.

Run the retained-root rewind and offline comparator separately on RAM:

```sh
TMPDIR="$RAM/tmp" PG_LISP_HA_CACHE_HOME="$RAM/cache" \
  "$VENV/bin/python" t/interop/patroni-reseed.py \
  --case rewind-cli-multi-segment --output "$RAM/rewind-multi"
TMPDIR="$RAM/tmp" "$VENV/bin/python" t/interop/patroni-reseed.py \
  --case rewind-shared-history --output "$RAM/rewind-shared"
```

The strict RAM-disk soak passed on both engines, including two native runs.
Each had two archive catch-ups, two database SIGKILL/restarts, the wide
DataRow check, switchover,
no missing acknowledged writes, exact cold ledger counts and clean owned
process teardown. Two earlier paired runs per engine also passed before the
indexed and TOAST lease fixture was tightened. Durations include Patroni
scheduling, standby restart and native utility startup, so they are not
steady-state SQL CPU ratios.

| Engine/run | Standby restarts | Switchover role transition | Acknowledged/cold rows | Missing acknowledgments |
| --- | ---: | ---: | ---: | ---: |
| C strict | 10.35 / 8.99 s | 6.29 s | 399 / 399 | 0 |
| Native strict 1 | 14.82 / 18.98 s | 58.17 s | 704 / 704 | 0 |
| Native strict final | 14.67 / 18.60 s | 57.43 s | 700 / 700 | 0 |

The ledger also reconciled rejected and unknown client outcomes by unique ID;
unknown responses were never counted as acknowledged. The final native run had
189 unknown responses during the transition, compared with 9 in the final C
run. This async-replication test does not promise zero acknowledged
loss under arbitrary primary failure; its observed runs had none.

Final-tree `pg-unit-tests/all` passed on RAM disk: 2,839 Rove tests with zero
failures or pending tests, followed by 163 legacy cases and 1,180 checks with
zero failures or skips. Focused post-fix rewind, source-scope and self-clearing
hook checks passed 6/6. The larger activation/configuration fault selection
reached its 20-minute tool limit while processing fixtures; the configured
cancellation selection was stopped at 10 minutes without individual verdicts.
The complete suite, two strict soaks, multi-segment rewind and smaller rewind
holdout supplied the final pass criteria.

The post-milestone paired client holdout used the same RAM disk and C build,
three samples per engine, and measured server CPU plus peak RSS growth from
each server's ready state. Median native/C CPU ratios at 5,000 rows were 2.09
for binary int4, 2.24 for binary int8, 2.62 for ASCII-127, and 3.92 for
UTF-8-127. Native peak RSS growth was 0.24–0.44 MiB across these cases, versus
4.3–5.8 MiB for C; native allocations were 1.5–3.8 MiB per client probe.
At 20,000 rows, ASCII-127 and UTF-8-127 medians were 5.42 and 4.96 times C,
with native peak RSS growth about 7 MiB versus about 11 MiB for C and about
14.8 MiB native allocations per probe. These text CPU ratios miss the 3×
target. The archived pre-M6 build, run against the same C binary and workload,
also measured 4.07–4.88× C for ASCII-127 and 3.72–6.65× C for UTF-8-127 in
two samples. The text-cursor gap predates standby output parking; it remains a
general client-output tuning item. No M6-specific CPU or RSS regression is
established by these samples.

| Status | Boundary |
| --- | --- |
| Passed | Same-host three-node Patroni/Consul, two repeated link and database faults, archive and live-stream catch-up, SELECT/checkpoint overlap, maintenance replay, switchover, cold ledger, owned-process accounting. |
| Unsupported | A maliciously crafted WAL collision is outside the cooperative FNV digest proof. No upgrade or compatibility path is provided. |
| Untested | Independent hosts, real network partitions, power-loss cuts during this soak, and multi-day operation. Earlier journal publication SIGKILL tests cover process crashes, not power loss. |
