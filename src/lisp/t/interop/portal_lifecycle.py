"""Lifecycle checks for suspended SELECT and RETURNING portals on an owned server."""
import json
import re
import struct
import subprocess
import sys
import time
from pathlib import Path

from binary_values import frame, parse
from returning_portals import bind, close_portal, cycle, execute, expect_kinds
from subqueries import QueryConnection
from subqueries_concurrency import assert_no_spill_files, control, spill_counter


# A code reload forces a full ASDF build. Hosted runners can spend more
# than 40 seconds compiling even after all blocking portals have closed.
RELOAD_TIMEOUT = 120


def wait_for(predicate, label, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.02)
    raise AssertionError(f'timed out waiting for {label}')


def reload_while_suspended(port, base, root, pid, sql, name):
    socket = root / 'native.sock'
    marker = root / f'{name}-reload-wait'
    log = root / 'native.log'
    peer = QueryConnection(port, f'portal-reload-{name}')
    observer = QueryConnection(port, f'portal-reload-observer-{name}')
    try:
        peer.query('BEGIN')
        expect_kinds(cycle(peer, [parse(sql, name=b'p'), bind((), portal=b'p', statement=b'p'),
                                  execute(1, b'p')]), [b'1', b'2', b'D', b's', b'Z'])
        expression = ('(setf pg::*query-execution-owner-reload-wait-hook* '
                      f'(lambda (owners) (declare (ignore owners)) '
                      f'(with-open-file (s {json.dumps(str(marker))} :direction :output '
                      ':if-exists :supersede :if-does-not-exist :create) (write-line "waiting" s))))')
        control(base, socket, expression)
        count = log.read_text(errors='replace').count('reload complete')
        subprocess.run([sys.executable, str(base / 't/interop/signal-owned-server.py'),
                        str(pid), str(root / 'native'), 'HUP'], check=True, timeout=10)
        wait_for(marker.exists, f'{name} reload wait')
        assert log.read_text(errors='replace').count('reload complete') == count
        assert observer.query('SELECT 42') == [['42']]
        # A resumed portal remains usable while reload waits. Close retires it.
        expect_kinds(cycle(peer, [execute(1, b'p')]), [b'D', b's', b'Z'])
        expect_kinds(cycle(peer, [close_portal(b'p')]), [b'3', b'Z'])
        peer.query('COMMIT')
        wait_for(lambda: log.read_text(errors='replace').count('reload complete') > count,
                 f'{name} reload completion', timeout=RELOAD_TIMEOUT)
    finally:
        try:
            peer.query('ROLLBACK')
        except Exception:
            pass
        peer.close()
        observer.close()
        control(base, socket, '(setf pg::*query-execution-owner-reload-wait-hook* nil)')


def snapshot_vacuum(port):
    reader = QueryConnection(port, 'portal-vacuum-reader')
    writer = QueryConnection(port, 'portal-vacuum-writer')
    try:
        reader.query('BEGIN')
        first = cycle(reader, [parse('SELECT id,v FROM portal_vacuum', name=b'snap'),
                               bind((), portal=b'snap', statement=b'snap'), execute(1, b'snap')])
        expect_kinds(first, [b'1', b'2', b'D', b's', b'Z'])
        assert reader.data_row(first[2][1]) == ['1', 'old-1-' + 'x' * 192]
        writer.query('DELETE FROM portal_vacuum WHERE id=400')
        writer.query('VACUUM portal_vacuum')
        result = cycle(reader, [execute(0, b'snap')])
        expect_kinds(result, [b'D'] * 399 + [b'C', b'Z'])
        rows = [reader.data_row(body) for kind, body in result if kind == b'D']
        assert [int(row[0]) for row in rows] == list(range(2, 401))
        assert rows[-1] == ['400', 'old-400-' + 'x' * 192], rows[-1]
        reader.query('ROLLBACK')
    finally:
        reader.close()
        writer.close()


