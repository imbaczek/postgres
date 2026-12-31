# P33 paired measurements

[Backend guide](MODULES.md) · [Benchmark conventions](BENCHMARKING.md) · [Test setup](README.md#testing)

The comparison starts at P32 `0af5451b630`. The P33 source revision is
`021133668a3`. Later documentation changes do not affect the binaries.
The workload trials used SBCL `2.6.11.441.riscv-qemu-uarch-detect.1-225bd19bd`
and a separate C PostgreSQL 20devel build at `2b303f726d2` on Linux.
Each checkout had its own cache, data directories and logs on tmpfs.
Crash tests cover process termination and restart on tmpfs. They do
not establish power-loss durability on a storage device.

## What moved

| Backend measure | P32 | P33 |
| --- | ---: | ---: |
| Lisp source files | 557 | 915 |
| Source lines including comments | 211,592 | 212,466 |
| Files over 1,000 lines | 36 | 0 |
| Largest file | 5,172 | 972 |
| `exec_cursor.lisp` | 5,172 | 280 |
| `gram.lisp` | 4,489 | 200 |
| `btree.lisp` | 3,330 | 474 |
| `exec_scan_paths.lisp` | 1,854 | 264 |
| `exec_table_index.lisp` | 1,397 | 404 |
| `exec_plan_cost.lisp` | 1,390 | 325 |

The smaller files are entry points into a larger set of modules. Total
backend source grew by 0.4%. An SBCL reader comparison of changed backend
files found 9,005 identical top-level forms. Of those, 4,566 moved to
another file. The comparison excludes package directives and ignores comments.
It checks moves, but cannot establish execution order, macro expansion
or behavior on its own.

## Release comparison

One pair runs the same workload on both revisions in independent
processes. The order alternates between pairs. CPU is server process
time. Elapsed time is measured at the client. A ratio below 1 means
the new code was faster.
We sum the phase costs within each run before taking its ratio. The
reported ratio is the median of those ratios. The absolute columns are
independent medians so their quotient can differ.

The first four workloads used 12 alternating pairs each. In every
pair we also ran the same work on C PostgreSQL. CPU and elapsed ratios
include setup phases measured by each script. Allocation counts bytes
consed in the measured phases. Peak growth is the largest reported
increase above the ready server's RSS in each run.

| Workload | P32 CPU ms | P33 CPU ms | CPU ratio | Elapsed ratio | Allocated MiB | Peak growth MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Cursor and ordered output | 337.0 | 326.9 | 0.970 | 0.973 | 142.2 → 142.2 | 14.8 → 15.1 |
| B-tree and covering scans | 3,934.0 | 3,913.1 | 0.972 | 0.976 | 1,316.7 → 1,316.5 | 78.6 → 81.8 |
| Bitmap plans | 983.8 | 961.5 | 0.980 | 0.988 | 137.0 → 137.1 | 55.4 → 55.5 |
| Publication and commit | 1,282.1 | 1,264.2 | 0.982 | 1.001 | 79.9 → 79.1 | 0.7 → 0.9 |

These differences are small. Dividing each CPU ratio by its paired C
ratio as a check on host speed gives medians of 0.994, 1.001, 0.978
and 1.003 in table order. Publication advanced WAL by the same number
of bytes in each pair. The covering workload used 3.2 MiB more above
ready. Its median process peak still fell from 240.5 to 236.9 MiB
because the newly started server used less memory.

### More executor paths

Eight pairs exercised 20 mixed plans and 10 ProjectSet and CTE queries
on 12,000 rows at 256 KiB of work memory. Another eight pairs ran nine
queries on 8,192 rows at both 16 MiB and 64 KiB. These timings cover
the reads. Each query ran in two groups per server. We compared result
values with C, then compared the native plans, estimates, row counts
and result digests between revisions for all 48 cases.

| Workload | P32 CPU ms | P33 CPU ms | CPU ratio | Elapsed ratio | Allocated MiB | Peak growth MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mixed plans | 3,003.7 | 2,937.1 | 0.970 | 0.985 | 1,126.7 → 1,121.1 | 14.1 → 14.5 |
| Spill controls | 15,025.0 | 2,690.3 | 0.179 | 0.220 | 15,769.3 → 1,374.6 | 82.9 → 34.6 |
| CTEs and ProjectSet | 3,676.4 | 3,639.4 | 1.001 | 1.000 | 2,893.8 → 2,894.2 | 21.7 → 21.9 |

The correlated scalar query accounts for most of the spill suite's
improvement. Its two memory settings together fell from 13.09 to 0.81 s
of CPU. Both kept the same plan. Without those two cases, the other
16 had a CPU ratio of 0.972. ProjectSet and CTEs were flat. The
self-join of a CTE took 2.92 s out of 3.64 s on P33.

The host changed speed substantially during the first two pairs.
All pairs are included. Dividing by the paired C ratios gives 0.922,
0.177 and 0.992 for the three suites. We see a clear improvement in
the spill suite. Differences of a few percent need more care.

### Checks on individual phases

In the short covering runs the int4 range scan at full visibility rose
from 18.38 to 25.33 ms. The collector ran in that phase in one of 12
P32 runs and all 12 P33 runs. Median GC time went from zero to 6.75 ms.
An ASCII ANALYZE at zero visibility rose from 6.92 to 8.63 ms, with
2.07 ms of GC on P33. Subtracting measured GC gave CPU ratios of 1.012
and 0.988. The totals above include all GC time.

Eight further pairs repeated the int4 covering case with two samples
and 300 queries per read phase. This reverses scan order on the second
sample. The same index-only range scan took 174.3 and 172.1 ms across
the two samples, a paired ratio of 0.998. The ratio for the complete
workload was 1.008. The heap range control at full visibility was 1.016.

In the bitmap comparison a forced sequential scan for `a=1 OR b=1`
on scattered data took 3–8% more CPU in the short runs. Eight longer
pairs used 48 repetitions per predicate at each memory setting. We
reversed the order at 64 KiB, verified the scan type and checked the
counts against C. The same predicate took 0.998 times the CPU across
both settings. With two more key layouts, reversed operands, other
constants, an AND, a range and a single comparison the ratio was 1.009.
The four OR filters on equalities together cost 1.032 times as much, or
1.010 after adjusting for the C control. This leaves some uncertainty
at the level of individual filters.

The short 16 MiB hash aggregation on the spill fixture took 86.8 ms
on P32 and 90.1 ms on P33. Its median GC time rose from 7.6 to 11.2 ms.
Eight further pairs ran 128 executions at each memory setting. The CPU
ratios were 0.989 in memory and 0.977 at 64 KiB, where EXPLAIN
reported 146,036 spill bytes. Across both settings the sorted aggregate
control measured 1.010. Three OR filters on equalities measured 1.011 and
the inequality control measured 0.949. The ratio for the complete
follow-up was 0.991. The longer runs showed no sustained slowdown in
hash aggregation. Small changes in individual filters remain visible.

### Memory and the C baseline

Each memory column gives ready RSS, absolute peak and growth above
ready in MiB. When a script starts several servers, we report the
first ready value and the largest peak and growth observed in that
run. Each growth measurement uses that process's own ready value
and includes untimed setup. We take separate medians for the three
quantities. The C columns pool the two reference runs in
each pair. The last column divides the P33 median CPU time by the
C median. This comparison includes costs shared by both Lisp revisions.

| Workload | P32 RSS | P33 RSS | C RSS | C CPU ms | P33 / C |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cursor and ordered output | 161.1 / 175.9 / 14.8 | 154.3 / 169.3 / 15.1 | 13.8 / 28.3 / 14.5 | 155.5 | 2.10 |
| B-tree and covering scans | 162.0 / 240.5 / 78.6 | 155.2 / 236.9 / 81.8 | 14.3 / 72.9 / 58.6 | 2,346.9 | 1.67 |
| Bitmap plans | 161.8 / 217.2 / 55.4 | 155.0 / 210.7 / 55.5 | 14.3 / 47.0 / 32.6 | 620.2 | 1.55 |
| Publication and commit | 161.1 / 161.8 / 0.7 | 154.2 / 155.2 / 0.9 | 12.3 / 25.5 / 13.2 | 381.8 | 3.31 |
| Mixed plans | 161.2 / 175.4 / 14.1 | 154.4 / 169.0 / 14.5 | 14.2 / 26.3 / 12.1 | 191.3 | 15.35 |
| Spill controls | 161.2 / 244.0 / 82.9 | 154.4 / 188.9 / 34.6 | 14.2 / 24.9 / 10.7 | 265.6 | 10.13 |
| CTEs and ProjectSet | 161.2 / 182.9 / 21.7 | 154.5 / 176.3 / 21.9 | 14.1 / 26.3 / 12.2 | 113.3 | 32.11 |
| Sequential controls | 161.9 / 190.7 / 28.8 | 155.3 / 184.5 / 29.2 | 14.3 / 46.7 / 32.4 | 4,907.3 | 2.09 |
| Covering controls | 162.0 / 238.0 / 76.0 | 155.2 / 231.5 / 76.3 | 14.4 / 64.5 / 50.1 | 3,161.8 | 1.88 |
| Aggregate controls | 161.2 / 180.4 / 19.1 | 154.6 / 174.5 / 19.9 | 14.2 / 24.9 / 10.8 | 1,222.6 | 3.40 |

Absolute peak RSS fell in all ten comparisons. The three broad
executor suites still have large gaps to C. In mixed plans, five
executions per sample of an `IN` subquery over a small key table
took 1.66 s across two samples on P33 and 5.2 ms on C. The correlated
probe and materialized CTE self-join also still dominate their respective
suites. Repeated scans and choice of join strategy are good places to
investigate next. Publication still exceeded 3× C CPU even with the
[same WAL savings as P32](BENCHMARKING-writes.md#p32-indexed-insert-publication).

### Repeating the SQL comparison

Build each revision in a separate checkout with the same SBCL executable,
core and contribs. Use an owned [RAM workspace](README.md#testing), set
`PG_C_BINDIR` to a matching C installation and activate the test Python
environment. Run `./t/compile.sh` from `src/lisp` in each tree first.
Use a private compiler cache for each checkout and keep it for the SQL
runs. For a cold build, start with an empty cache each time.

Run the following commands from `src/lisp` in each half of a pair.
Use the same CPU affinity on both sides. Reverse the command order in
even-numbered pairs and retain the JSON from both the C and Lisp servers.
The publication workload produces four observations per case per run.

```sh
python3 t/client-performance.py --postgres-bin "$PG_C_BINDIR" \
  --samples 1 --rows 20000 --measure-setup \
  --cases cursor_int4 cursor_int8 cursor_ascii127 cursor_utf8_mixed_values \
  ordered_bytea_interleaved
python3 t/index-only-performance.py --postgres-bin "$PG_C_BINDIR" \
  --samples 1 --rows 50000 --queries 60 --cases int4 int8 ascii \
  --variants plain cover --workloads churn
python3 t/bitmap-performance.py --postgres-bin "$PG_C_BINDIR" \
  --rows 100000 --samples 1 --queries 6 --cases scattered wide \
  --terms '=1' '<50' --budgets 4096 64
python3 t/observability-performance.py --postgres-bin "$PG_C_BINDIR" \
  --suite publication --order shuffled --samples 4
```

To isolate the two most expensive remaining reads, use a small
`keys(id int primary key)` table containing 1 through 151 and
`events(id bigint, a integer, b smallint, txt varchar(127))`.
For each ID from 1 through 12,000, set `a = (id * 53) % 223`,
`b = (id * 713) % 127` and use the ID padded to ten digits followed by
117 copies of `x` for the text. Build a unique index on `id`, a second
on `(a,id)` and a third on `(b) INCLUDE (a)`. Analyze both tables and
vacuum `events`. With `work_mem` set to 256 KiB, execute the first query
five times per sample and the second 17 times. Check all rows against C.

```sql
SELECT b FROM events WHERE a IN (SELECT id FROM keys WHERE id < 13)
ORDER BY b,id LIMIT 51;

WITH q AS MATERIALIZED (SELECT id,b FROM events WHERE id < 997)
SELECT count(*),sum(l.id) FROM q l JOIN q r ON l.id = r.id;
```

## What changed in the measured paths

The build comparison uses the release sources. The other comparisons
isolate individual changes during the refactor. Each ratio is the
median of the paired ratios. These comparisons help identify the source
of a change. Their effects do not add.

### Startup and WAL replay

The maximum numeric magnitude used to be a literal power of ten with
131,072 zeroes. Decoding the compiler's representation of this integer
allocated about 2.69 GB. Constructing it once at load time cut that work
to about 81 kB. In four alternating pairs of a 14-cut WAL crash test with
29 fresh processes per run, median elapsed time fell from 43.47 to 32.29 s.
All the crash boundaries and restart checks stayed in place.

Eight alternating pairs compared the P32 and P33 release sources.
Each build started with an empty cache. Two new SBCL processes then
loaded the compiled system. We averaged those two loads within each run.
The number of compiled files rose from 599 to 958. Their combined size
rose from 33.09 to 33.73 MiB.

| Metric | P32 | P33 | Paired ratio |
| --- | ---: | ---: | ---: |
| Strict compilation CPU | 36.99 s | 36.90 s | 1.001 |
| Strict compilation elapsed | 37.00 s | 36.90 s | 1.001 |
| Load from compiled files | 1.801 s | 1.069 s | 0.597 |
| Allocation per load | 2,821 MiB | 279 MiB | 0.099 |
| Build and two loads, elapsed | 42.04 s | 40.53 s | 0.968 |
| Highest process RSS during that sequence | 1,362 MiB | 997 MiB | 0.732 |

Strict compilation was flat, with four wins on each side and paired
CPU ratios from 0.973 to 1.026. Loading took less time and allocated
less in every pair. The complete sequence also finished sooner in all
eight pairs.

There was a separate seek problem during recovery. Seeking to the current
position at each record discarded the Lisp stream's read-ahead. The segment
scanner now advances sequentially. It keeps a header on the stack and reads
the body directly into the vector retained by the consumer. The recovery
pass returns the last validated terminal position after sync.

We replayed copies of the same stopped directories in 11 alternating pairs with a
preloaded server. The timers below cover storage initialization. Each
restart checked the recovered terminal position and SQL rows.

| Interrupted workload | CPU before | CPU after | Allocated before | Allocated after |
| --- | ---: | ---: | ---: | ---: |
| 1,200 indexed single-row commits | 115.7 ms | 44.2 ms | 100 MB | 88 MB |
| 250,000 rows via COPY | 81 ms | 61 ms | 188 MB | 95 MB |
| 90,000 indexed rows | 42 ms | 30 ms | 85 MB | 43 MB |
| 30,000 wide rows | 101 ms | 79 ms | 248 MB | 125 MB |

The first case read 1,412 MB before and 6 MB after, measured by Linux
`rchar`. This counts bytes delivered by reads, including cache hits.
Time to ready fell from 162 to 89 ms. Two further workloads with bigint
and 127-byte strings cut reads from 4,837 to 33 MB on a heap and from
3,379 to 24 MB on an indexed table. Across these six workloads CPU
improved in 65 of 66 pairs. The small and empty controls changed little.

### Shutdown during reload

A portal test timed out while a forced reload was recompiling pg-lisp.
Closing its clients and sending SIGINT then exposed a separate race.
An administrator interrupt could unwind connection cleanup, leaving a
registered backend behind. The server reported an unhandled `57P01`
followed by a WAL writer failure.

To reproduce it independently of compilation speed, we held the
[reload gate](LOCKING.md#shutdown-during-reload), disconnected two
clients and waited for both to reach cleanup before sending SIGINT.
One client had inserted an uncommitted row. The server at `53b9413aa77`
exited with status 1. The fixed server exited normally, restarted without the row
and accepted the same key. With clients still connected, repeated
termination requests produced exactly one fatal response per client.

The [lifecycle tests](t/rove/backend-lifecycle-tests.lisp) cover those
handoffs, a connection waiting before registration and two blocked
writes. The [portal test](t/portal-lifecycle.sh) passed in 107.5 s
with its original 180 s timeout.

### TOAST writes and rewrites

The planner, writer and rewrite path now share the selected representation
of a value. The delete path visits chunks in page and tuple order. Adjacent
changes on the same page can share the compact heap WAL format. A batch
covers at most 64 chunks. A larger value is visited page by page.

Seven pairs used 8,192 rows per case and deleted even IDs. The repeated
payloads compress to multiple chunks. The random control still has to
move the full payload. CPU is server process time. WAL is insert-position
advance in decimal MB.

| Payload | DELETE before | DELETE after | C DELETE | WAL before | WAL after | FULL before | FULL after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Text | 141 ms | 97 ms | 7.3 ms | 29.37 | 8.21 | 703 ms | 355 ms |
| Bytea | 135 ms | 90 ms | 8.5 ms | 25.87 | 0.76 | 652 ms | 333 ms |
| Random bytea | 142 ms | 127 ms | 10.7 ms | 34.28 | 0.91 | 677 ms | 652 ms |

DELETE improved in all 42 pairs across this workload and a second workload
that removed a contiguous middle range from 2,048 rows. C still spends much
less CPU here. In the 8,192-row text case, FULL appeared to generate 21%
more WAL. A record trace showed ten records and exactly 15,031,254 logged
bytes in both runs. The shorter DELETE moved the following rewrite across
a segment boundary, skipping 3,102,743 bytes. Total WAL advance through
INSERT, DELETE and FULL fell from 83.42 to 65.36 MB.

To repeat the larger case from `src/lisp`, use

```sh
python3 t/vacuum-performance.py --postgres-bin "$PG_C_BINDIR" \
  --rows 8192 --samples 1 --measure-setup --measure-wal --measure-gc \
  --full --gc-before-delete --case extended_text --case extended_bytea \
  --case extended_bytea_random
```

For the other layout use `--rows 2048 --delete-layout middle`.
The optional full GC between INSERT and DELETE is outside both timed
phases. It reduces sensitivity to how close the allocator is to a
collection after setup. Omit it for continuous execution. Both servers
check the new heap identity, surviving keys, sampled payloads and TOAST
relation size.

### Execution and wire formats

| Isolated operation | Before | After | Evidence |
| --- | ---: | ---: | --- |
| 120 descriptors with 1,024 aliases | 256 ms | 51 ms | Walk aliases and targets together |
| 180 left-deep filters of 512 terms | 118 ms | 0.94 ms | Build one ordered list of conjuncts |
| 620,000 fused hash callbacks with timing | 126 ms | 29 ms | Capture the correct plan owner once |
| 240,000 decimal wire encodings | 86 ms | 16 ms | Share the digit walk with packed numeric |
| 1.4 million negative bigint Bind values | 165 ms | 26 ms | Read signed words directly |
| 49,000 Bind rows with 27 fields | 77 ms | 50 ms | Parse validated spans in the frame |
| 8,500 loopback sends of 18 bytes | 167 ms | 125 ms | Include receiver and verify each payload |

These are CPU measurements from focused loops, seven to eleven pairs
per loop. The short fixed-width radix sort ran in 58%, 63% and 68% of
its former CPU time for 4, 8 and 16 bytes. The sort and B-tree span
comparison kernels allocate no heap storage on valid inputs.

One visible SQL improvement came from binding an integer comparison on
the first visible row of a correlated scan. Repeated evaluation of the
unchanged outer expression disappeared from the inner loop. Eight
executions of a scalar query fell from 3,840 to 237 ms and from
3,605 to 6.2 MiB allocated. C used an index and took 1.8 ms.
Plan selection for correlated probes remains separate work.

### Windows, loops and projection

A [packed window boundary](backend/executor/exec_sort_index.hot.lisp)
can advance over a sorted permutation without reconstructing the partition
key on each slide. Over 655,360 lookups this reduced allocation from 20
MiB to at most 0.16 MiB. The ten combinations of key count and partition
length used 52–73% of their previous CPU. Five SQL controls on 65,536
rows included lag, lead, last value and a sum. Across eight pairs the
combined CPU ratio was 0.956 and peak growth went from 106.1 to 102.6 MiB.

A broader first pass over 18 spill queries gave a CPU ratio of 1.086
while the same C workload also slowed. Eight further pairs without
concurrent builds gave 0.955, or 0.995 after dividing each pair by its C
ratio. Twenty window queries measured 0.977 and 0.984 respectively.
Allocation stayed within 0.02 MiB of the old totals. We treat both
broader comparisons as flat.

The PL/pgSQL loop change has a measurable tradeoff. An isolated nested
integer loop took 80.1 ms for 40,000 calls, up from 75.6 ms. It allocated
44.8 MB, down from 64 MB. We ran that same body through SQL. CPU went
from 624 to 557 ms, faster in all seven pairs. The five nested loop
workloads together used 93% of their old CPU and 1,128 MiB instead of
1,529 MiB. A separate 13-case suite used 95% of its old CPU over
eight pairs.

The sorted and streaming ProjectSet iterators share the target walk.
To control for changes in host speed, we also compiled both versions of
the streaming iterator in one image. Alternating the versions over
120,000 rows with one, three and six set expressions, with and without
origins, yielded a median CPU ratio of 0.879 over 102 comparisons.
The checks covered both sums and origin identity. A ten-query SQL
checkpoint combining ProjectSet and CTEs was flat at 1.009 over seven
pairs. An expensive CTE self-join dominated that total. The planner
still picked a repeated scan for that join.

### Offline recovery and test startup

The slowest recovery fixtures repeatedly read three small journals. In
one profile, 23,826 of 23,865 install and follow reads had the same bytes
as the preceding read of that journal. Only syntax is reusable. Every
read still opens the file and checks the frame, schema, canonical form,
progress and live evidence as appropriate. Returned strings and lists
are private copies. The parse cache holds up to three 16 KiB bodies
during one directory operation.

Four alternating pairs built and checked a same-timeline recovery fixture
in pending, source-closed and cleaned states. CPU fell in all 12
comparisons. Median total CPU for the three fixtures fell from 52.7 to
43.9 s. Cumulative allocation fell from 49.7 to 39.4 GiB, with about
1 MiB more peak RSS on a 1,119 MiB process.

For crash tests, [preloading](README.md#testing) spends a few seconds
building a private PG image. We ran the same four heads in four
alternating pairs with a qualified compiler cache. Median total time
fell from 67.25 to 10.49 s and CPU from 66.72 to 10.05 s. A separate
414-test selection, including compilation and loading, went from 617
to 126 s. The processes, signals and restart checks remain independent.

The directory cleanup test injects an error, a throw and an interrupt
after a real close. Using the shared descriptor drain let us intercept
that call without recompiling the entire system. In four pairs with
a warm test cache, the test itself fell from 56.1 to 19.0 s and total
elapsed time from 95.3 to 57.9 s including a fresh strict build. The
first child went from 36.8 to 2.3 s. Ten pairs of 15,000 directory
scopes had paired CPU ratios of 1.000 and 1.003, without and with an
extra identity check. Keeping ownership separate from caller-visible
observations costs about 96 bytes per three-directory scope.

## Verification scope

The release sources passed 3,066 Rove tests, 163 legacy cases with
1,181 checks and 210 interop tests. A 951-test physical recovery
selection passed 12,463 assertions. The selection covers the P32
recovery cases and the new shutdown, resource ownership and lifecycle
tests. The client comparison matched C on all 190 cases under both
psql versions, including seven expected diagnostics with psql 16.

The WAL tests exercised process crashes, PITR, replication in both
directions with C, standby promotion, rewind and archive recovery.
The logical tests checked an unchanged external value above 32 MiB,
an atomic transaction above 65 MiB and rollback before replay.
An initial covering-index recovery restart failed to bind its port.
The retained data and slot survived on that port and the complete
unchanged test then passed in isolation. Shortening a private
socket pathname let the standby test reach its second promotion.
A cold start timed out while compiling a Patroni fixture. The same
test passed with a private copy of the compiled files and again with
an empty cache under the original 45-second ready deadline.

The full physical run at `1161683abb0` passed 3,272 tests with 71,821
assertions in 8 h 41 min. A separate 71-test activation run passed
after the activation split. The two runs and the 951-test release
selection overlap. The slowest test in the full run spent 1,152 s
comparing startup observations before and after PID publication.
Repeated construction and verification of reseed fixtures are the
next costs to measure. Preserve the fresh filesystem observations
and process crash boundaries when comparing changes.
