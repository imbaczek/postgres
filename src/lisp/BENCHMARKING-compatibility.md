# P36 application compatibility measurements

[Priorities](TODO-compatibility.md) · [Compatibility report](COMPATIBILITY.md) · [Benchmark index](BENCHMARKING.md)

The 100 cases cover the first seven items on the roadmap. P35
(`c6421ee4b98`) could run 63 of them. The largest gains on shared SQL
came from narrowing catalog lookups, retaining conflict locks without
rescanning the transaction's list and reducing aggregate work per row.
Writes with a logical slot and repeated index changes still have
substantial CPU gaps against C.

## P36 versus P35

The [driver](t/compatibility-performance.py) used fresh servers for each
workload, with and without allocation probes. Time, WAL and memory use
the runs without probes. Allocation and GC use the instrumented runs.
The pairs below show **P35 started first / P36 started first**.
Lower than 1 means less time, fewer allocated bytes or less WAL. Each
ratio is the median across samples, after summing the shared cases within
each sample. An em dash means there was no nonzero baseline. Common cases
count only SQL that both revisions could run.

| Workload | Shared/all | Pairs per order | CPU | Elapsed | Allocation | WAL |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `upsert` | 8/10 | 13 | 0.675 / 0.673 | 0.675 / 0.674 | 0.957 / 0.957 | 1.000 / 1.000 |
| `fk` | 8/8 | 17 | 1.012 / 0.995 | 1.021 / 0.992 | 1.003 / 1.001 | — |
| `copy` | 10/33 | 13 | 1.005 / 0.990 | 0.989 / 0.992 | 0.997 / 0.996 | 1.000 / 1.000 |
| `reflection` | 7/14 | 15 | 0.644 / 0.546 | 0.881 / 0.827 | 0.618 / 0.617 | — |
| `databases` | 8/9 | 17 | 0.785 / 0.802 | 0.939 / 1.001 | 0.617 / 0.617 | — |
| `publication` | 15/15 | 16 | 0.735 / 0.747 | 0.740 / 0.761 | 0.815 / 0.814 | 0.969 / 0.969 |
| `booleans` | 7/11 | 11 | 0.682 / 0.677 | 0.845 / 0.847 | 0.717 / 0.717 | — |