def bounded_sql_fetch(port):
    peer = QueryConnection(port, 'bounded-sql-fetch')
    try:
        peer.query('BEGIN')
        peer.query('DECLARE sql_cursor NO SCROLL CURSOR FOR SELECT id FROM generate_series(1,5) AS rows(id)')
        first = cycle(peer, [parse('FETCH 4 FROM sql_cursor', name=b'fetch'),
                             bind((), portal=b'fetch', statement=b'fetch'), execute(2, b'fetch')])
        expect_kinds(first, [b'1', b'2', b'D', b'D', b's', b'Z'])
        assert [peer.data_row(body) for kind, body in first if kind == b'D'] == [['1'], ['2']]
        assert peer.query('FETCH 1 FROM sql_cursor') == [['5']]
        peer.query('CLOSE sql_cursor')
        second = cycle(peer, [execute(2, b'fetch')])
        expect_kinds(second, [b'D', b'D', b's', b'Z'])
        assert [peer.data_row(body) for kind, body in second if kind == b'D'] == [['3'], ['4']]
        last = cycle(peer, [execute(2, b'fetch')])
        expect_kinds(last, [b'C', b'Z'])
        assert last[0][1] == b'FETCH 0\0', last
        peer.query('COMMIT')

        peer.query('BEGIN')
        peer.query("DECLARE binary_cursor NO SCROLL CURSOR FOR SELECT value FROM "
                   "(VALUES ('-9223372036854775808'::bigint), (NULL::bigint), "
                   "(9223372036854775807::bigint)) AS v(value)")
        name = b'bounded_binary_fetch'
        first = cycle(peer, [parse('FETCH 3 FROM binary_cursor', name=name),
                             bind((1,), portal=name, statement=name), execute(1, name)])
        expect_kinds(first, [b'1', b'2', b'D', b's', b'Z'])
        assert [body for kind, body in first if kind == b'D'] == [
            struct.pack('!Hiq', 1, 8, -9223372036854775808)]
        tail = cycle(peer, [execute(0, name)])
        expect_kinds(tail, [b'D', b'D', b'C', b'Z'])
        assert [body for kind, body in tail if kind == b'D'] == [
            struct.pack('!Hi', 1, -1), struct.pack('!Hiq', 1, 8, 9223372036854775807)]
        peer.query('COMMIT')

        peer.query('BEGIN')
        peer.query('DECLARE scroll_cursor SCROLL CURSOR FOR '
                   'SELECT id FROM generate_series(1,5) AS g(id)')
        name = b'scroll_scalar_fetch'
        forward = cycle(peer, [parse('FETCH FORWARD 3 FROM scroll_cursor', name=name),
                               bind((), portal=name, statement=name), execute(0, name)])
        expect_kinds(forward, [b'1', b'2', b'D', b'D', b'D', b'C', b'Z'])
        assert [peer.data_row(body) for kind, body in forward if kind == b'D'] == [['1'], ['2'], ['3']]
        assert peer.query('FETCH BACKWARD 2 FROM scroll_cursor') == [['2'], ['1']]
        peer.query('COMMIT')

        peer.query('BEGIN')
        peer.query("SET LOCAL work_mem = '4MB'")
        peer.query('DECLARE growing_cursor NO SCROLL CURSOR FOR '
                   'SELECT id FROM generate_series(1,1100) AS g(id)')
        name = b'growing_scalar_fetch'
        grown = cycle(peer, [parse('FETCH 60000 FROM growing_cursor', name=name),
                             bind((), portal=name, statement=name), execute(0, name)])
        expect_kinds(grown, [b'1', b'2'] + [b'D'] * 1100 + [b'C', b'Z'])
        assert [peer.data_row(body) for kind, body in grown if kind == b'D'] == [
            [str(index)] for index in range(1, 1101)]
        peer.query('COMMIT')

        peer.query('BEGIN')
        peer.query('DECLARE failing_cursor NO SCROLL CURSOR FOR '
                   'SELECT 10 / (3 - id) FROM generate_series(1,4) AS g(id)')
        name = b'failing_scalar_fetch'
        failed = cycle(peer, [parse('FETCH 4 FROM failing_cursor', name=name),
                              bind((), portal=name, statement=name), execute(1, name)])
        expect_kinds(failed, [b'1', b'2', b'E', b'Z'])
        assert failed[2][1][0] == '22012', failed
        peer.query('ROLLBACK')
    finally:
        peer.close()


