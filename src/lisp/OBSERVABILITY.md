# P29 · Observing pg-lisp

Use the SQL exporter for trends and the flight recorder when you need to
explain one connection. The exporter needs no control socket. On a
server with a private REPL already enabled, you can attach and remove
the recorder while the connection stays open, even with statement
tracking disabled.

Three results are worth trying to reproduce.

* A statement store that is half empty can already be evicting entries.
  Show the [fullest shard](#what-the-sql-measures) alongside total occupancy.
* A handled database error can be invisible on the wire. Recording the
  [condition and the response](#four-things-the-demos-reveal) separately
  distinguishes a caught exception from a client error.
* Inserting the same 256 integers advanced native WAL by 4.26 MB in
  autocommit and 25 kB in one transaction. The [commit probe](#following-an-expensive-write)
  shows where the time and bytes went.

See [measurements](#measurements) for overhead with recording off,
while recording and under concurrent scrapes.
To share a small part of a recording with another process, see
[scoped agent views](AGENT-VIEWS.md).

## Run the demos

Run from `src/lisp` with the [server prerequisites](README.md#requirements),
Linux `ss`, Python 3.10+ and psycopg 3. We used `psycopg[binary]==3.2.9`.
The commands below use the project's [RAM test workspace](README.md#testing).
Set it up once with `./t/test-ramdisk.sh setup` if needed.

```sh
./t/test-ramdisk.sh run python3 t/observability.py --demo
./t/test-ramdisk.sh run python3 t/observability.py --demo 180
```

The first command starts a disposable pg-lisp instance, runs the live probes,
checks an HTTP scrape and receives the StatsD packets on a temporary UDP
port. It prints the traces and tears everything down. No monitoring service
is required. The second keeps `http://127.0.0.1:9188/metrics` live for three
minutes after the probes. It varies the statement shapes, generates contention
and cancels a waiting writer. It deliberately limits the statement store to
32 entries so you can see evictions.

To see the dashboard, start Prometheus in a second terminal.

```sh
./t/test-ramdisk.sh run sh -ec '
  exec prometheus --config.file=observability/prometheus.yml \
    --web.listen-address=127.0.0.1:9090 --storage.tsdb.path="$TMPDIR/prometheus"'
```

Add `http://127.0.0.1:9090` as a local Grafana data source.
[Import](https://grafana.com/docs/grafana/latest/dashboards/build-dashboards/import-dashboards/)
[dashboard.json](observability/dashboard.json), choose the source and
instance, and select the last two minutes. Keep the job name `pg-lisp`.
The example polls every 10 seconds. For a short demo, a 1-second interval
and a 900 ms scrape timeout make the four-second waits easier to see.
Set the Grafana data source interval to match.

We ran the full demo with Prometheus 2.45.3, StatsD 0.9.0 and Grafana
12.4.18. We checked the 42 samples on the tracked primary against a real
StatsD receiver and ran all 19 dashboard queries. The health panels
distinguished full collection, pressure only, failed SQL and an offline
exporter. In one snapshot the store had 20 of 32 entries and 142 evictions.
The busiest shard was full.

We also scraped a primary and a standby together. With the terminal
record withheld, the dashboard query showed 16,500 bytes awaiting
replay and a reader could not see the new row. After replaying the
terminal record the gap fell to zero and the row was visible.

## Export from a running server

```sh
export PGHOST=127.0.0.1 PGPORT=5439 PGUSER=postgres PGDATABASE=postgres
python3 observability/exporter.py
python3 observability/exporter.py --serve 9188
```

The first invocation prints a [Prometheus text snapshot](https://prometheus.io/docs/instrumenting/exposition_formats/).
The second serves `GET /metrics` on IPv4 loopback. For a large statement
store, add `--pressure-only` to skip the scan of retained statements. It
keeps activity, WAL, runtime and occupancy metrics. The dashboard shows
**Off**, **Pressure** or **Full**. For a local StatsD listener, use
`python3 observability/exporter.py --statsd 8125 --interval 10`. Omit
`--interval` to send once.

* The [exporter](observability/exporter.py) uses the operator's libpq
  settings. Use a trusted local server and the local `postgres` account.
  Disabling statement tracking in the sampling session requires superuser
  rights. The HTTP request cannot supply a connection string or query.
  The listener has no authentication. Keep the demo local.
* One scrape opens one autocommit connection. It sets
  `pg_stat_statements.track` to `none` before reading the views and excludes
  itself from session counts. Its CPU and allocations still contribute to
  the SBCL process metrics. A second collector can see the first connection.
  All labels come from a fixed set of states and wait classes. There are no
  user, query, PID or relation labels.
* The collector allows one SQL read at a time. It sets a three-second
  connect timeout and a two-second statement timeout for the queries
  after setup. A six-second deadline covers the whole read, including
  setup. A late read can continue in libpq. Until it exits, subsequent
  scrapes fail promptly. Late results are discarded. On failure HTTP still
  serves `pg_lisp_up 0` and the duration. Prometheus's own `up` measures
  whether it could scrape the exporter. A one-shot command exits nonzero.
* [StatsD gauges](https://github.com/statsd/statsd/blob/master/docs/metric_types.md)
  carry absolute samples, including for cumulative measurements. For example,
  `pg_lisp_active_sessions{wait="lock"}` becomes `pg_lisp.active_sessions.lock`.
  UDP can lose packets and old gauges can outlive a sample. Check
  `pg_lisp.up`, `pg_lisp.last_success_timestamp_seconds`, the server role and
  `pg_lisp.statement_totals_collected` before interpreting conditional data.

### What the SQL measures

```sql
SELECT state, wait_event_type, wait_event, count(*)
FROM pg_catalog.pg_stat_activity GROUP BY 1, 2, 3;

SELECT shard, entries, capacity, text_bytes, text_budget, evictions
FROM pg_catalog.pg_lisp_stat_statement_pressure ORDER BY shard;

SELECT sum(calls), sum(rows), sum(execution_errors), sum(execution_cancellations),
       sum(wal_records), sum(wal_bytes)
FROM pg_catalog.pg_lisp_stat_statement_shards;
```

The two new [catalog views](backend/catalog/pg-stat-rows.lisp) use the
`pg_stat_activity` privilege check for superusers and inherited
`pg_read_all_stats`. They return no rows when statement tracking is disabled
at startup. Enable it with `-c pg_stat_statements.enabled=on`. The existing
`pg_lisp_runtime_stats`, activity and WAL readings work either way.

| Source | Interpretation |
| --- | --- |
| `pg_lisp_stat_statement_pressure` | One row per FIFO shard. Occupancy includes nested work. Text bytes are the store's conservative four bytes per character. Each eviction removes one entry. |
| `pg_lisp_stat_statement_shards` | The same fields plus execution totals for retained top-level statements. Calls count successful executions. Errors and cancellations have separate counts. Read the original detail views to identify individual queries. |
| `pg_stat_activity` | Other sessions by state and active sessions by wait class. A thread with no published wait can still be off CPU. |
| `pg_lisp_runtime_stats` | Process-wide allocation and GC CPU counters, plus dynamic space usage. A read does not force GC. Heap usage differs from RSS. |
| WAL functions | Primary insert position and insert-to-flush gap, or standby replay position and the gap from [receiver flush](backend/replication/physical-replay.lisp) to replay when known. Gaps are in bytes. Positions include padding and are sampled separately. |

The full view walks the live FIFO under **one shard mutex at a time**.
A shard is internally consistent. A reset or another completion can fall
between shards. Filters, projections and `LIMIT` still materialize the full
view. The pressure view reads only the shard headers. Neither view changes
the [statement completion path](backend/utils/query-observation.lisp).

Use `rate()` on `pg_lisp_allocated_bytes_total` and
`pg_lisp_gc_cpu_seconds_total`. Retained work can fall on eviction or reset,
so treat it as a gauge. The dashboard estimates WAL movement from the
slope of the LSN, clamping negative slopes to zero. It cannot detect
timeline changes. Interpret the slope only within a single timeline.
A segment switch can produce a spike. C PostgreSQL's [WAL counters](../backend/utils/activity/pgstat_wal.c)
measure different quantities. Its [statement extension](../../contrib/pg_stat_statements/pg_stat_statements.c)
also counts deallocation sweeps, each of which can remove many entries.
The native shard views count individual evictions and leave the existing
`pg_stat_statements_info` interface alone.

## Inspect a live connection

Use the [private control REPL](README.md#hot-reload-and-control-repl)
on an instance you own. It evaluates arbitrary Lisp. Keep it off otherwise.
The Unix socket and its server-owned parent must have mode `0700`.
Obtain the target's **SQL backend PID** from `SELECT pg_backend_pid()`
on that connection. Keep the connection open. The example uses PID 12345
and assumes the returned recorder ID was 1.

```lisp
(asdf:load-system "pg/observe")
(start-flight-recorder 12345 :capacity 64 :stop-on "57014")
(flight-recorder-snapshot :id 1 :limit 0)
(print-flight-snapshot (flight-recorder-snapshot :id 1 :limit 8))
(stop-flight-recorder 1)
```

The control REPL starts in package `PG`. Run the workload between start and
snapshot. Pass the actual recorder ID to guard against a stale session.
**Always stop**, including after a freeze or disconnect. A freeze preserves
the evidence and leaves the wrappers installed until you stop. If you lose
the ID, `(flight-recorder-snapshot :limit 0)` returns the current header.

For example, the first timeline in the demo includes these columns.
`raised` is the last observed signal in a frame. `sent` is what the
response writer completed.

```text
#   msg    WAL B  commit B   raised   sent    DDL restart
1   Q          0         0    22012      -    -
2   Q          0         0    42P07  42P07    available
3   Q      16636     16636        -      -    -
4   Q          0         0    22012  22012    -
```

The [optional system](observability/flight-recorder.lisp) advises a small
set of named functions using SBCL's internal `sb-int:encapsulate` API.
It installs dispatch last. The target must be an admitted SQL backend.
A weak reference and thread identity check prevent a reused PID from
inheriting the capture. Only that thread binds the current frame and
sample storage. The function wrappers are global while attached, so
other connections still pay a dispatch cost. There is one recorder per
server. This is a Linux SBCL experiment and depends on internal APIs.

The unit is **one frontend protocol frame**.
A simple query is `Q`. A parameterized execution might contribute
`P B D E S` for Parse, Bind, Describe, Execute and Sync. A frame appears
only after dispatch cleanup. A waiting query can already be visible in
`pg_stat_activity` while the ring is empty. Even ReadyForQuery can reach
a client just before publication. Poll the header if exact ordering matters.

The ring holds 1–1,024 completed frames. Snapshots copy out the newest
suffix in chronological order. They contain no SQL text, arguments, error
messages, condition objects or restart objects. Stop closes publication,
drops the ring and removes only the wrappers this recorder installed.
A pending call can finish but cannot append to a new recorder.
A reload can replace the functions underneath the wrappers. Stopping
then exposes the replacements. The usual layout-change restart rule
still applies.

### Four things the demos reveal

1. **A raised error can be handled.** The recorder uses
   [HANDLER-BIND](https://www.lispworks.com/documentation/HyperSpec/Body/m_handle.htm)
   around `ereport` and `ereport-fatal` to see a database condition before
   an enclosing PL/pgSQL handler catches it. The demo's handled division
   by zero raises `22012` without sending an error. A later uncaught
   division by zero reports `22012` and freezes the ring. A duplicate
   table error also shows the partition DDL restart was available.
   [FIND-RESTART](https://www.lispworks.com/documentation/HyperSpec/Body/f_find_r.htm)
   checks availability only. The probe never invokes it. `:signals`
   counts observed signals, `:last-signal` records the last SQLSTATE and
   `:reported` records a completed in-dispatch ErrorResponse. Fatal errors
   can unwind to the connection loop and be sent outside this scope.
2. **Waiting and running look different.** In one canceled update the
   frame took 2,734 µs elapsed, including 2,380 µs waiting on a transaction
   ID and only 354 µs of thread CPU. The same schedule with a table lock
   moves the wait to `:relation-wait-us`. The two servers agreed on the
   wait classes, cancellation SQLSTATE and surviving row.
3. **WAL work can belong to a later frame.** In one run an explicit
   `INSERT` recorded zero WAL bytes and the following `COMMIT` recorded
   16,668. An autocommit insert recorded 16,636 in its own frame.
   `:commit-wal-bytes` is part of the frame total. Commit calls include
   read-only work and exits that unwind. A count alone cannot establish
   durability. The bytes describe native storage events.
4. **An untouched row can need heap visibility work.** Attach with
   `:resources nil :count-calls :index-only`. The demo reads the same
   12 keys before an update of a neighboring key, after it, and after
   `VACUUM`. It counts calls on the original connection and runs a separate
   `EXPLAIN ANALYZE` as a check. No arguments or return values are recorded.

| Probe or check | Initially | After UPDATE | After VACUUM |
| --- | ---: | ---: | ---: |
| `index-only-page-visible-p` | 12 | 12 | 12 |
| `index-scan-heap-page` | 0 | 12 | 0 |
| `btree-scan-current-values` | 12 | 12 | 12 |
| C and Lisp `Heap Fetches` | 0 | 12 | 0 |

One update cleared the all-visible bit for the shared page. The 12 heap
requests can reuse a pinned page. They do not imply 12 disk reads.
The [Lisp executor](backend/executor/exec_index_only.lisp) still returned
values from the leaf. Compare [PostgreSQL's visibility check](../backend/access/heap/heapam_indexscan.c).
The probe counts calls through global definitions. Inlined calls are
invisible, and these counts are for the whole frame, across any plan nodes.

Detailed mode binds the existing [lock and storage counters](backend/utils/lwlock.lisp)
and retains totals instead of copying histograms. An existing observer
wins and the frame reports `:resources :busy`. Frame, relation and XID
durations use a monotonic clock. CPU uses the current thread's CPU clock.
Mutex samples use the existing internal clock, which can miss short waits
on some SBCL builds. Allocation and GC deltas cover the whole process
during the frame and can include other connections. Use `:resources nil`
to skip these measurements.

## Reproduce the checks

Set `PG_C_BINDIR` to the bin directory of a build of this PostgreSQL tree.

```sh
./t/test-ramdisk.sh run python3 t/observability.py --postgres-bin "$PG_C_BINDIR" --reload
./t/test-ramdisk.sh run python3 t/observability-performance.py --postgres-bin "$PG_C_BINDIR"
```

[The wire checks](t/observability.py) compare both lock waits and the
index-only schedule with C. They also cover handled conditions, trigger
freeze, partial hook installation, concurrent detach, a disconnected
target, a foreign wrapper, statement reset, collector failure and a
standby with the final WAL record withheld. Replay closes the gap and
makes the row visible. The client workflow runs these checks without
`--reload`. The extra local step rebuilds `pg` under all nine live probes
and checks that stopping exposes the new definitions.
[Unit tests](t/rove/observability-tests.lisp) include generated cases for
retained totals and chronological ring snapshots.

[The benchmark](t/observability-performance.py) emits JSON lines. Select
`--suite recorder`, `scrape`, `clients`, `commits`, `publication` or `footprint`
to isolate a run. The two write suites use the same SQL. `commits` records
attribution and `publication` measures server CPU and elapsed time with
the probes off. Both accept `--order shuffled` to move existing leaf entries.
The clients suite accepts repeated `--entries N` and `--pollers N`. Its
defaults are 4,096 and 65,536 entries with one poller. The million-entry
stress run below used an SBCL build with 16 GiB of dynamic space. Seeding
that many entries exhausted a separate 1 GiB image. Use the smaller defaults
on that build.

The benchmark runs used these options in addition to `--postgres-bin`.
Each row is a separate invocation. The comparisons with P28, catalog
switches, deliberate mutex stall and record-level WAL trace were separate
experiments on disposable servers.

| Suite | Options |
| --- | --- |
| `recorder` | `--samples 11 --iterations 2000` |
| `commits` | `--samples 7` |
| `footprint` | `--samples 5 --iterations 7000` |
| `scrape` | `--samples 9 --reads 40` |
| `clients` | `--samples 7 --iterations 1800 --entries 4096 --entries 65536 --entries 1048576` |
| `clients` | `--samples 7 --iterations 1800 --entries 4096 --entries 1048576 --pollers 2` |

## Measurements

We used Linux x86-64 on an i7-12700K, SBCL 2.6.11.441 (225bd19bd),
PostgreSQL 20devel, local TCP and RAM-backed data directories. Single
client runs used one logical CPU. Concurrent runs used four. Treat the
numbers as estimates for this setup.

### When collection is off

The exporter runs in a separate process. With no exporter, no statement
tracking and no recorder, this work adds no sampling thread, timer,
network traffic or extra branch on dispatch. The `pg` system defines two more
virtual relations. Only explicitly loading `pg/observe` loads the probe
code. Loading alone installs no wrappers. The tests compare the function
objects before loading and after detaching by identity.

A single comparison with P28 (`915f8c730ea`) suggested 6–11% extra CPU.
We repeated it across six fresh sets of five servers, rotating startup
and workload order and including two unmodified P28 servers. Each cell
is the median of within-set CPU ratios over five timed batches per
process, relative to the mean of the two P28 batch medians. The last
column compares P28 directly with its duplicate.

| Workload | P29 unloaded | Loaded, idle | Detached | P28 B/A |
| --- | ---: | ---: | ---: | ---: |
| Simple | 1.067 | 1.023 | 1.064 | 1.037 |
| Point | 0.993 | 0.998 | 1.010 | 1.059 |
| Covered | 1.043 | 0.989 | 0.997 | 1.055 |
| Aggregate | 1.018 | 1.008 | 1.018 | 1.028 |
| Insert | 1.020 | 1.010 | 1.034 | 1.030 |

To isolate the catalog change, we alternated the 47- and 49-descriptor
lists and their name/OID indexes on one warmed connection. We checked the
visible catalog between batches and ran 12 pairs each before loading,
after loading and after detaching. We repeated the run in a fresh process
with the opposite starting order. Across 72 pairs per workload, median
CPU differences ranged from −1.28% to +0.17% and median allocation
differences from −10 to +2.3 bytes per operation. All five interquartile
ranges for CPU included zero. Independent processes varied by several
percent even with the same source. The tests establish that no hooks
remain installed. The timing evidence cannot rule out small costs.

### While recording

One warmed connection ran five workloads. Numbers are median server CPU
µs per operation from 11 rotating batches. Each batch did 2,000 simple
queries, 2,000 point lookups, 1,000 ranges, 500 aggregates and 333 inserts.
The C measurement covers the connection backend. The Lisp measurement
covers persistent server threads.
`Other` means a detailed recorder targeted a different, idle connection.
`Minimal` disables the detailed resources. `Counted` adds the index-only
call counters to minimal mode. Use the detached column as the adjacent
control for these interventions.

| Workload | C | Detached | Other | Minimal | Detailed | Counted |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Simple `SELECT 17` | 23.2 | 67.2 | 67.4 | 69.3 | 72.4 | 69.9 |
| Prepared point lookup | 58.7 | 172.4 | 173.4 | 175.8 | 186.2 | 177.1 |
| Covered 12-key range | 66.6 | 93.9 | 92.4 | 93.7 | 99.4 | 94.7 |
| Sum over 1,024 rows | 72.8 | 249.4 | 248.8 | 250.8 | 257.3 | 278.1 |
| Autocommit indexed insert | 39.5 | 190.7 | 192.0 | 189.9 | 204.0 | 197.1 |

Detailed mode added 3–8% server CPU in this run. Its extra allocation
was about 410 bytes per simple query and 2,074 bytes per prepared lookup.
A prepared execution spans several frames. Median GC CPU for the point
lookup went from 1.23 to 1.41 µs. Call counting was most costly on the
aggregate. Treat it as a short diagnostic intervention. The aggregate and
indexed insert already exceeded 3× C with the probes detached. The recorder
does not address those execution costs.

### Memory from ready

Each of five runs per mode used a fresh process. The driver reset the
Linux high-water mark at readiness, loaded 1,024 rows, then ran 7,000
queries. Every 23rd query was an aggregate and the rest were prepared
lookups. The detailed ring filled
all 1,024 slots. These are separate medians in MiB.

| Process | Ready | Peak | Growth |
| --- | ---: | ---: | ---: |
| C connection backend | 12.30 | 18.71 | 6.46 |
| Lisp server, unloaded | 161.20 | 161.68 | 0.51 |
| Loaded, idle | 161.15 | 163.34 | 2.18 |
| Detailed recorder | 161.20 | 163.87 | 2.66 |

One early version left the ring reachable from a stopped recorder.
`sb-ext:search-roots` traced it to an idle backend stack. The next SQL
command cleared the reference. Detach now drops the ring and scratch
array under the publication mutex. A weak-pointer check confirmed that
a full GC could reclaim the ring while the session stayed idle. The
diagnostic GCs ran after measuring peak RSS.

### Cost of reading statements

The exporter needs totals, so the SQL alternative is to aggregate
`pg_stat_statements(false)` and `pg_stat_statements_resources`. With
4,096 retained top-level entries, the full shard query took **189 µs** of server CPU,
down from **9.01 ms**. Allocation fell from 8.89 MB to 53 kB.
The store was seeded through the normal update routine with distinct
synthetic keys, avoiding the merging of SQL literals.

| Read | 16 entries | 256 entries | 4,096 entries | Bytes allocated at 4,096 |
| --- | ---: | ---: | ---: | ---: |
| Aggregate two detail views | 470 µs | 951 µs | 9,011 µs | 8,893,144 |
| Full shard view | 127 µs | 130 µs | 189 µs | 53,131 |
| Pressure view | 98 µs | 98 µs | 97 µs | 26,169 |
| Full exporter SQL sequence | 678 µs | 691 µs | 768 µs | 120,480 |

These are medians of nine batches of 40 reads over an open connection.
They exclude connection setup, Python formatting and transport to a
monitoring service. The detail case includes about 742 µs of GC CPU
per read at 4,096 entries. The other three medians were zero at the
measurement resolution.

### Interference with other connections

Four SQL clients ran prepared 127-byte text lookups and an aggregate
every 23rd query. Each independent exporter polled every **100 ms**, 100
times the example frequency. The table gives median client p99 latency
in milliseconds from seven rotating batches of 7,200 requests each. The
baseline kept statement tracking on and did no polling.

| Seed entries | Pollers | Baseline | Full | Pressure only |
| ---: | ---: | ---: | ---: | ---: |
| 4,096 | 1 | 1.48 | 1.54 | 1.54 |
| 65,536 | 1 | 1.49 | 1.55 | 1.55 |
| 1,048,576 | 1 | 1.48 | 1.80 | 1.51 |
| 4,096 | 2 | 1.54 | 1.62 | 1.61 |
| 1,048,576 | 2 | 1.51 | 2.79 | 1.63 |

With two pollers at the largest size, full scans raised p99.9 from
2.99 to 5.55 ms and server CPU from 269 to 380 µs per client request.
Pressure-only measured 3.08 ms and 277 µs. A statement completion needs
the same mutex as the reader of its shard. Use one collector, share its
results through Prometheus, and start with `--pressure-only` for a very
large store. These are stress measurements. They do not predict the cost
of a 10-second polling interval.

We also held a shard mutex on a disposable instance past the collector's
deadline. The HTTP response reported failure after 6.00 s. A second
request failed in about 1 ms. The one-shot command exited in 6.11 s
including interpreter startup, before the lock was released. The next
fresh scrape succeeded after release.

### Following an expensive write

These are the original P29 measurements. The [P32 follow-up](BENCHMARKING.md#p32-promotion-and-commit-wal)
traces the page records, changes how they are written and repeats the experiment.

Why is that insert expensive? The commit probe can disambiguate statement
work from transaction publication. We created a fresh table with a primary
key, seeded 32 rows, then sent the same 256 single-row inserts with and
without an enclosing transaction. Both runs ended at 288 rows. The recorder
saw 256 commits or one, respectively. These are median changes in the WAL
insert position in bytes from seven runs per cell.

| Key | C autocommit | Lisp autocommit | C grouped | Lisp grouped |
| --- | ---: | ---: | ---: | ---: |
| `int4` | 43,152 | 4,258,816 | 32,904 | 24,852 |
| `int8` | 43,128 | 4,258,816 | 32,904 | 24,852 |
| `uuid` | 47,248 | 4,283,464 | 37,024 | 49,500 |
| ASCII `varchar(127)` | 123,328 | 4,352,148 | 113,104 | 115,228 |

The fraction of summed frame time inside `commit-transaction` fell from
44.6–45.2% to 0.8–1.1% across the four types. This measures time inside
the server with the probes on. It excludes the round trips between frames.

[Native commit](backend/access/transam/xact-lifecycle.lisp) publishes
private page changes. C logs the [heap insertion](../backend/access/heap/heapam.c)
and [B-tree insertion](../backend/access/nbtree/nbtinsert.c) as operations.
The largest difference here was the cost of publishing the same few pages
repeatedly. Grouping changes transaction semantics. [Compact INSERT records](backend/storage/wal-insert-publication.lisp)
now reduce that cost while keeping all 256 autocommit boundaries.

The three byte counts answer different questions. [Storage events](backend/storage/wal-output.lisp)
charge record lengths. The commit wrapper charges the part recorded within
its dynamic extent. The LSN also includes segment padding. In one batch it
advanced 11,901 bytes beyond the sum of recorded bytes.

We saw up to 72 bytes outside commit. To find out why, we temporarily
wrapped `wal-append-record` on a private server and tallied the record
type and change in the frame's WAL counter. Of 640 integer inserts, only
number 635 crossed the next [XID reservation](backend/access/transam/xid-reservation.lisp)
boundary. The extra bytes were a 32-byte batch header and a 40-byte
reservation record. Of the 640 page records, 639 were 16,468 bytes each
and one was 41,116 bytes. We removed this extra probe after the experiment.
The shipped recorder never wraps the WAL writer.

## Where to go next

* **Trigger on cost.** A wait budget or a burst of commit WAL could freeze
  the prehistory of an outlier. Reserve a few slots after the trigger to
  capture a rollback or the next Sync. Keep the decision local to the SQL
  thread and the event format bounded.
* **Count one more path at a time.** Use the index-only example as a model
  for a bitmap recheck or a GIN posting descent. Compare each probe with an
  independent plan or storage check. Track the cost on unrelated connections
  before adding any probe to the default set.
* **Make continuous monitoring cheaper.** Give an exporter a way to opt
  out of its own accounting without requiring a superuser. If operators
  need rates over evictions, test monotone completion counters with an
  explicit reset epoch. Compare their writer cost with read-time reduction,
  including skew, selective resets and more than one poller.
* **Check allocation attribution.** The current process-wide delta cannot
  separate simultaneous writers. Compare a short, operator-triggered SBCL
  allocation profile with an isolated control, then repeat under contention
  before exposing any per-backend byte estimate.
