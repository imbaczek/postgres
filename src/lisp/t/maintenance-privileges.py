"""Native maintenance admission and relation privileges against a disposable C server."""

import argparse
import psycopg
import shutil
import subprocess
from contextlib import closing
from pathlib import Path

from interop.parking_wire import RawConnection, WireError
from partitioning import Connection, Pair, c_server, owned_server, OwnedLisp


CATALOG = ("SELECT relname,pg_get_userbyid(relowner),relacl::text FROM pg_class "
           "WHERE relname IN ('tree','tree_idx','leaf','other','unrelated','cover_idx') "
           "ORDER BY relname")


def verify_owners(db):
    for name in ('parent_owner', 'child_owner', 'grantee', 'delegate', 'inherited',
                 'member_only', 'outsider', 'cluster_maint'):
        db(f"CREATE ROLE {name} LOGIN")
    db("CREATE ROLE group_role")
    db("GRANT group_role TO inherited WITH INHERIT TRUE")
    db("GRANT group_role TO member_only WITH INHERIT FALSE, SET TRUE")
    db("GRANT pg_maintain TO cluster_maint")
    db("CREATE TABLE tree(id bigint,v text) PARTITION BY RANGE(id)")
    db("CREATE TABLE leaf PARTITION OF tree FOR VALUES FROM(0) TO(10)")
    db("ALTER TABLE tree OWNER TO parent_owner")
    db("CREATE TABLE other PARTITION OF tree FOR VALUES FROM(10) TO(20)")
    db("CREATE TABLE unrelated(id bigint,v text)")
    db("CREATE INDEX tree_idx ON tree(id)")
    db("CREATE INDEX cover_idx ON unrelated(id) INCLUDE(v)")
    db("INSERT INTO tree VALUES(1,'one'),(11,'two')")
    db("INSERT INTO unrelated VALUES(42,'three')")
    db("ALTER TABLE ONLY public.leaf OWNER TO child_owner")
    db("ALTER TABLE IF EXISTS missing_table OWNER TO child_owner")
    db("ALTER TABLE unrelated OWNER TO unknown_role", "42704")
    db("GRANT MAINTAIN ON TABLE leaf, missing_table TO grantee", "42P01")
    db("GRANT MAINTAIN ON unrelated TO unknown_role", "42704")
    db("GRANT MAINTAIN ON tree TO PUBLIC WITH GRANT OPTION", "0LP01")
    before = db(CATALOG)
    db("BEGIN")
    db("GRANT MAINTAIN ON tree, public.unrelated TO grantee,group_role")
    db("SAVEPOINT s")
    db("ALTER TABLE tree OWNER TO grantee")
    db("REVOKE MAINTAIN ON unrelated FROM grantee")
    db(CATALOG)
    # A second reader sees only committed fields.
    assert db.local is not None
    db("ROLLBACK TO s")
    db(CATALOG)
    db("ROLLBACK")
    assert before == db(CATALOG)
    db("BEGIN READ ONLY")
    db("GRANT MAINTAIN ON tree TO grantee", "25006")
    db("ROLLBACK")
    db("GRANT MAINTAIN ON tree TO grantee WITH GRANT OPTION")
    db("GRANT MAINTAIN ON tree TO delegate GRANTED BY grantee")
    db("REVOKE GRANT OPTION FOR MAINTAIN ON tree FROM grantee", "2BP01")
    db("REVOKE GRANT OPTION FOR MAINTAIN ON tree FROM grantee CASCADE")
    db("GRANT MAINTAIN ON tree TO child_owner WITH GRANT OPTION")
    db("ALTER TABLE tree OWNER TO child_owner")
    db(CATALOG)
    db("ALTER TABLE tree OWNER TO parent_owner")
    db("REVOKE MAINTAIN ON tree FROM parent_owner")
    db(CATALOG)
    db("GRANT MAINTAIN ON tree TO parent_owner")
    db("GRANT MAINTAIN ON unrelated TO PUBLIC")
    db(CATALOG)
    db("REVOKE MAINTAIN ON unrelated FROM PUBLIC")
    db("BEGIN")
    db("GRANT MAINTAIN ON TABLE leaf TO group_role")
    db("ALTER TABLE unrelated OWNER TO parent_owner")
    db("COMMIT")
    committed = db(CATALOG)
    db("SELECT typname,pg_get_userbyid(typowner) FROM pg_type "
       "WHERE typname IN ('tree','leaf','other','_tree','_leaf','_other') ORDER BY typname")
    db("SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = "
       "(SELECT reltoastrelid FROM pg_class WHERE relname='unrelated')")
    db.restart()
    assert committed == db(CATALOG)
    db("VACUUM FULL unrelated")
    db("ALTER TABLE tree DETACH PARTITION leaf")
    assert committed == db(CATALOG)
    db("ALTER TABLE tree ATTACH PARTITION leaf FOR VALUES FROM(0) TO(10)")
    assert committed == db(CATALOG)
    clone = OwnedLisp()
    try:
        dsn = f"host=127.0.0.1 port={db.server.port} user=postgres dbname=postgres"
        subprocess.run([str(Path(__file__).resolve().parents[1] / "bin/pg_basebackup"),
                        "-D", str(clone.data), "-X", "stream", "-d", dsn],
                       check=True, capture_output=True, text=True, timeout=90)
        clone.start()
        with closing(Connection(clone.port)) as follower:
            assert follower.query(CATALOG) == db.local.query(CATALOG)
        print("maintenance: physical clone retains owners and ACLs PASS", flush=True)
    finally:
        clone.stop()
        shutil.rmtree(clone.root)


