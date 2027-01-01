"""C comparisons for unique index inference, including extended Parse and Bind."""

from returning_portals import bind, compare, execute, parse
from subqueries import paired_statement as paired


def check_ordering(peers):
    def run(sql, error=None):
        return paired(peers, sql, error)

    run("CREATE TABLE arb_keys (id int PRIMARY KEY, label text, amount int)")
    run('CREATE UNIQUE INDEX arb_c ON arb_keys (label COLLATE "C" text_ops) INCLUDE (amount)')
    run("ALTER TABLE arb_keys ALTER COLUMN label TYPE int USING label::int", "42804")
    run('CREATE UNIQUE INDEX arb_ci ON arb_keys ((lower(label) COLLATE "C"))')
    run("INSERT INTO arb_keys VALUES (1,'one',1)")
    for predicate in ("true OR 1/0=0", "false AND 1/0=0", "NOT (false AND 1/0=0)"):
        run("INSERT INTO arb_keys VALUES (1) ON CONFLICT (id) WHERE " + predicate + " DO NOTHING")
    for predicate in ("1/0=0 OR true", "NULL::bool AND 1/0=0", "id=1/0"):
        run("INSERT INTO arb_keys VALUES (1) ON CONFLICT (id) WHERE " + predicate + " DO NOTHING",
            "22012")
    insert = "INSERT INTO arb_keys VALUES (2,'one',42) ON CONFLICT "
    update = " DO UPDATE SET amount = excluded.amount RETURNING old.amount, new.amount"
    for key in ('label COLLATE "default"', '(label COLLATE "C")', 'label, amount',
                'lower(label) COLLATE "default"', '(lower(label) COLLATE "C")'):
        run(insert + f"({key})" + update, "42P10")
    assert run("SELECT amount FROM arb_keys") == [["1"]]
    assert run(insert + '(label COLLATE "C" varchar_ops)' + update) == [["1", "42"]]
    for key in ('lower(label)', 'lower(label) COLLATE "C"', '(lower(label) COLLATE "default")',
                'lower(label COLLATE "default")'):
        assert run(insert + f"({key})" + update) == [["42", "42"]]
    run("ALTER TABLE arb_keys ADD CONSTRAINT arb_constraint UNIQUE USING INDEX arb_c", "42809")
    run('CREATE INDEX arb_bad ON arb_keys (id COLLATE "C")', "42804")
    run("CREATE INDEX arb_bad ON arb_keys (id text_ops)", "42804")
    run('CREATE UNIQUE INDEX arb_twice ON arb_keys (label COLLATE "POSIX", label COLLATE "C")')
    run(insert + '(label COLLATE "POSIX") DO NOTHING')
    run(insert + '(label COLLATE "C", label COLLATE "POSIX") DO NOTHING')


def check_ordering_catalog(peers):
    for name in ("arb_c", "arb_ci", "arb_twice"):
        paired(peers, f"SELECT pg_get_indexdef('{name}'::regclass)")
        paired(peers, "SELECT indkey, indcollation, indoption, indexprs IS NULL, "
               "pg_get_expr(indexprs,indrelid), pg_get_expr(indexprs,indrelid,true) "
               f"FROM pg_index WHERE indexrelid='{name}'::regclass")
        paired(peers, "SELECT attnum,attcollation FROM pg_attribute "
               f"WHERE attrelid='{name}'::regclass AND attnum > 0 ORDER BY attnum")


def check_bind(peers):
    name = b"live_name"
    sql = ("INSERT INTO arb VALUES (9,'ALPHA',2,0) ON CONFLICT (lower(label)) "
           "WHERE active >= $1 DO NOTHING RETURNING id")
    assert compare(peers, [parse(sql, name=name)], sql) == [(b"1", b""), (b"Z", b"I")]
    for bound in (b"1", b"0", b"2", None, b"1"):
        frames = [bind([], [bound], statement=name), execute()]
        messages = compare(peers, frames, ("bind", bound))
        if bound is None or bound == b"0":
            # Parse succeeded, the unmatched arbiter must fail at Bind.
            assert [kind for kind, body in messages] == [b"E", b"Z"], messages
            assert messages[0][1][0] == "42P10", messages
        else:
            assert messages == [(b"2", b""), (b"C", b"INSERT 0 0\0"), (b"Z", b"I")], messages
    # An index published between Parse and Bind changes the valid targets.
    paired(peers, "DROP INDEX arb_expr")
    messages = compare(peers, [bind([], [b"1"], statement=name), execute()], "dropped")
    assert messages[0][0] == b"E" and messages[0][1][0] == "42P10", messages
    paired(peers, 'CREATE UNIQUE INDEX arb_replacement ON arb(lower(label)) WHERE active > 0')
    messages = compare(peers, [bind([], [b"1"], statement=name), execute()], "replacement")
    assert messages == [(b"2", b""), (b"C", b"INSERT 0 0\0"), (b"Z", b"I")], messages


