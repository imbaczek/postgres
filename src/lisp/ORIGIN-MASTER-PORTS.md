# P34 origin/master port and regression review

The reference for this pass is upstream PostgreSQL `8a892d6cbd1`, compared
with pg-lisp at `5ff2e4be9157`. The C tree was not merged into `src/lisp/`.
Each behavior below was implemented or tested against its matching SQL,
protocol, catalog, or recovery boundary.

## Confirmed behavior ports

| Priority | Upstream C | Native change | Verification |
| --- | --- | --- | --- |
| P0 | `bdebf05ab9a` | `8bb96691411` commits an implicit extended pipeline at the next simple Query boundary | Two-session wire and crash cases |
| P1 | `230af8217c1` | `369e58e5824` caches an initial NULL `ntile` argument | 367 window cases, with volatile and error controls |
| P1 | `cb94cb4124c` | `0e7c0a3fa2a` advances by characters in multibyte `SIMILAR TO` classes | SQL parity and 119 regex Rove tests |
| P1 | `2bccda98aca` | `7777a9f24ca` validates the final file setting after a superseding assignment | 197 startup and reload checks |

The checkout's older C binary still returns NULL for `substring('éx'
SIMILAR '[é]%' ESCAPE '🦉')`. The fixed `cb94cb4124c` translator matches
`éx`; the transactional catalog fixture now expects that upstream behavior.

The existing mixed-index assertion was corrected in `2365587be37`. Both
plain and index-only paths are forced at the intended visibility state, and
the 254 paired statements complete against C.

## Security and dependencies

Upstream `1b7e95c5d76` exposed the need to authorize every expanded
VACUUM/ANALYZE target before its relation wait and again after the wait.
The native implementation now persists each relation's owner and explicit
ACL, including separate partition owners. The bootstrap `postgres` role can
transfer ownership and GRANT/REVOKE MAINTAIN. Eligible LOGIN roles with an
owned table, inherited MAINTAIN grant, or inherited `pg_maintain` membership
can connect for VACUUM and ANALYZE only. Mixed SQL is rejected before its
first statement, and rights are rechecked on every execution. Catalog
admission reads owner and ACL under one lock to avoid a torn publication.
The paired test covers 74 catalog and SQL checks, a physical clone, live
revocation, mixed-statement rejection, and extended-protocol utilities.

Upstream `16951c4ef81` was selectively ported in `18379f2380c`.
`build-client.sh` builds matching libpq, psql, and the verifier helper from
this checkout. The server and `bin/initdb` resolve that packaged library
instead of silently taking the system version. Unicode bootstrap and role
password fixtures, SCRAM padding controls, login rotation, and restart were
checked with the checkout client. CI builds the same tools from its C
reference build.

## Recovery and concurrency scenarios

These are native invariant tests inspired by the highest-value upstream
regressions. They do not copy C WAL records or test mechanics that pg-lisp
does not have.

| Group | Upstream C examples | Native result |
| --- | --- | --- |
| Double-crash standby | `316196181dd`, `5466252798a`, `65ac47ad684`, `7a473b426b4`, `bd97ae1a9c2` | `314b40cda39` and `f0fcc1d61b2` preserve the unallocated XID across standby resets and fail closed on a short primary CLOG until validated redo. Cuts cover progress and restartpoint publication. |
| Visibility and index redo | `126142616fd`, `9526a195492`, `5fb7b34d541` | `dc1f7b482f8` repairs divergent visibility maps during an explicit heap scan and replays compact/full images; BRIN insertion and removal controls remain in the physical suite. |
| Restore and promote | `92affd60ad6`, `248ecaffc87`, `2f2e51e9a28`, `523d2897d31` | `6007c3c15b6` tests forked restores, truncation followed by re-extension, and short backup reads, with fresh-backup comparisons. |
| Index publication | `8cfc2bdf314`, `bae27968b76`, `c5a0f8332ec`, `70fc594194b`, `36b0c95ba96` | `e8f63b6c47d` holds old snapshots through native index/partition races and checks invisible TOAST ID reuse. |
| Logical handoff | `4931dab89d3`, `ce10389d637`, `bc85373ff13`, `fc2e4dcafc4` | `5bd91ed4667` checks activation, last-commit delivery, and slot replacement by identity across the copy handoff. |

Upstream tests for 2PC, tablespaces, failover logical slots, parallel BRIN/GIN
workers, and standalone `pg_receivewal` remain feature-dependent controls.
The supported paths above have direct native tests; no storage or WAL format
was imported from C.

## Performance decisions

Upstream `7b26e7981ae` suggested indexing child CHECK constraints during
wide ATTACH. Native `e0590680897` keeps the canonical expression and
validation checks while replacing repeated child-list walks with one name
index. On the isolated tmpfs, at 4,096 constraints the median native backend
CPU fell from 142.186 to 47.528 ms, versus 83.784 ms for fetched C. At 1,024
constraints it fell from 16.147 to 9.791 ms, versus 18.634 ms for C. A
reordered-column 128-constraint holdout was 1.612 to 1.670 ms; both are below
the C 2.048 ms result. The 4,096-case ready/peak RSS was 149.102/218.949 MiB
after the change, for 69.848 MiB growth versus C's 13.789/93.973 MiB and
80.184 MiB growth.

For upstream `f4b9d6ebb18` and `d1381d4e831`, the existing native bounded
leaf TID puller and heap page handle were retained. A fresh five-sample,
50,000-row, 160-query matrix put forced ASCII `varchar(127)` heap-scan range
CPU at 2.879, 2.952, 3.030, and 2.891 times fetched C for 0, 25, 75, and
100 percent visibility. The four-cell median is below 3 times C; individual
samples overlap that boundary. The int4 and int8 holdouts were 2.343 and
2.342 times C. Automatic plans were about 1.45 times C. Median ASCII ready
and peak RSS were 149.95 and 212.17 MiB, a 61.73 MiB increase versus C's
14.39 and 67.37 MiB, a 53.01 MiB increase. No index-path change was justified
by this noisy borderline result.

One delegated-maintenance opportunity was clear: a 256-leaf admission pass
rebuilt the same role inheritance closure for every leaf. Capturing it once
under catalog exclusion cut a 2,560-check kernel from about 3.0 ms and 11 MB
allocated to 0.18 ms and near-zero allocation. Paired 256-leaf ANALYZE
medians fell from 1.545 to 0.955 ms of native server CPU; a 32-leaf holdout
fell from 0.349 to 0.318 ms. Permissions still refresh after every lock wait.

A paired bootstrap-role holdout also improved: 32-leaf ANALYZE median server
CPU fell from 0.381 to 0.346 ms, and 256-leaf CPU from 1.980 to 1.896 ms.
Neither run showed measurable peak RSS growth after its first iteration.

The fetched C build returns a different result for an existing volatile
`nextval()` grouped-expression fixture: three rows containing 4 and a final
sequence value of 4, versus 1, 2, 3 and a final value of 3 in the checkout C
reference and pg-lisp. The checkout-reference extended wire suite passes.
This difference is recorded for a separate SQL-semantics review rather than
silently changing the expected result.

CI's psql 16 matrix exposed a timing-sensitive Psycopg pipeline assertion on
the C reference. The test now checks transaction status after pipeline exit
drains the final protocol response. Forty repeated runs on each server and a
full 183-scenario paired local matrix passed.