def verify_logins(db):
    tests = [('parent_owner','ANALYZE tree',None),('child_owner','VACUUM leaf',None),
             ('grantee','VACUUM tree',None),('inherited','ANALYZE leaf',None),
             ('member_only',None,'42501'),('cluster_maint','VACUUM unrelated',None),
             ('outsider',None,'42501')]
    for user, command, expected in tests:
        for port in (db.reference.socket.getpeername()[1], db.server.port):
            try:
                with closing(RawConnection(port, user=user)) as peer:
                    assert expected is None or port != db.server.port, (user, 'unexpected startup')
                    if command:
                        peer.query(command)
                    if port == db.server.port:
                        try:
                            peer.query('SELECT 1')
                        except WireError as error:
                            assert error.sqlstate == '42501', (user, error)
                        else:
                            raise AssertionError((user, 'maintenance login ran SELECT'))
            except WireError as error:
                assert port == db.server.port and error.sqlstate == expected, (user, error)
    for port in (db.reference.socket.getpeername()[1], db.server.port):
        for command in ('ANALYZE tree', 'VACUUM tree'):
            with psycopg.connect(host='127.0.0.1', port=port, dbname='postgres',
                                 user='parent_owner', autocommit=True) as peer:
                peer.execute(command)
    with closing(RawConnection(db.server.port, user='grantee')) as held:
        for forbidden in ('ANALYZE tree; SELECT 1',
                          'VACUUM tree; CREATE TABLE forbidden(id int)',
                          'BEGIN', 'SET ROLE postgres',
                          'GRANT MAINTAIN ON tree TO outsider'):
            try:
                held.query(forbidden)
            except WireError as error:
                assert error.sqlstate == '42501', (forbidden, error)
            else:
                raise AssertionError(('maintenance login ran', forbidden))
        assert not db.local.query("SELECT relname FROM pg_class WHERE relname='forbidden'")
        held.query('ANALYZE tree')
        db("REVOKE MAINTAIN ON tree FROM grantee")
        try:
            held.query('ANALYZE tree')
        except WireError as error:
            assert error.sqlstate == '42501', error
        else:
            raise AssertionError('revoked grant ran maintenance')
        db("GRANT MAINTAIN ON tree TO grantee")
        held.query('ANALYZE tree')
    with closing(RawConnection(db.server.port, user='cluster_maint')) as held:
        held.query('ANALYZE unrelated')
        db("REVOKE pg_maintain FROM cluster_maint")
        try:
            held.query('ANALYZE unrelated')
        except WireError as error:
            assert error.sqlstate == '42501', error
        else:
            raise AssertionError('revoked membership ran maintenance')
        db("GRANT pg_maintain TO cluster_maint")
        held.query('ANALYZE unrelated')
    print("maintenance: scoped logins, live revocation and extended utilities PASS", flush=True)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("enable assertions")
    with c_server(args.postgres_bin.resolve()) as port, closing(Connection(port)) as reference:
        with owned_server() as server, closing(Pair(server, reference)) as db:
            verify_owners(db)
            verify_logins(db)
            print(f"maintenance: {db.count} paired SQL and catalog checks PASS", flush=True)


if __name__ == "__main__":
    main()
