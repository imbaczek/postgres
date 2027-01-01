"""Database identity through startup packets, utilities and the catalog."""

from contextlib import closing
from functools import partial

from parking_wire import RawConnection, WireError
from returning_portals import bind, compare, describe, execute, parse
from subqueries import paired_statement


BOOTSTRAP = """SELECT oid,datname,datdba,encoding,datistemplate,datallowconn,dathasloginevt,
       datconnlimit,dattablespace,datcollate,datctype,daticurules,datcollversion,datacl,
       shobj_description(oid,'pg_database') AS description,
       has_database_privilege('pg_monitor',oid,'TEMP') AS public_temp,
       has_database_privilege('pg_monitor',oid,'CONNECT') AS public_connect
FROM pg_catalog.pg_database WHERE oid IN (1,4,5) ORDER BY oid"""


def rejected(ports, name, state):
    for port in ports:
        try:
            with closing(RawConnection(port, database=name)):
                raise AssertionError((port, name, "unexpected startup success"))
        except WireError as error:
            assert (error.fields.get("S"), error.sqlstate) == ("FATAL", state), (port, name, error)


def check_protocol(peers):
    def extended(*commands):
        return compare(peers, [frame for sql in commands for frame in
                               (parse(sql), describe(b"S"), bind(()), execute())], commands)

    for opts in ("TEMPLATE template0 TEMPLATE template1", "unknown_option true"):
        sql = "CREATE DATABASE db_tx " + opts
        replies = compare(peers, [parse(sql), describe(b"S"), bind(())], sql)
        assert replies[-2:] == [(b"2", b""), (b"Z", b"I")], replies
        paired_statement(peers, "BEGIN; " + sql, "25001")
        paired_statement(peers, "SELECT 1", "25P02")
        paired_statement(peers, "ROLLBACK")
        paired_statement(peers, sql, "42601")
    paired_statement(peers, "CREATE TABLE db_batch(n int)")
    paired_statement(peers, "INSERT INTO db_batch VALUES(1); CREATE DATABASE db_tx", "25001")
    replies = extended("INSERT INTO db_batch VALUES(2)", "CREATE DATABASE db_tx")
    assert replies[-2][0] == b"E" and replies[-2][1][0] == "25001", replies
    assert paired_statement(peers, "SELECT n FROM db_batch") == []
    replies = extended("CREATE DATABASE db_ext", "SELECT 1")
    assert (b"C", b"CREATE DATABASE\0") in replies and replies[-1] == (b"Z", b"I"), replies
    # Parse/Bind establishes a planning horizon but has not started an Execute.
    replies = compare(peers, [parse("SELECT 1"), bind(()), parse("DROP DATABASE db_ext"),
                              bind(()), execute()], "standalone database command after Bind")
    assert replies[-2:] == [(b"C", b"DROP DATABASE\0"), (b"Z", b"I")], replies


def check_database_probes(peers):
    query = partial(paired_statement, peers)
    assert query("SELECT datname FROM pg_database WHERE datname=current_catalog") == [["postgres"]]
    assert query("SELECT datname FROM pg_database WHERE current_catalog=datname AND oid=1") == []
    assert query("SELECT datname FROM pg_database WHERE oid=4 OR datname=current_database() "
                 "ORDER BY oid") == [["template0"], ["postgres"]]
    query("BEGIN")
    query("CREATE FUNCTION public.current_database() RETURNS name LANGUAGE sql STABLE "
          "AS $$SELECT 'template0'::name$$")
    assert query("SELECT datname FROM pg_database WHERE datname=public.current_database()") == [["template0"]]
    query("ROLLBACK")
    for field, oid, values in (("datname", 19, (b"template0", b"absent", None, b"postgres")),
                               ("oid", 26, (b"5", b"0", None, b"1"))):
        statement = field.encode()
        sql = f"SELECT datname FROM pg_database WHERE $1={field}"
        frames = [parse(sql, (oid,), name=statement)]
        for value, count in zip(values, (1, 0, 0, 1)):
            replies = compare(peers, frames + [bind((1,), (value,), statement=statement), execute()], sql)
            frames = []
            assert (b"C", f"SELECT {count}\0".encode()) in replies, replies


