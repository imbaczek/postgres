# pg-lisp — a minimal PostgreSQL-wire server in Common Lisp

`src/lisp/` implements a small, self-contained server that speaks enough of the
PostgreSQL frontend/backend protocol (v3) for `psql` to connect and run a
deliberately small SQL subset. It mirrors PostgreSQL's directory shape and
function names (`tcop`, `libpq`, `access/heap`, `access/nbtree`, `access/transam`,
`storage`, `catalog`, `parser`, `executor`) but implements only the MVP paths.

This is an educational port. Avoid production use. See "Known gaps" below.
The [backend guide](MODULES.md) follows SELECT, index construction and
VACUUM through the source and explains where each resource is owned.
The [compatibility matrix](COMPATIBILITY.md) compares the native backend with
the PostgreSQL manual and links individual features to checks and source.
See the [ranked roadmap](TODO-compatibility.md) for what changed and what comes next.

## Requirements

- SBCL with threads and `sb-bsd-sockets`, available as `sbcl` on `PATH`; set
  `SBCL=/path/to/sbcl` to use another executable.
- `psql` 16.x for the acceptance test.
- x86_64 Linux. Wire integers are big-endian; on-disk page integers are
  little-endian (native x86).

## Running

```sh
cd src/lisp
./pg-lisp.sh -p 5439 -D /tmp/pgdata
```

In a second shell, connect to `postgres` as `postgres` first. A new cluster
also contains `template0` and `template1`. An unknown database name gets
SQLSTATE `3D000`. Create a database explicitly before pointing a client at it.

```sh
psql -h 127.0.0.1 -p 5439 -U postgres -d postgres -c 'CREATE DATABASE app'
psql -h 127.0.0.1 -p 5439 -U postgres -d app -c 'SELECT current_database()'
```

Run `CREATE DATABASE` and `DROP DATABASE [IF EXISTS]` as standalone commands
outside a transaction. The bootstrap role can create UTF8 databases using
an empty, idle template and the native C locale. DROP protects the current
database, templates, `postgres`, other users of the database, and persistent
logical replication state. There is no FORCE or ALTER DATABASE support.

For a preloaded startup using the same SBCL executable and source tree,
build an image and select it explicitly at launch.

```sh
python3 t/build-performance-core.py --server-image /tmp/pg-lisp-image
PG_LISP_CORE=/tmp/pg-lisp-image/pg.core ./pg-lisp.sh -p 5439 -D /tmp/pgdata
```

The image includes Swank. The launcher and server cap the collection
interval at 32 MiB. The builder's `--gc-threshold-kib` option can select
a smaller interval. Keep the image's build directory and
rebuild after changing SBCL or updating the source tree.

On a supported x86-64 build, add `--defer-simd` to keep the compiled native
kernels and defer loading the full SB-SIMD compiler contrib until code reload.
The builder uses the ordinary image path if the compiler cannot produce
the required AVX2 kernels.

Then, in another shell:

```sh
psql -h 127.0.0.1 -p 5439 -U postgres -d postgres
```

Options: `-p PORT` (default 5433), `-h HOST` (default 127.0.0.1), `-D PGDATA`
(default `./pgdata`). PGDATA is created on first boot with `PG_VERSION`,
`global/`, `base/`, `pg_xact`, and `pg_catalog.dat`. Ports are validated at
startup (1..65535) and a missing option value is a clean error, not a crash.
`--temp-file-limit-bytes BYTES` caps the live spill files used by one query and,
separately, each transaction's logical capture spool;
`-1` (the default) means unlimited. `PG_QUERY_TEMP_FILE_LIMIT_BYTES` sets the
same value when the command-line option is omitted. Spill files live in private
`PGDATA/pgsql_tmp` namespaces keyed by process identity and session/query; startup
removes namespaces it can verify are abandoned and preserves unknown owners.
`--sort-arena-limit-bytes BYTES` enables an experimental SBCL arena for each
`ORDER BY` sort run. The default `-1` disables it; enabled capacities must be at
least 65536 bytes. `PG_QUERY_SORT_ARENA_LIMIT_BYTES` supplies the value when the
option is omitted. This requires an SBCL build with recoverable arena exhaustion
and its default arena extension predicate; unsupported builds reject the option
at startup. Capacity exhaustion reports SQLSTATE `53200` and follows ordinary
statement/transaction error handling.
`--swank-port PORT` optionally opens the Swank listener on `127.0.0.1`; the
Swank code is loaded in the image by default, but the listener stays off unless
this option is supplied. `--swank-bind-address ADDR` selects another interface
when `--swank-port` is also set; its default is `127.0.0.1`, and the address
option by itself never starts a listener.

TCP startup uses the first matching `pg_hba.conf` rule for the actual peer and
startup user/database. The implicit default trusts loopback connections for
ordinary and physical replication startup. The supported methods are `trust`,
`reject`, and `scram-sha-256` for supported login roles. Invalid methods
and selectors reject the candidate configuration.
`hba_file` and
`ident_file` select the files, and reload validates a new policy before publishing
it. Implicit paths are under the original `-D`/`PGDATA` configuration directory;
explicit relative paths resolve against the invocation directory. Empty or
comment-only ident files are supported; a missing ident file is
nonfatal. Admitted SQL sessions retain their login role identity. Role and grant
support is limited to the implemented SQL and physical administration paths; it
is not a complete PostgreSQL authorization system. Native TCP listens on IPv4; scoped IPv6 HBA addresses are
unsupported. The separate control REPL does not use this policy.

Table ownership and `MAINTAIN` grants persist in the catalog, including separate
owners and grants on partitions. The bootstrap `postgres` role can use
`ALTER TABLE ... OWNER TO`, `GRANT MAINTAIN ON TABLE ... TO`, and
`REVOKE MAINTAIN ON TABLE ... FROM` to configure them. An eligible `LOGIN` role
with table ownership, an inherited `MAINTAIN` grant, or inherited
`pg_maintain` membership can connect for maintenance. Those sessions can submit
only `VACUUM` and `ANALYZE`; a mixed statement string is rejected before any
statement runs. Each target, including each partition, is checked before its
relation lock and again after lock acquisition. Grants and membership are
rechecked on every execution, so revocation affects an existing connection.

`bin/initdb --auth-host=scram-sha-256 --pwfile=FILE` initializes a
password-backed primary. It uses libpq to derive a verifier from the first
line of the password file and stores the verifier in a private file in PGDATA.
The server uses OpenSSL 3 for SCRAM proof verification. Native physical backups
preserve HBA policy and persisted SCRAM roles. Supported role and grant changes
are transactional and survive restart and native clone; rolled-back changes do
not persist.

Run `./build-client.sh` before using password creation or SCRAM. It builds
the checkout's libpq, psql and physical replication helper under
`libexec/pg-client/`. A clean checkout needs the C PostgreSQL build tools,
including make, a C compiler, Perl, Flex and Bison. The script can also
reuse a configured PostgreSQL build from this checkout when given its build
directory. Package the resulting directory with pg-lisp. No compiler runs
at login or during an SQL password change.