def check_predicates(peers):
    def run(sql, error=None):
        return paired(peers, sql, error)

    run("CREATE TABLE arb_flags (email text, active bool, deleted_at timestamp, n int)")
    run("CREATE UNIQUE INDEX only_active ON arb_flags (email) WHERE active")
    run("CREATE UNIQUE INDEX only_present ON arb_flags (lower(email)) WHERE deleted_at IS NULL")
    run("CREATE UNIQUE INDEX only_numbered ON arb_flags ((n*2)) WHERE n IS NOT NULL")
    run("CREATE UNIQUE INDEX only_outer ON arb_flags ((n+(1+2))) WHERE n < 0 OR n > 5*2")
    run("INSERT INTO arb_flags VALUES ('abc',true,NULL,99)")
    sql = "INSERT INTO arb_flags VALUES ('abc',true,NULL,99) ON CONFLICT "
    for target in ("(email) WHERE active = true", "(email) WHERE true = active",
                   "(email) WHERE active <> false", "(email) WHERE NOT NOT active",
                   "(email) WHERE active OR false", "(email) WHERE active OR null",
                   "(lower(email)) WHERE NOT (deleted_at IS NOT NULL)",
                   "(lower(email)) WHERE deleted_at IS NULL OR (deleted_at IS NULL AND active)",
                   "((n*2)) WHERE n=1 OR n=2", "((n*2)) WHERE NULL::bool",
                   "((n*2)) WHERE n<>0 AND NOT active",
                   "((n+3)) WHERE n>20 OR n<0", "((n+3)) WHERE NOT (n<=20)",
                   "((n+(6/2))) WHERE n>(8+3)"):
        run(sql + target + " DO NOTHING")
    run(sql + "((n+1/0)) WHERE n>11 DO NOTHING", "22012")
    stmt = b"constant_key"
    prepared = sql + "((n+($1+1))) WHERE n>$2+1 DO NOTHING"
    assert compare(peers, [parse(prepared, name=stmt)], prepared) == [(b"1", b""), (b"Z", b"I")]
    for args in ([b"2", b"9"], [b"3", b"9"], [b"2", b"8"], [b"2", b"10"]):
        messages = compare(peers, [bind([], args, statement=stmt), execute()], args)
        if args[0] == b"2" and int(args[1]) >= 9:
            assert messages == [(b"2", b""), (b"C", b"INSERT 0 0\0"), (b"Z", b"I")], messages
        else:
            assert messages[0][0] == b"E" and messages[0][1][0] == "42P10", messages
    for target in ("(email) WHERE active = false", "(email) WHERE active IS NOT FALSE",
                   "(email) WHERE active IS TRUE", "(email) WHERE active OR n>0",
                   "(email) WHERE active AND false", "(email) WHERE active AND null",
                   "(email) WHERE active AND 1=2", "(email) WHERE active OR true",
                   "(email) WHERE active AND coalesce(null,false)",
                   "((n*2)) WHERE n>1 AND false IS TRUE",
                   "((n*2)) WHERE n=1 OR n IS NULL", "((n+3)) WHERE n>20 OR n=9"):
        run(sql + target + " DO UPDATE SET n=0", "42P10")
    assert run("SELECT n FROM arb_flags") == [["99"]]
    run("DROP TABLE arb_flags")