def binary_text_fetch(port):
    peer = QueryConnection(port, 'binary-text-fetch')
    payloads = ('filtered', '', 'é猫🙂', None, '🙂' * 1600, 'abcd', '終')
    expected = []
    for payload in payloads[1:]:
        octets = None if payload is None else payload.encode('utf-8')
        expected.append(struct.pack('!Hi', 1, -1 if octets is None else len(octets))
                        + (octets or b''))
    try:
        peer.query('CREATE TABLE portal_wire_text (id integer primary key, payload varchar(2048))')
        peer.query('ALTER TABLE portal_wire_text ALTER COLUMN payload SET STORAGE EXTERNAL')
        values = ', '.join(f"({index}, " + ("NULL" if payload is None else f"'{payload}'") + ")"
                           for index, payload in enumerate(payloads, 1))
        peer.query('INSERT INTO portal_wire_text VALUES ' + values)
        peer.query("INSERT INTO portal_wire_text SELECT n, 'later' FROM generate_series(8,4096) AS g(n)")
        peer.query('ANALYZE portal_wire_text')
        peer.query('BEGIN')
        peer.query("SET LOCAL work_mem = '4MB'")
        query = 'SELECT payload FROM portal_wire_text WHERE id >= 2 AND id < 8 ORDER BY id'
        peer.query('DECLARE bounded_text NO SCROLL CURSOR FOR ' + query)
        name = b'bounded_wire_text'
        first = cycle(peer, [parse('FETCH 3 FROM bounded_text', name=name),
                             bind((1,), portal=name, statement=name), execute(2, name)])
        expect_kinds(first, [b'1', b'2', b'D', b'D', b's', b'Z'])
        peer.query('CLOSE bounded_text')
        tail = cycle(peer, [execute(0, name)])
        expect_kinds(tail, [b'D', b'C', b'Z'])
        assert [body for kind, body in first + tail if kind == b'D'] == expected[:3]

        peer.query('DECLARE full_text NO SCROLL CURSOR FOR ' + query)
        name = b'full_wire_text'
        rows = cycle(peer, [parse('FETCH 7 FROM full_text', name=name),
                            bind((1,), portal=name, statement=name), execute(0, name)])
        expect_kinds(rows, [b'1', b'2'] + [b'D'] * len(expected) + [b'C', b'Z'])
        assert [body for kind, body in rows if kind == b'D'] == expected
        assert rows[-2][1] == b'FETCH 6\x00'
        peer.query('COMMIT')
        peer.query('DROP TABLE portal_wire_text')
    finally:
        peer.close()


def verify_holdable_cursor_tail(peer, base, socket):
    control(base, socket, '(setf pg::*query-work-memory-bytes* 65536 '
            'pg::*query-temp-file-limit-bytes* 0)')
    before = spill_counter(base, socket)
    wide = "x" * 4096
    for move, expected in (("255", [["256", wide]]), ("ALL", [])):
        peer.query("BEGIN")
        peer.query("DECLARE bounded_held NO SCROLL CURSOR WITH HOLD FOR "
                   f"SELECT id, '{wide}'::text FROM generate_series(1,256) AS rows(id)")
        peer.query(f"MOVE {move} FROM bounded_held")
        peer.query("COMMIT")
        assert peer.query("FETCH NEXT FROM bounded_held") == expected
        peer.query("CLOSE bounded_held")
    assert spill_counter(base, socket) == before


