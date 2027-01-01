# pg-lisp compatibility with PostgreSQL

**[Open the searchable matrix](compatibility.html)** · 1 January 2027 ·
[PostgreSQL 20devel and pg-lisp at `0289902aa22`](https://github.com/imbaczek/postgres/tree/0289902aa2278a5bd09dc283244958a65589a0d1)

Open `src/lisp/compatibility.html` in a browser. On GitHub, download the raw
file first. The table works offline with JavaScript enabled. Press `/` to
search, filter by area, manual section, status or evidence, then open a row
for examples, results, fixtures and pinned source links. You can bookmark
filters and export all matching rows as CSV.

## What works and where it stops

| Start here | Findings from this checkout |
| --- | --- |
| [SQL commands](compatibility.html#area=SQL+commands) · [Clauses](compatibility.html#area=SQL+clauses) | Of 185 command pages, 5 matched within scope, 56 have working subsets and 124 were missing. [SELECT](compatibility.html#chapter=sql-commands&section=sql-select) supports joins and windows with restrictions. SQL PREPARE is absent even though wire Parse and Bind work. |
| [Writes](compatibility.html#area=Queries+%26+DML) · [Indexes](compatibility.html#area=Indexes) | MERGE and ordinary upserts work. [ON CONFLICT](compatibility.html#id=clause.insert.inference) failed to infer partial and expression indexes. B-tree, JSONB and trigram GIN, and selected BRIN classes work. |
| [Tables](compatibility.html#chapter=sql-commands&section=sql-createtable) · [Constraints](compatibility.html#area=Tables+%26+constraints) | Range partitioning takes one bigint, timestamp or timestamptz key. [Dropping a foreign key](compatibility.html#id=clause.altertable.drop-constraint) returned 42704 and the key stayed enforced. |
| [Transactions](compatibility.html#area=Transactions+%26+locks) · [Access](compatibility.html#area=Access+%26+roles) | Read Committed and Repeatable Read visibility checks matched. SERIALIZABLE and SELECT FOR UPDATE failed. Per-table ownership and MAINTAIN work within restricted login and privilege paths. |
| [psql](compatibility.html#area=psql) · [Wire protocol](compatibility.html#area=Wire+protocol) | Named binds, pipelines and default text COPY worked. [Explicit FORMAT TEXT](compatibility.html#id=clause.copy.plain) failed. A [3.2 startup](compatibility.html#id=wire.BackendKeyData) returned a four-byte cancellation key on Lisp versus 32 bytes on C. |
| [Catalogs](compatibility.html#area=System+catalogs) · [Settings](compatibility.html#area=Configuration) | Some catalog descriptors have empty row sources. All 64 documented information schema views failed lookup. SHOW recognized 83 of 432 settings, including 11 stubs. Eleven other names were unavailable in both builds. |
| [Backup and WAL](compatibility.html#area=WAL+%26+backup) · [Logical replication](compatibility.html#area=Logical+replication) | Backup, PITR and physical replication require native files and protocols. Selected pgoutput streams work. SQL-managed subscriptions are absent. A [filtered publication](compatibility.html#id=logical-replication-row-filter) entered streaming mode but failed on the first changes. |
| [Contrib](compatibility.html#area=Contrib+modules) | Built-in subsets of pg_trgm and pg_stat_statements work. The native backend has no CREATE EXTENSION lifecycle. |

## How to interpret the counts

The **2,810 feature entries** include individual options, routine families
and entire subsystems. They have different weights. The totals describe the
inventory and cannot be converted into a percentage of PostgreSQL support.

| Status | Entries | Meaning |
| --- | ---: | --- |
| Full / parity | 40 | Matched C for the stated scope and checks. |
| Partial | 1,052 | A useful path works, with restrictions or limited verification. |
| Stub / planned | 28 | A placeholder, accepted setting or descriptor lacks the corresponding behavior. No release commitment is implied. |
| Missing | 1,595 | The documented operation failed or the implementation path is absent. |
| N/A · internal | 95 | C-specific internals, client-local behavior, background material or build-dependent exclusions. |

The separate indexes compare [847 keywords](compatibility.html#view=keywords)
in four alias positions, [263 condition names](compatibility.html#view=conditions)
in explicit PL/pgSQL handlers and [292 wait events](compatibility.html#view=waits)
by activity label. [755 SQL:2023 identifiers](compatibility.html#view=standard)
link **C's declarations** to related Lisp evidence. They do not establish
pg-lisp conformance.

## Evidence and limits

The inventory follows [the manual](../../doc/src/sgml/postgres.sgml), its
entity lists and the [generated tables](../../doc/src/sgml/Makefile). It maps
70 chapters, 15 appendices, all 2,041 numbered sections and 311 reference
pages. Related sections, overloads and client-only options can share a row.

Probes used disposable Linux clusters, threaded SBCL and C tools built from
the same tree. Ordinary SQL checks compared text rows, result type OIDs,
command tags or SQLSTATE. Other checks measured descriptor shape, wire
messages, stream behavior and client output. The report distinguishes
source review from observations. A successful lookup or empty result
alone cannot prove behavior. Referenced suites were not all rerun.

The HTML contains 6,154 recorded observations across the table and indexes.
Some examples abbreviate large inputs or omit local paths.
Use disposable databases for reproduction. See **How to read this** in the
report for build variants and comparison limits.

In a checkout containing the pinned commit, run
`python3 src/lisp/t/check-compatibility.py` from the repository root to verify
the embedded inventory, source locations, index links and summary counts.
The checker reads Git objects and does not execute the examples.