Use `bin/psql` for the matching client. PostgreSQL
[16951c4ef81](https://github.com/postgres/postgres/commit/16951c4ef81)
changed the order of SASLprep checks. Other clients can disagree for some
Unicode passwords even when they report the same development version.
Run `python3 t/interop/scram-wire.py` to check the packaged client against
both native bootstrap and SQL password creation. Physical backups keep the
original verifier.

On first initialization, missing implicit policy files located in owned PGDATA are
created without replacing existing files. Once the initialization marker exists,
a missing HBA file is an error. Physical backups copy the active policy generation,
not un-reloaded disk edits, into mutable canonical adjuncts. Backups marked as
requiring the policy reject missing or invalid adjuncts. Startup names are clipped
to 63 UTF-8 bytes; a split character currently fails with SQLSTATE `22021`.

## Physical follow with libpq

On Linux, physical follow and the backup wrapper use a helper linked with libpq
17 or later. They use `PG_LIBPQ_HELPER` when set, then an installed sibling
`bin/pg-libpq-helper`. The packaged helper from `build-client.sh` is next
when `PG_CONFIG` is unset. Otherwise the shared resolver builds a private
cache entry keyed by the helper source, compiler and PostgreSQL configuration.
The cache is under `XDG_CACHE_HOME`, or `HOME/.cache`, or the account home from
`getent` if `HOME` is unset. The fallback requires a compiler and `pg_config`;
`CC` and `PG_CONFIG` override their names or paths. An installed or explicitly
configured helper does not require those build tools. For example, to build and
select a helper explicitly from `src/lisp`:

```sh
PG_CONFIG=/path/to/pg_config t/build-libpq-helper.sh /absolute/path/libpq-helper
PG_LIBPQ_HELPER=/absolute/path/libpq-helper ./pg-lisp.sh -p 5439 -D /tmp/pgdata --control-port 7439
```

A standby with a verified native recovery base can attach its first source or
retarget an existing source through the private control REPL. For example:

```lisp
(physical-follow-retarget-conninfo "host=127.0.0.1 port=5432 dbname=postgres user=replicator"
                                  :prefix "follow" :fallback "walreceiver"
                                  :slot "standby_slot")
```

The optional public physical slot must already exist on the source. Its name has
1 to 63 lowercase ASCII letters, digits or underscores. Omitting `:slot`, or
passing `:slot nil`, requests no public slot. The receiver does not create or drop
public slots. A separate private proof pin protects the native follow binding.
Preparation retains the old accepted slot, as does a replacement failure before
publication. After publication, acceptance follows the durable binding and any
restart reconciliation; the old slot is not promised to be restored. Cold restart preserves
the accepted configuration, and automatic handoff inherits its slot. Promotion
removes the slot from follow configuration without dropping it on the source.
The `slot_name` field of `pg_catalog.pg_stat_get_wal_receiver()` reports the public
slot name, not the private proof pin.

The target can be on the same timeline or a descendant. The direct endpoint API
`(physical-follow-retarget "127.0.0.1" 5432 "follow")` is also available. If
the first connection fails, the unattached standby continues replay without a
receiver. `physical-follow-stop` rejects an unattached standby; use replay pause
to pause replay. The original bootstrap pin remains of unknown ownership and is
not retired by this attachment.

Patroni's default clone method can use `bin/pg_basebackup` to copy a native
primary over TCP. The private `BASE_BACKUP_NATIVE` command creates a consistent
image by pausing source mutations while it stages the copy; SQL can proceed while
the staged image is streamed. This is not C PostgreSQL's online `BASE_BACKUP`
protocol or backup format. Only primary sources are supported. Create the
permanent physical follower slot before accepting a clone: the temporary export
slot is dropped once staging is durable. If required WAL is missing before the
follower attaches, attachment fails and the follower must be reseeded.

Failed or interrupted clients clean up their private destination stage, though
SIGKILL can leave a `.pg-native-backup.*` sibling.
Source startup sweeps abandoned stages only for the current cluster identity;
stages belonging to an old reseed or relocated cluster are left alone.

Pinned Patroni 4.1.5 has exercised its stock `post_bootstrap` role provisioning
and a supplied-leader lifecycle through clone, promotion, native rewind and
former-primary rejoin. The SCRAM lifecycle uses a dedicated rewind login for
Patroni’s checkpoint query and native rewind, then normal Patroni replication
credentials for follow. The four SQL file grants cover only the supported
rewind files. A cluster administrator also sets the native `NATIVE_REWIND`
role option to authorize native capture. Grant this option only to roles
trusted to read a full physical image, including credential data in the catalog
and WAL. The option permits rewind commands within the existing lease protocol.
Regular streaming, base backup, and slot management still require replication
privileges. Any operating-system account with access to PGDATA, its physical
backups, or its WAL archives must be trusted with the same data.
A former primary cannot directly follow without verified native recovery
provenance. No coordinator is included.

An existing verified native recovery base and control can also start with
`standby.signal`. Startup samples the signal names once, enables streaming recovery
before listeners open, and durably disables receipt while retaining the saved
binding and cleanup obligations. Replay starts without a receiver; an explicit
retarget can attach one. Adding or removing a signal and reloading does not change
the startup choice. Without a signal the existing manual behavior remains.
`recovery.signal` alone requests archive-only recovery, which is rejected because
it is not implemented; when both names are present, standby takes precedence.
Signal files do not supply missing native base provenance, and missing recovery
control fails startup. Committed promotion takes precedence and retires both signal
names found during cleanup, with directory synchronization. Unlike C PostgreSQL,
which removes the names seen at startup, this also removes names added later so a
cold retry cannot accidentally enter recovery. Symlink targets are left intact.

`recovery_target_timeline` accepts `current`, `latest` (the default), or a numeric
timeline ID. It is a POSTMASTER setting: cold startup applies it, and reload
reports changes as pending restart. `SHOW` and `pg_settings` retain its spelling.
For a verified native recovery base, `primary_conninfo` selects the upstream
and `primary_slot_name` selects its public physical slot. Coordination is
outside this scope.
Effective multihost profiles are unsupported.
The original conninfo is resolved again on normal reconnects. If the selected
route changes, the receiver prepares a new binding before querying or receiving
WAL. Cleanup uses the saved selected route and credential; if that credential is
revoked, the cleanup entry remains queued. Saved profiles contain secrets and
are stored in control files created with mode 0600 before writing. The private
frozen profile has a 32 KiB budget within a control envelope of about 70 MiB. The SQL
status interface is
`pg_catalog.pg_stat_get_wal_receiver()`.

The default libpq fallback application name is the startup `cluster_name` when
nonempty, otherwise `walreceiver`; an explicit `:fallback` overrides that default.
An explicit libpq `application_name` takes precedence over the fallback.

`t/libpq-follow.sh` is the integration acceptance wrapper for this path.

## Write-ahead logging

The server appends native WAL under `PGDATA/pg_wal`. Batches carry page
images or supported compact edits and a terminal record. Page checksums
include the relation, fork and block identity. WAL bytes and new segment
names are synced before control advances the durable end. Startup can sync
and adopt complete records beyond that end. Only a damaged tail in the last
segment starting at or after the saved durable end is eligible for truncation.
Recovery applies complete batches after the saved checkpoint.

See the [storage review](STORAGE-BACKENDS.md#current-storage-contract) for
the current I/O, commit, checkpoint and recovery paths and the
[experiments with external storage](STORAGE-BACKENDS.md#experiments-on-the-current-server).

Maintenance WAL compression is experimental and disabled by default.
Set `PG_LISP_EXPERIMENTAL_WAL_LZ4=spill` to compress maintenance batches
that would otherwise spill their page images to disk. Set it to `1`
to try compression for every eligible maintenance batch. Both modes
require `liblz4.so.1` for encoding. Recovery uses the Lisp decoder,
and any server that consumes the WAL must support the LZ4 page tag.

Native WAL and storage metadata use CRC32C (Castagnoli), with no foreign
checksum calls. For validated slices with the canonical table, SBCL uses
x86-64 SSE4.2 when available, with PCLMUL folding for slices of at least 64
bytes when both features are available. Little-endian ARM64 uses CRC32
instructions when supported. Other cases use a scalar kernel compiled with
safety 1. ARM feature discovery uses Linux HWCAP or macOS sysctl and fails
closed; cached features are refreshed on load and saved-image startup. PMULL
is detected and reserved for future use, but no PMULL kernel is implemented.
ARM tests have run under QEMU; native Graviton and Mac performance and the
Darwin runtime probe are not yet hardware-qualified. Existing development data
with IEEE CRC-32 checksums is incompatible; there is no legacy checksum reader.

Native WAL checkpoints preserve source counters, checkpoint time
and explicit start/end/redo positions in the record and the CRC-checked WAL
control copy. The copy advances only after data/CLOG sync. Startup requires
WAL9 and PGWAL6 control data. A nonzero checkpoint end requires a matching
PGCKPT02 copy. Native streaming uses `pg_lisp_wal_9`. This format includes
transaction outcome coverage, abort records and named restore points.
Native WAL and control files are incompatible with C PostgreSQL disk formats.
During startup recovery and physical standby replay, page records for a batch
are validated and staged in a spool that spills above 4 MiB. After the terminal
record is validated, replay validates the spool before applying its page records
in WAL order. Physical history validation also uses this staging mechanism. The
temporary file is cleaned up at batch completion or unwind and does not use the
SQL temporary-file quota. Each page record and catalog chunks are still decoded
in memory; standby replay preflight also retains metadata proportional to the
number of pages.
Primary WAL publication also stages copied page records in an internal spool,
building bounded record-sized chunks in sorted page-key order and validating the
spool before the terminal record. Each transaction spool retains up to 8 MiB
of complete records and spills the remaining records to a temporary file
outside the SQL temporary-file quota. Maintenance keeps its 4 MiB threshold.
Transactions and maintenance hand sealed spools and dirty
maps to a WAL-locked FIFO at their terminal records. Each transaction owner also
holds its CLOG completion, reserved before the terminal insertion attempt and
published against the actual terminal end. Maintenance owners have no completion.
Reads find the newest queued page together with its contributor metadata. An
accepted asynchronous commit reads as committed through the CLOG overlay while
its raw CLOG bits remain in progress. The primary WAL writer settles the FIFO:
it flushes WAL and validates the captured prefix, then completes each head's
CLOG status before applying its pages and retiring its resources. A fresh primary
snapshot settles pending publications before capturing its XID horizon; retained
transaction and portal snapshots keep their existing horizons.
When the FIFO is empty, an eligible writer cycle also flushes outstanding WAL.
Native cycles hold the WAL mutex and sync the complete tail; they do not implement
C's page rounding or background flush timing policy.

With `synchronous_commit=off`, a transaction can return before its WAL is
durable and can be lost in a crash. Its queued owner retains the pages, spool and
CLOG completion after backend cleanup. Pressure limits, relation resets or an
unavailable writer force synchronous completion; final DDL and remote waiting
also force a local flush. A synchronous successor drains predecessors before its
own status and callback. Catalog, checkpoint, CLOG reset, XID reservation,
resource, recycling and namespace changes
are synchronous barriers. Relation resets force synchronous completion, with prior
owners settled before private replacement pages are published. Storage installation,
adoption and identity replacement require no outstanding debt. These barriers do not make
catalog operations or resets asynchronously owned.

The primary retains at most 1,024 dirty page vectors across its shared cache,
private batch and pending owners. Further pages use process-owned scratch slots
with checksums bound to the page identity. Scratch is transient, exempt from
the SQL temporary-file quota, and released when its
last reference is gone. Page keys, contributor metadata and the sorted key list
remain in memory and grow with dirty pages; temporary record buffers also use
memory. The retained-publication pressure limits bound asynchronous acceptance,
not a transaction's transient allocations or total process memory. They do not
remove logical transaction size limits. WAL is flushed before raw CLOG commit
bits and page application, even when the logical overlay is already committed.
`TRUNCATE` records one compact storage reset per replaced fork instead of
writing empty page images for its old blocks. Replacement pages remain private
until commit; recovery applies the reset and replacement images only after the
batch terminal is durable. Work includes discarding staged cache entries and
private pages, as well as handling replaced relations and new pages. It does not
walk old physical pages or log an image for each one. See the
[supported native formats](PHYSICAL-HA.md#supported-native-formats) for
accepted stored WAL, stream, and restartpoint versions.
`./t/checkpoint-snapshot.sh` covers retired-format rejection, publication
crash boundaries, control-copy mismatch rejection, and standby restartpoints.
Native XID reservations carry the source upper bound separately from reader
visibility. `./t/xid-reservation.sh` exercises control-file crash windows,
reader-only allocation, checkpoint-only counter progress, and retired
restartpoint rejection.

WAL control v6 records filename namespace separately from insertion and
checkpoint timelines. Server startup requires 24-digit timeline-qualified names.
Use a fresh development cluster after a pg-lisp storage format change.
Initialize standbys from a new physical backup of that cluster.
`./t/wal-namespace.sh` verifies qualified restart and legacy rejection before
PID repair or storage changes.

## Observability

The [observability demos](OBSERVABILITY.md) show how to read statement
pressure over SQL, export metrics to Prometheus or StatsD and import a
Grafana dashboard. The exporter needs no control socket. On a private
development server, the optional `pg/observe` system can record one SQL
connection's conditions, waits, commits and index-only scans.

The [scoped agent demos](AGENT-VIEWS.md) let a diagnostician, tuner and
standby watcher inspect selected evidence through a pipe or a short-lived
helper. The trusted operator keeps the database connection and REPL.

## Hot reload and control REPL

Send `SIGHUP` to a running server, or call `pg_reload_code()`, to recompile and
reload the `pg` system in place:

```sh
kill -HUP "$(pgrep -f 'sbcl.*boot.lisp')"
```

Functions are redefined live, so existing connections and global state (xact
counters, catalog, relation files) survive. Two caveats: a change to a
`DEFSTRUCT` layout needs a real restart, and a reload whose compilation fails
partway can leave a mixed image, so restart if the reload log shows an error.
`t/hot-reload.sh` exercises the SIGHUP path.

For interactive work there is also an out-of-band control REPL. It is **off by
default** because it evaluates arbitrary Lisp; enable it explicitly:

```sh
CONTROL_DIR=$(mktemp -d)
./pg-lisp.sh -p 5439 --control-port 5490 \
  --control-socket "$CONTROL_DIR/pg.sock"
```

`--control-port` binds a TCP listener on `127.0.0.1` only; `--control-socket`
binds an AF_UNIX socket and `chmod`s the node to `0700`. Its parent directory
must already be owned by the server user and have mode `0700`. Either or both
may be given. A clean shutdown removes the Unix socket. After an unclean exit,
remove the stale socket path manually before restarting.
On Linux keep the full socket pathname below 108 bytes. For tests that
create nested nodes, use a short private `TMPDIR`. A longer name can be
truncated at bind time and cause `chmod` to fail on the requested path.

Then connect with any line-oriented client. Over TCP:

```sh
nc 127.0.0.1 5490          # or: socat - TCP:127.0.0.1:5490
```

Over the Unix socket:

```sh
nc -U "$CONTROL_DIR/pg.sock"  # or: socat - UNIX-CONNECT:"$CONTROL_DIR/pg.sock"
```

The REPL starts in the `pg` package and prints the value of each form you type.
Two helpers are provided: `(reload)` recompiles and reloads in place, and
`(quit)` closes the connection. Any other Lisp can be evaluated too, e.g. to
inspect server state. Reader evaluation (`#.`) is disabled, so a form is never
executed merely by being read; `eval` then runs the parsed form. `t/control-repl.sh`
exercises both transports and a reload through the REPL. Note that `telnet` sends
terminal-negotiation bytes that the reader will parse as Lisp; use `nc`/`socat`
instead.

## Shutdown and backend signaling

Signals follow PostgreSQL's postmaster:

| Signal | Mode | Behavior |
| --- | --- | --- |
| `SIGTERM` | smart | stop accepting new clients, wait for connected ones to leave, then exit 0 |
| `SIGINT` (Ctrl-C) | fast | abort active transactions, disconnect clients, exit 0 |
| `SIGQUIT` | immediate | exit 1 at once, skipping cleanup |

A later signal may escalate (smart → fast → immediate), never de-escalate.
While shutting down, new connections are rejected with `FATAL 57P03`
("the database system is shutting down") before authentication, exactly like
PostgreSQL's `canAcceptConnections()`.

The SQL admin functions follow `signalfuncs.c`; `pg_reload_code()` is a local
helper for this Lisp server:

```sql
SELECT pg_backend_pid();
SELECT pg_cancel_backend(pid);                 -- ERROR 57014 in the target
SELECT pg_terminate_backend(pid [, timeout]);  -- FATAL 57P01, connection ends
SELECT pg_reload_conf();                       -- asynchronous configuration reload
SELECT pg_reload_code();                       -- recompile and reload the Lisp system
```

`pg_cancel_backend` cancels the running statement at a safe point; a cancel
aimed at an idle backend is ignored, as in PostgreSQL. `pg_terminate_backend`
delivers the FATAL even to an idle backend and returns true once the signal is
sent. With a positive millisecond `timeout` it waits for the backend to
disappear and returns false if it does not; a negative timeout raises `22003`.
An unknown PID produces a `WARNING` and returns false. `t/shutdown.sh`
exercises backend signaling and both reload functions through SQL and the raw
TCP CancelRequest packet, including rejection of invalid PID/key pairs, plus
smart/fast/immediate shutdown and escalation.

## Supported SQL

[VALUES](compatibility.html#id=queries-values) supports multiple rows, including
standalone ordered queries and derived tables. Single rows can also serve as
set-operation arms and recursive CTE seeds.
`GREATEST` and `LEAST` choose a common supported
type and ignore NULL inputs unless all inputs are NULL. `chr`, `array_to_string`
and `string_to_array` support the corresponding text and array operations,
including optional NULL replacement arguments.
The deprecated `txid_current()` assigns or returns the current top-level
transaction ID when executed, and rejects calls during recovery.
Scalar [`oid8`](compatibility.html#id=type.oid8) supports text input and output,
column storage, casts from signed integers and `oid`, casts to `bigint`, implicit
integer coercion and JSON conversion. Array and binary support remain limited.

[`DO`](compatibility.html#id=sql-do) compiles inline PL/pgSQL when the command
executes. Blocks can declare variables, assign values, branch with `IF`, loop,
execute dynamic SQL and handle exceptions. `ASSERT` and bound cursor
declarations are outside this subset.

Supported scalar and fixed-descriptor composite functions can appear in `FROM`.
A scalar function produces one row even when its value is NULL or FALSE. Its
whole-row alias denotes the scalar value, including with a column alias; a
one-column derived table still denotes a record. A set-returning call must be at
the top level of a FROM item; scalar subqueries keep their own query context.
Dynamic RECORD results without a supported descriptor are not supported.

Supported [column types](compatibility.html#area=Data+types) include
`boolean`/`bool`, `smallint`/`int2`, `int`/`integer`/`int4`, `bigint`/`int8`,
`oid8`, `inet`, `uuid`, `numeric`/`decimal` (including precision and scale),
`real`/`float4`,
`double precision`/`float8`, `date`, `time` and `timestamp` with or without time
zone, `interval`, `varchar` / `character varying`, `text`, `bytea`, `json`,
`jsonb`, `bytea[]`, `json[]`, and `jsonb[]`. Unbounded variable-width values, including `numeric`, can use
inline compression or the table's TOAST storage when needed.
TOAST selection defaults to `MAIN` for `numeric` and `EXTENDED` for text,
varchar, bytea, JSON, JSONB and the supported bytea, JSON and JSONB arrays.
`ALTER TABLE ... ALTER COLUMN ... SET STORAGE`
accepts `PLAIN`, `EXTERNAL`, `EXTENDED`, `MAIN`, and `DEFAULT`. The policy
applies to subsequent writes; existing values remain readable after a change.
Full TOAST fetch walks the B-tree prefix under a read lease, validating and
copying one chunk at a time into a complete stored-payload buffer. It rejects
missing, misordered or malformed chunks and mismatched index entries. The full
value still occupies memory. Inline and external PGLZ decoding reads a validated
range of the existing source buffer without copying the compressed stream; the
external stored payload and full decompressed output still require allocations.
Malformed streams and trailing bytes in the selected range are rejected.
An UPDATE, including `ON CONFLICT DO UPDATE`, reuses external TOAST pointers
for columns omitted from its assignments and direct self-assignments whose
encoded value matches the claimed row. It also retains eligible inline
compressed values for these cases. Reuse comes from the physical row version
actually claimed after any concurrent-update recheck. Other assignments use
the current storage policy, even when their computed value equals the old one.
For a simple UPDATE, unassigned external columns that are neither referenced
nor indexed can defer detoasting; SET and WHERE inputs, assigned columns and
index keys remain materialized. Captured updates also materialize replica
identity columns, and updates without a usable identity fall back to full-row
materialization. Recognized simple CHECK and RETURNING expressions demand their
referenced columns, including OLD and NEW references. Joins, subqueries and
unrecognized expressions, including in CHECK or RETURNING, fall back to full
materialization. A concurrent-update recheck uses the row version
actually claimed. Logical admission conservatively includes reused external
values in its full-row size bound even when an unchanged marker makes the event
small; a sufficiently large bound triggers full-row materialization and transport
validation.
For `INSERT ... SELECT` from supported scans, nested-loop joins, derived tables,
and chained CTEs with supported scan and join producers, UNION arms, and optional filters,
sorting, top-N or LIMIT, direct projected columns
and the selected CASE or COALESCE
branch can retain compressed values through compatible assignments. This includes
compatible `excluded` and existing-row expressions in `ON CONFLICT DO UPDATE`. External source
values are detached from their original table; PLAIN targets flatten them.
Recursive UNION retains origins through supported working-table plans while
duplicate elimination compares logical values. Scalar subqueries with supported
plans retain the selected datum, including correlated outer references. Supported
scalar subqueries also retain compatible compressed values in INSERT VALUES and
UPDATE assignments. Supported UPDATE FROM source plans retain their raw source
slot origins through replay and concurrent row rechecks. An external descriptor
may be reused only when it matches the corresponding attribute of the claimed
old row and the assigned value remains unchanged.
LATERAL joins also retain origins from their outer rows. Grouping and DISTINCT retain
the first representative; MIN/MAX retain the first non-NULL input until another
non-NULL input is compared. Compatible binary casts and varchar/numeric typmod
widening retain provenance; casts that transform the datum clear it. Source and
shared-key values retain provenance through supported windows, whose MIN/MAX
transitions follow the same first-input rule. Supported set-returning projections
retain input origins for each emitted row; generated result slots have no origin.
For an interpreted SELECT plan with a projection over one base-table sequential
or non-parameterized index scan, optionally with filters, sorting or top-N,
and LIMIT, external values unused by the projection, filters, ordering, and
index qualification are not fetched. Demand analysis recognizes columns, constants, casts, Boolean and
arithmetic operators, and function calls with recognized arguments. Other plan
or expression shapes fall back to full tuple materialization.
Supported single-table aggregate plans also identify the source columns needed
by grouping, aggregate arguments, filters, and index qualification. For example,
`COUNT(*)` does not fetch an unrelated external value. Aggregate shapes or
expressions that demand analysis cannot prove fall back to full materialization.
An internal TOAST byte-slice API reads only intersecting chunks of an
uncompressed external value under an active snapshot protecting its parent.
It validates the pointer and requested chunks, but does not check unrequested
chunks. For a nonempty compressed slice it reads and validates every stored
chunk and the complete PGLZ stream, retaining the requested slice and a 4096-byte
history rather than the full value. Empty slices skip chunk checks. The limited
SQL bytea substring optimization described below uses this API.
Fixed-width types accept only `PLAIN` or `DEFAULT`. `VACUUM FULL` preserves
inline compressed values and can retain externally compressed values under a
non-`PLAIN` policy. An external value rewritten under `PLAIN` is flattened;
if it cannot fit on a heap page, the rewrite fails and leaves the original table intact.

`json_typeof(json)` and `jsonb_typeof(jsonb)` return the top-level type as
text: `object`, `array`, `string`, `number`, `boolean`, or `null`.
`json_array_length(json)` and `jsonb_array_length(jsonb)` return the number of
top-level array elements as an integer; objects and scalars raise SQLSTATE
`22023`. All four return SQL NULL for SQL NULL input. JSON null is a JSON
scalar, so its type is the text `null` and it is not an array.
`to_json`, `json_build_array`, `json_build_object` and their JSONB builder
counterparts construct values from supported SQL scalar and array types. JSON
builders preserve nested JSON text, key order, and duplicate keys; JSONB
builders normalize objects and keep the last duplicate key. Explicit VARIADIC
array arguments are expanded, and SQL NULL values become JSON null. Construction
materializes its result.
JSONB `||` merges top-level objects with right-hand keys winning. Otherwise it
concatenates arrays, treating each non-array root as a single element. The merge
is not recursive. Generated values obey the 512-level nesting limit.
`jsonb_set(jsonb, text[], jsonb [, boolean])` returns a copy with the specified
object key or array element replaced; the optional create flag defaults to true.
Earlier path steps must exist. At the final step, creation can add an object key
or prepend/append for an out-of-range negative/positive array index. Negative
indices count from the end. Scalar roots raise an error, as do NULL path elements
and invalid array indices reached during traversal; unreachable later elements
are not validated. An empty path leaves a container unchanged. Paths use the
supported one-dimensional text array representation. JSONB values remain
materialized; unchanged tree branches are shared without mutating inputs.
`jsonb_insert(jsonb, text[], jsonb [, boolean])` uses the same path traversal
and inserts before an existing array element by default, or after it when the
optional flag is true. Out-of-range negative and positive indices prepend and
append respectively. For objects it inserts a missing final key and errors if
that key already exists. Earlier path steps must exist. Inputs remain unchanged
and the JSONB trees remain materialized.
JSONB `-` accepts text or one-dimensional `text[]` to remove top-level object
keys or matching string elements of a top-level array; NULL entries in the key
array are ignored. With an integer it removes an array element, counting negative
indices from the end. `#- text[]` deletes an existing nested path, leaving
missing paths unchanged. Scalar roots and integer deletion from objects raise
errors; path traversal rejects reached NULL elements and invalid array indices.
These operations preserve their inputs and operate on materialized JSONB trees.
`to_jsonb` accepts typed text, varchar, name, boolean, integer, numeric, float,
JSON, JSONB, bytea, oid, internal char, bit, date/time types, interval, pg_lsn
and int2vector, plus existing supported arrays of applicable element types.
SQL `bytea[]`, `json[]` and `jsonb[]` are supported, as are JSON documents
with array roots. SQL NULL input returns SQL NULL;
NULL array elements become JSON null. JSON input is parsed as JSON, while text
becomes a JSON string. Finite floats use session-controlled float output before
numeric conversion; NaN and infinities become strings. Dates and timestamps use
XSD-style output independent of DateStyle; timestamptz uses the session time
zone. Other type output follows applicable session settings, including
`bytea_output`; only `postgres` IntervalStyle is supported. Records and other
unsupported types raise `0A000`. The result is materialized and subject to the
JSON nesting limit.

Decimal literals and numeric casts support finite values; numeric casts also
accept NaN, infinities, and signed hexadecimal, octal, and binary integer input
with PostgreSQL's underscore rules. Precision-constrained numeric values are rounded and range checked. Floating
types use IEEE values, including NaN and infinities. Date/time and interval
types support casts, comparisons, and the implemented arithmetic operators;
time and timestamp precision is at most six fractional digits. Interval field
and precision modifiers are supported. These are subsets of PostgreSQL's full
type and operator catalog, not a promise that every input spelling or function
is implemented.

SQL array expressions support bytea, JSON, JSONB, text, varchar, name, internal `"char"`, bool,
int2, int4, int8, numeric, float4, float8, oid, date, time, timetz, timestamp,
timestamptz, interval, pg_lsn, bit and int2vector elements. `ARRAY[...]` chooses a common element type; an empty
constructor needs a type supplied by context or a cast. Nested constructors
must have matching dimensions and lower bounds, and support up to six
dimensions. `array_length`, comparisons, scalar `ANY`/`ALL`, and text
`array_agg` are supported in the implemented expression subset. Table columns
support `bytea[]`, `json[]` and `jsonb[]` with PostgreSQL ArrayType encoding
and TOAST; other array expression types do not imply table-column support.
`json[]` has no equality or ordering operations, grouping or B-tree indexes;
`bytea[]` and `jsonb[]` support comparisons and B-tree indexes, although an
equality predicate may still use a sequential scan. These arrays materialize
for text output and logical replication. Each has an element-count limit of
the query frame budget divided by eight, even when all elements are NULL; a
logical event also applies that limit across its materialized array elements.
Scalar read subscripts on registered SQL array types use actual dimensions and
lower bounds, with up to six indices coerced to int4. A NULL array or index,
wrong number of indices, or out-of-range index returns SQL NULL. The array is
materialized for access. Read slices support omitted bounds and mixed scalar and
slice groups, clipping bounds to the source dimensions. Nonempty results use
one-based lower bounds; disjoint slices return an empty array. A NULL array or
explicit NULL slice bound returns SQL NULL.
UPDATE supports scalar element assignment to array columns. Multiple assignments
to one array are applied in order while their indices and right-hand expressions
read the original row. A NULL or empty array is initialized at the assigned
indices; one-dimensional arrays can expand with NULL-filled gaps, while existing
multidimensional arrays require in-range indices. NULL assignment indices error.
An UPDATE supports at most 512 element assignments to the same array column.
UPDATE also supports slice assignment, including mixed scalar and slice groups.
It consumes a row-major prefix of the source array regardless of source shape;
too few elements error. A NULL source leaves the destination unchanged (a NULL
destination becomes empty). Explicit NULL bounds error, and omitted bounds on an
empty destination must be supplied. One-dimensional destinations can extend;
existing multidimensional destinations require in-range bounds. At most 512
element and slice assignments combined may target one column. Element DEFAULT
and direct `int2vector` subscripting are unsupported. The same scalar and slice
assignments are supported in `ON CONFLICT DO UPDATE`; their expressions can
refer to the claimed row and `excluded` values.

Typed array input accepts brace-delimited values, quoted and backslash-escaped
elements, unquoted `NULL`, rectangular nested arrays, and explicit bounds such
as `[0:1]={10,20}`. Elements go through the target type's input conversion.
Ordinary empty arrays have no dimensions; absent explicit bounds, lower bounds are 1.
The legacy untyped literal path for scalar `ANY`/`ALL` accepts only
one-dimensional input without explicit bounds.

`int2vector` text input accepts space-separated decimal smallints. Its input
representation uses one dimension with lower bound 0, even when empty. A direct
`ARRAY[...]::int2vector` constructor instead constructs an int2 array in context,
retaining the constructor's dimensions, bounds, and NULL elements. A general
cast from an existing array to `int2vector` is not supported. Casting an
`int2vector` to `int2[]` preserves its dimensions and bounds, including the
zero-length dimension; casting to a different supported array element type
converts the elements and produces a dimensionless empty array when empty.

Internally, `sql-array` stores an element type ID, a flat row-major element
vector (including SQL NULL markers), dimension lengths, and lower bounds.
The dimension and lower-bound lists have equal length, and the dimension
product matches the element count for nonempty arrays; ordinary empty arrays use an
empty vector and no dimensions or bounds, with the `int2vector` cast exception
described above. Sort-arena copying recursively copies
the array and its compound values, and query spill preserves all four fields
and restores them on replay. This is an executor representation, not the C
server's on-disk array format.

`width_bucket(value, thresholds)` returns the number of thresholds less than or
equal to the value, using a binary search. Thresholds must be one-dimensional
and contain no NULLs; an empty array returns zero. The caller must supply
ascending thresholds: their order is assumed, not checked. The supported
threshold element types are the array expression types listed above.
The two-argument overload resolves a common type from the value first and then
the threshold element type; unknown literals are resolved from that type. An
`int2vector` threshold supplies int2 elements, while `int2vector[]` supplies
int2vector elements. Ordinary array-valued operands require an array type over
that array type, which is unavailable: even with a NULL threshold, resolution
reports SQLSTATE `42704` before strict NULL evaluation. An int2vector operand
can instead resolve to `int2vector[]` thresholds. Incompatible argument types
fail function resolution before this array-type lookup.
For `timetz` thresholds, compatibility follows the tested little-endian 64-bit
C peer: its fixed-width search uses a 12-byte stride over 16-byte aligned
elements. Results for multiple thresholds can therefore differ from a logical
`timetz` comparison and from C builds with a different layout.
`width_bucket(value, bound1, bound2, count)` supports numeric and float8
arithmetic, ascending or descending bounds, and a positive int4 count. Values
outside the range return 0 or count + 1; the first bound is included and the
second excluded. Bounds must be finite, unequal and not NaN. Both forms return
NULL when an argument is NULL.

`random()` returns a float8 uniformly in [0, 1). `random(min, max)` supports
integer, bigint, and numeric bounds, inclusive at both ends; numeric results
use the greater input scale. Bounds must be ordered, and numeric bounds must
be finite. Named `min` and `max` arguments are supported. Calls are strict:
NULL arguments yield NULL. `setseed(float8)` accepts values from -1 through 1,
returns SQL void (an empty, non-NULL text field on the wire), and rejects NaN
and out-of-range values. Ambiguous overloads, such as two smallint arguments,
require explicit casts.

Each connection has its own shared random state, initialized on first use.
`setseed` resets that state, so the same seed and sequence of calls reproduce
the same results. State changes survive transaction rollback. The implementation
uses PostgreSQL's xoroshiro128** generator and splitmix64 seed expansion;
integer ranges use rejection sampling, and numeric ranges use scaled decimal
digits and rejection sampling. Equal bounds return the bound without advancing
the generator. This pseudorandom generator is not cryptographically secure.

Basic numeric functions include `abs`, `numeric_abs`, `sign`, `round`,
`trunc`, `ceil`/`ceiling`, `floor`, `sqrt`, `numeric_sqrt`, `exp`,
`numeric_exp`, `ln`, `numeric_ln`, `log`, `log10`, `numeric_log`, `scale`,
`min_scale`, and `trim_scale`.
`scale` returns the stored number of fractional digits; `min_scale` returns
the fewest fractional digits needed to preserve the value, and `trim_scale`
returns the value at that minimum scale. For example, `scale(1.2300)` is 4,
`min_scale(1.2300)` is 2, and `trim_scale(1.2300)` is 1.23. For NaN and
infinities, `scale` and `min_scale` return NULL and `trim_scale` returns the
input. All three return NULL for a NULL argument.
`round` and `trunc` accept an optional
integer scale for numeric values; negative scales act before the decimal point.
Numeric rounding breaks ties away from zero, while floating-point rounding uses
ties to even. Square root rejects negative inputs; `numeric_sqrt` uses numeric
arithmetic, while `sqrt` also supports floating-point inputs. `numeric_exp`
uses numeric arithmetic and `exp` also supports floating-point inputs. For both
exponential functions, NaN and positive infinity pass through and negative
infinity returns zero. Numeric exponential reports overflow for large positive
inputs and returns scaled zero for large negative inputs; floating exponential
reports overflow or underflow when a finite input yields infinity or zero.
`ln` and `numeric_ln` compute natural logarithms; one-argument `log` and
`log10` use base ten, and two-argument `log(base, value)` and
`numeric_log(base, value)` use the supplied numeric base. `ln`, one-argument
`log`, and `log10`
also accept floating-point inputs; the explicitly numeric forms use numeric
arithmetic. Logarithms reject zero and negative arguments, and a base of one,
with SQLSTATE `2201E`. These functions return NULL when an argument is NULL.

The catalog functions `float4abs(float4)` and `float8abs(float8)` share the
corresponding `abs` implementation and return their argument type. The
`float8` functions `dround`, `dtrunc`, `dsqrt`, `dexp`, `dlog1`, and
`dlog10` each take one `float8` and return `float8`; they share execution with
`round`, `trunc`, `sqrt`, `exp`, `ln`, and `log10`, respectively. These
catalog names remain distinct function identities during expression analysis.

The integer catalog functions `int2mod`, `int4mod`, and `int8mod` each take two
arguments of the named integer type (or arguments implicitly coercible to it)
and return that type. They are strict and immutable. Like integer `%`, they
return the remainder after division truncated toward zero; a nonzero remainder
has the dividend's sign. A zero divisor raises SQLSTATE `22012`, while the
minimum value divided by -1 has remainder zero. Their names remain distinct
function identities during expression analysis, including DISTINCT ordering.

The numeric catalog helpers `numeric_eq`, `numeric_ne`, `numeric_gt`,
`numeric_ge`, `numeric_lt`, and `numeric_le` compare two numeric arguments and
return boolean; `numeric_cmp` returns -1, 0, or 1. Their ordering places
negative infinity below finite values, positive infinity above them, and NaN
above positive infinity; NaN compares equal to NaN. `numeric_smaller` and
`numeric_larger` return the selected numeric argument. On equality they return
the second argument, preserving its display scale: for example,
`numeric_smaller(1.0, 1.000)` displays `1.000`. `numeric_inc` adds one,
`numeric_uminus` negates, and `numeric_uplus` returns its argument. These
helpers accept arguments implicitly coercible to numeric, are strict (a NULL
argument yields NULL), and are treated as immutable.

Floating-point math also includes `pi`, `degrees`, `radians`, `cbrt`/`dcbrt`,
`sin`, `cos`, `tan`, `cot`, `asin`, `acos`, `atan`, and `atan2`; the
degree-based variants are `sind`, `cosd`, `tand`, `cotd`, `asind`, `acosd`,
`atand`, and `atan2d`. Hyperbolic functions include `sinh`, `cosh`, `tanh`,
`asinh`, `acosh`, and `atanh`. These accept arguments coercible to float8 and
return float8; a NULL argument yields NULL. The trigonometric functions use
radians unless their names end in `d`. Degree-based functions reduce angles
and use PostgreSQL's special-angle formulas. NaN propagates, infinite inputs
to sine, cosine, tangent, and cotangent raise `22003`, and out-of-domain
inverse functions raise `22003`. Poles such as `cotd(0)` and `atanh(1)`
return infinity. Results depend on the host math library for general inputs.

`div(x, y)` and `numeric_div_trunc(x, y)` return a numeric quotient truncated
toward zero. `mod(x, y)` supports numeric and integer overloads; `numeric_mod`
uses numeric. The remainder has the dividend's sign, so `mod(-5, 2)` is -1.
`numeric_add`, `numeric_sub`, `numeric_mul`, and `numeric_div` expose the
corresponding numeric arithmetic operations; `numeric_div` uses the normal
numeric division scale and rounding, unlike `div`. Arguments must be implicitly
coercible to the selected overload; two unknown `mod` arguments are ambiguous.
These functions are strict: a NULL argument yields NULL. Division or remainder
by zero raises `22012`, except that NaN takes precedence. NaN propagates;
for division, infinity divided by infinity is NaN and a finite value divided
by infinity is zero. For remainder, infinity modulo a nonzero value is NaN,
and a finite value modulo infinity is the finite value.

`gcd(x, y)` and `lcm(x, y)` accept integer or numeric inputs and return a
nonnegative result. Integer results retain the resolved integer type and report
`22003` on overflow. Numeric results retain the larger input scale; a NaN or
infinity input produces NaN. Two unknown arguments, or two smallint arguments,
are ambiguous. `factorial(x)` accepts a bigint-coercible argument and returns
numeric; negative arguments and arguments above 32177 raise `22003`. These
functions return NULL when any argument is NULL.

Exponentiation is available as `base ^ exponent`, `power(base, exponent)`,
`pow(base, exponent)`, `numeric_power(base, exponent)`, and `dpow(base, exponent)`.
`^` associates left to right and binds more tightly than multiplication and
less tightly than unary signs: `2 ^ 3 ^ 2` is `(2 ^ 3) ^ 2`, and `-2 ^ 2`
is `(-2) ^ 2`. Parentheses can change this grouping. `^`, `power`, and `pow`
return numeric when an argument is numeric and neither argument is floating
point; otherwise they return float8. Thus two integer arguments use float8.
`numeric_power` selects numeric and `dpow` selects float8, subject to implicit
argument coercions. A NULL argument yields NULL. Zero raised to a negative
power and a negative base raised to a non-integer power raise SQLSTATE `2201F`.
NaNs and infinities follow PostgreSQL's power rules, including `NaN ^ 0 = 1`
and `1 ^ NaN = 1`. Numeric powers use decimal result scales; finite float8
overflow and underflow raise SQLSTATE `22003`.

Integer bitwise operators `&`, `|`, `#`, `~`, `<<` and `>>` support int2,
int4 and int8. Binary bitwise operands resolve to a common integer width;
shifts retain the left operand's width and take an int4 count. The named
`int2`, `int4` and `int8` helpers with `and`, `or`, `xor`, `not`, `shl`,
`shr` and `abs` suffixes are also available. These operations are strict.
Incompatible bitwise operand types raise `42883` during operator resolution;
unresolved unknown operands can instead raise the ambiguous-operator error
`42725`. Both errors include the operand type signature and explicit-cast advice.
Generic operators bind below arithmetic and associate left to right; prefix
generic operators take an arithmetic expression as their operand. Prefix `@`,
`|/` and `||/` provide absolute value, square root and cube root respectively.
They accept supported numeric operands; `|/` and `||/` return float8, while
`@` preserves the numeric overload. Unknown literals and NULL resolve through
the preferred float8 overload. An incompatible typed operand raises SQLSTATE
`42883` during analysis, after errors in analyzing the operand itself; invalid
unknown literal input raises its input conversion error after operator resolution.
Shift counts are masked as on the x86 C peer, with int2 promoted to 32 bits
before shifting. C does not define all signed shift cases portably, so results
for such cases may differ from a PostgreSQL server built for another host.

Constant target expressions are evaluated during execution rather than folded
during planning. Consequently, `WHERE false` or `LIMIT 0` can suppress errors
from constant SELECT targets that PostgreSQL would raise while planning.

[RANGE tables](TODO-partitioning.md#p17-range-partitioning) support a
single bigint, timestamp or timestamptz key. INSERT, INSERT SELECT and
COPY FROM route rows after coercion. UPDATE through a parent can move a
row between leaves. Use `RETURNING old.tableoid::regclass, new.tableoid::regclass`
to see both relations. A direct leaf update cannot leave its range.
ON CONFLICT DO UPDATE cannot move a row. A parent has no storage and
each primary or unique key must include the partition key.
[ATTACH](TODO-partitioning.md#4-attachment-detachment-and-indexes)
checks the candidate's rows and reuses matching local indexes. Blocking
DETACH retains the table and indexes. TRUNCATE on the parent reaches
all current leaves. DROP on the parent removes its attached leaves.
Inspect the hierarchy with `pg_partition_tree`, `pg_partition_ancestors`,
`pg_partition_root`, `pg_get_partkeydef` and `pg_partitioned_table`.
Preview bounded RANGE maintenance with
`plan_partition_maintenance(parent, origin, stride, horizon, as_of)`: its typed
rows identify exact bounds to create, existing matches and conflicts. The
preview does not change the hierarchy.
Store the grid with `configure_partition_maintenance(parent, origin, stride,
horizon)` and create up to `max_actions` missing leaves with
`run_partition_maintenance(parent, as_of, max_actions)`. The runner stages work
in the caller's transaction; repeated calls converge. Time policies use UTC
calendar boundaries. See [policy and runner details](TODO-partitioning.md#2-durable-policy-and-bounded-manual-runner).

Set retention with `configure_partition_retention(parent, keep_previous, action)`,
where action is `detach`, `drop` or `none`. Run one bounded batch with
`run_partition_retention(parent, as_of, max_actions)`; each returned row names
the affected child OID, exact bound and action. The cutoff is the start of the
current grid cell minus `keep_previous` cells. The command stages changes in
the caller's transaction. See [retention details](TODO-partitioning.md#3-bound-based-retention).

`ANALYZE` on a parent gathers inherited statistics; `VACUUM` visits its
leaves. `ONLY` limits leaf maintenance. The [first-release matrix and
maintenance rules](TODO-partitioning.md#6-catalog-inspection-maintenance-and-plan-lifetimes)
cover supported operations and replication limits.

DDL:

```sql
CREATE TABLE t (a int, b varchar(20), PRIMARY KEY (a));
CREATE TABLE t (a int UNIQUE, b varchar(20));
CREATE TABLE t (id bigint DEFAULT nextval('t_id_seq'));
CREATE TABLE t (a int DEFAULT 3, CONSTRAINT positive CHECK (a > 0));
CREATE TABLE events (id bigint PRIMARY KEY, payload text) PARTITION BY RANGE (id);
CREATE TABLE recent PARTITION OF events FOR VALUES FROM (0) TO (1000);
ALTER TABLE events DETACH PARTITION recent;
ALTER TABLE events ATTACH PARTITION recent FOR VALUES FROM (0) TO (1000);
DROP TABLE [IF EXISTS] t;
TRUNCATE TABLE t [, ...];
CREATE UNIQUE INDEX name ON t (cols) [INCLUDE (cols)];
CREATE UNIQUE INDEX name ON t (cols) [INCLUDE (cols)] NULLS NOT DISTINCT;
CREATE INDEX name ON t (cols) [INCLUDE (cols)];
CREATE INDEX name ON t (lower(b)) WHERE a > 0;
DROP INDEX [IF EXISTS] name;
CREATE [UNIQUE] INDEX CONCURRENTLY [IF NOT EXISTS] name ON t (cols) [INCLUDE (cols)];
DROP INDEX CONCURRENTLY [IF EXISTS] name [RESTRICT];
ALTER INDEX name RENAME TO new_name;
CREATE [IF NOT EXISTS] SEQUENCE name [START [WITH] n] [INCREMENT [BY] n]
  [MINVALUE n] [MAXVALUE n];
ALTER SEQUENCE name INCREMENT [BY] n | RESTART [WITH] n;
DROP SEQUENCE [IF EXISTS] name [, ...];
ALTER TABLE t ADD PRIMARY KEY (cols) [INCLUDE (cols)];
ALTER TABLE t ADD PRIMARY KEY USING INDEX name;
ALTER TABLE t ADD UNIQUE [NULLS NOT DISTINCT] (cols) [INCLUDE (cols)];
ALTER TABLE t ADD UNIQUE USING INDEX name;
ALTER TABLE t ALTER COLUMN a SET DEFAULT expression;
ALTER TABLE t ALTER COLUMN a DROP DEFAULT;
ALTER TABLE t ADD CONSTRAINT positive CHECK (a > 0) [NOT VALID];
ALTER TABLE t VALIDATE CONSTRAINT positive;
ALTER TABLE t RENAME CONSTRAINT old_name TO new_name;
ALTER TABLE t DROP CONSTRAINT name;     -- CHECK, UNIQUE, PRIMARY KEY and FOREIGN KEY constraints
ALTER TABLE t DROP CONSTRAINT old_name,
  ADD CONSTRAINT new_name PRIMARY KEY USING INDEX index_name;
```

An ordinary `CREATE INDEX name ON table_name USING gin (column_name jsonb_ops)`
indexes one plain JSONB column. The class defaults to `jsonb_ops`. The
planner can use containment (`@>`) and key existence (`?`, `?|`, `?&`) with
constant probes. Every candidate passes through the visible heap and full
predicate checks. Empty probes and common keys can use a sequential scan.

An ordinary `CREATE INDEX name ON table_name USING brin (column_name)`
stores min/max bounds for a single `int2`, `int4`, `int8`, `date`,
`timestamp` or `timestamptz` column. Append `WITH (pages_per_range = 64)`
to change the default of 128 heap pages. Run `ANALYZE` to collect
correlation for planning. BRIN skips whole ranges and rechecks every
candidate heap tuple. Use `brin_summarize_new_values('name')` to cover
new ranges, including the last partial one. See
[native index methods](TODO-indexes.md) for examples and restrictions.

Ordinary and concurrent B-tree builds accept plain keys, supported immutable
scalar expressions and partial predicates. A partial index contains rows whose
predicate evaluates to TRUE. The planner uses expression equality when the
resolved key matches and the query implies the predicate. The implication
checks cover matching conjuncts, proven non-NULL values and same-type bounds.
Targetless `ON CONFLICT DO NOTHING` honors qualifying unique expression and
partial indexes. Explicit conflict targets can infer those indexes too.
The target must identify the unique key expressions and imply the index
predicate. Explicit collation and operator class restrictions must match.
An inference predicate selects the index. It does not filter incoming rows.

```sql
CREATE TABLE contacts (email text, active boolean, visits int);
CREATE UNIQUE INDEX live_email ON contacts (lower(email)) WHERE active;
INSERT INTO contacts VALUES ('A@example.org', true, 1)
  ON CONFLICT (lower(email)) WHERE active
  DO UPDATE SET visits = contacts.visits + 1;
```

Concurrent index DDL runs as a standalone command. Concurrent drop accepts a
single index with no owning constraint. Readers and writers can use the heap
during build and validation.
If a build fails after its first catalog commit, it can leave an invalid index.
An invalid unique index that has reached `indisready` still enforces uniqueness.
Drop the invalid index before retrying CREATE.

B-tree INCLUDE stores extra columns in leaf tuples. Keys alone control
uniqueness, ordering, scan bounds and replica identity. Included values
must fit the native leaf limit. See
[covering indexes](TODO-indexes.md#p27-index-only-scans) for supported
types, a worked example and runtime counters.

SELECT can use a multicolumn B-tree for a leading equality prefix and a range
on the next key. The executor checks visibility and any remaining filters.
For an ordered LIMIT, the planner can omit sorting if the index
supplies the requested order and NULL placement. Native B-trees store NULLs
first in forward order and last in reverse order. A non-NULL restriction on
the ordered key can make either traversal compatible with SQL's default NULL
placement. EXPLAIN JSON reports the chosen scan direction.
The order must match the unfixed index suffix in forward or reverse direction,
with compatible NULL placement for every ordering key. Mixed directions on
unfixed keys and unsupported order expressions use a sort.

The logical DDL extension orders a replica-identity change after every
transaction that wrote using the previous key. At that boundary, additional
writers on that heap wait for the old writers and the durable catalog update.
Schema publication also waits for existing exported-snapshot and repeatable-read
schema leases. Intermediate index states appear in `pg_index` through
`indisvalid`, `indisready`, and `indislive`.

Use [information_schema](compatibility.html#id=infoschema-schema) to
discover visible tables, columns, defaults and keys. Join
`table_constraints` and `key_column_usage` on both the constraint and
table identifiers. Use `position_in_unique_constraint` to map reordered
foreign keys. `referential_constraints` identifies the foreign key by
catalog, schema and constraint name. If two tables in a schema use the
same name, use `pg_constraint.conrelid` to distinguish them. A bare
unique index has no unique constraint name.

`ALTER TABLE` can drop a foreign key and add its replacement in one
statement. Failed validation leaves the old relationship in force.

[SQLAlchemy and Django](t/interop/CLIENT-CAPABILITIES.md#orm-checks) can
inspect the tested relationships, create tables with explicit integer keys
and upsert rows. Supply the key explicitly. SERIAL and identity columns are
unavailable. The catalog exposes index positions through `indkey`,
`indoption`, `generate_subscripts` and multi-array `unnest` in FROM.

Client [COPY](compatibility.html#id=sql-copy) handles text, CSV and binary
on STDIN and STDOUT. COPY TO can also write JSON, with optional FORCE_ARRAY.
For CSV, use HEADER MATCH to check the selected column names in order.
Text and CSV support NULL, input DEFAULT and one-byte delimiters.
Only UTF8 and ON_ERROR STOP are supported. Server files, PROGRAM, WHERE
and FREEZE are unavailable.

DML:

```sql
SELECT expr [AS alias], ... | * FROM t [AS alias]
  [{[INNER] | LEFT [OUTER] | RIGHT [OUTER] | FULL [OUTER]} JOIN t [AS alias]
    {ON e | USING (cols)} | CROSS JOIN t [AS alias]] ...
  [WHERE e] [ORDER BY col [ASC|DESC] [, ...]] [LIMIT n];
EXPLAIN SELECT ...;                     -- reports scans or a Nested Loop join
INSERT INTO t [AS alias] [(cols)] {VALUES (...)[, (...)] | SELECT ... | DEFAULT VALUES}
  [ON CONFLICT [(keys) [WHERE predicate] | ON CONSTRAINT name] DO NOTHING
   | ON CONFLICT {(keys) [WHERE predicate] | ON CONSTRAINT name} DO UPDATE SET col = expr [, ...] [WHERE e]]
  [RETURNING expr, ... | *];
UPDATE t [AS alias] SET col = expr [, ...] [FROM source [, ...]]
  [WHERE e] [RETURNING expr, ... | *];
DELETE FROM t [AS alias] [USING source [, ...]] [WHERE e] [RETURNING expr, ... | *];
```

Queries accept [row limits](compatibility.html#id=queries-limit) including
`LIMIT ALL`, `LIMIT NULL`, expression counts, `OFFSET` and `FETCH FIRST` or
`FETCH NEXT`. Use `ORDER BY` with `WITH TIES` to include peers of the last row.
Negative limits are rejected.

Expression subqueries support correlated and uncorrelated `EXISTS`, scalar
subqueries, `IN`/`NOT IN`, and comparisons with `ANY`/`SOME`/`ALL`.
`ARRAY(SELECT ...)` supports text elements. These forms use the existing
supported clauses and types, including their metadata and type checks. See
[the subquery design and tests](t/SUBQUERIES.md) for concurrency semantics and
known parity limits.

SELECT CTEs can prefix INSERT, UPDATE, DELETE and MERGE. RETURNING supports scalar
expressions, subqueries, qualified stars, OLD/NEW fields and aliases declared
with `RETURNING WITH (OLD AS o, NEW AS n)`. Results are buffered in a spillable
store until the statement succeeds. See [DML scope and tests](t/DML.md) for
conflict arbitration, visibility and remaining limitations.

UPDATE FROM and DELETE USING accept the supported SELECT source forms,
including joins, derived queries, CTE references and LATERAL between sources.
WHERE, SET and RETURNING can reference source columns; bare RETURNING * includes
the target and visible source columns. See [joined DML](t/JOINED-DML.md) for
duplicate matches, concurrent rechecks and the target-reference boundary.

Nonrecursive `WITH` supports SELECT CTEs, sequential lexical bindings, nested
shadowing, column aliases, and default, `MATERIALIZED` and `NOT MATERIALIZED`
policies. Scalar SELECT subqueries with `WITH` also work in DML expressions.
Recursive SELECT CTEs support `UNION` and `UNION ALL`, including forward
dependencies and a single legal self-reference. Ordinary `UNION DISTINCT` is
also supported. See [nonrecursive CTEs](t/CTES.md) and [recursive CTEs](t/RECURSIVE-CTES.md)
for behavior and limits.

[Window expressions](compatibility.html#id=queries-window) support ranking,
`ntile`, `lead`, `lag`, value functions and selected aggregates. Inline and
named windows are available. The default frame runs from the partition start
through the current peer group. See the [frame checks](compatibility.html#id=window-offsets)
and [window tests](t/WINDOWS.md) for boundaries.

Function calls accept `ALL` before their arguments; it has the same effect as
omitting it, including for scalar functions. `DISTINCT` and an `ORDER BY`
inside the argument list are parsed as aggregate decorations. Function lookup
uses the ordinary arguments first, so an unknown signature fails lookup; after
a scalar function is selected, these decorations are rejected before argument
coercion. [Aggregate examples](compatibility.html#id=syntax-aggregates) include
`count(DISTINCT label)`, `sum(DISTINCT n)` and `array_agg(i ORDER BY tag DESC)`.

Sequence expressions support `nextval('sequence')`, `currval('sequence')`, and
`setval('sequence', value [, is_called])`. Supported scalar expressions can be
stored as column defaults and CHECK constraints. An unknown name literal is
resolved to an existing relation during analysis; numeric OID literals and `'-'`
do not require a catalog lookup then. The relation's sequence kind is checked
when the function runs. An explicit `::text` argument is resolved when the
function runs. Views bind bare sequence-function literals to the resolved
sequence, table or index OID at definition time. Digit-only string arguments
in views are emitted as OID literals. Column default and CHECK expressions retain
sequence names. Sequence names in those expressions must be
literal strings or NULL. Sequence values use the signed `int8`
range and are persisted separately from transaction rollback, as in PostgreSQL.
See [defaults, checks and aggregates](t/DEFAULTS-CHECKS-AGGREGATES.md) for scope,
validation and replication limits.

Joins use nested loops, including parameterized index probes. A two-table
INNER, LEFT, RIGHT or FULL join over sequential scans can use a hash join
for bare equality keys in the same resolved domain. Supported domains include
`int2`, `int4`, `int8`, `date`, `time`, `timestamp`, `timestamptz`,
`text`, `varchar`, and `numeric`. Hash joins use the session's `work_mem`,
repartition oversized batches with varying hashes, and use bounded block
replay for unsplittable skew. An oversized tuple can occupy its own block.
The workspace charge reserves the live spill buffers and match map.
EXPLAIN ANALYZE JSON reports candidate pairs, spill batches, build blocks and
peak charged build bytes.
For an ungrouped `count(*)` over a spilling inner equality join of two
single-column `int4` heaps, the executor can count matches directly from
batched keys and build-side frequencies. This path reports key probes in
EXPLAIN ANALYZE JSON.

`ON` predicates can reference both join operands. `USING` merges columns
with a common type (equal
types and `int4`/`int8` pairs), with FULL JOIN coalescing the merged key.
Comma-separated FROM items act as cross joins. NATURAL JOIN is unsupported.

Transaction commands:

```sql
BEGIN | START TRANSACTION;
COMMIT | END;
ROLLBACK | ABORT;
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
CHECKPOINT;
```

Expressions: column references, integer, decimal and string literals, `+ - * / % ^`,
comparisons, `AND` / `OR` / `NOT`, `IS [NOT] NULL`, `IS [NOT] TRUE/FALSE`, and
parentheses. Scalar functions: `version()`, `pg_lisp_runtime()`,
`current_database()`, `current_schema()`, `current_catalog()`, `current_user`,
`session_user`, `user`, `length()`, `pg_backend_pid()`,
`pg_cancel_backend(pid)`,
`pg_terminate_backend(pid [, timeout])`, `pg_reload_conf()`,
`pg_reload_code()`.

`PG_LISP_TZDIR` selects the server's TZif directory. With the variable unset,
the server uses `share/timezone/` beside the installed `pg.asd` when present
and otherwise uses `/usr/share/zoneinfo/`. Zone lookup stays within the
selected database.

`SET TIME ZONE` accepts installed named TZif zones, stores the value per backend,
and returns it from `SHOW timezone`; numeric offsets and `INTERVAL` forms are
unsupported. `RESET TIME ZONE` and `RESET ALL` restore the startup baseline, UTC
when unspecified. `DateStyle` supports ISO, SQL, Postgres and German output and
MDY, DMY and YMD input order; `IntervalStyle` supports only `postgres`.
`extra_float_digits` controls floating-point output. `bytea_output` selects
hexadecimal (the default) or traditional escape output. Supported isolation levels
are `READ COMMITTED` and `REPEATABLE READ`; client encoding is UTF8 and
`standard_conforming_strings = on`.
The extended query protocol supports Parse, Bind, Execute, Sync, Describe,
Close and Flush for supported SELECT statements and single INSERT, UPDATE or
DELETE statements, including RETURNING.
Parse requires explicit supported built-in expression type OIDs for parameters;
string literals in these statements are rejected in favor of parameters.
Parameters use text format; text, varchar, bytea, json, jsonb, and numeric also
support binary Bind and result formats. Positive Execute row limits suspend
row-producing portals after the requested number of rows; a later Execute
continues them. An exact-sized fetch can suspend at the end, with completion
reported on the next Execute. SELECT retains its Bind-time snapshot and produces
rows as they are pulled; sorting and aggregation may first consume their inputs.
Bind retains the target and source relations for INSERT, UPDATE, and DELETE.
The first Execute starts the statement snapshot and runs the mutation. With
RETURNING, subsequent fetches read the buffered results. Sync ends an implicit
transaction; in an explicit transaction, portals remain available until closed
or the transaction ends. Temporary spill space is shared across a backend's
queries and portals. Live reload waits for retained portals to close or their
transactions to end, while allowing clients to resume or close them. During
reload drain, a Simple Query sent while an
extended implicit transaction is open is rejected if it has statements after a
transaction-ending statement. An old protocol handler also fails closed for
extended message suffixes during a mixed live reload.
Connections entering the new backend loop spool Bind messages whose length word
exceeds 1 MiB to an anonymous per-frame file using 64 KiB receive buffers. The
complete spool's CRC is checked before parsing and it is closed after dispatch,
including on error. Individual typed parameters and portal and statement names
still materialize. During reload drain, extended messages other than Sync are
rejected; an open implicit extended transaction is rolled back on error.
Client startup and SQL `application_name` support SET, SHOW, RESET and
`current_setting`/`set_config`, including transaction-local values. Other LOCAL
settings remain unsupported. Parameter reports are coalesced before ReadyForQuery.
Unsupported setting names and values return errors.

`pg_export_snapshot()` exports the snapshot of an explicit read-only REPEATABLE
READ transaction. Another unused explicit read-only REPEATABLE READ transaction
in the same database can import its token with `SET TRANSACTION SNAPSHOT` before
its first snapshot. The token expires when the exporter ends, while an existing
importer retains its own snapshot and schema lease until its transaction ends;
the lease can delay incompatible schema changes. Explicit REPEATABLE READ
transactions acquire the schema lease with their first snapshot so they can
export that same snapshot after switching to READ ONLY. Transactional TRUNCATE
releases the lease and makes the retained snapshot ineligible for export.

SELECT text DataRows preflight every field's encoded length and checksum before
writing the frame. Text, JSON, JSONB and bytea output use bounded UTF-8 blocks;
bytea honors `bytea_output`, and other types retain their session-dependent
formatting and are formatted once. Emission checks the lengths and checksums
again, withholds the last frame byte until validation succeeds, and closes the
connection if emission fails. Source SQL values, including detoasted values,
still occupy memory, as can values and frames at the receiving client.

Ordinary CREATE and DROP TABLE or INDEX can share an explicit transaction
with row changes. Other sessions see the committed catalog until publication.
Rollback releases provisional storage. Future plans use the published catalog
generation, while an admitted scan can finish under its retained relation lease.
Idle simple-query messages containing only supported settings, MVCC statements
and stageable DDL commit or roll back together. Other DDL, maintenance and
transaction-control messages follow the command-specific boundary in
[the HA ledger](PHYSICAL-HA.md#application-name-and-supported-implicit-query-messages).
The read-only virtual catalogs expose a subset of `pg_type`, `pg_class`,
`pg_attribute`, and `pg_index`. TOAST ownership and its heap and index appear in
those rows, but the internal TOAST relations are not directly queryable as SQL
tables. `pg_type` describes the built-in expression types supported here; it is
not a complete PostgreSQL type catalog.
Meta-commands that need `pg_catalog` and regular-expression operators (`\d`,
`\dt`, `\l`) return an error from the server; `psql` prints it and continues.

### Automatic ANALYZE

The primary's maintenance worker runs automatic VACUUM and ANALYZE. It
prioritizes mandatory freeze work. With `autovacuum` enabled, a table
qualifies for ANALYZE when its committed inserts, updates and deletes
since the last analysis exceed `autovacuum_analyze_threshold` plus
`autovacuum_analyze_scale_factor` times the last `pg_class.reltuples`
estimate. The defaults are 50 and 0.1. An unknown estimate counts as
zero, so a new table qualifies on its 51st change. Both settings support
configuration reload and per-table overrides. When a table qualifies for
both operations, the worker decides both using the same estimate, runs
VACUUM first and then takes a fresh snapshot for ANALYZE.

```sql
ALTER TABLE events SET (autovacuum_analyze_threshold = 20,
                        autovacuum_analyze_scale_factor = 0.05);
SELECT n_mod_since_analyze, last_autoanalyze, autoanalyze_count
FROM pg_stat_user_tables WHERE relname = 'events';
ANALYZE events;
ALTER TABLE events RESET (autovacuum_analyze_threshold,
                          autovacuum_analyze_scale_factor);
```

The supported columns of `pg_stat_user_tables` and `pg_stat_all_tables`
are `relid`, `schemaname`, `relname`, `n_mod_since_analyze`, `last_analyze`,
`last_autoanalyze`, `analyze_count`, `autoanalyze_count`, `total_analyze_time`
and `total_autoanalyze_time`. The two totals are cumulative milliseconds.
The all-tables view also includes TOAST heaps. The worker samples the
owning user heap only.

A successful ANALYZE clears changes reported through completion, including
commits made during the sample. Plain VACUUM updates the row estimate
without clearing this counter. The primary restores activity on a clean
restart and starts fresh after a crash. Published planner statistics
survive recovery. See [automatic ANALYZE](TODO-analyze.md) for the worker
and test coverage.

### RANGE partition maintenance

This branch changes the native catalog format for all tables. Start with
a fresh cluster and take a new base backup before initializing standbys.

A single bigint, timestamp or timestamptz key can drive a one-level RANGE
hierarchy. Preview a monthly grid anchored at the end of January, then create
the current interval and its next two intervals in one transaction.

```sql
CREATE TABLE readings (observed_at timestamptz, value integer)
  PARTITION BY RANGE (observed_at);
SELECT lower_bound, upper_bound, action
FROM plan_partition_maintenance(
  'readings'::regclass, timestamptz '2024-01-31 00:00:00+00',
  interval '1 month', 2, timestamptz '2024-02-29 00:00:00+00');

BEGIN;
SELECT configure_partition_maintenance(
  'readings'::regclass, timestamptz '2024-01-31 00:00:00+00', interval '1 month', 2);
SELECT run_partition_maintenance(
  'readings'::regclass, timestamptz '2024-02-29 00:00:00+00', 3);
COMMIT;
```

The first interval is `[February 29, March 31)` in UTC. Each boundary derives
from the original anchor. Preview is read-only. The runner checks actual
bounds under the parent lock, so repeating this call returns zero. Each
manual batch stages up to 129 actions and follows the caller's transaction.
A rollback also undoes the batch.

Retention and automatic execution are separately opt-in. The following
policy keeps six previous grid intervals plus the active and future ranges.
Older leaves become independent tables when their upper bound reaches or
precedes the cutoff. Use `drop` only to delete those tables and their data.
Use `none` to clear retention.

```sql
SELECT configure_partition_retention('readings'::regclass, 6, 'detach');
SELECT configure_partition_automation('readings'::regclass, true);
SELECT queue_status, next_action, next_lower, next_upper, work_performed,
       pending_analyze, last_completed_phase, failed_action, failed_lower,
       failed_upper, last_error, next_retry_at
FROM partition_maintenance_status('readings'::regclass);
```

The scheduler uses the current UTC clock. For automatic bigint policies
both the key and origin count **whole Unix seconds** and the stride is in
seconds. Automatic fixed strides must span at least one minute. A manual
bigint policy can use any positive integer step with a caller-supplied clock.

Each writable-server turn commits at most one create, detach or drop. New automatic
leaves carry an ANALYZE request through restart. Conflicts pause that parent,
and timeouts retry after a delay. The failed action can differ from the
next action when both creation and retention are due. Disable automatic
work with `configure_partition_automation('readings'::regclass, false)`.
For manual retention, `run_partition_retention(parent, as_of, max_actions)`
returns the affected child OIDs, bounds and actions. See the
[partitioning guide](TODO-partitioning.md#p18-partition-maintenance) for
limits, locking, recovery and verification.

## Logical replication

`./pg-lisp-subscribe` defaults to extension mode between two `pg-lisp` servers. It creates a
logical slot with an exported snapshot, initializes supported table/index/sequence
definitions on the target, copies rows from an explicit `--table` allowlist, then
applies committed row transactions and supported DDL/sequence events. Each target
stores a durable source-LSN marker in the same catalog commit as an applied event;
the worker sends replication feedback only after that commit. For a new copy,
the worker checks that the target can apply transactional DDL and requests
the `pg_lisp_transactional` plugin. It stops if either peer lacks support.
When no live logical slot or slot creation is active, newly assigned transactions
can skip logical row and transactional-event capture. Capture mode remains fixed
for a transaction that has already written. Slot creation first enables capture
for new transactions and waits for older uncaptured writers to finish before
establishing its boundary. It rejects creation by a transaction already admitted
as a writer or changed by row, TRUNCATE or sequence work, and rejects a wait
that would deadlock on its retained schema lease. Dropping or losing the last
slot permits new transactions to skip capture; already captured transactions
remain captured. Unknown capture state is handled conservatively.
In extension mode, combining `--binary-bytea` and `--binary-copy` creates a
durable binary-bytea-only slot profile and records the subscription configuration
for restart; reconnecting that slot requires binary bytea streaming. When a row
fits binary transport but not text transport, admission requires that profile.
Before publishing the transaction's WAL, a commit fence rejects it if an
incompatible live slot exists or slot creation is armed, conservatively avoiding
an incompatible concurrent subscriber. A later text-profile initial copy can
still fail on a large bytea already stored before that slot was created. The
128 MiB captured row event and 132 MiB frame limits remain in force.
Initial copy batches rows to an 8 MiB target; a larger row uses a separate
transaction and must still fit the source/target protocol and logical WAL limits.
RANGE partition hierarchies are outside the logical schema and event contract.
Publication of a hierarchy, snapshot export and subscriber startup reject them.
A native
subscriber checks its publisher before creating target progress state. Its
configured slot name may replace an inactive, unconfirmed native copy slot from
the same database after a failed startup. Do not share that name with another
native copy. Active, confirmed, physical and different-plugin slots are
preserved. A source schema change during startup can still fail at slot
activation or copy, before applying hierarchy events.
For extension-mode initial copy, each target INSERT uses typed Bind parameters
emitted in bounded blocks. The source
DataRow is read through a bounded cursor without a complete frame copy. Text-format
fields above 1 MiB, or fields that would exceed the shared 4 MiB conservative
resident-field budget, use row-owned temporary slices, retained through their
target chunk commit and released on completion or error. This includes integer
fields. A chunk flushes after 32 rows with spilled owners; the 8 MiB batching
target counts the original UTF-8 field bytes. Row metadata and other allocations
remain in memory, and the target still materializes parameter values.
Frontend query message lengths are limited to 132 MiB, including the four-byte
length word. The lexer counts quoted string and identifier contents before
allocating their exact-sized decoded strings, avoiding a growable literal buffer;
the incoming frame and complete query string still materialize. When capture is enabled, each encoded row change is limited to
128 MiB, including encoding overhead; transactional utility events retain a
64 MiB limit. Row changes made by the `pg-lisp-subscribe-apply` application have an extra 1 MiB of headroom; WAL
recovery and slot readers accept individual events up to 129 MiB. Captured row
events above 64 MiB require a supported replica identity and schema and must
pass preflight checks for pgoutput, subscriber apply Bind, and full-new-row
initial-copy DataRow and Bind frames. This permits a 65 MiB quote-heavy text
value when the other limits and checks are met. Values written before a slot existed may
still be too large for a later initial copy. Individual decoded values and JSONB
trees can still require substantial memory. The aggregate
transaction size is controlled by the capture spool's temporary-file quota,
which is unlimited by default. Unscoped logical readers that materialize changes
retain a 65 MiB encoded-byte limit, checked after decoding the event or legacy
chunk that crosses it; peak memory can therefore include that additional decoded
data. Scoped slot readers use temporary spools instead. Large transaction
publication can hold the WAL lock for the full batch.
These event limits do not guarantee that a value of that size will fit.

Logical capture keeps encoded events in memory until their cumulative size
exceeds 4 MiB, then spills all events to a transaction-owned temporary file.
Capture measures and checksums each change. For an event up to 1 KiB it
keeps the bytes from that pass. For larger events it encodes again into an
exact-size buffer or directly into the spill file, checking the byte count
and checksum against the first pass. String encoding uses bounded UTF-8
blocks. JSONB capture counts
and emits its canonical text in bounded UTF-8 blocks without constructing a
complete output string; the normalized JSONB value itself remains in memory.
The spool has its own quota using the `--temp-file-limit-bytes` setting,
separate from query spill quotas; its length and checksum framing also counts
against that quota. It is cleaned up when the transaction ends. At commit the
spool is validated in bounded blocks and its WAL records planned before
publication. A second blockwise pass writes fragments or bounded chunks without
materializing a whole oversized event. For fragmented events, recovery and
logical slot decoding keep encoded events of at most 4 MiB in memory; larger
events use a temporary file and are read from its stream. These files do not
use the SQL temporary-file quota. Recovery validation avoids retaining decoded
text, varchar, JSON text, or bytea values, but still constructs JSONB and
numeric values. The scoped slot sender stages committed changes in a
transaction spool, spilling above 4 MiB without the SQL temporary-file quota.
For WAL chunks containing complete events, the scoped reader validates each
event and stages its original encoded bytes without re-encoding or retaining
decoded text or bytea values. For fragmented events, the scoped reader validates
the complete event and copies its original bytes into the transaction spool in
bounded blocks. Validation avoids materializing text and bytea, but may still
construct JSONB and numeric values; later output decoding can materialize
individual values. The unscoped reader retains its materialization behavior.
Commit and terminal validation still precede output. A slot scan captures a fixed durable horizon and
pins its retained start under the WAL lock. It copies one WAL record at a time
under that lock, then validates and stages it outside the lock. The pin prevents
recycling during the scan, but does not prevent slot invalidation; slot identity,
ownership and retention are rechecked before returning progress. The pin is
released when the scan ends or unwinds.
It validates the staged changes before sending and iterates them again for
output; the spool is cleaned up when the reader scope ends. For spilled events,
each iteration checks the event CRC in bounded blocks before decoding through a
bounded stream cursor, without allocating the complete encoded event. Scoped
standard and private senders use event-lifetime slices for text, varchar, JSON
and bytea, checking slice CRCs and emitting bytes or bytea hex in bounded blocks.
Slices expire when the event callback returns. Recovery validation and scoped
senders also scan canonical JSONB values of at least 64 KiB without constructing
the value, including nested arrays and objects, strings, literals and decimal
numbers. Object keys must be in canonical order; their comparisons use bounded
buffers even for long keys. Nesting and decimal digit bounds apply to this fast path. Smaller
values, noncanonical forms and values outside those bounds fall back to the
materializing parser for validation and normalization; malformed values are
rejected. SQL numeric values and ordinary list-based reader values still
materialize; complete transaction validation precedes
output. The sender measures each INSERT, UPDATE, or DELETE row before writing one pgoutput
CopyData frame through a bounded buffer. The subscriber reads replication frames
directly through a length-bounded stream cursor and completes decoding before
applying an operation. Pgoutput row text-format fields above 1 MiB or beyond
the frame's conservative 4 MiB resident-field budget, including integer fields,
are validated as UTF-8 and stored in an unlinked, process-owned temporary file
for synchronous apply; their CRC is checked during SQL preflight and emission.
Extension Message contents and other allocations still materialize. INSERT, UPDATE and DELETE apply
uses typed Bind parameters, counted and emitted in bounded blocks; the target
still materializes parameter values. For bytea fields, canonical hex text over
262144 characters is decoded in bounded blocks to a binary Bind parameter;
other spellings and smaller fields use text Bind. Initial-copy source fields
default to text, and this conversion does not raise the source bytea,
event or frame limits. A malformed or incomplete
incoming frame closes the source connection; a partial row-frame or query write
closes its connection. Other message types use their existing encoders. The 4 MiB
threshold is not a bound on the size of an individual event. The 128 MiB capture
and 129 MiB WAL event limits and protocol frame length limit still apply. The
legacy unscoped reader that materializes a transaction remains limited to 65 MiB;
both replication senders use the scoped spool reader. The internal legacy
list-based WAL adapter also retains its aggregate limit; normal capture uses
the transaction spool.

When an encoded row event exceeds one WAL record, the transaction's events
are written as ordered fragments and reassembled by recovery and logical slot
reads. Smaller events retain the existing chunk format. Fragmentation does not
remove the per-event limit; the commit path checks the complete batch before
writing its logical records.
`t/logical-replication.sh`
exercises initial copy, DDL and sequence changes, two independent replicas, and
restart after a lost feedback message.

For a keyed UPDATE, logical capture marks a reused external non-key value as
unchanged instead of encoding it again. Key values remain in the identity
image; apply omits marked columns so the target retains their existing values.
Without a usable key, capture retains full row images and does not use this
marker. New private logical WAL row events use format version 5, and the current
reader rejects pre-version-5 row events; compatibility is not limited to rows
containing the new marker. This optimization applies to proven pointer reuse,
not every equal value.

Extension table definitions and supported DDL cover the SQL subset listed
above. Initial bootstrap mirrors supported schema objects in `public`; `--table`
selects which tables have rows copied and whose row changes are applied. DDL and
sequence events are database-wide and are applied independently of that table
allowlist. Extension mode ignores publication row filters. Cascading replication
origins, loop prevention, arbitrary DDL and unsupported types or storage features
remain outside its scope. The wire stream uses pgoutput row messages plus
the v2 `Message` form for the worker's DDL and sequence events; those custom
events require the bundled subscriber. A single catalog event must fit within
one WAL segment.

Standard mode interoperates with the unmodified C `20devel` reference in both
directions: pg-lisp publishes through `pgoutput` to native `CREATE SUBSCRIPTION`,
and the bundled worker subscribes to a C publication:

```sh
./pg-lisp-subscribe --mode standard --publication interop_pub --slot receiver_key \
  --source-port 5432 --target-port 5433 --table interop_rows --table interop_other
```

Precreate matching ordinary `public` tables with non-null primary keys. The
supported types are `int2`, `int4`, `int8`, `numeric`, `float4`, `float8`,
bounded `varchar`, `bytea`, `date`, `time`, `timetz`, `timestamp`, `timestamptz` and
`interval`. Supported operations are INSERT, UPDATE including key changes,
DELETE, and plain transactional
TRUNCATE. Initial copy and concurrent writes use a consistent snapshot/WAL
handoff. Target effects and source progress commit together before feedback.
`--slot` identifies the target subscription; standard mode records a random
owned source slot and durable creating/copying/ready state for crash recovery.
Ready subscriptions resume without resetting target data.

[Publication row filters](REPLICATION-COMPATIBILITY.md#publication-row-filters)
apply during standard initial copy and streaming. For example, with
`WHERE (id > 0)`, a key change from -1 to 3 sends an INSERT. Changing it
back sends a DELETE. The bundled standard worker accepts a restricted set of
primary-key predicates. It stops on detected changes to publication membership
or filters. Keep the publication fixed for the life of the subscription.

Standard mode uses explicit publication table lists and the bundled subscriber
requests text tuples, with streaming, binary, two-phase, and failover options
disabled. A pg-lisp publisher also accepts standard `binary 'true'` and emits
binary tuple fields for bytea only, retaining text for other types. Extension
mode defaults to text; `--binary-bytea` opts the bundled subscriber into binary
bytea streaming from a supporting pg-lisp source. Older sources that do not
recognize the option fail rather than silently switching formats. Separately,
`--binary-copy` requests binary bytea and text for other columns through an
extended SELECT during initial copy. It works with the native private snapshot
and with C or native standard sources using an exported snapshot bridge on a
normal connection. Standard discovery uses catalog projections. Standard mode
requires source `pg_export_snapshot()`.
This is not binary COPY and does not request
arbitrary C global binary output or change admission and copy limits. DDL/sequence
automation remains in extension mode. UPDATE messages may omit unchanged
out-of-line values; the subscriber preserves those values on the target. Row
filters, column lists, partitions, generated columns, and replica identity FULL
remain outside the subset.
See [C-peer acceptance and limits](REPLICATION-COMPATIBILITY.md) for the pinned
reference, test matrix, recovery evidence, and exact options.

For a coordinator-free planned writer handoff experiment, see the
[manual logical switchover rehearsal](MANUAL-SWITCHOVER.md). Its script exercises
Lisp→Lisp, Lisp→C and C→Lisp with an owned writer, source shutdown as the fence,
durable target validation, sequence alignment and post-cutover writes.

## Testing

For repeated server tests, run the following in a fresh test workspace
with `PG_LISP_TEST_RUN_DIR` set to its absolute path.
The first process force-compiles `pg` with the same warning checks as
`t/compile.sh`. A second process
loads those files and Swank to save the image. Both use the selected
SBCL without init files. Check `build.log` for the strict compiler's
timing and completion marker.

```sh
(
  set -eu
  image="$PG_LISP_TEST_RUN_DIR/checked-server"
  python3 t/build-performance-core.py --server-image --strict "$image"
  export PG_LISP_CORE="$image/pg.core"
  export ASDF_OUTPUT_TRANSLATIONS="(:output-translations (t \"$image/fasl/\") :ignore-inherited-configuration)"
  python3 -u t/index_only_recovery.py
)
```

The subscriber starts in a plain image. The output translation lets it
load the same compiled files without rebuilding during the initial copy.
Use the same immutable source path, executable and contrib tree, and
keep the directory private. Leave these settings local to the server
tests. Quicklisp and system-test campaigns manage their own caches and
qualification records.

For an opt-in fast-compilation physical campaign, set the same policy when
creating and running it. From `src/lisp` run:

```sh
PG_LISP_TEST_COMPILE_POLICY=fast ./t/test-campaign.sh create
# Use the path printed after TEST-CAMPAIGN.
PG_LISP_TEST_COMPILE_POLICY=fast ./t/test-campaign.sh run /path/to/campaign physical
```

The fast policy is for physical campaigns; unit campaigns reject it. It keeps
test FASLs in a policy-specific cache and leaves production and default
compilation unchanged. On one 12-head comparison, cold elapsed time fell from
69.29 to 60.61 seconds (test load 49.73 to 39.25); serial warm runs were 19.06
and 19.29 seconds, respectively. These measurements do not cover the full suite.

From `src/lisp`, run `python3 t/interop/hba-policy.py` and
`python3 t/interop/hba-backup.py` with psycopg2 installed to exercise policy
admission, reload, backup and promotion using owned server processes.

From `src/lisp`, `PG_C_BINDIR=/path/to/installed/postgres/bin ./t/random-sql.sh`
compares seeded sequences and mixed overloads with the repository's C PostgreSQL,
including session isolation, rollback, void wire output, NULLs and errors. It
starts both servers and honors `SBCL`, `PYTHON`, `PORT`, and `REFERENCE_PORT`.

From `src/lisp`, `PG_C_BINDIR=/path/to/installed/postgres/bin ./t/array-types.sh`
compares scalar-array and `width_bucket` cases, result metadata and errors with
an isolated C peer. It honors `PYTHON`, `PORT`, `REFERENCE_PORT`, `PG_C_LIBDIR`
and `PSQL`; its `timetz` comparisons cover the local C build's layout.

From `src/lisp`, `./t/toast-dml.sh` exercises TOAST storage policies, DML,
partial reads and `VACUUM` with variable-width values.

`PG_C_BINDIR=/path/to/installed/postgres/bin ./t/dml.sh` compares DML and
extended-protocol RETURNING against a C server, including suspended portals and
large TOAST values. `./t/portal-lifecycle.sh` checks reload, snapshot, spill,
quota, rollback and disconnect cleanup for retained portals. Set
`PROMOTION_SUSPENDED_PORTAL=1` when running `./t/promotion-readers.sh` to check
a suspended standby portal across promotion and restart.

From `src/lisp`, `PG_C_BINDIR=/path/to/installed/postgres/bin ./t/subqueries.sh`
compares the native server with the repository's installed C PostgreSQL and owns
its peers and ports. It honors `SBCL` and `PYTHON` (default `python3`, standard
library only). See [subquery tests](t/SUBQUERIES.md) for scope and the known
concurrent semijoin boundary.

From `src/lisp`, `PG_C_BINDIR=/path/to/installed/postgres/bin ./t/ctes.sh`
compares CTE behavior with the repository's installed C PostgreSQL. See
[CTE tests](t/CTES.md) for scope and resource checks. Run
`PG_C_BINDIR=/path/to/installed/postgres/bin ./t/recursive-ctes.sh` for the
[recursive CTE differential and resource tests](t/RECURSIVE-CTES.md).

From `src/lisp`, `PG_C_BINDIR=/path/to/installed/postgres/bin ./t/windows.sh`
compares window cases with the repository's installed C PostgreSQL. The harness
honors `SBCL` and `PYTHON` (default `python3`, standard library only); see
[window tests](t/WINDOWS.md).

From `src/lisp`, `./t/child-bootstrap.sh` exercises a fresh child backup through
grandchild promotion. Set `CHILD_BOOTSTRAP_BACKUP_FAULTS=1`,
`CHILD_BOOTSTRAP_SOURCE_RESTART=1` and `CHILD_BOOTSTRAP_WRONG_MANIFEST=1` for
the combined acceptance cases. `CHILD_BOOTSTRAP_CRASH=1` exercises crash cases;
`CHILD_BOOTSTRAP_PROMOTION_CRASH=after-online-intent` or `after-child-control`
selects a promotion boundary. `CHILD_BOOTSTRAP_REMOVE_RETIRED=1` applies only
after child control. `CHILD_BOOTSTRAP_FORCE_TIMEOUT=1` is a private harness
regression that intentionally exits 137, not a normal feature test.

SQL promotion checks can be run from `src/lisp`:

```sh
./t/promotion-sql.sh
C_PG_BINDIR=... C_PG_REVISION=... LD_LIBRARY_PATH=... ./t/promotion-sql-c.sh
./t/promotion-sql-faults.sh
PROMOTION_SQL_CASE=timeout C_PG_BINDIR=... C_PG_REVISION=... ./t/promotion-sql-faults-c.sh
RESOURCE_SQL_PROMOTION=1 PG_C_BINDIR=... ./t/executor-parking.sh sort_output nested_indexes
```

The native fault script defaults to all nine cases. The C fault script accepts a
single case and uses a `recovery_end_command` barrier with matching C libraries;
it does not use SIGSTOP. The executor SQL mode adds test-only barriers around
promotion and callback resumption; the common SQL contract runs without them.
See [parallel executor parking checks](TODO-concurrency.md#parallel-executor-parking-checks)
for a four-group run with private caches and an eight-image limit.
See [physical HA implementation and limits](PHYSICAL-HA.md) for validation scope.
The [supported native formats](PHYSICAL-HA.md#supported-native-formats) table
lists current startup, backup, and follow requirements.

The `pg-unit-tests`, `pg-interop-tests` and `pg-physical-tests` ASDF systems depend
on Rove and `cl-spec/check-it` for executable regressions and property checks.
These are test dependencies; the `pg` server system does not load them. Install
[cl-spec](https://github.com/masatoi/cl-spec) in your Quicklisp `local-projects/`
directory of the Quicklisp installation used by the test SBCL (for Roswell,
under `~/.roswell/lisp/quicklisp/`). The verified revision
is `147e3de5d0ab636cf8cc4c83253e03e5a7d7e639`. Quicklisp supplies Rove, check-it,
and their dependencies. From `src/lisp/` in a Quicklisp-enabled REPL:

```lisp
(ql:register-local-projects)
(asdf:load-asd (truename "pg.asd"))
(asdf:load-asd (truename "pg-unit-tests.asd"))
(ql:quickload "pg-unit-tests")
(asdf:test-system "pg-unit-tests")
(asdf:load-asd (truename "pg-interop-tests.asd"))
(ql:quickload "pg-interop-tests")
(asdf:test-system "pg-interop-tests")
(asdf:load-asd (truename "pg-physical-tests.asd"))
(ql:quickload "pg-physical-tests")
(asdf:test-system "pg-physical-tests")
```

The shell runner preserves SBCL's normal init configuration. Its
`t/test-dependencies.lisp` bootstrap first tries configured ASDF systems, then
uses the active Quicklisp installation. If Quicklisp is not loaded, it tries
`QUICKLISP_HOME/setup.lisp` or `~/quicklisp/setup.lisp`. It does not switch an
already loaded Quicklisp installation. A cl-spec checkout elsewhere can be
registered through standard ASDF configuration, for example:

```sh
CL_SOURCE_REGISTRY='(:source-registry (:directory "/path/to/cl-spec/") :inherit-configuration)' \
  ./t/run-unit-tests.sh
```

For direct Rove suite runs, use `./t/run-system-tests.sh unit` or
`./t/run-system-tests.sh physical`. Add `--strict` to compile `pg` in a fresh
no-init child while the suite loads, treating warnings as errors. Tests wait
for successful compilation. Optional unqualified head names select individual
tests, for example
`./t/run-system-tests.sh physical --strict promotion-cold-resume-closes-interrupted-store-handoffs`.
When Rove catches a condition, the direct runner prints its type and message
with the failing test and continues to the next selected test.
The full physical suite includes native libpq clients. Without an installed
helper, point `PG_CONFIG` to a C installation with libpq development files
from PostgreSQL 17 or later, or set `PG_LIBPQ_HELPER` to a prebuilt executable
from this repository. For example

```sh
PG_CONFIG=/path/to/c-postgres/bin/pg_config ./t/run-system-tests.sh physical --strict
```

For crash and restart tests that launch many children, add
`--preload-children` to a strict physical run. For example, run

```sh
./t/run-system-tests.sh physical --strict --preload-children \
  promotion-cold-resume-closes-interrupted-store-handoffs
```

Each child still starts a fresh process. By default an ordinary PG child
loads the strict compiler's production FASLs. With preloading, one extra
process loads those FASLs without init files, verifies that no backend or
test system is active, then saves a private SBCL core. The runner reports
this setup under `TEST-PHASE CHILD-IMAGE` and deletes the core on exit.
Startup, replay, fault injection and exit checks run in the individual
children. Leave the option off to measure loading from FASLs.

Children that need the full physical test system always load it separately.
With preloading enabled, serial children with identical source registries
can share their own temporary compilation output within the run. This cache
is separate from both the parent's Quicklisp output and the strict compiler's
production cache.

This runner selects Rove test heads. The combined `./t/run-unit-tests.sh`
entry point invokes the `pg-unit-tests/all` ASDF test operation, which runs
the Rove suite and then the legacy harness. Use `./t/run-unit-tests.sh --list`
to list both harnesses' registered cases without running them. Legacy cases
with platform guards appear in the inventory even when skipped at runtime.
The combined runner and its inventory use a private ASDF output cache under
the temporary directory and remove it on exit. This keeps their compilation
separate from live servers using the default cache.
The direct runner honors `SBCL` and normal init files. If
`PG_LISP_TEST_RUN_DIR` is absent, it creates a private workspace under `TMPDIR`
or `/tmp`, with its own temporary data, cache, and logs. Use a disk-backed parent
for full suites. To opt into a provisioned RAM mount for a focused run, invoke
`./t/test-ramdisk.sh run ./t/run-system-tests.sh` explicitly.
The test launchers check for at least 1 GiB free on the filesystem that will
hold their workspace, including on RAM disks. Set `PG_LISP_TEST_MIN_FREE_MIB`
to adjust the threshold for a particular workload. The DML and
defaults/checks/aggregates comparisons remove their disposable clusters after a
successful run and retain logs. They keep cluster data on failure for diagnosis.
`PG_LISP_TEST_SEED` may be a nonnegative
integer; unset or empty leaves the normal random state. Phase and per-head timings
are reported, with CPU times for the parent only; compiler CPU is in the log
at the printed path. The strict compiler cache and log remain in the
temporary work directory for archiving or explicit cleanup by their owner.

Set `PG_LISP_TEST_COVERAGE_DIR` to write an SBCL coverage report for a direct
test run:

```sh
PG_LISP_TEST_COVERAGE_DIR=/absolute/path/to/coverage ./t/run-system-tests.sh unit
PG_LISP_TEST_COVERAGE_DIR=/absolute/path/to/combined-coverage ./t/run-unit-tests.sh
```

Open `cover-index.html` in the report directory. Coverage uses a private
instrumented ASDF cache. By default it measures only the test runner's
Lisp image. Run coverage outside test campaigns.

To measure client traffic as well, point `PG_C_BINDIR` at a PostgreSQL build
with `initdb`, `pg_ctl` and `postgres`. Run the following in a test workspace.

```sh
PG_C_BINDIR=/absolute/path/to/bin PG_LISP_TEST_COVERAGE_CLIENTS=1 \
  PG_LISP_TEST_COVERAGE_DIR=/absolute/path/to/coverage ./t/run-unit-tests.sh
```

This mode limits both reports to the production sources in `pg` and
`pg/sql-types`, excluding pg-are, other dependencies and tests. The top-level
report covers the unit runner. `with-clients/cover-index.html` adds the paired
SQL checks against C and a native replication, promotion and crash recovery
test. Each server uses the instrumented build and saves its counters before
exit. The runner checks source paths and counter positions before merging
the hits. These totals count each expression and branch once across all
participating processes. Other server processes and compiler children are
outside the measurement.

For repeated strict ASDF runs against one unchanged checkout, create a campaign
and use the path printed by `create` in subsequent commands:

```sh
./t/test-campaign.sh create
./t/test-campaign.sh run /absolute/campaign/path unit
./t/test-campaign.sh run /absolute/campaign/path physical --reuse-strict-compile head-name
./t/test-campaign.sh close /absolute/campaign/path
```

Physical campaigns accept `--preload-children` after `physical`. It can
be used with a fresh strict compiler or with `--reuse-strict-compile`.
The private core lasts for one run and the receipt records the choice.

Each command creates a private disk workspace under `TMPDIR` or `/tmp`.
The filesystem must allow execution, and the workspace must be outside the
source tree. Verified strict compile reuse reduces repeated cache writes on
SSD-backed workspaces.
For an explicitly RAM-backed campaign, prefix each command with
`./t/test-ramdisk.sh run`. Use the bounded mount for write-heavy jobs when
system memory has headroom. All commands for a campaign use the same workspace
type. Every run uses a fresh
Lisp image. By default it also runs a fresh no-init compiler, with warnings
fatal, even when it reuses completed parent FASLs. `--cold` skips the parent
cache and cannot be combined with `--reuse-strict-compile`.

The explicit reuse option requires a prior successful serial run with a fresh
strict compiler in the same campaign, as in the example above. Missing, stale
or changed qualification causes the run to fail. The parent owns a sealed
memory file recording the compiler's FASL inventory before test heads run.
Only listed, unchanged FASLs can be published; FASLs added by tests do not
qualify. A private copy is verified before loading `pg` and again before heads
run. The log reports `TEST-STRICT-COMPILE-REUSED` when reuse succeeds.

Jobs normally serialize, with private caches and a read-only frozen source.
Qualification binds the absolute source path and content, compile profile,
checkout state, runtime, core, ASDF, features and selected environment values;
it is not an attestation of the entire host. A different checkout revision,
dirty source files or checked runtime setting requires a new campaign. Image
identity and the full registered suite inventory are checked before selected
heads execute.

Native cold classification can also run a batch against an existing frozen
campaign and existing owned retained writer variants. Set `PG_NATIVE_COLD_PLAN`
to a JSON file containing a list of rows. Each row names a `case`; `proof` is
optional, inherits `PG_NATIVE_COLD_PROOF` when omitted, and `null` selects
classification. `variant_root` may be supplied per
row or inherited from `PG_NATIVE_COLD_VARIANT_ROOT`; `spill` is a boolean and
`label` identifies the output and must be unique when supplied. An omitted
`spill` follows the presence of `PG_NATIVE_COLD_SPILL`, even when its value is
`0`. An omitted `label` is derived from the proof, case and spill flag and must
also be unique. For example, with the global variant root set to the owned root
containing both writer variants:

```json
[
  {"case": "happy", "proof": null, "spill": false, "label": "happy"},
  {"case": "stable-durable", "proof": "prepare", "spill": true, "label": "stable-spill"}
]
```

A row with `proof` set to `reconcile` may also specify `cut` for a
whitelisted reconciliation SIGKILL boundary, such as `after-state-sync`.
The first child must actually die from SIGKILL at that boundary; two fresh
process restarts then compare the exact selected bytes. Normal reconciliation
also tests twice in the same image; those checks are distinct from the fresh
process crash restarts.

The runner validates the plan and owned RAM roots before starting children. Each
row gets a fresh SBCL image and working namespace, while the job's private cache
is reused. Proof, fault, append and spill settings are reset for each row. The
batch stops on a failed exit or missing exact pass marker. Without a plan, the
legacy `PG_NATIVE_COLD_CASES`, `PG_NATIVE_COLD_PROOF` and `PG_NATIVE_COLD_SPILL`
settings still apply; with these unset, the default is nine classification
cases. To check the Python
contracts, run this from `src/lisp` inside the test RAM wrapper:

```sh
./t/test-ramdisk.sh run python3 t/continuation-native-cold-contracts.py
```

To overlap independent jobs, first complete successful serial runs that qualify
the image and each target you plan to use. Then start each `--parallel` run in
its own launcher invocation so each gets a separate job directory:

```sh
./t/test-campaign.sh run /absolute/campaign/path unit
./t/test-campaign.sh run /absolute/campaign/path physical head-name
```

Run these commands in separate terminals to overlap the jobs and see each
exit status:

```sh
./t/test-campaign.sh run /absolute/campaign/path unit --parallel head-one
./t/test-campaign.sh run /absolute/campaign/path physical --parallel head-two
```

Parallel jobs read the shared manifests and parent cache but publish neither.
Each has its own logs and private cache, and claims its job directory once. Serial
campaign work excludes parallel jobs. Keep native tests separate from campaign
jobs, and overlap only fixtures with independent state and ports. Count all Lisp
images, including nested servers and compiler children, against the eight-image
ceiling; also check available RAM. A successful selected physical run qualifies
its target inventory but does not mean the full physical suite ran.

The main test child inherits the campaign, run and workspace leases. The
strict compiler reacquires campaign and workspace leases. Wait for all children
before cleanup if the coordinator dies. Close retains files for
audited cleanup. Archive compact logs and source deltas, then delete disposable
caches and data after checking for active jobs. Use the RAM-disk teardown command
for explicitly RAM-backed runs.
Full unit runs have used roughly 3.4–3.8 GiB; the eight-image limit is a ceiling,
not a concurrency target.

Native cold-publish fault cases can be partitioned, for example:

```sh
./t/test-ramdisk.sh run env PG_LISP_TEST_CASE_SHARD=0/3 \
  python3 t/logical-slot-copy-cold-publish.py --smoke --cuts
```

The index is zero-based; sharding requires `--smoke` and `--cuts` and/or
`--crashes`, and each shard must be nonempty. Give each shard its own RAM
workspace and cache. Compare the printed `COLD-PUBLISH-CUT-INVENTORY` records
to check the union. For concurrent jobs reserve three Lisp images per fixture
until `COLD-PUBLISH-MATRIX-READY`, which follows both server stops. Thereafter a
smoke single-fixture job needs one image; a full job with both certificate
variants still needs three for later fixture preparation. Keep the combined
owned limit at eight and do not start three preparation groups simultaneously.

To check imported startup history, use the original stopped, prepared child
PGDATA with its P7 permanent pair. Do not copy the fixture: its proof binds the
directory inode. From `src/lisp`, run:

```sh
PG_NATIVE_PROOF_DATA=/absolute/prepared-child ./t/test-ramdisk.sh run \
  "${SBCL:-sbcl}" --noinform --disable-debugger --non-interactive \
  --load t/imported-startup-history.lisp
```

The test requires fork F to follow the base-copy end D by default; set
`PG_NATIVE_PROOF_ALLOW_EMPTY=1` explicitly for an empty interval. It acquires
real postmaster and startup gate ownership, performs startup replay and retained
root restoration, and holds an archive lease while checking historical replay
and the archive and child prefixes. It aborts before publication and checks
reader, descriptor and scope cleanup, the empty registry and catalog, and
unchanged mirrors.
Startup replay changes control and recovery state; this is not a read-only file
probe. It does not enable a writer, listener or admission.

To check host observation with no slot files, use an original disposable
prepared-child root with its permanent proof. The proof is bound to the
directory inode, so do not copy the fixture. This test drops canonical slot
files; do not use a preserved or non-disposable fixture. From `src/lisp`, run:

```sh
PG_NATIVE_HOST_DISPOSABLE=1 PG_NATIVE_PROOF_DATA=/absolute/disposable-prepared-child \
  ./t/test-ramdisk.sh run "${SBCL:-sbcl}" --noinform --disable-debugger \
  --non-interactive --load t/imported-host-startup.lisp
```

The test reselects and reads back a real primary root while independently
leasing and pinning the original root. It checks that replay failure keeps
that protection and that dropped slots stay absent. It also rejects requests
for the child carrier and requests starting at F. This private restoration
path does not establish production integration or admission.

The unit suite contains 68 regressions migrated from the legacy runner, eight
Properties and one Function Spec, all explicitly executed through Rove. Loading
it alone does not run tests. The combined test operation then runs the legacy
cases (arena cases remain conditional on runtime support). See the
[complete test inventory](t/TEST-INVENTORY.md) for every case,
shared helper, retained process harness, deferral reason and generated domain.

`python3 t/interop/native-basebackup.py --reference-bin /path/to/bin` exercises
the native TCP clone with pinned Patroni 4.1.5 and owned server processes. It
also checks failure and cancellation paths, restart and follow, and cloning a
promoted timeline 2 primary.

The physical suite checks native WAL intake, durable receive progress, source
retention, bootstrap, recovery write exclusion and streaming contracts. See
[physical HA implementation and limits](PHYSICAL-HA.md) for the task-owned native
server crash/restart scripts and remaining compatibility work. Streaming native
standbys support explicit local restartpoints through the private control REPL:
`(physical-recovery-restartpoint)` publishes a durable catalog/fork snapshot and
compacts the receive spool. A local worker also requests a restartpoint after
300 seconds or 1 GiB of applied WAL progress; received-but-unapplied WAL never
triggers one. SQL `CHECKPOINT` requests a standby restartpoint and succeeds as a
no-op on an unchanged static base. Smart/fast standby shutdown also publishes an
applied restartpoint and records clean recovery state in native control metadata.
The startup configuration subset below controls these restartpoint thresholds.

Recovery SQL supports `pg_wal_replay_pause()`, `pg_wal_replay_resume()`,
`pg_is_wal_replay_paused()` and `pg_get_wal_replay_pause_state()`. Pausing keeps
receipt and flush running while apply and visible data stay fixed. Native pause
waits for exclusive redo to finish and acknowledges `paused` synchronously;
C can return earlier with `pause requested`. Pause survives reload and clears
on process restart. These functions reject a primary with SQLSTATE `55000`.
`pg_wal_lsn_diff()` returns an exact integral `numeric`, including differences
outside signed int64; `::bigint` checks overflow.
Text `||` and `substr(text, start [, length])` support the string operations used
by Patroni's status expression. Substring positions count Unicode characters,
including SQL's adjusted zero/negative starts. Direct text or varchar substring
projections with constant bounds can use the same narrow interpreted single-table
sequential-scan optimization described below when the column is not otherwise
needed in full. For external values it streams all chunks, validates the full
UTF-8 value (including for an empty result), and retains only selected
characters; compressed values also decode the full PGLZ stream. Other plan or
expression shapes use ordinary materialization. In the same plan scope, direct
`length` and `octet_length` projections on bytea and text/varchar, and
`char_length` or `character_length` on text/varchar, can avoid full
materialization when the column has no full-value use. Byte lengths use the
validated TOAST pointer size without reading chunks, so they do not detect chunk
corruption; character lengths stream and validate the complete UTF-8 value.
The `substr` and `substring`
function forms also accept `bytea`, where positions count bytes. Bytea `||`
concatenates octets; when one operand is bytea, an unknown literal on the
other side is read as bytea. The result allocation, including its four-byte
header, is limited to 1073741823 bytes. `get_byte`, `set_byte`, `get_bit` and
`set_bit` support bytea indexing, with
bits numbered least significant first within each byte; setters return copies.
The bit-string overloads of `get_bit` and `set_bit` number from the left.
Interpreted direct substring projections with constant bounds over one base-table sequential
scan can read only the needed uncompressed TOAST chunks when the column is not
otherwise needed in full. Multiple slices and other recognized projections,
filters, and LIMIT are supported. A column used in full by a projection or filter
is materialized, while eligible slices of other columns can still use partial
fetches. Unrecognized plan or expression shapes fall back to ordinary
materialization; compressed slices still decode the complete stored stream.
Array concatenation remains unsupported.
Fixed `bit(N)` expression casts and `B'...'`/`X'...'` literals support binary/hex
input, explicit padding/truncation, and C-compatible integer/bigint conversion.
Varying-bit types, bitwise operations, bit concatenation and bit table storage
remain unfinished.

See the [interop test inventory](t/interop/README.md) for refactor decisions,
generated-check domains, replay seeds and verification limits.

`t/logical-interior-ack.sh` checks publisher crash/restart with a flush inside
a commit record and subsequent end acknowledgment. `t/logical-mixed-mode.sh`
requires `C_PG_BINDIR` for the reference C build and checks subscriber metadata
protection while standard and extension subscriptions share a target. Both
scripts require Linux `ss` to verify listener ownership and create isolated
peers; `KEEP_ARTIFACTS=1` preserves their evidence.

```sh
cd src/lisp
./t/run-unit-tests.sh     # page/tuple/index/visibility and VACUUM horizon tests
./t/psql-smoke.sh         # boots a server and diffs psql output against a golden file
./t/wal-crash-recovery.sh  # SIGKILL recovery at commit, page, update, split, and checkpoint boundaries
python3 ./t/command-complete.py # autocommit reply ordering, commit errors, recovery and protocol boundaries
python3 ./t/settings-rollback.py # transactional set_config undo, reset and successful persistence
python3 ./t/settings-numeric.py # numeric SET literals and session values
python3 ./t/limit-numeric.py # numeric LIMIT literal coercion and errors
python3 ./t/sequence-name-binding.py # sequence name resolution and error timing
python3 ./t/portal-snapshot.py # Parse/Bind visibility, VACUUM protection and portal snapshot cleanup
python3 ./t/truncate.py # whole-relation truncation, rollback, exclusion, indexes/TOAST and crash recovery
python3 ./t/truncate-replay.py # native replay, restart, promotion and backup after truncation
python3 ./t/truncate-size.py # compare WAL and page writes across relation sizes
python3 ./t/truncate-speed.py # check truncation of a large sparse relation
./t/unique-index-concurrency.sh # unique-index build/drop writer races
./t/update-concurrency.sh # concurrent UPDATE chain and WHERE rechecks
./t/vacuum-update-concurrency.sh # ordinary VACUUM with same-page concurrent writers
./t/index-scan-regression.sh # indexed/SeqScan differential and DROP INDEX handoff
./t/index-lock-contention.sh # unrelated INSERT progress during duplicate-key scans
./t/index-build-contention.sh # detached build, relation gate, publication name race
python3 ./t/concurrent-index-ddl.py sql # phase admission, validation, and upserts
python3 ./t/concurrent-index-ddl.py crash # cancellation and restart at durable phases
python3 ./t/concurrent-index-ddl.py logical # logical replica-identity cutover
python3 ./t/concurrent-index-ddl.py physical # standby replay with a pinned reader
python3 ./t/concurrent-index-memory.py # manual Linux allocation and peak RSS benchmark
./t/join-streaming.sh    # outer-join results and unordered LIMIT early stop
./t/join-ddl-concurrency.sh # atomic JOIN admission against concurrent DROP TABLE
./t/spill-crash-recovery.sh # crash cleanup, restart recovery, and temp-file limit
./t/sort-arena.sh        # bounded sort arenas, transaction recovery, concurrent sorts
./t/logical-replication.sh # exported snapshot, row/DDL/sequence stream, restart recovery
./t/logical-large-json.sh # fragmented external JSON/JSONB capture, apply, and restarts
./t/logical-large-bytea.sh # exact external bytea, fragmented replication, and restarts
./t/logical-large-transaction.sh # transactions above 65 MiB, replay and apply
./t/logical-unchanged-toast.sh # retained marker replay after source crash and subscriber resume
./t/logical-private-metadata-ddl.sh # rejects replicated DDL targeting subscriber metadata
./t/index-stress.sh       # repeated updates to one unique value (slow; UPDATES=n to tune)
./t/hot-reload.sh         # SIGHUP reloads code in a running server
./t/control-repl.sh       # control REPL over TCP + Unix socket, reload, SQL intact
./t/swank.sh              # Swank preload, bind options, invalid/occupied ports
./t/shutdown.sh           # signals, shutdown modes, cancel/terminate admin functions
```

`t/psql-smoke.sh` is the acceptance test: it launches the server on a throwaway
PGDATA, runs `t/psql-smoke.sql` through a real `psql`, and compares the
transcript with `t/psql-smoke.out`.

`t/wal-crash-recovery.sh` reuses one PGDATA across forced exits. It checks commit
redo, incomplete batch and UPDATE visibility, unique-index recovery after a
B-tree split, incomplete WAL tail truncation, rejection of malformed and
checksummed record corruption, and crashes around checkpoints.

`t/index-stress.sh` updates a single unique value a thousand times, then checks
that a fresh transaction still sees the live tuple as a duplicate.  It exercises
the case where equal index keys straddle many leaf splits.

`t/unique-index-concurrency.sh` checks that unique-index builds and `DROP INDEX`
wait for active writers, and that `DROP TABLE` serializes with builds, readers,
and writers.

`t/update-concurrency.sh` holds one transaction open while another session
updates the same row. It confirms the waiter entered a transaction-ID wait,
then checks that the waiter follows the committed `ctid` chain, recalculates
`value + 1` against the latest version, and skips both UPDATE and DELETE when
the refreshed row no longer satisfies `WHERE`.

`t/vacuum-update-concurrency.sh` pauses ordinary VACUUM before publishing a
heap-page proposal while two writer sessions repeatedly update rows on that
page. It verifies VACUUM retries after the page changes, then compares indexed
results for old and current keys with SeqScan after VACUUM completes.

`t/index-scan-regression.sh` builds a non-unique index on populated data, applies
deterministic randomized updates and deletes with duplicate keys and NULLs,
runs VACUUM, and compares indexed results with SeqScan for equality, NULL, and
residual-filter queries. It also pauses an explicit-transaction SELECT before
atomic heap/index reader admission while DROP INDEX installs relation gates,
then checks for partial registrations and verifies the SELECT revalidates to
SeqScan after the index is dropped.

`t/index-lock-contention.sh` pauses equality searches over many duplicate keys
while unrelated INSERTs run. Each INSERT must commit before the search is
released; the test also reports search duration and INSERT completion time.

`t/index-build-contention.sh` pauses a populated non-unique index build. It checks
that the unfinished index is absent from the catalog, a writer on another table
commits, and a writer on the indexed table waits for the relation gate. It then
races two builds for one index name, checks failures before and after durable
catalog publication, and crashes during a detached build. Startup must discard
both unpublished index files and retain the durably published index.

`t/join-streaming.sh` checks INNER/LEFT/RIGHT/FULL results, WHERE evaluation above
the join, and that an unordered `LIMIT 1` evaluates only its first joined pair.
`t/join-ddl-concurrency.sh` coordinates JOINs that each have one admissible heap
and one gated heap with two `DROP TABLE` sessions. It confirms reader admission is
all-or-none, then checks the stale plans fail safely after the tables are dropped.

`t/spill-crash-recovery.sh` forces an external sort spill, SIGKILLs the server
after its first record reaches disk, then restarts on the same PGDATA and checks
that startup removes the abandoned query namespace while committed rows remain.
It also verifies that the configured temporary-file limit rejects a later spill,
cleans partial files, and leaves the server able to serve another query.

`t/sort-arena.sh` requires arena support and provokes actual arena exhaustion,
then checks SQLSTATE `53200`, an aborted transaction (`25P02`), rollback, and
continued use of the same connection. It also runs concurrent external sorts
whose many runs reuse their own arenas. Unit tests cover owned VARCHAR/BYTEA
output after arena release and full GC, scalar GC roots, cancellation during
the allocation-region switch, and cleanup after errors and exhaustion.

Sort arenas currently cover only owned copies of completed `ORDER BY` run
buffers. Input scanning, expression evaluation, spill/merge I/O, output
callbacks, top-N sorts, joins, and aggregation use the ordinary GC heap. A run
is staged under the existing approximate work-memory budget before a single
batch copy enters its arena; both copies briefly coexist. The arena is reset
after each spilled run, and in-memory output is copied back onto the heap before
delivery. Arena storage includes allocator overhead and is capped independently
of the spill threshold. PostgreSQL C's `tuplesort_begin_batch` likewise uses a
dedicated tuple memory context; this prototype imposes an additional capacity
error rather than replacing `work_mem` spilling. It does not provide independent
backend heaps, a global process memory limit, or recovery from a kernel OOM kill.

`t/spill-oom-cgroup.sh` repeats spill recovery after a real cgroup OOM kill.
On a systemd host with cgroup v2 memory delegation, run it in a private scope
(from `src/lisp`):

```sh
systemd-run --user --scope -p Delegate=memory ./t/spill-oom-cgroup.sh
```

From tmux or a noninteractive agent harness, use a transient service to give
the test its own delegated cgroup, stream its output, and wait for its exit:

```sh
cd src/lisp  # from the repository root
systemd-run --user --wait --pipe --collect -p Delegate=memory \
  --working-directory="$PWD" --setenv=SBCL="${SBCL:-$(command -v sbcl)}" \
  "$PWD/t/spill-oom-cgroup.sh"
```

This needs a running systemd user manager and access to its bus. If the harness
lacks the session environment, run `export XDG_RUNTIME_DIR=/run/user/$(id -u)`
then `export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus` (the bus
must already exist). Use an absolute path for a custom `SBCL`; pass other
overrides with `--setenv=NAME=value`. Look for `spill-oom-cgroup: PASS`: `SKIP` also exits zero
and means the OOM checks did not run.

The harness moves itself into a supervisor child, enables memory control on
the empty scope, and places the server in a sibling with a 768 MiB limit,
swap disabled, and whole-group OOM killing enabled. It verifies OOM counters,
spill cleanup, and committed rows after restart. It skips when delegation,
memory controls, or memory headroom are unavailable; a shared scope such as
tmux must be replaced with the private scope above. `MEMORY_MAX` and
`MEMORY_RESERVE` override the limit and required spare memory in bytes
(defaults: 805306368 and 268435456). The host and each visible limited ancestor
must have at least their sum available.

The Lisp-level `test-vacuum-snapshot-horizon` ports the permanent-table case
from PostgreSQL's `src/test/isolation/specs/horizons.spec`: an older registered
snapshot keeps a deleted row and its index TID until VACUUM can safely advance
its horizon.

`t/shutdown.sh` also confirms that a raw TCP CancelRequest interrupts a blocked
statement after the backend enters its transaction-ID wait, and that incorrect
PID or secret-key pairs do not cancel it. The test uses the local control REPL
on SQL port + 2000 as a synchronization point.

For live debugging, server-backed tests accept `DEBUG_ON_FAILURE=1`. The test
starts Swank on `SQL port + 1000`; if an assertion fails while the server is
running, it prints the SQL and Swank ports, PGDATA, and log path, then waits for
Enter before cleaning up. Set `DEBUG_SWANK_PORT` to choose a different Swank
port, and run the test in a terminal or tmux pane to attach with
`M-x slime-connect`. If the server has already exited, the test reports that
there is no live listener and cleans up without pausing. The dedicated
`t/swank.sh` listener test controls its own listener states.

## Compilation and formatting

`./t/compile.sh` force-compiles the `pg` ASDF system and fails on compiler
warnings. It uses `sbcl` from `PATH` by default; set `SBCL=/path/to/sbcl` to
override.

The batch formatter requires GNU Emacs and SLIME. Follow the
[MELPA setup guide](https://melpa.org/#/getting-started), then install SLIME
using its [installation instructions](https://slime.common-lisp.dev/doc/html/Installation.html).
For a minimal Emacs setup, add MELPA to the package archives and install SLIME
once:

```elisp
(require 'package)
(add-to-list 'package-archives '("melpa" . "https://melpa.org/packages/") t)
(package-initialize)
```

Then run `M-x package-refresh-contents` and `M-x package-install RET slime RET`.
Format selected files or check them without writing:

```sh
./t/format.sh backend/executor/exec_simple.lisp
./t/format.sh --check backend/executor/exec_simple.lisp
```

The formatter starts a separate SLIME inferior process, loads `pg` so SLIME can
learn the system's macro indentation, and applies Emacs Lisp-mode indentation.
It only adjusts indentation; it does not reflow long lines. The inferior Lisp
defaults to `SBCL` if set, or `sbcl` from `PATH`; select another executable with
`--lisp /path/to/sbcl` or `PG_LISP_INFERIOR=/path/to/sbcl`.

Format project Common Lisp sources, including `pg.asd`, from the repository
root. The pinned Swank sources keep their upstream formatting:

```sh
git ls-files -z -- 'src/lisp/*.lisp' 'src/lisp/**/*.lisp' \
  'src/lisp/*.asd' 'src/lisp/**/*.asd' \
  ':(exclude)src/lisp/vendor/swank/**' |
  xargs -0 src/lisp/t/format.sh
```

The tracked pre-commit hook checks staged project `.lisp` and `.asd` files; it
skips the pinned Swank source to preserve upstream formatting. Enable it in
this clone from the repository root with:

```sh
git config core.hooksPath .githooks
```

The hook requires the same Emacs, SLIME, and inferior Lisp setup as the batch
formatter. It reports files that need formatting; run the formatter and stage
those files before committing.

## Common Lisp linting

Install [Mallet 0.9.2](https://github.com/fukamachi/mallet/releases/tag/0.9.2)
by unpacking the release archive for your platform. To install it for this
repository, run the following from the repository root with the path to the
unpacked binary:

```sh
mallet_dir="$(git rev-parse --path-format=absolute --git-common-dir)/tools"
mkdir -p "$mallet_dir"
install -m 755 /path/to/unpacked/bin/mallet "$mallet_dir/mallet"
export PATH="$mallet_dir:$PATH"
```

The pre-commit hook checks staged Lisp and ASDF files outside `src/lisp/vendor/`.
It uses the repository-local binary first and falls back to `mallet` on PATH.
Mallet checks the staged file contents using the staged `.mallet.lisp`.
To lint all tracked project Lisp and ASDF files manually, run:

```sh
git ls-files -z -- 'src/lisp/*.lisp' 'src/lisp/*.asd' ':(exclude)src/lisp/vendor/**' |
    xargs -0 mallet --format line
```

For a focused check, run `mallet --format line src/lisp/path/to/file.lisp` from
the repository root. Mallet reads the root `.mallet.lisp` config automatically.
Known noisy checks in specific files are informational. Warnings cause
a nonzero exit. Mallet analyzes source forms without
loading the ASDF systems, so continue using `./t/compile.sh` for compiler
diagnostics.

## SLIME debugging

The launcher loads the vendored Swank server from SLIME v2.32 into the Lisp
image on every start, without opening a network port. Enable the listener
explicitly when you want to debug the running server:

```sh
./pg-lisp.sh -p 5439 -D /tmp/pgdata --swank-port 4005
```

Connect from Emacs with the matching SLIME v2.32 frontend using
`M-x slime-connect`, host `127.0.0.1`, and port `4005`. By default the listener
binds to `127.0.0.1`, even when the SQL server is exposed on another address
with `-h`. For remote debugging, keep that loopback binding and use an SSH local
forward, for example `ssh -L 4005:127.0.0.1:4005 db-host`; connect Emacs to
`127.0.0.1:4005`.

To bind another interface directly, pass `--swank-bind-address ADDR` with
`--swank-port` (use `0.0.0.0` to listen on all IPv4 interfaces). Direct Swank
connections can evaluate Lisp in the server process and use unencrypted TCP, so
expose them only on a trusted, access-controlled network. See the [SLIME manual
on setting up the Lisp image](https://slime.common-lisp.dev/doc/html/Setting-up-the-lisp-image.html)
for its SSH tunnelling guidance. The pinned server source and commit are
recorded in [`vendor/swank/README.md`](vendor/swank/README.md).

## Storage and concurrency

- 8 KiB pages with PostgreSQL's `PageHeaderData` + `ItemIdData` layout. Main
  forks live at `$PGDATA/base/<relfilenode>` with optional `.vm` visibility maps.
- Heap tuples use a versioned 23-byte `HeapTupleHeaderData` layout. The `xmin`,
  `xmax`, `cid`, `ctid`, attribute-count, infomask, and header-offset fields
  follow PostgreSQL's offsets; tuple XIDs are 32-bit `TransactionId`s. A null
  bitmap and attribute data follow the header. Attribute lookup is a single
  left-to-right walk (no offset table) — see `afm` notes in the code.
- Real MVCC: the allocator keeps 64-bit full XIDs and stores their low 32 bits
  in tuple headers and the CLog (`pg_xact`, with 2 status bits per XID). Primary
  checkpoints record the durable CLOG length so restart can detect truncation.
  Control files written before this check gain the length at their next checkpoint.
  Streaming standbys check the backup manifest or selected restartpoint for their
  required CLOG length. Older restartpoints beyond the backup boundary gain this
  check when the standby publishes a new restartpoint.
  Before reusing a 32-bit XID cycle, the server blocks new statements, waits for active
  transactions and snapshots to drain, freezes old tuple XIDs, and resets the
  CLog. A per-statement READ COMMITTED snapshot tracks full XIDs and `curcid`.
  The allocator reserves up to 1,000 XIDs at a time. It flushes the WAL
  reservation, atomically replaces `global/pg_control` and syncs its directory
  before using any XID in the batch.
- A commit batch can include changes from other active transactions. Only
  the committing XID gains committed status. An eligible asynchronous commit
  can become visible and return before local durability. The writer flushes
  WAL before the corresponding raw CLOG update and home page writes.
  CHECKPOINT syncs relation files, CLOG and directories before publishing
  the new recovery position.
- The catalog (`pg_class`/`pg_attribute`/`pg_index` as structs) is serialized to
  `$PGDATA/global/pg_catalog.dat` and fsynced at each DDL commit. It is replaced
  atomically (write a temp file, `rename`, then fsync the directory), so a crash
  never leaves the catalog missing.
- Executor spill files live below `$PGDATA/pgsql_tmp` in per-instance and
  per-session query namespaces. Normal query cleanup removes them, startup
  removes namespaces left by a crashed server, and `--temp-file-limit-bytes`
  can cap the live spill bytes for a query.
- Unique b-trees are real file-backed B+trees. Because duplicate keys can
  straddle a leaf split, a lookup visits every leaf that can hold the key. A
  uniqueness probe that lands on an in-progress conflicting tuple blocks until
  that XID ends, then re-evaluates.
- `UNIQUE` and `PRIMARY KEY` follow PostgreSQL's default NULLS DISTINCT
  semantics: a key containing a NULL never conflicts, though the index entry is
  still written.
- A disconnecting backend aborts any transaction it left open, so an abandoned
  XID (and the in-progress tuple it wrote) cannot block other sessions.
- UPDATE and DELETE follow a committed update's `ctid` chain after waiting for
  its writer, refresh the row snapshot, and recheck the WHERE condition.
- Heap insertion consults a volatile 256-category free-space map per
  relfilenode. It is rebuilt from heap pages once on the first insert after a
  restart; successful inserts refresh the page's free-space entry.
- Heap/catalog writes still use a global write mutex. The storage manager
  serializes physical I/O per fork and protects the shared registry and
  clean cache separately. Relation DDL waits for registered readers. B-tree,
  GIN and BRIN readers and writers acquire index leases in relfilenode
  order. A held lease can delay writes and VACUUM. A suspended portal
  can release these leases while retaining the relation and snapshot.
  See [lease admission](LOCKING.md#b-tree-lease-admission) and
  [lossy scans](LOCKING.md#gin-and-brin-leases). Populated index builds
  use detached files and publish under relation gates.

## Known gaps (documented, not hidden)

- Native WAL archiving, streaming recovery, and promotion have the scope
  described in [PHYSICAL-HA.md](PHYSICAL-HA.md). The complete PostgreSQL
  replication protocol and arbitrary point-in-time recovery remain unsupported.
  The standard logical subscriber handles a restricted publication and filter
  set. The private extension uses an explicit table allowlist with database-wide
  DDL and sequence state. Neither worker resolves conflicts or prevents loops. The WAL layer supports persistent replication
  slots with restart/consistent LSNs, confirmed-flush acknowledgments, and
  `pg_catalog.pg_replication_slots` diagnostics. Slots that exceed the configured
  per-slot WAL-retention cap are durably marked lost at checkpoint so recycling
  can proceed. A complete WAL record with a bad checksum stops startup; this
  implementation detects that damage but does not reconstruct the record.
- Heap page layout version 6 stores 32-bit tuple XIDs in the PostgreSQL header
  layout. Existing version 4 and 5 relation files are rejected and must be
  recreated before use.
- XID wrap handling still uses a global stop-the-world freeze at each 32-bit
  cycle boundary. VACUUM now freezes eligible tuples incrementally, but
  PostgreSQL's wraparound limits are not implemented. XID allocation stops
  after `2^64 - 1`.
- Catalog DDL outside the staged CREATE and DROP TABLE or INDEX subset follows
  its own transaction rules. `ANALYZE` and concurrent index DDL require a
  standalone command.
- `COUNT(*)`, `COUNT(expr)`, `MIN`, `MAX` and `GROUP BY` are supported.
  `COUNT(expr)` counts non-NULL values, including false and zero; `MIN` and `MAX`
  ignore NULLs and support numeric, floating, text, date/time and interval inputs,
  plus implemented name, OID and LSN expression types. Hash aggregation is bounded
  by query work memory and spills through recursive hash partitions, with external sort
  as the skew/depth fallback. `SUM` supports smallint/integer inputs with bigint
  results, and bigint/finite numeric expressions with exact numeric
  results. `SUM` and `AVG` also support floating and interval inputs; integer
  and numeric averages return numeric. Empty or all-NULL sums and averages return
  NULL. SUM, AVG and text `array_agg` use sorted grouping with spill. Money remains
  unsupported.
  Derived SELECTs in `FROM` support `LATERAL` references. `HAVING`, ordinary
  `DISTINCT`, `UNION`/`UNION ALL`, and the expression subqueries described above are
  supported; see [HAVING and LATERAL](t/HAVING-LATERAL.md) for scope and tests.
  [DISTINCT ON](compatibility.html#id=queries-distinct) works with ordered
  input. A subquery can supply several columns to an UPDATE assignment.
  [Comparing a pair to a two-column subquery](compatibility.html#id=functions-subquery-single-row-comp)
  still fails.
  Hash subplans, full optimizer constant folding, and subquery decorrelation are
  not implemented. Nested-loop
  INNER/CROSS join order uses a greedy statistics-based choice, while outer
  joins retain source order. NATURAL JOIN
  is not supported; comma-separated `FROM` items act as cross joins.
- `SEARCH`/`CYCLE`, data-modifying CTE bodies and
  mutual recursion are rejected (`0A000`). CTE producer scans
  use sequential scans and source order. Nonrecursive `NOT MATERIALIZED` uses
  per-reference plans with limited safe filter pushdown, not full joint optimization; remaining
  planning differences can affect error timing as well as performance.
- Window support is limited to the functions and frames listed above. `ROWS`
  offset bounds, `GROUPS`, exclusions and window `DISTINCT` are deferred. Aggregate
  windows accept `FILTER`, and `RANGE` supports typed offset bounds.
- `ORDER BY` accepts multiple keys with `ASC`/`DESC` and
  uses bounded in-memory runs with external merge when needed.
- Foreign keys and `NOT NULL`/`UNIQUE` beyond what is listed above are unsupported.
- `ANALYZE table` scans visible heap rows to count them exactly and keeps a
  transient reservoir of at most 300 physical tuples. It skips individual values
  over 1024 bytes for equality statistics, keeps narrow columns from the same
  rows, and limits retained decoded most-common values across columns to about
  4 MiB. It persists row count, NULL fraction, distinct-count estimate,
  up to ten most-common values per column and, for supported types, histogram
  bounds and correlation. It also tracks frequent JSONB and trigram tokens
  for GIN. [Trigram search](TODO-indexes.md#p25-trigram-search) covers
  `similarity`, text `%`, LIKE and ILIKE under UTF8/C.
  It discards the raw sample. These estimates guide sequential and index
  scan selection, parameterized INNER/LEFT nested-loop inputs and greedy
  INNER/CROSS join order. Statistics can become stale between manual and
  automatic refreshes. B-trees and GIN supply tuple locations. BRIN supplies
  heap block ranges. [Bitmap scans](TODO-indexes.md#p26-bitmap-scans) combine
  these sources for AND and OR under a bounded work_mem budget. On a primary,
  a B-tree that covers a single-table query can supply an Index Only Scan.
  The scan checks heap visibility for each candidate on a page without a
  proven all-visible bit. Compare plans with `enable_indexonlyscan` off.
- Manual and automatic VACUUM remove dead index TIDs before making safe dead heap slots
  reusable, freeze eligible tuples, and update the visibility map and volatile
  free-space map. The first FSM rebuild after restart scans the existing heap
  once.
- Text comparisons use byte order, equivalent to C collation for ASCII.
  B-tree text keys preserve that order. GIN and BRIN cannot supply
  an `ORDER BY` result directly.
- `text` and unbounded `varchar` are distinct types. `varchar(n)` accepts
  lengths from 1 through 10485760.
- `pg_terminate_backend` (and fast/immediate shutdown) unwinds the target with
  an SBCL thread interrupt at an arbitrary point instead of PostgreSQL's
  deferred safe-point check. An interrupt during WAL I/O forces server shutdown;
  this remains a divergence from PostgreSQL's signal handling.
- The checkout's [psql](compatibility.html#area=psql) can list and describe
  tables with `\d` and `\dt`. `\l` shows the native database inventory.
  Commands such as `\dx` and `\dF` fail on missing catalogs.


The Linux launcher owns PGDATA before storage initialization and writes the
standard eight-line `postmaster.pid` for process discovery. Existing PGDATA must
belong to the server user and use mode 0700 or 0750; missing directories are
created with mode 0700. A normal exit removes the owned PID file; SIGKILL leaves
it for stale-owner validation on restart. The persistent `.pg_lisp.lock` is a
local Lisp process lock and should not be removed while the server is running.

The pinned Patroni process/driver smoke test starts no HA controller or DCS:

```sh
uv venv /tmp/pg-patroni-4.1.5-venv
uv pip install --python /tmp/pg-patroni-4.1.5-venv/bin/python3 -r t/interop/patroni-requirements.txt
PATRONI_PYTHON=/tmp/pg-patroni-4.1.5-venv/bin/python3 ./t/postmaster-pid.sh
PATRONI_PYTHON=/tmp/pg-patroni-4.1.5-venv/bin/python3 ./t/patroni-start.sh
PATRONI_PYTHON=/tmp/pg-patroni-4.1.5-venv/bin/python3 ./t/patroni-follow.sh
PATRONI_PYTHON=/tmp/pg-patroni-4.1.5-venv/bin/python3 ./t/physical-follow.sh
FOLLOW_FIRST_ATTACH=1 FOLLOW_MANAGED_STARTUP=1 SELECTED_REPLAY_CONTROLLER=1 ./t/selected-replay.sh
FOLLOW_PUBLIC_SLOT=1 FOLLOW_FIRST_ATTACH=1 ./t/libpq-follow.sh
```

The follow test uses pinned Patroni 4.1.5, psycopg2 2.9.11 and psutil 7.1.3.
It builds the libpq helper using `PG_CONFIG`, starts owned native peers, and calls
the real `Postgresql.follow` method for start, reload, restart, clear and reattach.
It fences the source, promotes through Patroni and checks child writes. A private
control socket is used for setup and debugging. No DCS, election or HA loop runs.
The test also covers source shutdown and crash, restart, reconnect on the same
binding and catch-up before promotion. These checks cover the exercised COPY
termination paths; they do not establish general rejoin or coordination behavior.

`./pg-lisp.sh -D EXISTING_PGDATA -C setting` prints a supported configuration
value in base units using normal file and command-line precedence, without
initializing storage or opening listeners. `-Csetting` also works; names are
case-insensitive. A `-C` value containing only decimal digits retains the native
control-port meaning, and the last `-C` selects between the two meanings.
`--control-port` is unchanged.
When passed as the first argument, `--describe-config` prints the supported
native registry as nine tab-separated fields per setting. Its Boolean and integer
reset fields mirror C's zero-initialized description output; use `-C` or runtime
settings for actual values. `bin/pg_ctl reload -D PGDATA` signals the verified
owner with SIGHUP and returns without waiting for reload completion.
Run `./t/config-output.sh` for the CLI checks, optionally setting
`REFERENCE_POSTGRES` to the pinned C executable for comparison.

The pinned Patroni writer metadata oracle requires the C 20 binary directory:

```sh
PATRONI_PYTHON=/path/to/pinned-venv/bin/python3
"$PATRONI_PYTHON" t/interop/patroni-follow-config.py /path/to/c/bin /tmp/new-follow-config-oracle
```

It exercises the unmodified writer's attach, replace and clear configuration
against C `postgres -C`; the output directory must not already exist. Optional
`--native /path/to/pg-lisp.sh` also compares native metadata. That full native
comparison currently fails on unsupported `max_locks_per_transaction`; 16 writer
fields remain unregistered. This checks generated
metadata, not `Postgresql.follow`, a receiver, an HA controller or DCS.

Physical follow also requires that pinned environment and checks Patroni's unchanged
five-column timeline/LSN fragment on primary, standby and paused standby, including
reload and resume. It also checks the unchanged ordinary 16-column cluster status
query with slot queries and synchronous mode disabled, using actual receiver
write/flush progress and message timestamps. Standby-leader control metadata,
slot-enabled and synchronous variants remain unfinished. Receiver timestamp
output currently supports UTC aliases only; other session time zones fail explicitly.
`./t/physical-exit-flush.sh` needs SBCL and psql without Patroni. It verifies
below-threshold receive flushing on disconnect and explicit stop, target crash/
restart, and receive-control fsync failure. Receiver session exit flushes complete
native records before clearing status; failed flush closes recovery until restart.
Smart/fast standby shutdown joins recovery workers outside backend admission and
publishes an applied restartpoint before successful process exit.
`./t/physical-shutdown-prepare.sh` tests the callable preparation primitive:
worker joins, a checkpoint at the applied terminal with received-ahead WAL
preserved, automatic following after restart, and failed publication. The private
control form `(physical-recovery-prepare-shutdown)` preserves follow configuration
and blocks further supported recovery mutations after preparation. It does not
exit the server. Automatic smart/fast integration is exercised by
`./t/physical-shutdown-signals.sh`, including received-ahead WAL, restart,
immediate escalation during preparation and failure exit status. Versioned native
control records active recovery before storage initialization and clean recovery
after durable shutdown preparation, including an unchanged restartpoint. Legacy
60-byte controls migrate to the 72-byte format; older binaries cannot read it.
An independent binary probe checks state/CRC, migration and startup/shutdown
fsync failure behavior. This does not add C `pg_control` disk compatibility.
Changed active main/accept-loop frames require a fresh process rather than reload.
`pg_postmaster_start_time()` reports the captured server-initialization timestamp
as timestamptz and remains unchanged across connections and reloads. The pinned
Patroni method is included in direct-start acceptance. An already-running image
from before this capture was added needs a one-time process restart.
`pg_control_checkpoint()` exposes the 20-field descriptor using selected durable
native facts. Eleven fields without persisted facts are NULL; legacy snapshots may
have additional NULLs. See [PHYSICAL-HA.md](PHYSICAL-HA.md) for remaining facts.
These tests check process discovery, start-time validation, direct startup, fast stop,
configuration precedence, SIGHUP and the pinned ConfigHandler's settings queries
through real psycopg2. The configuration subset supports `port`,
`listen_addresses`, `data_directory`, `checkpoint_timeout`, `max_wal_size`,
`max_slot_wal_keep_size`, `wal_keep_size`, `max_connections`, `max_wal_senders`,
`reserved_connections`, `superuser_reserved_connections`, `hot_standby` and the empty
`restore_command` default, with includes, auto.conf and CLI overrides.
See [PHYSICAL-HA.md](PHYSICAL-HA.md) for the native archive and restore settings.
SHOW, current_setting and typed pg_settings rows expose the actual installed values.
Unknown settings fail visibly; empty or multiple listen addresses are unsupported.
`hot_standby` is a postmaster Boolean, defaulting to on. When off during native
recovery, SQL and both replication startup modes receive FATAL 57P03 before
authentication or quota reservation; replay, receipt and control remain active.
Reload reports a changed value as pending restart and keeps the active setting.
After promotion, connections and writes are available even when it is off.
Run `PATRONI_PYTHON=/path/to/pinned-venv/bin/python3 ./t/hot-standby.sh`, with
optional `REFERENCE_POSTGRES` for the C wire comparison.
After startup packet parsing and before authentication success, independent
`max_connections` and `max_wal_senders` quotas limit SQL sessions and physical or
database replication sessions respectively. Defaults are 100 and 10. These are
postmaster settings: reload reports pending restart and keeps the installed caps
until restart. The reserved settings participate in startup validation, but the
native server currently authenticates SQL as superuser and does not implement
non-superuser reserved-slot policy. These quotas do not cap raw sockets or threads
before startup packets; C-style pre-authentication pooling and timeout remain open.
Run `PATRONI_PYTHON=/path/to/pinned-venv/bin/python3 ./t/backend-admission.sh`;
set `REFERENCE_POSTGRES` to also run the wire oracle against C.
Session startup `options` accept `application_name`, `statement_timeout` and dotted custom GUC
placeholders, including Patroni's defaults. Statement deadlines apply at safe
interrupt points and bounded lock waits, with independent budgets for statements
in one simple-query frame. RESET restores startup values; ordinary timeout
cancellation during blocked partial output is deferred as in C PostgreSQL.
Native defaults remain port 5433 and unlimited standard slot retention
(`max_slot_wal_keep_size = -1`). An explicit `--max-slot-wal-keep-bytes` or
`PG_MAX_SLOT_WAL_KEEP_BYTES` selects the native exact-byte cap; the standard cap
uses whole segments. Public physical slot create, advance and drop, the
21-column SRF and the 22 C view columns plus native `retained_wal_bytes` (23
columns total) are
implemented. The standard segment policy stops active owners and rechecks before
loss and recycling; the native exact-byte policy keeps its existing behavior.
`wal_keep_size` is a reloadable integer MB setting. SHOW uses human-readable
units and `-C` reports base MB. It retains whole segments independently of slots;
the standard slot policy accounts for that horizon before marking a slot lost.
Slots and private proof pins can still become lost at their native byte caps
even when `wal_keep_size` retains the files. Lost slots are not revived by reload.
Run `PATRONI_PYTHON=/path/to/pinned-venv/bin/python3 ./t/wal-keep.sh`; set
`REFERENCE_POSTGRES` to compare wire metadata with pinned C.
Named native physical streams can claim an existing public physical slot while
using a separate private proof pin. Actual validated positive flush feedback
updates the public slot; resume proof alone updates the private pin.
Startup stabilizes slot and private source-pin files and inventories before
restoring retention; a real power-cut recovery oracle remains open.
Physical slots carry across supported live and crash-recovered promotion after
inventory, identity and retained-prefix checks; logical slots and private source
pins retain their existing promotion restrictions.
Full generated Patroni
configurations, recovery parameters, session GUC catalog coverage and control
interfaces remain unfinished, as does C physical data compatibility; see
[the HA ledger](PHYSICAL-HA.md).

Physical replication connections support inspection with `IDENTIFY_SYSTEM`,
`TIMELINE_HISTORY` and `SHOW`. History parsing includes native ancestry-position
checks; it does not perform promotion or change the current timeline. Native
storage supports child timelines and promotion across crashes. Standard follow
configuration and rewind/rejoin remain unfinished.

Native follow starts an unnamed stream with `START_REPLICATION PHYSICAL <lsn>`
and options including `native_format 'pg_lisp_wal_9'` and exactly one private
`proof_pin`. The optional `SLOT <public>` form claims an existing public slot.
START without `proof_pin` also returns `0A000`; PREPARE, RELEASE and saved
control continue to use private pins. Format 8 adds compact transactional storage
resets; stored older WAL remains readable, but live peers must use the same format.