def check(peers):
    def run(sql, error=None):
        return paired(peers, sql, error)

    check_ordering(peers)
    check_reflection(peers)
    check_ordering_catalog(peers)
    check_predicates(peers)
    run('CREATE TABLE arb (id int PRIMARY KEY, label text COLLATE "C", '
        'active int, amount int CONSTRAINT arb_amount CHECK (amount >= 0))')
    run('CREATE UNIQUE INDEX arb_expr ON arb(lower(label)) WHERE active > 0')
    run("INSERT INTO arb VALUES (1,'Alpha',1,10)")
    insert = "INSERT INTO arb AS a VALUES (2,'ALPHA',1,42) ON CONFLICT "
    update = " DO UPDATE SET amount = excluded.amount RETURNING id, old.amount, new.amount"
    for target, state in (
        ('(lower(label))', "42P10"),
        ('(lower(label)) WHERE active >= 0', "42P10"),
        ('(lower(label) COLLATE "default") WHERE active > 0', "42P10"),
        ('(lower(label) text_pattern_ops) WHERE active > 0', "42P10"),
        ("(id int8_ops)", "42P10"),
        ("(id, id int2_ops)", "42P10"),
        ("(id unknown_ops)", "42704"),
        ("(id bad_schema.int4_ops)", "3F000"),
        ("(id DESC NULLS FIRST)", "42P10"),
        ("(id int4_ops(x=1))", "42P10"),
        ("(id) WHERE missing", "42703"),
        ("(id) WHERE (SELECT 1)>0", "0A000"),
        ("(sum(id))", "42803"),
        ("(id + 1)", "42601"),
        ("ON CONSTRAINT arb_amount", "42809"),
        ("ON CONSTRAINT arb_expr", "42704"),
        ("(id pg_catalog.int4_ops)", "23505"),
    ):
        run(insert + target + update, state)
    assert run("SELECT * FROM arb") == [["1", "Alpha", "1", "10"]]
    # A stronger target WHERE can infer the index. It must not be used to
    # filter the proposed row, which only satisfies the stored predicate.
    assert run(insert + '(lower(a.label) COLLATE pg_catalog."C" varchar_ops) '
               'WHERE a.active >= 3 AND a.id < 0' + update) == [["1", "10", "42"]]
    run(insert + "(pg_catalog.lower(label)) WHERE active > 0 "
        "DO UPDATE SET amount=99 WHERE excluded.active > 1")
    for value in ("0", "NULL"):
        run(f"INSERT INTO arb VALUES (2,'Alpha',{value},11) "
            "ON CONFLICT (lower(label)) WHERE active>0 DO NOTHING RETURNING id")
        assert run("DELETE FROM arb WHERE id=2 RETURNING amount") == [["11"]]
    assert run("SELECT amount FROM arb WHERE id=1") == [["42"]]
    check_bind(peers)
    run('CREATE FUNCTION arb_write(x text) RETURNS int BEGIN ATOMIC '
        'INSERT INTO arb(id,label,active) VALUES (10,x,1) '
        'ON CONFLICT (lower(label) COLLATE "C" text_ops) WHERE active > 0 '
        'DO UPDATE SET active=excluded.active RETURNING id; END')
    run("ALTER TABLE arb RENAME COLUMN label TO title")
    run("ALTER TABLE arb ADD COLUMN label text")
    for peer in peers:
        definition = peer.query("SELECT pg_get_functiondef('arb_write(text)'::regprocedure)")[0][0]
        assert "title" in definition and 'COLLATE "C"' in definition, definition
        peer.query(definition)
    assert run("SELECT arb_write('ALPHA')") == [["1"]]
    print("dml: expression, partial and parameterized conflict targets PASS", flush=True)


def check_restart(peers):
    check_ordering_catalog(peers)
    paired(peers, "INSERT INTO arb_keys VALUES (3,'one',99) ON CONFLICT "
           '(label COLLATE "default") DO UPDATE SET amount=99', "42P10")
    assert paired(peers, "SELECT amount FROM arb_keys") == [["42"]]
    paired(peers, "INSERT INTO arb_keys VALUES (4,'ONE',1) ON CONFLICT "
           '(lower(label) COLLATE "C") DO NOTHING')
    assert paired(peers, "SELECT arb_write('Alpha')") == [["1"]]
    assert paired(peers, "SELECT * FROM arb") == [["1", "Alpha", "1", "42", None]]


def check_reflection(peers):
    paired(peers, "SELECT attname, attnum, attnotnull, atttypid FROM pg_attribute WHERE "
           "(attrelid='pg_type'::regclass AND attname='typdelim') OR "
           "(attrelid='pg_index'::regclass AND attname IN ('indoption','indexprs')) ORDER BY attnum")
    paired(peers, "CREATE TABLE reflect_keys(i int, x text, j int)")
    paired(peers, "CREATE INDEX reflect_idx ON reflect_keys (lower(x), (i + 1), j) INCLUDE (x) WHERE i > 0")
    columns = ("SELECT indoption, indkey, pg_get_expr(indexprs,indrelid), "
               "pg_get_expr(indexprs,indrelid,true), pg_get_expr(indpred,indrelid) "
               "FROM pg_index WHERE indexrelid='reflect_idx'::regclass")
    paired(peers, columns)
    paired(peers, "BEGIN")
    paired(peers, "ALTER TABLE reflect_keys RENAME COLUMN x TO alt")
    paired(peers, columns)
    paired(peers, "ROLLBACK")
    paired(peers, columns)
    paired(peers, "DROP TABLE reflect_keys")