def verify_spilled_fetch_text_formats(peer, base, socket):
    wide_varchar = "猫" * 112
    wide_text = "é🙂" * 120

    def expected_row(number):
        varchar = b"" if number == 1 else None if number == 2 else wide_varchar.encode()
        fields = (struct.pack("!i", number), varchar, wide_text.encode())
        return struct.pack("!H", len(fields)) + b"".join(
            struct.pack("!i", -1) if field is None else struct.pack("!i", len(field)) + field
            for field in fields
        )

    before = spill_counter(base, socket)
    peer.query("BEGIN")
    peer.query(
        "DECLARE mixed_text NO SCROLL CURSOR FOR "
        f"SELECT id, (CASE WHEN id = 1 THEN '' WHEN id = 2 THEN NULL ELSE '{wide_varchar}' END)::varchar(127), "
        f"'{wide_text}'::text FROM generate_series(1,7) AS rows(id)"
    )
    name = b"mixed_text_fetch"
    first = cycle(peer, [parse("FETCH ALL FROM mixed_text", name=name),
                         bind((1, 1, 0), portal=name, statement=name), execute(2, name)])
    expect_kinds(first, [b"1", b"2", b"D", b"D", b"s", b"Z"])
    assert [body for kind, body in first if kind == b"D"] == [expected_row(1), expected_row(2)]
    assert spill_counter(base, socket) > before, "mixed-format FETCH did not spill"
    peer.query("CLOSE mixed_text")
    tail = cycle(peer, [execute(0, name)])
    expect_kinds(tail, [b"D"] * 5 + [b"C", b"Z"])
    assert [body for kind, body in tail if kind == b"D"] == [expected_row(i) for i in range(3, 8)]
    assert_no_spill_files(base, socket)
    peer.query("COMMIT")


