# PostgreSQL compatibility priorities

The [matrix](COMPATIBILITY.md) records the evidence. This order is an
engineering judgement for applications, migration tools and operators.
We have no deployment telemetry. A write that succeeds with the wrong
semantics comes first. Next come common blockers with small, testable fixes.
Effort includes concurrency, rollback and recovery where applicable.

## P36 first pass

| Rank | Gap | Why this order | Effort | Result |
| ---: | --- | --- | --- | --- |
| 1 | [Upsert targets](compatibility.html#id=clause.insert.inference) and [collations](compatibility.html#id=clause.insert.opclass) | A mismatched target could silently skip a write. Reuse index matching and predicate proofs for soft deletes and case-insensitive keys. | Medium | Supported predicates and expressions now infer indexes. Mismatched collations and operator classes fail. |
| 2 | [Foreign key replacement](compatibility.html#id=clause.altertable.drop-constraint) | A common migration failed. Reuse staged catalog changes to keep enforcement on both tables through rollback and restart. | Small–medium | DROP and atomic replacement work, including renamed keys and savepoints. |
| 3 | [Client COPY](compatibility.html#id=sql-copy) | Spelling out the default format broke bulk loaders. One parser and frame path serve psql and drivers. | Medium | Text, CSV and binary work both ways, plus JSON output. Only UTF8 and STOP. |
| 4 | [Schema discovery](compatibility.html#id=rel.information_schema.columns) | ORM reflection needs tables, columns, defaults and keys before the first write. Project them from live catalogs. | Medium | 19 views are queryable, including the domain metadata used in reflection. Simple views remain read-only and 45 views are missing. |
| 5 | [Database selection](compatibility.html#id=connect.dbname) | A typo created a persistent database. Removing that behavior required explicit creation, crash-safe deletion and standby checks. | Medium–large | Missing names get 3D000. CREATE needs an empty, idle template. DROP protects active users. |
| 6 | [Publication filters](compatibility.html#id=logical-replication-row-filter) | A stream could start and fail on the first change. Initial copy, UPDATE transitions and replay must agree before the subscriber records progress. | Large | Standard filtered copy and streaming work within the restricted predicate and table rules. |
| 7 | [ORM discovery](compatibility.html#id=rel.pg_catalog.pg_index), [parallel arrays](compatibility.html#id=fn.array.unnest) and [Boolean aggregates](compatibility.html#id=fn.aggregate.bool_and) | Running the clients exposed more blockers after the first schema queries worked. Shared metadata and SQL changes unlocked reflection across two frameworks. | Medium | [SQLAlchemy and Django](t/orm-compatibility.py) match 32/35 C checks with both SQLAlchemy drivers, up from 8/35. Generated keys block all three remaining checks. |

See the [paired checks](t/interop/README.md#paired-application-compatibility)
and [measurements](BENCHMARKING-compatibility.md) for the limits of this pass.

## Next priorities

| Rank | Gap and next check | Impact and trade-off | Effort |
| ---: | --- | --- | --- |
| 8 | [SERIAL](compatibility.html#id=type.serial) and [identity columns](compatibility.html#id=ddl-identity-columns) | Both SQLAlchemy drivers create and insert in one transaction. Stage sequence ownership and the first value with the table. Check rollback, name races, DROP, recovery and logical bootstrap before adding Django’s BY DEFAULT identity and override rules. | Large |
| 9 | [Row locks](compatibility.html#id=locking-rows) | Work queues need FOR UPDATE, NOWAIT and SKIP LOCKED. Qualify blocking, visibility rechecks, savepoints and deadlock handling together. | Large |
| 10 | [SQL PREPARE](compatibility.html#id=sql-prepare) and EXECUTE | Useful for scripts and poolers. Driver-level Parse and Bind already work. Share their parameter, plan invalidation and cleanup rules. | Medium |
| 11 | [Serializable isolation](compatibility.html#id=xact-serializable) | Keep rejecting unsupported isolation. A correct implementation needs dependency tracking and concurrent write-skew tests. | Very large |

Recheck the order when a client workload exposes a new failure. For each
change, compare success and error paths with the checkout's C server, check
the resulting data, and refresh the affected examples in the matrix.