def check(peers, ports):
    query = partial(paired_statement, peers)
    assert len(query(BOOTSTRAP)) == 3
    check_database_probes(peers)
    rejected(ports, "db_typo", "3D000")
    rejected(ports, "template0", "55000")
    assert query("SELECT datname FROM pg_database WHERE datname='db_typo'") == []
    for sql, state in (
        ("CREATE DATABASE IF NOT EXISTS db_tx", "42601"),
        ('CREATE DATABASE ""', "42601"),
        ('CREATE DATABASE "db\nname"', "22023"),
        ('CREATE DATABASE "db\rname"', "22023"),
        ("CREATE DATABASE db_tx TEMPLATE absent", "3D000"),
        ("CREATE DATABASE db_tx OWNER pg_no_such_owner", "42704"),
        ("CREATE DATABASE db_tx ENCODING 'does not exist'", "42704"),
        ("CREATE DATABASE db_tx TABLESPACE absent", "42704"),
        ("CREATE DATABASE db_tx CONNECTION LIMIT -2", "22023"),
        ("CREATE DATABASE db_tx; SELECT 1", "25001"),
        ("DROP DATABASE db_tx", "3D000"),
        ("DROP DATABASE postgres", "55006"),
        ("DROP DATABASE template1", "42809"),
        ("DROP DATABASE select", "42601"),
    ):
        query(sql, state)
    query("DROP DATABASE IF EXISTS db_tx")
    query("BEGIN READ ONLY")
    query("CREATE DATABASE db_tx", "25006")
    query("ROLLBACK")
    query("BEGIN")
    query("SAVEPOINT s")
    query("DROP DATABASE IF EXISTS db_tx", "25001")
    query("ROLLBACK TO s")
    query("COMMIT")
    check_protocol(peers)
    query('CREATE DATABASE "select" WITH TEMPLATE=template0 ENCODING 6')
    query('CREATE DATABASE "select"', "42P04")
    query('DROP DATABASE "select"')
    # C's scanner clips identifiers on character boundaries before lookup.
    prefix = "d" * 61 + "ñ"
    query(f'CREATE DATABASE "{prefix}λ"')
    query(f'CREATE DATABASE "{prefix}"', "42P04")
    assert query(f"SELECT datname FROM pg_database WHERE datname='{prefix}'") == [[prefix]]
    query(f'DROP DATABASE "{prefix}another"')
    prefix = "d" * 62
    query(f'CREATE DATABASE "{prefix}λ"')
    query(f'DROP DATABASE "{prefix}"')
    query("""CREATE DATABASE "Client DB" WITH OWNER postgres ENCODING 'UTF-8'
             TABLESPACE pg_default ALLOW_CONNECTIONS true CONNECTION LIMIT -1
             IS_TEMPLATE false TEMPLATE DEFAULT""")
    # Use the same relation name in two databases to check lookup isolation.
    for port in ports:
        with closing(RawConnection(port, database="Client DB")) as client:
            assert client.query("SELECT current_database()") == [["Client DB"]]
            assert client.query("SELECT datname FROM pg_database WHERE datname=current_database()") == [["Client DB"]]
            client.query("CREATE TABLE db_batch(n int PRIMARY KEY)")
            client.query("INSERT INTO db_batch VALUES (8)")
    assert query("SELECT n FROM db_batch") == []
    query("INSERT INTO db_batch VALUES (9)")
    assert query("SELECT datname FROM pg_database WHERE datname IN "
                 "('db_tx','db_ext','select','Client DB')") == [["Client DB"]]
    # A supported CREATE must never replace a requested copy with an empty database.
    native = peers[1]
    assert native.observe("CREATE DATABASE db_copy TEMPLATE postgres") == ("error", "0A000")
    assert native.observe("CREATE DATABASE db_copy ALLOW_CONNECTIONS false") == ("error", "0A000")
    assert native.query("SELECT datname FROM pg_database WHERE datname='db_copy'") == []
    print("database: startup, catalogs, utility commands and pipeline rollback PASS", flush=True)


def check_restart(peers, ports):
    query = partial(paired_statement, peers)
    rejected(ports, "db_typo", "3D000")
    rejected(ports, "db_ext", "3D000")
    assert query("SELECT n FROM db_batch") == [["9"]]
    for peer, port in zip(peers, ports):
        with closing(RawConnection(port, database="Client DB")) as client:
            assert peer.observe('DROP DATABASE "Client DB"') == ("error", "55006")
            assert client.query("SELECT n FROM db_batch") == [["8"]]
    query('DROP DATABASE "Client DB"')
    rejected(ports, "Client DB", "3D000")
    query('CREATE DATABASE "Client DB"')
    for port in ports:
        with closing(RawConnection(port, database="Client DB")) as client:
            assert client.query("SELECT table_name FROM information_schema.tables "
                                "WHERE table_name='db_batch'") == []
    print("database: durable identity, busy database and name reuse PASS", flush=True)