def resource_cleanup(port, base, root, pid):
    socket = root / 'native.sock'
    output = control(base, socket, '(format t "MEM=~d LIMIT=~d~%" pg::*query-work-memory-bytes* '
                     '(or pg::*query-temp-file-limit-bytes* -1))')
    match = re.search(r'MEM=(\d+) LIMIT=(-?\d+)', output)
    old_memory, old_limit = map(int, match.groups())
    peer = QueryConnection(port, 'portal-resources')
    try:
        verify_holdable_cursor_tail(peer, base, socket)
        control(base, socket, '(setf pg::*query-work-memory-bytes* 1024 '
                'pg::*query-temp-file-limit-bytes* nil)')
        verify_spilled_fetch_text_formats(peer, base, socket)
        before = spill_counter(base, socket)
        peer.query('BEGIN')
        select = 'SELECT id FROM portal_big ORDER BY v'
        expect_kinds(cycle(peer, [parse(select, name=b'spill_select'),
                                  bind((), portal=b'spill_select', statement=b'spill_select'),
                                  execute(1, b'spill_select')]), [b'1', b'2', b'D', b's', b'Z'])
        assert spill_counter(base, socket) > before, 'SELECT sort did not spill'
        expect_kinds(cycle(peer, [close_portal(b'spill_select')]), [b'3', b'Z'])
        peer.query('COMMIT')
        assert_no_spill_files(base, socket)
        before = spill_counter(base, socket)
        peer.query('BEGIN')
        peer.query('DECLARE spill_cursor NO SCROLL CURSOR FOR SELECT id,v FROM portal_big')
        fetch = 'FETCH ALL FROM spill_cursor'
        expect_kinds(cycle(peer, [parse(fetch, name=b'spill_fetch'),
                                  bind((), portal=b'spill_fetch', statement=b'spill_fetch'),
                                  execute(1, b'spill_fetch')]), [b'1', b'2', b'D', b's', b'Z'])
        assert spill_counter(base, socket) > before, 'FETCH spool did not spill'
        expect_kinds(cycle(peer, [close_portal(b'spill_fetch')]), [b'3', b'Z'])
        assert_no_spill_files(base, socket)
        assert peer.query('FETCH 1 FROM spill_cursor') == []
        peer.query('CLOSE spill_cursor')
        peer.query('DECLARE scroll_cursor SCROLL CURSOR FOR SELECT id,v FROM portal_big')
        assert len(peer.query('FETCH 200 FROM scroll_cursor')) == 200
        assert [row[0] for row in peer.query('FETCH BACKWARD 2 FROM scroll_cursor')] == ['198', '197']
        before_scroll_fetch = spill_counter(base, socket)
        expect_kinds(cycle(peer, [parse('FETCH ALL FROM scroll_cursor', name=b'from_scroll'),
                                  bind((), portal=b'from_scroll', statement=b'from_scroll'),
                                  execute(1, b'from_scroll')]), [b'1', b'2', b'D', b's', b'Z'])
        assert spill_counter(base, socket) > before_scroll_fetch, 'FETCH from SCROLL did not spill'
        peer.query('CLOSE scroll_cursor')
        remaining = cycle(peer, [execute(0, b'from_scroll')])
        expect_kinds(remaining, [b'D'] * 101 + [b'C', b'Z'])
        assert [peer.data_row(body)[0] for kind, body in remaining if kind == b'D'] == [
            str(value) for value in range(199, 300)
        ]
        assert_no_spill_files(base, socket)
        peer.query('COMMIT')
        peer.query('CREATE TABLE portal_hold(id int,v text)')
        peer.query('INSERT INTO portal_hold SELECT id,v FROM portal_big')
        peer.query('BEGIN')
        peer.query('DECLARE held SCROLL CURSOR WITH HOLD FOR SELECT id,v FROM portal_hold')
        assert [row[0] for row in peer.query('FETCH 2 FROM held')] == ['0', '1']
        before_hold = spill_counter(base, socket)
        peer.query('COMMIT')
        assert spill_counter(base, socket) > before_hold, 'WITH HOLD did not spill at commit'
        snapshot = control(base, socket,
                           f'(pg::extended-backend-holds-snapshot-p (pg::lookup-backend {peer.backend_pid}))')
        assert 'NIL' in snapshot.splitlines(), snapshot
        log = root / 'native.log'
        before_reload = log.read_text(errors='replace').count('reload complete')
        subprocess.run([sys.executable, str(base / 't/interop/signal-owned-server.py'),
                        str(pid), str(root / 'native'), 'HUP'], check=True, timeout=10)
        wait_for(lambda: log.read_text(errors='replace').count('reload complete') > before_reload,
                 'reload with a materialized held cursor', timeout=RELOAD_TIMEOUT)
        control(base, socket, '(setf pg::*query-work-memory-bytes* 1024 '
                'pg::*query-temp-file-limit-bytes* nil)')
        writer = QueryConnection(port, 'held-cursor-truncate')
        try:
            writer.query("SET statement_timeout = '2s'")
            writer.query('TRUNCATE portal_hold')
        finally:
            writer.close()
        assert [row[0] for row in peer.query('FETCH PRIOR FROM held')] == ['0']
        assert [row[0] for row in peer.query('FETCH ABSOLUTE -1 FROM held')] == ['299']
        peer.query('CLOSE held')
        assert_no_spill_files(base, socket)
        before = spill_counter(base, socket)
        peer.query('BEGIN')
        sql = 'INSERT INTO portal_sink SELECT id,v FROM portal_big RETURNING v'
        expect_kinds(cycle(peer, [parse(sql, name=b'r1'), bind((), portal=b'r1', statement=b'r1'),
                                  execute(1, b'r1')]), [b'1', b'2', b'D', b's', b'Z'])
        assert spill_counter(base, socket) > before, 'RETURNING spool did not spill'
        # A second portal must share the backend quota with the retained first.
        usage = control(base, socket,
                        f'(let* ((b (pg::lookup-backend {peer.backend_pid})) '
                        '(q (gethash b pg::*backend-query-temp-quotas*))) '
                        '(format t "USED=~d~%" (pg::query-temp-quota-used-bytes q)))')
        used = int(re.search(r'USED=(\d+)', usage)[1])
        assert used > 0, usage
        control(base, socket, f'(setf pg::*query-temp-file-limit-bytes* {used + used // 2})')
        result = cycle(peer, [parse(sql, name=b'r2'), bind((), portal=b'r2', statement=b'r2'),
                              execute(1, b'r2')])
        assert any(kind == b'E' and body[0] == '53400' for kind, body in result), result
        peer.query('ROLLBACK')
        assert peer.query('SELECT count(*) FROM portal_sink') == [['0']]
        assert_no_spill_files(base, socket)

        # Disconnect abandons a suspended spilled RETURNING portal.
        control(base, socket, '(setf pg::*query-temp-file-limit-bytes* nil)')
        before = spill_counter(base, socket)
        peer.query('BEGIN')
        expect_kinds(cycle(peer, [parse(sql, name=b'disc'), bind((), portal=b'disc', statement=b'disc'),
                                  execute(1, b'disc')]), [b'1', b'2', b'D', b's', b'Z'])
        assert spill_counter(base, socket) > before, 'disconnect RETURNING did not spill'
        assert any(p.is_file() for p in (root / 'native' / 'pgsql_tmp').rglob('*')), 'no retained spill file'
        backend_pid = peer.backend_pid
        assert backend_pid is not None, 'backend PID was not received at startup'
        peer.close()
        peer = None
        wait_for(lambda: ':GONE' in control(
            base, socket, f'(if (pg::lookup-backend {backend_pid}) :present :gone)'),
            'disconnected backend retirement')
        wait_for(lambda: not any(p.is_file() for p in (root / 'native' / 'pgsql_tmp').rglob('*')),
                 'disconnect cleanup')
        assert_no_spill_files(base, socket)
        observer = QueryConnection(port, 'portal-disconnect-observer')
        try:
            assert observer.query('SELECT count(*) FROM portal_sink') == [['0']]
        finally:
            observer.close()
    finally:
        if peer is not None:
            peer.close()
        control(base, socket, f'(setf pg::*query-work-memory-bytes* {old_memory} '
                f'pg::*query-temp-file-limit-bytes* {"nil" if old_limit == -1 else old_limit})')


