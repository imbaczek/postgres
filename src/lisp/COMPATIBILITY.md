# pg-lisp compatibility with PostgreSQL

**[Open the searchable matrix](compatibility.html)** · 2 January 2027 ·
[PostgreSQL 20devel and pg-lisp at `8a98d587ba5`](https://github.com/imbaczek/postgres/tree/8a98d587ba5e0d25ca9e3b01358afb893bf4ddf8)

Open `src/lisp/compatibility.html` in a browser. On GitHub, download the raw
file first. The table works offline with JavaScript enabled. Press `/` to
search, filter by area, manual section, status or evidence, then open a row
for examples, results, fixtures and pinned source links. You can bookmark
filters and export all matching rows as CSV.

The [ranked roadmap](TODO-compatibility.md) starts with writes, migrations,
bulk transfer, schema discovery, database selection and logical replication.
Direct ORM tests then exposed additional metadata and SQL gaps.
Since [the first inventory](https://github.com/imbaczek/postgres/blob/c6421ee4b98/src/lisp/COMPATIBILITY.md),
44 missing entries gained working paths and two reached stub status.
Publication row filters moved from a stub to a tested subset.
See the [client checks](t/interop/CLIENT-CAPABILITIES.md) and
[paired benchmarks](BENCHMARKING-compatibility.md).

## What works and where it stops

| Start here | Findings from this checkout |
| --- | --- |
| [SQL commands](compatibility.html#area=SQL+commands) · [Clauses](compatibility.html#area=SQL+clauses) | Of 185 command pages, 5 matched within scope, 58 have working subsets and 122 were missing. [SELECT](compatibility.html#chapter=sql-commands&section=sql-select) supports joins and windows with restrictions. SQL PREPARE is absent even though wire Parse and Bind work. |
| [Writes](compatibility.html#area=Queries+%26+DML) · [Indexes](compatibility.html#area=Indexes) | [ON CONFLICT](compatibility.html#id=clause.insert.inference) infers supported expression and partial indexes and checks explicit collation and operator class. Complex predicate proofs and DO SELECT remain limited or unavailable. |
| [Tables](compatibility.html#chapter=sql-commands&section=sql-createtable) · [Constraints](compatibility.html#area=Tables+%26+constraints) | [Dropping a foreign key](compatibility.html#id=clause.altertable.drop-constraint) and replacing it atomically work, including savepoint rollback. Range partitioning takes one bigint, timestamp or timestamptz key. |
| [Databases](compatibility.html#id=manage-ag-overview) | Connect to postgres first. An unknown name returns 3D000. CREATE and DROP work with restrictions, including empty, idle templates and protection for active databases. |
| [Transactions](compatibility.html#area=Transactions+%26+locks) · [Access](compatibility.html#area=Access+%26+roles) | Read Committed and Repeatable Read visibility checks matched. SERIALIZABLE and SELECT FOR UPDATE failed. Per-table ownership and MAINTAIN work within restricted login and privilege paths. |
| [psql](compatibility.html#area=psql) · [Wire protocol](compatibility.html#area=Wire+protocol) | Named binds and pipelines work. [COPY](compatibility.html#id=sql-copy) transfers text, CSV and binary in both directions and exports JSON. No FREEZE or error skipping. A [3.2 startup](compatibility.html#id=wire.BackendKeyData) still returned a shorter cancellation key. |
| [Catalogs](compatibility.html#area=System+catalogs) · [Settings](compatibility.html#area=Configuration) | 19 of 64 documented information schema views are queryable. [Columns](compatibility.html#id=rel.information_schema.columns) include defaults and typmods. Simple native views report read-only columns. SHOW recognized 83 of 432 settings, including 11 stubs. |
| [ORM discovery](t/interop/CLIENT-CAPABILITIES.md#orm-checks) · [Functions](compatibility.html#area=Functions+%26+operators) | SQLAlchemy and Django matched 32 of 35 C results, up from 8. Parallel `unnest` in FROM, `generate_subscripts` and Boolean aggregates work. [SERIAL](compatibility.html#id=type.serial) and [identity](compatibility.html#id=ddl-identity-columns) still block automatic keys. |
| [Backup and WAL](compatibility.html#area=WAL+%26+backup) · [Logical replication](compatibility.html#area=Logical+replication) | Native files are required for backup, PITR and physical replication. [Filtered pgoutput](compatibility.html#id=logical-replication-row-filter) passed snapshot and streaming tests with C on either side. The worker rejects an [incomplete INSERT from C](REPLICATION-COMPATIBILITY.md#unchanged-external-values). SQL-managed subscriptions are absent. |
| [Contrib](compatibility.html#area=Contrib+modules) | Built-in subsets of pg_trgm and pg_stat_statements work. The native backend has no CREATE EXTENSION lifecycle. |

## How to interpret the counts

The **2,810 feature entries** include individual options, routine families
and entire subsystems. They have different weights. The totals describe the
inventory and cannot be converted into a percentage of PostgreSQL support.

| Status | Entries | Meaning |
| --- | ---: | --- |
| Full / parity | 42 | Matched C for the stated scope and checks. |
| Partial | 1,095 | A useful path works, with restrictions or limited verification. |
| Stub / planned | 29 | A placeholder, accepted setting or descriptor lacks the corresponding behavior. No release commitment is implied. |
| Missing | 1,549 | The documented operation failed or the implementation path is absent. |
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

The HTML contains 6,288 recorded observations across the table and indexes.
Some examples abbreviate large inputs or omit local paths.
Use disposable databases for reproduction. See **How to read this** in the
report for build variants and comparison limits.

In a checkout containing the pinned commit, run
`python3 src/lisp/t/check-compatibility.py` from the repository root to verify
the embedded inventory, source locations, index links and summary counts.
The checker reads Git objects and does not execute the examples.
