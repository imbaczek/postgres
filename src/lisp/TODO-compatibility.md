# PostgreSQL compatibility priorities

The [matrix](COMPATIBILITY.md) records the evidence. This order is an
engineering judgement for applications, migration tools and operators.
We have no deployment telemetry. A write that succeeds with the wrong
semantics comes first. Next come common blockers with small, testable fixes.
Effort includes concurrency, rollback and recovery where applicable.

| Rank | Gap and next check | Impact and trade-off | Effort |
| ---: | --- | --- | --- |
| 1 | [Upsert targets](compatibility.html#id=clause.insert.inference) and [collations](compatibility.html#id=clause.insert.opclass) | A mismatched target can silently skip a write. Soft-delete and case-insensitive keys need partial and expression indexes. Reuse index matching and predicate proofs. | Medium |
| 2 | [DROP CONSTRAINT](compatibility.html#id=clause.altertable.drop-constraint) for foreign keys | Migrations cannot replace a relationship. Check enforcement from both tables, including after rename, rollback and restart. | Small–medium |
| 3 | [Client COPY options](compatibility.html#id=clause.copy.plain) | Loaders spelling out the default format fail before sending data. Start with text, then [CSV](compatibility.html#id=clause.copy.csv), NULLs and headers. Compare bytes and aborted loads in both directions. | Small for text, medium for CSV |
| 4 | [Schema discovery](compatibility.html#id=rel.information_schema.columns) | ORMs need tables, columns, defaults and keys before issuing DML. Derive rows from live catalogs, check visibility and compare real reflection queries. | Medium |
| 5 | [Database selection](compatibility.html#id=connect.dbname) | A typo can create a persistent database. Provide explicit creation and adjust bootstrap and client fixtures before rejecting unknown names with 3D000. | Medium–large |
| 6 | [Publication filters](compatibility.html#id=logical-replication-row-filter) | A stream can start and fail at the first change. Keep rejection safe until initial copy, UPDATE transitions, restart and multiple publications agree. | Large |
| 7 | [Row locks](compatibility.html#id=locking-rows) | Work queues need FOR UPDATE, NOWAIT and SKIP LOCKED. Qualify blocking, visibility rechecks, savepoints and deadlock handling together. | Large |
| 8 | [Identity columns](compatibility.html#id=ddl-identity-columns) and [generated values](compatibility.html#id=ddl-generated-columns) | Common migration DDL needs sequence ownership, override rules and consistent values across INSERT, UPDATE, COPY and replay. | Large |
| 9 | [SQL PREPARE](compatibility.html#id=sql-prepare) and EXECUTE | Useful for scripts and poolers. Driver-level Parse and Bind already work. Share their parameter, plan invalidation and cleanup rules. | Medium |
| 10 | [Serializable isolation](compatibility.html#id=xact-serializable) | Keep rejecting unsupported isolation. A correct implementation needs dependency tracking and concurrent write-skew tests. | Very large |

Recheck the order when a client workload exposes a new failure. For each
change, compare success and error paths with the checkout's C server, check
the resulting data, and refresh the affected examples in the matrix.