def main(port, base, root, pid):
    admin = QueryConnection(port, 'portal-lifecycle-setup')
    try:
        admin.query('CREATE TABLE portal_life(id int PRIMARY KEY)')
        admin.query('INSERT INTO portal_life VALUES (1),(2),(3)')
        admin.query('CREATE TABLE portal_vacuum(id int PRIMARY KEY,v text)')
        admin.query('INSERT INTO portal_vacuum VALUES ' + ','.join(
            f"({i},'old-{i}-{'x' * 192}')" for i in range(1, 401)))
        admin.query('CREATE TABLE portal_big(id int,v text)')
        admin.query('CREATE TABLE portal_sink(id int,v text)')
        admin.query('INSERT INTO portal_big VALUES ' + ','.join(
            f"({i},'{str(i).zfill(4)}{'x' * 120}')" for i in range(300)))
        reload_while_suspended(port, base, root, pid, 'SELECT id FROM portal_life ORDER BY id', 'select')
        reload_while_suspended(port, base, root, pid,
                               'INSERT INTO portal_sink SELECT id,v FROM portal_big RETURNING id', 'returning')
        admin.query('TRUNCATE portal_sink')
        snapshot_vacuum(port)
        bounded_sql_fetch(port)
        binary_text_fetch(port)
        resource_cleanup(port, base, root, pid)
        print('portal-lifecycle: reload, snapshot, shared quota and cleanup PASS', flush=True)
    finally:
        admin.close()


if __name__ == '__main__':
    main(int(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), int(sys.argv[4]))
