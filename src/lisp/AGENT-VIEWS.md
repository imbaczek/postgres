# P30 · Scoped agent views

An operator can let two agents explain the same five requests without
giving either agent a database login or a Lisp prompt. The diagnostician
sees a caught exception and a cancelled wait. The tuner sees an index-only
scan fall back to the heap. A third role can check a standby independently.

**Start with one view on a closed pipe.** All server work is finished
before handoff. A reader can stall indefinitely without keeping a backend,
lock or helper busy. If a reader needs to choose between several views,
give it one short-lived socket to a separate helper. Both paths serve
frozen evidence. A new observation needs a new decision by the operator.

This is a Linux research prototype. It assumes a trusted operator, server
and publisher. The protocol limits what a descriptor can do. Running
untrusted programs next to the server requires a separate OS boundary.

## Run the demos

From `src/lisp`, use the [server prerequisites](README.md#requirements),
Linux `ss`, Python 3.10+ and psycopg 3. Set up the
[RAM test workspace](README.md#testing) with `./t/test-ramdisk.sh setup`
if needed. Leave Python assertions enabled.

```sh
./t/test-ramdisk.sh run python3 t/agent-views.py --demo
./t/test-ramdisk.sh run python3 t/agent-views.py --demo --isolated
```

The first command runs real readers, the SQL workload and a local
standby. The second runs the example reader programs under
[Bubblewrap](https://github.com/containers/bubblewrap) and
[prlimit](https://man7.org/linux/man-pages/man1/prlimit.1.html).
It requires the Ubuntu amd64 system Python layout and working
unprivileged user namespaces. We tested Bubblewrap 0.9.0. It fails if
the requested isolation or the evidence for it is unavailable.

To include a C PostgreSQL privilege comparison, replace `--demo` with
`--postgres-bin /path/to/pg/bin`. Client CI runs that comparison,
the descriptor handoff and helper checks. The namespace run is separate.

### Read the evidence

[The fixture](t/agent-views.py) marks five frontend dispatches on one
connection in a six-slot ring. Another connection raises a unique
violation. The target also executes work before and after the window.
Neither source of noise appears in the five rows.

| Dispatch | Diagnostician | Tuner · VM checks, heap requests, leaf reads |
| --- | --- | --- |
| 1 · Covering scan | No signal | 12, 0, 12 |
| 2 · Repeat after a neighboring update | No signal | 12, 12, 12 |
| 3 · Repeat after VACUUM | No signal | 12, 0, 12 |
| 4 · PL/pgSQL catches division by zero | Raised `division`, reported `none` | 0, 0, 0 |
| 5 · Block and cancel a writer | Raised and reported `cancel`, positive transaction wait | 0, 0, 0 |

One reader asks for `access` and `detach` outside its grant. The
other asks for `conditions` and `eval`. All four get
`{"error":"denied"}`. The operator then records a unique violation on
a different connection. A new grant sees it. Both previous readers
still see their own five rows. They can neither follow the recorder to
its new target nor modify the old evidence.

The standby example withholds a transaction's terminal WAL record. The
watcher sees `recovery, pending` and SQL cannot see the row. After
replay, a fresh grant reports `recovery, level` and SQL finds it.
The first grant still reports `pending`. Both grants lack any action
that could promote the standby.

## Decide who gets what

There is no role selection message. The operator authenticates a person
or workload outside the prototype, assigns a connection or a node,
chooses a role, and passes a single descriptor to the selected process.
Possession of that descriptor grants the corresponding read authority.
A role name inside a request, a SQL application name or a claimed PID
establishes no identity.

The projection omits process identity. A descriptor can still carry
[OS metadata](https://man7.org/linux/man-pages/man7/unix.7.html).
Do not depend on the publisher's OS identity remaining private.

| Role | Source in pg-lisp | Allowed surface and scope |
| --- | --- | --- |
| Observer | [P29 exporter](OBSERVABILITY.md#what-the-sql-measures) | Existing aggregate statistics for a trusted monitoring service. Keep the exporter's database credentials private. No P30 descriptor. |
| Diagnostician | `PG` flight recorder | `conditions` and `waits` over exactly one marked dispatch range. |
| Query tuner | `PG` flight recorder with optional index-only call counters | `cpu` and `access` over one range. No plan tree, statement text, EXPLAIN or planner switches. |
| HA watcher | `PG` physical recovery and receive state | `replay` for one node at one observation. No upstream identity, raw LSN or timeline. |
| Maintainer or debugger | Operator-owned [control REPL](backend/tcop/control.lisp) | A trusted human can arm and remove a recorder and publish evidence. This channel gives full Lisp authority. Never delegate it as a restricted role. |
| Administrator | Existing server and HA controls | Explicit operational decisions such as reload, cancel, configuration change or promotion stay outside this service. There is no admin grant. |

Only the three middle inspection roles have new wire commands. A socket
also answers `help` with its own role and view names. A pipe carries
just the selected view. Neither transport offers a catalog of targets.

### Why use another boundary

C PostgreSQL's [activity functions](../backend/utils/adt/pgstatfuncs.c)
check role membership and privileges when disclosing other sessions'
details. The [statement extension](../../contrib/pg_stat_statements/pg_stat_statements.c)
also protects query text and identifiers. The C comparison observes a
masked query, the full query after granting `pg_read_all_stats`, and a
masked query again after revocation. This is a useful
[monitoring privilege](https://www.postgresql.org/docs/current/predefined-roles.html)
with much broader reach than a five-dispatch question.
The existing [Lisp activity checks](backend/catalog/pg-stat-rows.lisp)
and [SQL admission](backend/libpq/auth-policy.lisp) are unchanged.

An agent allowed to evaluate arbitrary Lisp in the server shares the heap,
threads, global definitions, file descriptors and OS identity.
[Package locks](https://www.sbcl.org/manual/#Package-Locks) help catch
accidental edits. Binding [`*read-eval*`](https://www.lispworks.com/documentation/HyperSpec/Body/v_rd_eva.htm)
to NIL disables read-time evaluation through `#.`. Neither confines
arbitrary computation or protects an object handed to the caller.
Even inspecting an unfamiliar object with a generic printer can run
application code. [Asynchronous timeouts](https://www.sbcl.org/manual/#Asynchronous-Timeouts)
can interrupt code in the middle of changing shared state.

The agent never supplies a form, symbol, SQL expression, target, offset,
regular expression or callback. Its bytes never reach the server.
Run analysis in the reader's own process with copied data. A Lisp agent
can use its own packages, compiler and inspector there.

## Capture and deliver a view

The optional [`pg/agent-views` system](observability/agent-views.lisp)
uses the [P29 recorder](observability/flight-recorder.lisp). Loading
it does not install a wrapper. A normal `pg` boot loads neither system.
There is one recorder target per server. Agents can inspect copies in
parallel, even after the operator stops the recorder.

### In the operator's private REPL

Use the [private control socket](OBSERVABILITY.md#inspect-a-live-connection)
of a development instance you own. The REPL starts in package `PG`.
Reserve one SQL connection exclusively for this task and obtain its
backend PID on that connection. This example uses 12345. Never accept
the PID, recorder ID or any part of these forms from the reader.

```lisp
(asdf:load-system "pg/agent-views")
(defparameter *my-recorder*
  (start-flight-recorder 12345 :capacity 16 :count-calls :index-only))
(defparameter *my-window* (mark-agent-window *my-recorder* 12345 5))
(agent-window-p *my-window*)
```

Mark between requests. Proceed only after the check returns T. Run the
five intended dispatches on the reserved connection, then request the
approved projections. The example operator has authorized both roles.

**Cleanup starts when the recorder starts.** If the mark fails or the
workload is interrupted, run `(stop-flight-recorder *my-recorder*)`
and `(setf *my-window* nil)` immediately. Reconnect to the private REPL
if necessary. The following `unwind-protect` covers only capture.
For automated use, wrap the entire workload as the
[demo](t/agent-views.py) does with `obs.recording`.

```lisp
(unwind-protect
     (let ((diagnosis (agent-flight-view *my-window* :diagnostician))
           (tuning (agent-flight-view *my-window* :tuner)))
       (when (and diagnosis tuning)
         (write-line diagnosis)
         (write-line tuning)
         (values)))
  (stop-flight-recorder *my-recorder*)
  (setf *my-window* nil))
```

The operator receives JSON strings. Only the publisher sees them.
For a watcher, call `(agent-replay-view)` directly on the selected
node. It needs no recorder. The demo shows the whole lifecycle,
including cleanup if the workload fails.

A frontend dispatch is a protocol message. One extended-query execution
can produce several frames. A multi-statement simple query can produce
one. Mark 1 to 16 dispatches, bounded by the recorder's capacity. Keep
the connection assigned through capture. Handing a connection back to
a pool mid-window can mix work from different principals. The operator
must prevent that reuse.

* The mark holds the recorder identity, its next position, the requested
  count and a monotonic time. The recorder identifies the original SQL
  backend by weak reference. A recycled PID alone cannot match it.
* Capture takes the definition, backend registry and ring mutexes one
  at a time. It declines on contention or reentry. It preallocates
  space for at most 16 references and copies them under the ring lock.
  Published frames are immutable. Validation and JSON encoding happen
  outside that lock. The SQL publisher can briefly wait for the copy.
* A busy lock, an incomplete or overwritten selection, a dispatch
  already running at the mark, a closed recorder or a lost target can
  yield NIL. A start at the same clock tick also fails closed. On NIL
  publish nothing. A trusted operator may retry the **same** window
  briefly. Never silently substitute the latest frames.
* An already copied result can outlive a close. Stop prevents future
  capture. Discard local marks and projections when done.

### What gets through

`conditions` contains the last observed signal, the reported response
and a dispatch unwind flag. Only `division`, `unique` and `cancel` are
named. Missing states become `none` and every other code becomes
`other`. Even a SQLSTATE can be application supplied. `waits` has
relation and transaction-ID wait times in microseconds.

`cpu` contains thread CPU microseconds. `access` counts calls to
`index-only-page-visible-p`, `index-scan-heap-page` and
`btree-scan-current-values`. A heap request may hit a cache. These
calls need not cause physical I/O. Unavailable CPU or unarmed counters
become JSON `null`. A measured zero stays zero.

The [C WAL functions](../backend/access/transam/xlogfuncs.c) expose
receive and replay positions separately. Our watcher compares only
[local progress](backend/replication/physical-replay.lisp) on a matching
timeline. It samples the same state and receive objects twice and
checks the identities and scalar readings. A changing sample, a failed
recovery, a pending promotion or replay behind the required applied
frontier can suppress publication.

| `mode` | `comparison` | Meaning at the sample |
| --- | --- | --- |
| `primary` | `n/a` | No recovery state. This says nothing about write admission or leadership. |
| `recovery` | `pending` | The local receiver is ahead of local replay. |
| `recovery` | `level` | The two local positions agree. A disconnected standby can also be level. |
| `recovery` | `unknown` | Missing, inverted or incomparable positions. |

Two matching reads are observational evidence. They do not form an
atomic replication snapshot or establish freshness, quorum or failover
safety. Use the existing HA controls for those decisions.

The projections omit SQL, literals, error text, plan and relation names,
backend and user IDs, addresses, absolute times, raw WAL positions,
process-wide allocation and GC counts, and all Lisp object references.
Timings, cardinalities, access patterns and outcome labels still reveal
information. Anyone who can combine grants can correlate the rows.
Issue a single view when even the other columns of that role are
unnecessary.

### In a trusted publisher

The [publisher](observability/agent_views.py) independently checks the
expected role, exact row shape, enumerated labels, integer ranges and
optional fields. It rejects the whole snapshot on a mismatch. The
operator still owns provenance. Schema validation cannot prove which
backend produced valid-looking numbers.

Here `tuning` is the operator's tuner JSON string. This snippet runs
only the supplied [example reader](observability/agent_reader.py) from
`src/lisp`. The publisher keeps the process handle and passes one
descriptor as the reader's standard input.

```python
from pathlib import Path
import subprocess
import sys
from observability.agent_views import grant, single_view

reader = Path("observability/agent_reader.py").resolve()

def inspect_example(channel, *names):
    return subprocess.check_output(
        [sys.executable, "-I", "-S", "-B", reader, *names],
        stdin=channel, cwd="/", env={}, timeout=6, close_fds=True)

with single_view("tuner", tuning, "access") as channel:
    print(inspect_example(channel, "--once").decode())

with grant("tuner", tuning, seconds=10) as (channel, helper):
    print(inspect_example(channel, "0", "help", "cpu", "conditions").decode())
```

The last command gets the tuner menu, CPU rows and a denial. No
client-supplied role or target is parsed. The snippet runs a known
program. For untrusted code, separate the OS identities, control
filesystem and network access, and bound the whole process tree and
its output before issuing any descriptor.

## Isolation and budgets

| Resource | Enforced here | Limits of the guarantee |
| --- | --- | --- |
| Server | Operator chooses a fixed range. Readers cannot trigger a refresh or enqueue work in the server. | A trusted operator can still overuse the REPL. Active P29 wrappers, locks, heap pressure and GC are shared. |
| Publisher | Two simultaneous contexts per role across both delivery paths. Excess opens fail immediately. At most 2 KiB of input JSON per projection. | Local to one loaded publisher instance. A slot remains in use until its context exits, even after helper expiry. No identity service or global issuance rate limit. |
| Pipe | One read-only descriptor, at most 2 KiB and EOF. Writer closed before handoff. | No interactive selection, expiry or recall. The reader can keep a copy. |
| Socket | One [Unix sequenced-packet socket](https://man7.org/linux/man-pages/man7/unix.7.html) per grant. At most 16 requests including denials. Commands up to 16 bytes, replies up to 2 KiB. | Descriptor copies share the same quota and reply queue. Holders can transfer the descriptor unless isolated by the OS. |
| Helper | Fresh Python process. 1 CPU second, 64 MiB address space, no core dump or new descriptors while serving. Wall alarm defaults to 15 seconds, maximum 30. | These are [per-process limits](https://man7.org/linux/man-pages/man2/getrlimit.2.html). Address space differs from RSS. Setup starts before the alarm. This does not meter the reader, publisher, descendants or kernel buffers. |
| Example reader under `--isolated` | 1 CPU second, 64 MiB address space, no core, 6-second caller timeout. Separate IPC, mount, network, PID and UTS namespaces checked on each launch. | A demonstration profile for a fixed program. No seccomp policy, cgroup-wide enforcement or protection from shared host scheduling and side channels. |

The publisher writes up to 4 KiB of prebuilt replies to the helper's
private [bootstrap pipe](https://man7.org/linux/man-pages/man7/pipe.7.html).
A fresh interpreter runs with `-I -S -B`, an empty starting environment
and [explicit descriptor inheritance](https://docs.python.org/3/library/subprocess.html#subprocess.Popen).
Only the service socket passes through beyond the three standard streams.
The helper closes the bootstrap descriptor before signaling readiness.
It has the socket and two `/dev/null` streams. It does a literal byte
lookup on each nonempty packet. Oversized, malformed and unknown
commands all get the same denial. An empty packet ends the session.

The helper can block on a slow client until its alarm fires. Another
grant has its own process, socket and budget. Closing a grant terminates
and reaps its helper. Even a duplicate endpoint loses future service.
**Bytes already queued or read cannot be recalled.** In the stalled-reader
test, the client submits all 16 requests, peeks at the first response
and leaves the queue undrained until expiry. Both a sibling grant and
SQL make progress. The test then drains and counts the replies, proving
that some were sent and others were still outstanding.

The default demo uses known subprocesses under the operator's account.
That account can have access to server files and other processes
independently of the protocol. The optional [namespace profile](t/agent-views.py)
uses [Bubblewrap options](https://manpages.debian.org/bookworm/bubblewrap/bwrap.1.en.html)
to expose a read-only interpreter, libraries and the reader script.
It omits PGDATA, home directories, the control socket and procfs.
For a deployment, use separate service identities or stronger isolation,
deny descriptor transfer to unrelated workloads, bound combined CPU,
memory, processes and logs, and place the broker away from database CPUs.
A shared or privileged reader can bypass assumptions about containment.

## Measurements

We used Linux on a Core i7-12700K, SBCL 2.6.11.441 at `225bd19bd`,
Python 3.12.3, psycopg 3.2.9 and C PostgreSQL 20devel. Data directories
and caches were on tmpfs. Numbers below describe this host. Rates and
percentiles are medians of batch results unless indicated otherwise.

### Loading the system

A normal boot gains no polling thread, timer, request hook or server
socket. P30 changes one target lookup in the optional recorder and adds
a separate ASDF system. Tests check the original function objects by
identity before recording and after detach. Recording itself still has
[P29's costs](OBSERVABILITY.md#measurements).

We rotated four fresh backends over 20 trials. Each ran the same five
SQL workloads after 32 warmup operations per workload. Columns give
median server CPU in microseconds per operation. Ratios are medians of
**within-trial** ratios. Both Lisp modules were idle when loaded.

| Workload | Unloaded | P29 loaded | P30 loaded | C | P30 / unloaded | P30 / C |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| SELECT 17 | 61.0 | 61.2 | 66.5 | 23.2 | 1.083 | 2.80 |
| Prepared point | 166.8 | 165.3 | 170.6 | 56.2 | 1.003 | 3.00 |
| Covering range | 92.2 | 86.9 | 86.6 | 64.1 | 0.943 | 1.36 |
| Aggregate | 244.6 | 243.8 | 248.3 | 70.5 | 1.022 | 3.53 |
| Autocommit insert | 186.2 | 189.9 | 189.9 | 41.4 | 1.016 | 4.50 |

The interquartile range of the P30/unloaded ratio includes 1.0 for
each workload.
The largest median difference was in the first workload, where GC
accounted for 2.94 µs per operation with P30 loaded and zero at the
unloaded median. We repeated SELECT 17 on six fresh triples of Lisp
servers, rotating startup and batch order. Each server ran nine
1,500-query batches after warmup. Across the 48 paired batches after
the first round, the median CPU ratio was 0.966 versus unloaded and
1.006 versus P29. The initial slowdown did not persist. Timing alone
cannot establish zero overhead.

Aggregate and insert CPU already exceed 3× C with neither module
loaded. P30 changes no SQL execution path to address those gaps.

| Process | Ready MiB | Peak MiB | Growth MiB |
| --- | ---: | ---: | ---: |
| Lisp unloaded | 161.22 | 162.12 | 0.91 |
| Lisp with P29 | 161.17 | 163.29 | 2.08 |
| Lisp with P30 | 161.19 | 163.42 | 2.25 |
| C backend | 12.38 | 20.12 | 7.71 |

We reset each process's high-water mark at ready, before fixture setup
and optional loading, then sampled through the last workload. Growth
is the median of individual differences. C measures one backend. Lisp
measures the server process. Both exclude the publisher and readers.

### The price of a copy

The server projects a completed window 256 times per trial. CPU covers
the control thread. Allocations use the process-wide counter, so they
can include unrelated work. We divide total cost by successes and
record declines separately. All 25,600 captures in this stationary
test succeeded. The watcher measurement uses a primary.

| Role | Frames | Server CPU µs | Bytes allocated | Pipe µs | Socket ready ms | Socket read µs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Diagnostician | 1 | 0.62 | 639 | 16.8 | 12.02 | 28.2 |
| Diagnostician | 16 | 5.06 | 8,556 | 33.2 | 12.15 | 29.5 |
| Tuner | 1 | 0.56 | 384 | 16.8 | 11.93 | 28.5 |
| Tuner | 16 | 4.81 | 6,267 | 33.5 | 12.24 | 31.9 |
| Watcher | One node | 0.24 | 384 | 15.8 | 11.94 | 27.8 |

The transport columns start with a detached JSON string. Pipe time
covers validation, creation, writing, reading and closing in one
process, averaged over 128 repetitions. Socket setup includes launching
a fresh helper. Read time is the median of allowed round trips after
setup. Denials took 28–32 µs. Neither includes starting the reader
program. Helper CPU including exit was 12.3–12.7 ms per grant.
Ready RSS was about 11.18 MiB, with zero median high-water growth
through the penultimate reply. That sample does not bound exit-time RSS.

### The last reply

With the reader and helper sharing a single CPU, the last of 16 reads
could take milliseconds even though the helper had already sent its
reply. The reader waited to be scheduled during Python shutdown. We
moved JSON encoding into the publisher and removed the helper's need to
import JSON, threading and subprocess code directly. Once the service
socket has closed and there is no buffered output to flush, the child
uses [`os._exit`](https://docs.python.org/3/library/os.html#os._exit)
to skip interpreter cleanup.

We alternated the initial and final helper 100 times per role. Median
last-read time fell from 2.64–2.71 ms to 0.32–0.35 ms. Child CPU per
grant fell from 19.0–19.1 ms to 12.1–12.4 ms, and ready RSS from about
12.18 to 11.18 MiB. The watcher used a single row while the other two
roles used 16 frames. A separate trial changing only the exit path
accounted for most of the final-read improvement.

### When readers share CPUs

Four SQL clients each ran 1,500 operations per batch. Every 23rd query
sums a column. The others are prepared point lookups returning 127-byte
strings. We rotated ten placements over 20 trials. SQL and its driver
shared CPUs 4 and 6. The separate pool used CPUs 8 and 10.

The publisher processes renewed the same detached snapshots as fast
as possible, with 16 socket requests per helper. This is deliberate
overload. A reader cannot initiate renewal. Across the ten placements
the drivers issued 20,911 grants and completed 334,576 reads.

| SQL recorder | Readers | SQL queries/s | SQL p99 ms |
| --- | --- | ---: | ---: |
| Detached | None | 5,802 | 1.37 |
| Detached | Tuner sharing SQL CPUs | 4,490 | 4.55 |
| Detached | Both sharing SQL CPUs | 3,048 | 6.73 |
| Detached | Both in a separate pool | 5,655 | 1.45 |
| Recording one client | None | 5,666 | 1.41 |
| Recording one client | Both sharing SQL CPUs | 2,889 | 6.86 |
| Recording one client | Both in a separate pool | 5,479 | 1.52 |

With the recorder detached, the paired median p99 ratio for two
readers was 4.97× sharing SQL CPUs and 1.07× using a separate pool.
Server allocation stayed near 21.3 KiB per query in all three cases.
The CPU placement mattered despite complete separation of the data.

A separate pool can still let readers delay one another. On that
pair, tuner p99 rose from 112 µs alone to 451 µs with a diagnostician.
With each reader and its helper pinned together on a single dedicated
CPU, tuner p99 was 437 µs alone and 450 µs with both active. The latter
placement reduced sensitivity to a peer at a higher solo cost.
These round trips exclude process startup. The renewal drivers time
whole grants, including any last grant that finishes after the SQL batch.

The holdout used CPUs 2, 8, 12 and 16 and shortened each batch to 875
operations per client. Over ten trials, SQL p99 was 1.37 ms alone,
6.74 ms sharing with both readers and 1.54 ms with a separate pool.
Tuner p99 in that pool rose from 105 to 448 µs with the second reader.
This tests placement and batch size on the same machine and query mix.

### When the operator keeps polling

A different experiment measured live capture. With a recorder on one
client, the operator marked and filled a 16-frame window. SQL kept
publishing into the same 1,024-slot ring. We limited each client to
180 queries per batch so the original window stayed available.
A publisher thread in the SQL driver repeatedly issued a one-way pipe
and checked its contents. It either revisited the control REPL for
the same window on every attempt or reused a detached copy.

| Mode | Observed attempts/s | SQL queries/s | SQL p99 ms | Server KiB/query |
| --- | ---: | ---: | ---: | ---: |
| Record only | — | 5,546 | 1.41 | 22.6 |
| Live, target 100 Hz | 101 | 5,307 | 1.89 | 27.2 |
| Live, target 1,000 Hz | 692 | 3,901 | 2.93 | 68.4 |
| Cached, target 1,000 Hz | 836 | 5,129 | 1.69 | 22.6 |

The operator started before the SQL barrier and stopped after the
last server counters. One of 2,616 attempts at the higher live rate
declined. This includes control connections and evaluation. It does
not measure marking new windows. The cached case still competes
for the test driver's interpreter and CPUs. **Capture once and reuse
the copy** when several reads answer the same question.

## Reproduce the checks

```sh
./t/test-ramdisk.sh run ./t/compile.sh
./t/test-ramdisk.sh run ./t/run-unit-tests.sh
./t/test-ramdisk.sh run python3 t/agent-views.py --postgres-bin /path/to/pg/bin --isolated
./t/test-ramdisk.sh run taskset -c 4,6,8,10 python3 t/agent-view-performance.py \
    --split-cpus --samples 20 --iterations 1500 --postgres-bin /path/to/pg/bin
./t/test-ramdisk.sh run taskset -c 2,8,12,16 python3 t/agent-view-performance.py \
    --split-cpus --samples 10 --iterations 875
```

Choose four available CPUs on different physical cores. The
[benchmark](t/agent-view-performance.py) puts the server and SQL driver
on the first pair and rotates reader placement. Omit `--split-cpus` to
use the caller's affinity. Omit `--postgres-bin` to skip the fresh-server
SQL comparison. Keep the JSON lines for individual trials, observed
rates, work counts and declines.

The [Rove and cl-spec checks](t/rove/agent-views-tests.lisp) cover
ring wrap, overrun and capacity, identity changes, capture during a
dispatch, lock contention and reentry, omitted fields, mutation of a
returned string and inconsistent recovery samples. The live checks add
a real cancelled lock wait, two concurrent reader processes, descriptor
and resource inspection, invalid requests, role saturation, revocation,
expiry and physical replay.

## Where to go next

1. **Bind publication to a job.** Have a connection owner reserve one
   task, observe dispatch boundaries and close the window before releasing
   the connection. Audit issuance, scope, expiry, declines and volume
   outside the agent. Store no raw SQL or sample contents in that log.
2. **Make planner evidence useful without a plan dump.** Start with a
   small set of node kinds and bucketed estimate errors. Measure the
   information revealed by repeated samples before adding more detail.
   Keep arbitrary SQL and plan mutation out of the reader.
3. **Measure a supervised publisher.** Coalesce requests for the same
   evidence, enforce per-principal and global budgets, and compare
   throttling with CPU placement on held-out workloads. Drop excess
   observations before adding work to the server.
4. **Keep actions separate.** A proposed intervention should name a
   single operation, an object identity and observed preconditions.
   Require independent approval, recheck those preconditions at execution
   and record the outcome. A read grant must never confer the right to
   authorize that proposal.
