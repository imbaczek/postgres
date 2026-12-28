# Full Patroni HA qualification

## P21.1. Three-node controller harness

`t/patroni-ha.py` starts three unmodified Patroni 4.1.5 loops against three
database nodes and a real three-server Consul 1.22.1 quorum. The Python
dependencies are pinned in [patroni-requirements.txt](t/interop/patroni-requirements.txt).
It creates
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

The opt-in `--scenario switchover` exercises the next milestone. The pinned C
cluster passes. Native promotes the candidate and fences the old writer, but
the former primary cannot yet rejoin because its clean primary directory has
no native recovery control when Patroni starts it with `standby.signal`.
This remains a P21 integration gap; the HA acceptance matrix is still open.