**Against C**, 61 of 100 cases stayed at or below 3× CPU in both
orders. Five crossed the threshold between runs. Of the 34 above it in
both runs, 12 are publishing writes, ten are in the upsert workload
(including the plain insert), four are small cascades, four are aggregates,
three are COPY and one is a primary-key read. The
[case table](#individual-cases) includes the misses. The 3× target applies
to each case. A good overall time cannot offset a slow operation.

## What changed

### Upsert and foreign keys

A bulk update used to search the transaction's growing list of row locks
for every conflict. The claim function was on 239 of 908 CPU profile
samples for the expression target. The lock table already answers the
ownership question. [Reuse that answer](backend/access/transam/xact-relation-locks.lisp)
and keep the list for savepoint unwinding. Comparing
`5445173a7c5` with `46e42de1c9c` in both orders gave these
paired CPU ratios, older first / newer first. WAL volume stayed the same.
These development comparisons kept allocation probes on.

| Rows | Pairs per order | bigint update | Expression | Lock without update |
| --- | ---: | ---: | ---: | ---: |
| 1,024 | 13 | 0.880 / 0.870 | 0.880 / 0.911 | 0.739 / 0.743 |
| 4,096 | 13 | 0.669 / 0.663 | 0.642 / 0.648 | 0.436 / 0.424 |
| 16,384 | 9 | 0.319 / 0.318 | 0.334 / 0.326 | 0.160 / 0.162 |

A second profile found transaction status lookup on 15% of samples
for skipped conflicts. As in C's `TransactionLogFetch`, a completed
transaction can be remembered. An in-progress answer must be looked up
again, even within the same statement. Comparing `40a4a110c9b` with
`a4f81068789` at 4,096 rows cut CPU by 10–11% across ten upsert cases.
The plain insert control gave ratios of 0.99 / 1.02. WAL stayed the same.

Foreign key runs exercise the table after DDL, with 1,000 child inserts
and a one-row cascade under rollback. Native WAL publication happens at
commit. The zero movement here says nothing about commit cost. The
[DDL tests](t/interop/dml_foreign_keys.py) cover replacement and rollback.

### COPY, reflection and database lookup

The COPY test checks the response tag, count, sum and every output byte.
It uses 4,096 rows for integer, varchar, quoted Unicode and indexed
fixtures. Wide text uses 256 rows of about 8 KiB. JSON uses ordinary text
input outside the measurement. The CSV test omits the wide case.
Allocations for the input buffer in the Python client are outside the
server counters.

**Indexed text COPY output cost 3–5% more CPU than P35** in the longer
repeat with 37 samples per order. Elapsed time was almost unchanged
(0.99 / 1.01×). The initial 13-sample runs below showed a larger
9–10% CPU penalty. The slowdown remains open. Across all ten shared
cases the longer repeat used 0.96 / 0.95× P35 CPU. Wide text input
took 0.86 / 0.85×, while wide text output varied from 1.02 to 0.97×.

The reflection workload makes 16 reads per sample over a 32-table
catalog with 12 columns per table. Point lookups avoid constructing
unrelated catalog rows. Broader scans still have to build them.
The database workload uses 192 reads per sample or one CREATE/DROP
pair. The real [ORM checks](t/interop/CLIENT-CAPABILITIES.md#orm-checks)
exercise different, larger queries and compare their results with C.

Catalog queries have different costs. Retrieving the attributes of
one user table took 0.25 / 0.24× P35 CPU and about 0.18× the allocated
bytes. Counting all of `pg_attribute` allocated 18% more with the
expanded catalog. The direct `pg_database` probes on a fresh cluster
also cost more. The OID query took 1.15 / 1.11× CPU and about 1.12× the
allocated bytes. Faster `schema-att` dominates the shared total.

With 64 more databases, looking up `current_database()` used 0.68× the
Lisp allocation and 0.88 / 0.80× the CPU after narrowing the projection
(`97e586d6ce5` to `5445173a7c5`). Exact names use the name map. An OID
probe still scans that map and projects only the match. The OID CPU
ratios of 1.04 / 0.89 give no clear win.

### Logical publication

The publisher inserts, shifts the keys and deletes 512 rows. The
`id > 0` filter sees both entry and exit across samples. The holdout
uses bigint and varchar(127). `idle` has no slot, `raw` has a slot and no
matching publication, `published` has an unfiltered publication. P35
accepted the filter declaration and captured writes but could fail when
asked to stream them. These are **writer costs** with no consumer.
pg-lisp eagerly records changes and C can decode WAL later. Reducing
copies during validation and encoding helped both filtered and unfiltered
writes. The C gap includes that difference in work.

On separate C publishers feeding Lisp subscribers, checking that the
publication still matches the initial copy had a measurable price. In
two development comparisons (13 and 11 pairs), median time per one-row
transaction rose from 2.24 to 2.41 ms and from 2.23 to 2.51 ms. The tests ran 128
and 96 consecutive transactions, then polled for the final key every
millisecond. This amortizes catch-up time over the run. At 32 and 256 rows
per transaction the paired ratios ranged from 0.82 to 1.01. This used
`1063e1757d9` and `5223a36e213` and includes other changes between them.
See the [limits of these checks](REPLICATION-COMPATIBILITY.md#bundled-standard-subscriber).

### Aggregates and sorting

The initial implementation replayed Boolean frames. The moving
transition counts present and true values, including when a row leaves
the frame. In two runs of 11 pairs on 4,096 rows, two RANGE 128 queries
fell from 75–76 ms CPU to 5.4 ms. One filtered RANGE 512 query fell from
841–852 ms to 3.2 ms (`70e020044fe` to `0c72c49fab5`). The driver
compares every result with C before timing, including NULLs.

Compare P36 with `0c72c49fab5` after that window change. Prebinding
simple aggregate inputs, reusing a fixed-width projection and sorting
nullable integer keys directly cut total CPU to 0.62× in both orders
(15 pairs per order). The `plain-sum` control used similar CPU but
about 6% more elapsed time. All eleven cases worked on both revisions.

| Case | CPU | Elapsed | Allocation |
| --- | ---: | ---: | ---: |
| `plain-sum` | 1.006 / 1.010 | 1.057 / 1.056 | 1.000 / 1.000 |
| `plain-expr` | 0.859 / 0.833 | 0.943 / 0.892 | 0.157 / 0.158 |
| `group-expr` | 0.439 / 0.438 | 0.526 / 0.495 | 0.754 / 0.750 |
| `group-neg` | 0.589 / 0.598 | 0.705 / 0.713 | 0.741 / 0.741 |
| `sort-null` | 0.723 / 0.705 | 0.956 / 0.958 | 1.000 / 1.000 |
| `sort-wide` | 0.989 / 0.957 | 0.994 / 1.005 | 0.982 / 1.000 |
| `moving-sum` | 0.937 / 0.941 | 0.998 / 0.979 | 1.000 / 1.000 |
| `plain-bool` | 0.446 / 0.444 | 0.536 / 0.547 | 0.132 / 0.132 |
| `group-bool` | 0.466 / 0.452 | 0.587 / 0.570 | 0.686 / 0.686 |
| `moving-bool` | 0.944 / 0.934 | 0.989 / 0.984 | 1.000 / 1.000 |
| `filtered-bool` | 0.973 / 0.966 | 0.990 / 0.981 | 1.000 / 1.000 |

## Memory and measurement limits

Each engine shows **ready / peak / growth in MiB**. Each pair of rows
uses the same startup order as the first table. Reset Linux VmHWM at ready
after a full Lisp GC, then take the highest observed high-water mark
through the last measured statement. This includes data setup and all
preceding cases. P35 omits unsupported cases, particularly in COPY and
reflection. Compare runs with that difference in mind.

| Workload | Started first | C | P35 | P36 | Growth P36/C |
| --- | --- | ---: | ---: | ---: | ---: |
| `upsert` | P35 | 14.6 / 113.5 / 98.9 | 116.0 / 180.8 / 64.8 | 119.0 / 190.5 / 71.5 | 0.72× |
| `upsert` | P36 | 14.7 / 113.8 / 99.0 | 116.0 / 181.0 / 65.0 | 116.6 / 188.3 / 71.6 | 0.72× |
| `fk` | P35 | 14.6 / 31.4 / 16.8 | 116.0 / 152.7 / 36.7 | 116.7 / 153.5 / 36.8 | 2.19× |
| `fk` | P36 | 14.4 / 31.1 / 16.8 | 116.1 / 153.1 / 37.0 | 116.6 / 153.5 / 36.9 | 2.20× |
| `copy` | P35 | 14.5 / 112.9 / 98.4 | 116.0 / 156.6 / 40.7 | 116.8 / 166.0 / 49.3 | 0.50× |
| `copy` | P36 | 14.7 / 113.1 / 98.5 | 116.0 / 156.8 / 40.7 | 116.7 / 166.0 / 49.3 | 0.50× |
| `reflection` | P35 | 14.6 / 34.2 / 19.7 | 115.9 / 156.1 / 40.2 | 116.7 / 156.7 / 40.0 | 2.03× |
| `reflection` | P36 | 14.6 / 34.4 / 19.8 | 116.0 / 156.3 / 40.2 | 116.7 / 156.6 / 39.9 | 2.02× |
| `databases` | P35 | 14.7 / 151.9 / 137.2 | 116.0 / 158.9 / 42.9 | 116.7 / 156.1 / 39.3 | 0.29× |
| `databases` | P36 | 14.5 / 151.5 / 137.1 | 116.0 / 158.9 / 42.9 | 116.7 / 156.0 / 39.3 | 0.29× |
| `publication` | P35 | 14.6 / 38.3 / 23.7 | 116.0 / 171.4 / 55.4 | 116.7 / 169.3 / 52.6 | 2.22× |
| `publication` | P36 | 14.4 / 38.5 / 24.1 | 116.1 / 171.1 / 55.0 | 116.8 / 169.1 / 52.3 | 2.17× |
| `booleans` | P35 | 14.4 / 17.7 / 3.4 | 116.0 / 152.5 / 36.5 | 116.7 / 152.1 / 35.4 | 10.50× |
| `booleans` | P36 | 14.6 / 17.9 / 3.3 | 116.0 / 152.5 / 36.5 | 116.7 / 152.1 / 35.4 | 10.69× |

Six workloads met the 3× growth target in both orders. The aggregate
workload grew by 35.4 MiB on P36, 36.5 MiB on P35 and 3.3–3.4 MiB on C.
Most growth had occurred by the grouped arithmetic queries before the
first Boolean aggregate. This remains a memory gap.

These GC totals cover the timed parts of the allocation runs. Each
percentage uses the sum of CPU times for the indicated cases, excluding
warmups and setup.

| GC CPU (ms and share of measured CPU) | P35 first | P36 first |
| --- | ---: | ---: |
| P35, shared | 196.5 / 1.44% | 187.6 / 1.47% |
| P36, shared | 154.4 / 1.61% | 147.7 / 1.54% |
| P36, all | 208.5 / 1.65% | 205.4 / 1.62% |

* CPU comes from Linux per-thread `schedstat` for one C backend and the
  whole Lisp server. It includes new threads still alive at the second
  snapshot and misses any that already exited. Other C processes and the
  Python client are outside the counters. Wall time includes client and
  loopback work, which matters for thousands of COPY frames.
* WAL is the change in `pg_current_wal_insert_lsn()` within each engine.
  File layouts differ. The measurements use an executable RAM filesystem
  with normal durability settings, so write latency excludes physical
  media. Check the recovery and replication suites separately.
* Allocation and GC use SBCL process counters including measurement
  noise. The Lisp runtime has a large fixed resident cost. Growth and
  absolute RSS answer different questions. CPU affinity reduces variation
  but other jobs ran on this machine. Check both orders.

## Checking the measurement overhead

The first allocation runs launched an SBCL client for each counter
read. The [updated driver](t/compatibility-performance.py) uses the
existing control socket client. With the same servers, data checks and
sample order, elapsed time for the seven instrumented workloads fell
from 273.4 / 268.3 seconds to 102.9 / 99.5 seconds. That saving applies
to the benchmark harness. The CPU tables use separate runs with
`--skip-allocation`, which takes no control samples during the workload.

I repeated all 100 cases in both orders with the updated driver against
the same P36 server (`0dd67925a3a`). The timing runs used 0.663 / 0.670×
P35 CPU for upserts and 0.733 / 0.727× for publication. Indexed text
output again took more CPU (1.065 / 1.050×). The fresh database OID
lookup varied from 1.029 to 0.932×, so its CPU penalty in the first
runs was less consistent. Against C, 64 cases met the 3× CPU target
in both orders, three crossed it and 33 exceeded it both times. The
tables retain the original results.

## Reproduce

Use the repository root, an installed build of this checkout's C server
with libxml, a matching SBCL executable, core and contrib tree, and a
separate clean copy of `c6421ee4b98` for P35. This run used PostgreSQL
20devel and SBCL `2.6.11.441.riscv-qemu-uarch-detect.1-225bd19bd`.
Set `PG_C_BINDIR` to the absolute C bin directory and `P35` to the
absolute path of the older `src/lisp`. Use the
[RAM test workspace](t/test-ramdisk.sh) and choose available CPUs.
Linux must permit resetting the child processes' high-water marks.

```sh
export PG_C_BINDIR P35
src/lisp/t/test-ramdisk.sh run sh -eu -c '
  "$P35/t/compile.sh" >"$PG_LISP_TEST_LOG_DIR/base-compile.log" 2>&1
  src/lisp/t/compile.sh >"$PG_LISP_TEST_LOG_DIR/trial-compile.log" 2>&1
  for mode in allocation timing
  do
    for order in base trial
    do
      set --
      if [ "$order" = trial ]; then set -- --trial-first; fi
      if [ "$mode" = timing ]; then set -- "$@" --skip-allocation; fi
      for workload in upsert fk copy reflection databases publication booleans
      do
        taskset -c 2,4,6,8 python3 src/lisp/t/compatibility-performance.py \
          "$workload" --postgres-bin "$PG_C_BINDIR" --server-cpu 12 \
          --p35 "$P35" "$@" >"$PG_LISP_TEST_LOG_DIR/$mode-$order-$workload.jsonl"
      done
    done
  done
  printf "%s\n" "$PG_LISP_TEST_LOG_DIR"
'
```

For two revisions supporting all cases in a workload, replace `--p35`
with `--baseline-lisp` and its path. Vary `--upsert-rows`,
`--extra-databases` or `--samples` for scaling experiments. The driver
starts clean servers with autovacuum off, warms each case once and
alternates peer order. Ignore sample 0 for time, allocation and WAL.
Pair JSON lines by workload, case and sample across `base`, `trial` and
`c`. Do not pool ratios across cases with unequal costs.

## Individual cases

<details>
<summary>All 100 cases with CPU, elapsed time and allocation</summary>

Times in ms and allocations in decimal MB are independent medians for
the first startup order. The last two columns give median **paired** CPU
ratios for both orders. These can differ from ratios of the independent
medians. An em dash marks a case P35 could not run.

### `upsert`

| Case | C CPU | P35 CPU | P36 CPU | P36 elapsed | P36 MB | P36/P35 | P36/C |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `int-nothing` | 2.921 | 16.872 | 13.759 | 14.054 | 4.036 | 0.795 / 0.772 | 4.638 / 4.629 |
| `bigint-update` | 10.198 | 147.323 | 84.002 | 84.585 | 27.146 | 0.582 / 0.581 | 8.111 / 7.870 |
| `text-nothing` | 4.555 | 21.140 | 17.427 | 17.836 | 6.748 | 0.822 / 0.813 | 3.815 / 3.846 |
| `locked-only` | 5.676 | 70.509 | 23.545 | 24.038 | 9.819 | 0.330 / 0.338 | 4.086 / 4.084 |
| `targetless` | 3.113 | 17.447 | 13.770 | 14.179 | 4.028 | 0.806 / 0.786 | 4.480 / 4.488 |
| `named` | 3.087 | 17.707 | 14.009 | 14.426 | 4.221 | 0.793 / 0.777 | 4.630 / 4.469 |
| `new-key` | 6.698 | 45.945 | 44.571 | 44.891 | 9.729 | 0.990 / 0.954 | 6.575 / 6.578 |
| `insert-control` | 3.535 | 39.587 | 38.687 | 38.949 | 9.130 | 0.981 / 1.003 | 11.102 / 10.988 |
| `partial` | 2.977 | — | 14.439 | 14.781 | 4.193 | — | 4.810 / 4.679 |
| `expression` | 10.214 | — | 97.903 | 99.084 | 27.219 | — | 9.515 / 9.240 |

### `fk`

| Case | C CPU | P35 CPU | P36 CPU | P36 elapsed | P36 MB | P36/P35 | P36/C |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `int4-insert` | 1.848 | 2.143 | 2.140 | 2.609 | 0.913 | 1.026 / 1.014 | 1.173 / 1.092 |
| `int4-cascade` | 0.209 | 0.833 | 0.843 | 1.156 | 0.153 | 1.047 / 0.958 | 3.884 / 4.946 |
| `int8-insert` | 2.221 | 2.201 | 2.238 | 2.762 | 0.947 | 1.009 / 1.007 | 0.993 / 0.946 |
| `int8-cascade` | 0.215 | 0.890 | 0.960 | 1.387 | 0.146 | 1.009 / 0.958 | 3.930 / 4.452 |
| `uuid-insert` | 1.897 | 2.185 | 2.239 | 2.520 | 1.189 | 1.029 / 1.001 | 1.171 / 1.152 |
| `uuid-cascade` | 0.129 | 0.665 | 0.639 | 0.878 | 0.174 | 1.067 / 0.974 | 4.469 / 4.608 |
| `varchar127-insert` | 2.689 | 3.110 | 3.167 | 3.575 | 1.776 | 1.029 / 1.011 | 1.177 / 1.188 |
| `varchar127-cascade` | 0.174 | 0.659 | 0.710 | 0.892 | 0.164 | 1.026 / 0.978 | 4.236 / 3.940 |

### `copy`

| Case | C CPU | P35 CPU | P36 CPU | P36 elapsed | P36 MB | P36/P35 | P36/C |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `text-in-int4-int8` | 1.793 | 1.728 | 1.784 | 2.291 | 0.752 | 1.037 / 0.991 | 0.992 / 0.988 |
| `text-out-int4-int8` | 0.377 | 0.920 | 1.039 | 11.230 | 0.131 | 1.129 / 1.034 | 2.760 / 2.782 |
| `csv-in-int4-int8` | 1.742 | — | 2.471 | 2.997 | 1.126 | — | 1.392 / 1.402 |
| `csv-out-int4-int8` | 0.391 | — | 1.092 | 11.415 | 0.131 | — | 2.731 / 2.656 |
| `binary-in-int4-int8` | 1.703 | — | 1.690 | 2.340 | 0.808 | — | 1.007 / 0.975 |
| `binary-out-int4-int8` | 0.358 | — | 0.894 | 11.536 | 0.154 | — | 2.380 / 2.354 |
| `json-out-int4-int8` | 0.940 | — | 1.321 | 11.430 | 0.131 | — | 1.480 / 1.445 |
| `text-in-int8-varchar127` | 2.003 | 3.624 | 3.245 | 4.053 | 2.499 | 0.919 / 0.867 | 1.595 / 1.394 |
| `text-out-int8-varchar127` | 0.738 | 1.541 | 1.868 | 11.240 | 0.164 | 1.186 / 1.029 | 2.523 / 2.197 |
| `csv-in-int8-varchar127` | 2.078 | — | 3.492 | 4.300 | 2.760 | — | 1.705 / 1.651 |
| `csv-out-int8-varchar127` | 0.948 | — | 1.986 | 11.272 | 0.164 | — | 2.079 / 2.144 |
| `binary-in-int8-varchar127` | 2.721 | — | 3.252 | 4.092 | 2.519 | — | 1.223 / 1.159 |
| `binary-out-int8-varchar127` | 0.441 | — | 1.280 | 11.384 | 0.159 | — | 2.820 / 2.466 |
| `json-out-int8-varchar127` | 1.308 | — | 2.245 | 11.382 | 0.851 | — | 1.654 / 1.678 |
| `text-in-unicode` | 1.958 | 2.178 | 2.280 | 2.847 | 1.062 | 1.046 / 1.017 | 1.147 / 1.094 |
| `text-out-unicode` | 0.339 | 1.091 | 1.166 | 11.677 | 0.131 | 1.047 / 1.050 | 3.417 / 3.446 |
| `csv-in-unicode` | 2.172 | — | 3.265 | 3.892 | 1.362 | — | 1.500 / 1.466 |
| `csv-out-unicode` | 0.480 | — | 1.406 | 11.517 | 0.131 | — | 3.071 / 2.717 |
| `binary-in-unicode` | 1.990 | — | 2.413 | 3.003 | 1.104 | — | 1.207 / 1.207 |
| `binary-out-unicode` | 0.395 | — | 1.143 | 11.523 | 0.137 | — | 2.841 / 2.681 |
| `json-out-unicode` | 1.125 | — | 3.010 | 11.843 | 1.807 | — | 2.777 / 2.691 |
| `text-in-wide` | 6.256 | 13.907 | 12.107 | 14.314 | 8.570 | 0.875 / 0.865 | 1.942 / 1.942 |
| `text-out-wide` | 1.741 | 2.964 | 4.314 | 4.519 | 4.430 | 1.358 / 1.034 | 2.477 / 2.005 |
| `binary-in-wide` | 6.265 | — | 12.401 | 14.021 | 8.541 | — | 1.971 / 1.923 |
| `binary-out-wide` | 0.691 | — | 1.706 | 2.533 | 4.463 | — | 2.435 / 1.855 |
| `json-out-wide` | 0.846 | — | 4.154 | 4.312 | 4.427 | — | 5.025 / 3.562 |
| `text-in-indexed` | 3.547 | 4.244 | 4.430 | 4.910 | 2.561 | 1.042 / 1.027 | 1.248 / 1.252 |
| `text-out-indexed` | 0.305 | 0.904 | 0.993 | 11.439 | 0.100 | 1.104 / 1.095 | 3.262 / 3.004 |
| `csv-in-indexed` | 3.598 | — | 4.899 | 5.375 | 2.943 | — | 1.356 / 1.376 |
| `csv-out-indexed` | 0.365 | — | 1.034 | 11.700 | 0.100 | — | 2.783 / 2.841 |
| `binary-in-indexed` | 3.525 | — | 4.431 | 4.960 | 2.592 | — | 1.256 / 1.255 |
| `binary-out-indexed` | 0.347 | — | 0.819 | 11.343 | 0.118 | — | 2.353 / 2.281 |
| `json-out-indexed` | 0.863 | — | 1.305 | 11.500 | 0.131 | — | 1.494 / 1.364 |

### `reflection`

| Case | C CPU | P35 CPU | P36 CPU | P36 elapsed | P36 MB | P36/P35 | P36/C |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `point-table` | 4.058 | — | 1.656 | 4.545 | 0.458 | — | 0.394 / 0.383 |
| `point-columns` | 19.995 | — | 2.614 | 6.816 | 0.916 | — | 0.127 / 0.119 |
| `miss-columns` | 21.007 | — | 2.679 | 6.308 | 1.603 | — | 0.127 / 0.110 |
| `array-lookup` | 75.962 | — | 2.324 | 6.181 | 1.144 | — | 0.031 / 0.028 |
| `list-columns` | 22.283 | — | 7.045 | 31.193 | 5.030 | — | 0.313 / 0.305 |
| `system-columns` | 23.069 | — | 2.367 | 8.126 | 1.014 | — | 0.101 / 0.091 |
| `keys-join` | 12.838 | — | 4.404 | 7.916 | 4.383 | — | 0.342 / 0.331 |
| `control-attributes` | 1.391 | 8.446 | 2.049 | 6.029 | 0.622 | 0.254 / 0.241 | 1.566 / 1.524 |
| `control-class-oid` | 1.111 | 2.648 | 2.136 | 5.551 | 0.557 | 0.827 / 0.621 | 1.960 / 1.524 |
| `control-class-missing` | 1.118 | 2.432 | 1.893 | 5.134 | 0.524 | 0.768 / 0.620 | 1.721 / 1.642 |
| `control-class-all` | 1.217 | 2.169 | 2.052 | 5.160 | 1.666 | 0.934 / 0.834 | 1.690 / 1.563 |
| `control-att-all` | 2.183 | 5.390 | 3.870 | 7.053 | 4.020 | 0.718 / 0.662 | 1.749 / 1.680 |
| `control-classes` | 1.164 | 2.664 | 2.233 | 5.750 | 0.557 | 0.821 / 0.692 | 1.890 / 1.651 |
| `control-lookup` | 0.967 | 2.057 | 2.163 | 5.317 | 0.393 | 1.137 / 0.850 | 2.187 / 1.774 |

### `databases`

| Case | C CPU | P35 CPU | P36 CPU | P36 elapsed | P36 MB | P36/P35 | P36/C |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `trivial` | 4.641 | 10.929 | 10.985 | 38.644 | 1.370 | 1.068 / 1.032 | 2.470 / 3.699 |
| `db-id` | 9.201 | 13.844 | 15.549 | 42.840 | 3.760 | 1.145 / 1.111 | 1.721 / 2.475 |
| `db-name` | 9.230 | 17.033 | 17.813 | 45.386 | 4.051 | 1.052 / 1.053 | 1.951 / 3.040 |
| `db-session` | 9.616 | 17.990 | 19.350 | 47.143 | 4.285 | 1.088 / 1.079 | 2.017 / 3.170 |
| `db-size` | 9.142 | 15.340 | 15.250 | 41.321 | 3.889 | 1.012 / 1.085 | 1.678 / 2.554 |
| `schema-att` | 13.912 | 75.973 | 23.819 | 58.426 | 5.694 | 0.314 / 0.316 | 1.739 / 2.676 |
| `read` | 8.717 | 30.537 | 30.794 | 59.146 | 7.347 | 0.995 / 1.043 | 3.438 / 5.429 |
| `range` | 12.243 | 35.370 | 35.559 | 76.981 | 8.604 | 1.019 / 1.001 | 2.917 / 3.326 |
| `sql-create-drop` | 10.535 | — | 0.604 | 0.931 | 0.158 | — | 0.054 / 0.052 |

### `publication`

| Case | C CPU | P35 CPU | P36 CPU | P36 elapsed | P36 MB | P36/P35 | P36/C |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `idle-insert` | 0.679 | 1.054 | 1.141 | 1.328 | 0.458 | 1.119 / 0.921 | 1.666 / 1.692 |
| `idle-update` | 0.766 | 1.324 | 1.383 | 1.587 | 0.551 | 1.042 / 0.959 | 1.857 / 1.822 |
| `idle-delete` | 0.156 | 0.316 | 0.358 | 0.549 | 0.159 | 1.111 / 1.044 | 2.356 / 2.207 |
| `raw-insert` | 0.654 | 8.016 | 6.399 | 6.650 | 2.061 | 0.808 / 0.799 | 9.716 / 9.569 |
| `raw-update` | 0.772 | 10.971 | 9.285 | 9.515 | 3.144 | 0.855 / 0.860 | 12.314 / 12.570 |
| `raw-delete` | 0.183 | 5.226 | 3.679 | 3.904 | 6.385 | 0.708 / 0.717 | 20.100 / 19.970 |
| `published-insert` | 0.629 | 9.113 | 6.610 | 6.856 | 2.264 | 0.720 / 0.723 | 10.729 / 10.075 |
| `published-update` | 0.767 | 12.106 | 9.324 | 9.604 | 3.300 | 0.769 / 0.780 | 12.434 / 12.280 |
| `published-delete` | 0.183 | 6.419 | 3.974 | 4.218 | 6.493 | 0.605 / 0.635 | 23.997 / 22.616 |
| `filtered-insert` | 0.634 | 9.153 | 6.746 | 6.989 | 2.192 | 0.735 / 0.745 | 10.725 / 11.000 |
| `filtered-update` | 0.759 | 12.190 | 9.833 | 10.121 | 3.320 | 0.798 / 0.804 | 12.728 / 12.948 |
| `filtered-delete` | 0.180 | 6.393 | 3.995 | 4.227 | 6.487 | 0.632 / 0.633 | 23.919 / 21.913 |
| `holdout-insert` | 0.718 | 11.207 | 7.060 | 7.359 | 2.665 | 0.636 / 0.627 | 10.176 / 10.143 |
| `holdout-update` | 0.840 | 14.603 | 10.329 | 10.592 | 4.006 | 0.709 / 0.710 | 12.351 / 12.405 |
| `holdout-delete` | 0.182 | 6.721 | 4.278 | 4.488 | 6.563 | 0.642 / 0.630 | 23.892 / 21.877 |

### `booleans`

| Case | C CPU | P35 CPU | P36 CPU | P36 elapsed | P36 MB | P36/P35 | P36/C |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `plain-sum` | 5.025 | 10.132 | 10.410 | 14.694 | 0.749 | 1.026 / 1.032 | 2.057 / 2.069 |
| `plain-expr` | 3.483 | 15.054 | 13.101 | 16.109 | 0.589 | 0.881 / 0.845 | 3.776 / 3.491 |
| `group-expr` | 3.255 | 27.390 | 12.165 | 14.486 | 4.715 | 0.446 / 0.436 | 3.875 / 3.970 |
| `group-neg` | 3.494 | 20.012 | 11.370 | 16.650 | 4.485 | 0.574 / 0.571 | 3.283 / 3.133 |
| `sort-null` | 2.113 | 4.581 | 3.312 | 29.170 | 1.605 | 0.729 / 0.704 | 1.565 / 1.509 |
| `sort-wide` | 1.798 | 3.876 | 3.760 | 30.702 | 1.735 | 0.973 / 0.932 | 2.098 / 1.922 |
| `moving-sum` | 38.655 | 5.856 | 5.535 | 30.405 | 2.041 | 0.961 / 0.924 | 0.144 / 0.140 |
| `plain-bool` | 5.137 | — | 12.971 | 17.243 | 0.718 | — | 2.572 / 2.517 |
| `group-bool` | 3.378 | — | 10.528 | 15.388 | 3.437 | — | 3.127 / 3.153 |
| `moving-bool` | 3.899 | — | 5.002 | 29.621 | 1.975 | — | 1.305 / 1.265 |
| `filtered-bool` | 2.126 | — | 2.977 | 14.940 | 1.076 | — | 1.376 / 1.366 |

</details>
